unit AcpGui.SnifferCore;

{ Protocol-sniffer runner for the ACP Dashboard GUI. Encapsulates the
  flow used by the verified CLI tool AcpProtocolSniffer.dpr (task SNIFF01
  PASS): construct TAcpAgent, hook OnRawMessage, send one prompt, collect
  bidirectional raw JSON-RPC traffic. The runner executes entirely on a
  worker thread; UI must only receive callbacks marshalled via
  TThread.Queue/TThread.Synchronize.

  Thread-safety rules:
    * OnMessageCaptured fires on the worker (reader) thread. Callers MUST
      touch VCL only via TThread.Queue(nil, procedure ... end).
    * OnComplete fires on the worker thread after the prompt finishes
      (success / timeout / error / cancelled). Same marshalling rule.
    * Call Cancel() from the UI thread to request termination; it signals
      the session to cancel and joins the worker.
}

interface

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.IOUtils,
  System.JSON,
  Winapi.Windows,
  Acp.Types,
  Acp.Errors,
  Acp.JsonUtils,
  Acp.Logging,
  Acp.Transport,
  Acp.StdioTransport,
  Acp.Process,
  Acp.JsonRpc,
  Acp.Events,
  Acp.Protocol,
  Acp.Session,
  Acp.Permissions,
  Acp.AuditLog,
  Acp.PathFence;

type
  TSnifferFinishKind = (sfSuccess, sfTimeout, sfError, sfCancelled);

  TMessageCapturedEvent = reference to procedure(
    Direction: TAcpMessageDirection;
    const Timestamp: TDateTime;
    const RawJson: string);

  TSnifferCompleteEvent = reference to procedure(
    FinishKind: TSnifferFinishKind;
    const Message: string);

  { TAcpSnifferRunner
    Lifetime: created by UI thread. Start() spawns a worker that owns the
    TAcpAgent. Cancel() is safe to call from the UI thread; it signals the
    in-flight prompt and waits for the worker to finish. Destroy() also
    safely cancels an in-flight run. }
  TAcpSnifferRunner = class
  private
    FLock: TCriticalSection;
    FThread: TThread;
    FAgent: TAcpAgent;
    FSession: TAcpSession;
    FCancelEvent: TEvent;
    FFinished: Boolean;
    FOnMessageCaptured: TMessageCapturedEvent;
    FOnComplete: TSnifferCompleteEvent;
    FFilterStr: string;
    FPrompt: string;
    FWorkDir: string;
    FPermMode: TAcpPermissionMode;
    FTimeoutMs: Cardinal;
    procedure DoWork;
    procedure HandleRawMessage(Direction: TAcpMessageDirection;
      const Timestamp: TDateTime; const RawJson: string);
  public
    constructor Create;
    destructor Destroy; override;
    procedure Start(const Prompt, WorkDir: string;
      PermMode: TAcpPermissionMode; TimeoutMs: Cardinal;
      const FilterStr: string;
      const OnCaptured: TMessageCapturedEvent;
      const OnComplete: TSnifferCompleteEvent);
    { Signal cancel to the in-flight prompt and wait for the worker to
      exit. Safe to call multiple times / when idle. }
    procedure Cancel;
    function IsRunning: Boolean;
    property OnMessageCaptured: TMessageCapturedEvent
      read FOnMessageCaptured write FOnMessageCaptured;
    property OnComplete: TSnifferCompleteEvent
      read FOnComplete write FOnComplete;
  end;

implementation

{ TAcpSnifferRunner }

constructor TAcpSnifferRunner.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FCancelEvent := TEvent.Create(nil, True, False, '');
  FFinished := False;
  FAgent := nil;
  FSession := nil;
  FThread := nil;
end;

destructor TAcpSnifferRunner.Destroy;
begin
  Cancel;
  FCancelEvent.Free;
  FLock.Free;
  inherited;
end;

function TAcpSnifferRunner.IsRunning: Boolean;
begin
  FLock.Enter;
  try
    Result := Assigned(FThread) and not FFinished;
  finally
    FLock.Leave;
  end;
end;

procedure TAcpSnifferRunner.Start(const Prompt, WorkDir: string;
  PermMode: TAcpPermissionMode; TimeoutMs: Cardinal;
  const FilterStr: string;
  const OnCaptured: TMessageCapturedEvent;
  const OnComplete: TSnifferCompleteEvent);
begin
  Cancel;  { ensure any previous run is finished }
  FLock.Enter;
  try
    if Assigned(FThread) then
    begin
      FThread.Free;
      FThread := nil;
    end;
    FFinished := False;
    FCancelEvent.ResetEvent;
    FPrompt := Prompt;
    FWorkDir := WorkDir;
    FPermMode := PermMode;
    FTimeoutMs := TimeoutMs;
    FFilterStr := FilterStr;
    FOnMessageCaptured := OnCaptured;
    FOnComplete := OnComplete;
  finally
    FLock.Leave;
  end;

  { The anonymous thread owns the agent; the TAcpAgent itself manages the
    child opencode.exe process via its embedded Job Object so even abnormal
    thread termination will not orphan the subprocess. We additionally call
    Agent.Stop in DoWork's finally block. }
  FThread := TThread.CreateAnonymousThread(
    procedure
    begin
      try
        Self.DoWork;
      except
        { Swallow so the anonymous thread does not leak an unhandled
          exception; DoWork already routes the error to OnComplete. }
      end;
    end);
  FThread.FreeOnTerminate := False;
  FThread.Start;
end;

procedure TAcpSnifferRunner.HandleRawMessage(
  Direction: TAcpMessageDirection; const Timestamp: TDateTime;
  const RawJson: string);
var
  LocalFilter: string;
  Handler: TMessageCapturedEvent;
begin
  FLock.Enter;
  try
    LocalFilter := FFilterStr;
    Handler := FOnMessageCaptured;
  finally
    FLock.Leave;
  end;
  if not Assigned(Handler) then Exit;
  if LocalFilter <> '' then
    if Pos(LowerCase(LocalFilter), LowerCase(RawJson)) = 0 then
      Exit;
  { The handler is responsible for marshalling to the UI thread; we
    deliberately do NOT touch VCL here. }
  Handler(Direction, Timestamp, RawJson);
end;

procedure TAcpSnifferRunner.DoWork;
var
  Config: TAcpAgentConfig;
  RawHandler: TAcpRawMessageEvent;
  OnEventHandler: TAcpEventCallback;
  PromptResult: TAcpPromptResult;
  FinishKind: TSnifferFinishKind;
  FinishMsg: string;
  LocalPrompt, LocalWorkDir: string;
  LocalPerm: TAcpPermissionMode;
  LocalTimeout: Cardinal;
  CompleteHandler: TSnifferCompleteEvent;
begin
  FLock.Enter;
  try
    LocalPrompt := FPrompt;
    LocalWorkDir := FWorkDir;
    LocalPerm := FPermMode;
    LocalTimeout := FTimeoutMs;
    CompleteHandler := FOnComplete;
  finally
    FLock.Leave;
  end;

  FinishMsg := '';

  try
    Config := TAcpAgentConfig.Default;
    Config.WorkingDirectory := LocalWorkDir;
    Config.WorkspaceRoot := LocalWorkDir;
    Config.PermissionMode := LocalPerm;
    FAgent := TAcpAgent.Create(Config, nil);
    try
      FAgent.PermissionPolicy := TAcpModeBasedPermissionPolicy.Create(LocalPerm, LocalWorkDir);

      { Hook OnRawMessage BEFORE Agent.Start so every bidirectional message
        is captured from the very first initialize handshake onward. The
        callback fires on the peer's reader thread. }
      RawHandler :=
        procedure(Direction: TAcpMessageDirection; const Timestamp: TDateTime;
          const RawJson: string)
        begin
          Self.HandleRawMessage(Direction, Timestamp, RawJson);
        end;
      FAgent.OnRawMessage := RawHandler;

      FAgent.Start;
      FSession := FAgent.NewSession(LocalWorkDir);

      OnEventHandler :=
        procedure(const Event: TAcpEvent)
        begin
          { We do not surface per-event data to the UI here; the sniffer
            tab is only interested in raw JSON-RPC traffic. Silently
            consume so the session does not block on the event queue. }
        end;
      FSession.OnEvent := OnEventHandler;

      try
        PromptResult := FSession.Prompt(LocalPrompt, LocalTimeout);
        try
          FinishKind := sfSuccess;
          FinishMsg := 'StopReason=' + StopReasonToString(PromptResult.StopReason) +
            ' in=' + IntToStr(PromptResult.InputTokens) +
            ' out=' + IntToStr(PromptResult.OutputTokens);
        finally
          PromptResult.Free;
        end;
      except
        on E: EAcpTimeoutError do
        begin
          FinishKind := sfTimeout;
          FinishMsg := 'Timeout after ' + IntToStr(LocalTimeout) + 'ms';
        end;
        on E: Exception do
        begin
          { Detect cancellation by checking the cancel event. }
          if FCancelEvent.WaitFor(0) = wrSignaled then
          begin
            FinishKind := sfCancelled;
            FinishMsg := 'Cancelled by user';
          end
          else
          begin
            FinishKind := sfError;
            FinishMsg := E.ClassName + ': ' + E.Message;
          end;
        end;
      end;
    finally
      try
        if Assigned(FAgent) then
          FAgent.Stop;
      except
      end;
      FreeAndNil(FAgent);
      FSession := nil;
    end;
  except
    on E: Exception do
    begin
      FinishKind := sfError;
      FinishMsg := E.ClassName + ': ' + E.Message;
    end;
  end;

  FLock.Enter;
  try
    FFinished := True;
  finally
    FLock.Leave;
  end;

  if Assigned(CompleteHandler) then
    CompleteHandler(FinishKind, FinishMsg);
end;

procedure TAcpSnifferRunner.Cancel;
var
  T: TThread;
begin
  FLock.Enter;
  try
    if not Assigned(FThread) then Exit;
    FCancelEvent.SetEvent;
    { Try to cancel the in-flight prompt so the session returns quickly. }
    try
      if Assigned(FSession) then
        FSession.Cancel;
    except
    end;
    T := FThread;
  finally
    FLock.Leave;
  end;

  { Wait for the worker to finish. We must not hold FLock while waiting. }
  if T <> nil then
  begin
    try
      T.WaitFor;
    except
    end;
    FLock.Enter;
    try
      try
        T.Free;
      except
      end;
      FThread := nil;
    finally
      FLock.Leave;
    end;
  end;
end;

end.
