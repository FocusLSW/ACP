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
  System.SysUtils, System.Classes, System.SyncObjs, Winapi.Windows,
  Acp.TestFramework, Acp.Types, Acp.Errors, Acp.Events, Acp.Transport,
  Acp.Permissions, Acp.Session, Acp.TestLogger, Acp.SessionTestHarness,
  Acp.ByteStreamTransport;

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

end.
