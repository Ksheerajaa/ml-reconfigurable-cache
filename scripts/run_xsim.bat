@echo off
setlocal enabledelayedexpansion

REM ============================================================================
REM Portable Automated Vivado XSIM Simulation and Waveform Generation Script
REM ============================================================================

echo ================================================================================
echo   Vivado XSIM Automated Cache Simulation Flow
echo ================================================================================

cd /d "%~dp0\.."
echo [INFO] Working directory: %CD%

if not exist sim mkdir sim

REM Check if xvlog is in system PATH
where xvlog >nul 2>nul
if %ERRORLEVEL% EQU 0 goto :FOUND_XSIM

REM Fallback check for AMDDesignTools
for /d %%D in ("C:\AMDDesignTools\*") do (
    if exist "%%D\Vivado\bin\xvlog.bat" (
        set "PATH=%%D\Vivado\bin;!PATH!"
        goto :FOUND_XSIM
    )
)

REM Fallback check for Xilinx standard install root
for /d %%D in ("C:\Xilinx\Vivado\*") do (
    if exist "%%D\bin\xvlog.bat" (
        set "PATH=%%D\bin;!PATH!"
        goto :FOUND_XSIM
    )
)

:FOUND_XSIM

echo.
echo [STEP 1/4] Compiling Verilog Sources (xvlog)...
call xvlog -i rtl rtl/cache_controller.v rtl/workload_tuner.v rtl/main_memory.v rtl/top_mem_sys.v tb/tb_mem_sys.v
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Compilation failed during xvlog!
    exit /b %ERRORLEVEL%
)

echo.
echo [STEP 2/4] Elaborating Design Snapshot (xelab)...
call xelab -debug typical tb_mem_sys -s sim_snap
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Elaboration failed during xelab!
    exit /b %ERRORLEVEL%
)

echo.
echo [STEP 3/4] Running Simulation with Waveform Dumping (xsim), baseline configuration...
call xsim sim_snap -tclbatch scripts/sim_waves.tcl -wdb sim/cache_waves.wdb -testplusarg "TUNE_MODE=0" -testplusarg "TRACE=1"
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Simulation execution failed during xsim!
    exit /b %ERRORLEVEL%
)

echo.
echo [STEP 3b/4] Re-running the same workloads with the tuner in AUTO mode...
call xsim sim_snap -R -testplusarg "TUNE_MODE=1" -log sim/xsim_auto.log
if %ERRORLEVEL% NEQ 0 (
    echo [ERROR] Auto-tuner simulation failed during xsim!
    exit /b %ERRORLEVEL%
)

if /i "%~1"=="presets" (
    echo.
    echo [STEP 3c/4] Running every fixed preset (manual mode^)...
    for %%C in (2 1 0 14 13 66 320 130 368 10 6 65 34 128) do (
        call xsim sim_snap -R -testplusarg "TUNE_MODE=2" -testplusarg "MAN_CFG=%%C" -log sim/xsim_cfg%%C.log >nul
    )
)

echo.
echo [STEP 4/4] Plotting Performance Metrics (plot_results.py)...
python scripts/plot_results.py
if %ERRORLEVEL% NEQ 0 (
    echo [WARNING] Python plotting returned error code %ERRORLEVEL%.
)
python scripts/ml/compare_modes.py
if %ERRORLEVEL% NEQ 0 (
    echo [WARNING] Tuner comparison returned error code %ERRORLEVEL%.
)
python scripts/ml/validate_model.py

echo.
echo ================================================================================
echo   SIMULATION AND WAVEFORM DUMP COMPLETE
echo   - Waveform Database : sim\cache_waves.wdb
echo   - Metrics CSV       : sim\cache_metrics.csv
echo   - Performance Plot  : sim\amat_comparison.png
echo ================================================================================
exit /b 0
