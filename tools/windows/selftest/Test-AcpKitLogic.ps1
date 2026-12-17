<#
.SYNOPSIS
    Self-test of the kit's decision functions in real PowerShell.

.DESCRIPTION
    Runs Get-AcpRunPlan, Get-AcpRunnerArguments, Get-AcpFastMMAttribution,
    ConvertTo-AcpSafeTextWith and Get-AcpVerdict from AcpValidation.psm1 against the cases in
    verdict_cases.json (the same cases that selftest\check_kit.py executes on
    any OS). Invoke-AcpValidation.ps1 runs this script before anything else
    and stops with exit code 2 when a case fails.

    Works with Windows PowerShell 5.1 and PowerShell 7. Touches no files
    except reading verdict_cases.json.

    Output: one line per case, "ok <case>" or "FAIL <case>: <details>".
    Without -Quiet a summary follows and the script exits with 0 (all cases
    passed) or 1.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$Quiet,
    [string]$CasesPath = ''
)

$ErrorActionPreference = 'Stop'
# Reuse the module when the caller (Invoke-AcpValidation.ps1) already imported
# it: re-importing with -Force here would remove its commands from the caller.
if ($null -eq (Get-Command -Name 'Get-AcpVerdict' -ErrorAction SilentlyContinue)) {
    $kitDir = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $kitDir 'AcpValidation.psm1') -Force -DisableNameChecking
}
if (-not $CasesPath) { $CasesPath = Join-Path $PSScriptRoot 'verdict_cases.json' }
$cases = [System.IO.File]::ReadAllText($CasesPath) | ConvertFrom-Json

$script:Lines = New-Object System.Collections.Generic.List[string]
function Add-Result([string]$Name, [string]$Problem) {
    if ($Problem) { $script:Lines.Add('FAIL ' + $Name + ': ' + $Problem) } else { $script:Lines.Add('ok ' + $Name) }
}
function Join-Ids($Items) { return [string]::Join(',', @(@($Items) | ForEach-Object { [string]$_ })) }

function New-CaseRun($R) {
    $tests = New-Object System.Collections.Generic.List[object]
    $pass = 0; $fail = 0; $skip = 0
    foreach ($t in @($R.tests)) {
        $res = [string]$t[2]
        $tests.Add([pscustomobject]@{ Id = [string]$t[0]; Name = ('n' + $t[0]); Suite = [string]$t[1]; Result = $res; Message = '' })
        if ($res -eq 'PASS') { $pass++ } elseif ($res -eq 'FAIL') { $fail++ } else { $skip++ }
    }
    $info = [pscustomobject]@{
        started = [bool](Get-AcpProp $R 'started' $true)
        timed_out = [bool](Get-AcpProp $R 'timed_out' $false)
        runner_exit_code = (Get-AcpProp $R 'runner_exit' $null)
        not_run_reason = (Get-AcpProp $R 'not_run_reason' $null)
    }
    if (Get-AcpProp $R 'report_valid' $true) {
        $report = [pscustomobject]@{ Valid = $true; Problems = @(); Tests = $tests.ToArray(); Pass = $pass; Fail = $fail; Skip = $skip }
    } else {
        $report = [pscustomobject]@{ Valid = $false; Problems = @('test-report.json is not valid JSON'); Tests = @(); Pass = 0; Fail = 0; Skip = 0 }
    }
    $junit = [pscustomobject]@{ Valid = $true; Problem = $null; Tests = $tests.Count; Failures = $fail; Skipped = $skip }
    return [pscustomobject]@{
        Name = [string]$R.name; Suites = @($R.suites); RunnerStrict = [bool]$R.runner_strict
        RunInfo = $info; Report = $report; JUnit = $junit
    }
}

foreach ($c in @($cases.plan_cases)) {
    $problem = ''
    try {
        $got = @(Get-AcpRunPlan -Suites @($c.suites))
        $exp = @($c.expect)
        if ($got.Count -ne $exp.Count) { $problem = 'expected ' + $exp.Count + ' runs, got ' + $got.Count }
        else {
            for ($i = 0; $i -lt $exp.Count; $i++) {
                $g = $got[$i]; $e = $exp[$i]
                if ($g.Name -cne $e.Name -or (Join-Ids $g.Suites) -cne (Join-Ids $e.Suites) -or [bool]$g.RunnerStrict -ne [bool]$e.RunnerStrict) {
                    $problem = 'run ' + $i + ': got ' + $g.Name + ' [' + (Join-Ids $g.Suites) + '] strict=' + $g.RunnerStrict + ', expected ' + $e.Name + ' [' + (Join-Ids $e.Suites) + '] strict=' + $e.RunnerStrict
                    break
                }
            }
        }
    } catch { $problem = 'error: ' + $_.Exception.Message }
    Add-Result ('plan: ' + $c.name) $problem
}

foreach ($c in @($cases.args_cases)) {
    $problem = ''
    try {
        $run = [pscustomobject]@{ Name = $c.run.Name; Suites = @($c.run.Suites); RunnerStrict = [bool]$c.run.RunnerStrict }
        $got = Get-AcpRunnerArguments -Run $run -JsonPath $c.json -JUnitPath $c.junit -DataDir $c.data_dir
        if ($got -cne $c.expect) { $problem = 'got <' + $got + '>, expected <' + $c.expect + '>' }
    } catch { $problem = 'error: ' + $_.Exception.Message }
    Add-Result ('args: ' + $c.name) $problem
}

foreach ($c in @($cases.attribution_cases)) {
    $problem = ''
    try {
        $got = Get-AcpFastMMAttribution -FileName $c.file
        if ($null -eq $c.expect) {
            if ($null -ne $got) { $problem = 'expected no attribution, got ' + $got.Kind }
        } elseif ($null -eq $got) {
            $problem = 'expected ' + $c.expect.Kind + ', got none'
        } elseif ($got.Program -cne $c.expect.Program -or $got.Kind -cne $c.expect.Kind -or $got.TestId -cne $c.expect.TestId) {
            $problem = 'got ' + $got.Program + '/' + $got.Kind + '/' + $got.TestId + ', expected ' + $c.expect.Program + '/' + $c.expect.Kind + '/' + $c.expect.TestId
        }
    } catch { $problem = 'error: ' + $_.Exception.Message }
    Add-Result ('fastmm name: ' + $c.file) $problem
}

foreach ($c in @($cases.sanitize_cases)) {
    $problem = ''
    try {
        $got = ConvertTo-AcpSafeTextWith -Text $c.text -Rules @($c.rules) -UserName $c.user -ComputerName $c.computer
        if ($got -cne $c.expect) { $problem = 'got <' + $got + '>, expected <' + $c.expect + '>' }
    } catch { $problem = 'error: ' + $_.Exception.Message }
    Add-Result ('sanitize: ' + $c.name) $problem
}

foreach ($c in @($cases.verdict_cases)) {
    $problem = ''
    try {
        $runs = New-Object System.Collections.Generic.List[object]
        foreach ($r in @($c.runs)) { if ($null -ne $r) { $runs.Add((New-CaseRun $r)) } }
        $build = [pscustomobject]@{ projects = @([pscustomobject]@{ project = 'X.dpr'; ok = [bool](Get-AcpProp $c 'build_ok' $true) }) }
        $logs = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt [int](Get-AcpProp $c 'fastmm' 0); $i++) { $logs.Add([pscustomobject]@{ File = 'x_MemoryManager_EventLog.txt' }) }
        $v = Get-AcpVerdict -BuildSummary $build -Runs $runs.ToArray() -FastMMLogs $logs.ToArray() -StrictPending ([bool](Get-AcpProp $c 'strict_pending' $false)) -Strict ([bool](Get-AcpProp $c 'strict' $false))
        $e = $c.expect
        $gotBlocking = Join-Ids (@($v.BlockingFailures) | ForEach-Object { $_.Id } | Sort-Object)
        $expBlocking = Join-Ids (@($e.blocking) | Sort-Object)
        $gotCons = Join-Ids (@($v.RunChecks) | ForEach-Object { if ($null -eq $_.Consistent) { 'null' } else { [string]$_.Consistent } })
        $expCons = Join-Ids (@($e.consistent) | ForEach-Object { if ($null -eq $_) { 'null' } else { [string]$_ } })
        if ($v.ExitCode -ne $e.exit) { $problem = 'exit ' + $v.ExitCode + ', expected ' + $e.exit + ' (notes: ' + [string]::Join(' | ', @($v.Notes)) + ')' }
        elseif ($gotBlocking -ne $expBlocking) { $problem = 'blocking [' + $gotBlocking + '], expected [' + $expBlocking + ']' }
        elseif ($gotCons -ne $expCons) { $problem = 'runner exit consistency [' + $gotCons + '], expected [' + $expCons + ']' }
        elseif ($null -ne (Get-AcpProp $e 'pending_passes' $null)) {
            $gp = Join-Ids (@($v.PendingFixPasses) | ForEach-Object { $_.Id })
            $ep = Join-Ids @($e.pending_passes)
            if ($gp -ne $ep) { $problem = 'pending-fix passes [' + $gp + '], expected [' + $ep + ']' }
        }
    } catch { $problem = 'error: ' + $_.Exception.Message }
    Add-Result ('verdict: ' + $c.name) $problem
}

$failed = @($script:Lines | Where-Object { $_.StartsWith('FAIL') }).Count
if ($Quiet) {
    $script:Lines.ToArray()
} else {
    foreach ($l in $script:Lines) { Write-Host $l }
    Write-Host ('' + ($script:Lines.Count - $failed) + ' cases passed, ' + $failed + ' failed')
    if ($failed -gt 0) { exit 1 }
    exit 0
}
