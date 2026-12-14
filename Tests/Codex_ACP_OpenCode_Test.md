# Codex 使用 ACP Client 调度 OpenCode：简化测试任务

## 目标

使用现有 **Delphi ACP Client**，由 Codex 作为外部 Orchestrator，调度多个独立 OpenCode Agent，为 `ACPProbe` 增加 `--json` 输出模式，并完成实际编译与运行验证。

本测试重点验证：

- Codex 能否拆分并调度任务；
- ACP Client 能否稳定控制多个 OpenCode Agent；
- session、超时、进程退出和结果传递是否正常；
- OpenCode 是否真正通过 ACP 被调用，而不是普通 CLI 调用。

## 开发要求

为 `ACPProbe` 增加命令行参数：

```text
ACPProbe.exe --json
```

要求：

- `ACPProbe.exe` 保持原有的人类可读输出；
- `ACPProbe.exe --json` 的 stdout 只输出合法 JSON，不混入普通日志；
- JSON 至少包含总体成功状态、通过/失败数量，以及每项 probe test 的名称和状态；
- 如需诊断日志，应写入 stderr；
- 不破坏现有行为和测试。

JSON 字段可按项目现状调整，例如：

```json
{
  "success": true,
  "passed": 9,
  "failed": 0,
  "tests": [
    { "name": "Initialize", "status": "passed" }
  ]
}
```

## ACP 调度要求

Codex 必须通过现有 Delphi ACP Client，至少调用以下 **3 个独立 OpenCode Agent/session**：

1. **分析 Agent**：只读检查项目和 `ACPProbe`，提出简洁实现方案、相关文件及 JSON/stdout 风险。
2. **实现 Agent**：根据分析结果修改代码，实现 `--json`，并尽可能自行编译或检查。
3. **审查与测试 Agent**：检查改动、寻找兼容性和 JSON 转义问题，并执行或提出必要修正。

Codex 负责在 Agent 之间传递必要结果、判断是否需要返工，并汇总最终结论。三个角色必须是独立 ACP session，不得把同一 session 冒充多个 Agent。

禁止直接使用普通 `opencode` CLI、shell 包装或其他方式冒充 ACP 调度。最终报告应给出可核验的 ACP 证据，例如 session ID、关键请求/响应摘要、退出状态或日志位置；不得暴露密钥等敏感信息。

## 最终验证

Codex 必须实际完成以下验证：

```text
ACPProbe.exe
ACPProbe.exe --json
```

并确认：

- 项目实际编译成功；
- 默认模式仍正常；
- `--json` 模式 stdout 可被标准 JSON 解析器成功解析；
- JSON 中的总体状态和测试计数与实际结果一致；
- 运行结束后没有残留 OpenCode/ACP 子进程。

若环境缺少编译器、OpenCode ACP Agent 或其他必要条件，不得把静态检查写成“验证成功”；应明确报告阻塞点、已经完成的检查及复现命令。

## 最终报告

报告保持简洁，包含：

- 修改了哪些文件及实现结果；
- 三个 ACP Agent/session 各自完成了什么；
- 编译、两种运行模式和 JSON 解析结果；
- ACP 调度是否成功；
- 是否发生 deadlock、timeout、session 串线或 process 泄漏；
- 如有失败，说明原因、证据和建议的下一步。

完成标准：功能实现并通过实际验证，同时能够证明工作确实由 Codex 经 Delphi ACP Client 调度至少三个独立 OpenCode Agent 完成。
