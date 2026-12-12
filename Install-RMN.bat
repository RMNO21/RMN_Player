@echo off
setlocal DisableDelayedExpansion
title RMN-Player Offline Installer
echo.
echo ========================================
echo    RMN-Player Offline Installer
echo ========================================
echo.
echo This will install/update RMN-Player.
echo No internet connection required.
echo.

:: Pass the script path as a quoted argument; do not generate PowerShell source from it.
echo Running installer...
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0rmn-installer.ps1" -Update
set "PS_ERROR=%ERRORLEVEL%"

echo.
if %PS_ERROR% neq 0 (
    echo ========================================
    echo    Installation encountered errors!
    echo ========================================
    echo    Error code: %PS_ERROR%
    echo.
    echo    Please check the output above.
) else (
    echo ========================================
    echo    Installation finished successfully!
    echo ========================================
)
echo.
echo Press any key to exit.
pause >nul
exit /b %PS_ERROR%
