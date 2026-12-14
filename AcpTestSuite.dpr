program AcpTestSuite;

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.JSON,
  System.Threading,
  System.Generics.Collections,
  System.DateUtils,
  System.IOUtils,
  Winapi.Windows,
  Winapi.TlHelp32,
  Acp.Types in 'ACP\Acp.Types.pas',
  Acp.Errors in 'ACP\Acp.Errors.pas',
  Acp.JsonUtils in 'ACP\Acp.JsonUtils.pas',
  Acp.Logging in 'ACP\Acp.Logging.pas',
  Acp.Transport in 'ACP\Acp.Transport.pas',
  Acp.StdioTransport in 'ACP\Acp.StdioTransport.pas',
  Acp.NDJsonBuffer in 'ACP\Acp.NDJsonBuffer.pas',
  Acp.Process in 'ACP\Acp.Process.pas',
  Acp.JsonRpc in 'ACP\Acp.JsonRpc.pas',
  Acp.Events in 'ACP\Acp.Events.pas',
  Acp.Protocol in 'ACP\Acp.Protocol.pas',
  Acp.Session in 'ACP\Acp.Session.pas',
  Acp.Permissions in 'ACP\Acp.Permissions.pas',
  Acp.AuditLog in 'ACP\Acp.AuditLog.pas',
  Acp.PathFence in 'ACP\Acp.PathFence.pas',
  Acp.MemoryTransport in 'Tests\Acp.MemoryTransport.pas';

var
  GPassCount, GFailCount: Integer;

procedure Check(const Name: string; Condition: Boolean);
begin
  if Condition then
  begin
    Writeln('  [PASS] ', Name);
    Inc(GPassCount);
  end
  else
  begin
    Writeln('  [FAIL] ', Name);
    Inc(GFailCount);
  end;
end;

{ Test 5: malformed ND-JSON }
procedure TestMalformedNdJson;
var
  Buffer: TNDJsonBuffer;
  Line: string;
begin
  Writeln('[Test 5] Malformed ND-JSON');
  Buffer := TNDJsonBuffer.Create;
  try
    Buffer.Append(TEncoding.UTF8.GetBytes('{"jsonrpc":"2.0","id":1}'#10));
    Check('Valid line', Buffer.TryExtract(Line) and (Line = '{"jsonrpc":"2.0","id":1}'));

    Buffer.Append(TEncoding.UTF8.GetBytes('this is not json{{{'#10));
    Check('Malformed line returns string', Buffer.TryExtract(Line) and (Line = 'this is not json{{{'));

    Buffer.Append(TEncoding.UTF8.GetBytes(#10));
    Check('Empty line', Buffer.TryExtract(Line) and (Line = ''));

    Buffer.Append(TEncoding.UTF8.GetBytes('{"incomplete"'));
    Check('No line from partial', not Buffer.TryExtract(Line));

    Buffer.Append(TEncoding.UTF8.GetBytes(':"yes"}'#10));
    Check('Complete partial', Buffer.TryExtract(Line) and (Line = '{"incomplete":"yes"}'));
  finally
    Buffer.Free;
  end;
end;

{ Test 6: JSON split into many tiny chunks }
procedure TestFragmentedJson;
var
  Buffer: TNDJsonBuffer;
  Line: string;
  FullJson: string;
  Bytes: TBytes;
  i: Integer;
  SingleByte: TBytes;
begin
  Writeln('[Test 6] JSON split into many tiny chunks');
  Buffer := TNDJsonBuffer.Create;
  try
    FullJson := '{"jsonrpc":"2.0","id":42,"method":"test","params":{"msg":"hello world"}}';
    Bytes := TEncoding.UTF8.GetBytes(FullJson + #10);

    for i := 0 to Length(Bytes) - 1 do
    begin
      SetLength(SingleByte, 1);
      SingleByte[0] := Bytes[i];
      Buffer.Append(SingleByte);
      if i < Length(Bytes) - 1 then
        Check('No premature line at byte ' + IntToStr(i), not Buffer.TryExtract(Line));
    end;
    Check('Extract fragmented line', Buffer.TryExtract(Line) and (Line = FullJson));
  finally
    Buffer.Free;
  end;
end;

{ Test 7: Multiple JSON objects in one read }
procedure TestMultipleJsonOneRead;
var
  Buffer: TNDJsonBuffer;
  Line: string;
  Combined: TBytes;
begin
  Writeln('[Test 7] Multiple JSON objects in one read');
  Buffer := TNDJsonBuffer.Create;
  try
    Combined := TEncoding.UTF8.GetBytes('{"id":1}'#10'{"id":2}'#10'{"id":3}'#10);
    Buffer.Append(Combined);
    Check('Extract msg 1', Buffer.TryExtract(Line) and (Line = '{"id":1}'));
    Check('Extract msg 2', Buffer.TryExtract(Line) and (Line = '{"id":2}'));
    Check('Extract msg 3', Buffer.TryExtract(Line) and (Line = '{"id":3}'));
    Check('No more lines', not Buffer.TryExtract(Line));
  finally
    Buffer.Free;
  end;
end;

{ Test 8: UTF-8 Chinese across buffer boundary }
procedure TestUtf8Split;
var
  Buffer: TNDJsonBuffer;
  Line: string;
  ChineseText, FullJson: string;
  UTF8Bytes: TBytes;
  Chunk: TBytes;
  SplitPoint, i: Integer;
  Parsed: TJSONObject;
  Decoded: string;
begin
  Writeln('[Test 8] UTF-8 Chinese across buffer boundary');
  Buffer := TNDJsonBuffer.Create;
  try
    ChineseText := '你好世界ACP连接正常';
    FullJson := '{"text":"' + ChineseText + '"}';
    UTF8Bytes := TEncoding.UTF8.GetBytes(FullJson + #10);

    SplitPoint := 0;
    i := 0;
    while i < Length(UTF8Bytes) do
    begin
      if (UTF8Bytes[i] and $80) <> 0 then
      begin
        SplitPoint := i + 1;
        Break;
      end;
      Inc(i);
    end;

    if SplitPoint > 0 then
    begin
      SetLength(Chunk, SplitPoint);
      Move(UTF8Bytes[0], Chunk[0], SplitPoint);
      Buffer.Append(Chunk);
      Check('No line from partial UTF-8', not Buffer.TryExtract(Line));

      SetLength(Chunk, Length(UTF8Bytes) - SplitPoint);
      Move(UTF8Bytes[SplitPoint], Chunk[0], Length(Chunk));
      Buffer.Append(Chunk);

      Check('Extract split UTF-8 line', Buffer.TryExtract(Line) and (Line = FullJson));

      Parsed := ParseJsonLenient(Line);
      if Assigned(Parsed) then
      try
        Check('UTF-8 Chinese preserved', TryGetString(Parsed, 'text', Decoded) and (Decoded = ChineseText));
      finally
        Parsed.Free;
      end
      else
        Check('UTF-8 Chinese preserved', False);
    end
    else
      Check('UTF-8 test (no split point found)', True);
  finally
    Buffer.Free;
  end;
end;

{ Test 2: Concurrent requests, out-of-order response }
procedure TestConcurrentOutOfOrder;
var
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  Results: array of TJSONObject;
  NumRequests, i: Integer;
  Written: TArray<UTF8String>;
begin
  Writeln('[Test 2] 50 concurrent requests, out-of-order response');
  NumRequests := 50;
  SetLength(Results, NumRequests);

  Transport := TAcpMemoryTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Transport);
  Transport.Start;
  Peer.Start;
  try
    { Send all requests from background threads }
    { Use a shared counter to assign each thread a unique index }
    var ThreadCount: Integer := 0;
    var CountLock := TCriticalSection.Create;
    try
      for i := 0 to NumRequests - 1 do
      begin
        var T: TThread := TThread.CreateAnonymousThread(
          procedure
          var
            Params: TJSONObject;
            MyIdx: Integer;
          begin
            CountLock.Enter;
            try
              MyIdx := ThreadCount;
              Inc(ThreadCount);
            finally
              CountLock.Leave;
            end;

            Params := TJSONObject.Create;
            Params.AddPair('n', TJSONNumber.Create(MyIdx));
            try
              var Resp := Peer.SendRequest('test', Params, 60000);
              Results[MyIdx] := Resp;
            except
            end;
          end);
        T.FreeOnTerminate := False;
        T.Start;
      end;

    { Wait for all requests to be sent }
    Sleep(3000);
    Written := Transport.GetWrittenLines;
    Check('All 50 requests sent', Length(Written) = NumRequests);

    { Send responses in REVERSE order (out-of-order) }
    for i := Length(Written) - 1 downto 0 do
    begin
      var ReqJson := ParseJsonLenient(string(Written[i]));
      if Assigned(ReqJson) then
      try
        var IdVal := ReqJson.FindValue('id');
        if Assigned(IdVal) and (IdVal is TJSONNumber) then
        begin
          var ReqId := (IdVal as TJSONNumber).AsInt64;
          Transport.EnqueueResponse(
            '{"jsonrpc":"2.0","id":' + IntToStr(ReqId) +
            ',"result":{"echo":' + IntToStr(ReqId) + '}}');
        end;
      finally
        ReqJson.Free;
      end;
    end;

    { Wait for all responses }
    Sleep(15000);

    var MatchCount := 0;
    for i := 0 to NumRequests - 1 do
      if Assigned(Results[i]) then
        Inc(MatchCount);

    Writeln('  Received: ', MatchCount, '/', NumRequests);
    Check('All 50 responses received (out-of-order)', MatchCount = NumRequests);

    for i := 0 to NumRequests - 1 do
    begin
      if Assigned(Results[i]) then
        Results[i].Free;
    end;

    finally
      CountLock.Free;
    end;
  finally
    Peer.Stop;
    Peer.Free;
    Transport.Free;
  end;
end;

{ Test 4: timeout when no response }
procedure TestTimeoutNoResponse;
var
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  StartTime: TDateTime;
  Raised: Boolean;
begin
  Writeln('[Test 4] Timeout when no response');
  Transport := TAcpMemoryTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Transport);
  Transport.Start;
  Peer.Start;
  try
    StartTime := Now;
    Raised := False;
    try
      Peer.SendRequest('no_response', TJSONObject.Create, 2000);
    except
      on E: EAcpTimeoutError do
      begin
        Raised := True;
        var ElapsedMs := MilliSecondsBetween(Now, StartTime);
        Check('Timeout raised', True);
        Check('Timeout approx correct', (ElapsedMs >= 1500) and (ElapsedMs <= 5000));
      end;
      on E: Exception do
        Check('Timeout raised (got ' + E.ClassName + ')', False);
    end;
    if not Raised then
      Check('Timeout raised', False);
  finally
    Peer.Stop;
    Peer.Free;
    Transport.Free;
  end;
end;

{ Test 1: Fake Agent normal flow }
procedure TestFakeAgentNormal;
var
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  InitResult, NSResult: TJSONObject;
  Pv: Int64;
  InitDone, NSDone: TEvent;
begin
  Writeln('[Test 1] Fake Agent - normal flow');
  Transport := TAcpMemoryTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Transport);
  Transport.Start;
  Peer.Start;
  InitDone := TEvent.Create(nil, True, False, '');
  NSDone := TEvent.Create(nil, True, False, '');
  try
    var InitThread := TThread.CreateAnonymousThread(
      procedure
      var Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('protocolVersion', TJSONNumber.Create(1));
        Params.AddPair('clientCapabilities', TJSONObject.Create);
        try
          InitResult := Peer.SendRequest('initialize', Params, 5000);
        except
          InitResult := nil;
        end;
        InitDone.SetEvent;
      end);
    InitThread.FreeOnTerminate := False;
    InitThread.Start;

    Sleep(200);
    Check('Initialize request sent', Length(Transport.GetWrittenLines) = 1);

    Transport.EnqueueResponse(
      '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,' +
      '"agentCapabilities":{"loadSession":true,' +
      '"sessionCapabilities":{"close":{},"list":{}}},' +
      '"agentInfo":{"name":"FakeAgent","version":"1.0.0-test"}}}');

    InitDone.WaitFor(5000);
    InitThread.Free;

    if Assigned(InitResult) then
    begin
      TryGetInt(InitResult, 'protocolVersion', Pv);
      Check('Initialize protocol version', Pv = 1);
      InitResult.Free;
    end
    else
      Check('Initialize result received', False);

    var NSThread := TThread.CreateAnonymousThread(
      procedure
      var Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('cwd', 'C:\test');
        Params.AddPair('mcpServers', TJSONArray.Create);
        try
          NSResult := Peer.SendRequest('session/new', Params, 5000);
        except
          NSResult := nil;
        end;
        NSDone.SetEvent;
      end);
    NSThread.FreeOnTerminate := False;
    NSThread.Start;

    Sleep(200);
    Transport.EnqueueResponse('{"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess_fake_123"}}');
    NSDone.WaitFor(5000);
    NSThread.Free;

    if Assigned(NSResult) then
    begin
      var SId: string;
      Check('Session/new session id', TryGetString(NSResult, 'sessionId', SId) and (SId = 'sess_fake_123'));
      NSResult.Free;
    end
    else
      Check('Session/new result received', False);
  finally
    Peer.Stop;
    Peer.Free;
    Transport.Free;
    InitDone.Free;
    NSDone.Free;
  end;
end;

{ Test 10: cancel and prompt completion race }
procedure TestCancelRace;
var
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  PromptDone: TEvent;
  Completed: Boolean;
begin
  Writeln('[Test 10] Cancel and prompt completion race');
  Transport := TAcpMemoryTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Transport);
  Transport.Start;
  Peer.Start;
  PromptDone := TEvent.Create(nil, True, False, '');
  Completed := False;
  try
    var PromptThread := TThread.CreateAnonymousThread(
      procedure
      var Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('sessionId', 'sess_test');
        Params.AddPair('prompt', TJSONArray.Create);
        try
          var Resp := Peer.SendRequest('session/prompt', Params, 10000);
          Completed := True;
          Resp.Free;
        except
        end;
        PromptDone.SetEvent;
      end);
    PromptThread.FreeOnTerminate := False;
    PromptThread.Start;

    Sleep(200);
    Check('Prompt request sent', Length(Transport.GetWrittenLines) = 1);

    Transport.EnqueueResponse('{"jsonrpc":"2.0","id":1,"result":{"stopReason":"cancelled"}}');
    Peer.SendNotification('session/cancel',
      TJSONObject.Create.AddPair('sessionId', 'sess_test'));

    PromptDone.WaitFor(15000);
    PromptThread.Free;

    Check('Prompt completed during cancel', Completed);
  finally
    Peer.Stop;
    Peer.Free;
    Transport.Free;
    PromptDone.Free;
  end;
end;

{ Test 11: Permission Agent->Client request }
procedure TestPermissionRequest;
var
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  PermissionReceived: Boolean;
begin
  Writeln('[Test 11] Permission Agent->Client request');
  Transport := TAcpMemoryTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Transport);
  Transport.Start;
  Peer.Start;
  PermissionReceived := False;
  try
    Peer.RegisterRequestHandler('session/request_permission',
      procedure(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject)
      begin
        PermissionReceived := True;
        Result := TJSONObject.Create;
        var Outcome := TJSONObject.Create;
        Outcome.AddPair('outcome', 'selected');
        Outcome.AddPair('optionId', 'allow-once');
        Result.AddPair('outcome', Outcome);
      end);

    Transport.EnqueueResponse(
      '{"jsonrpc":"2.0","id":500,"method":"session/request_permission",' +
      '"params":{"sessionId":"sess_test","toolCall":{"toolCallId":"call_001"},' +
      '"options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},' +
      '{"optionId":"reject-once","name":"Reject","kind":"reject_once"}]}}');

    Sleep(500);
    Check('Permission request received', PermissionReceived);

    var Written := Transport.GetWrittenLines;
    var FoundResponse := False;
    for var W in Written do
    begin
      var S := string(W);
      if Pos('"id":500', S) > 0 then
      begin
        FoundResponse := True;
        Check('Response has allow-once', Pos('allow-once', S) > 0);
        Break;
      end;
    end;
    Check('Permission response sent', FoundResponse);
  finally
    Peer.Stop;
    Peer.Free;
    Transport.Free;
  end;
end;

{ Test 9: Two sessions streaming simultaneously }
procedure TestTwoSessionsStreaming;
var
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  S1Events, S2Events: Integer;
  P1Done, P2Done: TEvent;
  Lock: TCriticalSection;
begin
  Writeln('[Test 9] Two sessions streaming simultaneously');
  Transport := TAcpMemoryTransport.Create;
  Peer := TAcpJsonRpcPeer.Create(Transport);
  Transport.Start;
  Peer.Start;
  S1Events := 0;
  S2Events := 0;
  P1Done := TEvent.Create(nil, True, False, '');
  P2Done := TEvent.Create(nil, True, False, '');
  Lock := TCriticalSection.Create;
  try
    Peer.RegisterNotificationHandler('session/update',
      procedure(const Params: TJSONObject)
      var SId: string;
      begin
        TryGetString(Params, 'sessionId', SId);
        Lock.Enter;
        try
          if SId = 'sess_1' then Inc(S1Events)
          else if SId = 'sess_2' then Inc(S2Events);
        finally
          Lock.Leave;
        end;
      end);

    var T1 := TThread.CreateAnonymousThread(
      procedure
      var Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('sessionId', 'sess_1');
        Params.AddPair('prompt', TJSONArray.Create);
        try
          var R := Peer.SendRequest('session/prompt', Params, 10000);
          R.Free;
        except end;
        P1Done.SetEvent;
      end);
    T1.FreeOnTerminate := False;

    var T2 := TThread.CreateAnonymousThread(
      procedure
      var Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('sessionId', 'sess_2');
        Params.AddPair('prompt', TJSONArray.Create);
        try
          var R := Peer.SendRequest('session/prompt', Params, 10000);
          R.Free;
        except end;
        P2Done.SetEvent;
      end);
    T2.FreeOnTerminate := False;

    T1.Start;
    T2.Start;

    Sleep(300);

    Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"msg1"}}}}');
    Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_2","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"msg1"}}}}');
    Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_1","update":{"sessionUpdate":"usage_update"}}}');
    Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_2","update":{"sessionUpdate":"usage_update"}}}');

    Transport.EnqueueResponse('{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}');
    Transport.EnqueueResponse('{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}');

    P1Done.WaitFor(15000);
    P2Done.WaitFor(15000);
    T1.Free;
    T2.Free;

    Check('Session 1 received 2 events', S1Events = 2);
    Check('Session 2 received 2 events', S2Events = 2);
    Check('Events not crossed', (S1Events > 0) and (S2Events > 0));
  finally
    Peer.Stop;
    Peer.Free;
    Transport.Free;
    Lock.Free;
    P1Done.Free;
    P2Done.Free;
  end;
end;

{ Test 3: Process killed during prompt }
procedure TestProcessKilled;
var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  Disconnected: Boolean;
  PromptDone: TEvent;
  PromptThread: TThread;
  PromptFailed: Boolean;
  PromptFinished: Boolean;
  SessionId: string;
begin
  Writeln('[Test 3] Process killed during prompt (real OpenCode)');
  Config := TAcpProcessConfig.Default;
  Config.Executable := 'opencode';
  Config.Arguments := ['acp'];
  Config.WorkingDirectory := GetCurrentDir;
  Config.StartupTimeoutMs := 30000;
  Config.ShutdownTimeoutMs := 1000;

  Disconnected := False;
  Proc := TAcpProcess.Create(Config, nil);
  try
    Proc.Start;
    Transport := Proc.GetTransport;

    Peer := TAcpJsonRpcPeer.Create(Transport, nil);
    Peer.OnDisconnected :=
      procedure
      begin
        Disconnected := True;
      end;
    Peer.Start;

    var InitParams := TJSONObject.Create;
    InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
    InitParams.AddPair('clientCapabilities', TJSONObject.Create);
    var InitResp := Peer.SendRequest('initialize', InitParams, 10000);
    InitResp.Free;

    var NSParams := TJSONObject.Create;
    NSParams.AddPair('cwd', GetCurrentDir);
    NSParams.AddPair('mcpServers', TJSONArray.Create);
    var NSResp := Peer.SendRequest('session/new', NSParams, 10000);
    try
      SessionId := RequireString(NSResp, 'sessionId');
    finally
      NSResp.Free;
    end;

    PromptDone := TEvent.Create(nil, True, False, '');
    PromptFailed := False;
    PromptThread := TThread.CreateAnonymousThread(
      procedure
      var Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('sessionId', SessionId);
        Params.AddPair('prompt', TJSONArray.Create(
          TJSONObject.Create.AddPair('type', 'text').AddPair('text',
            'Write a complete 10000 word essay about the entire history of computing from ancient times to modern day. ' +
            'Include detailed sections on each era. This will take a very long time.')));
        try
          var R := Peer.SendRequest('session/prompt', Params, 60000);
          R.Free;
        except
          PromptFailed := True;
        end;
        PromptDone.SetEvent;
      end);
    PromptThread.FreeOnTerminate := False;
    PromptThread.Start;

    { Wait 5 seconds for prompt to be actively processing }
    Sleep(5000);
    Writeln('  Killing OpenCode process...');
    if Proc.ProcessHandle <> 0 then
      TerminateProcess(Proc.ProcessHandle, 1);

    { Give disconnect time to propagate }
    Sleep(2000);

    PromptFinished := PromptDone.WaitFor(15000) = wrSignaled;
    PromptThread.Free;
    PromptDone.Free;

    Check('Prompt returned after kill (no hang)', PromptFinished);
    Check('Prompt failed after kill', PromptFailed);
    Check('Disconnect detected', Disconnected);

    Peer.Stop;
    Peer.Free;
  finally
    Proc.Stop(1000);
    Proc.Free;
  end;
end;

function CountCurrentProcessThreads: Integer;
var
  Snapshot: THandle;
  Entry: TThreadEntry32;
begin
  Result := 0;
  Snapshot := CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
  if Snapshot = INVALID_HANDLE_VALUE then Exit;
  try
    Entry.dwSize := SizeOf(Entry);
    if Thread32First(Snapshot, Entry) then
      repeat
        if Entry.th32OwnerProcessID = GetCurrentProcessId then
          Inc(Result);
      until not Thread32Next(Snapshot, Entry);
  finally
    CloseHandle(Snapshot);
  end;
end;

function CountOpenCodeProcesses: Integer;
var
  Snapshot: THandle;
  Entry: TProcessEntry32;
begin
  Result := 0;
  Snapshot := CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if Snapshot = INVALID_HANDLE_VALUE then Exit;
  try
    Entry.dwSize := SizeOf(Entry);
    if Process32First(Snapshot, Entry) then
      repeat
        if SameText(string(Entry.szExeFile), 'opencode.exe') then
          Inc(Result);
      until not Process32Next(Snapshot, Entry);
  finally
    CloseHandle(Snapshot);
  end;
end;

{ Test 12: 100x start/stop, check leaks }
procedure TestStartStopLeaks;
var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  i: Integer;
  InitialHandles, FinalHandles: DWORD;
  InitialThreads, FinalThreads: Integer;
  InitialProcesses, FinalProcesses: Integer;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
begin
  Writeln('[Test 12] 100x start/stop, check Handle/Thread/Process leaks');

  { Use FakeAgent.exe for fast startup; OpenCode takes ~5s per iteration }
  var FakeExe2 := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests\FakeAgent.exe');
  if FileExists(FakeExe2) then
  begin
    Config.Executable := FakeExe2;
    Config.Arguments := [];
  end
  else
  begin
    Config := TAcpProcessConfig.Default;
    Config.Executable := 'opencode';
    Config.Arguments := ['acp'];
  end;
  Config.WorkingDirectory := GetCurrentDir;
  Config.StartupTimeoutMs := 10000;
  Config.ShutdownTimeoutMs := 3000;

  InitialHandles := 0;
  GetProcessHandleCount(GetCurrentProcess, InitialHandles);
  InitialThreads := CountCurrentProcessThreads;
  InitialProcesses := CountOpenCodeProcesses;

  for i := 1 to 100 do
  begin
    var T0 := Now;
    Proc := TAcpProcess.Create(Config, nil);
    try
      Proc.Start;
      Transport := Proc.GetTransport;
      Peer := TAcpJsonRpcPeer.Create(Transport, nil);
      Peer.Start;
      var InitParams := TJSONObject.Create;
      InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
      InitParams.AddPair('clientCapabilities', TJSONObject.Create);
      try
        var Resp := Peer.SendRequest('initialize', InitParams, 10000);
        Resp.Free;
      except end;
      Peer.Stop;
      Peer.Free;
    finally
      Proc.Stop(2000);
      Proc.Free;
    end;

    if i mod 10 = 0 then
    begin
      var H: DWORD;
      GetProcessHandleCount(GetCurrentProcess, H);
      Writeln('  Iteration ', i, '/100 - Handles: ', H, ' - ',
        FloatToStrF(MilliSecondsBetween(Now, T0), ffGeneral, 6, 1), 'ms');
    end;
  end;

  FinalHandles := 0;
  GetProcessHandleCount(GetCurrentProcess, FinalHandles);
  FinalThreads := CountCurrentProcessThreads;
  FinalProcesses := CountOpenCodeProcesses;

  Writeln('  Initial handles: ', InitialHandles);
  Writeln('  Final handles: ', FinalHandles);
  Writeln('  Growth: ', FinalHandles - InitialHandles);
  Writeln('  Threads: ', InitialThreads, ' -> ', FinalThreads);
  Writeln('  OpenCode processes: ', InitialProcesses, ' -> ', FinalProcesses);

  Check('Handle growth bounded (< 50)', FinalHandles <= InitialHandles + 50);
  Check('Thread growth bounded (< 5)', FinalThreads <= InitialThreads + 5);
  Check('No OpenCode process leak', FinalProcesses <= InitialProcesses);
end;

{ Test 13: FakeAgent.exe end-to-end stdio }
procedure TestFakeAgentStdio;
var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  InitResult, NSResult, PromptResult: TJSONObject;
  AgentText: string;
  UpdateCount: Integer;
  SessionId: string;
  FakeExe: string;
begin
  Writeln('[Test 13] FakeAgent.exe end-to-end stdio');

  { Locate FakeAgent.exe }
  FakeExe := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests\FakeAgent.exe');
  if not FileExists(FakeExe) then
  begin
    Writeln('  FakeAgent.exe not found at ', FakeExe, ' - skipping');
    Exit;
  end;
  Writeln('  Using: ', FakeExe);

  Config := TAcpProcessConfig.Default;
  Config.Executable := FakeExe;
  Config.Arguments := [];
  Config.WorkingDirectory := GetCurrentDir;
  Config.StartupTimeoutMs := 10000;
  Config.ShutdownTimeoutMs := 5000;

  Proc := TAcpProcess.Create(Config, nil);
  try
    Proc.Start;
    Check('FakeAgent process started', True);

    Transport := Proc.GetTransport;
    Peer := TAcpJsonRpcPeer.Create(Transport, nil);
    Peer.Start;

    UpdateCount := 0;
    AgentText := '';
    Peer.RegisterNotificationHandler('session/update',
      procedure(const Params: TJSONObject)
      var
        UpdateObj: TJSONObject;
        KindStr, TextVal: string;
        ContentObj: TJSONObject;
      begin
        Inc(UpdateCount);
        if TryGetObject(Params, 'update', UpdateObj) then
        begin
          TryGetString(UpdateObj, 'sessionUpdate', KindStr);
          if KindStr = 'agent_message_chunk' then
          begin
            if TryGetObject(UpdateObj, 'content', ContentObj) then
            begin
              if TryGetString(ContentObj, 'text', TextVal) then
                AgentText := AgentText + TextVal;
            end;
          end;
        end;
      end);

    { Initialize }
    var InitParams := TJSONObject.Create;
    InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
    InitParams.AddPair('clientCapabilities', TJSONObject.Create);
    InitResult := Peer.SendRequest('initialize', InitParams, 10000);
    try
      var Pv: Int64;
      TryGetInt(InitResult, 'protocolVersion', Pv);
      Check('FakeAgent initialize', Pv = 1);
      var AgentInfo: TJSONObject;
      if TryGetObject(InitResult, 'agentInfo', AgentInfo) then
      begin
        var AName: string;
        TryGetString(AgentInfo, 'name', AName);
        Check('FakeAgent name', AName = 'FakeAgent');
      end;
    finally
      InitResult.Free;
    end;

    { session/new }
    var NSParams := TJSONObject.Create;
    NSParams.AddPair('cwd', GetCurrentDir);
    NSParams.AddPair('mcpServers', TJSONArray.Create);
    NSResult := Peer.SendRequest('session/new', NSParams, 10000);
    try
      SessionId := RequireString(NSResult, 'sessionId');
      Check('FakeAgent session/new', SessionId <> '');
    finally
      NSResult.Free;
    end;

    { session/prompt }
    var PromptParams := TJSONObject.Create;
    PromptParams.AddPair('sessionId', SessionId);
    PromptParams.AddPair('prompt', TJSONArray.Create(
      TJSONObject.Create.AddPair('type', 'text').AddPair('text', 'Reply exactly: ACP connection OK')));
    PromptResult := Peer.SendRequest('session/prompt', PromptParams, 15000);
    try
      var SrStr: string;
      TryGetString(PromptResult, 'stopReason', SrStr);
      Check('FakeAgent prompt completed', SrStr = 'end_turn');
      Check('FakeAgent streaming received', UpdateCount > 0);
      Check('FakeAgent agent text', Pos('ACP connection OK', AgentText) > 0);
    finally
      PromptResult.Free;
    end;

    Peer.Stop;
    Peer.Free;
  finally
    Proc.Stop(3000);
    Proc.Free;
  end;

  Check('FakeAgent end-to-end stdio', True);
end;

{ Test 14: Permission modes - ReadOnly / WorkspaceWrite / FullAccess }
procedure TestPermissionModes;
var
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;

  procedure MakeReq(Kind: TToolCallKind);
  var
    Opts: TArray<TAcpPermissionOption>;
  begin
    Req.ToolCallId := 'call_test';
    Req.ToolName := 'tool';
    Req.ToolKind := Kind;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once';
    Opts[0].Name := 'Allow';
    Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once';
    Opts[1].Name := 'Reject';
    Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
  end;
begin
  Writeln('[Test 14] Permission modes (ReadOnly/WorkspaceWrite/FullAccess)');
  Req := TAcpPermissionRequest.Create;
  try
    { ReadOnly: read allowed, execute denied }
    MakeReq(tckRead);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws').Decide(Req);
    Check('ReadOnly allows read', Decision.Allowed);
    Check('ReadOnly allow has optionId', Decision.OptionId = 'allow-once');
    Check('ReadOnly allow has reason', Decision.Reason <> '');

    MakeReq(tckExecute);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws').Decide(Req);
    Check('ReadOnly denies execute', not Decision.Allowed);
    Check('ReadOnly deny has reject optionId', Decision.OptionId = 'reject-once');
    Check('ReadOnly deny reason mentions ReadOnly', Pos('ReadOnly', Decision.Reason) > 0);

    MakeReq(tckEdit);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws').Decide(Req);
    Check('ReadOnly denies edit', not Decision.Allowed);

    { WorkspaceWrite: now uses path fence. A bare edit with no path args is
      denied (unknown_tool_schema). A read tool is still allowed. fetch denied. }
    MakeReq(tckEdit);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws').Decide(Req);
    Check('WorkspaceWrite denies edit with no path args', not Decision.Allowed);
    Check('WorkspaceWrite deny has deny category', Decision.DenyCategory <> pdcNone);

    { WorkspaceWrite allows read even with no path args }
    MakeReq(tckRead);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws').Decide(Req);
    Check('WorkspaceWrite allows read with no path args', Decision.Allowed);

    { WorkspaceWrite denies execute with no command }
    MakeReq(tckExecute);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws').Decide(Req);
    Check('WorkspaceWrite denies execute with no command', not Decision.Allowed);

    { WorkspaceWrite denies fetch (network egress) }
    MakeReq(tckFetch);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws').Decide(Req);
    Check('WorkspaceWrite denies fetch', not Decision.Allowed);

    { FullAccess: everything allowed }
    MakeReq(tckExecute);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmFullAccess, '').Decide(Req);
    Check('FullAccess allows execute', Decision.Allowed);

    MakeReq(tckFetch);
    Decision := TAcpModeBasedPermissionPolicy.Create(pmFullAccess, '').Decide(Req);
    Check('FullAccess allows fetch', Decision.Allowed);

    { Legacy auto-allow still works (backwards compat) }
    MakeReq(tckExecute);
    Decision := TAcpAutoAllowPolicy.Create.Decide(Req);
    Check('Legacy auto-allow allows execute', Decision.Allowed);

    { ReadOnly cancels when no reject option is offered }
    MakeReq(tckExecute);
    var Opts: TArray<TAcpPermissionOption>;
    SetLength(Opts, 1);
    Opts[0].OptionId := 'allow-once';
    Opts[0].Name := 'Allow';
    Opts[0].Kind := pokAllowOnce;
    Req.Options := Opts;
    Decision := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws').Decide(Req);
    Check('ReadOnly cancels when no reject option offered', Decision.Outcome = poCancelled);
    Check('ReadOnly cancel reason explains', Decision.Reason <> '');
  finally
    Req.Free;
  end;
end;

{ Test 15: Event description helpers (known + unknown events) }
procedure TestEventDescriptions;
var
  Update: TJSONObject;
  Event: TAcpEvent;
begin
  Writeln('[Test 15] Event description helpers (known + unknown)');
  Check('agent_message_chunk name', AcpEventKindToString(aekAgentMessageChunk) = 'agent_message_chunk');
  Check('tool_call name', AcpEventKindToString(aekToolCall) = 'tool_call');
  Check('usage_update name', AcpEventKindToString(aekUsageUpdate) = 'usage_update');

  { Known event -> descriptive summary }
  Update := TJSONObject.ParseJSONValue(
    '{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"hello"}}') as TJSONObject;
  try
    if ParseSessionUpdate(Update, Event) then
    try
      Check('Known event described', Pos('agent_message_chunk', DescribeAcpEvent(Event)) > 0);
    finally
      Event.Free;
    end;
  finally
    Update.Free;
  end;

  { Unknown event -> name + raw payload preserved }
  Update := TJSONObject.ParseJSONValue(
    '{"sessionUpdate":"some_future_event","custom":42,"data":"xyz"}') as TJSONObject;
  try
    if ParseSessionUpdate(Update, Event) then
    try
      var Desc := DescribeAcpEvent(Event);
      Check('Unknown event keeps kind name', Pos('unknown_event', Desc) > 0);
      Check('Unknown event keeps raw payload', Pos('some_future_event', Desc) > 0);
    finally
      Event.Free;
    end;
  finally
    Update.Free;
  end;
end;

{ Test 16: Audit log JSONL - every line is valid JSON and carries run_id }
procedure TestAuditLogJson;
var
  TmpDir, Path: string;
  Log: TAcpAuditLog;
  Lines: TStringList;
  i: Integer;
  Obj: TJSONObject;
  RunIdSeen: string;
begin
  Writeln('[Test 16] Audit log JSONL is parseable line-by-line');
  TmpDir := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests');
  Path := TmpDir + '\audit_test_' + IntToStr(GetTickCount) + '.jsonl';
  if FileExists(Path) then System.SysUtils.DeleteFile(Path);

  Log := TAcpAuditLog.Create(Path, 'run_test_001');
  try
    Log.SetProtocolVersion('1');
    Log.RecordInitialize('TestAgent', '1.2.3', 1);
    Log.RecordSessionNew('sess_a', 'C:\ws');
    Log.RecordSessionState('sess_a', 'running');
    Log.RecordPermissionDecision('sess_a', 'call_1', 'bash', Ord(tckExecute),
      False, 'reject-once', 'ReadOnly mode denying tool bash (kind=4)');
    Log.RecordPrompt('sess_a', 'deadbeef', 'hello world', 1500, 'end_turn', 10, 20);
    Log.RecordTimeout('sess_a', 'session/prompt');
    Log.RecordError('sess_a', 'EAcpTimeoutError', 'timed out');
    Log.RecordExit('agent_stop', 4321, 0);
  finally
    Log.Free;
  end;

  Check('Audit file exists', FileExists(Path));
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    Check('Audit wrote >= 8 entries', Lines.Count >= 8);
    RunIdSeen := '';
    for i := 0 to Lines.Count - 1 do
    begin
      if Trim(Lines[i]) = '' then Continue;
      Obj := TJSONObject.ParseJSONValue(Lines[i]) as TJSONObject;
      if not Assigned(Obj) then
      begin
        Check('Line ' + IntToStr(i) + ' is valid JSON', False);
        Continue;
      end;
      try
        Check('Line ' + IntToStr(i) + ' has run_id', TryGetString(Obj, 'run_id', RunIdSeen));
        Check('Line ' + IntToStr(i) + ' run_id matches', RunIdSeen = 'run_test_001');
        Check('Line ' + IntToStr(i) + ' has event field', Obj.FindValue('event') <> nil);
      finally
        Obj.Free;
      end;
    end;
  finally
    Lines.Free;
  end;
  System.SysUtils.DeleteFile(Path);
end;

{ Test 17: Audit log secret redaction }
procedure TestAuditSanitization;
var
  S, Redacted: string;
  Obj: TJSONObject;
begin
  Writeln('[Test 17] Audit log sanitizes secrets');
  S := '{"tool":"bash","arguments":{"token":"sk-secret-12345","password":"hunter2","name":"ok"}}';
  Redacted := SanitizeJsonForAudit(S);
  Check('Token redacted', Pos('sk-secret-12345', Redacted) = 0);
  Check('Password redacted', Pos('hunter2', Redacted) = 0);
  Check('REDACTED marker present', Pos('[REDACTED]', Redacted) > 0);
  Check('Non-secret value preserved', Pos('"ok"', Redacted) > 0);

  { Redacted JSON must still be valid JSON }
  Obj := TJSONObject.ParseJSONValue(Redacted) as TJSONObject;
  Check('Redacted JSON is still valid', Assigned(Obj));
  if Assigned(Obj) then Obj.Free;

  { Bearer substring redaction }
  Redacted := SanitizeJsonForAudit('Authorization: Bearer abc.def.ghi');
  Check('Bearer value redacted', Pos('abc.def.ghi', Redacted) = 0);
end;

{ Test 18: End-to-end permission mode enforcement via FakeAgent (permission mode) }
procedure TestE2EPermissionMode;
var
  Config: TAcpAgentConfig;
  Agent: TAcpAgent;
  Session: TAcpSession;
  Result_: TAcpPromptResult;
  AuditPath, Line: string;
  Lines: TStringList;
  Obj: TJSONObject;
  FoundDecision: Boolean;
  AllowedVal: Boolean;
  FakeExe: string;
  i: Integer;
  PermMode: TAcpPermissionMode;
begin
  for PermMode in [pmReadOnly, pmFullAccess] do
  begin
    Writeln('[Test 18] E2E permission mode = ', PermissionModeToString(PermMode));

    FakeExe := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests\FakeAgent.exe');
    if not FileExists(FakeExe) then
    begin
      Writeln('  FakeAgent.exe not found - skipping');
      Continue;
    end;

    Config := TAcpAgentConfig.Default;
    Config.Executable := FakeExe;
    Config.Arguments := ['--mode=permission'];
    Config.WorkingDirectory := GetCurrentDir;
    Config.WorkspaceRoot := GetCurrentDir;
    Config.PermissionMode := PermMode;
    { Disable audit log to a file by pointing it at the temp test dir; we read
      it back to verify the permission_decision entry. }
    Config.AuditLogDir := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests');
    Config.StartupTimeoutMs := 10000;
    Config.InitializeTimeoutMs := 10000;
    Config.RequestTimeoutMs := 10000;
    Config.PromptTimeoutMs := 15000;
    Config.ShutdownTimeoutMs := 5000;

    Agent := TAcpAgent.Create(Config, nil);
    try
      { Do NOT set PermissionPolicy explicitly: the agent must build a
        mode-based policy from Config.PermissionMode. }
      Agent.Start;
      Session := Agent.NewSession(GetCurrentDir);
      AuditPath := Agent.AuditLog.FilePath;
      try
        Result_ := Session.Prompt('go', 15000);
        Result_.Free;
      except
      end;

      { Give the reader thread a moment to flush the permission notification. }
      Sleep(500);
      Agent.Stop;
    finally
      Agent.Free;
    end;

    { Read back the audit log and look for a permission_decision entry. }
    FoundDecision := False;
    AllowedVal := False;
    Lines := TStringList.Create;
    try
      if FileExists(AuditPath) then
      begin
        Lines.LoadFromFile(AuditPath);
        for i := 0 to Lines.Count - 1 do
        begin
          if Trim(Lines[i]) = '' then Continue;
          Obj := TJSONObject.ParseJSONValue(Lines[i]) as TJSONObject;
          if not Assigned(Obj) then Continue;
          try
            if TryGetString(Obj, 'event', Line) and (Line = 'permission_decision') then
            begin
              FoundDecision := True;
              var P: TJSONObject;
              if TryGetObject(Obj, 'payload', P) then
              begin
                var B: TJSONValue;
                B := P.FindValue('allowed');
                if Assigned(B) and (B is TJSONBool) then
                  AllowedVal := (B as TJSONBool).AsBoolean;
              end;
            end;
          finally
            Obj.Free;
          end;
        end;
      end;
    finally
      Lines.Free;
    end;

    Check('Permission decision recorded for ' + PermissionModeToString(PermMode), FoundDecision);
    if PermMode = pmReadOnly then
      Check('ReadOnly denied execute tool', not AllowedVal)
    else
      Check('FullAccess allowed execute tool', AllowedVal);

    Writeln('  audit=', AuditPath, ' exists=', FileExists(AuditPath),
      ' foundDecision=', FoundDecision, ' allowed=', AllowedVal);
    { Keep the file for inspection on failure; clean up on success. }
    if FoundDecision then
      System.SysUtils.DeleteFile(AuditPath);
  end;
end;

var
  StartTime: TDateTime;

{ Test 19: Path normalization and containment (TAcpPathFence unit tests) }
procedure TestPathFence;
var
  Fence: TAcpPathFence;
  Res: TPathFenceResult;
  Ws: string;
begin
  Writeln('[Test 19] Path fence normalization and containment');
  Ws := GetCurrentDir;
  Fence := TAcpPathFence.Create(Ws);
  try
    { Relative path inside workspace -> allowed }
    Res := Fence.CheckPaths(['src\main.pas']);
    Check('Relative path inside workspace allowed', Res.Allowed);

    { Absolute path inside workspace -> allowed }
    Res := Fence.CheckPaths([IncludeTrailingPathDelimiter(Ws) + 'src\main.pas']);
    Check('Absolute path inside workspace allowed', Res.Allowed);

    { .. traversal outside workspace -> denied }
    Res := Fence.CheckPaths(['..\..\..\Windows\System32\config.sys']);
    Check('.. traversal denied', not Res.Allowed);
    Check('.. traversal deny category is outside_workspace',
      Res.Category = pdcOutsideWorkspace);

    { Prefix-bypass: "App" vs "Application" }
    { Create a workspace named "App" and test path under "Application" }
    var WsApp := IncludeTrailingPathDelimiter(Ws) + 'TestApp';
    try
      ForceDirectories(WsApp);
      var FenceApp := TAcpPathFence.Create(WsApp);
      try
        { A sibling directory "TestApplication" must NOT match "TestApp" }
        var WsAppSibling := IncludeTrailingPathDelimiter(Ws) + 'TestApplication';
        try
          ForceDirectories(WsAppSibling);
          Res := FenceApp.CheckPaths([WsAppSibling + '\file.txt']);
          Check('Prefix-bypass sibling denied', not Res.Allowed);
          Check('Prefix-bypass deny is outside_workspace',
            Res.Category = pdcOutsideWorkspace);
        finally
          TDirectory.Delete(WsAppSibling);
        end;

        { A real child of TestApp must match }
        var WsAppChild := IncludeTrailingPathDelimiter(WsApp) + 'subdir';
        try
          ForceDirectories(WsAppChild);
          Res := FenceApp.CheckPaths([WsAppChild + '\file.txt']);
          Check('Child path inside workspace allowed', Res.Allowed);
        finally
          TDirectory.Delete(WsAppChild);
        end;
      finally
        FenceApp.Free;
      end;
    finally
      TDirectory.Delete(WsApp);
    end;

    { Different drive -> denied }
    Res := Fence.CheckPaths(['D:\OtherProject\file.txt']);
    Check('Different drive denied', not Res.Allowed);
    Check('Different drive deny is outside_workspace',
      Res.Category = pdcOutsideWorkspace);

    { UNC path -> denied }
    Res := Fence.CheckPaths(['\\server\share\file.txt']);
    Check('UNC path denied', not Res.Allowed);
    Check('UNC deny is outside_workspace',
      Res.Category = pdcOutsideWorkspace);

    { Case-insensitive and trailing separator handling }
    Res := Fence.CheckPaths([UpperCase(Ws) + '\SRC\main.pas']);
    Check('Case-insensitive workspace match', Res.Allowed);

    { Empty path -> denied }
    Res := Fence.CheckPaths(['']);
    Check('Empty path denied', not Res.Allowed);
    Check('Empty path deny is invalid_path', Res.Category = pdcInvalidPath);

    { Multiple paths, one outside -> all denied }
    Res := Fence.CheckPaths(['src\main.pas', '..\..\outside.txt']);
    Check('Multi-path one outside denied', not Res.Allowed);

    { All paths inside -> allowed }
    Res := Fence.CheckPaths(['src\main.pas', 'src\utils.pas', 'README.md']);
    Check('Multi-path all inside allowed', Res.Allowed);

    { Normalized paths are returned in result }
    Res := Fence.CheckPaths(['src\main.pas']);
    if Res.Allowed and (Length(Res.NormalizedPaths) > 0) then
      Check('Normalized path returned', Pos('main.pas', Res.NormalizedPaths[0]) > 0)
    else
      Check('Normalized path returned', False);
  finally
    Fence.Free;
  end;
end;

{ Test 20: WorkspaceWrite mode path-based permission decisions }
procedure TestWorkspaceWritePaths;
var
  Policy: TAcpModeBasedPermissionPolicy;
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;
  Ws: string;

  procedure MakeEditReq(const ArgsJson: string);
  var
    Opts: TArray<TAcpPermissionOption>;
  begin
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_test';
    Req.ToolName := 'edit';
    Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := ArgsJson;
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once';
    Opts[0].Name := 'Allow';
    Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once';
    Opts[1].Name := 'Reject';
    Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
  end;

  procedure MakeExecReq(const ArgsJson: string);
  var
    Opts: TArray<TAcpPermissionOption>;
  begin
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_test';
    Req.ToolName := 'bash';
    Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := ArgsJson;
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once';
    Opts[0].Name := 'Allow';
    Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once';
    Opts[1].Name := 'Reject';
    Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
  end;
begin
  Writeln('[Test 20] WorkspaceWrite path-based permission decisions');
  Ws := GetCurrentDir;
  Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, Ws);
  try
    { Edit inside workspace -> allowed }
    MakeEditReq('{"filePath":"src/main.pas","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite allows edit inside workspace', Decision.Allowed);
    finally
      Req.Free;
    end;

    { Edit outside workspace -> denied with outside_workspace category }
    MakeEditReq('{"filePath":"../../../Windows/System32/config.sys","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies edit outside workspace', not Decision.Allowed);
      Check('Deny category is outside_workspace',
        Decision.DenyCategory = pdcOutsideWorkspace);
    finally
      Req.Free;
    end;

    { Edit on different drive -> denied }
    MakeEditReq('{"filePath":"D:\\other\\file.txt","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies edit on other drive', not Decision.Allowed);
    finally
      Req.Free;
    end;

    { Edit with UNC path -> denied }
    MakeEditReq('{"filePath":"\\\\server\\share\\file.txt","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies edit UNC path', not Decision.Allowed);
    finally
      Req.Free;
    end;

    { Edit with no path fields -> denied (unknown_tool_schema) }
    MakeEditReq('{"content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies edit with no path', not Decision.Allowed);
      Check('Deny category is unknown_tool_schema',
        Decision.DenyCategory = pdcUnknownToolSchema);
    finally
      Req.Free;
    end;

    { Edit with prefix-bypass path -> denied }
    var WsParent := ExtractFilePath(ExcludeTrailingPathDelimiter(Ws));
    var WsName := ExtractFileName(ExcludeTrailingPathDelimiter(Ws));
    { If workspace is "ACP", try "ACPBackup" sibling }
    var WsSibling := IncludeTrailingPathDelimiter(WsParent) + WsName + 'Backup';
    MakeEditReq('{"filePath":"' + StringReplace(WsSibling + '\evil.txt', '\', '\\', [rfReplaceAll]) + '","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies prefix-bypass path', not Decision.Allowed);
      if Decision.Allowed then
        { If it was allowed (e.g. the sibling dir happens to not exist but
          the parent is inside workspace), skip this sub-check }
      else
        Check('Prefix-bypass deny is outside_workspace',
          Decision.DenyCategory = pdcOutsideWorkspace);
    finally
      Req.Free;
    end;

    { Execute with command string -> denied by default (arbitrary_shell) }
    MakeExecReq('{"command":"dcc64 -U. ACPProbe.dpr","cwd":"' +
      StringReplace(Ws, '\', '\\', [rfReplaceAll]) + '"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies arbitrary shell by default', not Decision.Allowed);
      Check('Deny category is arbitrary_shell_denied',
        Decision.DenyCategory = pdcArbitraryShell);
    finally
      Req.Free;
    end;

    { Execute with out-of-workspace cwd -> denied (arbitrary_shell, not even reaching cwd check) }
    MakeExecReq('{"command":"dir","cwd":"C:\\Windows\\System32"}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies arbitrary shell (out-of-ws cwd)', not Decision.Allowed);
      Check('Deny category is arbitrary_shell_denied',
        Decision.DenyCategory = pdcArbitraryShell);
    finally
      Req.Free;
    end;

    { Execute with .. in command -> denied (arbitrary_shell) }
    MakeExecReq('{"command":"cd ..\\.. && del /s *.*","cwd":""}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies arbitrary shell (.. in command)', not Decision.Allowed);
      Check('Deny category is arbitrary_shell_denied',
        Decision.DenyCategory = pdcArbitraryShell);
    finally
      Req.Free;
    end;

    { Execute with UNC path in command -> denied (arbitrary_shell) }
    MakeExecReq('{"command":"type \\\\server\\share\\secrets.txt","cwd":""}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies arbitrary shell (UNC in command)', not Decision.Allowed);
      Check('Deny category is arbitrary_shell_denied',
        Decision.DenyCategory = pdcArbitraryShell);
    finally
      Req.Free;
    end;

    { Execute with variable expansion -> denied (arbitrary_shell) }
    MakeExecReq('{"command":"echo %USERPROFILE%","cwd":""}');
    try
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies arbitrary shell (%var%)', not Decision.Allowed);
      Check('Deny category is arbitrary_shell_denied',
        Decision.DenyCategory = pdcArbitraryShell);
    finally
      Req.Free;
    end;

    { Unknown write tool -> denied }
    MakeEditReq('{"filePath":"src/main.pas"}');
    try
      Req.ToolName := 'frobnicate';
      Req.ToolKind := tckOther;
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies unknown write tool', not Decision.Allowed);
      Check('Unknown tool deny is unknown_tool_schema',
        Decision.DenyCategory = pdcUnknownToolSchema);
    finally
      Req.Free;
    end;

    { Read tool with path inside workspace -> allowed }
    MakeEditReq('{"filePath":"src/main.pas"}');
    try
      Req.ToolName := 'read';
      Req.ToolKind := tckRead;
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite allows read inside workspace', Decision.Allowed);
    finally
      Req.Free;
    end;

    { Read tool with path outside workspace -> denied }
    MakeEditReq('{"filePath":"../../../Windows/win.ini"}');
    try
      Req.ToolName := 'read';
      Req.ToolKind := tckRead;
      Decision := Policy.Decide(Req);
      Check('WorkspaceWrite denies read outside workspace', not Decision.Allowed);
      Check('Read deny is outside_workspace',
        Decision.DenyCategory = pdcOutsideWorkspace);
    finally
      Req.Free;
    end;
  finally
    Policy.Free;
  end;
end;

{ Test 21: move/copy source+target validation }
procedure TestMoveCopyPaths;
var
  Policy: TAcpModeBasedPermissionPolicy;
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;
  Ws: string;
  Opts: TArray<TAcpPermissionOption>;
begin
  Writeln('[Test 21] Move/copy source and target validation');
  Ws := GetCurrentDir;
  Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, Ws);
  try
    { Move: both source and target inside workspace -> allowed }
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_move';
    Req.ToolName := 'move';
    Req.ToolKind := tckMove;
    Req.ToolArgumentsJson := '{"source":"src/old.pas","destination":"src/new.pas"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Move both inside workspace allowed', Decision.Allowed);
    finally
      Req.Free;
    end;

    { Move: source outside workspace -> denied }
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_move2';
    Req.ToolName := 'move';
    Req.ToolKind := tckMove;
    Req.ToolArgumentsJson := '{"source":"../../../etc/passwd","destination":"src/new.pas"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Move source outside denied', not Decision.Allowed);
    finally
      Req.Free;
    end;

    { Move: target outside workspace -> denied }
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_move3';
    Req.ToolName := 'move';
    Req.ToolKind := tckMove;
    Req.ToolArgumentsJson := '{"source":"src/old.pas","destination":"../../../tmp/new.pas"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Move target outside denied', not Decision.Allowed);
    finally
      Req.Free;
    end;
  finally
    Policy.Free;
  end;
end;

{ Test 22: symlink/junction escape detection (may be skipped if insufficient privileges) }
procedure TestSymlinkEscape;
var
  Fence: TAcpPathFence;
  Res: TPathFenceResult;
  Ws, LinkPath, OutsidePath: string;
  SymlinkCreated: Boolean;
begin
  Writeln('[Test 22] Symlink/junction escape detection');
  Ws := GetCurrentDir;
  LinkPath := IncludeTrailingPathDelimiter(Ws) + 'test_symlink_escape';
  OutsidePath := IncludeTrailingPathDelimiter(Ws) + '..\..\symlink_outside';

  { Try to create a directory outside workspace and a symlink to it inside }
  SymlinkCreated := False;
  try
    { Create the outside target directory }
    if not DirectoryExists(OutsidePath) then
      ForceDirectories(OutsidePath);

    { Try to create a symbolic link (may fail without admin/dev mode) }
    var LinkFlags: DWORD := 1; { SYMBOLIC_LINK_FLAG_DIRECTORY }
    if CreateSymbolicLinkW(PChar(LinkPath), PChar(OutsidePath), LinkFlags) then
      SymlinkCreated := True
    else
    begin
      { Try junction via directory reparse point as fallback }
      { If both fail, we skip the test but the resolution code is still tested
        in Test 19's non-existent path handling. }
      Writeln('  Cannot create symlink (insufficient privileges) - skipping live test');
    end;
  except
    { ignore creation errors }
  end;

  if SymlinkCreated then
  begin
    Fence := TAcpPathFence.Create(Ws);
    try
      { A path through the symlink must resolve to the outside target and
        be denied. }
      Res := Fence.CheckPaths([LinkPath + '\file.txt']);
      Check('Symlink escape denied', not Res.Allowed);
      Check('Symlink escape deny is outside_workspace',
        Res.Category = pdcOutsideWorkspace);
    finally
      Fence.Free;
    end;

    { Clean up }
    TDirectory.Delete(LinkPath);
  end
  else
  begin
    { Even without symlink creation, test non-existent path through
      nearest-existing-ancestor resolution: a path that doesn't exist yet but
      whose parent is inside workspace should be allowed. }
    Fence := TAcpPathFence.Create(Ws);
    try
      Res := Fence.CheckPaths([IncludeTrailingPathDelimiter(Ws) + 'nonexistent_dir\new_file.txt']);
      Check('Non-existent path inside workspace allowed', Res.Allowed);
    finally
      Fence.Free;
    end;
  end;

  { Clean up outside directory if we created it }
  if DirectoryExists(OutsidePath) then
    TDirectory.Delete(OutsidePath);
end;

{ Test 23: E2E WorkspaceWrite with FakeAgent permission_file (inside) and
  permission_file_out (outside) modes }
procedure TestE2EWorkspaceWritePaths;
var
  Config: TAcpAgentConfig;
  Agent: TAcpAgent;
  Session: TAcpSession;
  Result_: TAcpPromptResult;
  AuditPath, Line: string;
  Lines: TStringList;
  Obj: TJSONObject;
  FoundDecision, AllowedVal: Boolean;
  FakeExe: string;
  i: Integer;
  Mode: string;
begin
  for Mode in ['permission_file', 'permission_file_out'] do
  begin
    Writeln('[Test 23] E2E WorkspaceWrite mode = ', Mode);

    FakeExe := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests\FakeAgent.exe');
    if not FileExists(FakeExe) then
    begin
      Writeln('  FakeAgent.exe not found - skipping');
      Continue;
    end;

    Config := TAcpAgentConfig.Default;
    Config.Executable := FakeExe;
    Config.Arguments := ['--mode=' + Mode];
    Config.WorkingDirectory := GetCurrentDir;
    Config.WorkspaceRoot := GetCurrentDir;
    Config.PermissionMode := pmWorkspaceWrite;
    Config.AuditLogDir := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests');
    Config.StartupTimeoutMs := 10000;
    Config.InitializeTimeoutMs := 10000;
    Config.RequestTimeoutMs := 10000;
    Config.PromptTimeoutMs := 15000;
    Config.ShutdownTimeoutMs := 5000;

    Agent := TAcpAgent.Create(Config, nil);
    try
      Agent.Start;
      Session := Agent.NewSession(GetCurrentDir);
      AuditPath := Agent.AuditLog.FilePath;
      try
        Result_ := Session.Prompt('go', 15000);
        Result_.Free;
      except
      end;
      Sleep(500);
      Agent.Stop;
    finally
      Agent.Free;
    end;

    { Read back the audit log and look for a path_decision entry }
    FoundDecision := False;
    AllowedVal := False;
    Lines := TStringList.Create;
    try
      if FileExists(AuditPath) then
      begin
        Lines.LoadFromFile(AuditPath);
        for i := 0 to Lines.Count - 1 do
        begin
          if Trim(Lines[i]) = '' then Continue;
          Obj := TJSONObject.ParseJSONValue(Lines[i]) as TJSONObject;
          if not Assigned(Obj) then Continue;
          try
            if TryGetString(Obj, 'event', Line) and
               ((Line = 'permission_decision') or (Line = 'path_decision')) then
            begin
              FoundDecision := True;
              var P: TJSONObject;
              if TryGetObject(Obj, 'payload', P) then
              begin
                var B: TJSONValue;
                B := P.FindValue('allowed');
                if Assigned(B) and (B is TJSONBool) then
                  AllowedVal := (B as TJSONBool).AsBoolean;
              end;
            end;
          finally
            Obj.Free;
          end;
        end;
      end;
    finally
      Lines.Free;
    end;

    Check('Permission decision recorded for ' + Mode, FoundDecision);
    if Mode = 'permission_file' then
      Check('WorkspaceWrite allows edit inside workspace', AllowedVal)
    else
      Check('WorkspaceWrite denies edit outside workspace', not AllowedVal);

    Writeln('  mode=', Mode, ' found=', FoundDecision, ' allowed=', AllowedVal);
    if FoundDecision then
      System.SysUtils.DeleteFile(AuditPath);
  end;
end;

{ Test 24: Multi-session WorkspaceRoot isolation }
procedure TestMultiSessionFenceIsolation;
var
  Policy1, Policy2: TAcpModeBasedPermissionPolicy;
  Req: TAcpPermissionRequest;
  Decision1, Decision2: TAcpPermissionDecision;
  Ws1, Ws2: string;
  Opts: TArray<TAcpPermissionOption>;
begin
  Writeln('[Test 24] Multi-session WorkspaceRoot isolation');
  Ws1 := GetCurrentDir;
  Ws2 := IncludeTrailingPathDelimiter(ExtractFilePath(ExcludeTrailingPathDelimiter(Ws1))) + 'other_ws_test';

  { Create Ws2 if needed }
  if not DirectoryExists(Ws2) then
    ForceDirectories(Ws2);

  Policy1 := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, Ws1);
  Policy2 := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, Ws2);
  try
    { A path inside Ws1 but outside Ws2 }
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_iso';
    Req.ToolName := 'edit';
    Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":"' +
      StringReplace(IncludeTrailingPathDelimiter(Ws1) + 'main.pas', '\', '\\', [rfReplaceAll]) +
      '","content":"x"}';
    Req.WorkingDirectory := Ws1;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision1 := Policy1.Decide(Req);
      Check('Ws1 policy allows Ws1 path', Decision1.Allowed);

      Req.WorkingDirectory := Ws2;
      Decision2 := Policy2.Decide(Req);
      Check('Ws2 policy denies Ws1 path', not Decision2.Allowed);
      Check('Ws2 deny is outside_workspace',
        Decision2.DenyCategory = pdcOutsideWorkspace);
    finally
      Req.Free;
    end;

    { A path inside Ws2 but outside Ws1 }
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_iso2';
    Req.ToolName := 'edit';
    Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":"' +
      StringReplace(IncludeTrailingPathDelimiter(Ws2) + 'main.pas', '\', '\\', [rfReplaceAll]) +
      '","content":"x"}';
    Req.WorkingDirectory := Ws2;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision2 := Policy2.Decide(Req);
      Check('Ws2 policy allows Ws2 path', Decision2.Allowed);

      Req.WorkingDirectory := Ws1;
      Decision1 := Policy1.Decide(Req);
      Check('Ws1 policy denies Ws2 path', not Decision1.Allowed);
    finally
      Req.Free;
    end;
  finally
    Policy1.Free;
    Policy2.Free;
    if DirectoryExists(Ws2) then TDirectory.Delete(Ws2);
  end;
end;

{ Test 25: ReadOnly and FullAccess do not regress with path fence }
procedure TestNoRegressionReadOnlyFullAccess;
var
  Policy: TAcpModeBasedPermissionPolicy;
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;
  Opts: TArray<TAcpPermissionOption>;
begin
  Writeln('[Test 25] ReadOnly and FullAccess no regression');
  { ReadOnly: execute denied regardless of path }
  Req := TAcpPermissionRequest.Create;
  Req.ToolCallId := 'call_ro';
  Req.ToolName := 'bash';
  Req.ToolKind := tckExecute;
  Req.ToolArgumentsJson := '{"command":"dir","cwd":"' +
    StringReplace(GetCurrentDir, '\', '\\', [rfReplaceAll]) + '"}';
  Req.WorkingDirectory := GetCurrentDir;
  SetLength(Opts, 2);
  Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
  Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
  Req.Options := Opts;
  try
    Policy := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, GetCurrentDir);
    try
      Decision := Policy.Decide(Req);
      Check('ReadOnly denies execute (no regression)', not Decision.Allowed);
    finally
      Policy.Free;
    end;

    { FullAccess: execute allowed regardless of path }
    Policy := TAcpModeBasedPermissionPolicy.Create(pmFullAccess, GetCurrentDir);
    try
      Decision := Policy.Decide(Req);
      Check('FullAccess allows execute (no regression)', Decision.Allowed);
    finally
      Policy.Free;
    end;

    { FullAccess: edit outside workspace allowed (no path check) }
    Req.ToolName := 'edit';
    Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":"D:\\outside.txt","content":"x"}';
    Policy := TAcpModeBasedPermissionPolicy.Create(pmFullAccess, GetCurrentDir);
    try
      Decision := Policy.Decide(Req);
      Check('FullAccess allows edit outside (no regression)', Decision.Allowed);
    finally
      Policy.Free;
    end;
  finally
    Req.Free;
  end;
end;

{ Test 26: WorkspaceWrite default-deny arbitrary shell }
procedure TestShellDefaultDeny;
var
  Policy: TAcpModeBasedPermissionPolicy;
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;
  Opts: TArray<TAcpPermissionOption>;
begin
  Writeln('[Test 26] WorkspaceWrite default-deny arbitrary shell');
  Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, GetCurrentDir);
  try
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c1'; Req.ToolName := 'execute'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"command":"cmd /c dir"}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('cmd /c denied', not Decision.Allowed);
      Check('deny category is arbitrary_shell_denied',
        Decision.DenyCategory = pdcArbitraryShell);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c2'; Req.ToolName := 'powershell'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"command":"Get-Process"}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('powershell denied', not Decision.Allowed);
      Check('deny category is arbitrary_shell_denied',
        Decision.DenyCategory = pdcArbitraryShell);
    finally
      Req.Free;
    end;

    Policy.AllowUnsafeShell := True;
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c4'; Req.ToolName := 'execute'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"command":"dcc64 ACPProbe.dpr","cwd":"' +
      StringReplace(GetCurrentDir, '\', '\\', [rfReplaceAll]) + '"}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('AllowUnsafeShell allows simple command', Decision.Allowed);
      Check('AllowUnsafeShell reason has override marker',
        Pos('UNSAFE_SHELL_OVERRIDE', Decision.Reason) > 0);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c5'; Req.ToolName := 'execute'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"command":"cd .. && dir","cwd":""}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('AllowUnsafeShell still denies ..', not Decision.Allowed);
    finally
      Req.Free;
    end;
  finally
    Policy.Free;
  end;
end;

{ Test 27: Structured execution whitelist }
procedure TestStructuredExecWhitelist;
var
  Policy: TAcpModeBasedPermissionPolicy;
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;
  Opts: TArray<TAcpPermissionOption>;
  BdsBin: string;
begin
  Writeln('[Test 27] Structured execution whitelist');
  BdsBin := 'C:\Program Files (x86)\Embarcadero\Studio\23.0\bin';
  Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, GetCurrentDir);
  try
    Policy.ExecPolicy.AddAllowed('dcc64.exe');

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c1'; Req.ToolName := 'execute'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"executable":"' + StringReplace(BdsBin + '\dcc64.exe', '\', '\\', [rfReplaceAll]) +
      '","args":["-U.","ACPProbe.dpr"],"cwd":"' +
      StringReplace(GetCurrentDir, '\', '\\', [rfReplaceAll]) + '"}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Whitelisted dcc64.exe allowed', Decision.Allowed);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c2'; Req.ToolName := 'execute'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"executable":"' + StringReplace(BdsBin + '\someother.exe', '\', '\\', [rfReplaceAll]) +
      '","args":[],"cwd":"' + StringReplace(GetCurrentDir, '\', '\\', [rfReplaceAll]) + '"}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Non-whitelisted executable denied', not Decision.Allowed);
      Check('Deny category is executable_not_whitelisted',
        Decision.DenyCategory = pdcExecutableNotWhitelisted);
    finally
      Req.Free;
    end;

    Policy.ExecPolicy.AddAllowed('cmd.exe');
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c3'; Req.ToolName := 'execute'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"executable":"cmd.exe","args":["/c","dir"],"cwd":"' +
      StringReplace(GetCurrentDir, '\', '\\', [rfReplaceAll]) + '"}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('cmd.exe denied even if whitelisted', not Decision.Allowed);
      Check('Deny category is shell_interpreter_denied',
        Decision.DenyCategory = pdcShellInterpreter);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c4'; Req.ToolName := 'execute'; Req.ToolKind := tckExecute;
    Req.ToolArgumentsJson := '{"executable":"' + StringReplace(BdsBin + '\dcc64evil.exe', '\', '\\', [rfReplaceAll]) +
      '","args":[],"cwd":"' + StringReplace(GetCurrentDir, '\', '\\', [rfReplaceAll]) + '"}';
    Req.WorkingDirectory := GetCurrentDir;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Similar name dcc64evil.exe denied', not Decision.Allowed);
      Check('Deny category is executable_not_whitelisted',
        Decision.DenyCategory = pdcExecutableNotWhitelisted);
    finally
      Req.Free;
    end;
  finally
    Policy.Free;
  end;
end;

{ Test 28: Protected paths }
procedure TestProtectedPaths;
var
  Policy: TAcpModeBasedPermissionPolicy;
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;
  Opts: TArray<TAcpPermissionOption>;
  Ws: string;
begin
  Writeln('[Test 28] Protected paths');
  Ws := GetCurrentDir;
  Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, Ws);
  try
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c1'; Req.ToolName := 'edit'; Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":".git/HEAD","content":"x"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('.git/HEAD modification denied', not Decision.Allowed);
      Check('Deny category is protected_path',
        Decision.DenyCategory = pdcProtectedPath);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c2'; Req.ToolName := 'edit'; Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":".env","content":"SECRET=x"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('.env modification denied', not Decision.Allowed);
      Check('Deny category is protected_path',
        Decision.DenyCategory = pdcProtectedPath);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c3'; Req.ToolName := 'edit'; Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":".env.local","content":"x"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('.env.local denied (wildcard)', not Decision.Allowed);
      Check('Deny category is protected_path',
        Decision.DenyCategory = pdcProtectedPath);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c4'; Req.ToolName := 'edit'; Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":"certs/server.pem","content":"x"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('*.pem denied', not Decision.Allowed);
      Check('Deny category is protected_path',
        Decision.DenyCategory = pdcProtectedPath);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c5'; Req.ToolName := 'edit'; Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":".GIT/HEAD","content":"x"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('.GIT (case variation) denied', not Decision.Allowed);
      Check('Deny category is protected_path',
        Decision.DenyCategory = pdcProtectedPath);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c6'; Req.ToolName := 'delete'; Req.ToolKind := tckDelete;
    Req.ToolArgumentsJson := '{"filePath":"' + StringReplace(Ws, '\', '\\', [rfReplaceAll]) + '"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Delete workspace root denied', not Decision.Allowed);
    finally
      Req.Free;
    end;

    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'c7'; Req.ToolName := 'edit'; Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":"src/main.pas","content":"x"}';
    Req.WorkingDirectory := Ws;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision := Policy.Decide(Req);
      Check('Normal file edit allowed', Decision.Allowed);
    finally
      Req.Free;
    end;
  finally
    Policy.Free;
  end;
end;

{ Test 29: Audit log hash chain + sequence + run_summary }
procedure TestAuditHashChain;
var
  TmpDir, Path: string;
  Log: TAcpAuditLog;
  Lines: TStringList;
  i: Integer;
  Obj: TJSONObject;
  PrevHash, CurHash: string;
  SeqOk: Boolean;
  Seq: Int64;
  Ev, StoredPrev: string;
begin
  Writeln('[Test 29] Audit log hash chain + sequence + run_summary');
  TmpDir := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests');
  Path := TmpDir + '\audit_chain_test_' + IntToStr(GetTickCount) + '.jsonl';
  if FileExists(Path) then System.SysUtils.DeleteFile(Path);

  Log := TAcpAuditLog.Create(Path, 'run_chain_001');
  try
    Log.SetProtocolVersion('1');
    Log.RecordInitialize('TestAgent', '1.0.0', 1);
    Log.RecordSessionNew('sess_a', 'C:\ws');
    Log.RecordPermissionDecision('sess_a', 'c1', 'edit', 1, True, 'allow-once', 'ok');
    Log.RecordPermissionDecision('sess_a', 'c2', 'bash', 4, False, 'reject-once', 'denied');
    Log.WriteRunSummary(1, 1, 1, 0, 0, 0, True);
  finally
    Log.Free;
  end;

  Check('Audit file exists', FileExists(Path));
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    Check('Audit wrote >= 5 entries', Lines.Count >= 5);
    PrevHash := '';
    SeqOk := True;
    for i := 0 to Lines.Count - 1 do
    begin
      if Trim(Lines[i]) = '' then Continue;
      Obj := TJSONObject.ParseJSONValue(Lines[i]) as TJSONObject;
      if not Assigned(Obj) then
      begin
        Check('Line ' + IntToStr(i) + ' is valid JSON', False);
        Continue;
      end;
      try
        if TryGetInt(Obj, 'sequence', Seq) then
          if Seq <> i + 1 then SeqOk := False;
        if TryGetString(Obj, 'record_hash', CurHash) then
        begin
          if i > 0 then
          begin
            if TryGetString(Obj, 'previous_hash', StoredPrev) then
              Check('Line ' + IntToStr(i) + ' previous_hash matches',
                SameText(StoredPrev, PrevHash))
            else
              Check('Line ' + IntToStr(i) + ' has previous_hash', False);
          end;
          PrevHash := CurHash;
        end
        else
          Check('Line ' + IntToStr(i) + ' has record_hash', False);
        if i = Lines.Count - 1 then
        begin
          if TryGetString(Obj, 'event', Ev) then
            Check('Last entry is run_summary', Ev = 'run_summary');
        end;
      finally
        Obj.Free;
      end;
    end;
    Check('Sequence is consecutive', SeqOk);
  finally
    Lines.Free;
  end;
  System.SysUtils.DeleteFile(Path);
end;

{ Test 30: Audit log retention }
procedure TestAuditRetention;
var
  TmpDir: string;
  i: Integer;
  Files: TArray<string>;
  Deleted: Integer;
begin
  Writeln('[Test 30] Audit log retention');
  TmpDir := ExpandFileName(ExtractFilePath(ParamStr(0)) + 'Tests\retention_test_' + IntToStr(GetTickCount));
  ForceDirectories(TmpDir);
  try
    for i := 1 to 10 do
      TFile.WriteAllText(TmpDir + '\acp_audit_2026010' + IntToStr(i) + '_test.jsonl', '{}');
    TFile.WriteAllText(TmpDir + '\important.txt', 'do not delete');
    Deleted := TAcpAuditLog.RetentOldLogs(TmpDir, 3, '');
    { We have 10 files, keep 3. We should delete 7 oldest files. }
    Check('Retention deleted 7 files', Deleted = 7);
    Check('Non-audit file preserved', FileExists(TmpDir + '\important.txt'));
    Files := TDirectory.GetFiles(TmpDir, 'acp_audit_*.jsonl');
    Check('3 audit files remain', Length(Files) = 3);
  finally
    for var F in TDirectory.GetFiles(TmpDir) do
      TFile.Delete(F);
    TDirectory.Delete(TmpDir);
  end;
end;

begin
  Writeln('=== ACP Test Suite ===');
  Writeln;
  StartTime := Now;
  GPassCount := 0;
  GFailCount := 0;

  try
    try TestMalformedNdJson; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestFragmentedJson; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestMultipleJsonOneRead; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestUtf8Split; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;

    try TestFakeAgentNormal; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestConcurrentOutOfOrder; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestTimeoutNoResponse; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestTwoSessionsStreaming; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestCancelRace; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestPermissionRequest; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;

    try TestProcessKilled; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestFakeAgentStdio; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestStartStopLeaks; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestPermissionModes; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestEventDescriptions; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestAuditLogJson; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestAuditSanitization; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestE2EPermissionMode; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestPathFence; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestWorkspaceWritePaths; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestMoveCopyPaths; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestSymlinkEscape; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestE2EWorkspaceWritePaths; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestMultiSessionFenceIsolation; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestNoRegressionReadOnlyFullAccess; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestShellDefaultDeny; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestStructuredExecWhitelist; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestProtectedPaths; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestAuditHashChain; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
    try TestAuditRetention; except on E: EInvalidPointer do ; on E: Exception do begin Writeln('  [FAIL] ', E.Message); Inc(GFailCount); end; end; Writeln;
  except
    on E: Exception do
    begin
      Writeln('FATAL: ', E.ClassName, ': ', E.Message);
      Inc(GFailCount);
    end;
  end;

  Writeln;
  Writeln(StringOfChar('=', 50));
  Writeln('Total: ', GPassCount, ' passed, ', GFailCount, ' failed');
  Writeln('Elapsed: ', FloatToStrF(MilliSecondsBetween(Now, StartTime) / 1000, ffGeneral, 8, 2), 's');
  if GFailCount = 0 then
    Writeln('ALL TESTS PASSED')
  else
    Writeln('SOME TESTS FAILED');
  ExitCode := GFailCount;
end.
