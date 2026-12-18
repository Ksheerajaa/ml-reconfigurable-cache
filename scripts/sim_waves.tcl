# ==============================================================================
# Script: sim_waves.tcl
# Description: Vivado XSIM batch simulation and recursive waveform logging script
# ==============================================================================

# Recursively log all signals in the design hierarchy to the waveform database (.wdb)
log_wave -recursive *

# Run simulation to completion ($finish)
run all

# Gracefully exit simulator
quit
