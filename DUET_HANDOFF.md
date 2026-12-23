# Duet handoff: queue-full remediation

This branch is a development handoff, not a release. Overall release verdict remains **NO-GO**.

## Code baseline

- Integration baseline: `29c24b8`.
- Deferred session release: `995aa4c`, with subsequent test/documentation changes through `f362cea`.
- Queue regression tests: `c826060` (`WQ-01` through `WQ-06`).
- Queue fix: `c4cd3ddb43500f76e8b012588d9dd745a4d4ebb8`.

The queue fix checks `TThreadedQueue.PushItem`: a full queue raises `EAcpTransportError`, shutdown raises `EAcpDisconnectedError`. A normal return means accepted into the bounded queue, not guaranteed delivery. Capacity and existing timeout remain unchanged.

## Validation summary and limits

Local Windows/Delphi 12 validation reported three red/green repetitions for Win64 Debug and FullDebug: unfixed WQ-01/02/05/06 fail, WQ-03/04 pass; fixed WQ-01..06 pass. An independent clean-source rebuild of c4cd3dd passed all six tests in both configurations (12/12), with no FullDebug EventLog files. Independent reruns used a separate process per test without the runner's --isolate option because its temporary child report path was not writable in that environment.

Original regression JSON was independently inspected: Win64 FullDebug and Win32 Debug retain T23 and FA2-S05 failures; Win64 Debug retains FA2-S05. The baseline also showed intermittent LFS-13 failure; this has not been attributed to or claimed fixed by the queue change. The independent reviewer did not rerun the entire regression matrix.

Raw local evidence is not included in this public branch. Historical binary hashes were taken after rebuilding, and do not establish the exact bytes used in historical runs. Release, Delphi 11.3, symbolic-link scenarios, and real-backend end-to-end testing of this fixed build remain unverified. Earlier real-backend testing used 29c24b8.

## Deferred review findings

1. `scripts/queue_verify.py` in the local evidence harness ignores full-suite return values and does not implement the claimed baseline failure-set comparison. A future shared validation driver must compare failure sets and reject injected new failures. That local harness is not included here; do not infer zero regressions from its `UNEXPECTED: 0` alone.
2. `Tests/Acp.Tests.WriterQueue.pas`, `TGatedTransport.SendLine`: check the result of `FGate.WaitFor(WAIT_MS)` and fail explicitly on timeout. A timeout must not act as a successful gate release.
3. WQ-05 opens the transport gate before Stop. It does not establish Stop behavior while the writer remains blocked or while producers wait in PushItem. Narrow the claim or add a deterministic overlap test.
4. Product/test comments claiming a successful send will necessarily reach the transport are too strong. Document enqueue success and ordering precisely, preserving shutdown and transport-failure limits.

Other open queue behavior: Stop discards accepted-but-unwritten messages without reporting their count; the nominal 1 ms rejected-push timeout can take approximately 15 ms on Windows; the raw-message hook runs before enqueue and sees rejected attempts. These behaviors were not changed or approved for redesign.

## Proposed next task

Prioritize `prompt-races-stop`: reproduce a Prompt entering concurrently with Stop, identify the lifetime race, and propose a minimal fix with deterministic red/green tests. The existing stress evidence still shows access violations and resource growth. Preserve genuine failures and do not whitelist AVs. First inspect the existing lifecycle tests and shutdown implementation; do not repeat completed CloseSession or queue-full work.

The deferred test and documentation findings above can be addressed without changing the public protocol. Major lifetime, public API, or protocol changes require an owner decision. Other previously tracked release blockers remain open; this handoff does not close them or disclose private security details.

## Scope

Work on a separate development branch. Do not merge to main, publish a release, change global configuration, or start external model services without further authorization. Produce commits, reproducible commands, actual exit codes, and clear tested/not-tested boundaries. Remote synchronization of this handoff is authorized; subsequent pushes or merges need their own task authorization.

## Detailed next-stage task

Read [DUET_NEXT_TASK.md](DUET_NEXT_TASK.md) for the full phased assignment, acceptance criteria, decision boundaries, and release-readiness roadmap.
