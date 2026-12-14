program Test12Only;

{$APPTYPE CONSOLE}

{ Standalone version of AcpTestSuite T12: 100x start/stop of FakeAgent.exe.

  Exit code:
    0 = every initialize succeeded, every child process started here has
        exited, handle growth is bounded
    1 = any of the above failed, or an unexpected exception
    2 = could not run (FakeAgent.exe not found) }

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON,
  System.Generics.Collections, System.DateUtils,
  Winapi.Windows,
  Acp.Types, Acp.Errors, Acp.JsonUtils, Acp.Logging, Acp.Transport,
  Acp.StdioTransport, Acp.NDJsonBuffer, Acp.Process, Acp.JsonRpc,
  Acp.Events, Acp.Protocol, Acp.Session, Acp.Permissions,
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas',
  Acp.PathFence in 'ACP\Acp.PathFence.pas',
  Acp.MemoryTransport in 'Tests\Acp.MemoryTransport.pas';

const
  Iterations = 100;
  MaxHandleGrowth = 50;

var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  InitParams, Resp: TJSONObject;
  i: Integer;
  InitialHandles, FinalHandles, H: DWORD;
  ChildHandle: THandle;
  FakeExe: string;
  T0: TDateTime;
  InitOk, InitFailed, ChildExited, ChildStillRunning, ChildNotTracked: Integer;
  Failures: Integer;

procedure Fail(const Msg: string);
begin
  Writeln('FAIL: ', Msg);
  Inc(Failures);
end;

begin
  Failures := 0;
  try
    Writeln('=== Test 12 Only: ', Iterations, 'x start/stop ===');

    FakeExe := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests\FakeAgent.exe');
    if not FileExists(FakeExe) then
      FakeExe := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'FakeAgent.exe');
    if not FileExists(FakeExe) then
    begin
      Writeln('NOT RUN: FakeAgent.exe not found next to the program or in Tests\; ',
        'build it with compile_tests.bat');
      ExitCode := 2;
      Exit;
    end;
    Writeln('Using FakeAgent: ', FakeExe);

    Config := TAcpProcessConfig.Default;
    Config.Executable := FakeExe;
    Config.Arguments := [];
    Config.WorkingDirectory := ExtractFilePath(FakeExe);
    Config.StartupTimeoutMs := 10000;
    Config.ShutdownTimeoutMs := 3000;

    InitOk := 0;
    InitFailed := 0;
    ChildExited := 0;
    ChildStillRunning := 0;
    ChildNotTracked := 0;

    InitialHandles := 0;
    GetProcessHandleCount(GetCurrentProcess, InitialHandles);
    Writeln('Initial handles: ', InitialHandles);

    for i := 1 to Iterations do
    begin
      T0 := Now;
      ChildHandle := 0;
      Peer := nil;
      Proc := TAcpProcess.Create(Config, nil);
      try
        Proc.Start;
        if not DuplicateHandle(GetCurrentProcess, Proc.ProcessHandle,
          GetCurrentProcess, @ChildHandle, SYNCHRONIZE, False, 0) then
          ChildHandle := 0;
        Transport := Proc.GetTransport;
        Peer := TAcpJsonRpcPeer.Create(Transport, nil);
        Peer.Start;
        InitParams := TJSONObject.Create;
        InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
        InitParams.AddPair('clientCapabilities', TJSONObject.Create);
        try
          Resp := Peer.SendRequest('initialize', InitParams, 10000);
          Resp.Free;
          Inc(InitOk);
        except
          on E: Exception do
          begin
            Inc(InitFailed);
            Writeln('  initialize failed at iteration ', i, ': ', E.ClassName, ': ', E.Message);
          end;
        end;
      finally
        if Assigned(Peer) then
        begin
          Peer.Stop;
          Peer.Free;
        end;
        Transport := nil;
        Proc.Stop(2000);
        Proc.Free;
      end;

      if ChildHandle <> 0 then
      begin
        if WaitForSingleObject(ChildHandle, 5000) = WAIT_OBJECT_0 then
          Inc(ChildExited)
        else
          Inc(ChildStillRunning);
        CloseHandle(ChildHandle);
      end
      else
        Inc(ChildNotTracked);

      if i mod 10 = 0 then
      begin
        H := 0;
        GetProcessHandleCount(GetCurrentProcess, H);
        Writeln('  Iteration ', i, '/', Iterations, ' - Handles: ', H, ' - ',
          MilliSecondsBetween(Now, T0), 'ms');
      end;
    end;

    FinalHandles := 0;
    GetProcessHandleCount(GetCurrentProcess, FinalHandles);
    Writeln('Final handles: ', FinalHandles);
    Writeln('Growth: ', Int64(FinalHandles) - Int64(InitialHandles));
    Writeln('initialize ok: ', InitOk, ', failed: ', InitFailed);
    Writeln('Child processes exited: ', ChildExited, ', still running: ',
      ChildStillRunning, ', not tracked: ', ChildNotTracked);

    if InitOk <> Iterations then
      Fail(Format('%d of %d initialize requests failed', [Iterations - InitOk, Iterations]));
    if ChildNotTracked <> 0 then
      Fail(Format('%d child processes could not be tracked', [ChildNotTracked]));
    if ChildStillRunning <> 0 then
      Fail(Format('%d child processes still running after Stop', [ChildStillRunning]));
    if Int64(FinalHandles) > Int64(InitialHandles) + MaxHandleGrowth then
      Fail(Format('handle growth %d exceeds %d',
        [Int64(FinalHandles) - Int64(InitialHandles), MaxHandleGrowth]));

    if Failures = 0 then
    begin
      Writeln('PASS: Test 12');
      ExitCode := 0;
    end
    else
    begin
      Writeln('FAIL: Test 12 (', Failures, ' check(s) failed)');
      ExitCode := 1;
    end;
  except
    on E: Exception do
    begin
      Writeln('FAIL: unexpected ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
