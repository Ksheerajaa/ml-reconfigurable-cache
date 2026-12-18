@echo off
setlocal enabledelayedexpansion

REM ==============================================================================
REM Portable AMD Vivado Automated Design Flow Launcher (Windows)
REM Locates Vivado in system PATH or searches standard installation roots:
REM   - C:\AMDDesignTools\*\Vivado\bin\vivado.bat
REM   - C:\Xilinx\Vivado\*\bin\vivado.bat
REM ==============================================================================

cd /d "%~dp0\.."

set "VIVADO_CMD="

REM 1. Check if vivado is in system PATH
where vivado >nul 2>nul
if %ERRORLEVEL% EQU 0 (
    set "VIVADO_CMD=vivado"
    goto :FOUND_VIVADO
)

REM 2. Fallback check for AMDDesignTools
for /d %%D in ("C:\AMDDesignTools\*") do (
    if exist "%%D\Vivado\bin\vivado.bat" (
        set "VIVADO_CMD=%%D\Vivado\bin\vivado.bat"
        goto :FOUND_VIVADO
    )
)

REM 3. Fallback check for Xilinx standard install root
for /d %%D in ("C:\Xilinx\Vivado\*") do (
    if exist "%%D\bin\vivado.bat" (
        set "VIVADO_CMD=%%D\bin\vivado.bat"
        goto :FOUND_VIVADO
    )
)

echo [ERROR] AMD Vivado not found in system PATH or standard installation locations:
echo   - System PATH
echo   - C:\AMDDesignTools\*\Vivado\bin\vivado.bat
echo   - C:\Xilinx\Vivado\*\bin\vivado.bat
echo.
echo Please ensure AMD Vivado is installed and added to PATH or installed in standard directories.
exit /b 1

:FOUND_VIVADO
echo [INFO] Working directory: %CD%
echo [INFO] Detected Vivado binary: %VIVADO_CMD%
echo ==============================================================================
echo Starting Vivado Automated Flow (Simulation + Synthesis + Implementation)
echo ==============================================================================

"%VIVADO_CMD%" -mode batch -nojournal -nolog -source scripts/run_vivado.tcl %*
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Vivado execution failed with error code %ERRORLEVEL%.
    exit /b %ERRORLEVEL%
)

echo.
echo [SUCCESS] Vivado automated design flow finished successfully!
echo Reports available in: %CD%\reports\
endlocal
