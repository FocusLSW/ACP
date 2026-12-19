unit Acp.SessionTestHarness;

{ Helpers for session-level tests that drive a real TAcpAgent over an
  injected IAcpByteStreamTransport (BUG-32). Test code only.

  TInProcessAgent is a tiny scripted ACP agent: it watches the lines the
  client writes (OnLineSent, called on the peer's writer thread) and injects
  well-formed ACP v1 answers into the read side of the transport.

  Because the answers are injected synchronously on the writer thread, an
  answer always arrives after the request line has been written and before
  the next queued line is sent. Race-sensitive assertions (interleaving of
  answers with other requests) must also be covered with FakeAgentV2 child
  processes, whose timing is independent of the client's writer thread.

  Lifetime rule for every test: free the TAcpAgent first (it joins the
  reader/writer threads), then the TInProcessAgent, then the event
  recorders, and drop the transport interface last. TAgentFixture does this
  in its destructor.

  Error logs: the agent is always created with a recording logger
  (Acp.TestLogger). Exceptions that the product catches on its reader,
  writer or dispatch threads are only visible through that logger; every
  unexpected llError line marks the running test FAIL at once, and
  TAgentFixture.Finish asserts at the end of a test that none was logged.
  A test that provokes an error on purpose declares it first with
  F.Log.ExpectError('<substring>'). }

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.Generics.Collections, Acp.Types, Acp.JsonUtils, Acp.Transport,
  Acp.Events, Acp.Session, Acp.ByteStreamTransport, Acp.TestLogger;

type
  TInProcessAgent = class
  private
    FTransport: IAcpByteStreamTransport;
    FLock: TCriticalSection;
    FSessionCounter: Integer;
    FPromptUpdates: TList<string>;
    FAdvertiseSessionClose: Boolean;
    FHoldPrompts: Boolean;
    FByteByByte: Boolean;
    FUseCrLf: Boolean;
    FFixedSessionId: string;
    FHoldConfig: Boolean;
    FHeldConfigIds: TList<string>;
    procedure HandleLine(const ALine: UTF8String);
    procedure Respond(const IdJson, ResultJson: string);
    procedure RespondError(const IdJson: string; Code: Integer; const Msg: string);
    function GetFlag(Index: Integer): Boolean;
    procedure SetFlag(Index: Integer; Value: Boolean);
    function GetFixedSessionId: string;
    procedure SetFixedSessionId(const Value: string);
  public
    constructor Create(const Transport: IAcpByteStreamTransport);
    destructor Destroy; override;
    { Inject one JSON text as one line (honours ByteByByte / UseCrLf). }
    procedure Emit(const Json: string);
    { Updates sent (in order) before every session/prompt result. }
    procedure AddPromptUpdate(const UpdateJson: string);
    { Push a session/update notification now. }
    procedure SendSessionUpdate(const SessionId, UpdateJson: string);
    { session/set_config_option requests are kept until AnswerHeldConfigs. }
    procedure HoldConfig;
    function HeldConfigCount: Integer;
    { Answers every held request, with an error result when AsError. }
    procedure AnswerHeldConfigs(AsError: Boolean = False);
    { initialize advertises agentCapabilities.sessionCapabilities.close. }
    property AdvertiseSessionClose: Boolean index 0 read GetFlag write SetFlag;
    { session/prompt is never answered (to keep requests pending). }
    property HoldPrompts: Boolean index 1 read GetFlag write SetFlag;
    { Every injected line is delivered one byte per read. }
    property ByteByByte: Boolean index 2 read GetFlag write SetFlag;
    { Lines end with CR LF instead of LF. }
    property UseCrLf: Boolean index 3 read GetFlag write SetFlag;
    { When not empty, every session/new is answered with this id (to test a
      misbehaving agent that repeats an id). }
    property FixedSessionId: string read GetFixedSessionId write SetFixedSessionId;
  end;

  { Thread-safe collector for TAcpSession.OnEvent. }
  TEventRecorder = class
  private
    FLock: TCriticalSection;
    FTexts: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Attach(Session: TAcpSession);
    procedure Add(const Event: TAcpEvent);
    function Count: Integer;
    { Message text for agent_message_chunk / thought events, otherwise the
      event kind in angle brackets. }
    function Text(Index: Integer): string;
  end;

  TAgentFixture = class
  public
    { Recording logger passed to Agent; created first, dropped last. }
    Log: ITestLogRecorder;
    Transport: IAcpByteStreamTransport;
    Script: TInProcessAgent;
    Agent: TAcpAgent;
    { AuditDir = '-' disables the audit log. }
    constructor Create(const WorkDir, AuditDir: string);
    destructor Destroy; override;
    procedure Start;
    { End-of-test check: stops and frees Agent (joining its threads) if it
      is still alive, then asserts that no unexpected error was logged.
      Call it as the last statement of the test body, before Free. }
    procedure Finish;
  end;

function NewInjectedAgentConfig(const Transport: IAcpTransport;
  const WorkDir, AuditDir: string): TAcpAgentConfig;

{ JSON string literal; non-ASCII characters are kept raw (not \u escaped) so
  multi-byte UTF-8 really goes over the byte stream. }
function JsonQuote(const S: string): string;
function AgentMessageChunk(const Text: string): string;
function SessionUpdateLine(const SessionId, UpdateJson: string): string;

{ Inspection of the lines the client wrote. }
function WrittenMethod(const Transport: IAcpByteStreamTransport; Index: Integer): string;
function WrittenParamString(const Transport: IAcpByteStreamTransport;
  Index: Integer; const Key: string): string;
function CountWrittenMethod(const Transport: IAcpByteStreamTransport;
  const Method: string): Integer;
function IndexOfWrittenMethod(const Transport: IAcpByteStreamTransport;
  const Method: string; Occurrence: Integer = 0): Integer;

implementation

function JsonQuote(const S: string): string;
var
  I: Integer;
  C: Char;
  SB: TStringBuilder;
begin
  SB := TStringBuilder.Create(Length(S) + 2);
  try
    SB.Append('"');
    for I := 1 to Length(S) do
    begin
      C := S[I];
      case C of
        '"': SB.Append('\"');
        '\': SB.Append('\\');
        #0..#31: SB.Append('\u' + IntToHex(Ord(C), 4));
      else
        SB.Append(C);
      end;
    end;
    SB.Append('"');
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function AgentMessageChunk(const Text: string): string;
begin
  Result := '{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":' +
    JsonQuote(Text) + '}}';
end;

function SessionUpdateLine(const SessionId, UpdateJson: string): string;
begin
  Result := '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":' +
    JsonQuote(SessionId) + ',"update":' + UpdateJson + '}}';
end;

function NewInjectedAgentConfig(const Transport: IAcpTransport;
  const WorkDir, AuditDir: string): TAcpAgentConfig;
var
  Captured: IAcpTransport;
begin
  Result := TAcpAgentConfig.Default;
  Result.Executable := '';
  Result.Arguments := nil;
  Result.WorkingDirectory := WorkDir;
  Result.WorkspaceRoot := WorkDir;
  Result.AuditLogDir := AuditDir;
  Result.StartupTimeoutMs := 5000;
  Result.InitializeTimeoutMs := 5000;
  Result.RequestTimeoutMs := 5000;
  Result.PromptTimeoutMs := 10000;
  Result.SessionNewTimeoutMs := 5000;
  Result.ShutdownTimeoutMs := 2000;
  Captured := Transport;
  Result.TransportFactory :=
    function: IAcpTransport
    begin
      Result := Captured;
    end;
end;

{ Parse written line Index; caller frees. nil if not a JSON object. }
function ParseWritten(const Transport: IAcpByteStreamTransport;
  Index: Integer): TJSONObject;
var
  V: TJSONValue;
begin
  Result := nil;
  V := TJSONObject.ParseJSONValue(string(Transport.WrittenLine(Index)));
  if V is TJSONObject then
    Result := TJSONObject(V)
  else
    V.Free;
end;

function WrittenMethod(const Transport: IAcpByteStreamTransport; Index: Integer): string;
var
  Msg: TJSONObject;
begin
  Result := '';
  Msg := ParseWritten(Transport, Index);
  try
    if Assigned(Msg) then
      TryGetString(Msg, 'method', Result);
  finally
    Msg.Free;
  end;
end;

function WrittenParamString(const Transport: IAcpByteStreamTransport;
  Index: Integer; const Key: string): string;
var
  Msg, Params: TJSONObject;
begin
  Result := '';
  Msg := ParseWritten(Transport, Index);
  try
    if Assigned(Msg) and TryGetObject(Msg, 'params', Params) then
      TryGetString(Params, Key, Result);
  finally
    Msg.Free;
  end;
end;

function CountWrittenMethod(const Transport: IAcpByteStreamTransport;
  const Method: string): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to Transport.WrittenCount - 1 do
    if WrittenMethod(Transport, I) = Method then
      Inc(Result);
end;

function IndexOfWrittenMethod(const Transport: IAcpByteStreamTransport;
  const Method: string; Occurrence: Integer): Integer;
var
  I, Seen: Integer;
begin
  Result := -1;
  Seen := 0;
  for I := 0 to Transport.WrittenCount - 1 do
    if WrittenMethod(Transport, I) = Method then
    begin
      if Seen = Occurrence then
        Exit(I);
      Inc(Seen);
    end;
end;

{ TInProcessAgent }

constructor TInProcessAgent.Create(const Transport: IAcpByteStreamTransport);
begin
  inherited Create;
  FTransport := Transport;
  FLock := TCriticalSection.Create;
  FPromptUpdates := TList<string>.Create;
  FHeldConfigIds := TList<string>.Create;
  FTransport.SetOnLineSent(
    procedure(const ALine: UTF8String)
    begin
      HandleLine(ALine);
    end);
end;

destructor TInProcessAgent.Destroy;
begin
  if Assigned(FTransport) then
    FTransport.SetOnLineSent(nil);
  FTransport := nil;
  FPromptUpdates.Free;
  FHeldConfigIds.Free;
  FLock.Free;
  inherited;
end;

function TInProcessAgent.GetFlag(Index: Integer): Boolean;
begin
  FLock.Enter;
  try
    case Index of
      0: Result := FAdvertiseSessionClose;
      1: Result := FHoldPrompts;
      2: Result := FByteByByte;
    else
      Result := FUseCrLf;
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TInProcessAgent.SetFlag(Index: Integer; Value: Boolean);
begin
  FLock.Enter;
  try
    case Index of
      0: FAdvertiseSessionClose := Value;
      1: FHoldPrompts := Value;
      2: FByteByByte := Value;
    else
      FUseCrLf := Value;
    end;
  finally
    FLock.Leave;
  end;
end;

function TInProcessAgent.GetFixedSessionId: string;
begin
  FLock.Enter;
  try
    Result := FFixedSessionId;
  finally
    FLock.Leave;
  end;
end;

procedure TInProcessAgent.SetFixedSessionId(const Value: string);
begin
  FLock.Enter;
  try
    FFixedSessionId := Value;
  finally
    FLock.Leave;
  end;
end;

procedure TInProcessAgent.Emit(const Json: string);
var
  Bytes: TBytes;
  Plan: TArray<Integer>;
begin
  if UseCrLf then
    Bytes := TEncoding.UTF8.GetBytes(Json + #13#10)
  else
    Bytes := TEncoding.UTF8.GetBytes(Json + #10);
  if ByteByByte then
    Plan := SplitEvery(Length(Bytes), 1)
  else
    Plan := nil;
  FTransport.InjectBytes(Bytes, Plan);
end;

procedure TInProcessAgent.AddPromptUpdate(const UpdateJson: string);
begin
  FLock.Enter;
  try
    FPromptUpdates.Add(UpdateJson);
  finally
    FLock.Leave;
  end;
end;

procedure TInProcessAgent.SendSessionUpdate(const SessionId, UpdateJson: string);
begin
  Emit(SessionUpdateLine(SessionId, UpdateJson));
end;

procedure TInProcessAgent.Respond(const IdJson, ResultJson: string);
begin
  Emit('{"jsonrpc":"2.0","id":' + IdJson + ',"result":' + ResultJson + '}');
end;

procedure TInProcessAgent.RespondError(const IdJson: string; Code: Integer;
  const Msg: string);
begin
  Emit('{"jsonrpc":"2.0","id":' + IdJson + ',"error":{"code":' +
    IntToStr(Code) + ',"message":' + JsonQuote(Msg) + '}}');
end;

procedure TInProcessAgent.HandleLine(const ALine: UTF8String);
var
  V: TJSONValue;
  Msg, Params: TJSONObject;
  IdVal: TJSONValue;
  Method, IdJson, Sid, Caps: string;
  Updates: TArray<string>;
  I, N: Integer;
begin
  V := TJSONObject.ParseJSONValue(string(ALine));
  try
    if not (V is TJSONObject) then
      Exit;
    Msg := TJSONObject(V);
    { Responses from the client (no method) and notifications (no id, e.g.
      session/cancel) need no answer. }
    if not TryGetString(Msg, 'method', Method) then
      Exit;
    IdVal := Msg.FindValue('id');
    if (IdVal = nil) or (IdVal is TJSONNull) then
      Exit;
    IdJson := IdVal.ToJSON;
    if not TryGetObject(Msg, 'params', Params) then
      Params := nil;

    if Method = 'initialize' then
    begin
      if AdvertiseSessionClose then
        Caps := '{"loadSession":false,"sessionCapabilities":{"close":{}}}'
      else
        Caps := '{"loadSession":false}';
      Respond(IdJson, '{"protocolVersion":1,"agentCapabilities":' + Caps +
        ',"agentInfo":{"name":"inproc-test-agent","version":"0.0.1"},"authMethods":[]}');
    end
    else if Method = 'session/new' then
    begin
      FLock.Enter;
      try
        Inc(FSessionCounter);
        N := FSessionCounter;
        Sid := FFixedSessionId;
      finally
        FLock.Leave;
      end;
      if Sid = '' then
        Sid := 'sess-' + IntToStr(N);
      Respond(IdJson, '{"sessionId":' + JsonQuote(Sid) + '}');
    end
    else if Method = 'session/prompt' then
    begin
      if HoldPrompts then
        Exit;
      Sid := '';
      if Assigned(Params) then
        TryGetString(Params, 'sessionId', Sid);
      FLock.Enter;
      try
        Updates := FPromptUpdates.ToArray;
      finally
        FLock.Leave;
      end;
      for I := 0 to High(Updates) do
        SendSessionUpdate(Sid, Updates[I]);
      Respond(IdJson, '{"stopReason":"end_turn"}');
    end
    else if Method = 'session/set_config_option' then
    begin
      FLock.Enter;
      try
        if FHoldConfig then
        begin
          FHeldConfigIds.Add(IdJson);
          Exit;
        end;
      finally
        FLock.Leave;
      end;
      Respond(IdJson, '{"configOptions":[]}');
    end
    else if Method = 'session/close' then
      Respond(IdJson, '{}')
    else
      RespondError(IdJson, -32601, 'Method not found: ' + Method);
  finally
    V.Free;
  end;
end;

procedure TInProcessAgent.HoldConfig;
begin
  FLock.Enter;
  try
    FHoldConfig := True;
  finally
    FLock.Leave;
  end;
end;

function TInProcessAgent.HeldConfigCount: Integer;
begin
  FLock.Enter;
  try
    Result := FHeldConfigIds.Count;
  finally
    FLock.Leave;
  end;
end;

procedure TInProcessAgent.AnswerHeldConfigs(AsError: Boolean);
var
  Ids: TArray<string>;
  Id: string;
begin
  FLock.Enter;
  try
    Ids := FHeldConfigIds.ToArray;
    FHeldConfigIds.Clear;
  finally
    FLock.Leave;
  end;
  for Id in Ids do
    if AsError then
      RespondError(Id, -32000, 'deliberate config failure')
    else
      Respond(Id, '{"configOptions":[]}');
end;

{ TEventRecorder }

constructor TEventRecorder.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FTexts := TStringList.Create;
end;

destructor TEventRecorder.Destroy;
begin
  FTexts.Free;
  FLock.Free;
  inherited;
end;

procedure TEventRecorder.Attach(Session: TAcpSession);
begin
  Session.OnEvent :=
    procedure(const Event: TAcpEvent)
    begin
      Add(Event);
    end;
end;

procedure TEventRecorder.Add(const Event: TAcpEvent);
var
  S: string;
begin
  if Event is TAcpAgentMessageEvent then
    S := TAcpAgentMessageEvent(Event).Text
  else
    S := '<' + AcpEventKindToString(Event.Kind) + '>';
  FLock.Enter;
  try
    FTexts.Add(S);
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.Count: Integer;
begin
  FLock.Enter;
  try
    Result := FTexts.Count;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.Text(Index: Integer): string;
begin
  FLock.Enter;
  try
    Result := FTexts[Index];
  finally
    FLock.Leave;
  end;
end;

{ TAgentFixture }

constructor TAgentFixture.Create(const WorkDir, AuditDir: string);
begin
  inherited Create;
  Log := NewTestLogRecorder;
  Transport := NewByteStreamTransport;
  Script := TInProcessAgent.Create(Transport);
  Agent := TAcpAgent.Create(NewInjectedAgentConfig(Transport, WorkDir, AuditDir), Log);
end;

destructor TAgentFixture.Destroy;
begin
  try
    FreeAndNil(Agent);
  finally
    try
      FreeAndNil(Script);
    finally
      Transport := nil;
      Log := nil;
    end;
  end;
  inherited;
end;

procedure TAgentFixture.Start;
begin
  Agent.Start;
end;

procedure TAgentFixture.Finish;
begin
  { TAcpAgent.Destroy calls Stop, which joins the reader and writer
    threads, so every log line has been written once Free returns. }
  FreeAndNil(Agent);
  Log.CheckNoUnexpectedErrors('agent error log');
end;

end.
