unit Acp.Tests.Legacy;

{ The original AcpTestSuite tests, registered with Acp.TestFramework.

  Test ids T01..T30 keep the historical "[Test N]" numbering. Changes against
  the former single-program suite:
    - the line-level memory transport is owned only through an IAcpTransport
      reference; the object pointer next to it is non-owning and is never
      freed by hand;
    - worker threads are joined before the peer is freed;
    - fixed Sleep() synchronisation is replaced by WaitUntil where the test
      waits for something observable;
    - a missing FakeAgent.exe is reported as SKIP, never as PASS;
    - tests that need a real agent / paid model are in the real-agent suite;
    - files are written to the per-test temporary directory instead of the
      repository. }

interface

implementation

uses
  System.SysUtils,
  System.Classes,
  System.SyncObjs,
  System.JSON,
  System.Generics.Collections,
  System.DateUtils,
  System.IOUtils,
  Winapi.Windows,
  Winapi.TlHelp32,
  Acp.Types,
  Acp.Errors,
  Acp.JsonUtils,
  Acp.Logging,
  Acp.Transport,
  Acp.StdioTransport,
  Acp.NDJsonBuffer,
  Acp.Process,
  Acp.JsonRpc,
  Acp.Events,
  Acp.Protocol,
  Acp.Session,
  Acp.Permissions,
  Acp.AuditLog,
  Acp.PathFence,
  Acp.MemoryTransport,
  Acp.TestFramework,
  Acp.TestLogger;

const
  { CreateSymbolicLinkW flags (winbase.h). Declared here so the test does not
    depend on the RTL version declaring them. }
  ACP_SYMBOLIC_LINK_FLAG_DIRECTORY = $1;
  ACP_SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE = $2;

{ ---------------------------------------------------------------------------
  Helpers
  --------------------------------------------------------------------------- }

{ Creates a memory transport. The returned interface reference owns the
  object; the returned object pointer is a non-owning alias used for the test
  helper methods (EnqueueResponse, GetWrittenLines, ...). Never Free it. }
function NewMemoryTransport(out Owner: IAcpTransport): TAcpMemoryTransport;
begin
  Result := TAcpMemoryTransport.Create;
  Owner := Result;
end;

{ Stops the peer, fails its pending requests so that worker threads blocked in
  SendRequest return, joins the workers and frees the peer. If a worker does
  not finish in time the peer is deliberately not freed (the worker could
  still touch it) and False is returned. Peer is nil afterwards. }
function ShutdownPeer(var Peer: TAcpJsonRpcPeer; const Workers: array of TThread;
  JoinTimeoutMs: Cardinal = 15000): Boolean;
var
  i: Integer;
begin
  Result := True;
  if Assigned(Peer) then
  begin
    Peer.Stop;
    Peer.FailAllPending('test teardown');
  end;
  for i := Low(Workers) to High(Workers) do
  begin
    if not Assigned(Workers[i]) then
      Continue;
    if not Workers[i].Started then
    begin
      Workers[i].Free;
      Continue;
    end;
    if WaitForSingleObject(Workers[i].Handle, JoinTimeoutMs) = WAIT_OBJECT_0 then
      Workers[i].Free
    else
    begin
      Workers[i].FreeOnTerminate := True;
      Result := False;
    end;
  end;
  if Result then
    FreeAndNil(Peer)
  else
    Peer := nil;
end;

function WrittenLineCount(Transport: TAcpMemoryTransport): Integer;
begin
  Result := Length(Transport.GetWrittenLines);
end;

function AnyWrittenLineContains(Transport: TAcpMemoryTransport; const Needle: string): Boolean;
var
  Lines: TArray<UTF8String>;
  i: Integer;
begin
  Result := False;
  Lines := Transport.GetWrittenLines;
  for i := 0 to High(Lines) do
    { Delphi writes '/' as '\/' in JSON; compare the unescaped text. }
    if Pos(Needle, StringReplace(string(Lines[i]), '\/', '/', [rfReplaceAll])) > 0 then
      Exit(True);
end;

function FindFakeAgentExe: string;
begin
  Result := TestExeDir + 'FakeAgent.exe';
  if FileExists(Result) then
    Exit;
  Result := TestExeDir + 'Tests\FakeAgent.exe';
  if FileExists(Result) then
    Exit;
  Result := '';
end;

function RequireFakeAgentExe: string;
begin
  Result := FindFakeAgentExe;
  if Result = '' then
    Skip('FakeAgent.exe not built (looked in ' + TestExeDir + ' and ' +
      TestExeDir + 'Tests\); build it with compile_tests.bat');
end;

function FindOnPath(const BaseName: string): string;
const
  Exts: array[0..3] of string = ('.exe', '.cmd', '.bat', '.com');
var
  PathList: TStringList;
  Dir, Candidate: string;
  i, e: Integer;
begin
  Result := '';
  PathList := TStringList.Create;
  try
    PathList.StrictDelimiter := True;
    PathList.Delimiter := ';';
    PathList.DelimitedText := System.SysUtils.GetEnvironmentVariable('PATH');
    for i := 0 to PathList.Count - 1 do
    begin
      Dir := Trim(PathList[i]);
      if Dir = '' then
        Continue;
      for e := Low(Exts) to High(Exts) do
      begin
        Candidate := IncludeTrailingPathDelimiter(Dir) + BaseName + Exts[e];
        if FileExists(Candidate) then
          Exit(Candidate);
      end;
    end;
  finally
    PathList.Free;
  end;
end;

function JsonPathEscape(const S: string): string;
begin
  Result := StringReplace(S, '\', '\\', [rfReplaceAll]);
end;

{ ---------------------------------------------------------------------------
  T05 - T08: TNDJsonBuffer
  --------------------------------------------------------------------------- }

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
  { Written as code points so the source file encoding does not matter. }
  ChineseText := #$4F60#$597D#$4E16#$754C'ACP'#$8FDE#$63A5#$6B63#$5E38;
  Buffer := TNDJsonBuffer.Create;
  try
    FullJson := '{"text":"' + ChineseText + '"}';
    UTF8Bytes := TEncoding.UTF8.GetBytes(FullJson + #10);

    { Split inside the first multi-byte sequence. }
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
    Check(SplitPoint > 0, 'test data contains a multi-byte UTF-8 sequence');

    SetLength(Chunk, SplitPoint);
    Move(UTF8Bytes[0], Chunk[0], SplitPoint);
    Buffer.Append(Chunk);
    Check(not Buffer.TryExtract(Line), 'No line from partial UTF-8');

    SetLength(Chunk, Length(UTF8Bytes) - SplitPoint);
    Move(UTF8Bytes[SplitPoint], Chunk[0], Length(Chunk));
    Buffer.Append(Chunk);

    Check(Buffer.TryExtract(Line) and (Line = FullJson), 'Extract split UTF-8 line');

    Parsed := ParseJsonLenient(Line);
    Check(Assigned(Parsed), 'split UTF-8 line parses as JSON');
    try
      Check(TryGetString(Parsed, 'text', Decoded) and (Decoded = ChineseText),
        'UTF-8 Chinese preserved');
    finally
      Parsed.Free;
    end;
  finally
    Buffer.Free;
  end;
end;

{ ---------------------------------------------------------------------------
  T01, T02, T04, T09, T10, T11: JSON-RPC peer over the memory transport

  Every peer in this unit is created with a recording logger
  (Acp.TestLogger): an exception the peer swallows on its reader or writer
  thread is only logged, and an unexpected llError line fails the running
  test.
  --------------------------------------------------------------------------- }

{ Test 1: initialize and session/new round trip. (Historically named "Fake
  Agent - normal flow"; the responses are scripted, no FakeAgent.exe.) }
procedure TestFakeAgentNormal;
var
  TransportRef: IAcpTransport;
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  InitResult, NSResult: TJSONObject;
  InitThread, NSThread: TThread;
  Pv: Int64;
  SId: string;
  Joined: Boolean;
begin
  Writeln('[Test 1] Fake Agent - normal flow');
  InitResult := nil;
  NSResult := nil;
  InitThread := nil;
  NSThread := nil;
  Transport := NewMemoryTransport(TransportRef);
  Peer := TAcpJsonRpcPeer.Create(TransportRef, NewTestLogRecorder);
  try
    Transport.Start;
    Peer.Start;

    InitThread := TThread.CreateAnonymousThread(
      procedure
      var
        Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('protocolVersion', TJSONNumber.Create(1));
        Params.AddPair('clientCapabilities', TJSONObject.Create);
        try
          InitResult := Peer.SendRequest('initialize', Params, 5000);
        except
          InitResult := nil;
        end;
      end);
    InitThread.FreeOnTerminate := False;
    InitThread.Start;

    Check(WaitUntil(
      function: Boolean
      begin
        Result := WrittenLineCount(Transport) = 1;
      end, 5000), 'Initialize request sent');

    Transport.EnqueueResponse(
      '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,' +
      '"agentCapabilities":{"loadSession":true,' +
      '"sessionCapabilities":{"close":{},"list":{}}},' +
      '"agentInfo":{"name":"FakeAgent","version":"1.0.0-test"}}}');

    Check(WaitForSingleObject(InitThread.Handle, 10000) = WAIT_OBJECT_0,
      'initialize call returned');
    Check(Assigned(InitResult), 'Initialize result received');
    Pv := 0;
    Check(TryGetInt(InitResult, 'protocolVersion', Pv), 'Initialize result has protocolVersion');
    CheckEquals(1, Pv, 'Initialize protocol version');

    NSThread := TThread.CreateAnonymousThread(
      procedure
      var
        Params: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('cwd', 'C:\test');
        Params.AddPair('mcpServers', TJSONArray.Create);
        try
          NSResult := Peer.SendRequest('session/new', Params, 5000);
        except
          NSResult := nil;
        end;
      end);
    NSThread.FreeOnTerminate := False;
    NSThread.Start;

    Check(WaitUntil(
      function: Boolean
      begin
        Result := WrittenLineCount(Transport) = 2;
      end, 5000), 'session/new request sent');
    Transport.EnqueueResponse('{"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess_fake_123"}}');

    Check(WaitForSingleObject(NSThread.Handle, 10000) = WAIT_OBJECT_0,
      'session/new call returned');
    Check(Assigned(NSResult), 'Session/new result received');
    Check(TryGetString(NSResult, 'sessionId', SId), 'Session/new result has sessionId');
    CheckEquals('sess_fake_123', SId, 'Session/new session id');
  finally
    Joined := ShutdownPeer(Peer, [InitThread, NSThread]);
    if Joined then
    begin
      InitResult.Free;
      NSResult.Free;
    end;
  end;
  Check(Joined, 'worker threads finished and peer released');
end;

{ Test 2: Concurrent requests, out-of-order response }
procedure TestConcurrentOutOfOrder;
const
  NumRequests = 50;
var
  TransportRef: IAcpTransport;
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  Results: array of TJSONObject;
  Workers: TList<TThread>;
  Written: TArray<UTF8String>;
  ReqJson: TJSONObject;
  IdVal: TJSONValue;
  ReqId, Echo: Int64;
  Received, NextIdx, i: Integer;
  Echoes: TDictionary<Int64, Boolean>;
  Th: TThread;
  Joined, AllReceived: Boolean;
begin
  Writeln('[Test 2] 50 concurrent requests, out-of-order response');
  SetLength(Results, NumRequests);
  for i := 0 to NumRequests - 1 do
    Results[i] := nil;
  Received := 0;
  NextIdx := 0;
  Joined := False;
  Workers := TList<TThread>.Create;
  try
    Transport := NewMemoryTransport(TransportRef);
    Peer := TAcpJsonRpcPeer.Create(TransportRef, NewTestLogRecorder);
    try
      Transport.Start;
      Peer.Start;

      for i := 0 to NumRequests - 1 do
      begin
        Th := TThread.CreateAnonymousThread(
          procedure
          var
            Params, Resp: TJSONObject;
            MyIdx: Integer;
          begin
            MyIdx := TInterlocked.Increment(NextIdx) - 1;
            Params := TJSONObject.Create;
            Params.AddPair('n', TJSONNumber.Create(MyIdx));
            try
              Resp := Peer.SendRequest('test', Params, 60000);
              Results[MyIdx] := Resp;
              TInterlocked.Increment(Received);
            except
              on E: Exception do
                Check(False, 'request ' + IntToStr(MyIdx) + ' failed: ' +
                  E.ClassName + ': ' + E.Message);
            end;
          end);
        Th.FreeOnTerminate := False;
        Workers.Add(Th);
        Th.Start;
      end;

      Check(WaitUntil(
        function: Boolean
        begin
          Result := WrittenLineCount(Transport) = NumRequests;
        end, 10000), 'All 50 requests sent');
      Written := Transport.GetWrittenLines;
      CheckEquals(NumRequests, Length(Written), 'number of requests written');

      { Respond in REVERSE order (out-of-order) }
      for i := Length(Written) - 1 downto 0 do
      begin
        ReqJson := ParseJsonLenient(string(Written[i]));
        Check(Assigned(ReqJson), 'request ' + IntToStr(i) + ' is JSON');
        try
          IdVal := ReqJson.FindValue('id');
          Check(Assigned(IdVal) and (IdVal is TJSONNumber),
            'request ' + IntToStr(i) + ' has a numeric id');
          ReqId := TJSONNumber(IdVal).AsInt64;
          Transport.EnqueueResponse(
            '{"jsonrpc":"2.0","id":' + IntToStr(ReqId) +
            ',"result":{"echo":' + IntToStr(ReqId) + '}}');
        finally
          ReqJson.Free;
        end;
      end;

      AllReceived := WaitUntil(
        function: Boolean
        begin
          Result := TInterlocked.CompareExchange(Received, 0, 0) = NumRequests;
        end, 15000);
      Check(AllReceived, 'All 50 responses received (out-of-order), got ' +
        IntToStr(TInterlocked.CompareExchange(Received, 0, 0)));

      { Every caller got a distinct response. }
      Echoes := TDictionary<Int64, Boolean>.Create;
      try
        for i := 0 to NumRequests - 1 do
        begin
          Check(Assigned(Results[i]), 'result ' + IntToStr(i) + ' assigned');
          Check(TryGetInt(Results[i], 'echo', Echo), 'result ' + IntToStr(i) + ' has echo');
          Check(not Echoes.ContainsKey(Echo), 'response ' + IntToStr(Echo) + ' delivered once');
          Echoes.Add(Echo, True);
        end;
      finally
        Echoes.Free;
      end;
    finally
      Joined := ShutdownPeer(Peer, Workers.ToArray);
      if Joined then
        for i := 0 to NumRequests - 1 do
        begin
          Results[i].Free;
          Results[i] := nil;
        end;
    end;
    Check(Joined, 'worker threads finished and peer released');
  finally
    Workers.Free;
  end;
end;

{ Test 4: timeout when no response }
procedure TestTimeoutNoResponse;
var
  TransportRef: IAcpTransport;
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  StartTick: UInt64;
  ElapsedMs: Int64;
  Raised: Boolean;
begin
  Writeln('[Test 4] Timeout when no response');
  Transport := NewMemoryTransport(TransportRef);
  Peer := TAcpJsonRpcPeer.Create(TransportRef, NewTestLogRecorder);
  try
    Transport.Start;
    Peer.Start;
    Raised := False;
    ElapsedMs := 0;
    StartTick := GetTickCount64;
    try
      Peer.SendRequest('no_response', TJSONObject.Create, 2000).Free;
    except
      on E: EAcpTimeoutError do
      begin
        Raised := True;
        ElapsedMs := Int64(GetTickCount64 - StartTick);
      end;
    end;
    Check(Raised, 'Timeout raised (EAcpTimeoutError)');
    Check((ElapsedMs >= 1500) and (ElapsedMs <= 5000),
      'Timeout approx correct (' + IntToStr(ElapsedMs) + ' ms)');
  finally
    Peer.Stop;
    Peer.Free;
  end;
end;

{ Test 10: cancel and prompt completion }
procedure TestCancelRace;
var
  TransportRef: IAcpTransport;
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  PromptThread: TThread;
  Completed: Boolean;
  Joined: Boolean;
begin
  Writeln('[Test 10] Cancel and prompt completion race');
  PromptThread := nil;
  Completed := False;
  Transport := NewMemoryTransport(TransportRef);
  Peer := TAcpJsonRpcPeer.Create(TransportRef, NewTestLogRecorder);
  try
    Transport.Start;
    Peer.Start;

    PromptThread := TThread.CreateAnonymousThread(
      procedure
      var
        Params, Resp: TJSONObject;
      begin
        Params := TJSONObject.Create;
        Params.AddPair('sessionId', 'sess_test');
        Params.AddPair('prompt', TJSONArray.Create);
        try
          Resp := Peer.SendRequest('session/prompt', Params, 10000);
          Completed := True;
          Resp.Free;
        except
          Completed := False;
        end;
      end);
    PromptThread.FreeOnTerminate := False;
    PromptThread.Start;

    Check(WaitUntil(
      function: Boolean
      begin
        Result := WrittenLineCount(Transport) = 1;
      end, 5000), 'Prompt request sent');

    Transport.EnqueueResponse('{"jsonrpc":"2.0","id":1,"result":{"stopReason":"cancelled"}}');
    Peer.SendNotification('session/cancel',
      TJSONObject.Create.AddPair('sessionId', 'sess_test'));

    Check(WaitForSingleObject(PromptThread.Handle, 15000) = WAIT_OBJECT_0,
      'Prompt call returned');
    Check(Completed, 'Prompt completed during cancel');
    Check(WaitUntil(
      function: Boolean
      begin
        Result := AnyWrittenLineContains(Transport, 'session/cancel');
      end, 5000), 'session/cancel notification written');
  finally
    Joined := ShutdownPeer(Peer, [PromptThread]);
  end;
  Check(Joined, 'worker thread finished and peer released');
end;

{ Test 11: Agent->Client request through the peer (test-registered handler) }
procedure TestPermissionRequest;
var
  TransportRef: IAcpTransport;
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  PermissionReceived: Boolean;
  Written: TArray<UTF8String>;
  i: Integer;
  FoundResponse: Boolean;
  S: string;
begin
  Writeln('[Test 11] Permission Agent->Client request');
  PermissionReceived := False;
  Transport := NewMemoryTransport(TransportRef);
  Peer := TAcpJsonRpcPeer.Create(TransportRef, NewTestLogRecorder);
  try
    Transport.Start;
    Peer.Start;
    Peer.RegisterRequestHandler('session/request_permission',
      procedure(const Id: TAcpRpcId; const Params: TJSONObject; out Result: TJSONObject)
      var
        Outcome: TJSONObject;
      begin
        PermissionReceived := True;
        Result := TJSONObject.Create;
        Outcome := TJSONObject.Create;
        Outcome.AddPair('outcome', 'selected');
        Outcome.AddPair('optionId', 'allow-once');
        Result.AddPair('outcome', Outcome);
      end);

    Transport.EnqueueResponse(
      '{"jsonrpc":"2.0","id":500,"method":"session/request_permission",' +
      '"params":{"sessionId":"sess_test","toolCall":{"toolCallId":"call_001"},' +
      '"options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},' +
      '{"optionId":"reject-once","name":"Reject","kind":"reject_once"}]}}');

    Check(WaitUntil(
      function: Boolean
      begin
        Result := AnyWrittenLineContains(Transport, '"id":500');
      end, 5000), 'Permission response sent');
    Check(PermissionReceived, 'Permission request received');

    Written := Transport.GetWrittenLines;
    FoundResponse := False;
    for i := 0 to High(Written) do
    begin
      S := string(Written[i]);
      if Pos('"id":500', S) > 0 then
      begin
        FoundResponse := True;
        Check(Pos('allow-once', S) > 0, 'Response has allow-once');
        Break;
      end;
    end;
    Check(FoundResponse, 'Permission response found');
  finally
    Peer.Stop;
    Peer.Free;
  end;
end;

{ Test 9: Two sessions streaming simultaneously }
procedure TestTwoSessionsStreaming;
var
  TransportRef: IAcpTransport;
  Transport: TAcpMemoryTransport;
  Peer: TAcpJsonRpcPeer;
  S1Events, S2Events: Integer;
  Lock: TCriticalSection;
  T1, T2: TThread;
  Joined: Boolean;
begin
  Writeln('[Test 9] Two sessions streaming simultaneously');
  S1Events := 0;
  S2Events := 0;
  T1 := nil;
  T2 := nil;
  Joined := False;
  Lock := TCriticalSection.Create;
  try
    Transport := NewMemoryTransport(TransportRef);
    Peer := TAcpJsonRpcPeer.Create(TransportRef, NewTestLogRecorder);
    try
      Transport.Start;
      Peer.Start;
      Peer.RegisterNotificationHandler('session/update',
        procedure(const Params: TJSONObject)
        var
          SId: string;
        begin
          TryGetString(Params, 'sessionId', SId);
          Lock.Enter;
          try
            if SId = 'sess_1' then
              Inc(S1Events)
            else if SId = 'sess_2' then
              Inc(S2Events);
          finally
            Lock.Leave;
          end;
        end);

      T1 := TThread.CreateAnonymousThread(
        procedure
        var
          Params, R: TJSONObject;
        begin
          Params := TJSONObject.Create;
          Params.AddPair('sessionId', 'sess_1');
          Params.AddPair('prompt', TJSONArray.Create);
          try
            R := Peer.SendRequest('session/prompt', Params, 10000);
            R.Free;
          except
            on E: Exception do
              Check(False, 'session 1 prompt failed: ' + E.ClassName + ': ' + E.Message);
          end;
        end);
      T1.FreeOnTerminate := False;
      T1.Start;

      T2 := TThread.CreateAnonymousThread(
        procedure
        var
          Params, R: TJSONObject;
        begin
          Params := TJSONObject.Create;
          Params.AddPair('sessionId', 'sess_2');
          Params.AddPair('prompt', TJSONArray.Create);
          try
            R := Peer.SendRequest('session/prompt', Params, 10000);
            R.Free;
          except
            on E: Exception do
              Check(False, 'session 2 prompt failed: ' + E.ClassName + ': ' + E.Message);
          end;
        end);
      T2.FreeOnTerminate := False;
      T2.Start;

      Check(WaitUntil(
        function: Boolean
        begin
          Result := WrittenLineCount(Transport) = 2;
        end, 5000), 'both prompt requests sent');

      Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"msg1"}}}}');
      Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_2","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"msg1"}}}}');
      Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_1","update":{"sessionUpdate":"usage_update","used":10,"size":100}}}');
      Transport.EnqueueResponse('{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_2","update":{"sessionUpdate":"usage_update","used":10,"size":100}}}');

      Transport.EnqueueResponse('{"jsonrpc":"2.0","id":1,"result":{"stopReason":"end_turn"}}');
      Transport.EnqueueResponse('{"jsonrpc":"2.0","id":2,"result":{"stopReason":"end_turn"}}');

      Check(WaitForSingleObject(T1.Handle, 15000) = WAIT_OBJECT_0, 'session 1 prompt returned');
      Check(WaitForSingleObject(T2.Handle, 15000) = WAIT_OBJECT_0, 'session 2 prompt returned');

      Lock.Enter;
      try
        CheckEquals(2, S1Events, 'Session 1 received 2 events');
        CheckEquals(2, S2Events, 'Session 2 received 2 events');
      finally
        Lock.Leave;
      end;
    finally
      Joined := ShutdownPeer(Peer, [T1, T2]);
    end;
    Check(Joined, 'worker threads finished and peer released');
  finally
    { The notification handler uses Lock; only free it once the peer (and
      with it the reader thread) is gone. }
    if Joined then
      Lock.Free;
  end;
end;

{ ---------------------------------------------------------------------------
  T03, T12, T13: real processes
  --------------------------------------------------------------------------- }

{ Test 3: Process killed during prompt. Needs a real "opencode acp" and sends
  a prompt to its configured (possibly paid) model: real-agent suite only. }
procedure TestProcessKilled;
var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  InitParams, NSParams, InitResp, NSResp: TJSONObject;
  Disconnected: Boolean;
  PromptThread: TThread;
  PromptFailed: Boolean;
  PromptFinished: Boolean;
  SessionId: string;
  Joined: Boolean;
begin
  Writeln('[Test 3] Process killed during prompt (real OpenCode)');
  if FindOnPath('opencode') = '' then
    Skip('opencode not found on PATH; this real-agent test needs "opencode acp" and a configured model');

  Config := TAcpProcessConfig.Default;
  Config.Executable := 'opencode';
  Config.Arguments := ['acp'];
  Config.WorkingDirectory := GetCurrentDir;
  Config.StartupTimeoutMs := 30000;
  Config.ShutdownTimeoutMs := 1000;

  Disconnected := False;
  PromptFailed := False;
  Peer := nil;
  PromptThread := nil;
  Joined := False;
  Proc := TAcpProcess.Create(Config, nil);
  try
    try
      Proc.Start;
      Transport := Proc.GetTransport;

      Peer := TAcpJsonRpcPeer.Create(Transport, NewTestLogRecorder);
      Peer.OnDisconnected :=
        procedure
        begin
          Disconnected := True;
        end;
      Peer.Start;

      InitParams := TJSONObject.Create;
      InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
      InitParams.AddPair('clientCapabilities', TJSONObject.Create);
      InitResp := Peer.SendRequest('initialize', InitParams, 10000);
      InitResp.Free;

      NSParams := TJSONObject.Create;
      NSParams.AddPair('cwd', GetCurrentDir);
      NSParams.AddPair('mcpServers', TJSONArray.Create);
      NSResp := Peer.SendRequest('session/new', NSParams, 10000);
      try
        SessionId := RequireString(NSResp, 'sessionId');
      finally
        NSResp.Free;
      end;

      PromptThread := TThread.CreateAnonymousThread(
        procedure
        var
          Params, R: TJSONObject;
        begin
          Params := TJSONObject.Create;
          Params.AddPair('sessionId', SessionId);
          Params.AddPair('prompt', TJSONArray.Create(
            TJSONObject.Create.AddPair('type', 'text').AddPair('text',
              'Write a complete 10000 word essay about the entire history of computing from ancient times to modern day. ' +
              'Include detailed sections on each era. This will take a very long time.')));
          try
            R := Peer.SendRequest('session/prompt', Params, 60000);
            R.Free;
          except
            PromptFailed := True;
          end;
        end);
      PromptThread.FreeOnTerminate := False;
      PromptThread.Start;

      { Give the agent time to start working on the prompt. }
      Sleep(5000);
      Writeln('  Killing OpenCode process...');
      Check(Proc.ProcessHandle <> 0, 'agent process handle available');
      TerminateProcess(Proc.ProcessHandle, 1);

      PromptFinished := WaitForSingleObject(PromptThread.Handle, 17000) = WAIT_OBJECT_0;
      Check(PromptFinished, 'Prompt returned after kill (no hang)');
      Check(PromptFailed, 'Prompt failed after kill');
      Check(WaitUntil(
        function: Boolean
        begin
          Result := Disconnected;
        end, 5000), 'Disconnect detected');
    finally
      Joined := ShutdownPeer(Peer, [PromptThread]);
      Transport := nil;
    end;
  finally
    Proc.Stop(1000);
    Proc.Free;
  end;
  Check(Joined, 'worker thread finished and peer released');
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

{ Test 12: 100x start/stop of FakeAgent.exe, check handle / thread leaks and
  that every child process started by this test has exited. }
procedure TestStartStopLeaks;
const
  Iterations = 100;
var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  i: Integer;
  InitialHandles, FinalHandles, H: DWORD;
  InitialThreads, FinalThreads: Integer;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  InitParams, Resp: TJSONObject;
  ChildHandle: THandle;
  InitOk, ChildExited, ChildStillRunning, ChildNotTracked: Integer;
  LastInitError, FakeExe: string;
  T0: UInt64;
begin
  Writeln('[Test 12] 100x start/stop, check Handle/Thread/Process leaks');
  FakeExe := RequireFakeAgentExe;

  Config := TAcpProcessConfig.Default;
  Config.Executable := FakeExe;
  Config.Arguments := [];
  Config.WorkingDirectory := TestTempDir;
  Config.StartupTimeoutMs := 10000;
  Config.ShutdownTimeoutMs := 3000;

  InitOk := 0;
  ChildExited := 0;
  ChildStillRunning := 0;
  ChildNotTracked := 0;
  LastInitError := '';

  InitialHandles := 0;
  GetProcessHandleCount(GetCurrentProcess, InitialHandles);
  InitialThreads := CountCurrentProcessThreads;

  for i := 1 to Iterations do
  begin
    T0 := GetTickCount64;
    ChildHandle := 0;
    Peer := nil;
    Proc := TAcpProcess.Create(Config, nil);
    try
      Proc.Start;
      { Keep our own handle to the child so we can check, after Stop/Free,
        that this particular process has exited (not just count by name). }
      if not DuplicateHandle(GetCurrentProcess, Proc.ProcessHandle,
        GetCurrentProcess, @ChildHandle, SYNCHRONIZE, False, 0) then
        ChildHandle := 0;
      Transport := Proc.GetTransport;
      Peer := TAcpJsonRpcPeer.Create(Transport, NewTestLogRecorder);
      Peer.Start;
      InitParams := TJSONObject.Create;
      InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
      InitParams.AddPair('clientCapabilities', TJSONObject.Create);
      try
        Resp := Peer.SendRequest('initialize', InitParams, 10000);
        Resp.Free;
        Inc(InitOk);
      except
        on E: EAcpError do
          LastInitError := E.ClassName + ': ' + E.Message;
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
        Int64(GetTickCount64 - T0), 'ms');
    end;
  end;

  FinalHandles := 0;
  GetProcessHandleCount(GetCurrentProcess, FinalHandles);
  FinalThreads := CountCurrentProcessThreads;

  Writeln('  Initial handles: ', InitialHandles);
  Writeln('  Final handles: ', FinalHandles);
  Writeln('  Growth: ', Int64(FinalHandles) - Int64(InitialHandles));
  Writeln('  Threads: ', InitialThreads, ' -> ', FinalThreads);
  Writeln('  Child processes exited: ', ChildExited, ', still running: ',
    ChildStillRunning, ', not tracked: ', ChildNotTracked);

  CheckEquals(Iterations, InitOk, 'every initialize succeeded (last error: ' + LastInitError + ')');
  CheckEquals(0, ChildNotTracked, 'every child process handle could be tracked');
  CheckEquals(Iterations, ChildExited, 'every FakeAgent process started by this test has exited');
  Check(FinalHandles <= InitialHandles + 50, 'Handle growth bounded (< 50), grew by ' +
    IntToStr(Int64(FinalHandles) - Int64(InitialHandles)));
  Check(FinalThreads <= InitialThreads + 5, 'Thread growth bounded (< 5), grew by ' +
    IntToStr(FinalThreads - InitialThreads));
end;

{ Test 13: FakeAgent.exe end-to-end stdio }
procedure TestFakeAgentStdio;
var
  Config: TAcpProcessConfig;
  Proc: TAcpProcess;
  Transport: IAcpTransport;
  Peer: TAcpJsonRpcPeer;
  InitParams, NSParams, PromptParams: TJSONObject;
  InitResult, NSResult, PromptResult, AgentInfo: TJSONObject;
  AgentText: string;
  UpdateCount: Integer;
  SessionId, AName, SrStr: string;
  FakeExe: string;
  Pv: Int64;
begin
  Writeln('[Test 13] FakeAgent.exe end-to-end stdio');
  FakeExe := RequireFakeAgentExe;
  Writeln('  Using: ', FakeExe);

  Config := TAcpProcessConfig.Default;
  Config.Executable := FakeExe;
  Config.Arguments := [];
  Config.WorkingDirectory := TestTempDir;
  Config.StartupTimeoutMs := 10000;
  Config.ShutdownTimeoutMs := 5000;

  UpdateCount := 0;
  AgentText := '';
  Peer := nil;
  Proc := TAcpProcess.Create(Config, nil);
  try
    Proc.Start;
    Check(Proc.IsRunning, 'FakeAgent process started');

    Transport := Proc.GetTransport;
    Peer := TAcpJsonRpcPeer.Create(Transport, NewTestLogRecorder);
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
    Peer.Start;

    { Initialize }
    InitParams := TJSONObject.Create;
    InitParams.AddPair('protocolVersion', TJSONNumber.Create(1));
    InitParams.AddPair('clientCapabilities', TJSONObject.Create);
    InitResult := Peer.SendRequest('initialize', InitParams, 10000);
    try
      Pv := 0;
      Check(TryGetInt(InitResult, 'protocolVersion', Pv), 'initialize result has protocolVersion');
      CheckEquals(1, Pv, 'FakeAgent initialize protocol version');
      Check(TryGetObject(InitResult, 'agentInfo', AgentInfo), 'initialize result has agentInfo');
      Check(TryGetString(AgentInfo, 'name', AName), 'agentInfo has name');
      CheckEquals('FakeAgent', AName, 'FakeAgent name');
    finally
      InitResult.Free;
    end;

    { session/new }
    NSParams := TJSONObject.Create;
    NSParams.AddPair('cwd', TestTempDir);
    NSParams.AddPair('mcpServers', TJSONArray.Create);
    NSResult := Peer.SendRequest('session/new', NSParams, 10000);
    try
      SessionId := RequireString(NSResult, 'sessionId');
      Check(SessionId <> '', 'FakeAgent session/new returned a sessionId');
    finally
      NSResult.Free;
    end;

    { session/prompt }
    PromptParams := TJSONObject.Create;
    PromptParams.AddPair('sessionId', SessionId);
    PromptParams.AddPair('prompt', TJSONArray.Create(
      TJSONObject.Create.AddPair('type', 'text').AddPair('text', 'Reply exactly: ACP connection OK')));
    PromptResult := Peer.SendRequest('session/prompt', PromptParams, 15000);
    try
      Check(TryGetString(PromptResult, 'stopReason', SrStr), 'prompt result has stopReason');
      CheckEquals('end_turn', SrStr, 'FakeAgent prompt completed');
      { session/update notifications are dispatched on the reader thread
        before the prompt response, so they are all counted by now. }
      Check(UpdateCount > 0, 'FakeAgent streaming received');
      Check(Pos('ACP connection OK', AgentText) > 0, 'FakeAgent agent text');
    finally
      PromptResult.Free;
    end;
  finally
    if Assigned(Peer) then
    begin
      Peer.Stop;
      Peer.Free;
    end;
    Transport := nil;
    Proc.Stop(3000);
    Proc.Free;
  end;
end;

{ ---------------------------------------------------------------------------
  T15, T16: events and audit log
  --------------------------------------------------------------------------- }

{ Test 15: Event description helpers (known + unknown events) }
procedure TestEventDescriptions;
var
  Update: TJSONObject;
  Event: TAcpEvent;
  Parsed: Boolean;
  Desc: string;
begin
  Writeln('[Test 15] Event description helpers (known + unknown)');
  CheckEquals('agent_message_chunk', AcpEventKindToString(aekAgentMessageChunk), 'agent_message_chunk name');
  CheckEquals('tool_call', AcpEventKindToString(aekToolCall), 'tool_call name');
  CheckEquals('usage_update', AcpEventKindToString(aekUsageUpdate), 'usage_update name');

  { Known event -> descriptive summary }
  Update := TJSONObject.ParseJSONValue(
    '{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"hello"}}') as TJSONObject;
  Check(Assigned(Update), 'known event fixture parses');
  try
    Event := nil;
    Parsed := ParseSessionUpdate(Update, Event);
    try
      Check(Parsed and Assigned(Event), 'Known event parsed');
      Check(Pos('agent_message_chunk', DescribeAcpEvent(Event)) > 0, 'Known event described');
    finally
      Event.Free;
    end;
  finally
    Update.Free;
  end;

  { Unknown event -> name + raw payload preserved }
  Update := TJSONObject.ParseJSONValue(
    '{"sessionUpdate":"some_future_event","custom":42,"data":"xyz"}') as TJSONObject;
  Check(Assigned(Update), 'unknown event fixture parses');
  try
    Event := nil;
    Parsed := ParseSessionUpdate(Update, Event);
    try
      Check(Parsed and Assigned(Event), 'Unknown event parsed');
      Desc := DescribeAcpEvent(Event);
      Check(Pos('unknown_event', Desc) > 0, 'Unknown event keeps kind name');
      Check(Pos('some_future_event', Desc) > 0, 'Unknown event keeps raw payload');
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
  Path: string;
  Log: TAcpAuditLog;
  Lines: TStringList;
  i: Integer;
  Obj: TJSONObject;
  RunIdSeen: string;
begin
  Writeln('[Test 16] Audit log JSONL is parseable line-by-line');
  Path := TestTempDir + '\audit_test.jsonl';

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

  Check(FileExists(Path), 'Audit file exists');
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    Check(Lines.Count >= 8, 'Audit wrote >= 8 entries');
    RunIdSeen := '';
    for i := 0 to Lines.Count - 1 do
    begin
      if Trim(Lines[i]) = '' then Continue;
      Obj := TJSONObject.ParseJSONValue(Lines[i]) as TJSONObject;
      Check(Assigned(Obj), 'Line ' + IntToStr(i) + ' is valid JSON');
      try
        Check(TryGetString(Obj, 'run_id', RunIdSeen), 'Line ' + IntToStr(i) + ' has run_id');
        Check(RunIdSeen = 'run_test_001', 'Line ' + IntToStr(i) + ' run_id matches');
        Check(Obj.FindValue('event') <> nil, 'Line ' + IntToStr(i) + ' has event field');
      finally
        Obj.Free;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

{ ---------------------------------------------------------------------------
  T18, T23: end-to-end through TAcpAgent and FakeAgent.exe
  --------------------------------------------------------------------------- }

{ Runs FakeAgent.exe with the given arguments through TAcpAgent, sends one
  prompt and returns the path of the audit log written for the run. }
function RunFakeAgentPrompt(const FakeExe: string; const Args: array of string;
  PermMode: TAcpPermissionMode; const AuditDir: string): string;
var
  Config: TAcpAgentConfig;
  Agent: TAcpAgent;
  Session: TAcpSession;
  Result_: TAcpPromptResult;
  Ws: string;
  i: Integer;
  Logger: ITestLogRecorder;
begin
  Ws := TestTempDir;
  Check(ForceDirectories(AuditDir), 'audit directory created');
  Config := TAcpAgentConfig.Default;
  Config.Executable := FakeExe;
  SetLength(Config.Arguments, Length(Args));
  for i := 0 to High(Args) do
    Config.Arguments[i] := Args[i];
  Config.WorkingDirectory := Ws;
  Config.WorkspaceRoot := Ws;
  Config.PermissionMode := PermMode;
  Config.AuditLogDir := AuditDir;
  Config.StartupTimeoutMs := 10000;
  Config.InitializeTimeoutMs := 10000;
  Config.RequestTimeoutMs := 10000;
  Config.PromptTimeoutMs := 15000;
  Config.ShutdownTimeoutMs := 5000;

  { Errors caught on the agent's threads are only visible through the
    logger; an unexpected one fails the running test. }
  Logger := NewTestLogRecorder;
  Agent := TAcpAgent.Create(Config, Logger);
  try
    { Do NOT set PermissionPolicy explicitly: the agent must build a
      mode-based policy from Config.PermissionMode. }
    Agent.Start;
    Session := Agent.NewSession(Ws);
    Result := Agent.AuditLog.FilePath;
    try
      Result_ := Session.Prompt('go', 15000);
      Result_.Free;
    except
      { The verdict of these tests comes from the audit log; a failed prompt
        is reported for diagnosis only. }
      on E: EAcpError do
        Writeln('  prompt raised ', E.ClassName, ': ', E.Message);
    end;

    { Give the reader thread a moment to flush the permission notification. }
    Sleep(500);
    Agent.Stop;
  finally
    Agent.Free;
  end;
  Logger.CheckNoUnexpectedErrors('agent error log');
end;

{ Scans an audit log for the last decision entry with one of the given event
  names. Returns True if one was found; Allowed receives its "allowed" flag. }
function FindAuditDecision(const AuditPath: string; const EventNames: array of string;
  out Allowed: Boolean): Boolean;
var
  Lines: TStringList;
  Obj, P: TJSONObject;
  B: TJSONValue;
  i, k: Integer;
  Ev: string;
begin
  Result := False;
  Allowed := False;
  if not FileExists(AuditPath) then
    Exit;
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(AuditPath);
    for i := 0 to Lines.Count - 1 do
    begin
      if Trim(Lines[i]) = '' then Continue;
      Obj := TJSONObject.ParseJSONValue(Lines[i]) as TJSONObject;
      if not Assigned(Obj) then Continue;
      try
        if TryGetString(Obj, 'event', Ev) then
          for k := Low(EventNames) to High(EventNames) do
            if Ev = EventNames[k] then
            begin
              Result := True;
              if TryGetObject(Obj, 'payload', P) then
              begin
                B := P.FindValue('allowed');
                if Assigned(B) and (B is TJSONBool) then
                  Allowed := TJSONBool(B).AsBoolean;
              end;
            end;
      finally
        Obj.Free;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

{ Test 18: End-to-end permission mode enforcement via FakeAgent (permission mode) }
procedure TestE2EPermissionMode;
const
  Modes: array[0..1] of TAcpPermissionMode = (pmReadOnly, pmFullAccess);
var
  FakeExe, AuditPath: string;
  FoundDecision, AllowedVal: Boolean;
  PermMode: TAcpPermissionMode;
  m: Integer;
begin
  FakeExe := RequireFakeAgentExe;
  for m := Low(Modes) to High(Modes) do
  begin
    PermMode := Modes[m];
    Writeln('[Test 18] E2E permission mode = ', PermissionModeToString(PermMode));
    AuditPath := RunFakeAgentPrompt(FakeExe, ['--mode=permission'], PermMode,
      TestTempDir + '\audit_' + PermissionModeToString(PermMode));
    FoundDecision := FindAuditDecision(AuditPath, ['permission_decision'], AllowedVal);
    Writeln('  audit=', AuditPath, ' exists=', FileExists(AuditPath),
      ' foundDecision=', FoundDecision, ' allowed=', AllowedVal);

    Check(FoundDecision, 'Permission decision recorded for ' + PermissionModeToString(PermMode));
    if PermMode = pmReadOnly then
      Check(not AllowedVal, 'ReadOnly denied execute tool')
    else
      Check(AllowedVal, 'FullAccess allowed execute tool');
  end;
end;

{ Test 23: E2E WorkspaceWrite with FakeAgent permission_file (inside) and
  permission_file_out (outside) modes }
procedure TestE2EWorkspaceWritePaths;
const
  Modes: array[0..1] of string = ('permission_file', 'permission_file_out');
var
  FakeExe, AuditPath, Mode: string;
  FoundDecision, AllowedVal: Boolean;
  m: Integer;
begin
  FakeExe := RequireFakeAgentExe;
  for m := Low(Modes) to High(Modes) do
  begin
    Mode := Modes[m];
    Writeln('[Test 23] E2E WorkspaceWrite mode = ', Mode);
    AuditPath := RunFakeAgentPrompt(FakeExe, ['--mode=' + Mode], pmWorkspaceWrite,
      TestTempDir + '\audit_' + Mode);
    FoundDecision := FindAuditDecision(AuditPath,
      ['permission_decision', 'path_decision'], AllowedVal);
    Writeln('  mode=', Mode, ' found=', FoundDecision, ' allowed=', AllowedVal);

    Check(FoundDecision, 'Permission decision recorded for ' + Mode);
    if Mode = 'permission_file' then
      Check(AllowedVal, 'WorkspaceWrite allows edit inside workspace')
    else
      Check(not AllowedVal, 'WorkspaceWrite denies edit outside workspace');
  end;
end;

{ Test 14: Permission modes - ReadOnly / WorkspaceWrite / FullAccess }
procedure TestPermissionModes;
var
  Req: TAcpPermissionRequest;
  Decision: TAcpPermissionDecision;
  Policy: IAcpPermissionPolicy;
  NoRejectOpts: TArray<TAcpPermissionOption>;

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
    Policy := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(Decision.Allowed, 'ReadOnly allows read');
    Check(Decision.OptionId = 'allow-once', 'ReadOnly allow has optionId');
    Check(Decision.Reason <> '', 'ReadOnly allow has reason');

    MakeReq(tckExecute);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(not Decision.Allowed, 'ReadOnly denies execute');
    Check(Decision.OptionId = 'reject-once', 'ReadOnly deny has reject optionId');
    Check(Pos('ReadOnly', Decision.Reason) > 0, 'ReadOnly deny reason mentions ReadOnly');

    MakeReq(tckEdit);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(not Decision.Allowed, 'ReadOnly denies edit');

    { WorkspaceWrite: now uses path fence. A bare edit with no path args is
      denied (unknown_tool_schema). A read tool is still allowed. fetch denied. }
    MakeReq(tckEdit);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(not Decision.Allowed, 'WorkspaceWrite denies edit with no path args');
    Check(Decision.DenyCategory <> pdcNone, 'WorkspaceWrite deny has deny category');

    { WorkspaceWrite allows read even with no path args }
    MakeReq(tckRead);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(Decision.Allowed, 'WorkspaceWrite allows read with no path args');

    { WorkspaceWrite denies execute with no command }
    MakeReq(tckExecute);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(not Decision.Allowed, 'WorkspaceWrite denies execute with no command');

    { WorkspaceWrite denies fetch (network egress) }
    MakeReq(tckFetch);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(not Decision.Allowed, 'WorkspaceWrite denies fetch');

    { FullAccess: everything allowed }
    MakeReq(tckExecute);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmFullAccess, '');
    Decision := Policy.Decide(Req);
    Check(Decision.Allowed, 'FullAccess allows execute');

    MakeReq(tckFetch);
    Policy := TAcpModeBasedPermissionPolicy.Create(pmFullAccess, '');
    Decision := Policy.Decide(Req);
    Check(Decision.Allowed, 'FullAccess allows fetch');

    { Legacy auto-allow still works (backwards compat) }
    MakeReq(tckExecute);
    Policy := TAcpAutoAllowPolicy.Create;
    Decision := Policy.Decide(Req);
    Check(Decision.Allowed, 'Legacy auto-allow allows execute');

    { ReadOnly cancels when no reject option is offered }
    MakeReq(tckExecute);
    SetLength(NoRejectOpts, 1);
    NoRejectOpts[0].OptionId := 'allow-once';
    NoRejectOpts[0].Name := 'Allow';
    NoRejectOpts[0].Kind := pokAllowOnce;
    Req.Options := NoRejectOpts;
    Policy := TAcpModeBasedPermissionPolicy.Create(pmReadOnly, 'C:\ws');
    Decision := Policy.Decide(Req);
    Check(Decision.Outcome = poCancelled, 'ReadOnly cancels when no reject option offered');
    Check(Decision.Reason <> '', 'ReadOnly cancel reason explains');
  finally
    Policy := nil;
    Req.Free;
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
    Check(Buffer.TryExtract(Line) and (Line = '{"jsonrpc":"2.0","id":1}'), 'Valid line');

    Buffer.Append(TEncoding.UTF8.GetBytes('this is not json{{{'#10));
    Check(Buffer.TryExtract(Line) and (Line = 'this is not json{{{'), 'Malformed line returns string');

    Buffer.Append(TEncoding.UTF8.GetBytes(#10));
    Check(Buffer.TryExtract(Line) and (Line = ''), 'Empty line');

    Buffer.Append(TEncoding.UTF8.GetBytes('{"incomplete"'));
    Check(not Buffer.TryExtract(Line), 'No line from partial');

    Buffer.Append(TEncoding.UTF8.GetBytes(':"yes"}'#10));
    Check(Buffer.TryExtract(Line) and (Line = '{"incomplete":"yes"}'), 'Complete partial');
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
        Check(not Buffer.TryExtract(Line), 'No premature line at byte ' + IntToStr(i));
    end;
    Check(Buffer.TryExtract(Line) and (Line = FullJson), 'Extract fragmented line');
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
    Check(Buffer.TryExtract(Line) and (Line = '{"id":1}'), 'Extract msg 1');
    Check(Buffer.TryExtract(Line) and (Line = '{"id":2}'), 'Extract msg 2');
    Check(Buffer.TryExtract(Line) and (Line = '{"id":3}'), 'Extract msg 3');
    Check(not Buffer.TryExtract(Line), 'No more lines');
  finally
    Buffer.Free;
  end;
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
  Check(Pos('sk-secret-12345', Redacted) = 0, 'Token redacted');
  Check(Pos('hunter2', Redacted) = 0, 'Password redacted');
  Check(Pos('[REDACTED]', Redacted) > 0, 'REDACTED marker present');
  Check(Pos('"ok"', Redacted) > 0, 'Non-secret value preserved');

  { Redacted JSON must still be valid JSON }
  Obj := TJSONObject.ParseJSONValue(Redacted) as TJSONObject;
  Check(Assigned(Obj), 'Redacted JSON is still valid');
  if Assigned(Obj) then Obj.Free;

  { Bearer substring redaction }
  Redacted := SanitizeJsonForAudit('Authorization: Bearer abc.def.ghi');
  Check(Pos('abc.def.ghi', Redacted) = 0, 'Bearer value redacted');
end;

{ Test 19: Path normalization and containment (TAcpPathFence unit tests) }
procedure TestPathFence;
var
  Fence, FenceApp: TAcpPathFence;
  Res: TPathFenceResult;
  Ws, WsApp, WsAppSibling, WsAppChild: string;
begin
  Writeln('[Test 19] Path fence normalization and containment');
  Ws := GetCurrentDir;
  Fence := TAcpPathFence.Create(Ws);
  try
    { Relative path inside workspace -> allowed }
    Res := Fence.CheckPaths(['src\main.pas']);
    Check(Res.Allowed, 'Relative path inside workspace allowed');

    { Absolute path inside workspace -> allowed }
    Res := Fence.CheckPaths([IncludeTrailingPathDelimiter(Ws) + 'src\main.pas']);
    Check(Res.Allowed, 'Absolute path inside workspace allowed');

    { .. traversal outside workspace -> denied }
    Res := Fence.CheckPaths(['..\..\..\Windows\System32\config.sys']);
    Check(not Res.Allowed, '.. traversal denied');
    Check(Res.Category = pdcOutsideWorkspace,
      '.. traversal deny category is outside_workspace');

    { Prefix-bypass: "App" vs "Application" }
    { Create a workspace named "App" and test path under "Application" }
    WsApp := IncludeTrailingPathDelimiter(Ws) + 'TestApp';
    try
      ForceDirectories(WsApp);
      FenceApp := TAcpPathFence.Create(WsApp);
      try
        { A sibling directory "TestApplication" must NOT match "TestApp" }
        WsAppSibling := IncludeTrailingPathDelimiter(Ws) + 'TestApplication';
        try
          ForceDirectories(WsAppSibling);
          Res := FenceApp.CheckPaths([WsAppSibling + '\file.txt']);
          Check(not Res.Allowed, 'Prefix-bypass sibling denied');
          Check(Res.Category = pdcOutsideWorkspace,
            'Prefix-bypass deny is outside_workspace');
        finally
          TDirectory.Delete(WsAppSibling);
        end;

        { A real child of TestApp must match }
        WsAppChild := IncludeTrailingPathDelimiter(WsApp) + 'subdir';
        try
          ForceDirectories(WsAppChild);
          Res := FenceApp.CheckPaths([WsAppChild + '\file.txt']);
          Check(Res.Allowed, 'Child path inside workspace allowed');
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
    Check(not Res.Allowed, 'Different drive denied');
    Check(Res.Category = pdcOutsideWorkspace,
      'Different drive deny is outside_workspace');

    { UNC path -> denied }
    Res := Fence.CheckPaths(['\\server\share\file.txt']);
    Check(not Res.Allowed, 'UNC path denied');
    Check(Res.Category = pdcOutsideWorkspace,
      'UNC deny is outside_workspace');

    { Case-insensitive and trailing separator handling }
    Res := Fence.CheckPaths([UpperCase(Ws) + '\SRC\main.pas']);
    Check(Res.Allowed, 'Case-insensitive workspace match');

    { Empty path -> denied }
    Res := Fence.CheckPaths(['']);
    Check(not Res.Allowed, 'Empty path denied');
    Check(Res.Category = pdcInvalidPath, 'Empty path deny is invalid_path');

    { Multiple paths, one outside -> all denied }
    Res := Fence.CheckPaths(['src\main.pas', '..\..\outside.txt']);
    Check(not Res.Allowed, 'Multi-path one outside denied');

    { All paths inside -> allowed }
    Res := Fence.CheckPaths(['src\main.pas', 'src\utils.pas', 'README.md']);
    Check(Res.Allowed, 'Multi-path all inside allowed');

    { Normalized paths are returned in result }
    Res := Fence.CheckPaths(['src\main.pas']);
    if Res.Allowed and (Length(Res.NormalizedPaths) > 0) then
      Check(Pos('main.pas', Res.NormalizedPaths[0]) > 0, 'Normalized path returned')
    else
      Check(False, 'Normalized path returned');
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
  Ws, WsParent, WsName, WsSibling: string;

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
      Check(Decision.Allowed, 'WorkspaceWrite allows edit inside workspace');
    finally
      Req.Free;
    end;

    { Edit outside workspace -> denied with outside_workspace category }
    MakeEditReq('{"filePath":"../../../Windows/System32/config.sys","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies edit outside workspace');
      Check(Decision.DenyCategory = pdcOutsideWorkspace,
        'Deny category is outside_workspace');
    finally
      Req.Free;
    end;

    { Edit on different drive -> denied }
    MakeEditReq('{"filePath":"D:\\other\\file.txt","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies edit on other drive');
    finally
      Req.Free;
    end;

    { Edit with UNC path -> denied }
    MakeEditReq('{"filePath":"\\\\server\\share\\file.txt","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies edit UNC path');
    finally
      Req.Free;
    end;

    { Edit with no path fields -> denied (unknown_tool_schema) }
    MakeEditReq('{"content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies edit with no path');
      Check(Decision.DenyCategory = pdcUnknownToolSchema,
        'Deny category is unknown_tool_schema');
    finally
      Req.Free;
    end;

    { Edit with prefix-bypass path -> denied }
    WsParent := ExtractFilePath(ExcludeTrailingPathDelimiter(Ws));
    WsName := ExtractFileName(ExcludeTrailingPathDelimiter(Ws));
    { If workspace is "ACP", try "ACPBackup" sibling }
    WsSibling := IncludeTrailingPathDelimiter(WsParent) + WsName + 'Backup';
    MakeEditReq('{"filePath":"' + StringReplace(WsSibling + '\evil.txt', '\', '\\', [rfReplaceAll]) + '","content":"x"}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies prefix-bypass path');
      if Decision.Allowed then
        { If it was allowed (e.g. the sibling dir happens to not exist but
          the parent is inside workspace), skip this sub-check }
      else
        Check(Decision.DenyCategory = pdcOutsideWorkspace,
          'Prefix-bypass deny is outside_workspace');
    finally
      Req.Free;
    end;

    { Execute with command string -> denied by default (arbitrary_shell) }
    MakeExecReq('{"command":"dcc64 -U. ACPProbe.dpr","cwd":"' +
      StringReplace(Ws, '\', '\\', [rfReplaceAll]) + '"}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies arbitrary shell by default');
      Check(Decision.DenyCategory = pdcArbitraryShell,
        'Deny category is arbitrary_shell_denied');
    finally
      Req.Free;
    end;

    { Execute with out-of-workspace cwd -> denied (arbitrary_shell, not even reaching cwd check) }
    MakeExecReq('{"command":"dir","cwd":"C:\\Windows\\System32"}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies arbitrary shell (out-of-ws cwd)');
      Check(Decision.DenyCategory = pdcArbitraryShell,
        'Deny category is arbitrary_shell_denied');
    finally
      Req.Free;
    end;

    { Execute with .. in command -> denied (arbitrary_shell) }
    MakeExecReq('{"command":"cd ..\\.. && del /s *.*","cwd":""}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies arbitrary shell (.. in command)');
      Check(Decision.DenyCategory = pdcArbitraryShell,
        'Deny category is arbitrary_shell_denied');
    finally
      Req.Free;
    end;

    { Execute with UNC path in command -> denied (arbitrary_shell) }
    MakeExecReq('{"command":"type \\\\server\\share\\secrets.txt","cwd":""}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies arbitrary shell (UNC in command)');
      Check(Decision.DenyCategory = pdcArbitraryShell,
        'Deny category is arbitrary_shell_denied');
    finally
      Req.Free;
    end;

    { Execute with variable expansion -> denied (arbitrary_shell) }
    MakeExecReq('{"command":"echo %USERPROFILE%","cwd":""}');
    try
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies arbitrary shell (%var%)');
      Check(Decision.DenyCategory = pdcArbitraryShell,
        'Deny category is arbitrary_shell_denied');
    finally
      Req.Free;
    end;

    { Unknown write tool -> denied }
    MakeEditReq('{"filePath":"src/main.pas"}');
    try
      Req.ToolName := 'frobnicate';
      Req.ToolKind := tckOther;
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies unknown write tool');
      Check(Decision.DenyCategory = pdcUnknownToolSchema,
        'Unknown tool deny is unknown_tool_schema');
    finally
      Req.Free;
    end;

    { Read tool with path inside workspace -> allowed }
    MakeEditReq('{"filePath":"src/main.pas"}');
    try
      Req.ToolName := 'read';
      Req.ToolKind := tckRead;
      Decision := Policy.Decide(Req);
      Check(Decision.Allowed, 'WorkspaceWrite allows read inside workspace');
    finally
      Req.Free;
    end;

    { Read tool with path outside workspace -> denied }
    MakeEditReq('{"filePath":"../../../Windows/win.ini"}');
    try
      Req.ToolName := 'read';
      Req.ToolKind := tckRead;
      Decision := Policy.Decide(Req);
      Check(not Decision.Allowed, 'WorkspaceWrite denies read outside workspace');
      Check(Decision.DenyCategory = pdcOutsideWorkspace,
        'Read deny is outside_workspace');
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
      Check(Decision.Allowed, 'Move both inside workspace allowed');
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
      Check(not Decision.Allowed, 'Move source outside denied');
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
      Check(not Decision.Allowed, 'Move target outside denied');
    finally
      Req.Free;
    end;
  finally
    Policy.Free;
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
      Check(not Decision.Allowed, 'ReadOnly denies execute (no regression)');
    finally
      Policy.Free;
    end;

    { FullAccess: execute allowed regardless of path }
    Policy := TAcpModeBasedPermissionPolicy.Create(pmFullAccess, GetCurrentDir);
    try
      Decision := Policy.Decide(Req);
      Check(Decision.Allowed, 'FullAccess allows execute (no regression)');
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
      Check(Decision.Allowed, 'FullAccess allows edit outside (no regression)');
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
      Check(not Decision.Allowed, 'cmd /c denied');
      Check(Decision.DenyCategory = pdcArbitraryShell,
        'deny category is arbitrary_shell_denied');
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
      Check(not Decision.Allowed, 'powershell denied');
      Check(Decision.DenyCategory = pdcArbitraryShell,
        'deny category is arbitrary_shell_denied');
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
      Check(Decision.Allowed, 'AllowUnsafeShell allows simple command');
      Check(Pos('UNSAFE_SHELL_OVERRIDE', Decision.Reason) > 0,
        'AllowUnsafeShell reason has override marker');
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
      Check(not Decision.Allowed, 'AllowUnsafeShell still denies ..');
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
      Check(Decision.Allowed, 'Whitelisted dcc64.exe allowed');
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
      Check(not Decision.Allowed, 'Non-whitelisted executable denied');
      Check(Decision.DenyCategory = pdcExecutableNotWhitelisted,
        'Deny category is executable_not_whitelisted');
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
      Check(not Decision.Allowed, 'cmd.exe denied even if whitelisted');
      Check(Decision.DenyCategory = pdcShellInterpreter,
        'Deny category is shell_interpreter_denied');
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
      Check(not Decision.Allowed, 'Similar name dcc64evil.exe denied');
      Check(Decision.DenyCategory = pdcExecutableNotWhitelisted,
        'Deny category is executable_not_whitelisted');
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
      Check(not Decision.Allowed, '.git/HEAD modification denied');
      Check(Decision.DenyCategory = pdcProtectedPath,
        'Deny category is protected_path');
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
      Check(not Decision.Allowed, '.env modification denied');
      Check(Decision.DenyCategory = pdcProtectedPath,
        'Deny category is protected_path');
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
      Check(not Decision.Allowed, '.env.local denied (wildcard)');
      Check(Decision.DenyCategory = pdcProtectedPath,
        'Deny category is protected_path');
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
      Check(not Decision.Allowed, '*.pem denied');
      Check(Decision.DenyCategory = pdcProtectedPath,
        'Deny category is protected_path');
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
      Check(not Decision.Allowed, '.GIT (case variation) denied');
      Check(Decision.DenyCategory = pdcProtectedPath,
        'Deny category is protected_path');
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
      Check(not Decision.Allowed, 'Delete workspace root denied');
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
      Check(Decision.Allowed, 'Normal file edit allowed');
    finally
      Req.Free;
    end;
  finally
    Policy.Free;
  end;
end;

{ Test 22: directory symbolic link pointing outside the workspace (needs NTFS
  and either Developer Mode or the symbolic-link privilege; otherwise SKIP). }
procedure TestSymlinkEscape;
var
  Fence: TAcpPathFence;
  Res: TPathFenceResult;
  Root, Ws, LinkPath, OutsidePath: string;
  ErrUnprivileged, ErrPlain: DWORD;
begin
  Writeln('[Test 22] Symlink escape detection');
  Root := TestTempDir;
  Ws := Root + '\ws';
  OutsidePath := Root + '\outside';
  LinkPath := Ws + '\link_to_outside';
  Check(ForceDirectories(Ws), 'workspace directory created');
  Check(ForceDirectories(OutsidePath), 'outside directory created');

  { First try the unprivileged flag (works with Developer Mode), then without
    it (works when the process holds SeCreateSymbolicLinkPrivilege). }
  ErrUnprivileged := 0;
  ErrPlain := 0;
  if not CreateSymbolicLinkW(PChar(LinkPath), PChar(OutsidePath),
    ACP_SYMBOLIC_LINK_FLAG_DIRECTORY or ACP_SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE) then
  begin
    ErrUnprivileged := GetLastError;
    if not CreateSymbolicLinkW(PChar(LinkPath), PChar(OutsidePath),
      ACP_SYMBOLIC_LINK_FLAG_DIRECTORY) then
    begin
      ErrPlain := GetLastError;
      Skip(Format('cannot create a directory symbolic link (GetLastError=%d with ' +
        'SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE, %d without); enable ' +
        'Developer Mode or run with the symbolic-link privilege',
        [ErrUnprivileged, ErrPlain]));
    end;
  end;
  Check(DirectoryExists(LinkPath), 'symbolic link exists');

  Fence := TAcpPathFence.Create(Ws);
  try
    { A path through the link must resolve to the outside target and be
      denied. }
    Res := Fence.CheckPaths([LinkPath + '\file.txt']);
    Check(not Res.Allowed, 'Symlink escape denied');
    Check(Res.Category = pdcOutsideWorkspace, 'Symlink escape deny is outside_workspace');

    { Control: a not-yet-existing path inside the workspace is allowed. }
    Res := Fence.CheckPaths([Ws + '\nonexistent_dir\new_file.txt']);
    Check(Res.Allowed, 'Non-existent path inside workspace allowed');
  finally
    Fence.Free;
  end;
  { The link is removed (never followed) by the per-test temp dir cleanup. }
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
  Ws1 := TestTempDir + '\ws_test';
  Ws2 := TestTempDir + '\other_ws_test';
  Check(ForceDirectories(Ws1), 'workspace 1 created');
  Check(ForceDirectories(Ws2), 'workspace 2 created');

  Policy1 := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, Ws1);
  Policy2 := TAcpModeBasedPermissionPolicy.Create(pmWorkspaceWrite, Ws2);
  try
    { A path inside Ws1 but outside Ws2 }
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_iso';
    Req.ToolName := 'edit';
    Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":"' +
      JsonPathEscape(IncludeTrailingPathDelimiter(Ws1) + 'main.pas') +
      '","content":"x"}';
    Req.WorkingDirectory := Ws1;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision1 := Policy1.Decide(Req);
      Check(Decision1.Allowed, 'Ws1 policy allows Ws1 path');

      Req.WorkingDirectory := Ws2;
      Decision2 := Policy2.Decide(Req);
      Check(not Decision2.Allowed, 'Ws2 policy denies Ws1 path');
      Check(Decision2.DenyCategory = pdcOutsideWorkspace, 'Ws2 deny is outside_workspace');
    finally
      Req.Free;
    end;

    { A path inside Ws2 but outside Ws1 }
    Req := TAcpPermissionRequest.Create;
    Req.ToolCallId := 'call_iso2';
    Req.ToolName := 'edit';
    Req.ToolKind := tckEdit;
    Req.ToolArgumentsJson := '{"filePath":"' +
      JsonPathEscape(IncludeTrailingPathDelimiter(Ws2) + 'main.pas') +
      '","content":"x"}';
    Req.WorkingDirectory := Ws2;
    SetLength(Opts, 2);
    Opts[0].OptionId := 'allow-once'; Opts[0].Name := 'Allow'; Opts[0].Kind := pokAllowOnce;
    Opts[1].OptionId := 'reject-once'; Opts[1].Name := 'Reject'; Opts[1].Kind := pokRejectOnce;
    Req.Options := Opts;
    try
      Decision2 := Policy2.Decide(Req);
      Check(Decision2.Allowed, 'Ws2 policy allows Ws2 path');

      Req.WorkingDirectory := Ws1;
      Decision1 := Policy1.Decide(Req);
      Check(not Decision1.Allowed, 'Ws1 policy denies Ws2 path');
    finally
      Req.Free;
    end;
  finally
    Policy1.Free;
    Policy2.Free;
  end;
end;

{ Test 29: Audit log hash chain + sequence + run_summary }
procedure TestAuditHashChain;
var
  Path: string;
  Log: TAcpAuditLog;
  Lines: TStringList;
  i: Integer;
  Obj: TJSONObject;
  PrevHash, CurHash: string;
  Seq: Int64;
  Ev, StoredPrev: string;
begin
  Writeln('[Test 29] Audit log hash chain + sequence + run_summary');
  Path := TestTempDir + '\audit_chain_test.jsonl';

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

  Check(FileExists(Path), 'Audit file exists');
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    Check(Lines.Count >= 5, 'Audit wrote >= 5 entries');
    PrevHash := '';
    for i := 0 to Lines.Count - 1 do
    begin
      Check(Trim(Lines[i]) <> '', 'Line ' + IntToStr(i) + ' is not empty');
      Obj := TJSONObject.ParseJSONValue(Lines[i]) as TJSONObject;
      Check(Assigned(Obj), 'Line ' + IntToStr(i) + ' is valid JSON');
      try
        Check(TryGetInt(Obj, 'sequence', Seq), 'Line ' + IntToStr(i) + ' has sequence');
        CheckEquals(i + 1, Seq, 'Line ' + IntToStr(i) + ' sequence is consecutive');
        Check(TryGetString(Obj, 'record_hash', CurHash), 'Line ' + IntToStr(i) + ' has record_hash');
        if i > 0 then
        begin
          Check(TryGetString(Obj, 'previous_hash', StoredPrev),
            'Line ' + IntToStr(i) + ' has previous_hash');
          Check(SameText(StoredPrev, PrevHash), 'Line ' + IntToStr(i) + ' previous_hash matches');
        end;
        PrevHash := CurHash;
        if i = Lines.Count - 1 then
        begin
          Check(TryGetString(Obj, 'event', Ev), 'Last entry has event');
          CheckEquals('run_summary', Ev, 'Last entry is run_summary');
        end;
      finally
        Obj.Free;
      end;
    end;
  finally
    Lines.Free;
  end;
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
  TmpDir := TestTempDir + '\retention_test';
  Check(ForceDirectories(TmpDir), 'retention directory created');
  for i := 1 to 10 do
    TFile.WriteAllText(TmpDir + '\acp_audit_2026010' + IntToStr(i) + '_test.jsonl', '{}');
  TFile.WriteAllText(TmpDir + '\important.txt', 'do not delete');
  Deleted := TAcpAuditLog.RetentOldLogs(TmpDir, 3, '');
  { We have 10 files, keep 3. We should delete 7 oldest files. }
  CheckEquals(7, Deleted, 'Retention deleted 7 files');
  Check(FileExists(TmpDir + '\important.txt'), 'Non-audit file preserved');
  Files := TDirectory.GetFiles(TmpDir, 'acp_audit_*.jsonl');
  CheckEquals(3, Length(Files), '3 audit files remain');
end;

{ ---------------------------------------------------------------------------
  Registration
  --------------------------------------------------------------------------- }

initialization
  RegisterTest('T01', 'JSON-RPC initialize and session/new round trip', SUITE_DEFAULT, TestFakeAgentNormal);
  RegisterTest('T02', '50 concurrent requests, out-of-order responses', SUITE_DEFAULT, TestConcurrentOutOfOrder);
  RegisterTest('T03', 'Agent process killed during prompt (real opencode)', SUITE_REAL_AGENT, TestProcessKilled);
  RegisterTest('T04', 'Request timeout when no response', SUITE_DEFAULT, TestTimeoutNoResponse);
  RegisterTest('T05', 'Malformed ND-JSON', SUITE_DEFAULT, TestMalformedNdJson);
  RegisterTest('T06', 'JSON split into many tiny chunks', SUITE_DEFAULT, TestFragmentedJson);
  RegisterTest('T07', 'Multiple JSON objects in one read', SUITE_DEFAULT, TestMultipleJsonOneRead);
  RegisterTest('T08', 'UTF-8 Chinese across buffer boundary', SUITE_DEFAULT, TestUtf8Split);
  RegisterTest('T09', 'Two sessions streaming simultaneously', SUITE_DEFAULT, TestTwoSessionsStreaming);
  RegisterTest('T10', 'Cancel and prompt completion', SUITE_DEFAULT, TestCancelRace);
  RegisterTest('T11', 'Agent-to-client request through the peer', SUITE_DEFAULT, TestPermissionRequest);
  RegisterTest('T12', '100x FakeAgent start/stop: handles, threads, child processes', SUITE_DEFAULT, TestStartStopLeaks);
  RegisterTest('T13', 'FakeAgent.exe end-to-end stdio', SUITE_DEFAULT, TestFakeAgentStdio);
  RegisterTest('T14', 'Permission modes ReadOnly / WorkspaceWrite / FullAccess', SUITE_DEFAULT, TestPermissionModes);
  RegisterTest('T15', 'Event description helpers', SUITE_DEFAULT, TestEventDescriptions);
  RegisterTest('T16', 'Audit log JSONL parseable line by line', SUITE_DEFAULT, TestAuditLogJson);
  RegisterTest('T17', 'Audit log secret redaction', SUITE_DEFAULT, TestAuditSanitization);
  RegisterTest('T18', 'E2E permission mode via FakeAgent', SUITE_DEFAULT, TestE2EPermissionMode);
  RegisterTest('T19', 'Path fence normalization and containment', SUITE_DEFAULT, TestPathFence);
  RegisterTest('T20', 'WorkspaceWrite path-based decisions', SUITE_DEFAULT, TestWorkspaceWritePaths);
  RegisterTest('T21', 'Move/copy source and target validation', SUITE_DEFAULT, TestMoveCopyPaths);
  RegisterTest('T22', 'Directory symbolic link escape', SUITE_FS_NTFS, TestSymlinkEscape);
  RegisterTest('T23', 'E2E WorkspaceWrite via FakeAgent', SUITE_DEFAULT, TestE2EWorkspaceWritePaths);
  RegisterTest('T24', 'Multi-session WorkspaceRoot isolation', SUITE_DEFAULT, TestMultiSessionFenceIsolation);
  RegisterTest('T25', 'ReadOnly and FullAccess no regression', SUITE_DEFAULT, TestNoRegressionReadOnlyFullAccess);
  RegisterTest('T26', 'WorkspaceWrite default-deny arbitrary shell', SUITE_DEFAULT, TestShellDefaultDeny);
  RegisterTest('T27', 'Structured execution whitelist', SUITE_DEFAULT, TestStructuredExecWhitelist);
  RegisterTest('T28', 'Protected paths', SUITE_DEFAULT, TestProtectedPaths);
  RegisterTest('T29', 'Audit log hash chain, sequence, run_summary', SUITE_DEFAULT, TestAuditHashChain);
  RegisterTest('T30', 'Audit log retention', SUITE_DEFAULT, TestAuditRetention);

end.
