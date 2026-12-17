#!/usr/bin/env python3
"""Static self-check for the Windows validation kit, runnable on Linux.

What this does:
  * checks encodings (UTF-8 BOM on .ps1/.psm1, CRLF on validate.cmd);
  * looks for syntax that Windows PowerShell 5.1 does not support;
  * checks (), {}, [] balance with a small PowerShell-aware tokenizer;
  * checks that every *-Acp* / kit-local function that is called is defined and
    that named arguments passed to kit functions exist in their param blocks;
  * extracts the regular expressions from AcpValidation.psm1 and runs them
    (with Python's re module) against fake dcc output and FastMM log text;
  * EXECUTES the kit's pure decision functions (Get-AcpRunPlan,
    Get-AcpRunnerArguments, Get-AcpFastMMAttribution,
    ConvertTo-AcpSafeTextWith, Get-AcpVerdict) from the real source text of
    AcpValidation.psm1 with psmini.py, a small interpreter for the PowerShell
    subset they are written in, against selftest/verdict_cases.json (the same
    cases selftest/Test-AcpKitLogic.ps1 runs in real PowerShell);
  * checks that the main script wires the plan, --data-dir and the
    PowerShell self-test, and, when the repository is next to the kit, that
    the runner writes the FastMM log names and supports --data-dir as the kit
    expects.

--mutation-test copies the kit, breaks the decision logic in a number of
deliberate ways (one at a time) and checks that this self-check then FAILS
for every one of them; it also checks that the unmodified copy passes.

What this does NOT do: it does not run PowerShell, does not parse the scripts
with the real PowerShell parser, does not run Delphi. psmini.py follows
PowerShell 5.1 semantics only for the subset the decision functions use.
Passing here says nothing about the kit working on Windows; it is a Python
self-check of the kit's logic. Python's re and .NET regex agree on the
constructs used here ((?im), \\b, \\d, lookarounds, non-capturing groups), but
they are different engines.

Usage: python3 -I check_kit.py [kit_dir] [--quiet] [--no-repo]
       python3 -I check_kit.py --mutation-test [kit_dir]
Exit code: 0 all checks passed, 1 a check failed (with --mutation-test: a
mutation was not detected, or the unmodified kit failed), 2 usage error.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True  # leave no __pycache__ in the kit
sys.path.insert(0, HERE)
import psmini  # noqa: E402

ARGS = [a for a in sys.argv[1:] if not a.startswith('--')]
FLAGS = {a for a in sys.argv[1:] if a.startswith('--')}
if FLAGS - {'--quiet', '--no-repo', '--mutation-test'} or len(ARGS) > 1:
    print(__doc__)
    sys.exit(2)
KIT = os.path.abspath(ARGS[0] if ARGS else os.path.join(HERE, '..'))
QUIET = '--quiet' in FLAGS
FAILS = []
PASSES = 0


def check(cond, msg):
    global PASSES
    if cond:
        PASSES += 1
        if not QUIET:
            print('  ok   ' + msg)
    else:
        FAILS.append(msg)
        print('  FAIL ' + msg)


def section(title):
    if not QUIET:
        print(title)


# ---------------------------------------------------------------------------
# --mutation-test: break the decision logic on purpose and make sure the
# self-check notices. Each entry: (file, exact text, replacement, what breaks).
# The text must occur exactly once, so a refactoring that moves it makes the
# mutation test fail loudly instead of silently testing nothing.
PSM = 'AcpValidation.psm1'
MAIN = 'Invoke-AcpValidation.ps1'
MUTATIONS = [
    (PSM, "if ($blocking.Count -gt 0) { $exit = 1 }", "if ($blocking.Count -gt 99) { $exit = 1 }",
     'FAIL outside pending-fix no longer blocks'),
    (PSM, "if ($suite -eq 'pending-fix') {\n                            $pendingFails.Add($t)",
     "if ($true) {\n                            $pendingFails.Add($t)", 'every FAIL is treated as pending-fix'),
    (PSM, "Name = 'default'; Suites = @('default'); RunnerStrict = $true",
     "Name = 'default'; Suites = @('default'); RunnerStrict = $false", 'default run without --strict'),
    (PSM, "Name = 'pending-fix'; Suites = @('pending-fix'); RunnerStrict = $false",
     "Name = 'pending-fix'; Suites = @('pending-fix'); RunnerStrict = $true", 'pending-fix run with --strict'),
    (PSM, "    if ($DataDir) { $a.Add('\"--data-dir=' + $DataDir.TrimEnd('\\') + '\"') }\n", "",
     '--data-dir not passed to the runner'),
    (PSM, "if (Get-AcpProp $Run 'RunnerStrict' $false) { $a.Add('--strict') }", "",
     '--strict not passed to the runner'),
    (PSM, "if ($defaultSkips.Count -gt 0) { $exit = 1 }", "if ($false) { $exit = 1 }",
     'SKIP in default no longer blocks'),
    (PSM, "if ($suite -eq 'default') {\n                            $defaultSkips.Add($t)",
     "if ($suite -eq 'xdefault') {\n                            $defaultSkips.Add($t)", 'default SKIP counted as another suite'),
    (PSM, "if ($StrictPending -and (", "if ($false -and (", '-StrictPending ignored'),
    (PSM, "if ($Strict -and $otherSkips.Count -gt 0)", "if ($Strict -and ($otherSkips.Count + $pendingFails.Count) -gt 0)",
     '-Strict also blocks pending-fix FAIL'),
    (PSM, "if ($Strict -and $otherSkips.Count -gt 0) { $exit = 1 }", "",
     '-Strict no longer blocks SKIP in other suites'),
    (PSM, "if ($fastmmCount -gt 0) {", "if ($fastmmCount -gt 1) {", 'a single FastMM log no longer blocks'),
    (PSM, "if (($fails + $skips) -gt 0) { $expected = 1 }", "if ($fails -gt 0) { $expected = 1 }",
     'strict runner exit cross-check ignores SKIP'),
    (PSM, "if ($nonPendingFails -gt 0) { $expected = 1 }", "if ($fails -gt 0) { $expected = 1 }",
     'non-strict runner exit cross-check counts pending-fix FAIL'),
    (PSM, "$consistent = ($runnerExit -eq $expected)", "$consistent = $true",
     'runner exit code no longer cross-checked'),
    (PSM, "if ($runnerExit -eq 2) {", "if ($runnerExit -eq 3) {", 'runner self-error 2 no longer blocks'),
    (PSM, "if (-not $started) { $exit = 1 }", "if (-not $started) { }", 'a run that did not start no longer blocks'),
    (PSM, "if ($suites -notcontains $suite) {", "if ($false) {", 'tests of an unexpected suite accepted'),
    (PSM, "$script:AllSuites = @('default', 'pending-fix', 'fs-ntfs', 'stress', 'soak')",
     "$script:AllSuites = @('default', 'pending-fix', 'fs-ntfs', 'stress', 'soak', 'real-agent')",
     "'all' includes the paid real-agent suite"),
    (PSM, "TestId = $tag.Substring(5)", "TestId = $tag.Substring(4)", 'per-test FastMM log attributed to a wrong id'),
    (PSM, "if ($tag.StartsWith('test-')) {", "if ($tag.StartsWith('tst-')) {", 'per-test FastMM log not recognised'),
    (PSM, "foreach ($form in @($lit, $lit.Replace('\\', '\\\\'), $lit.Replace('\\', '/'))) {",
     "foreach ($form in @($lit, $lit.Replace('\\', '/'))) {", 'JSON-escaped paths no longer sanitised'),
    (MAIN, " -DataDir $dataDir", "", 'main script does not pass the data dir'),
    (MAIN, "$selfLines = @(& $selfTest -Quiet)", "$selfLines = @()", 'main script skips the PowerShell self-test'),
]


def mutation_test():
    me = os.path.abspath(__file__)
    failures = []

    def run(copy):
        p = subprocess.run([sys.executable, '-I', me, copy, '--quiet', '--no-repo'],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=600)
        return p.returncode, p.stdout

    with tempfile.TemporaryDirectory() as tmp:
        copy = os.path.join(tmp, 'kit')
        shutil.copytree(KIT, copy, ignore=shutil.ignore_patterns('__pycache__', 'out', '*.pyc'))
        code, out = run(copy)
        print('unmodified kit: exit %d (expected 0)' % code)
        if code != 0:
            failures.append('unmodified kit does not pass:\n' + out)
        for fname, old, new, what in MUTATIONS:
            path = os.path.join(copy, fname)
            with open(path, 'rb') as f:
                original = f.read()
            # Match with LF or CRLF line ends; keep the file's own bytes otherwise.
            crlf = b'\r\n' in original
            o = old.replace('\n', '\r\n') if crlf else old
            r = new.replace('\n', '\r\n') if crlf else new
            n = original.count(o.encode('utf-8'))
            if n != 1:
                print('  STALE    %s: text found %d times in %s' % (what, n, fname))
                failures.append('stale mutation: ' + what)
                continue
            with open(path, 'wb') as f:
                f.write(original.replace(o.encode('utf-8'), r.encode('utf-8')))
            try:
                code, out = run(copy)
            finally:
                with open(path, 'wb') as f:
                    f.write(original)
            caught = [l.strip() for l in out.splitlines() if l.strip().startswith('FAIL')]
            if code == 1 and caught:
                print('  detected %s (%d check(s) failed, first: %s)' % (what, len(caught), caught[0][5:][:90]))
            else:
                print('  MISSED   %s (exit %d)' % (what, code))
                failures.append('mutation not detected: ' + what)
    print()
    print('%d mutations, %d not detected or stale; unmodified kit %s' % (
        len(MUTATIONS), sum(1 for f in failures if not f.startswith('unmodified')),
        'FAILED' if any(f.startswith('unmodified') for f in failures) else 'passed'))
    return 1 if failures else 0


if '--mutation-test' in FLAGS:
    sys.exit(mutation_test())


def read(name, mode='r'):
    p = os.path.join(KIT, name)
    if mode == 'rb':
        with open(p, 'rb') as f:
            return f.read()
    with open(p, encoding='utf-8-sig') as f:
        return f.read()


PS_FILES = ['Invoke-AcpValidation.ps1', 'Collect-AcpResults.ps1', 'AcpValidation.psm1', 'selftest/Test-AcpKitLogic.ps1']

# ---------------------------------------------------------------------------
section('[1] encodings and line endings')
for name in PS_FILES:
    raw = read(name, 'rb')
    has_non_ascii = any(b > 127 for b in raw)
    check(raw.startswith(b'\xef\xbb\xbf') or not has_non_ascii,
          f'{name}: UTF-8 BOM present (needed by PowerShell 5.1 for non-ASCII text)')
    raw.decode('utf-8-sig')
cmd = read('validate.cmd', 'rb')
check(b'\r\n' in cmd and b'\n' not in cmd.replace(b'\r\n', b''), 'validate.cmd uses CRLF only')
check(all(b < 128 for b in cmd), 'validate.cmd is ASCII')
check(b'Invoke-AcpValidation.ps1' in cmd and b'%*' in cmd and b'exit /b' in cmd,
      'validate.cmd forwards arguments and the exit code')


# ---------------------------------------------------------------------------
def strip_ps(text):
    """Return code with strings and comments replaced by spaces (newlines kept).
    Handles # and <# #> comments, '...' ('' escape), "..." (` escape),
    @'...'@ and @"..."@ here-strings. $( ) inside double-quoted strings is
    treated as string content (the kit does not use it there)."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        two = text[i:i + 2]
        if two == '<#':
            j = text.find('#>', i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r'[^\n]', ' ', text[i:j])); i = j; continue
        if c == '#':
            j = text.find('\n', i)
            j = n if j < 0 else j
            out.append(' ' * (j - i)); i = j; continue
        if two in ("@'", '@"') and (i + 2 < n and text[i + 2] in '\r\n'):
            q = two[1]
            m = re.compile(r'\r?\n' + q + '@').search(text, i + 2)
            j = n if not m else m.end()
            out.append(re.sub(r'[^\n]', ' ', text[i:j])); i = j; continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'":
                    if j + 1 < n and text[j + 1] == "'":
                        j += 2; continue
                    j += 1; break
                j += 1
            out.append('S' + re.sub(r'[^\n]', 'x', text[i + 1:j - 1]) + 'S'); i = j; continue
        if c == '"':
            j = i + 1
            while j < n:
                if text[j] == '`':
                    j += 2; continue
                if text[j] == '"':
                    if j + 1 < n and text[j + 1] == '"':
                        j += 2; continue
                    j += 1; break
                j += 1
            out.append('S' + re.sub(r'[^\n]', 'x', text[i + 1:j - 1]) + 'S'); i = j; continue
        out.append(c); i += 1
    return ''.join(out)


section('[2] PowerShell 5.1 compatibility (heuristic)')
for name in PS_FILES:
    code = strip_ps(read(name))
    bad = {
        r'\?\?': "'??' null-coalescing (PS 7 only)",
        r'\?\.': "'?.' null-conditional (PS 7 only)",
        r'(?<![\w\-])&&|\|\|': 'pipeline chain operators (PS 7 only)',
        r'-AsHashtable\b': 'ConvertFrom-Json -AsHashtable (PS 6+)',
        r'-Parallel\b': 'ForEach-Object -Parallel (PS 7 only)',
        r'(?m)^\s*class\s+\w+': 'PowerShell classes (avoided on purpose)',
        r'\s\?\s[^:\n]+\s:\s': 'ternary operator (PS 7 only)',
        r'\bJoin-Path\s+[^\s)]+\s+[^\s)\-][^\s)]*\s+[^\s|)\-};]': 'Join-Path with more than two positional parts (PS 6+)',
        r'\$PSStyle\b': '$PSStyle (PS 7.2+)',
    }
    for pat, what in bad.items():
        hits = [code.count('\n', 0, m.start()) + 1 for m in re.finditer(pat, code)]
        check(not hits, f'{name}: no {what}' + (f' (lines {hits[:5]})' if hits else ''))

section('[3] delimiter balance (strings and comments excluded)')
pairs = {')': '(', '}': '{', ']': '['}
for name in PS_FILES:
    code = strip_ps(read(name))
    stack, problem = [], None
    for idx, ch in enumerate(code):
        if ch in '({[':
            stack.append((ch, idx))
        elif ch in ')}]':
            if not stack or stack[-1][0] != pairs[ch]:
                problem = f"unexpected '{ch}' at line {code.count(chr(10), 0, idx) + 1}"
                break
            stack.pop()
    if problem is None and stack:
        problem = f"unclosed '{stack[-1][0]}' from line {code.count(chr(10), 0, stack[-1][1]) + 1}"
    check(problem is None, f'{name}: (), {{}}, [] balanced' + (f' - {problem}' if problem else ''))

section('[4] functions called vs defined, named arguments vs param blocks')
all_text = {n: read(n) for n in PS_FILES}
defs = {}
for name, text in all_text.items():
    code = strip_ps(text)
    for m in re.finditer(r'(?im)^\s*function\s+([\w-]+)', code):
        fname = m.group(1)
        # param block directly after the function header (comments and
        # strings are blanked in code, so it is the first thing in the body)
        body = code[m.end():m.end() + 6000]
        pm = re.match(r'\s*\{\s*param\s*\(', body)
        params = set()
        if pm:
            depth, k = 0, pm.end() - 1
            while k < len(body):
                if body[k] == '(':
                    depth += 1
                elif body[k] == ')':
                    depth -= 1
                    if depth == 0:
                        break
                k += 1
            params = {p.lower() for p in re.findall(r'\$(\w+)\s*(?:=|,|\)|$)', body[pm.end():k + 1], re.M)}
        else:
            inline = re.match(r'\s*\(([^)]*)\)', body)
            if inline:
                params = {p.lower() for p in re.findall(r'\$(\w+)', inline.group(1))}
        defs[fname.lower()] = params
check('get-acpverdict' in defs and 'strict' in defs['get-acpverdict'], 'parsed param block of Get-AcpVerdict')
operators = {'eq', 'ne', 'gt', 'ge', 'lt', 'le', 'and', 'or', 'not', 'match', 'notmatch', 'like', 'notlike',
             'contains', 'notcontains', 'replace', 'split', 'join', 'is', 'isnot', 'as', 'ieq', 'band', 'bor',
             'f', 'in', 'notin', 'xor', 'imatch', 'cmatch'}
kit_local = {'write-kit', 'fail-kit', 'add-line', 'add-mline'}
undefined, bad_args = [], []
for name, text in all_text.items():
    code = strip_ps(text)
    for m in re.finditer(r'\b([A-Z][a-z]+-(?:Acp\w+|Kit|Delphi|RsVars|FileSystemName|SymlinkCreation|FastMMOptions|EnvironmentRecord|ProjectList|MissingRes|EmptyRes|Build|Main|PositiveInt|Line|MLine))\b', code):
        fn = m.group(1).lower()
        line_start = code.rfind('\n', 0, m.start()) + 1
        if re.match(r'\s*function\s', code[line_start:m.start() + 1] + ' ') and 'function' in code[line_start:m.start()]:
            continue
        if fn not in defs:
            undefined.append(f'{name}:{code.count(chr(10), 0, m.start()) + 1} {m.group(1)}')
            continue
        # named arguments on the same line after the call, until a pipe or the end
        end = code.find('\n', m.end())
        rest = code[m.end():end if end >= 0 else len(code)]
        # keep only depth-0 text: stop at a closing paren that ends the call,
        # ignore nested sub-expressions (they belong to other calls)
        depth, kept = 0, []
        for ch in rest:
            if ch == '(':
                depth += 1
            elif ch == ')':
                if depth == 0:
                    break
                depth -= 1
            elif ch == '|' and depth == 0:
                break
            elif depth == 0:
                kept.append(ch)
        rest = ''.join(kept)
        for a in re.findall(r'(?<![\w$])-([A-Za-z]\w*)', rest):
            al = a.lower()
            if al in operators:
                continue
            if defs[fn] and al not in defs[fn]:
                bad_args.append(f'{name}:{code.count(chr(10), 0, m.start()) + 1} {m.group(1)} -{a}')
check(not undefined, 'every kit function that is called is defined' + (f' - {undefined[:8]}' if undefined else ''))
check(not bad_args, 'named arguments match param blocks' + (f' - {bad_args[:8]}' if bad_args else ''))

# ---------------------------------------------------------------------------
section('[5] regular expressions from AcpValidation.psm1 against fake text')
psm1 = all_text['AcpValidation.psm1']


def ps_pattern(var):
    m = re.search(r"\$script:" + var + r"\s*=\s*'((?:[^']|'')*)'", psm1)
    assert m, var
    return m.group(1).replace("''", "'")


ERR, WARN, HINT = ps_pattern('DccErrorPattern'), ps_pattern('DccWarningPattern'), ps_pattern('DccHintPattern')
VER = ps_pattern('DccVersionPattern')
FMERR, FMLEAK, FMNAME = ps_pattern('FastMMErrorPattern'), ps_pattern('FastMMLeakPattern'), ps_pattern('FastMMLogNamePattern')

fake_dcc_ok = r"""Embarcadero Delphi for Win64 compiler version 36.0
Copyright (c) 1983,2024 Embarcadero Technologies, Inc.
ACP\Acp.Types.pas(450)
ACP\Acp.Errors.pas(80)
C:\src\ACP\ACP\Acp.Session.pas(1203) Warning: W1036 Variable 'Res' might not have been initialized
C:\src\ACP\ACP\Acp.Session.pas(1300) Hint: H2077 Value assigned to 'X' never used
C:\src\ACP\Tests\Acp.ErrorsTest.pas(12) Hint: H2164 Variable 'ErrorCount' is declared but never used in 'Test'
AcpTestSuite.dpr(2471)
5123 lines, 1.23 seconds, 2345678 bytes code, 123456 bytes data.
"""
fake_dcc_fail = r"""Embarcadero Delphi for Win64 compiler version 35.0
C:\Users\someone\src\ACP\ACP\Acp.Session.pas(77) Error: E2003 Undeclared identifier: 'TAcpTransportFactory'
C:\Users\someone\src\ACP\ACP\Acp.Session.pas(78) Error: E2029 ';' expected but identifier 'X' found
C:\Users\someone\src\ACP\ACP\Acp.Session.pas(90) Warning: W1000 Symbol 'Foo' is deprecated
Acp.Session.pas(2001) Fatal: F2063 Could not compile used unit 'Acp.Session.pas'
"""
fake_dcc_res = r"""Embarcadero Delphi for Win64 compiler version 36.0
AcpDashboardGUI.dpr(40) Fatal: F1026 File not found: 'AcpDashboardGUI.res'
"""
fake_dcc_noloc = "Fatal: F1027 Unit not found: 'System.pas' or binary equivalents (.dcu/.o)\n"


def count(p, t):
    return len(re.findall(p, t))


check((count(ERR, fake_dcc_ok), count(WARN, fake_dcc_ok), count(HINT, fake_dcc_ok)) == (0, 1, 2),
      'dcc success log: 0 errors, 1 warning, 2 hints (a variable named ErrorCount is not an error)')
check((count(ERR, fake_dcc_fail), count(WARN, fake_dcc_fail)) == (3, 1), 'dcc failure log: 3 errors (2 Error + 1 Fatal), 1 warning')
check(count(ERR, fake_dcc_res) == 1, 'missing .res Fatal counted as an error')
check(count(ERR, fake_dcc_noloc) == 1, 'Fatal without a source location counted')
check(count(ERR, '[dcc64 Error] Foo.pas(1): E2003 Undeclared identifier\n') == 1, 'MSBuild-style [dcc64 Error] counted')
check(count(ERR, "Acp.Errors.pas(80)\nAcp.Errors.pas(81) Warning: W1035 Return value of function 'Error' might be undefined\n") == 0,
      "unit named Acp.Errors and a warning mentioning 'Error' are not errors")
ver_line = next((l for l in fake_dcc_ok.splitlines() if re.search(VER, l)), None)
check(ver_line == 'Embarcadero Delphi for Win64 compiler version 36.0', 'dcc version line extracted')

fake_fastmm = """--------------------------------2026/12/14 10:00:00--------------------------------
FastMM has detected an error during a FreeMem operation. The block header has been corrupted.
--------------------------------2026/12/14 10:00:01--------------------------------
FastMM has detected an attempt to call a virtual method on a freed object. An access violation will now be raised in order to abort the current operation.
The block was previously used for an object of class: TAcpPendingRequest
--------------------------------2026/12/14 10:00:02--------------------------------
A memory block has been leaked. The size is: 52
This application has leaked memory. The small block leaks are (excluding expected leaks registered by pointer):
"""
check(count(FMERR, fake_fastmm) == 2, 'FastMM: 2 error reports (FreeMem error + virtual call on freed object)')
check(count(FMLEAK, fake_fastmm) == 2, 'FastMM: 2 leak sentences')
check(bool(re.search(FMNAME, r'bin\AcpTestSuite_MemoryManager_EventLog.txt')) and not re.search(FMNAME, 'notes.txt'),
      'FastMM log file name pattern')

# ---------------------------------------------------------------------------
section('[6] decision functions of AcpValidation.psm1 executed (psmini) on selftest/verdict_cases.json')

DECISION_FUNCS = ['Get-AcpRunPlan', 'Get-AcpRunnerArguments', 'Get-AcpFastMMAttribution',
                  'ConvertTo-AcpSafeTextWith', 'Get-AcpVerdict']
P = psmini.PSObj


def ps_value(v):
    """JSON value -> the value ConvertFrom-Json would give (objects become PSObj)."""
    return psmini.from_json(v)


def ids(items):
    return ','.join(psmini.to_str(x) for x in items)


def new_case_run(r):
    """Same conversion as New-CaseRun in Test-AcpKitLogic.ps1."""
    tests = []
    npass = nfail = nskip = 0
    for t in r.get('tests', []):
        res = str(t[2])
        tests.append(P({'Id': str(t[0]), 'Name': 'n' + str(t[0]), 'Suite': str(t[1]), 'Result': res, 'Message': ''}))
        if res == 'PASS':
            npass += 1
        elif res == 'FAIL':
            nfail += 1
        else:
            nskip += 1
    info = P({'started': bool(r.get('started', True)), 'timed_out': bool(r.get('timed_out', False)),
              'runner_exit_code': r.get('runner_exit'), 'not_run_reason': r.get('not_run_reason')})
    if r.get('report_valid', True):
        report = P({'Valid': True, 'Problems': [], 'Tests': tests, 'Pass': npass, 'Fail': nfail, 'Skip': nskip})
    else:
        report = P({'Valid': False, 'Problems': ['test-report.json is not valid JSON'], 'Tests': [], 'Pass': 0, 'Fail': 0, 'Skip': 0})
    junit = P({'Valid': True, 'Problem': None, 'Tests': len(tests), 'Failures': nfail, 'Skipped': nskip})
    return P({'Name': str(r['name']), 'Suites': list(r.get('suites', [])), 'RunnerStrict': bool(r.get('runner_strict')),
              'RunInfo': info, 'Report': report, 'JUnit': junit})


def one(items):
    """A function's output as PowerShell assigns it to a scalar variable."""
    return psmini.collapse(items)


def run_case(label, fn):
    try:
        problem = fn()
    except (psmini.Unsupported, psmini.PSRuntimeError) as e:
        problem = 'psmini: %s: %s' % (type(e).__name__, e)
    except Exception as e:  # a bug in the case data or in psmini
        problem = 'error: %s: %s' % (type(e).__name__, e)
    check(not problem, label + ('' if not problem else ' -- ' + problem))


def get(obj, name):
    return obj[name] if isinstance(obj, P) else None


try:
    with open(os.path.join(KIT, 'selftest', 'verdict_cases.json'), encoding='utf-8') as f:
        CASES = json.load(f)
except Exception as e:
    CASES = None
    check(False, 'selftest/verdict_cases.json readable: %s' % e)

try:
    INTERP, _ = psmini.load_module(os.path.join(KIT, 'AcpValidation.psm1'), DECISION_FUNCS)
except Exception as e:
    INTERP = None
    check(False, 'decision functions parse with psmini: %s: %s' % (type(e).__name__, e))

if CASES is not None and INTERP is not None:
    check(all(len(CASES.get(k, [])) > 0 for k in ('plan_cases', 'args_cases', 'attribution_cases', 'sanitize_cases', 'verdict_cases')),
          'every case group is present and non-empty')

    for c in CASES['plan_cases']:
        def f(c=c):
            got = INTERP.call('Get-AcpRunPlan', named={'Suites': list(c['suites'])})
            exp = c['expect']
            if len(got) != len(exp):
                return 'expected %d runs, got %d' % (len(exp), len(got))
            for i, (g, e) in enumerate(zip(got, exp)):
                if (psmini.to_str(get(g, 'Name')) != e['Name'] or ids(psmini.as_list(get(g, 'Suites'))) != ids(e['Suites'])
                        or bool(psmini.truthy(get(g, 'RunnerStrict'))) != bool(e['RunnerStrict'])):
                    return 'run %d: got %r, expected %r' % (i, g, e)
            return ''
        run_case('plan: ' + c['name'], f)

    for c in CASES['args_cases']:
        def f(c=c):
            run = P({'Name': c['run']['Name'], 'Suites': list(c['run']['Suites']), 'RunnerStrict': bool(c['run']['RunnerStrict'])})
            got = psmini.to_str(one(INTERP.call('Get-AcpRunnerArguments', named={
                'Run': run, 'JsonPath': c['json'], 'JUnitPath': c['junit'], 'DataDir': c['data_dir']})))
            return '' if got == c['expect'] else 'got <%s>, expected <%s>' % (got, c['expect'])
        run_case('args: ' + c['name'], f)

    for c in CASES['attribution_cases']:
        def f(c=c):
            got = one(INTERP.call('Get-AcpFastMMAttribution', named={'FileName': c['file']}))
            e = c['expect']
            if e is None:
                return '' if got is None else 'expected no attribution, got %r' % (got,)
            if got is None:
                return 'expected %s, got none' % e['Kind']
            g = tuple(psmini.to_str(get(got, k)) if get(got, k) is not None else None for k in ('Program', 'Kind', 'TestId'))
            x = (e['Program'], e['Kind'], e['TestId'])
            return '' if g == x else 'got %r, expected %r' % (g, x)
        run_case('fastmm name: ' + c['file'], f)

    for c in CASES['sanitize_cases']:
        def f(c=c):
            rules = [ps_value(r) for r in c['rules']]
            got = psmini.to_str(one(INTERP.call('ConvertTo-AcpSafeTextWith', named={
                'Text': c['text'], 'Rules': rules, 'UserName': c['user'], 'ComputerName': c['computer']})))
            return '' if got == c['expect'] else 'got <%s>, expected <%s>' % (got, c['expect'])
        run_case('sanitize: ' + c['name'], f)

    for c in CASES['verdict_cases']:
        def f(c=c):
            runs = [new_case_run(r) for r in c['runs'] if r is not None]
            build = P({'projects': [P({'project': 'X.dpr', 'ok': bool(c.get('build_ok', True))})]})
            logs = [P({'File': 'x_MemoryManager_EventLog.txt'}) for _ in range(int(c.get('fastmm', 0)))]
            v = one(INTERP.call('Get-AcpVerdict', named={
                'BuildSummary': build, 'Runs': runs, 'FastMMLogs': logs,
                'StrictPending': bool(c.get('strict_pending', False)), 'Strict': bool(c.get('strict', False))}))
            e = c['expect']
            got_exit = psmini.to_int(get(v, 'ExitCode'))
            got_block = ','.join(sorted(psmini.to_str(get(x, 'Id')) for x in psmini.as_list(get(v, 'BlockingFailures'))))
            exp_block = ','.join(sorted(e['blocking']))
            cons = []
            for rc in psmini.as_list(get(v, 'RunChecks')):
                cv = get(rc, 'Consistent')
                cons.append('null' if cv is None else str(bool(psmini.truthy(cv))))
            exp_cons = ['null' if x is None else str(bool(x)) for x in e['consistent']]
            if got_exit != e['exit']:
                return 'exit %s, expected %s (notes: %s)' % (got_exit, e['exit'],
                                                            ' | '.join(psmini.to_str(n) for n in psmini.as_list(get(v, 'Notes'))))
            if got_block != exp_block:
                return 'blocking [%s], expected [%s]' % (got_block, exp_block)
            if cons != exp_cons:
                return 'runner exit consistency %s, expected %s' % (cons, exp_cons)
            if 'pending_passes' in e:
                gp = ','.join(psmini.to_str(get(x, 'Id')) for x in psmini.as_list(get(v, 'PendingFixPasses')))
                if gp != ','.join(e['pending_passes']):
                    return 'pending-fix passes [%s], expected [%s]' % (gp, ','.join(e['pending_passes']))
            return ''
        run_case('verdict: ' + c['name'], f)

# The PowerShell harness must run the same groups as this script.
harness = all_text.get('selftest/Test-AcpKitLogic.ps1', '')
for grp, fn in (('plan_cases', 'Get-AcpRunPlan'), ('args_cases', 'Get-AcpRunnerArguments'),
                ('attribution_cases', 'Get-AcpFastMMAttribution'), ('sanitize_cases', 'ConvertTo-AcpSafeTextWith'),
                ('verdict_cases', 'Get-AcpVerdict')):
    check(('$cases.' + grp) in harness and fn in harness, 'Test-AcpKitLogic.ps1 runs %s through %s' % (grp, fn))

# ---------------------------------------------------------------------------
section('[7] wiring of the main script (and, when present, the repository runner)')
main = all_text['Invoke-AcpValidation.ps1']
main_code = strip_ps(main)
check(re.search(r'Get-AcpRunPlan\s+-Suites', main_code) is not None, 'main script builds the run plan with Get-AcpRunPlan')
check(re.search(r'Get-AcpRunnerArguments\b[^\n]*-DataDir\s+\$dataDir', main_code) is not None,
      'main script passes -DataDir to Get-AcpRunnerArguments')
check(re.search(r"\$dataDir\s*=\s*Join-(?:Acp)?Path\s+\$repoRoot\s+'Tests'", main, re.I) is not None,
      'data dir is <repo>\\Tests (where Tests\\scenarios and Tests\\fixtures live)')
check(re.search(r'&\s*\$selfTest\s+-Quiet', main_code) is not None, 'main script runs selftest\\Test-AcpKitLogic.ps1')
check(re.search(r"Fail-Kit\s+\('the kit self-test failed", main) is not None, 'a failing PowerShell self-test stops the kit')
check(re.search(r'Get-AcpVerdict\b[^\n]*-StrictPending', all_text['Collect-AcpResults.ps1'] + psm1) is not None,
      'verdict is computed with -StrictPending')

repo = os.path.abspath(os.path.join(KIT, '..', '..'))
runner_src = os.path.join(repo, 'Tests', 'Acp.TestFramework.pas')
if '--no-repo' not in FLAGS and os.path.isfile(runner_src):
    with open(runner_src, encoding='utf-8-sig', errors='replace') as f:
        rsrc = f.read()
    check("'--data-dir'" in rsrc or "'data-dir'" in rsrc, 'repository runner accepts --data-dir')
    # FastMMLogPathFor inserts '.' + tag before the suffix: <exe>.test-<Id>_MemoryManager_EventLog.txt
    check(re.search(r"FastMMLogPathFor\([^;]*'test-'\s*\+\s*Id", rsrc) is not None and "'before-run'" in rsrc
          and "'_MemoryManager_EventLog.txt'" in rsrc and re.search(r"'\.'\s*\+\s*Tag", rsrc) is not None,
          'repository runner names per-test FastMM logs the way Get-AcpFastMMAttribution expects')
    if os.path.isdir(os.path.join(repo, 'Tests', 'scenarios')):
        check(True, 'repository has Tests\\scenarios (found through --data-dir)')
    else:
        section('  (Tests\\scenarios is not on this branch; it comes with test/fakeagent-v2)')
else:
    section('  (repository runner not checked)')


# ---------------------------------------------------------------------------
section('[8] privacy rules in the main script')
check('Start-Transcript' not in main_code, 'no Start-Transcript (its header records user and computer names)')
check(not re.search(r'Get-ChildItem\s+(-Path\s+)?env:', main, re.I) and 'Environment]::GetEnvironmentVariables' not in main,
      'environment variables are never dumped')
check('USERPROFILE' in psm1 and '%USERNAME%' in psm1 and '%COMPUTERNAME%' in psm1, 'path sanitising covers profile, user and computer names')
check('IncludeRealAgent' in main and 'API' in main, 'real-agent suite is opt-in with a cost warning')
check('RunRegisteredTests' in main, 'legacy test program (no CONTRACT command line) is not run')

print()
print(f'{PASSES} checks passed, {len(FAILS)} failed')
sys.exit(1 if FAILS else 0)
