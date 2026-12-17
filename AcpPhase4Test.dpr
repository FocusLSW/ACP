program AcpPhase4Test;

{$APPTYPE CONSOLE}

{ Manual check against a real "opencode acp" (not part of the automated
  suite). Exit code 0 only when the first prompt returned a known stopReason
  and the cancelled prompt returned in time; 1 otherwise. }

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.JSON,
  System.Threading,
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
  PromptResult: TAcpPromptResult;
  Logger: IAcpLogger;
  AgentText: string;
  Passed, CancelOk: Boolean;

begin
  ReportMemoryLeaksOnShutdown := True;
  Passed := False;
  CancelOk := False;
  try
    Writeln('=== ACP Phase 4 Test (Agent + Session) ===');
    Writeln;

    Logger := TAcpConsoleLogger.Create;
    Logger.LogPayloads := False;

    Writeln('Creating agent...');
    Agent := TAcpAgent.Create(TAcpAgentConfig.Default, Logger);
    try
      Writeln('Starting agent...');
      Agent.Start;
      Writeln('Agent started - PID:', Agent.ProcessId);
      Writeln('  Protocol version:', Agent.InitializeResult.ProtocolVersion);
      Writeln('  Agent name:', Agent.InitializeResult.AgentName);
      Writeln('  Agent version:', Agent.InitializeResult.AgentVersion);
      Writeln('  loadSession:', Agent.InitializeResult.AgentCapabilities.LoadSession);
      Writeln;

      Writeln('Creating session...');
      Session := Agent.NewSession(GetCurrentDir);
      Writeln('Session:', Session.SessionId);
      Writeln;

      { Set up event callback }
      AgentText := '';
      Session.OnEvent :=
        procedure(const Event: TAcpEvent)
        var
          Msg: string;
          TE: TAcpToolCallEvent;
          UE: TAcpUsageUpdateEvent;
        begin
          case Event.Kind of
            aekAgentMessageChunk:
              begin
                Msg := (Event as TAcpAgentMessageEvent).Text;
                Write(Msg);
                AgentText := AgentText + Msg;
              end;
            aekToolCall, aekToolCallUpdate:
              begin
                TE := Event as TAcpToolCallEvent;
                Writeln;
                Writeln('  [Tool: ', TE.Title, ']');
              end;
            aekUsageUpdate:
              begin
                UE := Event as TAcpUsageUpdateEvent;
                Writeln;
                Writeln('  [Usage: ', UE.Used, '/', UE.Size, ' tokens]');
              end;
            aekAvailableCommandsUpdate:
              Writeln('  [Available commands updated]');
            aekPlan:
              Writeln('  [Plan update]');
          else
            Writeln('  [Unknown event]');
          end;
        end;

      { Send prompt }
      Writeln('Sending prompt...');
      Writeln;
      PromptResult := Session.Prompt('Reply exactly: ACP connection OK');
      try
        Writeln;
        Writeln;
        Writeln('Prompt completed:');
        Writeln('  StopReason: ', StopReasonToString(PromptResult.StopReason));
        Writeln('  Input tokens: ', PromptResult.InputTokens);
        Writeln('  Output tokens: ', PromptResult.OutputTokens);
        Writeln;
        Writeln('Agent response text: ', AgentText);
        Writeln;

        { Test cancellation - send a longer prompt and cancel it }
        Writeln('=== Testing cancellation ===');
        Writeln('Sending a longer prompt and cancelling...');
        AgentText := '';

        { Start a prompt in a background thread }
        var CancelDone := TEvent.Create(nil, True, False, '');
        var CancelThread := TThread.CreateAnonymousThread(
          procedure
          begin
            try
              var PR := Session.Prompt('Write a very long essay about the history of computing.', 60000);
              PR.Free;
            except
              on E: Exception do
                Writeln('  Prompt error: ', E.Message);
            end;
            CancelDone.SetEvent;
          end);
        CancelThread.FreeOnTerminate := False;
        CancelThread.Start;

        { Wait a bit then cancel }
        Sleep(3000);
        Writeln('Cancelling...');
        Session.Cancel;
        CancelOk := CancelDone.WaitFor(70000) = wrSignaled;
        if CancelOk then
        begin
          CancelThread.Free;
          CancelDone.Free;
        end
        else
          { The thread still uses the event; leave both alive. }
          Writeln('ERROR: the cancelled prompt did not return within 70 s');

        Writeln;
        Writeln('Cancellation test done');
        Writeln;

        if PromptResult.StopReason = srUnknown then
          Writeln('ERROR: the first prompt returned no known stopReason');
        Passed := (PromptResult.StopReason <> srUnknown) and CancelOk;
      finally
        PromptResult.Free;
      end;

    finally
      Agent.Stop;
      Agent.Free;
    end;

    Writeln;
    if Passed then
    begin
      Writeln('Phase 4 test PASSED');
      ExitCode := 0;
    end
    else
    begin
      Writeln('Phase 4 test FAILED');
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
