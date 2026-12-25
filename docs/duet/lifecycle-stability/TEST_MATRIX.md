# 测试矩阵

> 当前权威结果：见 [REPORT.md](REPORT.md)、[STATUS.json](STATUS.json) 和 [Windows复核摘要](evidence/windows-d1d2-summary.json)。当前代码见第 9 节（绿 `ddbba75`，红 `87d6e2b`）；独立复核只覆盖到 `58b9e83`。以下既有逐轮表格保留为历史；旧候选的NOT_RUN不表示当前Windows未运行。当前全量比较仍为REGRESSION。

状态值：PASS、FAIL、SKIP、NOT_RUN、BLOCKED。只有实际执行并保存了证据的格子才能写 PASS 或 FAIL。

- 候选代码提交（绿）：`7e1e143ae7a6d26f5fe10446365ed5d0517031bf`（最后一个改动代码、测试或工具的提交；之后的提交只加文档和证据）。
- 红版本：`duet/lifecycle-stability-red` 的 `f78bc6050c1185ad0b6dd7f3dac3da825689bdc8`（`2decb27` + 与绿版完全相同的全部测试修补，不含任何产品修复）。产品修复：`a5c8303`（Session）、`7e1e143`（JsonRpc 队列关闭）。产品修复：`a5c8303`。
- 第一版候选 `275aba2`：所有者独立验收时 `AcpTestSuite` 在 Win64 Debug、Win64 FullDebug、Win32 Debug 下都编译失败（E2010，`Tests/Acp.Tests.PromptStop.pas` 两处）。三个辅助程序编译成功。下表的“编译”行记录这次结果。
- 第二版 `ee6718e`（绿）/ `5ff349e`（红）：所有者第二次验收，结果见下表；PSL-01/02/03/06 的挂点因 `/` 被写成 `\/` 而没有命中。第三版 `bde12b9` / `728368a`：所有者第三次验收，结果见下表。第四版 `7e1e143` / `f78bc60` 还没有运行。
- 基点：输入分支 HEAD `29fa7960c92b69bb3282280b8108c6dab4c3eea8`；集成基点 `29c24b8`。

## 1. 本环境实际执行的检查（Linux，无 Delphi，无 Windows）

证据：`evidence/linux/commands.json`（每条命令的 argv、开始结束时间、耗时、退出码、是否超时、日志文件、输入提交 7e1e143、工作树干净）。

| 检查 | 结果 | 说明 |
|---|---|---|
| `git diff --check 29fa796 HEAD` | PASS | 无空白错误 |
| Windows 工具包 Python 自检 `check_kit.py` | PASS（124/124） | 不运行 PowerShell |
| 工具包自检变异测试 | PASS | |
| FakeAgent 场景 / 夹具是否与生成器一致 | PASS | |
| FakeAgent 消息结构检查 | PASS（结构检查） | 没有 ACP JSON schema 副本，只做结构检查，不代表 schema 验证 |
| `compare_runs.py` 自检 24 例 | PASS | 合成样本：新增 FAIL、删测试、丢报告、空报告、FastMM 日志、超时、退出码矛盾等均判失败 |
| `compare_runs.py` 变异测试 4 项 | PASS | 故意改坏判定后自检能发现 |
| 生命周期交错模型（1/2/3 个调用方） | PASS | 修复前有 P1/P2 违例，修复后无违例，两个故意改坏的修复被抓到 |
| Delphi 静态检查 Win64 Debug / Win32 Debug | PASS（0 错误） | **不是编译**：启发式检查，不能替代 dcc |

## 2. Windows 层次（全部 NOT_RUN）

本环境没有 Windows、Delphi、FastMM4，也没有 PowerShell。以下全部是 NOT_RUN，执行方法见 REPRODUCE.md。

| 层次 | Win64 Debug | Win64 FullDebug | Win32 Debug | Release |
|---|---|---|---|---|
| 编译 275aba2（第一版，所有者执行） | FAIL（E2010） | FAIL（E2010） | FAIL（E2010） | BLOCKED |
| 编译 ee6718e / 5ff349e（所有者执行，红绿合计 24 次构建） | PASS | PASS | PASS | BLOCKED（工具包无 Release 配置，见 DECISIONS D7） |
| 定向红 5ff349e：PSL-05 | FAIL（EAccessViolation，有效红） | FAIL（同左） | FAIL（同左） | BLOCKED |
| 定向红 5ff349e：PSL-01/02/03/06 | 无效（挂点未命中） | 无效 | 无效 | BLOCKED |
| 定向绿 ee6718e：16 个目标测试 | 12/16；PSL-01/02/03/06 FAIL（挂点未命中，无效） | 12/16，同左 | 12/16，同左 | BLOCKED |
| FullDebug FastMM 日志（ee6718e / 5ff349e） | 不适用 | 无日志 | 不适用 | BLOCKED |
| 编译 bde12b9 / 728368a（第三版，所有者执行，24 次构建） | PASS | PASS | PASS | BLOCKED |
| PSL-09（第三版，红绿两侧） | PASS | PASS | PASS | BLOCKED |
| 定向红 728368a | 有效复现原问题（所有者报告） | 同左 | 同左 | BLOCKED |
| 定向绿 bde12b9 | FAIL：PSL-01/03/06 得到 `EAcpJsonRpcError`（Peer stopped），PSL-02 Cancel 未入队却正常返回 | 同左 | 同左 | BLOCKED |
| 编译 7e1e143 / f78bc60（第四版） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 定向红：f78bc60 上 PSL-01/02/03/05/06、WQ-09、WQ-10 各 3 次，PSL-09 | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 定向绿：7e1e143 上 PSL-01..09、WQ-01..10 各 3 次 | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 已有回归：default、pending-fix（含 WQ、LFS-01..13、SCL-01..09） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 基点对候选逐项比较（`compare_runs.py`） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 竞争压力：PSL-10（3 种受控情况各 200 轮）、PSL-11（200 轮有界随机） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 资源基线：PSL-12（3 个场景各 100 轮） | NOT_RUN | NOT_RUN（0 错误 0 泄漏须在此列判定） | NOT_RUN | BLOCKED |
| 判定负向对照：PSL-13（句柄泄漏）、`compare_runs` 对 FastMM 日志 | NOT_RUN（PSL-13） | NOT_RUN | NOT_RUN | BLOCKED |
| FastMM 泄漏对照 | 不适用（Debug 无 FastMM，不能声称检测成功） | NOT_RUN | 不适用 | BLOCKED |
| Delphi 11.3 | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 符号链接权限场景（fs-ntfs） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 真实后端闭环（候选提交） | NOT_RUN（未授权，未启动外部服务） | | | |

## 3. 第四版的阅读级预判（红 f78bc60、绿 7e1e143）

下表是按代码逐步推演的结果，**不是运行结果**。下次验收可以逐行对照；不一致的地方就是我的推演错了，请把实际消息贴回来。“依赖”一栏列出该预判所依赖、尚未或已经被实际运行证实的 RTL / 环境行为（编号见第 5 节）。

### 3.1 新增和修改过的测试

| 测试 | 红 f78bc60 预判 | 绿 7e1e143 预判 | 绿侧执行路径要点 | 依赖 |
|---|---|---|---|---|
| WQ-01..06 | PASS | PASS | 不涉及停止竞争；只多了“闸门未超时”断言 | — |
| WQ-07 | PASS | PASS | Stop 时 writer 在 SendLine 内（Close 时记录），Close 放行后 SendLine 抛错不记录；之后的发送在 FStopping 检查处抛 `EAcpDisconnectedError` | R5 |
| WQ-08 | PASS | PASS | 未打开的闸门记为超时，不算写出 | — |
| WQ-09（新） | **FAIL**：outcome 为空（通知未入队却正常返回） | PASS：`EAcpDisconnectedError`，写出 0 行 | 通知被挡在 FStopping 检查之后、PushItem 之前；Stop 完成；放行后 PushItem 返回 wrSignaled 但未入队，新增的 `ShutDown` 检查抛错 | R2、R4 |
| WQ-10（新） | **FAIL**：`EAcpJsonRpcError`（Peer stopped） | PASS：`EAcpDisconnectedError`，立即返回 | 同上，请求路径；旧代码 SendJson 正常返回，等到已被 Stop 失败的 pending | R2、R4 |
| PSL-01 Prompt 在发送中 | **FAIL**：“Stop freed the JSON-RPC peer while a call was still inside it”，线程被挂起 | PASS：`EAcpDisconnectedError`，peer 在调用返回后释放 1 次 | AcquirePeer→挂在 SendJson；Stop：关闭标记、Peer.Stop（FailAllPending 失败掉它的 pending）、users=1 故转入 retired；放行后 PushItem 未入队→`ShutDown` 检查抛 Disconnected→SendRequest 释放 pending→RunPrompt 置 failed 并重抛→ReleasePeer 释放 peer | R1、R2、R4 |
| PSL-02 Cancel 在发送中 | **FAIL**：同 PSL-01 | PASS：`EAcpDisconnectedError` | 同上，通知路径；第三版正是这里“未入队却正常返回” | R1、R2、R4 |
| PSL-03 SetConfigOption 在发送中 | **FAIL**：同 PSL-01 | PASS：`EAcpDisconnectedError` | 同 PSL-01 | R1、R2、R4 |
| PSL-04 三个等应答的 Prompt | PASS（有极窄的读已释放内存窗口，不预期出错） | PASS：每个都是 `EAcpJsonRpcError`（Peer stopped） | 已写出、在 Wait 中；Stop 的 FailAllPending 唤醒；这里 Peer stopped 是正确语义（请求已发出，被 Stop 失败） | R1 |
| PSL-05 Stop 后调用 | **FAIL**：`EAccessViolation`（第二、三次验收已实测） | PASS（第二次验收已实测） | AcquirePeer 在分配前拒绝 | R6 |
| PSL-06 重复 Stop | **FAIL**：同 PSL-01 | PASS | 第二次 Stop 因状态已是 stopped 直接返回；其余同 PSL-01 | R1、R2、R4 |
| PSL-07 回调运行时 Stop | PASS | PASS（第二次验收已实测通过） | 回调中 Cancel：红侧在 FStopping 检查处抛、绿侧在 AcquirePeer 处抛，都是 `EAcpDisconnectedError` | — |
| PSL-08 两个独立 agent | PASS | PASS（第二次验收已实测通过） | | — |
| PSL-09 匹配器对照 | PASS（第三次验收已实测） | PASS（已实测） | | R1 |
| PSL-10 受控 200 轮（stress） | **FAIL**：第 2 类第 1 轮“peer freed while the prompt was held” | PASS | 第 1 类期望 Peer stopped，第 2、3 类期望 Disconnected | R1、R2、R4 |
| PSL-11 随机 200 轮（stress） | 很可能 FAIL（Stop 后的下一次 Prompt 访问空或已释放的 peer），不保证每次 | PASS | 结束方式只能是 Disconnected 或 Peer stopped；已声明 writer 在 Close 后写入的那一条 llError | R2、R4 |
| PSL-12 资源基线（stress） | 不确定（缺陷不在这些场景里触发） | PASS 取决于未校准的 32 句柄上限 | | R5、R7 |
| PSL-13 资源对照（stress） | PASS | PASS | | R7 |

### 3.2 已有测试

两处产品改动的影响面：会话方法在 Stop 开始后被拒（已有测试没有在 Stop 后调用会话方法，已逐个检查 `.Stop;` 之后的代码）；`SendJson` 在队列已关闭时抛错（只影响“通过 FStopping 检查之后、Stop 关闭队列之前”的极窄窗口，原来在这个窗口里会静默丢弃）。因此预判两侧都与基点 `29fa796` 相同：

| 测试 | 红、绿预判 |
|---|---|
| RUNNER01..14、RPC-01..13、BST、SES、TLOG、SCL-01..09、LFS-01..12、LIFE、LOG、PROC、RUN、STDERR、UPD、T01..T30（T03 real-agent、T22 fs-ntfs 不在 default） | 与基点相同 |
| FA2-S05 | 与基点相同：各配置都 FAIL（已知） |
| T23 | 与基点相同：Win64 FullDebug、Win32 Debug FAIL（已知） |
| LFS-13 | 与基点相同：可能间歇失败；若失败请保留日志 |
| FA2-P01..P04（pending-fix） | 与基点相同 |

## 4. 基线已知失败（不合并成统一白名单）

来自 DUET_HANDOFF.md，本轮未复测：Win64 Debug 有 FA2-S05；Win64 FullDebug 和 Win32 Debug 有 T23、FA2-S05；LFS-13 曾间歇失败。`tools/regress/known-failures.json` 按配置分别列出 FA2-S05、T23，LFS-13 不列（复现时保留日志，单独判断是否相关）。

## 5. 预判依赖的 RTL / 环境行为

| 编号 | 行为 | 状态 |
|---|---|---|
| R1 | `TJSONObject.ToJSON` 把 `/` 写成 `\/` | 第二次验收实测证实；测试已改为解析 method |
| R2 | `TThreadedQueue.PushItem` 在 `DoShutDown` 之后返回 wrSignaled 且不入队 | 由第三次验收的现象推断（Cancel 正常返回、请求得到 Peer stopped）；WQ-09/10 直接测它。若某个 RTL 版本改为返回 wrAbandoned，原有分支同样抛 `EAcpDisconnectedError` |
| R3 | `PopItem` 在关闭后对空队列返回 wrSignaled（空项）或 wrAbandoned | 写线程两种都处理；未单独证实 |
| R4 | `TThreadedQueue<T>.ShutDown` 属性存在 | **未编译证实**（第四版第一次用到） |
| R5 | 线程被 join 并释放后不再出现在 Toolhelp 快照中 | 未证实；WQ-07、WQ-08、PSL-12 依赖 |
| R6 | nil 对象上访问字段抛 `EAccessViolation` | 第二、三次验收实测证实（红 PSL-05） |
| R7 | `GetProcessHandleCount` 可用，句柄噪声小于 32/100 轮 | 未证实，上限未校准 |

## 6. D1/D2 实测（Windows，Delphi 12，2026-12-22）

绿 `e433300`（代码与测试），红 `0fbaa53`。两侧测试相同。新增 `Tests/Acp.Tests.StopSafety.pas`（STP-01..08，default 集合）。第 3 节第四版的预判同日实测一致。

全量 default + pending-fix + fs-ntfs（通过/失败/跳过）：

| 版本 | Win64 Debug | Win64 FullDebug | Win32 Debug |
|---|---|---|---|
| 绿 | 154/3/1 | 154/3/1 | 152/5/1 |
| 红 | 140/17/1 | 139/18/1 | 138/19/1 |

- 绿的失败项：FA2-S05、FA2-P01、FA2-P04、T23、LFS-13（仅 Win32，单独重跑 100 次：基点 21 次失败，绿 18 次）。跳过：T22。
- 定向每项 3 次：绿 PSL-01..09、WQ-01..10、STP-01..08 每配置 81/81 通过。红 PSL-01/02/03/05/06、WQ-09/10、STP-01..04/06..08 每配置 42/42 按预期原因失败；对照 PSL-09、STP-05 6/6 通过。
- 压力 PSL-10..13（1 次）：绿全过；红三配置 PSL-10、PSL-11 失败。
- 红 FullDebug 中带挂起线程的测试写泄漏报告很慢（单个近 1 分钟），定向时单测上限用 300 s。全量回归用默认 60 s，红 FullDebug 的 STP-08 因此记为超时，不算有效红；定向 3 次是按预期原因失败。
- 绿 FullDebug 唯一的 FastMM 日志来自 T23，泄漏清单与基点一致。

## 7. 真实子进程与管道卡死（Windows，Delphi 12，2026-12-23）

绿 `4b9f09d`（代码与测试），红 `973cb61`，两侧测试相同。新增 STP-09..12，使用 `FakeAgent.exe`（新模式 `stall-stdin`、`stderr-holder`）和真实管道。

| 用例 | 场景 | 绿 | 红 |
|---|---|---|---|
| STP-09 | 子进程停止读 stdin，写线程卡在 `WriteFile` | Stop 约 2 s 返回 | Stop 30 s 不返回 |
| STP-10 | 回调挂住读线程，10 s join 超时 | 保留并回收 | Free 释放了运行中线程仍在用的内容 |
| STP-11 | 4 个同时卡住 | 第 5 个 Start 被拒，不启动子进程；回收后可再启动 | 同 STP-10 |
| STP-12 | 孙进程仍持有 stderr 写端 | Stop 十几毫秒返回 | Stop 20 s 不返回 |

STP-09、STP-12 发现两个产品缺陷，红绿两版原本都有：同步管道上有未完成 I/O 时 `CloseHandle` 会阻塞（探针实测，写方向），`Stop` 因此走不到任何超时。修复：关句柄前用 `CancelIoEx` 取消，等线程离开后再关；取消不掉就放弃关闭，不阻塞。

- 全量 default + pending-fix + fs-ntfs（通过/失败/跳过），绿：Win64 Debug 158/3/1，Win64 FullDebug 158/3/1，Win32 Debug 157/4/1。失败：FA2-S05、FA2-P01（非 FullDebug）、FA2-P04、T23（FullDebug、Win32）；跳过 T22。
- 红（提交前同内容工作区）：三配置均 140/21/1。
- 定向每项 3 次：绿 31 项每配置 93/93；红 18 个目标项每配置 54 次失败，对照 PSL-09、STP-05 6 次通过。
- 压力 PSL-10..13：绿 12/12；红在各配置有 PSL-10/11 中的 1 至 2 项失败。
- 基线比较三配置仍为 REGRESSION，阻塞项只有两侧同样失败/跳过的 FA2-S05、T22、T23（含其 FastMM 日志）。
- 同日另一次绿版全量运行中 Win64 Debug 的 LFS-13 失败；单独重复 100 次，基点与绿版各 6 次失败。
- 绿 FullDebug 唯一的 FastMM 日志来自 T23，泄漏清单与基点一致。

未覆盖：读方向卡住由对端半行输出造成的情况（读前先 `PeekNamedPipe`，按代码不会阻塞，未单独测）；`Stop` 从 stderr 的 OnLine 回调中调用；取消超时后的放弃分支。本节结果尚无独立复核。

## 8. 补测未覆盖分支（2026-12-23）

绿 `53cbe16`，红 `e4ee3ba`，产品代码未改。新增 STP-13..16（stderr 线程上 Stop/Free；两个放弃关闭分支）。预期与实测一致，详见 VERIFICATION_HANDOFF.md。

## 9. 收紧测试与两个产品缺陷（2026-12-23）

绿 `ddbba75`，红 `87d6e2b`，两侧测试相同。测试提交：绿 `6705918`，红 `b14d1c0`。

测试改动：STP-09 在写 I/O 处断言错误码 995；STP-12 只验证取消挂起的读；STP-16 改用复制子进程句柄判断读端是否关闭，强制隔离，等待与清理都有上限。新增 STP-17..19。

| 用例 | 场景 | 绿 | 红 |
|---|---|---|---|
| STP-17 | 写线程停在用户日志器内 | Stop 22.0 s 返回，子进程被强制终止（退出码 1） | Stop 10.1 s 返回，子进程正常退出（0） |
| STP-18 | 两个 agent 的 Start 交叠 | 各子进程只继承自己的管道（修复后 4.2 s 通过） | 失败 |
| STP-19 | stderr 读线程恰在放弃过程中结束 | 线程对象与读端都释放（修复后 6.4 s 通过） | 失败 |

STP-18、STP-19 在修复前的绿版（`6705918`）上同样失败，是两个真实缺陷：

- `CreateProcess` 继承了进程内所有可继承句柄，另一个 agent 的子进程会持有本 agent 的管道。修复：用 `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` 只继承本次启动的三个句柄。宿主程序里其他开启继承的 `CreateProcess` 调用不受此约束。
- 放弃 stderr 读线程时靠事后设置 `FreeOnTerminate`，线程若恰好已结束就泄漏。修复：`Stop` 与线程各做一次原子计数，后到者负责释放。

STP-17 说明在这一场景下绿版比红版慢约 12 s，并且要强制终止子进程。

结果（通过/失败/跳过）：

| 版本 | Win64 Debug | Win64 FullDebug | Win32 Debug |
|---|---|---|---|
| 绿 | 165/3/1 | 165/3/1 | 164/4/1 |
| 红 | 142/26/1 | 142/26/1 | 141/27/1 |
| 基点 | 133/3/1 | 133/3/1 | 132/4/1 |

- 绿失败：FA2-S05、FA2-P04、FA2-P01（本轮 FullDebug 通过）、T23（FullDebug、Win32）；跳过 T22。
- 定向（STP-09..19 三次，其余 PSL/WQ/STP 一次）：绿 180/180，无 FastMM 日志，退出码全 0；红 57 通过、123 失败。
- 压力 PSL-10..13：绿 12/12；红各配置 PSL-10、PSL-11 中有 1 至 2 项失败。
- 九次全量运行后均无残留进程；定向与压力前后二进制哈希不变。
- `compare_runs.py` 三配置仍为 REGRESSION，阻塞项只有 T22（两侧跳过）和 T23（FullDebug、Win32，两侧失败）。
- 上一轮红版 Win32 比另两个配置多出的一项失败是 T23；基点和绿版在 Win32、FullDebug 上同样失败。

`Stop` 耗时上限（读代码相加，默认 `ShutdownTimeoutMs`）：关闭 5 s + 读线程 10 s + 写线程 10 s + 二次关闭 5 s + 等子进程（默认 `ShutdownTimeoutMs` 5 s） + 终止后 3 s + stderr 5 s，约 43 s。用户日志器和回调内的时间不计在内，没有上限。超过等待时限时子进程会被强制终止。

未修与未测：

- `SendLine` 在读取 `GetLastError` 之前调用了会写日志的 `SetState`，日志器可能改写错误码（读代码得出，未测）。
- 直接使用 `TAcpJsonRpcPeer` 时，`Destroy` 仍有与 STP-19 同类的竞争。
- 单元 finalization 与 DLL 卸载未测。建议先定支持范围：仅支持在进程正常退出前停掉所有 agent；不支持在仍有保留线程时卸载含本库的 DLL。此范围待所有者确认。

## 10. 独立复核发现的两个问题（2026-12-23）

绿 `dd20bb5`，红 `7f257ea`，两侧测试相同。修复前的绿版（`767d084`）上 STP-20、STP-21 都失败。

| 用例 | 场景 | 绿 | 红 |
|---|---|---|---|
| STP-20 | 另一线程在 `Stop` 内时，`OnEvent` 回调里 `Free` | 抛 `EAcpError`，`Stop` 正常返回 | `Free` 直接返回 |
| STP-21 | 日志器在 `Stop` 内抛一次异常（三个打断点），再次 `Stop` | 子进程被结束，状态为已停止 | 三个打断点通过，之后后台线程抛 `EMonitorLockException`，记为失败 |

- 修复（当时只覆盖读线程能被 join 的情况，放弃路径见第 11 节）：`Stop` 记住尚未处置完的 peer，回调线程检查同时看它；拆除过程抛异常时交还 `Stop` 的占用标记，peer 的 `Stop` 可以从头重做。异常仍会抛给调用方。
- 仍有限制：日志器每次都在同一早期位置抛异常时，重试也无法推进；只有日志清理（`RetentOldLogs`）抛异常时，重试会让审计日志重复记录（读代码得出）。

结果（通过/失败/跳过）：

| 版本 | Win64 Debug | Win64 FullDebug | Win32 Debug |
|---|---|---|---|
| 绿 | 167/3/1 | 167/3/1 | 166/4/1 |
| 红 | 142/28/1 | 142/28/1 | 141/29/1 |
| 基点 | 133/3/1 | 132/4/1 | 131/5/1 |

- 绿失败：FA2-S05、FA2-P04、FA2-P01（本轮 FullDebug 通过）、T23（FullDebug、Win32）；跳过 T22。
- 基点的间歇项：FA2-P01，Win32 另有 LFS-13。
- 定向（STP-09..21 三次，其余 PSL/WQ/STP 一次）：绿 198/198，无 FastMM 日志，退出码全 0；红 57 通过、141 失败。
- 压力 PSL-10..13：绿 12/12；红 5 失败、7 通过。
- 九次全量运行后均无残留进程。
- `compare_runs.py` 三配置仍为 REGRESSION，阻塞项只有 T22 和 T23。

## 11. 放弃读线程后回调里 Free（2026-12-24）

绿 `b5b5d3e`，红 `c40ec91`，两侧测试相同。第三次独立复核发现第 10 节的第一个修复没有覆盖放弃路径：回调超过 10 s、`Stop` 放弃读线程但尚未结束时，回调里的 `Free` 直接返回；若此时另一个 agent 触发回收，原 `Stop` 抛 `EAccessViolation`（探针复现，执行者重跑确认）。

| 用例 | 场景 | 绿 | 红 |
|---|---|---|---|
| STP-22 | `Stop` 放弃读线程后、返回前，回调里 `Free` | 抛 `EAcpError`，`Stop` 正常返回，agent 之后被回收 | `Free` 直接返回 |

- 修复（当时判断条件是状态尚未置为已停止，早于 `Stop` 返回，见第 12 节）：回调线程检查也看被放弃的 peer。`Stop` 返回之后，被放弃线程上的 `Free` 行为不变（延迟释放）。
- 修复前的绿版（`1c56036` 加 STP-22）STP-22 失败。
- 此修复只有执行者自测。

结果（通过/失败/跳过）：

| 版本 | Win64 Debug | Win64 FullDebug | Win32 Debug |
|---|---|---|---|
| 绿 | 168/3/1 | 168/3/1 | 167/4/1 |
| 红 | 142/29/1 | 142/29/1 | 140/31/1 |
| 基点 | 133/3/1 | 133/3/1 | 132/4/1 |

- 绿失败：FA2-S05、FA2-P04、FA2-P01（FullDebug 本轮通过）、T23（FullDebug、Win32）；跳过 T22。
- 红 Win32 另有间歇项 LFS-13。
- 定向（STP-09..22 三次，其余 PSL/WQ/STP 一次）：绿 207/207，无 FastMM 日志，退出码全 0；红 57 通过、150 失败。
- 压力 PSL-10..13：绿 12/12；红 5 失败、7 通过。
- 九次全量运行后均无残留进程。
- `compare_runs.py` 三配置仍为 REGRESSION，阻塞项只有 T22 和 T23。

已知限制（第三次复核提出，未修）：
- 日志器每次都在 `Stop` 的同一早期位置抛异常时，agent 无法释放，子进程存活（基点相同）。
- 另一线程在 `Stop` 内时，回调里调 `Stop` 静默返回，不抛异常，与 README 的说法不一致。
- 传输 `Close` 记录“pending write could not be cancelled”时若日志器抛异常，泄漏 stdout 句柄（读代码）。

## 12. `Stop` 返回前的剩余窗口与补充验证（2026-12-25）

绿 `686f9f4`，红 `d7ae516`，两侧测试相同。

云端只读复核（未编译运行）指出 N1：`Stop` 先置为已停止，再写最后一条日志；这期间被放弃线程的回调里 `Free` 会被放行。执行者在 `b5b5d3e` 上用本地探针确认（FullDebug 6/6）：agent 在 `Stop` 返回前被回收；日志器随 agent 释放，或它在该行抛异常时，`Stop` 抛 `EAccessViolation`。

| 用例 | 场景 | 绿 | 红 |
|---|---|---|---|
| STP-23 | `Stop` 最后一条日志期间，回调里 `Free`（日志器正常；日志器抛异常） | 两种都抛 `EAcpError`，agent 不在 `Stop` 内回收 | `Free` 直接返回 |

- 修复：新增标志，记录“执行拆除的 `Stop` 尚未返回”，在正常路径和异常路径的最后一步清除；回调线程检查以它代替单纯的状态判断。
- 修复前 STP-23 失败，修复后通过；本地三个探针在修复后的代码上各 3 次，`Free` 都被拒绝，未见访问违例。
- 此修复只有执行者自测。

结果（通过/失败/跳过）：

| 版本 | Win64 Debug | Win64 FullDebug | Win32 Debug |
|---|---|---|---|
| 绿 | 169/3/1 | 169/3/1 | 168/4/1 |
| 红 | 142/30/1 | 142/30/1 | 141/31/1 |
| 基点 | 133/3/1 | 132/4/1 | 132/4/1 |

- 绿失败：FA2-S05、FA2-P04、FA2-P01（FullDebug 本轮通过）、T23（FullDebug、Win32）；跳过 T22。
- 定向（STP-09..23 三次，其余 PSL/WQ/STP 一次）：绿 216/216，无 FastMM 日志，退出码全 0；红 57 通过、159 失败。
- 压力 PSL-10..13：绿 12/12；红 5 失败、7 通过。
- 九次全量运行后均无残留进程。
- `compare_runs.py` 三配置仍为 REGRESSION，阻塞项只有 T22 和 T23。

对 `b5b5d3e` 的补充验证（执行者运行，探针测试未提交）：

| 项 | 结果 |
|---|---|
| STP-19 稳定性 | 三配置各 50 次全部通过，6.5–6.6 s；机器基本空闲，高负载未测 |
| `Stop` 进行中回调里调 `Stop` | 绿：静默返回，外层 `Stop` 正常。红：静默返回，但外层 `Stop` 抛 `EAccessViolation`（三配置一致） |
| `CreateProcess` 失败路径 | 路径不存在：20/20 抛 `EAcpProcessError`，句柄不增长，但在启动前的文件检查处失败，消息不含错误码 2。坏镜像：20/20 错误 193，句柄增 2 |
| `SendLine` 错误码 | 确认会被日志器改写（7/7：应记 109，记成注入值） |
| Delphi 11.3 | NOT_RUN（本机没有） |
