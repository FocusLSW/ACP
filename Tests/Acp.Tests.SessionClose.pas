unit Acp.Tests.SessionClose;

{ BUG-08 regression tests: sessions are owned by TAcpAgent and are closed
  through TAcpAgent.CloseSession. A closed session must not be freed again by
  TAcpAgent.Destroy, and a session/update that arrives for it afterwards must
  be treated as an unknown session.

  History: the first version of SCL-01/SCL-02 reproduced the old client
  behaviour (Session.Free, as InteractiveACPClient /new did) and was
  expected to fail. With the fix a direct Session.Free is refused (SCL-03),
  so SCL-01/SCL-02 now close through the new API.

  CloseSession is a local operation (unregister, deferred free); it does
  not send session/close to the agent (SCL-04, SCL-08).

  Every agent uses the fixture's recording logger and each test ends with
  TAgentFixture.Finish, so an exception swallowed on the reader thread (for
  example an invalid free during a deferred release) fails the test.

  Teardown with a prompt thread still waiting: fail its request through the
  transport first, join the thread, and stop the agent last, because Stop
  frees the JSON-RPC peer the waiting thread is still using. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, Winapi.Windows,
  Acp.TestFramework, Acp.Types, Acp.Errors, Acp.Protocol, Acp.Events,
  Acp.Session, Acp.TestLogger, Acp.SessionTestHarness;

procedure JoinThread(var T: TThread);
begin
  if Assigned(T) then
  begin
    T.WaitFor;
    FreeAndNil(T);
  end;
end;

procedure Test_Scl01_CloseThenAgentFree;
var
  F: TAgentFixture;
  Session: TAcpSession;
  FirstId: string;
begin
  F := TAgentFixture.Create(TestTempDir, TestTempDir);
  try
    F.Start;
    Session := F.Agent.NewSession(TestTempDir);
    FirstId := Session.SessionId;
    F.Agent.CloseSession(Session);
    Check(Session = nil, 'CloseSession clears the caller''s reference');
    Check(F.Agent.GetSession(FirstId) = nil, 'closed session is unregistered');

    Session := F.Agent.NewSession(TestTempDir);
    Check(Session <> nil, 'second session created');
    Check(F.Agent.GetSession(Session.SessionId) = Session, 'second session registered');
    F.Agent.Stop;
    { Before the fix the client had to Free the session and this freed it a
      second time. FastMM FullDebugMode reports any invalid free here. }
    FreeAndNil(F.Agent);
    Check(F.Agent = nil, 'agent freed without error');
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Scl02_LateUpdateAfterClose;
var
  F: TAgentFixture;
  Closed, Live: TEventRecorder;
  S1, S2: TAcpSession;
  ClosedId: string;
  EntriesBefore: Int64;
begin
  Closed := TEventRecorder.Create;
  Live := TEventRecorder.Create;
  try
    F := TAgentFixture.Create(TestTempDir, TestTempDir);
    try
      F.Start;
      S1 := F.Agent.NewSession(TestTempDir);
      S2 := F.Agent.NewSession(TestTempDir);
      Closed.Attach(S1);
      Live.Attach(S2);
      ClosedId := S1.SessionId;

      F.Agent.CloseSession(S1);

      Check(Assigned(F.Agent.AuditLog), 'audit log enabled');
      EntriesBefore := F.Agent.AuditLog.EntryCount;
      F.Script.SendSessionUpdate(ClosedId, AgentMessageChunk('late'));
      F.Script.SendSessionUpdate(S2.SessionId, AgentMessageChunk('marker'));
      { Updates are dispatched in order: once the marker has arrived the late
        update has been handled too. }
      Check(WaitUntil(
        function: Boolean
        begin
          Result := Live.Count >= 1;
        end, 3000), 'marker update not delivered');
      { The audit entry is written before the session object is touched, so
        this count is deterministic: only the marker may produce a
        session_event entry. }
      CheckEquals(1, F.Agent.AuditLog.EntryCount - EntriesBefore,
        'a session/update for a closed session must be treated as unknown');
      CheckEquals(0, Closed.Count,
        'a session/update for a closed session must not be dispatched to it');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Live.Free;
    Closed.Free;
  end;
end;

procedure Test_Scl03_DirectFreeIsRefused;
var
  F: TAgentFixture;
  Session: TAcpSession;
  Refused: Boolean;
  Id: string;
begin
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    F.Start;
    Session := F.Agent.NewSession(TestTempDir);
    Id := Session.SessionId;
    Refused := False;
    try
      Session.Free;
    except
      on E: EAcpSessionError do
        Refused := True;
    end;
    Check(Refused, 'Session.Free on an agent-owned session must raise EAcpSessionError');
    Check(F.Agent.GetSession(Id) = Session, 'refused session stays registered and alive');
    CheckEquals(Ord(assCreated), Ord(Session.GetState), 'refused session is still usable');
    { The agent still owns it and frees it exactly once. }
    FreeAndNil(F.Agent);
    Check(F.Agent = nil, 'agent freed without error');
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure RunLocalClose(Advertise: Boolean);
var
  F: TAgentFixture;
  Session: TAcpSession;
  Id: string;
begin
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    F.Script.AdvertiseSessionClose := Advertise;
    F.Start;
    CheckEquals(Ord(Advertise), Ord(F.Agent.InitializeResult.AgentCapabilities.SessionClose),
      'parsed sessionCapabilities.close');
    Session := F.Agent.NewSession(TestTempDir);
    Id := Session.SessionId;
    F.Agent.CloseSession(Session);
    Check(Session = nil, 'CloseSession clears the caller''s reference');
    Check(F.Agent.GetSession(Id) = nil, 'closed session is unregistered');
    { CloseSession is a local operation: it sends nothing to the agent,
      whatever the agent advertises. Anything it sent would already be in
      the transport record when CloseSession returns. }
    CheckEquals(0, CountWrittenMethod(F.Transport, 'session/close'),
      'CloseSession must not send session/close (advertised: ' +
      BoolToStr(Advertise, True) + ')');
    CheckEquals('', F.Transport.CallbackFailure, 'in-process agent script errors');
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Scl04_CloseIsLocalOnly;
begin
  RunLocalClose(True);
  RunLocalClose(False);
end;

procedure Test_Scl05_CloseFromOwnCallbackIsDeferred;
var
  F: TAgentFixture;
  Closing, S2: TAcpSession;
  Live: TEventRecorder;
  Calls: Integer;
  CloseError: string;
  ClosedId: string;
begin
  Calls := 0;
  CloseError := '';
  Live := TEventRecorder.Create;
  try
    { Capability not advertised: closing on the reader thread must not
      issue a request (see the CloseSession comment). }
    F := TAgentFixture.Create(TestTempDir, '-');
    try
      F.Start;
      Closing := F.Agent.NewSession(TestTempDir);
      S2 := F.Agent.NewSession(TestTempDir);
      ClosedId := Closing.SessionId;
      Live.Attach(S2);
      Closing.OnEvent :=
        procedure(const Event: TAcpEvent)
        begin
          TInterlocked.Increment(Calls);
          try
            { Runs on the JSON-RPC reader thread while this session's update
              is being dispatched: the free must be deferred. }
            F.Agent.CloseSession(Closing);
          except
            on E: Exception do
              CloseError := E.ClassName + ': ' + E.Message;
          end;
        end;

      F.Script.SendSessionUpdate(ClosedId, AgentMessageChunk('first'));
      F.Script.SendSessionUpdate(ClosedId, AgentMessageChunk('second'));
      F.Script.SendSessionUpdate(S2.SessionId, AgentMessageChunk('marker'));
      Check(WaitUntil(
        function: Boolean
        begin
          Result := Live.Count >= 1;
        end, 3000), 'marker update not delivered');

      CheckEquals('', CloseError, 'CloseSession from the callback');
      CheckEquals(1, TInterlocked.CompareExchange(Calls, 0, 0),
        'only the update that closed the session reaches its callback');
      Check(Closing = nil, 'CloseSession cleared the captured reference');
      Check(F.Agent.GetSession(ClosedId) = nil, 'session unregistered');
      FreeAndNil(F.Agent);
      Check(F.Agent = nil, 'agent freed without error');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Live.Free;
  end;
end;

procedure Test_Scl06_CloseRefusedWhilePromptRuns;
var
  F: TAgentFixture;
  Session: TAcpSession;
  Prompter: TThread;
  Refused: Boolean;
  PromptDone: Integer;
begin
  Prompter := nil;
  PromptDone := 0;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    try
      F.Script.HoldPrompts := True;
      F.Start;
      Session := F.Agent.NewSession(TestTempDir);
      Prompter := TThread.CreateAnonymousThread(
        procedure
        var
          R: TAcpPromptResult;
        begin
          try
            R := Session.Prompt('held', 10000);
            R.Free;
          except
            { Ends with the disconnect error injected at teardown. }
          end;
          TInterlocked.Increment(PromptDone);
        end);
      Prompter.FreeOnTerminate := False;
      Prompter.Start;
      Check(WaitUntil(
        function: Boolean
        begin
          Result := CountWrittenMethod(F.Transport, 'session/prompt') >= 1;
        end, 5000), 'prompt was sent');

      Refused := False;
      try
        F.Agent.CloseSession(Session);
      except
        on E: EAcpSessionError do
          Refused := True;
      end;
      Check(Refused, 'CloseSession must refuse a session with a running prompt');
      Check(Session <> nil, 'a refused close leaves the reference intact');
    finally
      { Fail the held prompt through the transport (seen as a disconnect),
        join the thread, then stop the agent (see the unit header). }
      if TInterlocked.CompareExchange(PromptDone, 0, 0) = 0 then
        F.Transport.InjectError('test teardown');
      JoinThread(Prompter);
      F.Agent.Stop;
    end;
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Scl07_CloseRefusedAfterCancelWhilePromptRuns;
var
  F: TAgentFixture;
  Session: TAcpSession;
  Prompter: TThread;
  Refused: Boolean;
  PromptDone: Integer;
begin
  { Cancel moves the state to cancelling while Prompt is still waiting on
    another thread (the ACPProbe / AcpPhase4Test pattern). The close guard
    must not rely on that state: freeing the session here would leave the
    prompt thread with a dangling Self. }
  Prompter := nil;
  PromptDone := 0;
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    try
      F.Script.HoldPrompts := True;
      F.Start;
      Session := F.Agent.NewSession(TestTempDir);
      Prompter := TThread.CreateAnonymousThread(
        procedure
        var
          R: TAcpPromptResult;
        begin
          try
            R := Session.Prompt('held', 10000);
            R.Free;
          except
            { Ends with the disconnect error injected at teardown. }
          end;
          TInterlocked.Increment(PromptDone);
        end);
      Prompter.FreeOnTerminate := False;
      Prompter.Start;
      Check(WaitUntil(
        function: Boolean
        begin
          Result := CountWrittenMethod(F.Transport, 'session/prompt') >= 1;
        end, 5000), 'prompt was sent');

      Session.Cancel;
      CheckEquals(Ord(assCancelling), Ord(Session.GetState),
        'Cancel moves the state to cancelling');
      CheckEquals(0, TInterlocked.CompareExchange(PromptDone, 0, 0),
        'the held prompt is still running after Cancel');

      Refused := False;
      try
        F.Agent.CloseSession(Session);
      except
        on E: EAcpSessionError do
          Refused := True;
      end;
      Check(Refused,
        'CloseSession must refuse while Prompt is still running, whatever the state says');
      Check(Session <> nil, 'a refused close leaves the reference intact');
    finally
      if TInterlocked.CompareExchange(PromptDone, 0, 0) = 0 then
        F.Transport.InjectError('test teardown');
      JoinThread(Prompter);
      F.Agent.Stop;
    end;
    F.Finish;
  finally
    F.Free;
  end;
end;

procedure Test_Scl08_CloseOnReaderThreadDoesNotWait;
var
  F: TAgentFixture;
  Closing, S2: TAcpSession;
  Live: TEventRecorder;
  CloseError, ClosedId: string;
  CloseMs: Int64;
begin
  { The agent advertises session/close and the session is closed from its
    own OnEvent, i.e. on the JSON-RPC reader thread. Any request sent and
    awaited there would block the only thread that can read its response
    until RequestTimeoutMs (5 s in the fixture) expires and stall every
    other session meanwhile. CloseSession must return at once and send
    nothing. }
  CloseMs := -1;
  CloseError := '';
  Live := TEventRecorder.Create;
  try
    F := TAgentFixture.Create(TestTempDir, '-');
    try
      F.Script.AdvertiseSessionClose := True;
      F.Start;
      Closing := F.Agent.NewSession(TestTempDir);
      S2 := F.Agent.NewSession(TestTempDir);
      ClosedId := Closing.SessionId;
      Live.Attach(S2);
      Closing.OnEvent :=
        procedure(const Event: TAcpEvent)
        var
          T0: UInt64;
        begin
          T0 := GetTickCount64;
          try
            F.Agent.CloseSession(Closing);
          except
            on E: Exception do
              CloseError := E.ClassName + ': ' + E.Message;
          end;
          TInterlocked.Exchange(CloseMs, Int64(GetTickCount64 - T0));
        end;

      F.Script.SendSessionUpdate(ClosedId, AgentMessageChunk('close me'));
      F.Script.SendSessionUpdate(S2.SessionId, AgentMessageChunk('marker'));
      { Generous deadline so that the unfixed code (blocked for the request
        timeout) reaches the assertions below instead of failing here. }
      Check(WaitUntil(
        function: Boolean
        begin
          Result := Live.Count >= 1;
        end, 15000), 'marker update not delivered');

      CheckEquals('', CloseError, 'CloseSession on the reader thread');
      Check((TInterlocked.Read(CloseMs) >= 0) and (TInterlocked.Read(CloseMs) < 1000),
        'CloseSession on the reader thread must not wait for a response (took ' +
        IntToStr(TInterlocked.Read(CloseMs)) + ' ms)');
      CheckEquals(0, CountWrittenMethod(F.Transport, 'session/close'),
        'session/close must not be sent from the reader thread');
      Check(F.Agent.GetSession(ClosedId) = nil, 'session unregistered');
      Check(Closing = nil, 'CloseSession cleared the captured reference');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Live.Free;
  end;
end;

procedure Test_Scl09_DuplicateSessionIdIsRejectedWithoutLeak;
var
  F: TAgentFixture;
  First: TAcpSession;
  Raised: Boolean;
begin
  { A misbehaving agent repeats a session id. NewSession must fail without
    disturbing the registered session. The session object built for the
    rejected reply must be released (only FastMM FullDebugMode can see a
    leak here; before the fix it leaked). }
  F := TAgentFixture.Create(TestTempDir, '-');
  try
    F.Script.FixedSessionId := 'sess-dup';
    F.Start;
    First := F.Agent.NewSession(TestTempDir);
    CheckEquals('sess-dup', First.SessionId, 'first session id');
    Raised := False;
    try
      F.Agent.NewSession(TestTempDir);
    except
      on E: Exception do
        Raised := True;
    end;
    Check(Raised, 'a repeated sessionId from the agent must make NewSession raise');
    Check(F.Agent.GetSession('sess-dup') = First, 'the first session stays registered');
    CheckEquals(Ord(assCreated), Ord(First.GetState), 'the first session is untouched');
    F.Finish;
  finally
    F.Free;
  end;
end;

initialization
  RegisterTest('SCL-01', 'BUG-08 close a session, create another, free the agent: no double free',
    SUITE_DEFAULT, Test_Scl01_CloseThenAgentFree);
  RegisterTest('SCL-02', 'BUG-08 late session/update after close is not dispatched',
    SUITE_DEFAULT, Test_Scl02_LateUpdateAfterClose);
  RegisterTest('SCL-03', 'BUG-08 direct Session.Free is refused and the agent frees it once',
    SUITE_DEFAULT, Test_Scl03_DirectFreeIsRefused);
  RegisterTest('SCL-04', 'BUG-08 CloseSession is local: no session/close, advertised or not',
    SUITE_PENDING_FIX, Test_Scl04_CloseIsLocalOnly);
  RegisterTest('SCL-05', 'BUG-08 CloseSession from the session''s own callback defers the free',
    SUITE_DEFAULT, Test_Scl05_CloseFromOwnCallbackIsDeferred);
  RegisterTest('SCL-06', 'BUG-08 CloseSession is refused while a prompt runs',
    SUITE_DEFAULT, Test_Scl06_CloseRefusedWhilePromptRuns);
  RegisterTest('SCL-07', 'BUG-08 CloseSession is refused after Cancel while the prompt still runs',
    SUITE_DEFAULT, Test_Scl07_CloseRefusedAfterCancelWhilePromptRuns);
  RegisterTest('SCL-08', 'BUG-08 CloseSession on the reader thread does not wait for session/close',
    SUITE_DEFAULT, Test_Scl08_CloseOnReaderThreadDoesNotWait);
  RegisterTest('SCL-09', 'BUG-08 repeated sessionId: NewSession raises and releases the new object',
    SUITE_DEFAULT, Test_Scl09_DuplicateSessionIdIsRejectedWithoutLeak);
end.
