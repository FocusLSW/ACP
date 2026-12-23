#!/usr/bin/env python3
"""Exhaustive interleaving model of the JSON-RPC peer's lifetime against calls
on sessions (TAcpAgent.Stop versus Prompt / Cancel / SetConfigOption).

    python3 -I tools/model/peer_lifetime.py [--callers N] [--verbose]

This is a MODEL, written by reading ACP/Acp.Session.pas and
ACP/Acp.JsonRpc.pas. It does not run Delphi code. It checks the locking
protocol, not the Pascal that implements it: a mistake in transcribing the
code into the model is not detected here.

Two variants are explored, each with N caller threads and one Stop thread,
over every interleaving of their atomic steps (a step under FSessionsLock is
one atomic step):

  before  (the code before the fix): a call reads FAgent.FPeer without any
          registration and uses it; Stop stops the peer and frees it at once
          (FreeAndNil).
  after   (the fix): a call takes the peer under FSessionsLock (refused when
          Stop has begun), uses it and gives it back; Stop marks the peer
          closed under the lock, stops it, and frees it only when no call
          holds it, otherwise the last call frees it on release.

A call's use of the peer is modelled as: enter the send path (touches peer
memory), register its pending request, then either push its line (refused
if the peer is stopping) or, once pushed, wait until its request is answered
or failed by Stop (the agent in this model never answers), then leave the
send path (touches peer memory). Stop's "stop the peer" step sets the
stopping flag and fails every registered request, which wakes the waiters.

Properties checked in every reachable state / at every end state:
  P1  no step touches a freed peer (use after free);
  P2  no call dereferences a nil peer;
  P3  the peer is freed exactly once by the end (no double free, no leak);
  P4  no deadlock: from every state some thread can move until all are done
      (a waiting call is always woken because Stop fails its request);
  P5  every call ends with a defined outcome (answered, refused or failed).

Exit code 0 when the "after" variant satisfies every property AND the
"before" variant violates P1 or P2 AND two deliberately broken versions of
the fix (no refusal after Stop; Stop frees the peer even while a call holds
it) are caught. The model must be able to see a defect, otherwise a clean
result proves nothing.
"""
import argparse
import sys
from collections import deque

# ---------------------------------------------------------------------------
# State: a tuple, so that it can be hashed.
#   shared = (peer, freed_count, stopping, closed, users, retired, pending)
#     peer: 'P' (allocated) | None (FPeer is nil)
#     alive: whether the peer object is still allocated
#   callers: tuple of (pc, local_peer, outcome)
#   stopper: (pc, local_peer)
# ---------------------------------------------------------------------------


def initial(n):
    shared = dict(fpeer='P', alive=True, freed=0, stopping=False, closed=False,
                  users=0, retired=False, pending=frozenset(), failed=frozenset())
    return freeze(shared, tuple(('start', None, None) for _ in range(n)), ('start', None))


def freeze(shared, callers, stopper):
    return (tuple(sorted(shared.items())), callers, stopper)


def thaw(state):
    return dict(state[0]), list(state[1]), state[2]


class Violation(Exception):
    pass


def touch(shared, local):
    """A step that reads or writes the peer object through `local`."""
    if local is None:
        raise Violation('P2 nil peer dereferenced')
    if not shared['alive']:
        raise Violation('P1 freed peer used')


def free_peer(shared):
    if not shared['alive']:
        raise Violation('P3 double free of the peer')
    shared['alive'] = False
    shared['freed'] += 1


# ---- caller steps --------------------------------------------------------

def caller_step(variant, shared, i, c):
    """Returns the new caller tuple, or None if the caller cannot move."""
    pc, local, outcome = c
    if pc == 'start':
        if variant == 'before':
            # RunPrompt: FAgent.FPeer.SendRequest(...): unsynchronised read
            return ('enter', 'P' if shared['fpeer'] else None, None)
        # AcquirePeer under FSessionsLock (atomic)
        if variant == 'mutant-no-refuse':
            if shared['fpeer'] is None:
                return ('enter', None, None)   # forgot the closed check: reads nil
            shared['users'] += 1
            return ('enter', 'P', None)
        if shared['closed'] or shared['fpeer'] is None:
            return ('done', None, 'refused')
        shared['users'] += 1
        return ('enter', 'P', None)
    if pc == 'enter':
        touch(shared, local)          # GenerateId, Pending.Create
        return ('register', local, None)
    if pc == 'register':
        touch(shared, local)          # FPendingLock + FPendingRequests.Add
        shared['pending'] = shared['pending'] | {i}
        return ('push', local, None)
    if pc == 'push':
        touch(shared, local)          # SendJson: FStopping check, PushItem
        if shared['stopping']:
            return ('unregister', local, 'refused')
        return ('wait', local, None)
    if pc == 'wait':
        # Pending.Wait: blocked until its request is failed by Stop (no answer)
        if i in shared['failed']:
            return ('leave', local, 'failed')
        return None
    if pc == 'unregister':
        touch(shared, local)          # remove the pending entry under FPendingLock
        shared['pending'] = shared['pending'] - {i}
        return ('leave', local, outcome)
    if pc == 'leave':
        # SendRequest's wait loop reads FLastActivityTick between slices; on
        # return it only touches its own Pending object.
        touch(shared, local)
        return ('release', local, outcome)
    if pc == 'release':
        if variant == 'before':
            return ('done', None, outcome)
        # ReleasePeer under FSessionsLock, free outside it (modelled atomic:
        # nothing else can reach a retired peer)
        shared['users'] -= 1
        if shared['users'] == 0 and shared['retired']:
            shared['retired'] = False
            free_peer(shared)
        return ('done', None, outcome)
    return None


# ---- stopper steps -------------------------------------------------------

def stopper_step(variant, shared, s):
    pc, local = s
    if variant == 'before':
        if pc == 'start':
            return ('stop_peer', 'P')
        if pc == 'stop_peer':
            touch(shared, local)
            shared['stopping'] = True                 # FStopping, close, shutdown, join
            shared['failed'] = shared['failed'] | shared['pending']   # FailAllPending
            shared['pending'] = frozenset()
            return ('free', local)
        if pc == 'free':
            shared['fpeer'] = None                    # FreeAndNil(FPeer)
            free_peer(shared)
            return ('done', None)
        return None
    if pc == 'start':
        # under FSessionsLock: claim, close, take FPeer, nil it
        shared['closed'] = True
        p = shared['fpeer']
        shared['fpeer'] = None
        return ('stop_peer', p)
    if pc == 'stop_peer':
        touch(shared, local)
        shared['stopping'] = True
        shared['failed'] = shared['failed'] | shared['pending']
        shared['pending'] = frozenset()
        return ('decide', local)
    if pc == 'decide':
        # under FSessionsLock: free now, or retire for the last user
        if shared['users'] == 0 or variant == 'mutant-free-at-once':
            free_peer(shared)
        else:
            shared['retired'] = True
        return ('done', None)
    return None


def successors(variant, state):
    shared0, callers0, stopper0 = thaw(state)
    out = []
    for i in range(len(callers0)):
        shared, callers, stopper = thaw(state)
        try:
            nc = caller_step(variant, shared, i, callers[i])
        except Violation as v:
            out.append(('violation', 'caller %d at %s: %s' % (i, callers[i][0], v)))
            continue
        if nc is not None:
            callers[i] = nc
            out.append(('state', freeze(shared, tuple(callers), stopper)))
    shared, callers, stopper = thaw(state)
    try:
        ns = stopper_step(variant, shared, stopper)
    except Violation as v:
        out.append(('violation', 'stopper at %s: %s' % (stopper[0], v)))
        ns = None
    if ns is not None:
        out.append(('state', freeze(shared, tuple(callers), ns)))
    return out


def explore(variant, n):
    start = initial(n)
    seen = {start}
    queue = deque([start])
    violations = set()
    ends = 0
    outcomes = set()
    while queue:
        st = queue.popleft()
        succ = successors(variant, st)
        shared, callers, stopper = thaw(st)
        all_done = all(c[0] == 'done' for c in callers) and stopper[0] == 'done'
        if all_done:
            ends += 1
            if shared['freed'] != 1:
                violations.add('P3 peer freed %d times at the end' % shared['freed'])
            for c in callers:
                if c[2] not in ('refused', 'failed', 'answered'):
                    violations.add('P5 call ended without a defined outcome: %r' % (c,))
                outcomes.add(c[2])
            continue
        moves = [s for kind, s in succ if kind == 'state']
        for kind, s in succ:
            if kind == 'violation':
                violations.add(s)
        if not moves and not any(kind == 'violation' for kind, _ in succ):
            violations.add('P4 deadlock: no thread can move in %r' % (st,))
        for s in moves:
            if s not in seen:
                seen.add(s)
                queue.append(s)
    return {'states': len(seen), 'end_states': ends, 'violations': sorted(violations),
            'outcomes': sorted(o for o in outcomes if o)}


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('--callers', type=int, default=2)
    ap.add_argument('--verbose', action='store_true')
    a = ap.parse_args(argv)
    ok = True
    results = {}
    for variant in ('before', 'after', 'mutant-no-refuse', 'mutant-free-at-once'):
        r = explore(variant, a.callers)
        results[variant] = r
        kinds = sorted({v.split(' ')[0] if v.startswith('P') else v.split(': ')[-1].split(' ')[0]
                        for v in r['violations']})
        print('%-19s callers=%d states=%d end_states=%d violations=%d %s outcomes=%s' % (
            variant, a.callers, r['states'], r['end_states'], len(r['violations']),
            kinds, r['outcomes']))
        if a.verbose:
            for v in r['violations'][:20]:
                print('   ', v)
    before_sees_defect = any(('P1' in v) or ('P2' in v) for v in results['before']['violations'])
    after_clean = not results['after']['violations']
    print('model sees the defect in "before": %s' % before_sees_defect)
    print('"after" satisfies P1-P5: %s' % after_clean)
    mutants_seen = all(results[m]['violations'] for m in ('mutant-no-refuse', 'mutant-free-at-once'))
    print('both deliberately broken variants of the fix are caught: %s' % mutants_seen)
    ok = before_sees_defect and after_clean and mutants_seen
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
