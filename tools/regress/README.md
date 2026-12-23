# tools/regress - comparing validation runs

Python 3.8+ helpers (standard library only). Run them with `python3 -I`
from the repository root. None of them compiles or runs Delphi code.

| File | What it does |
|---|---|
| `compare_runs.py` | Compares a candidate run folder of `tools\windows\validate.cmd` with a baseline run folder of the same configuration, test id by test id. See the header of the script for every rule. |
| `known-failures.json` | Failures that existed before, by explicit id and configuration, with a reason. |
| `hash_inputs.py` | Writes an input manifest (git HEAD, clean or diff hash, SHA-256 of sources and of the built executables), once before and once after a run. |
| `selftest/test_compare_runs.py` | 24 synthetic cases for `compare_runs.py`, plus `--mutation-test`. |

## Typical use on the Windows machine

```bat
rem baseline: build and test the base commit (clean checkout of it)
git checkout --detach <base-commit>
tools\windows\validate.cmd -OutDir C:\acpval\base-win64-debug
rem candidate: same configuration, candidate commit
git checkout --detach <candidate-commit>
tools\windows\validate.cmd -OutDir C:\acpval\cand-win64-debug
python -I tools\regress\compare_runs.py --baseline C:\acpval\base-win64-debug ^
  --candidate C:\acpval\cand-win64-debug --known tools\regress\known-failures.json ^
  --base-commit <base-commit> --candidate-commit <candidate-commit> ^
  --target-ids PSL-01,PSL-03 --json-out C:\acpval\cmp-win64-debug.json
echo %ERRORLEVEL%
```

Use the `known-failures.json` of the candidate commit for both comparisons.
Compare like with like: Win64 Debug with Win64 Debug, FullDebug with
FullDebug. The tool refuses (exit 2) runs with different platform,
configuration, FastMM mode, suites or strict switches, a dirty work tree, or
a commit other than the one you name.

## Reading the result

- `ALL_PASS`: every candidate test passed and nothing was retained.
- `NO_REGRESSION_WITH_RETAINED`: nothing got worse than the baseline, but
  listed failures, listed skips or pending-fix failures remain. This is not
  "all tests passed", and it says nothing about tests that ran in neither
  folder.
- `REGRESSION`: at least one blocking finding (`BLOCK` lines).
- `NOT_COMPARABLE`: the inputs cannot be compared (exit 2).

A memory fault (EAccessViolation, EInvalidPointer, EOutOfMemory) and a FastMM
event log in the candidate always block; no listing exempts them.

## Self-test

```
python3 -I tools/regress/selftest/test_compare_runs.py
python3 -I tools/regress/selftest/test_compare_runs.py --mutation-test
```

Both must end with exit code 0. The cases cover: identical results with a
listed known failure (pass, not ALL_PASS), a new FAIL, a deleted test, a lost
report, an unparseable or empty report, an injected FastMM log, a timeout,
runner exit code 2, a runner that did not start, an exit code that
contradicts the report, an unexpected SKIP, a failing new test, an unlisted
failure present in both runs, a memory fault in a listed failure, a listing
for another configuration, different configurations, a dirty tree, a wrong
commit and missing or failing target tests.
