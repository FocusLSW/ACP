#!/usr/bin/env python3
"""Run every check this repository can run without Windows or Delphi, and
write a machine-readable command index.

    python3 -I tools/regress/run_linux_checks.py --out-dir DIR

(git diff --check runs against the input branch head 29fa796 of this task.)

DIR receives commands.json (schema acp-command-index/1: per command the
argv, cwd, start and end time in UTC, duration, exit code, whether it timed
out, the log file, the input commit and whether the tree was clean) and one
log per command. A command that times out is killed and recorded with
timed_out = true and exit_code = null: that is not a normal exit.

None of these commands compiles or runs Delphi code; they are source
checks, Python self-tests and a model. Exit code: 0 when every command
exited 0, 1 otherwise.
"""
import argparse
import datetime
import json
import os
import subprocess
import sys
import time

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PY = sys.executable
DCHECK = ['tools/static/delphi_check.py', '--search', 'ACP', '--search', 'Tests',
          'ACP', 'Tests', 'AcpTestSuite.dpr']
BASE = '29fa7960c92b69bb3282280b8108c6dab4c3eea8'   # input branch head of this task
COMMANDS = [
    ('git-diff-check', ['git', 'diff', '--check', BASE, 'HEAD'], 60),
    ('kit-selftest', [PY, '-I', 'tools/windows/selftest/check_kit.py'], 900),
    ('kit-selftest-mutation', [PY, '-I', 'tools/windows/selftest/check_kit.py', '--mutation-test'], 1800),
    ('fakeagent-scenarios-check', [PY, '-I', 'tools/fakeagent/gen_scenarios.py', '--check'], 300),
    ('fakeagent-fixtures-check', [PY, '-I', 'tools/fakeagent/gen_fixtures.py', '--check'], 300),
    ('fakeagent-validate-structural', [PY, '-I', 'tools/fakeagent/validate_scripts.py'], 300),
    ('compare-runs-selftest', [PY, '-I', 'tools/regress/selftest/test_compare_runs.py'], 600),
    ('compare-runs-mutation', [PY, '-I', 'tools/regress/selftest/test_compare_runs.py', '--mutation-test'], 900),
    ('peer-lifetime-model-1', [PY, '-I', 'tools/model/peer_lifetime.py', '--callers', '1'], 300),
    ('peer-lifetime-model-2', [PY, '-I', 'tools/model/peer_lifetime.py', '--callers', '2'], 300),
    ('peer-lifetime-model-3', [PY, '-I', 'tools/model/peer_lifetime.py', '--callers', '3'], 900),
    ('delphi-static-win64-debug', [PY, '-I'] + DCHECK[:1] + ['--define', 'MSWINDOWS', '--define', 'WIN64',
                                  '--define', 'CPUX64', '--define', 'DEBUG'] + DCHECK[1:], 300),
    ('delphi-static-win32-debug', [PY, '-I'] + DCHECK[:1] + ['--define', 'MSWINDOWS', '--define', 'WIN32',
                                  '--define', 'CPUX86', '--define', 'DEBUG'] + DCHECK[1:], 300),
]


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def git(*args):
    return subprocess.run(['git', '-C', REPO] + list(args), stdout=subprocess.PIPE,
                          universal_newlines=True).stdout.strip()


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('--out-dir', required=True)
    a = ap.parse_args(argv)
    os.makedirs(a.out_dir, exist_ok=True)
    head = git('rev-parse', 'HEAD')
    clean = git('status', '--porcelain') == ''
    index = {'schema': 'acp-command-index/1', 'input_commit': head, 'tree_clean': clean,
             'platform': sys.platform, 'python': sys.version.split()[0],
             'note': 'Linux-side checks only. No Delphi compiler, no Windows: nothing here '
                     'compiles or runs the Delphi tests.', 'commands': []}
    worst = 0
    for name, cmd, limit in COMMANDS:
        log = os.path.join(a.out_dir, name + '.log')
        started = now()
        t0 = time.monotonic()
        timed_out = False
        with open(log, 'w', encoding='utf-8') as f:
            try:
                p = subprocess.run(cmd, cwd=REPO, stdout=f, stderr=subprocess.STDOUT, timeout=limit)
                code = p.returncode
            except subprocess.TimeoutExpired:
                timed_out, code = True, None
        entry = {'name': name, 'argv': [c if c != PY else 'python3' for c in cmd], 'cwd': '<repo>',
                 'started_utc': started, 'ended_utc': now(),
                 'duration_s': round(time.monotonic() - t0, 2), 'exit_code': code,
                 'timed_out': timed_out, 'timeout_s': limit, 'log': os.path.basename(log),
                 'input_commit': head, 'tree_clean': clean}
        index['commands'].append(entry)
        if code != 0:
            worst = 1
        print('%-32s exit=%s%s %.1fs' % (name, code, ' TIMEOUT' if timed_out else '', entry['duration_s']))
    with open(os.path.join(a.out_dir, 'commands.json'), 'w', encoding='utf-8') as f:
        json.dump(index, f, indent=1)
    return worst


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
