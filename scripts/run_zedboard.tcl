# ==============================================================================
# Script Name: scripts/run_zedboard.tcl
# Description: ZedBoard (Zynq-7000 xc7z020clg484-1) bitstream flow:
#              1. Creates project vivado_proj_zedboard/ with top 'zedboard_top'
#              2. Behavioral simulation of tb_zedboard_top (self-checking)
#              3. Synthesis -> Implementation -> write_bitstream (project runs)
#              4. Reports to reports/zedboard/, bitstream to bitstream/
#
# Usage:
#   vivado -mode batch -source scripts/run_zedboard.tcl
#   vivado -mode batch -source scripts/run_zedboard.tcl -tclargs -proj_only
#   vivado -mode batch -source scripts/run_zedboard.tcl -tclargs -skip_sim
# ==============================================================================

set proj_root [file normalize [file join [file dirname [info script]] ..]]
cd $proj_root

set proj_only 0
set skip_sim  0
if {[info exists argv]} {
    if {[lsearch -exact $argv "-proj_only"] >= 0} { set proj_only 1 }
    if {[lsearch -exact $argv "-skip_sim"]  >= 0} { set skip_sim  1 }
}

set part        "xc7z020clg484-1"
set proj_name   "cache_controller_zedboard"
set proj_dir    [file join $proj_root "vivado_proj_zedboard"]
# -proj_dir <dir>: build in another folder (e.g. while the project is open in the GUI)
if {[info exists argv] && [set k [lsearch -exact $argv "-proj_dir"]] >= 0} {
    set proj_dir [file normalize [lindex $argv [expr {$k + 1}]]]
}
set reports_dir [file join $proj_root "reports" "zedboard"]
set bit_dir     [file join $proj_root "bitstream"]
file mkdir $reports_dir
file mkdir $bit_dir

puts "=============================================================================="
puts " ZEDBOARD BITSTREAM FLOW  (part $part, top zedboard_top)"
puts "=============================================================================="

create_project -force $proj_name $proj_dir -part $part
catch { set_property board_part avnet.com:zedboard:part0:1.4 [current_project] }

add_files -norecurse [list \
    [file join $proj_root "rtl" "cache_controller.v"] \
    [file join $proj_root "rtl" "workload_tuner.v"] \
    [file join $proj_root "rtl" "tuner_model.vh"] \
    [file join $proj_root "rtl" "main_memory.v"] \
    [file join $proj_root "rtl" "top_mem_sys.v"] \
    [file join $proj_root "rtl" "cache_bench.v"] \
    [file join $proj_root "rtl" "demo_apps.v"] \
    [file join $proj_root "rtl" "oled_ctrl.v"] \
    [file join $proj_root "rtl" "oled_text.v"] \
    [file join $proj_root "rtl" "zedboard_top.v"] \
]
set_property include_dirs [list [file join $proj_root "rtl"]] [get_filesets sources_1]
set_property include_dirs [list [file join $proj_root "rtl"]] [get_filesets sim_1]
set_property top zedboard_top [get_filesets sources_1]
add_files -fileset constrs_1 -norecurse [file join $proj_root "constraints" "zedboard" "zedboard.xdc"]
add_files -fileset sim_1 -norecurse [file join $proj_root "tb" "tb_zedboard_top.v"]
set_property top tb_zedboard_top [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]
update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

if {$proj_only} {
    puts "Project created: [file join $proj_dir ${proj_name}.xpr]"
    close_project
    exit 0
}

# ------------------------------------------------------------------------------
# Behavioral simulation
# ------------------------------------------------------------------------------
if {!$skip_sim} {
    puts "\n==== STEP 1: BEHAVIORAL SIMULATION (tb_zedboard_top) ===="
    # xsim.simulate.runtime=all: launch_simulation itself runs to $finish
    launch_simulation
    close_sim
    set sim_log [file join $proj_dir "${proj_name}.sim" "sim_1" "behav" "xsim" "simulate.log"]
    if {[file exists $sim_log]} {
        set fh [open $sim_log r]; set sim_txt [read $fh]; close $fh
        if {![string match "*ALL CHECKS PASSED*" $sim_txt]} {
            puts "ERROR: tb_zedboard_top did not pass. See $sim_log"
            exit 1
        }
    }
    puts "Simulation PASSED."
}

# ------------------------------------------------------------------------------
# Synthesis, implementation, bitstream
# ------------------------------------------------------------------------------
puts "\n==== STEP 2: SYNTHESIS ===="
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    puts "ERROR: synthesis failed"; exit 1
}

puts "\n==== STEP 3: IMPLEMENTATION + BITSTREAM ===="
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    puts "ERROR: implementation / bitstream failed: [get_property STATUS [get_runs impl_1]]"; exit 1
}

open_run impl_1
report_utilization    -file [file join $reports_dir "utilization.rpt"]
report_timing_summary -max_paths 10 -file [file join $reports_dir "timing_summary.rpt"]
report_power          -file [file join $reports_dir "power.rpt"]
report_drc            -file [file join $reports_dir "drc.rpt"]
report_io             -file [file join $reports_dir "io.rpt"]

set wns [get_property SLACK [get_timing_paths -delay_type max]]
set whs [get_property SLACK [get_timing_paths -delay_type min]]

set run_dir [get_property DIRECTORY [get_runs impl_1]]
set bit_src [file join $run_dir "zedboard_top.bit"]
set bit_dst [file join $bit_dir "zedboard_top.bit"]
file copy -force $bit_src $bit_dst

puts "\n=============================================================================="
puts " ZEDBOARD FLOW COMPLETE"
puts "   WNS / WHS : $wns ns / $whs ns"
puts "   Bitstream : $bit_dst"
puts "   Reports   : $reports_dir"
puts "   Program   : vivado -mode batch -source scripts/program_zedboard.tcl"
puts "=============================================================================="
if {$wns < 0 || $whs < 0} {
    puts "ERROR: timing not met"; exit 1
}
close_project
exit 0
