program AcpProtocolSniffer;

{$APPTYPE CONSOLE}

{ AcpProtocolSniffer - ACP protocol debugging / packet capture tool.

  Behaves like BatchACPClient (starts a real TAcpAgent, sends one prompt,
  waits, exits) but additionally prints the full bidirectional raw JSON-RPC
  traffic between this client and the opencode agent process, un-redacted and
  un-summarised, in real time.

  Output streams:
    - Agent response text  -> stdout  (same as BatchACPClient)
    - Sniffer capture log -> stderr  (each raw message with timestamp + arrow)
    - Diagnostics          -> stderr  (banner, heartbeat, usage, stop reason)

  Exit codes (same as BatchACPClient):
    0 = success
    1 = usage error
    2 = timeout
    3 = protocol / runtime error }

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
  Acp.PathFence in 'ACP\Acp.PathFence.pas';

const
  EXIT_SUCCESS  = 0;
  EXIT_USAGE    = 1;
  EXIT_TIMEOUT  = 2;
  EXIT_ERROR    = 3;
  DEFAULT_PROMPT_TIMEOUT    = 300000; { 5 min }
  DEFAULT_HEARTBEAT_INTERVAL = 5000;   { 5 s }

type
  TErrLineProc = reference to procedure(const S: string);

function IsStdinRedirected: Boolean;
var
  h: THandle;
begin
  h := GetStdHandle(STD_INPUT_HANDLE);
  if (h = 0) or (h = INVALID_HANDLE_VALUE) then
    Exit(True);
  Result := GetFileType(h) <> FILE_TYPE_CHAR;
end;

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
  Writeln(ErrOutput, 'AcpProtocolSniffer - ACP protocol debugging / packet capture tool');
  Writeln(ErrOutput, 'Usage: AcpProtocolSniffer [options] [workdir]');
  Writeln(ErrOutput, 'Options:');
  Writeln(ErrOutput, '  --prompt=<text>         prompt text from command line');
  Writeln(ErrOutput, '  --prompt-file=<path>     read prompt from file');
  Writeln(ErrOutput, '  --timeout=<ms>          prompt timeout (default 300000 = 5 min)');
  Writeln(ErrOutput, '  --heartbeat=<ms>        heartbeat interval, 0 disables (default 5000)');
  Writeln(ErrOutput, '  --perm=<mode>           ReadOnly|WorkspaceWrite|FullAccess (default FullAccess)');
  Writeln(ErrOutput, '  --workdir=<path>        working directory (default current dir)');
  Writeln(ErrOutput, '  --out=<path>            write capture log to file (one JSON object per line)');
  Writeln(ErrOutput, '  --pretty                pretty-print (indent) captured JSON messages');
  Writeln(ErrOutput, '  --filter=<substring>    only show messages containing this substring (case-insensitive)');
  Writeln(ErrOutput, '  -h, --help              show this help');
  Writeln(ErrOutput, 'Prompt source priority: --prompt-file > --prompt > stdin (to EOF)');
  Writeln(ErrOutput, 'Capture log format (stderr): [<hh:nn:ss.zzz>] --> <json> | [<hh:nn:ss.zzz>] <-- <json>');
  Writeln(ErrOutput, 'Exit codes: 0=success, 1=usage/error, 2=timeout, 3=protocol error');
  Writeln(ErrOutput, 'Agent text streams to stdout; capture log and diagnostics stream to stderr.');
end;

var
  Agent: TAcpAgent;
  Session: TAcpSession;
  PromptResult: TAcpPromptResult;
  WorkDir, PromptText, PromptFile: string;
  PromptTimeoutMs: Cardinal;
  HeartbeatIntervalMs: Cardinal;
  PermMode: TAcpPermissionMode;
  i: Integer;
  HavePrompt, HavePromptFile: Boolean;
  OutPath: string;
  PrettyPrint: Boolean;
  FilterStr: string;
  OutputLock: TCriticalSection;
  ErrWriteln: TErrLineProc;
  OutFile: TextFile;
  HasOutFile: Boolean;
  OnEventHandler: TAcpEventCallback;
  RawHandler: TAcpRawMessageEvent;
  HeartbeatStop: TEvent;
  HeartbeatThread: TThread;
  PromptStartMs: Cardinal;

begin
  try
    WorkDir := GetCurrentDir;
    PromptTimeoutMs := DEFAULT_PROMPT_TIMEOUT;
    HeartbeatIntervalMs := DEFAULT_HEARTBEAT_INTERVAL;
    PermMode := pmFullAccess;
    PromptText := '';
    PromptFile := '';
    HavePrompt := False;
    HavePromptFile := False;
    OutPath := '';
    PrettyPrint := False;
    FilterStr := '';
    HasOutFile := False;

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
      else if arg.StartsWith('--workdir=', True) then
        WorkDir := ExpandFileName(arg.Substring(10))
      else if arg.StartsWith('--out=', True) then
        OutPath := ExpandFileName(arg.Substring(6))
      else if SameText(arg, '--pretty') then
        PrettyPrint := True
      else if arg.StartsWith('--filter=', True) then
        FilterStr := arg.Substring(9)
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

    { Thread-safe output lock shared by the reader-thread raw-message callback,
      the heartbeat thread, and the main thread. stdout (agent text) has a
      single writer (the reader thread) plus one final newline from the main
      thread after the prompt completes, so it needs no lock. }
    OutputLock := TCriticalSection.Create;
    ErrWriteln :=
      procedure(const S: string)
      begin
        OutputLock.Enter;
        try
          Writeln(ErrOutput, S);
        finally
          OutputLock.Leave;
        end;
      end;

    { Open output file if requested. }
    if OutPath <> '' then
    begin
      try
        AssignFile(OutFile, OutPath);
        Rewrite(OutFile);
        HasOutFile := True;
      except
        on E: Exception do
        begin
          Writeln(ErrOutput, 'ERROR: cannot open --out file: ', E.Message);
          OutputLock.Free;
          Halt(EXIT_USAGE);
        end;
      end;
    end;

    try
      ErrWriteln('AcpProtocolSniffer - protocol packet capture');
      ErrWriteln('Working directory: ' + WorkDir);
      ErrWriteln('Permission mode: ' + PermissionModeToString(PermMode));
      ErrWriteln('Timeout: ' + IntToStr(PromptTimeoutMs) + 'ms');
      if HeartbeatIntervalMs > 0 then
        ErrWriteln('Heartbeat: every ' + IntToStr(HeartbeatIntervalMs) + 'ms')
      else
        ErrWriteln('Heartbeat: disabled');
      if OutPath <> '' then
        ErrWriteln('Output file: ' + OutPath);
      if FilterStr <> '' then
        ErrWriteln('Filter: ' + FilterStr);
      if PrettyPrint then
        ErrWriteln('Pretty print: enabled')
      else
        ErrWriteln('Pretty print: disabled');
      ErrWriteln('');

      var Config := TAcpAgentConfig.Default;
      Config.WorkingDirectory := WorkDir;
      Config.WorkspaceRoot := WorkDir;
      Config.PermissionMode := PermMode;
      Agent := TAcpAgent.Create(Config, nil);
      try
        Agent.PermissionPolicy := TAcpModeBasedPermissionPolicy.Create(PermMode, WorkDir);

        { Hook OnRawMessage BEFORE Agent.Start so every bidirectional message
          is captured from the very first initialize handshake onward. The
          callback fires on the peer's reader thread, so all output is guarded
          by OutputLock. }
        RawHandler :=
          procedure(Direction: TAcpMessageDirection; const Timestamp: TDateTime; const RawJson: string)
          var
            Arrow, TimeStr, DisplayJson, DirStr, Line: string;
            V: TJSONValue;
            JsonLine: TJSONObject;
          begin
            { Apply substring filter (case-insensitive). }
            if FilterStr <> '' then
              if Pos(LowerCase(FilterStr), LowerCase(RawJson)) = 0 then
                Exit;

            TimeStr := FormatDateTime('hh:nn:ss.zzz', Timestamp);

            { Optionally pretty-print the JSON. }
            if PrettyPrint then
            begin
              DisplayJson := RawJson;
              try
                V := TJSONValue.ParseJSONValue(RawJson);
                if Assigned(V) then
                begin
                  try
                    DisplayJson := V.Format(2);
                  finally
                    V.Free;
                  end;
                end;
              except
                DisplayJson := RawJson;
              end;
            end
            else
              DisplayJson := RawJson;

            if Direction = mdClientToAgent then
            begin
              Arrow := '-->';
              DirStr := 'client->agent';
            end
            else
            begin
              Arrow := '<--';
              DirStr := 'agent->client';
            end;

            Line := '[' + TimeStr + '] ' + Arrow + ' ' + DisplayJson;

            OutputLock.Enter;
            try
              Writeln(ErrOutput, Line);
              if HasOutFile then
              begin
                JsonLine := TJSONObject.Create;
                try
                  JsonLine.AddPair('ts', FormatDateTime('yyyy-mm-dd hh:nn:ss.zzz', Timestamp));
                  JsonLine.AddPair('direction', DirStr);
                  JsonLine.AddPair('raw', RawJson);
                  Writeln(OutFile, JsonLine.ToJSON);
                finally
                  JsonLine.Free;
                end;
              end;
            finally
              OutputLock.Leave;
            end;
          end;
        Agent.OnRawMessage := RawHandler;

        Agent.Start;
        ErrWriteln('Connected to ' + Agent.InitializeResult.AgentName +
          ' v' + Agent.InitializeResult.AgentVersion);
        if Assigned(Agent.AuditLog) then
          ErrWriteln('Audit log: ' + Agent.AuditLog.FilePath);
        ErrWriteln('');

        Session := Agent.NewSession(WorkDir);
        ErrWriteln('Session: ' + Session.SessionId);

        var CfgOpts := Session.ConfigOptions;
        for var ci := 0 to High(CfgOpts) do
          if SameText(CfgOpts[ci].Id, 'model') then
          begin
            ErrWriteln('Model: ' + CfgOpts[ci].CurrentValue);
            Break;
          end;
        ErrWriteln('');

        OnEventHandler :=
          procedure(const Event: TAcpEvent)
          begin
            case Event.Kind of
              aekAgentMessageChunk:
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

        { Heartbeat thread. }
        HeartbeatStop := nil;
        HeartbeatThread := nil;
        if HeartbeatIntervalMs > 0 then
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

        try
          try
            PromptResult := Session.Prompt(PromptText, PromptTimeoutMs);
            try
              Writeln;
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

    finally
      if HasOutFile then
      begin
        Flush(OutFile);
        CloseFile(OutFile);
      end;
      OutputLock.Free;
    end;

  except
    on E: Exception do
    begin
      Writeln(ErrOutput, 'EXCEPTION: ', E.ClassName, ': ', E.Message);
      ExitCode := EXIT_ERROR;
    end;
  end;
end.
