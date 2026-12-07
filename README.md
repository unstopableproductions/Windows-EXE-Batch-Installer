# USB Windows Installer Template

Double-click `Open-Installer.bat` and approve the Windows administrator prompt. The **USB Software Installer** window will open in **Administrator mode**. You don't need to type a command to use the GUI, and approving the launch does not install any packages.

## Use the GUI

1. Extract the entire ZIP to the USB stick. To upgrade an earlier copy, extract it into a new location, then copy over your `Installers` folder contents, your customized `Packages.psd1` (if any), and your `GuiPackages` folder (if present). Keep your original copy until you've tested the update.
2. Double-click `Open-Installer.bat` inside `USB-Installer-Template`. Choose **Yes** on the Windows administrator prompt, or enter authorized administrator credentials if Windows requests them. There is no extra prompt if the launcher is already running as administrator. In the window, click **Installer folder** to open the folder for your approved installers and companion files.
3. Click **Add package**, then **Browse**. Choose an `.msi` or `.exe`, give it an ID, and pick how to confirm it installed: installed file, registry uninstall entry, or Windows service. MSI usually needs no extra options. For an EXE, copy the vendor-documented silent and no-restart switches for that installer. Save the package.
4. Choose the **Task** and **Package** from the dropdowns. Start with **Check installer files**, then choose **Install software**. The tasks run with the administrator permissions you approved when opening the window and do not need a separate terminal. Installation still asks for confirmation.

**Run details** shows the log as the task runs. If PowerShell fails before it can write a log, the window shows any error output it received. Use **Copy details** to copy the error text, or **Open logs** when a log folder is available. If Windows blocks the launcher itself, the organization's PowerShell or application-control policy still applies; the bundle does not bypass it.

| Task | What it does |
|---|---|
| **Check installer files** | Checks paths and optional hashes without installing. This is the default task. |
| **Install software** | Asks for confirmation, runs the selected installers, and verifies the result. Already-detected packages are skipped unless you select the reinstall checkbox. |
| **Verify installed software** | Checks for the expected file, registry entry, or service without launching any installers. |

Use **All enabled packages** or select a single package. Packages added through the GUI are saved as separate files in `GuiPackages\` on the USB stick; they do not overwrite `Packages.psd1`. GUI-created packages use one verification rule. For multiple rules, pinned hashes, or additional reboot codes, use `Packages.psd1`. To remove a GUI-created package from the list, move its matching `.json` out of `GuiPackages\`, then click **Refresh**. This removes the configuration only; it does not uninstall software. Back up that folder along with the USB contents.

## Command-line alternative

`Install.bat` is the Command Prompt entry point. It calls `Install.ps1`, the Windows PowerShell 5.1-compatible runner, and passes its exit code back unchanged. Both read `Packages.psd1` and any GUI-created package records. Manual packages run in manifest order; GUI packages follow in file-name order.

1. Extract the entire ZIP onto the USB stick. Put approved offline installers and any files they expect (CAB files, transforms, configuration files, etc.) under `Installers\`. Keep each vendor's directory structure intact. Spaces in paths are fine; avoid square brackets and backticks for compatibility with Windows PowerShell.
2. If configuring manually, edit `Packages.psd1`. For each package, set `Id`, `File`, and at least one `Verify` rule. For an EXE, set the vendor's silent and no-restart switches. Change `Enabled` to `$true` only after replacing the example values.
3. Open Command Prompt as administrator. Run `Plan` first; if it succeeds, run `Install`. Replace `E:` with the USB drive letter in these examples. The scripts themselves never need a fixed drive letter.

```bat
"E:\USB-Installer-Template\Install.bat" -Mode Plan
"E:\USB-Installer-Template\Install.bat" -Mode Install
echo %ERRORLEVEL%
```

To run the PowerShell entry point directly from an elevated native PowerShell window:

```powershell
& 'E:\USB-Installer-Template\Install.ps1' -Mode Plan
& 'E:\USB-Installer-Template\Install.ps1' -Mode Install
$LASTEXITCODE
```

Use `-PackageId my-app` with either command-line entry point to run the selected task for a single enabled package. The command-line launcher does not request elevation. Neither launcher bypasses PowerShell execution policy. If Windows blocks the scripts, have them signed or approved through your organization's normal deployment process. Open only trusted USB bundles, installers, and companion files.

## Package settings

| Setting | How to use it |
|---|---|
| `File` | Relative to `Installers\`, for example `Vendor App\Setup.exe`. Spaces are supported. The installer runs with its own folder as its working directory. |
| `Arguments` for MSI | Usually leave empty. The runner passes `/i "<package>" /qn /norestart /L*v "<log>"`. Use this field for documented extra properties/transforms only; do not repeat or override the built-in quiet, logging, or reboot options ([Microsoft msiexec reference](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/msiexec)). |
| `Arguments` for EXE | Set the vendor-documented command line for that specific release. The example uses `/VERYSILENT /SUPPRESSMSGBOXES /SP- /NORESTART /RESTARTEXITCODE=3010 /LOG="{LogPath}"` for Inno Setup only ([Inno Setup command-line reference](https://jrsoftware.org/inno-setup/documentation/topic_setupcmdline.htm)). Use any required vendor wait/offline options; there is no universal silent switch for EXEs. |
| Argument placeholders | `{LogPath}` becomes the package's local installer log path. `{PackageDir}` becomes the full installer directory path. Keep double quotes around substitutions where the vendor syntax permits, for example `TRANSFORMS="{PackageDir}\Site.mst"`. Use a single-quoted PowerShell string for the overall `Arguments` value. |
| `SuccessCodes`, `RebootRequiredCodes`, `RebootInitiatedCodes` | EXE only. By default `0` means success; reboot code lists default to empty. Add only documented vendor codes, with no duplicates across the lists. MSI uses `0`, `3010`, and `1641` respectively ([Windows Installer result codes](https://learn.microsoft.com/en-us/windows/win32/msi/error-codes)). |
| `CaptureOutput` | EXE only. Defaults to `$true` for separate `.stdout.log` and `.stderr.log` files. These may be empty for GUI installers. Set to `$false` if redirection interferes with a particular installer and use the vendor's logging switch where supported. |
| `Sha256` | Optional. Set it to the 64-character SHA-256 from a trusted source or approved software repository. A mismatch blocks the run before any installer is launched. This checks the main installer only, not files it may load. |
| `VerifyTimeoutSeconds` | Defaults to 30 seconds. After an ordinary installer success, the runner retries missing checks until this time elapses. Set `0` for a single check or raise the limit (up to 300 seconds) for a slow service. |

## Verification rules and restart behavior

- **`File`**: Set `Path` to the installed file, not the USB installer. A local absolute path or an environment-based path such as `%ProgramFiles%\Vendor\App.exe` works. For a 32-bit application on a 64-bit machine, use `%ProgramFiles(x86)%` if that is where the vendor installs it. Optional `MinVersion` compares the file's numeric version metadata.
- **`Uninstall`**: Set `Key` to the exact subkey name under `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall`, often the MSI product code including braces, not the product's display name. Both the 32-bit and 64-bit registry views are checked when available. Optional `MinVersion` compares the numeric `DisplayVersion`; use a different check for vendor versions with nonnumeric suffixes or prefixes.
- **`Service`**: Set `Name` to the Windows service name, not its display name. Use `Status = 'Running'` for a service that should run immediately, or `Status = 'Exists'` for an on-demand service.

All rules for a package must pass. Use a version check where possible: an existence-only rule may pass for an older installation. These built-in checks are intended for machine-wide installs; they do not check other users' per-user registrations.

- **`-Mode Plan`** validates the manifest, installer paths, and configured hashes. It does not launch installers or change installed software. Test the actual command line in a Windows VM before deploying to machines.
- **`-Mode Install`** preflights every enabled package before the first install. It skips packages that already pass all checks and stops at the first install or verification failure. Use `-ForceInstall` only if you want to run every enabled installer even when the checks already pass, subject to the same stop rules.
- **`-Mode Verify`** checks all enabled packages and reports any misses without launching anything. It needs the scripts and manifest but not the original installer files. It performs one check pass per package.
- **Restart required**: The runner does not restart the machine. If an installer reports a restart is required, the runner records any immediate check misses as deferred and stops before the next package. After restarting, rerun `-Mode Install` to process remaining packages; do not use `-ForceInstall` on that rerun unless you intend to reinstall earlier packages. Then use `-Mode Verify` for a final check. A vendor that initiates its own restart may interrupt logging; confirm the vendor's no-restart switch in your test VM.

## Logs and exit codes

Each run logs to `%ProgramData%\USB-Installer\Logs\<timestamp>-<id>\`. Start with `run.log` for the package name, stage, exact installer exit code, and verification result. Look at `<id>.installer.log` for MSI or supported vendor logs, and `<id>.stderr.log` / `<id>.stdout.log` for EXE output when enabled. Restrict access to the log directory if it will contain sensitive deployment details. Do not place passwords or keys in installer arguments because native logs may record them.

| Exit code | Meaning |
|---:|---|
| `0` | Plan succeeded, all verification passed, or installation completed with all packages verified or skipped as already verified. |
| `1` | Installer launch failed or the installer returned an unaccepted exit code. Find the original vendor code in `run.log` if available. |
| `2` | Setup, elevation, configuration, preflight, or logging error. If logging could not start, check the console. |
| `3` | Verification did not pass. |
| `3010` | Installer reported a restart is required; the run stopped and verification may be pending. |
| `1641` | Installer reported it initiated a restart; the run stopped if the process had time to return. |

An error before PowerShell can start the script, such as a policy denial or invalid parameter syntax, can return a host exit code instead of one of the runner's own codes. To smoke-test a deployment, use a disposable Windows VM: check a missing file with `Plan`, run a known-good install from a USB folder with spaces, rerun to confirm it is skipped, verify a deliberately wrong detection rule returns `3`, and exercise any vendor-specific reboot code before using the bundle on production machines.
