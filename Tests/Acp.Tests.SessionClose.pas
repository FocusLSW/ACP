unit Acp.Tests.SessionClose;

{ BUG-08 regression tests: a session closed by the client must not be freed
  a second time by TAcpAgent.Destroy, and a session/update that arrives for
  it afterwards must not reach the released object.

  The current code has no client-side close API; the only way a client can
  "close" a session is Session.Free, which is what InteractiveACPClient's
  /new does. These tests reproduce exactly that and are registered in
  SUITE_PENDING_FIX: they are expected to FAIL before the fix (double free:
  EInvalidPointer / access violation / FastMM report; run them with
  --isolate, a heap error can take the test process down). }

interface

implementation

uses
  System.SysUtils, System.Classes, Acp.TestFramework, Acp.Session,
  Acp.SessionTestHarness;

procedure Test_Scl01_ClientCloseThenAgentFree;
var
  F: TAgentFixture;
  Session: TAcpSession;
begin
  F := TAgentFixture.Create(TestTempDir, TestTempDir);
  try
    F.Start;
    Session := F.Agent.NewSession(TestTempDir);
    { What InteractiveACPClient /new does today. }
    Session.Free;
    Session := F.Agent.NewSession(TestTempDir);
    Check(Session <> nil, 'second session created');
    F.Agent.Stop;
    { Before the fix this frees the first session a second time. }
    FreeAndNil(F.Agent);
    Check(F.Agent = nil, 'agent freed without error');
  finally
    F.Free;
  end;
end;

procedure Test_Scl02_LateUpdateAfterClientClose;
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

      S1.Free;   { client-side close, as InteractiveACPClient /new does }
      S1 := nil;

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
        this count is deterministic even where a dangling access would be
        swallowed by the dispatch exception handlers: only the marker may
        produce a session_event entry. }
      CheckEquals(1, F.Agent.AuditLog.EntryCount - EntriesBefore,
        'a session/update for a closed session must be treated as unknown');
      CheckEquals(0, Closed.Count,
        'a session/update for a closed session must not be dispatched to it');

      F.Agent.Stop;
      { Not freeing the agent here: before the fix that would also run into
        the double free covered by SCL-01. }
      F.Agent := nil;
    finally
      F.Free;
    end;
  finally
    Live.Free;
    Closed.Free;
  end;
end;

initialization
  RegisterTest('SCL-01', 'BUG-08 session closed by the client, then Agent.Free: no double free',
    SUITE_PENDING_FIX, Test_Scl01_ClientCloseThenAgentFree);
  RegisterTest('SCL-02', 'BUG-08 late session/update after client close is not dispatched',
    SUITE_PENDING_FIX, Test_Scl02_LateUpdateAfterClientClose);
end.
