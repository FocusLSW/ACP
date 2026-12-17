unit Acp.Tests.StdErr;

{ BUG-17: the stderr reader thread of TAcpProcess must not wait for the main
  thread.

  The tests drive TAcpStdErrReaderThread directly over an anonymous pipe
  that the test creates, so no child process is needed. The test body runs
  on the main thread and, like a console host that is blocked inside
  SendRequest, never services the TThread.Synchronize queue while it waits
  (it uses WaitForSingleObject, not TThread.WaitFor or CheckSynchronize).
  That is exactly the situation in which a reader that synchronises every
  line stops draining the pipe, and the writer then blocks once the pipe
  buffer is full.

  Teardown does service the Synchronize queue, so a stalled reader can
  always be joined and a failing test cannot hang the run.

  Precondition: STDERR-01/02 can only expose the defect when the test body
  runs on the main thread (the thread a Synchronize call waits for). Both
  tests check this first, so if the runner ever runs tests on a worker
  thread they fail loudly instead of passing without testing anything.

  The reader is created with the recording test logger (Acp.TestLogger):
  an exception it swallows (for example one raised by OnLine) fails the
  test.

  An end-to-end variant (a real child process that floods stderr during a
  prompt) needs FakeAgentV2's stderr directive and is added after that
  branch is merged. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, Winapi.Windows,
  Acp.TestFramework, Acp.TestLogger, Acp.Process;

const
  FLOOD_LINE_BYTES = 200;           { including CR LF }
  FLOOD_LINES = 5000;               { 1,000,000 bytes in total }
  PIPE_BUFFER_BYTES = 4096;         { suggested pipe buffer size }
  WRITE_CHUNK_BYTES = 4096;
  DRAIN_DEADLINE_MS = 10000;
  EXIT_DEADLINE_MS = 5000;
  TEARDOWN_PUMP_MS = 15000;

type
  TStdErrPipeFixture = class
  private
    FLock: TCriticalSection;
    FLines: TStringList;
    FCallbackThreadId: TThreadID;
    FWrongThreadCalls: Integer;
    FData: TBytes;
    FWriteFailed: Boolean;
    procedure RecordLine(const AText: string);
    procedure WriterBody;
  public
    ReadHandle: THandle;
    WriteHandle: THandle;
    Reader: TAcpStdErrReaderThread;
    Writer: TThread;
    constructor Create(WithCallback: Boolean);
    destructor Destroy; override;
    procedure StartWriter(const Data: TBytes);
    { Waits WITHOUT servicing the Synchronize queue. }
    function WaitWriter(TimeoutMs: Cardinal): Boolean;
    { Closes the write end so the reader sees EOF. }
    procedure CloseWriteEnd;
    { Waits WITHOUT servicing the Synchronize queue. }
    function WaitReaderExit(TimeoutMs: Cardinal): Boolean;
    function WriteFailed: Boolean;
    function LineCount: Integer;
    function LineAt(Index: Integer): string;
    function CallbackThreadId: TThreadID;
    function WrongThreadCalls: Integer;
  end;

{ Runs the Synchronize queue (main thread only) until H is signalled or the
  time is up. Returns True if H was signalled. }
function PumpUntilSignalled(H: THandle; TimeoutMs: Cardinal): Boolean;
var
  StartTick: UInt64;
begin
  StartTick := GetTickCount64;
  while WaitForSingleObject(H, 0) = WAIT_TIMEOUT do
  begin
    if GetTickCount64 - StartTick >= TimeoutMs then
      Exit(False);
    if GetCurrentThreadId = MainThreadID then
      CheckSynchronize(10)
    else
      Sleep(10);
  end;
  Result := True;
end;

{ TStdErrPipeFixture }

constructor TStdErrPipeFixture.Create(WithCallback: Boolean);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FLines := TStringList.Create;
  FCallbackThreadId := 0;
  FWrongThreadCalls := 0;
  FWriteFailed := False;
  ReadHandle := 0;
  WriteHandle := 0;
  Reader := nil;
  Writer := nil;
  if not CreatePipe(ReadHandle, WriteHandle, nil, PIPE_BUFFER_BYTES) then
    raise Exception.Create('CreatePipe failed: ' + SysErrorMessage(GetLastError));
  Reader := TAcpStdErrReaderThread.Create(ReadHandle, NewTestLogRecorder);
  if WithCallback then
    Reader.OnLine :=
      procedure(const AText: string)
      begin
        RecordLine(AText);
      end;
  Reader.Start;
end;

destructor TStdErrPipeFixture.Destroy;
var
  WriterDone: Boolean;
begin
  { 1. If the reader is stalled in Synchronize (the defect), servicing the
       queue lets it drain the pipe again so the writer can finish. }
  WriterDone := (Writer = nil) or
    PumpUntilSignalled(Writer.Handle, TEARDOWN_PUMP_MS);
  if Assigned(Reader) then
    Reader.Terminate;
  if not WriterDone then
  begin
    { Last resort: closing the read end breaks the pipe, so the pending
       WriteFile fails and the writer returns. }
    if ReadHandle <> 0 then
    begin
      CloseHandle(ReadHandle);
      ReadHandle := 0;
    end;
    PumpUntilSignalled(Writer.Handle, EXIT_DEADLINE_MS);
  end;
  { 2. EOF for the reader. }
  CloseWriteEnd;
  { 3. Join the reader. Closing the read end, as TAcpProcess.Stop does, is
       the last resort for a reader that is still blocked. }
  if Assigned(Reader) then
  begin
    if not PumpUntilSignalled(Reader.Handle, TEARDOWN_PUMP_MS) then
    begin
      if ReadHandle <> 0 then
      begin
        CloseHandle(ReadHandle);
        ReadHandle := 0;
      end;
    end;
    { TThread.Free waits; on the main thread that wait also services the
      Synchronize queue. }
    FreeAndNil(Reader);
  end;
  if ReadHandle <> 0 then
  begin
    CloseHandle(ReadHandle);
    ReadHandle := 0;
  end;
  FreeAndNil(Writer);
  FLines.Free;
  FLock.Free;
  inherited;
end;

procedure TStdErrPipeFixture.RecordLine(const AText: string);
var
  Me: TThreadID;
begin
  Me := GetCurrentThreadId;
  FLock.Enter;
  try
    FLines.Add(AText);
    if FCallbackThreadId = 0 then
      FCallbackThreadId := Me
    else if FCallbackThreadId <> Me then
      Inc(FWrongThreadCalls);
  finally
    FLock.Leave;
  end;
end;

procedure TStdErrPipeFixture.WriterBody;
var
  Offset, Chunk: Integer;
  Written: DWORD;
begin
  Offset := 0;
  while Offset < Length(FData) do
  begin
    Chunk := Length(FData) - Offset;
    if Chunk > WRITE_CHUNK_BYTES then
      Chunk := WRITE_CHUNK_BYTES;
    Written := 0;
    if not WriteFile(WriteHandle, FData[Offset], DWORD(Chunk), Written, nil) then
    begin
      FLock.Enter;
      try
        FWriteFailed := True;
      finally
        FLock.Leave;
      end;
      Exit;
    end;
    Inc(Offset, Integer(Written));
  end;
end;

procedure TStdErrPipeFixture.StartWriter(const Data: TBytes);
begin
  FData := Data;
  Writer := TThread.CreateAnonymousThread(
    procedure
    begin
      WriterBody;
    end);
  Writer.FreeOnTerminate := False;
  Writer.Start;
end;

function TStdErrPipeFixture.WaitWriter(TimeoutMs: Cardinal): Boolean;
begin
  Result := Assigned(Writer) and
    (WaitForSingleObject(Writer.Handle, TimeoutMs) = WAIT_OBJECT_0);
end;

procedure TStdErrPipeFixture.CloseWriteEnd;
begin
  if WriteHandle <> 0 then
  begin
    CloseHandle(WriteHandle);
    WriteHandle := 0;
  end;
end;

function TStdErrPipeFixture.WaitReaderExit(TimeoutMs: Cardinal): Boolean;
begin
  Result := Assigned(Reader) and
    (WaitForSingleObject(Reader.Handle, TimeoutMs) = WAIT_OBJECT_0);
end;

function TStdErrPipeFixture.WriteFailed: Boolean;
begin
  FLock.Enter;
  try
    Result := FWriteFailed;
  finally
    FLock.Leave;
  end;
end;

function TStdErrPipeFixture.LineCount: Integer;
begin
  FLock.Enter;
  try
    Result := FLines.Count;
  finally
    FLock.Leave;
  end;
end;

function TStdErrPipeFixture.LineAt(Index: Integer): string;
begin
  FLock.Enter;
  try
    Result := FLines[Index];
  finally
    FLock.Leave;
  end;
end;

function TStdErrPipeFixture.CallbackThreadId: TThreadID;
begin
  FLock.Enter;
  try
    Result := FCallbackThreadId;
  finally
    FLock.Leave;
  end;
end;

function TStdErrPipeFixture.WrongThreadCalls: Integer;
begin
  FLock.Enter;
  try
    Result := FWrongThreadCalls;
  finally
    FLock.Leave;
  end;
end;

{ ---------------------------------------------------------------------------
  Data builders
  --------------------------------------------------------------------------- }

{ Line I (1-based) without its CR LF. }
function FloodLineText(I: Integer): string;
begin
  Result := Format('stderr line %.5d ', [I]);
  Result := Result + StringOfChar('x', FLOOD_LINE_BYTES - 2 - Length(Result));
end;

function BuildFlood: TBytes;
var
  SB: TStringBuilder;
  I: Integer;
begin
  SB := TStringBuilder.Create(FLOOD_LINES * FLOOD_LINE_BYTES);
  try
    for I := 1 to FLOOD_LINES do
      SB.Append(FloodLineText(I)).Append(#13#10);
    Result := TEncoding.UTF8.GetBytes(SB.ToString);
  finally
    SB.Free;
  end;
end;

{ ---------------------------------------------------------------------------
  Tests
  --------------------------------------------------------------------------- }

procedure Test_StdErr01_FloodDrainedWithoutHandler;
var
  F: TStdErrPipeFixture;
begin
  Check(GetCurrentThreadId = MainThreadID,
    'precondition: the test body must run on the main thread');
  F := TStdErrPipeFixture.Create(False);
  try
    F.StartWriter(BuildFlood);
    Check(F.WaitWriter(DRAIN_DEADLINE_MS),
      'stderr writer still blocked after ' + IntToStr(DRAIN_DEADLINE_MS) +
      ' ms: the reader thread stopped draining the pipe while the main ' +
      'thread was not servicing TThread.Synchronize (no OnLine handler set)');
    Check(not F.WriteFailed, 'pipe write failed');
    F.CloseWriteEnd;
    Check(F.WaitReaderExit(EXIT_DEADLINE_MS),
      'reader thread did not finish after EOF');
  finally
    F.Free;
  end;
end;

procedure Test_StdErr02_HandlerRunsOnReaderThread;
var
  F: TStdErrPipeFixture;
begin
  Check(GetCurrentThreadId = MainThreadID,
    'precondition: the test body must run on the main thread');
  F := TStdErrPipeFixture.Create(True);
  try
    F.StartWriter(BuildFlood);
    Check(F.WaitWriter(DRAIN_DEADLINE_MS),
      'stderr writer still blocked after ' + IntToStr(DRAIN_DEADLINE_MS) +
      ' ms: delivering OnLine must not wait for the main thread');
    Check(not F.WriteFailed, 'pipe write failed');
    F.CloseWriteEnd;
    Check(F.WaitReaderExit(EXIT_DEADLINE_MS),
      'reader thread did not finish after EOF');

    CheckEquals(FLOOD_LINES, F.LineCount, 'lines delivered to OnLine');
    CheckEquals(FloodLineText(1), F.LineAt(0), 'first line (CR LF stripped)');
    CheckEquals(FloodLineText(FLOOD_LINES), F.LineAt(FLOOD_LINES - 1),
      'last line (CR LF stripped)');
    Check(F.CallbackThreadId = F.Reader.ThreadID,
      'OnLine must run on the stderr reader thread (documented contract)');
    CheckEquals(0, F.WrongThreadCalls, 'OnLine calls on another thread');
  finally
    F.Free;
  end;
end;

initialization
  RegisterTest('STDERR-01', 'BUG-17 stderr flood is drained while the main thread does not service Synchronize (no OnLine)',
    SUITE_PENDING_FIX, Test_StdErr01_FloodDrainedWithoutHandler);
  RegisterTest('STDERR-02', 'BUG-17 OnLine runs on the reader thread and receives every line',
    SUITE_PENDING_FIX, Test_StdErr02_HandlerRunsOnReaderThread);
end.
