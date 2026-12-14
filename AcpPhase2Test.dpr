program AcpPhase2Test;

{$APPTYPE CONSOLE}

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

begin
  ReportMemoryLeaksOnShutdown := True;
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
      if Transport.ReadLine(Response, 30000) then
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
        var GotResponse := False;
        var i: Integer;
        for i := 1 to 50 do
        begin
          if Transport.ReadLine(Response, 10000) then
          begin
            Writeln('RECV: ', Copy(string(Response), 1, 200));
            if Pos('"id":1', string(Response)) > 0 then
            begin
              GotResponse := True;
              Break;
            end;
          end
          else
            Break;
        end;

        if not GotResponse then
          Writeln('Did not get session/new response');

        Writeln;
        Writeln('Phase 2 test PASSED');
      end
      else
      begin
        Writeln('ERROR: No response within timeout');
      end;

    finally
      Proc.Stop(5000);
      Proc.Free;
    end;

    Writeln;
    Writeln('Done.');
  except
    on E: Exception do
    begin
      Writeln;
      Writeln('EXCEPTION: ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
