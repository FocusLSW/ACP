@echo off
rem One-command entry point for the ACP Windows validation kit.
rem Usage: tools\windows\validate.cmd [-Configuration FullDebug -FastMM4Dir C:\src\FastMM4] [-Platform Win32] [-Strict] ...
rem Exit code: 0 = all compiled and no blocking FAIL, 1 = failures, 2 = kit error.
setlocal
set "ACP_KIT_PS=powershell.exe"
if defined ACP_KIT_USE_PWSH set "ACP_KIT_PS=pwsh.exe"
"%ACP_KIT_PS%" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%~dp0Invoke-AcpValidation.ps1" %*
set "ACP_KIT_RC=%ERRORLEVEL%"
endlocal & exit /b %ACP_KIT_RC%
