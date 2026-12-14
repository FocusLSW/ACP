# OpenCode ACP Client（Delphi）完整开发任务

## 目标

在当前 Delphi 项目中实现一套**完整、可靠、可扩展的 Agent Client Protocol（ACP）客户端通信层**，让我们的程序能够启动、连接、控制并与 OpenCode Agent 进行双向通信。

这不是一个只实现：

```text
initialize -> session/new -> prompt
```

的 demo。

目标是把它做成以后多 Agent 系统的基础设施，后续可以支持：

```text
Orchestrator
    |
    +-- ACP --> OpenCode Coder
    +-- ACP --> OpenCode Reviewer
    +-- ACP --> OpenCode Tester
```

而 OpenCode 内部仍然继续通过 MCP、LSP、Shell、Filesystem 等能力完成具体工作。

核心架构原则：

```text
ACP = Agent / Client <-> Agent
MCP = Agent <-> Tools
LSP = Agent <-> Code Intelligence
```

---

# 1. 技术要求

主要开发语言：

```text
Delphi
```

优先支持：

```text
Delphi 12.x
Windows 10
Windows 11
Win64
```

代码必须尽量使用 Delphi RTL / System 单元，不要无必要引入大型第三方依赖。

JSON 建议使用：

```pascal
System.JSON
```

异步与并发可以使用：

```pascal
System.Threading
TTask
TThread
TEvent
TCriticalSection
TMonitor
TThreadedQueue<T>
TDictionary<TKey,TValue>
```

具体实现可以根据现有项目结构调整。

---

# 2. 第一原则：不要猜 ACP 协议

开发之前必须调查当前真实 ACP 协议和本机 OpenCode 实现。

首先执行：

```text
opencode --version
opencode acp --help
```

然后：

1. 查找当前安装的 OpenCode ACP implementation。
2. 查阅 Agent Client Protocol 当前官方 specification。
3. 查阅 ACP JSON Schema / SDK。
4. 确认当前 OpenCode 支持的 ACP protocol version。
5. 确认 OpenCode 当前实际支持的：
   - methods
   - notifications
   - requests
   - capabilities
   - session update types
   - permissions
6. 如果规范和 OpenCode 实现有差异，优先保证与实际 OpenCode 正常通信。
7. 所有差异统一放入 compatibility layer。

严禁：

```text
根据模型记忆猜 method name
根据网上旧示例猜 params
自行创造 ACP JSON 字段
```

必须实际验证。

---

# 3. 总体架构

目标模块结构建议：

```text
ACP\
    Acp.Types.pas
    Acp.Errors.pas
    Acp.JsonRpc.pas
    Acp.Transport.pas
    Acp.StdioTransport.pas
    Acp.Process.pas
    Acp.Protocol.pas
    Acp.Session.pas
    Acp.Events.pas
    Acp.Permissions.pas
    Acp.Compatibility.pas
    Acp.Logging.pas
    Acp.Agent.pas
    Acp.AgentManager.pas

ACP\OpenCode\
    Acp.OpenCode.pas
    Acp.OpenCode.Compatibility.pas

Tests\
    Acp.Tests.JsonRpc.pas
    Acp.Tests.Transport.pas
    Acp.Tests.Session.pas
    Acp.Tests.FakeAgent.pas
    Acp.Tests.Integration.pas

Examples\
    SimpleACPClient.dpr
    InteractiveACPClient.dpr
```

不要把所有逻辑塞进：

```text
ACPClient.pas
```

一个单元。

---

# 4. Transport 抽象

ACP 上层不能绑定 stdio。

定义类似：

```pascal
type
  IAcpTransport = interface
    ['{GENERATE-GUID}']
    procedure Start;
    procedure SendLine(const ALine: UTF8String);
    function ReceiveLine(out ALine: UTF8String): Boolean;
    procedure Close;
    function IsConnected: Boolean;
  end;
```

实际接口可以改进。

第一版实现：

```text
TAcpStdioTransport
```

以后允许扩展：

```text
TCP
WebSocket
Remote Agent
```

---

# 5. OpenCode Process 管理

实现：

```pascal
TOpenCodeProcess
```

负责启动：

```text
opencode acp
```

Windows 下优先直接使用 WinAPI：

```pascal
CreateProcessW
CreatePipe
SetHandleInformation
WaitForSingleObject
TerminateProcess
ReadFile
WriteFile
PeekNamedPipe
```

不要依赖 shell，除非确实需要。

需要正确支持：

```text
opencode.exe
opencode.cmd
opencode
```

PATH 查找。

如果 `opencode` 实际是 `.cmd`，可能需要：

```text
cmd.exe /D /S /C
```

但必须正确 quote 参数，避免 command injection。

Process Config 至少包含：

```pascal
type
  TAcpProcessConfig = record
    Executable: string;
    Arguments: TArray<string>;
    WorkingDirectory: string;
    Environment: TDictionary<string,string>;
    StartupTimeoutMs: Cardinal;
    ShutdownTimeoutMs: Cardinal;
  end;
```

---

# 6. stdin / stdout / stderr 必须完全分离

创建三个独立 pipeline：

```text
stdin   Client -> OpenCode
stdout  OpenCode -> Client ACP protocol
stderr  OpenCode -> Client diagnostics
```

非常重要：

```text
stdout 只能用于 ACP ND-JSON
```

不能把：

```text
debug output
WriteLn
logger
diagnostic
```

写入 ACP stdout。

stderr 独立 reader 持续消费，否则可能造成 pipe buffer 堵塞。

---

# 7. ND-JSON Reader

OpenCode ACP 通过 stdio 使用 ND-JSON。

必须正确处理：

```text
one JSON object per line
```

不能假设：

```text
一次 ReadFile = 一条 JSON
```

必须实现 byte buffer：

```text
ReadFile
   |
   v
Append Buffer
   |
   v
Find LF
   |
   v
Extract Complete Line
   |
   v
UTF-8 Decode
   |
   v
JSON Parse
```

必须支持：

```text
partial read
multiple messages in one read
LF
CRLF
UTF-8
Unicode
empty line
large message
malformed JSON
EOF
```

需要配置：

```pascal
MaxMessageSize
```

防止异常 Agent 输出导致无限占用内存。

---

# 8. Writer Queue

禁止多个线程直接同时：

```pascal
WriteFile(hStdin, ...)
```

必须使用单 Writer。

建议：

```text
JSON-RPC callers
       |
       v
TThreadedQueue<UTF8String>
       |
       v
Writer Thread
       |
       v
stdin
```

确保：

```text
message A
message B
```

不会发生 byte-level interleave。

每条发送格式：

```text
{JSON}\n
```

---

# 9. Reader Thread

建议建立独立：

```pascal
TAcpReaderThread
```

职责仅为：

```text
Read stdout
Decode ND-JSON
Parse JSON
Push message to dispatcher
```

Reader Thread 不允许执行：

```text
slow UI callback
LLM orchestration
filesystem processing
permission UI
```

否则可能阻塞整个 ACP 通道。

正确架构：

```text
Reader Thread
    |
    v
Message Queue
    |
    v
Dispatcher
    |
    +-- Response
    +-- Request
    +-- Notification
```

---

# 10. 完整 JSON-RPC 2.0

建立：

```pascal
TAcpJsonRpcPeer
```

支持：

```text
Request
Response
Notification
Error Response
```

JSON-RPC 基础结构：

```json
{
  "jsonrpc": "2.0",
  "id": 123,
  "method": "...",
  "params": {}
}
```

必须支持：

```text
numeric id
string id
```

不要仅支持 Integer。

可以定义：

```pascal
TAcpRpcId
```

内部维护：

```pascal
FPendingRequests
```

例如：

```text
Send Request ID=17
      |
      v
Pending[17]
      |
      v
Future / Wait Handle
```

收到：

```json
{
  "jsonrpc": "2.0",
  "id": 17,
  "result": {}
}
```

正确完成对应请求。

---

# 11. Delphi 中 Pending Request 的实现

可以建立：

```pascal
TAcpPendingRequest
```

包含：

```pascal
Id
Event
Result
Error
Completed
CreatedAt
Timeout
```

例如使用：

```pascal
TEvent
```

等待响应。

但不能让 Reader Thread 被等待逻辑阻塞。

需要支持：

```text
out-of-order response
concurrent requests
timeout
disconnect
JSON-RPC error
```

Agent 断开后，所有 Pending Request 必须立即失败。

禁止永久挂起。

---

# 12. 双向 JSON-RPC

不能假定：

```text
Client -> request
Agent -> response
```

ACP 是双向协议。

Agent 也可以：

```text
Agent -> Client Request
```

因此 Dispatcher 必须区分：

```text
Incoming JSON
    |
    +-- Response
    +-- Request
    +-- Notification
```

建立：

```pascal
RegisterRequestHandler
RegisterNotificationHandler
```

未知 method：

不能 crash。

按 JSON-RPC 规范返回正确错误：

```text
Method not found
```

如果 ACP 有特殊规定，遵守 ACP。

---

# 13. Initialize

严格实现当前 ACP：

```text
initialize
```

保存：

```text
protocol version
agent capabilities
client capabilities
agent info
```

例如：

```pascal
TAcpInitializeResult
```

后续所有 feature 都必须 capability-aware。

不能：

```pascal
AssumeTerminalSupported := True;
```

必须依据 Agent 返回 capability。

---

# 14. Protocol Version

定义独立：

```pascal
TAcpProtocolVersion
```

版本判断不能散落在代码中。

建立：

```text
Acp.Compatibility.pas
```

和：

```text
Acp.OpenCode.Compatibility.pas
```

以后 OpenCode 行为发生变化时统一处理。

---

# 15. Session

建立：

```pascal
TAcpSession
```

必须支持当前规范和 OpenCode 实际实现中的全部核心 Session API。

重点调查：

```text
session/new
session/load
session/prompt
session/cancel
```

以及当前协议的其他 Session method。

如果 OpenCode 不支持某项：

```text
明确返回 NotSupported
```

不要 fake support。

---

# 16. Session State Machine

禁止只使用：

```pascal
Busy: Boolean;
```

建议定义：

```pascal
type
  TAcpSessionState = (
    assCreated,
    assReady,
    assRunning,
    assCancelling,
    assIdle,
    assFailed,
    assClosed
  );
```

根据真实 ACP 生命周期调整。

状态改变要 thread-safe。

---

# 17. Session Registry

一个 OpenCode ACP process 可能存在多个 session。

维护：

```pascal
TDictionary<string, TAcpSession>
```

所有：

```text
session/update
```

必须根据：

```text
sessionId
```

路由给正确 session。

绝对不能让：

```text
Session A event
```

进入：

```text
Session B
```

---

# 18. Prompt

业务 API 应类似：

```pascal
Session.Prompt(...)
```

或者：

```pascal
Agent.Prompt(SessionId, ...)
```

Prompt 输入不能强制只有 string。

如果 ACP 当前协议支持 content blocks，例如：

```text
text
image
resource
file/context
```

必须按照当前正式 schema 支持。

不要自行创造类型。

---

# 19. Streaming

Streaming 是核心功能。

不能只在 prompt 结束时返回一段 final text。

必须实时处理：

```text
session/update
```

以及当前 ACP 定义的所有 update types。

语义上可能包括：

```text
Agent message chunk
Agent thought
Tool call
Tool call update
Plan update
Command execution
File operation
Permission request
Status update
Usage
Completion
```

具体 JSON 名称必须按真实 ACP schema。

---

# 20. ACP Event Model

建立 Delphi event hierarchy。

可以使用 interface/class，例如：

```pascal
TAcpEvent
TAcpAgentMessageEvent
TAcpAgentThoughtEvent
TAcpToolCallEvent
TAcpToolCallUpdateEvent
TAcpPlanEvent
TAcpPermissionEvent
TAcpStatusEvent
TAcpUnknownEvent
TAcpErrorEvent
```

未知 future update：

```text
不能 crash
```

应该产生：

```pascal
TAcpUnknownEvent
```

并保存 raw JSON。

---

# 21. Event Queue

每个 Session 建议有独立 queue：

```pascal
TThreadedQueue<TAcpEvent>
```

架构：

```text
Reader
  |
  v
Dispatcher
  |
  +--> Session A Queue
  +--> Session B Queue
  +--> Session C Queue
```

Queue 必须有限制。

避免慢 consumer 导致无限内存增长。

考虑：

```text
backpressure
queue full policy
important event priority
```

但 Reader 不允许因为 UI 慢而永久阻塞。

---

# 22. Delphi UI Thread

以后如果 ACP Event 要显示到：

```text
VCL
FMX
```

禁止 Reader Thread 直接操作 UI。

必须通过：

```pascal
TThread.Queue
```

或者：

```pascal
TThread.Synchronize
```

优先：

```pascal
TThread.Queue
```

避免阻塞 Reader。

ACP Core 本身不要依赖：

```text
VCL
FMX
```

必须保持 UI-independent。

---

# 23. Prompt Completion

除了 streaming，还需要：

```pascal
TAcpPromptResult
```

至少包含：

```text
StopReason
FinalState
Error
Metadata
```

如果 final text 需要通过 streaming 聚合：

建立独立：

```pascal
TAcpMessageAggregator
```

不要污染 protocol layer。

---

# 24. Cancellation

完整实现 ACP cancellation。

例如：

```pascal
Session.Cancel;
```

必须使用真实 ACP：

```text
session/cancel
```

或规范当前定义的 cancel mechanism。

禁止：

```text
Cancel = TerminateProcess(opencode)
```

需要正确处理：

```text
cancel while running
cancel while idle
cancel twice
prompt completes while cancelling
disconnect while cancelling
```

---

# 25. Timeout

至少分开：

```text
StartupTimeout
InitializeTimeout
RequestTimeout
PromptTimeout
ShutdownTimeout
```

不要一个：

```pascal
GlobalTimeout
```

控制所有操作。

Coding prompt 可能运行很久，因此：

```text
PromptTimeout
```

应该可配置为：

```text
Infinite / Disabled
```

普通 control request 应有 timeout。

---

# 26. Permission

这是 ACP Client 必须重点支持的部分。

调查当前 ACP Permission Request schema。

实现类似：

```pascal
TAcpPermissionRequest
TAcpPermissionOption
TAcpPermissionDecision
```

Client 必须能够：

```text
allow once
allow always
reject
```

具体 option 以当前协议为准。

默认 policy：

```text
Ask
```

禁止默认：

```text
Allow Everything
```

---

# 27. Permission Policy

建立接口：

```pascal
IAcpPermissionPolicy
```

例如：

```pascal
TAcpInteractivePermissionPolicy
TAcpReadOnlyAutoApprovePolicy
TAcpDenyDangerousPolicy
```

但第一版优先做：

```text
Interactive / Ask
```

不要过早复杂化。

---

# 28. Client Capabilities

ACP Client 在 initialize 时只能 advertise 真正实现的能力。

如果 ACP 支持：

```text
filesystem
terminal
```

但我们还没实现：

```text
不要 advertise
```

Agent 可能根据 capabilities 主动调用 Client。

Advertise 但不实现属于协议 bug。

---

# 29. Filesystem Client Capability

如果实现 filesystem capability，建立：

```pascal
IAcpFileSystem
```

必须考虑：

```text
workspace boundary
path canonicalization
..\ escape
drive letters
UNC
Unicode paths
symlink / junction
long path
```

Windows 下尤其要测试：

```text
C:\...
D:\...
\\server\share
```

默认禁止 Agent 越过配置 workspace。

---

# 30. Terminal Client Capability

如果 ACP 当前规范允许 Agent 调 Client terminal，建立：

```pascal
IAcpTerminal
```

支持真实规范中的 terminal lifecycle。

语义可能包括：

```text
create
stdin
stdout
stderr
wait
kill
release
```

具体方法名按正式 schema。

如果未完整实现：

```text
不要 advertise terminal capability
```

---

# 31. Windows Process Handling

Windows 是一等平台。

必须测试：

```text
Windows 10
Windows 11
Win64
PowerShell
cmd.exe
opencode.cmd
opencode.exe
PATH resolution
Unicode paths
paths with spaces
```

尤其：

```text
C:\Program Files\...
D:\My Project\...
```

必须正确 quote。

---

# 32. Windows Job Object

推荐使用 Windows Job Object 管理 OpenCode 及其子进程。

考虑：

```pascal
CreateJobObject
AssignProcessToJobObject
SetInformationJobObject
```

尤其：

```text
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
```

这样 Agent 异常退出或 Client 关闭时，可以避免遗留：

```text
opencode
node
bun
shell
compiler
tool child process
```

成为 orphan process。

必须先确认不会破坏 OpenCode 正常工作。

---

# 33. Graceful Shutdown

```pascal
Agent.Close;
```

应该执行：

```text
stop accepting new requests
cancel/finish active operations
close stdin when appropriate
wait process
timeout
terminate
kill process tree if necessary
complete all pending requests
close queues
stop threads
release handles
```

禁止：

```text
Thread leak
Handle leak
Process leak
Pending request leak
```

---

# 34. Crash Detection

必须检测：

```text
ReadFile returns EOF
Broken pipe
Process exited
Unexpected exit code
WriteFile failure
```

Agent crash 时：

```text
Agent state -> Failed
Sessions -> Failed
Pending requests -> Failed immediately
Emit AgentDisconnectedEvent
```

不能让调用者永远等待。

---

# 35. Agent State

定义：

```pascal
type
  TAcpAgentState = (
    aasStopped,
    aasStarting,
    aasInitializing,
    aasReady,
    aasBusy,
    aasStopping,
    aasFailed
  );
```

暴露：

```text
ProcessId
State
ActiveSessions
PendingRequestCount
StartTime
LastMessageTime
```

方便以后 GUI 和 Orchestrator 使用。

---

# 36. Thread Safety

重点保护：

```text
pending request dictionary
session registry
request ID generator
agent state
writer queue
event queues
process state
```

可以使用：

```pascal
TMonitor
TCriticalSection
TInterlocked
```

但避免把一个全局大锁套住所有逻辑。

Reader / Writer / Dispatcher 不应互相长期阻塞。

---

# 37. Request ID

Request ID generator 必须 thread-safe。

例如：

```pascal
TInterlocked.Increment(...)
```

如果 ACP / JSON-RPC 支持 string ID，也应该可以解析。

发送端可以先统一使用：

```text
Int64
```

只要协议允许。

---

# 38. Error 类型

不要全部：

```pascal
raise Exception.Create('ACP Error');
```

定义：

```pascal
EAcpError
EAcpTransportError
EAcpProtocolError
EAcpJsonRpcError
EAcpTimeoutError
EAcpInitializationError
EAcpSessionError
EAcpPermissionError
EAcpProcessError
EAcpDisconnectedError
EAcpNotSupportedError
```

JSON-RPC error 要保留：

```text
Code
Message
Data
Raw JSON
```

---

# 39. Logging

实现：

```pascal
IAcpLogger
```

不要 ACP Core 强依赖某个日志框架。

至少日志：

```text
PROCESS START
PROCESS PID
SEND REQUEST id=17 method=session/new
RECV RESPONSE id=17
RECV session/update
STDERR
PROCESS EXIT
TIMEOUT
CANCEL
```

默认：

```text
LogPayloads = False
```

避免把整个 prompt、源码、secret 写日志。

---

# 40. Secret Redaction

日志和 Protocol Trace 必须考虑：

```text
API key
Authorization
Bearer
token
password
secret
environment variables
```

建立：

```pascal
SanitizeJsonForLog
```

或类似机制。

---

# 41. Protocol Trace

实现可选：

```text
ACP Protocol Trace
```

格式例如：

```text
2026-08-20 14:02:10.114 C->A {"jsonrpc":"2.0",...}
2026-08-20 14:02:10.180 A->C {"jsonrpc":"2.0",...}
```

配置：

```pascal
EnableProtocolTrace
```

Trace 必须可做 secret redaction。

这个功能对以后调查 OpenCode ACP 版本兼容问题非常重要。

---

# 42. Raw Message Hook

提供：

```pascal
OnRawMessage
```

包含：

```text
Direction
Timestamp
Raw JSON
```

遇到未来未知 event 时能直接研究。

---

# 43. JSON Parsing

优先使用：

```pascal
System.JSON
```

建立 helper，避免到处：

```pascal
Obj.GetValue<string>('xxx')
```

导致大量 nil / cast 问题。

应该提供：

```text
TryGetString
TryGetInteger
TryGetObject
TryGetArray
RequireString
RequireObject
```

协议层需要区分：

```text
optional field
required field
unknown field
wrong type
```

---

# 44. Forward Compatibility

ACP 新增字段时：

```text
Client 不应该 crash
```

原则：

```text
Ignore unknown fields
Preserve raw JSON where useful
Unknown event -> TAcpUnknownEvent
```

不要做过度严格反序列化。

---

# 45. Memory Ownership

Delphi 特别需要明确：

```text
TJSONObject
TJSONArray
TAcpEvent
TAcpPendingRequest
TThreadedQueue
TDictionary
```

的 ownership。

必须制定规则：

```text
谁创建
谁释放
什么时候 transfer ownership
```

禁止：

```text
double free
use-after-free
memory leak
```

如果大量使用 TObject，可以考虑：

```pascal
TObjectDictionary
```

并明确：

```pascal
doOwnsValues
```

---

# 46. Interfaces 与 ARC

不要假设 Win64 Delphi 有对象 ARC。

Interface reference counting 和 TObject lifetime 要设计清楚。

避免：

```text
Interface <-> Object circular reference
```

导致泄漏。

---

# 47. Multiple Agents

架构必须支持未来：

```text
TAcpAgentManager
    |
    +-- Agent #1
    +-- Agent #2
    +-- Agent #3
```

每个 Agent：

```text
独立 OpenCode Process
独立 Transport
独立 JsonRpcPeer
独立 Sessions
独立 Reader/Writer
```

禁止大量 global singleton。

---

# 48. Agent Manager

实现或至少预留：

```pascal
TAcpAgentManager
```

例如：

```text
StartAgent
StopAgent
RestartAgent
CreateSession
ListAgents
```

第一版实际运行一个 Agent 即可。

---

# 49. Restart Policy

第一版：

```text
AutoRestart = False
```

但 architecture 支持：

```text
RestartOnCrash
MaxRestartCount
RestartDelay
```

暂时不要自动恢复旧 Session，除非 ACP 明确支持且完成验证。

---

# 50. Testing Framework

如果当前项目已有 Delphi 测试框架，沿用。

否则优先：

```text
DUnitX
```

建立自动化单元测试。

---

# 51. JSON-RPC Unit Tests

至少：

```text
request -> response
request -> error
notification
Agent -> Client request
unknown method
duplicate response
out-of-order response
concurrent requests
disconnect pending requests
timeout
```

必须测试 response 乱序。

---

# 52. ND-JSON Unit Tests

至少：

```text
single line
multiple lines in one buffer
partial message
split UTF-8
CRLF
LF
empty line
malformed JSON
oversized line
EOF without newline
```

特别注意：

```text
UTF-8 multi-byte character
```

可能刚好跨两个 ReadFile buffer。

---

# 53. Concurrency Test

至少发送：

```text
20+
```

并发 JSON-RPC request。

Fake Agent 故意乱序返回。

确认：

```text
PendingRequest[id]
```

对应正确。

---

# 54. Fake ACP Agent

不要所有测试都启动真实 OpenCode。

建立：

```text
Fake ACP Agent
```

可以是 Delphi 测试程序，也可以是很薄的辅助程序。

能产生：

```text
initialize
session/new
stream updates
permission request
delayed response
out-of-order response
JSON-RPC error
malformed JSON
unexpected notification
crash
EOF
```

用于 deterministic testing。

---

# 55. Real OpenCode Integration Test

必须实际：

```text
spawn opencode acp
```

测试：

```text
initialize
session/new
prompt
stream updates
completion
shutdown
```

测试 prompt：

```text
Reply exactly: ACP connection OK
```

记录实际 event sequence。

---

# 56. Capture Real ACP Traffic

至少捕获一份真实：

```text
initialize
session/new
session/prompt
session/update
completion
```

通信。

清理 secret 后保存：

```text
Tests\Fixtures\OpenCodeACP\
```

作为 regression fixture。

---

# 57. ACP Probe 工具

创建：

```text
ACPProbe.dpr
```

运行：

```text
ACPProbe.exe
```

或者：

```text
ACPProbe.exe "D:\Project"
```

输出：

```text
OpenCode version: ...
ACP process: OK
Initialize: OK
Protocol: ...
Capabilities:
  ...
Session/New: OK
Prompt: OK
Streaming: OK
Cancellation: ...
Permission: ...
Shutdown: OK
```

这会成为以后检查 OpenCode ACP 是否被版本升级破坏的主要工具。

---

# 58. Simple Example

创建：

```text
SimpleACPClient.dpr
```

流程：

```text
Start OpenCode
Initialize
Create Session
Prompt
Receive Streaming
Print Events
Receive Completion
Shutdown
```

示例代码应该清晰展示 public API。

最终希望类似：

```pascal
Agent := TAcpAgent.Create(Config);
try
  Agent.Start;

  Session := Agent.NewSession(ProjectPath);

  Result := Session.Prompt(
    'Reply exactly: ACP connection OK',
    procedure(const Event: TAcpEvent)
    begin
      { print streaming event }
    end
  );

finally
  Agent.Free;
end;
```

实际 API 可根据 Delphi 更合理地设计。

---

# 59. Interactive Example

创建：

```text
InteractiveACPClient.dpr
```

简单 Console REPL：

```text
ACP> explain this project
ACP> inspect the failing test
ACP> /cancel
ACP> /new
ACP> /status
ACP> /trace on
ACP> /exit
```

方便人工验证。

---

# 60. Delphi Console UTF-8

测试 Console 输出：

```text
中文
英文
emoji
Unicode filename
```

Windows Console 必须正确处理 UTF-8 / Unicode。

不要因为 ACP 使用 UTF-8，最后 Delphi Console 显示乱码就误判协议。

---

# 61. Performance

ACP 消息通常不巨大，但 coding Agent 可能产生大量 streaming。

避免：

```text
每次 byte append 都复制整个 string
```

ND-JSON buffer 应合理实现。

可以使用：

```pascal
TBytes
TMemoryStream
```

或者自定义 buffer。

不要过早优化，但不能明显 O(n^2)。

---

# 62. Shutdown Thread Ordering

必须认真设计 shutdown 顺序，例如：

```text
Set stopping flag
Stop new sends
Cancel / finish active work
Close stdin
Wake writer
Wait reader
Wait process
Terminate if timeout
Fail pending requests
Close queues
Wait threads
Close handles
```

避免经典 Delphi deadlock：

```text
Main thread waits Reader
Reader waits callback
callback waits Main thread
```

---

# 63. 不允许 Reader Thread Synchronize 到 Main Thread 后等待

如果 VCL UI 不响应，而 Reader：

```pascal
TThread.Synchronize
```

会造成协议阻塞甚至 shutdown deadlock。

ACP 核心事件应：

```pascal
TThread.Queue
```

或独立 event queue。

---

# 64. Process Handle Cleanup

所有：

```text
hProcess
hThread
stdin read/write handles
stdout handles
stderr handles
Job Object
Events
```

必须：

```pascal
CloseHandle
```

确保异常路径也释放。

建议 RAII helper / record wrapper。

---

# 65. WinAPI Error Handling

WinAPI 调用失败时记录：

```text
GetLastError
SysErrorMessage
```

例如：

```text
CreateProcess failed: 2 - The system cannot find the file specified
```

不要只报：

```text
Failed to start OpenCode
```

---

# 66. Security

重点检查：

```text
command injection
argument quoting
working directory escape
filesystem traversal
environment secrets
malicious JSON
oversized ND-JSON
permission bypass
log leakage
```

OpenCode 是高权限 coding Agent，不要把 ACP Client 做成默认无条件放行。

---

# 67. 不重新实现 OpenCode

ACP Client 只负责：

```text
communication
process
JSON-RPC
session
events
permissions
orchestration interface
```

以下仍由 OpenCode 完成：

```text
LLM
coding
MCP
LSP
shell
filesystem editing
subagents
model selection
project rules
```

不要在 Delphi ACP 层复制这些能力。

---

# 68. 第一阶段不要做

暂时不要：

```text
复杂 GUI
Planner
Reviewer
Agent DAG
多模型 router
database
distributed system
Web server
REST gateway
```

优先把：

```text
Delphi ACP Foundation
```

做正确。

---

# 69. 实施顺序

## Phase 1 - Research

先给出：

```text
ACP version
OpenCode version
Supported Methods
Capabilities
Session lifecycle
Permission flow
Streaming message types
OpenCode deviations
```

没有完成研究不要直接编码。

## Phase 2 - Windows Process / Pipes

实现：

```text
CreateProcess
stdin
stdout
stderr
ND-JSON read/write
shutdown
```

并单独测试。

## Phase 3 - JSON-RPC

实现：

```text
Request
Response
Notification
Bidirectional Request
Pending Map
Timeout
```

## Phase 4 - ACP Core

实现：

```text
Initialize
Capabilities
Session/New
Prompt
Streaming
Cancel
```

## Phase 5 - Permissions / Client Capabilities

实现当前协议和 OpenCode真实支持的部分。

## Phase 6 - Robustness

完成：

```text
Crash handling
Timeout
Concurrency
Shutdown
Logging
Trace
Security
```

## Phase 7 - Tests

完成：

```text
Unit
Fake Agent
Integration
Regression fixtures
```

## Phase 8 - Examples / Documentation

完成：

```text
ACPProbe
SimpleACPClient
InteractiveACPClient
README
```

---

# 70. 每个 Phase 必须实际测试

严格：

```text
Implement
   |
   v
Compile
   |
   v
Run Tests
   |
   v
Fix
   |
   v
Next Phase
```

不要一次写几十个文件后再编译。

尤其 Delphi 很容易出现：

```text
unit dependency
generic type
anonymous method
interface lifetime
WinAPI handle
Unicode conversion
```

问题。

必须逐阶段验证。

---

# 71. 禁止行为

禁止仅写：

```pascal
CreateProcess
WriteLn(JSON)
ReadLn
```

然后声称 ACP 完成。

禁止只支持 happy path。

禁止忽略：

```text
Agent -> Client request
Permissions
Streaming
Cancellation
Concurrent requests
Process crash
stderr
Unknown future events
```

禁止猜 ACP Schema。

禁止未经真实 OpenCode Integration Test 就宣布完成。

---

# 72. Definition of Done

只有全部满足下面条件才算完成：

- [ ] Delphi Win64 能 spawn `opencode acp`
- [ ] stdin / stdout / stderr 正确分离
- [ ] ND-JSON reader 正确
- [ ] ND-JSON writer 正确
- [ ] UTF-8 正确
- [ ] JSON-RPC request 正确
- [ ] JSON-RPC response 正确
- [ ] JSON-RPC error 正确
- [ ] notification 正确
- [ ] Agent -> Client request 正确
- [ ] concurrent requests 正确
- [ ] out-of-order responses 正确
- [ ] initialize 正确
- [ ] capability negotiation 正确
- [ ] session/new 正确
- [ ] prompt 正确
- [ ] streaming 正确
- [ ] cancel 正确
- [ ] permission flow 正确
- [ ] unsupported capability 不会错误 advertise
- [ ] multiple sessions 不串消息
- [ ] Agent crash pending requests 不挂死
- [ ] timeout 正确
- [ ] graceful shutdown
- [ ] Windows process tree 不泄漏
- [ ] handles 不明显泄漏
- [ ] threads/tasks 不明显泄漏
- [ ] memory 不明显泄漏
- [ ] secret 不写入普通日志
- [ ] protocol trace 可启用
- [ ] unknown ACP events 不 crash
- [ ] DUnitX / 当前测试框架测试通过
- [ ] Fake Agent tests 通过
- [ ] Real OpenCode integration test 通过
- [ ] ACPProbe 可运行
- [ ] Simple example 可运行
- [ ] Interactive example 可运行
- [ ] README 完成

---

# 73. 最终交付报告

完成后必须输出：

```text
1. 当前 OpenCode version
2. 当前 ACP protocol version
3. ACP specification 调查结果
4. OpenCode 实际支持 methods
5. OpenCode capabilities
6. OpenCode 与标准 ACP 的差异
7. 新增文件列表
8. 修改文件列表
9. Delphi Architecture
10. Windows Process/Pipe 实现
11. JSON-RPC 实现
12. Session lifecycle
13. Streaming event mapping
14. Permission flow
15. Cancellation
16. Error handling
17. Crash recovery
18. Shutdown
19. Thread model
20. Memory ownership model
21. Test results
22. Real OpenCode integration result
23. ACP traffic 摘要
24. Known limitations
25. 下一步接入 Orchestrator 的方式
```

最后给出实际命令：

```text
ACPProbe.exe
```

以及：

```text
InteractiveACPClient.exe
```

让我可以立即手动验证。

---

# 74. 最终架构目标

完成后，我们应该能够在 Delphi 中做到：

```text
Delphi Orchestrator
        |
        | ACP
        v
     OpenCode
      / |  \
     /  |   \
   MCP LSP Tools
```

未来扩展：

```text
                     Delphi Orchestrator
                            |
             +--------------+--------------+
             |              |              |
            ACP            ACP            ACP
             |              |              |
             v              v              v
       OpenCode Coder  OpenCode Tester OpenCode Reviewer
             |              |              |
             +---------- MCP / Tools -------+
```

本阶段不要实现 Orchestrator 的复杂逻辑。

当前唯一核心目标：

> **把 Delphi <-> OpenCode 的 ACP 通信基础层做完整、正确、稳定，并经过真实 OpenCode 验证。**
