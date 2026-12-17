unit Acp.Session;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON,
  System.Generics.Collections, System.Threading, Winapi.Windows,
  Acp.Types, Acp.Errors, Acp.JsonUtils, Acp.JsonRpc, Acp.Events,
  Acp.Protocol, Acp.Logging, Acp.Transport, Acp.Process, Acp.Permissions,
  Acp.AuditLog, Acp.PathFence;

type
  TAcpAgent = class;

  TAcpSession = class
  private
    FAgent: TAcpAgent;
    FSessionId: string;
    FState: TAcpSessionState;
    FOnEvent: TAcpEventCallback;
    FStateLock: TCriticalSection;
    FConfigOptions: TArray<TAcpSessionConfigOption>;
    FConfigOptionsLock: TCriticalSection;
    procedure SetState(Value: TAcpSessionState);
    function GetConfigOptions: TArray<TAcpSessionConfigOption>;
    procedure UpdateConfigOptions(const NewOptions: TArray<TAcpSessionConfigOption>);
  public
    constructor Create(Agent: TAcpAgent; const SessionId: string);
    destructor Destroy; override;
    function Prompt(const Text: string; TimeoutMs: Cardinal = 120000): TAcpPromptResult; overload;
    function Prompt(const Prompt: TJSONArray; TimeoutMs: Cardinal = 120000): TAcpPromptResult; overload;
    procedure Cancel;
    function GetState: TAcpSessionState;
    function SetConfigOption(const ConfigId, Value: string): TArray<TAcpSessionConfigOption>;
    property SessionId: string read FSessionId;
    property OnEvent: TAcpEventCallback read FOnEvent write FOnEvent;
    property ConfigOptions: TArray<TAcpSessionConfigOption> read GetConfigOptions;
  end;

  TAcpAgentConfig = record
    Executable: string;
    Arguments: TArray<string>;
    WorkingDirectory: string;
    StartupTimeoutMs: Cardinal;
    InitializeTimeoutMs: Cardinal;
    RequestTimeoutMs: Cardinal;
    PromptTimeoutMs: Cardinal;
    SessionNewTimeoutMs: Cardinal;
    ShutdownTimeoutMs: Cardinal;
    { Permission mode applied when no explicit PermissionPolicy is set on the
      agent. Defaults to pmFullAccess to preserve the historical auto-allow
      behaviour. }
    PermissionMode: TAcpPermissionMode;
    { Workspace root used by the mode-based policy for path containment checks.
      When empty, the agent's WorkingDirectory (or current dir) is used. }
    WorkspaceRoot: string;
    { Directory where JSONL audit logs are written. When empty, a default of
      '<cwd>\logs' is used. When set to a single dash ('-') audit logging is
      disabled entirely. }
    AuditLogDir: string;
    { When True, WorkspaceWrite allows the legacy conservative shell string
      scan instead of default-deny. Default False. Setting this True produces
      high-severity audit events. }
    AllowUnsafeShell: Boolean;
    { Whitelisted executable names for structured execution in WorkspaceWrite.
      e.g. ['dcc64.exe', 'dcc32.exe']. Empty means no executables are allowed. }
    AllowedExecutables: TArray<string>;
    { Extra protected path patterns (relative to workspace root). }
    ExtraProtectedPaths: TArray<string>;
    { Maximum audit log files to retain (0 = no retention). }
    AuditRetention: Integer;
    { Test seam. nil (default) = spawn Executable via TAcpProcess as before.
      When assigned, Start uses the returned transport and creates no process;
      ProcessId then reports 0 and the audit exit record is marked
      'injected_transport'. }
    TransportFactory: TAcpTransportFactory;
    class function Default: TAcpAgentConfig; static;
  end;

  TAcpAgent = class
  private
    FConfig: TAcpAgentConfig;
    FLogger: IAcpLogger;
    FProcess: TAcpProcess;
    FPeer: TAcpJsonRpcPeer;
    FState: TAcpAgentState;
    FInitializeResult: TAcpInitializeResult;
    FSessions: TDictionary<string, TAcpSession>;
    FSessionsLock: TCriticalSection;
    FOnDisconnected: TThreadProcedure;
    FOnRawMessage: TAcpRawMessageEvent;
    FPermissionPolicy: IAcpPermissionPolicy;
    FAuditLog: TAcpAuditLog;
    FRunId: string;
    FWorkspaceRoot: string;
    FTimeoutCount: Integer;
    { run_summary counters of the current run (updated with TInterlocked). }
    FAllowCount: Integer;
    FDenyCount: Integer;
    FCancelCount: Integer;
    FErrorCount: Integer;
    procedure HandleSessionUpdate(const Params: TJSONObject);
    procedure HandlePermissionRequest(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject);
    procedure SetState(Value: TAcpAgentState);
    function ResolveWorkspaceRoot: string;
    function ResolveAuditLogPath: string;
  public
    constructor Create; overload;
    constructor Create(Config: TAcpAgentConfig; Logger: IAcpLogger = nil); overload;
    destructor Destroy; override;
    procedure Start;
    procedure Stop;
    function NewSession(const Cwd: string; const McpServers: TJSONArray = nil): TAcpSession;
    function GetState: TAcpAgentState;
    function GetSession(const SessionId: string): TAcpSession;
    property InitializeResult: TAcpInitializeResult read FInitializeResult;
    function ProcessId: DWORD;
    { Fired once, on the JSON-RPC reader thread, when the transport to the
      agent breaks unexpectedly; a normal Stop does not fire it. Do not call
      Stop or Free from it (Stop would wait for this very thread): hand the
      work to another thread. }
    property OnDisconnected: TThreadProcedure read FOnDisconnected write FOnDisconnected;
    property OnRawMessage: TAcpRawMessageEvent read FOnRawMessage write FOnRawMessage;
    property PermissionPolicy: IAcpPermissionPolicy read FPermissionPolicy write FPermissionPolicy;
    property AuditLog: TAcpAuditLog read FAuditLog;
    property RunId: string read FRunId;
  end;

implementation

{ TAcpAgentConfig }

class function TAcpAgentConfig.Default: TAcpAgentConfig;
begin
  Result.Executable := 'opencode';
  Result.Arguments := ['acp'];
  Result.WorkingDirectory := '';
  Result.StartupTimeoutMs := 30000;
  Result.InitializeTimeoutMs := 30000;
  Result.RequestTimeoutMs := 30000;
  Result.PromptTimeoutMs := 120000;
  Result.SessionNewTimeoutMs := 60000;
  Result.ShutdownTimeoutMs := 5000;
  { Preserve historical auto-allow behaviour by default. Callers that want
    stricter enforcement should set PermissionMode explicitly. }
  Result.PermissionMode := pmFullAccess;
  Result.WorkspaceRoot := '';
  Result.AuditLogDir := '';
  Result.AllowUnsafeShell := False;
  Result.AllowedExecutables := [];
  Result.ExtraProtectedPaths := [];
  Result.AuditRetention := 0;
  Result.TransportFactory := nil;
end;

{ TAcpSession }

constructor TAcpSession.Create(Agent: TAcpAgent; const SessionId: string);
begin
  inherited Create;
  FAgent := Agent;
  FSessionId := SessionId;
  FState := assCreated;
  FStateLock := TCriticalSection.Create;
  FConfigOptionsLock := TCriticalSection.Create;
end;

destructor TAcpSession.Destroy;
begin
  FConfigOptionsLock.Free;
  FStateLock.Free;
  inherited;
end;

procedure TAcpSession.SetState(Value: TAcpSessionState);
begin
  FStateLock.Enter;
  try
    FState := Value;
  finally
    FStateLock.Leave;
  end;
end;

function TAcpSession.Prompt(const Text: string; TimeoutMs: Cardinal): TAcpPromptResult;
var
  PromptArr: TJSONArray;
begin
  PromptArr := TJSONArray.Create;
  PromptArr.Add(TJSONObject.Create
    .AddPair('type', 'text')
    .AddPair('text', Text));
  Result := Prompt(PromptArr, TimeoutMs);
end;

function TAcpSession.Prompt(const Prompt: TJSONArray; TimeoutMs: Cardinal): TAcpPromptResult;
var
  Params: TJSONObject;
  Response: TJSONObject;
  PromptText: string;
  StartMs: Cardinal;
  DurationMs: Int64;
begin
  if (FState = assClosed) or (FState = assFailed) then
    raise EAcpSessionError.Create('Session is closed or failed');

  SetState(assRunning);
  if Assigned(FAgent.FAuditLog) then
    FAgent.FAuditLog.RecordSessionState(FSessionId, 'running');

  { Build a single text representation of the prompt for hashing/summary. }
  try
    PromptText := Prompt.ToJSON;
  except
    PromptText := '';
  end;

  Params := TJSONObject.Create;
  Params.AddPair('sessionId', FSessionId);
  Params.AddPair('prompt', Prompt);

  StartMs := GetTickCount;
  try
    Response := FAgent.FPeer.SendRequest('session/prompt', Params, TimeoutMs);
    try
      Result := ParsePromptResult(Response);
    finally
      Response.Free;
    end;
    SetState(assIdle);
    if Assigned(FAgent.FAuditLog) then
    begin
      DurationMs := Int64(GetTickCount) - Int64(StartMs);
      FAgent.FAuditLog.RecordSessionState(FSessionId, 'idle');
      FAgent.FAuditLog.RecordPrompt(FSessionId, Sha1Hex(PromptText),
        PromptSummary(PromptText), DurationMs,
        StopReasonToString(Result.StopReason), Result.InputTokens,
        Result.OutputTokens);
    end;
  except
    on E: EAcpTimeoutError do
    begin
      SetState(assIdle);
      TInterlocked.Increment(FAgent.FTimeoutCount);
      TInterlocked.Increment(FAgent.FErrorCount);
      if Assigned(FAgent.FAuditLog) then
      begin
        FAgent.FAuditLog.RecordSessionState(FSessionId, 'idle');
        FAgent.FAuditLog.RecordTimeout(FSessionId, 'session/prompt');
        FAgent.FAuditLog.RecordError(FSessionId, E.ClassName, E.Message);
      end;
      raise;
    end;
    on E: Exception do
    begin
      SetState(assFailed);
      TInterlocked.Increment(FAgent.FErrorCount);
      if Assigned(FAgent.FAuditLog) then
      begin
        FAgent.FAuditLog.RecordSessionState(FSessionId, 'failed');
        FAgent.FAuditLog.RecordError(FSessionId, E.ClassName, E.Message);
      end;
      raise;
    end;
  end;
end;

procedure TAcpSession.Cancel;
begin
  SetState(assCancelling);
  TInterlocked.Increment(FAgent.FCancelCount);
  if Assigned(FAgent.FAuditLog) then
    FAgent.FAuditLog.RecordSessionState(FSessionId, 'cancelling');
  FAgent.FPeer.SendNotification('session/cancel',
    TJSONObject.Create.AddPair('sessionId', FSessionId));
  if Assigned(FAgent.FAuditLog) then
    FAgent.FAuditLog.RecordCancel(FSessionId);
end;

function TAcpSession.GetState: TAcpSessionState;
begin
  FStateLock.Enter;
  try
    Result := FState;
  finally
    FStateLock.Leave;
  end;
end;

function TAcpSession.GetConfigOptions: TArray<TAcpSessionConfigOption>;
begin
  FConfigOptionsLock.Enter;
  try
    Result := FConfigOptions;
  finally
    FConfigOptionsLock.Leave;
  end;
end;

procedure TAcpSession.UpdateConfigOptions(const NewOptions: TArray<TAcpSessionConfigOption>);
begin
  FConfigOptionsLock.Enter;
  try
    FConfigOptions := NewOptions;
  finally
    FConfigOptionsLock.Leave;
  end;
end;

function TAcpSession.SetConfigOption(const ConfigId, Value: string): TArray<TAcpSessionConfigOption>;
var
  Params: TJSONObject;
  Response: TJSONObject;
begin
  Params := TJSONObject.Create;
  Params.AddPair('sessionId', FSessionId);
  Params.AddPair('configId', ConfigId);
  Params.AddPair('value', Value);
  Response := FAgent.FPeer.SendRequest('session/set_config_option', Params,
    FAgent.FConfig.RequestTimeoutMs);
  try
    Result := ParseConfigOptions(Response);
    UpdateConfigOptions(Result);
  finally
    Response.Free;
  end;
end;

{ TAcpAgent }

constructor TAcpAgent.Create;
begin
  Create(TAcpAgentConfig.Default, nil);
end;

constructor TAcpAgent.Create(Config: TAcpAgentConfig; Logger: IAcpLogger);
begin
  inherited Create;

  FConfig := Config;
  FLogger := Logger;
  FState := aasStopped;
  FSessions := TDictionary<string, TAcpSession>.Create;
  FSessionsLock := TCriticalSection.Create;
  FRunId := NewRunId;
  FAuditLog := nil;
  FWorkspaceRoot := '';
  FTimeoutCount := 0;
  FAllowCount := 0;
  FDenyCount := 0;
  FCancelCount := 0;
  FErrorCount := 0;
end;

destructor TAcpAgent.Destroy;
begin
  Stop;

  FSessionsLock.Enter;
  try
    for var Pair in FSessions do
      Pair.Value.Free;
    FSessions.Clear;
  finally
    FSessionsLock.Leave;
  end;

  FSessions.Free;
  FSessionsLock.Free;
  FInitializeResult.Free;
  FreeAndNil(FAuditLog);
  inherited;
end;

procedure TAcpAgent.SetState(Value: TAcpAgentState);
begin
  FState := Value;
end;

function TAcpAgent.ResolveWorkspaceRoot: string;
begin
  if FConfig.WorkspaceRoot <> '' then
    Exit(ExcludeTrailingPathDelimiter(FConfig.WorkspaceRoot));
  if FConfig.WorkingDirectory <> '' then
    Exit(ExcludeTrailingPathDelimiter(FConfig.WorkingDirectory));
  Result := ExcludeTrailingPathDelimiter(GetCurrentDir);
end;

function TAcpAgent.ResolveAuditLogPath: string;
var
  Dir: string;
begin
  if FConfig.AuditLogDir = '-' then
    Exit('');
  if FConfig.AuditLogDir <> '' then
    Dir := FConfig.AuditLogDir
  else if FConfig.WorkingDirectory <> '' then
    Dir := IncludeTrailingPathDelimiter(FConfig.WorkingDirectory) + 'logs'
  else
    Dir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'logs';
  Result := IncludeTrailingPathDelimiter(Dir) + 'acp_audit_' + FRunId + '.jsonl';
end;

procedure TAcpAgent.Start;
var
  ProcConfig: TAcpProcessConfig;
  Transport: IAcpTransport;
  InitParams: TJSONObject;
  InitResult: TJSONObject;
  ClientInfo: TJSONObject;
  AuditPath: string;
begin
  if FState <> aasStopped then
    raise EAcpError.Create('Agent already started');

  SetState(aasStarting);

  { run_summary counters start from zero for every run. }
  FTimeoutCount := 0;
  FAllowCount := 0;
  FDenyCount := 0;
  FCancelCount := 0;
  FErrorCount := 0;

  { Create audit log for this run (never blocks main flow). }
  FWorkspaceRoot := ResolveWorkspaceRoot;
  AuditPath := ResolveAuditLogPath;
  if AuditPath <> '' then
  begin
    try
      FAuditLog := TAcpAuditLog.Create(AuditPath, FRunId);
    except
      FAuditLog := nil;
    end;
  end
  else
    FAuditLog := nil;

  if Assigned(FConfig.TransportFactory) then
  begin
    { Injected transport (tests): no child process is created. }
    Transport := FConfig.TransportFactory();
    if not Assigned(Transport) then
    begin
      SetState(aasFailed);
      raise EAcpError.Create('TransportFactory returned nil');
    end;
    Transport.Start;
  end
  else
  begin
    { Create process config }
    ProcConfig := TAcpProcessConfig.Default;
    ProcConfig.Executable := FConfig.Executable;
    ProcConfig.Arguments := FConfig.Arguments;
    ProcConfig.WorkingDirectory := FConfig.WorkingDirectory;
    ProcConfig.StartupTimeoutMs := FConfig.StartupTimeoutMs;
    ProcConfig.ShutdownTimeoutMs := FConfig.ShutdownTimeoutMs;

    { Start process }
    FProcess := TAcpProcess.Create(ProcConfig, FLogger);
    FProcess.Start;
    Transport := FProcess.GetTransport;
  end;

  { Create JSON-RPC peer }
  FPeer := TAcpJsonRpcPeer.Create(Transport, FLogger);
  if Assigned(FOnRawMessage) then
    FPeer.OnRawMessage := FOnRawMessage;
  FPeer.OnDisconnected :=
    procedure
    begin
      { Only fired for an unexpected disconnect: the peer does not call it
        when Stop closes the transport. }
      SetState(aasFailed);
      TInterlocked.Increment(FErrorCount);
      if Assigned(FAuditLog) then
        FAuditLog.RecordError('', 'Disconnected', 'Agent transport disconnected');
      if Assigned(FOnDisconnected) then
        FOnDisconnected;
    end;

  { Register session/update notification handler }
  FPeer.RegisterNotificationHandler('session/update',
    procedure(const Params: TJSONObject)
    begin
      HandleSessionUpdate(Params);
    end);

  { Register session/request_permission handler }
  FPeer.RegisterRequestHandler('session/request_permission',
    procedure(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject)
    begin
      HandlePermissionRequest(Id, Params, Result);
    end);

  FPeer.Start;

  SetState(aasInitializing);

  { Send initialize request }
  InitParams := TJSONObject.Create;
  InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
  InitParams.AddPair('clientCapabilities', TJSONObject.Create);
  ClientInfo := TJSONObject.Create;
  ClientInfo.AddPair('name', 'delphi-acp');
  ClientInfo.AddPair('version', '0.1.0');
  InitParams.AddPair('clientInfo', ClientInfo);

  try
    InitResult := FPeer.SendRequest('initialize', InitParams, FConfig.InitializeTimeoutMs);
  except
    on E: Exception do
    begin
      SetState(aasFailed);
      TInterlocked.Increment(FErrorCount);
      if Assigned(FAuditLog) then
        FAuditLog.RecordError('', E.ClassName, 'Initialize failed: ' + E.Message);
      raise EAcpInitializationError.Create('Initialize failed: ' + E.Message);
    end;
  end;

  try
    FInitializeResult := ParseInitializeResult(InitResult);
  finally
    InitResult.Free;
  end;

  SetState(aasReady);

  if Assigned(FAuditLog) then
  begin
    FAuditLog.SetProtocolVersion(IntToStr(FInitializeResult.ProtocolVersion));
    FAuditLog.RecordInitialize(FInitializeResult.AgentName,
      FInitializeResult.AgentVersion, FInitializeResult.ProtocolVersion);
  end;

  if Assigned(FLogger) then
    FLogger.Log(llInfo, 'Agent initialized: ' +
      FInitializeResult.AgentName + ' v' + FInitializeResult.AgentVersion +
      ' protocol=' + IntToStr(FInitializeResult.ProtocolVersion));
end;

procedure TAcpAgent.Stop;
var
  Pid: DWORD;
  ExitCode: DWORD;
  ForceKilled: Boolean;
  ExitStatus: TAcpExitStatus;
begin
  if FState = aasStopped then Exit;

  SetState(aasStopping);

  Pid := 0;
  ExitCode := 0;
  ForceKilled := False;
  { No process (injected transport, or Start failed before creating one):
    the process outcome is not applicable. }
  ExitStatus := aesNotApplicable;
  if Assigned(FProcess) then
  begin
    Pid := FProcess.ProcessId;
    ExitCode := FProcess.GetExitCode;
  end;

  if Assigned(FPeer) then
  begin
    FPeer.Stop;
    FreeAndNil(FPeer);
  end;

  if Assigned(FProcess) then
  begin
    FProcess.Stop(FConfig.ShutdownTimeoutMs);
    ExitCode := FProcess.GetExitCode;
    ForceKilled := FProcess.ForceKilled;
    if (not ForceKilled) and (ExitCode = 0) then
      ExitStatus := aesOk
    else
      ExitStatus := aesFailed;
    FreeAndNil(FProcess);
  end;

  if Assigned(FAuditLog) then
  begin
    if Assigned(FConfig.TransportFactory) then
      FAuditLog.RecordExit('agent_stop_injected_transport', 0, 0, False)
    else
      FAuditLog.RecordExit('agent_stop', Pid, ExitCode, ForceKilled);
    { Write run summary }
    var SessionCount := 0;
    FSessionsLock.Enter;
    try
      SessionCount := FSessions.Count;
    finally
      FSessionsLock.Leave;
    end;
    { The peer threads have been joined above, so nothing they do is missing
      here. The counters cover the calls that ended before this point; a
      Prompt or NewSession on another thread that Stop has just failed may
      still count its error after the summary is written (TAcpAgent methods
      must not run concurrently with Stop). }
    FAuditLog.WriteRunSummary(SessionCount, FAllowCount, FDenyCount,
      FTimeoutCount, FCancelCount, FErrorCount, ExitStatus, ForceKilled);
    { Apply retention }
    if FConfig.AuditRetention > 0 then
      TAcpAuditLog.RetentOldLogs(ExtractFilePath(FAuditLog.FilePath),
        FConfig.AuditRetention, FAuditLog.FilePath);
  end;

  SetState(aasStopped);

  if Assigned(FLogger) then
  begin
    if ForceKilled then
      FLogger.Log(llWarn, 'Agent stopped (process was force-killed)')
    else
      FLogger.Log(llInfo, 'Agent stopped');
  end;
end;

function TAcpAgent.NewSession(const Cwd: string; const McpServers: TJSONArray): TAcpSession;
var
  Params: TJSONObject;
  Response: TJSONObject;
  SessionId: string;
  WaitStart: Int64;
  StopEvent: TEvent;
  HeartbeatThread: TThread;
begin
  if FState <> aasReady then
    raise EAcpError.Create('Agent not ready');

  Params := TJSONObject.Create;
  Params.AddPair('cwd', Cwd);
  if Assigned(McpServers) then
    Params.AddPair('mcpServers', McpServers)
  else
    Params.AddPair('mcpServers', TJSONArray.Create);

  { Diagnostic heartbeat: log a session_new_wait entry every 5 seconds
    while the request is in flight. This provides audit-log evidence of
    the pending duration so a hang is no longer silent. }
  WaitStart := Int64(GetTickCount64);
  StopEvent := TEvent.Create(nil, True, False, '');
  HeartbeatThread := TThread.CreateAnonymousThread(
    procedure
    var
      Elapsed: Int64;
    begin
      while StopEvent.WaitFor(5000) = wrTimeout do
      begin
        Elapsed := Int64(GetTickCount64) - WaitStart;
        if Assigned(FAuditLog) then
          FAuditLog.RecordSessionNewWait(Elapsed, 'pending');
      end;
    end);
  HeartbeatThread.FreeOnTerminate := False;
  HeartbeatThread.Start;

  try
    try
      Response := FPeer.SendRequest('session/new', Params,
        FConfig.SessionNewTimeoutMs, FConfig.SessionNewTimeoutMs);
    except
      on E: EAcpTimeoutError do
      begin
        TInterlocked.Increment(FTimeoutCount);
        TInterlocked.Increment(FErrorCount);
        if Assigned(FAuditLog) then
        begin
          FAuditLog.RecordTimeout('', 'session/new');
          FAuditLog.RecordError('', E.ClassName, E.Message);
        end;
        raise;
      end;
      on E: Exception do
      begin
        TInterlocked.Increment(FErrorCount);
        if Assigned(FAuditLog) then
          FAuditLog.RecordError('', E.ClassName, E.Message);
        raise;
      end;
    end;
  finally
    StopEvent.SetEvent;
    HeartbeatThread.WaitFor;
    HeartbeatThread.Free;
    StopEvent.Free;
  end;

  try
    SessionId := RequireString(Response, 'sessionId');
    Result := TAcpSession.Create(Self, SessionId);
    Result.UpdateConfigOptions(ParseConfigOptions(Response));

    FSessionsLock.Enter;
    try
      FSessions.Add(SessionId, Result);
    finally
      FSessionsLock.Leave;
    end;

    if Assigned(FAuditLog) then
      FAuditLog.RecordSessionNew(SessionId, Cwd);
    if Assigned(FLogger) then
      FLogger.Log(llInfo, 'Session created: ' + SessionId);
  finally
    Response.Free;
  end;
end;

function TAcpAgent.GetState: TAcpAgentState;
begin
  Result := FState;
end;

function TAcpAgent.ProcessId: DWORD;
begin
  if Assigned(FProcess) then
    Result := FProcess.ProcessId
  else
    Result := 0;
end;

function TAcpAgent.GetSession(const SessionId: string): TAcpSession;
begin
  FSessionsLock.Enter;
  try
    if not FSessions.TryGetValue(SessionId, Result) then
      Result := nil;
  finally
    FSessionsLock.Leave;
  end;
end;

procedure TAcpAgent.HandlePermissionRequest(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject);
var
  Req: TAcpPermissionRequest;
  OptionsArr: TJSONArray;
  ToolCallObj: TJSONObject;
  ArgsVal: TJSONValue;
  Decision: TAcpPermissionDecision;
  OutcomeObj: TJSONObject;
  SId, TcId, ToolName, ToolTitle, KindStr: string;
  ToolKindOrd: Integer;
begin
  if not Assigned(FPermissionPolicy) then
  begin
    { No explicit policy: build one from the configured permission mode so the
      decision is still recorded and enforceable. }
    var ModePolicy := TAcpModeBasedPermissionPolicy.Create(FConfig.PermissionMode, FWorkspaceRoot);
    ModePolicy.AllowUnsafeShell := FConfig.AllowUnsafeShell;
    { Add whitelisted executables }
    for var Exe in FConfig.AllowedExecutables do
      ModePolicy.ExecPolicy.AddAllowed(Exe);
    { Add extra protected paths }
    for var Pp in FConfig.ExtraProtectedPaths do
      ModePolicy.ProtectedPaths.AddProtected(Pp);
    { Set audit log path as protected }
    if Assigned(FAuditLog) then
      ModePolicy.ProtectedPaths.SetAuditLogPath(FAuditLog.FilePath);
    FPermissionPolicy := ModePolicy;
  end;

  Req := TAcpPermissionRequest.Create;
  try
    if TryGetString(Params, 'sessionId', SId) then
      Req.SessionId := SId;
    if TryGetObject(Params, 'toolCall', ToolCallObj) then
    begin
      if TryGetString(ToolCallObj, 'toolCallId', TcId) then
        Req.ToolCallId := TcId;
      { The ACP toolCall object may include title/kind/arguments/state. Extract
        everything that is present so the policy can decide on real data. }
      TryGetString(ToolCallObj, 'name', ToolName);
      Req.ToolName := ToolName;
      TryGetString(ToolCallObj, 'title', ToolTitle);
      Req.ToolTitle := ToolTitle;
      if TryGetString(ToolCallObj, 'kind', KindStr) then
        Req.ToolKind := ToolCallKindFromString(KindStr);
      ArgsVal := ToolCallObj.FindValue('arguments');
      if Assigned(ArgsVal) then
        Req.ToolArgumentsJson := SanitizeJsonForAudit(ArgsVal.ToJSON);
    end;
    Req.WorkingDirectory := FWorkspaceRoot;
    if TryGetArray(Params, 'options', OptionsArr) then
      Req.Options := ParsePermissionOptions(OptionsArr);

    Decision := FPermissionPolicy.Decide(Req);
    { Capture before Req is freed: the audit calls below must not read
      fields of the freed object (use-after-free; was observed corrupting
      tool_kind in the audit log). }
    ToolKindOrd := Ord(Req.ToolKind);
  finally
    Req.Free;
  end;

  if Decision.Allowed then
    TInterlocked.Increment(FAllowCount)
  else
    TInterlocked.Increment(FDenyCount);

  { Record the decision (allowed or denied) with the reason. For WorkspaceWrite
    decisions that include path fence results, also record the detailed path
    decision with normalized paths and deny category. }
  if Assigned(FAuditLog) then
  begin
    FAuditLog.RecordPermissionDecision(SId, TcId, ToolName, ToolKindOrd,
      Decision.Allowed, Decision.OptionId, Decision.Reason);
    if (FConfig.PermissionMode = pmWorkspaceWrite) and
       (Decision.DenyCategory <> pdcNone) then
      FAuditLog.RecordPathDecision(SId, TcId, ToolName, ToolKindOrd,
        PermissionModeToString(FConfig.PermissionMode), Decision.Allowed,
        Decision.OptionId, Decision.Reason,
        DenyCategoryToString(Decision.DenyCategory),
        Decision.FenceResult.NormalizedWorkspace,
        Decision.FenceResult.CheckedPaths,
        Decision.FenceResult.NormalizedPaths,
        Req.ToolArgumentsJson);
    if (FConfig.PermissionMode = pmWorkspaceWrite) and Decision.Allowed then
      FAuditLog.RecordPathDecision(SId, TcId, ToolName, ToolKindOrd,
        PermissionModeToString(FConfig.PermissionMode), Decision.Allowed,
        Decision.OptionId, Decision.Reason,
        DenyCategoryToString(pdcNone),
        Decision.FenceResult.NormalizedWorkspace,
        Decision.FenceResult.CheckedPaths,
        Decision.FenceResult.NormalizedPaths,
        Req.ToolArgumentsJson);
  end;
  if Assigned(FLogger) then
  begin
    if Decision.Allowed then
      FLogger.Log(llInfo, 'Permission ALLOW: ' + Decision.Reason)
    else
      FLogger.Log(llWarn, 'Permission DENY: ' + Decision.Reason);
  end;

  Result := TJSONObject.Create;
  OutcomeObj := TJSONObject.Create;
  if Decision.Outcome = poSelected then
  begin
    OutcomeObj.AddPair('outcome', 'selected');
    OutcomeObj.AddPair('optionId', Decision.OptionId);
  end
  else
  begin
    OutcomeObj.AddPair('outcome', 'cancelled');
  end;
  Result.AddPair('outcome', OutcomeObj);
end;

procedure TAcpAgent.HandleSessionUpdate(const Params: TJSONObject);
var
  SId: string;
  Session: TAcpSession;
  UpdateObj: TJSONObject;
  Event: TAcpEvent;
  KindStr: string;
begin
  if not TryGetString(Params, 'sessionId', SId) then Exit;

  FSessionsLock.Enter;
  try
    if not FSessions.TryGetValue(SId, Session) then
    begin
      if Assigned(FLogger) then
        FLogger.Log(llWarn, 'Update for unknown session: ' + SId);
      Exit;
    end;
  finally
    FSessionsLock.Leave;
  end;

  if not TryGetObject(Params, 'update', UpdateObj) then Exit;

  if ParseSessionUpdate(UpdateObj, Event) then
  begin
    try
      { Record a short audit entry for the event. }
      if Assigned(FAuditLog) and TryGetString(UpdateObj, 'sessionUpdate', KindStr) then
        FAuditLog.WriteEntry('session_event',
          TJSONObject.Create
            .AddPair('acp_session_id', SId)
            .AddPair('event_kind', KindStr));
      { Keep the session's config option cache in sync when the agent pushes
        a config_option_update notification (e.g. model fallback). }
      if Event.Kind = aekConfigOptionUpdate then
        Session.UpdateConfigOptions(
          (Event as TAcpConfigOptionUpdateEvent).ConfigOptions);
      try
        if Assigned(Session.OnEvent) then
          Session.OnEvent(Event);
      except
        on E: Exception do
          if Assigned(FLogger) then
            FLogger.Log(llError, 'Event callback error: ' + E.ClassName + ': ' + E.Message);
      end;
    finally
      Event.Free;
    end;
  end;
end;

end.
