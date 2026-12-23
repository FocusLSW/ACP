# Prompt/Stop 生命周期竞争：根因分析

分析对象：`duet/queue-full-handoff` 的 HEAD `29fa7960c92b69bb3282280b8108c6dab4c3eea8`（修复前代码，下称“旧代码”）。
方法：逐行阅读 `ACP/Acp.Session.pas`、`ACP/Acp.JsonRpc.pas`，并用 `tools/model/peer_lifetime.py` 对加锁协议做穷举交错检查。
**没有在 Windows 上复现**。旧压力场景 `prompt-races-stop` 的 45 次 AV 和资源增长只作为线索；本文的结论来自代码阅读和模型，下文标明哪些是推断。

## 1. 结论

最早的无效访问是：会话方法（`Prompt`、`Cancel`、`SetConfigOption`）通过 `FAgent.FPeer` 直接使用 JSON-RPC peer，**没有任何在途登记**；`TAcpAgent.Stop` 在 `FPeer.Stop` 之后立即 `FreeAndNil(FPeer)`。于是：

1. Stop 之后才开始的调用读到 `nil`，在 `TAcpJsonRpcPeer.GenerateId`（`Prompt`、`SetConfigOption`）或 `SendJson` 读 `FStopping`（`Cancel`）时对 nil 解引用，确定性 `EAccessViolation`。`RunPrompt` 和 `SetConfigOption` 已经构造好的请求参数（含 prompt 数组）不会被释放：**每次调用泄漏一份**。
2. 在 Stop 开始前已经读到旧指针、但还在发送路径里的调用，继续访问已经被 `TAcpJsonRpcPeer.Destroy` 释放的 `FPendingLock`、`FPendingRequests`、`FWriterQueue`、`FOnRawMessage`、`FLogger`：释放后使用。
3. 已经在等应答的调用，被 `FailAllPending` 唤醒后几乎只访问自己的 `TAcpPendingRequest`；只有在两次 250 ms 等待切片之间读 `FLastActivityTick`，或空闲超时恰好同时触发时，才访问已释放的 peer。窗口很窄。

推断（未验证）：压力循环里的 AV 大多来自第 1 种（Stop 后的调用必然 AV），资源增长来自第 1 种泄漏的参数对象，以及第 2 种中线程在已释放的锁或字典上出错后留下的 `TAcpPendingRequest` 和 JSON 对象。

修复不需要新的公开 API：调用在 `FSessionsLock` 下登记对 peer 的使用（`AcquirePeer`），Stop 在同一把锁下标记关闭，只在没有使用者时释放 peer，否则由最后一个使用者释放（`ReleasePeer`）。这与 CloseSession B（`995aa4c`）的在途登记 + 延迟释放相同。

## 2. 对象、所有权和生命周期（旧代码）

| 对象 | 创建 | 登记 / 计数 | 唤醒 | 释放 | 守护锁 |
|---|---|---|---|---|---|
| `TAcpAgent` | 调用方 | 无 | — | 调用方 `Free`（`Destroy` 先调 `Stop`） | — |
| `TAcpSession` | `NewSession` | `FSessions`；`FActiveCount`（在途调用与 update 分发）、`FPromptCount` | — | `CloseSession`（最后一个在途调用延迟释放）或 `TAcpAgent.Destroy` | `FSessionsLock` |
| `TAcpJsonRpcPeer` | `Start` | **无** | — | `Stop`：`FPeer.Stop; FreeAndNil(FPeer)` | 无（`FPeer` 字段无锁读写） |
| `TAcpPendingRequest` | 调用线程在 `SendRequest` 里 | `FPendingRequests` | `DispatchResponse`（读线程）、`FailAllPending`（Stop、断线、Destroy） | 总是调用线程自己 | `FPendingLock` |
| transport | `Start`（工厂或 `TAcpProcess`） | 接口引用计数：peer 的 `FTransport`、进程对象 | `Close` 让读线程的 `ReadLine` 返回 | 最后一个引用释放 | transport 自己的锁 |
| 读线程、写线程 | `TAcpJsonRpcPeer.Start` | `FReaderThread`、`FWriterThread` | `Close`、`DoShutDown` | `TAcpJsonRpcPeer.Stop` 中 join，**上限 10 s**，超时则 `FreeOnTerminate` 孤立 | — |
| 用户回调 | 调用方设置 | — | — | — | 运行在读线程：`OnEvent`、`OnDisconnected`、权限策略；`OnRawMessage` 出站在调用线程、入站在读线程 |
| 停止标记 | — | `TAcpAgent.FState`（无锁）；peer 的 `FStopping`（普通 Boolean） | — | — | 无 |

旧 `Stop` 的顺序：`SetState(aasStopping)` → `FPeer.Stop`（置 `FStopping`、`Close` transport、`DoShutDown` 写队列、join 读线程、join 写线程、`FailAllPending`）→ `FreeAndNil(FPeer)` → 停进程 → 写审计汇总 → `aasStopped`。

锁顺序（旧代码和修复后相同，修复没有引入新的嵌套）：`FSessionsLock` → `TAcpSession.FStateLock`（`CloseSession` 中）。peer 的 `FPendingLock`、`FHandlerLock` 和写队列的锁都不在 `FSessionsLock` 内获取。Stop 调 `Peer.Stop`（会 join 读线程）时不持有 `FSessionsLock`：读线程上的回调可能调用 `CloseSession` 拿这把锁，持锁 join 会形成环。

## 3. 六种情况

公开契约（旧代码中的说明）：`CloseSession` 注释写明“不得与本 agent 的 Stop 或 Destroy 并发（TAcpAgent 的任何公开方法都不得）”；`Stop` 写审计汇总处的注释承认“另一线程上刚被 Stop 失败掉的 Prompt”。会话方法与 Stop 并发**没有被禁止**；Stop 之后再调会话方法也没有被禁止（会话归 agent 所有直到 agent 被释放），旧代码对它的行为是未定义的（实际是 AV）。

| 情况 | 契约 | 旧代码行为 | 最早的无效访问 | 修复后 |
|---|---|---|---|---|
| 1 Prompt 已登记在途、正在等应答，另一线程 Stop | 允许 | `FailAllPending` 唤醒，Prompt 抛 `EAcpJsonRpcError('Peer stopped')`；Stop 立即释放 peer | 只在等待切片间读 `FLastActivityTick` 或超时路径的 `FPendingLock`（窄窗口） | peer 在 Prompt 交还前不会被释放 |
| 2 Prompt 进入与 Stop 同时开始（已读到指针、未完成发送） | 允许 | Stop 释放 peer，调用继续在发送路径上使用它 | 视交错而定：`SendJson` 中的 `FWriterQueue.PushItem`，或 `SendRequest` 中的 `FPendingLock.Enter` / `FPendingRequests.Add` | 调用要么在 Stop 标记关闭前已登记（peer 保持存活，发送被拒 `EAcpDisconnectedError` 或请求被失败），要么在之后被拒 |
| 3 Stop 已完成，才开始新 Prompt | 未写明，旧行为 AV | `FPeer = nil` | `GenerateId` 读 `FNextId`（nil + 偏移）；`Cancel` 在 `SendJson` 读 `FStopping`；参数对象泄漏 | 在分配任何东西前抛 `EAcpDisconnectedError`，会话状态不变 |
| 4 回调中触发会话操作 | 允许（`CloseSession` 明确允许） | 回调中 `Cancel` 等在 Stop 期间被 `SendJson` 拒绝；回调中 **Stop** 会等待自己所在的读线程 10 s，然后孤立它，随后释放 peer，读线程返回后在已释放的 peer 上继续循环 | 回调中 Stop：读线程返回 `DoReaderLoop` 后读 `FStopping`、调 `FTransport.ReadLine` | 回调中的会话调用被拒（`EAcpDisconnectedError`）。回调中 Stop **未修复**，改为在接口注释和 README 中明确禁止，见 DECISIONS D1、D2 |
| 5 Stop 后 join 所有工作线程再 Free | 允许 | 如果期间没有会话调用，安全 | — | 安全；若有调用，peer 由最后一个调用释放，Free 前它们已返回 |
| 6 其他线程仍在使用裸对象时直接 Free | 禁止（调用必须在 Destroy 前返回） | 未定义 | — | 仍未定义。不作为合法并发 UAF 的证据，没有为它设计新的对象模型 |

### 可复现的交错序列（对应测试）

- **PSL-01（情况 2，Prompt）**：线程 C 调 `S.Prompt`；`SendRequest` 已登记 pending，`SendJson` 在调用 `OnRawMessage` 时被测试闸门挡住（尚未入队）。线程 T 调 `Agent.Stop`：peer 被停止，`FailAllPending` 失败掉 C 的请求，`FreeAndNil(FPeer)` 释放 peer。T 返回。此时打开闸门，C 会在已释放的 `FWriterQueue` 上 `PushItem`。测试不放行 C，而是观察到“peer 已释放”（transport 包装对象的析构计数为 1）即判失败。
- **PSL-02 / PSL-03**：同上，分别是 `Cancel`（通知路径）和 `SetConfigOption`。
- **PSL-05（情况 3）**：`Agent.Stop` 返回后，在新线程上调用 `Prompt(text)`、`Prompt(array)`、`Cancel`、`SetConfigOption`：旧代码每次都是 `EAccessViolation`。
- **PSL-06**：PSL-01 的序列中再调用一次 Stop。
- **PSL-04 / PSL-07 / PSL-08**：情况 1、情况 4（回调运行时另一线程 Stop）、两个独立 agent，旧代码按阅读应当通过，作为回归保护。

## 4. 模型检查

`python3 -I tools/model/peer_lifetime.py --callers 3`（证据：`evidence/linux/peer-lifetime-model-*.log`）：

| 变体 | 状态数（3 个调用方） | 违例 |
|---|---|---|
| before（旧代码） | 10995 | P1 释放后使用、P2 nil 解引用 |
| after（修复） | 10167 | 无（P1–P5 全部满足） |
| mutant-no-refuse（修复但 Stop 后不拒绝） | 12005 | P2 |
| mutant-free-at-once（修复但 Stop 立即释放） | 10167 | P1 |

模型只检查加锁协议；从 Pascal 抄写到模型时的错误它看不到。

## 5. 候选修复范围与选择

在现有 API 和已承诺的生命周期契约内可修：

- 选用：在途登记 + 延迟释放（与 CloseSession B 一致）。不改变公开 API、协议、回调线程；Stop 不新增等待。
- 未选：Stop 等待所有在途调用返回（会让 Stop 的时延取决于调用方线程，任务书要求先由所有者决定）；引用计数 peer 句柄（新的对象体系，同样要先决定）。

## 6. 修复后仍存在的限制与其他发现（未修复）

1. 回调中调用 Stop（情况 4 的危险部分）：Stop 会等待自己所在的读线程 10 s。见 DECISIONS D1。
2. `TAcpJsonRpcPeer.Stop` 的 10 s join 上限：线程被孤立后 Stop 仍会释放 peer，孤立线程随后在已释放的内存上运行。只有回调或 transport 阻塞超过 10 s 时才会发生（包括上一条）。孤立的读线程还会通过注册的闭包用到 Agent、logger、会话对象和用户回调，所以只保留 peer 不足以避免释放后使用；多次超时还会累计泄漏。见 DECISIONS D2。
3. 重叠的两次 Stop：修复后第二次立即返回（不等待第一次完成），仍属契约之外。见 DECISIONS D3。
4. `peer.FStopping`、`TAcpAgent.FState` 是无锁普通字段；在 x86/x64 上的实际可见性没有问题，但没有显式内存屏障。没有改动。
5. 与 Stop 竞争的 Prompt 结束后会话状态变为 failed（旧行为，未改）。
6. 审计日志的并发写入由另外的跟踪项处理，本任务没有改动，也不在公开分支描述细节。
