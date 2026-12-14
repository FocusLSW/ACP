unit Acp.Tests.SessionClose;

{ BUG-08 regression tests: sessions are owned by TAcpAgent and are closed
  through TAcpAgent.CloseSession. A closed session must not be freed again by
  TAcpAgent.Destroy, and a session/update that arrives for it afterwards must
  be treated as an unknown session.

  History: the first version of SCL-01/SCL-02 reproduced the old client
  behaviour (Session.Free, as InteractiveACPClient /new did) and was
  expected to fail. With the fix a direct Session.Free is refused (SCL-03),
  so SCL-01/SCL-02 now close through the new API. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, Acp.TestFramework,
  Acp.Types, Acp.Errors, Acp.Protocol, Acp.Events, Acp.Session,
  Acp.SessionTestHarness;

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
  finally
    F.Free;
  end;
end;

procedure RunCloseCapability(Advertise: Boolean);
var
  F: TAgentFixture;
  Session: TAcpSession;
  Id: string;
  Idx: Integer;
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
    if Advertise then
    begin
      { CloseSession waits for the response, so the line is already there. }
      CheckEquals(1, CountWrittenMethod(F.Transport, 'session/close'),
        'session/close sent when advertised');
      Idx := IndexOfWrittenMethod(F.Transport, 'session/close');
      CheckEquals(Id, WrittenParamString(F.Transport, Idx, 'sessionId'),
        'session/close carries the session id');
    end
    else
      CheckEquals(0, CountWrittenMethod(F.Transport, 'session/close'),
        'session/close must not be sent when the agent does not advertise it');
    CheckEquals('', F.Transport.CallbackFailure, 'in-process agent script errors');
  finally
    F.Free;
  end;
end;

procedure Test_Scl04_SessionCloseOnlyWhenAdvertised;
begin
  RunCloseCapability(True);
  RunCloseCapability(False);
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
begin
  Prompter := nil;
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
            { Ends with the disconnect error when the agent stops. }
          end;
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
      { Stop fails the held prompt so the thread can be joined before the
        agent frees the session. }
      F.Agent.Stop;
      JoinThread(Prompter);
    end;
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
  RegisterTest('SCL-04', 'BUG-08 session/close sent only when sessionCapabilities.close is advertised',
    SUITE_DEFAULT, Test_Scl04_SessionCloseOnlyWhenAdvertised);
  RegisterTest('SCL-05', 'BUG-08 CloseSession from the session''s own callback defers the free',
    SUITE_DEFAULT, Test_Scl05_CloseFromOwnCallbackIsDeferred);
  RegisterTest('SCL-06', 'BUG-08 CloseSession is refused while a prompt runs',
    SUITE_DEFAULT, Test_Scl06_CloseRefusedWhilePromptRuns);
end.
