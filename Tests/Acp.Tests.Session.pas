unit Acp.Tests.Session;

{ Session-level tests that drive a real TAcpAgent (production JSON-RPC peer,
  session table, event parsing and audit log) over an injected in-process
  byte stream (TAcpAgentConfig.TransportFactory, BUG-32). No child process,
  no network, no model.

  BST-xx: self-tests of the byte-stream double (timeouts, error and close
          semantics). BST-04/05 check the double's OWN copy of the
          TAcpStdioTransport framing rules; they are self-checks of the
          double and do not count as coverage of the production framing,
          which is exercised through real pipes by the FakeAgentV2 tests.
  TLOG-xx: self-test of the recording logger (Acp.TestLogger).
  SES-xx: agent/session behaviour over the double. Every agent uses the
          recording logger, and each test ends with TAgentFixture.Finish,
          which asserts that no unexpected error was logged by the agent's
          threads.

  Tests whose name carries a BUG number and are registered in
  SUITE_PENDING_FIX assert the behaviour after the fix and are expected to
  FAIL on the current code. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.JSON, System.SyncObjs,
  System.IOUtils, Winapi.Windows, Acp.TestFramework, Acp.Types, Acp.Errors,
  Acp.JsonUtils, Acp.Logging, Acp.Transport, Acp.Protocol, Acp.Events,
  Acp.Session, Acp.ByteStreamTransport, Acp.TestLogger, Acp.SessionTestHarness;

procedure JoinThread(var T: TThread);
begin
  if Assigned(T) then
  begin
    T.WaitFor;
    FreeAndNil(T);
  end;
end;

{ ---------------------------------------------------------------------------
  Byte-stream double self-tests
  --------------------------------------------------------------------------- }

procedure Test_Bst01_ReadLineHonoursTimeout;
var
  T: IAcpByteStreamTransport;
  L: UTF8String;
  Got: Boolean;
  T0, Elapsed: UInt64;
  Feeder: TThread;
begin
  Feeder := nil;
  T := NewByteStreamTransport;
  T.Start;
  try
    T0 := GetTickCount64;
    Got := T.ReadLine(L, 200);
    Elapsed := GetTickCount64 - T0;
    Check(not Got, 'ReadLine must return False when nothing arrives');
    Check(Elapsed >= 150, 'ReadLine returned before its timeout (' + UIntToStr(Elapsed) + ' ms)');
    Check(Elapsed < 2000, 'ReadLine overran its 200 ms timeout (' + UIntToStr(Elapsed) + ' ms)');

    { A line injected while the reader waits must wake it at once. }
    Feeder := TThread.CreateAnonymousThread(
      procedure
      begin
        Sleep(100);
        T.InjectLine('late');
      end);
    Feeder.FreeOnTerminate := False;
    T0 := GetTickCount64;
    Feeder.Start;
    Got := T.ReadLine(L, 5000);
    Elapsed := GetTickCount64 - T0;
    Check(Got, 'injected line was not delivered');
    CheckEquals('late', string(L), 'delivered line');
    Check(Elapsed < 2000, 'reader was not woken by the injected line (' + UIntToStr(Elapsed) + ' ms)');
  finally
    JoinThread(Feeder);
  end;
end;

procedure Test_Bst02_InjectErrorEndsRead;
var
  T: IAcpByteStreamTransport;
  L: UTF8String;
  Got: Boolean;
  T0, Elapsed: UInt64;
  Breaker: TThread;
begin
  Breaker := nil;
  T := NewByteStreamTransport;
  T.Start;
  try
    Breaker := TThread.CreateAnonymousThread(
      procedure
      begin
        Sleep(100);
        T.InjectError('simulated broken pipe');
      end);
    Breaker.FreeOnTerminate := False;
    T0 := GetTickCount64;
    Breaker.Start;
    Got := T.ReadLine(L, 10000);
    Elapsed := GetTickCount64 - T0;
    Check(not Got, 'ReadLine must fail after InjectError');
    Check(Elapsed < 3000, 'InjectError did not wake the reader (' + UIntToStr(Elapsed) + ' ms)');
    CheckEquals(Ord(atsError), Ord(T.GetState), 'state after InjectError');
    CheckEquals('simulated broken pipe', T.ErrorReason, 'error reason');
  finally
    JoinThread(Breaker);
  end;
end;

procedure Test_Bst03_SendLineAndClose;
var
  T: IAcpByteStreamTransport;
  Raised: Boolean;
begin
  T := NewByteStreamTransport;

  Raised := False;
  try
    T.SendLine('before-start');
  except
    on E: EAcpTransportError do
      Raised := True;
  end;
  Check(Raised, 'SendLine before Start must raise EAcpTransportError');

  T.Start;
  T.SendLine('{"a":1}');
  T.SendLine('{"b":2}' + #10);
  CheckEquals(2, T.WrittenCount, 'written line count');
  CheckEquals('{"a":1}', string(T.WrittenLine(0)), 'first written line');
  CheckEquals('{"b":2}', string(T.WrittenLine(1)), 'trailing LF is not part of the recorded line');

  T.Close;
  CheckEquals(Ord(atsError), Ord(T.GetState), 'Close leaves atsError, like TAcpStdioTransport');
  Check(not T.IsConnected, 'IsConnected after Close');

  Raised := False;
  try
    T.SendLine('after-close');
  except
    on E: EAcpTransportError do
      Raised := True;
  end;
  Check(Raised, 'SendLine after Close must raise EAcpTransportError');
  CheckEquals(2, T.WrittenCount, 'nothing recorded after Close');

  Raised := False;
  try
    T.Start;
  except
    on E: EAcpTransportError do
      Raised := True;
  end;
  Check(Raised, 'Start after Close must raise EAcpTransportError');
end;

procedure CheckFramingPlan(const Plan: TArray<Integer>; const PlanName: string;
  const Raw: TBytes; const Expected: array of string);
var
  T: IAcpByteStreamTransport;
  L: UTF8String;
  I: Integer;
begin
  T := NewByteStreamTransport;
  T.Start;
  T.InjectBytes(Raw, Plan);
  for I := 0 to High(Expected) do
  begin
    Check(T.ReadLine(L, 2000), PlanName + ': line ' + IntToStr(I) + ' missing');
    CheckEquals(Expected[I], string(L), PlanName + ': line ' + IntToStr(I));
  end;
  Check(not T.ReadLine(L, 50), PlanName + ': trailing bytes without LF must not form a line');
end;

procedure Test_Bst04_FramingParity;
var
  Raw: TBytes;
  Expected: array[0..5] of string;
begin
  { LF, CRLF, empty line, lone CR kept, CRLF-only line, a CJK character
    (3 UTF-8 bytes) that the byte-by-byte plan splits, then a tail with no
    LF. Expectations follow TAcpStdioTransport.ExtractLine. This checks the
    double's copy of those rules only (see the unit header). }
  Raw := TEncoding.UTF8.GetBytes('a'#13#10'b'#10#10'c'#13'd'#10#13#10 +
    #$4E16'x'#10'tail-no-lf');
  Expected[0] := 'a';
  Expected[1] := 'b';
  Expected[2] := '';
  Expected[3] := 'c'#13'd';
  Expected[4] := '';
  Expected[5] := #$4E16'x';
  CheckFramingPlan(nil, 'single chunk', Raw, Expected);
  CheckFramingPlan(SplitEvery(Length(Raw), 1), 'byte by byte', Raw, Expected);
  CheckFramingPlan(SplitEvery(Length(Raw), 3), '3-byte chunks', Raw, Expected);
end;

procedure Test_Bst05_MaxMessageSize;
var
  T: IAcpByteStreamTransport;
  L: UTF8String;
  Raised: Boolean;
begin
  T := NewByteStreamTransport;
  T.MaxMessageSize := 16;
  T.Start;
  T.InjectUtf8(StringOfChar('x', 32), nil);
  Raised := False;
  try
    T.ReadLine(L, 1000);
  except
    on E: EAcpTransportError do
      Raised := True;
  end;
  Check(Raised, 'an unterminated message above MaxMessageSize must raise EAcpTransportError');
end;

{ ---------------------------------------------------------------------------
  Recording logger self-test
  --------------------------------------------------------------------------- }

procedure Test_TLog01_RecorderClassifiesErrors;
var
  L: ITestLogRecorder;
  T: TThread;
begin
  L := NewTestLogRecorder;
  { Immediate reporting would fail this test on purpose, so it is switched
    off here. The reporting path cannot be checked in-process without a
    failing test; check it by hand by removing the ExpectError call from
    SES-08, which must then FAIL with "unexpected agent error log". }
  L.SetReportImmediately(False);
  L.ExpectError('expected-marker');
  L.Log(llWarn, 'just a warning');
  L.Log(llError, 'an expected-marker failure');
  T := TThread.CreateAnonymousThread(
    procedure
    begin
      L.Log(llError, 'unexpected failure from a background thread');
    end);
  T.FreeOnTerminate := False;
  try
    T.Start;
    T.WaitFor;
  finally
    T.Free;
  end;
  CheckEquals(2, L.ErrorCount, 'error lines');
  CheckEquals(1, L.ExpectedErrorCount, 'expected error lines');
  CheckEquals(1, L.UnexpectedErrorCount, 'unexpected error lines');
  Check(Pos('background thread', L.UnexpectedErrorText) > 0,
    'unexpected error text recorded: ' + L.UnexpectedErrorText);
  CheckEquals(1, L.CountContaining('just a warning'), 'warning line recorded');
end;

{ ---------------------------------------------------------------------------
  Agent and session over the injected transport
  --------------------------------------------------------------------------- }

procedure RunHappyPath(ByteByByte, CrLf: Boolean; const Second: string);
var
  F: TAgentFixture;
  Rec: TEventRecorder;
  Session: TAcpSession;
  R: TAcpPromptResult;
begin
  Rec := TEventRecorder.Create;
  try
    F := TAgentFixture.Create(TestTempDir, TestTempDir);
    try
      F.Script.ByteByByte := ByteByByte;
      F.Script.UseCrLf := CrLf;
      F.Script.AddPromptUpdate(AgentMessageChunk('Hello'));
      F.Script.AddPromptUpdate(AgentMessageChunk(Second));
      { Blank lines before the first message must be skipped by the peer. }
      F.Transport.InjectUtf8(#13#10#10, nil);

      F.Start;
      CheckEquals(Ord(aasReady), Ord(F.Agent.GetState), 'agent state after Start');
      CheckEquals('inproc-test-agent', F.Agent.InitializeResult.AgentName, 'agent name');
      CheckEquals(1, F.Agent.InitializeResult.ProtocolVersion, 'protocol version');

      Session := F.Agent.NewSession(TestTempDir);
      CheckEquals('sess-1', Session.SessionId, 'session id from session/new');
      Rec.Attach(Session);

      R := Session.Prompt('hi', 10000);
      try
        CheckEquals(Ord(srEndTurn), Ord(R.StopReason), 'stop reason');
      finally
        R.Free;
      end;

      { The updates precede the prompt response on the stream, so they have
        been dispatched by the time Prompt returns. }
      CheckEquals(2, Rec.Count, 'session/update events delivered to OnEvent');
      CheckEquals('Hello', Rec.Text(0), 'first chunk');
      CheckEquals(Second, Rec.Text(1), 'second chunk');

      CheckEquals('initialize', WrittenMethod(F.Transport, 0), 'first client message');
      CheckEquals('session/new', WrittenMethod(F.Transport, 1), 'second client message');
      CheckEquals('session/prompt', WrittenMethod(F.Transport, 2), 'third client message');
      CheckEquals('sess-1', WrittenParamString(F.Transport, 2, 'sessionId'),
        'session/prompt carries the session id');
      CheckEquals('', F.Transport.CallbackFailure, 'in-process agent script errors');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Rec.Free;
  end;
end;

procedure Test_Ses01_HappyPath;
begin
  RunHappyPath(False, False, ', world');
end;

procedure Test_Ses02_SplitAndCrLfFraming;
begin
  { e-acute (2 bytes) and two CJK characters (3 bytes each), delivered one
    byte per read with CRLF line ends. }
  RunHappyPath(True, True, 'h'#$00E9'llo '#$4E16#$754C);
end;

procedure Test_Ses03_DisconnectFailsPendingOnce;
var
  F: TAgentFixture;
  S1, S2: TAcpSession;
  ThreadA, ThreadB: TThread;
  ErrA, ErrB, MsgA: string;
  Done, Disconnects: Integer;
begin
  ThreadA := nil;
  ThreadB := nil;
  Done := 0;
  Disconnects := 0;
  { The audit log is not under test here; '-' disables it. }
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    try
      F.Script.HoldPrompts := True;
      F.Agent.OnDisconnected :=
        procedure
        begin
          TInterlocked.Increment(Disconnects);
        end;
      F.Start;
      S1 := F.Agent.NewSession(TestTempDir);
      S2 := F.Agent.NewSession(TestTempDir);

      ThreadA := TThread.CreateAnonymousThread(
        procedure
        var
          R: TAcpPromptResult;
        begin
          try
            R := S1.Prompt('a', 10000);
            R.Free;
            ErrA := '<no exception>';
          except
            on E: Exception do
            begin
              ErrA := E.ClassName;
              MsgA := E.Message;
            end;
          end;
          TInterlocked.Increment(Done);
        end);
      ThreadA.FreeOnTerminate := False;
      ThreadB := TThread.CreateAnonymousThread(
        procedure
        var
          R: TAcpPromptResult;
        begin
          try
            R := S2.Prompt('b', 10000);
            R.Free;
            ErrB := '<no exception>';
          except
            on E: Exception do
              ErrB := E.ClassName;
          end;
          TInterlocked.Increment(Done);
        end);
      ThreadB.FreeOnTerminate := False;
      ThreadA.Start;
      ThreadB.Start;

      Check(WaitUntil(
        function: Boolean
        begin
          Result := CountWrittenMethod(F.Transport, 'session/prompt') >= 2;
        end, 5000), 'both prompts were sent');

      F.Transport.InjectError('simulated broken pipe');

      Check(WaitUntil(
        function: Boolean
        begin
          Result := TInterlocked.CompareExchange(Done, 0, 0) = 2;
        end, 3000), 'pending prompts did not fail promptly after the disconnect');
      CheckEquals('EAcpJsonRpcError', ErrA, 'prompt A failure class');
      CheckEquals('EAcpJsonRpcError', ErrB, 'prompt B failure class');
      Check(Pos('disconnect', LowerCase(MsgA)) > 0, 'prompt A failure message: ' + MsgA);

      Check(WaitUntil(
        function: Boolean
        begin
          Result := TInterlocked.CompareExchange(Disconnects, 0, 0) >= 1;
        end, 3000), 'OnDisconnected was not fired');
      CheckEquals(Ord(aasFailed), Ord(F.Agent.GetState), 'agent state after disconnect');

      F.Agent.Stop;
      CheckEquals(1, TInterlocked.CompareExchange(Disconnects, 0, 0),
        'OnDisconnected must fire exactly once (disconnect, then Stop)');
    finally
      { Only reached with live prompt threads when a check above failed.
        Fail their requests through the transport first (the reader treats
        the error as a disconnect), join them, and stop the agent last:
        Stop frees the peer that a still-waiting thread would touch. }
      if TInterlocked.CompareExchange(Done, 0, 0) < 2 then
        F.Transport.InjectError('test teardown');
      JoinThread(ThreadA);
      JoinThread(ThreadB);
      F.Agent.Stop;
    end;
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Ses04_StopAndFreeRelease;
var
  F: TAgentFixture;
  Session: TAcpSession;
  R: TAcpPromptResult;
  Raised: Boolean;
begin
  F := TAgentFixture.Create(TestTempDir, TestTempDir);
  try
    F.Script.AddPromptUpdate(AgentMessageChunk('x'));
    F.Start;
    Session := F.Agent.NewSession(TestTempDir);
    R := Session.Prompt('hi', 10000);
    R.Free;

    F.Agent.Stop;
    CheckEquals(Ord(aasStopped), Ord(F.Agent.GetState), 'agent state after Stop');
    Check(not F.Transport.IsConnected, 'Stop must close the injected transport');

    Raised := False;
    try
      F.Transport.SendLine('{}');
    except
      on E: EAcpTransportError do
        Raised := True;
    end;
    Check(Raised, 'transport must reject writes after Stop');

    { Free must not raise; leaks and invalid frees are reported by FastMM
      in the ACP_FASTMM_FULLDEBUG build. }
    FreeAndNil(F.Agent);
    Check(F.Agent = nil, 'agent freed');
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Ses05_InjectedModeReportsNoProcess;
var
  F: TAgentFixture;
  AuditPath, Line, Reason, EventName: string;
  Lines: TArray<string>;
  Entry, Payload: TJSONObject;
  V: TJSONValue;
  Pid: Int64;
  Found: Boolean;
begin
  F := TAgentFixture.Create(TestTempDir, TestTempDir);
  try
    F.Start;
    CheckEquals(0, F.Agent.ProcessId, 'ProcessId in injected mode');
    Check(Assigned(F.Agent.AuditLog), 'audit log enabled');
    AuditPath := F.Agent.AuditLog.FilePath;
    F.Agent.Stop;
    FreeAndNil(F.Agent); { closes the audit file }
    F.Finish;
  finally
    F.Free;
  end;

  Check(TFile.Exists(AuditPath), 'audit file exists: ' + AuditPath);
  Lines := TFile.ReadAllLines(AuditPath, TEncoding.UTF8);
  Found := False;
  for Line in Lines do
  begin
    V := TJSONObject.ParseJSONValue(StringReplace(Line, #$FEFF, '', []));
    try
      if not (V is TJSONObject) then
        Continue;
      Entry := TJSONObject(V);
      if TryGetString(Entry, 'event', EventName) and (EventName = 'exit') and
         TryGetObject(Entry, 'payload', Payload) then
      begin
        Found := True;
        TryGetString(Payload, 'reason', Reason);
        CheckEquals('agent_stop_injected_transport', Reason, 'exit reason');
        Check(TryGetInt(Payload, 'pid', Pid), 'exit pid present');
        CheckEquals(0, Pid, 'exit pid in injected mode');
      end;
    finally
      V.Free;
    end;
  end;
  Check(Found, 'audit log has an exit record');
end;

procedure Test_Ses06_UpdatesRoutedBySessionId;
var
  F: TAgentFixture;
  R1, R2: TEventRecorder;
  S1, S2: TAcpSession;
begin
  R1 := TEventRecorder.Create;
  R2 := TEventRecorder.Create;
  try
    F := TAgentFixture.Create(TestTempDir, TestTempDir);
    try
      F.Start;
      S1 := F.Agent.NewSession(TestTempDir);
      S2 := F.Agent.NewSession(TestTempDir);
      R1.Attach(S1);
      R2.Attach(S2);

      F.Script.SendSessionUpdate(S2.SessionId, AgentMessageChunk('two'));
      F.Script.SendSessionUpdate('sess-unknown', AgentMessageChunk('nobody'));
      F.Script.SendSessionUpdate(S1.SessionId, AgentMessageChunk('one'));

      { The reader dispatches in order, so once S1 has its event the other
        two updates have been handled as well. }
      Check(WaitUntil(
        function: Boolean
        begin
          Result := R1.Count >= 1;
        end, 3000), 'session 1 update not delivered');
      CheckEquals(1, R1.Count, 'session 1 event count');
      CheckEquals(1, R2.Count, 'session 2 event count');
      CheckEquals('one', R1.Text(0), 'session 1 event');
      CheckEquals('two', R2.Text(0), 'session 2 event');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    R2.Free;
    R1.Free;
  end;
end;

procedure Test_Ses08_CallbackErrorReachesTestLog;
var
  F: TAgentFixture;
  Session: TAcpSession;
begin
  { The reader thread swallows exceptions raised by OnEvent and only logs
    them. This checks that the fixture's logger sees such an exception, i.e.
    that a product-thread failure cannot pass unnoticed. The error is
    declared as expected, so it does not fail the test. }
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    F.Log.ExpectError('Event callback error');
    F.Start;
    Session := F.Agent.NewSession(TestTempDir);
    Session.OnEvent :=
      procedure(const Event: TAcpEvent)
      begin
        raise Exception.Create('deliberate callback failure');
      end;
    F.Script.SendSessionUpdate(Session.SessionId, AgentMessageChunk('boom'));
    Check(WaitUntil(
      function: Boolean
      begin
        Result := F.Log.ExpectedErrorCount >= 1;
      end, 3000), 'the OnEvent exception was not reported through the agent logger');
    Check(F.Log.CountContaining('deliberate callback failure') >= 1,
      'the logged line carries the exception message');
    Check(F.Log.CountContaining('Exception: deliberate callback failure') >= 1,
      'the logged line names the exception class');
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Ses07_Bug46_StopIsNotADisconnect;
var
  F: TAgentFixture;
  Disconnects: Integer;
begin
  Disconnects := 0;
  F := TAgentFixture.Create(TestTempDir, TestTempDir);
  try
    F.Agent.OnDisconnected :=
      procedure
      begin
        TInterlocked.Increment(Disconnects);
      end;
    F.Start;
    F.Agent.Stop;
    CheckEquals(0, TInterlocked.CompareExchange(Disconnects, 0, 0),
      'a normal Stop must not be reported through OnDisconnected');
    F.Finish;
  finally
    F.Free;
  end;
end;

initialization
  RegisterTest('BST-01', 'BUG-32 byte stream: ReadLine honours its timeout and wakes on data',
    SUITE_DEFAULT, Test_Bst01_ReadLineHonoursTimeout);
  RegisterTest('BST-02', 'BUG-32 byte stream: InjectError ends a blocked ReadLine',
    SUITE_DEFAULT, Test_Bst02_InjectErrorEndsRead);
  RegisterTest('BST-03', 'BUG-32 byte stream: SendLine, Close and Start semantics',
    SUITE_DEFAULT, Test_Bst03_SendLineAndClose);
  RegisterTest('BST-04', 'BUG-32 byte stream: framing self-check of the double (copy of TAcpStdioTransport rules)',
    SUITE_DEFAULT, Test_Bst04_FramingParity);
  RegisterTest('BST-05', 'BUG-32 byte stream: message size limit',
    SUITE_DEFAULT, Test_Bst05_MaxMessageSize);
  RegisterTest('SES-01', 'BUG-32 injected transport: initialize, session/new, prompt, updates, result',
    SUITE_DEFAULT, Test_Ses01_HappyPath);
  RegisterTest('SES-02', 'BUG-32 injected transport: byte-by-byte CRLF stream with multi-byte UTF-8',
    SUITE_DEFAULT, Test_Ses02_SplitAndCrLfFraming);
  RegisterTest('SES-03', 'BUG-32 disconnect fails every pending request, OnDisconnected once',
    SUITE_DEFAULT, Test_Ses03_DisconnectFailsPendingOnce);
  RegisterTest('SES-04', 'BUG-32 Stop then Free with an injected transport',
    SUITE_DEFAULT, Test_Ses04_StopAndFreeRelease);
  RegisterTest('SES-05', 'BUG-32 injected mode: no process, audit exit marked injected_transport',
    SUITE_DEFAULT, Test_Ses05_InjectedModeReportsNoProcess);
  RegisterTest('TLOG-01', 'Test logger: error lines classified as expected / unexpected',
    SUITE_DEFAULT, Test_TLog01_RecorderClassifiesErrors);
  RegisterTest('SES-08', 'BUG-32 fixture: an exception swallowed on the reader thread reaches the test log',
    SUITE_DEFAULT, Test_Ses08_CallbackErrorReachesTestLog);
  RegisterTest('SES-06', 'BUG-32 session/update routed by sessionId, unknown id ignored',
    SUITE_DEFAULT, Test_Ses06_UpdatesRoutedBySessionId);
  RegisterTest('SES-07', 'BUG-46 normal Stop must not fire OnDisconnected',
    SUITE_PENDING_FIX, Test_Ses07_Bug46_StopIsNotADisconnect);
end.
