# ACP Windows 本地验证工具包

在装有 Delphi 的 Windows 机器上，用一条命令完成：定位 Delphi → 记录环境 → 编译全部程序 → 运行测试 → 收集报告 → 生成中文摘要。

> 本工具包在没有 Windows、没有 Delphi、没有 PowerShell 的环境中编写，**从未实际运行过**。第一次运行时请留意 `kit.log` 与控制台输出，遇到问题按"常见问题"处理或反馈。

## 一条命令

在仓库根目录打开"命令提示符"或 PowerShell：

```bat
tools\windows\validate.cmd
```

FastMM FullDebugMode（先按 [FASTMM.md](FASTMM.md) 准备 FastMM4）：

```bat
tools\windows\validate.cmd -Configuration FullDebug -FastMM4Dir C:\src\FastMM4
```

`validate.cmd` 调用 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File Invoke-AcpValidation.ps1`，原样传递参数和退出码。想用 PowerShell 7，先 `set ACP_KIT_USE_PWSH=1`，或直接运行：

```powershell
pwsh -NoProfile -File tools\windows\Invoke-AcpValidation.ps1 -Strict
```

## 参数

| 参数 | 默认值 | 说明 |
|---|---|---|
| `-Configuration` | `Debug` | `Debug` 或 `FullDebug`。FullDebug 追加 `-DACP_FASTMM_FULLDEBUG`，需要 `-FastMM4Dir`。 |
| `-Platform` | `Win64` | `Win64`（dcc64）或 `Win32`（dcc32）。 |
| `-Suites` | `default,pending-fix,fs-ntfs` | 逗号分隔，传给 `AcpTestSuite.exe --suite=`。可用：`default`、`pending-fix`、`fs-ntfs`、`stress`、`soak`、`real-agent`、`all`（`all` 不含 `real-agent`）。 |
| `-Strict` | 关 | 给 runner 加 `--strict`：SKIP 与 pending-fix 的 FAIL 也算失败。 |
| `-OutDir` | `<仓库>\validation-out\<yyyyMMdd-HHmmss>` | 输出目录。显式给出的相对路径按当前目录解析。 |
| `-FastMM4Dir` | `%FASTMM4_DIR%` | FastMM4 源码目录（含 `FastMM4.pas`、`FastMM4Options.inc` 和 FullDebugMode DLL）。 |
| `-SkipBuild` | 关 | 不编译，复用 `-OutDir` 中上次的 `bin\`。必须同时给 `-OutDir`。上次的 `results\` 会改名为 `results.prev-<时间>`。 |
| `-IncludeStress` | 关 | 追加 `stress` 集合。 |
| `-IncludeRealAgent` | 关 | 追加 `real-agent` 集合。**会连接真实 Agent，可能产生 API 费用**；运行时会打印警告。不加此开关时，`-Suites` 里写 `real-agent` 会被拒绝。 |
| `-CreateMissingRes` | 关 | `.dpr` 含 `{$R *.res}` 但 `.res` 不存在时（仓库 `.gitignore` 忽略了 `*.res`），先生成一个 32 字节的空资源文件。该文件被 git 忽略，不影响工作区干净检查。 |
| `-TestTimeoutMinutes` | `90` | 整个 `AcpTestSuite.exe` 运行的硬时限，超时后结束整个进程树并判定失败。 |
| `-BuildTimeoutMinutes` | `15` | 每次 dcc 调用的时限。 |

## 工具包做什么

1. **定位 Delphi**：先用环境变量 `BDS`；否则按版本从高到低读 `HKCU` / `HKLM`（含 `WOW6432Node`）的 `SOFTWARE\Embarcadero\BDS\<版本>\RootDir`。要求 `bin\rsvars.bat` 和 `bin\dcc64.exe`（或 `dcc32.exe`）存在。然后执行 `rsvars.bat` 并把它设置的环境变量导入当前进程。
2. **记录环境**到 `environment.json`（见下文"记录了什么"）。
3. **编译**（每个项目单独调用 dcc，`-B` 全量编译）：
   - 先编译 `Tests\FakeAgent.dpr`、`Tests\FakeAgentV2.dpr`（若存在）、`AcpTestSuite.dpr`、`Test12Only.dpr`、`Tests\IdleTimeoutTest.dpr`（若存在）；
   - 再编译 `Tests\` 和仓库根目录下其余所有 `.dpr`（只编译不运行，GUI 程序也一样），用于"全部可编译"检查。
   - 参数：`-U"ACP;Tests;..."` `-I"ACP;Tests;..."`（CONTRACT 第 5 节，后面追加 FastMM4 目录与 `lib\<平台>\debug`、`lib\<平台>\release`）、`-NS` 默认命名空间、`-DDEBUG`、`-$D+ -$L+ -$C+ -$O- -$W+`、`-GD`（详细 map 文件）。exe 输出到 `bin\`（`Tests\` 下的项目输出到 `bin\Tests\`），dcu 输出到 `dcu\`，**不在仓库里留下编译产物**。
4. **运行测试**：把 `FakeAgent*.exe` 同时放在 `bin\` 和 `bin\Tests\`（CONTRACT 第 3 节查找规则），在 `work\` 目录下运行
   `AcpTestSuite.exe --suite=<集合> --isolate --json=results\test-report.json --junit=results\junit.xml [--strict]`。
5. **收集**：runner 的 stdout/stderr、FastMM 事件日志、`bin\` 与 `work\` 下的 `.log/.jsonl/.txt/.json/.xml`（单个不超过 20 MB）复制到 `results\`。
6. **判定并生成** `SUMMARY.md`（中文）和 `run-summary.json`。

### 安全保护

旧版 `AcpTestSuite.dpr`（尚未接入 `Acp.TestFramework`，即源码中没有 `RunRegisteredTests`）会忽略命令行参数，并且其中有测试会启动真实的 `opencode`。工具包检测到这种情况时**只编译、不运行**测试，退出码为 2。

## 输出目录结构

```
validation-out\20261214-101500\
  SUMMARY.md              中文摘要：commit、环境、编译表、测试统计、失败列表、FastMM
  run-summary.json        机器可读的判定结果
  environment.json        环境与编译器版本记录
  build-summary.json      每个项目：ok/fail、耗时、错误/警告/提示数、日志位置
  kit.log                 工具包自己的日志
  build\<项目>.log        每次 dcc 调用的完整输出（含命令行与退出码）
  bin\                    编译出的 exe 与 map；bin\Tests\ 放 FakeAgent 等
  dcu\                    编译中间文件
  work\                   测试运行时的工作目录
  results\
    test-report.json      runner 的 JSON 报告（schema acp-test-report/1）
    junit.xml             runner 的 JUnit 报告
    test-run.json         runner 退出码、耗时、是否超时、实际命令行
    suite-stdout.log      runner 标准输出
    suite-stderr.log      runner 标准错误
    fastmm\               *_MemoryManager_EventLog.txt
    artifacts\            审计日志、转录等
```

## 退出码

| 退出码 | 含义 |
|---|---|
| 0 | 全部项目编译成功，且没有阻断性 FAIL |
| 1 | 有编译失败；或非 `pending-fix` 集合有 FAIL；或出现 FastMM 事件日志；或没有/无法解析测试报告；或 runner 超时、返回 2；或 runner 退出码与它自己的报告矛盾；`-Strict` 时还包括任何 SKIP 和 `pending-fix` 的 FAIL |
| 2 | 工具包自身无法运行：参数错误、找不到 Delphi、`rsvars.bat` 执行失败、FastMM 目录不完整、测试程序未实现 CONTRACT 命令行、内部错误 |

说明：

- `pending-fix` 集合按 CONTRACT 约定"预期失败、不阻断"，在摘要中单独列出。
- `default` 集合里的 SKIP 会作为**工具包警告**单独列出：工具包已经编译了 FakeAgent/FakeAgentV2，正常情况下 default 不该有 SKIP。不加 `-Strict` 时它不改变退出码。
- 工具包会按 CONTRACT 第 2 节从报告推算 runner 应有的退出码，与实际退出码比对，不一致即判失败。这一项用来检验 runner 自身的退出码是否正确。
- 如果参数名拼错，可能由 PowerShell 自己在绑定参数阶段报错，这时退出码可能是 1 而不是 2。

## 记录了什么（environment.json）

Windows 版本与 build、CPU 型号与核数、内存总量、是否开发者模式（`HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock\AllowDevelopmentWithoutDevLicense`）、当前用户能否创建符号链接（实际用 `mklink` 试一次）、是否管理员、仓库卷和输出卷的文件系统、PowerShell 版本、Delphi 版本号与安装目录、dcc 版本行、git commit/分支/工作区是否干净（只记改动项数，不记文件名）、FastMM 配置、编译参数、时间戳。

**不记录**用户名、计算机名、环境变量全文。路径中的用户目录替换为 `%USERPROFILE%`，等于用户名的路径段替换为 `%USERNAME%`。

## 重新收集与合并多次运行

```powershell
# 在 bin\ 里手工重跑过测试后，重新收集并重写 SUMMARY.md
powershell -NoProfile -ExecutionPolicy Bypass -File tools\windows\Collect-AcpResults.ps1 -RunDir validation-out\20261214-101500

# 合并多次运行（例如 Debug 与 FullDebug，或 Win64 与 Win32，或重复运行找不稳定测试）
powershell -NoProfile -ExecutionPolicy Bypass -File tools\windows\Collect-AcpResults.ps1 -RunDir validation-out\A,validation-out\B -MergedOutDir validation-out\merged
```

合并结果 `MERGED_SUMMARY.md` 列出各次运行的统计，以及在不同运行中结果不一致的测试。退出码为各次运行中最差的判定；`-NoCopy` 只重写摘要不重新复制文件；`-Strict` 按严格模式重新判定。

## 常见问题

**找不到 Delphi（退出码 2）**
设置环境变量后重试，例如：
```bat
set "BDS=C:\Program Files (x86)\Embarcadero\Studio\23.0"
tools\windows\validate.cmd
```
需要 `bin\rsvars.bat` 与 `bin\dcc64.exe`。社区版（Community Edition）可能不支持命令行编译，这时 dcc 会报错，所有项目编译失败。

**dcc 报找不到 `System`、`Vcl.Forms` 等单元**
工具包把 `lib\<平台>\release`（以及存在时的 `lib\<平台>\debug`）加入了搜索路径。若你的安装目录结构不同，请查看 `build\*.log` 第一行的完整 dcc 命令并反馈。

**GUI 程序编译失败：找不到 `.res`**
仓库 `.gitignore` 忽略了 `*.res`，干净克隆里没有 `AcpDashboardGUI.res` 等文件。这是仓库现有问题，不是工具包问题。加 `-CreateMissingRes` 可生成空资源文件后继续编译（程序没有图标和版本信息，只用于"可编译"检查）。

**开发者模式与符号链接**
`fs-ntfs` 集合中的部分测试需要创建符号链接。普通用户默认没有这个权限，需要打开"设置 → 系统 → 开发者选项 → 开发人员模式"，或以管理员身份运行。`environment.json` 的 `developer_mode` 与 `symlink_creation_allowed` 会记录实际情况；没有权限时这些测试应当报 SKIP 并写明原因。junction 不需要该权限。仓库所在卷必须是 NTFS（ReFS、FAT32、网络盘上的结果不可比）。

**杀毒软件拦截 FakeAgent**
FakeAgent 是一个新编译的、读写标准输入输出并启动子进程的 exe，可能被 Windows Defender 或其他杀毒软件隔离或拖慢，表现为"找不到 FakeAgent.exe"、启动超时或测试随机失败。可以把输出目录（默认 `validation-out\`）加入排除项后重跑。请只排除这个目录。

**路径含空格或中文**
工具包对传给 dcc 和 runner 的路径都加了引号。但 runner 在 `--isolate` 模式下启动子进程时是否正确加引号，取决于 runner 分支的实现。如果出现"无法启动子进程"一类错误，请用不含空格的 `-OutDir`（例如 `-OutDir C:\acpval\run1`）重试。仓库路径含空格时同理。

**执行策略阻止运行脚本**
`validate.cmd` 已使用 `-ExecutionPolicy Bypass`（只对这一次进程生效，不修改系统设置）。如果是从网上下载的 zip 解压得到的仓库，可能还需要对脚本"解除锁定"（文件属性 → 解除锁定），或者直接用 git 克隆。

**FullDebug 很慢或大量超时**
见 [FASTMM.md](FASTMM.md)。可用 `-TestTimeoutMinutes` 放宽整体时限。

**`results\` 很大**
单个文件超过 20 MB 的产物不会复制，`kit.log` 中有记录；原文件仍在 `work\` 或 `bin\` 中。

## 分享结果之前

结果目录中的审计日志、FakeAgent 转录、stderr、FastMM 日志可能包含本机路径和其他环境信息。工具包只对 `SUMMARY.md`、`environment.json`、`build-summary.json` 和 `kit.log` 中的路径做了替换，**没有对原始日志脱敏**。分享或上传前请先人工检查。涉及安全问题的测试结果不要发到公开 Issue 或 PR。

## 给"授权的本地 Codex"（或其他本地代理）的执行说明

1. 只在所有者授权的这台 Windows 机器上运行，只运行本目录中的脚本：
   `tools\windows\validate.cmd`，以及所有者指定的参数（例如 `-Configuration FullDebug -FastMM4Dir <所有者给出的目录>`）。
2. **不要修改**仓库中的任何代码、脚本、配置或 `.gitignore`；不要 `git commit`、`git push`、切换分支或改写历史。工具包写入的只有 `validation-out\` 下的文件，以及加了 `-CreateMissingRes` 时被 git 忽略的空 `.res` 文件。
3. 不要加 `-IncludeRealAgent`，除非所有者明确要求（可能产生 API 费用）。
4. **不要上传**结果目录或其中任何文件，不要把内容发到网络服务、Issue 或 PR。把 `SUMMARY.md` 的位置和退出码报告给所有者，由所有者决定是否分享。
5. 失败时如实报告：退出码、`SUMMARY.md` 中的失败列表、`kit.log` 末尾。不要为了让结果通过而修改测试、跳过测试或重跑到通过为止；若怀疑测试不稳定，重复运行并用 `Collect-AcpResults.ps1` 合并，把合并结果交给所有者。
6. 不要把未运行的东西说成通过：只有 `SUMMARY.md` 中实际出现的结果才算验证过。

## 文件

| 文件 | 作用 |
|---|---|
| `validate.cmd` | 一行入口 |
| `Invoke-AcpValidation.ps1` | 主脚本：定位、记录、编译、测试、收集、摘要 |
| `Collect-AcpResults.ps1` | 重新收集与合并多次运行 |
| `AcpValidation.psm1` | 两个脚本共用的函数（解析 dcc 输出、读取报告、判定、生成摘要） |
| `FASTMM.md` | FastMM FullDebugMode 配置说明 |
| `selftest\check_kit.py` | 在 Linux 上做的静态自检（见该文件说明；它不运行 PowerShell，也不代表 Windows 上验证过） |
