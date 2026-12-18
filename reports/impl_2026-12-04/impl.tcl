# Repo root = two levels above this script (reports/impl_2026-12-04/impl.tcl)
set root [file normalize [file join [file dirname [info script]] .. ..]]
set out  [lindex $argv 0]
set top  [lindex $argv 1]
foreach f {cache_controller.v workload_tuner.v main_memory.v top_mem_sys.v} { read_verilog [file join $root rtl $f] }
synth_design -top $top -part xc7a35tcpg236-1 -mode out_of_context -include_dirs [file join $root rtl]
create_clock -period 10.000 -name clk [get_ports clk]
report_utilization -file $out/${top}_util_synth.rpt
opt_design
place_design
phys_opt_design
route_design
report_utilization -file $out/${top}_util_route.rpt
report_timing_summary -max_paths 10 -file $out/${top}_timing.rpt
report_power -file $out/${top}_power.rpt
puts "WNS=[get_property SLACK [get_timing_paths -max_paths 1 -setup]] WHS=[get_property SLACK [get_timing_paths -max_paths 1 -hold]]"
