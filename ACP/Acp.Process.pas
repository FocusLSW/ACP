unit Acp.Process;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, Winapi.Windows,
  Acp.Logging, Acp.Errors, Acp.StdioTransport, Acp.Transport;

type
  TAcpProcessConfig = record
    Executable: string;
    Arguments: TArray<string>;
    WorkingDirectory: string;
    Environment: TArray<string>;
    StartupTimeoutMs: Cardinal;
    ShutdownTimeoutMs: Cardinal;
    class function Default: TAcpProcessConfig; static;
  end;

  TStdErrLineEvent = reference to procedure(const Line: string);

  { Reads the child's stderr and splits it into lines (LF or CR LF).

    Threading contract:
    - OnLine is called on this reader thread. It is never marshalled with
      TThread.Synchronize or TThread.Queue: a console host whose main thread
      is blocked in a request never services that queue, and waiting for it
      would stop the pipe from being drained (the child then blocks writing
      stderr). A handler that touches UI must marshal the call itself, for
      example with TThread.Queue. A handler must return quickly: stderr is
      not read while it runs.
    - Assign OnLine before Start. The value is read once when the thread
      starts; later assignments are ignored.
    - Exceptions raised by OnLine are logged and swallowed, so the pipe keeps
      being drained.
    - Empty lines are logged but not passed to OnLine. }
  TAcpStdErrReaderThread = class(TThread)
  private
    FHandle: THandle;
    FOnLine: TStdErrLineEvent;
    FLogger: IAcpLogger;
    FClosePipeOnDestroy: Boolean;   // set when Stop gives this thread up
    FParties: Integer;              // who is done with the object: see GiveUp
    procedure ReadLines;
    { For Stop instead of freeing: the object is freed here if the thread has
      already left Execute, and by the thread itself otherwise. It closes the
      pipe handle then. The caller must not touch the object afterwards. }
    procedure GiveUp;
    procedure DeliverLine(const Callback: TStdErrLineEvent; const Line: string);
  protected
    procedure Execute; override;
  public
    constructor Create(StdErrRead: THandle; Logger: IAcpLogger = nil);
    destructor Destroy; override;
    property OnLine: TStdErrLineEvent read FOnLine write FOnLine;
  end;

  TAcpProcess = class
  private
    FLogger: IAcpLogger;
    FConfig: TAcpProcessConfig;
    FProcessHandle: THandle;
    FThreadHandle: THandle;
    FProcessId: DWORD;
    FJobObject: THandle;
    FStdinWrite: THandle;
    FStdoutRead: THandle;
    FStderrRead: THandle;
    FStdErrThread: TAcpStdErrReaderThread;
    FTransport: IAcpTransport;
    FState: Integer; { 0=stopped, 1=running, 2=stopping }
    FForceKilled: Boolean;
    FLastExitCode: DWORD;
    function FindExecutable(const Exe: string): string;
    function BuildCommandLine: string;
    procedure CreatePipes(
      out StdinRead, StdinWrite, StdoutRead, StdoutWrite,
            StderrRead, StderrWrite: THandle);
    procedure AssignJobObject;
  public
    constructor Create(Config: TAcpProcessConfig; Logger: IAcpLogger = nil);
    destructor Destroy; override;
    procedure Start;
    procedure Stop(WaitMs: Cardinal = 5000);
    function WaitForExit(TimeoutMs: Cardinal = 5000): Boolean;
    function GetExitCode: DWORD;
    function IsRunning: Boolean;
    function GetTransport: IAcpTransport;
    property ProcessId: DWORD read FProcessId;
    property ProcessHandle: THandle read FProcessHandle;
    property Config: TAcpProcessConfig read FConfig;
    { True if the last Stop call had to resort to TerminateProcess because the
      child did not exit within the graceful-wait window. Diagnostic: callers
      can surface this in audit logs. }
    property ForceKilled: Boolean read FForceKilled;
  end;

{ Resolves Exe the way TAcpProcess.Start does: an absolute path that exists
  is used as is; otherwise every entry of PathList (';'-separated, like the
  PATH environment variable) is tried with .exe, .cmd and .bat. Returns Exe
  unchanged when nothing matches. Takes the path list as a parameter so it
  can be tested without changing the process environment. }
function AcpFindExecutableInPath(const Exe, PathList: string): string;

implementation

{ Restricts what CreateProcess hands down (Vista and later). Declared here:
  Winapi.Windows lacks the extended startup record and the attribute, and
  declares the last parameter of the update call as a var. }
const
  ATTRIBUTE_HANDLE_LIST = $00020002;   { PROC_THREAD_ATTRIBUTE_HANDLE_LIST }

type
  TStartupInfoExtW = record
    StartupInfo: TStartupInfoW;
    lpAttributeList: Pointer;
  end;

function InitAttributeList(lpAttributeList: Pointer;
  dwAttributeCount, dwFlags: DWORD; var lpSize: NativeUInt): BOOL; stdcall;
  external kernel32 name 'InitializeProcThreadAttributeList';
function UpdateAttribute(lpAttributeList: Pointer; dwFlags: DWORD;
  Attribute: NativeUInt; lpValue: Pointer; cbSize: NativeUInt;
  lpPreviousValue, lpReturnSize: Pointer): BOOL; stdcall;
  external kernel32 name 'UpdateProcThreadAttribute';
procedure DeleteAttributeList(lpAttributeList: Pointer); stdcall;
  external kernel32 name 'DeleteProcThreadAttributeList';

{ CreateProcessW in which the child inherits exactly Handles, not every handle
  that happens to be inheritable right now: the child ends of another agent
  that is starting on another thread would be among those, and would keep that
  agent's pipes open after its own child is gone. SI.cb is set here. On
  False, GetLastError tells why. }
function CreateProcessInheriting(const Handles: array of THandle;
  CommandLine: PWideChar; Flags: DWORD; Environment: Pointer;
  CurrentDir: PWideChar; const SI: TStartupInfoW;
  var PI: TProcessInformation): Boolean;
var
  Ex: TStartupInfoExtW;
  Size: NativeUInt;
  Buffer: TBytes;
  Error: DWORD;
begin
  Result := False;
  Ex.StartupInfo := SI;
  Ex.StartupInfo.cb := SizeOf(Ex);
  Size := 0;
  InitAttributeList(nil, 1, 0, Size);     // only reports the size
  if Size = 0 then
    Exit;
  SetLength(Buffer, Size);
  Ex.lpAttributeList := @Buffer[0];
  if not InitAttributeList(Ex.lpAttributeList, 1, 0, Size) then
    Exit;
  try
    if not UpdateAttribute(Ex.lpAttributeList, 0, ATTRIBUTE_HANDLE_LIST,
      @Handles[0], Length(Handles) * SizeOf(THandle), nil, nil) then
      Exit;
    Result := CreateProcessW(nil, CommandLine, nil, nil, True,
      Flags or EXTENDED_STARTUPINFO_PRESENT, Environment, CurrentDir,
      Ex.StartupInfo, PI);
    Error := GetLastError;
  finally
    DeleteAttributeList(Ex.lpAttributeList);
  end;
  SetLastError(Error);
end;

{ TAcpProcessConfig }

class function TAcpProcessConfig.Default: TAcpProcessConfig;
begin
  Result.Executable := 'opencode';
  Result.Arguments := ['acp'];
  Result.WorkingDirectory := '';
  SetLength(Result.Environment, 0);
  Result.StartupTimeoutMs := 30000;
  Result.ShutdownTimeoutMs := 10000;
end;

{ TAcpStdErrReaderThread }

constructor TAcpStdErrReaderThread.Create(StdErrRead: THandle; Logger: IAcpLogger);
begin
  inherited Create(True);
  FHandle := StdErrRead;
  FLogger := Logger;
  FreeOnTerminate := False;
end;

destructor TAcpStdErrReaderThread.Destroy;
begin
  inherited;
  if FClosePipeOnDestroy and (FHandle <> 0) then
    CloseHandle(FHandle);
end;

procedure TAcpStdErrReaderThread.DeliverLine(const Callback: TStdErrLineEvent;
  const Line: string);
begin
  { Runs on this thread; see the threading contract in the interface. }
  try
    Callback(Line);
  except
    on E: Exception do
      if Assigned(FLogger) then
        FLogger.Log(llError, 'StdErr OnLine handler raised ' +
          E.ClassName + ': ' + E.Message);
  end;
end;

procedure TAcpStdErrReaderThread.Execute;
begin
  try
    ReadLines;
  finally
    { Of this and GiveUp, whoever comes second frees the object. Setting
      FreeOnTerminate here is safe: it is read after Execute has returned. }
    if TInterlocked.Increment(FParties) = 2 then
      FreeOnTerminate := True;
  end;
end;

procedure TAcpStdErrReaderThread.GiveUp;
begin
  FClosePipeOnDestroy := True;      // before the count: the thread may free us
  if TInterlocked.Increment(FParties) = 2 then
    Free;                           // waits for the rest of the thread to end
end;

procedure TAcpStdErrReaderThread.ReadLines;
var
  Buf: array[0..4095] of Byte;
  BytesRead: DWORD;
  LineBuf: TBytes;
  Content: string;
  i, LineStart: Integer;
  OK: BOOL;
  Pending: TBytes;
  Callback: TStdErrLineEvent;
begin
  Callback := FOnLine;
  SetLength(LineBuf, 0);
  SetLength(Pending, 0);

  while not Terminated do
  begin
    if FHandle = 0 then Break;

    OK := ReadFile(FHandle, Buf[0], SizeOf(Buf), BytesRead, nil);
    if (not OK) or (BytesRead = 0) then
    begin
      { EOF or error }
      if Assigned(FLogger) then
        FLogger.Log(llTrace, 'StdErr reader: EOF/error');
      Break;
    end;

    { Append to pending buffer }
    SetLength(Pending, Length(Pending) + BytesRead);
    Move(Buf[0], Pending[Length(Pending) - BytesRead], BytesRead);

    { Extract complete lines }
    LineStart := 0;
    for i := 0 to Length(Pending) - 1 do
    begin
      if Pending[i] = $0A then { LF }
      begin
        var LineEnd := i;
        if (LineEnd > LineStart) and (Pending[LineEnd - 1] = $0D) then
          Dec(LineEnd);

        SetLength(LineBuf, LineEnd - LineStart);
        if Length(LineBuf) > 0 then
          Move(Pending[LineStart], LineBuf[0], LineEnd - LineStart);

        Content := TEncoding.UTF8.GetString(LineBuf);
        if Assigned(FLogger) then
          FLogger.Log(llTrace, 'STDERR: ' + Content);

        { No Synchronize: the main thread may never service that queue. }
        if (Length(Content) > 0) and Assigned(Callback) then
          DeliverLine(Callback, Content);

        LineStart := i + 1;
      end;
    end;

    { Compact remaining bytes }
    if LineStart < Length(Pending) then
    begin
      var Remaining := Length(Pending) - LineStart;
      Move(Pending[LineStart], Pending[0], Remaining);
      SetLength(Pending, Remaining);
    end
    else
    begin
      SetLength(Pending, 0);
    end;
  end;
end;

{ TAcpProcess }

constructor TAcpProcess.Create(Config: TAcpProcessConfig; Logger: IAcpLogger);
begin
  inherited Create;
  FConfig := Config;
  FLogger := Logger;
  FProcessHandle := 0;
  FThreadHandle := 0;
  FProcessId := 0;
  FJobObject := 0;
  FStdinWrite := 0;
  FStdoutRead := 0;
  FStderrRead := 0;
  FStdErrThread := nil;
  FTransport := nil;
  FState := 0;
  FForceKilled := False;
end;

destructor TAcpProcess.Destroy;
begin
  Stop(0);
  inherited;
end;

function AcpFindExecutableInPath(const Exe, PathList: string): string;
var
  Paths: TArray<string>;
  i: Integer;
  TestPath: string;
  Dir: string;
  Extensions: array[0..2] of string;
begin
  { If it's an absolute path, use directly }
  if (Pos(':\', Exe) > 0) or (Pos('\\', Exe) > 0) then
  begin
    if FileExists(Exe) then
      Exit(Exe);
  end;

  { Try with .exe extension first }
  Extensions[0] := '.exe';
  Extensions[1] := '.cmd';
  Extensions[2] := '.bat';

  { Search in PATH }
  Paths := PathList.Split([';']);
  for i := Low(Paths) to High(Paths) do
  begin
    { Test the trimmed entry: a blank entry such as the middle one of
      'C:\a; ;C:\b' must be skipped, not indexed. }
    Dir := Trim(Paths[i]);
    if Dir = '' then Continue;
    Dir := IncludeTrailingPathDelimiter(Dir);

    for var ext in Extensions do
    begin
      TestPath := Dir + Exe + ext;
      if FileExists(TestPath) then
        Exit(TestPath);
    end;
  end;

  { If not found, return as-is and let CreateProcess handle the error }
  Result := Exe;
end;

function TAcpProcess.FindExecutable(const Exe: string): string;
begin
  Result := AcpFindExecutableInPath(Exe, GetEnvironmentVariable('PATH'));
end;

function TAcpProcess.BuildCommandLine: string;
var
  i: Integer;
  Arg: string;
begin
  { Quote the executable }
  if Pos(' ', FConfig.Executable) > 0 then
    Result := '"' + FConfig.Executable + '"'
  else
    Result := FConfig.Executable;

  for i := Low(FConfig.Arguments) to High(FConfig.Arguments) do
  begin
    Arg := FConfig.Arguments[i];
    { Quote arguments with spaces }
    if (Pos(' ', Arg) > 0) and (Arg[1] <> '"') then
      Result := Result + ' "' + Arg + '"'
    else
      Result := Result + ' ' + Arg;
  end;
end;

procedure TAcpProcess.CreatePipes(
  out StdinRead, StdinWrite, StdoutRead, StdoutWrite,
        StderrRead, StderrWrite: THandle);
var
  SA: TSecurityAttributes;
begin
  SA.nLength := SizeOf(TSecurityAttributes);
  SA.bInheritHandle := True;
  SA.lpSecurityDescriptor := nil;

  { stdin: Client writes to stdinWrite, Agent reads from stdinRead }
  if not CreatePipe(StdinRead, StdinWrite, @SA, 0) then
    raise EAcpProcessError.Create('CreatePipe(stdin) failed: ' +
      IntToStr(GetLastError) + ' - ' + SysErrorMessage(GetLastError));

  { Ensure the write end is NOT inherited by the child }
  if not SetHandleInformation(StdinWrite, HANDLE_FLAG_INHERIT, 0) then
  begin
    CloseHandle(StdinRead);
    CloseHandle(StdinWrite);
    raise EAcpProcessError.Create('SetHandleInformation(stdinWrite) failed');
  end;

  { stdout: Agent writes to stdoutWrite, Client reads from stdoutRead }
  if not CreatePipe(StdoutRead, StdoutWrite, @SA, 0) then
  begin
    CloseHandle(StdinRead);
    CloseHandle(StdinWrite);
    raise EAcpProcessError.Create('CreatePipe(stdout) failed: ' +
      IntToStr(GetLastError) + ' - ' + SysErrorMessage(GetLastError));
  end;

  { Ensure the read end is NOT inherited by the child }
  if not SetHandleInformation(StdoutRead, HANDLE_FLAG_INHERIT, 0) then
  begin
    CloseHandle(StdinRead);
    CloseHandle(StdinWrite);
    CloseHandle(StdoutRead);
    CloseHandle(StdoutWrite);
    raise EAcpProcessError.Create('SetHandleInformation(stdoutRead) failed');
  end;

  { stderr: Agent writes to stderrWrite, Client reads from stderrRead }
  if not CreatePipe(StderrRead, StderrWrite, @SA, 0) then
  begin
    CloseHandle(StdinRead);
    CloseHandle(StdinWrite);
    CloseHandle(StdoutRead);
    CloseHandle(StdoutWrite);
    raise EAcpProcessError.Create('CreatePipe(stderr) failed: ' +
      IntToStr(GetLastError) + ' - ' + SysErrorMessage(GetLastError));
  end;

  { Ensure the read end is NOT inherited by the child }
  if not SetHandleInformation(StderrRead, HANDLE_FLAG_INHERIT, 0) then
  begin
    CloseHandle(StdinRead);
    CloseHandle(StdinWrite);
    CloseHandle(StdoutRead);
    CloseHandle(StdoutWrite);
    CloseHandle(StderrRead);
    CloseHandle(StderrWrite);
    raise EAcpProcessError.Create('SetHandleInformation(stderrRead) failed');
  end;
end;

procedure TAcpProcess.AssignJobObject;
var
  JobInfo: TJobObjectExtendedLimitInformation;
begin
  FJobObject := CreateJobObject(nil, nil);
  if FJobObject = 0 then Exit;

  FillChar(JobInfo, SizeOf(JobInfo), 0);
  JobInfo.BasicLimitInformation.LimitFlags :=
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE or JOB_OBJECT_LIMIT_BREAKAWAY_OK;

  if not SetInformationJobObject(FJobObject, JobObjectExtendedLimitInformation,
    @JobInfo, SizeOf(JobInfo)) then
  begin
    { Non-fatal - log warning }
    if Assigned(FLogger) then
      FLogger.Log(llWarn, 'SetInformationJobObject failed');
  end;

  if FProcessHandle <> 0 then
    AssignProcessToJobObject(FJobObject, FProcessHandle);
end;

procedure TAcpProcess.Start;
var
  StdinRead, StdoutWrite, StderrWrite: THandle;
  SI: TStartupInfoW;
  PI: TProcessInformation;
  CmdLine: string;
  ExePath: string;
  WorkDir: string;
  EnvBlock: string;
begin
  if FState <> 0 then
    raise EAcpProcessError.Create('Process already started');

  StdinRead := 0;
  StdoutWrite := 0;
  StderrWrite := 0;

  { Find the executable }
  ExePath := FindExecutable(FConfig.Executable);
  if not FileExists(ExePath) then
    raise EAcpProcessError.CreateFmt(
      'OpenCode executable not found: %s (resolved: %s)',
      [FConfig.Executable, ExePath]);

  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'Using executable: ' + ExePath);

  { Create pipes }
  try
    CreatePipes(StdinRead, FStdinWrite, FStdoutRead, StdoutWrite,
      FStderrRead, StderrWrite);
  except
    on E: Exception do
    begin
      raise EAcpProcessError.Create('Pipe creation failed: ' + E.Message);
    end;
  end;

  { Build command line }
  CmdLine := '"' + ExePath + '"';
  if Length(FConfig.Arguments) > 0 then
  begin
    for var i := Low(FConfig.Arguments) to High(FConfig.Arguments) do
    begin
      var arg := FConfig.Arguments[i];
      if Pos(' ', arg) > 0 then
        CmdLine := CmdLine + ' "' + arg + '"'
      else
        CmdLine := CmdLine + ' ' + arg;
    end;
  end;

  { Build startup info }
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  SI.dwFlags := STARTF_USESTDHANDLES or STARTF_USESHOWWINDOW;
  SI.wShowWindow := SW_HIDE;
  SI.hStdInput := StdinRead;
  SI.hStdOutput := StdoutWrite;
  SI.hStdError := StderrWrite;

  FillChar(PI, SizeOf(PI), 0);

  { Working directory }
  if FConfig.WorkingDirectory = '' then
    WorkDir := GetCurrentDir
  else
    WorkDir := FConfig.WorkingDirectory;

  if Assigned(FLogger) then
  begin
    FLogger.Log(llInfo, 'Starting process: ' + CmdLine);
    FLogger.Log(llInfo, 'Working dir: ' + WorkDir);
  end;

  { Create the process }
  var CmdLineW: string := CmdLine;
  var WorkDirW: string := WorkDir;
  var Success: Boolean;

  { Build environment block }
  if Length(FConfig.Environment) > 0 then
  begin
    EnvBlock := '';
    for var i := Low(FConfig.Environment) to High(FConfig.Environment) do
      EnvBlock := EnvBlock + FConfig.Environment[i] + #0;
    EnvBlock := EnvBlock + #0;
  end
  else
    EnvBlock := '';

  if Length(FConfig.Environment) > 0 then
    Success := CreateProcessInheriting([StdinRead, StdoutWrite, StderrWrite],
      PWideChar(CmdLineW), CREATE_NO_WINDOW or CREATE_UNICODE_ENVIRONMENT,
      @EnvBlock[1], PWideChar(WorkDirW), SI, PI)
  else
    Success := CreateProcessInheriting([StdinRead, StdoutWrite, StderrWrite],
      PWideChar(CmdLineW), CREATE_NO_WINDOW, nil, PWideChar(WorkDirW), SI, PI);

  if not Success then
  begin
    var ErrCode := GetLastError;
    CloseHandle(StdinRead);
    CloseHandle(FStdinWrite); FStdinWrite := 0;
    CloseHandle(FStdoutRead); FStdoutRead := 0;
    CloseHandle(StdoutWrite);
    CloseHandle(FStderrRead); FStderrRead := 0;
    CloseHandle(StderrWrite);
    raise EAcpProcessError.CreateFmt(
      'CreateProcessW failed: %d - %s', [ErrCode, SysErrorMessage(ErrCode)]);
  end;

  { Store handles }
  FProcessHandle := PI.hProcess;
  FThreadHandle := PI.hThread;
  FProcessId := PI.dwProcessId;

  { Assign to job object }
  AssignJobObject;

  { Close child-side pipe handles that we don't need }
  CloseHandle(StdinRead);
  CloseHandle(StdoutWrite);
  CloseHandle(StderrWrite);

  FState := 1;

  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'Process started PID=' + IntToStr(FProcessId));

  { Start stderr reader thread }
  FStdErrThread := TAcpStdErrReaderThread.Create(FStderrRead, FLogger);
  FStdErrThread.Start;

  { Create transport - transport owns the stdin/stdout pipe handles }
  FTransport := TAcpStdioTransport.Create(FStdoutRead, FStdinWrite, FLogger,
    FProcessHandle, True);
  { Process no longer owns these - transport does }
  FStdoutRead := 0;
  FStdinWrite := 0;
  FTransport.Start;
end;

procedure TAcpProcess.Stop(WaitMs: Cardinal);
begin
  if FState = 0 then Exit;
  FState := 2;

  { Close transport FIRST - this closes stdin (signal child to exit) and
    stdout (unblocks reader thread). The child process sees EOF on stdin
    and should exit gracefully. }
  if Assigned(FTransport) then
  begin
    FTransport.Close;
    FTransport := nil;
  end;

  { Wait for the process to exit, then force-kill if it doesn't. }
  if FProcessHandle <> 0 then
  begin
    if WaitMs > 0 then
    begin
      if WaitForSingleObject(FProcessHandle, WaitMs) = WAIT_TIMEOUT then
      begin
        { Force terminate }
        FForceKilled := True;
        if Assigned(FLogger) then
          FLogger.Log(llWarn, 'Process did not exit within ' +
            IntToStr(WaitMs) + 'ms, terminating (force-kill)');
        TerminateProcess(FProcessHandle, 1);
        WaitForSingleObject(FProcessHandle, 3000);
      end;
    end;
  end;

  { Stop stderr reader. The pipe does not have to break when the child ends:
    a process it started may still hold the write end. The pipe is synchronous,
    so CloseHandle blocks while the reader's ReadFile is pending; cancel the
    read until the thread has ended, and only then close. If it does not end
    (an OnLine handler that does not return), give it up rather than blocking
    Stop: it closes the handle itself when it is destroyed. }
  if Assigned(FStdErrThread) then
  begin
    FStdErrThread.Terminate;
    var Exited := False;
    { Stop called from OnLine runs on that thread: no read is pending, and
      waiting for it would be waiting for ourselves. }
    if TThread.CurrentThread.ThreadID <> FStdErrThread.ThreadID then
    begin
      var Deadline := GetTickCount64 + 5000;
      repeat
        if FStderrRead <> 0 then
          CancelIoEx(FStderrRead, nil);
        Exited := WaitForSingleObject(FStdErrThread.Handle, 10) = WAIT_OBJECT_0;
      until Exited or (GetTickCount64 >= Deadline);
    end;
    if Exited then
      FreeAndNil(FStdErrThread)
    else
    begin
      if Assigned(FLogger) then
        FLogger.Log(llWarn, 'StdErr reader did not exit, orphaning');
      var Orphan := FStdErrThread;
      FStdErrThread := nil;
      FStderrRead := 0;               // now owned by the thread
      Orphan.GiveUp;
    end;
  end;
  if FStderrRead <> 0 then
  begin
    CloseHandle(FStderrRead);
    FStderrRead := 0;
  end;

  { Close transport - this closes stdin/stdout handles }
  if Assigned(FTransport) then
  begin
    FTransport.Close;
    FTransport := nil;
  end;

  { Close remaining handles (process, thread, job) }
  { FStdoutRead and FStdinWrite are 0 - owned by transport }

  if FProcessHandle <> 0 then
  begin
    { Keep the exit code: GetExitCode is read after Stop, when the process
      handle is gone. }
    if not GetExitCodeProcess(FProcessHandle, FLastExitCode) then
      FLastExitCode := STILL_ACTIVE;
    CloseHandle(FProcessHandle);
    FProcessHandle := 0;
  end;

  if FThreadHandle <> 0 then
  begin
    CloseHandle(FThreadHandle);
    FThreadHandle := 0;
  end;

  if FJobObject <> 0 then
  begin
    CloseHandle(FJobObject);
    FJobObject := 0;
  end;

  FState := 0;
  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'Process stopped');
end;

function TAcpProcess.WaitForExit(TimeoutMs: Cardinal): Boolean;
begin
  if FProcessHandle = 0 then Exit(True);
  Result := WaitForSingleObject(FProcessHandle, TimeoutMs) = WAIT_OBJECT_0;
end;

function TAcpProcess.GetExitCode: DWORD;
begin
  { After Stop: the exit code saved when the handle was closed (0 if the
    process was never started). }
  if FProcessHandle = 0 then Exit(FLastExitCode);
  GetExitCodeProcess(FProcessHandle, Result);
end;

function TAcpProcess.IsRunning: Boolean;
begin
  if FProcessHandle = 0 then Exit(False);
  var ExitCode: DWORD;
  GetExitCodeProcess(FProcessHandle, ExitCode);
  Result := ExitCode = STILL_ACTIVE;
end;

function TAcpProcess.GetTransport: IAcpTransport;
begin
  if not Assigned(FTransport) then
    raise EAcpProcessError.Create('Transport not available');
  Result := FTransport;
end;

end.
