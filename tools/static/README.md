# tools/static - static checks without a Delphi compiler

`delphi_check.py` is a heuristic checker for Object Pascal sources (block
pairing, conditional directives, uses clauses, declared versus implemented
methods, a few RTL identifier-to-unit rules). It is **not a compiler**: a
clean result does not mean that `dcc32`/`dcc64` accepts the code, and every
change it has looked at still counts as NOT_RUN for compilation.

```
python3 -I tools/static/delphi_check.py --define MSWINDOWS --define WIN64 --define CPUX64 --define DEBUG --search ACP --search Tests ACP Tests AcpTestSuite.dpr
```

With `--define ACP_FASTMM_FULLDEBUG` it reports one error: `FastMM4` is not in
the repository (it is supplied on the Windows machine, see
`tools/windows/FASTMM.md`).
