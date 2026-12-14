program BatchACPClient;

{$APPTYPE CONSOLE}

{ BatchACPClient - one-shot ACP prompt runner for automation/orchestration.

  Unlike InteractiveACPClient (a human REPL built around a Readln loop), this
  program sends a single prompt and always terminates afterwards, regardless
  of success, timeout, or error. It is designed to be driven by scripts and
  pipes.

  Output streams:
    - Agent response text  -> stdout  (so `$(BatchACPClient ...)` captures it)
    - Diagnostics, tool calls, heartbeat, summary -> stderr

  Exit codes (distinguishable):
    0 = success
    1 = usage error (no prompt, bad args, prompt file missing, empty prompt)
    2 = timeout   (EAcpTimeoutError)
    3 = other error (agent start/protocol/runtime failure)

  Prompt source priority:
    1. --prompt-file=<path>   (file contents)
    2. --prompt=<text>         (inline)
    3. stdin to EOF           (pipe; interactive console stdin is rejected) }

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.IOUtils,
  System.JSON,
  Winapi.Windows,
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
  Acp.PathFence in 'ACP\Acp.PathFence.pas',
  Acp.ModelPolicy in 'ACP\Acp.ModelPolicy.pas';

const
  EXIT_SUCCESS  = 0;
  EXIT_USAGE    = 1;
  EXIT_TIMEOUT  = 2;
  EXIT_ERROR    = 3;
  DEFAULT_PROMPT_TIMEOUT    = 300000; { 5 min }
  DEFAULT_HEARTBEAT_INTERVAL = 5000;   { 5 s }

type
  TErrLineProc = reference to procedure(const S: string);

{ True when stdin is not an interactive console (i.e. piped/redirected), so
  reading to EOF will not block forever waiting for Ctrl+Z. }
function IsStdinRedirected: Boolean;
var
  h: THandle;
begin
  h := GetStdHandle(STD_INPUT_HANDLE);
  if (h = 0) or (h = INVALID_HANDLE_VALUE) then
    Exit(True);
  Result := GetFileType(h) <> FILE_TYPE_CHAR;
end;

{ Read every line from stdin until EOF, joining with the platform line break.
  Trailing newlines are harmless because the caller Trims the result. }
function ReadAllStdin: string;
var
  Line: string;
  First: Boolean;
begin
  Result := '';
  First := True;
  while not Eof do
  begin
    Readln(Line);
    if not First then
      Result := Result + sLineBreak;
    First := False;
    Result := Result + Line;
  end;
end;

procedure PrintUsage;
begin
  Writeln(ErrOutput, 'BatchACPClient - one-shot ACP prompt runner for automation');
  Writeln(ErrOutput, 'Usage: BatchACPClient [options] [workdir]');
  Writeln(ErrOutput, 'Options:');
  Writeln(ErrOutput, '  --prompt=<text>        prompt text from command line');
  Writeln(ErrOutput, '  --prompt-file=<path>   read prompt from file');
  Writeln(ErrOutput, '  --timeout=<ms>         prompt timeout (default 300000 = 5 min)');
  Writeln(ErrOutput, '  --heartbeat=<ms>      heartbeat interval, 0 disables (default 5000)');
  Writeln(ErrOutput, '  --perm=<mode>          ReadOnly|WorkspaceWrite|FullAccess (default FullAccess)');
  Writeln(ErrOutput, '  --model=<id>           model to use, e.g. fos-ai/kimi-k3 (default: agent default)');
  Writeln(ErrOutput, '  --model-policy=<path>  model availability policy JSON (default: acp_model_policy.json)');
  Writeln(ErrOutput, '  --logdir=<path>        audit log directory (default: <exe>\logs\)');
  Writeln(ErrOutput, '  --workdir=<path>       working directory (default current dir)');
  Writeln(ErrOutput, '  -h, --help             show this help');
  Writeln(ErrOutput, 'Prompt source priority: --prompt-file > --prompt > stdin (to EOF)');
  Writeln(ErrOutput, 'Exit codes: 0=success, 1=usage/error, 2=timeout, 3=protocol error');
  Writeln(ErrOutput, 'Agent text streams to stdout; all diagnostics stream to stderr.');
end;

var
  Agent: TAcpAgent;
  Session: TAcpSession;
  PromptResult: TAcpPromptResult;
  WorkDir, LogDir, PromptText, PromptFile, ModelId: string;
  PromptTimeoutMs: Cardinal;
  HeartbeatIntervalMs: Cardinal;
  PermMode: TAcpPermissionMode;
  i: Integer;
  HavePrompt, HavePromptFile: Boolean;
  OnEventHandler: TAcpEventCallback;
  StderrLock: TCriticalSection;
  ErrWriteln: TErrLineProc;
  HeartbeatStop: TEvent;
  HeartbeatThread: TThread;
  PromptStartMs: Cardinal;
  ModelPolicy: TAcpModelPolicy;
  ModelBlocked: Boolean;

begin
  try
    WorkDir := GetCurrentDir;
    LogDir := '';
    PromptTimeoutMs := DEFAULT_PROMPT_TIMEOUT;
    HeartbeatIntervalMs := DEFAULT_HEARTBEAT_INTERVAL;
    PermMode := pmFullAccess;
    ModelId := '';
    PromptText := '';
    PromptFile := '';
    HavePrompt := False;
    HavePromptFile := False;

    for i := 1 to ParamCount do
    begin
      var arg := ParamStr(i);
      if arg.StartsWith('--prompt-file=', True) then
      begin
        PromptFile := arg.Substring(14);
        HavePromptFile := True;
      end
      else if arg.StartsWith('--prompt=', True) then
      begin
        PromptText := arg.Substring(9);
        HavePrompt := True;
      end
      else if arg.StartsWith('--timeout=', True) then
      begin
        var ts := arg.Substring(10);
        var tv: Int64;
        if TryStrToInt64(ts, tv) and (tv > 0) then
          PromptTimeoutMs := Cardinal(tv)
        else
        begin
          PromptTimeoutMs := DEFAULT_PROMPT_TIMEOUT;
          Writeln(ErrOutput, 'WARNING: invalid --timeout value "', ts, '", using default');
        end;
      end
      else if arg.StartsWith('--heartbeat=', True) then
      begin
        var hs := arg.Substring(12);
        var hv: Int64;
        if TryStrToInt64(hs, hv) and (hv >= 0) then
          HeartbeatIntervalMs := Cardinal(hv)
        else
          Writeln(ErrOutput, 'WARNING: invalid --heartbeat value "', hs, '", using default');
      end
      else if arg.StartsWith('--perm=', True) then
        PermMode := PermissionModeFromString(arg.Substring(7))
      else if arg.StartsWith('--model=', True) then
        ModelId := arg.Substring(8)
      else if arg.StartsWith('--model-policy=', True) then
      begin
        { Consumed by TryLoadDefaultModelPolicy; just skip it here so it is not
          flagged as an unknown option. }
      end
      else if arg.StartsWith('--logdir=', True) then
        LogDir := ExpandFileName(arg.Substring(9))
      else if arg.StartsWith('--workdir=', True) then
        WorkDir := ExpandFileName(arg.Substring(10))
      else if SameText(arg, '--help') or SameText(arg, '-h') or SameText(arg, '/?') then
      begin
        PrintUsage;
        Halt(EXIT_SUCCESS);
      end
      else if arg.StartsWith('--', True) or arg.StartsWith('-', True) then
      begin
        Writeln(ErrOutput, 'ERROR: unknown option: ', arg);
        PrintUsage;
        Halt(EXIT_USAGE);
      end
      else
        { First positional argument is the working directory, like the other
          clients. A prompt must come via --prompt/--prompt-file/stdin. }
        WorkDir := ExpandFileName(arg);
    end;

    { Resolve prompt source by priority. }
    if HavePromptFile then
    begin
      if not FileExists(PromptFile) then
      begin
        Writeln(ErrOutput, 'ERROR: prompt file not found: ', PromptFile);
        Halt(EXIT_USAGE);
      end;
      try
        PromptText := TFile.ReadAllText(PromptFile);
      except
        on E: Exception do
        begin
          Writeln(ErrOutput, 'ERROR: cannot read prompt file: ', E.Message);
          Halt(EXIT_USAGE);
        end;
      end;
    end
    else if not HavePrompt then
    begin
      if not IsStdinRedirected then
      begin
        Writeln(ErrOutput, 'ERROR: no prompt provided. Use --prompt=, --prompt-file=, or pipe stdin.');
        Writeln(ErrOutput, '(Interactive console stdin is not supported; pipe input instead.)');
        PrintUsage;
        Halt(EXIT_USAGE);
      end;
      PromptText := ReadAllStdin;
    end;

    PromptText := Trim(PromptText);
    if PromptText = '' then
    begin
      Writeln(ErrOutput, 'ERROR: empty prompt.');
      Halt(EXIT_USAGE);
    end;

    { Thread-safe stderr writer shared by the reader-thread event callback, the
      heartbeat thread, and the main thread. stdout (agent text) has a single
      writer (the reader thread) plus one final newline from the main thread
      after the prompt completes, so it needs no lock. }
    StderrLock := TCriticalSection.Create;
    ErrWriteln :=
      procedure(const S: string)
      begin
        StderrLock.Enter;
        try
          Writeln(ErrOutput, S);
        finally
          StderrLock.Leave;
        end;
      end;

    ErrWriteln('BatchACPClient - one-shot prompt');
    ErrWriteln('Working directory: ' + WorkDir);
    if LogDir = '' then
      LogDir := ExpandFileName(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'logs');
    ErrWriteln('Audit log dir: ' + LogDir);
    ErrWriteln('Permission mode: ' + PermissionModeToString(PermMode));
    ErrWriteln('Timeout: ' + IntToStr(PromptTimeoutMs) + 'ms');
    if HeartbeatIntervalMs > 0 then
      ErrWriteln('Heartbeat: every ' + IntToStr(HeartbeatIntervalMs) + 'ms')
    else
      ErrWriteln('Heartbeat: disabled');
    ErrWriteln('');

    var Config := TAcpAgentConfig.Default;
    Config.WorkingDirectory := WorkDir;
    Config.WorkspaceRoot := WorkDir;
    Config.PermissionMode := PermMode;
    Config.AuditLogDir := LogDir;
    Agent := TAcpAgent.Create(Config, nil);
    try
      Agent.PermissionPolicy := TAcpModeBasedPermissionPolicy.Create(PermMode, WorkDir);
      Agent.Start;
      ErrWriteln('Connected to ' + Agent.InitializeResult.AgentName +
        ' v' + Agent.InitializeResult.AgentVersion);
      if Assigned(Agent.AuditLog) then
        ErrWriteln('Audit log: ' + Agent.AuditLog.FilePath);
      ErrWriteln('');

      Session := Agent.NewSession(WorkDir);
      ErrWriteln('Session: ' + Session.SessionId);

      { Show the current model from the session's config options so the caller
        knows which model is active. }
      var CfgOpts := Session.ConfigOptions;
      for var ci := 0 to High(CfgOpts) do
        if SameText(CfgOpts[ci].Id, 'model') then
        begin
          ErrWriteln('Model: ' + CfgOpts[ci].CurrentValue);
          Break;
        end;

      { Load external model availability policy (schedule-based blocking).
        If no config file exists, the policy is empty and every model is
        allowed - behaviour is identical to before. }
      ModelBlocked := False;
      ModelPolicy := TryLoadDefaultModelPolicy;
      try
        if ModelPolicy.Loaded then
          ErrWriteln('Model policy: ' + ModelPolicy.ConfigPath);

        if ModelId <> '' then
        begin
          if not ModelPolicy.IsModelAllowed(ModelId) then
          begin
            ErrWriteln('ERROR: ' + ModelPolicy.GetBlockReason(ModelId));
            ModelBlocked := True;
            ExitCode := EXIT_USAGE;
          end
          else
          begin
            ErrWriteln('Setting model to: ' + ModelId);
            Session.SetConfigOption('model', ModelId);
            CfgOpts := Session.ConfigOptions;
            for var ci := 0 to High(CfgOpts) do
              if SameText(CfgOpts[ci].Id, 'model') then
              begin
                if SameText(CfgOpts[ci].CurrentValue, ModelId) then
                  ErrWriteln('Model set OK')
                else
                  ErrWriteln('WARNING: model is "' + CfgOpts[ci].CurrentValue +
                    '" after setting "' + ModelId + '"');
                Break;
              end;
          end;
        end;
      finally
        ModelPolicy.Free;
      end;

      ErrWriteln('');

      OnEventHandler :=
        procedure(const Event: TAcpEvent)
        begin
          case Event.Kind of
            aekAgentMessageChunk:
              { The agent's response text - the only thing that goes to stdout
                so a capturing caller gets just the answer. }
              Write((Event as TAcpAgentMessageEvent).Text);
            aekToolCall, aekToolCallUpdate:
              begin
                var TE := Event as TAcpToolCallEvent;
                ErrWriteln('');
                ErrWriteln('  [Tool: ' + TE.Title + ']');
              end;
            aekUsageUpdate:
              begin
                var UE := Event as TAcpUsageUpdateEvent;
                ErrWriteln('');
                ErrWriteln('  [Usage: ' + IntToStr(UE.Used) + '/' + IntToStr(UE.Size) + ']');
              end;
            aekPlan:
              ErrWriteln('  [Plan update]');
          else
            ErrWriteln('  [Event: ' + AcpEventKindToString(Event.Kind) + '] ' +
              DescribeAcpEvent(Event));
          end;
        end;
      Session.OnEvent := OnEventHandler;

      { Heartbeat thread: prints to stderr every HeartbeatIntervalMs while the
        prompt is in flight, so an external observer can tell "still processing"
        from "hung" without inspecting the audit log. Stopped via an event the
        moment the prompt returns (success, timeout, or error). }
      HeartbeatStop := nil;
      HeartbeatThread := nil;
      if (HeartbeatIntervalMs > 0) and not ModelBlocked then
      begin
        HeartbeatStop := TEvent.Create(nil, True, False, '');
        PromptStartMs := GetTickCount;
        HeartbeatThread := TThread.CreateAnonymousThread(
          procedure
          var
            Elapsed: Cardinal;
          begin
            while HeartbeatStop.WaitFor(HeartbeatIntervalMs) = wrTimeout do
            begin
              Elapsed := Cardinal(GetTickCount) - PromptStartMs;
              ErrWriteln('[heartbeat] ' + IntToStr(Elapsed) +
                'ms elapsed, agent still processing');
            end;
          end);
        HeartbeatThread.FreeOnTerminate := False;
        HeartbeatThread.Start;
      end;

      if not ModelBlocked then
      try
        try
          PromptResult := Session.Prompt(PromptText, PromptTimeoutMs);
          try
            Writeln;  { terminate the streamed stdout text with a newline }
            Flush(Output);
            ErrWriteln('');
            ErrWriteln('--- StopReason: ' + StopReasonToString(PromptResult.StopReason) +
              ' | Tokens: in=' + IntToStr(PromptResult.InputTokens) +
              ' out=' + IntToStr(PromptResult.OutputTokens) + ' ---');
          finally
            PromptResult.Free;
          end;
          ExitCode := EXIT_SUCCESS;
        except
          on E: EAcpTimeoutError do
          begin
            Writeln;
            ErrWriteln('');
            ErrWriteln('ERROR: request timed out after ' + IntToStr(PromptTimeoutMs) + 'ms');
            ExitCode := EXIT_TIMEOUT;
          end;
          on E: Exception do
          begin
            Writeln;
            ErrWriteln('');
            ErrWriteln('ERROR: ' + E.ClassName + ': ' + E.Message);
            ExitCode := EXIT_ERROR;
          end;
        end;
      finally
        { Stop the heartbeat first so it never outlives the prompt. }
        if Assigned(HeartbeatStop) then
          HeartbeatStop.SetEvent;
        if Assigned(HeartbeatThread) then
        begin
          HeartbeatThread.WaitFor;
          HeartbeatThread.Free;
        end;
        if Assigned(HeartbeatStop) then
          HeartbeatStop.Free;
      end;

      Agent.Stop;
    finally
      Agent.Free;
    end;

  except
    on E: Exception do
    begin
      Writeln(ErrOutput, 'EXCEPTION: ', E.ClassName, ': ', E.Message);
      ExitCode := EXIT_ERROR;
    end;
  end;
end.
