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
  * re-implements the verdict rules of Get-AcpVerdict in Python and runs them
    against fake test-report.json / junit.xml scenarios built in the CONTRACT
    format.

What this does NOT do: it does not run PowerShell, does not parse the scripts
with the real PowerShell parser, does not run Delphi. Passing here says nothing
about the kit working on Windows. Python's re and .NET regex agree on the
constructs used here ((?im), \\b, \\d, lookarounds, non-capturing groups), but
they are different engines.

Usage: python3 -I check_kit.py [kit_dir]
Exit code: 0 all checks passed, 1 a check failed.
"""
import json
import os
import re
import sys
import tempfile
import xml.etree.ElementTree as ET

KIT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(__file__), '..'))
FAILS = []
PASSES = 0


def check(cond, msg):
    global PASSES
    if cond:
        PASSES += 1
        print('  ok   ' + msg)
    else:
        FAILS.append(msg)
        print('  FAIL ' + msg)


def read(name, mode='r'):
    p = os.path.join(KIT, name)
    if mode == 'rb':
        with open(p, 'rb') as f:
            return f.read()
    with open(p, encoding='utf-8-sig') as f:
        return f.read()


PS_FILES = ['Invoke-AcpValidation.ps1', 'Collect-AcpResults.ps1', 'AcpValidation.psm1']

# ---------------------------------------------------------------------------
print('[1] encodings and line endings')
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


print('[2] PowerShell 5.1 compatibility (heuristic)')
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
        r'\bJoin-Path\s+[^\s)]+\s+[^\s)\-][^\s)]*\s+[^\s|)\-]': 'Join-Path with more than two positional parts (PS 6+)',
        r'\$PSStyle\b': '$PSStyle (PS 7.2+)',
    }
    for pat, what in bad.items():
        hits = [code.count('\n', 0, m.start()) + 1 for m in re.finditer(pat, code)]
        check(not hits, f'{name}: no {what}' + (f' (lines {hits[:5]})' if hits else ''))

print('[3] delimiter balance (strings and comments excluded)')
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

print('[4] functions called vs defined, named arguments vs param blocks')
all_text = {n: read(n) for n in PS_FILES}
defs = {}
for name, text in all_text.items():
    code = strip_ps(text)
    for m in re.finditer(r'(?im)^\s*function\s+([\w-]+)', code):
        fname = m.group(1)
        # param block directly after the function header
        body = text[m.end():m.end() + 4000]
        pm = re.search(r'param\s*\(', body)
        params = set()
        if pm and pm.start() < 800:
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
print('[5] regular expressions from AcpValidation.psm1 against fake text')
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
print('[6] verdict rules (Python port of Get-AcpVerdict) on CONTRACT-format reports')


def read_report(path):
    try:
        with open(path, encoding='utf-8-sig') as f:
            obj = json.load(f)
    except Exception:
        return None
    tests = []
    for t in obj.get('tests', []):
        r = str(t.get('result', '')).upper()
        if r not in ('PASS', 'FAIL', 'SKIP'):
            r = 'FAIL'
        tests.append({'id': t.get('id'), 'suite': str(t.get('suite', '')).lower(), 'result': r})
    return tests


def read_junit(path):
    root = ET.parse(path).getroot()
    cases = root.iter('testcase')
    tests = fails = skips = 0
    for c in cases:
        tests += 1
        if c.find('failure') is not None or c.find('error') is not None:
            fails += 1
        elif c.find('skipped') is not None:
            skips += 1
    return tests, fails, skips


def verdict(build_ok, tests, runner_exit, strict, fastmm_logs=0, timed_out=False):
    code = 0 if build_ok else 1
    if tests is None:
        return 1, None
    if timed_out or runner_exit == 2:
        code = 1
    blocking = [t for t in tests if t['result'] == 'FAIL' and t['suite'] != 'pending-fix']
    pending = [t for t in tests if t['result'] == 'FAIL' and t['suite'] == 'pending-fix']
    skips = [t for t in tests if t['result'] == 'SKIP']
    if blocking:
        code = 1
    if strict and (pending or skips):
        code = 1
    consistent = None
    if runner_exit is not None and runner_exit != 2 and not timed_out:
        if strict:
            expected = 1 if (len(blocking) + len(pending) + len(skips)) > 0 else 0
        else:
            expected = 1 if blocking else 0
        consistent = runner_exit == expected
        if not consistent:
            code = 1
    if fastmm_logs:
        code = 1
    return code, consistent


def make_report(results):
    tests = [{'id': i, 'name': 'n' + i, 'suite': s, 'result': r, 'duration_ms': 1, 'assertions': 1, 'message': ''}
             for i, s, r in results]
    summary = {'pass': sum(r == 'PASS' for _, _, r in results), 'fail': sum(r == 'FAIL' for _, _, r in results),
               'skip': sum(r == 'SKIP' for _, _, r in results)}
    return {'schema': 'acp-test-report/1', 'program': 'AcpTestSuite', 'started_utc': '2026-12-14T00:00:00Z',
            'finished_utc': '2026-12-14T00:00:01Z', 'summary': summary, 'tests': tests}


def make_junit(results):
    suites = {}
    for i, s, r in results:
        suites.setdefault(s, []).append((i, r))
    parts = ['<testsuites>']
    for s, cases in suites.items():
        f = sum(r == 'FAIL' for _, r in cases)
        k = sum(r == 'SKIP' for _, r in cases)
        parts.append(f'<testsuite name="{s}" tests="{len(cases)}" failures="{f}" skipped="{k}">')
        for i, r in cases:
            inner = '<failure message="x"/>' if r == 'FAIL' else ('<skipped message="y"/>' if r == 'SKIP' else '')
            parts.append(f'<testcase classname="{s}" name="{i} n{i}" time="0.001">{inner}</testcase>')
        parts.append('</testsuite>')
    parts.append('</testsuites>')
    return ''.join(parts)


scenarios = [
    # name, results, runner_exit, strict, fastmm, expected_code, expected_consistent
    ('all pass', [('T1', 'default', 'PASS'), ('T2', 'fs-ntfs', 'PASS')], 0, False, 0, 0, True),
    ('pending-fix FAIL is non-blocking', [('T1', 'default', 'PASS'), ('P1', 'pending-fix', 'FAIL')], 0, False, 0, 0, True),
    ('pending-fix FAIL blocks under strict', [('T1', 'default', 'PASS'), ('P1', 'pending-fix', 'FAIL')], 1, True, 0, 1, True),
    ('default SKIP is only a warning', [('T1', 'default', 'SKIP')], 0, False, 0, 0, True),
    ('default SKIP blocks under strict', [('T1', 'default', 'SKIP')], 1, True, 0, 1, True),
    ('default FAIL blocks', [('T1', 'default', 'FAIL')], 1, False, 0, 1, True),
    ('runner says 0 despite a FAIL -> inconsistent', [('T1', 'default', 'FAIL')], 0, False, 0, 1, False),
    ('runner says 1 with only pending-fix FAIL -> inconsistent', [('P1', 'pending-fix', 'FAIL')], 1, False, 0, 1, False),
    ('runner self-error 2', [('T1', 'default', 'PASS')], 2, False, 0, 1, None),
    ('FastMM log makes an all-PASS run fail', [('T1', 'default', 'PASS')], 0, False, 1, 1, True),
]
with tempfile.TemporaryDirectory() as tmp:
    for name, results, rexit, strict, fm, exp_code, exp_cons in scenarios:
        rp = os.path.join(tmp, 'test-report.json')
        jp = os.path.join(tmp, 'junit.xml')
        with open(rp, 'w', encoding='utf-8') as f:
            json.dump(make_report(results), f)
        with open(jp, 'w', encoding='utf-8') as f:
            f.write(make_junit(results))
        tests = read_report(rp)
        jt = read_junit(jp)
        same_counts = jt == (len(tests), sum(t['result'] == 'FAIL' for t in tests), sum(t['result'] == 'SKIP' for t in tests))
        code, cons = verdict(True, tests, rexit, strict, fm)
        check(code == exp_code and cons == exp_cons and same_counts,
              f'scenario "{name}": kit exit {code} (expected {exp_code}), runner consistent {cons}, junit counts match {same_counts}')
    code, _ = verdict(False, [{'id': 'T1', 'suite': 'default', 'result': 'PASS'}], 0, False)
    check(code == 1, 'build failure alone gives exit 1')
    bad = os.path.join(tmp, 'bad.json')
    with open(bad, 'w') as f:
        f.write('{"schema":')
    check(read_report(bad) is None and verdict(True, None, 0, False)[0] == 1, 'unparsable report gives exit 1')

# Make sure the PowerShell verdict uses the same suite names and rules as the port.
ps_verdict = psm1[psm1.find('function Get-AcpVerdict'):psm1.find('function New-AcpRunSummary')]
check("$t.Suite -eq 'pending-fix'" in ps_verdict and "$t.Suite -eq 'default'" in ps_verdict,
      'PowerShell verdict classifies by pending-fix/default like the port')
check('($Report.Fail + $Report.Skip) -gt 0' in ps_verdict and '$blocking.Count -gt 0' in ps_verdict,
      'PowerShell expected-runner-exit rule matches the port')

# ---------------------------------------------------------------------------
print('[7] privacy rules in the main script')
main = all_text['Invoke-AcpValidation.ps1']
main_code = strip_ps(main)
check('Start-Transcript' not in main_code, 'no Start-Transcript (its header records user and computer names)')
check(not re.search(r'Get-ChildItem\s+(-Path\s+)?env:', main, re.I) and 'Environment]::GetEnvironmentVariables' not in main,
      'environment variables are never dumped')
check('USERPROFILE' in psm1 and '%USERNAME%' in psm1 and '%COMPUTERNAME%' in psm1, 'path sanitising covers profile, user and computer names')
check('IncludeRealAgent' in main and 'API' in main, 'real-agent suite is opt-in with a cost warning')
check('RunRegisteredTests' in main, 'legacy test program (no CONTRACT command line) is not run')

print()
print(f'{PASSES} checks passed, {len(FAILS)} failed')
sys.exit(1 if FAILS else 0)
