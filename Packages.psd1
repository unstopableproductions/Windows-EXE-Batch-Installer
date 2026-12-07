@{
    # Packages run in this order. Enable only after replacing the example values.
    # File is relative to the Installers folder, not to the current directory.
    Packages = @(
        @{
            Enabled = $false
            Id = 'example-msi'
            File = 'Vendor MSI\Example App.msi'
            Arguments = ''                    # Optional MSI properties/transforms only
            Sha256 = ''                       # Optional trusted 64-character SHA-256
            VerifyTimeoutSeconds = 30
            Verify = @(
                @{
                    Type = 'Uninstall'
                    Key = '{11111111-2222-3333-4444-555555555555}'
                    MinVersion = '1.2.0'
                }
                @{
                    Type = 'File'
                    Path = '%ProgramFiles%\Example Vendor\Example App\App.exe'
                    MinVersion = '1.2.0'
                }
            )
        }
        @{
            Enabled = $false
            Id = 'example-inno'
            File = 'Vendor EXE\Example Agent Setup.exe'
            # These are Inno Setup switches, not generic EXE switches.
            Arguments = '/VERYSILENT /SUPPRESSMSGBOXES /SP- /NORESTART /RESTARTEXITCODE=3010 /LOG="{LogPath}"'
            Sha256 = ''
            SuccessCodes = @(0)
            RebootRequiredCodes = @(3010)
            RebootInitiatedCodes = @()
            CaptureOutput = $true
            VerifyTimeoutSeconds = 45
            Verify = @(
                @{
                    Type = 'Service'
                    Name = 'ExampleAgent'     # Service name, not display name
                    Status = 'Running'       # Running, or Exists for an on-demand service
                }
            )
        }
    )
}
