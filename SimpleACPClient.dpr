program SimpleACPClient;

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.Classes,
  System.JSON,
  Acp.Types in 'ACP\Acp.Types.pas',
  Acp.Errors in 'ACP\Acp.Errors.pas',
  Acp.JsonUtils in 'ACP\Acp.JsonUtils.pas',
  Acp.Logging in 'ACP\Acp.Logging.pas',
  Acp.Transport in 'ACP\Acp.Transport.pas',
  Acp.StdioTransport in 'ACP\Acp.StdioTransport.pas',
  Acp.Process in 'ACP\Acp.Process.pas',
  Acp.JsonRpc in 'ACP\Acp.JsonRpc.pas',
  Acp.Events in 'ACP\Acp.Events.pas',
  Acp.Protocol in 'ACP\Acp.Protocol.pas',
  Acp.Session in 'ACP\Acp.Session.pas',
  Acp.Permissions in 'ACP\Acp.Permissions.pas',
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas';

var
  Agent: TAcpAgent;
  Session: TAcpSession;
  Result: TAcpPromptResult;
  ProjectPath: string;

begin
  try
    ProjectPath := GetCurrentDir;
    if ParamCount > 0 then
      ProjectPath := ExpandFileName(ParamStr(1));

    Writeln('SimpleACPClient - Minimal ACP Example');
    Writeln('Project: ', ProjectPath);
    Writeln;

    Agent := TAcpAgent.Create;
    try
      Agent.Start;

      Session := Agent.NewSession(ProjectPath);

      Session.OnEvent :=
        procedure(const Event: TAcpEvent)
        begin
          if Event.Kind = aekAgentMessageChunk then
            Write((Event as TAcpAgentMessageEvent).Text);
        end;

      Writeln('Sending prompt...');
      Result := Session.Prompt('Reply exactly: ACP connection OK', 120000);
      try
        Writeln;
        Writeln;
        Writeln('Stop reason: ', StopReasonToString(Result.StopReason));
      finally
        Result.Free;
      end;

      Agent.Stop;
    finally
      Agent.Free;
    end;

    Writeln('Done.');
  except
    on E: Exception do
    begin
      Writeln('ERROR: ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
