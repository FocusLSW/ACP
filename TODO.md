# TODO / Backlog

编排层（人类/Claude 这样的总控 agent）识别出的待办项，尚未派工执行。新增条目请追加，
不要覆盖已有内容；完成后移到对应的 `.agents/reports/` 或直接删除条目并说明去向。

## 1. 任务状态改为机读，减少纯文本 PASS/FAIL 提取的脆弱性

**背景**：`AcpTaskQueueViz`/`AcpGui.QueueCore.pas` 的 `ExtractConclusion` 目前靠正则/
关键词匹配 Markdown 报告正文里的"结论"行来判断 PASS/FAIL/DONE，这套启发式规则本身在
QUEUE01 那一轮就出过一次真实 bug（构建者报告里提到"结论：PASS"这几个字作为示例说明，
被自己的判定逻辑误判为该报告的最终结论）。虽然已经修复，但只要是"从自然语言里猜结构化
状态"这个做法本身，就有这类风险的天花板。

**提议方案**：以后新产出的任务报告，除了 Markdown 正文，构建者/验证者顺手再写一个小的
机读状态文件，比如 `.agents/reports/<ID>.status.json`：
```json
{"task_id": "<ID>", "role": "B|V", "verdict": "PASS|FAIL|DONE", "timestamp": "..."}
```
`AcpTaskQueueViz`/`AcpGui.QueueCore.pas` 的 `ScanTasks`/`ExtractConclusion` 优先读这个
文件，读不到（历史遗留报告）再退回现有的正则/关键词启发式规则做兼容，不强制回填历史
数据。

**涉及改动**：
- 任务简报模板：以后新写的简报要求"报告的同时也写一份 `.status.json`"。
- `AcpGui.QueueCore.pas`（以及独立 CLI 版 `AcpTaskQueueViz.dpr`）：新增"优先读
  `.status.json`"的逻辑，不改动、不删除现有的文本提取逻辑（作为兼容回退）。

**状态**：未派工，用户 2026-08-23 决定先搁置，记录在此，需要时再启动。
