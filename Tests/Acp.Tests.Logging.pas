unit Acp.Tests.Logging;

{ TAcpConsoleLogger output tests (BUG-44).

  LOG-01 swaps the process standard handles for temporary files with
  SetStdHandle, logs one line and checks what reached each file. This
  covers the redirected (file / pipe) write path. Writing to a real
  console window cannot be read back in-process; that path is checked
  manually as described in the Windows validation guide.

  Tests registered in SUITE_PENDING_FIX assert the behaviour after the fix
  and are expected to FAIL on the current code. }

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
  MESSAGE_TEXT = 'h'#$00E9'llo '#$4E16#$754C' bug44-marker';
var
  OutPath, ErrPath: string;
  OutFile, ErrFile: THandle;
  SavedOut, SavedErr: THandle;
  Logger: IAcpLogger;
  ErrBytes, OutBytes: TBytes;
  ErrText: string;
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
  CheckEquals(0, Length(OutBytes), 'nothing may be written to stdout');
  Check(Length(ErrBytes) > 0, 'the log line must be written to stderr');
  ErrText := TEncoding.UTF8.GetString(ErrBytes);
  Check(Pos('[WARN] ' + MESSAGE_TEXT, ErrText) > 0,
    'stderr must hold the whole message as UTF-8, got: ' + ErrText);
  Check((Length(ErrText) >= 2) and (Copy(ErrText, Length(ErrText) - 1, 2) = #13#10),
    'the line must end with CR LF');
  CheckEquals(1, Length(ErrText) - Length(StringReplace(ErrText, #10, '', [rfReplaceAll])),
    'exactly one line per Log call');
end;

procedure Test_Log02_NoStdErrHandleIsHarmless;
var
  SavedErr: THandle;
  Logger: IAcpLogger;
begin
  { GUI processes have no standard error handle; Log must not raise. }
  SavedErr := GetStdHandle(STD_ERROR_HANDLE);
  if not SetStdHandle(STD_ERROR_HANDLE, INVALID_HANDLE_VALUE) then
    Skip('SetStdHandle refused INVALID_HANDLE_VALUE on this system');
  try
    Logger := TAcpConsoleLogger.Create;
    Logger.Log(llError, 'no stderr');
    Logger := nil;
  finally
    SetStdHandle(STD_ERROR_HANDLE, SavedErr);
  end;
  Check(True, 'Log returned without raising');
end;

initialization
  RegisterTest('LOG-01', 'BUG-44 console logger writes the whole UTF-8 line to stderr, nothing to stdout',
    SUITE_PENDING_FIX, Test_Log01_WritesWholeUtf8LineToStdErr);
  RegisterTest('LOG-02', 'BUG-44 console logger without a stderr handle does not raise',
    SUITE_DEFAULT, Test_Log02_NoStdErrHandleIsHarmless);
end.
