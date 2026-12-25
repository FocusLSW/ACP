unit Acp.Tests.StopSafety;

{ TAcpAgent.Stop and Free in the two situations where the peer's threads
  cannot be joined.

    STP-01..04  Stop or Free called from a session callback, a permission
                policy or OnDisconnected (all run on the reader thread): the
                call is refused with EAcpError and nothing is torn down.
    STP-05      Stopping another agent from a callback stays allowed.
    STP-06..07  A callback (reader) or a transport write (writer) outlasts the
                join bound of Stop: what that thread can still reach stays
                alive, also across Free, and is reclaimed once it has ended.
    STP-08      Such agents are limited: Start is refused while four of them
                still have a running thread.
    STP-09      A real child process that stops reading its stdin, so the
                writer blocks in the pipe: Stop still returns, ends the child
                and fails the waiting call.
    STP-10..11  As STP-06 and STP-08 with real child processes and pipes.
    STP-12      Something else still holds the child's stderr pipe (a
                grandchild): Stop cancels the pending read and returns.
    STP-13..14  Stop or Free from the logger while it logs a stderr line, that
                is on the stderr reader thread.
    STP-15      Close of the stdio transport cannot get the writer out: it
                gives up after its bound and the destructor closes the handle.
    STP-16      The stderr reader does not end: Stop gives it up, and its pipe
                is closed when the thread ends.
    STP-17      The writer cannot be got out: how long Stop takes, and that the
                child is force-killed.
    STP-18      Start of a second agent between the pipe creation
                and the CreateProcess of the first one.
    STP-20      Free from a callback while another thread is inside Stop.
    STP-21      A logger raises inside Stop; a second Stop finishes the job.
    STP-22      The same once Stop has given the reader thread up.
    STP-23      The same after Stop reports stopped, before it returns.
    STP-19      The stderr reader ends between Stop's give-up and
                the hand-over of the thread.

  Only the public API is used, so the same tests run against a build without
  the fix. Lifetimes are observed with counters, never by reading objects that
  may be gone: the transport wrapper is destroyed exactly when the peer is,
  and the permission policy exactly when the agent's fields are.

  Unsafe state: when a test finds that something a held thread uses has been
  freed, that thread is parked for good and the objects are leaked; run such a
  build with --isolate. The tests with a held thread take one or two join
  bounds (10 s each). }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.IOUtils,
  Winapi.Windows,
  Acp.TestFramework, Acp.Types, Acp.Errors, Acp.Events, Acp.Transport,
  Acp.Permissions, Acp.Session, Acp.TestLogger, Acp.SessionTestHarness,
  Acp.ByteStreamTransport, Acp.Logging, Acp.StdioTransport;

const
  HOLD_MS = 45000;        // a held thread gives up after this
  RETURN_BOUND_MS = 25000;
  RECLAIM_BOUND_MS = 10000;
  ABANDON_LOG = 'did not exit';   // the llError of a Stop that had to give up

type
  TCounters = class
  public
    TransportDestroyed: Integer;
    PolicyDestroyed: Integer;
    function Transports: Integer;
    function Policies: Integer;
  end;

  { Blocks a thread until released; Park makes a released thread stay. }
  TGate = class
  private
    FOpen: TEvent;
    FEntered: TEvent;
    FPark: TEvent;      // never set
    FParked: Integer;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Hold;
    procedure Open;
    procedure Abandon;
    function WaitEntered: Boolean;
  end;

  { Forwards to the byte stream. A line containing HoldText is held on the
    writer thread before it is written. }
  TWrappedTransport = class(TInterfacedObject, IAcpTransport)
  private
    FInner: IAcpTransport;
    FCounters: TCounters;
    FGate: TGate;
    FHoldText: string;
  public
    constructor Create(const Inner: IAcpTransport; Counters: TCounters;
      Gate: TGate; const HoldText: string);
    destructor Destroy; override;
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;
  end;

  TProbePolicy = class(TInterfacedObject, IAcpPermissionPolicy)
  private
    FCounters: TCounters;
    FOnDecide: TProc;
  public
    constructor Create(Counters: TCounters; const OnDecide: TProc);
    destructor Destroy; override;
    function Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
  end;

  TRig = class
  public
    Log: ITestLogRecorder;
    Bytes: IAcpByteStreamTransport;
    Script: TInProcessAgent;
    Counters: TCounters;
    Gate: TGate;
    Agent: TAcpAgent;
    Session: TAcpSession;
    { Kept here as well, so that a callback's closure outlives its session. }
    Callback: TAcpEventCallback;
    Leak: Boolean;
    constructor Create(const HoldText: string = '');
    destructor Destroy; override;
    procedure Start;
    procedure SendUpdate;
  end;

  TCall = class(TThread)
  private
    FBody: TProc;
  protected
    procedure Execute; override;
  public
    Outcome: string;    // '' = returned normally, else exception class name
    constructor Create(const Body: TProc);
    function Joined(TimeoutMs: Cardinal): Boolean;
  end;

{ TCounters }

function TCounters.Transports: Integer;
begin
  Result := TInterlocked.CompareExchange(TransportDestroyed, 0, 0);
end;

function TCounters.Policies: Integer;
begin
  Result := TInterlocked.CompareExchange(PolicyDestroyed, 0, 0);
end;

{ TGate }

constructor TGate.Create;
begin
  inherited Create;
  FOpen := TEvent.Create(nil, True, False, '');
  FEntered := TEvent.Create(nil, True, False, '');
  FPark := TEvent.Create(nil, True, False, '');
end;

destructor TGate.Destroy;
begin
  FPark.Free;
  FEntered.Free;
  FOpen.Free;
  inherited;
end;

procedure TGate.Hold;
begin
  FEntered.SetEvent;
  FOpen.WaitFor(HOLD_MS);
  if TInterlocked.CompareExchange(FParked, 0, 0) = 1 then
    FPark.WaitFor(INFINITE);
end;

procedure TGate.Open;
begin
  FOpen.SetEvent;
end;

procedure TGate.Abandon;
begin
  TInterlocked.Exchange(FParked, 1);
  FOpen.SetEvent;
end;

function TGate.WaitEntered: Boolean;
begin
  Result := FEntered.WaitFor(5000) = wrSignaled;
end;

{ TWrappedTransport }

constructor TWrappedTransport.Create(const Inner: IAcpTransport;
  Counters: TCounters; Gate: TGate; const HoldText: string);
begin
  inherited Create;
  FInner := Inner;
  FCounters := Counters;
  FGate := Gate;
  FHoldText := HoldText;
end;

destructor TWrappedTransport.Destroy;
begin
  FInner := nil;
  TInterlocked.Increment(FCounters.TransportDestroyed);
  inherited;
end;

procedure TWrappedTransport.Start;
begin
  FInner.Start;
end;

procedure TWrappedTransport.SendLine(const ALine: UTF8String);
begin
  if (FHoldText <> '') and (Pos(FHoldText, string(ALine)) > 0) then
  begin
    FGate.Hold;
    { The stream was closed while this write was held. }
    if not FInner.IsConnected then
      Exit;
  end;
  FInner.SendLine(ALine);
end;

function TWrappedTransport.ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
begin
  Result := FInner.ReadLine(ALine, TimeoutMs);
end;

procedure TWrappedTransport.Close;
begin
  FInner.Close;
end;

function TWrappedTransport.GetState: TAcpTransportState;
begin
  Result := FInner.GetState;
end;

function TWrappedTransport.IsConnected: Boolean;
begin
  Result := FInner.IsConnected;
end;

{ TProbePolicy }

constructor TProbePolicy.Create(Counters: TCounters; const OnDecide: TProc);
begin
  inherited Create;
  FCounters := Counters;
  FOnDecide := OnDecide;
end;

destructor TProbePolicy.Destroy;
begin
  TInterlocked.Increment(FCounters.PolicyDestroyed);
  inherited;
end;

function TProbePolicy.Decide(const Request: TAcpPermissionRequest): TAcpPermissionDecision;
begin
  if Assigned(FOnDecide) then
    FOnDecide();
  Result := Default(TAcpPermissionDecision);
end;

{ TRig }

constructor TRig.Create(const HoldText: string);
var
  Config: TAcpAgentConfig;
  Inner: IAcpTransport;
  C: TCounters;
  G: TGate;
  Text: string;
begin
  inherited Create;
  Log := NewTestLogRecorder;
  Bytes := NewByteStreamTransport;
  Script := TInProcessAgent.Create(Bytes);
  Counters := TCounters.Create;
  Gate := TGate.Create;
  Config := NewInjectedAgentConfig(Bytes, TestTempDir, '-');
  Inner := Bytes;
  C := Counters;
  G := Gate;
  Text := HoldText;
  Config.TransportFactory :=
    function: IAcpTransport
    begin
      Result := TWrappedTransport.Create(Inner, C, G, Text);
    end;
  Agent := TAcpAgent.Create(Config, Log);
end;

destructor TRig.Destroy;
begin
  if not Leak then
  begin
    Gate.Open;
    FreeAndNil(Agent);
    FreeAndNil(Script);
    Callback := nil;
    Bytes := nil;
    Log := nil;
    FreeAndNil(Gate);
    FreeAndNil(Counters);
  end;
  inherited;
end;

procedure TRig.Start;
begin
  Agent.Start;
  Session := Agent.NewSession(TestTempDir);
end;

procedure TRig.SendUpdate;
begin
  Script.SendSessionUpdate(Session.SessionId, AgentMessageChunk('x'));
end;

{ TCall }

constructor TCall.Create(const Body: TProc);
begin
  FBody := Body;
  inherited Create(False);
end;

procedure TCall.Execute;
begin
  try
    FBody();
  except
    on E: Exception do
      Outcome := E.ClassName;
  end;
end;

function TCall.Joined(TimeoutMs: Cardinal): Boolean;
begin
  Result := WaitForSingleObject(Handle, TimeoutMs) = 0;
end;

{ ---- Stop or Free on the reader thread ---- }

type
  TReentry = (reEventStop, rePolicyStop, reDisconnectStop, reEventFree);

procedure RunReentry(Kind: TReentry);
const
  PERMISSION = '{"jsonrpc":"2.0","id":900,"method":"session/request_permission",' +
    '"params":{"sessionId":"sess-1","toolCall":{"toolCallId":"t1"},"options":[]}}';
var
  Rig: TRig;
  Done: TEvent;
  Outcome: string;
  Unsafe: Boolean;
  Armed: Integer;
  Body: TProc;
begin
  Rig := TRig.Create;
  Done := TEvent.Create(nil, True, False, '');
  Unsafe := False;
  Outcome := 'not called';
  Armed := 1;
  try
    { Runs on the reader thread. }
    Body :=
      procedure
      begin
        if TInterlocked.Exchange(Armed, 0) <> 1 then
          Exit;
        try
          if Kind = reEventFree then
            Rig.Agent.Free
          else
            Rig.Agent.Stop;
          Outcome := '';
        except
          on E: Exception do
            Outcome := E.ClassName;
        end;
        if Rig.Counters.Transports <> 0 then
        begin
          { The peer is gone and this thread is its reader: never return. }
          Unsafe := True;
          Done.SetEvent;
          Rig.Gate.Abandon;
          Rig.Gate.Hold;
        end;
        Done.SetEvent;
      end;
    case Kind of
      rePolicyStop:
        Rig.Agent.PermissionPolicy := TProbePolicy.Create(Rig.Counters, Body);
      reDisconnectStop:
        Rig.Agent.OnDisconnected := procedure begin Body(); end;
    end;
    Rig.Start;
    if Kind in [reEventStop, reEventFree] then
    begin
      Rig.Callback := procedure(const Event: TAcpEvent) begin Body(); end;
      Rig.Session.OnEvent := Rig.Callback;
    end;
    case Kind of
      reEventStop, reEventFree: Rig.SendUpdate;
      rePolicyStop: Rig.Script.Emit(PERMISSION);
      reDisconnectStop: Rig.Bytes.InjectError('unit test: connection lost');
    end;
    Check(Done.WaitFor(RETURN_BOUND_MS) = wrSignaled, 'the callback ran to its end');
    if Unsafe then
    begin
      Rig.Leak := True;
      Check(False, 'a teardown from a callback freed the peer under its own reader thread');
    end;
    CheckEquals('EAcpError', Outcome, 'teardown from the reader thread is refused');
    CheckEquals(0, Rig.Counters.Transports, 'nothing was torn down');
    if Kind <> reDisconnectStop then
    begin
      Check(Rig.Agent.GetState = aasReady, 'the agent is still ready');
      Rig.Session.Prompt('still usable', 5000).Free;
    end;
    Rig.Agent.Stop;
    CheckEquals(1, Rig.Counters.Transports, 'a later Stop from outside frees the peer');
    Rig.Log.CheckNoUnexpectedErrors('agent error log');
  finally
    if not Unsafe then
    begin
      Rig.Free;
      Done.Free;
      { Body is captured by the closures built from it, so this frame holds a
        reference to itself until the variable is cleared. }
      Body := nil;
    end;
  end;
end;

procedure Test_Stp01_StopFromOnEvent;
begin
  RunReentry(reEventStop);
end;

procedure Test_Stp02_StopFromPermissionPolicy;
begin
  RunReentry(rePolicyStop);
end;

procedure Test_Stp03_StopFromOnDisconnected;
begin
  RunReentry(reDisconnectStop);
end;

procedure Test_Stp04_FreeFromOnEvent;
begin
  RunReentry(reEventFree);
end;

procedure Test_Stp05_StopAnotherAgentFromCallback;
var
  A, B: TRig;
  Done: TEvent;
  Outcome: string;
begin
  A := TRig.Create;
  B := TRig.Create;
  Done := TEvent.Create(nil, True, False, '');
  Outcome := 'not called';
  try
    A.Start;
    B.Start;
    A.Callback :=
      procedure(const Event: TAcpEvent)
      begin
        try
          B.Agent.Stop;
          Outcome := '';
        except
          on E: Exception do
            Outcome := E.ClassName;
        end;
        Done.SetEvent;
      end;
    A.Session.OnEvent := A.Callback;
    A.SendUpdate;
    Check(Done.WaitFor(RETURN_BOUND_MS) = wrSignaled, 'the callback returned');
    CheckEquals('', Outcome, 'stopping another agent is allowed');
    CheckEquals(1, B.Counters.Transports, 'the other agent''s peer is freed');
    A.Log.CheckNoUnexpectedErrors('agent error log');
    B.Log.CheckNoUnexpectedErrors('agent error log');
  finally
    A.Free;
    B.Free;
    Done.Free;
  end;
end;

{ ---- a thread that outlasts the join bound of Stop ---- }

{ Creating and freeing an agent is a public point at which finished
  leftovers are reclaimed. }
function Reclaimed(Rig: TRig): Boolean;
begin
  Result := WaitUntil(
    function: Boolean
    begin
      TAcpAgent.Create.Free;
      Result := (Rig.Counters.Transports = 1) and (Rig.Counters.Policies = 1);
    end, RECLAIM_BOUND_MS);
end;

{ Holds one peer thread of a started rig and returns once it is held. }
procedure HoldThread(Rig: TRig; Reader: Boolean; const Finished: TEvent);
var
  G: TGate;
  S: TAcpSession;
begin
  if Reader then
  begin
    G := Rig.Gate;
    S := Rig.Session;
    Rig.Callback :=
      procedure(const Event: TAcpEvent)
      begin
        G.Hold;
        { What a late callback may still do: use its session. }
        S.GetState;
        Finished.SetEvent;
      end;
    S.OnEvent := Rig.Callback;
    Rig.SendUpdate;
  end
  else
    Rig.Session.Cancel;   // its line is held by the transport
  Check(Rig.Gate.WaitEntered, 'the thread is held');
end;

procedure RunOutlastedJoin(Reader: Boolean);
var
  Rig: TRig;
  Finished: TEvent;
  Stopper: TCall;
  HoldText: string;
  Returned, Unsafe: Boolean;
begin
  if Reader then
    HoldText := ''
  else
    HoldText := 'cancel';
  Rig := TRig.Create(HoldText);
  Finished := TEvent.Create(nil, True, False, '');
  Stopper := nil;
  Unsafe := False;
  try
    Rig.Agent.PermissionPolicy := TProbePolicy.Create(Rig.Counters, nil);
    Rig.Log.ExpectError(ABANDON_LOG);
    Rig.Start;
    HoldThread(Rig, Reader, Finished);
    Stopper := TCall.Create(procedure begin Rig.Agent.Stop; end);
    Returned := Stopper.Joined(RETURN_BOUND_MS);
    Check(Returned, 'Stop returns although the thread is still held');
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    if Rig.Counters.Transports <> 0 then
    begin
      Unsafe := True;
      Rig.Gate.Abandon;
      Rig.Leak := True;
      Check(False, 'Stop freed the JSON-RPC peer while its own thread was still running');
    end;
    FreeAndNil(Rig.Agent);
    if (Rig.Counters.Transports <> 0) or (Rig.Counters.Policies <> 0) then
    begin
      Unsafe := True;
      Rig.Gate.Abandon;
      Rig.Leak := True;
      Check(False, 'Free released what a still running thread uses');
    end;
    Rig.Gate.Open;
    if Reader then
      Check(Finished.WaitFor(5000) = wrSignaled, 'the late callback finished');
    Check(Reclaimed(Rig), 'everything is reclaimed once the thread has ended');
    Rig.Log.CheckNoUnexpectedErrors('agent error log');
  finally
    if not Unsafe then
    begin
      Rig.Gate.Open;
      if Assigned(Stopper) then
        Stopper.WaitFor;
      Stopper.Free;
      Rig.Free;
      Finished.Free;
    end;
  end;
end;

procedure Test_Stp06_CallbackOutlastsStop;
begin
  RunOutlastedJoin(True);
end;

procedure Test_Stp07_WriteOutlastsStop;
begin
  RunOutlastedJoin(False);
end;

{ One rig with its reader held, stopped on its own thread. }
procedure BeginAbandon(Rig: TRig; const Finished: TEvent; out Stopper: TCall);
var
  Agent: TAcpAgent;
begin
  Rig.Agent.PermissionPolicy := TProbePolicy.Create(Rig.Counters, nil);
  Rig.Log.ExpectError(ABANDON_LOG);
  Rig.Start;
  HoldThread(Rig, True, Finished);
  Agent := Rig.Agent;
  Stopper := TCall.Create(procedure begin Agent.Stop; end);
end;

procedure Test_Stp08_AbandonedAgentsAreLimited;
const
  LIMIT = 4;
var
  Rigs: array[0..LIMIT - 1] of TRig;
  Finished: array[0..LIMIT - 1] of TEvent;
  Stoppers: array[0..LIMIT - 1] of TCall;
  Extra, After: TRig;
  Outcome: string;
  Unsafe: Boolean;
  I: Integer;
begin
  Unsafe := False;
  for I := 0 to LIMIT - 1 do
  begin
    Rigs[I] := TRig.Create;
    Finished[I] := TEvent.Create(nil, True, False, '');
    Stoppers[I] := nil;
  end;
  Extra := TRig.Create;
  After := TRig.Create;
  try
    for I := 0 to LIMIT - 1 do
      BeginAbandon(Rigs[I], Finished[I], Stoppers[I]);
    for I := 0 to LIMIT - 1 do
      Check(Stoppers[I].Joined(RETURN_BOUND_MS), 'Stop returned');
    for I := 0 to LIMIT - 1 do
      if Rigs[I].Counters.Transports <> 0 then
        Unsafe := True;
    if Unsafe then
    begin
      for I := 0 to LIMIT - 1 do
      begin
        Rigs[I].Gate.Abandon;
        Rigs[I].Leak := True;
      end;
      Check(False, 'Stop freed the JSON-RPC peer while its own thread was still running');
    end;
    Outcome := '';
    try
      Extra.Agent.Start;
    except
      on E: Exception do
        Outcome := E.ClassName;
    end;
    CheckEquals('EAcpError', Outcome, 'Start is refused while four agents are stuck');
    for I := 0 to LIMIT - 1 do
    begin
      FreeAndNil(Rigs[I].Agent);
      Rigs[I].Gate.Open;
    end;
    for I := 0 to LIMIT - 1 do
    begin
      Check(Finished[I].WaitFor(5000) = wrSignaled, 'the late callback finished');
      Check(Reclaimed(Rigs[I]), 'the stuck agent is reclaimed');
      Rigs[I].Log.CheckNoUnexpectedErrors('agent error log');
    end;
    After.Start;
  finally
    After.Free;
    Extra.Free;
    if not Unsafe then
      for I := 0 to LIMIT - 1 do
      begin
        Rigs[I].Gate.Open;
        if Assigned(Stoppers[I]) then
          Stoppers[I].WaitFor;
        Stoppers[I].Free;
        Rigs[I].Free;
        Finished[I].Free;
      end;
  end;
end;

{ ---- a real child that stops reading its stdin ---- }

procedure Test_Stp09_ChildStopsReadingStdin;
const
  STOP_BOUND_MS = 30000;   // two join bounds and the process shutdown
var
  Config: TAcpAgentConfig;
  Log: ITestLogRecorder;
  Agent: TAcpAgent;
  Session: TAcpSession;
  Exe: string;
  Child: THandle;
  Prompt, Stopper: TCall;
  Returned, Ended: Boolean;
  Sent: Integer;
  Tick, StopMs: UInt64;
  Big: string;
begin
  Exe := IncludeTrailingPathDelimiter(TestExeDir) + 'FakeAgent.exe';
  if not FileExists(Exe) then
    Exe := IncludeTrailingPathDelimiter(TestExeDir) + 'Tests\FakeAgent.exe';
  if not FileExists(Exe) then
    Skip('FakeAgent.exe not built');

  Log := NewTestLogRecorder;
  { What a writer whose pipe is taken away may log. }
  Log.ExpectError('Writer error');
  Log.ExpectError(ABANDON_LOG);
  Config := TAcpAgentConfig.Default;
  Config.Executable := Exe;
  Config.Arguments := ['--mode=stall-stdin'];
  Config.WorkingDirectory := TestTempDir;
  Config.WorkspaceRoot := TestTempDir;
  Config.AuditLogDir := '-';
  Config.ShutdownTimeoutMs := 2000;
  Agent := TAcpAgent.Create(Config, Log);
  Child := 0;
  Prompt := nil;
  Stopper := nil;
  try
    Agent.Start;
    Session := Agent.NewSession(TestTempDir);
    Child := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE, False, Agent.ProcessId);
    Check(Child <> 0, 'the child process is open');
    Sent := Log.CountContaining('SEND ');
    Big := StringOfChar('x', 4 * 1024 * 1024);
    Prompt := TCall.Create(procedure begin Session.Prompt(Big, 90000).Free; end);
    Sleep(2000);
    CheckEquals(Sent, Log.CountContaining('SEND '),
      'the large message is still being written (the pipe is full)');
    Check(not Prompt.Joined(0), 'the prompt is waiting');

    Tick := GetTickCount64;
    Stopper := TCall.Create(procedure begin Agent.Stop; end);
    Returned := Stopper.Joined(STOP_BOUND_MS);
    StopMs := GetTickCount64 - Tick;
    if not Returned then
    begin
      { Break the pipe from outside, so the test can end cleanly. }
      TerminateProcess(Child, 9);
      Stopper.Joined(STOP_BOUND_MS);
    end;
    Writeln('STP-09 Stop ms=', StopMs, ' returned=', Returned,
      ' left-running-logged=', Log.CountContaining('JSON-RPC thread did not exit'));
    Check(Returned, 'Stop returns although the write to the child is blocked');
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    CheckEquals(0, Log.CountContaining('JSON-RPC thread did not exit'), 'no thread is left running');
    { The writer logs what its WriteFile reported: 995 (operation aborted)
      shows that the cancel got it out, not a pipe broken by the child's end. }
    CheckEquals(1, Log.CountContaining('WriteFile failed: ' +
      IntToStr(ERROR_OPERATION_ABORTED)), 'the blocked write was cancelled');
    Ended := WaitForSingleObject(Child, 5000) = WAIT_OBJECT_0;
    Check(Ended, 'the child process has ended');
    Check(Prompt.Joined(10000), 'the waiting prompt has returned');
    Check(Prompt.Outcome <> '', 'the waiting prompt failed');
    FreeAndNil(Agent);
    Log.CheckNoUnexpectedErrors('agent error log');
  finally
    if Child <> 0 then
    begin
      if WaitForSingleObject(Child, 0) <> WAIT_OBJECT_0 then
        TerminateProcess(Child, 9);
      CloseHandle(Child);
    end;
    if Assigned(Stopper) and Stopper.Joined(STOP_BOUND_MS) and
       ((Prompt = nil) or Prompt.Joined(STOP_BOUND_MS)) then
    begin
      Stopper.Free;
      Prompt.Free;
      Agent.Free;
    end
    else if Stopper = nil then
    begin
      if (Prompt = nil) or Prompt.Joined(STOP_BOUND_MS) then
      begin
        Prompt.Free;
        Agent.Free;
      end;
    end;
  end;
end;

{ ---- real child processes: a callback that outlasts Stop ---- }

function FakeAgentPath: string;
begin
  Result := IncludeTrailingPathDelimiter(TestExeDir) + 'FakeAgent.exe';
  if not FileExists(Result) then
    Result := IncludeTrailingPathDelimiter(TestExeDir) + 'Tests\FakeAgent.exe';
  if not FileExists(Result) then
    Skip('FakeAgent.exe not built');
end;

function RealConfig(const Mode: string): TAcpAgentConfig;
begin
  Result := TAcpAgentConfig.Default;
  Result.Executable := FakeAgentPath;
  Result.Arguments := ['--mode=' + Mode];
  Result.WorkingDirectory := TestTempDir;
  Result.WorkspaceRoot := TestTempDir;
  Result.AuditLogDir := '-';
  Result.ShutdownTimeoutMs := 2000;
end;

type
  { One agent with its own FakeAgent.exe, a reader thread held in OnEvent and
    a Prompt waiting for its answer. }
  TRealRig = class
  public
    Log: ITestLogRecorder;
    Counters: TCounters;
    Gate: TGate;
    Finished: TEvent;
    Agent: TAcpAgent;
    Callback: TAcpEventCallback;
    Child: THandle;
    Prompt, Stopper: TCall;
    Leak: Boolean;
    constructor Create;
    destructor Destroy; override;
    procedure HoldReader;
    procedure BeginStop;
    function ChildEnded(TimeoutMs: Cardinal): Boolean;
  end;

constructor TRealRig.Create;
begin
  inherited Create;
  Log := NewTestLogRecorder;
  Log.ExpectError(ABANDON_LOG);
  Counters := TCounters.Create;
  Gate := TGate.Create;
  Finished := TEvent.Create(nil, True, False, '');
  Agent := TAcpAgent.Create(RealConfig('normal'), Log);
  Agent.PermissionPolicy := TProbePolicy.Create(Counters, nil);
end;

procedure TRealRig.HoldReader;
var
  S: TAcpSession;
  G: TGate;
  F: TEvent;
  Armed: ^Integer;
begin
  Agent.Start;
  S := Agent.NewSession(TestTempDir);
  Child := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE, False, Agent.ProcessId);
  Check(Child <> 0, 'the child process is open');
  G := Gate;
  F := Finished;
  Callback :=
    procedure(const Event: TAcpEvent)
    begin
      G.Hold;
      S.GetState;          // what a late callback may still do
      F.SetEvent;
    end;
  S.OnEvent := Callback;
  Prompt := TCall.Create(procedure begin S.Prompt('hello', 60000).Free; end);
  Check(Gate.WaitEntered, 'the reader thread is held');
end;

procedure TRealRig.BeginStop;
var
  A: TAcpAgent;
begin
  A := Agent;
  Stopper := TCall.Create(procedure begin A.Stop; end);
end;

function TRealRig.ChildEnded(TimeoutMs: Cardinal): Boolean;
begin
  Result := WaitForSingleObject(Child, TimeoutMs) = WAIT_OBJECT_0;
end;

destructor TRealRig.Destroy;
begin
  if Child <> 0 then
  begin
    if not ChildEnded(0) then
      TerminateProcess(Child, 9);
    CloseHandle(Child);
  end;
  if not Leak then
  begin
    Gate.Open;
    if Assigned(Stopper) then
      Stopper.WaitFor;
    if Assigned(Prompt) then
      Prompt.WaitFor;
    Stopper.Free;
    Prompt.Free;
    Agent.Free;
    Callback := nil;
    Log := nil;
    Finished.Free;
    Gate.Free;
    Counters.Free;
  end;
  inherited;
end;

procedure RunRealStuck(Count: Integer);
var
  Rigs: TArray<TRealRig>;
  Extra: TAcpAgent;
  ExtraLog: ITestLogRecorder;
  Outcome: string;
  Unsafe: Boolean;
  I: Integer;
  C: TCounters;
  Tick: UInt64;
begin
  SetLength(Rigs, Count);
  Unsafe := False;
  Extra := nil;
  try
    for I := 0 to Count - 1 do
    begin
      Rigs[I] := TRealRig.Create;
      Rigs[I].HoldReader;
    end;
    Tick := GetTickCount64;
    for I := 0 to Count - 1 do
      Rigs[I].BeginStop;
    for I := 0 to Count - 1 do
      Check(Rigs[I].Stopper.Joined(RETURN_BOUND_MS), 'Stop returned');
    Writeln('real stuck stop ms=', GetTickCount64 - Tick);
    for I := 0 to Count - 1 do
    begin
      CheckEquals('', Rigs[I].Stopper.Outcome, 'Stop does not raise');
      CheckEquals(1, Rigs[I].Log.CountContaining('Reader thread did not exit'),
        'the join timed out on the held reader');
      Check(Rigs[I].ChildEnded(5000), 'the child process has ended');
      Check(Rigs[I].Prompt.Joined(10000), 'the waiting prompt has returned');
      Check(Rigs[I].Prompt.Outcome <> '', 'the waiting prompt failed');
    end;
    for I := 0 to Count - 1 do
    begin
      FreeAndNil(Rigs[I].Agent);
      if Rigs[I].Counters.Policies <> 0 then
        Unsafe := True;
    end;
    if Unsafe then
    begin
      for I := 0 to Count - 1 do
      begin
        Rigs[I].Gate.Abandon;
        Rigs[I].Leak := True;
      end;
      Check(False, 'Free released what a still running thread uses');
    end;
    if Count >= 4 then
    begin
      ExtraLog := NewTestLogRecorder;
      Extra := TAcpAgent.Create(RealConfig('normal'), ExtraLog);
      Outcome := '';
      try
        Extra.Start;
      except
        on E: Exception do
          Outcome := E.ClassName;
      end;
      CheckEquals('EAcpError', Outcome, 'Start is refused while four agents are stuck');
      CheckEquals(0, Integer(Extra.ProcessId), 'no child process was started');
    end;
    for I := 0 to Count - 1 do
      Rigs[I].Gate.Open;
    for I := 0 to Count - 1 do
    begin
      Check(Rigs[I].Finished.WaitFor(5000) = wrSignaled, 'the late callback finished');
      C := Rigs[I].Counters;
      Check(WaitUntil(
        function: Boolean
        begin
          TAcpAgent.Create.Free;
          Result := C.Policies = 1;
        end, RECLAIM_BOUND_MS), 'the stuck agent is reclaimed');
      Rigs[I].Log.CheckNoUnexpectedErrors('agent error log');
    end;
    if Assigned(Extra) then
    begin
      Extra.Start;         // accepted again
      Extra.Stop;
    end;
  finally
    Extra.Free;
    for I := 0 to Count - 1 do
      Rigs[I].Free;
  end;
end;

procedure Test_Stp10_RealChildCallbackOutlastsStop;
begin
  RunRealStuck(1);
end;

procedure Test_Stp11_RealChildrenAreLimited;
begin
  RunRealStuck(4);
end;

{ ---- the stderr pipe stays open after the child has gone ---- }

procedure Test_Stp12_StderrHeldByGrandchild;
const
  STOP_BOUND_MS = 20000;
var
  Log: ITestLogRecorder;
  Agent: TAcpAgent;
  Stopper: TCall;
  PidFile: string;
  Holder: THandle;
  Returned: Boolean;
  Tick: UInt64;
begin
  PidFile := IncludeTrailingPathDelimiter(TestTempDir) + 'stderr-holder.pid';
  System.SysUtils.DeleteFile(PidFile);
  Log := NewTestLogRecorder;
  Agent := TAcpAgent.Create(RealConfig('stderr-holder'), Log);
  Holder := 0;
  Stopper := nil;
  try
    Agent.Start;
    Check(FileExists(PidFile), 'the grandchild was started');
    Holder := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE, False,
      StrToInt(Trim(TFile.ReadAllText(PidFile))));
    Check(Holder <> 0, 'the grandchild is open');
    Check(WaitForSingleObject(Holder, 0) = WAIT_TIMEOUT, 'the grandchild is running');
    Tick := GetTickCount64;
    Stopper := TCall.Create(procedure begin Agent.Stop; end);
    Returned := Stopper.Joined(STOP_BOUND_MS);
    Writeln('STP-12 Stop ms=', GetTickCount64 - Tick, ' returned=', Returned);
    Check(Returned, 'Stop returns although stderr is still held');
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    { The pending read is cancelled and the thread joined; giving the thread
      up is STP-16. }
    CheckEquals(0, Log.CountContaining('StdErr reader did not exit'),
      'the pending read was cancelled');
    Check(WaitForSingleObject(Holder, 0) = WAIT_TIMEOUT,
      'the grandchild still held the pipe');
    Log.CheckNoUnexpectedErrors('agent error log');
  finally
    { Ending the grandchild breaks the pipe: releases a Stop that is stuck. }
    if Holder <> 0 then
    begin
      TerminateProcess(Holder, 9);
      { Its working directory is the temp folder the runner removes. }
      WaitForSingleObject(Holder, 5000);
      CloseHandle(Holder);
    end;
    if (Stopper = nil) or Stopper.Joined(STOP_BOUND_MS) then
    begin
      Stopper.Free;
      Agent.Free;
    end;
  end;
end;

{ ---- user code on the stderr thread, and the two "give up" branches ---- }

type
  { Forwards to a recorder; runs Action once, on the logging thread, for the
    first line that contains Trigger. Destroyed = nobody holds it any more. }
  THookLogger = class(TInterfacedObject, IAcpLogger)
  private
    FInner: ITestLogRecorder;
    FTrigger: string;
    FAction: TProc;
    FArmed: Integer;
    FDestroyed: TEvent;
    FTrigger2: string;
    FAction2: TProc;
    FArmed2: Integer;
    procedure SetArmed(Value: Boolean);
  public
    constructor Create(const Inner: ITestLogRecorder; const Trigger: string;
      const Action: TProc; Destroyed: TEvent);
    { A second one-shot trigger. }
    procedure AddHook(const Trigger: string; const Action: TProc);
    property Armed: Boolean write SetArmed;
    destructor Destroy; override;
    procedure Log(Level: TAcpLogLevel; const Msg: string);
    procedure SetLogPayloads(Value: Boolean);
    function GetLogPayloads: Boolean;
  end;

constructor THookLogger.Create(const Inner: ITestLogRecorder;
  const Trigger: string; const Action: TProc; Destroyed: TEvent);
begin
  inherited Create;
  FInner := Inner;
  FTrigger := Trigger;
  FAction := Action;
  FArmed := 1;
  FDestroyed := Destroyed;
end;

procedure THookLogger.SetArmed(Value: Boolean);
begin
  TInterlocked.Exchange(FArmed, Ord(Value));
end;

procedure THookLogger.AddHook(const Trigger: string; const Action: TProc);
begin
  FTrigger2 := Trigger;
  FAction2 := Action;
  FArmed2 := 1;
end;

destructor THookLogger.Destroy;
begin
  FDestroyed.SetEvent;
  inherited;
end;

procedure THookLogger.Log(Level: TAcpLogLevel; const Msg: string);
begin
  FInner.Log(Level, Msg);
  if (Pos(FTrigger, Msg) > 0) and (TInterlocked.Exchange(FArmed, 0) = 1) then
    FAction();
  if (FTrigger2 <> '') and (Pos(FTrigger2, Msg) > 0) and
     (TInterlocked.Exchange(FArmed2, 0) = 1) then
    FAction2();
end;

procedure THookLogger.SetLogPayloads(Value: Boolean);
begin
  FInner.SetLogPayloads(Value);
end;

function THookLogger.GetLogPayloads: Boolean;
begin
  Result := FInner.GetLogPayloads;
end;

procedure RunFromStderrThread(FreeIt: Boolean);
var
  Rec: ITestLogRecorder;
  Hook: IAcpLogger;
  Done, Destroyed: TEvent;
  Agent: TAcpAgent;
  Action: TProc;
  Child: THandle;
  Outcome: string;
  Caller: TThreadID;
  Ms: UInt64;
  Finished: Boolean;
begin
  Rec := NewTestLogRecorder;
  Done := TEvent.Create(nil, True, False, '');
  Destroyed := TEvent.Create(nil, True, False, '');
  Outcome := 'not called';
  Caller := 0;
  Ms := 0;
  Child := 0;
  Finished := False;
  Action :=
    procedure
    var
      Tick: UInt64;
    begin
      Caller := TThread.CurrentThread.ThreadID;
      Tick := GetTickCount64;
      try
        if FreeIt then
          FreeAndNil(Agent)
        else
          Agent.Stop;
        Outcome := '';
      except
        on E: Exception do
          Outcome := E.ClassName + ': ' + E.Message;
      end;
      Ms := GetTickCount64 - Tick;
      Done.SetEvent;
    end;
  Hook := THookLogger.Create(Rec, 'STDERR: hold me', Action, Destroyed);
  Agent := TAcpAgent.Create(RealConfig('stderr-late'), Hook);
  try
    Agent.Start;
    Child := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE, False, Agent.ProcessId);
    Agent.NewSession(TestTempDir);
    Check(Done.WaitFor(RETURN_BOUND_MS) = wrSignaled, 'the call from the log ran to its end');
    Finished := True;
    Writeln('stderr-thread teardown ms=', Ms);
    Check(Caller <> MainThreadID, 'it ran on another thread');
    CheckEquals('', Outcome, 'teardown from the stderr thread is allowed');
    Check(WaitForSingleObject(Child, 5000) = WAIT_OBJECT_0, 'the child process has ended');
    FreeAndNil(Agent);
    Hook := nil;
    Check(Destroyed.WaitFor(5000) = wrSignaled, 'the stderr thread let go of the logger');
    Rec.CheckNoUnexpectedErrors('agent error log');
  finally
    if Child <> 0 then
      CloseHandle(Child);
    if Finished then
    begin
      Agent.Free;
      Hook := nil;
      Destroyed.WaitFor(5000);
      Done.Free;
      Destroyed.Free;
      Action := nil;
    end;
  end;
end;

procedure Test_Stp13_StopFromStderrThread;
begin
  RunFromStderrThread(False);
end;

procedure Test_Stp14_FreeFromStderrThread;
begin
  RunFromStderrThread(True);
end;

procedure Test_Stp15_CloseGivesUpOnWriter;
var
  Rec: ITestLogRecorder;
  Hook: IAcpLogger;
  Gate: TGate;
  Destroyed: TEvent;
  Action: TProc;
  Transport: IAcpTransport;
  ReadEnd, WriteEnd, OutRead, OutWrite: THandle;
  Sender, Closer: TCall;
  Tick, Ms: UInt64;
  Avail, Got: DWORD;
  Buf: array[0..63] of Byte;
begin
  Rec := NewTestLogRecorder;
  Rec.ExpectError('pending write could not be cancelled');
  Gate := TGate.Create;
  Destroyed := TEvent.Create(nil, True, False, '');
  Win32Check(CreatePipe(ReadEnd, WriteEnd, nil, 0));
  Win32Check(CreatePipe(OutRead, OutWrite, nil, 0));
  { Holds the writer inside SendLine, where no cancel can reach it. }
  Action := procedure begin Gate.Hold; end;
  Hook := THookLogger.Create(Rec, 'SEND ', Action, Destroyed);
  Transport := TAcpStdioTransport.Create(OutRead, WriteEnd, Hook);
  Sender := nil;
  Closer := nil;
  try
    Transport.Start;
    Sender := TCall.Create(procedure begin Transport.SendLine('abc'); end);
    Check(Gate.WaitEntered, 'the writer is held');
    Tick := GetTickCount64;
    Closer := TCall.Create(procedure begin Transport.Close; end);
    Check(Closer.Joined(15000), 'Close returns although the writer does not leave');
    Ms := GetTickCount64 - Tick;
    Writeln('transport close ms=', Ms);
    CheckEquals('', Closer.Outcome, 'Close does not raise');
    Check(PeekNamedPipe(ReadEnd, nil, 0, nil, @Avail, nil) and (Avail = 4),
      'the line was written');
    Win32Check(ReadFile(ReadEnd, Buf, Avail, Got, nil));
    Check(PeekNamedPipe(ReadEnd, nil, 0, nil, @Avail, nil),
      'the write end is left open while the writer is inside');
    CheckEquals(1, Rec.CountContaining('pending write could not be cancelled'),
      'giving up is logged');
    Gate.Open;
    Check(Sender.Joined(5000), 'the writer finished');
    FreeAndNil(Sender);
    FreeAndNil(Closer);
    Transport := nil;
    Check(not PeekNamedPipe(ReadEnd, nil, 0, nil, @Avail, nil),
      'the destructor closes the write end');
    Rec.CheckNoUnexpectedErrors('transport error log');
  finally
    Gate.Open;
    if Assigned(Sender) then
      Sender.WaitFor;
    if Assigned(Closer) then
      Closer.WaitFor;
    Sender.Free;
    Closer.Free;
    Transport := nil;
    Hook := nil;
    CloseHandle(ReadEnd);
    CloseHandle(OutWrite);
    Destroyed.Free;
    Gate.Free;
    Action := nil;
  end;
end;

{ The child's stderr write end, duplicated into this process (FakeAgent
  --mode=stderr-late leaves its value in a file). Writing to it tells whether
  anybody still holds the read end open. }
function DuplicateChildStderr(Child: THandle): THandle;
var
  Value: NativeUInt;
begin
  Value := NativeUInt(StrToUInt64(Trim(TFile.ReadAllText(
    IncludeTrailingPathDelimiter(TestTempDir) + 'stderr-late.handle'))));
  Result := 0;
  Win32Check(DuplicateHandle(Child, THandle(Value), GetCurrentProcess, @Result,
    0, False, DUPLICATE_SAME_ACCESS));
end;

{ Only for a few bytes: nobody reads them. }
function ReadEndOpen(WriteEnd: THandle): Boolean;
var
  B: Byte;
  Written: DWORD;
begin
  B := Ord('.');
  Result := WriteFile(WriteEnd, B, 1, Written, nil);
  if not Result then
    Check((GetLastError = ERROR_NO_DATA) or (GetLastError = ERROR_BROKEN_PIPE),
      'unexpected write error ' + IntToStr(GetLastError));
end;

{ Stop gives up on the held stderr reader. ReleaseWhileGivingUp: the handler
  returns, and the thread ends, between the give-up and the hand-over of the
  thread (a logger that is slow at that line does exactly this). }
procedure RunGiveUpOnStderrReader(ReleaseWhileGivingUp: Boolean);
var
  Rec: ITestLogRecorder;
  Hook: IAcpLogger;
  HookObj: THookLogger;
  Gate: TGate;
  Destroyed: TEvent;
  Action: TProc;
  Agent: TAcpAgent;
  Stopper: TCall;
  Child, WriteEnd: THandle;
  Tick, Ms: UInt64;
  Clean: Boolean;
begin
  Rec := NewTestLogRecorder;
  Gate := TGate.Create;
  Destroyed := TEvent.Create(nil, True, False, '');
  Action := procedure begin Gate.Hold; end;
  HookObj := THookLogger.Create(Rec, 'STDERR: hold me', Action, Destroyed);
  Hook := HookObj;
  if ReleaseWhileGivingUp then
    HookObj.AddHook('StdErr reader did not exit',
      procedure
      begin
        Gate.Open;
        Sleep(1000);     // the thread returns from the handler and ends
      end);
  Agent := TAcpAgent.Create(RealConfig('stderr-late'), Hook);
  Stopper := nil;
  Child := 0;
  WriteEnd := 0;
  Clean := True;
  try
    Agent.Start;
    Child := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE or PROCESS_DUP_HANDLE,
      False, Agent.ProcessId);
    Check(Child <> 0, 'the child process is open');
    Agent.NewSession(TestTempDir);
    Check(Gate.WaitEntered, 'the stderr reader is held');
    WriteEnd := DuplicateChildStderr(Child);
    Check(ReadEndOpen(WriteEnd), 'the read end is open while the agent runs');
    Tick := GetTickCount64;
    Stopper := TCall.Create(procedure begin Agent.Stop; end);
    Clean := Stopper.Joined(RETURN_BOUND_MS);
    Check(Clean, 'Stop returns although the stderr reader is held');
    Ms := GetTickCount64 - Tick;
    Writeln('stop with held stderr reader ms=', Ms);
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    CheckEquals(1, Rec.CountContaining('StdErr reader did not exit'), 'giving up is logged');
    Check(WaitForSingleObject(Child, 5000) = WAIT_OBJECT_0, 'the child process has ended');
    FreeAndNil(Stopper);
    FreeAndNil(Agent);
    Hook := nil;
    if not ReleaseWhileGivingUp then
    begin
      Check(Destroyed.WaitFor(0) <> wrSignaled, 'the held thread still has its logger');
      Check(ReadEndOpen(WriteEnd), 'its pipe is not closed under the held thread');
      Gate.Open;
    end;
    Writeln('after the thread ended: released=', Destroyed.WaitFor(5000) = wrSignaled,
      ' read-end-open=', ReadEndOpen(WriteEnd));
    Check(Destroyed.WaitFor(0) = wrSignaled, 'the thread has ended and was freed');
    Check(not ReadEndOpen(WriteEnd), 'its pipe handle is closed');
    Rec.CheckNoUnexpectedErrors('agent error log');
  finally
    Gate.Open;
    if Clean and Assigned(Stopper) then
      Clean := Stopper.Joined(RETURN_BOUND_MS);
    if Child <> 0 then
    begin
      if WaitForSingleObject(Child, 0) <> WAIT_OBJECT_0 then
        TerminateProcess(Child, 9);
      CloseHandle(Child);
    end;
    if WriteEnd <> 0 then
      CloseHandle(WriteEnd);
    { A Stop that never returned keeps everything it uses: leaked. }
    if Clean then
    begin
      Stopper.Free;
      Agent.Free;
      Hook := nil;
      if Destroyed.WaitFor(5000) = wrSignaled then
      begin
        Destroyed.Free;
        Gate.Free;
      end;
    end;
  end;
end;

procedure Test_Stp16_StopGivesUpOnStderrReader;
begin
  RunGiveUpOnStderrReader(False);
end;

{ ---- how long Stop takes when the writer cannot be got out ---- }

procedure Test_Stp17_StopBoundWithHeldWriter;
const
  STOP_BOUND_MS = 45000;   // 5 + 10 + 10 + 5 + shutdown 2 + 3 and slack
var
  Rec: ITestLogRecorder;
  Hook: IAcpLogger;
  HookObj: THookLogger;
  Gate: TGate;
  Destroyed: TEvent;
  Action: TProc;
  Agent: TAcpAgent;
  Session: TAcpSession;
  Prompt, Stopper: TCall;
  Child: THandle;
  Tick, Ms: UInt64;
  Code: DWORD;
  Clean: Boolean;
begin
  Rec := NewTestLogRecorder;
  Rec.ExpectError(ABANDON_LOG);
  Rec.ExpectError('pending write could not be cancelled');
  Gate := TGate.Create;
  Destroyed := TEvent.Create(nil, True, False, '');
  Action := procedure begin Gate.Hold; end;
  { Armed only for the prompt: the writer is then held inside SendLine. }
  HookObj := THookLogger.Create(Rec, 'SEND ', Action, Destroyed);
  HookObj.Armed := False;
  Hook := HookObj;
  Agent := TAcpAgent.Create(RealConfig('normal'), Hook);
  Prompt := nil;
  Stopper := nil;
  Child := 0;
  Clean := True;
  try
    Agent.Start;
    Session := Agent.NewSession(TestTempDir);
    Child := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE or
      $1000 {PROCESS_QUERY_LIMITED_INFORMATION}, False, Agent.ProcessId);
    Check(Child <> 0, 'the child process is open');
    HookObj.Armed := True;
    Prompt := TCall.Create(procedure begin Session.Prompt('hello', 90000).Free; end);
    Check(Gate.WaitEntered, 'the writer is held');
    Tick := GetTickCount64;
    Stopper := TCall.Create(procedure begin Agent.Stop; end);
    Clean := Stopper.Joined(STOP_BOUND_MS);
    Ms := GetTickCount64 - Tick;
    Code := 0;
    if WaitForSingleObject(Child, 5000) = WAIT_OBJECT_0 then
      GetExitCodeProcess(Child, Code);
    Writeln('STP-17 Stop ms=', Ms, ' child-exit=', Code, ' force-killed=',
      Rec.CountContaining('terminating (force-kill)'),
      ' close-gave-up=', Rec.CountContaining('pending write could not be cancelled'));
    Check(Clean, 'Stop returns within its bound');
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    CheckEquals(1, Rec.CountContaining('Writer thread did not exit'),
      'the writer is left running');
    Check(WaitForSingleObject(Child, 0) = WAIT_OBJECT_0, 'the child process has ended');
    { Current contract: its stdin could not be closed, so it is killed. }
    CheckEquals(1, Rec.CountContaining('terminating (force-kill)'), 'the child is force-killed');
    Check(Prompt.Joined(10000), 'the waiting prompt has returned');
    Check(Prompt.Outcome <> '', 'the waiting prompt failed');
    FreeAndNil(Agent);
    Hook := nil;
    Gate.Open;
    Check(WaitUntil(
      function: Boolean
      begin
        TAcpAgent.Create.Free;     // reclaims what has ended
        Result := Destroyed.WaitFor(0) = wrSignaled;
      end, RECLAIM_BOUND_MS), 'the stuck agent is reclaimed');
    Rec.CheckNoUnexpectedErrors('agent error log');
  finally
    Gate.Open;
    if Clean and Assigned(Stopper) then
      Clean := Stopper.Joined(STOP_BOUND_MS);
    if Assigned(Prompt) then
      Clean := Prompt.Joined(STOP_BOUND_MS) and Clean;
    if Child <> 0 then
    begin
      if WaitForSingleObject(Child, 0) <> WAIT_OBJECT_0 then
        TerminateProcess(Child, 9);
      CloseHandle(Child);
    end;
    if Clean then
    begin
      Stopper.Free;
      Prompt.Free;
      Agent.Free;
      Hook := nil;
      if Destroyed.WaitFor(5000) = wrSignaled then
      begin
        Destroyed.Free;
        Gate.Free;
      end;
    end;
  end;
end;

{ ---- two agents starting at the same time ---- }

{ Starts agent A in Mode. With Overlap, a second agent B is started from A's
  'Starting process' line, that is between A's pipe creation and A's
  CreateProcess: the order that two threads calling Start can produce. Then
  A's child is ended from outside, and A has to notice on its pipes. }
procedure RunOverlappingStart(const Mode: string; Overlap: Boolean;
  out StderrBroke, WriterFreed: Boolean);
var
  RecA, RecB: ITestLogRecorder;
  HookA: IAcpLogger;
  Destroyed: TEvent;
  Action: TProc;
  A, B: TAcpAgent;
  Session: TAcpSession;
  Prompt: TCall;
  Child: THandle;
begin
  RecA := NewTestLogRecorder;
  RecB := NewTestLogRecorder;
  RecA.ExpectError('Writer error');
  Destroyed := TEvent.Create(nil, True, False, '');
  A := nil;
  B := nil;
  Prompt := nil;
  Child := 0;
  if Overlap then
    Action :=
      procedure
      begin
        B := TAcpAgent.Create(RealConfig('normal'), RecB);
        B.Start;
      end
  else
    Action := procedure begin end;
  HookA := THookLogger.Create(RecA, 'Starting process', Action, Destroyed);
  try
    A := TAcpAgent.Create(RealConfig(Mode), HookA);
    A.Start;
    Session := A.NewSession(TestTempDir);
    Child := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE, False, A.ProcessId);
    Check(Child <> 0, 'the child process is open');
    if Mode = 'stall-stdin' then
    begin
      Prompt := TCall.Create(
        procedure
        begin
          Session.Prompt(StringOfChar('x', 4 * 1024 * 1024), 60000).Free;
        end);
      Sleep(2000);
    end;
    TerminateProcess(Child, 9);
    Check(WaitForSingleObject(Child, 5000) = WAIT_OBJECT_0, 'the child process has ended');
    StderrBroke := WaitUntil(
      function: Boolean
      begin
        Result := RecA.CountContaining('StdErr reader: EOF/error') > 0;
      end, 5000);
    WriterFreed := (Mode <> 'stall-stdin') or WaitUntil(
      function: Boolean
      begin
        Result := RecA.CountContaining('Writer error') > 0;
      end, 5000);
  finally
    { Ending B's child first releases whatever it holds of A's pipes. }
    FreeAndNil(B);
    if Assigned(Prompt) and Prompt.Joined(30000) then
      Prompt.Free;
    A.Free;
    HookA := nil;
    if Child <> 0 then
      CloseHandle(Child);
    Destroyed.WaitFor(5000);
    Destroyed.Free;
    Action := nil;
  end;
end;

procedure Test_Stp18_OverlappingStartKeepsPipesApart;
var
  Err, Writer, Err2, Writer2: Boolean;
begin
  RunOverlappingStart('stall-stdin', False, Err, Writer);
  Writeln('STP-18 control: stderr-eof=', Err, ' writer-freed=', Writer);
  Check(Err and Writer, 'control: with one Start the pipes of an ended child break');
  RunOverlappingStart('stall-stdin', True, Err2, Writer2);
  Writeln('STP-18 overlap: stderr-eof=', Err2, ' writer-freed=', Writer2);
  Check(Err2, 'the other agent''s child does not hold this agent''s stderr pipe');
  Check(Writer2, 'the other agent''s child does not hold this agent''s stdin pipe');
end;

{ ---- the thread ends while Stop is giving it up ---- }

{ STP-20: Free from a callback while another thread is inside Stop. Stop has
  already taken the peer, so the refusal must not depend on FPeer alone. }
procedure Test_Stp20_FreeFromCallbackDuringStop;
var
  Log: ITestLogRecorder;
  Agent: TAcpAgent;
  Session: TAcpSession;
  Entered, Go, Done: TEvent;
  Callback: TAcpEventCallback;
  Prompt, Stopper: TCall;
  Outcome: string;
  Armed: Integer;
  Deadline: UInt64;
begin
  Log := NewTestLogRecorder;
  Entered := TEvent.Create(nil, True, False, '');
  Go := TEvent.Create(nil, True, False, '');
  Done := TEvent.Create(nil, True, False, '');
  Outcome := 'not called';
  Armed := 1;
  Agent := TAcpAgent.Create(RealConfig('normal'), Log);
  Agent.Start;
  Session := Agent.NewSession(TestTempDir);
  Callback :=
    procedure(const Event: TAcpEvent)
    begin
      if TInterlocked.Exchange(Armed, 0) <> 1 then
        Exit;
      Entered.SetEvent;
      Go.WaitFor(10000);
      try
        Agent.Free;
        Outcome := 'Free returned';
      except
        on E: Exception do
          Outcome := E.ClassName;
      end;
      Done.SetEvent;
    end;
  Session.OnEvent := Callback;
  Prompt := TCall.Create(procedure begin Session.Prompt('hello', 30000).Free; end);
  Check(Entered.WaitFor(10000) = wrSignaled, 'the reader thread is in OnEvent');
  Stopper := TCall.Create(procedure begin Agent.Stop; end);
  Deadline := GetTickCount64 + 5000;
  while (Agent.GetState <> aasStopping) and (GetTickCount64 < Deadline) do
    Sleep(5);
  Check(Agent.GetState = aasStopping, 'Stop is in progress on the other thread');
  Go.SetEvent;
  Check(Done.WaitFor(10000) = wrSignaled, 'the callback finished');
  { A failure from here on leaves everything alone: the agent may be gone, and
    this test runs in its own process. }
  CheckEquals('EAcpError', Outcome, 'Free from the callback is refused');
  Check(Stopper.Joined(30000), 'Stop returns');
  CheckEquals('', Stopper.Outcome, 'Stop does not raise');
  Check(Prompt.Joined(10000), 'the waiting Prompt returns');
  Stopper.Free;
  Prompt.Free;
  Agent.Free;
  Callback := nil;
  Done.Free;
  Go.Free;
  Entered.Free;
end;

{ STP-21: a logger that raises once inside Stop must not leave an agent that
  can never be stopped. The child does not read stdin, so only Stop ends it. }
procedure StopAfterLoggerFailure(const Trigger: string);
var
  Rec: ITestLogRecorder;
  Hook: IAcpLogger;
  HookObj: THookLogger;
  Destroyed: TEvent;
  Agent: TAcpAgent;
  Child: THandle;
  Raised: Boolean;
  Action: TProc;
begin
  Rec := NewTestLogRecorder;
  Destroyed := TEvent.Create(nil, True, False, '');
  Action := procedure begin raise Exception.Create('logger failed'); end;
  HookObj := THookLogger.Create(Rec, Trigger, Action, Destroyed);
  HookObj.Armed := False;
  Hook := HookObj;
  Child := 0;
  Agent := TAcpAgent.Create(RealConfig('stall-stdin'), Hook);
  try
    Agent.Start;
    Child := OpenProcess(SYNCHRONIZE or PROCESS_TERMINATE, False, Agent.ProcessId);
    Check(Child <> 0, 'the child process is open');
    Agent.NewSession(TestTempDir);
    HookObj.Armed := True;
    Raised := False;
    try
      Agent.Stop;
    except
      on E: Exception do
        Raised := E.Message = 'logger failed';
    end;
    Check(Raised, Trigger + ': the first Stop passes the logger''s exception on');
    Agent.Stop;
    Check(WaitForSingleObject(Child, 5000) = WAIT_OBJECT_0,
      Trigger + ': the second Stop ends the child');
    Check(Agent.GetState = aasStopped, Trigger + ': the agent is stopped');
    FreeAndNil(Agent);
    Writeln('STP-21 ', Trigger, ': ok');
  finally
    if Child <> 0 then
    begin
      if WaitForSingleObject(Child, 0) <> WAIT_OBJECT_0 then
        TerminateProcess(Child, 9);
      CloseHandle(Child);
    end;
    Agent.Free;
    Hook := nil;
    Action := nil;
    Destroyed.Free;
  end;
end;

procedure Test_Stp21_StopCanBeRetried;
begin
  StopAfterLoggerFailure('Transport closed');
  StopAfterLoggerFailure('did not exit within');
  StopAfterLoggerFailure('JSON-RPC peer stopped');
end;

{ STP-22 and 23: the same refusal after Stop has given the reader thread up and
  is still running. The logger holds Stop on the line Trigger until the callback
  has tried to free the agent, so the order does not depend on timing. With
  RaiseAfter the logger then fails, which takes Stop through its error path. }
procedure FreeFromCallbackAt(const Trigger: string; RaiseAfter: Boolean);
var
  Rec: ITestLogRecorder;
  Hook: IAcpLogger;
  Agent: TAcpAgent;
  Session: TAcpSession;
  Destroyed, Entered, GaveUp, Done: TEvent;
  Callback: TAcpEventCallback;
  Prompt, Stopper: TCall;
  Action: TProc;
  Outcome: string;
  Armed: Integer;
begin
  Rec := NewTestLogRecorder;
  Destroyed := TEvent.Create(nil, True, False, '');
  Entered := TEvent.Create(nil, True, False, '');
  GaveUp := TEvent.Create(nil, True, False, '');
  Done := TEvent.Create(nil, True, False, '');
  Outcome := 'not called';
  Armed := 1;
  Rec.ExpectError(ABANDON_LOG);
  Action := procedure
    begin
      GaveUp.SetEvent;
      Done.WaitFor(10000);
      if RaiseAfter then
        raise Exception.Create('logger failed');
    end;
  Hook := THookLogger.Create(Rec, Trigger, Action, Destroyed);
  Agent := TAcpAgent.Create(RealConfig('normal'), Hook);
  Agent.Start;
  Session := Agent.NewSession(TestTempDir);
  Callback :=
    procedure(const Event: TAcpEvent)
    begin
      if TInterlocked.Exchange(Armed, 0) <> 1 then
        Exit;
      Entered.SetEvent;
      GaveUp.WaitFor(30000);
      try
        Agent.Free;
        Outcome := 'Free returned';
      except
        on E: Exception do
          Outcome := E.ClassName;
      end;
      Done.SetEvent;
    end;
  Session.OnEvent := Callback;
  Prompt := TCall.Create(procedure begin Session.Prompt('hello', 60000).Free; end);
  Check(Entered.WaitFor(10000) = wrSignaled, 'the reader thread is in OnEvent');
  Stopper := TCall.Create(procedure begin Agent.Stop; end);
  Check(Done.WaitFor(40000) = wrSignaled, 'the callback finished');
  { A failure from here on leaves everything alone: this test runs in its own
    process. }
  CheckEquals('EAcpError', Outcome, Trigger + ': Free from the callback is refused');
  Check(Stopper.Joined(30000), 'Stop returns');
  if RaiseAfter then
    Check(Stopper.Outcome <> '', 'Stop passes the logger''s exception on')
  else
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
  Check(Prompt.Joined(10000), 'the waiting Prompt returns');
  Stopper.Free;
  Prompt.Free;
  Agent.Free;
  Callback := nil;
  Hook := nil;
  Action := nil;
  { The agent is kept until its reader thread has ended; a later Free of any
    agent reclaims it, and with it the logger. }
  Check(WaitUntil(
    function: Boolean
    begin
      TAcpAgent.Create.Free;
      Result := Destroyed.WaitFor(0) = wrSignaled;
    end, RECLAIM_BOUND_MS), 'the agent is reclaimed once the thread has ended');
  Done.Free;
  GaveUp.Free;
  Entered.Free;
  Destroyed.Free;
end;

procedure Test_Stp22_FreeFromCallbackAfterGiveUp;
begin
  FreeFromCallbackAt('did not exit; the agent', False);
end;

{ STP-23: at Stop's last log line the agent already reports stopped, but the
  method still runs. }
procedure Test_Stp23_FreeFromCallbackBeforeStopReturns;
begin
  FreeFromCallbackAt('Agent stopped', False);
  FreeFromCallbackAt('Agent stopped', True);
end;

procedure Test_Stp19_GiveUpRacesThreadEnd;
begin
  RunGiveUpOnStderrReader(True);
end;

initialization
  RegisterTest('STP-01', 'Stop from OnEvent is refused and tears nothing down',
    SUITE_DEFAULT, Test_Stp01_StopFromOnEvent);
  RegisterTest('STP-02', 'Stop from a permission policy is refused',
    SUITE_DEFAULT, Test_Stp02_StopFromPermissionPolicy);
  RegisterTest('STP-03', 'Stop from OnDisconnected is refused',
    SUITE_DEFAULT, Test_Stp03_StopFromOnDisconnected);
  RegisterTest('STP-04', 'Free from OnEvent is refused and frees nothing',
    SUITE_DEFAULT, Test_Stp04_FreeFromOnEvent);
  RegisterTest('STP-05', 'a callback may stop another agent',
    SUITE_DEFAULT, Test_Stp05_StopAnotherAgentFromCallback);
  RegisterTest('STP-06', 'a callback that outlasts Stop keeps what it uses alive',
    SUITE_DEFAULT, Test_Stp06_CallbackOutlastsStop);
  RegisterTest('STP-07', 'a write that outlasts Stop keeps the peer alive',
    SUITE_DEFAULT, Test_Stp07_WriteOutlastsStop);
  RegisterTest('STP-08', 'agents stuck in Stop are limited and reclaimed',
    SUITE_DEFAULT, Test_Stp08_AbandonedAgentsAreLimited);
  RegisterTest('STP-09', 'a child that stops reading stdin does not hang Stop',
    SUITE_DEFAULT, Test_Stp09_ChildStopsReadingStdin);
  RegisterTest('STP-10', 'real child: a callback that outlasts Stop keeps what it uses',
    SUITE_DEFAULT, Test_Stp10_RealChildCallbackOutlastsStop);
  RegisterTest('STP-11', 'real children: stuck agents are limited and reclaimed',
    SUITE_DEFAULT, Test_Stp11_RealChildrenAreLimited);
  RegisterTest('STP-12', 'Stop cancels the stderr read a grandchild keeps pending',
    SUITE_DEFAULT, Test_Stp12_StderrHeldByGrandchild);
  RegisterTest('STP-13', 'Stop from a log call on the stderr thread',
    SUITE_DEFAULT, Test_Stp13_StopFromStderrThread);
  RegisterTest('STP-14', 'Free from a log call on the stderr thread',
    SUITE_DEFAULT, Test_Stp14_FreeFromStderrThread);
  RegisterTest('STP-15', 'transport Close gives up on a writer that stays inside',
    SUITE_DEFAULT, Test_Stp15_CloseGivesUpOnWriter);
  RegisterIsolatedTest('STP-16', 'Stop gives up on a stderr reader that does not end',
    SUITE_DEFAULT, Test_Stp16_StopGivesUpOnStderrReader);
  RegisterIsolatedTest('STP-17', 'Stop with a writer that cannot be got out: bound and kill',
    SUITE_DEFAULT, Test_Stp17_StopBoundWithHeldWriter);
  RegisterIsolatedTest('STP-18', 'an overlapping Start does not share pipes',
    SUITE_DEFAULT, Test_Stp18_OverlappingStartKeepsPipesApart);
  RegisterIsolatedTest('STP-19', 'a stderr reader that ends while being given up is freed',
    SUITE_DEFAULT, Test_Stp19_GiveUpRacesThreadEnd);
  RegisterIsolatedTest('STP-20', 'Free from a callback during Stop is refused',
    SUITE_DEFAULT, Test_Stp20_FreeFromCallbackDuringStop);
  RegisterIsolatedTest('STP-21', 'Stop can be retried after a logger failed in it',
    SUITE_DEFAULT, Test_Stp21_StopCanBeRetried);
  RegisterIsolatedTest('STP-22', 'Free from a callback after Stop gave the reader up',
    SUITE_DEFAULT, Test_Stp22_FreeFromCallbackAfterGiveUp);
  RegisterIsolatedTest('STP-23', 'Free from a callback before Stop returns',
    SUITE_DEFAULT, Test_Stp23_FreeFromCallbackBeforeStopReturns);

end.
