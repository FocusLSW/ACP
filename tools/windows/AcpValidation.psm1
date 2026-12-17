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

$script:KitVersion = '1.1.0'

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
# Log names written by the runner under --isolate (Tests/Acp.TestFramework.pas):
#   <program>.test-<Id>_MemoryManager_EventLog.txt   written by the child of test <Id>
#   <program>.before-run_MemoryManager_EventLog.txt  already there before the first child
#   <program>_MemoryManager_EventLog.txt             the runner's own process or another
#                                                    program (for example FakeAgentV2)
$script:FastMMTaggedLogPattern = '(?i)^([^.\\/]+)\.(test-.+|before-run)_MemoryManager_EventLog\.txt$'
$script:FastMMPlainLogPattern  = '(?i)^([^\\/]+?)_MemoryManager_EventLog\.txt$'

$script:KnownSuites = @('default', 'pending-fix', 'fs-ntfs', 'stress', 'soak', 'real-agent', 'all')
# What 'all' expands to (CONTRACT section 2: 'all' never includes real-agent).
$script:AllSuites = @('default', 'pending-fix', 'fs-ntfs', 'stress', 'soak')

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

function Get-AcpSafeTextRules {
    # Literal path prefixes to replace, longest first: the temp folders (usually
    # inside the profile) before the profile itself. Each is matched as written,
    # with doubled backslashes (JSON escaping) and with forward slashes.
    $rules = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($pair in @(@($env:TEMP, '%TEMP%'), @($env:TMP, '%TMP%'), @($env:LOCALAPPDATA, '%LOCALAPPDATA%'), @($env:APPDATA, '%APPDATA%'), @($env:USERPROFILE, '%USERPROFILE%'))) {
        $value = [string]$pair[0]
        if ($value.Length -lt 4) { continue }
        $value = $value.TrimEnd('\')
        if ($seen.ContainsKey($value.ToLowerInvariant())) { continue }
        $seen[$value.ToLowerInvariant()] = $true
        $rules.Add([pscustomobject]@{ Literal = $value; Token = $pair[1] })
    }
    return @($rules.ToArray() | Sort-Object -Property @{ Expression = { $_.Literal.Length }; Descending = $true })
}

function ConvertTo-AcpSafeText {
    # Replaces the temp folders, the user profile directory, user name path
    # segments and the computer name in free text, JSON and XML, so that reports
    # can be shared. Not a full scrubber: base64 or otherwise encoded content is
    # not looked at, and the SUMMARY reminds the owner to review files before
    # sharing them.
    param([string]$Text)
    return (ConvertTo-AcpSafeTextWith -Text $Text -Rules @(Get-AcpSafeTextRules) -UserName $env:USERNAME -ComputerName $env:COMPUTERNAME)
}

function ConvertTo-AcpSafeTextWith {
    # Pure part of ConvertTo-AcpSafeText (see "Pure decision functions" below
    # for the PowerShell subset it is written in). $Rules: objects with Literal
    # (a path without a trailing backslash) and Token, longest Literal first.
    # Each Literal is matched as written, with doubled backslashes (JSON
    # escaping) and with forward slashes.
    param([string]$Text, $Rules, [string]$UserName, [string]$ComputerName)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $result = $Text
    foreach ($rule in @($Rules)) {
        $lit = [string]$rule.Literal
        foreach ($form in @($lit, $lit.Replace('\', '\\'), $lit.Replace('\', '/'))) {
            $result = [regex]::Replace($result, [regex]::Escape($form), [string]$rule.Token, 'IgnoreCase')
        }
    }
    if ($UserName -and $UserName.Length -ge 2) {
        # Only whole path segments: \name\ or /name/ or a trailing \name
        $pattern = '(?<=[\\/])' + [regex]::Escape($UserName) + '(?=[\\/]|$|["''\s<,;])'
        $result = [regex]::Replace($result, $pattern, '%USERNAME%', 'IgnoreCase')
    }
    if ($ComputerName -and $ComputerName.Length -ge 2) {
        $result = [regex]::Replace($result, '\b' + [regex]::Escape($ComputerName) + '\b', '%COMPUTERNAME%', 'IgnoreCase')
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
        [System.Text.Encoding]$Encoding = $null,
        [System.Text.Encoding]$StdErrEncoding = $null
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
    if ($null -eq $StdErrEncoding) { $StdErrEncoding = $Encoding }
    $psi.StandardOutputEncoding = $Encoding
    $psi.StandardErrorEncoding = $StdErrEncoding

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
# Pure decision functions
#
# Get-AcpRunPlan, Get-AcpRunnerArguments, Get-AcpFastMMAttribution,
# Get-AcpVerdict and ConvertTo-AcpSafeTextWith (above) read no files, start
# no processes and look at no environment variables. They are written in a small subset of PowerShell on purpose:
# selftest\check_kit.py executes these very functions with a small interpreter
# on any OS, and selftest\Test-AcpKitLogic.ps1 runs them in real PowerShell
# at the start of every kit run; both use selftest\verdict_cases.json.
# Subset: param blocks; if/elseif/else; foreach; return/continue; =, +=, ++;
# -eq -ne -gt -ge -lt -le -and -or -not -contains -notcontains; +; casts to
# [bool] [int] [string]; @(), @{}, [pscustomobject]@{}; single-quoted
# strings; Get-AcpProp; New-Object System.Collections.Generic.List[...];
# [string]::Join, [string]::IsNullOrEmpty, [regex]::Match/Replace/Escape;
# .Add .Contains .Count .Length .ToArray .Trim .TrimEnd .Replace
# .ToLowerInvariant .StartsWith .Substring.
# ---------------------------------------------------------------------------

function Get-AcpRunPlan {
    # Splits the requested suites into separate runner invocations:
    #   'default'      alone, with --strict (CONTRACT section 3: a SKIP in the
    #                  default suite is a kit or environment error);
    #   'pending-fix'  alone, without --strict (its FAILs are expected);
    #   'other'        every remaining suite, without --strict.
    # 'all' expands to default, pending-fix, fs-ntfs, stress and soak.
    param([string[]]$Suites)
    $expanded = New-Object System.Collections.Generic.List[string]
    foreach ($s in @($Suites)) {
        $n = ([string]$s).Trim().ToLowerInvariant()
        if ($n -eq '') { continue }
        if ($n -eq 'all') {
            foreach ($a in @($script:AllSuites)) {
                if (-not $expanded.Contains($a)) { $expanded.Add($a) }
            }
        } elseif (-not $expanded.Contains($n)) {
            $expanded.Add($n)
        }
    }
    $runs = New-Object System.Collections.Generic.List[object]
    if ($expanded.Contains('default')) {
        $runs.Add([pscustomobject]@{ Name = 'default'; Suites = @('default'); RunnerStrict = $true })
    }
    if ($expanded.Contains('pending-fix')) {
        $runs.Add([pscustomobject]@{ Name = 'pending-fix'; Suites = @('pending-fix'); RunnerStrict = $false })
    }
    $others = New-Object System.Collections.Generic.List[string]
    foreach ($n in $expanded) {
        if ($n -ne 'default' -and $n -ne 'pending-fix') { $others.Add($n) }
    }
    if ($others.Count -gt 0) {
        $runs.Add([pscustomobject]@{ Name = 'other'; Suites = $others.ToArray(); RunnerStrict = $false })
    }
    return $runs.ToArray()
}

function Get-AcpRunnerArguments {
    # Command line of one planned run (CONTRACT section 2). $DataDir is the
    # repository's Tests folder (scenarios\ and fixtures\), passed as
    # --data-dir so that tests find their data whatever folder the program
    # runs from.
    param($Run, [string]$JsonPath, [string]$JUnitPath, [string]$DataDir)
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add('"--suite=' + [string]::Join(',', @(Get-AcpProp $Run 'Suites' @())) + '"')
    $a.Add('--isolate')
    $a.Add('"--json=' + $JsonPath + '"')
    $a.Add('"--junit=' + $JUnitPath + '"')
    if ($DataDir) { $a.Add('"--data-dir=' + $DataDir.TrimEnd('\') + '"') }
    if (Get-AcpProp $Run 'RunnerStrict' $false) { $a.Add('--strict') }
    return [string]::Join(' ', $a.ToArray())
}

function Get-AcpFastMMAttribution {
    # Maps a FastMM event log file name to what wrote it. Kind is 'test' (TestId
    # set), 'before-run' (found before the first child started) or 'process'
    # (the runner's own process or another program). $null for other names.
    param([string]$FileName)
    $m = [regex]::Match($FileName, $script:FastMMTaggedLogPattern)
    if ($m.Success) {
        $tag = $m.Groups[2].Value
        if ($tag.StartsWith('test-')) {
            return [pscustomobject]@{ Program = $m.Groups[1].Value; Kind = 'test'; TestId = $tag.Substring(5) }
        }
        return [pscustomobject]@{ Program = $m.Groups[1].Value; Kind = 'before-run'; TestId = '' }
    }
    $m = [regex]::Match($FileName, $script:FastMMPlainLogPattern)
    if ($m.Success) {
        return [pscustomobject]@{ Program = $m.Groups[1].Value; Kind = 'process'; TestId = '' }
    }
    return $null
}

function Get-AcpVerdict {
    # Combines build results, the runs of the plan and FastMM logs into the kit
    # exit code: 0 = everything built and nothing blocks; 1 otherwise.
    # Blocking:
    #   - a build failure;
    #   - a FAIL in any suite except pending-fix;
    #   - a SKIP in the default suite (always; CONTRACT section 3);
    #   - with $StrictPending: a FAIL or SKIP in pending-fix;
    #   - with $Strict: a SKIP in fs-ntfs, stress, soak or real-agent;
    #   - any FastMM event log;
    #   - a run that did not start, timed out, returned 2, has no valid report,
    #     reports a test of a suite it was not asked for, or whose exit code
    #     contradicts its own report (CONTRACT section 2).
    # Each element of $Runs has Name, Suites, RunnerStrict, RunInfo (the
    # run's test-run.json), Report (Read-AcpTestReport) and JUnit (Read-AcpJUnit).
    param(
        $BuildSummary,
        $Runs,
        $FastMMLogs,
        [bool]$StrictPending = $false,
        [bool]$Strict = $false
    )
    $notes = New-Object System.Collections.Generic.List[string]
    $buildFailures = New-Object System.Collections.Generic.List[object]
    $blocking = New-Object System.Collections.Generic.List[object]
    $pendingFails = New-Object System.Collections.Generic.List[object]
    $pendingSkips = New-Object System.Collections.Generic.List[object]
    $pendingPasses = New-Object System.Collections.Generic.List[object]
    $defaultSkips = New-Object System.Collections.Generic.List[object]
    $otherSkips = New-Object System.Collections.Generic.List[object]
    $runChecks = New-Object System.Collections.Generic.List[object]
    $exit = 0

    if ($null -ne $BuildSummary) {
        foreach ($p in @(Get-AcpProp $BuildSummary 'projects' @())) {
            if (-not (Get-AcpProp $p 'ok' $false)) { $buildFailures.Add($p) }
        }
        if ($buildFailures.Count -gt 0) { $exit = 1 }
    } else {
        $notes.Add('没有 build-summary.json（使用了 -SkipBuild 且目录中没有上次的编译记录）。')
    }

    $runCount = 0
    foreach ($run in @($Runs)) {
        if ($null -eq $run) { continue }
        $runCount++
        $name = [string](Get-AcpProp $run 'Name' '?')
        $suites = @(Get-AcpProp $run 'Suites' @())
        $runnerStrict = [bool](Get-AcpProp $run 'RunnerStrict' $false)
        $info = Get-AcpProp $run 'RunInfo' $null
        $report = Get-AcpProp $run 'Report' $null
        $junit = Get-AcpProp $run 'JUnit' $null
        $runnerExit = $null
        $expected = $null
        $consistent = $null
        $started = $false
        $timedOut = $false

        if ($null -eq $info) {
            $notes.Add('运行 ' + $name + '：没有运行记录（test-run.json），测试没有运行。')
            $exit = 1
        } else {
            $started = [bool](Get-AcpProp $info 'started' $false)
            $timedOut = [bool](Get-AcpProp $info 'timed_out' $false)
            $runnerExit = Get-AcpProp $info 'runner_exit_code' $null
            $reason = Get-AcpProp $info 'not_run_reason' $null
            if ($reason) {
                $notes.Add('运行 ' + $name + '：测试未运行：' + [string]$reason)
                $exit = 1
            }
            if (-not $started) { $exit = 1 }
            if ($timedOut) {
                $notes.Add('运行 ' + $name + '：AcpTestSuite.exe 超过时限被终止。')
                $exit = 1
            }
            if ($runnerExit -eq 2) {
                $notes.Add('运行 ' + $name + '：AcpTestSuite.exe 返回 2（runner 自身错误：参数、找不到测试或测试数据、无法启动子进程）。')
                $exit = 1
            }
        }

        if ($started) {
            if ($null -eq $report -or -not (Get-AcpProp $report 'Valid' $false)) {
                $exit = 1
                if ($null -ne $report) {
                    foreach ($pr in @(Get-AcpProp $report 'Problems' @())) { $notes.Add('运行 ' + $name + '：测试报告问题：' + [string]$pr) }
                } else {
                    $notes.Add('运行 ' + $name + '：没有测试报告。')
                }
            } else {
                foreach ($pr in @(Get-AcpProp $report 'Problems' @())) { $notes.Add('运行 ' + $name + '：测试报告问题：' + [string]$pr) }
                $fails = 0
                $skips = 0
                $nonPendingFails = 0
                foreach ($t in @(Get-AcpProp $report 'Tests' @())) {
                    $suite = [string](Get-AcpProp $t 'Suite' '')
                    $result = [string](Get-AcpProp $t 'Result' '')
                    if ($suites -notcontains $suite) {
                        $notes.Add('运行 ' + $name + '：报告中有不属于本次集合的测试 ' + [string](Get-AcpProp $t 'Id' '?') + '（' + $suite + '）。')
                        $exit = 1
                    }
                    if ($result -eq 'FAIL') {
                        $fails++
                        if ($suite -eq 'pending-fix') {
                            $pendingFails.Add($t)
                        } else {
                            $nonPendingFails++
                            $blocking.Add($t)
                        }
                    } elseif ($result -eq 'SKIP') {
                        $skips++
                        if ($suite -eq 'default') {
                            $defaultSkips.Add($t)
                        } elseif ($suite -eq 'pending-fix') {
                            $pendingSkips.Add($t)
                        } else {
                            $otherSkips.Add($t)
                        }
                    } elseif ($suite -eq 'pending-fix') {
                        $pendingPasses.Add($t)
                    }
                }

                # Cross-check the runner's own exit code (CONTRACT section 2).
                if ($null -ne $runnerExit -and $runnerExit -ne 2 -and -not $timedOut) {
                    if ($runnerStrict) {
                        if (($fails + $skips) -gt 0) { $expected = 1 } else { $expected = 0 }
                    } else {
                        if ($nonPendingFails -gt 0) { $expected = 1 } else { $expected = 0 }
                    }
                    $consistent = ($runnerExit -eq $expected)
                    if (-not $consistent) {
                        $notes.Add('运行 ' + $name + '：runner 退出码 ' + [string]$runnerExit + ' 与其报告推出的应有退出码 ' + [string]$expected + ' 不一致（CONTRACT 第 2 节）。')
                        $exit = 1
                    }
                }

                if ($null -ne $junit) {
                    if (-not (Get-AcpProp $junit 'Valid' $false)) {
                        $notes.Add('运行 ' + $name + '：JUnit：' + [string](Get-AcpProp $junit 'Problem' ''))
                    } elseif ((Get-AcpProp $junit 'Tests' 0) -ne @(Get-AcpProp $report 'Tests' @()).Count -or (Get-AcpProp $junit 'Failures' 0) -ne $fails -or (Get-AcpProp $junit 'Skipped' 0) -ne $skips) {
                        $notes.Add('运行 ' + $name + '：JUnit 计数与 JSON 报告不一致。')
                    }
                }
            }
        }
        $runChecks.Add([pscustomobject]@{ Name = $name; RunnerExitCode = $runnerExit; ExpectedRunnerExitCode = $expected; Consistent = $consistent })
    }
    if ($runCount -eq 0) {
        $notes.Add('没有任何测试运行，因此不能判定测试结果。')
        $exit = 1
    }

    if ($blocking.Count -gt 0) { $exit = 1 }
    if ($defaultSkips.Count -gt 0) { $exit = 1 }
    if ($StrictPending -and ($pendingFails.Count + $pendingSkips.Count) -gt 0) { $exit = 1 }
    if ($Strict -and $otherSkips.Count -gt 0) { $exit = 1 }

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
        PendingFixSkips = $pendingSkips.ToArray()
        PendingFixPasses = $pendingPasses.ToArray()
        DefaultSkips = $defaultSkips.ToArray()
        OtherSkips = $otherSkips.ToArray()
        RunChecks = $runChecks.ToArray()
        FastMMLogCount = $fastmmCount
        StrictPending = $StrictPending
        Strict = $Strict
        Notes = $notes.ToArray()
    }
}

# ---------------------------------------------------------------------------
# Result folders
#
#   raw\runs\<run>\      the runner's own files, unchanged (NOT for sharing)
#   results\runs\<run>\  copies with paths replaced (ConvertTo-AcpSafeText)
# The verdict reads results\ and falls back to raw\ when a copy is missing.
# ---------------------------------------------------------------------------

$script:SanitizedExtensions = @('.json', '.xml', '.log', '.txt')

function Get-AcpRunPaths {
    param([string]$RunDir, [string]$RunName)
    return [pscustomobject]@{
        Raw = Join-AcpPath $RunDir 'raw' 'runs' $RunName
        Results = Join-AcpPath $RunDir 'results' 'runs' $RunName
        Work = Join-AcpPath $RunDir 'work' $RunName
    }
}

function Copy-AcpSanitizedFile {
    # Writes a path-sanitised UTF-8 copy of a text file. Returns $false when the
    # file is not of a sanitised type (the copy is then not made).
    param([string]$Source, [string]$Destination)
    $ext = [System.IO.Path]::GetExtension($Source).ToLowerInvariant()
    if ($script:SanitizedExtensions -notcontains $ext) { return $false }
    $text = [System.IO.File]::ReadAllText($Source, (New-Object System.Text.UTF8Encoding($false)))
    Write-AcpTextFile -Path $Destination -Text (ConvertTo-AcpSafeText -Text $text)
    return $true
}

function Write-AcpRawReadme {
    param([string]$RunDir)
    $path = Join-AcpPath $RunDir 'raw' 'README.txt'
    if ([System.IO.File]::Exists($path)) { return }
    Write-AcpTextFile -Path $path -Text ("raw\ holds the test program's files exactly as written, including local paths" + "`r`n" +
        "(user name, temp folders). Do not share this folder; share results\ after review." + "`r`n" +
        "raw\ 中是测试程序原样写出的文件，含本机路径（用户名、临时目录）。不要分享本目录；分享前请检查 results\。" + "`r`n")
}

function Get-AcpFastMMLogInfo {
    # Lists FastMM event logs in $Directory (recursively) with their attribution.
    param([string]$Directory, [string]$RunName = '')
    $items = New-Object System.Collections.Generic.List[object]
    if (-not [System.IO.Directory]::Exists($Directory)) { return $items.ToArray() }
    foreach ($f in [System.IO.Directory]::GetFiles($Directory, '*.txt', [System.IO.SearchOption]::AllDirectories)) {
        $name = [System.IO.Path]::GetFileName($f)
        if (-not [regex]::IsMatch($name, $script:FastMMLogNamePattern)) { continue }
        $text = ''
        try { $text = [System.IO.File]::ReadAllText($f) } catch { }
        $attr = Get-AcpFastMMAttribution -FileName $name
        $kind = 'process'; $testId = ''; $program = ''
        if ($null -ne $attr) { $kind = $attr.Kind; $testId = $attr.TestId; $program = $attr.Program }
        $items.Add([pscustomobject]@{
            File = $name
            Run = $RunName
            Program = $program
            Kind = $kind
            TestId = $testId
            RelativePath = $f.Substring($Directory.TrimEnd('\').Length).TrimStart('\')
            SizeBytes = (New-Object System.IO.FileInfo($f)).Length
            ErrorReports = [regex]::Matches($text, $script:FastMMErrorPattern).Count
            LeakReports = [regex]::Matches($text, $script:FastMMLeakPattern).Count
        })
    }
    return $items.ToArray()
}

function Copy-AcpRunArtifacts {
    # After one planned run: moves every FastMM event log under $BinDir into
    # raw\runs\<run>\fastmm\ (so that each log belongs to exactly one run),
    # copies small artifacts from work\<run>\ to raw\runs\<run>\artifacts\, and
    # writes sanitised copies of the runner's files, the FastMM logs and the
    # artifacts to results\runs\<run>\. *.jsonl transcripts may carry
    # base64-encoded messages that cannot be sanitised; they stay in raw\ only.
    # Returns a list of notes.
    param([string]$RunDir, [string]$RunName, [string]$BinDir, [int]$MaxFileMB = 20)
    $notes = New-Object System.Collections.Generic.List[string]
    $paths = Get-AcpRunPaths -RunDir $RunDir -RunName $RunName
    New-AcpDirectory $paths.Raw | Out-Null
    New-AcpDirectory $paths.Results | Out-Null
    Write-AcpRawReadme -RunDir $RunDir
    $rawFastmm = Join-AcpPath $paths.Raw 'fastmm'
    $rawArt = Join-AcpPath $paths.Raw 'artifacts'

    if ($BinDir -and [System.IO.Directory]::Exists($BinDir)) {
        foreach ($f in [System.IO.Directory]::GetFiles($BinDir, '*.txt', [System.IO.SearchOption]::AllDirectories)) {
            $name = [System.IO.Path]::GetFileName($f)
            if (-not [regex]::IsMatch($name, $script:FastMMLogNamePattern)) { continue }
            New-AcpDirectory $rawFastmm | Out-Null
            $dest = Join-AcpPath $rawFastmm $name
            if ([System.IO.File]::Exists($dest)) { $dest = Join-AcpPath $rawFastmm ([System.IO.Path]::GetFileNameWithoutExtension($name) + '.' + [Guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt') }
            Move-Item -LiteralPath $f -Destination $dest
        }
    }

    if ([System.IO.Directory]::Exists($paths.Work)) {
        foreach ($f in [System.IO.Directory]::GetFiles($paths.Work, '*', [System.IO.SearchOption]::AllDirectories)) {
            $ext = [System.IO.Path]::GetExtension($f).ToLowerInvariant()
            if (@('.log', '.jsonl', '.txt', '.json', '.xml') -notcontains $ext) { continue }
            $rel = $f.Substring($paths.Work.TrimEnd('\').Length).TrimStart('\')
            $flat = $rel.Replace('\', '_').Replace('/', '_')
            $size = (New-Object System.IO.FileInfo($f)).Length
            if ($size -gt ([int64]$MaxFileMB * 1MB)) {
                $notes.Add('运行 ' + $RunName + '：未复制大文件 ' + $flat + '（' + [Math]::Round($size / 1MB, 1) + ' MB），原文件仍在 work\' + $RunName + '\')
                continue
            }
            New-AcpDirectory $rawArt | Out-Null
            Copy-Item -LiteralPath $f -Destination (Join-AcpPath $rawArt $flat) -Force
        }
    }

    Update-AcpSanitizedRun -RunDir $RunDir -RunName $RunName | Out-Null
    return $notes.ToArray()
}

function Update-AcpSanitizedRun {
    # (Re)writes results\runs\<run>\ from raw\runs\<run>\. test-run.json is
    # written by the kit directly into results\ and is left alone.
    param([string]$RunDir, [string]$RunName)
    $paths = Get-AcpRunPaths -RunDir $RunDir -RunName $RunName
    if (-not [System.IO.Directory]::Exists($paths.Raw)) { return 0 }
    $count = 0
    foreach ($f in [System.IO.Directory]::GetFiles($paths.Raw, '*', [System.IO.SearchOption]::AllDirectories)) {
        $rel = $f.Substring($paths.Raw.TrimEnd('\').Length).TrimStart('\')
        if ($rel -ieq 'test-run.json') { continue }
        if (Copy-AcpSanitizedFile -Source $f -Destination (Join-AcpPath $paths.Results $rel)) { $count++ }
    }
    return $count
}

function Read-AcpRunFile {
    # Path of a run file: the sanitised copy, else the raw file, else ''.
    param([string]$RunDir, [string]$RunName, [string]$FileName)
    $paths = Get-AcpRunPaths -RunDir $RunDir -RunName $RunName
    $p = Join-AcpPath $paths.Results $FileName
    if ([System.IO.File]::Exists($p)) { return $p }
    $p = Join-AcpPath $paths.Raw $FileName
    if ([System.IO.File]::Exists($p)) { return $p }
    return (Join-AcpPath $paths.Results $FileName)
}

function Read-AcpRunState {
    # Everything the verdict needs from one run directory.
    param([string]$RunDir)
    $plan = Read-AcpJsonFile (Join-AcpPath $RunDir 'results' 'test-plan.json')
    $runs = New-Object System.Collections.Generic.List[object]
    $fastmm = New-Object System.Collections.Generic.List[object]
    if ($null -ne $plan) {
        foreach ($pr in @(Get-AcpProp $plan 'runs' @())) {
            $name = [string](Get-AcpProp $pr 'name' '')
            if (-not $name) { continue }
            $paths = Get-AcpRunPaths -RunDir $RunDir -RunName $name
            $runs.Add([pscustomobject]@{
                Name = $name
                Suites = @(Get-AcpProp $pr 'suites' @())
                RunnerStrict = [bool](Get-AcpProp $pr 'runner_strict' $false)
                RunInfo = Read-AcpJsonFile (Join-AcpPath $paths.Results 'test-run.json')
                Report = Read-AcpTestReport -Path (Read-AcpRunFile -RunDir $RunDir -RunName $name -FileName 'test-report.json')
                JUnit = Read-AcpJUnit -Path (Read-AcpRunFile -RunDir $RunDir -RunName $name -FileName 'junit.xml')
            })
            $logDir = Join-AcpPath $paths.Results 'fastmm'
            if (-not [System.IO.Directory]::Exists($logDir)) { $logDir = Join-AcpPath $paths.Raw 'fastmm' }
            foreach ($l in @(Get-AcpFastMMLogInfo -Directory $logDir -RunName $name)) { if ($null -ne $l) { $fastmm.Add($l) } }
        }
    }
    return [pscustomobject]@{ Plan = $plan; Runs = $runs.ToArray(); FastMM = $fastmm.ToArray() }
}

# ---------------------------------------------------------------------------
# SUMMARY.md
# ---------------------------------------------------------------------------

function New-AcpRunSummary {
    # Reads everything in a run directory, writes SUMMARY.md and run-summary.json,
    # and returns the verdict object. Overrides: $null = use test-plan.json.
    param([string]$RunDir, $StrictPendingOverride = $null, $StrictOverride = $null)

    $envInfo = Read-AcpJsonFile (Join-AcpPath $RunDir 'environment.json')
    $build = Read-AcpJsonFile (Join-AcpPath $RunDir 'build-summary.json')
    $state = Read-AcpRunState -RunDir $RunDir
    $plan = $state.Plan

    $strictPending = [bool](Get-AcpProp $plan 'strict_pending' $false)
    $strict = [bool](Get-AcpProp $plan 'strict' $false)
    if ($null -ne $StrictPendingOverride) { $strictPending = [bool]$StrictPendingOverride }
    if ($null -ne $StrictOverride) { $strict = [bool]$StrictOverride }

    $v = Get-AcpVerdict -BuildSummary $build -Runs $state.Runs -FastMMLogs $state.FastMM -StrictPending $strictPending -Strict $strict

    $sb = New-Object System.Text.StringBuilder
    $nl = "`r`n"
    function Add-Line([string]$s) { [void]$sb.Append($s); [void]$sb.Append($nl) }

    Add-Line '# ACP Windows 本地验证摘要'
    Add-Line ''
    $verdictText = '通过（全部编译成功，没有阻断项）'
    if ($v.ExitCode -ne 0) { $verdictText = '未通过（见下文）' }
    Add-Line ('- 工具包退出码：**' + $v.ExitCode + '** — ' + $verdictText)
    Add-Line ('- 生成时间（UTC）：' + [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss'))
    Add-Line ('- 工具包版本：' + $script:KitVersion)
    Add-Line ('- -StrictPending（pending-fix 的 FAIL/SKIP 也阻断）：' + $strictPending)
    Add-Line ('- -Strict（fs-ntfs/stress/soak/real-agent 的 SKIP 也阻断）：' + $strict)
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
        Add-Line '错误/警告/提示数由日志中的 `Error:`/`Fatal:`/`Warning:`/`Hint:` 行计数，仅供参考；成败以 dcc 退出码和 exe 是否生成为准。用途为 `compile-only` 的程序只检查能否编译，不运行。'
        $placeholders = @(@(Get-AcpProp $build 'projects' @()) | Where-Object { Get-AcpProp $_ 'res_placeholder' $false })
        if ($placeholders.Count -gt 0) {
            Add-Line ''
            Add-Line ('以下项目缺少 `.res`（仓库 .gitignore 忽略 *.res），工具包在编译时临时放了一个空资源文件，编译后已删除；生成的 exe 没有图标和版本信息，只用于"可编译"检查：' + [string]::Join('、', @($placeholders | ForEach-Object { '`' + (Get-AcpProp $_ 'project' '') + '`' })))
        }
        Add-Line ''
        foreach ($p in $v.BuildFailures) {
            Add-Line ('### 编译失败：' + (Get-AcpProp $p 'project' ''))
            Add-Line ''
            if (Get-AcpProp $p 'missing_res' $false) { Add-Line '- 缺少 `.res` 文件，且使用了 `-NoResPlaceholder`。去掉该参数重试，见 README。' }
            foreach ($el in @(Get-AcpProp $p 'first_errors' @())) { Add-Line ('    ' + $el) }
            Add-Line ''
        }
    } else {
        Add-Line '没有编译记录。'
        Add-Line ''
    }

    Add-Line '## 测试运行'
    Add-Line ''
    Add-Line '每个集合组单独运行一次 `AcpTestSuite.exe --isolate`：`default` 带 `--strict`；`pending-fix` 与其余集合不带。'
    Add-Line ''
    Add-Line '| 运行 | 集合 | 命令行带 --strict | 退出码 | 按报告应为 | 一致 | 耗时(s) | PASS | FAIL | SKIP |'
    Add-Line '|---|---|---|---|---|---|---|---|---|---|'
    $allTests = New-Object System.Collections.Generic.List[object]
    foreach ($run in $state.Runs) {
        $check = $null
        foreach ($c in @($v.RunChecks)) { if ($c.Name -eq $run.Name) { $check = $c } }
        $info = $run.RunInfo
        $secs = [Math]::Round(([double](Get-AcpProp $info 'duration_ms' 0)) / 1000, 1)
        $rep = $run.Report
        $p = '-'; $f = '-'; $k = '-'
        if ($null -ne $rep -and $rep.Valid) {
            $p = $rep.Pass; $f = $rep.Fail; $k = $rep.Skip
            foreach ($t in $rep.Tests) { $allTests.Add($t) }
        }
        $exitText = [string](Get-AcpProp $info 'runner_exit_code' '-')
        if (Get-AcpProp $info 'timed_out' $false) { $exitText = $exitText + '（超时）' }
        if (Get-AcpProp $info 'not_run_reason' $null) { $exitText = '未运行' }
        Add-Line ('| ' + $run.Name + ' | `' + [string]::Join(',', @($run.Suites)) + '` | ' + $run.RunnerStrict + ' | ' + $exitText + ' | ' + (Get-AcpProp $check 'ExpectedRunnerExitCode' '-') + ' | ' + (Get-AcpProp $check 'Consistent' '-') + ' | ' + $secs + ' | ' + $p + ' | ' + $f + ' | ' + $k + ' |')
    }
    if (@($state.Runs).Count -eq 0) { Add-Line '| （没有运行记录） | | | | | | | | | |' }
    Add-Line ''
    Add-Line '原始报告在 `raw\runs\<运行>\`（含本机路径，不要分享）；`results\runs\<运行>\` 是替换了路径的副本。'
    Add-Line ''

    Add-Line '### 阻断性失败（pending-fix 以外集合的 FAIL）'
    Add-Line ''
    if ($v.BlockingFailures.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.BlockingFailures) { Add-Line ('- `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80) + '（' + $t.Suite + '）：' + (Format-AcpMdCell $t.Message)) }
    Add-Line ''
    Add-Line '### default 集合中的 SKIP（阻断）'
    Add-Line ''
    Add-Line '工具包已编译 FakeAgent/FakeAgentV2 并传入 `--data-dir`，default 集合不应出现 SKIP；出现即说明工具包或环境没有准备好（CONTRACT 第 3 节），判为失败。'
    Add-Line ''
    if ($v.DefaultSkips.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.DefaultSkips) { Add-Line ('- `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80) + '：' + (Format-AcpMdCell $t.Message)) }
    Add-Line ''
    $pendingRule = '预期中，不阻断；加 -StrictPending 时阻断'
    if ($strictPending) { $pendingRule = '本次使用了 -StrictPending，阻断' }
    Add-Line ('### pending-fix 集合的 FAIL 与 SKIP（' + $pendingRule + '）')
    Add-Line ''
    if (($v.PendingFixFailures.Count + $v.PendingFixSkips.Count) -eq 0) { Add-Line '无。' }
    foreach ($t in $v.PendingFixFailures) { Add-Line ('- FAIL `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80) + '：' + (Format-AcpMdCell $t.Message)) }
    foreach ($t in $v.PendingFixSkips) { Add-Line ('- SKIP `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80) + '：' + (Format-AcpMdCell $t.Message)) }
    Add-Line ''
    Add-Line '### 仍在 pending-fix 集合、但已经 PASS 的测试'
    Add-Line ''
    Add-Line '对应修复可能已经合入。请确认后把这些测试移到 default 集合（不改断言），否则它们以后再失败也不会阻断。'
    Add-Line ''
    if ($v.PendingFixPasses.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.PendingFixPasses) { Add-Line ('- `' + $t.Id + '` ' + (Format-AcpMdCell $t.Name 80)) }
    Add-Line ''
    $otherRule = '不阻断；加 -Strict 时阻断'
    if ($strict) { $otherRule = '本次使用了 -Strict，阻断' }
    Add-Line ('### 其他集合的 SKIP（' + $otherRule + '）')
    Add-Line ''
    if ($v.OtherSkips.Count -eq 0) { Add-Line '无。' }
    foreach ($t in $v.OtherSkips) { Add-Line ('- `' + $t.Id + '`（' + $t.Suite + '）：' + (Format-AcpMdCell $t.Message)) }
    Add-Line ''

    Add-Line '## FastMM 报告'
    Add-Line ''
    $mode = Get-AcpProp (Get-AcpProp $envInfo 'fastmm' $null) 'mode' ''
    $logs = @($state.FastMM)
    if ($logs.Count -eq 0) {
        if ($mode -like 'FullDebug*') { Add-Line '未发现 `*_MemoryManager_EventLog.txt`。注意：这既可能表示没有内存错误，也可能表示 FastMM4 没有真正链接进程序（见 environment.json 的 fastmm 部分）。' }
        else { Add-Line '本次不是 FullDebug 构建，未启用 FastMM FullDebugMode；未发现事件日志。' }
    } else {
        Add-Line '| 运行 | 归属 | 程序 | 文件 | 大小(字节) | 错误报告数 | 泄漏报告数 |'
        Add-Line '|---|---|---|---|---|---|---|'
        foreach ($l in $logs) {
            $owner = '测试 `' + $l.TestId + '`'
            if ($l.Kind -eq 'before-run') { $owner = '运行开始前已存在' }
            elseif ($l.Kind -eq 'process') { $owner = '父进程或其他程序' }
            Add-Line ('| ' + $l.Run + ' | ' + $owner + ' | ' + (Format-AcpMdCell $l.Program) + ' | results/runs/' + $l.Run + '/fastmm/' + (Format-AcpMdCell $l.RelativePath) + ' | ' + $l.SizeBytes + ' | ' + $l.ErrorReports + ' | ' + $l.LeakReports + ' |')
        }
        Add-Line ''
        Add-Line '归属按文件名：runner 在 `--isolate` 下把每个子进程写的日志改名为 `<程序>.test-<Id>_MemoryManager_EventLog.txt`，该测试同时判为 FAIL。"父进程或其他程序"表示 runner 自身退出时的报告，或 FakeAgent 等其他程序的日志。计数按日志中的固定英文句子匹配，仅供参考；请直接阅读日志。'
    }
    Add-Line ''

    Add-Line '## 备注'
    Add-Line ''
    if ($v.Notes.Count -eq 0) { Add-Line '无。' }
    foreach ($n in $v.Notes) { Add-Line ('- ' + $n) }
    Add-Line ''
    Add-Line '## 分享前请检查'
    Add-Line ''
    Add-Line '- `raw\` 保存测试程序原样写出的文件，含本机路径，**不要分享**。'
    Add-Line '- `results\` 中的文件替换了用户目录、临时目录、用户名路径段和计算机名，但不是完整的脱敏：base64 等编码内容没有处理（FakeAgent 转录 `*.jsonl` 因此只留在 `raw\`）。分享前请人工检查。'
    Add-Line '- FullDebug 结果（失败栈、FastMM 日志）在相关修复发布之前只通过私有渠道交给仓库所有者，不要贴到公开 Issue 或 PR。'
    Add-Line ''
    Add-Line '本摘要只描述本次在这台机器上的实际运行；未列出的项目没有被验证。'

    Write-AcpTextFile -Path (Join-AcpPath $RunDir 'SUMMARY.md') -Text $sb.ToString()

    $pass = 0; $fail = 0; $skip = 0
    foreach ($t in $allTests) { if ($t.Result -eq 'PASS') { $pass++ } elseif ($t.Result -eq 'FAIL') { $fail++ } else { $skip++ } }
    $summaryObj = [ordered]@{
        schema = 'acp-validation-summary/2'
        kit_version = $script:KitVersion
        generated_utc = [DateTime]::UtcNow.ToString('o')
        exit_code = $v.ExitCode
        strict_pending = $strictPending
        strict = $strict
        commit = (Get-AcpProp $git 'commit' $null)
        configuration = (Get-AcpProp (Get-AcpProp $envInfo 'build' $null) 'configuration' $null)
        platform = (Get-AcpProp (Get-AcpProp $envInfo 'build' $null) 'platform' $null)
        build_failures = @($v.BuildFailures | ForEach-Object { Get-AcpProp $_ 'project' '' })
        tests = [ordered]@{ pass = $pass; fail = $fail; skip = $skip }
        runs = @($v.RunChecks | ForEach-Object { [ordered]@{ name = $_.Name; runner_exit_code = $_.RunnerExitCode; expected_runner_exit_code = $_.ExpectedRunnerExitCode; consistent = $_.Consistent } })
        blocking_failures = @($v.BlockingFailures | ForEach-Object { $_.Id })
        default_skips = @($v.DefaultSkips | ForEach-Object { $_.Id })
        pending_fix_failures = @($v.PendingFixFailures | ForEach-Object { $_.Id })
        pending_fix_skips = @($v.PendingFixSkips | ForEach-Object { $_.Id })
        pending_fix_passes = @($v.PendingFixPasses | ForEach-Object { $_.Id })
        other_skips = @($v.OtherSkips | ForEach-Object { $_.Id })
        fastmm_logs = @($logs | ForEach-Object { [ordered]@{ run = $_.Run; kind = $_.Kind; test_id = $_.TestId; program = $_.Program; file = $_.File } })
        notes = $v.Notes
    }
    Write-AcpJsonFile -Path (Join-AcpPath $RunDir 'run-summary.json') -Object $summaryObj
    return $v
}

# ---------------------------------------------------------------------------
# Merging several kit output folders (e.g. Debug + FullDebug, Win64 + Win32,
# or repeated runs to spot flaky tests).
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
        $state = Read-AcpRunState -RunDir $rd
        $map = @{}
        $valid = $true
        foreach ($r in $state.Runs) {
            if ($null -eq $r.Report -or -not $r.Report.Valid) { $valid = $false; continue }
            foreach ($t in $r.Report.Tests) {
                $map[$t.Id] = $t.Result
                if (-not $allIds.Contains($t.Id)) { $allIds.Add($t.Id) }
            }
        }
        $code = Get-AcpProp $summary 'exit_code' 2
        if ($code -gt $worst) { $worst = $code }
        $runs.Add([pscustomobject]@{ Label = $label; Summary = $summary; Results = $map; ReportValid = $valid })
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
        schema = 'acp-validation-merged/2'
        generated_utc = [DateTime]::UtcNow.ToString('o')
        exit_code = $worst
        runs = @($runs | ForEach-Object { [ordered]@{ label = $_.Label; summary = $_.Summary; report_valid = $_.ReportValid } })
        inconsistent_tests = $unstable.ToArray()
    }
    Write-AcpJsonFile -Path (Join-AcpPath $OutDir 'merged.json') -Object $merged
    return $worst
}

Export-ModuleMember -Function *-Acp*
