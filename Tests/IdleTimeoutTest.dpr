program IdleTimeoutTest;

{ Verifies the idle-based timeout semantics of TAcpJsonRpcPeer.SendRequest:
    A) inbound activity (a notification) after the request was sent must
       RESET the timeout clock -> EAcpTimeoutError fires ~TimeoutMs after
       the last activity, not after the request was sent.
    B) a normal response before the deadline still completes without error. }

{$APPTYPE CONSOLE}

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.Threading,
  System.JSON, System.Generics.Collections, Winapi.Windows,
  Acp.Types in '..\ACP\Acp.Types.pas',
  Acp.Errors in '..\ACP\Acp.Errors.pas',
  Acp.JsonUtils in '..\ACP\Acp.JsonUtils.pas',
  Acp.Logging in '..\ACP\Acp.Logging.pas',
  Acp.Transport in '..\ACP\Acp.Transport.pas',
  Acp.JsonRpc in '..\ACP\Acp.JsonRpc.pas';

type
  TScriptedTransport = class(TInterfacedObject, IAcpTransport)
  private
    FQueue: TThreadedQueue<UTF8String>;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Inject(const S: UTF8String);
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
    procedure Close;
    function GetState: TAcpTransportState;
    function IsConnected: Boolean;
  end;

constructor TScriptedTransport.Create;
begin
  inherited Create;
  { PopTimeout=200ms: short enough for responsive Close, reader just loops. }
  FQueue := TThreadedQueue<UTF8String>.Create(64, 100, 200);
end;

destructor TScriptedTransport.Destroy;
begin
  FQueue.Free;
  inherited;
end;

procedure TScriptedTransport.Inject(const S: UTF8String);
begin
  FQueue.PushItem(S);
end;

procedure TScriptedTransport.Start;
begin
end;

procedure TScriptedTransport.SendLine(const ALine: UTF8String);
begin
end;

function TScriptedTransport.ReadLine(out ALine: UTF8String; TimeoutMs: Cardinal): Boolean;
begin
  Result := FQueue.PopItem(ALine) = wrSignaled;
end;

procedure TScriptedTransport.Close;
begin
  FQueue.DoShutDown;
end;

function TScriptedTransport.GetState: TAcpTransportState;
begin
  Result := atsConnected;
end;

function TScriptedTransport.IsConnected: Boolean;
begin
  Result := True;
end;

var
  GFailures: Integer = 0;

procedure Check(Cond: Boolean; const Name: string);
begin
  if Cond then
    Writeln('PASS: ', Name)
  else
  begin
    Inc(GFailures);
    Writeln('FAIL: ', Name);
  end;
end;

procedure TestActivityResetsClock;
var
  Tr: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  T0, Elapsed: UInt64;
  GotTimeout: Boolean;
  Res: TJSONObject;
begin
  Writeln('--- Test A: inbound activity resets idle deadline ---');
  Tr := TScriptedTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Tr, nil);
  try
    Peer.Start;
    { After 1s of silence, inject a notification (activity), then go silent
      forever. TimeoutMs=2000 must therefore fire at ~3s, not ~2s. }
    TThread.CreateAnonymousThread(
      procedure
      begin
        Sleep(1000);
        TScriptedTransport((Tr as TScriptedTransport)).Inject(
          '{"jsonrpc":"2.0","method":"session/update",' +
          '"params":{"sessionId":"s1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"..."}}}}');
      end).Start;

    T0 := GetTickCount64;
    GotTimeout := False;
    Elapsed := 0;
    try
      Res := Peer.SendRequest('session/prompt', TJSONObject.Create, 2000);
      Res.Free;
    except
      on E: EAcpTimeoutError do
      begin
        GotTimeout := True;
        Elapsed := GetTickCount64 - T0;
        Writeln('  EAcpTimeoutError after ', Elapsed, ' ms: ', E.Message);
      end;
    end;
    Check(GotTimeout, 'A1: EAcpTimeoutError raised');
    Check(GotTimeout and (Elapsed >= 2700), 'A2: deadline slid past 2s total-elapsed (activity reset it)');
    Check(GotTimeout and (Elapsed < 4000), 'A3: fired promptly after ~1s of silence past last activity');
  finally
    Peer.Free;
  end;
end;

procedure TestNormalResponse;
var
  Tr: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  Res: TJSONObject;
  Ok: Boolean;
begin
  Writeln('--- Test B: normal response completes before deadline ---');
  Tr := TScriptedTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Tr, nil);
  try
    Peer.Start;
    TThread.CreateAnonymousThread(
      procedure
      begin
        Sleep(500);
        TScriptedTransport((Tr as TScriptedTransport)).Inject(
          '{"jsonrpc":"2.0","id":1,"result":{"ok":true}}');
      end).Start;
    Ok := False;
    try
      Res := Peer.SendRequest('session/prompt', TJSONObject.Create, 5000);
      Ok := Assigned(Res.FindValue('ok'));
      Res.Free;
    except
      on E: Exception do
        Writeln('  unexpected exception: ', E.ClassName, ': ', E.Message);
    end;
    Check(Ok, 'B1: response returned, no timeout');
  finally
    Peer.Free;
  end;
end;

begin
  try
    TestActivityResetsClock;
    TestNormalResponse;
    if GFailures = 0 then
    begin
      Writeln('ALL TESTS PASSED');
      ExitCode := 0;
    end
    else
    begin
      Writeln(GFailures, ' test(s) FAILED');
      ExitCode := 1;
    end;
  except
    on E: Exception do
    begin
      Writeln('FATAL: ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
