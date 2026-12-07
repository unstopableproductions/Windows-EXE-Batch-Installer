@echo off
setlocal EnableExtensions DisableDelayedExpansion

rem Use native Windows PowerShell even when launched by a 32-bit cmd.exe.
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"

if not exist "%PS%" (
    >&2 echo ERROR: Windows PowerShell was not found.
    exit /b 2
)
if not exist "%~dp0Install.ps1" (
    >&2 echo ERROR: Install.ps1 must be in the same folder as Install.bat.
    exit /b 2
)

rem Keep the system execution policy. Run this batch from an elevated prompt.
set "ERRORLEVEL="
"%PS%" -NoLogo -NoProfile -NonInteractive -File "%~dp0Install.ps1" %*
set "RC=%ERRORLEVEL%"
endlocal & exit /b %RC%
