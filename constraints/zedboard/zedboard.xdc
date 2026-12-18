# ==============================================================================
# Constraints file: constraints/zedboard/zedboard.xdc
# Board  : Avnet/Digilent ZedBoard (Zynq-7000 xc7z020clg484-1)
# Top    : zedboard_top
# Source : pin numbers taken from the official ZedBoard master XDC
#          (github.com/Digilent/digilent-xdc, Zedboard-Master.xdc)
#
# Kept in a sub-folder on purpose: scripts/run_vivado.tcl globs only
# constraints/*.xdc for the standalone (OOC) cache_controller flow.
#
# IO banks:
#   Bank 13 (GCLK)            fixed 3.3 V -> LVCMOS33
#   Bank 33 (LEDs)            fixed 3.3 V -> LVCMOS33
#   Bank 34 (BTNC), 35 (SW)   powered by VADJ (jumper J18). The master XDC
#                             assumes 1.8 V. If your J18 is set to 2.5 V or
#                             3.3 V, change LVCMOS18 below to LVCMOS25/LVCMOS33.
# ==============================================================================

# ------------------------------------------------------------------------------
# Clock: 100 MHz PL oscillator (Bank 13)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN Y9 [get_ports GCLK]
set_property IOSTANDARD LVCMOS33 [get_ports GCLK]
create_clock -period 10.000 -name gclk [get_ports GCLK]

# ------------------------------------------------------------------------------
# Reset push button BTNC (Bank 34, VADJ)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN P16 [get_ports BTNC]
set_property IOSTANDARD LVCMOS18 [get_ports BTNC]

# Push button BTNR (Bank 34, VADJ): live demo, next application
set_property PACKAGE_PIN R18 [get_ports BTNR]
set_property IOSTANDARD LVCMOS18 [get_ports BTNR]

# ------------------------------------------------------------------------------
# User DIP switches SW0-SW7 (Bank 35, VADJ)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN F22 [get_ports {SW[0]}]
set_property PACKAGE_PIN G22 [get_ports {SW[1]}]
set_property PACKAGE_PIN H22 [get_ports {SW[2]}]
set_property PACKAGE_PIN F21 [get_ports {SW[3]}]
set_property PACKAGE_PIN H19 [get_ports {SW[4]}]
set_property PACKAGE_PIN H18 [get_ports {SW[5]}]
set_property PACKAGE_PIN H17 [get_ports {SW[6]}]
set_property PACKAGE_PIN M15 [get_ports {SW[7]}]
set_property IOSTANDARD LVCMOS18 [get_ports {SW[*]}]

# ------------------------------------------------------------------------------
# User LEDs LD0-LD7 (Bank 33, 3.3 V)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN T22 [get_ports {LD[0]}]
set_property PACKAGE_PIN T21 [get_ports {LD[1]}]
set_property PACKAGE_PIN U22 [get_ports {LD[2]}]
set_property PACKAGE_PIN U21 [get_ports {LD[3]}]
set_property PACKAGE_PIN V22 [get_ports {LD[4]}]
set_property PACKAGE_PIN W22 [get_ports {LD[5]}]
set_property PACKAGE_PIN U19 [get_ports {LD[6]}]
set_property PACKAGE_PIN U14 [get_ports {LD[7]}]
set_property IOSTANDARD LVCMOS33 [get_ports {LD[*]}]

# ------------------------------------------------------------------------------
# On-board 128x32 OLED, SSD1306 over SPI (Bank 13, 3.3 V)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN U10  [get_ports OLED_DC]
set_property PACKAGE_PIN U9   [get_ports OLED_RES]
set_property PACKAGE_PIN AB12 [get_ports OLED_SCLK]
set_property PACKAGE_PIN AA12 [get_ports OLED_SDIN]
set_property PACKAGE_PIN U11  [get_ports OLED_VBAT]
set_property PACKAGE_PIN U12  [get_ports OLED_VDD]
set_property IOSTANDARD LVCMOS33 [get_ports {OLED_*}]

# ------------------------------------------------------------------------------
# Timing exceptions: buttons/switches are asynchronous (synchronized in RTL),
# LEDs are human-visible, OLED SPI runs at clk/32 from registered outputs.
# ------------------------------------------------------------------------------
set_false_path -from [get_ports BTNC]
set_false_path -from [get_ports BTNR]
set_false_path -from [get_ports {SW[*]}]
set_false_path -to   [get_ports {LD[*]}]
set_false_path -to   [get_ports {OLED_*}]

# ------------------------------------------------------------------------------
# Bitstream / configuration
# ------------------------------------------------------------------------------
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
