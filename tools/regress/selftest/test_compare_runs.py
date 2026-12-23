#!/usr/bin/env python3
"""Self-test of tools/regress/compare_runs.py on small synthetic run folders.

    python3 -I tools/regress/selftest/test_compare_runs.py [--keep]

Every case builds a baseline and a candidate folder in the layout that
tools/windows/validate.cmd writes, runs the comparison in a child process
(the real command line) and checks the exit code and verdict. The cases are
the ones DUET_NEXT_TASK.md 4.3 asks for: a genuinely identical result must
pass; a new FAIL, a deleted test, a lost report, an injected FastMM log, a
timeout and the other listed problems must fail. --mutation-test breaks the
comparison on purpose and checks that the self-test notices.
Exit code 0 when every case behaves as expected.
"""
import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(os.path.dirname(HERE), 'compare_runs.py')
KNOWN = os.path.join(os.path.dirname(HERE), 'known-failures.json')
BASE_SHA = '1' * 40
CAND_SHA = '2' * 40

BASE_TESTS = {
    'default': [('WQ-01', 'default', 'PASS'), ('LFS-01', 'default', 'PASS'),
                ('FA2-S05', 'default', 'FAIL'), ('SCL-01', 'default', 'PASS')],
    'pending-fix': [('PF-01', 'pending-fix', 'FAIL'), ('PF-02', 'pending-fix', 'PASS')],
}


def make_run(root, sha, tests, platform='Win64', configuration='Debug', clean=True,
             info_overrides=None, report_override=None, fastmm=None, drop_report=None,
             messages=None):
    os.makedirs(os.path.join(root, 'results'), exist_ok=True)
    env = {'schema': 'acp-validation-environment/1',
           'git': {'available': True, 'commit': sha, 'clean': clean},
           'build': {'platform': platform, 'configuration': configuration},
           'fastmm': {'mode': 'Delphi built-in memory manager (no FullDebugMode)'}}
    plan = {'schema': 'acp-validation-plan/1', 'suites': 'default,pending-fix',
            'strict_pending': False, 'strict': False,
            'runs': [{'name': 'default', 'suites': ['default'], 'runner_strict': True},
                     {'name': 'pending-fix', 'suites': ['pending-fix'], 'runner_strict': False}]}
    with open(os.path.join(root, 'environment.json'), 'w') as f:
        json.dump(env, f)
    with open(os.path.join(root, 'results', 'test-plan.json'), 'w') as f:
        json.dump(plan, f)
    for run in plan['runs']:
        name = run['name']
        d = os.path.join(root, 'results', 'runs', name)
        os.makedirs(d, exist_ok=True)
        lst = tests.get(name, [])
        fails = sum(1 for _i, _s, r in lst if r == 'FAIL')
        skips = sum(1 for _i, _s, r in lst if r == 'SKIP')
        nonpend = sum(1 for _i, s, r in lst if r == 'FAIL' and s != 'pending-fix')
        code = (1 if fails + skips else 0) if run['runner_strict'] else (1 if nonpend else 0)
        info = {'started': True, 'runner_exit_code': code, 'timed_out': False,
                'suites': name, 'runner_strict': run['runner_strict']}
        info.update((info_overrides or {}).get(name, {}))
        with open(os.path.join(d, 'test-run.json'), 'w') as f:
            json.dump(info, f)
        report = {'schema': 'acp-test-report/1', 'program': 'AcpTestSuite.exe',
                  'summary': {'pass': sum(1 for x in lst if x[2] == 'PASS'),
                              'fail': fails, 'skip': skips},
                  'tests': [{'id': i, 'name': i, 'suite': s, 'result': r, 'duration_ms': 1,
                             'assertions': 1,
                             'message': (messages or {}).get(i, '')}
                            for i, s, r in lst]}
        if drop_report == name:
            continue
        text = json.dumps(report)
        if report_override and name in report_override:
            text = report_override[name]
        with open(os.path.join(d, 'test-report.json'), 'w') as f:
            f.write(text)
        if fastmm and name in fastmm:
            os.makedirs(os.path.join(d, 'fastmm'), exist_ok=True)
            with open(os.path.join(d, 'fastmm', fastmm[name]), 'w') as f:
                f.write('FastMM has detected an error\n')


def run_tool(base, cand, extra=()):
    p = subprocess.run([sys.executable, '-I', TOOL, '--baseline', base, '--candidate', cand,
                        '--known', KNOWN, '--json-out', os.path.join(cand, 'cmp.json')] + list(extra),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, universal_newlines=True)
    verdict = None
    try:
        with open(os.path.join(cand, 'cmp.json')) as f:
            verdict = json.load(f).get('verdict')
    except (OSError, ValueError):
        pass
    return p.returncode, verdict, p.stdout


def cases():
    t = copy.deepcopy
    c = []
    c.append(('identical results with a listed known failure pass (not ALL_PASS)',
              {}, {}, 0, 'NO_REGRESSION_WITH_RETAINED', ()))
    tests = t(BASE_TESTS); tests['default'][0] = ('WQ-01', 'default', 'FAIL')
    c.append(('a new FAIL fails', {}, {'tests': tests}, 1, 'REGRESSION', ()))
    tests = t(BASE_TESTS); del tests['default'][1]
    c.append(('a deleted test fails', {}, {'tests': tests}, 1, 'REGRESSION', ()))
    c.append(('a lost report fails', {}, {'drop_report': 'default'}, 1, 'REGRESSION', ()))
    c.append(('an unparseable report fails', {}, {'report_override': {'default': '{"schema":'}},
              1, 'REGRESSION', ()))
    c.append(('an empty report fails', {}, {'report_override': {'default': json.dumps(
        {'schema': 'acp-test-report/1', 'summary': {'pass': 0, 'fail': 0, 'skip': 0}, 'tests': []})}},
        1, 'REGRESSION', ()))
    c.append(('an injected FastMM log fails', {},
              {'fastmm': {'default': 'AcpTestSuite.test-WQ-01_MemoryManager_EventLog.txt'}},
              1, 'REGRESSION', ()))
    c.append(('a timed-out run fails', {}, {'info_overrides': {'default': {'timed_out': True}}},
              1, 'REGRESSION', ()))
    c.append(('runner exit code 2 fails', {}, {'info_overrides': {'default': {'runner_exit_code': 2}}},
              1, 'REGRESSION', ()))
    c.append(('a runner that did not start fails', {},
              {'info_overrides': {'default': {'started': False}}}, 1, 'REGRESSION', ()))
    c.append(('an exit code that contradicts the report fails', {},
              {'info_overrides': {'default': {'runner_exit_code': 0}}}, 1, 'REGRESSION', ()))
    tests = t(BASE_TESTS); tests['default'][1] = ('LFS-01', 'default', 'SKIP')
    c.append(('an unexpected SKIP fails', {}, {'tests': tests}, 1, 'REGRESSION', ()))
    tests = t(BASE_TESTS); tests['default'].append(('PSL-01', 'default', 'FAIL'))
    c.append(('a new test that fails is not ignored', {}, {'tests': tests}, 1, 'REGRESSION', ()))
    tests = t(BASE_TESTS); tests['default'].append(('PSL-01', 'default', 'PASS'))
    c.append(('a new test that passes is fine', {}, {'tests': tests}, 0,
              'NO_REGRESSION_WITH_RETAINED', ()))
    tests = t(BASE_TESTS); tests['default'].append(('LFS-13', 'default', 'FAIL'))
    btests = t(BASE_TESTS); btests['default'].append(('LFS-13', 'default', 'FAIL'))
    c.append(('a failure in both runs that is not listed fails', {'tests': btests}, {'tests': tests},
              1, 'REGRESSION', ()))
    c.append(('a memory fault in a listed known failure is never retained', {},
              {'messages': {'FA2-S05': 'EAccessViolation: Access violation at address 0000000000000010'}},
              1, 'REGRESSION', ()))
    c.append(('a listed failure of another configuration is not exempt',
              {'platform': 'Win64', 'configuration': 'Release'},
              {'platform': 'Win64', 'configuration': 'Release'}, 1, 'REGRESSION', ()))
    c.append(('different configurations cannot be compared', {},
              {'configuration': 'FullDebug'}, 2, 'NOT_COMPARABLE', ()))
    c.append(('a dirty work tree is not bound to a commit', {}, {'clean': False}, 2,
              'NOT_COMPARABLE', ()))
    c.append(('a wrong expected candidate commit is refused', {}, {}, 2, 'NOT_COMPARABLE',
              ('--candidate-commit', '3' * 40)))
    c.append(('a missing target test fails', {}, {}, 1, 'REGRESSION', ('--target-ids', 'PSL-01')))
    tests = t(BASE_TESTS); tests['default'].append(('PSL-01', 'default', 'PASS'))
    c.append(('a passing target test passes', {}, {'tests': tests}, 0,
              'NO_REGRESSION_WITH_RETAINED', ('--target-ids', 'PSL-01')))
    tests = t(BASE_TESTS); tests['pending-fix'][1] = ('PF-02', 'pending-fix', 'FAIL')
    c.append(('a pending-fix test that passed and now fails fails', {}, {'tests': tests},
              1, 'REGRESSION', ()))
    base_clean = {'default': [('WQ-01', 'default', 'PASS')], 'pending-fix': [('PF-02', 'pending-fix', 'PASS')]}
    c.append(('a fully passing pair is ALL_PASS', {'tests': base_clean}, {'tests': base_clean},
              0, 'ALL_PASS', ()))
    return c


def run_all(verbose=True, keep=False):
    failures = 0
    top = tempfile.mkdtemp(prefix='cmpself-')
    try:
        for n, (title, bkw, ckw, want_code, want_verdict, extra) in enumerate(cases()):
            base = os.path.join(top, 'c%02d' % n, 'base')
            cand = os.path.join(top, 'c%02d' % n, 'cand')
            bkw = dict(bkw); ckw = dict(ckw)
            make_run(base, BASE_SHA, bkw.pop('tests', BASE_TESTS), **bkw)
            make_run(cand, CAND_SHA, ckw.pop('tests', BASE_TESTS), **ckw)
            code, verdict, out = run_tool(base, cand, extra)
            ok = code == want_code and verdict == want_verdict
            if not ok:
                failures += 1
            if verbose:
                print('%s %s (exit %s, %s)' % ('ok  ' if ok else 'FAIL', title, code, verdict))
                if not ok:
                    print('     expected exit %s, %s; tool said:\n%s' % (
                        want_code, want_verdict, '\n'.join('     ' + l for l in out.splitlines())))
        if verbose:
            print('%d cases, %d failed' % (len(cases()), failures))
    finally:
        if not keep:
            shutil.rmtree(top, ignore_errors=True)
        elif verbose:
            print('kept', top)
    return failures


MUTATIONS = [
    ("    for log in r['fastmm']:\n        findings.append(('run', name, 'FastMM event log %s (never exempted)' % log))\n",
     "", 'FastMM logs ignored'),
    ("        for tid in sorted(set(bt) - set(ct)):\n", "        for tid in sorted(set()):\n",
     'deleted tests ignored'),
    ("            if c == 'PASS':\n                if b != 'PASS':", "            if c in ('PASS', 'FAIL'):\n                if b != 'PASS':",
     'new failures ignored'),
    ("        if MEMORY_FAULT_RE.search(t['message']):\n", "        if False:\n",
     'memory faults retained'),
]


def mutation_test():
    global TOOL
    src = open(TOOL, encoding='utf-8').read()
    bad = 0
    for old, new, what in MUTATIONS:
        if src.count(old) != 1:
            print('FAIL mutation text for "%s" not found exactly once' % what)
            bad += 1
            continue
        d = tempfile.mkdtemp(prefix='cmpmut-')
        try:
            path = os.path.join(d, 'compare_runs.py')
            with open(path, 'w', encoding='utf-8') as f:
                f.write(src.replace(old, new))
            saved, TOOL = TOOL, path
            try:
                missed = run_all(verbose=False)
            finally:
                TOOL = saved
            if missed == 0:
                print('FAIL mutation "%s" was not detected' % what)
                bad += 1
            else:
                print('ok   mutation "%s" detected (%d case(s) failed)' % (what, missed))
        finally:
            shutil.rmtree(d, ignore_errors=True)
    return bad


if __name__ == '__main__':
    if '--mutation-test' in sys.argv:
        sys.exit(1 if mutation_test() else 0)
    sys.exit(1 if run_all(keep='--keep' in sys.argv) else 0)
