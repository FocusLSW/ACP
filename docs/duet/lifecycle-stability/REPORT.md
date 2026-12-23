# 生命周期稳定性：结果报告

- 分支：`duet/lifecycle-stability`（自 `duet/queue-full-handoff`）
- 读取的输入 HEAD：`29fa7960c92b69bb3282280b8108c6dab4c3eea8`
- 候选代码提交：`275aba2f6f9ac94ddcaa36b95d22e79b7004a2c6`（之后只有文档和证据提交）
- 任务状态：COMPLETED（按任务书第 10 节的定义：可执行的部分已完成，Windows 编译和运行全部 NOT_RUN 并给出入口）
- **发布状态：NO-GO**。任务完成、测试通过、允许发布是三个不同结论；本轮只有第一个。
- **没有任何 Delphi 代码被编译或运行。** 本环境是 Linux，没有 Delphi、Windows、PowerShell、FastMM4。

## 1. 结果

| 项目 | 结果 | 证据 |
|---|---|---|
| 门控测试超时改为明确失败（阶段一 4.1） | 已实现，NOT_RUN | `5624405`；`Tests/Acp.Tests.WriterQueue.pas` |
| WQ-05 改名并收窄说明；新增 WQ-07（writer 阻塞、生产者停在已知点时 Stop）和 WQ-08（对照） | 已实现，NOT_RUN | `5624405` |
| 发送语义注释（4.2） | 已改，只改注释 | `0911be3`；`ACP/Acp.JsonRpc.pas` `SendJson` |
| 基点对候选逐项比较工具（4.3） | 已实现并自检 | `4819cdc`；`tools/regress/`；自检 24 例与变异测试 PASS |
| Prompt/Stop 根因（阶段二） | 已界定 | `ROOT_CAUSE.md`；交错模型 PASS |
| 红测试（阶段三） | 已提交，先于修复 | `2decb27`；`Tests/Acp.Tests.PromptStop.pas` |
| 最小修复（阶段三） | 已提交，NOT_RUN | `a5c8303`；`ACP/Acp.Session.pas` |
| 分层验证入口（阶段四） | 已给出，全部 NOT_RUN | `REPRODUCE.md`、`TEST_MATRIX.md` |
| 需所有者决定 | 9 项 | `DECISIONS.md` |

## 2. 问题与最终行为

**问题**：`TAcpAgent.Stop` 停止 JSON-RPC peer 后立即释放它，而 `Prompt`、`Cancel`、`SetConfigOption` 通过 `FAgent.FPeer` 直接使用 peer，没有任何在途登记。Stop 后开始的调用对 nil 解引用（确定性 AV，并泄漏已构造的请求参数）；Stop 开始前已经拿到指针的调用在已释放的 peer 上继续运行。

**修复后的行为**（`a5c8303`）：

- 会话方法和 `NewSession` 在 `FSessionsLock` 下登记对 peer 的使用，返回时交还。
- Stop 在同一把锁下先标记关闭，再停止 peer（照旧失败掉等应答的请求，唤醒等待者），只在没有使用者时释放 peer；否则由最后一个交还的调用释放。Stop 不等待这些调用。
- Stop 开始后才开始的调用在分配或发送任何东西之前抛 `EAcpDisconnectedError`，会话状态不变。
- 两次重叠的 Stop 不会再二次释放（第二次立即返回；仍在契约之外）。
- 不变：公开 API、协议、回调线程语义、CloseSession 的 Prompt 占用检查、队满明确报错、1 ms PushTimeout、raw hook 位置、Stop 不排空队列。

## 3. 根因（摘要，详见 ROOT_CAUSE.md）

最早的无效访问：Stop 后的调用在 `TAcpJsonRpcPeer.GenerateId`（`Prompt`、`SetConfigOption`）或 `SendJson`（`Cancel`）中对 nil 解引用；与 Stop 交错的调用访问已被 `TAcpJsonRpcPeer.Destroy` 释放的 `FWriterQueue`、`FPendingLock`、`FPendingRequests`。同步缺口是 `FPeer` 的读与 `FreeAndNil(FPeer)` 之间没有任何登记。45 次 AV 与资源增长“与此一致”是推断，没有在云端复现。

## 4. 验证结果

本环境实际执行（`evidence/linux/commands.json`，输入提交 275aba2，工作树干净，13 条命令退出码全为 0）：工具包 Python 自检及变异测试、FakeAgent 数据一致性、比较工具自检及变异测试、生命周期交错模型（1–3 个调用方：修复前出现释放后使用和 nil 解引用，修复后无违例，两个故意改坏的修复被识别）、Delphi 启发式静态检查（Win64/Win32 Debug 0 错误，**不是编译**）、`git diff --check`。

未执行（NOT_RUN）：所有 Delphi 编译；所有 Win32/Win64 测试；FullDebug/FastMM；句柄与线程资源测量；压力测试；Release（BLOCKED）；Delphi 11.3；符号链接场景；真实后端。每个格子见 `TEST_MATRIX.md`。

## 5. 风险

- 代码从未被编译。语法、类型、重载解析错误都有可能；`delphi_check.py` 只覆盖一部分。
- 新测试依赖阅读得出的时序：例如 PSL-07 认为回调被挡住时 Stop 不可能返回（Stop 要 join 读线程，上限 10 s，测试在 5 s 内放行）。
- PSL-01/02/03/06 在旧代码上会把一个线程永久挂起来避免在已释放内存上运行；必须 `--isolate`，否则该线程一直留到进程结束。
- PSL-12 的句柄上限未校准。
- WQ-07、WQ-08 用 Toolhelp 线程数检查“没有留下线程”（结束后不多于开始时）。线程句柄被等待到后系统是否立即把它从快照中移除，没有在 Windows 上确认；如果这一项不稳定，应先看是否为测量噪声，不能直接改成通过。
- 回调中调用 Stop、10 s join 超时后释放 peer 这两个已知危险没有修复（DECISIONS D1、D2）。

## 6. 未做的事

- 没有建 PR、没有合并、没有改 main、没有发布。远程只推送了本分支。
- 没有启动真实后端或任何外部模型服务；没有安装软件。
- 任务书 8.1–8.5 的中长期项只给了方案（DECISIONS D5、D7、D8），没有实现。
- 私有安全补丁和审计日志并发问题不在本分支描述或修改。

## 7. 给 Codex 的验收入口

1. 看提交：`git log --oneline 29fa796..duet/lifecycle-stability`。代码与工具提交是 `5624405`、`0911be3`、`4819cdc`、`2decb27`（红）、`a5c8303`（修复）、`275aba2`；之后只有文档。
2. 在 Linux 上复跑 `REPRODUCE.md` A 节，与 `evidence/linux/commands.json` 对照。
3. 审查 `ACP/Acp.Session.pas` 中 `AcquirePeer`、`ReleasePeer`、`Stop`、`Prompt`、`Cancel`、`SetConfigOption`、`NewSession` 的改动，对照 `ROOT_CAUSE.md` 第 3 节的交错序列和 `tools/model/peer_lifetime.py`。
4. 在 Windows 上按 `REPRODUCE.md` B–D 节执行：红（2decb27）必须失败且失败消息归因到目标缺陷，绿（候选）必须通过，回归比较 verdict 不得为 REGRESSION。
5. 需要所有者决定的事项在 `DECISIONS.md`。
