#!/usr/bin/env bash
# ==============================================================================
# Script Name: scripts/run_vivado.sh
# Description: Portable Linux launcher for automated Vivado batch flow.
# Locates Vivado in PATH or standard installation roots:
#   - /tools/Xilinx/Vivado/*/bin/vivado
#   - /opt/Xilinx/Vivado/*/bin/vivado
# ==============================================================================
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$PROJ_ROOT"

VIVADO_CMD=""

# 1. Check if vivado is in PATH
if command -v vivado >/dev/null 2>&1; then
    VIVADO_CMD="vivado"
fi

# 2. Fallback check for standard Linux installation directories
if [ -z "$VIVADO_CMD" ]; then
    for d in /tools/Xilinx/Vivado/* /opt/Xilinx/Vivado/*; do
        if [ -x "$d/bin/vivado" ]; then
            VIVADO_CMD="$d/bin/vivado"
            break
        fi
    done
fi

if [ -z "$VIVADO_CMD" ]; then
    echo "[ERROR] AMD Vivado not found in system PATH or standard installation paths:" >&2
    echo "  - PATH" >&2
    echo "  - /tools/Xilinx/Vivado/*/bin/vivado" >&2
    echo "  - /opt/Xilinx/Vivado/*/bin/vivado" >&2
    echo "Please add vivado to your PATH or source settings64.sh." >&2
    exit 1
fi

echo "[INFO] Working directory: $PWD"
echo "[INFO] Detected Vivado binary: $VIVADO_CMD"
echo "=============================================================================="
echo "Starting Vivado Automated Flow (Simulation + Synthesis + Implementation)"
echo "=============================================================================="

"$VIVADO_CMD" -mode batch -nojournal -nolog -source scripts/run_vivado.tcl "$@"

echo ""
echo "[SUCCESS] Vivado automated design flow finished successfully!"
echo "Reports available in: $PWD/reports/"
