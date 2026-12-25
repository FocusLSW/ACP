# 复核交接：生命周期与挂死修复（2026-12-25）

供另一个 agent 独立复核。本文可单独阅读。**发布结论：NO-GO；全量基线比较：REGRESSION。**

标记：**[自测]** 仅执行者运行过；**[已独立复核]** Codex 另行重建或核对过（REPORT.md 记录的覆盖到 `58b9e83`；第二次复核见第 2 节末尾，覆盖到 `ddbba75`；第三次覆盖到 `dd20bb5`）。

## 1. 版本

| 项 | 提交 |
|---|---|
| 基点 | `29fa7960c92b69bb3282280b8108c6dab4c3eea8` |
| 绿分支 `duet/lifecycle-stability`，本轮测试 | `686f9f46409546d6cf293a7ece259824f80e3712`（之后只改文档） |
| 绿产品代码最后改动 | `686f9f46409546d6cf293a7ece259824f80e3712` |
| 红分支 `duet/lifecycle-stability-red` | `d7ae516eb46a83cbbb5cf2bcc38ce97e420c2cb7` |

红绿 `Tests/` 与 `AcpTestSuite.dpr` 一致；红版不含任何产品修复。环境：Windows，Delphi 12（dcc32/dcc64）。三配置：Win64 Debug、Win64 FullDebug、Win32 Debug。

## 2. 结论与证据

### C1 在途调用与发送队列（`a5c8303`、`7e1e143`）
- 用例 PSL-01..13、WQ-01..10。验收提交：绿 `0c41805`，红 `f78bc60`。
- 预期与实测一致：绿全过；红 PSL-01/02/03/05/06、WQ-09/10 失败。
- 全量（通过/失败/跳过）绿 146/3/1、146/3/1、145/4/1；红 139/10/1、138/11/1、138/11/1；基点 133/3/1、133/3/1、132/4/1。[自测]

### C2 D1：本 agent 读/写线程上的 Stop/Free 抛 `EAcpError`（`ea03efd`）
- 文件 `ACP/Acp.Session.pas`、`ACP/Acp.JsonRpc.pas`。用例 STP-01..05（05 是对照：停另一个 agent 允许）。
- 绿通过；红 STP-01..04 失败，STP-05 通过。三配置定向 3 次。[自测]；绿定向 1 次及构建 [已独立复核]。
- 这是对外行为变化，**所有者未最终确认**。回调里 `FreeAndNil` 会丢失引用。

### C3 D2：join 超时后保留整个 agent，线程结束后回收（`ea03efd`）
- 用例 STP-06..08（模拟 transport）、STP-10、STP-11（真实子进程）。
- 绿通过；红失败（释放了运行中线程仍在用的内容）。[自测]；STP-06..08 绿 1 次 [已独立复核]。
- 4 是拒绝新 `Start` 的阈值，**不是全局上限**：已启动的 agent 仍可让积压超过 4。策略待所有者确认。

### C4 子进程不读 stdin 时 Stop 挂死（`4b9f09d`，`ACP/Acp.StdioTransport.pas`）[自测]
- 原因：同步管道有未完成 `WriteFile` 时 `CloseHandle` 阻塞（独立探针实测，写方向）。
- 修复：`CancelIoEx` 直到写线程离开 `SendLine`，再关句柄；5 s 仍不行则不关。
- STP-09：绿约 2 s 返回；红 30 s 不返回。

### C5 其他进程持有 stderr 时 Stop 挂死（`4b9f09d`，`ACP/Acp.Process.pas`）[自测]
- 修复：取消挂起的读，读线程退出后再关。
- STP-12：绿十几毫秒返回；红 20 s 不返回。

### C6 stderr 线程上的 Stop/Free（本轮，未改产品代码）[自测]
- `TAcpAgent`、`TAcpProcess` 没有设置 stderr `OnLine` 的途径；通过 agent，用户代码只能经日志器在该线程上运行。测试即在记录 `STDERR:` 行时调用。
- STP-13（Stop）、STP-14（Free）：预期与实测均为红绿通过。绿约 16 ms；红约 5 s（等待自身超时）。

### C7 两个“放弃关闭”分支（本轮，未改产品代码）[自测]
- STP-15：写线程停在 `SendLine` 内（由日志器挂住，不是让 `CancelIoEx` 本身失败）。绿：`Close` 约 5 s 返回、记 llError、写端保持打开、析构时关闭。
- STP-16：stderr 读线程被日志器挂住。绿：`Stop` 约 5 s 返回、记警告、线程结束时才关管道（复制子进程的 stderr 写端句柄，写入是否成功即读端是否仍打开）。
- 预期与实测一致：绿通过；红失败。红版没有这两个分支，**失败只说明行为不同，不是缺陷证据**。

### C8 子进程句柄继承与放弃线程时的泄漏（`ddbba75`，`ACP/Acp.Process.pas`）[自测]
- STP-17..19 的场景、红绿结果和修复方式见 TEST_MATRIX.md 第 9 节。
- STP-09、STP-12、STP-16 在本轮收紧过。

### C9 独立复核发现的两个问题（`dd20bb5`）[自测]
- STP-20、STP-21，见 TEST_MATRIX.md 第 10 节。

### C10 放弃读线程后回调里 Free（`b5b5d3e`）[自测]
- STP-22，见 TEST_MATRIX.md 第 11 节。该修复不完整，见 C11。

### C11 `Stop` 返回前的剩余窗口（`686f9f4`）[自测]
- STP-23，见 TEST_MATRIX.md 第 12 节。当前三配置结果以第 12 节为准。
- 由云端只读复核提出（未编译运行），执行者确认并修复。

### 第三次独立复核（针对 `dd20bb5`，基点 `29fa796`）[已独立复核]
- 重试修复确认。回调 `Free` 修复只部分确认：放弃路径仍会访问违例，已由 C10 处理（C10 本身未复核）。
- 全量、定向、压力、比较结论与当时文档一致，间歇项造成个别格差 1；未发现相对基点的新回归。
- 已知限制见 TEST_MATRIX.md 第 11 节末尾。

### 独立复核结论（针对绿 `ddbba75`、红 `87d6e2b`、基点 `29fa796`）[已独立复核]
另一个 agent 独立克隆、自行编译后复核。这一轮不覆盖之后的修复。
- C1、C3、C4、C5、C6、C8 确认。C2 确认，但发现 `Stop` 进行中 `Free` 不被拒绝（基点上也存在）。C7 只确认行为：红失败不是缺陷证据。
- 另一个问题：`Stop` 中途抛异常后无法重试，是本次工作引入的回归。
- 全量：绿与当时文档一致；红和基点个别格差 1，归因于间歇项 FA2-P01、LFS-13。定向绿 246/246、压力 12/12。比较结论 REGRESSION，阻塞项只有 T22、T23。
- 红 FullDebug 全量里 STP-08、STP-11 是超时失败，不算有效红；定向放宽到 300 s 后按正确原因失败。
- STP-18 只覆盖一个交叠方向；STP-19 依赖 1 s 窗口。
- 未核实：Release 配置、Delphi 11.3、真实后端、soak、T22、DLL 卸载与 finalization、LFS-13 百次重复、Linux 静态检查与模型、更早轮次的历史数字、PSL-12 句柄实测值、`CreateProcess` 失败路径。（其中 `CreateProcess` 失败路径后来由执行者补测，见 TEST_MATRIX.md 第 12 节。）

## 3. 历史三配置结果 [自测]

当前结果见 TEST_MATRIX.md 第 12 节。下表及其说明是较早一轮（绿 `53cbe16`，红 `e4ee3ba`）的历史记录。

| 版本 | Win64 Debug | Win64 FullDebug | Win32 Debug |
|---|---|---|---|
| 绿 | 162/3/1 | 162/3/1 | 161/4/1 |
| 红 | 142/23/1 | 142/23/1 | 141/24/1 |

- 绿失败：FA2-S05、FA2-P01（非 FullDebug）、FA2-P04、T23（FullDebug、Win32）；跳过 T22（无符号链接权限）。
- STP-13..16 定向 3 次，三配置与第 2 节一致。更早用例的定向 3 次见 TEST_MATRIX.md 第 6、7 节。
- 压力 PSL-10..13：本轮未重跑（产品代码自 `4b9f09d` 未变）；`4b9f09d` 上绿 12/12，红各配置 PSL-10/11 中 1 至 2 项失败。
- 绿 FullDebug 唯一 FastMM 日志来自 T23，泄漏清单与基点一致。运行后无残留进程，定向前后二进制哈希不变。
- 基线比较阻塞项只有两侧同样失败/跳过的 FA2-S05、T22、T23（含日志）。比较结果仍是 REGRESSION。
- LFS-13 间歇失败：本次全量三配置通过。此前 Win64 Debug 单独 100 次，基点 6、绿 6（有逐次日志）；更早 Win32 的 21/18 没有逐次日志。

## 4. 复现

在对应分支的干净检出根目录执行；`<out>`、`<FastMM4>`、`<repo>` 自行指定。

```
tools\windows\validate.cmd -OutDir <out>\win64-debug
tools\windows\validate.cmd -Configuration FullDebug -FastMM4Dir <FastMM4> -OutDir <out>\win64-fulldebug
tools\windows\validate.cmd -Platform Win32 -OutDir <out>\win32-debug
<out>\win64-debug\bin\AcpTestSuite.exe --suite=all --run-one=STP-09 --isolate --timeout-ms=300000 --data-dir=<repo>\Tests
python -I tools\regress\compare_runs.py --baseline <基点输出> --candidate <绿输出> --base-commit <基点提交> --candidate-commit <绿提交> --json-out compare.json
```

比较工具要求工作区干净。红版带挂起线程的用例在 FullDebug 下写泄漏报告，单个约 1 分钟。

## 5. 证据位置与指纹 [自测]

原始日志含本机路径，未推送，保存在执行者机器的工作目录 `<WORK>`（`<WORK>/out/`）下。SHA-256 前 16 位：

| 文件 | SHA-256 |
|---|---|
| r2/targeted/results.jsonl（D1/D2） | 70de68deaa288d16 |
| r2/stress/results.jsonl | e8f1a9a6b529ef83 |
| r3/targeted/results.jsonl（挂死修复） | 5ce65249e5b09e4d |
| r3/stress/results.jsonl | 928de1c2b12ec532 |
| r5/targeted/results.jsonl（本轮） | cb3d0acdea593160 |
| r5/compare-win64-debug.json | 7eb1f0b2a94e7897 |
| r5/compare-win64-fulldebug.json | cac99cadebb54015 |
| r5/compare-win32-debug.json | 7eb2204880683b1a |
| r3/lfs13-base-win64.log | 2b2f4b94bc21b15d |
| r3/lfs13-green-win64.log | d4491e58f8041040 |
| r7/targeted/results.jsonl | 3679755d549dd82f |
| r7/stress/results.jsonl | 93d7e32952bea97e |
| r7/cmp-win32-debug.json | 77f6d84be66dba9e |
| r7/cmp-win64-debug.json | 0a78d0460864bab4 |
| r7/cmp-win64-fulldebug.json | 4e333cdaea0f50db |
| r8/targeted/results.jsonl | 5a37096ec5357475 |
| r8/stress/results.jsonl | 7470e4ca34d8c12c |
| r8/cmp-win32-debug.json | 871ac9ffb8eadee1 |
| r8/cmp-win64-debug.json | a2ba2346927551ba |
| r8/cmp-win64-fulldebug.json | ac317b270554f910 |
| r10/targeted/results.jsonl | eea75263ca591719 |
| r10/stress/results.jsonl | 489d7aa7ef300040 |
| r10/cmp-win32-debug.json | eb61db38e9688d76 |
| r10/cmp-win64-debug.json | eb9bccbe4a7291fd |
| r10/cmp-win64-fulldebug.json | 83f0020e700e1642 |
| r11/targeted/results.jsonl | 315c2af24113b290 |
| r11/stress/results.jsonl | 8c8c17c31d41c308 |
| r11/cmp-win32-debug.json | f805e262a3345932 |
| r11/cmp-win64-debug.json | 45b3bf631768d764 |
| r11/cmp-win64-fulldebug.json | 35c535047dc84c84 |

## 6. 未覆盖或未核实

- `b5b5d3e`（C10）只经过云端只读复核；`686f9f4`（C11）没有独立复核；之前各次复核范围见第 2 节末尾。
- 第三次复核未核实：放弃路径里日志器抛异常后的重试、两线程并发重试、注入传输析构中抛异常。
- `TAcpProcess` 的放弃线程泄漏已修（STP-19）；直接使用 `TAcpJsonRpcPeer` 时同类竞争仍在。
- `SendLine` 记录的写错误码会被日志器改写（已实测，见 TEST_MATRIX.md 第 12 节，未修）。
- 可执行文件路径不存在时的异常消息不含系统错误码。
- 单元 finalization 与 DLL 卸载时的回收路径未验证；DLL 卸载时仍有线程在跑可能崩溃（推断）。
- 直接使用 `TAcpJsonRpcPeer` 且线程未结束时释放，无保护。
- 回调指向的外部对象（窗体、裸对象、非引用计数 logger 目标）不受保护；线程永不结束时保留到进程退出。
- Release 配置、Delphi 11.3、真实后端、soak、T22、Linux 静态检查与模型、`hash_inputs` 清单未运行。`INPUT_MANIFEST.json` 和 `evidence/linux/` 属于旧候选 `7e1e143`。

## 7. 建议复核重点

1. `Close` 取消循环与 `SendLine` 的交错，以及放弃分支恢复句柄后与析构的关系。
2. stderr 读线程的两方原子计数释放（`GiveUp` 与 `Execute`），以及句柄列表启动代码。
3. STP-16 用复制句柄判断读端关闭、STP-18 用日志挂点制造交叠是否可靠。
4. 在独立环境重跑 STP-09..23 的红绿对照。
