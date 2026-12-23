# 需要所有者决定的事项

下面的“推荐”只是执行 Agent 的建议，**没有任何一项被批准**，也没有实施（D4 除外：它描述的是本轮已实现的行为，需要所有者确认或否决）。

## D1 在会话回调（读线程）中调用 Stop

现状：`OnEvent`、`OnDisconnected` 和权限策略运行在读线程上。在这里调用 Stop 会让 `TAcpJsonRpcPeer.Stop` 等待自己所在的线程，10 s 后把它孤立，随后 peer 被释放，读线程返回循环后访问已释放的内存（见 D2）。本轮只在接口注释和 README 中写明“不得这样调用”。

| 选项 | 正确性 | 兼容性 | 锁顺序 / 重入 | 停止时延 | 资源上限 | 异常所有权 | 维护成本 |
|---|---|---|---|---|---|---|---|
| A 只写文档（现状） | 误用仍会 UAF | 不变 | 不变 | 误用时 10 s | 误用时孤立线程 | — | 无 |
| B Stop 检测到在 peer 的读线程上运行时抛 `EAcpError`，什么也不停 | 误用变为可见错误 | Stop 在这种情况下改为抛异常（契约变化） | 不变 | 立即 | 无新增 | 调用方的回调收到异常；`HandleSessionUpdate` 会捕获并记 llError | 小：peer 需要暴露“当前线程是否为读线程” |
| C 检测到后把 Stop 交给一个新线程异步执行，立即返回 | 正确，但 Stop 返回时还没停 | 改变 Stop“返回即已停止”的语义 | 新线程要与 Destroy 协调（Destroy 必须等它） | 调用方看到 0，实际与现在相同 | 每次多一个线程 | Stop 的异常无人接收 | 中 |
| D 检测到后跳过对自身的 join，读线程在回调返回后自行退出并由它释放 peer | 正确 | 契约基本不变 | peer 所有权要转给读线程，新的对象生命周期规则 | 立即 | 无 | — | 高 |

推荐 B：改动小、误用立刻可见，不引入新线程或新的所有权规则。需要所有者同意 Stop 在这种调用下抛异常。

## D2 读/写线程 join 超时（10 s）后仍释放 peer

现状：`TAcpJsonRpcPeer.Stop` 等待线程最多 10 s，超时就把线程设为 `FreeOnTerminate` 并继续；之后 peer 被释放（修复后由 Stop 或最后一个调用释放），被孤立的线程醒来后访问已释放的 peer。

| 选项 | 正确性 | 兼容性 | 停止时延 | 资源上限 | 维护成本 |
|---|---|---|---|---|---|
| A 有线程被孤立时不释放 peer（有界泄漏一个 peer 及其队列、字典），记 llWarn | 无 UAF | 不变 | 不变（10 s 上限） | 每次超时泄漏一个 peer | 小：peer 报告“有孤立线程”，agent 据此不释放 |
| B 无限等待线程退出 | 无 UAF | Stop 可能永不返回 | 无上限 | 无泄漏 | 小，但违反“不引入无限等待” |
| C 加长上限 | 只缩小概率 | 不变 | 更长 | 不变 | 极小 |

推荐 A。它改变了超时时的资源行为（从 UAF 变为有界泄漏），所以先请所有者确认；配套需要一个 transport 在 Close 后仍阻塞的测试替身。

## D3 两个线程同时调用 Stop

现状（本轮修复后）：第二个 Stop 发现第一个已经认领，立即返回，不等待第一个完成。旧代码在这种情况下可能二次释放 peer。并发 Stop 仍然在契约之外。

| 选项 | 说明 |
|---|---|
| A 立即返回（现状） | 不会二次释放；第二个调用方可能在停止完成前就继续，如果随后 Free agent 仍属未定义 |
| B 第二个 Stop 等待第一个完成（加一个事件） | 语义更直观；多一处等待（有界于第一次 Stop 的时长） |
| C 第二个 Stop 抛 `EAcpError` | 误用可见，但 Destroy 中的 Stop 也可能遇到 |

推荐 B，前提是所有者希望把“并发 Stop”纳入契约；否则保持 A 并继续写明“不得并发”。

## D4 Stop 后调用会话方法的异常类型（本轮已实现，请确认）

本轮实现：`Prompt`、`Cancel`、`SetConfigOption`、`NewSession` 在 Stop 开始后抛 `EAcpDisconnectedError`（旧代码是 `EAccessViolation`）。选择这个类的理由：`SendJson` 在 peer 停止时已经抛同一个类，调用方用同一个 `except` 就能处理。备选是 `EAcpSessionError`（会话已关闭时用的类）。若所有者选备选，只需改 `TAcpAgent.AcquirePeer` 一行和 PSL-05/PSL-10 的期望值。

## D5 发送与停止的可观测性（任务书 8.1，只给方案）

定义（与本轮注释一致）：

- attempted：进入 `SendJson` 的每一次调用（raw hook 也能看到被拒的尝试）；
- enqueued / accepted：`PushItem` 返回 `wrSignaled`；
- written：写线程的 `FTransport.SendLine` 正常返回；
- rejected：队满（`EAcpTransportError`）或停止中（`EAcpDisconnectedError`），未入队；
- discarded：已入队但 Stop 关闭队列时尚未写出。

统计方案：peer 内用 `TInterlocked` 维护上述 5 个计数，Stop 返回前把 discarded 计数写入日志和审计汇总；需要新的只读属性才能让调用方读到（公开 API 变化）。

| 停止模式 | 兼容性 | 死锁风险 | 说明 |
|---|---|---|---|
| 有界排空（Stop 先等队列写空，最多 N ms，再关闭） | Stop 变慢 | transport 阻塞时只能靠上限；回调中 Stop 会更糟 | 需要先解决 D1 |
| 立即取消并报告（现状 + 报告 discarded 数） | 最小 | 无新增 | 推荐作为第一步 |
| 显式两种停止模式（参数或新方法） | 新 API | 取决于所选模式 | 维护成本最高 |

raw hook 目前在入队前运行，记录的是“尝试”，不是“已写出”；若要“实际发送日志”，应在写线程 `SendLine` 之后另加钩子，而不是移动现有钩子（移动会改变它与入站消息的相对顺序）。1 ms PushTimeout 在 Windows 上约 15 ms：只有测量证明有必要时再改，不用忙等或无界队列换取。

## D6 PSL-12 的句柄增长上限

`HANDLE_GROWTH_BOUND = 32`（100 轮）没有在真实机器上校准。请在第一次干净的 Win64 Debug 运行后记录实测增长，再决定是否收紧；不要为了通过而放宽。

## D7 Release 配置

Windows 工具包只支持 `Debug` 和 `FullDebug`。Release 行必须由所有者确定真实的优化/调试开关后另行实现，不能用 Debug 参数冒名。本轮 TEST_MATRIX 中 Release 标为 BLOCKED。

## D8 其余发布阻断（保持原跟踪状态）

T23、非法 UTF-8 处理、BUG-26、BUG-39 在本轮没有改动，状态不变。私有补丁和安全细节不在公开分支讨论；需要时由所有者提供或决定。

## D9 推送与评审

本轮把 `duet/lifecycle-stability` 推到远程分支以便 Codex 验收，没有建 PR、没有合并、没有改 main。是否建 Draft PR 由所有者决定。
