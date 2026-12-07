function ConvertFrom-PackageJsonValue {
    param($Value)
    if ($Value -is [pscustomobject]) {
        $data = @{}
        foreach ($property in $Value.PSObject.Properties) {
            $data[$property.Name] = ConvertFrom-PackageJsonValue $property.Value
        }
        return $data
    }
    if ($Value -is [array]) {
        $items = @(
            foreach ($element in $Value) {
                $converted = ConvertFrom-PackageJsonValue $element
                ,$converted
            }
        )
        return ,$items
    }
    if ($Value -is [long] -and $Value -ge [int]::MinValue -and $Value -le [int]::MaxValue) {
        return [int] $Value
    }
    return $Value
}

function Test-PackageId {
    param([string] $Id)
    return ($Id -match '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')
}

function ConvertTo-ComparableVersion {
    param([string] $Text)
    $parsed = $null
    if (-not [version]::TryParse($Text, [ref] $parsed)) {
        throw "Expected a numeric version with 2 to 4 parts, got '$Text'."
    }
    return [version]::new($parsed.Major, $parsed.Minor, [Math]::Max(0, $parsed.Build), [Math]::Max(0, $parsed.Revision))
}

function Get-Checks {
    param([hashtable] $Entry)
    if ($null -eq $Entry['Verify'] -or @($Entry['Verify']).Count -eq 0) {
        throw 'At least one Verify check is required.'
    }
    foreach ($rule in @($Entry['Verify'])) {
        if ($rule -isnot [hashtable]) { throw 'Each Verify check must be a record.' }
        $type = [string] $rule['Type']
        $minimum = $null
        if ($rule.ContainsKey('MinVersion')) {
            $minimum = ConvertTo-ComparableVersion ([string] $rule['MinVersion'])
        }
        $target = ''
        $status = ''
        switch ($type) {
            'File' {
                $target = [Environment]::ExpandEnvironmentVariables([string] $rule['Path'])
                if ($target -notmatch '^[A-Za-z]:[\\/]' -or $target -match '%[^%]+%') {
                    throw "File check requires a local absolute path with defined environment variables: '$target'."
                }
            }
            'Uninstall' {
                $target = [string] $rule['Key']
                if ([string]::IsNullOrWhiteSpace($target) -or $target -match '[\\/]') {
                    throw 'Enter the exact Uninstall registry subkey name, not a full path.'
                }
            }
            'Service' {
                $target = [string] $rule['Name']
                if ([string]::IsNullOrWhiteSpace($target) -or $target -match '[*?\[\]]') {
                    throw 'Enter the exact service name without wildcards.'
                }
                $status = if ($rule.ContainsKey('Status')) { [string] $rule['Status'] } else { 'Exists' }
                if ($status -notin @('Exists', 'Running') -or $null -ne $minimum) {
                    throw 'Service supports Status = Exists or Running, and does not support MinVersion.'
                }
            }
            default { throw "Unknown verification type '$type'. Use File, Uninstall, or Service." }
        }
        [pscustomobject] @{ Type = $type; Target = $target; Minimum = $minimum; Status = $status }
    }
}

function Get-InstallerRelativePath {
    param([string] $Installers, [string] $File)
    if (-not $File) { throw 'Browse to an installer file to continue.' }
    $separators = [char[]] @([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $prefix = [IO.Path]::GetFullPath($Installers).TrimEnd($separators) + [IO.Path]::DirectorySeparatorChar
    $absolute = [IO.Path]::GetFullPath($File)
    if (-not $absolute.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Copy the installer and its companion files into the Installers folder before adding the package.'
    }
    if ([IO.Path]::GetExtension($absolute) -notin @('.exe', '.msi') -or -not [IO.File]::Exists($absolute)) {
        throw 'Select an existing .exe or .msi file.'
    }
    if ($absolute -match '[\[\]`]') { throw 'Use a path without square brackets or backticks.' }
    return $absolute.Substring($prefix.Length)
}

function New-GuiPackageRecord {
    param(
        [string] $Id, [string] $RelativeFile, [string] $Arguments, [string] $RestartCode,
        [string] $Check, [string] $Target, [string] $Minimum
    )
    if (-not (Test-PackageId $Id)) { throw 'Enter a package ID using letters, numbers, hyphens, or underscores, starting with a letter or number.' }
    $extension = [IO.Path]::GetExtension($RelativeFile)
    if ($extension -notin @('.exe', '.msi')) { throw 'Select an .exe or .msi installer.' }
    $rule = switch ($Check) {
        'File' { @{ Type = 'File'; Path = $Target } }
        'Uninstall' { @{ Type = 'Uninstall'; Key = $Target } }
        'ServiceExists' { @{ Type = 'Service'; Name = $Target; Status = 'Exists' } }
        'ServiceRunning' { @{ Type = 'Service'; Name = $Target; Status = 'Running' } }
        default { throw 'Choose how to verify the installation.' }
    }
    if ($Minimum -and $Check -in @('File', 'Uninstall')) { $rule['MinVersion'] = $Minimum }
    $record = @{ Enabled = $true; Id = $Id; File = $RelativeFile; Arguments = $Arguments; Verify = @($rule) }
    if ($extension -eq '.exe') {
        if ([string]::IsNullOrWhiteSpace($Arguments)) { throw 'Enter the EXE vendor''s documented quiet and no-restart switches.' }
        if ($RestartCode) {
            $numeric = 0
            if (-not [int]::TryParse($RestartCode, [ref] $numeric) -or $numeric -eq 0) {
                throw 'The restart-required exit code must be a nonzero whole number. Leave it blank if unknown.'
            }
            $record['RebootRequiredCodes'] = @($numeric)
        }
    }
    $null = Get-Checks $record
    return $record
}

function Read-PackageEntries {
    param([string] $Manifest)
    $config = Import-PowerShellDataFile -LiteralPath $Manifest
    if ($null -eq $config['Packages']) { throw 'Packages.psd1 must define Packages.' }
    foreach ($entry in @($config['Packages'])) { $entry }

    $saved = Join-Path ([IO.Path]::GetDirectoryName($Manifest)) 'GuiPackages'
    if (-not [IO.Directory]::Exists($saved)) { return }
    foreach ($file in ([IO.Directory]::EnumerateFiles($saved, '*.json') | Sort-Object)) {
        try {
            $json = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($file)) -ErrorAction Stop
            $entry = ConvertFrom-PackageJsonValue $json
            if ($entry -isnot [hashtable] -or $entry['Id'] -ne [IO.Path]::GetFileNameWithoutExtension($file)) {
                throw 'The JSON must contain one package and its Id must match the file name.'
            }
            $entry
        } catch {
            throw "Cannot read '$([IO.Path]::GetFileName($file))': $($_.Exception.Message)"
        }
    }
}

function Get-EnabledPackageEntries {
    param([string] $Manifest)
    $ids = @{}
    foreach ($entry in @(Read-PackageEntries $Manifest)) {
        if ($entry -isnot [hashtable] -or $entry['Enabled'] -isnot [bool]) {
            throw 'Every package must be a record with Enabled set to true or false.'
        }
        if (-not $entry['Enabled']) { continue }
        $id = [string] $entry['Id']
        if (-not (Test-PackageId $id) -or $ids.ContainsKey($id)) {
            throw "Package Id '$id' is invalid or duplicated."
        }
        $ids[$id] = $true
        $entry
    }
}

function Add-GuiPackageEntry {
    param([string] $Manifest, [hashtable] $Entry)
    $id = [string] $Entry['Id']
    if (-not (Test-PackageId $id)) {
        throw 'Use 1-64 letters, numbers, hyphens, or underscores, starting with a letter or number.'
    }
    foreach ($existing in @(Read-PackageEntries $Manifest)) {
        if ($existing -is [hashtable] -and $existing['Id'] -eq $id) {
            throw "Package ID '$id' is already in use. Choose a different ID."
        }
    }
    $saved = Join-Path ([IO.Path]::GetDirectoryName($Manifest)) 'GuiPackages'
    [void] [IO.Directory]::CreateDirectory($saved)
    $target = Join-Path $saved ($id + '.json')
    $temporary = Join-Path $saved ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $json = ConvertTo-Json -InputObject $Entry -Depth 8
        [IO.File]::WriteAllText($temporary, $json, [Text.UTF8Encoding]::new($false))
        # Move within the same folder and never replace an existing configuration.
        [IO.File]::Move($temporary, $target)
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-InstallerLogRoot {
    $programData = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
    if (-not $programData) { throw 'Could not locate ProgramData for the log directory.' }
    return (Join-Path $programData 'USB-Installer\Logs')
}

function New-InstallerRunId {
    return ('{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8))
}
