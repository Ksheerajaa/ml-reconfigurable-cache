@echo off
setlocal enabledelayedexpansion

REM ==============================================================================
REM ZedBoard Bitstream Flow Launcher (Windows)
REM Locates Vivado in system PATH or searches standard installation roots:
REM   - C:\AMDDesignTools\*\Vivado\bin\vivado.bat
REM   - C:\Xilinx\Vivado\*\bin\vivado.bat
REM Extra args are passed through, e.g.:  run_zedboard.bat -tclargs -skip_sim
REM ==============================================================================

cd /d "%~dp0\.."

set "VIVADO_CMD="

where vivado >nul 2>nul
if %ERRORLEVEL% EQU 0 (
    set "VIVADO_CMD=vivado"
    goto :FOUND_VIVADO
)

for /d %%D in ("C:\AMDDesignTools\*") do (
    if exist "%%D\Vivado\bin\vivado.bat" (
        set "VIVADO_CMD=%%D\Vivado\bin\vivado.bat"
        goto :FOUND_VIVADO
    )
)

for /d %%D in ("C:\Xilinx\Vivado\*") do (
    if exist "%%D\bin\vivado.bat" (
        set "VIVADO_CMD=%%D\bin\vivado.bat"
        goto :FOUND_VIVADO
    )
)

echo [ERROR] AMD Vivado not found in PATH, C:\AMDDesignTools\* or C:\Xilinx\Vivado\*
exit /b 1

:FOUND_VIVADO
echo [INFO] Working directory: %CD%
echo [INFO] Detected Vivado binary: %VIVADO_CMD%
echo ==============================================================================
echo Starting ZedBoard Flow (Simulation + Synthesis + Implementation + Bitstream)
echo ==============================================================================

"%VIVADO_CMD%" -mode batch -nojournal -nolog -source scripts/run_zedboard.tcl %*
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Vivado execution failed with error code %ERRORLEVEL%.
    exit /b %ERRORLEVEL%
)

echo.
echo [SUCCESS] Bitstream: %CD%\bitstream\zedboard_top.bit
echo Reports  : %CD%\reports\zedboard\
echo Program  : "%VIVADO_CMD%" -mode batch -source scripts/program_zedboard.tcl
endlocal
