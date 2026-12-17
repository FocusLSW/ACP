unit Acp.Tests.FakeAgentV2;

{
  Acp.Tests.FakeAgentV2 - client tests driven by scripted fake agents.

  Each scenario test starts Tests\FakeAgentV2.exe with a script from
  Tests\scenarios through the real TAcpAgent / TAcpSession stack (real
  process, real pipes, production framing) and checks:
    - the sequence of session events the client delivered,
    - the prompt result (stop reason, or the exception class),
    - the verdicts and marks the fake agent wrote to its JSONL transcript.

  The FA2-L* tests run the legacy Tests\FakeAgent.exe (--mode=...).
  The FA2-U* tests exercise Acp.Test.ScriptEngine in-process.

  Tests in SUITE_PENDING_FIX assert the behaviour expected after a product
  fix; they are expected to fail until the bug named in the test is fixed.

  Registration happens in the initialization section (see the contract of
  Acp.TestFramework). This unit has no public interface.

  Assumption: TestTempDir returns the same folder for every call made during
  one test (the agent's working folder and the transcript live there).
}

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON,
  System.Generics.Collections, System.IOUtils, Winapi.Windows,
  Acp.Types, Acp.Events, Acp.Errors, Acp.Protocol, Acp.Session,
  Acp.Test.ScriptEngine, Acp.TestFramework;

const
  PROMPT_TIMEOUT_MS = 20000;
  LARGE_PROMPT_TIMEOUT_MS = 60000;
  FAKE_AGENT_V2_EXE = 'FakeAgentV2.exe';
  FAKE_AGENT_EXE = 'FakeAgent.exe';

type
  TEventRecorder = class
  private
    FLock: TCriticalSection;
    FKinds: TStringList;
    FToolStatuses: TStringList;
    FText: TStringBuilder;
    FUsed: Int64;
    FSize: Int64;
    FPromptsSent: Integer;
    FDisconnected: Boolean;
    FStopReasonsIn: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    procedure HandleEvent(const Event: TAcpEvent);
    procedure HandleRaw(Direction: TAcpMessageDirection; const RawJson: string);
    procedure MarkDisconnected;
    function KindsCsv: string;
    function KindCount: Integer;
    function Text: string;
    function TextLength: Integer;
    function ToolStatusesCsv: string;
    function UsageUsed: Int64;
    function UsageSize: Int64;
    function PromptsSent: Integer;
    function Disconnected: Boolean;
    function StopReasonsReceived: Integer;
  end;

  { One fake agent process behind a started TAcpAgent. }
  TFakeRun = class
  private
    FAgent: TAcpAgent;
    FRec: TEventRecorder;
    FTranscript: string;
    FWorkDir: string;
    FStopped: Boolean;
  public
    constructor Create(const Exe: string; const Args: TArray<string>;
      const TranscriptPath: string);
    destructor Destroy; override;
    { Opens a session and routes its events into Rec. }
    function OpenSession: TAcpSession;
    procedure StopAgent;
    { Stops the agent (if needed) and returns the transcript lines. }
    function TranscriptLines: TArray<string>;
    property Agent: TAcpAgent read FAgent;
    property Rec: TEventRecorder read FRec;
  end;

  TPromptOutcome = record
    Completed: Boolean;
    StopReason: string;
    ErrorClass: string;
    ElapsedMs: Int64;
  end;

{ ---------------------------------------------------------------------- }
{ TEventRecorder                                                          }
{ ---------------------------------------------------------------------- }

function ToolStatusName(Status: TToolCallStatus): string;
begin
  case Status of
    tcsPending: Result := 'pending';
    tcsInProgress: Result := 'in_progress';
    tcsCompleted: Result := 'completed';
    tcsFailed: Result := 'failed';
    tcsCancelled: Result := 'cancelled';
  else
    Result := 'status_' + IntToStr(Ord(Status));
  end;
end;

constructor TEventRecorder.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FKinds := TStringList.Create;
  FToolStatuses := TStringList.Create;
  FText := TStringBuilder.Create;
  FUsed := -1;
  FSize := -1;
end;

destructor TEventRecorder.Destroy;
begin
  FText.Free;
  FToolStatuses.Free;
  FKinds.Free;
  FLock.Free;
  inherited;
end;

procedure TEventRecorder.HandleEvent(const Event: TAcpEvent);
begin
  { Runs on the client's reader thread. The event object is freed by the
    client after this call, so only copies are kept. }
  FLock.Enter;
  try
    FKinds.Add(AcpEventKindToString(Event.Kind));
    if (Event.Kind = aekAgentMessageChunk) and (Event is TAcpAgentMessageEvent) then
      FText.Append(TAcpAgentMessageEvent(Event).Text);
    if Event is TAcpToolCallEvent then
      FToolStatuses.Add(ToolStatusName(TAcpToolCallEvent(Event).Status));
    if Event is TAcpUsageUpdateEvent then
    begin
      FUsed := TAcpUsageUpdateEvent(Event).Used;
      FSize := TAcpUsageUpdateEvent(Event).Size;
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TEventRecorder.HandleRaw(Direction: TAcpMessageDirection; const RawJson: string);
begin
  if (Direction = mdClientToAgent) and (Pos('"session/prompt"',
    StringReplace(RawJson, '\/', '/', [rfReplaceAll])) > 0) then
  begin
    FLock.Enter;
    try
      Inc(FPromptsSent);
    finally
      FLock.Leave;
    end;
  end
  else if (Direction = mdAgentToClient) and (Pos('"stopReason"', RawJson) > 0) then
  begin
    { every line the reader received that carries a prompt answer, including
      duplicates and late answers the client then ignores }
    FLock.Enter;
    try
      Inc(FStopReasonsIn);
    finally
      FLock.Leave;
    end;
  end;
end;

procedure TEventRecorder.MarkDisconnected;
begin
  FLock.Enter;
  try
    FDisconnected := True;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.KindsCsv: string;
var
  I: Integer;
begin
  FLock.Enter;
  try
    Result := '';
    for I := 0 to FKinds.Count - 1 do
    begin
      if I > 0 then
        Result := Result + ',';
      Result := Result + FKinds[I];
    end;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.KindCount: Integer;
begin
  FLock.Enter;
  try
    Result := FKinds.Count;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.Text: string;
begin
  FLock.Enter;
  try
    Result := FText.ToString;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.TextLength: Integer;
begin
  FLock.Enter;
  try
    Result := FText.Length;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.ToolStatusesCsv: string;
var
  I: Integer;
begin
  FLock.Enter;
  try
    Result := '';
    for I := 0 to FToolStatuses.Count - 1 do
    begin
      if I > 0 then
        Result := Result + ',';
      Result := Result + FToolStatuses[I];
    end;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.UsageUsed: Int64;
begin
  FLock.Enter;
  try
    Result := FUsed;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.UsageSize: Int64;
begin
  FLock.Enter;
  try
    Result := FSize;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.PromptsSent: Integer;
begin
  FLock.Enter;
  try
    Result := FPromptsSent;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.StopReasonsReceived: Integer;
begin
  FLock.Enter;
  try
    Result := FStopReasonsIn;
  finally
    FLock.Leave;
  end;
end;

function TEventRecorder.Disconnected: Boolean;
begin
  FLock.Enter;
  try
    Result := FDisconnected;
  finally
    FLock.Leave;
  end;
end;

{ ---------------------------------------------------------------------- }
{ TFakeRun                                                                }
{ ---------------------------------------------------------------------- }

constructor TFakeRun.Create(const Exe: string; const Args: TArray<string>;
  const TranscriptPath: string);
var
  Config: TAcpAgentConfig;
  R: TEventRecorder;
begin
  inherited Create;
  FTranscript := TranscriptPath;
  FWorkDir := TestTempDir;
  FRec := TEventRecorder.Create;
  R := FRec;

  Config := TAcpAgentConfig.Default;
  Config.Executable := Exe;
  Config.Arguments := Args;
  Config.WorkingDirectory := FWorkDir;
  Config.WorkspaceRoot := FWorkDir;
  Config.AuditLogDir := '-';
  Config.StartupTimeoutMs := 10000;
  Config.InitializeTimeoutMs := 10000;
  Config.SessionNewTimeoutMs := 10000;
  Config.RequestTimeoutMs := 10000;
  Config.ShutdownTimeoutMs := 3000;

  FAgent := TAcpAgent.Create(Config);
  FAgent.OnRawMessage :=
    procedure(Direction: TAcpMessageDirection; const Timestamp: TDateTime;
      const RawJson: string)
    begin
      R.HandleRaw(Direction, RawJson);
    end;
  FAgent.OnDisconnected :=
    procedure
    begin
      R.MarkDisconnected;
    end;
  FAgent.Start;
end;

destructor TFakeRun.Destroy;
begin
  StopAgent;
  FAgent.Free;
  FRec.Free;
  inherited;
end;

function TFakeRun.OpenSession: TAcpSession;
var
  R: TEventRecorder;
begin
  R := FRec;
  Result := FAgent.NewSession(FWorkDir);
  Result.OnEvent :=
    procedure(const Event: TAcpEvent)
    begin
      R.HandleEvent(Event);
    end;
end;

procedure TFakeRun.StopAgent;
begin
  if FStopped or (FAgent = nil) then
    Exit;
  FStopped := True;
  try
    FAgent.Stop;
  except
    { a crashed agent may already be gone }
  end;
end;

function TFakeRun.TranscriptLines: TArray<string>;
var
  Deadline: UInt64;
  Stream: TFileStream;
  Bytes: TBytes;
  L: TStringList;
  I: Integer;
begin
  StopAgent;
  SetLength(Result, 0);
  if FTranscript = '' then
    Exit;
  { StopAgent has stopped (or killed) the fake agent. The file is opened
    deny-write, which fails while any process still holds a write handle, so
    a successful read sees the complete transcript; a sharing violation is
    retried for up to 3 s. }
  Deadline := GetTickCount64 + 3000;
  repeat
    try
      if FileExists(FTranscript) then
      begin
        Stream := TFileStream.Create(FTranscript, fmOpenRead or fmShareDenyWrite);
        try
          SetLength(Bytes, Stream.Size);
          if Length(Bytes) > 0 then
            Stream.ReadBuffer(Bytes[0], Length(Bytes));
        finally
          Stream.Free;
        end;
        L := TStringList.Create;
        try
          L.Text := TEncoding.UTF8.GetString(Bytes);
          SetLength(Result, L.Count);
          for I := 0 to L.Count - 1 do
            Result[I] := L[I];
        finally
          L.Free;
        end;
        Exit;
      end;
    except
      on EInOutError do
        ;
      on EFOpenError do
        ;
    end;
    Sleep(50);
  until GetTickCount64 >= Deadline;
end;

{ ---------------------------------------------------------------------- }
{ helpers                                                                 }
{ ---------------------------------------------------------------------- }

function FindTestExe(const Name: string): string;
begin
  Result := TPath.Combine(TestExeDir, Name);
  if FileExists(Result) then
    Exit;
  Result := TPath.Combine(TPath.Combine(TestExeDir, 'Tests'), Name);
  if FileExists(Result) then
    Exit;
  Skip(Name + ' not built');
end;

{ Returns Tests\<Sub> of the test data folder resolved by the runner
  (--data-dir, ACP_TEST_DATA or a search upwards from the executable; see
  Acp.TestFramework). A missing folder is a SKIP with a fixed prefix that the
  Windows validation kit recognises as a kit/setup problem. }
function FindTestDataDir(const Sub: string): string;
begin
  if TestDataDir = '' then
    Skip('test data not found: no Tests\scenarios above ' + TestExeDir +
      '; pass --data-dir=<repo>\Tests or set ACP_TEST_DATA');
  Result := TPath.Combine(TestDataDir, Sub);
  if not DirectoryExists(Result) then
    Skip('test data not found: ' + Result);
end;

function ScenarioPath(const Name: string): string;
begin
  Result := TPath.Combine(FindTestDataDir('scenarios'), Name + '.json');
  Check(FileExists(Result), 'scenario file exists: ' + Result);
end;

function TranscriptPath(const Name: string): string;
begin
  Result := TPath.Combine(TestTempDir, Name + '.transcript.jsonl');
end;

{ Starts FakeAgentV2 with a scenario. ExtraArgs are appended verbatim. }
function StartScenario(const Name: string; const ExtraArgs: array of string): TFakeRun;
var
  Args: TArray<string>;
  I: Integer;
  T: string;
begin
  T := TranscriptPath(Name);
  SetLength(Args, 2 + Length(ExtraArgs));
  Args[0] := '--script=' + ScenarioPath(Name);
  Args[1] := '--transcript=' + T;
  for I := 0 to High(ExtraArgs) do
    Args[2 + I] := ExtraArgs[I];
  Result := TFakeRun.Create(FindTestExe(FAKE_AGENT_V2_EXE), Args, T);
end;

function RunPrompt(Session: TAcpSession; const Text: string; TimeoutMs: Cardinal): TPromptOutcome;
var
  R: TAcpPromptResult;
  T0: UInt64;
begin
  Result.Completed := False;
  Result.StopReason := '';
  Result.ErrorClass := '';
  T0 := GetTickCount64;
  try
    R := Session.Prompt(Text, TimeoutMs);
    try
      Result.Completed := True;
      Result.StopReason := StopReasonToString(R.StopReason);
    finally
      R.Free;
    end;
  except
    on E: Exception do
      Result.ErrorClass := E.ClassName;
  end;
  Result.ElapsedMs := Int64(GetTickCount64 - T0);
end;

function OutcomeText(const O: TPromptOutcome): string;
begin
  if O.Completed then
    Result := 'completed: ' + O.StopReason
  else
    Result := 'raised ' + O.ErrorClass;
  Result := Result + ' after ' + IntToStr(O.ElapsedMs) + ' ms';
end;

procedure CheckStop(const Expected: string; const O: TPromptOutcome; const What: string);
begin
  Check(O.Completed, What + ' completes (' + OutcomeText(O) + ')');
  CheckEquals(Expected, O.StopReason, What + ' stop reason');
end;

{ ---- transcript ---- }

function ParseLine(const Line: string): TJSONObject;
var
  V: TJSONValue;
begin
  V := TJSONObject.ParseJSONValue(Line, True);
  if V is TJSONObject then
    Result := TJSONObject(V)
  else
  begin
    V.Free;
    Result := nil;
  end;
end;

function FieldStr(const Obj: TJSONObject; const Name: string): string;
var
  V: TJSONValue;
begin
  V := Obj.GetValue(Name);
  if (V is TJSONString) and not (V is TJSONNumber) then
    Result := TJSONString(V).Value
  else if V <> nil then
    Result := V.ToJSON
  else
    Result := '';
end;

{ True when a record with dir=Dir and Field=Value exists. }
function TranscriptHas(const Lines: TArray<string>; const Dir, Field, Value: string): Boolean;
var
  I: Integer;
  Obj: TJSONObject;
begin
  Result := False;
  for I := 0 to High(Lines) do
  begin
    Obj := ParseLine(Lines[I]);
    if Obj = nil then
      Continue;
    try
      if (FieldStr(Obj, 'dir') = Dir) and (FieldStr(Obj, Field) = Value) then
        Exit(True);
    finally
      Obj.Free;
    end;
  end;
end;

procedure CountVerdicts(const Lines: TArray<string>; const CheckName: string;
  out OkCount, FailCount: Integer);
var
  I: Integer;
  Obj: TJSONObject;
begin
  OkCount := 0;
  FailCount := 0;
  for I := 0 to High(Lines) do
  begin
    Obj := ParseLine(Lines[I]);
    if Obj = nil then
      Continue;
    try
      if (FieldStr(Obj, 'dir') = 'verdict') and
         ((CheckName = '') or (FieldStr(Obj, 'check') = CheckName)) then
      begin
        if FieldStr(Obj, 'ok') = 'true' then
          Inc(OkCount)
        else
          Inc(FailCount);
      end;
    finally
      Obj.Free;
    end;
  end;
end;

function TranscriptExitCode(const Lines: TArray<string>): Integer;
var
  I: Integer;
  Obj: TJSONObject;
begin
  Result := -1;
  for I := 0 to High(Lines) do
  begin
    Obj := ParseLine(Lines[I]);
    if Obj = nil then
      Continue;
    try
      if (FieldStr(Obj, 'dir') = 'info') and (FieldStr(Obj, 'event') = 'exit') then
        Result := StrToIntDef(FieldStr(Obj, 'code'), -1);
    finally
      Obj.Free;
    end;
  end;
end;

procedure CheckNoFailedVerdicts(const Lines: TArray<string>);
var
  OkCount, FailCount: Integer;
begin
  Check(Length(Lines) > 0, 'transcript was written');
  CountVerdicts(Lines, '', OkCount, FailCount);
  CheckEquals(0, FailCount, 'failed verdicts in the fake agent transcript');
end;

{ ---- fixtures ---- }

function LoadJsonFile(const Path: string): TJSONObject;
var
  V: TJSONValue;
begin
  V := TJSONObject.ParseJSONValue(TFile.ReadAllText(Path, TEncoding.UTF8), True);
  if not (V is TJSONObject) then
  begin
    V.Free;
    raise Exception.Create('not a JSON object: ' + Path);
  end;
  Result := TJSONObject(V);
end;

{ Expectation of a fixture: its event kinds (comma separated), the assertion
  its confidence allows and its pending bug.

  source.confidence limits what may be asserted (tools/fakeagent/README.md,
  "Fixtures"): high and medium fixtures assert the delivered event kinds
  (the kinds come from the sessionUpdate tag; field values of a medium
  fixture are illustrative and are never asserted), a low fixture is
  replay_only: only that the replay completes. A fixture that asks for a
  stronger assertion than its confidence allows is a test failure. }
procedure ReadFixtureExpectation(const Path: string;
  out KindsCsv, Confidence, AssertMode, PendingBug: string);
var
  Fx, Expect, Source: TJSONObject;
  Kinds: TJSONArray;
  I: Integer;
begin
  KindsCsv := '';
  Confidence := '';
  AssertMode := '';
  PendingBug := '';
  Fx := LoadJsonFile(Path);
  try
    Source := Fx.GetValue('source') as TJSONObject;
    Check(Source <> nil, 'fixture has a source block: ' + Path);
    if Source.GetValue('confidence') is TJSONString then
      Confidence := TJSONString(Source.GetValue('confidence')).Value;
    Check((Confidence = 'high') or (Confidence = 'medium') or (Confidence = 'low'),
      'fixture confidence is high, medium or low (got "' + Confidence + '"): ' + Path);
    Expect := Fx.GetValue('expect') as TJSONObject;
    Check(Expect <> nil, 'fixture has an expect block: ' + Path);
    if Expect.GetValue('assert') is TJSONString then
      AssertMode := TJSONString(Expect.GetValue('assert')).Value;
    Check((AssertMode = 'event_kinds') or (AssertMode = 'replay_only'),
      'fixture assert is event_kinds or replay_only (got "' + AssertMode + '"): ' + Path);
    Check((Confidence <> 'low') or (AssertMode = 'replay_only'),
      'a low-confidence fixture is replay_only, never a stronger assertion: ' + Path);
    Kinds := Expect.GetValue('event_kinds') as TJSONArray;
    Check(Kinds <> nil, 'fixture lists event_kinds: ' + Path);
    for I := 0 to Kinds.Count - 1 do
    begin
      if I > 0 then
        KindsCsv := KindsCsv + ',';
      KindsCsv := KindsCsv + TJSONString(Kinds.Items[I]).Value;
    end;
    if Expect.GetValue('pending_bug') is TJSONString then
      PendingBug := TJSONString(Expect.GetValue('pending_bug')).Value;
  finally
    Fx.Free;
  end;
end;

{ Replays every fixture whose pending flag matches WantPending through the
  fixture_replay scenario. event_kinds fixtures (confidence high or medium)
  must deliver exactly the listed event kinds; replay_only fixtures
  (confidence low) only have to complete. Field values are never compared. }
procedure ReplayFixtures(WantPending: Boolean);
var
  Root: string;
  Files: TArray<string>;
  F, Expected, Confidence, AssertMode, PendingBug: string;
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
  Count, Asserted: Integer;
begin
  Root := TPath.Combine(FindTestDataDir('fixtures'), 'agents');
  Files := TDirectory.GetFiles(Root, '*.json', TSearchOption.soAllDirectories);
  Check(Length(Files) > 0, 'fixture files found under ' + Root);
  Count := 0;
  Asserted := 0;
  for F in Files do
  begin
    ReadFixtureExpectation(F, Expected, Confidence, AssertMode, PendingBug);
    if (PendingBug <> '') <> WantPending then
      Continue;
    Inc(Count);
    { fixtures use ${WS} for the workspace folder }
    Run := StartScenario('fixture_replay',
      ['--var', 'FIXTURE=' + F, '--var', 'WS=' + TestTempDir]);
    try
      Session := Run.OpenSession;
      O := RunPrompt(Session, 'replay', PROMPT_TIMEOUT_MS);
      CheckStop('end_turn', O, 'replay of ' + F);
      if AssertMode = 'event_kinds' then
      begin
        Inc(Asserted);
        CheckEquals(Expected, Run.Rec.KindsCsv,
          'event kinds delivered for ' + F + ' (confidence ' + Confidence + ')');
      end;
    finally
      Run.Free;
    end;
  end;
  Check(Count > 0, 'at least one fixture replayed');
  Check(Asserted > 0, 'at least one fixture with an event_kinds assertion');
end;

{ ---------------------------------------------------------------------- }
{ FA2-U*: script engine, in-process                                       }
{ ---------------------------------------------------------------------- }

procedure Test_U01_SessionIds;
begin
  CheckEquals('sess_63cbe1e459320dd7', SessionIdFor(7, 1), 'seed 7, first session');
  CheckEquals('sess_044c3cd7f43c661c', SessionIdFor(7, 2), 'seed 7, second session');
  CheckEquals('sess_910a2dec89025cc1', SessionIdFor(1, 1), 'seed 1, first session');
end;

procedure Test_U02_CanonicalJson;
var
  Src, Expected: string;
  V: TJSONValue;
begin
  { U+4F60 is written as a character code so this file stays ASCII. }
  Src := '{"b":"/x","a":"' + Char($4F60) + '\n\u0001","n":[1,true,null]}';
  Expected := '{"b":"/x","a":"' + Char($4F60) + '\n\u0001","n":[1,true,null]}';
  V := TJSONObject.ParseJSONValue(Src, True);
  try
    Check(V <> nil, 'sample parses');
    CheckEquals(Expected, JsonCanonical(V), 'canonical text keeps order, / and non-ASCII');
    CheckEquals(Length(TEncoding.UTF8.GetBytes(Expected)),
      Length(JsonCanonicalBytes(V)), 'canonical bytes are UTF-8');
  finally
    V.Free;
  end;
end;

function SegText(const B: TBytes): string;
begin
  Result := TEncoding.UTF8.GetString(B);
end;

procedure Test_U03_PlanSegments;
var
  Msgs, Segs: TArray<TBytes>;
  Step: TJSONObject;
begin
  SetLength(Msgs, 2);
  Msgs[0] := TEncoding.UTF8.GetBytes('ab');
  Msgs[1] := TEncoding.UTF8.GetBytes('cd');

  Step := TJSONObject.ParseJSONValue('{"join":"sticky","split_at":[1,4]}') as TJSONObject;
  try
    Segs := ComputePlanSegments(Msgs, Step);
  finally
    Step.Free;
  end;
  CheckEquals(3, Length(Segs), 'sticky + split_at: segment count');
  CheckEquals('a', SegText(Segs[0]), 'segment 0');
  CheckEquals('b'#10'c', SegText(Segs[1]), 'segment 1');
  CheckEquals('d'#10, SegText(Segs[2]), 'segment 2');

  Step := TJSONObject.ParseJSONValue('{"split_at":[1]}') as TJSONObject;
  try
    Segs := ComputePlanSegments(Msgs, Step);
  finally
    Step.Free;
  end;
  CheckEquals(3, Length(Segs), 'separate + split_at: segment count');
  CheckEquals('a', SegText(Segs[0]), 'segment 0');
  CheckEquals('b'#10, SegText(Segs[1]), 'segment 1');
  CheckEquals('cd'#10, SegText(Segs[2]), 'segment 2');

  Step := TJSONObject.ParseJSONValue(
    '{"line_ending":"crlf","join":"sticky","chunk_size":4}') as TJSONObject;
  try
    Segs := ComputePlanSegments(Msgs, Step);
  finally
    Step.Free;
  end;
  CheckEquals(2, Length(Segs), 'crlf + chunk_size: segment count');
  CheckEquals('ab'#13#10, SegText(Segs[0]), 'segment 0');
  CheckEquals('cd'#13#10, SegText(Segs[1]), 'segment 1');
end;

procedure Test_U04_ScriptChecks;
var
  Script: TJSONObject;
  Raised: string;
begin
  Script := TJSONObject.ParseJSONValue(
    '{"version":1,"steps":[{"op":"spawn","program":"x"}]}') as TJSONObject;
  try
    Raised := '';
    try
      CheckScript(Script);
    except
      on E: Exception do
        Raised := E.ClassName;
    end;
    CheckEquals(EScriptNotImplemented.ClassName, Raised, 'spawn is reported as not implemented');
  finally
    Script.Free;
  end;

  Script := TJSONObject.ParseJSONValue(
    '{"version":1,"steps":[{"op":"no_such_op"}]}') as TJSONObject;
  try
    Raised := '';
    try
      CheckScript(Script);
    except
      on E: Exception do
        Raised := E.ClassName;
    end;
    CheckEquals(EScriptError.ClassName, Raised, 'unknown op is a script error');
  finally
    Script.Free;
  end;
end;

{ ---------------------------------------------------------------------- }
{ FA2-S*: scenarios through TAcpAgent / TAcpSession                       }
{ ---------------------------------------------------------------------- }

procedure Test_S01_NormalPrompt;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
  Lines: TArray<string>;
begin
  Run := StartScenario('normal_prompt', []);
  try
    Session := Run.OpenSession;
    CheckEquals('sess_910a2dec89025cc1', Session.SessionId, 'deterministic session id (seed 1)');
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt');
    CheckEquals('agent_message_chunk,tool_call,tool_call_update,plan,usage_update',
      Run.Rec.KindsCsv, 'event sequence');
    CheckEquals('Hello from FakeAgentV2', Run.Rec.Text, 'message text');
    CheckEquals('pending,completed', Run.Rec.ToolStatusesCsv, 'tool call statuses');
    CheckEquals(1200, Run.Rec.UsageUsed, 'usage used');
    CheckEquals(200000, Run.Rec.UsageSize, 'usage size');
    Lines := Run.TranscriptLines;
    Check(TranscriptHas(Lines, 'mark', 'label', 'turn_done'), 'fake agent reached turn_done');
    CheckNoFailedVerdicts(Lines);
  finally
    Run.Free;
  end;
end;

procedure Test_S02_FragmentedUtf8Sticky;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
  Lines: TArray<string>;
  Expected: string;
begin
  { U+4F60 U+597D U+FF0C U+4E16 U+754C }
  Expected := Char($4F60) + Char($597D) + Char($FF0C) + Char($4E16) + Char($754C);
  Run := StartScenario('fragmented_utf8_sticky', []);
  try
    Session := Run.OpenSession;
    CheckEquals('sess_63cbe1e459320dd7', Session.SessionId, 'deterministic session id (seed 7)');
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt answered in the same write as the update');
    CheckEquals('agent_message_chunk', Run.Rec.KindsCsv, 'event sequence');
    CheckEquals(Expected, Run.Rec.Text, 'text split inside UTF-8 sequences is decoded intact');
    Lines := Run.TranscriptLines;
    Check(TranscriptHas(Lines, 'mark', 'label', 'written'), 'fake agent wrote the planned segments');
    CheckNoFailedVerdicts(Lines);
  finally
    Run.Free;
  end;
end;

procedure Test_S03_OutOfOrderReplies;
var
  Run: TFakeRun;
  S1, S2: TAcpSession;
  OA, OB: TPromptOutcome;
  TA, TB: TThread;
  Rec: TEventRecorder;
  Lines: TArray<string>;
begin
  Run := StartScenario('out_of_order_replies', []);
  try
    S1 := Run.OpenSession;
    S2 := Run.OpenSession;
    Rec := Run.Rec;
    TA := TThread.CreateAnonymousThread(
      procedure
      begin
        OA := RunPrompt(S1, 'first', PROMPT_TIMEOUT_MS);
      end);
    TA.FreeOnTerminate := False;
    TB := nil;
    try
      TA.Start;
      { B must be the second request the agent holds }
      Check(WaitUntil(
        function: Boolean
        begin
          Result := Rec.PromptsSent >= 1;
        end, 5000), 'first prompt was sent');
      TB := TThread.CreateAnonymousThread(
        procedure
        begin
          OB := RunPrompt(S2, 'second', PROMPT_TIMEOUT_MS);
        end);
      TB.FreeOnTerminate := False;
      TB.Start;
      TB.WaitFor;
      TA.WaitFor;
    finally
      TB.Free;
      TA.Free;
    end;
    CheckStop('end_turn', OA, 'first prompt (answered last)');
    CheckStop('max_tokens', OB, 'second prompt (answered first)');
    Lines := Run.TranscriptLines;
    Check(TranscriptHas(Lines, 'mark', 'label', 'both_held'), 'both prompts were held');
    CheckNoFailedVerdicts(Lines);
  finally
    Run.Free;
  end;
end;

procedure Test_S04_DuplicateAndLateReply;
var
  Run: TFakeRun;
  Rec: TEventRecorder;
  Session: TAcpSession;
  O1, O2, O3: TPromptOutcome;
  Lines: TArray<string>;
begin
  Run := StartScenario('duplicate_and_late_reply', []);
  try
    Session := Run.OpenSession;
    O1 := RunPrompt(Session, 'one', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O1, 'first prompt');
    { the agent answers the second prompt after 1.5 s; give up after 0.5 s }
    O2 := RunPrompt(Session, 'two', 500);
    Check(not O2.Completed, 'second prompt times out (' + OutcomeText(O2) + ')');
    CheckEquals(EAcpTimeoutError.ClassName, O2.ErrorClass, 'second prompt error class');
    { Wait until the late answer has reached the client's reader: the first
      prompt is answered three times (one answer, two duplicates) and the
      second once, late. No cancel is sent on a prompt timeout, so no other
      prompt answer arrives in between. }
    Rec := Run.Rec;
    Check(WaitUntil(
      function: Boolean
      begin
        Result := Rec.StopReasonsReceived >= 4;
      end, 10000, 20),
      'late answer to the second prompt arrived (' +
      IntToStr(Rec.StopReasonsReceived) + ' prompt answers seen)');
    O3 := RunPrompt(Session, 'three', PROMPT_TIMEOUT_MS);
    CheckStop('max_tokens', O3,
      'third prompt gets its own answer, not the late answer to the second');
    Check(not Run.Rec.Disconnected, 'duplicate and late responses do not drop the connection');
    Lines := Run.TranscriptLines;
    Check(TranscriptHas(Lines, 'mark', 'label', 'late_reply_sent'), 'late reply was sent');
    CheckNoFailedVerdicts(Lines);
  finally
    Run.Free;
  end;
end;

procedure Test_S05_MalformedLines;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  Run := StartScenario('malformed_json_lines', []);
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt after malformed lines');
    CheckEquals('still alive', Run.Rec.Text, 'valid update after the malformed lines arrives');
    Check(not Run.Rec.Disconnected, 'malformed lines do not drop the connection');
    CheckNoFailedVerdicts(Run.TranscriptLines);
  finally
    Run.Free;
  end;
end;

procedure Test_S06_LargeMessage2MB;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  Run := StartScenario('large_message', []);
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', LARGE_PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt with a 2 MiB update');
    CheckEquals(2, Run.Rec.KindCount, 'two chunks delivered');
    CheckEquals(2097152 + 100000, Run.Rec.TextLength, 'text length (2 MiB ASCII + 100000 CJK)');
    CheckNoFailedVerdicts(Run.TranscriptLines);
  finally
    Run.Free;
  end;
end;

procedure RunCrashScenario(const Scenario, How: string);
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
  Rec: TEventRecorder;
  Lines: TArray<string>;
begin
  Run := StartScenario(Scenario, []);
  try
    Session := Run.OpenSession;
    Rec := Run.Rec;
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    Check(not O.Completed, 'prompt fails when the agent dies (' + OutcomeText(O) + ')');
    Check(O.ElapsedMs < 10000, 'failure is reported promptly (' + OutcomeText(O) + ')');
    CheckEquals('part 1part 2', Rec.Text, 'updates sent before the crash were delivered');
    Check(WaitUntil(
      function: Boolean
      begin
        Result := Rec.Disconnected;
      end, 5000), 'OnDisconnected fired');
    Lines := Run.TranscriptLines;
    Check(TranscriptHas(Lines, 'info', 'how', How), 'fake agent recorded crash how=' + How);
  finally
    Run.Free;
  end;
end;

procedure Test_S07_CrashTerminate;
begin
  RunCrashScenario('crash_mid_stream', 'terminate');
end;

procedure Test_S08_CrashAccessViolation;
begin
  RunCrashScenario('crash_mid_stream_av', 'access_violation');
end;

procedure Test_S09_StdErrFloodNoNewline;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  Run := StartScenario('stderr_flood_nonl', []);
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt after 1 MiB of stderr without newline');
    CheckEquals('after flood', Run.Rec.Text, 'update after the flood');
  finally
    Run.Free;
  end;
end;

procedure Test_S10_CancelHonored;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O1, O2: TPromptOutcome;
  T: TThread;
  Rec: TEventRecorder;
  Lines: TArray<string>;
begin
  Run := StartScenario('cancel_honored', []);
  try
    Session := Run.OpenSession;
    Rec := Run.Rec;
    T := TThread.CreateAnonymousThread(
      procedure
      begin
        O1 := RunPrompt(Session, 'long task', PROMPT_TIMEOUT_MS);
      end);
    T.FreeOnTerminate := False;
    try
      T.Start;
      Check(WaitUntil(
        function: Boolean
        begin
          Result := Rec.Text = 'working...';
        end, 10000), 'agent started streaming');
      Session.Cancel;
      T.WaitFor;
    finally
      T.Free;
    end;
    CheckStop('cancelled', O1, 'cancelled prompt');
    O2 := RunPrompt(Session, 'next', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O2, 'prompt after cancel');
    Lines := Run.TranscriptLines;
    Check(TranscriptHas(Lines, 'info', 'event', 'reply_suppressed'),
      'the scripted reply after the cancel answer was suppressed');
    CheckNoFailedVerdicts(Lines);
  finally
    Run.Free;
  end;
end;

procedure Test_S11_AgentRequestUnknownMethod;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
  Lines: TArray<string>;
  OkCount, FailCount: Integer;
begin
  Run := StartScenario('agent_request_unknown_method',
    ['--var', 'WS=' + StringReplace(TestTempDir, '\', '/', [rfReplaceAll])]);
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt');
    Lines := Run.TranscriptLines;
    CountVerdicts(Lines, 'expect_error', OkCount, FailCount);
    CheckEquals(1, OkCount, 'client answered the unsupported request with -32601');
    CheckEquals(0, FailCount, 'no failed expect_error verdicts');
    CheckNoFailedVerdicts(Lines);
  finally
    Run.Free;
  end;
end;

procedure Test_S12_FixtureReplay;
begin
  ReplayFixtures(False);
end;

procedure Test_S13_SelfTestOps;
var
  Run: TFakeRun;
  S1, S2: TAcpSession;
  O1, OA, OB, O4: TPromptOutcome;
  TA, TB: TThread;
  Rec: TEventRecorder;
  Lines: TArray<string>;
begin
  Run := StartScenario('selftest_ops', []);
  try
    S1 := Run.OpenSession;
    Rec := Run.Rec;
    O1 := RunPrompt(S1, 'one', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O1, 'first prompt');
    CheckEquals('looplooploopcrlf framedno newline yet', Rec.Text,
      'loop, CRLF framing in 7-byte chunks and a late line terminator');
    S2 := Run.OpenSession;
    TA := TThread.CreateAnonymousThread(
      procedure
      begin
        OA := RunPrompt(S1, 'a', PROMPT_TIMEOUT_MS);
      end);
    TB := TThread.CreateAnonymousThread(
      procedure
      begin
        OB := RunPrompt(S2, 'b', PROMPT_TIMEOUT_MS);
      end);
    TA.FreeOnTerminate := False;
    TB.FreeOnTerminate := False;
    try
      TA.Start;
      TB.Start;
      TA.WaitFor;
      TB.WaitFor;
    finally
      TA.Free;
      TB.Free;
    end;
    CheckStop('end_turn', OA, 'held prompt A');
    CheckStop('end_turn', OB, 'held prompt B');
    O4 := RunPrompt(S1, 'last', PROMPT_TIMEOUT_MS);
    CheckStop('refusal', O4, 'last prompt');
    Check(WaitUntil(
      function: Boolean
      begin
        Result := Rec.Disconnected;
      end, 5000), 'agent exited after the script');
    Lines := Run.TranscriptLines;
    CheckEquals(7, TranscriptExitCode(Lines), 'scripted exit code');
    CheckNoFailedVerdicts(Lines);
  finally
    Run.Free;
  end;
end;

{ ---------------------------------------------------------------------- }
{ FA2-L*: legacy FakeAgent.exe                                            }
{ ---------------------------------------------------------------------- }

procedure Test_L01_LegacyNormal;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  Run := TFakeRun.Create(FindTestExe(FAKE_AGENT_EXE), ['--mode=normal'], '');
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt');
    CheckEquals('agent_message_chunk,usage_update', Run.Rec.KindsCsv,
      'updates carry the session id from session/new');
    CheckEquals('ACP connection OK', Run.Rec.Text, 'message text');
    CheckEquals(110, Run.Rec.UsageUsed, 'usage_update.used');
    CheckEquals(200000, Run.Rec.UsageSize, 'usage_update.size');
  finally
    Run.Free;
  end;
end;

procedure Test_L02_LegacyDelay;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  Run := TFakeRun.Create(FindTestExe(FAKE_AGENT_EXE), ['--delay=300'], '');
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, '--delay still answers');
    Check(O.ElapsedMs >= 250, '--delay=300 delays the answer (' + OutcomeText(O) + ')');
  finally
    Run.Free;
  end;
end;

{ ---------------------------------------------------------------------- }
{ FA2-P*: expected to fail until the named bug is fixed                   }
{ ---------------------------------------------------------------------- }

procedure Test_P01_EarlyUpdateAfterSessionNew;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  { The agent sends available_commands_update in the same write as the
    session/new response. A fixed client keeps it until the session is
    registered and its event handler is attached. }
  Run := StartScenario('early_update_after_session_new', []);
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt');
    CheckEquals('available_commands_update,agent_message_chunk', Run.Rec.KindsCsv,
      'update sent right after session/new is delivered');
  finally
    Run.Free;
  end;
end;

procedure Test_P02_StdErrFloodLines;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  Run := StartScenario('stderr_flood', []);
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', 15000);
    CheckStop('end_turn', O, 'prompt after 20000 stderr lines');
    CheckEquals('after flood', Run.Rec.Text, 'update after the flood');
  finally
    Run.Free;
  end;
end;

procedure Test_P03_LargeMessage8MBTimeBound;
var
  Run: TFakeRun;
  Session: TAcpSession;
  O: TPromptOutcome;
begin
  Run := StartScenario('large_message_8mb', []);
  try
    Session := Run.OpenSession;
    O := RunPrompt(Session, 'hello', LARGE_PROMPT_TIMEOUT_MS);
    CheckStop('end_turn', O, 'prompt with an 8 MiB update');
    CheckEquals(8388608 + 10, Run.Rec.TextLength, 'text length');
    { the bound is a target for the fixed framing code, not a measured value }
    Check(O.ElapsedMs < 3000, '8 MiB line framed within 3 s (' + OutcomeText(O) + ')');
  finally
    Run.Free;
  end;
end;

procedure Test_P04_FixtureReplayPending;
begin
  ReplayFixtures(True);
end;

initialization
  RegisterTest('FA2-U01', 'ScriptEngine: deterministic session ids', SUITE_DEFAULT,
    Test_U01_SessionIds);
  RegisterTest('FA2-U02', 'ScriptEngine: canonical JSON serialisation', SUITE_DEFAULT,
    Test_U02_CanonicalJson);
  RegisterTest('FA2-U03', 'ScriptEngine: write_plan segmentation', SUITE_DEFAULT,
    Test_U03_PlanSegments);
  RegisterTest('FA2-U04', 'ScriptEngine: unsupported ops are rejected', SUITE_DEFAULT,
    Test_U04_ScriptChecks);

  RegisterTest('FA2-S01', 'FakeAgentV2 normal_prompt: events reach the session (BUG-09 regression)',
    SUITE_DEFAULT, Test_S01_NormalPrompt);
  RegisterTest('FA2-S02', 'FakeAgentV2 fragmented_utf8_sticky: production framing (BUG-32)',
    SUITE_DEFAULT, Test_S02_FragmentedUtf8Sticky);
  RegisterTest('FA2-S03', 'FakeAgentV2 out_of_order_replies', SUITE_DEFAULT,
    Test_S03_OutOfOrderReplies);
  RegisterTest('FA2-S04', 'FakeAgentV2 duplicate_and_late_reply: stray responses ignored (BUG-41)',
    SUITE_DEFAULT, Test_S04_DuplicateAndLateReply);
  RegisterTest('FA2-S05', 'FakeAgentV2 malformed_json_lines: connection survives (BUG-41)',
    SUITE_DEFAULT, Test_S05_MalformedLines);
  RegisterTest('FA2-S06', 'FakeAgentV2 large_message: 2 MiB update', SUITE_DEFAULT,
    Test_S06_LargeMessage2MB);
  RegisterTest('FA2-S07', 'FakeAgentV2 crash_mid_stream: terminate', SUITE_DEFAULT,
    Test_S07_CrashTerminate);
  RegisterTest('FA2-S08', 'FakeAgentV2 crash_mid_stream: access violation', SUITE_DEFAULT,
    Test_S08_CrashAccessViolation);
  RegisterTest('FA2-S09', 'FakeAgentV2 stderr_flood_nonl: 1 MiB stderr without newline',
    SUITE_DEFAULT, Test_S09_StdErrFloodNoNewline);
  RegisterTest('FA2-S10', 'FakeAgentV2 cancel_honored', SUITE_DEFAULT,
    Test_S10_CancelHonored);
  RegisterTest('FA2-S11', 'FakeAgentV2 agent request for an unsupported method gets -32601',
    SUITE_DEFAULT, Test_S11_AgentRequestUnknownMethod);
  RegisterTest('FA2-S12', 'FakeAgentV2 golden fixtures: event kinds', SUITE_DEFAULT,
    Test_S12_FixtureReplay);
  RegisterTest('FA2-S13', 'FakeAgentV2 selftest_ops: loop, CRLF, hold/release, exit code',
    SUITE_DEFAULT, Test_S13_SelfTestOps);

  RegisterTest('FA2-L01', 'Legacy FakeAgent: session id and usage_update shape (BUG-09, BUG-34)',
    SUITE_DEFAULT, Test_L01_LegacyNormal);
  RegisterTest('FA2-L02', 'Legacy FakeAgent: --delay sets a delay (BUG-34)', SUITE_DEFAULT,
    Test_L02_LegacyDelay);

  { Pending-fix tests: move each to SUITE_DEFAULT in the change that merges
    the fix for its bug, without changing its assertions. FA2-P01 uses the
    NewSession(Cwd) call and attaches OnEvent afterwards, as the clients in
    this repository do; a fix for BUG-18 must make it pass in that form. }
  RegisterTest('FA2-P01', 'BUG-18 update right after session/new is delivered',
    SUITE_PENDING_FIX, Test_P01_EarlyUpdateAfterSessionNew);
  RegisterTest('FA2-P02', 'BUG-17 stderr line flood does not stall the session',
    SUITE_PENDING_FIX, Test_P02_StdErrFloodLines);
  RegisterTest('FA2-P03', 'BUG-35 8 MiB line is framed within a time bound',
    SUITE_PENDING_FIX, Test_P03_LargeMessage8MBTimeBound);
  RegisterTest('FA2-P04', 'BUG-42 user_message_chunk fixture delivers its event kind',
    SUITE_PENDING_FIX, Test_P04_FixtureReplayPending);

end.
