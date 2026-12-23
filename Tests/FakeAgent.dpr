program FakeAgent;

{$APPTYPE CONSOLE}
{
  FakeAgent - A minimal ACP server for deterministic testing.
  Reads ND-JSON from stdin, writes ND-JSON to stdout.

  Options:
    --mode=<normal|permission|permission_file|permission_file_out|
            malformed|crash|no-response|stall-stdin|stderr-holder|sleep|
            stderr-late>
    --delay=<ms>               sleep before handling each request
    --response-timeout=<ms>    how long to wait for the client's answer to an
                               agent->client request (default 10000)

  Session updates carry the sessionId returned by session/new (BUG-09).
  usage_update carries the v1 fields used/size (BUG-34). After an
  agent->client request the agent waits for the response with the same id
  before it continues the turn; messages that arrive meanwhile are handled
  afterwards, in order.

  For scripted scenarios use FakeAgentV2.exe instead.
}

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.Generics.Collections,
  Winapi.Windows,
  Acp.JsonUtils;

const
  EOF_MARKER = #0'EOF';
  DEFAULT_USAGE_USED = 110;
  DEFAULT_USAGE_SIZE = 200000;

var
  GMode: string = 'normal';
  GDelay: Integer = 0;
  GResponseTimeoutMs: Cardinal = 10000;
  GStop: Boolean = False;
  GEof: Boolean = False;
  PermId: Int64 = 1000;
  GLines: TThreadedQueue<string>;
  GDeferred: TQueue<string>;
  GIssuedSessions: TStringList;
  GLastSessionId: string = '';

function ReadLine(out Line: string): Boolean;
var
  Buf: array[0..0] of Byte;
  BytesRead: DWORD;
  S: TBytes;
  OK: BOOL;
begin
  Result := False;
  Line := '';
  SetLength(S, 0);
  while True do
  begin
    OK := ReadFile(GetStdHandle(STD_INPUT_HANDLE), Buf[0], 1, BytesRead, nil);
    if (not OK) or (BytesRead = 0) then Exit;
    if Buf[0] = $0A then
    begin
      Line := TEncoding.UTF8.GetString(S);
      Result := True;
      Exit;
    end;
    if Buf[0] = $0D then Continue;
    SetLength(S, Length(S) + 1);
    S[Length(S) - 1] := Buf[0];
  end;
end;

procedure SendLine(const S: string);
var
  Bytes: TBytes;
  Written: DWORD;
begin
  Bytes := TEncoding.UTF8.GetBytes(S + #10);
  WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), Bytes[0], Length(Bytes), Written, nil);
end;

{ stderr-holder: start a grandchild that inherits the std handles and lives on
  after this process, so the client's stderr pipe does not break when this one
  exits. Its PID goes to stderr-holder.pid in the working directory. }
procedure StartStderrHolder;
var
  SI: TStartupInfo;
  PI: TProcessInformation;
  Cmd: string;
  F: TStringList;
begin
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  SI.dwFlags := STARTF_USESTDHANDLES;
  SI.hStdInput := 0;
  SI.hStdOutput := 0;
  SI.hStdError := GetStdHandle(STD_ERROR_HANDLE);
  Cmd := '"' + ParamStr(0) + '" --mode=sleep';
  UniqueString(Cmd);
  if not CreateProcess(nil, PChar(Cmd), nil, nil, True, CREATE_NO_WINDOW, nil,
    nil, SI, PI) then
    Halt(4);
  F := TStringList.Create;
  try
    F.Text := IntToStr(PI.dwProcessId);
    F.SaveToFile('stderr-holder.pid');
  finally
    F.Free;
  end;
  CloseHandle(PI.hThread);
  CloseHandle(PI.hProcess);
end;

procedure StartStdinReader;
begin
  TThread.CreateAnonymousThread(
    procedure
    var
      L: string;
    begin
      while ReadLine(L) do
      begin
        GLines.PushItem(L);
        { stall-stdin: after session/new, stop draining stdin, so that a large
          message blocks the client's write. Ends by itself after 2 minutes. }
        if (GMode = 'stall-stdin') and (Pos('session', L) > 0) and
           (Pos('new', L) > 0) then
        begin
          Sleep(120000);
          ExitProcess(3);
        end;
      end;
      GLines.PushItem(EOF_MARKER);
    end).Start;
end;

{ Returns True with the next stdin line, or False on timeout or end of input
  (GEof tells which). }
function PopLine(out Line: string; TimeoutMs: Cardinal): Boolean;
var
  Deadline: UInt64;
  Item: string;
begin
  Result := False;
  Line := '';
  if GEof then
    Exit;
  Deadline := GetTickCount64 + TimeoutMs;
  repeat
    if GLines.PopItem(Item) = wrSignaled then
    begin
      if Item = EOF_MARKER then
      begin
        GEof := True;
        Exit(False);
      end;
      Line := Item;
      Exit(True);
    end;
  until GetTickCount64 >= Deadline;
end;

{ Waits for the client's response to the agent->client request ReqId.
  Other lines that arrive meanwhile are kept in GDeferred. }
function WaitForResponse(ReqId: Int64): Boolean;
var
  Deadline, Now64: UInt64;
  Line: string;
  Msg: TJSONObject;
  IdVal: TJSONValue;
  Method: string;
  IsMatch: Boolean;
begin
  Result := False;
  Deadline := GetTickCount64 + GResponseTimeoutMs;
  while True do
  begin
    Now64 := GetTickCount64;
    if Now64 >= Deadline then
      Break;
    if not PopLine(Line, Cardinal(Deadline - Now64)) then
    begin
      if GEof then
        Exit(False);
      Continue;
    end;
    IsMatch := False;
    Msg := ParseJsonLenient(Line);
    if Assigned(Msg) then
    try
      IdVal := Msg.GetValue('id');
      IsMatch := (not TryGetString(Msg, 'method', Method)) and
        Assigned(IdVal) and (IdVal is TJSONNumber) and
        ((IdVal as TJSONNumber).AsInt64 = ReqId);
    finally
      Msg.Free;
    end;
    if IsMatch then
      Exit(True);
    GDeferred.Enqueue(Line);
  end;
  WriteLn(ErrOutput, 'FakeAgent: no response to request ' + IntToStr(ReqId) +
    ' within ' + IntToStr(GResponseTimeoutMs) + ' ms; continuing');
end;

function BuildInitializeResponse(const Id: Int64): string;
var
  Resp, R, Caps, PromptCaps, SessionCaps, AgentInfo: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    Resp.AddPair('id', TJSONNumber.Create(Id));
    R := TJSONObject.Create;
    R.AddPair('protocolVersion', TJSONNumber.Create(1));
    Caps := TJSONObject.Create;
    Caps.AddPair('loadSession', TJSONBool.Create(True));
    PromptCaps := TJSONObject.Create;
    PromptCaps.AddPair('image', TJSONBool.Create(True));
    PromptCaps.AddPair('embeddedContext', TJSONBool.Create(True));
    Caps.AddPair('promptCapabilities', PromptCaps);
    SessionCaps := TJSONObject.Create;
    SessionCaps.AddPair('close', TJSONObject.Create);
    SessionCaps.AddPair('list', TJSONObject.Create);
    SessionCaps.AddPair('resume', TJSONObject.Create);
    Caps.AddPair('sessionCapabilities', SessionCaps);
    R.AddPair('agentCapabilities', Caps);
    AgentInfo := TJSONObject.Create;
    AgentInfo.AddPair('name', 'FakeAgent');
    AgentInfo.AddPair('version', '1.0.0-test');
    R.AddPair('agentInfo', AgentInfo);
    R.AddPair('authMethods', TJSONArray.Create);
    Resp.AddPair('result', R);
    Exit(Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

function BuildSessionNewResponse(const Id: Int64; const SessionId: string): string;
var
  Resp, R: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    Resp.AddPair('id', TJSONNumber.Create(Id));
    R := TJSONObject.Create;
    R.AddPair('sessionId', SessionId);
    Resp.AddPair('result', R);
    Exit(Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

function BuildPromptResponse(const Id: Int64; const StopReason: string = 'end_turn'): string;
var
  Resp, R, Usage: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    Resp.AddPair('id', TJSONNumber.Create(Id));
    R := TJSONObject.Create;
    R.AddPair('stopReason', StopReason);
    Usage := TJSONObject.Create;
    Usage.AddPair('inputTokens', TJSONNumber.Create(100));
    Usage.AddPair('outputTokens', TJSONNumber.Create(10));
    Usage.AddPair('totalTokens', TJSONNumber.Create(110));
    R.AddPair('usage', Usage);
    Resp.AddPair('result', R);
    Exit(Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

function BuildSessionUpdate(const SessionId: string; const UpdateKind: string; const Text: string = ''): string;
var
  Msg, Params, Update, Content: TJSONObject;
begin
  Msg := TJSONObject.Create;
  try
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('method', 'session/update');
    Params := TJSONObject.Create;
    Params.AddPair('sessionId', SessionId);
    Update := TJSONObject.Create;
    Update.AddPair('sessionUpdate', UpdateKind);
    if Text <> '' then
    begin
      Update.AddPair('messageId', 'msg_fake');
      Content := TJSONObject.Create;
      Content.AddPair('type', 'text');
      Content.AddPair('text', Text);
      Update.AddPair('content', Content);
    end;
    Params.AddPair('update', Update);
    Msg.AddPair('params', Params);
    Exit(Msg.ToJSON);
  finally
    Msg.Free;
  end;
end;

{ ACP v1 usage_update: "used" and "size" are required (BUG-34). }
function BuildUsageUpdate(const SessionId: string; Used, Size: Int64): string;
var
  Msg, Params, Update: TJSONObject;
begin
  Msg := TJSONObject.Create;
  try
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('method', 'session/update');
    Params := TJSONObject.Create;
    Params.AddPair('sessionId', SessionId);
    Update := TJSONObject.Create;
    Update.AddPair('sessionUpdate', 'usage_update');
    Update.AddPair('used', TJSONNumber.Create(Used));
    Update.AddPair('size', TJSONNumber.Create(Size));
    Params.AddPair('update', Update);
    Msg.AddPair('params', Params);
    Exit(Msg.ToJSON);
  finally
    Msg.Free;
  end;
end;

{ The id of the session a prompt belongs to: the prompt's own sessionId when
  this agent issued it, otherwise the most recently issued one (BUG-09). }
function SessionIdForPrompt(const Msg: TJSONObject; PromptId: Int64): string;
var
  Params: TJSONObject;
  Requested: string;
begin
  Requested := '';
  if TryGetObject(Msg, 'params', Params) then
    TryGetString(Params, 'sessionId', Requested);
  if (Requested <> '') and (GIssuedSessions.IndexOf(Requested) >= 0) then
    Exit(Requested);
  if GLastSessionId <> '' then
    Exit(GLastSessionId);
  { prompt without any session/new: keep the old behaviour }
  Result := 'sess_fake_' + IntToStr(PromptId);
end;

function BuildPermissionRequest(const Id: Int64; const SessionId: string): string;
var
  Msg, Params, ToolCall: TJSONObject;
  Options: TJSONArray;
  Opt: TJSONObject;
begin
  Msg := TJSONObject.Create;
  try
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('id', TJSONNumber.Create(Id));
    Msg.AddPair('method', 'session/request_permission');
    Params := TJSONObject.Create;
    Params.AddPair('sessionId', SessionId);
    ToolCall := TJSONObject.Create;
    ToolCall.AddPair('toolCallId', 'call_fake_001');
    { Include kind/title so mode-based policies can make a real decision. }
    ToolCall.AddPair('name', 'bash');
    ToolCall.AddPair('title', 'Run compiler');
    ToolCall.AddPair('kind', 'execute');
    Params.AddPair('toolCall', ToolCall);
    Options := TJSONArray.Create;
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'allow-once');
    Opt.AddPair('name', 'Allow once');
    Opt.AddPair('kind', 'allow_once');
    Options.Add(Opt);
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'reject-once');
    Opt.AddPair('name', 'Reject');
    Opt.AddPair('kind', 'reject_once');
    Options.Add(Opt);
    Params.AddPair('options', Options);
    Msg.AddPair('params', Params);
    Exit(Msg.ToJSON);
  finally
    Msg.Free;
  end;
end;

{ Build a permission request for an edit tool with a file path argument.
  Mode: permission_file -> path inside workspace (should be allowed)
  Mode: permission_file_out -> path outside workspace (should be denied) }
function BuildFileEditPermissionRequest(const Id: Int64; const SessionId: string;
  const FilePath: string): string;
var
  Msg, Params, ToolCall, Arguments: TJSONObject;
  Options: TJSONArray;
  Opt: TJSONObject;
begin
  Msg := TJSONObject.Create;
  try
    Msg.AddPair('jsonrpc', '2.0');
    Msg.AddPair('id', TJSONNumber.Create(Id));
    Msg.AddPair('method', 'session/request_permission');
    Params := TJSONObject.Create;
    Params.AddPair('sessionId', SessionId);
    ToolCall := TJSONObject.Create;
    ToolCall.AddPair('toolCallId', 'call_edit_' + IntToStr(Id));
    ToolCall.AddPair('name', 'edit');
    ToolCall.AddPair('title', 'Edit file');
    ToolCall.AddPair('kind', 'edit');
    Arguments := TJSONObject.Create;
    Arguments.AddPair('filePath', FilePath);
    Arguments.AddPair('content', 'new content');
    ToolCall.AddPair('arguments', Arguments);
    Params.AddPair('toolCall', ToolCall);
    Options := TJSONArray.Create;
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'allow-once');
    Opt.AddPair('name', 'Allow once');
    Opt.AddPair('kind', 'allow_once');
    Options.Add(Opt);
    Opt := TJSONObject.Create;
    Opt.AddPair('optionId', 'reject-once');
    Opt.AddPair('name', 'Reject');
    Opt.AddPair('kind', 'reject_once');
    Options.Add(Opt);
    Params.AddPair('options', Options);
    Msg.AddPair('params', Params);
    Exit(Msg.ToJSON);
  finally
    Msg.Free;
  end;
end;

procedure StdErrText(const S: AnsiString);
var
  Written: DWORD;
begin
  WriteFile(GetStdHandle(STD_ERROR_HANDLE), S[1], Length(S), Written, nil);
end;

procedure ProcessMessage(const Line: string);
var
  Msg: TJSONObject;
  IdVal: TJSONValue;
  Id: Int64;
  Method, SessionId: string;
begin
  Msg := ParseJsonLenient(Line);
  if not Assigned(Msg) then Exit;
  try
    IdVal := Msg.FindValue('id');
    Id := -1;
    if Assigned(IdVal) and (IdVal is TJSONNumber) then
      Id := (IdVal as TJSONNumber).AsInt64;

    if not TryGetString(Msg, 'method', Method) then Exit;

    if GDelay > 0 then
      Sleep(GDelay);

    if Method = 'initialize' then
    begin
      if GMode = 'malformed' then
        SendLine('this is not valid JSON {{{')
      else if GMode = 'crash' then
        Halt(42)
      else
        SendLine(BuildInitializeResponse(Id));
    end
    else if Method = 'session/new' then
    begin
      if GMode <> 'no-response' then
      begin
        SessionId := 'sess_fake_' + IntToStr(Id);
        GIssuedSessions.Add(SessionId);
        GLastSessionId := SessionId;
        SendLine(BuildSessionNewResponse(Id, SessionId));
        if GMode = 'stderr-late' then
        begin
          { The test duplicates this handle to see when the client closes the
            read end. }
          var Info := TStringList.Create;
          try
            Info.Text := UIntToStr(GetStdHandle(STD_ERROR_HANDLE));
            Info.SaveToFile('stderr-late.handle');
          finally
            Info.Free;
          end;
          Sleep(300);
          StdErrText('hold me'#10);
        end;
      end;
    end
    else if Method = 'session/prompt' then
    begin
      SessionId := SessionIdForPrompt(Msg, Id);

      if GMode = 'permission' then
      begin
        PermId := PermId + 1;
        SendLine(BuildPermissionRequest(PermId, SessionId));
        WaitForResponse(PermId);
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'Hello from FakeAgent'));
        SendLine(BuildUsageUpdate(SessionId, DEFAULT_USAGE_USED, DEFAULT_USAGE_SIZE));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end
      else if GMode = 'permission_file' then
      begin
        PermId := PermId + 1;
        { Path inside the session cwd (which is the workspace root in tests) }
        SendLine(BuildFileEditPermissionRequest(PermId, SessionId, 'src/main.pas'));
        WaitForResponse(PermId);
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'Edited file'));
        SendLine(BuildUsageUpdate(SessionId, DEFAULT_USAGE_USED, DEFAULT_USAGE_SIZE));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end
      else if GMode = 'permission_file_out' then
      begin
        PermId := PermId + 1;
        { Path that resolves outside the workspace }
        SendLine(BuildFileEditPermissionRequest(PermId, SessionId, '..\..\..\Windows\System32\config.sys'));
        WaitForResponse(PermId);
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'Attempted edit'));
        SendLine(BuildUsageUpdate(SessionId, DEFAULT_USAGE_USED, DEFAULT_USAGE_SIZE));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end
      else if GMode = 'crash' then
        Halt(42)
      else if GMode <> 'no-response' then
      begin
        SendLine(BuildSessionUpdate(SessionId, 'agent_message_chunk', 'ACP connection OK'));
        SendLine(BuildUsageUpdate(SessionId, DEFAULT_USAGE_USED, DEFAULT_USAGE_SIZE));
        SendLine(BuildPromptResponse(Id, 'end_turn'));
      end;
    end;
  finally
    Msg.Free;
  end;
end;

var
  i: Integer;
  Arg: string;
  Line: string;

begin
  try
    for i := 1 to ParamCount do
    begin
      Arg := ParamStr(i);
      if Arg.StartsWith('--mode=') then
        GMode := Arg.Substring(7)
      else if Arg.StartsWith('--delay=') then
        GDelay := StrToIntDef(Arg.Substring(8), 0)
      else if Arg.StartsWith('--response-timeout=') then
        GResponseTimeoutMs := Cardinal(StrToIntDef(Arg.Substring(19), 10000));
    end;
    if GDelay < 0 then
      GDelay := 0;

    if GMode = 'sleep' then
    begin
      Sleep(60000);
      Halt(0);
    end;
    if GMode = 'stderr-holder' then
      StartStderrHolder;

    GLines := TThreadedQueue<string>.Create(4096, INFINITE, 100);
    GDeferred := TQueue<string>.Create;
    GIssuedSessions := TStringList.Create;
    GIssuedSessions.CaseSensitive := True;
    StartStdinReader;

    while not GStop do
    begin
      if GDeferred.Count > 0 then
        Line := GDeferred.Dequeue
      else if GEof then
        Break
      else if not PopLine(Line, 1000) then
        Continue;
      if Trim(Line) = '' then Continue;
      ProcessMessage(Line);
    end;
  except
    on E: Exception do
    begin
      WriteLn(ErrOutput, 'FakeAgent ERROR: ' + E.Message);
      ExitCode := 1;
    end;
  end;
  { The stdin reader thread may still be blocked in ReadFile. The queues are
    left to the OS on purpose. }
  ExitProcess(Cardinal(ExitCode));
end.
