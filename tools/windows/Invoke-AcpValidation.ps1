<#
.SYNOPSIS
    One-command local validation for the Delphi ACP client on Windows:
    locate Delphi, record the environment, compile every program, run the test
    suite, collect reports and write SUMMARY.md.

.DESCRIPTION
    Works with Windows PowerShell 5.1 and PowerShell 7. Run it on the owner's
    Windows machine (or by an authorised local agent). It never uploads anything.

    The tests run in separate AcpTestSuite.exe invocations (Get-AcpRunPlan):
    the default suite with --strict, the pending-fix suite without it, and all
    other requested suites together without it. Every invocation gets
    --isolate and --data-dir=<repo>\Tests.

    Exit codes:
      0  every project compiled and nothing blocks
      1  a compile failure, a FAIL outside pending-fix, a SKIP in the default
         suite, a FastMM report, a missing or invalid test report, a runner
         exit code that contradicts its report; with -StrictPending also a
         pending-fix FAIL or SKIP; with -Strict also a SKIP in the other suites
      2  the kit itself could not run (bad parameter, Delphi not found, the test
         program does not implement the CONTRACT command line, the kit's own
         self-test failed, internal error)

.PARAMETER Configuration
    Debug (default) or FullDebug (FastMM4 FullDebugMode; needs -FastMM4Dir).
.PARAMETER Platform
    Win64 (default) or Win32.
.PARAMETER Suites
    Comma-separated suite names. Default: default,pending-fix,fs-ntfs.
    'all' = default,pending-fix,fs-ntfs,stress,soak.
.PARAMETER StrictPending
    A FAIL or SKIP in the pending-fix suite also blocks (exit code 1).
.PARAMETER Strict
    A SKIP in fs-ntfs, stress, soak or real-agent also blocks. (A SKIP in the
    default suite always blocks; pending-fix is controlled by -StrictPending.)
.PARAMETER OutDir
    Output folder. Default: <repo>\validation-out\<yyyyMMdd-HHmmss>
.PARAMETER FastMM4Dir
    Folder with FastMM4.pas, FastMM4Options.inc and the FullDebugMode DLL.
    Falls back to $env:FASTMM4_DIR. Required for -Configuration FullDebug.
.PARAMETER SkipBuild
    Do not compile; reuse OutDir\bin from an earlier run (give -OutDir).
.PARAMETER IncludeStress
    Add the 'stress' suite.
.PARAMETER IncludeRealAgent
    Add the 'real-agent' suite. Talks to a real agent and may cost API money.
.PARAMETER NoResPlaceholder
    By default, when a .dpr uses {$R *.res} and the .res is missing (the
    repository ignores *.res), the kit writes an empty 32-byte resource file
    next to it for the compile and deletes it afterwards. With this switch the
    kit does not, and such projects fail to compile.
.PARAMETER SkipKitSelfTest
    Do not run selftest\Test-AcpKitLogic.ps1 before starting.
.PARAMETER TestTimeoutMinutes
    Hard limit for each AcpTestSuite.exe invocation (default 90).
.PARAMETER BuildTimeoutMinutes
    Hard limit per dcc invocation (default 15).
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Configuration = 'Debug',
    [string]$Platform = 'Win64',
    [string]$Suites = 'default,pending-fix,fs-ntfs',
    [switch]$StrictPending,
    [switch]$Strict,
    [string]$OutDir = '',
    [string]$FastMM4Dir = '',
    [switch]$SkipBuild,
    [switch]$IncludeStress,
    [switch]$IncludeRealAgent,
    [switch]$NoResPlaceholder,
    [switch]$SkipKitSelfTest,
    [string]$TestTimeoutMinutes = '90',
    [string]$BuildTimeoutMinutes = '15',
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$UnknownArguments
)

$ErrorActionPreference = 'Stop'

# Problems that make the kit itself unable to run are thrown as
# System.ApplicationException (exit code 2). No PowerShell classes are used so
# that the script parses the same way on Windows PowerShell 5.1 and 7.

$script:LogFile = $null

function Write-Kit {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $Level + ' ' + $Message
    $color = 'Gray'
    if ($Level -eq 'WARN') { $color = 'Yellow' } elseif ($Level -eq 'ERROR') { $color = 'Red' } elseif ($Level -eq 'OK') { $color = 'Green' }
    Write-Host $line -ForegroundColor $color
    if ($script:LogFile) {
        try { [System.IO.File]::AppendAllText($script:LogFile, (ConvertTo-AcpSafeText -Text $line) + "`r`n", (New-Object System.Text.UTF8Encoding($false))) } catch { }
    }
}

function Fail-Kit {
    param([string]$Message)
    throw (New-Object System.ApplicationException($Message))
}

function ConvertTo-PositiveInt {
    param([string]$Text, [string]$Name)
    $n = 0
    if (-not [int]::TryParse($Text, [ref]$n) -or $n -le 0) { Fail-Kit ("-" + $Name + " must be a positive integer, got '" + $Text + "'") }
    return $n
}

# ---------------------------------------------------------------------------
# Delphi discovery
# ---------------------------------------------------------------------------

function Find-Delphi {
    param([string]$DccName)
    $candidates = New-Object System.Collections.Generic.List[object]
    if ($env:BDS) {
        $candidates.Add([pscustomobject]@{ Root = $env:BDS; Source = 'env:BDS'; Key = ''; Order = [version]'9999.0' })
    }
    foreach ($regRoot in @('HKCU:\SOFTWARE\Embarcadero\BDS', 'HKLM:\SOFTWARE\WOW6432Node\Embarcadero\BDS', 'HKLM:\SOFTWARE\Embarcadero\BDS')) {
        if (-not (Test-Path -LiteralPath $regRoot)) { continue }
        foreach ($k in @(Get-ChildItem -LiteralPath $regRoot -ErrorAction SilentlyContinue)) {
            if ($k.PSChildName -notmatch '^\d+\.\d+$') { continue }
            $root = $null
            try { $root = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction Stop).RootDir } catch { $root = $null }
            if ($root) {
                $candidates.Add([pscustomobject]@{ Root = $root; Source = ('registry ' + ($regRoot -replace '^HK(LM|CU):\\', 'HK$1\')); Key = $k.PSChildName; Order = [version]$k.PSChildName })
            }
        }
    }
    $sorted = @($candidates | Sort-Object -Property Order -Descending)
    foreach ($c in $sorted) {
        $root = $c.Root.TrimEnd('\')
        $rsvars = Join-AcpPath $root 'bin' 'rsvars.bat'
        $dcc = Join-AcpPath $root 'bin' $DccName
        if ([System.IO.File]::Exists($rsvars) -and [System.IO.File]::Exists($dcc)) {
            $key = $c.Key
            if (-not $key) {
                $m = [regex]::Match($root, '(\d+\.\d+)$')
                if ($m.Success) { $key = $m.Groups[1].Value }
            }
            return [pscustomobject]@{ Root = $root; RsVars = $rsvars; Dcc = $dcc; Source = $c.Source; ProductKey = $key }
        }
        Write-Kit ("Delphi candidate without bin\rsvars.bat or bin\" + $DccName + ": " + (ConvertTo-AcpSafePath $root) + " (" + $c.Source + ")") 'WARN'
    }
    return $null
}

function Import-RsVars {
    param([string]$RsVars, [string]$TempDir)
    $cmdFile = Join-AcpPath $TempDir 'import-rsvars.cmd'
    $marker = '===ACP-KIT-ENV==='
    $content = "@echo off`r`ncall `"" + $RsVars + "`" >nul 2>&1`r`necho " + $marker + "`r`nset`r`n"
    [System.IO.File]::WriteAllText($cmdFile, $content, (Get-AcpOemEncoding))
    $comspec = $env:ComSpec
    if (-not $comspec) { $comspec = 'cmd.exe' }
    $r = Invoke-AcpProcess -FilePath $comspec -Arguments ('/d /c "' + $cmdFile + '"') -TimeoutSeconds 120
    if (-not $r.Started -or $r.ExitCode -ne 0) { Fail-Kit ('running rsvars.bat failed (exit ' + $r.ExitCode + ')') }
    $idx = $r.StdOut.IndexOf($marker)
    if ($idx -lt 0) { Fail-Kit 'could not read the environment produced by rsvars.bat' }
    $changed = 0
    foreach ($line in ($r.StdOut.Substring($idx + $marker.Length) -split '\r?\n')) {
        $m = [regex]::Match($line, '^([^=]+)=(.*)$')
        if (-not $m.Success) { continue }
        $name = $m.Groups[1].Value
        $value = $m.Groups[2].Value
        if ([Environment]::GetEnvironmentVariable($name, 'Process') -ne $value) {
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
            $changed++
        }
    }
    Remove-Item -LiteralPath $cmdFile -Force -ErrorAction SilentlyContinue
    return $changed
}

# ---------------------------------------------------------------------------
# Environment record (no user name, no computer name, no environment dump)
# ---------------------------------------------------------------------------

function Get-FileSystemName {
    param([string]$Path)
    try {
        $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Path))
        return (New-Object System.IO.DriveInfo($root)).DriveFormat
    } catch { return $null }
}

function Test-SymlinkCreation {
    param([string]$ProbeDir)
    New-AcpDirectory $ProbeDir | Out-Null
    $target = Join-AcpPath $ProbeDir 'target.txt'
    $link = Join-AcpPath $ProbeDir 'link.txt'
    [System.IO.File]::WriteAllText($target, 'probe')
    $comspec = $env:ComSpec
    if (-not $comspec) { $comspec = 'cmd.exe' }
    $r = Invoke-AcpProcess -FilePath $comspec -Arguments ('/d /c mklink "' + $link + '" "' + $target + '"') -TimeoutSeconds 30
    $ok = ($r.ExitCode -eq 0) -and [System.IO.File]::Exists($link)
    try { Remove-Item -LiteralPath $ProbeDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    return $ok
}

function Get-FastMMOptions {
    param([string]$IncFile)
    $names = @('FullDebugMode', 'LogErrorsToFile', 'LogMemoryLeakDetailToFile', 'EnableMemoryLeakReporting',
               'NoMessageBoxes', 'RequireDebuggerPresenceForLeakReporting', 'RequireIDEPresenceForLeakReporting',
               'CatchUseOfFreedInterfaces', 'ClearLogFileOnStartup', 'RawStackTraces', 'CheckHeapForCorruption')
    $result = [ordered]@{}
    if (-not [System.IO.File]::Exists($IncFile)) { return $result }
    $text = [System.IO.File]::ReadAllText($IncFile)
    foreach ($n in $names) {
        # Active:   {$define Name}   Disabled: {.$define Name}
        $active = [regex]::IsMatch($text, '(?im)^\s*\{\$define\s+' + $n + '\s*\}')
        $result[$n] = $active
    }
    return $result
}

function Get-EnvironmentRecord {
    param($Delphi, [string]$DccVersionLine, [string]$RepoRoot, [string]$OutRoot, $FastMM, [string]$Config, [string]$Plat, [string[]]$DccFlags, [string]$SuiteText, [bool]$StrictPendingMode, [bool]$StrictMode, $Symlink)
    $os = $null; $cpu = $null; $memGb = $null
    try { $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop } catch { }
    try { $cpu = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)[0] } catch { }
    try { $memGb = [Math]::Round(((Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory) / 1GB, 1) } catch { }
    $cv = $null
    try { $cv = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop } catch { }
    $devMode = $null
    try {
        $dm = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' -ErrorAction Stop
        $devMode = ([int](Get-AcpProp $dm 'AllowDevelopmentWithoutDevLicense' 0)) -eq 1
    } catch { $devMode = $false }
    $elevated = $null
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        $elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { }

    $git = [ordered]@{ available = $false }
    $gitCmd = @(Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($gitCmd.Count -gt 0) {
        $gitExe = $gitCmd[0].Path
        $head = Invoke-AcpProcess -FilePath $gitExe -Arguments 'rev-parse HEAD' -WorkingDirectory $RepoRoot -TimeoutSeconds 60
        if ($head.ExitCode -eq 0) {
            $branch = Invoke-AcpProcess -FilePath $gitExe -Arguments 'rev-parse --abbrev-ref HEAD' -WorkingDirectory $RepoRoot -TimeoutSeconds 60
            $status = Invoke-AcpProcess -FilePath $gitExe -Arguments 'status --porcelain -- . ":(exclude)validation-out"' -WorkingDirectory $RepoRoot -TimeoutSeconds 120
            $entries = @(($status.StdOut -split '\r?\n') | Where-Object { $_.Trim() -ne '' })
            $git = [ordered]@{
                available = $true
                commit = $head.StdOut.Trim()
                branch = $branch.StdOut.Trim()
                clean = ($status.ExitCode -eq 0 -and $entries.Count -eq 0)
                changed_entries = $entries.Count
                note = 'validation-out/ is excluded from the clean check; the temporary *.res placeholders are removed after the build'
            }
        }
    }

    $delphiRec = [ordered]@{ found = $false }
    if ($null -ne $Delphi) {
        $delphiRec = [ordered]@{
            found = $true
            product_key = $Delphi.ProductKey
            bds_root = ConvertTo-AcpSafePath $Delphi.Root
            source = $Delphi.Source
            dcc = [System.IO.Path]::GetFileName($Delphi.Dcc)
            dcc_version_line = $DccVersionLine
        }
    }

    return [ordered]@{
        schema = 'acp-validation-environment/1'
        kit_version = (Get-AcpKitVersion)
        timestamp_utc = [DateTime]::UtcNow.ToString('o')
        os = [ordered]@{
            caption = (Get-AcpProp $os 'Caption' $null)
            version = (Get-AcpProp $os 'Version' $null)
            build = (Get-AcpProp $os 'BuildNumber' $null)
            ubr = (Get-AcpProp $cv 'UBR' $null)
            display_version = (Get-AcpProp $cv 'DisplayVersion' $null)
            architecture = (Get-AcpProp $os 'OSArchitecture' $null)
        }
        cpu = [ordered]@{
            name = ([string](Get-AcpProp $cpu 'Name' '')).Trim()
            cores = (Get-AcpProp $cpu 'NumberOfCores' $null)
            logical_processors = (Get-AcpProp $cpu 'NumberOfLogicalProcessors' $null)
        }
        memory_gb = $memGb
        developer_mode = $devMode
        symlink_creation_allowed = $Symlink
        is_elevated = $elevated
        filesystems = [ordered]@{
            repo_volume = (Get-FileSystemName $RepoRoot)
            out_volume = (Get-FileSystemName $OutRoot)
        }
        powershell = [ordered]@{
            version = $PSVersionTable.PSVersion.ToString()
            edition = (Get-AcpProp $PSVersionTable 'PSEdition' 'Desktop')
        }
        delphi = $delphiRec
        git = $git
        fastmm = $FastMM
        build = [ordered]@{
            configuration = $Config
            platform = $Plat
            dcc_flags = @($DccFlags | ForEach-Object { ConvertTo-AcpSafeText -Text $_ })
        }
        tests = [ordered]@{ suites = $SuiteText; strict_pending = $StrictPendingMode; strict = $StrictMode }
        repo_root = ConvertTo-AcpSafePath $RepoRoot
        out_dir = ConvertTo-AcpSafePath $OutRoot
    }
}

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

function Get-ProjectList {
    param([string]$RepoRoot)
    # Note: GetFiles('*.dpr') also returns *.dproj (three-character extension
    # rule of the Win32 API), hence the extra '\.dpr$' filter below.
    $list = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    $required = @(
        @{ Rel = 'Tests\FakeAgent.dpr';       Role = 'test-support'; Optional = $false; ExeDir = 'Tests' },
        @{ Rel = 'Tests\FakeAgentV2.dpr';     Role = 'test-support'; Optional = $true;  ExeDir = 'Tests' },
        @{ Rel = 'AcpTestSuite.dpr';          Role = 'test-runner';  Optional = $false; ExeDir = '' },
        @{ Rel = 'Test12Only.dpr';            Role = 'compile-only'; Optional = $false; ExeDir = '' },
        @{ Rel = 'Tests\IdleTimeoutTest.dpr'; Role = 'compile-only'; Optional = $true;  ExeDir = 'Tests' }
    )
    foreach ($r in $required) {
        $full = Join-AcpPath $RepoRoot $r.Rel
        if (-not [System.IO.File]::Exists($full)) {
            if ($r.Optional) { continue }
            Fail-Kit ('required project not found: ' + $r.Rel)
        }
        $list.Add([pscustomobject]@{ Rel = $r.Rel; Role = $r.Role; ExeDir = $r.ExeDir })
        $seen[$r.Rel.ToLowerInvariant()] = $true
    }
    foreach ($f in @([System.IO.Directory]::GetFiles((Join-AcpPath $RepoRoot 'Tests'), '*.dpr') | Where-Object { $_ -match '\.dpr$' } | Sort-Object)) {
        $rel = 'Tests\' + [System.IO.Path]::GetFileName($f)
        if ($seen.ContainsKey($rel.ToLowerInvariant())) { continue }
        $list.Add([pscustomobject]@{ Rel = $rel; Role = 'compile-only'; ExeDir = 'Tests' })
        $seen[$rel.ToLowerInvariant()] = $true
    }
    foreach ($f in @([System.IO.Directory]::GetFiles($RepoRoot, '*.dpr') | Where-Object { $_ -match '\.dpr$' } | Sort-Object)) {
        $rel = [System.IO.Path]::GetFileName($f)
        if ($seen.ContainsKey($rel.ToLowerInvariant())) { continue }
        $list.Add([pscustomobject]@{ Rel = $rel; Role = 'compile-only'; ExeDir = '' })
        $seen[$rel.ToLowerInvariant()] = $true
    }
    return $list.ToArray()
}

function Test-MissingRes {
    # Returns the expected .res path when the project uses {$R *.res} and it is missing.
    param([string]$DprPath)
    $text = [System.IO.File]::ReadAllText($DprPath)
    if (-not [regex]::IsMatch($text, '(?im)^\s*\{\$R\s+\*\.res\s*\}')) { return $null }
    $res = [System.IO.Path]::ChangeExtension($DprPath, '.res')
    if ([System.IO.File]::Exists($res)) { return $null }
    return $res
}

function Write-EmptyRes {
    # The standard 32-byte empty Win32 resource file header.
    param([string]$Path)
    [byte[]]$bytes = 0x00,0x00,0x00,0x00, 0x20,0x00,0x00,0x00, 0xFF,0xFF,0x00,0x00, 0xFF,0xFF,0x00,0x00,
                     0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00, 0x00,0x00,0x00,0x00
    [System.IO.File]::WriteAllBytes($Path, $bytes)
}

function Invoke-Build {
    param($Delphi, [string]$RepoRoot, [string]$Out, [string[]]$CommonFlags, [int]$TimeoutMin, [bool]$MakeRes)
    $binDir = New-AcpDirectory (Join-AcpPath $Out 'bin')
    New-AcpDirectory (Join-AcpPath $binDir 'Tests') | Out-Null
    $buildDir = New-AcpDirectory (Join-AcpPath $Out 'build')
    $dcuDir = New-AcpDirectory (Join-AcpPath $Out 'dcu')
    $results = New-Object System.Collections.Generic.List[object]
    $projects = Get-ProjectList -RepoRoot $RepoRoot
    foreach ($p in $projects) {
        $dpr = Join-AcpPath $RepoRoot $p.Rel
        $base = [System.IO.Path]::GetFileNameWithoutExtension($p.Rel)
        $logName = ($p.Rel -replace '\.dpr$', '').Replace('\', '.') + '.log'
        $exeOut = $binDir
        if ($p.ExeDir) { $exeOut = Join-AcpPath $binDir $p.ExeDir }
        $exePath = Join-AcpPath $exeOut ($base + '.exe')
        if ([System.IO.File]::Exists($exePath)) { Remove-Item -LiteralPath $exePath -Force }

        $missingRes = Test-MissingRes -DprPath $dpr
        $placeholder = $null
        if ($missingRes -and $MakeRes) {
            Write-EmptyRes -Path $missingRes
            $placeholder = $missingRes
            $missingRes = $null
            Write-Kit ('temporary empty resource file for ' + $p.Rel + ' (removed after the compile)') 'WARN'
        }

        $argList = New-Object System.Collections.Generic.List[string]
        foreach ($f in $CommonFlags) { $argList.Add($f) }
        $argList.Add('-E"' + $exeOut.TrimEnd('\') + '"')
        $argList.Add('-NU"' + $dcuDir.TrimEnd('\') + '"')
        $argList.Add('"' + $p.Rel + '"')
        $argString = [string]::Join(' ', $argList.ToArray())

        Write-Kit ('compiling ' + $p.Rel + ' ...')
        try {
            $r = Invoke-AcpProcess -FilePath $Delphi.Dcc -Arguments $argString -WorkingDirectory $RepoRoot -TimeoutSeconds ($TimeoutMin * 60)
        } finally {
            if ($placeholder) { Remove-Item -LiteralPath $placeholder -Force -ErrorAction SilentlyContinue }
        }
        $text = $r.StdOut
        if ($r.StdErr) { $text = $text + "`r`n--- stderr ---`r`n" + $r.StdErr }
        if (-not $r.Started) { $text = 'failed to start dcc: ' + $r.StartError }
        $header = '# dcc ' + (ConvertTo-AcpSafeText -Text $argString) + "`r`n# exit code: " + $r.ExitCode + "`r`n`r`n"
        Write-AcpTextFile -Path (Join-AcpPath $buildDir $logName) -Text ($header + $text)
        $diag = Get-AcpDccDiagnostics -Text $text
        $exeExists = [System.IO.File]::Exists($exePath)
        $ok = $r.Started -and (-not $r.TimedOut) -and ($r.ExitCode -eq 0) -and $exeExists
        $entry = [ordered]@{
            project = $p.Rel
            role = $p.Role
            ok = $ok
            exit_code = $r.ExitCode
            timed_out = $r.TimedOut
            duration_ms = $r.DurationMs
            errors = $diag.Errors
            warnings = $diag.Warnings
            hints = $diag.Hints
            first_errors = $diag.ErrorLines
            exe = ('bin/' + ($(if ($p.ExeDir) { $p.ExeDir + '/' } else { '' })) + $base + '.exe')
            exe_exists = $exeExists
            missing_res = [bool]$missingRes
            res_placeholder = [bool]$placeholder
            log = ('build/' + $logName)
        }
        if ($ok -and $diag.Errors -gt 0) { $entry['note'] = 'dcc exit code 0 but error-like lines were counted; check the log' }
        $results.Add([pscustomobject]$entry)
        if ($ok) { Write-Kit ('  OK (' + $diag.Warnings + ' warnings, ' + $diag.Hints + ' hints)') 'OK' }
        else { Write-Kit ('  FAIL (exit ' + $r.ExitCode + ', ' + $diag.Errors + ' errors) - see build\' + $logName) 'ERROR' }
    }
    return $results.ToArray()
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

function Invoke-Main {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) { Fail-Kit 'this kit runs on Windows only' }
    if ($UnknownArguments -and $UnknownArguments.Count -gt 0) {
        Fail-Kit ('unknown argument(s): ' + ([string]::Join(' ', $UnknownArguments)) + '. See tools\windows\README.md')
    }

    # --- parameters ---
    $config = $null
    foreach ($c in @('Debug', 'FullDebug')) { if ($Configuration -ieq $c) { $config = $c } }
    if (-not $config) { Fail-Kit ("-Configuration must be Debug or FullDebug, got '" + $Configuration + "'") }
    $plat = $null
    foreach ($c in @('Win64', 'Win32')) { if ($Platform -ieq $c) { $plat = $c } }
    if (-not $plat) { Fail-Kit ("-Platform must be Win64 or Win32, got '" + $Platform + "'") }
    $testTimeout = ConvertTo-PositiveInt $TestTimeoutMinutes 'TestTimeoutMinutes'
    $buildTimeout = ConvertTo-PositiveInt $BuildTimeoutMinutes 'BuildTimeoutMinutes'

    $suiteList = New-Object System.Collections.Generic.List[string]
    foreach ($s in ($Suites -split '[,;\s]+')) {
        $n = $s.Trim().ToLowerInvariant()
        if (-not $n) { continue }
        if ((Get-AcpKnownSuites) -notcontains $n) { Fail-Kit ("unknown suite '" + $n + "'. Known: " + [string]::Join(', ', (Get-AcpKnownSuites))) }
        if (-not $suiteList.Contains($n)) { $suiteList.Add($n) }
    }
    if ($IncludeStress -and -not $suiteList.Contains('stress') -and -not $suiteList.Contains('all')) { $suiteList.Add('stress') }
    if ($IncludeRealAgent -and -not $suiteList.Contains('real-agent')) { $suiteList.Add('real-agent') }
    if ($suiteList.Contains('real-agent') -and -not $IncludeRealAgent) {
        Fail-Kit "the 'real-agent' suite needs the -IncludeRealAgent switch (it may cost API money)"
    }
    if ($suiteList.Count -eq 0) { Fail-Kit '-Suites is empty' }
    $suiteText = [string]::Join(',', $suiteList.ToArray())
    $plan = @(Get-AcpRunPlan -Suites $suiteList.ToArray())
    if ($plan.Count -eq 0) { Fail-Kit '-Suites selects no runs' }

    $kitDir = $PSScriptRoot
    $repoRoot = [System.IO.Path]::GetFullPath((Join-AcpPath $kitDir '..' '..'))
    if (-not [System.IO.File]::Exists((Join-AcpPath $repoRoot 'AcpTestSuite.dpr'))) { Fail-Kit ('repository root not found next to the kit (expected AcpTestSuite.dpr in ' + $repoRoot + ')') }

    if (-not $OutDir) {
        if ($SkipBuild) { Fail-Kit '-SkipBuild needs -OutDir pointing at an earlier run that has a bin\ folder' }
        $OutDir = Join-AcpPath $repoRoot 'validation-out' ((Get-Date).ToString('yyyyMMdd-HHmmss'))
    }
    $out = Resolve-AcpFullPath $OutDir
    New-AcpDirectory $out | Out-Null
    $script:LogFile = Join-AcpPath $out 'kit.log'
    Write-Kit ('ACP validation kit ' + (Get-AcpKitVersion) + ' - output: ' + (ConvertTo-AcpSafePath $out))
    if ($out.Contains(' ')) { Write-Kit 'the output path contains spaces; if a test fails to start a child process, retry with a path without spaces' 'WARN' }
    if ($IncludeRealAgent) {
        Write-Kit '-IncludeRealAgent: the real-agent suite talks to a real agent and MAY INCUR API COSTS.' 'WARN'
    }

    # --- the kit's own decision logic, checked in this PowerShell ---
    if ($SkipKitSelfTest) {
        Write-Kit 'kit self-test skipped (-SkipKitSelfTest)' 'WARN'
    } else {
        $selfTest = Join-AcpPath $kitDir 'selftest' 'Test-AcpKitLogic.ps1'
        $selfLines = @(& $selfTest -Quiet)
        $selfFailed = @($selfLines | Where-Object { ([string]$_).StartsWith('FAIL') })
        foreach ($l in $selfFailed) { Write-Kit ('self-test ' + $l) 'ERROR' }
        if ($selfFailed.Count -gt 0) { Fail-Kit ('the kit self-test failed (' + $selfFailed.Count + ' cases); the kit would judge results wrongly. Run selftest\Test-AcpKitLogic.ps1 for details.') }
        Write-Kit ('kit self-test passed (' + @($selfLines | Where-Object { ([string]$_).StartsWith('ok') }).Count + ' cases)') 'OK'
    }

    $binDir = Join-AcpPath $out 'bin'
    if ($SkipBuild -and -not [System.IO.File]::Exists((Join-AcpPath $binDir 'AcpTestSuite.exe'))) {
        Fail-Kit ('-SkipBuild: ' + (ConvertTo-AcpSafePath $binDir) + '\AcpTestSuite.exe not found')
    }

    # --- the test program must implement the CONTRACT command line ---
    # The legacy AcpTestSuite ignores arguments and includes a test that starts
    # the real 'opencode' agent, so the kit refuses to run it.
    $suiteSrc = [System.IO.File]::ReadAllText((Join-AcpPath $repoRoot 'AcpTestSuite.dpr'))
    $contractRunner = [regex]::IsMatch($suiteSrc, '\bRunRegisteredTests\b')
    # Test data (scenarios\, fixtures\) is passed with --data-dir; the runner
    # must support it, otherwise tests would look for data next to bin\ and fail.
    $dataDir = Join-AcpPath $repoRoot 'Tests'
    $frameworkSrc = Join-AcpPath $repoRoot 'Tests' 'Acp.TestFramework.pas'
    $dataDirRunner = [System.IO.File]::Exists($frameworkSrc) -and ([System.IO.File]::ReadAllText($frameworkSrc).Contains('--data-dir'))

    # --- Delphi ---
    $dccName = 'dcc64.exe'
    $libPlat = 'win64'
    if ($plat -eq 'Win32') { $dccName = 'dcc32.exe'; $libPlat = 'win32' }
    $delphi = Find-Delphi -DccName $dccName
    $dccVersion = $null
    if ($null -eq $delphi) {
        if (-not $SkipBuild) {
            Fail-Kit ("Delphi not found. Set the BDS environment variable to the Studio folder (for example C:\Program Files (x86)\Embarcadero\Studio\23.0) or install Delphi so that HKLM/HKCU\SOFTWARE\Embarcadero\BDS\<version>\RootDir exists; bin\" + $dccName + ' and bin\rsvars.bat must be present.')
        }
        Write-Kit 'Delphi not found; continuing because -SkipBuild was given' 'WARN'
    } else {
        Write-Kit ('Delphi: ' + (ConvertTo-AcpSafePath $delphi.Root) + ' (' + $delphi.Source + ')')
        $n = Import-RsVars -RsVars $delphi.RsVars -TempDir $out
        Write-Kit ('rsvars.bat applied (' + $n + ' variables changed)')
        $v = Invoke-AcpProcess -FilePath $delphi.Dcc -Arguments '' -TimeoutSeconds 60
        $dccVersion = Get-AcpDccVersionLine -Text ($v.StdOut + "`n" + $v.StdErr)
        Write-Kit ('dcc: ' + $dccVersion)
    }

    # --- FastMM ---
    $fastmm = [ordered]@{ mode = 'Delphi built-in memory manager (no FullDebugMode)'; warnings = @() }
    $fastmmDll = $null
    if ($config -eq 'FullDebug') {
        if (-not $FastMM4Dir) { $FastMM4Dir = $env:FASTMM4_DIR }
        if (-not $FastMM4Dir) { Fail-Kit '-Configuration FullDebug needs -FastMM4Dir (or $env:FASTMM4_DIR); see tools\windows\FASTMM.md' }
        $fmDir = Resolve-AcpFullPath $FastMM4Dir
        $pas = Join-AcpPath $fmDir 'FastMM4.pas'
        $inc = Join-AcpPath $fmDir 'FastMM4Options.inc'
        if (-not [System.IO.File]::Exists($pas)) { Fail-Kit ('FastMM4.pas not found in -FastMM4Dir ' + (ConvertTo-AcpSafePath $fmDir)) }
        if (-not [System.IO.File]::Exists($inc)) { Fail-Kit ('FastMM4Options.inc not found in -FastMM4Dir ' + (ConvertTo-AcpSafePath $fmDir)) }
        $dllName = 'FastMM_FullDebugMode64.dll'
        if ($plat -eq 'Win32') { $dllName = 'FastMM_FullDebugMode.dll' }
        $dllHits = @([System.IO.Directory]::GetFiles($fmDir, $dllName, [System.IO.SearchOption]::AllDirectories))
        if ($dllHits.Count -eq 0) { Fail-Kit ($dllName + ' not found under -FastMM4Dir; see tools\windows\FASTMM.md') }
        $fastmmDll = $dllHits[0]
        $opts = Get-FastMMOptions -IncFile $inc
        $warn = New-Object System.Collections.Generic.List[string]
        if (-not $opts['FullDebugMode']) { $warn.Add('FastMM4Options.inc 中 FullDebugMode 未启用') }
        if (-not $opts['LogErrorsToFile']) { $warn.Add('LogErrorsToFile 未启用：错误不会写入事件日志') }
        if (-not $opts['LogMemoryLeakDetailToFile']) { $warn.Add('LogMemoryLeakDetailToFile 未启用：泄漏细节不会写入事件日志') }
        if (-not $opts['NoMessageBoxes']) { $warn.Add('NoMessageBoxes 未启用：FastMM 可能弹窗，无人值守运行会卡到超时') }
        if ($opts['RequireDebuggerPresenceForLeakReporting']) { $warn.Add('RequireDebuggerPresenceForLeakReporting 已启用：不在调试器下运行时不报告泄漏') }
        if ($opts['ClearLogFileOnStartup']) { $warn.Add('ClearLogFileOnStartup 已启用：--isolate 下每个子进程启动时会清空日志，前面子进程的报告会丢失') }
        if ($opts['RequireIDEPresenceForLeakReporting']) { $warn.Add('RequireIDEPresenceForLeakReporting 已启用：IDE 未运行时不报告泄漏') }
        if (-not [regex]::IsMatch($suiteSrc, 'ACP_FASTMM_FULLDEBUG')) {
            $warn.Add('AcpTestSuite.dpr 没有引用 ACP_FASTMM_FULLDEBUG：FastMM4 不会被链接，FullDebug 构建与 Debug 相同')
        }
        foreach ($w in $warn) { Write-Kit ('FastMM: ' + $w) 'WARN' }
        $fastmm = [ordered]@{
            mode = 'FullDebug (FastMM4)'
            fastmm4_dir = ConvertTo-AcpSafePath $fmDir
            fastmm4_pas_found = $true
            options_inc_found = $true
            options = $opts
            dll = $dllName
            dll_path = ConvertTo-AcpSafePath $fastmmDll
            warnings = $warn.ToArray()
        }
    }

    # --- dcc flags (CONTRACT section 5: -U"ACP;Tests" -I"ACP;Tests") ---
    $unitDirs = New-Object System.Collections.Generic.List[string]
    $unitDirs.Add('ACP'); $unitDirs.Add('Tests')
    if ($config -eq 'FullDebug') { $unitDirs.Add((Resolve-AcpFullPath $FastMM4Dir).TrimEnd('\')) }
    if ($null -ne $delphi) {
        $libDebug = Join-AcpPath $delphi.Root 'lib' $libPlat 'debug'
        $libRelease = Join-AcpPath $delphi.Root 'lib' $libPlat 'release'
        if ([System.IO.Directory]::Exists($libDebug)) { $unitDirs.Add($libDebug) }
        if ([System.IO.Directory]::Exists($libRelease)) { $unitDirs.Add($libRelease) }
    }
    $paths = [string]::Join(';', $unitDirs.ToArray())
    $defines = 'DEBUG'
    if ($config -eq 'FullDebug') { $defines = 'DEBUG;ACP_FASTMM_FULLDEBUG' }
    $commonFlags = @(
        '-B',
        ('-U"' + $paths + '"'),
        ('-I"' + $paths + '"'),
        ('-R"' + $paths + '"'),
        '-NS"System;Xml;Data;Datasnap;Web;Soap;Winapi;Vcl;Vcl.Imaging;Vcl.Touch;Vcl.Samples;Vcl.Shell;System.Win"',
        ('-D' + $defines),
        '-$D+', '-$L+', '-$C+', '-$O-', '-$W+',
        '-GD'
    )

    # --- environment record ---
    $symlink = $null
    try { $symlink = Test-SymlinkCreation -ProbeDir (Join-AcpPath $out 'work' '.symlink-probe') } catch { $symlink = $null }
    $envRec = Get-EnvironmentRecord -Delphi $delphi -DccVersionLine $dccVersion -RepoRoot $repoRoot -OutRoot $out -FastMM $fastmm -Config $config -Plat $plat -DccFlags $commonFlags -SuiteText $suiteText -StrictPendingMode ([bool]$StrictPending) -StrictMode ([bool]$Strict) -Symlink $symlink
    Write-AcpJsonFile -Path (Join-AcpPath $out 'environment.json') -Object $envRec
    Write-Kit 'environment.json written'

    # --- build ---
    if (-not $SkipBuild) {
        $projects = Invoke-Build -Delphi $delphi -RepoRoot $repoRoot -Out $out -CommonFlags $commonFlags -TimeoutMin $buildTimeout -MakeRes (-not $NoResPlaceholder)
        $buildSummary = [ordered]@{
            schema = 'acp-validation-build/1'
            configuration = $config
            platform = $plat
            reused_from_previous_run = $false
            projects = $projects
            ok = (@($projects | Where-Object { -not $_.ok }).Count -eq 0)
        }
        Write-AcpJsonFile -Path (Join-AcpPath $out 'build-summary.json') -Object $buildSummary
    } else {
        $prev = Read-AcpJsonFile (Join-AcpPath $out 'build-summary.json')
        if ($null -ne $prev) {
            $prev | Add-Member -NotePropertyName reused_from_previous_run -NotePropertyValue $true -Force
            Write-AcpJsonFile -Path (Join-AcpPath $out 'build-summary.json') -Object $prev
        }
        Write-Kit 'build skipped (-SkipBuild)' 'WARN'
    }

    # --- tests: one runner invocation per planned run ---
    $resultsDir = Join-AcpPath $out 'results'
    $rawDir = Join-AcpPath $out 'raw'
    foreach ($old in @($resultsDir, $rawDir)) {
        if ([System.IO.Directory]::Exists($old)) {
            $prevDir = $old + '.prev-' + (Get-Date).ToString('yyyyMMdd-HHmmss')
            Move-Item -LiteralPath $old -Destination $prevDir
            Write-Kit ('previous ' + [System.IO.Path]::GetFileName($old) + '\ moved to ' + [System.IO.Path]::GetFileName($prevDir)) 'WARN'
        }
    }
    New-AcpDirectory $resultsDir | Out-Null
    New-AcpDirectory $rawDir | Out-Null
    Write-AcpRawReadme -RunDir $out
    $planRecord = [ordered]@{
        schema = 'acp-validation-plan/1'
        suites = $suiteText
        strict_pending = [bool]$StrictPending
        strict = [bool]$Strict
        data_dir = ConvertTo-AcpSafePath $dataDir
        runs = @($plan | ForEach-Object { [ordered]@{ name = $_.Name; suites = @($_.Suites); runner_strict = [bool]$_.RunnerStrict } })
    }
    Write-AcpJsonFile -Path (Join-AcpPath $resultsDir 'test-plan.json') -Object $planRecord

    $suiteExe = Join-AcpPath $binDir 'AcpTestSuite.exe'
    $kitErrorAfterBuild = $null
    $notRunReason = $null
    if (-not $contractRunner) {
        $notRunReason = 'AcpTestSuite.dpr does not use Acp.TestFramework (RunRegisteredTests); the legacy suite ignores arguments and starts the real opencode agent, so the kit does not run it'
        $kitErrorAfterBuild = 'AcpTestSuite.dpr 尚未接入 Acp.TestFramework（CONTRACT 第 1、2 节）。旧版测试程序会忽略命令行参数并启动真实 opencode，工具包拒绝运行它。'
    } elseif (-not $dataDirRunner) {
        $notRunReason = 'Tests\Acp.TestFramework.pas does not support --data-dir; the tests would not find Tests\scenarios and Tests\fixtures'
        $kitErrorAfterBuild = 'Tests\Acp.TestFramework.pas 不支持 --data-dir，测试找不到 Tests\scenarios 与 Tests\fixtures；工具包不运行测试（runner 版本过旧）。'
    } elseif (-not [System.IO.File]::Exists($suiteExe)) {
        $notRunReason = 'AcpTestSuite.exe was not built'
    }
    if ($kitErrorAfterBuild) { Write-Kit $kitErrorAfterBuild 'ERROR' }

    if ($notRunReason) {
        foreach ($run in $plan) {
            $paths = Get-AcpRunPaths -RunDir $out -RunName $run.Name
            Write-AcpJsonFile -Path (Join-AcpPath $paths.Results 'test-run.json') -Object ([ordered]@{ started = $false; suites = [string]::Join(',', @($run.Suites)); runner_strict = [bool]$run.RunnerStrict; not_run_reason = $notRunReason })
        }
        Write-Kit ('tests not run: ' + $notRunReason) 'ERROR'
    } else {
        $testsBin = New-AcpDirectory (Join-AcpPath $binDir 'Tests')
        # CONTRACT section 3: FakeAgent*.exe both next to the runner and in Tests\.
        foreach ($fa in @('FakeAgent', 'FakeAgentV2')) {
            foreach ($ext in @('.exe', '.map')) {
                $inTests = Join-AcpPath $testsBin ($fa + $ext)
                $inBin = Join-AcpPath $binDir ($fa + $ext)
                if ([System.IO.File]::Exists($inTests)) { Copy-Item -LiteralPath $inTests -Destination $inBin -Force }
                elseif ([System.IO.File]::Exists($inBin)) { Copy-Item -LiteralPath $inBin -Destination $inTests -Force }
            }
        }
        if ($fastmmDll) {
            Copy-Item -LiteralPath $fastmmDll -Destination $binDir -Force
            Copy-Item -LiteralPath $fastmmDll -Destination $testsBin -Force
        }
        # Stale FastMM logs from an earlier run in the same folder would be misattributed.
        foreach ($old in [System.IO.Directory]::GetFiles($binDir, '*_MemoryManager_EventLog.txt', [System.IO.SearchOption]::AllDirectories)) {
            Remove-Item -LiteralPath $old -Force
        }
        $workRoot = Join-AcpPath $out 'work'
        if ([System.IO.Directory]::Exists($workRoot)) { Remove-Item -LiteralPath $workRoot -Recurse -Force }

        foreach ($run in $plan) {
            $paths = Get-AcpRunPaths -RunDir $out -RunName $run.Name
            New-AcpDirectory $paths.Raw | Out-Null
            New-AcpDirectory $paths.Results | Out-Null
            New-AcpDirectory $paths.Work | Out-Null
            $jsonPath = Join-AcpPath $paths.Raw 'test-report.json'
            $junitPath = Join-AcpPath $paths.Raw 'junit.xml'
            $argString = Get-AcpRunnerArguments -Run $run -JsonPath $jsonPath -JUnitPath $junitPath -DataDir $dataDir
            Write-Kit ('run ' + $run.Name + ': AcpTestSuite.exe ' + (ConvertTo-AcpSafeText -Text $argString))
            # stderr carries the product logger's output, which is UTF-8 when redirected.
            $r = Invoke-AcpProcess -FilePath $suiteExe -Arguments $argString -WorkingDirectory $paths.Work -TimeoutSeconds ($testTimeout * 60) -StdErrEncoding (New-Object System.Text.UTF8Encoding($false))
            Write-AcpTextFile -Path (Join-AcpPath $paths.Raw 'suite-stdout.log') -Text $r.StdOut
            Write-AcpTextFile -Path (Join-AcpPath $paths.Raw 'suite-stderr.log') -Text $r.StdErr
            $runInfo = [ordered]@{
                started = [bool]$r.Started
                start_error = $r.StartError
                suites = [string]::Join(',', @($run.Suites))
                runner_strict = [bool]$run.RunnerStrict
                command = 'AcpTestSuite.exe ' + (ConvertTo-AcpSafeText -Text $argString)
                runner_exit_code = $r.ExitCode
                timed_out = $r.TimedOut
                duration_ms = $r.DurationMs
                report_exists = [System.IO.File]::Exists($jsonPath)
                junit_exists = [System.IO.File]::Exists($junitPath)
            }
            if (-not $r.Started) { $runInfo['not_run_reason'] = 'could not start AcpTestSuite.exe: ' + $r.StartError }
            Write-AcpJsonFile -Path (Join-AcpPath $paths.Results 'test-run.json') -Object $runInfo
            Write-Kit ('run ' + $run.Name + ': exit code ' + $r.ExitCode + $(if ($r.TimedOut) { ' (timed out)' } else { '' }))
            $notes = Copy-AcpRunArtifacts -RunDir $out -RunName $run.Name -BinDir $binDir
            foreach ($n in @($notes)) { if ($n) { Write-Kit $n 'WARN' } }
        }
    }

    # --- summarise ---
    $verdict = New-AcpRunSummary -RunDir $out

    Write-Host ''
    Write-Kit ('SUMMARY.md: ' + (ConvertTo-AcpSafePath (Join-AcpPath $out 'SUMMARY.md')))
    Write-Kit 'raw\ holds unmodified files with local paths: do not share it. Review results\ before sharing.' 'WARN'
    Write-Kit 'raw\ 含本机路径，不要分享；分享 results\ 前请先检查。' 'WARN'

    if ($kitErrorAfterBuild) { return 2 }
    $code = $verdict.ExitCode
    if ($code -eq 0) { Write-Kit 'kit exit code 0' 'OK' } else { Write-Kit ('kit exit code ' + $code) 'ERROR' }
    return $code
}

# Import the shared module before anything else so that helpers are available
# even when parameter validation fails.
$exitCode = 2
try {
    Import-Module (Join-Path $PSScriptRoot 'AcpValidation.psm1') -Force -DisableNameChecking
    # @(...)[-1]: tolerate stray pipeline output from helpers; the last value is the code.
    $mainResult = @(Invoke-Main)
    $exitCode = [int]$mainResult[$mainResult.Count - 1]
} catch [System.ApplicationException] {
    Write-Kit $_.Exception.Message 'ERROR'
    $exitCode = 2
} catch {
    Write-Kit ('internal kit error: ' + $_.Exception.Message) 'ERROR'
    Write-Kit ($_.ScriptStackTrace) 'ERROR'
    $exitCode = 2
}
exit $exitCode
