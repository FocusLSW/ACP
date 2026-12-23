# evidence

`linux/` holds the output of `python3 -I tools/regress/run_linux_checks.py`
run on candidate commit 7e1e143ae7a6d26f5fe10446365ed5d0517031bf with a
clean work tree, in a Linux container without Delphi or Windows:
`commands.json` (machine-readable command index: argv, cwd, UTC start and
end, duration, exit code, timeout flag, log, input commit) and one log per
command. These are source checks, Python self-tests and a model; none of
them compiles or runs Delphi code.

There is no Windows evidence: every compile and test run is NOT_RUN (see
../TEST_MATRIX.md). Raw local logs, user paths and FastMM reports are never
committed here.
