#!/usr/bin/env bash
# ==============================================================================
# Automated Vivado XSIM Simulation and Waveform Generation Script (Bash/Linux)
# ==============================================================================
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJ_DIR"

mkdir -p sim

echo "================================================================================"
echo "  Vivado XSIM Automated Cache Simulation Flow"
echo "================================================================================"

echo "[STEP 1/4] Compiling Verilog Sources (xvlog)..."
xvlog -i rtl rtl/cache_controller.v rtl/workload_tuner.v rtl/main_memory.v rtl/top_mem_sys.v tb/tb_mem_sys.v

echo "[STEP 2/4] Elaborating Design Snapshot (xelab)..."
xelab -debug typical tb_mem_sys -s sim_snap

echo "[STEP 3/4] Running Simulation with Waveform Dumping (xsim), baseline configuration..."
xsim sim_snap -tclbatch scripts/sim_waves.tcl -wdb sim/cache_waves.wdb -testplusarg TUNE_MODE=0 -testplusarg TRACE=1

echo "[STEP 3b/4] Re-running the same workloads with the tuner in AUTO mode..."
xsim sim_snap -R -testplusarg TUNE_MODE=1 -log sim/xsim_auto.log

if [ "${1:-}" = "presets" ]; then
    echo "[STEP 3c/4] Running every fixed preset (manual mode)..."
    for c in 2 1 0 14 13 66 320 130 368 10 6 65 34 128; do
        xsim sim_snap -R -testplusarg TUNE_MODE=2 -testplusarg MAN_CFG=$c -log sim/xsim_cfg$c.log > /dev/null
    done
fi

echo "[STEP 4/4] Plotting Performance Metrics (plot_results.py)..."
python3 scripts/plot_results.py
python3 scripts/ml/compare_modes.py
python3 scripts/ml/validate_model.py

echo "================================================================================"
echo "  SIMULATION & WAVEFORM DUMP COMPLETE"
echo "  - Waveform Database : sim/cache_waves.wdb"
echo "  - Metrics CSV       : sim/cache_metrics.csv"
echo "  - Performance Plot  : sim/amat_comparison.png"
echo "================================================================================"
