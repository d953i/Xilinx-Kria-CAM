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
#
# A third argument is a suffix for test builds, so they sit next to the main project in the same folder
# instead of replacing it (the suffix is part of the project and folder name):
#   vivado -mode batch -source .../build_project.tcl -tclargs IAS-AR1335 4K-UHD _bypass   -> Kria-IAS-AR1335_bypass
#
# Outputs, where _build_scripts/configure_UbuntuBase.sh picks them up ($VivadoFolder/$VivadoProject):
#   Kria-<CAMERA><SUFFIX>/Kria-<CAMERA><SUFFIX>.runs/impl_1/bd_wrapper.bit
#   Kria-<CAMERA><SUFFIX>/bd_wrapper.xsa
#

if {[info exists argv] && [llength $argv] >= 1} { set CAMERA [lindex $argv 0] }
if {[info exists argv] && [llength $argv] >= 2} { set MODE   [lindex $argv 1] }
if {[info exists argv] && [llength $argv] >= 3} { set PROJECT_SUFFIX [lindex $argv 2] }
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
report_utilization -file $build_dir/utilization.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
puts stdout "BUILD RESULT: WNS $wns ns, WHS $whs ns"
if {$wns < 0 || $whs < 0} {
    puts stdout "CRITICAL WARNING: timing not met, see $build_dir/timing_summary.rpt"
}

write_hw_platform -fixed -include_bit -force -file $build_dir/bd_wrapper.xsa
puts stdout "BUILD DONE: [glob $build_dir/*.runs/impl_1/bd_wrapper.bit] $build_dir/bd_wrapper.xsa"
