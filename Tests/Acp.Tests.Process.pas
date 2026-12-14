unit Acp.Tests.Process;

{ Executable lookup tests (BUG-45). AcpFindExecutableInPath takes the PATH
  list as a parameter, so no test changes the process environment. The
  "executables" are empty files in the per-test temporary folder; nothing
  is started.

  Tests registered in SUITE_PENDING_FIX assert the behaviour after the fix
  and are expected to FAIL on the current code. }

interface

implementation

uses
  System.SysUtils, System.IOUtils, Acp.TestFramework, Acp.Process;

const
  TOOL_NAME = 'acp-fake-tool';

type
  TLookupDirs = record
    Empty: string;   { exists, holds nothing }
    WithTool: string; { holds TOOL_NAME.exe }
  end;

function MakeLookupDirs: TLookupDirs;
begin
  Result.Empty := TPath.Combine(TestTempDir, 'a');
  Result.WithTool := TPath.Combine(TestTempDir, 'b');
  ForceDirectories(Result.Empty);
  ForceDirectories(Result.WithTool);
  TFile.WriteAllText(TPath.Combine(Result.WithTool, TOOL_NAME + '.exe'), '');
end;

procedure Test_Proc01_BlankEntryBetweenDirs;
var
  D: TLookupDirs;
begin
  D := MakeLookupDirs;
  CheckEquals(D.WithTool + '\' + TOOL_NAME + '.exe',
    AcpFindExecutableInPath(TOOL_NAME, D.Empty + '; ;' + D.WithTool),
    'a PATH entry made of a blank must be skipped');
end;

procedure Test_Proc02_OnlyWhitespaceEntries;
var
  D: TLookupDirs;
begin
  D := MakeLookupDirs;
  CheckEquals(D.WithTool + '\' + TOOL_NAME + '.exe',
    AcpFindExecutableInPath(TOOL_NAME, ';  ;'#9';' + D.WithTool + ';'),
    'leading, tab-only and trailing empty entries must be skipped');
end;

procedure Test_Proc03_TrailingBackslashAndSpaces;
var
  D: TLookupDirs;
begin
  D := MakeLookupDirs;
  CheckEquals(D.WithTool + '\' + TOOL_NAME + '.exe',
    AcpFindExecutableInPath(TOOL_NAME, ' ' + D.WithTool + '\ '),
    'an entry with a trailing backslash and surrounding spaces');
end;

procedure Test_Proc04_NotFoundReturnsNameUnchanged;
var
  D: TLookupDirs;
begin
  D := MakeLookupDirs;
  CheckEquals('acp-no-such-tool',
    AcpFindExecutableInPath('acp-no-such-tool', D.Empty + ';' + D.WithTool),
    'an unknown name is returned unchanged');
  CheckEquals(TOOL_NAME, AcpFindExecutableInPath(TOOL_NAME, ''),
    'an empty PATH returns the name unchanged');
end;

initialization
  RegisterTest('PROC-01', 'BUG-45 executable lookup skips a blank PATH entry',
    SUITE_PENDING_FIX, Test_Proc01_BlankEntryBetweenDirs);
  RegisterTest('PROC-02', 'BUG-45 executable lookup skips empty and whitespace-only PATH entries',
    SUITE_PENDING_FIX, Test_Proc02_OnlyWhitespaceEntries);
  RegisterTest('PROC-03', 'BUG-45 executable lookup trims entries and accepts a trailing backslash',
    SUITE_DEFAULT, Test_Proc03_TrailingBackslashAndSpaces);
  RegisterTest('PROC-04', 'BUG-45 executable lookup returns an unknown name unchanged',
    SUITE_DEFAULT, Test_Proc04_NotFoundReturnsNameUnchanged);
end.
