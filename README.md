# OpenCode ACP Client (Delphi)

A complete, reliable, and extensible Agent Client Protocol (ACP) client communication layer for Delphi, enabling programs to start, connect, control, and communicate bidirectionally with OpenCode Agent.

## Highlights

- Native Windows (Win64) Delphi — no runtime dependencies, no Node/Python needed on the client side.
- Full ACP client: bidirectional JSON-RPC 2.0 over stdio, streaming events, permission handling, multi-session.
- **`BatchACPClient.exe`** — one-shot runner built for automation and scripting: pass a prompt file, get the reply on stdout, diagnostics on stderr, and a meaningful exit code.
- Read-only monitoring tools: session monitor, task-queue visualiser, raw protocol sniffer, plus a combined VCL GUI dashboard.
- Optional schedule-based model availability policy.

## Download

Prebuilt Win64 binaries are on the [Releases page](https://github.com/FocusLSW/ACP/releases). Unzip and run; you also need [opencode](https://opencode.ai) installed and on `PATH`, since this project talks to it over ACP.

## Quick usage (batch mode)

```batch
BatchACPClient.exe --prompt-file=task.txt --workdir="C:\MyProject" ^
                   --perm=FullAccess --timeout=1200000 --heartbeat=10000
```

| Exit code | Meaning        |
|-----------|----------------|
| 0         | success        |
| 1         | usage error    |
| 2         | timeout        |
| 3         | protocol error |

Tip: set `--workdir` to a stable, sufficiently large root directory rather than a narrow task folder — see [AGENT-ORCHESTRATION-NOTES.md](AGENT-ORCHESTRATION-NOTES.md) for the permission pitfalls this avoids.

## Architecture

```
ACP\
    Acp.Types.pas           - Core types and enums
    Acp.Errors.pas          - Error class hierarchy
    Acp.JsonUtils.pas       - JSON helper functions
    Acp.Logging.pas         - Logger interface and console logger
    Acp.Transport.pas       - IAcpTransport interface
    Acp.StdioTransport.pas  - stdio transport with WinAPI pipes
    Acp.Process.pas         - Windows process management (CreateProcessW, Job Object)
    Acp.JsonRpc.pas         - JSON-RPC 2.0 peer (bidirectional, pending requests)
    Acp.Events.pas          - ACP event hierarchy
    Acp.Protocol.pas        - Protocol types (InitializeResult, PromptResult)
    Acp.Session.pas         - TAcpSession and TAcpAgent classes
    Acp.Permissions.pas     - Permission policy framework
    Acp.ModelPolicy.pas     - Model availability policy (schedule-based blocking)

Examples\
    ACPProbe.dpr            - Protocol probe tool
    SimpleACPClient.dpr     - Minimal example
    InteractiveACPClient.dpr - Interactive REPL
    BatchACPClient.dpr      - One-shot batch runner for automation (stdin/file prompt, heartbeat, exit codes)
    AcpMonitorDashboard.dpr - Read-only session monitoring dashboard (process + audit log scan, 5-state classification)
    AcpTaskQueueViz.dpr     - Read-only task queue visualization & statistics (.agents\tasks\ + .agents\reports\)
    AcpProtocolSniffer.dpr  - ACP protocol debugging / bidirectional raw JSON-RPC packet capture
    AcpDashboardGUI.dpr     - Multi-tab VCL GUI combining Session Monitor + Task Queue + Protocol Sniffer
                              (logic extracted into AcpGui.MonitorCore / AcpGui.QueueCore / AcpGui.SnifferCore)
AcpGui\
    AcpGui.MonitorCore.pas  - Pure-logic session monitor (extracted from AcpMonitorDashboard.dpr)
    AcpGui.QueueCore.pas    - Pure-logic task-queue scanner (extracted from AcpTaskQueueViz.dpr)
    AcpGui.SnifferCore.pas  - Threaded sniffer runner (extracted from AcpProtocolSniffer.dpr)
    AcpGui.MainForm.pas     - Main VCL form: TPageControl with 3 tabs
    AcpGui.MainForm.dfm     - Main form visual layout
    AcpDashboardGUI.dpr     - Main project file (VCL GUI)
```

## Quick Start

```pascal
var Agent := TAcpAgent.Create(TAcpAgentConfig.Default, nil);
try
  Agent.Start;

  var Session := Agent.NewSession('C:\MyProject');

  Session.OnEvent :=
    procedure(const Event: TAcpEvent)
    begin
      if Event.Kind = aekAgentMessageChunk then
        Write((Event as TAcpAgentMessageEvent).Text);
    end;

  var Result := Session.Prompt('Explain this codebase');
  try
    Writeln('Stop reason: ', StopReasonToString(Result.StopReason));
  finally
    Result.Free;
  end;

  Agent.Stop;
finally
  Agent.Free;
end;
```

Sessions are owned by the agent. Do not `Free` a session: call
`Agent.CloseSession(Session)` to close one early (it is refused while a
`Prompt` call on that session has not returned). Calls already registered on it
are allowed to finish before the object is freed, but the session reference is
not made thread-safe: stop starting new calls on it before you close it. Or let `Agent.Free`
release the remaining sessions. Calling `Session.Free` raises
`EAcpSessionError`.

## Building

```batch
compile_all.bat              # Build all projects
compile_all.bat ACPProbe.dpr # Build specific project
```

Requires Delphi 11.3 Alexandria (Studio 23.0) or later, Win64.

## Testing

```batch
ACPProbe.exe                 # Run protocol probe
ACPProbe.exe "D:\MyProject"  # Probe with specific working directory
SimpleACPClient.exe          # Minimal example
InteractiveACPClient.exe     # Interactive REPL
                              #   --perm=ReadOnly|WorkspaceWrite|FullAccess
                              #   --model=<id>    (model, e.g. provider/model-id)
                              #   --timeout=<ms>  (prompt timeout, default 300000)
BatchACPClient.exe           # One-shot batch runner (exits after one prompt)
                              #   --prompt=<text> | --prompt-file=<path> | stdin
                              #   --timeout=<ms>      (default 300000)
                              #   --heartbeat=<ms>     (0 disables, default 5000)
                              #   --perm=<mode>        (default FullAccess)
                              #   --model=<id>         (e.g. provider/model-id)
                              #   --model-policy=<path> (default: acp_model_policy.json)
                               #   exit codes: 0=ok 1=usage 2=timeout 3=error
AcpMonitorDashboard.exe     # Read-only session monitoring dashboard
                               #   --workdir=<path>           (default: cwd)
                               #   --procname=<n1,n2,...>     (default: opencode,BatchACPClient,InteractiveACPClient)
                               #   --interval=<ms>            (refresh interval, default 2000)
                               #   --stuck-threshold=<ms>     (STUCK threshold, default 15000)
                               #   --once                     print one snapshot and exit
                               #   strictly read-only: never modifies files / kills processes
AcpTaskQueueViz.exe         # Read-only task queue visualization & statistics
                               #   --workdir=<path>           (default: cwd)
                               #   --format=table|json        (default: table)
                               #   --watch=<ms>               (loop every <ms> ms; omit = once)
                               #   scans .agents\tasks\ + .agents\reports\
                               #   statuses: PENDING / DISPATCHED / DONE_PASS / DONE_FAIL / DONE / DONE_UNKNOWN
                               #   strictly read-only
AcpProtocolSniffer.exe      # ACP protocol debugging / raw JSON-RPC packet capture
                               #   --prompt=<text> | --prompt-file=<path> | stdin
                               #   --timeout=<ms>             (default 300000)
                               #   --perm=<mode>              (ReadOnly|WorkspaceWrite|FullAccess, default FullAccess)
                               #   --workdir=<path>           (default: cwd)
                               #   --filter=<substring>       (case-insensitive)
                               #   --pretty                   pretty-print captured JSON
                               #   --out=<path>               write capture log to file
                               #   exit codes: 0=ok 1=usage 2=timeout 3=error
AcpDashboardGUI.exe         # Multi-tab VCL GUI (Session Monitor + Task Queue + Protocol Sniffer)
                               #   Tab 1: Session Monitor  - live session status table (refresh / auto-refresh)
                               #   Tab 2: Task Queue        - task list + summary statistics (refresh / auto-refresh)
                               #   Tab 3: Protocol Sniffer  - send prompt, capture bidirectional raw JSON-RPC
                               #   Sniffer runs on a worker thread; UI stays responsive during prompts
                               #   Closing the window safely cancels any in-flight sniffer run
                               #   Monitor and Queue tabs are strictly read-only
```

## Notes

- **One run per `TAcpAgent`**: `Start` after `Stop` on the same instance
  raises `EAcpError`. Create a new `TAcpAgent` for each run; the sessions of
  a run stay owned by its agent until the agent is freed.
- **Stop while sessions are in use**: `Prompt`, `Cancel` and
  `SetConfigOption` may run on other threads while `Stop` runs. A call that
  waits for its answer fails with `EAcpJsonRpcError`; a call that starts
  after `Stop` has begun raises `EAcpDisconnectedError` before it sends
  anything. `Stop` does not wait for those calls, but the agent must not be
  freed until they have returned.
- **Stop and callbacks**: `Stop` and `Free` called from a session's
  `OnEvent`, from `OnDisconnected` or from a permission policy of the same
  agent raise `EAcpError` and do nothing, because those run on the thread
  `Stop` waits for. Hand the work to another thread.
- **A callback or write that does not return**: `Stop` waits 10 s per
  thread, then logs an error and completes. The agent keeps what that thread
  can still reach and reclaims it after the thread has ended (at a later
  `Start` or `Free` of any agent). While four agents are in that state,
  `Start` raises `EAcpError`. Objects your callbacks point at are not
  protected.
- **A child that stops reading stdin**: `Close` of the stdio transport
  cancels the blocked write before it closes the handle, so `Stop` goes on to
  end the child process.
- **A process the agent started that keeps stderr open**: `Stop` cancels the
  stderr read before closing that pipe, so it returns although the pipe is not
  broken.
- **Several agents in one process**: each child inherits only its own three
  pipe ends, so agents that start at the same time do not keep each other's
  pipes open. Code of your own that calls `CreateProcess` with handle
  inheritance on can still pick up those ends while an agent is starting.
- **OneDrive sync path**: if this repo lives under a OneDrive folder, the
  compiler may occasionally emit `Fatal: F2039 Could not create output file`.
  This is OneDrive momentarily locking the output `.exe`, not a leftover
  process holding the file. Wait a few seconds and recompile — no taskkill
  needed.

## Model Availability Policy

An optional external JSON config file controls when specific models can be
selected. When the file is absent or a model is not listed, everything works
as before (no filtering).

Config file `acp_model_policy.json` (in the process's current working
directory at launch time — i.e. the OS CWD, **not** the `--workdir=`
command-line parameter — or override with `--model-policy=<path>` or
`ACP_MODEL_POLICY` env var). If the specified path does not exist, the
policy is silently treated as empty (all models allowed):

```json
{
  "models": {
    "provider/model-id": {
      "block_weekdays": [1, 2, 3, 4, 5],
      "block_start_hour": 9,
      "block_end_hour": 19,
      "message": "This model is unavailable on weekdays 09:00-19:00"
    }
  }
}
```

- `block_weekdays`: ISO weekday numbers (1=Mon .. 7=Sun)
- `block_start_hour` / `block_end_hour`: hour range, inclusive start, exclusive end
- A model is blocked when the current weekday is in the list AND the current
  hour falls within the range. Otherwise the model is allowed.
- When `--model=<id>` targets a blocked model, the client prints the block
  reason and exits with an error code. The default agent model is never
  blocked (only explicit `--model=` selections are checked).
- If `--model-policy=<path>` points to a non-existent file, the policy is
  silently treated as empty and all models are allowed (no error is raised).

## Protocol Details

- **ACP Protocol Version**: 1
- **Transport**: stdio (JSON-RPC 2.0 over ND-JSON)
- **OpenCode Version**: 1.18.10
- **Agent Capabilities**: loadSession, prompt(image, embeddedContext), mcp(http, sse), session(close, fork, list, resume)

## Key Features

- WinAPI process management with Job Object for cleanup
- stdin/stdout/stderr fully separated
- ND-JSON reader with byte buffer for partial reads
- Single-writer queue for thread-safe sends
- Bidirectional JSON-RPC 2.0 with pending request management
- Streaming session/update events with event hierarchy
- Session config options (model selection, effort, mode) via `Session.ConfigOptions` / `Session.SetConfigOption`
- Model availability policy (schedule-based blocking) via `Acp.ModelPolicy`
- Permission request handling with pluggable policies
- Graceful shutdown with timeout and force-terminate
- Crash detection and pending request failover
- Thread-safe session registry for multi-session support
