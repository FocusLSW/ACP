# 生命周期稳定性：结果报告

- 分支：`duet/lifecycle-stability`（自 `duet/queue-full-handoff`）
- 读取的输入 HEAD：`29fa7960c92b69bb3282280b8108c6dab4c3eea8`
- 候选代码提交（绿）：`7e1e143ae7a6d26f5fe10446365ed5d0517031bf`（之后只有文档和证据提交）
- 红版本：分支 `duet/lifecycle-stability-red`，提交 `f78bc6050c1185ad0b6dd7f3dac3da825689bdc8`（= `2decb27` 加与绿版完全相同的全部测试修补，不含任何产品修复）
- 第一版候选 `275aba2` 已被独立验收否决：测试套件编译失败，见第 0 节。第二版 `ee6718e`/`5ff349e` 编译通过，但 4 个竞争测试的挂点没有命中，见第 0b 节。第三版 `bde12b9`/`728368a` 暴露了一个真实产品问题，见第 0c 节。
- 任务状态：PARTIAL。三次独立验收都没有通过。“Stop 后拒绝新调用”已由红绿 PSL-05 支持；“Stop 期间在途调用”的绿侧在第三次验收中失败，原因是一个真实产品问题（队列关闭后发送未入队却报告成功），已在 `7e1e143` 修复，尚未运行。
- **发布状态：NO-GO**。任务完成、测试通过、允许发布是三个不同结论；本轮只有第一个。
- **没有任何 Delphi 代码被编译或运行。** 本环境是 Linux，没有 Delphi、Windows、PowerShell、FastMM4。

## 0. 第一次独立验收（所有者在 Windows 上执行，2026-12-23）

结论：**不通过，NO-GO**。三个辅助程序编译成功，`AcpTestSuite` 在 Win64 Debug、Win64 FullDebug、Win32 Debug 下都编译失败：`Tests/Acp.Tests.PromptStop.pas` 第 455、810 行 `TRig.Create(Gate.Hook)` 报 E2010（匿名方法类型与对象方法类型不兼容）。因此 Delphi 测试、FastMM、压力测试都没有运行，不能据此认可修复有效。这条结果来自所有者的消息，原始报告在所有者本机，本环境读不到。

原因：不带括号的 `Gate.Hook` 被编译器当成方法指针，而不是调用它取得方法引用。本仓库的启发式静态检查没有发现这类类型错误，它不能代替编译。

处理（`ee6718e`，只改测试）：先调用 `Gate.Hook()`，把结果存进 `TAcpRawMessageEvent` 类型的变量再传入。同一修补以 cherry-pick 放到红分支 `duet/lifecycle-stability-red`（`5ff349e`），红绿两侧的 `Tests/` 与 `AcpTestSuite.dpr` 完全相同（`git diff 5ff349e ee6718e -- Tests AcpTestSuite.dpr` 为空），产品代码只差 `ACP/Acp.Session.pas`。这一版在第二次验收中编译通过（见 0b 节）。

验收中保留的两点（仍未解决，见 DECISIONS D1、D2）：
- 在回调里调用 Stop、读/写线程 join 超时后仍释放 peer，这两个风险没有修复。
- D2 中“保留 peer 避免 UAF”不能直接认定安全：被孤立的线程还会用到 Agent、logger、会话对象和用户回调，只保留 peer 不够；多次超时还会累计泄漏。

## 0b. 第二次独立验收（所有者在 Windows 上执行，提交 ee6718e / 5ff349e）

结论：**编译通过，定向验收不通过，NO-GO**。以下结果来自所有者的消息，原始报告在所有者本机，本环境读不到。

- 红、绿两侧在 Win64 Debug、Win64 FullDebug、Win32 Debug 下合计 24 次构建全部成功，E2010 已消除。
- 绿版每个配置 16 个定向测试通过 12 个。失败的是 PSL-01、PSL-02、PSL-03、PSL-06，原因都是挂点没有命中。
- 根因（所有者确认）：Delphi 的 `TJSONObject.ToJSON` 把 `/` 写成 `\/`，测试却按未转义的字符串 `"method":"session/prompt"` 匹配原始行。这 4 个测试因此根本没有制造出在途竞争，它们的失败（红绿两侧都一样）不能算作对修复的验证。
- 红版 PSL-05 复现了 `EAccessViolation`，绿版在三个配置下都通过：这支持修复中“Stop 后拒绝新调用”这一部分。
- FullDebug 没有 FastMM 日志，运行结束后没有剩余进程。

处理（`bde12b9`，只改测试）：挂点改为解析每一行 JSON，比较 `method` 成员；新增 PSL-09 作为匹配器的对照（转义与不转义的 `/`、只在负载中提到方法名的应答、非 JSON 行、当前编译器 `ToJSON` 的实际输出）。同一修补以 cherry-pick 放到红分支（`728368a`），两侧 `Tests/` 与 `AcpTestSuite.dpr` 完全相同。修补后还没有在 Windows 上运行，“Stop 期间在途调用不被释放”这部分修复仍未得到验证。

## 0c. 第三次独立验收（提交 bde12b9 / 728368a）

结论：**不通过，NO-GO，D1、D2 未关闭**。以下来自所有者的消息，原始报告在所有者本机，本环境读不到。

- 24 次构建全部成功，PSL-09 在六组（三个配置 × 红绿）全部通过。
- 红版有效复现了原问题。
- 绿版未通过：请求类方法（PSL-01/03/06）得到 `EAcpJsonRpcError`（Peer stopped），与测试预期的 `EAcpDisconnectedError` 不同；PSL-02 的 Cancel 出现“未入队却正常返回”。

原因（按现象和代码推断，WQ-09/10 用于直接证实）：在这台机器的 RTL 上，`TThreadedQueue.PushItem` 遇到已被 `DoShutDown` 关闭的队列时返回 wrSignaled，但不入队。`SendJson` 把它当成“已接受”：通知（Cancel）正常返回，消息其实从未入队；请求则继续等待，而它的 pending 早已被 Stop 的 `FailAllPending` 失败掉，于是得到 Peer stopped。所以测试预期本身是对的，是产品错了：一次从未入队的发送不能报告成功。这也意味着 `c4cd3dd` 所说的“停止后发送抛 `EAcpDisconnectedError`”只在 FStopping 检查拦住时成立，检查与入队之间的窗口里会静默丢弃。

处理：
- `cda597d`（测试，红绿两侧相同）：新增 WQ-09（通知）、WQ-10（请求），把一次发送挡在 FStopping 检查之后、入队之前，等 Stop 完成再放行，要求立即抛 `EAcpDisconnectedError` 且一行都不写出。PSL-11 声明一条合法的 llError（Stop 关闭 transport 后写线程才写出的那一行）。
- `7e1e143`（产品，仅绿侧）：`SendJson` 在 PushItem 返回 wrSignaled 后检查队列的 `ShutDown`，已关闭就抛 `EAcpDisconnectedError`。正常返回从此只表示“关闭前已入队”。代价是一个极窄的窗口：写线程在 Stop 设置 FStopping 前已经取走的那一行会被写出，但调用方看到的是异常。

为什么连续三轮都要靠验收才发现问题：这个环境没有 Delphi 编译器和 Windows，测试的预期是我凭阅读和对 RTL 行为的记忆写的。其中两条记忆是错的：`ToJSON` 会转义 `/`；`PushItem` 在队列关闭后会返回成功但不入队。另外，静态检查查不出类型错误（E2010）。交错模型也沿用了同样错误的 RTL 假设，所以没有发现问题。这次的做法：
- 把整套测试在红绿两侧逐条推演执行路径，写进 TEST_MATRIX.md 第 3 节，下次验收可以逐行对照。
- 把每条预判所依赖的 RTL 行为单独列出，并标明是否已被实际运行证实（第 5 节）。
- 用 WQ-09/10 直接测 R2。
- 失败消息都带上实际的异常类和消息，一轮就能定位。

## 1. 结果

| 项目 | 结果 | 证据 |
|---|---|---|
| 门控测试超时改为明确失败（阶段一 4.1） | 已实现，NOT_RUN | `5624405`；`Tests/Acp.Tests.WriterQueue.pas` |
| WQ-05 改名并收窄说明；新增 WQ-07（writer 阻塞、生产者停在已知点时 Stop）和 WQ-08（对照） | 已实现，NOT_RUN | `5624405` |
| 发送语义注释（4.2） | 已改，只改注释 | `0911be3`；`ACP/Acp.JsonRpc.pas` `SendJson` |
| 基点对候选逐项比较工具（4.3） | 已实现并自检 | `4819cdc`；`tools/regress/`；自检 24 例与变异测试 PASS |
| Prompt/Stop 根因（阶段二） | 已界定 | `ROOT_CAUSE.md`；交错模型 PASS |
| 红测试（阶段三） | 已提交，先于修复；第一版不能编译，已修补 | `2decb27`，修补后红版本 `5ff349e`；`Tests/Acp.Tests.PromptStop.pas` |
| 最小修复（阶段三） | 已提交；“Stop 后拒绝”已实测通过，其余未通过验收 | `a5c8303`；`ACP/Acp.Session.pas` |
| 队列关闭后发送不得报告成功 | 已提交，NOT_RUN | `7e1e143`；`ACP/Acp.JsonRpc.pas` `SendJson` |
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

本环境实际执行（`evidence/linux/commands.json`，输入提交 7e1e143，工作树干净，13 条命令退出码全为 0）：工具包 Python 自检及变异测试、FakeAgent 数据一致性、比较工具自检及变异测试、生命周期交错模型（1–3 个调用方：修复前出现释放后使用和 nil 解引用，修复后无违例，两个故意改坏的修复被识别）、Delphi 启发式静态检查（Win64/Win32 Debug 0 错误，**不是编译**）、`git diff --check`。

未执行（NOT_RUN）：所有 Delphi 编译；所有 Win32/Win64 测试；FullDebug/FastMM；句柄与线程资源测量；压力测试；Release（BLOCKED）；Delphi 11.3；符号链接场景；真实后端。每个格子见 `TEST_MATRIX.md`。

## 5. 风险

- 修补后的代码仍未被编译。第一版已经证明启发式检查会漏掉类型错误（E2010），所以还可能有别的编译错误。
- 新测试依赖阅读得出的时序：例如 PSL-07 认为回调被挡住时 Stop 不可能返回（Stop 要 join 读线程，上限 10 s，测试在 5 s 内放行）。
- PSL-01/02/03/06 在旧代码上会把一个线程永久挂起来避免在已释放内存上运行；必须 `--isolate`，否则该线程一直留到进程结束。
- PSL-12 的句柄上限未校准。
- WQ-07、WQ-08 用 Toolhelp 线程数检查“没有留下线程”（结束后不多于开始时）。线程句柄被等待到后系统是否立即把它从快照中移除，没有在 Windows 上确认；如果这一项不稳定，应先看是否为测量噪声，不能直接改成通过。
- 回调中调用 Stop、10 s join 超时后释放 peer 这两个已知危险没有修复（DECISIONS D1、D2）；D2 的“保留 peer”方案经验收指出依赖面不止 peer，不能直接认定安全。

## 6. 未做的事

- 没有建 PR、没有合并、没有改 main、没有发布。远程只推送了本分支。
- 没有启动真实后端或任何外部模型服务；没有安装软件。
- 任务书 8.1–8.5 的中长期项只给了方案（DECISIONS D5、D7、D8），没有实现。
- 私有安全补丁和审计日志并发问题不在本分支描述或修改。

## 7. 给 Codex 的验收入口

1. 看提交：`git log --oneline 29fa796..duet/lifecycle-stability`。代码与工具提交是 `5624405`、`0911be3`、`4819cdc`、`2decb27`（红测试）、`a5c8303`（修复）、`275aba2`、`ee6718e`（测试编译修补）、`bde12b9`（挂点改为解析 method）、`cda597d`（WQ-09/10）、`7e1e143`（JsonRpc 队列关闭修复）；其余只有文档。红版本是 `duet/lifecycle-stability-red` 的 `f78bc60`。
2. 在 Linux 上复跑 `REPRODUCE.md` A 节，与 `evidence/linux/commands.json` 对照。
3. 审查 `ACP/Acp.Session.pas` 中 `AcquirePeer`、`ReleasePeer`、`Stop`、`Prompt`、`Cancel`、`SetConfigOption`、`NewSession` 的改动，对照 `ROOT_CAUSE.md` 第 3 节的交错序列和 `tools/model/peer_lifetime.py`。
4. 在 Windows 上按 `REPRODUCE.md` B–D 节执行，并与 TEST_MATRIX.md 第 3 节逐行对照：红（f78bc60）必须失败且失败消息归因到目标缺陷，绿（候选）必须通过，回归比较 verdict 不得为 REGRESSION。
5. 需要所有者决定的事项在 `DECISIONS.md`。
