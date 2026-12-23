unit Acp.Tests.PromptStop;

{ Prompt, Cancel and SetConfigOption on one thread against TAcpAgent.Stop on
  another (the "prompt-races-stop" lifetime race).

  Legal interleavings under the public contract (calls on sessions may run on
  other threads while Stop runs; Stop must not run concurrently with other
  TAcpAgent methods, and the agent must not be freed while calls run):
    case 1  the call is already waiting for its answer when Stop runs;
    case 2  the call has started its send (request registered, line not yet
            queued) when Stop runs;
    case 3  the call starts after Stop has returned;
    case 4  a session callback is running on the reader thread while Stop
            runs on another thread (Stop waits for it), and calls the session
            from there.
  Freeing the agent while a call still runs (case 6 of the task) is a
  contract violation and is not tested here.

  How the peer's lifetime is observed without touching freed memory: the
  agent gets its transport from a TransportFactory that wraps the in-process
  byte stream in a TTrackedTransport. The JSON-RPC peer holds the only
  long-lived reference to that wrapper, so the wrapper's destructor runs
  exactly when the peer is freed. "Peer freed while a call is inside it" is
  therefore a counter read by the test thread.

  Synchronisation points: a call is held on its own thread inside the peer's
  send path with the public OnRawMessage hook (the peer runs it on the
  calling thread after the request has been registered and before the line
  is queued). Stop's progress is observed through the wrapper's Close
  (Stop closes the transport first). Every wait has a bound and every
  thread's outcome is recorded and asserted after it has been joined.

  Unsafe state: when a test finds that the peer was freed while a call is
  still held inside it (the defect these tests are written for), releasing
  that call would run it on freed memory. The test then fails, parks the
  held thread for good (it never resumes) and deliberately leaks the objects
  that thread uses. Run such a build with --isolate, as the Windows kit
  does: the child process ends with the test, and a run without --isolate
  carries a parked thread to its end.

  An access violation, invalid pointer or out-of-memory raised on a call
  thread is never an expected outcome: it is recorded as a Check failure on
  that thread as well as in the asserted outcome.

  PSL-01..PSL-09 are in the default suite; PSL-10..PSL-13 (rounds, bounded
  random scheduling, resource baseline and its negative control) are in the
  stress suite. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON,
  System.Generics.Collections, Winapi.Windows,
  Acp.TestFramework, Acp.Types, Acp.Errors, Acp.Logging, Acp.Events, Acp.JsonUtils,
  Acp.Transport, Acp.Protocol, Acp.Session, Acp.TestLogger,
  Acp.SessionTestHarness, Acp.ByteStreamTransport, Acp.TestResources;

const
  HOLD_MS = 20000;        // a held call gives up after this (never reached in a good run)
  STOP_BOUND_MS = 10000;  // Stop must return within this
  JOIN_BOUND_MS = 10000;  // a released call must return within this

type
  { Counts what happened to the transport wrappers of one agent. }
  TTransportProbe = class
  public
    Destroyed: Integer;
    Closed: Integer;
    CloseSeen: TEvent;
    constructor Create;
    destructor Destroy; override;
    function DestroyedCount: Integer;
    function ClosedCount: Integer;
  end;

  TTrackedTransport = class(TInterfacedObject, IAcpTransport)
  private
    FInner: IAcpTransport;
    FProbe: TTransportProbe;
  public
    constructor Create(const Inner: IAcpTransport; Probe: TTransportProbe);
    destructor Destroy; override;
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;
  end;

  { Holds every outgoing message whose JSON "method" member equals Method,
    on its calling thread, while armed. Abandon parks a held thread for good.
    The line is parsed, never matched as text: TJSONObject.ToJSON writes "/"
    as "\/", so "session/prompt" never occurs literally in the raw line. }
  THoldGate = class
  private
    FMatch: string;
    FArmed: Integer;
    FEntered: Integer;
    FTimedOut: Integer;
    FAbandoned: Integer;
    FOpen: TEvent;
    FEnteredEvent: TEvent;
    FPark: TEvent;   // never set
  public
    constructor Create(const Match: string);
    destructor Destroy; override;
    function Hook: TAcpRawMessageEvent;
    procedure Arm;
    procedure Open;
    procedure Abandon;
    function WaitEntered(TimeoutMs: Cardinal): Boolean;
    function TimedOut: Integer;
  end;

  { Runs one call on its own thread and records how it ended. }
  TCallThread = class(TThread)
  private
    FBody: TProc;
  protected
    procedure Execute; override;
  public
    Outcome: string;        // '' = returned normally, else exception class name
    OutcomeMessage: string;
    MemoryFault: Boolean;
    constructor Create(const Body: TProc);
  end;

  TStopThread = class(TThread)
  private
    FAgent: TAcpAgent;
  protected
    procedure Execute; override;
  public
    Outcome: string;
    DurationMs: UInt64;
    constructor Create(Agent: TAcpAgent);
  end;

  { One agent over an in-process scripted agent, with a tracked transport. }
  TRig = class
  public
    Log: ITestLogRecorder;
    Bytes: IAcpByteStreamTransport;
    Script: TInProcessAgent;
    Probe: TTransportProbe;
    Agent: TAcpAgent;
    constructor Create(const Hook: TAcpRawMessageEvent = nil);
    destructor Destroy; override;
    { Frees the agent and everything else; keeps Probe when LeakProbe. }
    procedure Release(LeakProbe: Boolean = False);
  end;

{ TTransportProbe }

constructor TTransportProbe.Create;
begin
  inherited Create;
  CloseSeen := TEvent.Create(nil, True, False, '');
end;

destructor TTransportProbe.Destroy;
begin
  CloseSeen.Free;
  inherited;
end;

function TTransportProbe.DestroyedCount: Integer;
begin
  Result := TInterlocked.CompareExchange(Destroyed, 0, 0);
end;

function TTransportProbe.ClosedCount: Integer;
begin
  Result := TInterlocked.CompareExchange(Closed, 0, 0);
end;

{ TTrackedTransport }

constructor TTrackedTransport.Create(const Inner: IAcpTransport; Probe: TTransportProbe);
begin
  inherited Create;
  FInner := Inner;
  FProbe := Probe;
end;

destructor TTrackedTransport.Destroy;
begin
  FInner := nil;
  TInterlocked.Increment(FProbe.Destroyed);
  inherited;
end;

procedure TTrackedTransport.Start;
begin
  FInner.Start;
end;

procedure TTrackedTransport.SendLine(const ALine: UTF8String);
begin
  FInner.SendLine(ALine);
end;

function TTrackedTransport.ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
begin
  Result := FInner.ReadLine(ALine, TimeoutMs);
end;

procedure TTrackedTransport.Close;
begin
  TInterlocked.Increment(FProbe.Closed);
  FProbe.CloseSeen.SetEvent;
  FInner.Close;
end;

function TTrackedTransport.GetState: TAcpTransportState;
begin
  Result := FInner.GetState;
end;

function TTrackedTransport.IsConnected: Boolean;
begin
  Result := FInner.IsConnected;
end;

{ THoldGate }

{ The "method" member of one JSON-RPC line, '' when there is none or the
  line is not a JSON object. }
function MethodOf(const RawJson: string): string;
var
  V: TJSONValue;
begin
  Result := '';
  V := TJSONObject.ParseJSONValue(RawJson);
  try
    if V is TJSONObject then
      if not TryGetString(TJSONObject(V), 'method', Result) then
        Result := '';
  finally
    V.Free;
  end;
end;

constructor THoldGate.Create(const Match: string);
begin
  inherited Create;
  FMatch := Match;
  FOpen := TEvent.Create(nil, True, False, '');
  FEnteredEvent := TEvent.Create(nil, True, False, '');
  FPark := TEvent.Create(nil, True, False, '');
end;

destructor THoldGate.Destroy;
begin
  FPark.Free;
  FEnteredEvent.Free;
  FOpen.Free;
  inherited;
end;

function THoldGate.Hook: TAcpRawMessageEvent;
begin
  Result :=
    procedure(Direction: TAcpMessageDirection; const Timestamp: TDateTime;
      const RawJson: string)
    begin
      if (Direction = mdClientToAgent) and
         (TInterlocked.CompareExchange(FArmed, 0, 0) = 1) and
         (MethodOf(RawJson) = FMatch) then
      begin
        TInterlocked.Increment(FEntered);
        FEnteredEvent.SetEvent;
        { The peer swallows exceptions from this hook: record, never raise. }
        if FOpen.WaitFor(HOLD_MS) <> wrSignaled then
          TInterlocked.Increment(FTimedOut);
        if TInterlocked.CompareExchange(FAbandoned, 0, 0) = 1 then
          FPark.WaitFor(INFINITE);   // the peer may be gone: never resume
      end;
    end;
end;

procedure THoldGate.Arm;
begin
  FOpen.ResetEvent;
  FEnteredEvent.ResetEvent;
  TInterlocked.Exchange(FEntered, 0);
  TInterlocked.Exchange(FArmed, 1);
end;

procedure THoldGate.Open;
begin
  TInterlocked.Exchange(FArmed, 0);
  FOpen.SetEvent;
end;

procedure THoldGate.Abandon;
begin
  TInterlocked.Exchange(FAbandoned, 1);
  TInterlocked.Exchange(FArmed, 0);
  FOpen.SetEvent;
end;

function THoldGate.WaitEntered(TimeoutMs: Cardinal): Boolean;
begin
  Result := FEnteredEvent.WaitFor(TimeoutMs) = wrSignaled;
end;

function THoldGate.TimedOut: Integer;
begin
  Result := TInterlocked.CompareExchange(FTimedOut, 0, 0);
end;

{ TCallThread }

constructor TCallThread.Create(const Body: TProc);
begin
  FBody := Body;
  inherited Create(False);
end;

procedure TCallThread.Execute;
begin
  try
    FBody();
  except
    on E: Exception do
    begin
      Outcome := E.ClassName;
      OutcomeMessage := E.Message;
      MemoryFault := (E is EAccessViolation) or (E is EInvalidPointer) or
        (E is EOutOfMemory);
    end;
  end;
  if MemoryFault then
    try
      Check(False, 'memory fault on a call thread: ' + Outcome + ': ' + OutcomeMessage);
    except
      on ETestFailure do ;   // recorded by the framework against the running test
    end;
end;

{ TStopThread }

constructor TStopThread.Create(Agent: TAcpAgent);
begin
  FAgent := Agent;
  inherited Create(False);
end;

procedure TStopThread.Execute;
var
  Tick: UInt64;
begin
  Tick := GetTickCount64;
  try
    FAgent.Stop;
  except
    on E: Exception do
      Outcome := E.ClassName + ': ' + E.Message;
  end;
  DurationMs := GetTickCount64 - Tick;
end;

{ TRig }

constructor TRig.Create(const Hook: TAcpRawMessageEvent);
var
  Config: TAcpAgentConfig;
  Inner: IAcpTransport;
  P: TTransportProbe;
begin
  inherited Create;
  Log := NewTestLogRecorder;
  Bytes := NewByteStreamTransport;
  Script := TInProcessAgent.Create(Bytes);
  Probe := TTransportProbe.Create;
  Config := NewInjectedAgentConfig(Bytes, TestTempDir, '-');
  Inner := Bytes;
  P := Probe;
  Config.TransportFactory :=
    function: IAcpTransport
    begin
      Result := TTrackedTransport.Create(Inner, P);
    end;
  Agent := TAcpAgent.Create(Config, Log);
  if Assigned(Hook) then
    Agent.OnRawMessage := Hook;
end;

destructor TRig.Destroy;
begin
  Release;
  inherited;
end;

procedure TRig.Release(LeakProbe: Boolean);
begin
  try
    FreeAndNil(Agent);
  finally
    FreeAndNil(Script);
    Bytes := nil;
    Log := nil;
    if not LeakProbe then
      FreeAndNil(Probe)
    else
      Probe := nil;
  end;
end;

{ ---- helpers ---- }

{ A separate routine, so that each thread captures its own session (a
  closure created in a loop would share the loop's variable). }
function StartPrompt(S: TAcpSession; const Text: string; TimeoutMs: Cardinal): TCallThread;
var
  Session: TAcpSession;
  Msg: string;
  Ms: Cardinal;
begin
  Session := S;
  Msg := Text;
  Ms := TimeoutMs;
  Result := TCallThread.Create(procedure begin Session.Prompt(Msg, Ms).Free; end);
end;

function Joined(T: TThread; TimeoutMs: Cardinal): Boolean;
begin
  Result := WaitUntil(
    function: Boolean
    begin
      Result := T.Finished;
    end, TimeoutMs);
  if Result then
    T.WaitFor;
end;

type
  THeldKind = (hkPrompt, hkCancel, hkConfig);

function HeldMatch(Kind: THeldKind): string;
begin
  case Kind of
    hkPrompt: Result := 'session/prompt';
    hkCancel: Result := 'session/cancel';
  else
    Result := 'session/set_config_option';
  end;
end;

function HeldExpected(Kind: THeldKind): string;
begin
  { Released after Stop: the queue is shut down, so the send is rejected. }
  Result := 'EAcpDisconnectedError';
end;

{ Case 2: the call is inside its send when Stop runs. The peer must stay alive
  until the call has returned, and must then be freed exactly once. With
  StopTwice, Stop is called a second time while the call is still held. }
procedure RunHeldCallAgainstStop(Kind: THeldKind; StopTwice: Boolean);
var
  Gate: THoldGate;
  Rig: TRig;
  S: TAcpSession;
  Call: TCallThread;
  Stopper: TStopThread;
  Entered, StopReturned, CallReturned, EarlyFree: Boolean;
  FreedWhileHeld, FreedAfter, SecondStopFreed: Integer;
  Outcome, StopOutcome: string;
  HookProc: TAcpRawMessageEvent;
begin
  Gate := THoldGate.Create(HeldMatch(Kind));
  { Call Hook explicitly and keep its result in a variable of the method
    reference type: passing "Gate.Hook" directly makes the compiler treat it
    as a method pointer (E2010). }
  HookProc := Gate.Hook();
  Rig := TRig.Create(HookProc);
  Call := nil;
  Stopper := nil;
  EarlyFree := False;
  CallReturned := False;
  SecondStopFreed := -1;
  try
    Rig.Agent.Start;
    S := Rig.Agent.NewSession(TestTempDir);
    Gate.Arm;
    case Kind of
      hkPrompt: Call := TCallThread.Create(procedure begin S.Prompt('held', 30000).Free; end);
      hkCancel: Call := TCallThread.Create(procedure begin S.Cancel; end);
      hkConfig: Call := TCallThread.Create(procedure begin S.SetConfigOption('model', 'm'); end);
    end;
    Entered := Gate.WaitEntered(5000);
    Check(Entered, 'the call is held inside its send (request registered, line not queued)');
    Stopper := TStopThread.Create(Rig.Agent);
    StopReturned := Joined(Stopper, STOP_BOUND_MS);
    FreedWhileHeld := Rig.Probe.DestroyedCount;
    if StopTwice and StopReturned and (FreedWhileHeld = 0) then
    begin
      Rig.Agent.Stop;
      SecondStopFreed := Rig.Probe.DestroyedCount;
    end;
    EarlyFree := FreedWhileHeld <> 0;
    if EarlyFree then
    begin
      { The defect: releasing the held call would run it on a freed peer. }
      Gate.Abandon;
      Check(False, 'Stop freed the JSON-RPC peer while a call was still inside it ' +
        '(the held thread is parked for good; run with --isolate)');
    end;
    Gate.Open;
    CallReturned := Joined(Call, JOIN_BOUND_MS);
    Outcome := Call.Outcome;
    StopOutcome := Stopper.Outcome;
    FreedAfter := Rig.Probe.DestroyedCount;
    Check(StopReturned, 'Stop returned within ' + IntToStr(STOP_BOUND_MS) + ' ms while the call was held');
    CheckEquals('', StopOutcome, 'Stop does not raise');
    CheckEquals(0, FreedWhileHeld, 'the peer is alive while the call is held');
    if StopTwice then
      CheckEquals(0, SecondStopFreed, 'a second Stop does not free the peer either');
    Check(CallReturned, 'the released call returned within ' + IntToStr(JOIN_BOUND_MS) + ' ms');
    CheckEquals(HeldExpected(Kind), Outcome, 'outcome of the call released after Stop (' +
      Call.OutcomeMessage + ')');
    Check(not Call.MemoryFault, 'no memory fault on the call thread');
    CheckEquals(1, FreedAfter, 'the peer is freed exactly once, by the last call out');
    CheckEquals(0, Gate.TimedOut, 'the gate was opened in time');
    Rig.Log.CheckNoUnexpectedErrors('agent error log');
  finally
    if EarlyFree then
    begin
      { Never join or free what the parked thread uses. }
      Rig.Release(True);
      Rig.Free;
    end
    else
    begin
      Gate.Open;
      if Assigned(Call) then
        Call.WaitFor;
      if Assigned(Stopper) then
        Stopper.WaitFor;
      Call.Free;
      Stopper.Free;
      Rig.Free;
      Gate.Free;
    end;
  end;
end;

procedure Test_Psl01_PromptInsideSendWhenStopRuns;
begin
  RunHeldCallAgainstStop(hkPrompt, False);
end;

procedure Test_Psl02_CancelInsideSendWhenStopRuns;
begin
  RunHeldCallAgainstStop(hkCancel, False);
end;

procedure Test_Psl03_ConfigInsideSendWhenStopRuns;
begin
  RunHeldCallAgainstStop(hkConfig, False);
end;

{ Case 1 with several sessions: every prompt that waits for its answer is
  woken by Stop with the peer's error, Stop is bounded, and the peer is freed
  once after the last of them. }
procedure Test_Psl04_WaitingPromptsAreWokenByStop;
const
  N = 3;
var
  Rig: TRig;
  Sessions: array[0..N - 1] of TAcpSession;
  Calls: array[0..N - 1] of TCallThread;
  Stopper: TStopThread;
  I: Integer;
  AllSent, StopReturned: Boolean;
  Returned: array[0..N - 1] of Boolean;
begin
  Rig := TRig.Create;
  Stopper := nil;
  for I := 0 to N - 1 do
    Calls[I] := nil;
  try
    Rig.Script.HoldPrompts := True;
    Rig.Agent.Start;
    for I := 0 to N - 1 do
      Sessions[I] := Rig.Agent.NewSession(TestTempDir);
    for I := 0 to N - 1 do
      Calls[I] := StartPrompt(Sessions[I], 'wait', 30000);
    AllSent := WaitUntil(
      function: Boolean
      begin
        Result := CountWrittenMethod(Rig.Bytes, 'session/prompt') >= N;
      end, 5000);
    Stopper := TStopThread.Create(Rig.Agent);
    StopReturned := Joined(Stopper, STOP_BOUND_MS);
    for I := 0 to N - 1 do
      Returned[I] := Joined(Calls[I], JOIN_BOUND_MS);
    Check(AllSent, 'all prompts were written and wait for their answer');
    Check(StopReturned, 'Stop returned within ' + IntToStr(STOP_BOUND_MS) + ' ms');
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    for I := 0 to N - 1 do
    begin
      Check(Returned[I], 'prompt ' + IntToStr(I) + ' was woken by Stop');
      CheckEquals('EAcpJsonRpcError', Calls[I].Outcome, 'prompt ' + IntToStr(I) +
        ' fails with the peer''s error (' + Calls[I].OutcomeMessage + ')');
      Check(not Calls[I].MemoryFault, 'no memory fault on prompt thread ' + IntToStr(I));
    end;
    CheckEquals(1, Rig.Probe.DestroyedCount, 'the peer was freed exactly once');
    Rig.Log.CheckNoUnexpectedErrors('agent error log');
  finally
    for I := 0 to N - 1 do
      if Assigned(Calls[I]) then
      begin
        Calls[I].WaitFor;
        Calls[I].Free;
      end;
    if Assigned(Stopper) then
    begin
      Stopper.WaitFor;
      Stopper.Free;
    end;
    Rig.Free;
  end;
end;

{ Case 3: every call that starts after Stop is refused with
  EAcpDisconnectedError, writes nothing and leaves the session state alone.
  The array of the refused Prompt(TJSONArray) still belongs to the caller. }
procedure Test_Psl05_CallsAfterStopAreRefused;
var
  Rig: TRig;
  S: TAcpSession;
  Arr: TJSONArray;
  StateBefore: TAcpSessionState;
  Written: Integer;
  Outcomes: array[0..3] of string;
  Faults: array[0..3] of Boolean;
  I: Integer;

  procedure RunOne(Index: Integer; const Body: TProc);
  var
    T: TCallThread;
  begin
    T := TCallThread.Create(Body);
    try
      T.WaitFor;
      Outcomes[Index] := T.Outcome;
      Faults[Index] := T.MemoryFault;
    finally
      T.Free;
    end;
  end;

begin
  Rig := TRig.Create;
  try
    Rig.Agent.Start;
    S := Rig.Agent.NewSession(TestTempDir);
    StateBefore := S.GetState;
    Rig.Agent.Stop;
    Written := Rig.Bytes.WrittenCount;
    Arr := TJSONArray.Create;
    Arr.Add(TJSONObject.Create.AddPair('type', 'text').AddPair('text', 'x'));
    RunOne(0, procedure begin S.Prompt('after stop', 1000).Free; end);
    RunOne(1, procedure begin S.Prompt(Arr, 1000).Free; end);
    RunOne(2, procedure begin S.Cancel; end);
    RunOne(3, procedure begin S.SetConfigOption('model', 'm'); end);
    if Outcomes[1] = 'EAcpDisconnectedError' then
      Arr.Free;   // refused before it was used: still the caller's
    for I := 0 to 3 do
    begin
      CheckEquals('EAcpDisconnectedError', Outcomes[I], 'call ' + IntToStr(I) +
        ' after Stop is refused');
      Check(not Faults[I], 'no memory fault for call ' + IntToStr(I));
    end;
    CheckEquals(Written, Rig.Bytes.WrittenCount, 'a refused call writes nothing');
    CheckEquals(SessionStateToString(StateBefore), SessionStateToString(S.GetState),
      'a refused call leaves the session state unchanged');
    CheckEquals(1, Rig.Probe.DestroyedCount, 'the peer was freed by Stop');
    Rig.Log.CheckNoUnexpectedErrors('agent error log');
  finally
    Rig.Free;
  end;
end;

procedure Test_Psl06_RepeatedStopWithHeldCall;
begin
  RunHeldCallAgainstStop(hkPrompt, True);
end;

{ Case 4: a session callback runs on the reader thread while Stop runs on
  another thread. Stop has begun (it closed the transport) but cannot return
  before the callback has; calls from the callback are refused with
  EAcpDisconnectedError and reads still work. }
procedure Test_Psl07_CallbackRunsWhileStopRuns;
var
  Rig: TRig;
  S, Alias: TAcpSession;
  Stopper: TStopThread;
  InCallback, Release: TEvent;
  CancelOutcome, StateRead: string;
  StopSeen, StopDoneInCallback, Entered, StopReturned: Boolean;
begin
  Rig := TRig.Create;
  Stopper := nil;
  StopSeen := False;
  StopDoneInCallback := True;
  CancelOutcome := 'callback did not run';
  InCallback := TEvent.Create(nil, True, False, '');
  Release := TEvent.Create(nil, True, False, '');
  try
    Rig.Agent.Start;
    S := Rig.Agent.NewSession(TestTempDir);
    Alias := S;
    S.OnEvent :=
      procedure(const Event: TAcpEvent)
      begin
        if InCallback.WaitFor(0) = wrSignaled then
          Exit;
        InCallback.SetEvent;
        if Release.WaitFor(5000) <> wrSignaled then
          Exit;
        StopSeen := Rig.Probe.CloseSeen.WaitFor(5000) = wrSignaled;
        try
          Alias.Cancel;
          CancelOutcome := '';
        except
          on E: Exception do
            CancelOutcome := E.ClassName;
        end;
        StateRead := SessionStateToString(Alias.GetState);
        StopDoneInCallback := (Stopper <> nil) and Stopper.Finished;
      end;
    Rig.Script.SendSessionUpdate(S.SessionId, AgentMessageChunk('hold'));
    Entered := InCallback.WaitFor(5000) = wrSignaled;
    Stopper := TStopThread.Create(Rig.Agent);
    Release.SetEvent;
    StopReturned := Joined(Stopper, STOP_BOUND_MS);
    Check(Entered, 'the callback is running on the reader thread');
    Check(StopSeen, 'Stop had begun (closed the transport) while the callback ran');
    Check(not StopDoneInCallback, 'Stop did not return while the callback ran');
    CheckEquals('EAcpDisconnectedError', CancelOutcome, 'Cancel from the callback during Stop is refused');
    Check(StateRead <> '', 'the state can still be read from the callback');
    Check(StopReturned, 'Stop returned after the callback within ' + IntToStr(STOP_BOUND_MS) + ' ms');
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    CheckEquals(1, Rig.Probe.DestroyedCount, 'the peer was freed exactly once');
    Rig.Log.CheckNoUnexpectedErrors('agent error log');
  finally
    Release.SetEvent;
    if Assigned(Stopper) then
    begin
      Stopper.WaitFor;
      Stopper.Free;
    end;
    Rig.Free;
    Release.Free;
    InCallback.Free;
  end;
end;

{ Two independent agents: stopping one wakes its waiting prompt and does not
  touch the other, which keeps working. }
procedure Test_Psl08_IndependentAgents;
var
  A, B: TRig;
  SA, SB: TAcpSession;
  CallA: TCallThread;
  Res: TAcpPromptResult;
  StopReason: string;
  SentA: Boolean;
begin
  A := TRig.Create;
  B := TRig.Create;
  CallA := nil;
  try
    A.Script.HoldPrompts := True;
    A.Agent.Start;
    B.Agent.Start;
    SA := A.Agent.NewSession(TestTempDir);
    SB := B.Agent.NewSession(TestTempDir);
    CallA := TCallThread.Create(procedure begin SA.Prompt('wait', 30000).Free; end);
    SentA := WaitUntil(
      function: Boolean
      begin
        Result := CountWrittenMethod(A.Bytes, 'session/prompt') >= 1;
      end, 5000);
    A.Agent.Stop;
    Check(Joined(CallA, JOIN_BOUND_MS), 'the prompt on the stopped agent returned');
    Res := SB.Prompt('still here', 5000);
    try
      StopReason := StopReasonToString(Res.StopReason);
    finally
      Res.Free;
    end;
    Check(SentA, 'the first agent''s prompt was waiting');
    CheckEquals('EAcpJsonRpcError', CallA.Outcome, 'the stopped agent''s prompt fails (' +
      CallA.OutcomeMessage + ')');
    CheckEquals('end_turn', StopReason, 'the other agent still answers');
    CheckEquals(1, A.Probe.DestroyedCount, 'the stopped agent freed its peer');
    CheckEquals(0, B.Probe.DestroyedCount, 'the other agent''s peer is untouched');
    A.Log.CheckNoUnexpectedErrors('agent A error log');
    B.Log.CheckNoUnexpectedErrors('agent B error log');
  finally
    if Assigned(CallA) then
    begin
      CallA.WaitFor;
      CallA.Free;
    end;
    A.Free;
    B.Free;
  end;
end;

{ Control for the hold gate's matcher: the product's JSON writer escapes
  "/" as "\/", which a text match missed (second Windows acceptance). The
  matcher must see the method name in every spelling the writer may use,
  and nothing else. }
procedure Test_Psl09_GateMatcherReadsTheMethodMember;
var
  Obj: TJSONObject;
begin
  CheckEquals('session/prompt', MethodOf('{"jsonrpc":"2.0","id":3,"method":"session\/prompt","params":{}}'),
    'escaped solidus');
  CheckEquals('session/cancel', MethodOf('{"jsonrpc":"2.0","method":"session/cancel"}'),
    'plain solidus');
  CheckEquals('', MethodOf('{"jsonrpc":"2.0","id":3,"result":{"text":"session/prompt"}}'),
    'a response that only mentions the name in its payload');
  CheckEquals('', MethodOf('not json'), 'a line that is not JSON');
  Obj := TJSONObject.Create;
  try
    Obj.AddPair('jsonrpc', '2.0');
    Obj.AddPair('method', 'session/set_config_option');
    CheckEquals('session/set_config_option', MethodOf(Obj.ToJSON),
      'what TJSONObject.ToJSON writes on this compiler (' + Obj.ToJSON + ')');
  finally
    Obj.Free;
  end;
end;

{ ---- stress suite ---- }

const
  RANDOM_LOOP_CAP = 100000;

function ControlledRound(Kind: Integer): string;
var
  Gate: THoldGate;
  Rig: TRig;
  S: TAcpSession;
  Call: TCallThread;
  Parked: Boolean;
  HookProc: TAcpRawMessageEvent;
begin
  Result := '';
  Parked := False;
  Gate := THoldGate.Create(HeldMatch(hkPrompt));
  HookProc := Gate.Hook();   // see RunHeldCallAgainstStop (E2010)
  if Kind = 2 then
    Rig := TRig.Create(HookProc)
  else
    Rig := TRig.Create;
  Call := nil;
  try
    if Kind = 1 then
      Rig.Script.HoldPrompts := True;
    Rig.Agent.Start;
    S := Rig.Agent.NewSession(TestTempDir);
    if Kind = 3 then
      Rig.Agent.Stop;
    if Kind = 2 then
      Gate.Arm;
    Call := TCallThread.Create(procedure begin S.Prompt('r', 30000).Free; end);
    if Kind = 1 then
    begin
      if not WaitUntil(
        function: Boolean
        begin
          Result := CountWrittenMethod(Rig.Bytes, 'session/prompt') >= 1;
        end, 5000) then
        Exit('prompt never written');
      Rig.Agent.Stop;
    end
    else if Kind = 2 then
    begin
      if not Gate.WaitEntered(5000) then
        Exit('prompt never held');
      Rig.Agent.Stop;
      if Rig.Probe.DestroyedCount <> 0 then
      begin
        Parked := True;
        Gate.Abandon;
        Exit('peer freed while the prompt was held');
      end;
      Gate.Open;
    end;
    if not Joined(Call, JOIN_BOUND_MS) then
      Exit('prompt did not return');
    if Call.MemoryFault then
      Exit('memory fault: ' + Call.Outcome + ': ' + Call.OutcomeMessage);
    case Kind of
      1: if Call.Outcome <> 'EAcpJsonRpcError' then Result := 'outcome ' + Call.Outcome;
      2, 3: if Call.Outcome <> 'EAcpDisconnectedError' then Result := 'outcome ' + Call.Outcome;
    end;
    if (Result = '') and (Rig.Probe.DestroyedCount <> 1) then
      Result := 'peer freed ' + IntToStr(Rig.Probe.DestroyedCount) + ' times';
  finally
    if Parked then
      Rig.Release(True)
    else
    begin
      Gate.Open;
      if Assigned(Call) then
      begin
        Call.WaitFor;
        Call.Free;
      end;
      if Rig.Log.UnexpectedErrorCount > 0 then
        Result := Result + ' error log: ' + Rig.Log.UnexpectedErrorText;
      Rig.Free;
      Gate.Free;
    end;
  end;
end;


{ Each round a new agent; 200 rounds of each controlled case (1, 2, 3). Stops
  at the first bad round and reports its number and what went wrong. }
procedure Test_Psl10_ControlledRounds;
const
  ROUNDS = 200;
  TOTAL_BOUND_MS = 600000;
var
  Kind, Round: Integer;
  Bad: string;
  Start: UInt64;

begin
  Bad := '';
  Start := GetTickCount64;
  for Kind := 1 to 3 do
  begin
    for Round := 1 to ROUNDS do
    begin
      Bad := ControlledRound(Kind);
      if Bad <> '' then
      begin
        Bad := 'case ' + IntToStr(Kind) + ', round ' + IntToStr(Round) + ': ' + Bad;
        Break;
      end;
      if GetTickCount64 - Start > TOTAL_BOUND_MS then
      begin
        Bad := 'time bound of ' + IntToStr(TOTAL_BOUND_MS) + ' ms exceeded in case ' +
          IntToStr(Kind) + ' after round ' + IntToStr(Round);
        Break;
      end;
    end;
    if Bad <> '' then
      Break;
  end;
  CheckEquals('', Bad, '200 rounds of each controlled case');
end;

function RandomisedRound(Yields: Cardinal): string;
var
  Rig: TRig;
  S: TAcpSession;
  Loop: TCallThread;
  Done: string;
  Prompts: Integer;
  K: Cardinal;
begin
  Result := '';
  Rig := TRig.Create;
  Loop := nil;
  try
    { A line the writer takes off the queue just before Stop sets FStopping
      can reach SendLine after Stop has closed the transport; the byte-stream
      double then raises and the writer logs it at llError. That is a
      genuine shutdown race of an unanswered send, not a failure of this
      test, so this one message is declared; any other error still fails. }
    Rig.Log.ExpectError('Writer error: EAcpTransportError');
    Rig.Agent.Start;
    S := Rig.Agent.NewSession(TestTempDir);
    Prompts := 0;
    Loop := TCallThread.Create(
      procedure
      var
        N: Integer;
      begin
        for N := 1 to RANDOM_LOOP_CAP do
        begin
          S.Prompt('loop', 5000).Free;   // raises once Stop has begun
          TInterlocked.Increment(Prompts);
        end;
      end);
    for K := 1 to Yields do
      TThread.Yield;
    Rig.Agent.Stop;
    if not Joined(Loop, JOIN_BOUND_MS) then
      Exit('prompt loop did not end after Stop');
    Done := Loop.Outcome;
    if Loop.MemoryFault then
      Exit('memory fault: ' + Done + ': ' + Loop.OutcomeMessage);
    if (Done <> 'EAcpDisconnectedError') and (Done <> 'EAcpJsonRpcError') then
      Exit('the loop ended with ' + Done + ' (' + Loop.OutcomeMessage + ') after ' +
        IntToStr(Prompts) + ' prompts');
    if Rig.Probe.DestroyedCount <> 1 then
      Exit('peer freed ' + IntToStr(Rig.Probe.DestroyedCount) + ' times');
  finally
    if Assigned(Loop) then
    begin
      Loop.WaitFor;
      Loop.Free;
    end;
    if Rig.Log.UnexpectedErrorCount > 0 then
      Result := Result + ' error log: ' + Rig.Log.UnexpectedErrorText;
    Rig.Free;
  end;
end;


{ Bounded random scheduling, no fixed sleeps: a prompt loop runs against a
  Stop issued after a pseudo-random number of yields. Every prompt must end
  normally or with a stop-class error; the loop must end. Seed is fixed and
  reported, so a failing round can be replayed. }
procedure Test_Psl11_RandomisedStop;
const
  ROUNDS = 200;
  SEED = 20261223;
var
  Round: Integer;
  Bad: string;
  Rnd: UInt32;

  function NextRandom: UInt32;
  begin
    { xorshift32: deterministic for a given seed }
    Rnd := Rnd xor (Rnd shl 13);
    Rnd := Rnd xor (Rnd shr 17);
    Rnd := Rnd xor (Rnd shl 5);
    Result := Rnd;
  end;

begin
  Rnd := SEED;
  Bad := '';
  for Round := 1 to ROUNDS do
  begin
    Bad := RandomisedRound(NextRandom mod 2000);
    if Bad <> '' then
    begin
      Bad := 'seed ' + IntToStr(SEED) + ', round ' + IntToStr(Round) + ': ' + Bad;
      Break;
    end;
  end;
  CheckEquals('', Bad, 'randomised Prompt/Stop rounds');
end;

type
  TRoundProc = reference to procedure(Round: Integer);

{ Runs Body WARMUP + ROUNDS times and returns the handle growth over the
  measured rounds (-1 when not measurable) and the thread counts. }
function MeasureRounds(const Body: TRoundProc; Warmup, Rounds: Integer;
  out ThreadsBefore, ThreadsAfter: Integer): Integer;
var
  I, H0, H1: Integer;
begin
  for I := 1 to Warmup do
    Body(-I);
  H0 := ProcessHandleCount;
  ThreadsBefore := ProcessThreadCount;
  for I := 1 to Rounds do
    Body(I);
  H1 := ProcessHandleCount;
  ThreadsAfter := ProcessThreadCount;
  if (H0 < 0) or (H1 < 0) then
    Result := -1
  else
    Result := H1 - H0;
end;

const
  { Every round creates at least two peer threads, a heartbeat thread for
    NewSession and several events, so a leak of even one handle per round
    shows as >= 100 over 100 rounds. 32 is an allowance for objects Windows
    or the RTL create once, late (console buffers, loader/thread-pool
    workers). It has NOT been calibrated on a real machine: record the
    measured growth of a clean run and tighten it. }
  HANDLE_GROWTH_BOUND = 32;
  RESOURCE_WARMUP = 10;
  RESOURCE_ROUNDS = 100;

{ Normal-use resource baseline: start/prompt/stop/free, a prompt woken by
  Stop, and a delivered session callback followed by Stop, 100 rounds each
  after warm-up.
  Exact leak detection needs FastMM FullDebugMode (the kit's FullDebug run);
  here only handle and thread counts are compared. }
procedure Test_Psl12_ResourceBaseline;
var
  Scenario, Growth, TBefore, TAfter: Integer;
  Failures: string;
  Names: array[1..3] of string;
begin
  Names[1] := 'start/prompt/stop/free';
  Names[2] := 'prompt woken by Stop';
  Names[3] := 'callback delivered, then Stop';
  Failures := '';
  for Scenario := 1 to 3 do
  begin
    var Sc := Scenario;
    Growth := MeasureRounds(
      procedure(Round: Integer)
      var
        Rig: TRig;
        S: TAcpSession;
        Call: TCallThread;
        Delivered: Integer;
      begin
        Rig := TRig.Create;
        Call := nil;
        Delivered := 0;
        try
          if Sc = 2 then
            Rig.Script.HoldPrompts := True;
          Rig.Agent.Start;
          S := Rig.Agent.NewSession(TestTempDir);
          case Sc of
            1: S.Prompt('p', 5000).Free;
            2:
              begin
                Call := TCallThread.Create(procedure begin S.Prompt('w', 30000).Free; end);
                WaitUntil(
                  function: Boolean
                  begin
                    Result := CountWrittenMethod(Rig.Bytes, 'session/prompt') >= 1;
                  end, 5000);
              end;
            3:
              begin
                S.OnEvent := procedure(const Event: TAcpEvent) begin TInterlocked.Increment(Delivered); end;
                Rig.Script.SendSessionUpdate(S.SessionId, AgentMessageChunk('x'));
                if not WaitUntil(
                  function: Boolean
                  begin
                    Result := TInterlocked.CompareExchange(Delivered, 0, 0) >= 1;
                  end, 5000) then
                  Check(False, Names[Sc] + ' round ' + IntToStr(Round) + ': update not delivered');
              end;
          end;
          Rig.Agent.Stop;
          if Assigned(Call) then
          begin
            Call.WaitFor;
            if Call.Outcome <> 'EAcpJsonRpcError' then
              Check(False, Names[Sc] + ' round ' + IntToStr(Round) + ': outcome ' + Call.Outcome);
          end;
          Check(Rig.Log.UnexpectedErrorCount = 0, Names[Sc] + ': error log: ' +
            Rig.Log.UnexpectedErrorText);
        finally
          Call.Free;
          Rig.Free;
        end;
      end, RESOURCE_WARMUP, RESOURCE_ROUNDS, TBefore, TAfter);
    if Growth < 0 then
      Failures := Failures + Names[Sc] + ': handle count not measurable; '
    else if Growth > HANDLE_GROWTH_BOUND then
      Failures := Failures + Names[Sc] + ': handles grew by ' + IntToStr(Growth) +
        ' over ' + IntToStr(RESOURCE_ROUNDS) + ' rounds; ';
    if (TBefore >= 0) and (TAfter >= 0) and (TAfter > TBefore) then
      Failures := Failures + Names[Sc] + ': threads ' + IntToStr(TBefore) + ' -> ' +
        IntToStr(TAfter) + '; ';
  end;
  CheckEquals('', Failures, 'resources return to their level after ' +
    IntToStr(RESOURCE_ROUNDS) + ' rounds (bound ' + IntToStr(HANDLE_GROWTH_BOUND) + ' handles)');
end;

{ Negative control for PSL-12's measurement: one deliberately leaked event
  handle per round must exceed the bound; the leaked handles are closed at
  the end so the control itself leaves nothing behind. }
procedure Test_Psl13_ResourceProbeControl;
var
  Leaked: TList<THandle>;
  Growth, TBefore, TAfter: Integer;
  H: THandle;
begin
  Leaked := TList<THandle>.Create;
  try
    Growth := MeasureRounds(
      procedure(Round: Integer)
      begin
        if Round > 0 then
          Leaked.Add(CreateEvent(nil, True, False, nil));
      end, RESOURCE_WARMUP, RESOURCE_ROUNDS, TBefore, TAfter);
    if Growth < 0 then
      Skip('GetProcessHandleCount is not available: the control cannot run');
    Check(Growth > HANDLE_GROWTH_BOUND, 'a leak of one handle per round is detected (growth ' +
      IntToStr(Growth) + ', bound ' + IntToStr(HANDLE_GROWTH_BOUND) + ')');
  finally
    for H in Leaked do
      CloseHandle(H);
    Leaked.Free;
  end;
end;

initialization
  RegisterTest('PSL-01', 'Prompt inside its send when Stop runs: peer outlives the call',
    SUITE_DEFAULT, Test_Psl01_PromptInsideSendWhenStopRuns);
  RegisterTest('PSL-02', 'Cancel inside its send when Stop runs: peer outlives the call',
    SUITE_DEFAULT, Test_Psl02_CancelInsideSendWhenStopRuns);
  RegisterTest('PSL-03', 'SetConfigOption inside its send when Stop runs: peer outlives the call',
    SUITE_DEFAULT, Test_Psl03_ConfigInsideSendWhenStopRuns);
  RegisterTest('PSL-04', 'prompts waiting on three sessions are woken by Stop',
    SUITE_DEFAULT, Test_Psl04_WaitingPromptsAreWokenByStop);
  RegisterTest('PSL-05', 'Prompt, Cancel and SetConfigOption after Stop are refused',
    SUITE_DEFAULT, Test_Psl05_CallsAfterStopAreRefused);
  RegisterTest('PSL-06', 'repeated Stop while a call is inside its send frees the peer once',
    SUITE_DEFAULT, Test_Psl06_RepeatedStopWithHeldCall);
  RegisterTest('PSL-07', 'a callback running during Stop: Stop waits, calls are refused',
    SUITE_DEFAULT, Test_Psl07_CallbackRunsWhileStopRuns);
  RegisterTest('PSL-08', 'stopping one agent leaves an independent agent working',
    SUITE_DEFAULT, Test_Psl08_IndependentAgents);
  RegisterTest('PSL-09', 'control: the hold gate matches the parsed method member',
    SUITE_DEFAULT, Test_Psl09_GateMatcherReadsTheMethodMember);
  RegisterTest('PSL-10', '200 rounds of each controlled Prompt/Stop case',
    SUITE_STRESS, Test_Psl10_ControlledRounds);
  RegisterTest('PSL-11', '200 rounds of a prompt loop against a randomly timed Stop',
    SUITE_STRESS, Test_Psl11_RandomisedStop);
  RegisterTest('PSL-12', 'resource baseline: 100 rounds of normal start/stop scenarios',
    SUITE_STRESS, Test_Psl12_ResourceBaseline);
  RegisterTest('PSL-13', 'control: one leaked handle per round is detected',
    SUITE_STRESS, Test_Psl13_ResourceProbeControl);
end.
