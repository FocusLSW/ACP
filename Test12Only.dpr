program Test12Only;

{$APPTYPE CONSOLE}

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON,
  System.Threading, System.Generics.Collections, System.DateUtils,
  Winapi.Windows,
  Acp.Types, Acp.Errors, Acp.JsonUtils, Acp.Logging, Acp.Transport,
  Acp.StdioTransport, Acp.NDJsonBuffer, Acp.Process, Acp.JsonRpc,
  Acp.Events, Acp.Protocol, Acp.Session, Acp.Permissions,
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas',
  Acp.PathFence in 'ACP\Acp.PathFence.pas',
  Acp.MemoryTransport in 'Tests\Acp.MemoryTransport.pas';

var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  i: Integer;
  InitialHandles, FinalHandles: DWORD;
  FakeExe: string;
  T0: TDateTime;

begin
  Writeln('=== Test 12 Only: 100x start/stop ===');

  Config := TAcpProcessConfig.Default;
  FakeExe := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests\FakeAgent.exe');
  if not FileExists(FakeExe) then
    FakeExe := ExpandFileName(GetCurrentDir + '\Tests\FakeAgent.exe');
  if FileExists(FakeExe) then
  begin
    Config.Executable := FakeExe;
    Config.Arguments := [];
    Writeln('Using FakeAgent: ', FakeExe);
  end
  else
  begin
    Config.Executable := 'opencode';
    Config.Arguments := ['acp'];
    Writeln('Using opencode (FakeAgent.exe not found)');
  end;
  Config.WorkingDirectory := GetCurrentDir;
  Config.StartupTimeoutMs := 10000;
  Config.ShutdownTimeoutMs := 3000;

  GetProcessHandleCount(GetCurrentProcess, InitialHandles);
  Writeln('Initial handles: ', InitialHandles);

  for i := 1 to 100 do
  begin
    T0 := Now;
    Proc := TAcpProcess.Create(Config, nil);
    try
      Proc.Start;
      var T1 := Now;
      Transport := Proc.GetTransport;
      Peer := TAcpJsonRpcPeer.Create(Transport, nil);
      Peer.Start;
      var T2 := Now;
      var InitParams := TJSONObject.Create;
      InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
      InitParams.AddPair('clientCapabilities', TJSONObject.Create);
      try
        var Resp := Peer.SendRequest('initialize', InitParams, 10000);
        Resp.Free;
      except
        on E: Exception do
          Writeln('  EXC at iteration ', i, ': ', E.Message);
      end;
      var T3 := Now;
      Peer.Stop;
      Peer.Free;
      var T4 := Now;
    finally
      Proc.Stop(2000);
      Proc.Free;
    end;

    if i mod 10 = 0 then
    begin
      var H: DWORD;
      GetProcessHandleCount(GetCurrentProcess, H);
      Writeln('  Iteration ', i, '/100 - Handles: ', H, ' - total ',
        FloatToStrF(MilliSecondsBetween(Now, T0), ffGeneral, 6, 1), 'ms');
    end;
  end;

  GetProcessHandleCount(GetCurrentProcess, FinalHandles);
  Writeln('Final handles: ', FinalHandles);
  Writeln('Growth: ', FinalHandles - InitialHandles);
  if FinalHandles <= InitialHandles + 50 then
    Writeln('PASS: Handle growth bounded')
  else
    Writeln('FAIL: Handle growth too large');
end.
