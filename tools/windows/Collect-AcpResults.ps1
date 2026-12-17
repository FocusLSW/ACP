<#
.SYNOPSIS
    Re-collects results of one validation run and regenerates SUMMARY.md, or
    merges several runs into MERGED_SUMMARY.md.

.DESCRIPTION
    Works with Windows PowerShell 5.1 and PowerShell 7. Never uploads anything.

    One run directory:
        .\Collect-AcpResults.ps1 -RunDir ..\..\validation-out\20261214-101500
      rewrites the path-sanitised copies in results\runs\<run>\ from
      raw\runs\<run>\ (for example after the sanitising rules changed), then
      rewrites SUMMARY.md and run-summary.json. It does not run tests; FastMM
      logs left in bin\ by a manual run are reported, not attributed.

    Several run directories (comma-separated or repeated):
        .\Collect-AcpResults.ps1 -RunDir out\a,out\b -MergedOutDir out\merged
      regenerates each run's summary and writes MERGED_SUMMARY.md and
      merged.json listing tests whose result differs between runs.

    Exit codes: the kit verdict of the run (0 / 1), the worst verdict when
    merging, 2 when this script itself cannot run.

.PARAMETER RunDir
    One or more run output folders produced by Invoke-AcpValidation.ps1.
.PARAMETER MergedOutDir
    Where to write the merged summary (default: <parent of first run>\merged-<timestamp>).
.PARAMETER StrictPending
    Re-evaluate as if -StrictPending had been used. Default: the value
    recorded in results\test-plan.json.
.PARAMETER Strict
    Re-evaluate as if -Strict had been used. Default: the value recorded in
    results\test-plan.json.
.PARAMETER NoCopy
    Do not rewrite the sanitised copies; only rebuild the summaries.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [string[]]$RunDir = @(),
    [string]$MergedOutDir = '',
    [switch]$StrictPending,
    [switch]$Strict,
    [switch]$NoCopy,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$UnknownArguments
)

$ErrorActionPreference = 'Stop'
$exitCode = 2
try {
    Import-Module (Join-Path $PSScriptRoot 'AcpValidation.psm1') -Force -DisableNameChecking
    if ($UnknownArguments -and $UnknownArguments.Count -gt 0) {
        throw (New-Object System.ApplicationException('unknown argument(s): ' + [string]::Join(' ', $UnknownArguments)))
    }
    $dirs = New-Object System.Collections.Generic.List[string]
    foreach ($d in $RunDir) {
        foreach ($part in ($d -split ',')) {
            $t = $part.Trim()
            if (-not $t) { continue }
            $full = Resolve-AcpFullPath $t
            if (-not [System.IO.Directory]::Exists($full)) { throw (New-Object System.ApplicationException('run directory not found: ' + (ConvertTo-AcpSafePath $full))) }
            if (-not [System.IO.File]::Exists((Join-AcpPath $full 'results' 'test-plan.json'))) {
                throw (New-Object System.ApplicationException('not a validation run directory of this kit version (no results\test-plan.json): ' + (ConvertTo-AcpSafePath $full)))
            }
            $dirs.Add($full)
        }
    }
    if ($dirs.Count -eq 0) { throw (New-Object System.ApplicationException('give at least one -RunDir')) }

    $strictPendingOverride = $null
    if ($StrictPending) { $strictPendingOverride = $true }
    $strictOverride = $null
    if ($Strict) { $strictOverride = $true }

    $worst = 0
    foreach ($d in $dirs) {
        if (-not $NoCopy) {
            $plan = Read-AcpJsonFile (Join-AcpPath $d 'results' 'test-plan.json')
            foreach ($pr in @(Get-AcpProp $plan 'runs' @())) {
                $name = [string](Get-AcpProp $pr 'name' '')
                if ($name) { [void](Update-AcpSanitizedRun -RunDir $d -RunName $name) }
            }
        }
        $bin = Join-AcpPath $d 'bin'
        if ([System.IO.Directory]::Exists($bin)) {
            $stray = @([System.IO.Directory]::GetFiles($bin, '*_MemoryManager_EventLog.txt', [System.IO.SearchOption]::AllDirectories))
            if ($stray.Count -gt 0) { Write-Host ('WARN ' + $stray.Count + ' FastMM log(s) in bin\ are not part of any kit run (manual run?) and are not counted') -ForegroundColor Yellow }
        }
        $v = New-AcpRunSummary -RunDir $d -StrictPendingOverride $strictPendingOverride -StrictOverride $strictOverride
        Write-Host ((ConvertTo-AcpSafePath $d) + ' -> SUMMARY.md, verdict ' + $v.ExitCode)
        if ($v.ExitCode -gt $worst) { $worst = $v.ExitCode }
    }

    if ($dirs.Count -gt 1) {
        if (-not $MergedOutDir) {
            $parent = [System.IO.Path]::GetDirectoryName($dirs[0].TrimEnd('\'))
            $MergedOutDir = Join-AcpPath $parent ('merged-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
        }
        $mergedFull = Resolve-AcpFullPath $MergedOutDir
        $m = Merge-AcpRuns -RunDirs $dirs.ToArray() -OutDir $mergedFull
        Write-Host ('merged summary: ' + (ConvertTo-AcpSafePath (Join-AcpPath $mergedFull 'MERGED_SUMMARY.md')))
        if ($m -gt $worst) { $worst = $m }
    }
    Write-Host 'raw\ holds unmodified files with local paths: do not share it. Review results\ before sharing.' -ForegroundColor Yellow
    Write-Host 'raw\ 含本机路径，不要分享；分享 results\ 前请先检查。' -ForegroundColor Yellow
    $exitCode = $worst
} catch [System.ApplicationException] {
    Write-Host ('ERROR ' + $_.Exception.Message) -ForegroundColor Red
    $exitCode = 2
} catch {
    Write-Host ('internal error: ' + $_.Exception.Message) -ForegroundColor Red
    Write-Host $_.ScriptStackTrace
    $exitCode = 2
}
exit $exitCode
