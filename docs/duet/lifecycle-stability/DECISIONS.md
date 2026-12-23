# 需要所有者决定的事项

当前版本与实测结果以 REPORT.md、STATUS.json 为准。D1、D2、D4 已有实现；实施和验证不等于所有者批准。D1/D2 的定向 Windows 检查已通过，Codex 评审建议及剩余边界见 REPORT.md，所有者确认仍待完成。

## D1 在会话回调（读线程）中调用 Stop（已按选项 B 实施，待所有者确认）

做法：在本 agent 的读或写线程上调用 `Stop` 或 `Free` 抛 `EAcpError`，什么也不停、不释放。停另一个 agent 仍然允许。第二个与进行中的 Stop 重叠的调用仍立即返回。

理由：改动小，误用立刻可见，不引入新线程或新的所有权规则。这是契约变化：原来这种调用在 10 s 后返回。

注意：`FreeAndNil(Agent)` 会先把变量置空再调用析构，在回调里这样写时异常之后调用方丢失引用，agent 继续运行且无法再释放。

没有采用的方案：C（交给新线程异步停止）改变“返回即已停止”的语义；D（跳过对自身的 join）让误用静默成功，可在以后改用 D2 的保留机制实现，需要所有者决定。

## D2 读/写线程 join 超时（10 s）后仍释放 peer（已实施，待所有者确认）

做法：超时的线程对象保留，Stop 记一条 llError 后照常完成。agent 保留该线程还能触及的全部内容（peer、transport、会话、审计日志、logger、权限策略、回调引用）。`Free` 此时不释放对象内存；线程结束后，在任一 agent 的下一次 `Start` 或 `Free`，或单元 finalization 时回收。当检查时已有 4 个积压 agent 的线程未结束，后续 `Start` 抛 `EAcpError`。这不是严格全局上限：此前已启动的多个 agent 仍可能随后进入积压。

剩余风险：
- 回调指向的 agent 以外的对象（窗体、调用方的对象、非引用计数的 logger 目标）不受保护。
- 线程永不结束时，对应内容保留到进程退出；没有严格全局积压上限；4 是后续 Start 的拒绝阈值，此前已启动的 agent 仍可能进入积压。
- 调用方只能从日志得知发生了超时，没有新增公开 API。
- 迟到的回调仍会运行在已停止的 agent 上（例如审计日志在运行摘要之后还可能写入）。
- 直接使用 `TAcpJsonRpcPeer`（不经 `TAcpAgent`）并在线程未结束时释放它，没有保护。
- stderr 读线程的关闭路径（`TAcpProcess`）已改为先取消挂起的读再关句柄（STP-12）。`OnLine` 回调不返回时仍放弃该线程，句柄由线程结束时关闭。

没有采用的方案：只保留 peer（不保护 agent 及其依赖，且累计无上限）；无限等待（Stop 可能永不返回）；加长超时（只缩小概率）；结束进程（库不应替调用方决定）。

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
