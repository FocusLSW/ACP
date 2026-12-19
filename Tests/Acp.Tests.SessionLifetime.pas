unit Acp.Tests.SessionLifetime;

{ CloseSession while calls on the session are still running: the close
  succeeds, new calls are refused, and the object is released exactly once,
  after the last call in progress has returned.

  Release is observed without touching the session: the session's OnEvent
  closure holds a sentinel whose destructor counts. The session's finalizer
  drops the closure, so the count changes exactly when the object is freed.

  Cancel is held inside the call with the public OnRawMessage hook, which the
  peer runs on the calling thread before queuing the line. No test seam is
  needed in the product. Results are collected first and asserted after the
  held threads have been released and joined, so a failing assertion never
  leaves a thread behind.

  Using a session reference after the object has been released stays
  undefined; only calls on a closed session that is still alive are tested. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, Winapi.Windows,
  Acp.TestFramework, Acp.Types, Acp.Errors, Acp.Logging, Acp.Events,
  Acp.Session, Acp.TestLogger, Acp.SessionTestHarness, Acp.ByteStreamTransport;

type
  TSentinel = class(TInterfacedObject)
  private
    FCount: PInteger;
  public
    constructor Create(Count: PInteger);
    destructor Destroy; override;
  end;

  { Holds every outgoing session/cancel on its calling thread while armed. }
  TCancelGate = class
  private
    FArmed: Integer;
    FEntered: Integer;
    FTimedOut: Integer;
    FHoldMs: Cardinal;
    FOpen: TEvent;
  public
    constructor Create(HoldMs: Cardinal = 20000);
    destructor Destroy; override;
    procedure Attach(Agent: TAcpAgent);
    procedure Arm;
    procedure Open;
    function WaitEntered(Count: Integer): Boolean;
    { Calls that left the gate because it was never opened. Such a run did not
      have the intended interleaving and must not pass. }
    function TimedOut: Integer;
  end;

  { Runs one call on its own thread and records how it ended. }
  TCall = class(TThread)
  private
    FBody: TProc;
  protected
    procedure Execute; override;
  public
    Outcome: string;   // '' = returned normally, else exception class name
    constructor Create(const Body: TProc);
    procedure Join;
  end;

  { Raises, or runs a probe, on one particular log line. }
  THookLogger = class(TInterfacedObject, IAcpLogger)
  public
    Trigger: string;
    Action: TProc;
    procedure Log(Level: TAcpLogLevel; const Msg: string);
    procedure SetLogPayloads(Value: Boolean);
    function GetLogPayloads: Boolean;
  end;

constructor TSentinel.Create(Count: PInteger);
begin
  inherited Create;
  FCount := Count;
end;

destructor TSentinel.Destroy;
begin
  TInterlocked.Increment(FCount^);
  inherited;
end;

{ Keep these in their own routines: the closure frame and compiler
  temporaries must be gone once the closure belongs to the session. }
function MakeCallback(Count: PInteger; const Body: TProc): TAcpEventCallback;
var
  Keep: IInterface;
begin
  Keep := TSentinel.Create(Count);
  Result :=
    procedure(const Event: TAcpEvent)
    begin
      if (Keep <> nil) and Assigned(Body) then
        Body();
    end;
end;

procedure Watch(Session: TAcpSession; Count: PInteger; const Body: TProc = nil);
begin
  Session.OnEvent := MakeCallback(Count, Body);
end;

function Released(var Count: Integer): Integer;
begin
  Result := TInterlocked.CompareExchange(Count, 0, 0);
end;

constructor TCancelGate.Create(HoldMs: Cardinal);
begin
  inherited Create;
  FHoldMs := HoldMs;
  FOpen := TEvent.Create(nil, True, False, '');
end;

destructor TCancelGate.Destroy;
begin
  FOpen.Free;
  inherited;
end;

procedure TCancelGate.Attach(Agent: TAcpAgent);
begin
  Agent.OnRawMessage :=
    procedure(Direction: TAcpMessageDirection; const Timestamp: TDateTime;
      const RawJson: string)
    begin
      if (Direction = mdClientToAgent) and (Pos('cancel', RawJson) > 0) and
         (TInterlocked.CompareExchange(FArmed, 0, 0) = 1) then
      begin
        TInterlocked.Increment(FEntered);
        { Raising here would be swallowed by the peer: record it instead. }
        if FOpen.WaitFor(FHoldMs) <> wrSignaled then
          TInterlocked.Increment(FTimedOut);
      end;
    end;
end;

procedure TCancelGate.Arm;
begin
  FOpen.ResetEvent;
  TInterlocked.Exchange(FEntered, 0);
  TInterlocked.Exchange(FArmed, 1);
end;

procedure TCancelGate.Open;
begin
  TInterlocked.Exchange(FArmed, 0);
  FOpen.SetEvent;
end;

function TCancelGate.WaitEntered(Count: Integer): Boolean;
begin
  Result := WaitUntil(
    function: Boolean
    begin
      Result := TInterlocked.CompareExchange(FEntered, 0, 0) >= Count;
    end, 5000);
end;

function TCancelGate.TimedOut: Integer;
begin
  Result := TInterlocked.CompareExchange(FTimedOut, 0, 0);
end;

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

procedure TCall.Join;
begin
  WaitFor;
end;

procedure THookLogger.Log(Level: TAcpLogLevel; const Msg: string);
begin
  if (Trigger <> '') and (Pos(Trigger, Msg) = 1) and Assigned(Action) then
    Action();
end;

procedure THookLogger.SetLogPayloads(Value: Boolean);
begin
end;

function THookLogger.GetLogPayloads: Boolean;
begin
  Result := False;
end;

{ Name of the exception Body raises, or '' when it returns. }
function Raised(const Body: TProc): string;
begin
  Result := '';
  try
    Body();
  except
    on E: Exception do
      Result := E.ClassName;
  end;
end;

function HeldReaches(F: TAgentFixture; Count: Integer): Boolean;
begin
  Result := WaitUntil(
    function: Boolean
    begin
      Result := F.Script.HeldConfigCount >= Count;
    end, 5000);
end;

procedure Test_Lfs01_CancelInFlightDuringClose;
var
  F: TAgentFixture;
  Gate: TCancelGate;
  S, Alias: TAcpSession;
  Call: TCall;
  Id, CloseResult, Outcome: string;
  Count, WhileHeld: Integer;
  Entered, Unregistered: Boolean;
begin
  Count := 0;
  Gate := TCancelGate.Create;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    Gate.Attach(F.Agent);
    F.Start;
    S := F.Agent.NewSession(TestTempDir);
    Id := S.SessionId;
    Alias := S;
    Watch(S, @Count);
    Gate.Arm;
    Call := TCall.Create(procedure begin Alias.Cancel; end);
    try
      Entered := Gate.WaitEntered(1);
      CloseResult := Raised(procedure begin F.Agent.CloseSession(S); end);
      WhileHeld := Released(Count);
      Unregistered := F.Agent.GetSession(Id) = nil;
    finally
      Gate.Open;
      Call.Join;
      Outcome := Call.Outcome;
      Call.Free;
    end;
    Check(Entered, 'Cancel is inside the call');
    CheckEquals(0, Gate.TimedOut, 'gate held until opened');
    CheckEquals('', CloseResult, 'CloseSession with Cancel in flight');
    Check((S = nil) and Unregistered, 'closed: reference cleared, unregistered');
    CheckEquals(0, WhileHeld, 'session must stay alive while Cancel is in flight');
    CheckEquals('', Outcome, 'the in-flight Cancel completes normally');
    CheckEquals(1, Released(Count), 'released exactly once after Cancel returned');
    F.Finish;
  finally
    F.Free;
    Gate.Free;
  end;
end;

procedure RunConfigVsClose(AnswerWithError: Boolean);
var
  F: TAgentFixture;
  S, Alias: TAcpSession;
  Call: TCall;
  CloseResult, Outcome: string;
  Count, WhileHeld: Integer;
  Entered: Boolean;
begin
  Count := 0;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    F.Script.HoldConfig;
    F.Start;
    S := F.Agent.NewSession(TestTempDir);
    Alias := S;
    Watch(S, @Count);
    Call := TCall.Create(procedure begin Alias.SetConfigOption('model', 'm'); end);
    try
      Entered := HeldReaches(F, 1);
      CloseResult := Raised(procedure begin F.Agent.CloseSession(S); end);
      WhileHeld := Released(Count);
    finally
      F.Script.AnswerHeldConfigs(AnswerWithError);
      Call.Join;
      Outcome := Call.Outcome;
      Call.Free;
    end;
    Check(Entered, 'SetConfigOption is waiting for its answer');
    CheckEquals('', CloseResult, 'CloseSession with SetConfigOption in flight');
    CheckEquals(0, WhileHeld, 'session must stay alive while SetConfigOption waits');
    if AnswerWithError then
      CheckEquals('EAcpJsonRpcError', Outcome, 'the call fails with the agent''s error')
    else
      CheckEquals('', Outcome, 'the call returns normally');
    CheckEquals(1, Released(Count), 'released exactly once');
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Lfs02_ConfigInFlightDuringClose;
begin
  RunConfigVsClose(False);
end;

procedure Test_Lfs03_FailingCallStillReleases;
begin
  RunConfigVsClose(True);
end;

procedure Test_Lfs04_FailedCallsLeaveNoCount;
var
  F: TAgentFixture;
  S: TAcpSession;
  Call: TCall;
  Count: Integer;
  ConfigOutcome, PromptOutcome: string;
begin
  { After calls that ended with an exception nothing may still be counted:
    a later close must release at once. }
  Count := 0;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    F.Script.HoldConfig;
    F.Script.HoldPrompts := True;
    F.Start;
    S := F.Agent.NewSession(TestTempDir);
    Watch(S, @Count);
    Call := TCall.Create(procedure begin S.SetConfigOption('model', 'm'); end);
    Check(HeldReaches(F, 1), 'SetConfigOption is waiting for its answer');
    F.Script.AnswerHeldConfigs(True);
    Call.Join;
    ConfigOutcome := Call.Outcome;
    Call.Free;
    PromptOutcome := Raised(procedure begin S.Prompt('x', 300).Free; end);
    CheckEquals('EAcpJsonRpcError', ConfigOutcome, 'SetConfigOption failed');
    CheckEquals('EAcpTimeoutError', PromptOutcome, 'Prompt timed out');
    CheckEquals(0, Released(Count), 'not released before close');
    F.Agent.CloseSession(S);
    CheckEquals(1, Released(Count), 'released by CloseSession itself');
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Lfs05_ReleaseWaitsForTheLastCall;
var
  F: TAgentFixture;
  Gate: TCancelGate;
  S, Alias: TAcpSession;
  Cancel, Config: TCall;
  Count, BothHeld, OneLeft: Integer;
  Entered: Boolean;
begin
  Count := 0;
  Gate := TCancelGate.Create;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    Gate.Attach(F.Agent);
    F.Script.HoldConfig;
    F.Start;
    S := F.Agent.NewSession(TestTempDir);
    Alias := S;
    Watch(S, @Count);
    Config := TCall.Create(procedure begin Alias.SetConfigOption('model', 'm'); end);
    Entered := HeldReaches(F, 1);
    Gate.Arm;
    Cancel := TCall.Create(procedure begin Alias.Cancel; end);
    Entered := Gate.WaitEntered(1) and Entered;
    F.Agent.CloseSession(S);
    BothHeld := Released(Count);
    F.Script.AnswerHeldConfigs;
    Config.Join;
    OneLeft := Released(Count);
    Gate.Open;
    Cancel.Join;
    Config.Free;
    Cancel.Free;
    Check(Entered, 'both calls in flight');
    CheckEquals(0, Gate.TimedOut, 'gate held until opened');
    CheckEquals(0, BothHeld, 'alive with two calls in flight');
    CheckEquals(0, OneLeft, 'alive with one call still in flight');
    CheckEquals(1, Released(Count), 'released once by the last call');
    F.Finish;
  finally
    F.Free;
    Gate.Free;
  end;
end;

procedure Test_Lfs06_NewCallsAfterCloseAreRefused;
var
  F: TAgentFixture;
  S, Alias, Marker: TAcpSession;
  Live: TEventRecorder;
  Count, InCallback: Integer;
  Id, CancelResult, ConfigResult, PromptResult, ArrayState: string;
  CancelsSent: Integer;
begin
  { From the session's own callback the object is certainly still alive. }
  Count := 0;
  InCallback := -1;
  Live := TEventRecorder.Create;
  try
    F := TAgentFixture.Create(TestTempDir, '-');
    try
      F.Start;
      S := F.Agent.NewSession(TestTempDir);
      Marker := F.Agent.NewSession(TestTempDir);
      Live.Attach(Marker);
      Alias := S;
      Id := S.SessionId;
      Watch(S, @Count,
        procedure
        begin
          F.Agent.CloseSession(S);
          CancelResult := Raised(procedure begin Alias.Cancel; end);
          ConfigResult := Raised(procedure begin Alias.SetConfigOption('model', 'm'); end);
          PromptResult := Raised(procedure begin Alias.Prompt('x', 300).Free; end);
          ArrayState := SessionStateToString(Alias.GetState);
          InCallback := Released(Count);
        end);
      F.Script.SendSessionUpdate(Id, AgentMessageChunk('go'));
      F.Script.SendSessionUpdate(Marker.SessionId, AgentMessageChunk('marker'));
      Check(WaitUntil(
        function: Boolean
        begin
          Result := Live.Count >= 1;
        end, 5000), 'marker delivered');
      CancelsSent := CountWrittenMethod(F.Transport, 'session/cancel');
      CheckEquals('EAcpSessionError', CancelResult, 'Cancel after close');
      CheckEquals('EAcpSessionError', ConfigResult, 'SetConfigOption after close');
      CheckEquals('EAcpSessionError', PromptResult, 'Prompt after close');
      CheckEquals(SessionStateToString(assClosed), ArrayState, 'state reads stay allowed');
      CheckEquals(0, CancelsSent, 'a refused call sends nothing');
      CheckEquals(0, CountWrittenMethod(F.Transport, 'session/set_config_option'),
        'a refused call sends nothing (config)');
      CheckEquals(0, InCallback, 'alive until the dispatch returns');
      CheckEquals(1, Released(Count), 'released once after the dispatch');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Live.Free;
  end;
end;

procedure Test_Lfs07_RepeatedClose;
var
  F: TAgentFixture;
  Gate: TCancelGate;
  S, Alias, Second, Empty: TAcpSession;
  Call: TCall;
  Count: Integer;
  SecondResult, EmptyResult: string;
  Kept, Entered: Boolean;
begin
  Count := 0;
  Empty := nil;
  Gate := TCancelGate.Create;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    Gate.Attach(F.Agent);
    F.Start;
    S := F.Agent.NewSession(TestTempDir);
    Alias := S;
    Watch(S, @Count);
    Gate.Arm;
    Call := TCall.Create(procedure begin Alias.Cancel; end);
    Entered := Gate.WaitEntered(1);
    F.Agent.CloseSession(S);
    Second := Alias;
    { Second is never dereferenced by CloseSession: it compares pointers. }
    SecondResult := Raised(procedure begin F.Agent.CloseSession(Second); end);
    Kept := Second = Alias;
    EmptyResult := Raised(procedure begin F.Agent.CloseSession(Empty); end);
    Gate.Open;
    Call.Join;
    Call.Free;
    Check(Entered, 'Cancel is inside the call');
    CheckEquals(0, Gate.TimedOut, 'gate held until opened');
    CheckEquals('EAcpSessionError', SecondResult, 'second close of the same session');
    Check(Kept, 'a refused close leaves the reference unchanged');
    CheckEquals('', EmptyResult, 'closing nil is a no-op');
    CheckEquals(1, Released(Count), 'released exactly once');
    F.Finish;
  finally
    F.Free;
    Gate.Free;
  end;
end;

procedure Test_Lfs08_CloseInCallbackWithCallInFlight;
var
  F: TAgentFixture;
  Gate: TCancelGate;
  S, Alias, Marker: TAcpSession;
  Live: TEventRecorder;
  Call: TCall;
  Count, AfterDispatch: Integer;
  CloseResult: string;
  Delivered, Entered: Boolean;
begin
  Count := 0;
  CloseResult := 'callback did not run';
  Live := TEventRecorder.Create;
  Gate := TCancelGate.Create;
  try
    F := TAgentFixture.Create(TestTempDir, '-');
    try
      Gate.Attach(F.Agent);
      F.Start;
      S := F.Agent.NewSession(TestTempDir);
      Marker := F.Agent.NewSession(TestTempDir);
      Live.Attach(Marker);
      Alias := S;
      Watch(S, @Count,
        procedure
        begin
          CloseResult := Raised(procedure begin F.Agent.CloseSession(S); end);
        end);
      Gate.Arm;
      Call := TCall.Create(procedure begin Alias.Cancel; end);
      Entered := Gate.WaitEntered(1);
      F.Script.SendSessionUpdate(Alias.SessionId, AgentMessageChunk('close'));
      F.Script.SendSessionUpdate(Marker.SessionId, AgentMessageChunk('marker'));
      { The reader thread must not wait for the held Cancel. }
      Delivered := WaitUntil(
        function: Boolean
        begin
          Result := Live.Count >= 1;
        end, 5000);
      AfterDispatch := Released(Count);
      Gate.Open;
      Call.Join;
      Call.Free;
      Check(Entered, 'Cancel is inside the call');
      CheckEquals(0, Gate.TimedOut, 'gate held until opened');
      Check(Delivered, 'reader thread kept running');
      CheckEquals('', CloseResult, 'close from the callback');
      CheckEquals(0, AfterDispatch, 'dispatch ended, Cancel still in flight: alive');
      CheckEquals(1, Released(Count), 'released once by the Cancel caller');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Gate.Free;
    Live.Free;
  end;
end;

procedure RunThrowingLogger(CallInFlight: Boolean);
var
  Transport: IAcpByteStreamTransport;
  Script: TInProcessAgent;
  Agent: TAcpAgent;
  Logger: THookLogger;
  Keep: IAcpLogger;
  Gate: TCancelGate;
  S, Alias: TAcpSession;
  Call: TCall;
  Count, AfterClose: Integer;
  CloseResult: string;
  Entered: Boolean;
begin
  Count := 0;
  Call := nil;
  Entered := True;
  Logger := THookLogger.Create;
  Keep := Logger;
  Logger.Trigger := 'Session closed';
  Logger.Action := procedure begin raise EInvalidOpException.Create('logger failed'); end;
  Gate := TCancelGate.Create;
  Transport := NewByteStreamTransport;
  Script := TInProcessAgent.Create(Transport);
  Agent := TAcpAgent.Create(NewInjectedAgentConfig(Transport, TestTempDir, '-'), Keep);
  try
    Gate.Attach(Agent);
    Agent.Start;
    S := Agent.NewSession(TestTempDir);
    Alias := S;
    Watch(S, @Count);
    if CallInFlight then
    begin
      Gate.Arm;
      Call := TCall.Create(procedure begin Alias.Cancel; end);
      Entered := Gate.WaitEntered(1);
    end;
    CloseResult := Raised(procedure begin Agent.CloseSession(S); end);
    AfterClose := Released(Count);
    if Call <> nil then
    begin
      Gate.Open;
      Call.Join;
      Call.Free;
    end;
    Check(Entered, 'Cancel is inside the call');
    CheckEquals(0, Gate.TimedOut, 'gate held until opened');
    CheckEquals('EInvalidOpException', CloseResult, 'the logger''s exception reaches the caller');
    Check(S = nil, 'the session is closed all the same');
    CheckEquals(Ord(not CallInFlight), AfterClose, 'release at close');
    CheckEquals(1, Released(Count), 'released exactly once despite the exception');
  finally
    Agent.Free;
    Script.Free;
    Transport := nil;
    Gate.Free;
    Logger.Action := nil;
  end;
end;

procedure Test_Lfs09_ThrowingLoggerDoesNotLeakOnClose;
begin
  RunThrowingLogger(False);
  RunThrowingLogger(True);
end;

procedure Test_Lfs10_NoUserCodeUnderTheSessionLock;
var
  Transport: IAcpByteStreamTransport;
  Script: TInProcessAgent;
  Agent: TAcpAgent;
  Logger: THookLogger;
  Keep: IAcpLogger;
  Done, Progressed: Integer;
  Finished: TEvent;
begin
  { A logger that hands work to another thread and waits for it must not
    deadlock on the agent's session lock. }
  Done := 0;
  Progressed := 0;
  Finished := TEvent.Create(nil, True, False, '');
  Logger := THookLogger.Create;
  Keep := Logger;
  Logger.Trigger := 'Update for unknown session';
  Transport := NewByteStreamTransport;
  Script := TInProcessAgent.Create(Transport);
  Agent := TAcpAgent.Create(NewInjectedAgentConfig(Transport, TestTempDir, '-'), Keep);
  try
    Logger.Action :=
      procedure
      var
        Other: TCall;
      begin
        Other := TCall.Create(
          procedure
          begin
            Agent.GetSession('any');
            TInterlocked.Exchange(Progressed, 1);
          end);
        try
          Sleep(1000);
          TInterlocked.Exchange(Done, TInterlocked.CompareExchange(Progressed, 0, 0) + 1);
        finally
          { Return first when blocked: joining here would deadlock. }
          if TInterlocked.CompareExchange(Progressed, 0, 0) = 1 then
          begin
            Other.Join;
            Other.Free;
          end
          else
            Other.FreeOnTerminate := True;
          Finished.SetEvent;
        end;
      end;
    Agent.Start;
    Script.SendSessionUpdate('nobody', AgentMessageChunk('x'));
    Check(Finished.WaitFor(10000) = wrSignaled, 'logger ran');
    CheckEquals(2, TInterlocked.CompareExchange(Done, 0, 0),
      'another thread can use the agent while the logger runs');
  finally
    Agent.Free;
    Script.Free;
    Transport := nil;
    Logger.Action := nil;
    Finished.Free;
  end;
end;

procedure Test_Lfs11_RaceLoop;
const
  Iterations = 200;
var
  F: TAgentFixture;
  Gate: TCancelGate;
  S, Alias: TAcpSession;
  Cancel, Config: TCall;
  I, Count, Early, Wrong, Failed: Integer;
  ViaCallback: Boolean;
  Closed: TEvent;
  Ready: Boolean;
begin
  { Each round: Cancel and SetConfigOption in flight, close (directly, or from
    the session's callback), then let all of them leave at the same time. }
  Early := 0;
  Wrong := 0;
  Failed := 0;
  Ready := True;
  Gate := TCancelGate.Create;
  Closed := TEvent.Create(nil, True, False, '');
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    Gate.Attach(F.Agent);
    F.Script.HoldConfig;
    F.Start;
    for I := 1 to Iterations do
    begin
      Count := 0;
      ViaCallback := Odd(I);
      Closed.ResetEvent;
      S := F.Agent.NewSession(TestTempDir);
      Alias := S;
      Watch(S, @Count,
        procedure
        begin
          F.Agent.CloseSession(S);
          Closed.SetEvent;
        end);
      Config := TCall.Create(procedure begin Alias.SetConfigOption('model', 'm'); end);
      Ready := HeldReaches(F, 1);
      Gate.Arm;
      Cancel := TCall.Create(procedure begin Alias.Cancel; end);
      Ready := Gate.WaitEntered(1) and Ready;
      if ViaCallback then
      begin
        F.Script.SendSessionUpdate(Alias.SessionId, AgentMessageChunk('close'));
        Ready := (Closed.WaitFor(5000) = wrSignaled) and Ready;
      end
      else
        F.Agent.CloseSession(S);
      if Released(Count) <> 0 then
        Inc(Early);
      Gate.Open;
      F.Script.AnswerHeldConfigs;
      Cancel.Join;
      Config.Join;
      if (Cancel.Outcome <> '') or (Config.Outcome <> '') then
        Inc(Failed);
      Cancel.Free;
      Config.Free;
      { With a callback the reader thread may be the last one out. }
      if not WaitUntil(
        function: Boolean
        begin
          Result := Released(Count) >= 1;
        end, 3000) or (Released(Count) <> 1) then
        Inc(Wrong);
      if not Ready or (Early + Wrong + Failed > 0) then
        Break;
    end;
    Check(Ready, 'synchronisation points reached');
    CheckEquals(0, Gate.TimedOut, 'gate held until opened');
    CheckEquals(0, Early, 'released while a call was in flight');
    CheckEquals(0, Failed, 'an in-flight call failed');
    CheckEquals(0, Wrong, 'not released exactly once');
    F.Finish;
  finally
    F.Free;
    Closed.Free;
    Gate.Free;
  end;
end;

procedure Test_Lfs12_RefusedTextPromptLeaksNothing;
var
  F: TAgentFixture;
  S: TAcpSession;
  Count: Integer;
  First, Second: string;
  Sent: Boolean;
begin
  { A failed session refuses Prompt(text) before building the request; only
    FastMM FullDebugMode can see the array the old order leaked. }
  Count := 0;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    F.Script.HoldPrompts := True;
    F.Start;
    S := F.Agent.NewSession(TestTempDir);
    Watch(S, @Count);
    First := Raised(
      procedure
      var
        Prompter: TCall;
      begin
        Prompter := TCall.Create(procedure begin S.Prompt('x', 10000).Free; end);
        Sent := WaitUntil(
          function: Boolean
          begin
            Result := CountWrittenMethod(F.Transport, 'session/prompt') >= 1;
          end, 5000);
        F.Transport.InjectError('agent died');
        Prompter.Join;
        Prompter.Free;
      end);
    Check(Sent, 'the first prompt was in flight');
    Check(S.GetState = assFailed, 'the session failed');
    Second := Raised(procedure begin S.Prompt('again', 300).Free; end);
    CheckEquals('EAcpSessionError', Second, 'a failed session refuses Prompt');
    F.Agent.CloseSession(S);
    CheckEquals(1, Released(Count), 'the refused call left nothing counted');
    FreeAndNil(F.Agent);
  finally
    F.Free;
  end;
end;

procedure Test_Lfs13_UnopenedGateIsReported;
var
  F: TAgentFixture;
  Gate: TCancelGate;
  S: TAcpSession;
begin
  { Control for the synchronisation checks above. }
  Gate := TCancelGate.Create(100);
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    Gate.Attach(F.Agent);
    F.Start;
    S := F.Agent.NewSession(TestTempDir);
    CheckEquals(0, Gate.TimedOut, 'nothing held yet');
    Gate.Arm;
    S.Cancel;
    CheckEquals(1, Gate.TimedOut, 'leaving an unopened gate is recorded');
    F.Finish;
  finally
    F.Free;
    Gate.Free;
  end;
end;

initialization
  RegisterTest('LFS-01', 'CloseSession while Cancel is in flight: deferred release',
    SUITE_DEFAULT, Test_Lfs01_CancelInFlightDuringClose);
  RegisterTest('LFS-02', 'CloseSession while SetConfigOption waits: deferred release',
    SUITE_DEFAULT, Test_Lfs02_ConfigInFlightDuringClose);
  RegisterTest('LFS-03', 'in-flight call ending in an exception still releases',
    SUITE_DEFAULT, Test_Lfs03_FailingCallStillReleases);
  RegisterTest('LFS-04', 'calls that raised leave nothing counted',
    SUITE_DEFAULT, Test_Lfs04_FailedCallsLeaveNoCount);
  RegisterTest('LFS-05', 'release waits for the last of several calls',
    SUITE_DEFAULT, Test_Lfs05_ReleaseWaitsForTheLastCall);
  RegisterTest('LFS-06', 'new calls on a closed, still alive session are refused',
    SUITE_DEFAULT, Test_Lfs06_NewCallsAfterCloseAreRefused);
  RegisterTest('LFS-07', 'repeated close releases once',
    SUITE_DEFAULT, Test_Lfs07_RepeatedClose);
  RegisterTest('LFS-08', 'close from the callback while another call is in flight',
    SUITE_DEFAULT, Test_Lfs08_CloseInCallbackWithCallInFlight);
  RegisterTest('LFS-09', 'a logger that raises during close does not leak the session',
    SUITE_DEFAULT, Test_Lfs09_ThrowingLoggerDoesNotLeakOnClose);
  RegisterTest('LFS-10', 'no logger call while the session lock is held',
    SUITE_DEFAULT, Test_Lfs10_NoUserCodeUnderTheSessionLock);
  RegisterTest('LFS-11', 'close against leaving calls, 200 rounds',
    SUITE_DEFAULT, Test_Lfs11_RaceLoop);
  RegisterTest('LFS-12', 'a refused text Prompt on a failed session leaks nothing',
    SUITE_DEFAULT, Test_Lfs12_RefusedTextPromptLeaksNothing);
  RegisterTest('LFS-13', 'control: a gate that is never opened is recorded',
    SUITE_DEFAULT, Test_Lfs13_UnopenedGateIsReported);
end.
