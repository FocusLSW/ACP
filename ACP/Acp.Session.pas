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
    { Ownership bookkeeping, guarded by the owning agent's FSessionsLock. }
    FActiveCount: Integer;     { method calls and session/update dispatches in progress }
    FPromptCount: Integer;     { Prompt calls in progress (not the state: Cancel changes that) }
    FCloseRequested: Boolean;  { removed from the agent; freed when FActiveCount drops to 0 }
    FReleaseClaimed: Boolean;  { exactly one thread gets to free a closed session }
    FReleaseAllowed: Boolean;  { set by TAcpAgent right before it frees the session }
    FConstructed: Boolean;     { set at the end of Create; see BeforeDestruction }
    procedure SetState(Value: TAcpSessionState);
    { Every method that uses the session is bracketed by EnterCall/LeaveCall.
      After LeaveCall the object may be gone: touch nothing of Self. }
    procedure EnterCall(RefuseWhenClosed: Boolean);
    procedure LeaveCall;
    function ClaimRelease: Boolean;   { caller holds FSessionsLock }
    procedure EnterPrompt;
    procedure LeavePrompt;
    function GetConfigOptions: TArray<TAcpSessionConfigOption>;
    procedure UpdateConfigOptions(const NewOptions: TArray<TAcpSessionConfigOption>);
    function RunPrompt(Peer: TAcpJsonRpcPeer; const Prompt: TJSONArray;
      TimeoutMs: Cardinal): TAcpPromptResult;
  public
    constructor Create(Agent: TAcpAgent; const SessionId: string);
    destructor Destroy; override;
    { Sessions are owned by TAcpAgent. Freeing one directly raises
      EAcpSessionError (and leaves it registered and alive); use
      TAcpAgent.CloseSession instead. }
    procedure BeforeDestruction; override;
    function Prompt(const Text: string; TimeoutMs: Cardinal = 120000): TAcpPromptResult; overload;
    function Prompt(const Prompt: TJSONArray; TimeoutMs: Cardinal = 120000): TAcpPromptResult; overload;
    procedure Cancel;
    function GetState: TAcpSessionState;
    function SetConfigOption(const ConfigId, Value: string): TArray<TAcpSessionConfigOption>;
    property SessionId: string read FSessionId;
    { Called on the JSON-RPC reader thread for each session/update of this
      session. Set it right after NewSession, before the first Prompt:
      assigning it while an update is being dispatched is a data race on
      the method reference. TAcpAgent.Stop and Free raise EAcpError when
      called from it, because Stop waits for the reader thread. }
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

  { One TAcpAgent instance serves exactly one run: Start, use, Stop, Free.
    Start after Stop raises EAcpError; create a new instance instead. The
    sessions of the run stay owned by the agent until it is freed.

    Stop against calls on sessions: Prompt, Cancel and SetConfigOption may
    be running on other threads when Stop is called.
      - A call that waits for its answer is failed by Stop
        (EAcpJsonRpcError 'Peer stopped').
      - A call that has started its send is refused when it reaches the
        stopped queue (EAcpDisconnectedError).
      - A call that starts after Stop has begun is refused before it sends
        or allocates anything (EAcpDisconnectedError); the session state is
        left unchanged.
    Stop does not wait for these calls. It frees the JSON-RPC peer only when
    no call is inside it; otherwise the last such call frees it on return.
    Limits that remain: the agent object itself must outlive every call
    (free it only after they have returned, e.g. after joining the threads
    that make them); Stop must not run concurrently with another TAcpAgent
    method (a second, overlapping Stop returns at once without waiting for
    the first).

    Stop and Free from a session callback (OnEvent), from OnDisconnected or
    from a permission policy of this agent raise EAcpError and do nothing:
    those run on the reader thread, which Stop has to wait for. Hand the work
    to another thread. Stopping another agent from there is allowed.

    Stop waits a bounded time (10 s per thread) for the reader and writer
    threads. If one does not end (a callback or a transport write that does
    not return), Stop logs an llError and completes, and the agent keeps
    everything that thread can reach: peer, transport, sessions, audit log,
    logger, policy and the callback references. Free then returns without
    releasing them; they are reclaimed at a later Start or Free of any agent,
    or at unit finalization, once the thread has ended. If it never ends they
    stay until the process exits. While four agents of the process have such
    a thread, Start raises EAcpError. What the callbacks point at outside the
    agent (a form, an object of the caller) is not protected: keep it alive,
    or do not let callbacks block. }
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
    FStartedOnce: Boolean;
    { Lifetime of the JSON-RPC peer against calls on sessions, guarded by
      FSessionsLock. Prompt, Cancel, SetConfigOption and NewSession take the
      peer with AcquirePeer and give it back with ReleasePeer. Stop marks the
      peer closed (new calls are refused), stops it (which wakes the calls
      that wait for an answer) and frees it only when no call is using it;
      otherwise the last call to give it back frees it. }
    FPeerUsers: Integer;
    FPeerClosed: Boolean;
    FRetiredPeer: TAcpJsonRpcPeer;
    FStopClaimed: Boolean;
    { True until the Stop that tears down has made its last access to the agent;
      FState says aasStopped before that. }
    FStopRunning: Boolean;
    { The peer Stop has taken and not yet disposed of. }
    FStoppingPeer: TAcpJsonRpcPeer;
    { Set when Stop had to leave a peer thread running; see AbandonedAgents.
      FRetiredPeer then holds that peer until the agent is released. }
    FAbandoned: Boolean;
    FKeepInstance: Boolean;   { Destroy returns without releasing the memory }
    FReclaimable: Boolean;    { freed by the owner; guarded by AbandonedLock }
    procedure ReleaseResources;
    function AcquirePeer: TAcpJsonRpcPeer;
    procedure ReleasePeer;
    procedure HandleSessionUpdate(const Params: TJSONObject);
    procedure ReleaseSessionObject(Session: TAcpSession);
    procedure HandlePermissionRequest(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject);
    procedure SetState(Value: TAcpAgentState);
    function OnOwnIOThread: Boolean;
    function ResolveWorkspaceRoot: string;
    function ResolveAuditLogPath: string;
  public
    constructor Create; overload;
    constructor Create(Config: TAcpAgentConfig; Logger: IAcpLogger = nil); overload;
    destructor Destroy; override;
    procedure FreeInstance; override;
    procedure Start;
    procedure Stop;
    function NewSession(const Cwd: string; const McpServers: TJSONArray = nil): TAcpSession;
    function GetState: TAcpAgentState;
    function GetSession(const SessionId: string): TAcpSession;
    { Closes a session created by NewSession on this agent and sets Session
      to nil. This is a local operation: the session is unregistered (later
      session/update messages for its id are treated as unknown) and the
      object is freed; nothing is sent to the agent (session/close is not
      used). If calls have registered themselves on the session and not yet
      returned (Cancel or SetConfigOption on another thread, or a
      session/update dispatch, e.g. when called from its own OnEvent),
      CloseSession returns without waiting and the last of them frees the
      object when it returns.

      While the object is still alive, Prompt, Cancel and SetConfigOption
      called on it after the close raise EAcpSessionError; GetState and
      ConfigOptions may still be read. This is a diagnostic for misuse that
      happens to hit a live object, not a guarantee (see below).

      Raises EAcpSessionError, and leaves Session unchanged, if Session is
      not open on this agent or a Prompt call on it has not returned yet
      (after Cancel, wait for Prompt to return before closing).

      Threads: may be called from any thread, including the JSON-RPC reader
      thread (OnEvent of any session); it never waits for the agent.
      Must not run concurrently with Stop or Destroy of this agent (no
      public method of TAcpAgent may). Pass only a reference returned by
      NewSession that has not been closed yet: the check compares pointers,
      so a stale reference whose memory was reused by a new session would
      close that session.

      The deferred free protects only calls that have successfully registered,
      i.e. taken their count under the agent's lock before this close. It does
      NOT make the object pointer safe: a thread that has just invoked a method
      but not yet registered can lose the race with CloseSession, and a call on
      a dangling reference (e.g. one captured in a callback) is undefined, not
      reliably refused. The caller must still coordinate its threads so that no
      new call on a session is started while or after it is closed. As before,
      calls on a session must have returned before this agent is destroyed. }
    procedure CloseSession(var Session: TAcpSession);
    property InitializeResult: TAcpInitializeResult read FInitializeResult;
    function ProcessId: DWORD;
    { Fired once, on the JSON-RPC reader thread, when the transport to the
      agent breaks unexpectedly; a normal Stop does not fire it. Do not call
      Stop or Free from it (both raise EAcpError there): hand the work to
      another thread. }
    property OnDisconnected: TThreadProcedure read FOnDisconnected write FOnDisconnected;
    property OnRawMessage: TAcpRawMessageEvent read FOnRawMessage write FOnRawMessage;
    property PermissionPolicy: IAcpPermissionPolicy read FPermissionPolicy write FPermissionPolicy;
    property AuditLog: TAcpAuditLog read FAuditLog;
    property RunId: string read FRunId;
  end;

implementation

const
  { Agents whose Stop left a thread running before Start is refused. }
  MAX_STUCK_AGENTS = 4;

var
  { Agents whose Stop left a peer thread running. An entry leaves the list
    when its owner frees the agent after the thread has ended, or when
    ReclaimAbandoned finds both true. }
  AbandonedLock: TCriticalSection;
  AbandonedAgents: TList<TAcpAgent>;

{ Releases the agents that were freed by their owner and whose threads have
  ended since. Returns how many agents still have a running thread. }
function ReclaimAbandoned: Integer;
var
  Ready: TList<TAcpAgent>;
  Agent: TAcpAgent;
  I: Integer;
begin
  Result := 0;
  { nil once this unit is finalized; an agent may be freed after that. }
  if AbandonedLock = nil then
    Exit;
  Ready := TList<TAcpAgent>.Create;
  try
    AbandonedLock.Enter;
    try
      for I := AbandonedAgents.Count - 1 downto 0 do
      begin
        Agent := AbandonedAgents[I];
        if not Agent.FRetiredPeer.IOThreadsExited then
          Inc(Result)
        else if Agent.FReclaimable then
        begin
          Ready.Add(Agent);
          AbandonedAgents.Delete(I);
        end;
      end;
    finally
      AbandonedLock.Leave;
    end;
    { Outside the lock: releasing runs destructors of user objects. }
    for Agent in Ready do
    begin
      Agent.ReleaseResources;
      Agent.FreeInstance;
    end;
  finally
    Ready.Free;
  end;
end;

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
  FConstructed := True;
end;

destructor TAcpSession.Destroy;
begin
  FConfigOptionsLock.Free;
  FStateLock.Free;
  inherited;
end;

procedure TAcpSession.BeforeDestruction;
begin
  { Same pattern as TInterfacedObject.BeforeDestruction: refuse the free
    before anything is torn down, so a stray Session.Free can no longer turn
    into a double free in TAcpAgent.Destroy. A constructor that failed half
    way is torn down normally, so its exception is not replaced by this one. }
  if FConstructed and not FReleaseAllowed then
    raise EAcpSessionError.Create(
      'TAcpSession is owned by TAcpAgent; release it with TAcpAgent.CloseSession');
  inherited;
end;

procedure TAcpSession.EnterCall(RefuseWhenClosed: Boolean);
begin
  FAgent.FSessionsLock.Enter;
  try
    if RefuseWhenClosed and FCloseRequested then
      raise EAcpSessionError.Create('Session is closed or failed');
    Inc(FActiveCount);
  finally
    FAgent.FSessionsLock.Leave;
  end;
end;

function TAcpSession.ClaimRelease: Boolean;
begin
  Result := FCloseRequested and (FActiveCount = 0) and not FReleaseClaimed;
  if Result then
    FReleaseClaimed := True;
end;

procedure TAcpSession.LeaveCall;
var
  Agent: TAcpAgent;
  FreeNow: Boolean;
begin
  Agent := FAgent;
  Agent.FSessionsLock.Enter;
  try
    Dec(FActiveCount);
    FreeNow := ClaimRelease;
  finally
    Agent.FSessionsLock.Leave;
  end;
  { Outside the lock: freeing finalizes OnEvent, which may run user code.
    The session is no longer in FSessions, so nothing else owns it. }
  if FreeNow then
    Agent.ReleaseSessionObject(Self);
end;

procedure TAcpSession.EnterPrompt;
begin
  { CloseSession refuses to close while FPromptCount is not zero. The check
    and the increments happen under the lock CloseSession uses, so a prompt
    can neither start on a session that is being closed nor be overtaken by
    a close. The count is the only reliable "Prompt in progress" signal:
    Cancel changes the state while Prompt is still waiting. }
  FAgent.FSessionsLock.Enter;
  try
    EnterCall(True);
    Inc(FPromptCount);
  finally
    FAgent.FSessionsLock.Leave;
  end;
end;

procedure TAcpSession.LeavePrompt;
begin
  FAgent.FSessionsLock.Enter;
  try
    Dec(FPromptCount);
  finally
    FAgent.FSessionsLock.Leave;
  end;
  LeaveCall;
end;

procedure TAcpSession.SetState(Value: TAcpSessionState);
begin
  FStateLock.Enter;
  try
    { Closed is final: a call still in progress must not reopen the state. }
    if FState <> assClosed then
      FState := Value;
  finally
    FStateLock.Leave;
  end;
end;

function TAcpSession.Prompt(const Text: string; TimeoutMs: Cardinal): TAcpPromptResult;
var
  PromptArr: TJSONArray;
  Peer: TAcpJsonRpcPeer;
begin
  { Entered before the array is built, so a refused call leaks nothing. }
  EnterPrompt;
  try
    { RunPrompt would refuse only after the array exists and then leak it. }
    if (FState = assClosed) or (FState = assFailed) then
      raise EAcpSessionError.Create('Session is closed or failed');
    { After Stop has begun this raises EAcpDisconnectedError, still before
      the array exists. }
    Peer := FAgent.AcquirePeer;
    try
      PromptArr := TJSONArray.Create;
      PromptArr.Add(TJSONObject.Create
        .AddPair('type', 'text')
        .AddPair('text', Text));
      Result := RunPrompt(Peer, PromptArr, TimeoutMs);
    finally
      FAgent.ReleasePeer;
    end;
  finally
    LeavePrompt;
  end;
end;

function TAcpSession.Prompt(const Prompt: TJSONArray; TimeoutMs: Cardinal): TAcpPromptResult;
var
  Peer: TAcpJsonRpcPeer;
begin
  EnterPrompt;
  try
    { A call refused here (closed session, or Stop has begun) has not taken
      the array: it still belongs to the caller. }
    Peer := FAgent.AcquirePeer;
    try
      Result := RunPrompt(Peer, Prompt, TimeoutMs);
    finally
      FAgent.ReleasePeer;
    end;
  finally
    LeavePrompt;
  end;
end;

function TAcpSession.RunPrompt(Peer: TAcpJsonRpcPeer; const Prompt: TJSONArray;
  TimeoutMs: Cardinal): TAcpPromptResult;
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
    Response := Peer.SendRequest('session/prompt', Params, TimeoutMs);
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
var
  Peer: TAcpJsonRpcPeer;
begin
  EnterCall(True);
  try
    { Taken before anything changes: a Cancel refused because Stop has
      begun leaves the state and the counters alone. }
    Peer := FAgent.AcquirePeer;
    try
      SetState(assCancelling);
      TInterlocked.Increment(FAgent.FCancelCount);
      if Assigned(FAgent.FAuditLog) then
        FAgent.FAuditLog.RecordSessionState(FSessionId, 'cancelling');
      Peer.SendNotification('session/cancel',
        TJSONObject.Create.AddPair('sessionId', FSessionId));
      if Assigned(FAgent.FAuditLog) then
        FAgent.FAuditLog.RecordCancel(FSessionId);
    finally
      FAgent.ReleasePeer;
    end;
  finally
    LeaveCall;
  end;
end;

function TAcpSession.GetState: TAcpSessionState;
begin
  EnterCall(False);      { reading is allowed on a closed, still alive session }
  try
    FStateLock.Enter;
    try
      Result := FState;
    finally
      FStateLock.Leave;
    end;
  finally
    LeaveCall;
  end;
end;

function TAcpSession.GetConfigOptions: TArray<TAcpSessionConfigOption>;
begin
  EnterCall(False);
  try
    FConfigOptionsLock.Enter;
    try
      Result := FConfigOptions;
    finally
      FConfigOptionsLock.Leave;
    end;
  finally
    LeaveCall;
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
  Peer: TAcpJsonRpcPeer;
begin
  EnterCall(True);
  try
    { Taken before Params exists, so a refused call allocates nothing. }
    Peer := FAgent.AcquirePeer;
    try
      Params := TJSONObject.Create;
      Params.AddPair('sessionId', FSessionId);
      Params.AddPair('configId', ConfigId);
      Params.AddPair('value', Value);
      Response := Peer.SendRequest('session/set_config_option', Params,
        FAgent.FConfig.RequestTimeoutMs);
      try
        Result := ParseConfigOptions(Response);
        UpdateConfigOptions(Result);
      finally
        Response.Free;
      end;
    finally
      FAgent.ReleasePeer;
    end;
  finally
    LeaveCall;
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
  FStartedOnce := False;
end;

destructor TAcpAgent.Destroy;
var
  StillRunning: Boolean;
begin
  { Checked before anything is torn down: an exception from here leaves the
    agent whole and running. }
  FSessionsLock.Enter;
  try
    if OnOwnIOThread then
      raise EAcpError.Create(
        'TAcpAgent cannot be freed from a callback on its own reader thread');
  finally
    FSessionsLock.Leave;
  end;
  Stop;

  if FAbandoned then
  begin
    AbandonedLock.Enter;
    try
      StillRunning := not FRetiredPeer.IOThreadsExited;
      if not StillRunning then
        AbandonedAgents.Remove(Self);
    finally
      AbandonedLock.Leave;
    end;
    if StillRunning then
    begin
      { FreeInstance keeps the object; ReclaimAbandoned releases it later. }
      FKeepInstance := True;
      Exit;
    end;
  end;

  ReleaseResources;
  inherited;
  ReclaimAbandoned;
end;

procedure TAcpAgent.FreeInstance;
begin
  if FKeepInstance then
  begin
    FKeepInstance := False;
    { Last touch by the freeing thread: from here the agent may be reclaimed. }
    AbandonedLock.Enter;
    try
      FReclaimable := True;
    finally
      AbandonedLock.Leave;
    end;
  end
  else
    inherited;
end;

procedure TAcpAgent.ReleaseResources;
begin
  FSessionsLock.Enter;
  try
    for var Pair in FSessions do
      ReleaseSessionObject(Pair.Value);
    FSessions.Clear;
  finally
    FSessionsLock.Leave;
  end;

  { Normally nil: the last call that used the stopped peer has freed it. It
    is still set only when the agent is freed while such a call runs, which
    the contract forbids (calls must have returned before Destroy). }
  FreeAndNil(FRetiredPeer);
  FSessions.Free;
  FSessionsLock.Free;
  FInitializeResult.Free;
  FreeAndNil(FAuditLog);
end;

{ Call under FSessionsLock. True on a reader or writer thread that a Stop which
  has not finished still has to deal with: the peer may be the agent's, taken
  by Stop, or already given up on (FRetiredPeer). A Stop that failed has not
  finished either (FState). Once Stop has returned, a given-up thread may call
  Free: the agent is then kept until it has ended. }
function TAcpAgent.OnOwnIOThread: Boolean;
begin
  Result := (Assigned(FPeer) and FPeer.IsCurrentThreadIOThread) or
    (Assigned(FStoppingPeer) and FStoppingPeer.IsCurrentThreadIOThread) or
    ((FStopRunning or (FState <> aasStopped)) and Assigned(FRetiredPeer) and
     FRetiredPeer.IsCurrentThreadIOThread);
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
  { Refuse a second run before anything is allocated: the previous run's
    audit log, initialize result and sessions are still owned by this
    instance (and the sessions refer to its connection). }
  if FStartedOnce then
    raise EAcpError.Create('TAcpAgent cannot restart after Stop; create a new TAcpAgent instance');
  if ReclaimAbandoned >= MAX_STUCK_AGENTS then
    raise EAcpError.Create('Too many stopped agents still have a running ' +
      'thread (a callback or a write that does not return): restart the process');
  FStartedOnce := True;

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
  Peer: TAcpJsonRpcPeer;
  FreePeerNow: Boolean;
begin
  if FState = aasStopped then Exit;

  { From here on no call can take the peer: Prompt, Cancel, SetConfigOption
    and NewSession raise EAcpDisconnectedError. Calls that already hold it
    keep it alive (see FPeerUsers). A second Stop that overlaps this one
    (outside the contract: Stop must not run concurrently with other
    methods of this agent) returns at once instead of tearing down twice. }
  FSessionsLock.Enter;
  try
    if FStopClaimed then
      Exit;
    { Before anything changes: a refused Stop leaves the agent running. }
    if OnOwnIOThread then
      raise EAcpError.Create('TAcpAgent.Stop cannot be called from a callback ' +
        'on the agent''s own reader thread');
    FStopClaimed := True;
    FStopRunning := True;
    FPeerClosed := True;
    if Assigned(FPeer) then
    begin
      FStoppingPeer := FPeer;
      FPeer := nil;
    end;
    Peer := FStoppingPeer;
  finally
    FSessionsLock.Leave;
  end;

  { An exception out of the teardown (a logger that raises, for example) gives
    the claim back, so that Stop or Free can run it again and finish. }
  try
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

    if Assigned(Peer) then
    begin
      { Joins the reader and writer threads (bounded) and fails every request
        still waiting for an answer, which wakes the calls blocked in
        SendRequest. Not under FSessionsLock: a callback on the reader thread
        may take it (CloseSession) and Stop waits for that thread. }
      Peer.Stop;
      if not Peer.IOThreadsExited then
      begin
        { That thread still runs code of this agent and of the peer: keep both
          (see the class comment). }
        FSessionsLock.Enter;
        try
          FAbandoned := True;
          FRetiredPeer := Peer;
          FStoppingPeer := nil;
        finally
          FSessionsLock.Leave;
        end;
        AbandonedLock.Enter;
        try
          AbandonedAgents.Add(Self);
        finally
          AbandonedLock.Leave;
        end;
        if Assigned(FLogger) then
          FLogger.Log(llError, 'Stop: a JSON-RPC thread did not exit; the agent''s ' +
            'resources are kept until it does');
        Peer := nil;
      end;
      { Free only when no call is inside the peer. A call that took the peer
        before Stop began may still be in its send path; it returns promptly
        (its send is refused or its request has just been failed) and the last
        such call frees the peer in ReleasePeer. Stop does not wait for it. }
      FSessionsLock.Enter;
      try
        FreePeerNow := (Peer <> nil) and (FPeerUsers = 0);
        if (Peer <> nil) and not FreePeerNow then
          FRetiredPeer := Peer;
        FStoppingPeer := nil;
      finally
        FSessionsLock.Leave;
      end;
      if FreePeerNow then
        Peer.Free;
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
  except
    FSessionsLock.Enter;
    try
      FStopClaimed := False;
    finally
      FSessionsLock.Leave;
    end;
    FStopRunning := False;   // last access: see the field
    raise;
  end;
  FStopRunning := False;     // last access: see the field
end;

function TAcpAgent.NewSession(const Cwd: string; const McpServers: TJSONArray): TAcpSession;
var
  Params: TJSONObject;
  Response: TJSONObject;
  SessionId: string;
  WaitStart: Int64;
  StopEvent: TEvent;
  HeartbeatThread: TThread;
  Peer: TAcpJsonRpcPeer;
begin
  if FState <> aasReady then
    raise EAcpError.Create('Agent not ready');

  Peer := AcquirePeer;
  try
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
        Response := Peer.SendRequest('session/new', Params,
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
  finally
    ReleasePeer;
  end;

  try
    SessionId := RequireString(Response, 'sessionId');
    Result := TAcpSession.Create(Self, SessionId);
    try
      Result.UpdateConfigOptions(ParseConfigOptions(Response));

      FSessionsLock.Enter;
      try
        { Raises if the agent repeated the id of a registered session. }
        FSessions.Add(SessionId, Result);
      finally
        FSessionsLock.Leave;
      end;
    except
      { Not registered, so nothing else can reach it. }
      ReleaseSessionObject(Result);
      raise;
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

function TAcpAgent.AcquirePeer: TAcpJsonRpcPeer;
begin
  FSessionsLock.Enter;
  try
    if FPeerClosed or (FPeer = nil) then
      raise EAcpDisconnectedError.Create('Agent is stopped or not started: call refused');
    Inc(FPeerUsers);
    Result := FPeer;
  finally
    FSessionsLock.Leave;
  end;
end;

procedure TAcpAgent.ReleasePeer;
var
  ToFree: TAcpJsonRpcPeer;
begin
  ToFree := nil;
  FSessionsLock.Enter;
  try
    Dec(FPeerUsers);
    if (FPeerUsers = 0) and Assigned(FRetiredPeer) and not FAbandoned then
    begin
      ToFree := FRetiredPeer;
      FRetiredPeer := nil;
    end;
  finally
    FSessionsLock.Leave;
  end;
  { Outside the lock. Stop has already stopped this peer and joined its
    threads, so freeing it runs no callback and waits for nothing. }
  ToFree.Free;
end;

procedure TAcpAgent.ReleaseSessionObject(Session: TAcpSession);
begin
  Session.FReleaseAllowed := True;
  Session.Free;
end;

procedure TAcpAgent.CloseSession(var Session: TAcpSession);
var
  Target: TAcpSession;
  Pair: TPair<string, TAcpSession>;
  Registered: Boolean;
  SessionId: string;
  FreeNow: Boolean;
begin
  Target := Session;
  if Target = nil then
    Exit;

  FSessionsLock.Enter;
  try
    { Compare pointers only: Target may be a stale reference, so it must not
      be dereferenced before it is known to be registered here. }
    Registered := False;
    for Pair in FSessions do
      if Pair.Value = Target then
      begin
        Registered := True;
        Break;
      end;
    if not Registered then
      raise EAcpSessionError.Create('Session is not open on this agent');
    { Not the session state: Cancel moves it to cancelling while Prompt is
      still waiting on another thread and will touch the session when it
      returns. }
    if Target.FPromptCount > 0 then
      raise EAcpSessionError.Create(
        'Cannot close a session while a Prompt call on it has not returned');

    SessionId := Target.FSessionId;
    FSessions.Remove(SessionId);
    Target.SetState(assClosed);
    Target.FCloseRequested := True;
    FreeNow := Target.ClaimRelease;
  finally
    FSessionsLock.Leave;
  end;
  Session := nil;
  { From here on only SessionId is used: when FreeNow is False the last call in
    progress may free Target at any moment. Nothing is sent to the agent, so
    this never waits and never touches the peer (see the interface comment). }
  try
    if Assigned(FAuditLog) then
      FAuditLog.RecordSessionState(SessionId, 'closed');
    if Assigned(FLogger) then
      FLogger.Log(llInfo, 'Session closed: ' + SessionId);
  finally
    { This thread claimed the release; a logger that raises must not lose it. }
    if FreeNow then
      ReleaseSessionObject(Target);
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
  AuditPayload: TJSONObject;
begin
  if not TryGetString(Params, 'sessionId', SId) then Exit;

  FSessionsLock.Enter;
  try
    { Keeps Session alive until LeaveCall, even if CloseSession unregisters
      it meanwhile. }
    if FSessions.TryGetValue(SId, Session) then
      Session.EnterCall(True)
    else
      Session := nil;
  finally
    FSessionsLock.Leave;
  end;
  if Session = nil then
  begin
    { Logged outside the lock: a logger may call back into the agent. }
    if Assigned(FLogger) then
      FLogger.Log(llWarn, 'Update for unknown session: ' + SId);
    Exit;
  end;

  try
    if not TryGetObject(Params, 'update', UpdateObj) then Exit;

    if ParseSessionUpdate(UpdateObj, Event) then
    begin
      try
        { Record a short audit entry for the event. }
        if Assigned(FAuditLog) and TryGetString(UpdateObj, 'sessionUpdate', KindStr) then
        begin
          { WriteEntry clones the payload and does not take ownership. }
          AuditPayload := TJSONObject.Create;
          try
            AuditPayload.AddPair('acp_session_id', SId);
            AuditPayload.AddPair('event_kind', KindStr);
            FAuditLog.WriteEntry('session_event', AuditPayload);
          finally
            AuditPayload.Free;
          end;
        end;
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
  finally
    Session.LeaveCall;
  end;
end;

initialization
  AbandonedLock := TCriticalSection.Create;
  AbandonedAgents := TList<TAcpAgent>.Create;

finalization
  { Whatever still has a running thread is left to the process exit. }
  ReclaimAbandoned;
  FreeAndNil(AbandonedAgents);
  FreeAndNil(AbandonedLock);

end.
