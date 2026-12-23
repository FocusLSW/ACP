unit Acp.Tests.WriterQueue;

{ The bounded writer queue of TAcpJsonRpcPeer must never lose a message
  silently (queue-full remediation).

  Contract under test (what a send call reports, nothing more):
    - a call that returns normally has ACCEPTED its line into the bounded
      queue. It does not prove delivery: the writer thread writes the line
      later, unless Stop discards it first (accepted but unwritten lines are
      dropped by Stop without a report) or the transport fails (the writer
      only logs that failure);
    - a call that raises did NOT enqueue its line (EAcpTransportError when
      the queue is full, EAcpDisconnectedError when the peer is stopping).
  Order: the queue is FIFO in the order the pushes complete. Lines of ONE
  producer thread are therefore written in that thread's call order; calls
  from different threads have no global call order, only the order in which
  their pushes happened to complete.
  The queue stays bounded: a blocked writer must not make the producer block
  or grow memory without limit.

  The transport double blocks inside SendLine until the test opens a gate, so
  the writer thread can be held at a known point. A gate that is not opened
  in time is a FAILED synchronisation, never a release: the line is not
  recorded as written, the timeout is counted, and (unless the test expects
  it) a Check fails on the writer thread, which the framework attributes to
  the running test. A line that Close releases from the gate is not written
  either: Close models a transport that can no longer write.
  Counting is exact: accepted + rejected = attempted, and written = accepted
  once the gate is open and the writer has drained the queue.

  WQ-09/WQ-10 hold one send on its calling thread after the peer's stopping
  check and before its push (public OnRawMessage hook), let Stop finish, and
  then release it: the push meets a shut-down queue. On the RTL in use
  (Delphi 12, third Windows acceptance) TThreadedQueue.PushItem then returns
  wrSignaled WITHOUT queueing the item, so a send must not trust that result
  alone; it must raise EAcpDisconnectedError, write nothing and, for a
  request, fail at once instead of waiting for a request that was never
  sent.

  WQ-01..WQ-10 are in the default suite. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.Generics.Collections, Winapi.Windows,
  Acp.TestFramework, Acp.Types, Acp.Errors, Acp.Logging, Acp.Transport, Acp.JsonRpc,
  Acp.TestResources;

const
  { Capacity of the writer queue in Acp.JsonRpc.pas. The test only relies on
    "bounded and roughly this big", never on the exact figure. }
  QUEUE_CAPACITY = 1024;
  WAIT_MS = 20000;

type
  { A transport whose SendLine blocks while the gate is closed. }
  TGatedTransport = class(TInterfacedObject, IAcpTransport)
  private
    FLock: TCriticalSection;
    FSent: TList<string>;
    FGate: TEvent;
    FEntered: TEvent;
    FClosed: Integer;
    FHoldMs: Cardinal;
    FReportTimeouts: Boolean;
    FTimedOut: Integer;
    FInSend: Integer;
    FClosedWhileInSend: Integer;
    { Last in the section: every field after "class var" would be a class
      field too. }
    class var FLive: Integer;
  public
    { HoldMs: how long SendLine waits for the gate. ReportTimeouts = False
      only for the control test that leaves the gate shut on purpose. }
    constructor Create(GateOpen: Boolean; HoldMs: Cardinal = 20000;
      ReportTimeouts: Boolean = True);
    destructor Destroy; override;
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;
    procedure OpenGate;
    function WaitEntered(TimeoutMs: Cardinal): Boolean;
    function SentCount: Integer;
    function SentLines: TArray<string>;
    { SendLine calls that gave up because the gate stayed shut. }
    function TimedOut: Integer;
    { Close calls that found the writer inside SendLine (still blocked). }
    function ClosedWhileInSend: Integer;
    { Instances not yet destroyed (all tests of this unit together). }
    class function Live: Integer;
  end;

  TBurst = record
    Attempted, Accepted, Rejected: Integer;
    FullErrors: Integer;      // rejected with EAcpTransportError
    OtherErrors: Integer;     // rejected with any other class
    AcceptedIds: TArray<Integer>;
  end;

constructor TGatedTransport.Create(GateOpen: Boolean; HoldMs: Cardinal;
  ReportTimeouts: Boolean);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FSent := TList<string>.Create;
  FGate := TEvent.Create(nil, True, GateOpen, '');
  FEntered := TEvent.Create(nil, True, False, '');
  FHoldMs := HoldMs;
  FReportTimeouts := ReportTimeouts;
  TInterlocked.Increment(FLive);
end;

destructor TGatedTransport.Destroy;
begin
  FEntered.Free;
  FGate.Free;
  FSent.Free;
  FLock.Free;
  TInterlocked.Decrement(FLive);
  inherited;
end;

class function TGatedTransport.Live: Integer;
begin
  Result := TInterlocked.CompareExchange(FLive, 0, 0);
end;

procedure TGatedTransport.Start;
begin
end;

procedure TGatedTransport.SendLine(const ALine: UTF8String);
begin
  TInterlocked.Increment(FInSend);
  try
    FEntered.SetEvent;
    if FGate.WaitFor(FHoldMs) <> wrSignaled then
    begin
      { The intended interleaving did not happen: never treat this as an
        opened gate. The Check is recorded against the running test even
        though the peer's writer loop catches the exception. }
      TInterlocked.Increment(FTimedOut);
      if FReportTimeouts then
        Check(False, 'TGatedTransport: gate not opened within ' +
          IntToStr(FHoldMs) + ' ms; the line was not written');
      raise EAcpTransportError.Create('gate timeout: line not written');
    end;
    if TInterlocked.CompareExchange(FClosed, 0, 0) <> 0 then
      raise EAcpTransportError.Create('transport closed: line not written');
    FLock.Enter;
    try
      FSent.Add(string(ALine));
    finally
      FLock.Leave;
    end;
  finally
    TInterlocked.Decrement(FInSend);
  end;
end;

function TGatedTransport.TimedOut: Integer;
begin
  Result := TInterlocked.CompareExchange(FTimedOut, 0, 0);
end;

function TGatedTransport.ClosedWhileInSend: Integer;
begin
  Result := TInterlocked.CompareExchange(FClosedWhileInSend, 0, 0);
end;

function TGatedTransport.ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
begin
  ALine := '';
  Sleep(5);
  Result := False;
end;

procedure TGatedTransport.Close;
begin
  if TInterlocked.CompareExchange(FInSend, 0, 0) > 0 then
    TInterlocked.Increment(FClosedWhileInSend);
  TInterlocked.Exchange(FClosed, 1);
  FGate.SetEvent;   // never leave a writer parked behind a closed transport
end;

function TGatedTransport.GetState: TAcpTransportState;
begin
  if TInterlocked.CompareExchange(FClosed, 0, 0) <> 0 then
    Result := atsDisconnected
  else
    Result := atsConnected;
end;

function TGatedTransport.IsConnected: Boolean;
begin
  Result := TInterlocked.CompareExchange(FClosed, 0, 0) = 0;
end;

procedure TGatedTransport.OpenGate;
begin
  FGate.SetEvent;
end;

function TGatedTransport.WaitEntered(TimeoutMs: Cardinal): Boolean;
begin
  Result := FEntered.WaitFor(TimeoutMs) = wrSignaled;
end;

function TGatedTransport.SentCount: Integer;
begin
  FLock.Enter;
  try
    Result := FSent.Count;
  finally
    FLock.Leave;
  end;
end;

function TGatedTransport.SentLines: TArray<string>;
begin
  FLock.Enter;
  try
    Result := FSent.ToArray;
  finally
    FLock.Leave;
  end;
end;

{ ---- helpers ---- }

{ Id carried by a notification the test sent: params object with member n = Id. -1 when
  the line is not one of ours. }
function LineId(const Line: string): Integer;
var
  V: TJSONValue;
  P: TJSONValue;
begin
  Result := -1;
  V := TJSONObject.ParseJSONValue(Line);
  try
    if (V is TJSONObject) and TJSONObject(V).TryGetValue('params', P) and
       (P is TJSONObject) and TJSONObject(P).TryGetValue('n', P) and (P is TJSONNumber) then
      Result := TJSONNumber(P).AsInt;
  finally
    V.Free;
  end;
end;

procedure SendOne(Peer: TAcpJsonRpcPeer; Id: Integer; var B: TBurst);
var
  Params: TJSONObject;
begin
  Params := TJSONObject.Create;
  Params.AddPair('n', TJSONNumber.Create(Id));
  Inc(B.Attempted);
  try
    Peer.SendNotification('wq/test', Params);
    Inc(B.Accepted);
    SetLength(B.AcceptedIds, Length(B.AcceptedIds) + 1);
    B.AcceptedIds[High(B.AcceptedIds)] := Id;
  except
    on E: EAcpTransportError do
    begin
      Inc(B.Rejected);
      Inc(B.FullErrors);
    end;
    on E: Exception do
    begin
      Inc(B.Rejected);
      Inc(B.OtherErrors);
    end;
  end;
end;


{ A suspended producer thread: ids Idx*100000 + 0..Per-1. Results land in B,
  which the caller owns and reads only after WaitFor. }
function StartProducer(Peer: TAcpJsonRpcPeer; Idx, Per: Integer; var B: TBurst): TThread;
var
  PB: ^TBurst;
begin
  PB := @B;
  Result := TThread.CreateAnonymousThread(
    procedure
    var
      K: Integer;
    begin
      for K := 0 to Per - 1 do
        SendOne(Peer, Idx * 100000 + K, PB^);
    end);
  Result.FreeOnTerminate := False;
end;

function NewPeer(T: TGatedTransport; out Iface: IAcpTransport): TAcpJsonRpcPeer;
begin
  Iface := T;
  Result := TAcpJsonRpcPeer.Create(Iface, nil);
  Result.Start;
end;

function WaitSent(T: TGatedTransport; Expected: Integer): Boolean;
begin
  Result := WaitUntil(
    function: Boolean
    begin
      Result := T.SentCount >= Expected;
    end, WAIT_MS);
end;

{ Sent lines must be exactly the accepted ids, in call order, no duplicates. }
procedure CheckSentEqualsAccepted(T: TGatedTransport; const B: TBurst);
var
  Lines: TArray<string>;
  I: Integer;
begin
  Lines := T.SentLines;
  CheckEquals(B.Accepted, Length(Lines),
    'gate open, queue drained: every accepted line was written, nothing more (accepted ' +
    IntToStr(B.Accepted) + ', rejected ' + IntToStr(B.Rejected) + ', sent ' +
    IntToStr(Length(Lines)) + ')');
  for I := 0 to High(Lines) do
    CheckEquals(B.AcceptedIds[I], LineId(Lines[I]),
      'sent line #' + IntToStr(I) + ' is the ' + IntToStr(I) + 'th accepted call');
end;

{ ---- tests ---- }

// Writer parked in SendLine, producer pushes far more than the queue holds.
procedure Test_Wq01_FullQueueNeverDropsSilently;
const
  { A rejected send waits out the queue's 1 ms push timeout, which Windows
    rounds up to a timer tick (~15 ms): keep the overflow small. }
  TOTAL = 1400;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  B: TBurst;
  I: Integer;
begin
  T := TGatedTransport.Create(False);
  Peer := NewPeer(T, Iface);
  try
    FillChar(B, SizeOf(B), 0);
    SendOne(Peer, 0, B);
    Check(T.WaitEntered(WAIT_MS), 'writer reached the transport and is blocked');
    for I := 1 to TOTAL - 1 do
      SendOne(Peer, I, B);
    CheckEquals(TOTAL, B.Attempted, 'every attempt was counted');
    CheckEquals(TOTAL, B.Accepted + B.Rejected, 'accepted + rejected = attempted');
    Check(B.Rejected > 0, 'a bounded queue must reject once it is full, not grow without limit');
    Check(B.Accepted <= QUEUE_CAPACITY + 8,
      'accepted ' + IntToStr(B.Accepted) + ' is far above the queue capacity ' +
      IntToStr(QUEUE_CAPACITY) + ': the queue is not bounded');
    Check(B.Accepted >= QUEUE_CAPACITY,
      'the queue accepted only ' + IntToStr(B.Accepted) + ' of its ' + IntToStr(QUEUE_CAPACITY));
    CheckEquals(B.Rejected, B.FullErrors, 'a full queue is reported as EAcpTransportError');
    CheckEquals(0, B.OtherErrors, 'no other exception class');
    T.OpenGate;
    Check(WaitSent(T, B.Accepted), 'accepted lines drain after the gate opens');
    Sleep(100);
    CheckSentEqualsAccepted(T, B);
    CheckEquals(0, T.TimedOut, 'the gate was opened in time');
  finally
    T.OpenGate;
    Peer.Free;
  end;
end;

// Several producer threads against a blocked writer.
procedure Test_Wq02_ConcurrentProducers;
const
  THREADS = 4;
  PER = 350;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  Thr: array[0..THREADS - 1] of TThread;
  Res: array[0..THREADS - 1] of TBurst;
  I, J, Accepted, Rejected, Sent: Integer;
  Lines: TArray<string>;
  Last: array[0..THREADS - 1] of Integer;
  Seen: TDictionary<Integer, Boolean>;
  Id: Integer;
  B0: TBurst;
begin
  T := TGatedTransport.Create(False);
  Peer := NewPeer(T, Iface);
  try
    FillChar(B0, SizeOf(B0), 0);
    SendOne(Peer, -2, B0);   // parks the writer; id -2 is not one of the producers'
    Check(T.WaitEntered(WAIT_MS), 'writer reached the transport and is blocked');
    for I := 0 to THREADS - 1 do
    begin
      FillChar(Res[I], SizeOf(TBurst), 0);
      Thr[I] := StartProducer(Peer, I, PER, Res[I]);
    end;
    for I := 0 to THREADS - 1 do
      Thr[I].Start;
    for I := 0 to THREADS - 1 do
    begin
      Thr[I].WaitFor;
      Thr[I].Free;
    end;
    Accepted := B0.Accepted;
    Rejected := B0.Rejected;
    for I := 0 to THREADS - 1 do
    begin
      Inc(Accepted, Res[I].Accepted);
      Inc(Rejected, Res[I].Rejected);
      CheckEquals(PER, Res[I].Attempted, 'thread ' + IntToStr(I) + ' attempts');
      CheckEquals(0, Res[I].OtherErrors, 'thread ' + IntToStr(I) + ': only EAcpTransportError on full');
    end;
    CheckEquals(THREADS * PER + 1, Accepted + Rejected, 'accepted + rejected = attempted');
    Check(Rejected > 0, 'a bounded queue rejects once it is full');
    Check(Accepted <= QUEUE_CAPACITY + 8, 'queue stays bounded (accepted ' + IntToStr(Accepted) + ')');
    T.OpenGate;
    Check(WaitSent(T, Accepted), 'accepted lines drain after the gate opens');
    Sleep(100);
    Lines := T.SentLines;
    Sent := Length(Lines);
    CheckEquals(Accepted, Sent, 'sent = accepted (accepted ' + IntToStr(Accepted) +
      ', rejected ' + IntToStr(Rejected) + ')');
    { No duplicates, nothing foreign, and per-producer order is preserved. }
    for I := 0 to THREADS - 1 do
      Last[I] := -1;
    Seen := TDictionary<Integer, Boolean>.Create;
    try
      for J := 0 to High(Lines) do
      begin
        Id := LineId(Lines[J]);
        if Id = -2 then
          Continue;
        Check(not Seen.ContainsKey(Id), 'no line is sent twice (id ' + IntToStr(Id) + ')');
        Seen.Add(Id, True);
        I := Id div 100000;
        Check((I >= 0) and (I < THREADS), 'only lines from the producers (id ' + IntToStr(Id) + ')');
        Check((Id mod 100000) > Last[I], 'per-producer order kept (id ' + IntToStr(Id) + ')');
        Last[I] := Id mod 100000;
      end;
    finally
      Seen.Free;
    end;
    CheckEquals(0, T.TimedOut, 'the gate was opened in time');
  finally
    T.OpenGate;
    Peer.Free;
  end;
end;

// Normal traffic: fits the queue, nothing rejected, strict order.
procedure Test_Wq03_NormalOrderedDelivery;
const
  TOTAL = 800;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  B: TBurst;
  I: Integer;
begin
  T := TGatedTransport.Create(True);
  Peer := NewPeer(T, Iface);
  try
    FillChar(B, SizeOf(B), 0);
    for I := 0 to TOTAL - 1 do
      SendOne(Peer, I, B);
    CheckEquals(TOTAL, B.Accepted, 'an unblocked writer accepts everything below the capacity');
    CheckEquals(0, B.Rejected, 'nothing is rejected on a healthy path');
    Check(WaitSent(T, TOTAL), 'all lines are sent');
    CheckSentEqualsAccepted(T, B);
    CheckEquals(0, T.TimedOut, 'an open gate never times out');
  finally
    Peer.Free;
  end;
end;

// Sending after Stop must fail loudly (and never enqueue).
procedure Test_Wq04_SendAfterStopRaises;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  Raised: string;
  Before: Integer;
begin
  T := TGatedTransport.Create(True);
  Peer := NewPeer(T, Iface);
  try
    Peer.Stop;
    Before := T.SentCount;
    Raised := '';
    try
      Peer.SendNotification('wq/test', TJSONObject.Create);
    except
      on E: Exception do
        Raised := E.ClassName;
    end;
    CheckEquals('EAcpDisconnectedError', Raised, 'a send on a stopped peer raises');
    Sleep(50);
    CheckEquals(Before, T.SentCount, 'nothing is written after Stop');
    CheckEquals(0, T.TimedOut, 'an open gate never times out');
  finally
    Peer.Free;
  end;
end;

// The queue is full, then the gate is OPENED and Stop is called: later sends
// raise and do not block. Because the gate is opened first, this does NOT
// show what Stop does while the writer is still blocked or while a producer
// is between sends; WQ-07 covers that with explicit synchronisation points.
procedure Test_Wq05_StopAfterGateOpenedOnFullQueue;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  B: TBurst;
  I: Integer;
  Raised: string;
  Tick: UInt64;
begin
  T := TGatedTransport.Create(False);
  Peer := NewPeer(T, Iface);
  try
    FillChar(B, SizeOf(B), 0);
    SendOne(Peer, 0, B);
    Check(T.WaitEntered(WAIT_MS), 'writer is blocked');
    for I := 1 to QUEUE_CAPACITY + 200 do
      SendOne(Peer, I, B);
    Check(B.Rejected > 0, 'queue is full');
    T.OpenGate;       // lets the writer leave SendLine so Stop can join it
    Peer.Stop;
    Raised := '';
    Tick := GetTickCount64;
    try
      Peer.SendNotification('wq/test', TJSONObject.Create);
    except
      on E: Exception do
        Raised := E.ClassName;
    end;
    CheckEquals('EAcpDisconnectedError', Raised, 'a send after Stop on a full queue raises');
    Check(GetTickCount64 - Tick < 2000, 'the failing send returns promptly');
    CheckEquals(0, T.TimedOut, 'the gate was opened in time');
  finally
    T.OpenGate;
    Peer.Free;
  end;
end;

// A request that cannot be queued fails at once (not after its idle timeout)
// and leaves no registered pending request behind.
procedure Test_Wq06_RequestOnFullQueueFailsFast;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  B: TBurst;
  I: Integer;
  Raised: string;
  Tick: UInt64;
  Res: TJSONObject;
  SentBefore: Integer;
begin
  T := TGatedTransport.Create(False);
  Peer := NewPeer(T, Iface);
  try
    FillChar(B, SizeOf(B), 0);
    SendOne(Peer, 0, B);
    Check(T.WaitEntered(WAIT_MS), 'writer is blocked');
    for I := 1 to QUEUE_CAPACITY + 200 do
      SendOne(Peer, I, B);
    Check(B.Rejected > 0, 'queue is full');
    Raised := '';
    Res := nil;
    Tick := GetTickCount64;
    try
      Res := Peer.SendRequest('wq/req', TJSONObject.Create, 15000);
    except
      on E: Exception do
        Raised := E.ClassName;
    end;
    Res.Free;
    CheckEquals('EAcpTransportError', Raised, 'a request that cannot be queued raises EAcpTransportError');
    Check(GetTickCount64 - Tick < 3000,
      'the request fails fast, not after its 15 s timeout');
    T.OpenGate;
    Check(WaitSent(T, B.Accepted), 'accepted lines drain');
    Sleep(100);
    SentBefore := T.SentCount;
    CheckEquals(B.Accepted, SentBefore, 'the rejected request was never written');
    CheckEquals(0, T.TimedOut, 'the gate was opened in time');
  finally
    T.OpenGate;
    Peer.Free;
  end;
end;

type
  { A producer that sends Before lines, stops at a known point (between two
    sends, not inside PushItem) until released, then sends one more line. }
  TStagedProducer = class(TThread)
  private
    FPeer: TAcpJsonRpcPeer;
    FBefore: Integer;
    FReached: TEvent;
    FProceed: TEvent;
  protected
    procedure Execute; override;
  public
    Burst: TBurst;
    ProceedTimedOut: Boolean;
    LastOutcome: string;     // exception class of the send after the stop point, '' = accepted
    LastDurationMs: UInt64;
    constructor Create(Peer: TAcpJsonRpcPeer; Before: Integer);
    destructor Destroy; override;
    function WaitReached(TimeoutMs: Cardinal): Boolean;
    procedure Proceed;
  end;

  { Calls Peer.Stop on its own thread and records how long it took. }
  TStopper = class(TThread)
  private
    FPeer: TAcpJsonRpcPeer;
  protected
    procedure Execute; override;
  public
    DurationMs: UInt64;
    Outcome: string;
    constructor Create(Peer: TAcpJsonRpcPeer);
  end;

constructor TStagedProducer.Create(Peer: TAcpJsonRpcPeer; Before: Integer);
begin
  FPeer := Peer;
  FBefore := Before;
  FReached := TEvent.Create(nil, True, False, '');
  FProceed := TEvent.Create(nil, True, False, '');
  FillChar(Burst, SizeOf(Burst), 0);
  inherited Create(False);
end;

destructor TStagedProducer.Destroy;
begin
  inherited;   // joins the thread first (TThread.Destroy waits)
  FProceed.Free;
  FReached.Free;
end;

procedure TStagedProducer.Execute;
var
  K: Integer;
  Tick: UInt64;
  Params: TJSONObject;
begin
  for K := 0 to FBefore - 1 do
    SendOne(FPeer, 500000 + K, Burst);
  FReached.SetEvent;
  if FProceed.WaitFor(WAIT_MS) <> wrSignaled then
  begin
    ProceedTimedOut := True;
    Exit;
  end;
  Params := TJSONObject.Create;
  Params.AddPair('n', TJSONNumber.Create(599999));
  Tick := GetTickCount64;
  try
    FPeer.SendNotification('wq/test', Params);
    LastOutcome := '';
  except
    on E: Exception do
      LastOutcome := E.ClassName;
  end;
  LastDurationMs := GetTickCount64 - Tick;
end;

function TStagedProducer.WaitReached(TimeoutMs: Cardinal): Boolean;
begin
  Result := FReached.WaitFor(TimeoutMs) = wrSignaled;
end;

procedure TStagedProducer.Proceed;
begin
  FProceed.SetEvent;
end;

constructor TStopper.Create(Peer: TAcpJsonRpcPeer);
begin
  FPeer := Peer;
  inherited Create(False);
end;

procedure TStopper.Execute;
var
  Tick: UInt64;
begin
  Tick := GetTickCount64;
  try
    FPeer.Stop;
  except
    on E: Exception do
      Outcome := E.ClassName;
  end;
  DurationMs := GetTickCount64 - Tick;
end;

// Stop while the writer is still blocked inside SendLine and a producer
// waits between two sends. Proven synchronisation points: the writer entered
// SendLine (FEntered) and had not left it when Stop closed the transport
// (ClosedWhileInSend); the producer signalled that it stands between sends.
// Contract checked: Stop returns within a bound because closing the
// transport releases the writer; the line released by Close is not written;
// accepted but unwritten lines are discarded (current behaviour, counted
// here, not approved as final); a send after Stop raises at once.
procedure Test_Wq07_StopWhileWriterBlocked;
const
  STOP_BOUND_MS = 5000;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  B: TBurst;
  I, ThreadsBefore, ThreadsAfter, LiveBefore: Integer;
  Producer: TStagedProducer;
  Stopper: TStopper;
  WriterBlocked, ProducerAtPoint, StopReturned: Boolean;
  SentAtStop, Accepted: Integer;
begin
  LiveBefore := TGatedTransport.Live;
  ThreadsBefore := ProcessThreadCount;
  Producer := nil;
  Stopper := nil;
  StopReturned := False;
  T := TGatedTransport.Create(False);
  Peer := NewPeer(T, Iface);
  try
    FillChar(B, SizeOf(B), 0);
    SendOne(Peer, 0, B);
    WriterBlocked := T.WaitEntered(WAIT_MS);
    I := 1;
    while (B.Rejected = 0) and (I <= QUEUE_CAPACITY + 200) do
    begin
      SendOne(Peer, I, B);
      Inc(I);
    end;
    Producer := TStagedProducer.Create(Peer, 3);
    ProducerAtPoint := Producer.WaitReached(WAIT_MS);
    SentAtStop := T.SentCount;
    Stopper := TStopper.Create(Peer);
    StopReturned := WaitUntil(
      function: Boolean
      begin
        Result := Stopper.Finished;
      end, STOP_BOUND_MS);
    { The producer leaves its stop point only after Stop has returned. }
    Producer.Proceed;
    Producer.WaitFor;
    Stopper.WaitFor;
    Accepted := B.Accepted + Producer.Burst.Accepted;
    Check(WriterBlocked, 'writer reached SendLine and is blocked');
    Check(B.Rejected > 0, 'the queue was full before Stop');
    Check(ProducerAtPoint, 'the producer reached its stop point between two sends');
    Check(StopReturned, 'Stop returned within ' + IntToStr(STOP_BOUND_MS) + ' ms');
    CheckEquals('', Stopper.Outcome, 'Stop itself does not raise');
    CheckEquals(1, T.ClosedWhileInSend,
      'Stop closed the transport while the writer was still inside SendLine');
    CheckEquals(0, SentAtStop, 'nothing was written while the gate was shut');
    CheckEquals(0, T.SentCount,
      'the line released by Close is not written, nor any queued line (accepted ' +
      IntToStr(Accepted) + ', all discarded by Stop)');
    Check(not Producer.ProceedTimedOut, 'the producer was released');
    CheckEquals('EAcpDisconnectedError', Producer.LastOutcome,
      'a send after Stop raises EAcpDisconnectedError');
    Check(Producer.LastDurationMs < 2000, 'the send after Stop returns promptly (' +
      IntToStr(Producer.LastDurationMs) + ' ms)');
    CheckEquals(0, T.TimedOut, 'the gate never timed out (Close released it)');
  finally
    { Stop, wake, join, then free what the threads used. }
    if Assigned(Producer) then
      Producer.Proceed;
    T.OpenGate;
    if Assigned(Stopper) then
    begin
      Stopper.WaitFor;
      Stopper.Free;
    end;
    Producer.Free;    // destructor joins first
    Peer.Free;
    Iface := nil;
  end;
  ThreadsAfter := ProcessThreadCount;
  CheckEquals(LiveBefore, TGatedTransport.Live, 'the transport double was released');
  if (ThreadsBefore >= 0) and (ThreadsAfter >= 0) then
    Check(ThreadsAfter <= ThreadsBefore, 'no thread left behind (before ' +
      IntToStr(ThreadsBefore) + ', after ' + IntToStr(ThreadsAfter) + ')')
  else
    Check(True, 'thread count not measurable on this system');
end;

// Control: a gate that is never opened must be reported as a timeout, and
// the line it held must not count as written. Here the timeout is expected,
// so the transport is told not to raise a Check on the writer thread.
procedure Test_Wq08_UnopenedGateIsAFailureNotARelease;
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  B: TBurst;
  LiveBefore, ThreadsBefore, ThreadsAfter: Integer;
  Seen: Boolean;
begin
  LiveBefore := TGatedTransport.Live;
  ThreadsBefore := ProcessThreadCount;
  T := TGatedTransport.Create(False, 150, False);
  Peer := NewPeer(T, Iface);
  try
    FillChar(B, SizeOf(B), 0);
    SendOne(Peer, 1, B);
    Check(T.WaitEntered(WAIT_MS), 'writer reached the gate');
    Seen := WaitUntil(
      function: Boolean
      begin
        Result := T.TimedOut >= 1;
      end, 5000);
    Check(Seen, 'the unopened gate is reported as a timeout');
    CheckEquals(1, B.Accepted, 'the line was accepted into the queue');
    CheckEquals(0, T.SentCount, 'a timed-out gate does not count as a written line');
    CheckEquals(1, T.TimedOut, 'exactly one timeout');
  finally
    T.OpenGate;
    Peer.Free;
    Iface := nil;
  end;
  ThreadsAfter := ProcessThreadCount;
  CheckEquals(LiveBefore, TGatedTransport.Live, 'the transport double was released');
  if (ThreadsBefore >= 0) and (ThreadsAfter >= 0) then
    Check(ThreadsAfter <= ThreadsBefore, 'no thread left behind (before ' +
      IntToStr(ThreadsBefore) + ', after ' + IntToStr(ThreadsAfter) + ')')
  else
    Check(True, 'thread count not measurable on this system');
end;

{ ---- a send held between the stopping check and the push ---- }

{ "method" member of one JSON line ('' when none). TJSONObject.ToJSON writes
  "/" as "\/", so method names are never matched as raw text. }
function LineMethod(const Line: string): string;
var
  V: TJSONValue;
  M: TJSONValue;
begin
  Result := '';
  V := TJSONObject.ParseJSONValue(Line);
  try
    if (V is TJSONObject) and TJSONObject(V).TryGetValue('method', M) and (M is TJSONString) then
      Result := TJSONString(M).Value;
  finally
    V.Free;
  end;
end;

type
  { Holds, on its calling thread, the first outgoing line whose method is
    Method. The peer runs OnRawMessage after its FStopping check and before
    PushItem, which is exactly the window under test. }
  TSendHold = class
  private
    FMethod: string;
    FArmed: Integer;
    FEntered: TEvent;
    FOpen: TEvent;
    FTimedOut: Integer;
  public
    constructor Create(const Method: string);
    destructor Destroy; override;
    function Hook: TAcpRawMessageEvent;
    function WaitEntered(TimeoutMs: Cardinal): Boolean;
    procedure Open;
    function TimedOut: Integer;
  end;

  { Runs one send on its own thread and records how it ended. }
  TSendCall = class(TThread)
  private
    FBody: TProc;
  protected
    procedure Execute; override;
  public
    Outcome: string;
    OutcomeMessage: string;
    DurationMs: UInt64;
    constructor Create(const Body: TProc);
  end;

constructor TSendHold.Create(const Method: string);
begin
  inherited Create;
  FMethod := Method;
  FArmed := 1;
  FEntered := TEvent.Create(nil, True, False, '');
  FOpen := TEvent.Create(nil, True, False, '');
end;

destructor TSendHold.Destroy;
begin
  FOpen.Free;
  FEntered.Free;
  inherited;
end;

function TSendHold.Hook: TAcpRawMessageEvent;
begin
  Result :=
    procedure(Direction: TAcpMessageDirection; const Timestamp: TDateTime;
      const RawJson: string)
    begin
      if (Direction = mdClientToAgent) and (LineMethod(RawJson) = FMethod) and
         (TInterlocked.CompareExchange(FArmed, 0, 1) = 1) then
      begin
        FEntered.SetEvent;
        if FOpen.WaitFor(WAIT_MS) <> wrSignaled then
          TInterlocked.Increment(FTimedOut);
      end;
    end;
end;

function TSendHold.WaitEntered(TimeoutMs: Cardinal): Boolean;
begin
  Result := FEntered.WaitFor(TimeoutMs) = wrSignaled;
end;

procedure TSendHold.Open;
begin
  FOpen.SetEvent;
end;

function TSendHold.TimedOut: Integer;
begin
  Result := TInterlocked.CompareExchange(FTimedOut, 0, 0);
end;

constructor TSendCall.Create(const Body: TProc);
begin
  FBody := Body;
  inherited Create(False);
end;

procedure TSendCall.Execute;
var
  Tick: UInt64;
begin
  Tick := GetTickCount64;
  try
    FBody();
    Outcome := '';
  except
    on E: Exception do
    begin
      Outcome := E.ClassName;
      OutcomeMessage := E.Message;
    end;
  end;
  DurationMs := GetTickCount64 - Tick;
end;

{ One send held after the stopping check, Stop run to its end on another
  thread, then the send released into the shut-down queue. }
procedure RunSendAgainstShutDown(AsRequest: Boolean);
var
  T: TGatedTransport;
  Iface: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  Hold: TSendHold;
  HookProc: TAcpRawMessageEvent;
  Call: TSendCall;
  Stopper: TStopper;
  Entered, StopReturned, CallReturned: Boolean;
begin
  T := TGatedTransport.Create(True);
  Iface := T;
  Hold := TSendHold.Create('wq/held');
  HookProc := Hold.Hook();
  Peer := TAcpJsonRpcPeer.Create(Iface, nil);
  Call := nil;
  Stopper := nil;
  try
    Peer.OnRawMessage := HookProc;
    Peer.Start;
    if AsRequest then
      Call := TSendCall.Create(
        procedure
        begin
          Peer.SendRequest('wq/held', TJSONObject.Create, 15000).Free;
        end)
    else
      Call := TSendCall.Create(
        procedure
        begin
          Peer.SendNotification('wq/held', TJSONObject.Create);
        end);
    Entered := Hold.WaitEntered(5000);
    Stopper := TStopper.Create(Peer);
    StopReturned := WaitUntil(
      function: Boolean
      begin
        Result := Stopper.Finished;
      end, 15000);
    Hold.Open;
    CallReturned := WaitUntil(
      function: Boolean
      begin
        Result := Call.Finished;
      end, 10000);
    Check(Entered, 'the send is held after the stopping check, before its push');
    Check(StopReturned, 'Stop returned while the send was held');
    CheckEquals('', Stopper.Outcome, 'Stop does not raise');
    Check(CallReturned, 'the released send returned');
    CheckEquals('EAcpDisconnectedError', Call.Outcome,
      'a send that meets the shut-down queue is refused, never reported as sent (' +
      Call.OutcomeMessage + ')');
    Check(Call.DurationMs < WAIT_MS, 'the refused send did not wait for an answer');
    CheckEquals(0, T.SentCount, 'nothing was written');
    CheckEquals(0, Hold.TimedOut, 'the hold was opened in time');
  finally
    Hold.Open;
    if Assigned(Call) then
    begin
      Call.WaitFor;
      Call.Free;
    end;
    if Assigned(Stopper) then
    begin
      Stopper.WaitFor;
      Stopper.Free;
    end;
    Peer.Free;
    Iface := nil;
    Hold.Free;
  end;
end;

procedure Test_Wq09_NotificationIntoShutDownQueueRaises;
begin
  RunSendAgainstShutDown(False);
end;

procedure Test_Wq10_RequestIntoShutDownQueueRaises;
begin
  RunSendAgainstShutDown(True);
end;

initialization
  RegisterTest('WQ-01', 'full writer queue rejects loudly, accepted = sent, queue bounded',
    SUITE_DEFAULT, Test_Wq01_FullQueueNeverDropsSilently);
  RegisterTest('WQ-02', 'concurrent producers against a blocked writer: exact accounting, per-producer order',
    SUITE_DEFAULT, Test_Wq02_ConcurrentProducers);
  RegisterTest('WQ-03', 'healthy writer: everything accepted, delivered in order',
    SUITE_DEFAULT, Test_Wq03_NormalOrderedDelivery);
  RegisterTest('WQ-04', 'send after Stop raises EAcpDisconnectedError and writes nothing',
    SUITE_DEFAULT, Test_Wq04_SendAfterStopRaises);
  RegisterTest('WQ-05', 'full queue, gate opened, then Stop: later sends raise promptly',
    SUITE_DEFAULT, Test_Wq05_StopAfterGateOpenedOnFullQueue);
  RegisterTest('WQ-06', 'request on a full queue fails fast with EAcpTransportError',
    SUITE_DEFAULT, Test_Wq06_RequestOnFullQueueFailsFast);
  RegisterTest('WQ-07', 'Stop while the writer is blocked and a producer waits between sends',
    SUITE_DEFAULT, Test_Wq07_StopWhileWriterBlocked);
  RegisterTest('WQ-08', 'control: an unopened gate is a reported timeout, not a release',
    SUITE_DEFAULT, Test_Wq08_UnopenedGateIsAFailureNotARelease);
  RegisterTest('WQ-09', 'a notification released into a shut-down queue raises and writes nothing',
    SUITE_DEFAULT, Test_Wq09_NotificationIntoShutDownQueueRaises);
  RegisterTest('WQ-10', 'a request released into a shut-down queue raises at once',
    SUITE_DEFAULT, Test_Wq10_RequestIntoShutDownQueueRaises);
end.
