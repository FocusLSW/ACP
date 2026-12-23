# 测试矩阵

状态值：PASS、FAIL、SKIP、NOT_RUN、BLOCKED。只有实际执行并保存了证据的格子才能写 PASS 或 FAIL。

- 候选代码提交（绿）：`bde12b96c9d57edb09b9259cdaa52919d4f69319`（最后一个改动代码、测试或工具的提交；之后的提交只加文档和证据）。
- 红版本：`duet/lifecycle-stability-red` 的 `728368aa4ba511b6b854cb4a46b74d1060393ad5`（`2decb27` + 与绿版相同的两次测试修补，不含产品修复）。产品修复：`a5c8303`。
- 第一版候选 `275aba2`：所有者独立验收时 `AcpTestSuite` 在 Win64 Debug、Win64 FullDebug、Win32 Debug 下都编译失败（E2010，`Tests/Acp.Tests.PromptStop.pas` 两处）。三个辅助程序编译成功。下表的“编译”行记录这次结果。
- 第二版 `ee6718e`（绿）/ `5ff349e`（红）：所有者第二次验收，结果见下表；PSL-01/02/03/06 的挂点因 `/` 被写成 `\/` 而没有命中。第三版 `bde12b9` / `728368a` 还没有运行。
- 基点：输入分支 HEAD `29fa7960c92b69bb3282280b8108c6dab4c3eea8`；集成基点 `29c24b8`。

## 1. 本环境实际执行的检查（Linux，无 Delphi，无 Windows）

证据：`evidence/linux/commands.json`（每条命令的 argv、开始结束时间、耗时、退出码、是否超时、日志文件、输入提交 bde12b9、工作树干净）。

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
| 编译 bde12b9 / 728368a（第三版） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 定向红：728368a 上 PSL-01/02/03/05/06 各 3 次，PSL-09 | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 定向绿：bde12b9 上 PSL-01..09、WQ-01..08 各 3 次 | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 已有回归：default、pending-fix（含 WQ、LFS-01..13、SCL-01..09） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 基点对候选逐项比较（`compare_runs.py`） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 竞争压力：PSL-10（3 种受控情况各 200 轮）、PSL-11（200 轮有界随机） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 资源基线：PSL-12（3 个场景各 100 轮） | NOT_RUN | NOT_RUN（0 错误 0 泄漏须在此列判定） | NOT_RUN | BLOCKED |
| 判定负向对照：PSL-13（句柄泄漏）、`compare_runs` 对 FastMM 日志 | NOT_RUN（PSL-13） | NOT_RUN | NOT_RUN | BLOCKED |
| FastMM 泄漏对照 | 不适用（Debug 无 FastMM，不能声称检测成功） | NOT_RUN | 不适用 | BLOCKED |
| Delphi 11.3 | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 符号链接权限场景（fs-ntfs） | NOT_RUN | NOT_RUN | NOT_RUN | BLOCKED |
| 真实后端闭环（候选提交） | NOT_RUN（未授权，未启动外部服务） | | | |

## 3. 每个新测试在红、绿提交上的预期（阅读代码得出，未运行）

| 测试 | 集合 | 728368a（无修复）预期 | 候选提交预期 | 归因 |
|---|---|---|---|---|
| WQ-01..06 | default | PASS | PASS | 只增加了“闸门未超时”断言 |
| WQ-07 | default | PASS | PASS | 新的同步用例，不依赖本轮修复 |
| WQ-08 | default | PASS | PASS | 对照：未打开的闸门必须记为超时 |
| PSL-01 | default | FAIL：Stop 在 Prompt 仍在发送路径内时释放了 peer（线程被永久挂起，须 `--isolate`） | PASS | 目标缺陷 |
| PSL-02 | default | FAIL：同上，Cancel | PASS | 目标缺陷 |
| PSL-03 | default | FAIL：同上，SetConfigOption | PASS | 目标缺陷 |
| PSL-04 | default | PASS（回归保护） | PASS | 合法情况 1 |
| PSL-05 | default | FAIL：Stop 后调用得到 `EAccessViolation` | PASS | 目标缺陷 |
| PSL-06 | default | FAIL：同 PSL-01 | PASS | 目标缺陷 |
| PSL-07 | default | PASS（回归保护） | PASS | 合法情况 4 |
| PSL-08 | default | PASS（回归保护） | PASS | 多 agent 隔离 |
| PSL-09 | default | PASS | PASS | 挂点匹配器的对照 |
| PSL-10 | stress | FAIL（情况 2 或 3 的第一轮） | PASS | 目标缺陷 |
| PSL-11 | stress | FAIL（预计 Stop 后的 Prompt 遇到 AV） | PASS | 目标缺陷 |
| PSL-12 | stress | 不确定（旧代码在 Stop 后无调用时不触发缺陷） | PASS，阈值未校准 | 资源基线 |
| PSL-13 | stress | PASS | PASS | 测量的负向对照 |

红失败必须看报告里的消息归因，例如 PSL-01 的消息是 “Stop freed the JSON-RPC peer while a call was still inside it”，PSL-05 的消息含 `EAccessViolation`。编译错误、找不到测试数据、测试自身超时都不算有效的红。

## 4. 基线已知失败（不合并成统一白名单）

来自 DUET_HANDOFF.md，本轮未复测：Win64 Debug 有 FA2-S05；Win64 FullDebug 和 Win32 Debug 有 T23、FA2-S05；LFS-13 曾间歇失败。`tools/regress/known-failures.json` 按配置分别列出 FA2-S05、T23，LFS-13 不列（复现时保留日志，单独判断是否相关）。
