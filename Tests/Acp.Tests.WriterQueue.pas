unit Acp.Tests.WriterQueue;

{ The bounded writer queue of TAcpJsonRpcPeer must never lose a message
  silently (queue-full remediation).

  Contract under test: every SendNotification / SendRequest / SendResponse /
  SendErrorResponse call either
    - returns normally  -> the line is accepted and WILL reach the transport,
                           in call order, or
    - raises            -> the line is NOT sent (EAcpTransportError when the
                           queue is full, EAcpDisconnectedError when the peer
                           is stopping).
  The queue stays bounded: a blocked writer must not make the producer block
  or grow memory without limit.

  The transport double blocks inside SendLine until the test opens a gate, so
  the writer thread can be held at a known point. Counting is exact:
  accepted + rejected = attempted, and sent = accepted after the gate opens.

  WQ-01..WQ-06 are in the default suite. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.Generics.Collections, Winapi.Windows,
  Acp.TestFramework, Acp.Errors, Acp.Logging, Acp.Transport, Acp.JsonRpc;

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
    FClosed: Boolean;
  public
    constructor Create(GateOpen: Boolean);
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
  end;

  TBurst = record
    Attempted, Accepted, Rejected: Integer;
    FullErrors: Integer;      // rejected with EAcpTransportError
    OtherErrors: Integer;     // rejected with any other class
    AcceptedIds: TArray<Integer>;
  end;

constructor TGatedTransport.Create(GateOpen: Boolean);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FSent := TList<string>.Create;
  FGate := TEvent.Create(nil, True, GateOpen, '');
  FEntered := TEvent.Create(nil, True, False, '');
end;

destructor TGatedTransport.Destroy;
begin
  FEntered.Free;
  FGate.Free;
  FSent.Free;
  FLock.Free;
  inherited;
end;

procedure TGatedTransport.Start;
begin
end;

procedure TGatedTransport.SendLine(const ALine: UTF8String);
begin
  FEntered.SetEvent;
  FGate.WaitFor(WAIT_MS);
  FLock.Enter;
  try
    FSent.Add(string(ALine));
  finally
    FLock.Leave;
  end;
end;

function TGatedTransport.ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
begin
  ALine := '';
  Sleep(5);
  Result := False;
end;

procedure TGatedTransport.Close;
begin
  FClosed := True;
  FGate.SetEvent;   // never leave a writer parked behind a closed transport
end;

function TGatedTransport.GetState: TAcpTransportState;
begin
  if FClosed then
    Result := atsDisconnected
  else
    Result := atsConnected;
end;

function TGatedTransport.IsConnected: Boolean;
begin
  Result := not FClosed;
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
    'every accepted line reaches the transport, nothing more (accepted ' +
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
  finally
    Peer.Free;
  end;
end;

// Stop while the queue is full and the writer is parked: later sends raise
// and the producer is never blocked.
procedure Test_Wq05_StopWithFullQueue;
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
  finally
    T.OpenGate;
    Peer.Free;
  end;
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
  RegisterTest('WQ-05', 'Stop with a full queue: later sends raise promptly',
    SUITE_DEFAULT, Test_Wq05_StopWithFullQueue);
  RegisterTest('WQ-06', 'request on a full queue fails fast with EAcpTransportError',
    SUITE_DEFAULT, Test_Wq06_RequestOnFullQueueFailsFast);
end.
