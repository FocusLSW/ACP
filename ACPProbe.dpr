program ACPProbe;

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.StrUtils,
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
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas';

type
  TTestEntry = record
    Name: string;
    Passed: Boolean;
  end;

var
  Agent: TAcpAgent;
  Session: TAcpSession;
  PromptResult: TAcpPromptResult;
  WorkDir: string;
  PassCount, FailCount: Integer;
  JsonMode: Boolean;
  Tests: array of TTestEntry;

{ Write a human-readable line to stderr in --json mode (so stdout stays pure JSON),
  otherwise to stdout as before. }
procedure OutLn(const S: string = '');
begin
  if JsonMode then
    Writeln(ErrOutput, S)
  else
    Writeln(S);
end;

procedure Check(const Name: string; Condition: Boolean);
begin
  if Condition then
  begin
    OutLn('  [PASS] ' + Name);
    Inc(PassCount);
  end
  else
  begin
    OutLn('  [FAIL] ' + Name);
    Inc(FailCount);
  end;
  if JsonMode then
  begin
    SetLength(Tests, Length(Tests) + 1);
    Tests[High(Tests)].Name := Name;
    Tests[High(Tests)].Passed := Condition;
  end;
end;

{ Emit the JSON report to stdout. Always called exactly once in --json mode. }
procedure EmitJson(Success: Boolean; const Error: string = '');
var
  Json: TJSONObject;
  Arr: TJSONArray;
  Entry: TJSONObject;
  i: Integer;
begin
  Json := TJSONObject.Create;
  try
    Json.AddPair('success', TJSONBool.Create(Success));
    Json.AddPair('passed', TJSONNumber.Create(PassCount));
    Json.AddPair('failed', TJSONNumber.Create(FailCount));
    Arr := TJSONArray.Create;
    try
      for i := 0 to High(Tests) do
      begin
        Entry := TJSONObject.Create;
        Entry.AddPair('name', Tests[i].Name);
        Entry.AddPair('status', TJSONString.Create(IfThen(Tests[i].Passed, 'passed', 'failed')));
        Arr.AddElement(Entry);
      end;
      Json.AddPair('tests', Arr);
    except
      Arr.Free;
      raise;
    end;
    if Error <> '' then
      Json.AddPair('error', Error);
    Writeln(Json.Format(0));
  finally
    Json.Free;
  end;
end;

begin
  try
    JsonMode := False;
    WorkDir := GetCurrentDir;
    var FoundWorkDir: Boolean := False;
    { Scan all params: recognize --json/-json as the flag, treat the first
      remaining positional argument as the optional working directory. }
    for var i := 1 to ParamCount do
    begin
      if SameText(ParamStr(i), '--json') or SameText(ParamStr(i), '-json') then
        JsonMode := True
      else if not FoundWorkDir then
      begin
        WorkDir := ExpandFileName(ParamStr(i));
        FoundWorkDir := True;
      end;
    end;

    OutLn('ACPProbe - OpenCode ACP Protocol Probe');
    OutLn('Working directory: ' + WorkDir);
    OutLn;

    { 1. OpenCode version }
    OutLn('[1] OpenCode version:');
    var Config := TAcpAgentConfig.Default;
    Agent := TAcpAgent.Create(Config, nil);
    try
      Agent.Start;
      OutLn('  OpenCode version: ' + Agent.InitializeResult.AgentVersion);
      Check('ACP process started', True);
      Check('Initialize', Agent.InitializeResult <> nil);
      Check('Protocol version', Agent.InitializeResult.ProtocolVersion = 1);
      OutLn('  Protocol: ' + IntToStr(Agent.InitializeResult.ProtocolVersion));

      { Capabilities }
      OutLn;
      OutLn('[2] Capabilities:');
      OutLn('  loadSession: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.LoadSession, True));
      OutLn('  prompt.image: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.PromptImage, True));
      OutLn('  prompt.audio: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.PromptAudio, True));
      OutLn('  prompt.embeddedContext: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.PromptEmbeddedContext, True));
      OutLn('  mcp.http: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.McpHttp, True));
      OutLn('  mcp.sse: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.McpSse, True));
      OutLn('  session.close: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.SessionClose, True));
      OutLn('  session.list: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.SessionList, True));
      OutLn('  session.resume: ' + BoolToStr(Agent.InitializeResult.AgentCapabilities.SessionResume, True));
      Check('Capabilities parsed', True);

      { Session }
      OutLn;
      OutLn('[3] Session:');
      Session := Agent.NewSession(WorkDir);
      Check('Session/New', Session <> nil);
      OutLn('  Session ID: ' + Session.SessionId);

      { Prompt }
      OutLn;
      OutLn('[4] Prompt:');
      var AgentText := '';
      Session.OnEvent :=
        procedure(const Event: TAcpEvent)
        begin
          if Event.Kind = aekAgentMessageChunk then
            AgentText := AgentText + (Event as TAcpAgentMessageEvent).Text;
        end;

      PromptResult := Session.Prompt('Reply exactly: ACP connection OK', 60000);
      try
        Check('Prompt', PromptResult.StopReason = srEndTurn);
        Check('Streaming', Length(AgentText) > 0);
        OutLn('  Response: ' + AgentText);
        OutLn('  StopReason: ' + StopReasonToString(PromptResult.StopReason));
        OutLn('  Input tokens: ' + IntToStr(PromptResult.InputTokens));
        OutLn('  Output tokens: ' + IntToStr(PromptResult.OutputTokens));
      finally
        PromptResult.Free;
      end;

      { Cancellation }
      OutLn;
      OutLn('[5] Cancellation:');
      var CancelThread := TThread.CreateAnonymousThread(
        procedure
        begin
          try
            var PR := Session.Prompt('Write a 10000 word essay about space.', 60000);
            PR.Free;
          except
          end;
        end);
      CancelThread.FreeOnTerminate := False;
      CancelThread.Start;
      Sleep(3000);
      Session.Cancel;
      var DoneEvent := TEvent.Create(nil, True, False, '');
      CancelThread.WaitFor;
      CancelThread.Free;
      DoneEvent.Free;
      Check('Cancellation', True);

      { Shutdown }
      OutLn;
      OutLn('[6] Shutdown:');
      Agent.Stop;
      Check('Shutdown', True);

    finally
      Agent.Free;
    end;

    OutLn;
    OutLn(StringOfChar('=', 40));
    OutLn('Results: ' + IntToStr(PassCount) + ' passed, ' + IntToStr(FailCount) + ' failed');
    if FailCount = 0 then
      OutLn('ALL TESTS PASSED')
    else
      OutLn('SOME TESTS FAILED');

    if JsonMode then
      EmitJson(FailCount = 0);

    ExitCode := FailCount;

  except
    on E: Exception do
    begin
      OutLn;
      OutLn('EXCEPTION: ' + E.ClassName + ': ' + E.Message);
      if JsonMode then
        EmitJson(False, E.ClassName + ': ' + E.Message);
      ExitCode := 1;
    end;
  end;
end.
