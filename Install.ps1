#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Plan', 'Install', 'Verify')]
    [string] $Mode = 'Install',
    [switch] $ForceInstall,
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')]
    [string] $PackageId,
    [ValidatePattern('\A[0-9]{8}-[0-9]{6}-[a-f0-9]{8}\z')]
    [string] $RunId
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$script:RunLog = $null
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)

function Write-RunLog {
    param([string] $Level, [string] $Message)
    $line = '{0:yyyy-MM-dd HH:mm:ss.fff zzz} [{1}] {2}' -f [DateTimeOffset]::Now, $Level, $Message
    Write-Host $line
    if ($script:RunLog) {
        [IO.File]::AppendAllText($script:RunLog, $line + [Environment]::NewLine, $script:Utf8)
    }
}

function Get-CodeList {
    param([hashtable] $Entry, [string] $Key, [int[]] $Default)
    if (-not $Entry.ContainsKey($Key)) { return $Default }
    if ($null -eq $Entry[$Key]) { throw "$Key must be an integer or an array of integers." }
    foreach ($value in @($Entry[$Key])) {
        if ($value -isnot [int]) { throw "$Key must contain only signed 32-bit integers." }
        $value
    }
}

function Read-Packages {
    param([string] $Manifest, [string] $OnlyId)
    $found = $false
    foreach ($entry in @(Get-EnabledPackageEntries $Manifest)) {
        $id = [string] $entry['Id']
        if ($OnlyId -and $id -ne $OnlyId) { continue }
        $found = $true
        try {
            $file = [string] $entry['File']
            foreach ($part in ($file -split '[\\/]')) {
                if (-not $part -or $part -match '[. ]$|[<>:"|?*\x00-\x1f]') {
                    throw "File must be relative to Installers and contain no traversal or invalid path segments: '$file'."
                }
            }
            $kind = [IO.Path]::GetExtension($file).ToLowerInvariant()
            if ($kind -notin @('.exe', '.msi')) { throw 'File must end in .exe or .msi.' }
            $arguments = [string] $entry['Arguments']
            if ($kind -eq '.exe' -and [string]::IsNullOrWhiteSpace($arguments)) {
                throw 'EXE packages need documented silent arguments.'
            }
            $sha = [string] $entry['Sha256']
            if ($sha -and $sha -notmatch '\A[0-9a-fA-F]{64}\z') { throw 'Sha256 must be empty or 64 hex characters.' }
            $timeout = if ($entry.ContainsKey('VerifyTimeoutSeconds')) { $entry['VerifyTimeoutSeconds'] } else { 30 }
            if ($timeout -isnot [int] -or $timeout -lt 0 -or $timeout -gt 300) {
                throw 'VerifyTimeoutSeconds must be an integer from 0 to 300.'
            }
            $capture = if ($entry.ContainsKey('CaptureOutput')) { $entry['CaptureOutput'] } else { $true }
            if ($capture -isnot [bool]) { throw 'CaptureOutput must be $true or $false.' }
            if ($kind -eq '.msi') {
                foreach ($key in @('SuccessCodes', 'RebootRequiredCodes', 'RebootInitiatedCodes')) {
                    if ($entry.ContainsKey($key)) { throw "MSI uses fixed Windows Installer codes; remove $key." }
                }
                $success = @(0)
                $required = @(3010)
                $initiated = @(1641)
            } else {
                $success = @(Get-CodeList $entry 'SuccessCodes' @(0))
                $required = @(Get-CodeList $entry 'RebootRequiredCodes' @())
                $initiated = @(Get-CodeList $entry 'RebootInitiatedCodes' @())
                $codes = @($success + $required + $initiated)
                if ($codes.Count -eq 0 -or @($codes | Select-Object -Unique).Count -ne $codes.Count) {
                    throw 'Supply at least one accepted exit code; each code must appear only once.'
                }
            }
            $checks = @(Get-Checks $entry)
            [pscustomobject] @{
                Id = $id; File = $file; Kind = $kind; Arguments = $arguments; Sha256 = $sha
                Success = $success; RebootRequired = $required; RebootInitiated = $initiated
                CaptureOutput = $capture; Timeout = $timeout; Checks = $checks; Source = $null
            }
        } catch {
            throw "Package '$id': $($_.Exception.Message)"
        }
    }
    if ($OnlyId -and -not $found) { throw "No enabled package has ID '$OnlyId'." }
}

function Resolve-PackageSource {
    param($Package, [string] $Installers)
    # Walk one literal segment at a time. Do not follow junctions or symlinks.
    $current = Get-Item -LiteralPath $Installers -Force
    if (-not $current.PSIsContainer -or ($current.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Installers must be a real directory, not a reparse point.'
    }
    foreach ($part in ($Package.File -split '[\\/]')) {
        $path = [IO.Path]::Combine($current.FullName, $part)
        $current = Get-Item -LiteralPath $path -Force
        if ($current.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Package path contains a reparse point: '$path'."
        }
    }
    if ($current.PSIsContainer -or $current -isnot [IO.FileInfo]) {
        throw "Package is not a file: '$($current.FullName)'."
    }
    # Windows PowerShell Start-Process may interpret these as wildcard/escape characters.
    if ($current.FullName -match '[\[\]`]') {
        throw "Use an installer path without square brackets or backticks: '$($current.FullName)'."
    }
    if ($Package.Sha256) {
        $actual = (Get-FileHash -LiteralPath $current.FullName -Algorithm SHA256).Hash
        if ($actual -ne $Package.Sha256) {
            throw "SHA-256 mismatch for '$($current.FullName)'. Expected $($Package.Sha256); got $actual."
        }
    }
    return $current.FullName
}

function Test-Check {
    param($Check)
    switch ($Check.Type) {
        'File' {
            if (-not (Test-Path -LiteralPath $Check.Target -PathType Leaf)) { throw 'File not found.' }
            if ($null -eq $Check.Minimum) { return 'File exists.' }
            $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($Check.Target)
            if ([string]::IsNullOrWhiteSpace($info.FileVersion)) { throw 'File has no FileVersion metadata.' }
            $actual = [version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart)
            if ($actual -lt $Check.Minimum) { throw "File version $actual is below $($Check.Minimum)." }
            return "File version $actual."
        }
        'Uninstall' {
            $views = @([Microsoft.Win32.RegistryView]::Registry32)
            if ([Environment]::Is64BitOperatingSystem) { $views += [Microsoft.Win32.RegistryView]::Registry64 }
            $seen = @()
            foreach ($view in $views) {
                $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
                $key = $null
                try {
                    $key = $baseKey.OpenSubKey("SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$($Check.Target)")
                    if ($null -eq $key) { continue }
                    if ($null -eq $Check.Minimum) { return "Uninstall key exists in $view." }
                    $text = [string] $key.GetValue('DisplayVersion', '')
                    $seen += "${view}='$text'"
                    try { $actual = ConvertTo-ComparableVersion $text } catch { continue }
                    if ($actual -ge $Check.Minimum) { return "DisplayVersion $text in $view." }
                } finally {
                    if ($null -ne $key) { $key.Dispose() }
                    $baseKey.Dispose()
                }
            }
            if ($seen.Count -eq 0) { throw 'Uninstall key not found under HKLM.' }
            throw "No DisplayVersion met $($Check.Minimum); found $($seen -join ', ')."
        }
        'Service' {
            $service = Get-Service -Name $Check.Target
            if ($Check.Status -eq 'Running' -and $service.Status -ne 'Running') {
                throw "Service status is $($service.Status), expected Running."
            }
            return "Service status is $($service.Status)."
        }
    }
}

function Test-Package {
    param($Package, [int] $TimeoutSeconds = 0)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $passed = $true
        $details = @(
            foreach ($check in $Package.Checks) {
                try {
                    $detail = Test-Check $check
                    "PASS $($check.Type) '$($check.Target)': $detail"
                } catch {
                    $passed = $false
                    "MISS $($check.Type) '$($check.Target)': $($_.Exception.Message)"
                }
            }
        )
        if ($passed -or $timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { break }
        $remaining = [int] [Math]::Ceiling(($TimeoutSeconds - $timer.Elapsed.TotalSeconds) * 1000)
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([Math]::Min(2000, $remaining)) }
    } while ($true)
    return [pscustomobject] @{ Passed = $passed; Details = $details }
}

function Write-Checks {
    param($Package, $Result, [string] $Stage, [string] $FailureLevel = 'WARN')
    foreach ($detail in $Result.Details) {
        $level = if ($detail.StartsWith('PASS ')) { 'INFO' } else { $FailureLevel }
        Write-RunLog $level "$($Package.Id) [$Stage] $detail"
    }
}

function Get-MsiExecutable {
    return (Join-Path ([Environment]::SystemDirectory) 'msiexec.exe')
}

function Start-Package {
    param($Package, [string] $RunDir)
    $installerLog = Join-Path $RunDir ($Package.Id + '.installer.log')
    $workingDir = [IO.Path]::GetDirectoryName($Package.Source)
    $extra = $Package.Arguments.Replace('{LogPath}', $installerLog).Replace('{PackageDir}', $workingDir)
    $start = @{ WorkingDirectory = $workingDir; Wait = $true; PassThru = $true }
    if ($Package.Kind -eq '.msi') {
        $start.FilePath = Get-MsiExecutable
        $start.ArgumentList = ('/i "{0}" /qn /norestart /L*v "{1}" {2}' -f $Package.Source, $installerLog, $extra).TrimEnd()
        Write-RunLog INFO "$($Package.Id): MSI log: $installerLog"
    } else {
        $start.FilePath = $Package.Source
        $start.ArgumentList = $extra
        if ($Package.Arguments.Contains('{LogPath}')) { Write-RunLog INFO "$($Package.Id): Vendor log: $installerLog" }
        if ($Package.CaptureOutput) {
            $start.RedirectStandardOutput = Join-Path $RunDir ($Package.Id + '.stdout.log')
            $start.RedirectStandardError = Join-Path $RunDir ($Package.Id + '.stderr.log')
        }
    }
    # Do not write the full argument string to the wrapper log.
    Write-RunLog INFO "$($Package.Id): Starting $($Package.Source)"
    $process = Start-Process @start
    try {
        $code = $process.ExitCode
        if ($code -isnot [int]) { throw 'The installer process did not return a readable exit code.' }
        return $code
    } finally {
        $process.Dispose()
    }
}

function Invoke-Deployment {
    param([object[]] $Packages, [string] $RunMode, [string] $RunDir, [switch] $Force)
    $failed = $false
    foreach ($package in $Packages) {
        if ($RunMode -eq 'Plan') { continue }
        if ($RunMode -eq 'Verify') {
            $result = Test-Package $package
            Write-Checks $package $result 'verify-only' 'ERROR'
            if (-not $result.Passed) { $failed = $true }
            continue
        }
        if (-not $Force) {
            $result = Test-Package $package
            if ($result.Passed) {
                Write-Checks $package $result 'already-installed'
                Write-RunLog INFO "$($package.Id): Skipped (already satisfies verification)."
                continue
            }
            Write-Checks $package $result 'before' 'INFO'
        }
        try {
            $code = Start-Package $package $RunDir
        } catch {
            Write-RunLog ERROR "$($package.Id): Could not run the installer: $($_.Exception.Message)"
            return 1
        }
        Write-RunLog INFO "$($package.Id): Installer exit code $code."
        if ($code -in $package.RebootInitiated) {
            Write-RunLog WARN "$($package.Id): Installer initiated a reboot. Stopping; verify after restart."
            return 1641
        }
        if ($code -in $package.RebootRequired) {
            Write-RunLog WARN "$($package.Id): Restart required. Stopping; any missing checks are deferred until after restart."
            $result = Test-Package $package
            Write-Checks $package $result 'before-reboot'
            return 3010
        }
        if ($code -notin $package.Success) {
            Write-RunLog ERROR "$($package.Id): Installer returned unaccepted exit code $code. Stopping."
            return 1
        }
        $result = Test-Package $package $package.Timeout
        Write-Checks $package $result 'after' 'ERROR'
        if (-not $result.Passed) { return 3 }
    }
    if ($failed) { return 3 }
    return 0
}

try {
    if ($env:OS -ne 'Windows_NT') { throw 'This script requires Windows.' }
    . (Join-Path $PSScriptRoot 'PackageCatalog.ps1')
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        throw 'Use native 64-bit PowerShell on 64-bit Windows, or run Install.bat.'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Open Command Prompt or PowerShell with Run as administrator, then run this script.'
        }
    } finally {
        $identity.Dispose()
    }
    if (-not $RunId) { $RunId = New-InstallerRunId }
    $runDir = Join-Path (Get-InstallerLogRoot) $RunId
    if ([IO.Directory]::Exists($runDir)) { throw 'This run ID already has a log directory. Start a new run.' }
    [void] [IO.Directory]::CreateDirectory($runDir)
    $script:RunLog = Join-Path $runDir 'run.log'
    Write-RunLog INFO "Mode: $Mode. Source: $PSScriptRoot"
    Write-RunLog INFO "Log directory: $runDir"
    if ($ForceInstall -and $Mode -ne 'Install') { throw '-ForceInstall only applies to Install mode.' }

    $packages = @(Read-Packages (Join-Path $PSScriptRoot 'Packages.psd1') $PackageId)
    if ($packages.Count -eq 0) { throw 'No packages enabled. Add one in the GUI or edit Packages.psd1, then run -Mode Plan.' }
    if ($Mode -ne 'Verify') {
        $installers = Join-Path $PSScriptRoot 'Installers'
        foreach ($package in $packages) {
            try { $package.Source = Resolve-PackageSource $package $installers } catch {
                throw "Preflight failed for '$($package.Id)': $($_.Exception.Message)"
            }
            $integrity = if ($package.Sha256) { 'SHA-256 matched' } else { 'SHA-256 not configured' }
            Write-RunLog INFO "$($package.Id): Preflight OK ($integrity): $($package.Source)"
        }
    }
    $exitCode = Invoke-Deployment $packages $Mode $runDir -Force:$ForceInstall
    Write-RunLog INFO "Finished mode $Mode with exit code $exitCode."
    exit $exitCode
} catch {
    $message = $_.Exception.Message
    try { Write-RunLog ERROR $message } catch {
        [Console]::Error.WriteLine("ERROR: $message (also unable to write the run log)")
    }
    exit 2
}
