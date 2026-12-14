unit Acp.TestFramework;

{ Minimal, dependency-free test runner for the ACP test programs.

  Results are three-state (PASS / FAIL / SKIP):
    - any failing Check* raises ETestFailure and the test is reported FAIL;
    - any other exception that escapes the test (including EInvalidPointer and
      EAccessViolation) is reported FAIL; nothing is swallowed;
    - a test that returns normally without a single Check* is reported FAIL
      ("no assertions");
    - Skip(Reason) raises ESkipTest and the test is reported SKIP; a skip
      without a reason is reported FAIL.

  Test units register their tests from their own initialization section via
  RegisterTest; the program calls RunRegisteredTests and uses the returned
  value as process exit code:
    0 = no FAIL (and, with --strict, no SKIP)
    1 = at least one FAIL
    2 = runner error (bad arguments, unknown test, child process not started,
        report not written)
  FAILs in the pending-fix suite are reported but do not change the exit code
  unless --strict is given.

  Command line:
    <program> [--suite=<name>[,<name>...]|all] [--run-one=<Id>] [--isolate]
              [--strict] [--junit=<path>] [--json=<path>] [--list]
              [--timeout-ms=<N>] [--data-dir=<path>]

  Test data (TestDataDir): the repository's Tests folder, which holds
  scenarios\ and fixtures\. It is taken from, in this order:
    1. --data-dir=<path>;
    2. the ACP_TEST_DATA environment variable;
    3. a search upwards from the executable's folder for the first
       <folder>\Tests that contains scenarios\.
  An explicit value (1 or 2) that does not exist is a runner error (exit 2).
  When nothing is found TestDataDir returns '' and tests that need the data
  call Skip. --isolate passes the resolved folder to every child.

  FastMM event logs under --isolate: FastMM4 (FullDebugMode) writes
  <exe>_MemoryManager_EventLog.txt next to the executable. After each child
  process ends the parent renames that file to
  <exe>.test-<Id>_MemoryManager_EventLog.txt and reports the test as FAIL,
  so every log written by a child belongs to exactly one test. Logs written
  by the parent itself or by other programs keep their own names.

  Check* may be called from a background thread; a failure there is recorded
  and the test is reported FAIL even if the exception is caught by the thread.
  Only the test thread should call Skip. }

interface

uses
  System.SysUtils;

type
  TTestProc = reference to procedure;
  ESkipTest = class(Exception);
  ETestFailure = class(Exception);

const
  SUITE_DEFAULT     = 'default';      // offline, deterministic, no privileges
  SUITE_PENDING_FIX = 'pending-fix';  // asserts post-fix behaviour; expected to FAIL today; non-blocking
  SUITE_FS_NTFS     = 'fs-ntfs';      // needs NTFS / links
  SUITE_STRESS      = 'stress';
  SUITE_SOAK        = 'soak';
  SUITE_REAL_AGENT  = 'real-agent';   // needs a real agent / network; never run by default

procedure RegisterTest(const Id, Name, Suite: string; const Proc: TTestProc);

// Every Check* increments the assertion counter; a failing check raises ETestFailure.
procedure Check(Condition: Boolean; const Msg: string);
procedure CheckEquals(const Expected, Actual: string; const Msg: string); overload;
procedure CheckEquals(Expected, Actual: Int64; const Msg: string); overload;
procedure Skip(const Reason: string);  // raises ESkipTest

function WaitUntil(const Condition: TFunc<Boolean>; DeadlineMs: Cardinal;
  PollMs: Cardinal = 5): Boolean;
function TestTempDir: string;   // fresh per test, removed after the test
function TestExeDir: string;    // folder of the running test executable
// Repository Tests folder (holds scenarios\ and fixtures\), with a trailing
// path delimiter; '' when it was not found. See the unit header.
function TestDataDir: string;

// Parses the command line, runs the selected tests, writes reports.
// Returns the process exit code (0 / 1 / 2).
function RunRegisteredTests: Integer;

implementation

uses
  System.Classes, System.SyncObjs, System.Generics.Collections, System.JSON,
  System.IOUtils, Winapi.Windows;

const
  EXIT_OK = 0;
  EXIT_FAIL = 1;
  EXIT_RUNNER_ERROR = 2;
  DEFAULT_TIMEOUT_MS = 60000;
  CHILD_GRACE_MS = 10000;
  ISOLATED_CHILD_ENV = 'ACP_TEST_ISOLATED_CHILD';
  DATA_DIR_ENV = 'ACP_TEST_DATA';
  DATA_MARKER_SUBDIR = 'scenarios';
  FASTMM_LOG_SUFFIX = '_MemoryManager_EventLog.txt';
  REPORT_SCHEMA = 'acp-test-report/1';
  SUITE_ALL = 'all';

type
  TTestResultKind = (trPass, trFail, trSkip);

  TRegisteredTest = class
  public
    Id: string;
    Name: string;
    Suite: string;
    Proc: TTestProc;
  end;

  TTestOutcome = record
    Id: string;
    Name: string;
    Suite: string;
    Kind: TTestResultKind;
    DurationMs: Int64;
    Assertions: Integer;
    Message: string;
  end;

  TRunnerOptions = record
    Suites: TArray<string>;
    SuiteGiven: Boolean;
    RunOne: string;
    Isolate: Boolean;
    StrictMode: Boolean;
    JUnitPath: string;
    JsonPath: string;
    ListOnly: Boolean;
    TimeoutMs: Cardinal;
    DataDir: string;
    ShowHelp: Boolean;
  end;

  TTestContext = record
    Active: Boolean;
    Assertions: Integer;
    TempDir: string;
    ThreadId: DWORD;
    AsyncFailure: string;
  end;

  { Aborts the whole run when a test runs longer than the timeout. Used only
    for in-process runs; --isolate children are supervised by the parent. }
  TRunWatchdog = class(TThread)
  private
    FLock: TCriticalSection;
    FWake: TEvent;
    FArmed: Boolean;
    FDeadline: UInt64;
    FTimeoutMs: Cardinal;
    FTest: TRegisteredTest;
  protected
    procedure Execute; override;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Arm(Test: TRegisteredTest; TimeoutMs: Cardinal);
    procedure Disarm;
    procedure Shutdown;
  end;

var
  GTests: TObjectList<TRegisteredTest> = nil;
  GRegistrationErrors: TStringList = nil;
  GContextLock: TCriticalSection = nil;
  GContext: TTestContext;
  GSelfTestSink: Integer = 0;

  { Run state, shared with the watchdog. }
  GRunOutcomes: TList<TTestOutcome> = nil;
  GRunOptions: TRunnerOptions;
  GRunStartedUtc: string = '';
  GRunQuiet: Boolean = False;
  { Resolved test data folder, without a trailing delimiter; '' = not found. }
  GDataDir: string = '';

{ ---------------------------------------------------------------------------
  Small helpers
  --------------------------------------------------------------------------- }

function ResultKindToString(Kind: TTestResultKind): string;
begin
  case Kind of
    trPass: Result := 'PASS';
    trSkip: Result := 'SKIP';
  else
    Result := 'FAIL';
  end;
end;

function TryParseResultKind(const S: string; out Kind: TTestResultKind): Boolean;
begin
  Result := True;
  if S = 'PASS' then
    Kind := trPass
  else if S = 'FAIL' then
    Kind := trFail
  else if S = 'SKIP' then
    Kind := trSkip
  else
  begin
    Kind := trFail;
    Result := False;
  end;
end;

function UtcNowString: string;
var
  ST: TSystemTime;
begin
  GetSystemTime(ST);
  Result := Format('%.4d-%.2d-%.2dT%.2d:%.2d:%.2d.%.3dZ',
    [ST.wYear, ST.wMonth, ST.wDay, ST.wHour, ST.wMinute, ST.wSecond,
     ST.wMilliseconds]);
end;

function MsToSecondsString(Ms: Int64): string;
begin
  if Ms < 0 then
    Ms := 0;
  Result := Format('%d.%.3d', [Ms div 1000, Ms mod 1000]);
end;

function OneLine(const S: string): string;
var
  i: Integer;
begin
  Result := S;
  for i := 1 to Length(Result) do
    if (Result[i] = #13) or (Result[i] = #10) or (Result[i] = #9) then
      Result[i] := ' ';
end;

function JsonEscape(const S: string): string;
var
  SB: TStringBuilder;
  i: Integer;
  C: Char;
begin
  SB := TStringBuilder.Create(Length(S) + 16);
  try
    for i := 1 to Length(S) do
    begin
      C := S[i];
      case C of
        '"': SB.Append('\"');
        '\': SB.Append('\\');
        #8: SB.Append('\b');
        #9: SB.Append('\t');
        #10: SB.Append('\n');
        #12: SB.Append('\f');
        #13: SB.Append('\r');
      else
        if Ord(C) < $20 then
          SB.Append('\u' + LowerCase(IntToHex(Ord(C), 4)))
        else
          SB.Append(C);
      end;
    end;
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function XmlEscape(const S: string): string;
var
  SB: TStringBuilder;
  i: Integer;
  C: Char;
begin
  SB := TStringBuilder.Create(Length(S) + 16);
  try
    for i := 1 to Length(S) do
    begin
      C := S[i];
      case C of
        '&': SB.Append('&amp;');
        '<': SB.Append('&lt;');
        '>': SB.Append('&gt;');
        '"': SB.Append('&quot;');
        '''': SB.Append('&apos;');
        #9: SB.Append('&#9;');
        #10: SB.Append('&#10;');
        #13: SB.Append('&#13;');
      else
        { Other control characters are not allowed in XML 1.0, not even as
          character references. }
        if (Ord(C) < $20) or (Ord(C) = $FFFE) or (Ord(C) = $FFFF) then
          SB.Append(Char($FFFD))
        else
          SB.Append(C);
      end;
    end;
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function ProgramName: string;
begin
  Result := ChangeFileExt(ExtractFileName(ParamStr(0)), '');
end;

function LongPathOf(const Path: string): string;
var
  Len: DWORD;
  Buf: string;
begin
  Result := Path;
  Len := GetLongPathName(PChar(Path), nil, 0);
  if Len = 0 then
    Exit;
  SetLength(Buf, Len);
  Len := GetLongPathName(PChar(Path), PChar(Buf), Len);
  if (Len = 0) or (Len >= DWORD(Length(Buf))) then
    Exit;
  SetLength(Buf, Len);
  Result := Buf;
end;

{ Deletes a directory tree. Reparse points (symbolic links, junctions) are
  removed as links and never followed, so a link that points outside the
  tree cannot cause anything outside the tree to be deleted. Returns '' on
  success, otherwise the first error. }
function DeleteTreeNoFollow(const Dir: string): string;
var
  FirstError: string;

  procedure NoteError(const What, Path: string);
  begin
    if FirstError = '' then
      FirstError := Format('%s failed for %s (GetLastError=%d)',
        [What, Path, GetLastError]);
  end;

  procedure DeleteContents(const Path: string);
  var
    SR: TSearchRec;
    Child: string;
    Attr: DWORD;
  begin
    if FindFirst(IncludeTrailingPathDelimiter(Path) + '*', faAnyFile, SR) = 0 then
    try
      repeat
        if (SR.Name = '.') or (SR.Name = '..') then
          Continue;
        Child := IncludeTrailingPathDelimiter(Path) + SR.Name;
        Attr := SR.FindData.dwFileAttributes;
        if (Attr and FILE_ATTRIBUTE_READONLY) <> 0 then
          SetFileAttributes(PChar(Child), Attr and not DWORD(FILE_ATTRIBUTE_READONLY));
        if (Attr and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
        begin
          if (Attr and FILE_ATTRIBUTE_REPARSE_POINT) = 0 then
            DeleteContents(Child);
          if not RemoveDirectory(PChar(Child)) then
            NoteError('RemoveDirectory', Child);
        end
        else
        begin
          if not Winapi.Windows.DeleteFile(PChar(Child)) then
            NoteError('DeleteFile', Child);
        end;
      until FindNext(SR) <> 0;
    finally
      System.SysUtils.FindClose(SR);
    end;
  end;

begin
  FirstError := '';
  try
    if (Dir <> '') and DirectoryExists(Dir) then
    begin
      DeleteContents(Dir);
      if not RemoveDirectory(PChar(Dir)) then
        NoteError('RemoveDirectory', Dir);
    end;
  except
    on E: Exception do
      if FirstError = '' then
        FirstError := E.ClassName + ': ' + E.Message;
  end;
  Result := FirstError;
end;

procedure WriteUtf8File(const Path, Content: string);
var
  Bytes: TBytes;
  Stream: TFileStream;
  Dir: string;
begin
  Dir := ExtractFileDir(Path);
  if (Dir <> '') and not DirectoryExists(Dir) then
    ForceDirectories(Dir);
  Bytes := TEncoding.UTF8.GetBytes(Content);  { no BOM }
  Stream := TFileStream.Create(Path, fmCreate);
  try
    if Length(Bytes) > 0 then
      Stream.WriteBuffer(Bytes[0], Length(Bytes));
  finally
    Stream.Free;
  end;
end;

function ReadUtf8File(const Path: string): string;
var
  Bytes: TBytes;
  Stream: TFileStream;
  Offset: Integer;
begin
  Stream := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Bytes, Stream.Size);
    if Length(Bytes) > 0 then
      Stream.ReadBuffer(Bytes[0], Length(Bytes));
  finally
    Stream.Free;
  end;
  Offset := 0;
  if (Length(Bytes) >= 3) and (Bytes[0] = $EF) and (Bytes[1] = $BB) and (Bytes[2] = $BF) then
    Offset := 3;
  Result := TEncoding.UTF8.GetString(Bytes, Offset, Length(Bytes) - Offset);
end;

{ ---------------------------------------------------------------------------
  Registration and assertions
  --------------------------------------------------------------------------- }

function IsKnownSuite(const Suite: string): Boolean;
begin
  Result := (Suite = SUITE_DEFAULT) or (Suite = SUITE_PENDING_FIX) or
    (Suite = SUITE_FS_NTFS) or (Suite = SUITE_STRESS) or
    (Suite = SUITE_SOAK) or (Suite = SUITE_REAL_AGENT);
end;

procedure EnsureGlobals;
begin
  if GTests = nil then
    GTests := TObjectList<TRegisteredTest>.Create(True);
  if GRegistrationErrors = nil then
    GRegistrationErrors := TStringList.Create;
  if GContextLock = nil then
    GContextLock := TCriticalSection.Create;
end;

procedure RegisterTest(const Id, Name, Suite: string; const Proc: TTestProc);
var
  T: TRegisteredTest;
  i: Integer;
begin
  EnsureGlobals;
  if Trim(Id) = '' then
  begin
    GRegistrationErrors.Add('Test "' + Name + '" registered with an empty Id');
    Exit;
  end;
  if not IsKnownSuite(Suite) then
  begin
    GRegistrationErrors.Add('Test ' + Id + ' registered with unknown suite "' + Suite + '"');
    Exit;
  end;
  if not Assigned(Proc) then
  begin
    GRegistrationErrors.Add('Test ' + Id + ' registered without a procedure');
    Exit;
  end;
  for i := 0 to GTests.Count - 1 do
    if SameText(GTests[i].Id, Id) then
    begin
      GRegistrationErrors.Add('Duplicate test Id ' + Id);
      Exit;
    end;
  T := TRegisteredTest.Create;
  T.Id := Id;
  T.Name := Name;
  T.Suite := Suite;
  T.Proc := Proc;
  GTests.Add(T);
end;

procedure Check(Condition: Boolean; const Msg: string);
var
  M: string;
begin
  TInterlocked.Increment(GContext.Assertions);
  if Condition then
    Exit;
  M := Msg;
  if M = '' then
    M := 'Check failed';
  if (GContextLock <> nil) and GContext.Active and
     (GetCurrentThreadId <> GContext.ThreadId) then
  begin
    GContextLock.Enter;
    try
      if GContext.AsyncFailure = '' then
        GContext.AsyncFailure := M;
    finally
      GContextLock.Leave;
    end;
  end;
  raise ETestFailure.Create(M);
end;

procedure CheckEquals(const Expected, Actual: string; const Msg: string);
begin
  Check(Expected = Actual,
    Format('%s: expected "%s", got "%s"', [Msg, Expected, Actual]));
end;

procedure CheckEquals(Expected, Actual: Int64; const Msg: string);
begin
  Check(Expected = Actual,
    Format('%s: expected %d, got %d', [Msg, Expected, Actual]));
end;

procedure Skip(const Reason: string);
begin
  raise ESkipTest.Create(Reason);
end;

function WaitUntil(const Condition: TFunc<Boolean>; DeadlineMs: Cardinal;
  PollMs: Cardinal): Boolean;
var
  StartTick: UInt64;
begin
  Result := False;
  if not Assigned(Condition) then
    Exit;
  if PollMs = 0 then
    PollMs := 1;
  StartTick := GetTickCount64;
  while True do
  begin
    if Condition() then
      Exit(True);
    if GetTickCount64 - StartTick >= DeadlineMs then
      Exit(Condition());
    Sleep(PollMs);
  end;
end;

function TestTempDir: string;
var
  G: TGUID;
  Dir: string;
begin
  EnsureGlobals;
  GContextLock.Enter;
  try
    if not GContext.Active then
      raise Exception.Create('TestTempDir called outside a running test');
    if GContext.TempDir = '' then
    begin
      if CreateGUID(G) <> S_OK then
        raise Exception.Create('CreateGUID failed');
      Dir := IncludeTrailingPathDelimiter(TPath.GetTempPath) + 'acp-test-' +
        Copy(GUIDToString(G), 2, 36);
      if not ForceDirectories(Dir) then
        raise Exception.CreateFmt('Cannot create test temp directory %s', [Dir]);
      { Expand 8.3 components so path comparisons in tests are not affected
        by the short form TEMP sometimes has. }
      GContext.TempDir := ExcludeTrailingPathDelimiter(LongPathOf(Dir));
    end;
    Result := GContext.TempDir;
  finally
    GContextLock.Leave;
  end;
end;

function TestExeDir: string;
begin
  Result := IncludeTrailingPathDelimiter(ExtractFilePath(ExpandFileName(ParamStr(0))));
end;

function TestDataDir: string;
begin
  if GDataDir = '' then
    Result := ''
  else
    Result := IncludeTrailingPathDelimiter(GDataDir);
end;

{ Walks up from StartDir and returns the first <folder>\Tests that contains a
  scenarios folder (without a trailing delimiter); '' when there is none. }
function FindDataDirFrom(const StartDir: string): string;
var
  Dir, Parent, Candidate: string;
  Level: Integer;
begin
  Result := '';
  Dir := ExcludeTrailingPathDelimiter(ExpandFileName(StartDir));
  Level := 0;
  while (Dir <> '') and (Level < 64) do
  begin
    Candidate := IncludeTrailingPathDelimiter(Dir) + 'Tests';
    if DirectoryExists(IncludeTrailingPathDelimiter(Candidate) + DATA_MARKER_SUBDIR) then
      Exit(Candidate);
    Parent := ExcludeTrailingPathDelimiter(ExtractFilePath(Dir));
    if (Parent = '') or SameText(Parent, Dir) then
      Break;
    Dir := Parent;
    Inc(Level);
  end;
end;

{ --data-dir, then ACP_TEST_DATA, then FindDataDirFrom(TestExeDir). Returns
  False (and sets Error) only when an explicit value does not exist. }
function ResolveDataDir(const Options: TRunnerOptions; out Dir, Error: string): Boolean;
var
  EnvValue: string;
begin
  Result := False;
  Dir := '';
  Error := '';
  if Options.DataDir <> '' then
  begin
    if not DirectoryExists(Options.DataDir) then
    begin
      Error := '--data-dir does not exist: ' + Options.DataDir;
      Exit;
    end;
    Dir := ExcludeTrailingPathDelimiter(Options.DataDir);
    Exit(True);
  end;
  EnvValue := Trim(System.SysUtils.GetEnvironmentVariable(DATA_DIR_ENV));
  if EnvValue <> '' then
  begin
    EnvValue := ExpandFileName(EnvValue);
    if not DirectoryExists(EnvValue) then
    begin
      Error := DATA_DIR_ENV + ' does not exist: ' + EnvValue;
      Exit;
    end;
    Dir := ExcludeTrailingPathDelimiter(EnvValue);
    Exit(True);
  end;
  Dir := FindDataDirFrom(TestExeDir);
  Result := True;
end;

{ FastMM4 names its event log after the executable: <exe without .exe> +
  FASTMM_LOG_SUFFIX. Id = '' gives that default name, otherwise the per-test
  name the parent of an --isolate run renames it to. }
function FastMMLogPathFor(const ExePath, Id: string): string;
begin
  Result := ChangeFileExt(ExpandFileName(ExePath), '');
  if Id <> '' then
    Result := Result + '.test-' + Id;
  Result := Result + FASTMM_LOG_SUFFIX;
end;

{ Moves the log at DefaultPath (if any) to TestPath. Returns True when there
  was a log; Error is set when it exists but could not be moved. }
function ClaimFastMMLog(const DefaultPath, TestPath: string; out Error: string): Boolean;
begin
  Error := '';
  Result := FileExists(DefaultPath);
  if not Result then
    Exit;
  if not MoveFileEx(PChar(DefaultPath), PChar(TestPath),
    MOVEFILE_REPLACE_EXISTING or MOVEFILE_COPY_ALLOWED) then
    Error := Format('cannot rename %s to %s (GetLastError=%d)',
      [ExtractFileName(DefaultPath), ExtractFileName(TestPath), GetLastError]);
end;

{ ---------------------------------------------------------------------------
  Executing one test
  --------------------------------------------------------------------------- }

function ExecuteTest(const T: TRegisteredTest): TTestOutcome;
var
  Saved: TTestContext;
  StartTick: UInt64;
  AsyncMsg, CleanupError, TempDir: string;
begin
  EnsureGlobals;
  Result.Id := T.Id;
  Result.Name := T.Name;
  Result.Suite := T.Suite;
  Result.Kind := trFail;
  Result.DurationMs := 0;
  Result.Assertions := 0;
  Result.Message := '';

  GContextLock.Enter;
  try
    Saved := GContext;
    GContext.Active := True;
    GContext.Assertions := 0;
    GContext.TempDir := '';
    GContext.ThreadId := GetCurrentThreadId;
    GContext.AsyncFailure := '';
  finally
    GContextLock.Leave;
  end;

  StartTick := GetTickCount64;
  try
    try
      T.Proc();
      Result.Kind := trPass;
    except
      on E: ESkipTest do
      begin
        if Trim(E.Message) = '' then
        begin
          Result.Kind := trFail;
          Result.Message := 'Skip called without a reason';
        end
        else
        begin
          Result.Kind := trSkip;
          Result.Message := E.Message;
        end;
      end;
      on E: ETestFailure do
      begin
        Result.Kind := trFail;
        Result.Message := E.Message;
      end;
      on E: Exception do
      begin
        Result.Kind := trFail;
        Result.Message := 'Unhandled exception ' + E.ClassName + ': ' + E.Message;
      end;
    else
      Result.Kind := trFail;
      Result.Message := 'Unhandled exception (object not derived from Exception)';
    end;
  finally
    Result.DurationMs := Int64(GetTickCount64 - StartTick);
    GContextLock.Enter;
    try
      Result.Assertions := GContext.Assertions;
      AsyncMsg := GContext.AsyncFailure;
      TempDir := GContext.TempDir;
      GContext := Saved;
    finally
      GContextLock.Leave;
    end;
  end;

  CleanupError := '';
  if TempDir <> '' then
    CleanupError := DeleteTreeNoFollow(TempDir);

  if (Result.Kind = trPass) and (Result.Assertions = 0) then
  begin
    Result.Kind := trFail;
    Result.Message := 'no assertions';
  end;
  if AsyncMsg <> '' then
  begin
    if Result.Kind <> trFail then
    begin
      Result.Kind := trFail;
      Result.Message := 'Check failed on a background thread: ' + AsyncMsg;
    end
    else if Pos(AsyncMsg, Result.Message) = 0 then
      Result.Message := Result.Message + ' | background thread: ' + AsyncMsg;
  end;
  if CleanupError <> '' then
  begin
    if Result.Kind = trFail then
      Result.Message := Result.Message + ' | temp dir cleanup: ' + CleanupError
    else
    begin
      Result.Kind := trFail;
      Result.Message := 'temp dir cleanup failed: ' + CleanupError;
    end;
  end;
end;

{ ---------------------------------------------------------------------------
  Reports
  --------------------------------------------------------------------------- }

function CountKind(const Outcomes: TArray<TTestOutcome>; Kind: TTestResultKind): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Outcomes) do
    if Outcomes[i].Kind = Kind then
      Inc(Result);
end;

function ComputeExitCode(const Outcomes: TArray<TTestOutcome>; StrictMode: Boolean): Integer;
var
  i: Integer;
begin
  Result := EXIT_OK;
  for i := 0 to High(Outcomes) do
  begin
    case Outcomes[i].Kind of
      trFail:
        if StrictMode or (Outcomes[i].Suite <> SUITE_PENDING_FIX) then
          Exit(EXIT_FAIL);
      trSkip:
        if StrictMode then
          Result := EXIT_FAIL;
    end;
  end;
end;

function BuildJsonReport(const Outcomes: TArray<TTestOutcome>;
  const StartedUtc, FinishedUtc: string): string;
var
  SB: TStringBuilder;
  i: Integer;
  O: TTestOutcome;
begin
  SB := TStringBuilder.Create;
  try
    SB.Append('{"schema":"').Append(REPORT_SCHEMA).Append('",');
    SB.Append('"program":"').Append(JsonEscape(ProgramName)).Append('",');
    SB.Append('"started_utc":"').Append(JsonEscape(StartedUtc)).Append('",');
    SB.Append('"finished_utc":"').Append(JsonEscape(FinishedUtc)).Append('",');
    SB.Append(sLineBreak);
    SB.Append(' "summary":{"pass":').Append(CountKind(Outcomes, trPass))
      .Append(',"fail":').Append(CountKind(Outcomes, trFail))
      .Append(',"skip":').Append(CountKind(Outcomes, trSkip)).Append('},');
    SB.Append(sLineBreak);
    SB.Append(' "tests":[');
    for i := 0 to High(Outcomes) do
    begin
      O := Outcomes[i];
      if i > 0 then
        SB.Append(',');
      SB.Append(sLineBreak);
      SB.Append('  {"id":"').Append(JsonEscape(O.Id)).Append('",');
      SB.Append('"name":"').Append(JsonEscape(O.Name)).Append('",');
      SB.Append('"suite":"').Append(JsonEscape(O.Suite)).Append('",');
      SB.Append('"result":"').Append(ResultKindToString(O.Kind)).Append('",');
      SB.Append('"duration_ms":').Append(O.DurationMs).Append(',');
      SB.Append('"assertions":').Append(O.Assertions).Append(',');
      SB.Append('"message":"').Append(JsonEscape(O.Message)).Append('"}');
    end;
    SB.Append(']}').Append(sLineBreak);
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function BuildJUnitReport(const Outcomes: TArray<TTestOutcome>): string;
var
  SB: TStringBuilder;
  Suites: TStringList;
  s, i, NTests, NFail, NSkip: Integer;
  TotalMs, SuiteMs: Int64;
  O: TTestOutcome;
begin
  SB := TStringBuilder.Create;
  Suites := TStringList.Create;
  try
    TotalMs := 0;
    for i := 0 to High(Outcomes) do
    begin
      Inc(TotalMs, Outcomes[i].DurationMs);
      if Suites.IndexOf(Outcomes[i].Suite) < 0 then
        Suites.Add(Outcomes[i].Suite);
    end;

    SB.Append('<?xml version="1.0" encoding="UTF-8"?>').Append(sLineBreak);
    SB.Append('<testsuites name="').Append(XmlEscape(ProgramName))
      .Append('" tests="').Append(Length(Outcomes))
      .Append('" failures="').Append(CountKind(Outcomes, trFail))
      .Append('" errors="0" skipped="').Append(CountKind(Outcomes, trSkip))
      .Append('" time="').Append(MsToSecondsString(TotalMs)).Append('">')
      .Append(sLineBreak);

    for s := 0 to Suites.Count - 1 do
    begin
      NTests := 0;
      NFail := 0;
      NSkip := 0;
      SuiteMs := 0;
      for i := 0 to High(Outcomes) do
        if Outcomes[i].Suite = Suites[s] then
        begin
          Inc(NTests);
          Inc(SuiteMs, Outcomes[i].DurationMs);
          if Outcomes[i].Kind = trFail then
            Inc(NFail)
          else if Outcomes[i].Kind = trSkip then
            Inc(NSkip);
        end;

      SB.Append('  <testsuite name="').Append(XmlEscape(Suites[s]))
        .Append('" tests="').Append(NTests)
        .Append('" failures="').Append(NFail)
        .Append('" errors="0" skipped="').Append(NSkip)
        .Append('" time="').Append(MsToSecondsString(SuiteMs)).Append('">')
        .Append(sLineBreak);

      for i := 0 to High(Outcomes) do
      begin
        O := Outcomes[i];
        if O.Suite <> Suites[s] then
          Continue;
        SB.Append('    <testcase classname="').Append(XmlEscape(O.Suite))
          .Append('" name="').Append(XmlEscape(O.Id + ' ' + O.Name))
          .Append('" time="').Append(MsToSecondsString(O.DurationMs)).Append('"');
        case O.Kind of
          trFail:
            SB.Append('>').Append(sLineBreak)
              .Append('      <failure message="').Append(XmlEscape(O.Message))
              .Append('"/>').Append(sLineBreak)
              .Append('    </testcase>').Append(sLineBreak);
          trSkip:
            SB.Append('>').Append(sLineBreak)
              .Append('      <skipped message="').Append(XmlEscape(O.Message))
              .Append('"/>').Append(sLineBreak)
              .Append('    </testcase>').Append(sLineBreak);
        else
          SB.Append('/>').Append(sLineBreak);
        end;
      end;
      SB.Append('  </testsuite>').Append(sLineBreak);
    end;
    SB.Append('</testsuites>').Append(sLineBreak);
    Result := SB.ToString;
  finally
    Suites.Free;
    SB.Free;
  end;
end;

{ Writes the requested reports. Returns '' on success, otherwise an error. }
function WriteReports(const Outcomes: TArray<TTestOutcome>;
  const Options: TRunnerOptions; const StartedUtc: string): string;
var
  FinishedUtc: string;
begin
  Result := '';
  FinishedUtc := UtcNowString;
  try
    if Options.JsonPath <> '' then
      WriteUtf8File(Options.JsonPath, BuildJsonReport(Outcomes, StartedUtc, FinishedUtc));
    if Options.JUnitPath <> '' then
      WriteUtf8File(Options.JUnitPath, BuildJUnitReport(Outcomes));
  except
    on E: Exception do
      Result := 'Cannot write report: ' + E.ClassName + ': ' + E.Message;
  end;
end;

procedure PrintOutcomeLine(const O: TTestOutcome);
begin
  Writeln(ResultKindToString(O.Kind), ' ', O.Id, ' ', O.DurationMs, 'ms ',
    OneLine(O.Message));
end;

{ ---------------------------------------------------------------------------
  Watchdog
  --------------------------------------------------------------------------- }

constructor TRunWatchdog.Create;
begin
  FLock := TCriticalSection.Create;
  FWake := TEvent.Create(nil, False, False, '');
  inherited Create(False);
  FreeOnTerminate := False;
end;

destructor TRunWatchdog.Destroy;
begin
  inherited;  { waits for Execute to return }
  FWake.Free;
  FLock.Free;
end;

procedure TRunWatchdog.Arm(Test: TRegisteredTest; TimeoutMs: Cardinal);
begin
  FLock.Enter;
  try
    FTest := Test;
    FTimeoutMs := TimeoutMs;
    FDeadline := GetTickCount64 + TimeoutMs;
    FArmed := TimeoutMs > 0;
  finally
    FLock.Leave;
  end;
  FWake.SetEvent;
end;

procedure TRunWatchdog.Disarm;
begin
  { If the watchdog has fired it holds FLock until the process exits, so the
    test thread blocks here and never reports a second result. }
  FLock.Enter;
  try
    FArmed := False;
    FTest := nil;
  finally
    FLock.Leave;
  end;
end;

procedure TRunWatchdog.Shutdown;
begin
  Terminate;
  FWake.SetEvent;
end;

procedure TRunWatchdog.Execute;
var
  O: TTestOutcome;
  ReportError: string;
  ExitCodeValue: Integer;
begin
  while not Terminated do
  begin
    FWake.WaitFor(50);
    if Terminated then
      Break;
    FLock.Enter;
    if FArmed and (FTest <> nil) and (GetTickCount64 >= FDeadline) then
    begin
      { Fire. Keep FLock held: the run is over. }
      O.Id := FTest.Id;
      O.Name := FTest.Name;
      O.Suite := FTest.Suite;
      O.Kind := trFail;
      O.DurationMs := FTimeoutMs;
      O.Assertions := GContext.Assertions;
      O.Message := Format('timed out after %d ms; run aborted (use --isolate to ' +
        'contain hangs)', [FTimeoutMs]);
      try
        GRunOutcomes.Add(O);
        if not GRunQuiet then
          PrintOutcomeLine(O);
        ReportError := WriteReports(GRunOutcomes.ToArray, GRunOptions, GRunStartedUtc);
        if ReportError <> '' then
          Writeln(ErrOutput, ReportError);
        ExitCodeValue := EXIT_FAIL;
        if not GRunQuiet then
          Writeln('Run aborted by timeout. Exit code: ', ExitCodeValue);
        Flush(Output);
        Flush(ErrOutput);
      except
        ExitCodeValue := EXIT_FAIL;
      end;
      ExitProcess(Cardinal(ExitCodeValue));
    end;
    FLock.Leave;
  end;
end;

{ ---------------------------------------------------------------------------
  Isolated execution (parent side)
  --------------------------------------------------------------------------- }

function QuoteArg(const S: string): string;
begin
  Result := '"' + S + '"';
end;

{ Called after an isolated child has ended: a FastMM event log it left behind
  is renamed after the test and makes the test FAIL. }
procedure AttachFastMMLog(const Id: string; var O: TTestOutcome);
var
  TestLog, Error, Note: string;
begin
  TestLog := FastMMLogPathFor(ParamStr(0), Id);
  if not ClaimFastMMLog(FastMMLogPathFor(ParamStr(0), ''), TestLog, Error) then
    Exit;
  if Error <> '' then
    Note := 'FastMM event log written while this test ran, but ' + Error
  else
    Note := 'FastMM event log written by this test''s process: ' + ExtractFileName(TestLog);
  if O.Message <> '' then
    O.Message := Note + ' | ' + O.Message
  else
    O.Message := Note;
  O.Kind := trFail;
end;

{ Reads the single-test report a child wrote. Returns '' on success. }
function ReadChildReport(const Path, ExpectedId: string; var O: TTestOutcome): string;
var
  Root: TJSONValue;
  Obj, TestObj: TJSONObject;
  Tests: TJSONValue;
  Arr: TJSONArray;
  V: TJSONValue;
  Kind: TTestResultKind;
begin
  Result := '';
  if not FileExists(Path) then
    Exit('child wrote no report');
  try
    Root := TJSONObject.ParseJSONValue(ReadUtf8File(Path));
  except
    on E: Exception do
      Exit('child report unreadable: ' + E.Message);
  end;
  if Root = nil then
    Exit('child report is not valid JSON');
  try
    if not (Root is TJSONObject) then
      Exit('child report is not a JSON object');
    Obj := TJSONObject(Root);
    V := Obj.GetValue('schema');
    if (V = nil) or (V.Value <> REPORT_SCHEMA) then
      Exit('child report has an unexpected schema');
    Tests := Obj.GetValue('tests');
    if (Tests = nil) or not (Tests is TJSONArray) then
      Exit('child report has no tests array');
    Arr := TJSONArray(Tests);
    if Arr.Count <> 1 then
      Exit(Format('child report has %d tests, expected 1', [Arr.Count]));
    if not (Arr.Items[0] is TJSONObject) then
      Exit('child report test entry is not an object');
    TestObj := TJSONObject(Arr.Items[0]);

    V := TestObj.GetValue('id');
    if (V = nil) or not SameText(V.Value, ExpectedId) then
      Exit('child report is for a different test');
    V := TestObj.GetValue('result');
    if (V = nil) or not TryParseResultKind(V.Value, Kind) then
      Exit('child report has an invalid result');
    O.Kind := Kind;
    V := TestObj.GetValue('duration_ms');
    if (V <> nil) and (V is TJSONNumber) then
      O.DurationMs := TJSONNumber(V).AsInt64;
    V := TestObj.GetValue('assertions');
    if (V <> nil) and (V is TJSONNumber) then
      O.Assertions := TJSONNumber(V).AsInt;
    V := TestObj.GetValue('message');
    if V <> nil then
      O.Message := V.Value;
  finally
    Root.Free;
  end;
end;

procedure MakeInheritable(H: THandle);
begin
  if (H <> 0) and (H <> INVALID_HANDLE_VALUE) then
    SetHandleInformation(H, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT);
end;

{ Runs one test in a child process. Returns False (and sets RunnerError) only
  when the child could not be started; every other problem is a FAIL. }
function RunIsolated(const T: TRegisteredTest; const Options: TRunnerOptions;
  out O: TTestOutcome; out RunnerError: string): Boolean;
var
  G: TGUID;
  JsonPath, CmdLine, ReadError: string;
  SI: TStartupInfo;
  PI: TProcessInformation;
  WaitMs, WaitResult, ChildExit: DWORD;
  StartTick: UInt64;
  HIn, HOut, HErr: THandle;
begin
  Result := True;
  RunnerError := '';
  O.Id := T.Id;
  O.Name := T.Name;
  O.Suite := T.Suite;
  O.Kind := trFail;
  O.DurationMs := 0;
  O.Assertions := 0;
  O.Message := '';

  if CreateGUID(G) <> S_OK then
  begin
    RunnerError := 'CreateGUID failed';
    Exit(False);
  end;
  JsonPath := IncludeTrailingPathDelimiter(TPath.GetTempPath) + 'acp-test-child-' +
    Copy(GUIDToString(G), 2, 36) + '.json';

  CmdLine := QuoteArg(ExpandFileName(ParamStr(0))) +
    ' --run-one=' + T.Id +
    ' ' + QuoteArg('--json=' + JsonPath) +
    ' --timeout-ms=' + IntToStr(Options.TimeoutMs);
  { '\.' keeps a trailing backslash away from the closing quote. }
  if GDataDir <> '' then
    CmdLine := CmdLine + ' ' + QuoteArg('--data-dir=' +
      IncludeTrailingPathDelimiter(GDataDir) + '.');
  UniqueString(CmdLine);

  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  HIn := GetStdHandle(STD_INPUT_HANDLE);
  HOut := GetStdHandle(STD_OUTPUT_HANDLE);
  HErr := GetStdHandle(STD_ERROR_HANDLE);
  if (HOut <> 0) and (HOut <> INVALID_HANDLE_VALUE) and
     (HErr <> 0) and (HErr <> INVALID_HANDLE_VALUE) then
  begin
    MakeInheritable(HIn);
    MakeInheritable(HOut);
    MakeInheritable(HErr);
    SI.dwFlags := STARTF_USESTDHANDLES;
    SI.hStdInput := HIn;
    SI.hStdOutput := HOut;
    SI.hStdError := HErr;
  end;
  FillChar(PI, SizeOf(PI), 0);

  Flush(Output);
  StartTick := GetTickCount64;
  if not CreateProcess(nil, PChar(CmdLine), nil, nil, True, 0, nil, nil, SI, PI) then
  begin
    RunnerError := Format('Cannot start child process for %s (GetLastError=%d)',
      [T.Id, GetLastError]);
    Exit(False);
  end;
  try
    CloseHandle(PI.hThread);
    if Options.TimeoutMs = 0 then
      WaitMs := INFINITE
    else
      WaitMs := Options.TimeoutMs + CHILD_GRACE_MS;
    WaitResult := WaitForSingleObject(PI.hProcess, WaitMs);
    O.DurationMs := Int64(GetTickCount64 - StartTick);
    if WaitResult <> WAIT_OBJECT_0 then
    begin
      TerminateProcess(PI.hProcess, 3);
      WaitForSingleObject(PI.hProcess, 10000);
      O.Kind := trFail;
      O.Message := Format('child process did not finish within %d ms and was terminated',
        [WaitMs]);
      if FileExists(JsonPath) then
        System.SysUtils.DeleteFile(JsonPath);
      AttachFastMMLog(T.Id, O);
      Exit;
    end;
    ChildExit := 0;
    if not GetExitCodeProcess(PI.hProcess, ChildExit) then
      ChildExit := $FFFFFFFF;
  finally
    CloseHandle(PI.hProcess);
  end;

  try
    ReadError := ReadChildReport(JsonPath, T.Id, O);
  finally
    if FileExists(JsonPath) then
      System.SysUtils.DeleteFile(JsonPath);
  end;

  if ReadError <> '' then
  begin
    O.Kind := trFail;
    O.Message := Format('%s; child exit code %d ($%x)', [ReadError, ChildExit, ChildExit]);
  end
  else if (ChildExit <> 0) and (ChildExit <> 1) then
  begin
    O.Message := Format('child exited abnormally with code %d ($%x); reported %s: %s',
      [ChildExit, ChildExit, ResultKindToString(O.Kind), O.Message]);
    O.Kind := trFail;
  end
  else if (ChildExit = 1) and (O.Kind <> trFail) then
  begin
    O.Message := Format('child exit code 1 contradicts reported %s: %s',
      [ResultKindToString(O.Kind), O.Message]);
    O.Kind := trFail;
  end;
  AttachFastMMLog(T.Id, O);
end;

{ ---------------------------------------------------------------------------
  Command line
  --------------------------------------------------------------------------- }

function TryArgValue(const Arg, Prefix: string; out Value: string): Boolean;
begin
  Result := Copy(Arg, 1, Length(Prefix)) = Prefix;
  if Result then
    Value := Copy(Arg, Length(Prefix) + 1, MaxInt)
  else
    Value := '';
end;

function SplitSuites(const S: string): TArray<string>;
var
  Parts: TStringList;
  i: Integer;
  Item: string;
begin
  SetLength(Result, 0);
  Parts := TStringList.Create;
  try
    Parts.StrictDelimiter := True;
    Parts.Delimiter := ',';
    Parts.DelimitedText := S;
    for i := 0 to Parts.Count - 1 do
    begin
      Item := Trim(Parts[i]);
      if Item <> '' then
      begin
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)] := Item;
      end;
    end;
  finally
    Parts.Free;
  end;
end;

procedure PrintUsage;
begin
  Writeln('Usage: ', ProgramName, ' [--suite=<name>[,<name>...]|all] [--run-one=<Id>] [--isolate]');
  Writeln('       [--strict] [--junit=<path>] [--json=<path>] [--list] [--timeout-ms=<N>]');
  Writeln('       [--data-dir=<path>]   (test data folder; default: ', DATA_DIR_ENV,
    ' or the nearest <folder>\Tests\scenarios above the executable)');
  Writeln('Suites: ', SUITE_DEFAULT, ', ', SUITE_PENDING_FIX, ', ', SUITE_FS_NTFS, ', ',
    SUITE_STRESS, ', ', SUITE_SOAK, ', ', SUITE_REAL_AGENT, ', ', SUITE_ALL,
    ' (all excludes ', SUITE_REAL_AGENT, ')');
  Writeln('Exit codes: 0 = no FAIL, 1 = at least one FAIL (or SKIP with --strict), 2 = runner error');
end;

function ParseOptions(out Options: TRunnerOptions; out Error: string): Boolean;
var
  i, j: Integer;
  A, V: string;
  N: Int64;
begin
  Result := False;
  Error := '';
  SetLength(Options.Suites, 0);
  Options.SuiteGiven := False;
  Options.RunOne := '';
  Options.Isolate := False;
  Options.StrictMode := False;
  Options.JUnitPath := '';
  Options.JsonPath := '';
  Options.ListOnly := False;
  Options.TimeoutMs := DEFAULT_TIMEOUT_MS;
  Options.DataDir := '';
  Options.ShowHelp := False;

  for i := 1 to ParamCount do
  begin
    A := ParamStr(i);
    if (A = '--help') or (A = '-h') or (A = '/?') then
      Options.ShowHelp := True
    else if A = '--isolate' then
      Options.Isolate := True
    else if A = '--strict' then
      Options.StrictMode := True
    else if A = '--list' then
      Options.ListOnly := True
    else if TryArgValue(A, '--suite=', V) then
    begin
      Options.Suites := SplitSuites(V);
      Options.SuiteGiven := True;
      if Length(Options.Suites) = 0 then
      begin
        Error := 'Empty --suite value';
        Exit;
      end;
      for j := 0 to High(Options.Suites) do
        if (Options.Suites[j] <> SUITE_ALL) and not IsKnownSuite(Options.Suites[j]) then
        begin
          Error := 'Unknown suite: ' + Options.Suites[j];
          Exit;
        end;
    end
    else if TryArgValue(A, '--run-one=', V) then
    begin
      if Trim(V) = '' then
      begin
        Error := 'Empty --run-one value';
        Exit;
      end;
      Options.RunOne := Trim(V);
    end
    else if TryArgValue(A, '--junit=', V) then
    begin
      if V = '' then
      begin
        Error := 'Empty --junit value';
        Exit;
      end;
      Options.JUnitPath := ExpandFileName(V);
    end
    else if TryArgValue(A, '--json=', V) then
    begin
      if V = '' then
      begin
        Error := 'Empty --json value';
        Exit;
      end;
      Options.JsonPath := ExpandFileName(V);
    end
    else if TryArgValue(A, '--timeout-ms=', V) then
    begin
      if (not TryStrToInt64(V, N)) or (N < 0) or (N > High(Integer)) then
      begin
        Error := 'Invalid --timeout-ms value: ' + V;
        Exit;
      end;
      Options.TimeoutMs := Cardinal(N);
    end
    else if TryArgValue(A, '--data-dir=', V) then
    begin
      if Trim(V) = '' then
      begin
        Error := 'Empty --data-dir value';
        Exit;
      end;
      Options.DataDir := ExpandFileName(Trim(V));
    end
    else
    begin
      Error := 'Unknown argument: ' + A;
      Exit;
    end;
  end;

  if not Options.SuiteGiven then
  begin
    SetLength(Options.Suites, 1);
    Options.Suites[0] := SUITE_DEFAULT;
  end;
  Result := True;
end;

function SuiteSelected(const Suite: string; const Options: TRunnerOptions): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(Options.Suites) do
  begin
    if Options.Suites[i] = Suite then
      Exit(True);
    if (Options.Suites[i] = SUITE_ALL) and (Suite <> SUITE_REAL_AGENT) then
      Exit(True);
  end;
end;

{ ---------------------------------------------------------------------------
  Main entry
  --------------------------------------------------------------------------- }

function DoRun: Integer;
var
  Options: TRunnerOptions;
  Error, ReportError: string;
  Selected: TList<TRegisteredTest>;
  i: Integer;
  T: TRegisteredTest;
  O: TTestOutcome;
  Watchdog: TRunWatchdog;
  Outcomes: TArray<TTestOutcome>;
  PendingFails: Integer;
  StrictNote: string;
begin
  EnsureGlobals;

  if GRegistrationErrors.Count > 0 then
  begin
    for i := 0 to GRegistrationErrors.Count - 1 do
      Writeln(ErrOutput, 'Registration error: ', GRegistrationErrors[i]);
    Exit(EXIT_RUNNER_ERROR);
  end;

  if not ParseOptions(Options, Error) then
  begin
    Writeln(ErrOutput, Error);
    PrintUsage;
    Exit(EXIT_RUNNER_ERROR);
  end;
  if Options.ShowHelp then
  begin
    PrintUsage;
    Exit(EXIT_OK);
  end;
  if not ResolveDataDir(Options, GDataDir, Error) then
  begin
    Writeln(ErrOutput, Error);
    Exit(EXIT_RUNNER_ERROR);
  end;

  Selected := TList<TRegisteredTest>.Create;
  try
    if Options.RunOne <> '' then
    begin
      for i := 0 to GTests.Count - 1 do
        if SameText(GTests[i].Id, Options.RunOne) then
        begin
          Selected.Add(GTests[i]);
          Break;
        end;
      if Selected.Count = 0 then
      begin
        Writeln(ErrOutput, 'Unknown test Id: ', Options.RunOne);
        Exit(EXIT_RUNNER_ERROR);
      end;
    end
    else
    begin
      for i := 0 to GTests.Count - 1 do
        if (Options.ListOnly and not Options.SuiteGiven) or
           SuiteSelected(GTests[i].Suite, Options) then
          Selected.Add(GTests[i]);
    end;

    if Options.ListOnly then
    begin
      for i := 0 to Selected.Count - 1 do
        Writeln(Selected[i].Id, #9, Selected[i].Suite, #9, Selected[i].Name);
      Exit(EXIT_OK);
    end;

    if Selected.Count = 0 then
    begin
      Writeln(ErrOutput, 'No tests selected');
      Exit(EXIT_RUNNER_ERROR);
    end;

    GRunQuiet := System.SysUtils.GetEnvironmentVariable(ISOLATED_CHILD_ENV) = '1';
    GRunOptions := Options;
    GRunStartedUtc := UtcNowString;
    GRunOutcomes := TList<TTestOutcome>.Create;
    try
      if Options.Isolate then
      begin
        SetEnvironmentVariable(PChar(ISOLATED_CHILD_ENV), PChar('1'));
        { A log that exists before the first child belongs to no test of
          this run; move it aside so it is not attributed to one. }
        ClaimFastMMLog(FastMMLogPathFor(ParamStr(0), ''),
          FastMMLogPathFor(ParamStr(0), 'before-run'), Error);
        Error := '';
        for i := 0 to Selected.Count - 1 do
        begin
          T := Selected[i];
          if not RunIsolated(T, Options, O, Error) then
          begin
            Writeln(ErrOutput, Error);
            Exit(EXIT_RUNNER_ERROR);
          end;
          GRunOutcomes.Add(O);
          if not GRunQuiet then
            PrintOutcomeLine(O);
        end;
      end
      else
      begin
        Watchdog := nil;
        if Options.TimeoutMs > 0 then
          Watchdog := TRunWatchdog.Create;
        try
          for i := 0 to Selected.Count - 1 do
          begin
            T := Selected[i];
            if Watchdog <> nil then
              Watchdog.Arm(T, Options.TimeoutMs);
            O := ExecuteTest(T);
            if Watchdog <> nil then
              Watchdog.Disarm;
            GRunOutcomes.Add(O);
            if not GRunQuiet then
              PrintOutcomeLine(O);
          end;
        finally
          if Watchdog <> nil then
          begin
            Watchdog.Shutdown;
            Watchdog.Free;
          end;
        end;
      end;

      Outcomes := GRunOutcomes.ToArray;
      Result := ComputeExitCode(Outcomes, Options.StrictMode);
      ReportError := WriteReports(Outcomes, Options, GRunStartedUtc);
      if ReportError <> '' then
      begin
        Writeln(ErrOutput, ReportError);
        Result := EXIT_RUNNER_ERROR;
      end;

      if not GRunQuiet then
      begin
        if Options.StrictMode then
          StrictNote := ', blocking under --strict'
        else
          StrictNote := ', non-blocking';
        PendingFails := 0;
        for i := 0 to High(Outcomes) do
          if (Outcomes[i].Kind = trFail) and (Outcomes[i].Suite = SUITE_PENDING_FIX) then
            Inc(PendingFails);
        Writeln(StringOfChar('=', 60));
        Writeln(Format('Summary: pass=%d fail=%d skip=%d (pending-fix fail=%d%s)',
          [CountKind(Outcomes, trPass), CountKind(Outcomes, trFail),
           CountKind(Outcomes, trSkip), PendingFails, StrictNote]));
        Writeln('Exit code: ', Result);
      end;
    finally
      FreeAndNil(GRunOutcomes);
    end;
  finally
    Selected.Free;
  end;
end;

function RunRegisteredTests: Integer;
begin
  try
    Result := DoRun;
  except
    on E: Exception do
    begin
      Writeln(ErrOutput, 'Runner error: ', E.ClassName, ': ', E.Message);
      Result := EXIT_RUNNER_ERROR;
    end;
  end;
  Flush(Output);
end;

{ ---------------------------------------------------------------------------
  Runner self-tests (registered in the default suite). They execute synthetic
  tests through ExecuteTest and check the verdict.
  --------------------------------------------------------------------------- }

function RunSynthetic(const Proc: TTestProc): TTestOutcome;
var
  T: TRegisteredTest;
begin
  T := TRegisteredTest.Create;
  try
    T.Id := 'SYNTHETIC';
    T.Name := 'synthetic';
    T.Suite := SUITE_DEFAULT;
    T.Proc := Proc;
    Result := ExecuteTest(T);
  finally
    T.Free;
  end;
end;

procedure SelfTestInvalidPointer;
var
  O: TTestOutcome;
begin
  O := RunSynthetic(
    procedure
    begin
      { Raises the RTL's own EInvalidPointer, exactly as a bad FreeMem does. }
      System.Error(reInvalidPtr);
    end);
  Check(O.Kind = trFail, 'EInvalidPointer must be reported as FAIL, got ' +
    ResultKindToString(O.Kind));
  Check(Pos('EInvalidPointer', O.Message) > 0,
    'FAIL message must name EInvalidPointer, got: ' + O.Message);
end;

procedure SelfTestAccessViolation;
var
  O: TTestOutcome;
begin
  O := RunSynthetic(
    procedure
    begin
      GSelfTestSink := PInteger(nil)^;
    end);
  Check(O.Kind = trFail, 'EAccessViolation must be reported as FAIL, got ' +
    ResultKindToString(O.Kind));
  Check(Pos('EAccessViolation', O.Message) > 0,
    'FAIL message must name EAccessViolation, got: ' + O.Message);
end;

procedure SelfTestNoAssertions;
var
  O: TTestOutcome;
begin
  O := RunSynthetic(
    procedure
    begin
    end);
  Check(O.Kind = trFail, 'A test without assertions must be reported as FAIL');
  CheckEquals('no assertions', O.Message, 'no-assertion message');
end;

procedure SelfTestSkip;
var
  O: TTestOutcome;
begin
  O := RunSynthetic(
    procedure
    begin
      Skip('dependency missing');
    end);
  Check(O.Kind = trSkip, 'Skip(Reason) must be reported as SKIP');
  CheckEquals('dependency missing', O.Message, 'skip reason');

  O := RunSynthetic(
    procedure
    begin
      Skip('   ');
    end);
  Check(O.Kind = trFail, 'Skip without a reason must be reported as FAIL');
end;

procedure SelfTestChecks;
var
  O: TTestOutcome;
begin
  O := RunSynthetic(
    procedure
    begin
      Check(True, 'first');
      CheckEquals(3, 1 + 2, 'second');
      CheckEquals('a', 'a', 'third');
    end);
  Check(O.Kind = trPass, 'Passing checks must be reported as PASS, got ' +
    ResultKindToString(O.Kind) + ' ' + O.Message);
  CheckEquals(3, O.Assertions, 'assertion count');

  O := RunSynthetic(
    procedure
    begin
      Check(True, 'first');
      CheckEquals(3, 4, 'value');
      Check(True, 'never reached');
    end);
  Check(O.Kind = trFail, 'A failing check must be reported as FAIL');
  Check(Pos('value: expected 3, got 4', O.Message) > 0,
    'failure message preserved, got: ' + O.Message);
  CheckEquals(2, O.Assertions, 'assertions counted up to the failure');
end;

procedure SelfTestBackgroundCheck;
var
  O: TTestOutcome;
begin
  O := RunSynthetic(
    procedure
    var
      Th: TThread;
    begin
      Th := TThread.CreateAnonymousThread(
        procedure
        begin
          try
            Check(False, 'failed on worker');
          except
            { a worker that swallows the failure must not hide it }
          end;
        end);
      Th.FreeOnTerminate := False;
      Th.Start;
      Th.WaitFor;
      Th.Free;
      Check(True, 'main thread check');
    end);
  Check(O.Kind = trFail, 'A failed check on a background thread must be reported as FAIL');
  Check(Pos('failed on worker', O.Message) > 0,
    'background failure message preserved, got: ' + O.Message);
end;

procedure SelfTestTempDir;
var
  O: TTestOutcome;
  InnerDir, OuterDir: string;
begin
  OuterDir := TestTempDir;
  O := RunSynthetic(
    procedure
    begin
      InnerDir := TestTempDir;
      Check(DirectoryExists(InnerDir), 'temp dir exists');
      CheckEquals(InnerDir, TestTempDir, 'same temp dir within one test');
      ForceDirectories(IncludeTrailingPathDelimiter(InnerDir) + 'a\b');
      TFile.WriteAllText(IncludeTrailingPathDelimiter(InnerDir) + 'a\b\f.txt', 'x');
    end);
  Check(O.Kind = trPass, 'temp dir test passes, got ' + O.Message);
  Check(InnerDir <> '', 'inner temp dir recorded');
  Check(not DirectoryExists(InnerDir), 'temp dir removed after the test: ' + InnerDir);
  Check(not SameText(InnerDir, OuterDir), 'each test gets its own temp dir');
  CheckEquals(OuterDir, TestTempDir, 'outer temp dir restored after nested run');
end;

procedure SelfTestEscaping;
begin
  CheckEquals('a\"b\\c\n\r\t\u0001', JsonEscape('a"b\c'#10#13#9#1), 'JSON escaping');
  CheckEquals('&lt;&amp;&gt;&quot;&apos;&#10;', XmlEscape('<&>"'''#10), 'XML escaping');
  CheckEquals(#$FFFD, XmlEscape(#1), 'XML control character replaced');
  CheckEquals('1.234', MsToSecondsString(1234), 'seconds formatting');
  CheckEquals('0.005', MsToSecondsString(5), 'seconds formatting small');
end;

function MakeOutcome(const Suite: string; Kind: TTestResultKind): TTestOutcome;
begin
  Result.Id := 'X';
  Result.Name := 'x';
  Result.Suite := Suite;
  Result.Kind := Kind;
  Result.DurationMs := 0;
  Result.Assertions := 1;
  Result.Message := '';
end;

procedure SelfTestExitCodes;
var
  A: TArray<TTestOutcome>;
begin
  SetLength(A, 2);
  A[0] := MakeOutcome(SUITE_DEFAULT, trPass);
  A[1] := MakeOutcome(SUITE_DEFAULT, trPass);
  CheckEquals(0, ComputeExitCode(A, False), 'all pass');

  A[1] := MakeOutcome(SUITE_DEFAULT, trFail);
  CheckEquals(1, ComputeExitCode(A, False), 'default FAIL');

  A[1] := MakeOutcome(SUITE_PENDING_FIX, trFail);
  CheckEquals(0, ComputeExitCode(A, False), 'pending-fix FAIL is non-blocking');
  CheckEquals(1, ComputeExitCode(A, True), 'pending-fix FAIL blocks under --strict');

  A[1] := MakeOutcome(SUITE_FS_NTFS, trSkip);
  CheckEquals(0, ComputeExitCode(A, False), 'SKIP is non-blocking');
  CheckEquals(1, ComputeExitCode(A, True), 'SKIP blocks under --strict');
end;

procedure SelfTestDataDirSearch;
var
  Root, Deep, Dir, Error: string;
  Opt: TRunnerOptions;
begin
  Root := IncludeTrailingPathDelimiter(TestTempDir) + 'repo';
  Check(ForceDirectories(Root + '\Tests\scenarios'), 'create Tests\scenarios');
  Deep := Root + '\validation-out\run\bin';
  Check(ForceDirectories(Deep), 'create nested output folder');
  CheckEquals(Root + '\Tests', FindDataDirFrom(Deep), 'found from a nested output folder');
  CheckEquals(Root + '\Tests', FindDataDirFrom(Root), 'found from the repository root');
  CheckEquals(Root + '\Tests', FindDataDirFrom(Root + '\Tests'), 'found from Tests itself');

  Opt := Default(TRunnerOptions);
  Opt.DataDir := Root + '\missing';
  Check(not ResolveDataDir(Opt, Dir, Error), 'a --data-dir that does not exist is an error');
  Check(Pos('--data-dir', Error) > 0, 'error names --data-dir, got: ' + Error);
  Opt.DataDir := Root + '\Tests\';
  Check(ResolveDataDir(Opt, Dir, Error), 'an existing --data-dir is accepted: ' + Error);
  CheckEquals(Root + '\Tests', Dir, '--data-dir wins and loses its trailing delimiter');
end;

procedure SelfTestFastMMLogClaim;
var
  Dir, DefaultLog, TestLog, Error: string;
begin
  CheckEquals('C:\b\Prog_MemoryManager_EventLog.txt',
    FastMMLogPathFor('C:\b\Prog.exe', ''), 'default FastMM log name');
  CheckEquals('C:\b\Prog.test-T-1_x_MemoryManager_EventLog.txt',
    FastMMLogPathFor('C:\b\Prog.exe', 'T-1_x'), 'per-test FastMM log name');

  Dir := IncludeTrailingPathDelimiter(TestTempDir);
  DefaultLog := FastMMLogPathFor(Dir + 'Prog.exe', '');
  TestLog := FastMMLogPathFor(Dir + 'Prog.exe', 'T1');
  Check(not ClaimFastMMLog(DefaultLog, TestLog, Error), 'no log: nothing claimed');
  CheckEquals('', Error, 'no error without a log');
  TFile.WriteAllText(DefaultLog, 'first');
  TFile.WriteAllText(TestLog, 'stale');
  Check(ClaimFastMMLog(DefaultLog, TestLog, Error), 'log claimed');
  CheckEquals('', Error, 'claim succeeded');
  Check(not FileExists(DefaultLog), 'default log moved away');
  CheckEquals('first', TFile.ReadAllText(TestLog), 'per-test log replaced with the new content');
end;

procedure RegisterSelfTests;
begin
  RegisterTest('RUNNER01', 'Runner: EInvalidPointer is reported as FAIL', SUITE_DEFAULT, SelfTestInvalidPointer);
  RegisterTest('RUNNER02', 'Runner: EAccessViolation is reported as FAIL', SUITE_DEFAULT, SelfTestAccessViolation);
  RegisterTest('RUNNER03', 'Runner: test without assertions is FAIL', SUITE_DEFAULT, SelfTestNoAssertions);
  RegisterTest('RUNNER04', 'Runner: Skip needs a reason', SUITE_DEFAULT, SelfTestSkip);
  RegisterTest('RUNNER05', 'Runner: checks count and fail', SUITE_DEFAULT, SelfTestChecks);
  RegisterTest('RUNNER06', 'Runner: background-thread check failure is FAIL', SUITE_DEFAULT, SelfTestBackgroundCheck);
  RegisterTest('RUNNER07', 'Runner: per-test temp dir is removed', SUITE_DEFAULT, SelfTestTempDir);
  RegisterTest('RUNNER08', 'Runner: JSON/XML escaping', SUITE_DEFAULT, SelfTestEscaping);
  RegisterTest('RUNNER09', 'Runner: exit code rules', SUITE_DEFAULT, SelfTestExitCodes);
  RegisterTest('RUNNER10', 'Runner: test data folder resolution', SUITE_DEFAULT, SelfTestDataDirSearch);
  RegisterTest('RUNNER11', 'Runner: FastMM log naming and per-test claim', SUITE_DEFAULT, SelfTestFastMMLogClaim);
end;

initialization
  EnsureGlobals;
  GContext.Active := False;
  RegisterSelfTests;

finalization
  FreeAndNil(GTests);
  FreeAndNil(GRegistrationErrors);
  FreeAndNil(GContextLock);

end.
