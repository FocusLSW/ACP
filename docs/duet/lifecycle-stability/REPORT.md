# 生命周期稳定性：当前交付与 Windows 复核

**发布结论：NO-GO。全量比较：REGRESSION。**

**复核入口**：[VERIFICATION_HANDOFF.md](VERIFICATION_HANDOFF.md) 汇总各轮结论、复现命令与未核实部分。

## 最新状态（2026-12-23）

- 绿 `duet/lifecycle-stability`：代码与测试 `dd20bb5283e539d11752a250dc2e7b89033033fe`（之后只改文档）。
- 红 `duet/lifecycle-stability-red`：`7f257eaa8dcca39edbadc4717a8f1ffc0eb0432b`。
- 本轮修复：`Stop` 进行中从回调 `Free` 未被拒绝；`Stop` 中途抛异常后无法重试。
- 绿定向 198/198、压力 12/12；全量比较仍为 REGRESSION，阻塞项只有 T22、T23。
- **独立复核覆盖到 `ddbba75`**（见 VERIFICATION_HANDOFF.md 第 2 节末尾）；之后的两个修复只有执行者自测。
- 细节、`Stop` 耗时上限和未测项见 TEST_MATRIX.md 第 7 至 10 节。

以下各节是 `e433300` 时期的记录，保留为历史。

## 历史版本（e433300）

- 绿分支：`duet/lifecycle-stability`；代码与测试提交：`e433300765234c0f504cd9692bf2099dfa6d1ee2`。
- 本次复核输入：`58b9e830d3fc93ef47e8b48d009885f5bd643cb2`，相对代码头只改文档；本次状态同步也仅改文档/证据摘要，不改变已测代码。
- 红分支：`duet/lifecycle-stability-red`；提交：`0fbaa537358e5d8db87133e55df5a622afa0d314`。红绿 `Tests/` 与 `AcpTestSuite.dpr` 一致。
- 原始交接基点：`29fa7960c92b69bb3282280b8108c6dab4c3eea8`。
- 旧候选/失败验收仍保存在 Git 历史中，不能继续用旧红版本复现当前测试。

## 实际结果及来源

| 检查 | 执行者结果（原始 JSON 已复核） | Codex 独立重建复测 |
|---|---|---|
| 构建 | 已执行 Windows 构建 | 红绿三配置、每配置四项目，24/24 成功 |
| 绿 PSL-01..09、WQ-01..10、STP-01..08 | 每配置每项3次，81/81；三配置合计243/243 | 每配置每项1次，27/27；三配置合计81/81 |
| 红目标项及对照 | 每配置42次目标失败、6次对照通过 | 本轮未独立运行红测试；仅重建红版 |
| PSL-10..13 压力 | 每配置4/4；三配置合计12/12 | 本轮未独立复跑，已核对执行者原始JSON |
| FullDebug 定向日志 | 绿无FastMM日志 | 绿27项无FastMM日志，运行字节事前/事后哈希一致，所有配置无剩余进程 |

三配置指 Win64 Debug、Win64 FullDebug、Win32 Debug。独立编译使用 Delphi 12 的 dcc32/dcc64，干净提交快照，不复用执行者 exe。

全量回归（执行者原始 JSON 已复核；本轮未独立重跑）：

| 配置 | 通过/失败/跳过 | 失败与跳过 |
|---|---|---|
| Win64 Debug | 154/3/1 | FA2-S05、FA2-P01、FA2-P04；T22 SKIP |
| Win64 FullDebug | 154/3/1 | T23、FA2-S05、FA2-P04；T22 SKIP |
| Win32 Debug | 152/5/1 | T23、FA2-S05、LFS-13、FA2-P01、FA2-P04；T22 SKIP |

三配置比较工具均返回 **REGRESSION**。T23 内存错误/FastMM不豁免；T22虽两侧均SKIP，仍不在已知清单；Win32比较中LFS-13基线PASS、候选FAIL。LFS-13百次重复的21/100与18/100为执行者报告，本轮未独立复跑或核对逐次证据，不据此宣称改善或排除关联。

## D1、D2 当前状态

- **D1 已实现并通过定向复核，行为变化待所有者最终确认。** 本Agent读/写线程上的Stop或Free抛EAcpError，拒绝拆除；跨Agent Stop允许。FreeAndNil会先清空变量，调用方须保留合法释放路径。Codex建议接受此策略，不等于所有者已批准。
- **D2 已实现，模拟transport下的保留、迟到退出、Free后回收和阈值测试通过。** 超时后保留完整Agent及内部依赖，退出后在回收点释放。Codex在现有测试范围内阶段性接收，不能推断所有外部对象或真实子进程超时都安全。
- **常量4是后续Start的拒绝阈值，不是全进程积压硬上限。** 实现只数检查时已积压且仍有线程的Agent；此前已启动的多个Agent仍可让积压超过4。若要求严格全局容量，需另外设计并验证；阈值策略仍待所有者确认。

外部窗体/裸对象/非引用计数logger目标不受保护；线程永不退出时保留到进程退出；迟到回调可继续写日志。直接使用peer不在本修复覆盖范围。真实子进程卡住管道已在 2026-12-23 测过（TEST_MATRIX.md 第 7 节）。

## 未完成与后续

Release真实配置、Delphi11.3、真实后端、soak、T22以及原有发布阻断仍未完成。D3..D9其余决策继续按DECISIONS.md跟踪；未开PR、未合并、main未改、未发布。

公开脱敏结果见[evidence/windows-d1d2-summary.json](evidence/windows-d1d2-summary.json)。独立原始日志由所有者本地保管，摘要包含对应证据指纹，不含机器路径、私有配置或原始安全错误细节。

历史[evidence/linux/commands.json](evidence/linux/commands.json)和[INPUT_MANIFEST.json](INPUT_MANIFEST.json)对应旧候选7e1e143，是历史证据，**不是e433300的最新运行或输入清单**。本次不改写这些历史哈希。当前代码的Linux静态/模型检查未重跑；其旧通过结果不得迁移到新候选。
