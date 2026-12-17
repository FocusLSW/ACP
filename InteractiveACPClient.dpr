program InteractiveACPClient;

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.Classes,
  System.JSON,
  System.SyncObjs,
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
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas',
  Acp.ModelPolicy in 'ACP\Acp.ModelPolicy.pas';

var
  Agent: TAcpAgent;
  Session: TAcpSession;
  PromptResult: TAcpPromptResult;
  WorkDir: string;
  LogDir: string;
  Input: string;
  Running: Boolean;
  PermMode: TAcpPermissionMode;
  ModelId: string;
  ModelPolicy: TAcpModelPolicy;
  PromptTimeoutMs: Cardinal;
  i: Integer;
  OnEventHandler: TAcpEventCallback;

begin
  try
    WorkDir := GetCurrentDir;
    LogDir := '';
    PermMode := pmFullAccess;
    ModelId := '';
    PromptTimeoutMs := 300000;
    for i := 1 to ParamCount do
    begin
      var arg := ParamStr(i);
      if arg.StartsWith('--perm=', True) then
        PermMode := PermissionModeFromString(arg.Substring(7))
      else if arg.StartsWith('--logdir=', True) then
        LogDir := ExpandFileName(arg.Substring(9))
      else if arg.StartsWith('--timeout=', True) then
      begin
        var ts := arg.Substring(10);
        var tv: Int64;
        if TryStrToInt64(ts, tv) and (tv > 0) then
          PromptTimeoutMs := Cardinal(tv)
        else
        begin
          PromptTimeoutMs := 300000;
          Writeln('WARNING: invalid --timeout value "', ts, '", falling back to 300000');
        end;
      end
      else if arg.StartsWith('--model=', True) then
        ModelId := arg.Substring(8)
      else if arg.StartsWith('--model-policy=', True) then
      begin
        { Consumed by TryLoadDefaultModelPolicy. }
      end
      else if WorkDir = GetCurrentDir then
        WorkDir := ExpandFileName(arg);
    end;

    Writeln('InteractiveACPClient - OpenCode ACP Interactive Console');
    Writeln('Working directory: ', WorkDir);
    if LogDir = '' then
      LogDir := ExpandFileName(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'logs');
    Writeln('Audit log dir: ', LogDir);
    Writeln('Permission mode: ', PermissionModeToString(PermMode));
    Writeln;
    Writeln('Commands:');
    Writeln('  /exit     - Exit');
    Writeln('  /cancel   - Cancel current prompt');
    Writeln('  /new      - Create new session');
    Writeln('  /status   - Show status');
    Writeln('  <text>    - Send prompt to agent');
  Writeln('  --perm=ReadOnly|WorkspaceWrite|FullAccess  (select permission mode)');
  Writeln('  --model=<id>   (model to use, e.g. fos-ai/kimi-k3; default: agent default)');
  Writeln('  --model-policy=<path>  (model availability policy JSON)');
  Writeln('  --timeout=<ms>  (prompt timeout in ms, default 300000 = 5 min)');
  Writeln('  --logdir=<path>  (audit log directory, default: <exe>\logs\)');
    Writeln;

    var Config := TAcpAgentConfig.Default;
    Config.WorkingDirectory := WorkDir;
    Config.WorkspaceRoot := WorkDir;
    Config.PermissionMode := PermMode;
    Config.AuditLogDir := LogDir;
    Agent := TAcpAgent.Create(Config, nil);
    try
      { When a mode-based policy is wanted, install it explicitly so decisions
        are enforced even before the first request_permission arrives. }
      Agent.PermissionPolicy := TAcpModeBasedPermissionPolicy.Create(PermMode, WorkDir);
      Agent.Start;
      Writeln('Connected to ', Agent.InitializeResult.AgentName,
        ' v', Agent.InitializeResult.AgentVersion);
      if Assigned(Agent.AuditLog) then
        Writeln('Audit log: ', Agent.AuditLog.FilePath);
      Writeln;

      Session := Agent.NewSession(WorkDir);
      Writeln('Session: ', Session.SessionId);

      var CfgOpts := Session.ConfigOptions;
      for var ci := 0 to High(CfgOpts) do
        if SameText(CfgOpts[ci].Id, 'model') then
        begin
          Writeln('Model: ', CfgOpts[ci].CurrentValue);
          Break;
        end;

      if ModelId <> '' then
      begin
        ModelPolicy := TryLoadDefaultModelPolicy;
        try
          if ModelPolicy.Loaded then
            Writeln('Model policy: ', ModelPolicy.ConfigPath);
          if not ModelPolicy.IsModelAllowed(ModelId) then
          begin
            Writeln('ERROR: ', ModelPolicy.GetBlockReason(ModelId));
            Writeln('Available models (not blocked):');
            var Allowed := ModelPolicy.GetAllowedModelValues(Session.ConfigOptions);
            for var ai := 0 to High(Allowed) do
              Writeln('  ', Allowed[ai].Value, '  (', Allowed[ai].Name, ')');
            Agent.Stop;
            ExitCode := 1;
          end
          else
          begin
            Writeln('Setting model to: ', ModelId);
            Session.SetConfigOption('model', ModelId);
            CfgOpts := Session.ConfigOptions;
            for var ci := 0 to High(CfgOpts) do
              if SameText(CfgOpts[ci].Id, 'model') then
              begin
                if SameText(CfgOpts[ci].CurrentValue, ModelId) then
                  Writeln('Model set OK')
                else
                  Writeln('WARNING: model is "', CfgOpts[ci].CurrentValue,
                    '" after setting "', ModelId, '"');
                Break;
              end;
          end;
        finally
          ModelPolicy.Free;
        end;
        if ExitCode = 1 then Exit;
      end;

      Writeln;

      OnEventHandler :=
        procedure(const Event: TAcpEvent)
        begin
          case Event.Kind of
            aekAgentMessageChunk:
              Write((Event as TAcpAgentMessageEvent).Text);
            aekToolCall, aekToolCallUpdate:
              begin
                var TE := Event as TAcpToolCallEvent;
                Writeln;
                Writeln('  [Tool: ', TE.Title, ']');
              end;
            aekUsageUpdate:
              begin
                var UE := Event as TAcpUsageUpdateEvent;
                Writeln;
                Writeln('  [Usage: ', UE.Used, '/', UE.Size, ']');
              end;
            aekPlan:
              Writeln('  [Plan update]');
            aekConfigOptionUpdate:
              begin
                var COpts := (Event as TAcpConfigOptionUpdateEvent).ConfigOptions;
                for var ci := 0 to High(COpts) do
                  if SameText(COpts[ci].Id, 'model') then
                  begin
                    Writeln;
                    Writeln('  [Model changed to: ', COpts[ci].CurrentValue, ']');
                    Break;
                  end;
              end;
          else
            { Known-but-unhandled and genuinely unknown events: print a readable
              name plus a short diagnostic summary instead of an opaque ordinal. }
            Writeln('  [Event: ', AcpEventKindToString(Event.Kind), '] ',
              DescribeAcpEvent(Event));
          end;
        end;
      Session.OnEvent := OnEventHandler;

      Running := True;
      while Running do
      begin
        Write('ACP> ');
        Readln(Input);
        Input := Trim(Input);

        if Input = '' then Continue;

        if Input = '/exit' then
          Running := False
        else if Input = '/cancel' then
        begin
          Session.Cancel;
          Writeln('Cancelled.');
        end
        else if Input = '/new' then
        begin
          { Sessions are owned by the agent: close through it (never Free). }
          try
            Agent.CloseSession(Session);
            Session := Agent.NewSession(WorkDir);
            Session.OnEvent := OnEventHandler;
            Writeln('New session: ', Session.SessionId);
          except
            on E: Exception do
            begin
              Writeln('ERROR: /new failed: ', E.Message);
              { Without a session the loop cannot continue. }
              if Session = nil then
                Running := False;
            end;
          end;
        end
        else if Input = '/status' then
        begin
          Writeln('Agent state: ', AgentStateToString(Agent.GetState));
          Writeln('Session state: ', SessionStateToString(Session.GetState));
          Writeln('Session ID: ', Session.SessionId);
          Writeln('Permission mode: ', PermissionModeToString(PermMode));
        end
        else
        begin
          try
            PromptResult := Session.Prompt(Input, PromptTimeoutMs);
            try
              Writeln;
              Writeln;
              Writeln('--- StopReason: ', StopReasonToString(PromptResult.StopReason),
                ' | Tokens: in=', PromptResult.InputTokens, ' out=', PromptResult.OutputTokens, ' ---');
            finally
              PromptResult.Free;
            end;
          except
            on E: EAcpTimeoutError do
              Writeln('ERROR: Request timed out');
            on E: Exception do
              Writeln('ERROR: ', E.Message);
          end;
          Writeln;
        end;
      end;

      Agent.Stop;
    finally
      Agent.Free;
    end;

    Writeln('Goodbye.');
  except
    on E: Exception do
    begin
      Writeln;
      Writeln('EXCEPTION: ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
