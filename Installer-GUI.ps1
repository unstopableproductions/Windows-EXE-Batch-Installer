#Requires -Version 5.1
param([switch] $ElevatedLaunch)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

function New-ElevatedGuiStartInfo {
    param([string] $PowerShellPath, [string] $ScriptPath, [string] $WorkingDirectory)
    if ($ScriptPath -match '["\x00-\x1f]') { throw 'The GUI script path contains an unsupported character.' }
    $arguments = '-NoLogo -NoProfile -STA -File "{0}" -ElevatedLaunch' -f $ScriptPath
    $info = [Diagnostics.ProcessStartInfo]::new($PowerShellPath, $arguments)
    $info.UseShellExecute = $true
    $info.Verb = 'runas'
    $info.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $info.WorkingDirectory = $WorkingDirectory
    return $info
}

function Start-AdminGui {
    param([Diagnostics.ProcessStartInfo] $StartInfo)
    try {
        $child = [Diagnostics.Process]::Start($StartInfo)
    } catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 1223) {
            [void] [System.Windows.MessageBox]::Show(
                'Administrator approval was canceled. No installers were started. Open the installer again when ready.',
                'USB Software Installer', 'OK', 'Information'
            )
            return 0
        }
        throw "Windows could not open the administrator window: $($cause.Message)"
    }
    if ($null -eq $child) { throw 'Windows did not return an administrator process.' }
    try {
        $child.WaitForExit()
        $code = $child.ExitCode
    } finally { $child.Dispose() }
    # The elevated GUI reports its own handled startup errors (exit 2).
    if ($code -ne 0 -and $code -ne 2) {
        throw "Windows PowerShell stopped before the administrator window could finish (exit $code). Make sure the entire ZIP is extracted and your organization's policy allows the scripts in this folder."
    }
    return 0
}

function Get-WorkerArguments {
    param(
        [string] $ScriptPath,
        [ValidateSet('Plan', 'Install', 'Verify')][string] $Mode,
        [ValidatePattern('\A[0-9]{8}-[0-9]{6}-[a-f0-9]{8}\z')][string] $RunId,
        [string] $PackageId,
        [switch] $Force
    )
    if ($ScriptPath -match '["\x00-\x1f]') { throw 'The script path contains an unsupported character.' }
    $arguments = '-NoLogo -NoProfile -NonInteractive -File "{0}" -Mode {1} -RunId {2}' -f $ScriptPath, $Mode, $RunId
    if ($PackageId) {
        if (-not (Test-PackageId $PackageId)) { throw 'Invalid package ID.' }
        $arguments += " -PackageId $PackageId"
    }
    if ($Force -and $Mode -eq 'Install') { $arguments += ' -ForceInstall' }
    return $arguments
}

function Start-CapturedWorker {
    param([string] $PowerShellPath, [string] $Arguments, [string] $WorkingDirectory)
    $info = [Diagnostics.ProcessStartInfo]::new($PowerShellPath, $Arguments)
    $info.WorkingDirectory = $WorkingDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    if ($null -eq $process) { throw 'Windows did not return an installer process.' }
    return [pscustomobject] @{
        Process = $process
        Output = $process.StandardOutput.ReadToEndAsync()
        ErrorOutput = $process.StandardError.ReadToEndAsync()
        ExitedAt = $null
    }
}

function Get-CapturedText {
    param($Task)
    if ($Task.Status -ne [Threading.Tasks.TaskStatus]::RanToCompletion) { return '' }
    $content = ($Task.Result -replace '\x1b\[[0-?]*[ -/]*[@-~]', '').Trim()
    if ($content.Length -gt 64000) { return "[Showing the end of this output.]`r`n" + $content.Substring($content.Length - 64000) }
    return $content
}

function Format-RunDetails {
    param([string] $LogText, [string] $Output, [string] $ErrorOutput, [string] $LogError)
    $sections = @(
        if ($LogText) { $LogText.TrimEnd() }
        elseif ($Output) { "PowerShell output:`r`n$Output" }
        if ($ErrorOutput) { "PowerShell error output:`r`n$ErrorOutput" }
        if ($LogError) { $LogError }
        if (-not ($LogText -or $Output -or $ErrorOutput -or $LogError)) {
            'Windows PowerShell exited without producing a run log or diagnostic output.'
        }
    )
    return ($sections -join "`r`n`r`n")
}

function Get-RunResult {
    param([int] $Code, [string] $Mode, [bool] $HasLog)
    if (-not $HasLog) {
        return [pscustomobject] @{
            Text = "Run log unavailable (exit $Code)."
            Hint = 'Any startup or policy error returned by PowerShell is shown here. Use Copy details if you need to share it.'
            Tone = 'Error'
        }
    }
    $text = ''
    $hint = ''
    $tone = 'Error'
    switch ($Code) {
        0 {
            $tone = 'Success'
            switch ($Mode) {
                'Plan' { $text = 'Installer file checks passed.'; $hint = 'No software was installed.' }
                'Verify' { $text = 'Verification passed.'; $hint = 'No software was installed.' }
                'Install' { $text = 'Installation and verification complete.' }
            }
        }
        1 { $text = 'An installer failed (exit 1).'; $hint = 'Check the run details for the vendor exit code.' }
        2 { $text = 'Setup or preflight failed (exit 2).'; $hint = 'Check the run details for the cause.' }
        3 { $text = 'Verification did not pass (exit 3).'; $hint = 'Check the run details for the missing file, registry entry, or service.' }
        3010 { $tone = 'Warning'; $text = 'Restart needed (exit 3010).'; $hint = 'Restart Windows, then run the installation again to finish remaining packages.' }
        1641 { $tone = 'Warning'; $text = 'Installer initiated a restart (exit 1641).'; $hint = 'Resume after Windows restarts.' }
        default { $text = "Run ended with exit $Code."; $hint = 'Check the run details.' }
    }
    return [pscustomobject] @{ Text = $text; Hint = $hint; Tone = $tone }
}

function Get-GuiLogTail {
    param([string] $Path)
    if (-not [IO.File]::Exists($Path)) { return '' }
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $true)
        try {
            if ($stream.Length -gt 65536) {
                [void] $stream.Seek(-65536, [IO.SeekOrigin]::End)
                [void] $reader.ReadLine()
                return "[Showing the end of the log. Open logs for the full file.]`r`n" + $reader.ReadToEnd()
            }
            return $reader.ReadToEnd()
        } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Read-WindowLayout {
    param([string] $File)
    $document = [xml] [IO.File]::ReadAllText((Join-Path $script:Root $File))
    $reader = [System.Xml.XmlNodeReader]::new($document)
    try { return [System.Windows.Markup.XamlReader]::Load($reader) } finally { $reader.Dispose() }
}

function Get-WindowControls {
    param($Window, [string[]] $Names)
    $controls = @{}
    foreach ($name in $Names) {
        $control = $Window.FindName($name)
        if ($null -eq $control) { throw "Window layout is missing '$name'." }
        $controls[$name] = $control
    }
    return $controls
}

function Add-Choice {
    param($Picker, [string] $Value, [string] $Label)
    $item = [System.Windows.Controls.ComboBoxItem]::new()
    $item.Tag = $Value
    $item.Content = $Label
    [void] $Picker.Items.Add($item)
}

function Set-Status {
    param([string] $Text, [string] $Tone = 'Normal')
    $brush = switch ($Tone) {
        'Error' { [System.Windows.Media.Brushes]::Firebrick }
        'Success' { [System.Windows.Media.Brushes]::DarkGreen }
        'Warning' { [System.Windows.Media.Brushes]::DarkGoldenrod }
        default { [System.Windows.Media.Brushes]::MidnightBlue }
    }
    $script:Ui.StatusText.Foreground = $brush
    $script:Ui.StatusText.Text = $Text
}

function Show-UiError {
    param($Owner, [string] $Message)
    [void] [System.Windows.MessageBox]::Show($Owner, $Message, 'USB Software Installer', 'OK', 'Warning')
}

function Set-TaskState {
    $action = [string] $script:Ui.ActionPicker.SelectedValue
    switch ($action) {
        'Plan' {
            $script:Ui.ActionHint.Text = 'Check that installer files are present and that any configured hashes match. Nothing is installed.'
            $script:Ui.RunButton.Content = '_Check installer files'
        }
        'Install' {
            $script:Ui.ActionHint.Text = 'Run the selected installers and check that they installed. Packages already detected are skipped by default.'
            $script:Ui.RunButton.Content = '_Install selected software'
        }
        'Verify' {
            $script:Ui.ActionHint.Text = 'Check whether the selected software is already installed. Nothing is installed.'
            $script:Ui.RunButton.Content = '_Verify installed software'
        }
    }
    $script:Ui.ForceCheck.Visibility = if ($action -eq 'Install') { 'Visible' } else { 'Collapsed' }
    if ($action -ne 'Install') { $script:Ui.ForceCheck.IsChecked = $false }
    $ready = $null -eq $script:Worker
    $script:Ui.RunButton.IsEnabled = $ready -and $script:PackageCount -gt 0 -and $script:Ui.PackagePicker.SelectedIndex -ge 0
    $script:Ui.ActionPicker.IsEnabled = $ready
    $script:Ui.PackagePicker.IsEnabled = $ready -and $script:PackageCount -gt 0
    $script:Ui.AddButton.IsEnabled = $ready
    $script:Ui.RefreshButton.IsEnabled = $ready
    $script:Ui.ForceCheck.IsEnabled = $ready
    $script:Ui.Progress.Visibility = if ($ready) { 'Collapsed' } else { 'Visible' }
    $script:Ui.LogsButton.IsEnabled = [IO.Directory]::Exists($script:LogRoot)
}

function Update-PackageList {
    param([string] $SelectId)
    $picker = $script:Ui.PackagePicker
    $script:PackageCount = 0
    $picker.Items.Clear()
    try {
        $entries = @(Get-EnabledPackageEntries $script:Manifest)
        if ($entries.Count -gt 0) {
            Add-Choice $picker '' 'All enabled packages'
            foreach ($entry in $entries) {
                $label = '{0}  |  {1}' -f $entry['Id'], [IO.Path]::GetFileName([string] $entry['File'])
                Add-Choice $picker ([string] $entry['Id']) $label
            }
            $script:PackageCount = $entries.Count
            $picker.SelectedIndex = 0
            if ($SelectId -and @($entries | Where-Object { $_['Id'] -eq $SelectId }).Count) { $picker.SelectedValue = $SelectId }
            $script:Ui.CatalogHint.Text = "$($entries.Count) enabled package(s)"
            Set-Status 'Ready'
        } else {
            Add-Choice $picker '' 'No enabled packages'
            $picker.SelectedIndex = 0
            $script:Ui.CatalogHint.Text = 'Select Add package to get started.'
            Set-Status 'Waiting for a package'
        }
    } catch {
        $script:Ui.CatalogHint.Text = 'Package list could not be loaded.'
        Set-Status 'Package settings need attention.' 'Error'
        $script:Ui.LogBox.Text = $_.Exception.Message
    }
    Set-TaskState
}

function Open-LocalFolder {
    param([string] $Path)
    $windows = [Environment]::GetFolderPath([Environment+SpecialFolder]::Windows)
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $windows 'explorer.exe'), ('"{0}"' -f $Path))
    $info.UseShellExecute = $true
    $opened = [Diagnostics.Process]::Start($info)
    if ($null -ne $opened) { $opened.Dispose() }
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally { $identity.Dispose() }
}

function Start-InstallerRun {
    if ($null -ne $script:Worker -or $script:PackageCount -eq 0) { return }
    $mode = [string] $script:Ui.ActionPicker.SelectedValue
    $packageId = [string] $script:Ui.PackagePicker.SelectedValue
    $force = $mode -eq 'Install' -and $script:Ui.ForceCheck.IsChecked -eq $true
    if ($mode -eq 'Install') {
        $which = if ($packageId) { "package '$packageId'" } else { 'all enabled packages in order' }
        $message = "Install $which from this USB folder?"
        if ($force) { $message += "`n`nReinstall is enabled. Already detected packages will run again." }
        $answer = [System.Windows.MessageBox]::Show($script:MainWindow, $message, 'Confirm installation', 'YesNo', 'Question', 'No')
        if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }
    }
    try {
        $runId = New-InstallerRunId
        $runFolder = Join-Path $script:LogRoot $runId
        $runner = Join-Path $script:Root 'Install.ps1'
        if (-not [IO.File]::Exists($runner)) { throw 'Install.ps1 is missing. Extract the entire ZIP again.' }
        $argsLine = Get-WorkerArguments $runner $mode $runId $packageId -Force:$force
        $script:Ui.LogBox.Text = 'Starting PowerShell. Run details and any startup errors will appear here.'
        $script:Worker = Start-CapturedWorker $script:WindowsPowerShell $argsLine $script:Root
        $script:RunFolder = $runFolder
        $script:RunMode = $mode
        Set-Status 'Running. Keep the USB stick connected.'
        $script:Timer.Start()
    } catch {
        Set-Status 'Could not start the run.' 'Error'
        $script:Ui.LogBox.Text = $_.Exception.GetBaseException().Message
    }
    Set-TaskState
}

function Update-InstallerRun {
    if ($null -eq $script:Worker) { return }
    $worker = $script:Worker
    $path = Join-Path $script:RunFolder 'run.log'
    $finished = $worker.Process.HasExited
    $preview = ''
    $logError = ''
    try {
        $preview = Get-GuiLogTail $path
        if ($preview -and $preview -ne $script:Ui.LogBox.Text) {
            $script:Ui.LogBox.Text = $preview
            $script:Ui.LogBox.ScrollToEnd()
        }
    } catch [IO.IOException] {
        # A writer may briefly hold the file. The next tick will try again.
        $logError = "Could not read the run log: $($_.Exception.Message)"
    } catch [UnauthorizedAccessException] {
        $logError = "Could not read the run log: $($_.Exception.Message)"
    }
    if ($finished) {
        if ($null -eq $worker.ExitedAt) { $worker.ExitedAt = [DateTime]::UtcNow }
        # Wait briefly for both streams; a vendor subprocess could hold a pipe open longer.
        if ((-not $worker.Output.IsCompleted -or -not $worker.ErrorOutput.IsCompleted) -and
            ([DateTime]::UtcNow - $worker.ExitedAt).TotalSeconds -lt 2) { return }
        $script:Timer.Stop()
        try {
            $code = $worker.Process.ExitCode
            $details = Format-RunDetails $preview (Get-CapturedText $worker.Output) (Get-CapturedText $worker.ErrorOutput) $logError
            $result = Get-RunResult $code $script:RunMode (-not [string]::IsNullOrWhiteSpace($preview))
        } finally {
            $worker.Process.Dispose()
            $script:Worker = $null
            Set-TaskState
        }
        Set-Status $result.Text $result.Tone
        $script:Ui.LogBox.Text = $details
        if ($result.Hint) { $script:Ui.LogBox.AppendText("`r`n`r`n" + $result.Hint) }
        $script:Ui.LogBox.ScrollToEnd()
    } elseif (-not $script:Ui.LogsButton.IsEnabled -and [IO.Directory]::Exists($script:LogRoot)) {
        $script:Ui.LogsButton.IsEnabled = $true
    }
}

function Update-VerificationEditor {
    $controls = $script:Editor.Controls
    $check = [string] $controls.CheckPicker.SelectedValue
    $controls.VersionRow.Visibility = if ($check -in @('File', 'Uninstall')) { 'Visible' } else { 'Collapsed' }
    switch ($check) {
        'File' {
            $controls.TargetLabel.Content = 'Installed file _path'
            $controls.TargetHint.Text = 'Enter the installed path, not the setup file. Example: %ProgramFiles%\Vendor\App.exe'
        }
        'Uninstall' {
            $controls.TargetLabel.Content = 'Uninstall sub_key name'
            $controls.TargetHint.Text = 'Use the exact registry subkey name under HKLM Uninstall, often the MSI product code in braces.'
        }
        default {
            $controls.TargetLabel.Content = 'Windows service _name'
            $controls.TargetHint.Text = 'Enter the exact service name shown in its properties, not its display name.'
        }
    }
}

function Select-EditorInstaller {
    $fileDialog = [Microsoft.Win32.OpenFileDialog]::new()
    $fileDialog.Title = 'Choose an installer from the USB Installers folder'
    $fileDialog.Filter = 'Installers (*.exe;*.msi)|*.exe;*.msi|MSI packages (*.msi)|*.msi|EXE installers (*.exe)|*.exe'
    $fileDialog.InitialDirectory = $script:Installers
    $fileDialog.CheckFileExists = $true
    if ($fileDialog.ShowDialog($script:Editor.Window) -ne $true) { return }
    try {
        $relative = Get-InstallerRelativePath $script:Installers $fileDialog.FileName
        $controls = $script:Editor.Controls
        $isExe = [IO.Path]::GetExtension($relative) -eq '.exe'
        if ($controls.InstallerPath.Text -ne $fileDialog.FileName) {
            $controls.ArgumentsBox.Text = ''
            $controls.RestartCodeBox.Text = ''
        }
        $controls.InstallerPath.Text = $fileDialog.FileName
        $controls.FileHint.Text = "USB-relative file: $relative"
        if (-not $controls.PackageIdBox.Text) {
            $base = ([IO.Path]::GetFileNameWithoutExtension($relative) -replace '[^a-zA-Z0-9_-]+', '-').Trim([char[]] '-_')
            if (-not $base) { $base = 'package' }
            if ($base.Length -gt 55) { $base = $base.Substring(0, 55) }
            $used = @(Read-PackageEntries $script:Manifest | ForEach-Object { [string] $_['Id'] })
            $id = $base
            $index = 2
            while ($id -in $used) { $id = "$base-$index"; $index++ }
            $controls.PackageIdBox.Text = $id
        }
        $controls.InnoButton.IsEnabled = $isExe
        $controls.ExeRestartRow.Visibility = if ($isExe) { 'Visible' } else { 'Collapsed' }
        if ($isExe) {
            $controls.ArgumentsLabel.Content = 'EXE silent _options (required)'
            $controls.ArgumentsHint.Text = 'Use the quiet and no-restart switches documented for this exact EXE. The Inno example is only for Inno Setup.'
        } else {
            $controls.ArgumentsLabel.Content = 'Extra MSI _options (optional)'
            $controls.ArgumentsHint.Text = 'Leave blank for a normal silent install. Add only vendor properties or transforms, not quiet or reboot switches.'
        }
    } catch { Show-UiError $script:Editor.Window $_.Exception.Message }
}

function Save-EditorPackage {
    $controls = $script:Editor.Controls
    try {
        $file = Get-InstallerRelativePath $script:Installers $controls.InstallerPath.Text
        $record = New-GuiPackageRecord $controls.PackageIdBox.Text.Trim() $file $controls.ArgumentsBox.Text.Trim() `
            $controls.RestartCodeBox.Text.Trim() ([string] $controls.CheckPicker.SelectedValue) `
            $controls.TargetBox.Text.Trim() $controls.VersionBox.Text.Trim()
        Add-GuiPackageEntry $script:Manifest $record
        $script:Editor.SavedId = $record['Id']
        $script:Editor.Window.DialogResult = $true
    } catch { Show-UiError $script:Editor.Window $_.Exception.Message }
}

function Show-PackageEditor {
    try {
        [void] [IO.Directory]::CreateDirectory($script:Installers)
        $window = Read-WindowLayout 'AddPackageWindow.xaml'
        $window.Owner = $script:MainWindow
        $controls = Get-WindowControls $window @(
            'SaveButton', 'BrowseButton', 'InstallerPath', 'FileHint', 'PackageIdBox', 'InnoButton',
            'ArgumentsLabel', 'ArgumentsBox', 'ArgumentsHint', 'ExeRestartRow', 'RestartCodeBox',
            'CheckPicker', 'TargetLabel', 'TargetBox', 'TargetHint', 'VersionRow', 'VersionBox'
        )
        $script:Editor = @{ Window = $window; Controls = $controls; SavedId = '' }
        $controls.CheckPicker.SelectedValuePath = 'Tag'
        Add-Choice $controls.CheckPicker 'File' 'Installed file exists / meets a version'
        Add-Choice $controls.CheckPicker 'Uninstall' 'Uninstall registry entry exists / meets a version'
        Add-Choice $controls.CheckPicker 'ServiceExists' 'Windows service exists'
        Add-Choice $controls.CheckPicker 'ServiceRunning' 'Windows service is running'
        $controls.CheckPicker.Add_SelectionChanged({ Update-VerificationEditor })
        $controls.CheckPicker.SelectedIndex = 0
        $controls.BrowseButton.Add_Click({ Select-EditorInstaller })
        $controls.InnoButton.Add_Click({
            $script:Editor.Controls.ArgumentsBox.Text = '/VERYSILENT /SUPPRESSMSGBOXES /SP- /NORESTART /RESTARTEXITCODE=3010 /LOG="{LogPath}"'
            $script:Editor.Controls.RestartCodeBox.Text = '3010'
        })
        $controls.SaveButton.Add_Click({ Save-EditorPackage })
        if ($window.ShowDialog() -eq $true) {
            Update-PackageList $script:Editor.SavedId
            $script:Ui.ActionPicker.SelectedValue = 'Plan'
            if ($script:PackageCount -gt 0) {
                Set-Status "Added '$($script:Editor.SavedId)'. Check the installer files next." 'Success'
            }
        }
    } catch { Show-UiError $script:MainWindow $_.Exception.Message } finally { $script:Editor = $null }
}

try {
    if ($env:OS -ne 'Windows_NT') { throw 'This GUI requires Windows.' }
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        throw 'Open the GUI with Open-Installer.bat to use native Windows PowerShell.'
    }
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Open the GUI with Open-Installer.bat to use STA mode.' }
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    $script:Root = $PSScriptRoot
    $script:WindowsPowerShell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Administrator)) {
        if ($ElevatedLaunch) { throw 'Windows opened the GUI without administrator rights. No installers were started.' }
        $launch = New-ElevatedGuiStartInfo $script:WindowsPowerShell $PSCommandPath $script:Root
        exit (Start-AdminGui $launch)
    }
    . (Join-Path $script:Root 'PackageCatalog.ps1')
    $script:Manifest = Join-Path $script:Root 'Packages.psd1'
    $script:Installers = Join-Path $script:Root 'Installers'
    $script:LogRoot = Get-InstallerLogRoot
    $script:Worker = $null
    $script:Editor = $null
    $script:RunFolder = ''
    $script:RunMode = ''
    $script:PackageCount = 0
    $script:MainWindow = Read-WindowLayout 'InstallerWindow.xaml'
    $script:Ui = Get-WindowControls $script:MainWindow @(
        'ActionPicker', 'PackagePicker', 'ActionHint', 'ForceCheck', 'RefreshButton', 'FolderButton',
        'AddButton', 'CatalogHint', 'LogBox', 'RunButton', 'LogsButton', 'CopyButton', 'StatusText', 'Progress'
    )
    foreach ($picker in @($script:Ui.ActionPicker, $script:Ui.PackagePicker)) {
        $picker.SelectedValuePath = 'Tag'
        $picker.Add_SelectionChanged({ Set-TaskState })
    }
    Add-Choice $script:Ui.ActionPicker 'Plan' 'Check installer files'
    Add-Choice $script:Ui.ActionPicker 'Install' 'Install software'
    Add-Choice $script:Ui.ActionPicker 'Verify' 'Verify installed software'
    $script:Ui.ActionPicker.SelectedIndex = 0
    $script:Ui.LogBox.Text = 'Choose a task and package. The latest run log will appear here.'
    Update-PackageList
    $script:Timer = [System.Windows.Threading.DispatcherTimer]::new()
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(750)
    $script:Timer.Add_Tick({
        try { Update-InstallerRun } catch {
            Set-Status 'Could not update run details.' 'Error'
            $script:Ui.LogBox.Text = $_.Exception.Message
        }
    })
    $script:Ui.RunButton.Add_Click({ Start-InstallerRun })
    $script:Ui.AddButton.Add_Click({ Show-PackageEditor })
    $script:Ui.RefreshButton.Add_Click({ Update-PackageList ([string] $script:Ui.PackagePicker.SelectedValue) })
    $script:Ui.FolderButton.Add_Click({
        try {
            [void] [IO.Directory]::CreateDirectory($script:Installers)
            Open-LocalFolder $script:Installers
        } catch { Show-UiError $script:MainWindow $_.Exception.Message }
    })
    $script:Ui.LogsButton.Add_Click({
        try {
            $folder = if ([IO.Directory]::Exists($script:RunFolder)) { $script:RunFolder } else { $script:LogRoot }
            Open-LocalFolder $folder
        } catch { Show-UiError $script:MainWindow $_.Exception.Message }
    })
    $script:Ui.CopyButton.Add_Click({
        try {
            $copy = $script:Ui.StatusText.Text + "`r`n`r`n" + $script:Ui.LogBox.Text
            [System.Windows.Clipboard]::SetText($copy)
            $script:Ui.CopyButton.ToolTip = 'Copied the current status and run details.'
        } catch { Show-UiError $script:MainWindow 'Could not copy automatically. Select the text in Run details and press Ctrl+C.' }
    })
    $script:MainWindow.Add_Closing({
        param($sender, $eventArgs)
        if ($null -ne $script:Worker) {
            $eventArgs.Cancel = $true
            Show-UiError $script:MainWindow 'Wait for the current run to finish before closing this window.'
        }
    })
    [void] $script:MainWindow.ShowDialog()
    $script:Timer.Stop()
    exit 0
} catch {
    $message = $_.Exception.Message
    [Console]::Error.WriteLine("ERROR: $message")
    if ('System.Windows.MessageBox' -as [type]) {
        [void] [System.Windows.MessageBox]::Show($message, 'USB Software Installer', 'OK', 'Error')
    }
    exit 2
}
