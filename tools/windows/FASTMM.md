# FastMM FullDebugMode 配置说明

本文说明如何让验证工具包以 `-Configuration FullDebug` 编译和运行测试，用 FastMM4 的 FullDebugMode 发现释放后使用、重复释放、越界写和内存泄漏。

> 本文写于没有 Windows、没有 Delphi 的环境，内容依据 FastMM4 的公开文档与源码注释整理，没有在本机实际运行过。各选项的默认值以你下载版本中 `FastMM4Options.inc` 的注释为准。

## 1. 为什么要用 FullDebugMode

Delphi 自带的内存管理器（Delphi 2006 起内置的 FastMM4 精简版）只支持关机时的泄漏汇总（`ReportMemoryLeaksOnShutdown := True`），没有 FullDebugMode：

| | Delphi 自带内存管理器 | FastMM4 FullDebugMode |
|---|---|---|
| 释放后使用、重复释放 | 通常不报告，可能静默破坏堆 | 报告，并给出分配/释放时的调用栈 |
| 调用已释放对象的虚方法 | 不报告 | 报告并抛访问违例 |
| 块头/块尾越界写 | 不报告 | 释放时检查并报告 |
| 泄漏 | 只有汇总，默认用消息框显示 | 每个泄漏块的类名、大小、分配调用栈，写入文件 |
| 速度 | 正常 | 明显变慢（通常数倍），测试超时可能需要放宽 |
| 额外文件 | 无 | 需要 `FastMM_FullDebugMode.dll` / `FastMM_FullDebugMode64.dll` |

注意：自带内存管理器的泄漏汇总默认以消息框显示。如果测试程序在 Debug 配置下打开了 `ReportMemoryLeaksOnShutdown`，无人值守运行时可能会被消息框卡住直到超时。这一点需要 runner 分支在 Windows 上确认。

## 2. 获取 FastMM4

- 源码：<https://github.com/pleriche/FastMM4>（只在你自己的机器上下载，**不要提交进本仓库**）。
- 许可证：FastMM4 采用 MPL 1.1 与 LGPL 2.1 双许可，可任选其一。只在本地测试构建中使用、不随产品分发时，一般不涉及再分发义务；如要随产品或 CI 镜像分发，请所有者自行确认许可证条款。
- 需要的文件（工具包会在 `-FastMM4Dir` 目录中查找）：
  - `FastMM4.pas`
  - `FastMM4Options.inc`
  - `FastMM4Messages.pas`（`FastMM4.pas` 引用它；仓库自带英文版本）
  - `FastMM_FullDebugMode64.dll`（Win64）或 `FastMM_FullDebugMode.dll`（Win32）

### FullDebugMode DLL 的来源

FastMM4 仓库带有 FullDebugMode 支持 DLL 的源码（`FullDebugMode DLL` 目录，工程 `FastMM_FullDebugMode.dpr`），通常也附带预编译版本（同目录下的 `Precompiled` 子目录）。工具包会在 `-FastMM4Dir` 下**递归**查找 DLL，所以把整个仓库克隆下来、直接把仓库根目录作为 `-FastMM4Dir` 即可。

- 预编译 DLL 是第三方二进制文件。是否信任，请所有者自行判断；也可以用自己的 Delphi 从源码编译（源码依赖 JCL 做调用栈符号解析）。
- DLL 的位数必须与测试程序一致：Win64 程序用 `FastMM_FullDebugMode64.dll`，Win32 程序用 `FastMM_FullDebugMode.dll`。工具包会把对应 DLL 复制到 `bin\` 和 `bin\Tests\`。

### FastMM5

FastMM5（<https://github.com/pleriche/FastMM5>）采用 GPL v3 与商业许可双许可。在闭源或非 GPL 项目中使用需要商业许可。是否采用由所有者自行判断。**本工具包目前只支持 FastMM4**（检查 `FastMM4.pas`）。

## 3. FastMM4Options.inc 需要的选项

`FastMM4Options.inc` 里，`{$define 名称}` 表示启用，`{.$define 名称}`（多一个点）表示关闭。建议在 `-FastMM4Dir` 目录中这样设置（只改本地副本）：

```pascal
{$define FullDebugMode}                         // 必须：启用完整调试模式
{$define LogErrorsToFile}                       // 必须：错误写入事件日志文件
{$define LogMemoryLeakDetailToFile}             // 必须：泄漏细节写入事件日志文件
{$define EnableMemoryLeakReporting}             // 必须：启用泄漏报告
{$define NoMessageBoxes}                        // 必须：不弹消息框，否则无人值守运行会卡住
{.$define RequireDebuggerPresenceForLeakReporting} // 必须关闭：否则不在调试器下就不报告泄漏
{.$define RequireIDEPresenceForLeakReporting}   // 必须关闭
{.$define ClearLogFileOnStartup}                // 必须关闭：--isolate 下每个子进程都会清空日志
{$define CatchUseOfFreedInterfaces}             // 建议：捕获对已释放对象的接口调用
{.$define RawStackTraces}                       // 可选：更完整的调用栈，更慢
{.$define CheckHeapForCorruption}               // 可选：每次操作都检查整个堆，非常慢
```

工具包会读取这个文件，在 `environment.json` 的 `fastmm.options` 中记录上述各项是否启用，并在 SUMMARY.md 和控制台对不合适的设置给出警告。它只是按文本匹配 `{$define ...}` 行，不理解条件编译嵌套，警告仅供参考。

## 4. 测试程序一侧的要求

这部分由测试框架分支（`test/trustworthy-runner`）负责，工具包只检查：

1. `FastMM4` 必须是 `AcpTestSuite.dpr` 的 `uses` 中第一个单元，并且只在 `{$IFDEF ACP_FASTMM_FULLDEBUG}` 下引入，例如：
   ```pascal
   uses
     {$IFDEF ACP_FASTMM_FULLDEBUG}
     FastMM4,
     {$ENDIF}
     System.SysUtils, ...
   ```
2. 在该条件下设置 `ReportMemoryLeaksOnShutdown := True`。
3. FakeAgent / FakeAgentV2 是否也链接 FastMM4 由对应分支决定；工具包同样把 DLL 放到 `bin\Tests\`。

如果 `AcpTestSuite.dpr` 中找不到 `ACP_FASTMM_FULLDEBUG`，工具包会警告"FullDebug 构建与 Debug 相同"。

## 5. 用 -FastMM4Dir 运行

```bat
git clone https://github.com/pleriche/FastMM4 C:\src\FastMM4
rem 按第 3 节修改 C:\src\FastMM4\FastMM4Options.inc
tools\windows\validate.cmd -Configuration FullDebug -FastMM4Dir C:\src\FastMM4
```

也可以设置环境变量 `FASTMM4_DIR` 代替 `-FastMM4Dir`。

FullDebug 时工具包会：

- 在编译参数中追加 `-DACP_FASTMM_FULLDEBUG`，并把 `-FastMM4Dir` 加到单元与包含文件搜索路径；
- 用 `-GD` 生成详细 map 文件（放在 exe 旁），供 FullDebugMode DLL 把地址解析成单元名和行号；
- 把 DLL 复制到 `bin\` 与 `bin\Tests\`；
- 运行前删除 `bin\` 下旧的事件日志；每次运行（`default`、`pending-fix`、`other`）结束后把 `bin\` 下的 `*_MemoryManager_EventLog.txt` **移动**到 `raw\runs\<运行>\fastmm\`，这样每个日志只属于一次运行；替换了路径的副本放在 `results\runs\<运行>\fastmm\`。

FullDebugMode 会让测试变慢。若出现大量超时，可用 `-TestTimeoutMinutes` 放宽整体时限；单个测试的时限由 runner 的 `--timeout-ms` 控制（工具包目前不传该参数，使用 runner 默认值）。

## 6. 解读事件日志

日志文件名为 `<程序名>_MemoryManager_EventLog.txt`，默认写在 exe 所在目录。每条记录以一行带日期时间的分隔线开始。常见内容：

| 日志中的句子（英文原文） | 含义 |
|---|---|
| `FastMM has detected an error during a FreeMem operation` | 释放时发现问题。后面会说明具体原因，例如块头或块尾被改写（越界写），或该块已经被释放（重复释放）。 |
| `FastMM has detected an error during a GetMem/ReallocMem operation` | 分配或重新分配时发现堆被破坏，通常是之前的越界写或释放后写。 |
| `FastMM has detected an attempt to call a virtual method on a freed object` | 释放后使用：调用了已释放对象的虚方法。随后会抛访问违例。 |
| `The block was previously used for an object of class: TXxx` | 出问题的内存块原来属于哪个类，定位对象生命周期问题的首要线索。 |
| `The allocation number is: N` | 分配序号，可配合调试器复现。 |
| `... the stack trace (return addresses) at the time was:` | 分配、释放或出错时的调用栈。有 map 文件时显示单元名与行号，否则只有地址。 |
| `A memory block has been leaked. The size is: N` | 一个泄漏块；后面给出类名和分配时的调用栈。 |
| `This application has leaked memory.` | 关机时的泄漏汇总。 |

工具包对日志按上表前三类句子统计"错误报告数"，按泄漏句子统计"泄漏报告数"，只用于摘要，请直接阅读日志。按 TEST_COVERAGE_GAP B.5.1 的约定，**只要出现 FastMM 事件日志，工具包就判定为失败（退出码 1）**，即使所有测试都是 PASS。这条规则不能放宽：不要为了让结果通过而删除日志、调整 FastMM 选项或把某个日志当作"已知问题"忽略。

### 日志归属到测试

`--isolate` 模式下，runner 在每个子进程结束后把 exe 旁的日志改名，工具包按文件名归属：

| 文件名 | 含义 |
|---|---|
| `AcpTestSuite.test-<Id>_MemoryManager_EventLog.txt` | 测试 `<Id>` 的子进程写的日志。runner 同时把该测试判为 FAIL，消息中注明日志文件名。 |
| `AcpTestSuite.before-run_MemoryManager_EventLog.txt` | 第一个子进程启动前 exe 旁已有的日志（上一次运行残留或其他来源），不属于本次任何测试。 |
| `AcpTestSuite_MemoryManager_EventLog.txt` | runner 父进程自己写的日志（例如退出时的泄漏报告），或未用 `--isolate` 运行时所有测试共用的日志。 |
| `FakeAgentV2_MemoryManager_EventLog.txt` 等 | 其他程序（FakeAgent 等，若链接了 FastMM4）写的日志。 |

SUMMARY.md 的 FastMM 一节按运行、归属（测试 Id）、程序和文件列出每个日志。

注意：

- 子进程被看门狗超时终止时，FastMM 没有机会在退出时写泄漏报告，所以超时的测试**没有泄漏信息**。该测试本身会因超时判为 FAIL；要查泄漏，先解决超时。
- runner 会在 `--isolate` 子进程结束后检查日志；若同一时刻并行运行了别的 FullDebug 程序（同一个 `bin\`），日志可能被错误归属。验证期间不要在同一输出目录手工运行测试程序。

### 先跑基线

第一次用 FullDebug 验证某个修复分支之前，先在 `test/trustworthy-runner`（或修复分支的基础提交）上用同样参数跑一次 FullDebug，记下哪些测试已经产生日志。这样能区分"修复引入的问题"和"本来就有的问题"。基线结果同样只走私有渠道（见 README"分享结果之前"）。

如果日志里只有地址没有单元名：确认 exe 旁有同名 `.map` 文件，且 DLL 版本与 FastMM4 源码版本匹配；也可以在 Delphi IDE 中加载该 exe，用 Search > Go to Address 手工定位。

## 7. 常见问题

- **编译报找不到 `FastMM4Messages`**：`-FastMM4Dir` 要指向含 `FastMM4.pas` 的目录（仓库根目录），不是子目录。
- **运行时报找不到 `FastMM_FullDebugMode64.dll`**：DLL 位数不对，或杀毒软件删除了复制过去的 DLL。
- **FullDebug 跑完没有任何日志**：可能确实没有问题，也可能 FastMM4 没有链接进程序（看工具包警告），或 `LogErrorsToFile`/`LogMemoryLeakDetailToFile` 没开，或 `RequireDebuggerPresenceForLeakReporting` 仍启用。
- **运行卡住直到超时**：多半是 FastMM 或自带内存管理器弹出了消息框，检查 `NoMessageBoxes`。
