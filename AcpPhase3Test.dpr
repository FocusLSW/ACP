program AcpPhase3Test;

{$APPTYPE CONSOLE}

{ Manual check against a real "opencode acp" (not part of the automated
  suite). A missing response raises a timeout (exit code 1); the run only
  counts as passed when the prompt returned a stopReason. }

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.JSON,
  Acp.Types in 'ACP\Acp.Types.pas',
  Acp.Errors in 'ACP\Acp.Errors.pas',
  Acp.JsonUtils in 'ACP\Acp.JsonUtils.pas',
  Acp.Logging in 'ACP\Acp.Logging.pas',
  Acp.Transport in 'ACP\Acp.Transport.pas',
  Acp.StdioTransport in 'ACP\Acp.StdioTransport.pas',
  Acp.Process in 'ACP\Acp.Process.pas',
  Acp.JsonRpc in 'ACP\Acp.JsonRpc.pas';

var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Peer: TAcpJsonRpcPeer;
  InitParams, NewSessionParams, PromptParams: TJSONObject;
  PromptArray: TJSONArray;
  InitResult, NewSessionResult, PromptResult: TJSONObject;
  Logger: IAcpLogger;
  SessionId: string;
  UpdateCount: Integer;
  Lock: TCriticalSection;
  Passed: Boolean;

begin
  ReportMemoryLeaksOnShutdown := True;
  Passed := False;
  try
    Writeln('=== ACP Phase 3 Test (JSON-RPC) ===');
    Writeln;

    Logger := TAcpConsoleLogger.Create;
    Logger.LogPayloads := False;
    Logger.Log(llInfo, 'Phase 3 test starting');

    Config := TAcpProcessConfig.Default;
    Config.Executable := 'opencode';
    Config.Arguments := ['acp'];
    Config.WorkingDirectory := GetCurrentDir;
    Config.StartupTimeoutMs := 30000;
    Config.ShutdownTimeoutMs := 5000;

    Lock := TCriticalSection.Create;
    try
      Writeln('Starting opencode acp...');
      Proc := TAcpProcess.Create(Config, Logger);
      try
        Proc.Start;
        Writeln('Process started PID=', Proc.ProcessId);

        Peer := TAcpJsonRpcPeer.Create(Proc.GetTransport, Logger);
        try
          Peer.Start;

          { Register notification handler for session/update }
          UpdateCount := 0;
          Peer.RegisterNotificationHandler('session/update',
            procedure(const Params: TJSONObject)
            var
              SId: string;
              UpdateKind: string;
              UpdateObj: TJSONObject;
            begin
              if TryGetString(Params, 'sessionId', SId) then
                ;
              if TryGetObject(Params, 'update', UpdateObj) then
              begin
                TryGetString(UpdateObj, 'sessionUpdate', UpdateKind);
                Lock.Enter;
                try
                  Inc(UpdateCount);
                  var Msg: string := '';
                  if UpdateKind = 'agent_message_chunk' then
                  begin
                    var ContentObj: TJSONObject;
                    if TryGetObject(UpdateObj, 'content', ContentObj) then
                      TryGetString(ContentObj, 'text', Msg);
                    Writeln('  UPDATE [', UpdateCount, '] agent_message_chunk: ', Copy(Msg, 1, 100));
                  end
                  else if UpdateKind = 'available_commands_update' then
                    Writeln('  UPDATE [', UpdateCount, '] available_commands_update')
                  else if UpdateKind = 'usage_update' then
                    Writeln('  UPDATE [', UpdateCount, '] usage_update')
                  else
                    Writeln('  UPDATE [', UpdateCount, '] ', UpdateKind);
                finally
                  Lock.Leave;
                end;
              end;
            end);

          { 1. Initialize }
          Writeln;
          Writeln('Sending initialize...');
          InitParams := TJSONObject.Create;
          InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
          InitParams.AddPair('clientCapabilities', TJSONObject.Create);
          var ClientInfo := TJSONObject.Create;
          ClientInfo.AddPair('name', 'delphi-acp-phase3');
          ClientInfo.AddPair('version', '0.1.0');
          InitParams.AddPair('clientInfo', ClientInfo);

          InitResult := Peer.SendRequest('initialize', InitParams, 30000);
          try
            var ProtocolVer: Int64;
            TryGetInt(InitResult, 'protocolVersion', ProtocolVer);
            Writeln('Initialize OK - Protocol version: ', ProtocolVer);

            var AgentInfo: TJSONObject;
            if TryGetObject(InitResult, 'agentInfo', AgentInfo) then
            begin
              var AName, AVer: string;
              TryGetString(AgentInfo, 'name', AName);
              TryGetString(AgentInfo, 'version', AVer);
              Writeln('Agent: ', AName, ' v', AVer);
            end;

            var AgentCaps: TJSONObject;
            if TryGetObject(InitResult, 'agentCapabilities', AgentCaps) then
            begin
              var LoadSession: Boolean;
              if TryGetBool(AgentCaps, 'loadSession', LoadSession) then
                Writeln('  loadSession: ', LoadSession);
            end;
          finally
            InitResult.Free;
          end;

          { 2. session/new }
          Writeln;
          Writeln('Sending session/new...');
          NewSessionParams := TJSONObject.Create;
          NewSessionParams.AddPair('cwd', GetCurrentDir);
          NewSessionParams.AddPair('mcpServers', TJSONArray.Create);

          NewSessionResult := Peer.SendRequest('session/new', NewSessionParams, 30000);
          try
            SessionId := RequireString(NewSessionResult, 'sessionId');
            Writeln('Session created: ', SessionId);
          finally
            NewSessionResult.Free;
          end;

          { 3. session/prompt }
          Writeln;
          Writeln('Sending session/prompt...');
          PromptParams := TJSONObject.Create;
          PromptParams.AddPair('sessionId', SessionId);
          PromptArray := TJSONArray.Create;
          PromptArray.Add(TJSONObject.Create.AddPair('type', 'text').AddPair('text', 'Reply exactly: ACP connection OK'));
          PromptParams.AddPair('prompt', PromptArray);

          PromptResult := Peer.SendRequest('session/prompt', PromptParams, 120000);
          try
            var StopReason: string;
            TryGetString(PromptResult, 'stopReason', StopReason);
            Writeln;
            Writeln('Prompt completed - stopReason: ', StopReason);
            Passed := StopReason <> '';
            if not Passed then
              Writeln('ERROR: prompt response has no stopReason');

            var UsageObj: TJSONObject;
            if TryGetObject(PromptResult, 'usage', UsageObj) then
            begin
              var InTokens, OutTokens: Int64;
              TryGetInt(UsageObj, 'inputTokens', InTokens);
              TryGetInt(UsageObj, 'outputTokens', OutTokens);
              Writeln('Usage: input=', InTokens, ' output=', OutTokens);
            end;
          finally
            PromptResult.Free;
          end;

          Writeln;
          Writeln('Total updates received: ', UpdateCount);
        finally
          Peer.Stop;
          Peer.Free;
        end;
      finally
        Proc.Stop(5000);
        Proc.Free;
      end;
    finally
      Lock.Free;
    end;

    Writeln;
    if Passed then
    begin
      Writeln('Phase 3 test PASSED');
      ExitCode := 0;
    end
    else
    begin
      Writeln('Phase 3 test FAILED');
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
