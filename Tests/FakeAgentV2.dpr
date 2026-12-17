program FakeAgentV2;

{$APPTYPE CONSOLE}

{
  FakeAgentV2 - scripted ACP agent for deterministic client tests.

  Usage:
    FakeAgentV2.exe --script=<file.json> [--var NAME=VALUE]... [--seed=N]
                    [--transcript=<path.jsonl>] [--pid-file=<path>]

  The script format is documented in tools/fakeagent/acpscript.py; the
  scenarios live in Tests/scenarios/*.json.

  Exit codes: 0 ok, 2 bad arguments or script, 3 a scripted expectation
  failed, 4 op not implemented, 99 crash how=terminate, other values come
  from the script's exit op. 70 = internal error.
}

uses
  System.SysUtils,
  Winapi.Windows,
  Acp.Test.ScriptEngine in 'Acp.Test.ScriptEngine.pas';

var
  Code: Integer;
  Msg: TBytes;
  Written: DWORD;

begin
  { A crash scenario must end the process, never show an error dialog. }
  SetErrorMode(SEM_FAILCRITICALERRORS or SEM_NOGPFAULTERRORBOX or
    SEM_NOOPENFILEERRORBOX);
  try
    Code := RunFakeAgentV2;
  except
    on E: Exception do
    begin
      Msg := TEncoding.UTF8.GetBytes('FakeAgentV2: internal error: ' +
        E.ClassName + ': ' + E.Message + #10);
      if Length(Msg) > 0 then
        WriteFile(GetStdHandle(STD_ERROR_HANDLE), Msg[0], DWORD(Length(Msg)),
          Written, nil);
      Code := EXIT_SCRIPT_INTERNAL;
    end;
  end;
  { ExitProcess rather than a normal return: the stdin reader thread may
    still be blocked in ReadFile and must not keep the process alive. }
  ExitProcess(Cardinal(Code));
end.
