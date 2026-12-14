# 给编排 Agent 的使用经验

> 面向对象:用这套 ACP 客户端(`InteractiveACPClient.exe` / `BatchACPClient.exe`)去驱动
> opencode、编排多 agent 协作任务的**其他 agent**(比如另一个 Claude Code 会话)。
> 不是给人类开发者看的架构文档——那部分见 `README.md`。这里记的是"怎么把这套工具用顺、
> 踩过哪些坑、怎么避开"。
>
> 来源:在 SimpleTax 项目(`D:\jcode\SimpleTax`)的一次长时间多阶段自动化编排(构建者/验证
> 者分离、10+ 轮任务派发)中积累的实战经验。记录时间:2026-08-22。

---

## 1. 优先用 BatchACPClient,不要用 InteractiveACPClient 做自动化

`InteractiveACPClient.exe` 是给人交互用的 REPL(`Readln` 循环),拿来做自动化脚本驱动会踩坑:

- **管道输入耗尽会卡死**:如果你把 prompt 内容通过管道喂给它,但没有在最后加一行
  `/exit`,程序在处理完/超时后会去 `Readln` 下一行——但管道已经关了,它会**永远卡在那里
  等**,CPU 几乎不动,看起来像挂了。
- **超时后紧跟 `/exit` 会误杀**:如果你的管道内容是"prompt + /exit"两行,一旦 prompt
  那次调用超时,程序会立刻处理下一行 `/exit`,把可能还在处理中的 agent 子进程杀掉。

**做法**:一次性任务(每次派发都是"给一个 prompt,等结果,进程退出")一律用
`BatchACPClient.exe`。它是单次调用设计,跑完(不管成功/超时/出错)都会正常退出进程,
不会卡在等待下一行输入的状态。

```
BatchACPClient.exe --prompt-file="<任务说明.txt>" --workdir="<项目目录>" ^
  --perm=FullAccess --timeout=1200000 --heartbeat=10000
```

- `--prompt-file=` 优先级最高,其次 `--prompt=`,最后才是 stdin(读到 EOF)。**推荐用
  `--prompt-file=`**,把任务说明写成一个文件传进去,能避开命令行/管道的引号转义地狱。
- agent 的回复文本只走 **stdout**,所有诊断信息(连接状态、心跳、usage、stop reason)走
  **stderr**。如果你要用脚本捕获 agent 的最终输出,只看 stdout 就行,不用自己再过滤。
- 退出码:`0`=成功、`1`=用法/输入错误、`2`=超时、`3`=协议错误。脚本里可以直接按这个分支处理。
- `--heartbeat=<ms>`(默认 5000,`0` 关闭)会在处理期间往 stderr 定期打一行
  `[heartbeat] Nms elapsed, agent still processing`,方便你判断"还在正常跑"还是"已经卡死"。

如果确实需要多轮交互(同一个 session 连续对话),才用 `InteractiveACPClient.exe`,并且
**每次管道输入一定要以一行 `/exit` 结尾**——不管是不是真的想退出,都要写这一行,防止
EOF 后卡死。

## 2. 别信"超时参数会兜底杀掉挂住的进程"

无论是 `InteractiveACPClient.exe --timeout=`,还是外层编排工具自己的后台任务
`timeout` 参数,都**不能保证**在进程真的卡死时把它杀掉——尤其是**机器休眠**会让所有
计时器暂停,一次休眠可能让原本 9 分钟的超时变成挂起一个多小时都不会触发。

**做法**:长任务派发出去之后,自己定期检查它是否真的在干活,不要光等超时/完成通知:

- 看进程是否存在、CPU 是否在增长:
  ```powershell
  Get-Process -Name "InteractiveACPClient","BatchACPClient","opencode" |
    Select-Object Id,ProcessName,StartTime,CPU,Responding
  ```
- 看审计日志文件是否还在增长(比程序自己的 stdout/stderr 更可靠,尤其是后台管道输出
  没及时 flush 的时候):
  ```powershell
  Get-Item "<workdir>\logs\acp_audit_*.jsonl" | Sort LastWriteTime -Desc |
    Select -First 1 Length,LastWriteTime
  ```
  如果这个文件的大小和时间戳在持续变化,说明真的在干活,不用管;如果长时间(几分钟以上)
  完全不变,大概率是卡死了,直接杀掉重派。

## 3. 任务失败/卡死后清理残留进程,再重新派发

一个会话被杀掉(不管是超时、手动 kill、还是异常退出)之后,理论上 Job Object 应该
连带清理子进程,但实践中偶尔会有 `InteractiveACPClient.exe`/`opencode.exe` 残留成
僵尸进程,不但白占资源,还会:

- 顶占后续 `session/new` 请求,导致看似无关的握手超时(30 秒 `RequestTimeoutMs`)。
- 锁住刚编译出的 `.exe` 文件,导致重新编译报 `Fatal: F2039 Could not create output file`
  (这个错误也可能纯粹是 **OneDrive 同步瞬时锁文件**导致,和进程残留是两个不同成因,
  遇到时先检查有没有残留进程,没有的话等几秒重试编译即可,不用瞎折腾)。

**做法**:每次派发新任务前,先扫一眼有没有该清的残留:

```powershell
Get-Process -Name "InteractiveACPClient","BatchACPClient","opencode" -ErrorAction SilentlyContinue |
  Select-Object Id,ProcessName,StartTime
```

只清理**已经确认完成**(报告文件已写出、你已经读过)的会话对应的进程,不要盲目
`Stop-Process` 所有匹配项——否则可能连你正在等待的那一轮也一起误杀(这是真实踩过的坑:
一次批量清理时时间比对写错,把刚派发不久的任务也一起杀了)。

### 按精确 PID 杀,绝不按进程名杀

清理残留进程时还有一个更隐蔽、也更容易踩的坑:**按进程名(image name)杀会杀死所有
同名进程**,而不是只杀你想清理的那一个。`Stop-Process -Name`、`taskkill /IM`、以及
`autoit_au_process_close` 工具的 `image_name` 参数都是这个行为模式——它们不区分"这个
`BatchACPClient.exe` 是我刚跑完的残骸"还是"那个 `BatchACPClient.exe` 是外层正在跑别的
任务的编排会话",统统杀掉。这在编排多任务时是**常态而非例外**:这台机器上经常并发跑
多个 `BatchACPClient.exe` / `opencode.exe` 实例,按名杀一把清下去,正在跑其它任务的会话
也会被误杀,表现为"莫名其妙的会话中断"。

**做法(硬规则)**:清理残留进程时,一律只用精确 PID:

```powershell
Stop-Process -Id <PID> -Force
```

不要用 `Stop-Process -Name`、`taskkill /IM` 等按名杀的方式——尤其是在可能有多个同名
ACP 进程并发运行的场景下。先 `Get-Process` 拿到目标实例的 PID,确认 StartTime 对得上,
再按 PID 杀,只杀这一个。

> 这条结论不是推测,是经 `INVESTIGATE-jobobject.md` 的实验坐实的:实验 4 用 3 个同名
> 进程模拟并发场景,按名杀(`Stop-Process -Name cmd -Force`)一把下去 3 个全死,包括
> 那个本不相关的"外层"实例。按 PID 杀则只死目标本身。完整实验过程和证据已存档于
> `.agents/reports/INVESTIGATE-jobobject.md`。

#### 怎么精准拿到目标 PID

上面说"按 PID 杀",紧接着的问题就是"那个 PID 从哪来"。按可靠程度从高到低,三种做法:

**1. 起进程时直接拿返回值(最可靠,优先用这个)**

```powershell
$p = Start-Process -FilePath "BatchACPClient.exe" -ArgumentList ... -PassThru
$p.Id   # 精确 PID,系统级别保证,不用事后去猜
```

核心原则:**在创建进程的那一刻就存住 PID,不要等事后再去一堆同名进程里辨认**——这是
从根上避免"按名杀"问题的办法。今天的编排过程里所有非阻塞派工用的都是这个模式。

**2. 事后定位一个不是自己起的进程时,按父子关系过滤(比按名字/启动时间猜可靠)**

```powershell
Get-CimInstance Win32_Process | Where-Object { $_.ParentProcessId -eq <已知父PID> }
```

按真实的操作系统父子关系筛选,不是按"哪个进程启动时间最接近"这种启发式猜测——顺带
提一句:`AcpMonitorDashboard.exe` 里"启发式配对"用的就是启动时间接近这种猜测,它自己的
报告也承认这只是权宜之计、有猜错风险,不应该作为清理进程时的定位手段。

**3. 按命令行内容过滤(如果启动参数里带了独特标识)**

```powershell
Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like "*独特参数*" }
```

比如启动时带了一个这次调用独有的 workdir 路径或 prompt-file 文件名,可以用这个反查。

### Job Object 级联不是元凶(已排除)

在排查上述"会话意外中断"时,曾一度怀疑是 `Acp.Process.pas` 的 Job Object 配置
(`KILL_ON_JOB_CLOSE | BREAKAWAY_OK`)导致"杀掉 Job 中的某个成员进程会级联杀死其它
成员"。这个假设已被实验排除,不用再往这个方向排查:Job Object 的
`KILL_ON_JOB_CLOSE` **只在 Job 句柄被关闭时触发**(即 `BatchACPClient.exe` 自身的
`TAcpProcess.Stop` / 析构函数执行、关闭 `FJobObject` 句柄时),杀掉 Job 里的某个
成员进程**不会**关闭 Job 句柄,因此**不会**级联杀死其它成员。实验 1 重复 3 次杀孙子
进程,父进程每次都存活;实验 2 关闭 Job 句柄则全树死亡——触发方向是单向的。真正的根因
是上面说的"按名杀误杀了外层正在跑的 `BatchACPClient.exe`,外层被杀后其析构关闭 Job
句柄,`KILL_ON_JOB_CLOSE` 才在那一刻把外层的 opencode 和子进程一起收走"——问题出在
按名杀这一步,不在 Job Object 本身。

## 4. 会话被杀不等于工作丢失——文件写入是独立持久化的

如果一次派发因为超时/卡死被你杀掉,**已经写到磁盘的文件改动不会因为进程被杀而回滚**。
所以处理超时的正确姿势不是"整个任务从头再来",而是:

1. 检查已经产出了哪些文件、内容如何(用 `Read`/`Get-Item` 直接看,不要猜)。
2. 重新派发一个"续跑"任务,在 prompt 里明确告诉它:哪些文件已经做好了、不要重做、
   只需要完成剩下的哪几步。
3. 如果任务范围很大,考虑一开始就要求 agent"边做边写文件,不要在心里憋很久才开始动手"
   ——曾经有一次任务因为 agent 把整个响应预算都花在"思考"上、一个工具调用都没发起,
   最后触达输出上限,一个文件都没写出来。明确要求"尽早开始写文件、分段落逐步写"能避免
   这个问题。

## 5. 命令行拼接的引号地狱:优先把 prompt 写成文件

如果编排工具本身是通过 shell(PowerShell/Bash)拼接命令去调用 ACP 客户端的,**不要**
把复杂的多行 prompt 内容直接塞进内联的 here-string 或者 `-Command "..."` 参数里,尤其
不要在里面再嵌一层引号(比如 prompt 内容本身又包含一段"给你抄的命令模板")——很容易
把外层 shell 的解析搞挂,报 `EmptyPipeElement` 或者 "The string is missing the
terminator" 这类错误,而且这类错误往往在**外层脚本**,不会体现在 ACP 客户端的任何日志里,
容易误判成"agent 没反应"。

**做法**:先把 prompt 内容用文件写入工具写成一个纯文本文件,再用
`--prompt-file=<path>`(BatchACPClient)或 `Get-Content -Raw <path> | & exe ...`
(InteractiveACPClient)喂进去,彻底避开嵌套引号的解析问题。

## 6. 多 agent 编排的纪律(不是 ACP 本身的特性,但值得一起记)

- **构建者和验证者必须是不同的 agent 会话**,验证者不要相信构建者报告里的任何结论,
  一切自己独立重新跑一遍(重新编译、重新测试、重新读代码)。
- **验证者发现问题就退回给原构建者返工**,改完由同一个验证者复验,不要中途换人导致
  上下文丢失。
- 如果流程中出现"越界改动"(比如某个任务被允许改 A 文件,结果连 B 文件也改了),
  不要因为"内容看起来没问题"就自动放行——内容合理性和流程合规性是两件事,应该由验证者
  明确裁决并写清理由,形成先例记录下来,而不是不了了之。
- 并行派发多个任务时,确认它们的文件改动范围互不相交,否则会出现"两边都在跑、最后
  谁的自检数字对不上"的困惑(这本身不是 bug,但会让人不必要地紧张——记录清楚"这是
  并行执行时的时间点快照,不代表有问题"能省很多排查功夫)。

## 7. 任务报告统一加 YAML frontmatter(STATUS01 引入的新约定)

历史上工具(`AcpTaskQueueViz.exe`、GUI 的 Task Queue 标签页)靠正则/关键词启发式从
Markdown 正文里"猜"PASS/FAIL/DONE 结论,这套规则出过真实 bug:QUEUE01 自己的构建者
报告因为正文举例提到"结论:PASS"被误判为 `DONE_PASS`(详见
`.agents/reports/VERIFY-QUEUE01.md`)。STATUS01 在判定链最前面加了一层"优先读
frontmatter,读不到/不合法再退回老规则"的前置逻辑,根治这类正文污染误判。

**以后编排者写任务简报时,要求执行者在报告文件最开头加这段 frontmatter**:

```yaml
---
task_id: VERIFY-QUEUE01
role: V
verdict: PASS
retry_of: null
---
# VERIFY-QUEUE01 报告(V2)
...正文...
```

字段约定(执行者按需填,工具解析规则):
- `task_id`:冗余记录,工具**不**用它覆盖/校验文件名推出的 ID——文件名仍是权威来源。
- `role`:`B` 或 `V`。
- `verdict`:`PASS` / `FAIL` / `DONE`(构建者任务用)/ `UNKNOWN`(出现即视为没有
  frontmatter,走老规则)。
- `retry_of`:可选。被返工的原始任务 ID,或 `null`/省略(不是返工)。一旦声明,
  工具直接把本报告归入原任务分组,不再靠文件名后缀(`-rework`/`-v2`/`-retry`...)猜。
  填原始任务的完整 ID,需与对应 task brief 文件名(去扩展名)完全一致,且**大小写敏感**
  ——分组匹配用的是精确字符串比较,写错大小写会导致这份报告变成一个新的孤儿分组,
  而不是归入原任务。

解析优先级(工具行为,执行者不必记,但编排者要知道为啥可靠):
1. 文件第一行恰好是 `---`、且能找到配对的第二个 `---`,才当作 frontmatter;否则整份
   报告按老规则处理。
2. frontmatter 里 `verdict` 在 `PASS/FAIL/DONE` 三者之内 → **直接采信,不再用正文
   交叉验证**(这是改进的核心:结构化字段一旦存在即权威,不要重新引入启发式揣测)。
3. frontmatter 缺失/格式损坏/`verdict` 不合法 → 完整回退到老的 `ExtractConclusion`,
   行为和改动前完全一致。
4. `retry_of` 合法时覆盖 `GroupKeyOf` 的文件名后缀猜测;否则继续用老逻辑。

历史报告**不需要**回填 frontmatter——新机制对旧数据完全兼容,判定结果一个都不变
(STATUS01 已用真实仓库数据做过逐条零回归验证)。新报告加不加 frontmatter 都合法,
  但**强烈建议新报告都加**,尤其正文会引用"结论:FAIL""结论:PASS"这类容易污染启发式
  规则的文字时,frontmatter 是唯一可靠的防误判手段。

> ⚠ **`verdict` 字段采信规则警示**:`verdict` 只要是合法值(PASS/FAIL/DONE)就会被
> **直接采信、不与正文内容做任何交叉校验**。这意味着如果 `verdict` 写错了(比如实际
> 验证失败但写成了 `PASS`),工具会毫无保留地显示错误结论。请在提交报告前自行确认
> `verdict` 填写正确——这是使用这套机制时人为疏忽的唯一风险点。
