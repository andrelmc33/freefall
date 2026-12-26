@echo off
rem Starts Freefall-Launcher.ps1 from this folder. PowerShell 7 when it is
rem installed (it runs local scripts by default), else Windows PowerShell with
rem the policy set for this one process only.
setlocal
set "HERE=%~dp0"
where pwsh >nul 2>nul
if %errorlevel%==0 (
  pwsh -NoLogo -NoProfile -File "%HERE%Freefall-Launcher.ps1" %*
) else (
  powershell -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%HERE%Freefall-Launcher.ps1" %*
)
set "CODE=%errorlevel%"
rem Started from the shortcut (no arguments): keep the window open on an error.
if not "%CODE%"=="0" if "%~1"=="" pause
exit /b %CODE%
