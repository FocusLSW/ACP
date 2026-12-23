# 复现与验收步骤

所有命令都从干净的检出开始。`<repo>` 是仓库根目录。

## A. 历史候选已执行的 Linux 检查（任何有 Python 3.8+ 和 git 的机器）

```sh
git clone https://github.com/FocusLSW/ACP acp && cd acp
git checkout 7e1e143ae7a6d26f5fe10446365ed5d0517031bf
python3 -I tools/regress/run_linux_checks.py --out-dir /tmp/acp-linux-checks
echo $?
```

- cwd：仓库根目录。依赖：Python 3 标准库、git。
- 超时：脚本对每条命令设了上限（60–1800 s），超时记为 `timed_out: true`、`exit_code: null`，不是正常退出。
- 预期：13 条命令全部 `exit_code: 0`，脚本退出码 0。与 `docs/duet/lifecycle-stability/evidence/linux/commands.json` 对照（时间和耗时会不同）。
- 解释：这些都是源码检查、Python 自检和模型，**没有编译或运行任何 Delphi 代码**。

## B. Windows：编译与定向红绿

当前绿代码 e433300，红0fbaa53；三配置执行结果已记录在REPORT.md。以下为复跑入口，不代表重新执行。先在两侧运行PSL-09和STP-05对照，再运行目标失败项。

红版本用分支 `duet/lifecycle-stability-red` 的 `0fbaa537358e5d8db87133e55df5a622afa0d314`：它是 `2decb27`（新测试、无产品修复）加上与绿版本完全相同的全部测试修补（E2010 编译修补、挂点解析 method、WQ-09/10、PSL-11 的预期错误声明），不含任何产品修复。不要再用 `2decb27`、`5ff349e`、`728368a` 做红：它们的测试与绿版不同。红绿两侧的测试完全相同，可用 `git diff 0fbaa53 e433300 -- Tests AcpTestSuite.dpr` 确认输出为空。
（需要 Delphi 12 命令行编译器；FullDebug 还需要 FastMM4）

每个配置分别做。下面以 Win64 Debug 为例；FullDebug 加 `-Configuration FullDebug -FastMM4Dir <FastMM4 目录>`；Win32 加 `-Platform Win32`。

```bat
git clone https://github.com/FocusLSW/ACP acp-red && cd acp-red && git checkout 0fbaa537358e5d8db87133e55df5a622afa0d314
python -I tools\regress\hash_inputs.py --repo . --phase pre --out C:\acpval\red-manifest-source.json
tools\windows\validate.cmd -Suites default -OutDir C:\acpval\red-win64-debug
python -I tools\regress\hash_inputs.py --repo . --phase pre --bin C:\acpval\red-win64-debug\bin --out C:\acpval\red-manifest-pre.json
cd C:\acpval\red-win64-debug\bin
cmd /v:on /c "for %T in (PSL-01 PSL-02 PSL-03 PSL-05 PSL-06 WQ-09 WQ-10 STP-01 STP-02 STP-03 STP-04 STP-06 STP-07 STP-08) do @for /L %N in (1,1,3) do @(AcpTestSuite.exe --run-one=%T --isolate --timeout-ms=300000 --data-dir=<repo>\Tests --json=C:\acpval\red-%T-%N.json & echo %T run %N exit=!ERRORLEVEL!)" > C:\acpval\red-exitcodes.txt
cd <repo>
python -I tools\regress\hash_inputs.py --repo . --phase post --bin C:\acpval\red-win64-debug\bin --out C:\acpval\red-manifest-post.json
```

- 这是在交互式命令提示符中输入的写法（`%T` 单个百分号；写进 .cmd 文件时要改成 `%%T`）。每次运行的退出码写在 `red-exitcodes.txt`，预期都是 1。
- `validate.cmd` 的退出码在红提交上预期为 1（这些 PSL 测试在 default 集合里）。
- 先看挂点是否命中：PSL-01/02/03/06 若报 “the call is held inside its send” 失败，说明挂点没有命中，这次红无效，不能归因。另外跑一次 `--run-one=PSL-09`（匹配器对照），它在红绿两侧都必须 PASS。
- 预期：每个红目标报告（PSL/WQ/STP） 中该测试为 FAIL，消息分别含 “Stop freed the JSON-RPC peer while a call was still inside it”（PSL-01/02/03/06）、`EAccessViolation`（PSL-05）、outcome 为空即未入队却正常返回（WQ-09）、`EAcpJsonRpcError`（WQ-10）。STP红目标也必须核对具体失败原因，超时不算有效红；STP-05应通过。历史逐项预判见TEST_MATRIX.md第3节，当前实测见REPORT.md。`--isolate` 是必须的：PSL-01 等在发现缺陷后会把被挡住的线程永久挂起，而不是让它在已释放的内存上继续。
- 若红失败的原因是编译错误、找不到测试数据或测试自身超时，这次红无效。
- `red-manifest-pre.json` 与 `red-manifest-post.json` 中 `binaries` 的 SHA-256 必须一致，否则这次运行用的不是事前记录的字节。

当前版本：红 `87d6e2b738255e94916c6e52348e51a745cd2dab`，绿 `ddbba75b817cedc48889315c93cfed4756962011`（或之后只含文档的提交）。红目标另加 `STP-09 STP-10 STP-11 STP-12 STP-15 STP-16 STP-17 STP-18 STP-19`（STP-13、STP-14 红绿都通过）。上面列出的文本预期只覆盖较早的用例，其余见 TEST_MATRIX.md 第 7 至 9 节。

绿：同样的步骤，提交换成上述绿提交，目标测试换成 `PSL-01 PSL-02 PSL-03 PSL-04 PSL-05 PSL-06 PSL-07 PSL-08 PSL-09 WQ-01 WQ-02 WQ-03 WQ-04 WQ-05 WQ-06 WQ-07 WQ-08 WQ-09 WQ-10 STP-01 STP-02 STP-03 STP-04 STP-05 STP-06 STP-07 STP-08 STP-09 STP-10 STP-11 STP-12 STP-13 STP-14 STP-15 STP-16 STP-17 STP-18 STP-19`，预期全部 PASS。

## C. Windows：完整回归与逐项比较

```bat
rem 基点：输入分支 HEAD
git -C <base-clone> checkout 29fa7960c92b69bb3282280b8108c6dab4c3eea8
<base-clone>\tools\windows\validate.cmd -OutDir C:\acpval\base-win64-debug
rem 候选
git -C <cand-clone> checkout ddbba75b817cedc48889315c93cfed4756962011
<cand-clone>\tools\windows\validate.cmd -OutDir C:\acpval\cand-win64-debug
python -I <cand-clone>\tools\regress\compare_runs.py --baseline C:\acpval\base-win64-debug --candidate C:\acpval\cand-win64-debug --known <cand-clone>\tools\regress\known-failures.json --base-commit 29fa7960c92b69bb3282280b8108c6dab4c3eea8 --candidate-commit ddbba75b817cedc48889315c93cfed4756962011 --json-out C:\acpval\cmp-win64-debug.json
echo %ERRORLEVEL%
```

- 基点上没有 PSL-*、WQ-07、WQ-08：它们是“新测试”，`compare_runs.py` 要求它们在候选上 PASS，不会因基线缺失而忽略。
- 当前版本实测 verdict 为 `REGRESSION`，原因见下面的更正。预期 verdict（原稿）：`NO_REGRESSION_WITH_RETAINED`（FA2-S05 等按配置保留），**不是** “全部通过”。`ALL_PASS` 只有在没有任何保留失败时出现。
- 更正（第四版实际运行）：上一条预期在两种情况下达不到，比较会判 `REGRESSION`（退出码 1）。① Win64 FullDebug 和 Win32 Debug：T23 的失败消息含内存错误，`compare_runs.py` 对内存错误和 FastMM 日志一律不豁免，即使列在 `known-failures.json` 中。② 账户不能创建符号链接时：T22 在基点和候选都是 SKIP，但它不在 `known-failures.json` 中。此时逐条查看 `BLOCK` 项是否在基点上同样存在；不要为此改脚本或已知失败清单。
- 若 LFS-13 失败：保留 `results\runs\default\` 下的日志，单独判断是否与本轮改动相关；它不在 `known-failures.json` 中，比较会判 REGRESSION。
- 对 Win64 FullDebug、Win32 Debug 重复，基点和候选必须是同一配置。

## D. Windows：压力与资源

工具包按 runner 默认每个测试 60 s 的上限运行；PSL-10/11/12 可能超过它（超时记为 FAIL，不算通过）。直接运行并给出更长的单测上限：

```bat
cd C:\acpval\cand-win64-debug\bin
AcpTestSuite.exe --suite=stress --isolate --timeout-ms=900000 --data-dir=<repo>\Tests --json=C:\acpval\stress-win64-debug.json --junit=C:\acpval\stress-win64-debug.xml
echo %ERRORLEVEL%
```

- PSL-10：3 种受控情况各 200 轮，每轮新进程内 agent，遇到第一个坏轮次就停止并报告轮次。
- PSL-11：固定种子 `20261223` 的 200 轮有界随机调度（xorshift32 决定 Stop 前的 yield 次数），失败消息带种子和轮次。
- PSL-12：每个场景先预热 10 轮，再测 100 轮的句柄与线程增长；上限 32 个句柄**未校准**，请记录实测值（DECISIONS D6）。精确泄漏只看 FullDebug 的 FastMM 日志。
- PSL-13：负向对照，每轮故意泄漏一个句柄，必须被识别；结束时关闭这些句柄。
- 出现 AV、无效指针或内存不足时，该进程后续结果不可信：`--isolate` 下每个测试独立进程。不要重跑到通过为止。

## E. 不要做的事

- 不加 `-IncludeRealAgent`（可能产生费用）；真实后端闭环需要所有者另行授权（任务书 8.3）。
- 不上传 `raw\` 目录；FullDebug 的 FastMM 报告只通过私有渠道交给所有者。
- 不为通过而修改测试、跳过测试或放宽阈值。
