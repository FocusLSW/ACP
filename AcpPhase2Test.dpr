program AcpPhase2Test;

{$APPTYPE CONSOLE}

{ Manual check against a real "opencode acp" (not part of the automated
  suite). Exit code 0 only when both the initialize and the session/new
  responses arrived; 1 otherwise. }

uses
  System.SysUtils,
  System.Classes,
  Acp.Types in 'ACP\Acp.Types.pas',
  Acp.Errors in 'ACP\Acp.Errors.pas',
  Acp.JsonUtils in 'ACP\Acp.JsonUtils.pas',
  Acp.Logging in 'ACP\Acp.Logging.pas',
  Acp.Transport in 'ACP\Acp.Transport.pas',
  Acp.StdioTransport in 'ACP\Acp.StdioTransport.pas',
  Acp.Process in 'ACP\Acp.Process.pas';

var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Transport: IAcpTransport;
  InitMsg: UTF8String;
  Response: UTF8String;
  Logger: IAcpLogger;
  GotResponse, Passed: Boolean;
  i: Integer;

begin
  ReportMemoryLeaksOnShutdown := True;
  Passed := False;
  try
    Writeln('=== ACP Phase 2 Test ===');
    Writeln;

    Logger := TAcpConsoleLogger.Create;
    Logger.LogPayloads := True;

    Config := TAcpProcessConfig.Default;
    Config.Executable := 'opencode';
    Config.Arguments := ['acp'];
    Config.WorkingDirectory := GetCurrentDir;
    Config.StartupTimeoutMs := 30000;
    Config.ShutdownTimeoutMs := 5000;

    Writeln('Starting opencode acp...');
    Proc := TAcpProcess.Create(Config, Logger);
    try
      Proc.Start;
      Writeln('Process started PID=', Proc.ProcessId);

      Transport := Proc.GetTransport;
      Writeln('Transport connected:', Transport.IsConnected);

      { Send initialize request }
      InitMsg := UTF8String('{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{},"clientInfo":{"name":"delphi-acp-test","version":"0.1.0"}}}');
      Writeln('Sending initialize...');
      Transport.SendLine(InitMsg);

      { Read response - wait up to 30 seconds }
      if not Transport.ReadLine(Response, 30000) then
        Writeln('ERROR: No initialize response within timeout')
      else if (Pos('"id":0', string(Response)) = 0) or (Pos('"result"', string(Response)) = 0) then
      begin
        Writeln('ERROR: first line is not a successful initialize response:');
        Writeln(string(Response));
      end
      else
      begin
        Writeln('Response received:');
        Writeln(string(Response));
        Writeln;

        { Send session/new }
        InitMsg := UTF8String('{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"' +
          StringReplace(GetCurrentDir, '\', '\\', [rfReplaceAll]) +
          '","mcpServers":[]}}');
        Writeln('Sending session/new...');
        Transport.SendLine(InitMsg);

        { Read session/new response (might get notifications first) }
        GotResponse := False;
        for i := 1 to 50 do
        begin
          if Transport.ReadLine(Response, 10000) then
          begin
            Writeln('RECV: ', Copy(string(Response), 1, 200));
            if Pos('"id":1', string(Response)) > 0 then
            begin
              GotResponse := Pos('"result"', string(Response)) > 0;
              if not GotResponse then
                Writeln('ERROR: session/new returned an error');
              Break;
            end;
          end
          else
            Break;
        end;

        if GotResponse then
          Passed := True
        else
          Writeln('ERROR: Did not get a session/new response');
      end;

    finally
      Transport := nil;
      Proc.Stop(5000);
      Proc.Free;
    end;

    Writeln;
    if Passed then
    begin
      Writeln('Phase 2 test PASSED');
      ExitCode := 0;
    end
    else
    begin
      Writeln('Phase 2 test FAILED');
      ExitCode := 1;
    end;
  except
    on E: Exception do
    begin
      Writeln;
      Writeln('EXCEPTION: ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
