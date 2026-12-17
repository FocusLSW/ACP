unit Acp.Tests.RunSummary;

{ Shutdown records of TAcpAgent (BUG-46): the audit run_summary counters,
  process_exit_ok, the exit record, and the difference between a normal
  Stop and an unexpected disconnect.

  RUN-01/02 use the injected byte-stream transport. The permission
  decisions come from a stub policy that decides by toolCallId, so these
  tests depend on no permission mode or path logic. RUN-03/04 start
  Tests\FakeAgent.exe and are skipped when it has not been built.

  Every agent uses the recording test logger (Acp.TestLogger); an exception
  swallowed on an agent thread fails the test. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.IOUtils, System.Generics.Collections, Acp.TestFramework, Acp.Types,
  Acp.Errors, Acp.JsonUtils, Acp.Permissions, Acp.Session,
  Acp.ByteStreamTransport, Acp.TestLogger, Acp.SessionTestHarness, Acp.Protocol;

type
  { Allows the tool call whose id is 'tc-allow', denies every other one. }
  TByToolCallIdPolicy = class(TInterfacedObject, IAcpPermissionPolicy)
  public
    function Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
  end;

  { Parsed audit log entries (event name + payload), in file order. }
  TAuditEntries = class
  private
    FEvents: TStringList;
    FPayloads: TObjectList<TJSONObject>;
  public
    constructor Create(const AuditPath: string);
    destructor Destroy; override;
    function Count(const EventName: string): Integer;
    { Payload of the last entry with this event name; nil if none. Owned by
      this object. }
    function Last(const EventName: string): TJSONObject;
  end;

function TByToolCallIdPolicy.Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
begin
  if Request.ToolCallId = 'tc-allow' then
    Result := TAcpPermissionDecision.CreateAllowed('opt-allow', 'test policy: allow')
  else
    Result := TAcpPermissionDecision.CreateDenied('opt-reject', 'test policy: deny');
end;

{ TAuditEntries }

constructor TAuditEntries.Create(const AuditPath: string);
var
  Lines: TArray<string>;
  Line, EventName: string;
  V: TJSONValue;
  Payload: TJSONObject;
begin
  inherited Create;
  FEvents := TStringList.Create;
  FPayloads := TObjectList<TJSONObject>.Create(True);
  Lines := TFile.ReadAllLines(AuditPath, TEncoding.UTF8);
  for Line in Lines do
  begin
    V := TJSONObject.ParseJSONValue(StringReplace(Line, #$FEFF, '', []));
    try
      if not (V is TJSONObject) then
        Continue;
      if not TryGetString(TJSONObject(V), 'event', EventName) then
        Continue;
      if TryGetObject(TJSONObject(V), 'payload', Payload) then
        FPayloads.Add(Payload.Clone as TJSONObject)
      else
        FPayloads.Add(TJSONObject.Create);
      FEvents.Add(EventName);
    finally
      V.Free;
    end;
  end;
end;

destructor TAuditEntries.Destroy;
begin
  FPayloads.Free;
  FEvents.Free;
  inherited;
end;

function TAuditEntries.Count(const EventName: string): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to FEvents.Count - 1 do
    if FEvents[I] = EventName then
      Inc(Result);
end;

function TAuditEntries.Last(const EventName: string): TJSONObject;
var
  I: Integer;
begin
  Result := nil;
  for I := FEvents.Count - 1 downto 0 do
    if FEvents[I] = EventName then
      Exit(FPayloads[I]);
end;

function PayloadInt(const Payload: TJSONObject; const Key: string): Int64;
begin
  Check(Assigned(Payload), 'payload present for ' + Key);
  Check(TryGetInt(Payload, Key, Result), Key + ' present and numeric');
end;

function PayloadJson(const Payload: TJSONObject; const Key: string): string;
var
  V: TJSONValue;
begin
  Check(Assigned(Payload), 'payload present for ' + Key);
  V := Payload.FindValue(Key);
  Check(Assigned(V), Key + ' present');
  Result := V.ToJSON;
end;

function WrittenContainsAll(const Transport: IAcpByteStreamTransport;
  const A, B: string): Boolean;
var
  I: Integer;
  S: string;
begin
  Result := False;
  for I := 0 to Transport.WrittenCount - 1 do
  begin
    S := string(Transport.WrittenLine(I));
    if (Pos(A, S) > 0) and (Pos(B, S) > 0) then
      Exit(True);
  end;
end;

function PermissionRequestLine(const RpcId, SessionId, ToolCallId: string): string;
begin
  Result := '{"jsonrpc":"2.0","id":' + JsonQuote(RpcId) +
    ',"method":"session/request_permission","params":{"sessionId":' +
    JsonQuote(SessionId) + ',"toolCall":{"toolCallId":' + JsonQuote(ToolCallId) +
    ',"title":"think","kind":"think"},"options":[' +
    '{"optionId":"opt-allow","name":"Allow","kind":"allow_once"},' +
    '{"optionId":"opt-reject","name":"Reject","kind":"reject_once"}]}}';
end;

{ ---------------------------------------------------------------------------
  Injected transport
  --------------------------------------------------------------------------- }

procedure Test_Run01_SummaryCountsAndCleanStop;
var
  F: TAgentFixture;
  Session: TAcpSession;
  AuditPath: string;
  Disconnects: Integer;
  Audit: TAuditEntries;
  Summary: TJSONObject;
begin
  Disconnects := 0;
  F := TAgentFixture.Create(TestTempDir, TestTempDir);
  try
    F.Agent.PermissionPolicy := TByToolCallIdPolicy.Create;
    F.Agent.OnDisconnected :=
      procedure
      begin
        TInterlocked.Increment(Disconnects);
      end;
    F.Start;
    Session := F.Agent.NewSession(TestTempDir);
    AuditPath := F.Agent.AuditLog.FilePath;

    F.Script.Emit(PermissionRequestLine('perm-a', Session.SessionId, 'tc-allow'));
    F.Script.Emit(PermissionRequestLine('perm-b', Session.SessionId, 'tc-deny'));
    Check(WaitUntil(
      function: Boolean
      begin
        Result := WrittenContainsAll(F.Transport, '"id":"perm-a"', '"result"') and
          WrittenContainsAll(F.Transport, '"id":"perm-b"', '"result"');
      end, 5000), 'both permission requests were answered');
    Check(WrittenContainsAll(F.Transport, '"id":"perm-a"', '"opt-allow"'),
      'perm-a answered with the allow option');
    Check(WrittenContainsAll(F.Transport, '"id":"perm-b"', '"opt-reject"'),
      'perm-b answered with the reject option');

    F.Agent.Stop;
    CheckEquals(0, TInterlocked.CompareExchange(Disconnects, 0, 0),
      'a normal Stop must not fire OnDisconnected');
    CheckEquals(Ord(aasStopped), Ord(F.Agent.GetState), 'state after Stop');
    FreeAndNil(F.Agent); { closes the audit file }
    F.Finish;
  finally
    F.Free;
  end;

  Audit := TAuditEntries.Create(AuditPath);
  try
    CheckEquals(0, Audit.Count('error'),
      'a normal Stop must not write an error (disconnect) record');
    CheckEquals(2, Audit.Count('permission_decision'), 'decision records');
    CheckEquals(1, Audit.Count('run_summary'), 'one run_summary');
    Summary := Audit.Last('run_summary');
    CheckEquals(1, PayloadInt(Summary, 'session_count'), 'session_count');
    CheckEquals(1, PayloadInt(Summary, 'allow_count'), 'allow_count');
    CheckEquals(1, PayloadInt(Summary, 'deny_count'), 'deny_count');
    CheckEquals(0, PayloadInt(Summary, 'error_count'), 'error_count');
    CheckEquals('null', PayloadJson(Summary, 'process_exit_ok'),
      'process_exit_ok is not applicable (null) with an injected transport');
  finally
    Audit.Free;
  end;
end;

procedure Test_Run02_TimeoutCancelAndErrorCounts;
var
  F: TAgentFixture;
  Session: TAcpSession;
  AuditPath: string;
  TimedOut: Boolean;
  R: TAcpPromptResult;
  Audit: TAuditEntries;
  Summary: TJSONObject;
begin
  F := TAgentFixture.Create(TestTempDir, TestTempDir);
  try
    F.Script.HoldPrompts := True;
    F.Start;
    Session := F.Agent.NewSession(TestTempDir);
    AuditPath := F.Agent.AuditLog.FilePath;

    TimedOut := False;
    try
      R := Session.Prompt('never answered', 300);
      R.Free;
    except
      on E: EAcpTimeoutError do
        TimedOut := True;
    end;
    Check(TimedOut, 'the held prompt must time out');
    Session.Cancel;

    F.Agent.Stop;
    FreeAndNil(F.Agent);
    F.Finish;
  finally
    F.Free;
  end;

  Audit := TAuditEntries.Create(AuditPath);
  try
    Summary := Audit.Last('run_summary');
    CheckEquals(1, PayloadInt(Summary, 'timeout_count'), 'timeout_count');
    CheckEquals(1, PayloadInt(Summary, 'cancel_count'), 'cancel_count');
    CheckEquals(Audit.Count('error'), PayloadInt(Summary, 'error_count'),
      'error_count equals the number of error records');
    CheckEquals(1, PayloadInt(Summary, 'error_count'),
      'the prompt timeout is the only error');
    CheckEquals(0, PayloadInt(Summary, 'allow_count'), 'allow_count');
    CheckEquals(0, PayloadInt(Summary, 'deny_count'), 'deny_count');
  finally
    Audit.Free;
  end;
end;

{ ---------------------------------------------------------------------------
  Real child process (Tests\FakeAgent.exe)
  --------------------------------------------------------------------------- }

function RequireFakeAgent: string;
begin
  Result := TestExeDir + 'FakeAgent.exe';
  if FileExists(Result) then
    Exit;
  Result := TestExeDir + 'Tests\FakeAgent.exe';
  if FileExists(Result) then
    Exit;
  Skip('FakeAgent.exe not built (looked in ' + TestExeDir + ' and ' +
    TestExeDir + 'Tests\)');
end;

function FakeAgentConfig(const Exe, Mode: string): TAcpAgentConfig;
begin
  Result := TAcpAgentConfig.Default;
  Result.Executable := Exe;
  Result.Arguments := ['--mode=' + Mode];
  Result.WorkingDirectory := TestTempDir;
  Result.WorkspaceRoot := TestTempDir;
  Result.AuditLogDir := TestTempDir;
  Result.StartupTimeoutMs := 10000;
  Result.InitializeTimeoutMs := 10000;
  Result.RequestTimeoutMs := 10000;
  Result.ShutdownTimeoutMs := 5000;
end;

procedure Test_Run03_CleanExitIsOk;
var
  Exe, AuditPath: string;
  Agent: TAcpAgent;
  Audit: TAuditEntries;
  Log: ITestLogRecorder;
begin
  Exe := RequireFakeAgent;
  Log := NewTestLogRecorder;
  Agent := TAcpAgent.Create(FakeAgentConfig(Exe, 'normal'), Log);
  try
    Agent.Start;
    AuditPath := Agent.AuditLog.FilePath;
    Agent.Stop;
  finally
    Agent.Free;
  end;
  Log.CheckNoUnexpectedErrors('agent error log');

  Audit := TAuditEntries.Create(AuditPath);
  try
    CheckEquals(0, PayloadInt(Audit.Last('exit'), 'exit_code'),
      'FakeAgent exits with 0 when its stdin is closed');
    CheckEquals('false', PayloadJson(Audit.Last('exit'), 'force_killed'), 'force_killed');
    CheckEquals('true', PayloadJson(Audit.Last('run_summary'), 'process_exit_ok'),
      'process_exit_ok after a clean exit');
    CheckEquals(0, Audit.Count('error'), 'no error record for a clean Stop');
  finally
    Audit.Free;
  end;
end;

procedure Test_Run04_CrashExitCodeIsRecorded;
var
  Exe, AuditPath: string;
  Agent: TAcpAgent;
  Raised: Boolean;
  Audit: TAuditEntries;
  Log: ITestLogRecorder;
begin
  Exe := RequireFakeAgent;
  Log := NewTestLogRecorder;
  Agent := TAcpAgent.Create(FakeAgentConfig(Exe, 'crash'), Log);
  try
    { --mode=crash exits with code 42 when it receives initialize. }
    Raised := False;
    try
      Agent.Start;
    except
      on E: EAcpError do
        Raised := True;
    end;
    Check(Raised, 'Start must fail when the agent exits during initialize');
    Check(Assigned(Agent.AuditLog), 'audit log created');
    AuditPath := Agent.AuditLog.FilePath;
    Agent.Stop;
  finally
    Agent.Free;
  end;
  { The crash is a disconnect (logged at llInfo), not a swallowed exception. }
  Log.CheckNoUnexpectedErrors('agent error log');

  Audit := TAuditEntries.Create(AuditPath);
  try
    CheckEquals(42, PayloadInt(Audit.Last('exit'), 'exit_code'),
      'the exit record carries the real exit code');
    CheckEquals('false', PayloadJson(Audit.Last('run_summary'), 'process_exit_ok'),
      'process_exit_ok must be false for exit code 42');
  finally
    Audit.Free;
  end;
end;

initialization
  RegisterTest('RUN-01', 'BUG-46 run_summary counts allow/deny; Stop is not a disconnect',
    SUITE_DEFAULT, Test_Run01_SummaryCountsAndCleanStop);
  RegisterTest('RUN-02', 'BUG-46 run_summary counts timeouts, cancels and errors',
    SUITE_DEFAULT, Test_Run02_TimeoutCancelAndErrorCounts);
  RegisterTest('RUN-03', 'BUG-46 clean FakeAgent exit: exit_code 0, process_exit_ok true',
    SUITE_DEFAULT, Test_Run03_CleanExitIsOk);
  RegisterTest('RUN-04', 'BUG-46 FakeAgent exit code 42 is recorded, process_exit_ok false',
    SUITE_DEFAULT, Test_Run04_CrashExitCodeIsRecorded);
end.
