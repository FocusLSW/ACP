unit Acp.Tests.Logging;

{ TAcpConsoleLogger output tests (BUG-44).

  LOG-01 swaps the process standard handles for temporary files with
  SetStdHandle, logs one line and checks what reached each file. This
  covers the redirected (file / pipe) write path. Writing to a real
  console window cannot be read back in-process; that path is checked
  manually as described in the Windows validation guide.

  The standard handles are process-wide. Lines that other threads log while
  they are redirected may land in the capture files, so the checks look
  only at lines carrying the test's own marker. Running these tests with
  --isolate keeps the capture files free of such lines. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.IOUtils, Winapi.Windows,
  Acp.TestFramework, Acp.Logging;

function CreateCaptureFile(const Path: string): THandle;
begin
  Result := CreateFile(PChar(Path), GENERIC_WRITE, FILE_SHARE_READ, nil,
    CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Result = INVALID_HANDLE_VALUE then
    raise Exception.CreateFmt('Cannot create capture file %s (error %d)',
      [Path, GetLastError]);
end;

procedure Test_Log01_WritesWholeUtf8LineToStdErr;
const
  MARKER = 'bug44-marker';
  MESSAGE_TEXT = 'h'#$00E9'llo '#$4E16#$754C' ' + MARKER;
var
  OutPath, ErrPath: string;
  OutFile, ErrFile: THandle;
  SavedOut, SavedErr: THandle;
  Logger: IAcpLogger;
  ErrBytes, OutBytes: TBytes;
  ErrText, OutText: string;
  Lines: TStringList;
  MarkerLines, I: Integer;
begin
  OutPath := TPath.Combine(TestTempDir, 'stdout.txt');
  ErrPath := TPath.Combine(TestTempDir, 'stderr.txt');
  SavedOut := GetStdHandle(STD_OUTPUT_HANDLE);
  SavedErr := GetStdHandle(STD_ERROR_HANDLE);
  OutFile := CreateCaptureFile(OutPath);
  try
    ErrFile := CreateCaptureFile(ErrPath);
    try
      Check(SetStdHandle(STD_OUTPUT_HANDLE, OutFile), 'redirect stdout');
      try
        Check(SetStdHandle(STD_ERROR_HANDLE, ErrFile), 'redirect stderr');
        try
          Logger := TAcpConsoleLogger.Create;
          Logger.Log(llWarn, MESSAGE_TEXT);
          Logger := nil;
        finally
          SetStdHandle(STD_ERROR_HANDLE, SavedErr);
        end;
      finally
        SetStdHandle(STD_OUTPUT_HANDLE, SavedOut);
      end;
    finally
      CloseHandle(ErrFile);
    end;
  finally
    CloseHandle(OutFile);
  end;

  ErrBytes := TFile.ReadAllBytes(ErrPath);
  OutBytes := TFile.ReadAllBytes(OutPath);
  OutText := TEncoding.UTF8.GetString(OutBytes);
  CheckEquals(0, Pos(MARKER, OutText),
    'nothing may be written to stdout, got: ' + OutText);
  Check(Length(ErrBytes) > 0, 'the log line must be written to stderr');
  ErrText := TEncoding.UTF8.GetString(ErrBytes);
  Check(Pos('[WARN] ' + MESSAGE_TEXT + #13#10, ErrText) > 0,
    'stderr must hold the whole message as UTF-8, ending with CR LF, got: ' +
    ErrText);
  { Another thread of the test process may log to stderr while it is
    redirected, so count only the lines that carry the marker. }
  Lines := TStringList.Create;
  try
    Lines.Text := ErrText;
    MarkerLines := 0;
    for I := 0 to Lines.Count - 1 do
      if Pos(MARKER, Lines[I]) > 0 then
        Inc(MarkerLines);
  finally
    Lines.Free;
  end;
  CheckEquals(1, MarkerLines, 'exactly one line per Log call');
end;

procedure Test_Log02_NoStdErrHandleIsHarmless;
const
  MARKER_NONE = 'bug44-no-stderr-marker';
  MARKER_BACK = 'bug44-stderr-back-marker';
var
  OutPath, ErrPath: string;
  OutFile, ErrFile: THandle;
  SavedOut, SavedErr: THandle;
  Logger: IAcpLogger;
  OutText, ErrText: string;
begin
  { GUI processes have no standard error handle. Log must not raise, and it
    must not fall back to stdout (the protocol channel of an agent). Once a
    handle is there again, the same logger writes to it. }
  OutPath := TPath.Combine(TestTempDir, 'stdout.txt');
  ErrPath := TPath.Combine(TestTempDir, 'stderr.txt');
  SavedOut := GetStdHandle(STD_OUTPUT_HANDLE);
  SavedErr := GetStdHandle(STD_ERROR_HANDLE);
  OutFile := CreateCaptureFile(OutPath);
  try
    ErrFile := CreateCaptureFile(ErrPath);
    try
      Check(SetStdHandle(STD_OUTPUT_HANDLE, OutFile), 'redirect stdout');
      try
        if not SetStdHandle(STD_ERROR_HANDLE, INVALID_HANDLE_VALUE) then
          Skip('SetStdHandle refused INVALID_HANDLE_VALUE on this system');
        try
          Logger := TAcpConsoleLogger.Create;
          Logger.Log(llError, MARKER_NONE);
          Check(SetStdHandle(STD_ERROR_HANDLE, ErrFile), 'redirect stderr');
          Logger.Log(llError, MARKER_BACK);
          Logger := nil;
        finally
          SetStdHandle(STD_ERROR_HANDLE, SavedErr);
        end;
      finally
        SetStdHandle(STD_OUTPUT_HANDLE, SavedOut);
      end;
    finally
      CloseHandle(ErrFile);
    end;
  finally
    CloseHandle(OutFile);
  end;

  OutText := TEncoding.UTF8.GetString(TFile.ReadAllBytes(OutPath));
  ErrText := TEncoding.UTF8.GetString(TFile.ReadAllBytes(ErrPath));
  CheckEquals(0, Pos(MARKER_NONE, OutText),
    'without a stderr handle the line must not go to stdout, got: ' + OutText);
  CheckEquals(0, Pos(MARKER_NONE, ErrText),
    'the line logged without a stderr handle must be dropped, got: ' + ErrText);
  Check(Pos('[ERROR] ' + MARKER_BACK, ErrText) > 0,
    'after stderr is back the same logger must write to it, got: ' + ErrText);
end;

initialization
  RegisterTest('LOG-01', 'BUG-44 console logger writes the whole UTF-8 line to stderr, nothing to stdout',
    SUITE_DEFAULT, Test_Log01_WritesWholeUtf8LineToStdErr);
  RegisterTest('LOG-02', 'BUG-44 console logger without a stderr handle does not raise',
    SUITE_DEFAULT, Test_Log02_NoStdErrHandleIsHarmless);
end.
