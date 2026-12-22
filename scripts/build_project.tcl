#
# Create and build the Kria KV260 camera design with Vivado 2025.2.
#
# Run from the folder that should hold the project (create_project.tcl DELETES ./Kria-<CAMERA>
# if it exists), in batch mode or from the Vivado Tcl console:
#
#   vivado -mode batch -source D:/Projects/_github/Xilinx-Kria-CAM/scripts/build_project.tcl
#   vivado -mode batch -source D:/Projects/_github/Xilinx-Kria-CAM/scripts/build_project.tcl -tclargs IAS-AR1335 FullHD
#   vivado -mode batch -source D:/Projects/_github/Xilinx-Kria-CAM/scripts/build_project.tcl -tclargs DUAL-AR1335 4K-UHD
#     (both AR1335 cameras: IAS1 direct with FPGA AE/AWB, IAS0 through the AP1302 ISP)
#   vivado -mode batch -source D:/Projects/_github/Xilinx-Kria-CAM/scripts/build_project.tcl -tclargs RPI-IMX519 4K-UHD
#     (the IMX519 on the RPi connector through the IAS1 raw pipeline)
#   vivado -mode batch -source D:/Projects/_github/Xilinx-Kria-CAM/scripts/build_project.tcl -tclargs TRIPLE-CAM 4K-UHD
#     (all three cameras: DUAL-AR1335 plus the IMX519 in a third pipeline; needs CSI_RX own)
#
# Since 2026-12-08 the defaults are the own video cores (CSI_RX, DEMOSAIC, GAMMA, SCALER, SCALER0, FRMBUF own) and
# ISP_PPC 2 (4K-UHD). The arguments below set them one by one; the examples are the test builds that brought each
# core in, so their values are those of that time (amd = the AMD core).
#
# A third argument is a suffix for test builds, so they sit next to the main project in the same folder
# instead of replacing it (the suffix is part of the project and folder name):
#   vivado -mode batch -source .../build_project.tcl -tclargs IAS-AR1335 4K-UHD _bypass   -> Kria-IAS-AR1335_bypass
#
# A fourth argument sets the video pipeline clock ISP_CLK_MHZ (create_project.tcl; "" keeps the suffix empty):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _450 450
# A fifth selects the CSI-2 receivers (CSI_RX amd | own, create_project.tcl):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _csi2 300 own
# A sixth selects the demosaic (DEMOSAIC amd | own, create_project.tcl):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _dmsc 300 own own
# A seventh sets the AXI clock AXI_CLK_MHZ, an eighth the IAS1 pixels per clock ISP_PPC:
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _400 400 own own 200 4
# A ninth selects the gamma LUT (GAMMA amd | own, create_project.tcl):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _gamma 400 own own 200 4 own
# A tenth selects the IAS1 scaler (SCALER amd | own, create_project.tcl):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _scl 400 own own 200 4 own own
# An eleventh picks the own scaler's clock (SCALER_CLK isp (default) | axi, create_project.tcl):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _scl200 400 own own 200 4 own own axi
# A twelfth sets the clock of the IAS1 frame buffer writer and HPC0 (FRMBUF_CLK_MHZ, create_project.tcl, default 300;
# the AXI clock's value puts them back on the AXI clock):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _fb200 400 own own 200 4 own own isp 200
# A thirteenth selects the IAS0 scaler (SCALER0 amd | own | none, create_project.tcl; none = no PL scaler, the
# AP1302 scales and the writer takes the receiver's YUV 4:2:2, the default with KV260_PLC):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _scl0 400 own own 200 4 own own isp 300 own
# A fourteenth selects the frame buffer writers (FRMBUF amd | own, create_project.tcl):
#   vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _fbw 400 own own 200 4 own own isp 300 amd own
#
# Outputs, where _build_scripts/configure_UbuntuBase.sh picks them up ($VivadoFolder/$VivadoProject):
#   Kria-<CAMERA><SUFFIX>/Kria-<CAMERA><SUFFIX>.runs/impl_1/bd_wrapper.bit
#   Kria-<CAMERA><SUFFIX>/bd_wrapper.xsa
#

if {[info exists argv] && [llength $argv] >= 1} { set CAMERA [lindex $argv 0] }
if {[info exists argv] && [llength $argv] >= 2} { set MODE   [lindex $argv 1] }
if {[info exists argv] && [llength $argv] >= 3} { set PROJECT_SUFFIX [lindex $argv 2] }
if {[info exists argv] && [llength $argv] >= 4} { set ISP_CLK_MHZ [lindex $argv 3] }
if {[info exists argv] && [llength $argv] >= 5} { set CSI_RX [lindex $argv 4] }
if {[info exists argv] && [llength $argv] >= 6} { set DEMOSAIC [lindex $argv 5] }
if {[info exists argv] && [llength $argv] >= 7} { set AXI_CLK_MHZ [lindex $argv 6] }
if {[info exists argv] && [llength $argv] >= 8} { set ISP_PPC [lindex $argv 7] }
if {[info exists argv] && [llength $argv] >= 9} { set GAMMA [lindex $argv 8] }
if {[info exists argv] && [llength $argv] >= 10} { set SCALER [lindex $argv 9] }
if {[info exists argv] && [llength $argv] >= 11} { set SCALER_CLK [lindex $argv 10] }
if {[info exists argv] && [llength $argv] >= 12} { set FRMBUF_CLK_MHZ [lindex $argv 11] }
if {[info exists argv] && [llength $argv] >= 13} { set SCALER0 [lindex $argv 12] }
if {[info exists argv] && [llength $argv] >= 14} { set FRMBUF [lindex $argv 13] }
if {![info exists BUILD_JOBS]} { set BUILD_JOBS 8 }

source [file join [file dirname [file normalize [info script]]] create_project.tcl]

set build_dir [get_property DIRECTORY [current_project]]

launch_runs impl_1 -to_step write_bitstream -jobs $BUILD_JOBS
wait_on_run impl_1

if {[get_property PROGRESS [get_runs impl_1]] != "100%" || [get_property STATUS [get_runs impl_1]] != "write_bitstream Complete!"} {
    return -code error "impl_1 did not finish: [get_property STATUS [get_runs impl_1]]"
}

open_run impl_1
report_timing_summary -max_paths 20 -file $build_dir/timing_summary.rpt
report_clock_interaction -delay_type min_max -file $build_dir/clock_interaction.rpt
report_utilization -file $build_dir/utilization.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts stdout "BUILD RESULT: WNS $wns ns, WHS $whs ns"
if {$wns < 0 || $whs < 0} {
    puts stdout "CRITICAL WARNING: timing not met, see $build_dir/timing_summary.rpt"
}

write_hw_platform -fixed -include_bit -force -file $build_dir/bd_wrapper.xsa
puts stdout "BUILD DONE: [glob $build_dir/*.runs/impl_1/bd_wrapper.bit] $build_dir/bd_wrapper.xsa"
