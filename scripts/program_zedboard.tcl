# ==============================================================================
# Script Name: scripts/program_zedboard.tcl
# Description: Programs bitstream/zedboard_top.bit into the ZedBoard PL over the
#              on-board USB-JTAG (PROG micro-USB, J17).
#              Set the boot-mode jumpers (JP7-JP11) to JTAG mode (all to GND).
# Usage:       vivado -mode batch -source scripts/program_zedboard.tcl
# ==============================================================================

set proj_root [file normalize [file join [file dirname [info script]] ..]]
set bit_file  [file join $proj_root "bitstream" "zedboard_top.bit"]

if {![file exists $bit_file]} {
    puts "ERROR: $bit_file not found. Run scripts/run_zedboard.bat first."
    exit 1
}

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target

set dev [lindex [get_hw_devices xc7z020*] 0]
if {$dev eq ""} {
    puts "ERROR: no xc7z020 device found on the JTAG chain. Devices: [get_hw_devices]"
    exit 1
}
current_hw_device $dev
set_property PROGRAM.FILE $bit_file $dev
program_hw_devices $dev
refresh_hw_device $dev

puts "Programmed $dev with $bit_file"
puts "LD0 should blink (heartbeat) and LD1 (PASS) should light within milliseconds."
close_hw_manager
exit 0
