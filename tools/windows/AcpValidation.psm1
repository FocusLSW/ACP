# AcpValidation.psm1 - shared helpers for the ACP Windows validation kit.
#
# Used by Invoke-AcpValidation.ps1 and Collect-AcpResults.ps1.
# Must stay compatible with Windows PowerShell 5.1 and PowerShell 7:
#   no '??', no '?.', no ternary operator, no pipeline chain operators,
#   no ConvertFrom-Json -AsHashtable, Join-Path with two arguments only.
#
# This file is saved as UTF-8 with BOM so that Windows PowerShell 5.1 reads the
# Chinese text used in SUMMARY.md correctly.

Set-StrictMode -Off

$script:KitVersion = '1.0.0'

# ---------------------------------------------------------------------------
# Patterns. Kept as plain single-quoted strings so that the Linux self-check
# (selftest/check_kit.py) can extract and exercise the very same text.
# dcc prints diagnostics as:
#   C:\path\Unit.pas(123) Error: E2003 Undeclared identifier: 'X'
#   Fatal: F1026 File not found: 'Foo.res'
#   Unit.pas(10) Warning: W1036 Variable 'X' might not have been initialized
#   Unit.pas(11) Hint: H2077 Value assigned to 'X' never used
# ---------------------------------------------------------------------------
$script:DccErrorPattern   = '(?im)^(?:\s*\[dcc(?:32|64) (?:Error|Fatal)\]|(?:.*\(\d+(?:,\d+)?\)\s*)?(?:Error|Fatal)\s*:)'
$script:DccWarningPattern = '(?im)^(?:\s*\[dcc(?:32|64) Warning\]|(?:.*\(\d+(?:,\d+)?\)\s*)?Warning\s*:)'
$script:DccHintPattern    = '(?im)^(?:\s*\[dcc(?:32|64) Hint\]|(?:.*\(\d+(?:,\d+)?\)\s*)?Hint\s*:)'
$script:DccVersionPattern = '(?i)compiler version\s+[\d.]+'
$script:FastMMErrorPattern = '(?i)FastMM has detected an (?:error|attempt)'
$script:FastMMLeakPattern  = '(?i)A memory block has been leaked|This application has leaked memory|unexpected memory leak'
$script:FastMMLogNamePattern = '(?i)_MemoryManager_EventLog\.txt$'

$script:KnownSuites = @('default', 'pending-fix', 'fs-ntfs', 'stress', 'soak', 'real-agent', 'all')

function Get-AcpKitVersion { return $script:KitVersion }
function Get-AcpKnownSuites { return $script:KnownSuites }

# ---------------------------------------------------------------------------
# Small utilities
# ---------------------------------------------------------------------------

function Get-AcpProp {
    # Returns a property of a PSCustomObject / hashtable or $Default when absent.
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

function New-AcpDirectory {
    param([string]$Path)
    [void][System.IO.Directory]::CreateDirectory($Path)
    return $Path
}

function Join-AcpPath {
    # Literal path join (no wildcard handling); accepts any number of parts.
    param([string]$Base)
    $result = $Base
    foreach ($part in $args) {
        $result = [System.IO.Path]::Combine($result, [string]$part)
    }
    return $result
}

function Resolve-AcpFullPath {
    # [IO.Path]::GetFullPath resolves relative paths against the process current
    # directory, which can differ from PowerShell's location; use the latter.
    param([string]$Path)
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    $base = (Get-Location -PSProvider FileSystem).ProviderPath
    return [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($base, $Path))
}

function Write-AcpTextFile {
    # UTF-8 without BOM, so that Python/jq/CI tools read JSON without trouble.
    param([string]$Path, [string]$Text)
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if ($dir) { [void][System.IO.Directory]::CreateDirectory($dir) }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
}

function Write-AcpJsonFile {
    param([string]$Path, $Object)
    Write-AcpTextFile -Path $Path -Text ($Object | ConvertTo-Json -Depth 12)
}

function Read-AcpJsonFile {
    # Returns $null when the file is missing or not valid JSON.
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($Path)   # detects a BOM if present
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        return ($text | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Get-AcpOemEncoding {
    try {
        $cp = [System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage
        return [System.Text.Encoding]::GetEncoding($cp)
    } catch {
        try { return [Console]::OutputEncoding } catch { return [System.Text.Encoding]::Default }
    }
}

function ConvertTo-AcpSafeText {
    # Replaces the user profile directory, user name path segments and the computer
    # name in free text, so that reports can be shared. Not a full scrubber: the
    # SUMMARY reminds the owner to review result files before sharing them.
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $result = $Text
    $profileDir = $env:USERPROFILE
    if ($profileDir) {
        $result = [regex]::Replace($result, [regex]::Escape($profileDir.TrimEnd('\')), '%USERPROFILE%', 'IgnoreCase')
        $alt = $profileDir.TrimEnd('\').Replace('\', '/')
        $result = [regex]::Replace($result, [regex]::Escape($alt), '%USERPROFILE%', 'IgnoreCase')
    }
    $user = $env:USERNAME
    if ($user -and $user.Length -ge 2) {
        # Only whole path segments: \name\ or /name/ or a trailing \name
        $pattern = '(?<=[\\/])' + [regex]::Escape($user) + '(?=[\\/]|$|["''\s])'
        $result = [regex]::Replace($result, $pattern, '%USERNAME%', 'IgnoreCase')
    }
    $computer = $env:COMPUTERNAME
    if ($computer -and $computer.Length -ge 2) {
        $result = [regex]::Replace($result, '\b' + [regex]::Escape($computer) + '\b', '%COMPUTERNAME%', 'IgnoreCase')
    }
    return $result
}

function ConvertTo-AcpSafePath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    return (ConvertTo-AcpSafeText -Text $Path)
}

function Format-AcpMdCell {
    param([string]$Text, [int]$Max = 200)
    if ($null -eq $Text) { return '' }
    $t = ($Text -replace '\r?\n', ' ').Replace('|', '\|')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) + '...' }
    return $t
}

# ---------------------------------------------------------------------------
# Process execution
# ---------------------------------------------------------------------------

function Stop-AcpProcessTree {
    param([int]$ProcessId)
    try {
        $children = @(Get-CimInstance -ClassName Win32_Process -Filter ("ParentProcessId=" + $ProcessId) -ErrorAction SilentlyContinue)
        foreach ($c in $children) { Stop-AcpProcessTree -ProcessId ([int]$c.ProcessId) }
    } catch { }
    try { Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue } catch { }
}

function Invoke-AcpProcess {
    # Runs a program with redirected stdout/stderr (read asynchronously, so a
    # chatty child cannot deadlock us), closed stdin and a timeout. Never throws
    # for a non-zero exit code. Returns a PSCustomObject.
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Arguments = '',
        [string]$WorkingDirectory = '',
        [int]$TimeoutSeconds = 600,
        [System.Text.Encoding]$Encoding = $null
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    if ($null -eq $Encoding) { $Encoding = Get-AcpOemEncoding }
    $psi.StandardOutputEncoding = $Encoding
    $psi.StandardErrorEncoding = $Encoding

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        [void]$proc.Start()
    } catch {
        return [pscustomobject]@{
            Started = $false; ExitCode = $null; TimedOut = $false; DurationMs = 0
            StdOut = ''; StdErr = ''; StartError = $_.Exception.Message
        }
    }
    try { $proc.StandardInput.Close() } catch { }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $timedOut = $false
    $timeoutMs = [int][Math]::Min([int64]$TimeoutSeconds * 1000, [int64][int]::MaxValue)
    if (-not $proc.WaitForExit($timeoutMs)) {
        $timedOut = $true
        Stop-AcpProcessTree -ProcessId $proc.Id
        [void]$proc.WaitForExit(30000)
    }
    $stdout = ''
    $stderr = ''
    if ($outTask.Wait(30000)) { $stdout = $outTask.Result } else { $stdout = '[kit] stdout pipe still open 30 s after exit (a child process may hold it)' }
    if ($errTask.Wait(30000)) { $stderr = $errTask.Result } else { $stderr = '[kit] stderr pipe still open 30 s after exit (a child process may hold it)' }
    $sw.Stop()
    $exitCode = $null
    if ($proc.HasExited) { $exitCode = $proc.ExitCode }
    $proc.Dispose()
    return [pscustomobject]@{
        Started = $true; ExitCode = $exitCode; TimedOut = $timedOut
        DurationMs = [int64]$sw.ElapsedMilliseconds
        StdOut = $stdout; StdErr = $stderr; StartError = $null
    }
}

# ---------------------------------------------------------------------------
# dcc output parsing
# ---------------------------------------------------------------------------

function Get-AcpDccDiagnostics {
    param([string]$Text)
    if ($null -eq $Text) { $Text = '' }
    $errs  = [regex]::Matches($Text, $script:DccErrorPattern)
    $warns = [regex]::Matches($Text, $script:DccWarningPattern)
    $hints = [regex]::Matches($Text, $script:DccHintPattern)
    $errorLines = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($Text -split '\r?\n')) {
        if ($errorLines.Count -ge 20) { break }
        if ([regex]::IsMatch($line, $script:DccErrorPattern)) {
            $errorLines.Add((ConvertTo-AcpSafeText -Text $line.Trim()))
        }
    }
    return [pscustomobject]@{
        Errors = $errs.Count
        Warnings = $warns.Count
        Hints = $hints.Count
        ErrorLines = $errorLines.ToArray()
    }
}

function Get-AcpDccVersionLine {
    param([string]$Text)
    if ($null -eq $Text) { return $null }
    foreach ($line in ($Text -split '\r?\n')) {
        if ([regex]::IsMatch($line, $script:DccVersionPattern)) { return $line.Trim() }
    }
    foreach ($line in ($Text -split '\r?\n')) {
        if ($line.Trim()) { return $line.Trim() }
    }
    return $null
}

# ---------------------------------------------------------------------------
# Test report parsing (CONTRACT section 2)
# ---------------------------------------------------------------------------

function Read-AcpTestReport {
    param([string]$Path)
    $problems = New-Object System.Collections.Generic.List[string]
    $tests = New-Object System.Collections.Generic.List[object]
    $obj = Read-AcpJsonFile -Path $Path
    if ($null -eq $obj) {
        if ([System.IO.File]::Exists($Path)) { $problems.Add('test-report.json is not valid JSON') }
        else { $problems.Add('test-report.json was not produced') }
        return [pscustomobject]@{ Valid = $false; Problems = $problems.ToArray(); Tests = @(); Pass = 0; Fail = 0; Skip = 0; Summary = $null }
    }
    $schema = [string](Get-AcpProp $obj 'schema' '')
    if ($schema -ne 'acp-test-report/1') { $problems.Add("unexpected schema '" + $schema + "' (expected acp-test-report/1)") }
    $rawTests = Get-AcpProp $obj 'tests' $null
    if ($null -eq $rawTests) { $problems.Add('report has no "tests" array'); $rawTests = @() }
    $pass = 0; $fail = 0; $skip = 0
    foreach ($t in @($rawTests)) {
        $result = ([string](Get-AcpProp $t 'result' '')).ToUpperInvariant()
        if ($result -ne 'PASS' -and $result -ne 'FAIL' -and $result -ne 'SKIP') {
            $problems.Add("test '" + (Get-AcpProp $t 'id' '?') + "' has invalid result '" + $result + "'; counted as FAIL")
            $result = 'FAIL'
        }
        if ($result -eq 'PASS') { $pass++ } elseif ($result -eq 'FAIL') { $fail++ } else { $skip++ }
        $tests.Add([pscustomobject]@{
            Id = [string](Get-AcpProp $t 'id' '')
            Name = [string](Get-AcpProp $t 'name' '')
            Suite = ([string](Get-AcpProp $t 'suite' '')).ToLowerInvariant()
            Result = $result
            DurationMs = Get-AcpProp $t 'duration_ms' $null
            Assertions = Get-AcpProp $t 'assertions' $null
            Message = ConvertTo-AcpSafeText -Text ([string](Get-AcpProp $t 'message' ''))
        })
    }
    $summary = Get-AcpProp $obj 'summary' $null
    if ($null -ne $summary) {
        $sp = [int](Get-AcpProp $summary 'pass' -1)
        $sf = [int](Get-AcpProp $summary 'fail' -1)
        $ss = [int](Get-AcpProp $summary 'skip' -1)
        if ($sp -ne $pass -or $sf -ne $fail -or $ss -ne $skip) {
            $problems.Add(("summary counts (pass={0}, fail={1}, skip={2}) differ from the tests array (pass={3}, fail={4}, skip={5})" -f $sp, $sf, $ss, $pass, $fail, $skip))
        }
    } else {
        $problems.Add('report has no "summary" object')
    }
    return [pscustomobject]@{
        Valid = $true; Problems = $problems.ToArray(); Tests = $tests.ToArray()
        Pass = $pass; Fail = $fail; Skip = $skip; Summary = $summary
    }
}

function Read-AcpJUnit {
    param([string]$Path)
    if (-not [System.IO.File]::Exists($Path)) {
        return [pscustomobject]@{ Valid = $false; Problem = 'junit.xml was not produced'; Tests = 0; Failures = 0; Skipped = 0 }
    }
    try {
        $xml = New-Object System.Xml.XmlDocument
        $xml.XmlResolver = $null
        $xml.Load($Path)
    } catch {
        return [pscustomobject]@{ Valid = $false; Problem = 'junit.xml is not well-formed XML'; Tests = 0; Failures = 0; Skipped = 0 }
    }
    $cases = $xml.SelectNodes('//testcase')
    $tests = 0; $failures = 0; $skipped = 0
    foreach ($c in $cases) {
        $tests++
        if ($c.SelectSingleNode('failure') -or $c.SelectSingleNode('error')) { $failures++ }
        elseif ($c.SelectSingleNode('skipped')) { $skipped++ }
    }
    return [pscustomobject]@{ Valid = $true; Problem = $null; Tests = $tests; Failures = $failures; Skipped = $skipped }
}

# ---------------------------------------------------------------------------
# FastMM event logs
# ---------------------------------------------------------------------------

function Get-AcpFastMMLogInfo {
    param([string]$Directory)
    $items = New-Object System.Collections.Generic.List[object]
    if (-not [System.IO.Directory]::Exists($Directory)) { return $items.ToArray() }
    foreach ($f in [System.IO.Directory]::GetFiles($Directory, '*.txt', [System.IO.SearchOption]::AllDirectories)) {
        if (-not [regex]::IsMatch($f, $script:FastMMLogNamePattern)) { continue }
        $text = ''
        try { $text = [System.IO.File]::ReadAllText($f) } catch { }
        $items.Add([pscustomobject]@{
            File = [System.IO.Path]::GetFileName($f)
            RelativePath = $f.Substring($Directory.TrimEnd('\').Length).TrimStart('\')
            SizeBytes = (New-Object System.IO.FileInfo($f)).Length
            ErrorReports = [regex]::Matches($text, $script:FastMMErrorPattern).Count
            LeakReports = [regex]::Matches($text, $script:FastMMLeakPattern).Count
        })
    }
    return $items.ToArray()
}

function Copy-AcpRunArtifacts {
    # Collects FastMM event logs and small text artifacts (audit logs, transcripts,
    # stderr captures) from bin\ and work\ into results\. Returns a list of notes.
    param([string]$RunDir, [int]$MaxFileMB = 20)
    $notes = New-Object System.Collections.Generic.List[string]
    $results = New-AcpDirectory (Join-AcpPath $RunDir 'results')
    $fastmmDir = New-AcpDirectory (Join-AcpPath $results 'fastmm')
    $artDir = New-AcpDirectory (Join-AcpPath $results 'artifacts')
    foreach ($srcName in @('bin', 'work')) {
        $src = Join-AcpPath $RunDir $srcName
        if (-not [System.IO.Directory]::Exists($src)) { continue }
        foreach ($f in [System.IO.Directory]::GetFiles($src, '*', [System.IO.SearchOption]::AllDirectories)) {
            $name = [System.IO.Path]::GetFileName($f)
            $ext = [System.IO.Path]::GetExtension($f).ToLowerInvariant()
            $rel = $f.Substring($src.TrimEnd('\').Length).TrimStart('\')
            $flat = ($srcName + '_' + $rel).Replace('\', '_').Replace('/', '_')
            if ([regex]::IsMatch($name, $script:FastMMLogNamePattern)) {
                Copy-Item -LiteralPath $f -Destination (Join-AcpPath $fastmmDir $flat) -Force
                continue
            }
            if (@('.log', '.jsonl', '.txt', '.json', '.xml') -notcontains $ext) { continue }
            $size = (New-Object System.IO.FileInfo($f)).Length
            if ($size -gt ([int64]$MaxFileMB * 1MB)) {
                $notes.Add("skipped large artifact " + $flat + " (" + [Math]::Round($size / 1MB, 1) + " MB)")
                continue
            }
            Copy-Item -LiteralPath $f -Destination (Join-AcpPath $artDir $flat) -Force
        }
    }
    return $notes.ToArray()
}

# ---------------------------------------------------------------------------
# Verdict
# ---------------------------------------------------------------------------

function Get-AcpVerdict {
    # Combines build results, the test report, the runner's exit code and FastMM
    # logs into the kit exit code: 0 = everything built and no FAIL; 1 = a build
    # failure, a blocking FAIL, a FastMM report, a missing/invalid report or a
    # runner exit code that contradicts its own report.
    param(
        $BuildSummary,
        $Report,
        $JUnit,
        $RunInfo,
        $FastMMLogs,
        [bool]$Strict = $false
    )
    $notes = New-Object System.Collections.Generic.List[string]
    $buildFailures = New-Object System.Collections.Generic.List[object]
    $blocking = New-Object System.Collections.Generic.List[object]
    $pendingFails = New-Object System.Collections.Generic.List[object]
    $pendingPasses = New-Object System.Collections.Generic.List[object]
    $defaultSkips = New-Object System.Collections.Generic.List[object]
    $otherSkips = New-Object System.Collections.Generic.List[object]
    $exit = 0
    $expectedRunnerExit = $null
    $runnerExit = $null
    $consistent = $null

    if ($null -ne $BuildSummary) {
        foreach ($p in @(Get-AcpProp $BuildSummary 'projects' @())) {
            if (-not (Get-AcpProp $p 'ok' $false)) { $buildFailures.Add($p) }
        }
        if ($buildFailures.Count -gt 0) { $exit = 1 }
    } else {
        $notes.Add('没有 build-summary.json（使用了 -SkipBuild 且目录中没有上次的编译记录）。')
    }

    $testsRan = $false
    if ($null -eq $RunInfo) {
        $notes.Add('测试没有运行，因此不能判定测试结果。')
        $exit = 1
    } else {
        $testsRan = [bool](Get-AcpProp $RunInfo 'started' $false)
        $runnerExit = Get-AcpProp $RunInfo 'runner_exit_code' $null
        $skippedReason = Get-AcpProp $RunInfo 'not_run_reason' $null
        if ($skippedReason) { $notes.Add('测试未运行：' + $skippedReason); $exit = 1 }
        if (Get-AcpProp $RunInfo 'timed_out' $false) {
            $notes.Add('AcpTestSuite.exe 超过整体时限被终止。')
            $exit = 1
        }
        if ($runnerExit -eq 2) {
            $notes.Add('AcpTestSuite.exe 返回 2（runner 自身错误：参数、找不到测试或无法启动子进程）。')
            $exit = 1
        }
    }

    if ($testsRan) {
        if ($null -eq $Report -or -not $Report.Valid) {
            $exit = 1
            if ($null -ne $Report) { foreach ($pr in $Report.Problems) { $notes.Add('测试报告问题：' + $pr) } }
            else { $notes.Add('没有测试报告。') }
        } else {
            foreach ($pr in $Report.Problems) { $notes.Add('测试报告问题：' + $pr) }
            foreach ($t in $Report.Tests) {
                if ($t.Result -eq 'FAIL') {
                    if ($t.Suite -eq 'pending-fix') { $pendingFails.Add($t) } else { $blocking.Add($t) }
                } elseif ($t.Result -eq 'SKIP') {
                    if ($t.Suite -eq 'default') { $defaultSkips.Add($t) } else { $otherSkips.Add($t) }
                } elseif ($t.Suite -eq 'pending-fix') {
                    $pendingPasses.Add($t)
                }
            }
            if ($blocking.Count -gt 0) { $exit = 1 }
            if ($Strict -and ($pendingFails.Count -gt 0 -or $defaultSkips.Count -gt 0 -or $otherSkips.Count -gt 0)) { $exit = 1 }

            # Cross-check the runner's own exit code against CONTRACT section 2.
            if ($null -ne $runnerExit -and $runnerExit -ne 2 -and -not (Get-AcpProp $RunInfo 'timed_out' $false)) {
                if ($Strict) {
                    if (($Report.Fail + $Report.Skip) -gt 0) { $expectedRunnerExit = 1 } else { $expectedRunnerExit = 0 }
                } else {
                    if ($blocking.Count -gt 0) { $expectedRunnerExit = 1 } else { $expectedRunnerExit = 0 }
                }
                $consistent = ($runnerExit -eq $expectedRunnerExit)
                if (-not $consistent) {
                    $notes.Add(("runner 退出码 {0} 与其报告推出的应有退出码 {1} 不一致（CONTRACT 第 2 节）。" -f $runnerExit, $expectedRunnerExit))
                    $exit = 1
                }
            }

            if ($null -ne $JUnit) {
                if (-not $JUnit.Valid) {
                    $notes.Add('JUnit：' + $JUnit.Problem)
                } elseif ($JUnit.Tests -ne $Report.Tests.Count -or $JUnit.Failures -ne $Report.Fail -or $JUnit.Skipped -ne $Report.Skip) {
                    $notes.Add(("JUnit 计数（tests={0}, failures={1}, skipped={2}）与 JSON 报告（tests={3}, fail={4}, skip={5}）不一致。" -f $JUnit.Tests, $JUnit.Failures, $JUnit.Skipped, $Report.Tests.Count, $Report.Fail, $Report.Skip))
                }
            }
        }
    }

    $fastmmCount = 0
    foreach ($l in @($FastMMLogs)) { if ($null -ne $l) { $fastmmCount++ } }
    if ($fastmmCount -gt 0) {
        $notes.Add('发现 FastMM 事件日志：按 TEST_COVERAGE_GAP B.5.1，FastMM 报告计为失败。')
        $exit = 1
    }

    return [pscustomobject]@{
        ExitCode = $exit
        BuildFailures = $buildFailures.ToArray()
        BlockingFailures = $blocking.ToArray()
        PendingFixFailures = $pendingFails.ToArray()
        PendingFixPasses = $pendingPasses.ToArray()
        DefaultSkips = $defaultSkips.ToArray()
        OtherSkips = $otherSkips.ToArray()
        RunnerExitCode = $runnerExit
        ExpectedRunnerExitCode = $expectedRunnerExit
        RunnerExitConsistent = $consistent
        FastMMLogCount = $fastmmCount
        Notes = $notes.ToArray()
    }
}

# ---------------------------------------------------------------------------
# SUMMARY.md
# ---------------------------------------------------------------------------

function New-AcpRunSummary {
    # Reads everything in a run directory, writes SUMMARY.md and run-summary.json,
    # and returns the verdict object. $StrictOverride: $null = use test-run.json.
    param([string]$RunDir, $StrictOverride = $null)

    $envInfo = Read-AcpJsonFile (Join-AcpPath $RunDir 'environment.json')
    $build = Read-AcpJsonFile (Join-AcpPath $RunDir 'build-summary.json')
    $runInfo = Read-AcpJsonFile (Join-AcpPath $RunDir 'results' 'test-run.json')
    $report = Read-AcpTestReport -Path (Join-AcpPath $RunDir 'results' 'test-report.json')
    $junit = Read-AcpJUnit -Path (Join-AcpPath $RunDir 'results' 'junit.xml')
    $fastmm = Get-AcpFastMMLogInfo -Directory (Join-AcpPath $RunDir 'results' 'fastmm')

    $strict = $false
    if ($null -ne $StrictOverride) { $strict = [bool]$StrictOverride }
    elseif ($null -ne $runInfo) { $strict = [bool](Get-AcpProp $runInfo 'strict' $false) }

    $v = Get-AcpVerdict -BuildSummary $build -Report $report -JUnit $junit -RunInfo $runInfo -FastMMLogs $fastmm -Strict $strict

    $sb = New-Object System.Text.StringBuilder
    $nl = "`r`n"
    function Add-Line([string]$s) { [void]$sb.Append($s); [void]$sb.Append($nl) }

    Add-Line '# ACP Windows 本地验证摘要'
    Add-Line ''
    $verdictText = '通过（全部编译成功，没有阻断性 FAIL）'
    if ($v.ExitCode -ne 0) { $verdictText = '未通过（见下文）' }
    Add-Line ('- 工具包退出码：**' + $v.ExitCode + '** — ' + $verdictText)
    Add-Line ('- 生成时间（UTC）：' + [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss'))
    Add-Line ('- 工具包版本：' + $script:KitVersion)
    Add-Line ('- 严格模式（-Strict）：' + $strict)
    Add-Line ''

    Add-Line '## 版本'
    Add-Line ''
    $git = Get-AcpProp $envInfo 'git' $null
    if ($null -ne $git -and (Get-AcpProp $git 'available' $false)) {
        Add-Line ('- commit：`' + (Get-AcpProp $git 'commit' '?') + '`')
        Add-Line ('- 分支：`' + (Get-AcpProp $git 'branch' '?') + '`')
        $clean = Get-AcpProp $git 'clean' $null
        $cleanText = '未知'
        if ($clean -eq $true) { $cleanText = '是' } elseif ($clean -eq $false) { $cleanText = ('否（' + (Get-AcpProp $git 'changed_entries' '?') + ' 项改动，未列出文件名）') }
        Add-Line ('- 工作区干净：' + $cleanText)
    } else {
        Add-Line '- 未取得 git 信息（git 不可用或不在仓库中）。'
    }
    Add-Line ''

    Add-Line '## 环境'
    Add-Line ''
    if ($null -ne $envInfo) {
        $os = Get-AcpProp $envInfo 'os' $null
        $cpu = Get-AcpProp $envInfo 'cpu' $null
        $ps = Get-AcpProp $envInfo 'powershell' $null
        $delphi = Get-AcpProp $envInfo 'delphi' $null
        $fs = Get-AcpProp $envInfo 'filesystems' $null
        $fm = Get-AcpProp $envInfo 'fastmm' $null
        $bld = Get-AcpProp $envInfo 'build' $null
        Add-Line ('- Windows：' + (Get-AcpProp $os 'caption' '?') + '，版本 ' + (Get-AcpProp $os 'version' '?') + '，build ' + (Get-AcpProp $os 'build' '?') + '.' + (Get-AcpProp $os 'ubr' '?') + '（' + (Get-AcpProp $os 'display_version' '') + '）')
        Add-Line ('- CPU：' + (Get-AcpProp $cpu 'name' '?') + '，' + (Get-AcpProp $cpu 'cores' '?') + ' 核 / ' + (Get-AcpProp $cpu 'logical_processors' '?') + ' 线程')
        Add-Line ('- PowerShell：' + (Get-AcpProp $ps 'version' '?') + '（' + (Get-AcpProp $ps 'edition' '?') + '）')
        Add-Line ('- Delphi：' + (Get-AcpProp $delphi 'product_key' '?') + '，' + (Get-AcpProp $delphi 'dcc_version_line' '?') + '，来源 ' + (Get-AcpProp $delphi 'source' '?'))
        Add-Line ('- 配置 / 平台：' + (Get-AcpProp $bld 'configuration' '?') + ' / ' + (Get-AcpProp $bld 'platform' '?'))
        Add-Line ('- 开发者模式：' + (Get-AcpProp $envInfo 'developer_mode' '?') + '；可创建符号链接：' + (Get-AcpProp $envInfo 'symlink_creation_allowed' '?') + '；管理员权限：' + (Get-AcpProp $envInfo 'is_elevated' '?'))
        Add-Line ('- 文件系统：仓库卷 ' + (Get-AcpProp $fs 'repo_volume' '?') + '，输出卷 ' + (Get-AcpProp $fs 'out_volume' '?'))
        Add-Line ('- FastMM：' + (Get-AcpProp $fm 'mode' '?'))
        foreach ($w in @(Get-AcpProp $fm 'warnings' @())) { Add-Line ('  - 注意：' + $w) }
    } else {
        Add-Line '- 没有 environment.json。'
    }
    Add-Line ''

    Add-Line '## 编译结果'
    Add-Line ''
    if ($null -ne $build) {
        if (Get-AcpProp $build 'reused_from_previous_run' $false) { Add-Line '（本次使用了 -SkipBuild，下表是该目录中上次的编译记录。）'; Add-Line '' }
        Add-Line '| 项目 | 用途 | 结果 | 耗时(s) | 错误 | 警告 | 提示 | 日志 |'
        Add-Line '|---|---|---|---|---|---|---|---|'
        foreach ($p in @(Get-AcpProp $build 'projects' @())) {
            $res = 'OK'
            if (-not (Get-AcpProp $p 'ok' $false)) { $res = '**FAIL**' }
            if (Get-AcpProp $p 'timed_out' $false) { $res = '**超时**' }
            $secs = [Math]::Round(([double](Get-AcpProp $p 'duration_ms' 0)) / 1000, 1)
            Add-Line ('| ' + (Format-AcpMdCell (Get-AcpProp $p 'project' '')) + ' | ' + (Get-AcpProp $p 'role' '') + ' | ' + $res + ' | ' + $secs + ' | ' + (Get-AcpProp $p 'errors' '') + ' | ' + (Get-AcpProp $p 'warnings' '') + ' | ' + (Get-AcpProp $p 'hints' '') + ' | ' + (Get-AcpProp $p 'log' '') + ' |')
        }
        Add-Line ''
        Add-Line '错误/警告/提示数由日志中的 `Error:`/`Fatal:`/`Warning:`/`Hint:` 行计数，仅供参考；成败以 dcc 退出码和 exe 是否生成为准。'
        Add-Line ''
        foreach ($p in $v.BuildFailures) {
            Add-Line ('### 编译失败：' + (Get-AcpProp $p 'project' ''))
            Add-Line ''
            if (Get-AcpProp $p 'missing_res' $false) { Add-Line '- 缺少 `.res` 文件（仓库 .gitignore 忽略了 *.res）。可加 `-CreateMissingRes` 生成空资源文件后重试，见 README。' }
            foreach ($el in @(Get-AcpProp $p 'first_errors' @())) { Add-Line ('    ' + $el) }
            Add-Line ''
        }
    } else {
        Add-Line '没有编译记录。'
        Add-Line ''
    }

    Add-Line '## 测试结果'
    Add-Line ''
    if ($null -ne $runInfo) {
        Add-Line ('- 测试集合：`' + (Get-AcpProp $runInfo 'suites' '') + '`')
        Add-Line ('- AcpTestSuite.exe 退出码：' + $v.RunnerExitCode + '；按报告应为：' + $v.ExpectedRunnerExitCode + '；一致：' + $v.RunnerExitConsistent)
        Add-Line ('- 整体耗时：' + [Math]::Round(([double](Get-AcpProp $runInfo 'duration_ms' 0)) / 1000, 1) + ' s')
    }
    if ($report.Valid) {
        Add-Line ('- 合计：PASS **' + $report.Pass + '**，FAIL **' + $report.Fail + '**，SKIP **' + $report.Skip + '**')
        Add-Line ''
        Add-Line '| 集合 | PASS | FAIL | SKIP |'
        Add-Line '|---|---|---|---|'
        $bySuite = @{}
        foreach ($t in $report.Tests) {
            if (-not $bySuite.ContainsKey($t.Suite)) { $bySuite[$t.Suite] = @{ PASS = 0; FAIL = 0; SKIP = 0 } }
            $bySuite[$t.Suite][$t.Result]++
        }
        foreach ($k in ($bySuite.Keys | Sort-Object)) {
            Add-Line ('| ' + $k + ' | ' + $bySuite[$k]['PASS'] + ' | ' + $bySuite[$k]['FAIL'] + ' | ' + $bySuite[$k]['SKIP'] + ' |')
        }
    } else {
        Add-Line '- 没有可用的测试报告。'
    }
    Add-Line ''

    Add-Line '### 阻断性失败（非 pending-fix 集合的 FAIL）'
    Add-Line ''
    if ($v.BlockingFailures.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.BlockingFailures) { Add-Line ('- `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80) + '（' + $t.Suite + '）：' + (Format-AcpMdCell $t.Message)) }
    Add-Line ''
    Add-Line '### pending-fix 集合的 FAIL（预期中，不阻断；-Strict 时阻断）'
    Add-Line ''
    if ($v.PendingFixFailures.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.PendingFixFailures) { Add-Line ('- `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80) + '：' + (Format-AcpMdCell $t.Message)) }
    if ($v.PendingFixPasses.Count -gt 0) {
        Add-Line ''
        Add-Line 'pending-fix 中已经 PASS 的测试（对应修复可能已生效，需移入 default）：'
        foreach ($t in $v.PendingFixPasses) { Add-Line ('- `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80)) }
    }
    Add-Line ''
    Add-Line '### 工具包警告：default 集合中的 SKIP'
    Add-Line ''
    Add-Line '工具包会先编译 FakeAgent/FakeAgentV2，default 集合不应出现 SKIP；出现即说明工具包或环境没有准备好。'
    Add-Line ''
    if ($v.DefaultSkips.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.DefaultSkips) { Add-Line ('- `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80) + '：' + (Format-AcpMdCell $t.Message)) }
    Add-Line ''
    Add-Line '### 其他 SKIP'
    Add-Line ''
    if ($v.OtherSkips.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.OtherSkips) { Add-Line ('- `' + $t.Id + '`（' + $t.Suite + '）：' + (Format-AcpMdCell $t.Message)) }
    Add-Line ''

    Add-Line '## FastMM 报告'
    Add-Line ''
    $mode = Get-AcpProp (Get-AcpProp $envInfo 'fastmm' $null) 'mode' ''
    if ($fastmm.Count -eq 0) {
        if ($mode -like 'FullDebug*') { Add-Line '未发现 `*_MemoryManager_EventLog.txt`。注意：这既可能表示没有内存错误，也可能表示 FastMM4 没有真正链接进程序（见 environment.json 的 fastmm 部分）。' }
        else { Add-Line '本次不是 FullDebug 构建，未启用 FastMM FullDebugMode；未发现事件日志。' }
    } else {
        Add-Line '| 文件 | 大小(字节) | 错误报告数 | 泄漏报告数 |'
        Add-Line '|---|---|---|---|'
        foreach ($l in $fastmm) { Add-Line ('| results/fastmm/' + (Format-AcpMdCell $l.RelativePath) + ' | ' + $l.SizeBytes + ' | ' + $l.ErrorReports + ' | ' + $l.LeakReports + ' |') }
        Add-Line ''
        Add-Line '计数按日志中的固定英文句子匹配，仅供参考；请直接阅读日志。--isolate 模式下多个子进程写同一个日志文件时，需要按时间戳与调用栈归属到具体测试。'
    }
    Add-Line ''

    Add-Line '## 备注'
    Add-Line ''
    if ($v.Notes.Count -eq 0) { Add-Line '无。' }
    foreach ($n in $v.Notes) { Add-Line ('- ' + $n) }
    Add-Line ''
    Add-Line '## 分享前请检查'
    Add-Line ''
    Add-Line '结果目录中的审计日志、FakeAgent 转录、stderr 和 FastMM 日志可能包含本机路径或其他环境信息。工具包只对摘要和 environment.json 做了路径替换（用户目录 → %USERPROFILE%），没有对原始日志做脱敏。分享或上传前请先人工检查。'
    Add-Line ''
    Add-Line '本摘要只描述本次在这台机器上的实际运行；未列出的项目没有被验证。'

    Write-AcpTextFile -Path (Join-AcpPath $RunDir 'SUMMARY.md') -Text $sb.ToString()

    $summaryObj = [ordered]@{
        schema = 'acp-validation-summary/1'
        kit_version = $script:KitVersion
        generated_utc = [DateTime]::UtcNow.ToString('o')
        exit_code = $v.ExitCode
        strict = $strict
        commit = (Get-AcpProp $git 'commit' $null)
        configuration = (Get-AcpProp (Get-AcpProp $envInfo 'build' $null) 'configuration' $null)
        platform = (Get-AcpProp (Get-AcpProp $envInfo 'build' $null) 'platform' $null)
        build_failures = @($v.BuildFailures | ForEach-Object { Get-AcpProp $_ 'project' '' })
        tests = [ordered]@{ pass = $report.Pass; fail = $report.Fail; skip = $report.Skip; report_valid = $report.Valid }
        blocking_failures = @($v.BlockingFailures | ForEach-Object { $_.Id })
        pending_fix_failures = @($v.PendingFixFailures | ForEach-Object { $_.Id })
        default_skips = @($v.DefaultSkips | ForEach-Object { $_.Id })
        runner_exit_code = $v.RunnerExitCode
        expected_runner_exit_code = $v.ExpectedRunnerExitCode
        runner_exit_consistent = $v.RunnerExitConsistent
        fastmm_logs = $v.FastMMLogCount
        notes = $v.Notes
    }
    Write-AcpJsonFile -Path (Join-AcpPath $RunDir 'run-summary.json') -Object $summaryObj
    return $v
}

# ---------------------------------------------------------------------------
# Merging several runs (e.g. Debug + FullDebug, Win64 + Win32, or repeated runs
# to spot flaky tests).
# ---------------------------------------------------------------------------

function Merge-AcpRuns {
    param([string[]]$RunDirs, [string]$OutDir)
    New-AcpDirectory $OutDir | Out-Null
    $runs = New-Object System.Collections.Generic.List[object]
    $allIds = New-Object System.Collections.Generic.List[string]
    $worst = 0
    foreach ($rd in $RunDirs) {
        $label = [System.IO.Path]::GetFileName($rd.TrimEnd('\'))
        $summary = Read-AcpJsonFile (Join-AcpPath $rd 'run-summary.json')
        $report = Read-AcpTestReport -Path (Join-AcpPath $rd 'results' 'test-report.json')
        $map = @{}
        foreach ($t in $report.Tests) {
            $map[$t.Id] = $t.Result
            if (-not $allIds.Contains($t.Id)) { $allIds.Add($t.Id) }
        }
        $code = Get-AcpProp $summary 'exit_code' 2
        if ($code -gt $worst) { $worst = $code }
        $runs.Add([pscustomobject]@{ Label = $label; Summary = $summary; Results = $map; ReportValid = $report.Valid })
    }

    $sb = New-Object System.Text.StringBuilder
    $nl = "`r`n"
    function Add-MLine([string]$s) { [void]$sb.Append($s); [void]$sb.Append($nl) }
    Add-MLine '# ACP Windows 验证：多次运行合并摘要'
    Add-MLine ''
    Add-MLine '| 运行 | commit | 配置 | 平台 | 退出码 | PASS | FAIL | SKIP |'
    Add-MLine '|---|---|---|---|---|---|---|---|'
    foreach ($r in $runs) {
        $s = $r.Summary
        $tests = Get-AcpProp $s 'tests' $null
        $commit = [string](Get-AcpProp $s 'commit' '')
        if ($commit.Length -gt 10) { $commit = $commit.Substring(0, 10) }
        Add-MLine ('| ' + $r.Label + ' | ' + $commit + ' | ' + (Get-AcpProp $s 'configuration' '?') + ' | ' + (Get-AcpProp $s 'platform' '?') + ' | ' + (Get-AcpProp $s 'exit_code' '?') + ' | ' + (Get-AcpProp $tests 'pass' '?') + ' | ' + (Get-AcpProp $tests 'fail' '?') + ' | ' + (Get-AcpProp $tests 'skip' '?') + ' |')
    }
    Add-MLine ''
    Add-MLine '## 各次结果不一致的测试（可能不稳定，或与配置/平台有关）'
    Add-MLine ''
    $header = '| 测试 |'
    $sep = '|---|'
    foreach ($r in $runs) { $header += ' ' + $r.Label + ' |'; $sep += '---|' }
    $rows = New-Object System.Collections.Generic.List[string]
    $unstable = New-Object System.Collections.Generic.List[string]
    foreach ($id in ($allIds | Sort-Object)) {
        $seen = @{}
        $line = '| `' + $id + '` |'
        foreach ($r in $runs) {
            $val = '-'
            if ($r.Results.ContainsKey($id)) { $val = $r.Results[$id]; $seen[$val] = $true }
            $line += ' ' + $val + ' |'
        }
        if ($seen.Count -gt 1) { $rows.Add($line); $unstable.Add($id) }
    }
    if ($rows.Count -eq 0) { Add-MLine '无。' } else { Add-MLine $header; Add-MLine $sep; foreach ($l in $rows) { Add-MLine $l } }
    Add-MLine ''
    Add-MLine ('合并退出码（各次运行中最差的）：' + $worst)
    Write-AcpTextFile -Path (Join-AcpPath $OutDir 'MERGED_SUMMARY.md') -Text $sb.ToString()

    $merged = [ordered]@{
        schema = 'acp-validation-merged/1'
        generated_utc = [DateTime]::UtcNow.ToString('o')
        exit_code = $worst
        runs = @($runs | ForEach-Object { [ordered]@{ label = $_.Label; summary = $_.Summary; report_valid = $_.ReportValid } })
        inconsistent_tests = $unstable.ToArray()
    }
    Write-AcpJsonFile -Path (Join-AcpPath $OutDir 'merged.json') -Object $merged
    return $worst
}

Export-ModuleMember -Function *-Acp*
