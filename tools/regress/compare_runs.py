#!/usr/bin/env python3
"""Compare a candidate validation run with a baseline run, test by test.

Both inputs are output folders of tools/windows/validate.cmd (the Windows
validation kit): <run-dir>/environment.json, <run-dir>/results/test-plan.json
and, per planned run <name>, results/runs/<name>/test-run.json,
results/runs/<name>/test-report.json (raw/runs/<name>/ is the fallback) and
FastMM event logs under results|raw/runs/<name>/fastmm/.

    python3 -I tools/regress/compare_runs.py --baseline DIR --candidate DIR
        --known tools/regress/known-failures.json
        [--base-commit SHA] [--candidate-commit SHA]
        [--target-ids ID,ID,...] [--json-out FILE]

Exit code: 0 = no regression found, 1 = regression or unusable candidate,
2 = the two runs cannot be compared (input error, different configuration,
unusable baseline, commit binding wrong).

Verdicts (also in --json-out):
  ALL_PASS                         every candidate test passed, nothing retained
  NO_REGRESSION_WITH_RETAINED      no regression, but listed known failures /
                                   skips or pending-fix failures remain. This
                                   is NOT "all tests passed".
  REGRESSION                       at least one blocking finding
  NOT_COMPARABLE                   exit code 2

What blocks (exit 1), each reported with the test id or run name:
  * candidate run not started, timed out, terminated, runner exit code 2,
    report missing / not JSON / wrong schema / no tests / summary counts
    that differ from the tests array / duplicate ids / invalid result values,
    runner exit code that contradicts its own report (CONTRACT section 2);
  * any FastMM event log in a candidate run (never exempted);
  * a candidate test whose message names EAccessViolation, EInvalidPointer,
    EOutOfMemory or a memory fault (never exempted, not even if listed);
  * a test id present in the baseline run but missing in the candidate run;
  * a new test id (not in the baseline) that does not PASS;
  * a test that is FAIL or SKIP in the candidate and PASS in the baseline;
  * a test that is FAIL or SKIP in both runs but not listed in --known for
    this configuration (pending-fix FAILs present in both runs are retained
    without a listing: that suite is expected to fail by contract);
  * a test that is FAIL in the baseline and SKIP in the candidate (or the
    other way round) unless listed with that candidate status;
  * --target-ids: a target id that is missing or does not PASS.

The comparison is bound to commits: environment.json must name a 40-hex git
commit with a clean work tree for both runs, the two runs must have the same
platform, configuration, FastMM mode, suite selection and strict switches,
and --base-commit / --candidate-commit, when given, must match.

The tool only reads files. It does not run tests, and a NO_REGRESSION verdict
says nothing about tests that were not run in both folders.
"""
import argparse
import json
import os
import re
import sys

REPORT_SCHEMA = 'acp-test-report/1'
KNOWN_SCHEMA = 'acp-known-failures/1'
FASTMM_RE = re.compile(r'(?i)_MemoryManager_EventLog\.txt$')
MEMORY_FAULT_RE = re.compile(r'EAccessViolation|EInvalidPointer|EOutOfMemory|'
                             r'memory fault|Access violation', re.IGNORECASE)
HEX40 = re.compile(r'^[0-9a-f]{40}$')


class InputError(Exception):
    """The runs cannot be compared (exit 2)."""


def read_json(path):
    with open(path, 'r', encoding='utf-8-sig') as f:
        return json.load(f)


def get(obj, *keys, default=None):
    for k in keys:
        if not isinstance(obj, dict) or k not in obj:
            return default
        obj = obj[k]
    return obj


def run_file(run_dir, name, file_name):
    for sub in ('results', 'raw'):
        p = os.path.join(run_dir, sub, 'runs', name, file_name)
        if os.path.isfile(p):
            return p
    return None


def fastmm_logs(run_dir, name):
    found = []
    for sub in ('results', 'raw'):
        d = os.path.join(run_dir, sub, 'runs', name, 'fastmm')
        if not os.path.isdir(d):
            continue
        for root, _dirs, files in os.walk(d):
            for fn in files:
                if FASTMM_RE.search(fn):
                    found.append(fn)
        if found:
            break   # results/ is the sanitised copy of raw/: do not count twice
    return sorted(set(found))


def read_report(path):
    """Returns (tests_by_id, problems). tests_by_id: id -> dict."""
    problems = []
    if path is None:
        return None, ['test-report.json was not produced']
    try:
        obj = read_json(path)
    except (OSError, ValueError) as e:
        return None, ['test-report.json is not valid JSON (%s)' % type(e).__name__]
    if not isinstance(obj, dict):
        return None, ['test-report.json is not a JSON object']
    if obj.get('schema') != REPORT_SCHEMA:
        problems.append("unexpected schema %r (expected %s)" % (obj.get('schema'), REPORT_SCHEMA))
    tests = obj.get('tests')
    if not isinstance(tests, list):
        return None, problems + ['report has no "tests" array']
    if not tests:
        problems.append('report lists no tests (empty report)')
    by_id = {}
    counts = {'PASS': 0, 'FAIL': 0, 'SKIP': 0}
    for t in tests:
        tid = str(get(t, 'id', default='') or '')
        res = str(get(t, 'result', default='') or '').upper()
        if not tid:
            problems.append('a test entry has no id')
            continue
        if res not in counts:
            problems.append('test %s has invalid result %r' % (tid, res))
            res = 'FAIL'
        if tid in by_id:
            problems.append('duplicate test id %s' % tid)
        counts[res] += 1
        by_id[tid] = {'id': tid, 'result': res,
                      'suite': str(get(t, 'suite', default='') or '').lower(),
                      'message': str(get(t, 'message', default='') or '')}
    summary = obj.get('summary')
    if not isinstance(summary, dict):
        problems.append('report has no "summary" object')
    else:
        s = (summary.get('pass'), summary.get('fail'), summary.get('skip'))
        if s != (counts['PASS'], counts['FAIL'], counts['SKIP']):
            problems.append('summary counts %s differ from the tests array %s' %
                            (s, (counts['PASS'], counts['FAIL'], counts['SKIP'])))
    return by_id, problems


def load_run_dir(run_dir):
    env_path = os.path.join(run_dir, 'environment.json')
    plan_path = os.path.join(run_dir, 'results', 'test-plan.json')
    if not os.path.isfile(env_path):
        raise InputError('%s: environment.json is missing' % run_dir)
    if not os.path.isfile(plan_path):
        raise InputError('%s: results/test-plan.json is missing' % run_dir)
    try:
        env = read_json(env_path)
        plan = read_json(plan_path)
    except (OSError, ValueError) as e:
        raise InputError('%s: cannot read environment/plan (%s)' % (run_dir, e))
    runs = {}
    for pr in plan.get('runs') or []:
        name = pr.get('name')
        if not name:
            continue
        info_path = os.path.join(run_dir, 'results', 'runs', name, 'test-run.json')
        info = None
        if os.path.isfile(info_path):
            try:
                info = read_json(info_path)
            except (OSError, ValueError):
                info = 'unreadable'
        tests, problems = read_report(run_file(run_dir, name, 'test-report.json'))
        runs[name] = {'name': name, 'suites': list(pr.get('suites') or []),
                      'runner_strict': bool(pr.get('runner_strict')),
                      'info': info, 'tests': tests, 'problems': problems,
                      'fastmm': fastmm_logs(run_dir, name)}
    return {'dir': run_dir, 'env': env, 'plan': plan, 'runs': runs}


def config_of(run):
    env = run['env']
    plan = run['plan']
    return {
        'platform': get(env, 'build', 'platform'),
        'configuration': get(env, 'build', 'configuration'),
        'fastmm_mode': get(env, 'fastmm', 'mode'),
        'suites': plan.get('suites'),
        'strict_pending': bool(plan.get('strict_pending')),
        'strict': bool(plan.get('strict')),
        'runs': sorted(run['runs'].keys()),
    }


def commit_of(run, label, expected):
    commit = str(get(run['env'], 'git', 'commit', default='') or '').lower()
    if not HEX40.match(commit):
        raise InputError('%s run: environment.json has no 40-hex git commit' % label)
    if get(run['env'], 'git', 'clean') is not True:
        raise InputError('%s run: the work tree was not clean, so the run is not '
                         'bound to commit %s' % (label, commit))
    if expected and commit != expected.lower():
        raise InputError('%s run: commit %s is not the expected %s' % (label, commit, expected))
    return commit


def load_known(path, config_key):
    """Returns {(id, status): reason} for this configuration."""
    if not path:
        return {}
    try:
        obj = read_json(path)
    except (OSError, ValueError) as e:
        raise InputError('--known: cannot read %s (%s)' % (path, e))
    if obj.get('schema') != KNOWN_SCHEMA:
        raise InputError('--known: schema must be %s' % KNOWN_SCHEMA)
    known = {}
    for e in obj.get('entries') or []:
        tid, status = e.get('id'), str(e.get('status', '')).upper()
        reason, configs = e.get('reason'), e.get('configs')
        if not tid or status not in ('FAIL', 'SKIP') or not reason or not isinstance(configs, list):
            raise InputError('--known: every entry needs id, status FAIL|SKIP, '
                             'reason and an explicit configs list (no wildcards): %r' % e)
        if any('*' in str(c) for c in configs):
            raise InputError('--known: wildcards are not allowed in configs: %r' % e)
        if config_key in configs:
            known[(tid, status)] = reason
    return known


def check_candidate_run(r, findings):
    """Single-run checks on a candidate run (mirrors the kit's Get-AcpVerdict)."""
    name = r['name']
    info = r['info']
    if not isinstance(info, dict):
        findings.append(('run', name, 'no readable test-run.json: the run did not happen'))
        return False
    if info.get('not_run_reason'):
        findings.append(('run', name, 'not run: %s' % info['not_run_reason']))
    if not info.get('started'):
        findings.append(('run', name, 'runner was not started'))
        return False
    if info.get('timed_out'):
        findings.append(('run', name, 'runner timed out and was terminated (not a normal exit)'))
    if info.get('terminated'):
        findings.append(('run', name, 'runner was terminated'))
    code = info.get('runner_exit_code')
    if code == 2:
        findings.append(('run', name, 'runner exit code 2 (runner error)'))
    if r['tests'] is None:
        for p in r['problems']:
            findings.append(('run', name, p))
        return False
    for p in r['problems']:
        findings.append(('run', name, 'report: %s' % p))
    fails = skips = non_pending_fails = 0
    for t in r['tests'].values():
        if t['suite'] not in r['suites']:
            findings.append(('test', t['id'], 'run %s reports a test of suite %r that was not '
                             'requested' % (name, t['suite'])))
        if t['result'] == 'FAIL':
            fails += 1
            if t['suite'] != 'pending-fix':
                non_pending_fails += 1
        elif t['result'] == 'SKIP':
            skips += 1
    if isinstance(code, int) and code != 2 and not info.get('timed_out'):
        if r['runner_strict']:
            expected = 1 if fails + skips > 0 else 0
        else:
            expected = 1 if non_pending_fails > 0 else 0
        if code != expected:
            findings.append(('run', name, 'runner exit code %s contradicts its report '
                             '(expected %s)' % (code, expected)))
    elif not isinstance(code, int) and not info.get('timed_out'):
        findings.append(('run', name, 'test-run.json has no runner exit code'))
    for log in r['fastmm']:
        findings.append(('run', name, 'FastMM event log %s (never exempted)' % log))
    for t in r['tests'].values():
        if MEMORY_FAULT_RE.search(t['message']):
            findings.append(('test', t['id'], 'memory fault in the outcome message (never '
                             'exempted): %s' % t['message'][:200]))
    return True


def compare(base, cand, known, target_ids):
    findings = []     # (kind, id/run, text): every entry blocks
    retained = []     # (id, status, reason)
    notes = []
    for name in sorted(cand['runs']):
        cr = cand['runs'][name]
        br = base['runs'].get(name)
        if br is None:
            raise InputError('run %s is in the candidate plan but not in the baseline plan' % name)
        usable = check_candidate_run(cr, findings)
        if br['tests'] is None or not isinstance(br['info'], dict) or not br['info'].get('started'):
            raise InputError('baseline run %s has no usable report: nothing to compare against' % name)
        if br['info'].get('timed_out'):
            raise InputError('baseline run %s timed out: nothing to compare against' % name)
        for log in br['fastmm']:
            notes.append('baseline run %s has FastMM log %s (baseline problem, recorded)' % (name, log))
        if not usable:
            continue
        bt, ct = br['tests'], cr['tests']
        for tid in sorted(set(bt) - set(ct)):
            findings.append(('test', tid, 'in baseline run %s (%s) but missing in the candidate'
                             % (name, bt[tid]['result'])))
        for tid in sorted(set(ct) - set(bt)):
            t = ct[tid]
            if t['result'] == 'PASS':
                notes.append('new test %s passes' % tid)
            elif (tid, t['result']) in known:
                retained.append((tid, t['result'], known[(tid, t['result'])]))
            else:
                findings.append(('test', tid, 'new test is %s (new tests are compared too, '
                                 'not ignored)' % t['result']))
        for tid in sorted(set(ct) & set(bt)):
            c, b = ct[tid]['result'], bt[tid]['result']
            if c == 'PASS':
                if b != 'PASS':
                    notes.append('%s: %s in the baseline, PASS now' % (tid, b))
                continue
            if b == 'PASS':
                findings.append(('test', tid, 'PASS in the baseline, %s in the candidate' % c))
            elif (tid, c) in known:
                if b != c:
                    findings.append(('test', tid, '%s in the baseline, %s in the candidate '
                                     '(listed status is %s only)' % (b, c, c)))
                else:
                    retained.append((tid, c, known[(tid, c)]))
            elif c == 'FAIL' and b == 'FAIL' and ct[tid]['suite'] == 'pending-fix':
                retained.append((tid, c, 'pending-fix suite (expected to fail by contract)'))
            else:
                findings.append(('test', tid, '%s in both runs but not listed in --known for '
                                 'this configuration' % c if b == c else
                                 '%s in the baseline, %s in the candidate, not listed' % (b, c)))
    all_cand = {}
    for r in cand['runs'].values():
        if r['tests']:
            all_cand.update(r['tests'])
    for tid in target_ids:
        if tid not in all_cand:
            findings.append(('target', tid, 'target test was not run in the candidate'))
        elif all_cand[tid]['result'] != 'PASS':
            findings.append(('target', tid, 'target test is %s' % all_cand[tid]['result']))
    return findings, retained, notes


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--baseline', required=True)
    ap.add_argument('--candidate', required=True)
    ap.add_argument('--known', default=None)
    ap.add_argument('--base-commit', default=None)
    ap.add_argument('--candidate-commit', default=None)
    ap.add_argument('--target-ids', default='')
    ap.add_argument('--json-out', default=None)
    a = ap.parse_args(argv)
    result = {'schema': 'acp-run-comparison/1', 'baseline': a.baseline, 'candidate': a.candidate}
    try:
        base = load_run_dir(a.baseline)
        cand = load_run_dir(a.candidate)
        result['baseline_commit'] = commit_of(base, 'baseline', a.base_commit)
        result['candidate_commit'] = commit_of(cand, 'candidate', a.candidate_commit)
        bc, cc = config_of(base), config_of(cand)
        if bc != cc:
            raise InputError('the runs have different configurations: baseline %s, candidate %s'
                             % (bc, cc))
        result['config'] = cc
        key = '%s/%s' % (cc['platform'], cc['configuration'])
        known = load_known(a.known, key)
        targets = [t for t in a.target_ids.split(',') if t.strip()]
        findings, retained, notes = compare(base, cand, known, targets)
    except InputError as e:
        result.update({'verdict': 'NOT_COMPARABLE', 'exit_code': 2, 'error': str(e)})
        print('NOT_COMPARABLE: %s' % e)
        if a.json_out:
            with open(a.json_out, 'w', encoding='utf-8') as f:
                json.dump(result, f, indent=1)
        return 2
    if findings:
        verdict, code = 'REGRESSION', 1
    elif retained:
        verdict, code = 'NO_REGRESSION_WITH_RETAINED', 0
    else:
        verdict, code = 'ALL_PASS', 0
    result.update({'verdict': verdict, 'exit_code': code,
                   'findings': [{'kind': k, 'id': i, 'text': t} for k, i, t in findings],
                   'retained': [{'id': i, 'status': s, 'reason': r} for i, s, r in retained],
                   'notes': notes})
    print('%s (config %s/%s, baseline %s, candidate %s)' % (
        verdict, result['config']['platform'], result['config']['configuration'],
        result['baseline_commit'][:12], result['candidate_commit'][:12]))
    for k, i, t in findings:
        print('  BLOCK %-6s %s: %s' % (k, i, t))
    for i, s, r in retained:
        print('  KEPT  %s %s: %s' % (s, i, r))
    for n in notes:
        print('  note  %s' % n)
    if verdict == 'NO_REGRESSION_WITH_RETAINED':
        print('  (no regression against the baseline; this is not "all tests passed")')
    if a.json_out:
        with open(a.json_out, 'w', encoding='utf-8') as f:
            json.dump(result, f, indent=1)
    return code


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
