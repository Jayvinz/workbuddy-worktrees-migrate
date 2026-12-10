@echo off
chcp 65001 >nul
title WorkBuddy Worktrees Migration

set "SCRIPT=%~dp0migrate-worktrees.ps1"
if not exist "%SCRIPT%" (
    echo [ERROR] migrate-worktrees.ps1 not found in this folder.
    pause
    exit /b 1
)

where pwsh >nul 2>nul
if %errorlevel%==0 (
    pwsh -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
) else (
    powershell -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
)

echo.
echo ------------------------------------------------------------
echo Done. Press any key to close.
pause >nul
