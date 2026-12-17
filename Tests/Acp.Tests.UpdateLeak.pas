unit Acp.Tests.UpdateLeak;

{ BUG-19 regression tests: every session/update writes one audit
  session_event entry; the payload built for that entry must be released.

  Leak detection:
  - Default build (Delphi's built-in memory manager): UPD-02 compares the
    number of allocated heap blocks before and after a batch of updates
    (System.GetMemoryManagerState). A per-update leak shows up as growth
    proportional to the batch size. This is a heuristic, not a leak report.
  - ACP_FASTMM_FULLDEBUG build: the built-in manager is replaced, so its
    block counts say nothing; UPD-02 then only drives the updates and the
    leak is reported by FastMM's leak report at process exit. That report
    covers the whole process: only a run with --isolate, where the runner
    keeps one FastMM event log per child (see Acp.TestFramework), ties it
    to this test.

  Both tests end with TAgentFixture.Finish: an exception swallowed on the
  agent's reader thread (logged at llError) fails the test. The product
  logs nothing per session/update, so the recording logger does not add
  heap growth to UPD-02's measurement. }

interface

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, Acp.TestFramework,
  Acp.Events, Acp.Session, Acp.SessionTestHarness;

type
  { Counts events without storing anything (storing would look like growth). }
  TEventCounter = class
  private
    FCount: Integer;
  public
    procedure Attach(Session: TAcpSession);
    function Count: Integer;
  end;

procedure TEventCounter.Attach(Session: TAcpSession);
begin
  Session.OnEvent :=
    procedure(const Event: TAcpEvent)
    begin
      TInterlocked.Increment(FCount);
    end;
end;

function TEventCounter.Count: Integer;
begin
  Result := TInterlocked.CompareExchange(FCount, 0, 0);
end;

{ Push Count agent_message_chunk updates for SessionId and wait until all of
  them have reached OnEvent. The audit entry of an update is written before
  its OnEvent call, so all audit writes are done when this returns. }
procedure PushUpdates(F: TAgentFixture; Counter: TEventCounter;
  const SessionId: string; Count: Integer);
var
  I, Target: Integer;
  LocalCounter: TEventCounter;
begin
  LocalCounter := Counter;
  Target := LocalCounter.Count + Count;
  for I := 1 to Count do
    F.Script.SendSessionUpdate(SessionId, AgentMessageChunk('chunk ' + IntToStr(I)));
  Check(WaitUntil(
    function: Boolean
    begin
      Result := LocalCounter.Count >= Target;
    end, 60000), IntToStr(Count) + ' updates were not all delivered');
end;

{$IFNDEF ACP_FASTMM_FULLDEBUG}
function AllocatedBlocks: Int64;
var
  State: TMemoryManagerState;
  I: Integer;
begin
  GetMemoryManagerState(State);
  Result := Int64(State.AllocatedMediumBlockCount) +
    Int64(State.AllocatedLargeBlockCount);
  for I := Low(State.SmallBlockTypeStates) to High(State.SmallBlockTypeStates) do
    Inc(Result, Int64(State.SmallBlockTypeStates[I].AllocatedBlockCount));
end;
{$ENDIF}

procedure Test_Upd01_OneAuditEntryPerUpdate;
const
  N = 50;
var
  F: TAgentFixture;
  Counter: TEventCounter;
  Session: TAcpSession;
  Before: Int64;
begin
  Counter := TEventCounter.Create;
  try
    F := TAgentFixture.Create(TestTempDir, TestTempDir);
    try
      F.Start;
      Session := F.Agent.NewSession(TestTempDir);
      Counter.Attach(Session);
      Check(Assigned(F.Agent.AuditLog), 'audit log enabled');
      Before := F.Agent.AuditLog.EntryCount;
      PushUpdates(F, Counter, Session.SessionId, N);
      CheckEquals(N, Counter.Count, 'OnEvent calls');
      CheckEquals(N, F.Agent.AuditLog.EntryCount - Before,
        'one audit session_event entry per session/update');
      CheckEquals(0, F.Agent.AuditLog.WriteErrors, 'audit write errors');
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Counter.Free;
  end;
end;

procedure Test_Upd02_UpdatePayloadReleased;
const
  WARMUP = 50;
  N = 1000;
{$IFNDEF ACP_FASTMM_FULLDEBUG}
  { A leaked payload costs several blocks per update (object, member list,
    pairs, strings); without a leak the growth is a small constant. }
  MAX_GROWTH = N div 4;
{$ENDIF}
var
  F: TAgentFixture;
  Counter: TEventCounter;
  Session: TAcpSession;
{$IFNDEF ACP_FASTMM_FULLDEBUG}
  Blocks0, Blocks1: Int64;
{$ENDIF}
begin
  Counter := TEventCounter.Create;
  try
    F := TAgentFixture.Create(TestTempDir, TestTempDir);
    try
      F.Start;
      Session := F.Agent.NewSession(TestTempDir);
      Counter.Attach(Session);
      Check(Assigned(F.Agent.AuditLog), 'audit log enabled');

      { Warm-up grows queues and buffers to their working size; the trailing
        single update makes sure the previous ones are completely done. }
      PushUpdates(F, Counter, Session.SessionId, WARMUP);
      PushUpdates(F, Counter, Session.SessionId, 1);
{$IFNDEF ACP_FASTMM_FULLDEBUG}
      Blocks0 := AllocatedBlocks;
{$ENDIF}
      PushUpdates(F, Counter, Session.SessionId, N);
      PushUpdates(F, Counter, Session.SessionId, 1);
{$IFNDEF ACP_FASTMM_FULLDEBUG}
      Blocks1 := AllocatedBlocks;
      Check(Blocks1 - Blocks0 < MAX_GROWTH,
        Format('heap grew by %d blocks over %d session/update messages',
          [Blocks1 - Blocks0, N + 1]));
{$ELSE}
      { FullDebugMode: the leak report at exit is the assertion. }
      CheckEquals(WARMUP + N + 2, Counter.Count, 'updates delivered');
{$ENDIF}
      F.Finish;
    finally
      F.Free;
    end;
  finally
    Counter.Free;
  end;
end;

initialization
  RegisterTest('UPD-01', 'BUG-19 one audit session_event entry per session/update',
    SUITE_DEFAULT, Test_Upd01_OneAuditEntryPerUpdate);
  RegisterTest('UPD-02', 'BUG-19 session/update audit payload is released (no per-update heap growth)',
    SUITE_DEFAULT, Test_Upd02_UpdatePayloadReleased);
end.
