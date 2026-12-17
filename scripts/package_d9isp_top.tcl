# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# Package d9isp_top (sources/isp, docs/ISP_TOP.md) as a Vivado IP for other designs:
#
#   vivado -mode batch -source scripts/package_d9isp_top.tcl [-tclargs <output folder> [<part>]]
#
# Default output ip_repo/d9isp_top next to the repository's scripts folder, part xck26-sfvc784-2LV-c (any UltraScale+
# part works: the IP is plain Verilog). The output folder holds component.xml, xgui/ and src/ (copies of the files of
# sources/isp/d9isp_top.f and constraints/d9isp_top.tcl). Add the folder to the IP repository of a project
# (set_property ip_repo_paths ...), then "d9ISP camera pipeline" is in the IP catalog / block design.
#
# The crossings need constraints/d9isp_top.tcl in the project (and kria_isp_csi2rx.tcl for the receiver): add them
# as Tcl constraint files used in implementation only (create_project.tcl does that). Vivado's IP packager does not
# carry Tcl constraints with loops.

set here [file dirname [file normalize [info script]]]
set repo [file dirname $here]
set out  [expr {[llength $argv] > 0 ? [file normalize [lindex $argv 0]] : "$repo/ip_repo/d9isp_top"}]
set part [expr {[llength $argv] > 1 ? [lindex $argv 1] : "xck26-sfvc784-2LV-c"}]

# the source list
set files {}
set fl [open $repo/sources/isp/d9isp_top.f r]
foreach line [split [read $fl] "\n"] {
    set line [string trim $line]
    if {$line eq "" || [string index $line 0] eq "#"} continue
    lappend files $repo/sources/isp/$line
}
close $fl

file delete -force $out
file mkdir $out/src
foreach f $files { file copy $f $out/src/ }
file copy $repo/constraints/d9isp_top.tcl $repo/constraints/kria_isp_csi2rx.tcl $out/src/

set tmp $out/.pkg_project
create_project -force pkg $tmp -part $part
add_files -norecurse [glob $out/src/*.v]
set_property top d9isp_top [current_fileset]
update_compile_order -fileset sources_1

ipx::package_project -root_dir $out -vendor d9isp -library isp -taxonomy /Video_&_Image_Processing -import_files false
set core [ipx::current_core]
set_property name d9isp_top $core
set_property version 1.0 $core
set_property display_name {d9ISP camera pipeline} $core
set_property description {d9ISP: MIPI CSI-2 RAW10 receiver (D-PHY PPI), defect pixel correction, lens shading, Bayer noise reduction, AWB / AE statistics, demosaic, colour matrix, gamma LUT, sharpening, scaler, frame buffer writer; one AXI4-Lite register port (docs/ISP_TOP.md)} $core
set_property vendor_display_name {Dmitriy Ivashin} $core
set_property company_url {} $core
set_property supported_families {zynquplus Production} $core

# choices (HAS_* and the *_ASYNC switches 0 / 1)
foreach {p vals} {PPC {1 2 4} LANES {1 2 4} OBPC {8 10} BAYER_DEFAULT {0 1 2 3} HAS_CSI2RX {0 1} HAS_DPC {0 1}
                  HAS_LSC {0 1} HAS_BNR {0 1} HAS_SHARP {0 1} HAS_FRMBUF {0 1} HAS_RGBX10 {0 1} URAM {0 1}
                  ISP_ASYNC {0 1} MEM_ASYNC {0 1} MEM_LITE_ASYNC {0 1}} {
    set up [ipx::get_user_parameters $p -of_objects $core]
    set_property value_validation_type list $up
    set_property value_validation_list $vals $up
}
# derived widths are not user settings
foreach p {RTW OTW} {
    set up [ipx::get_user_parameters -quiet $p -of_objects $core]
    if {[llength $up]} { ipx::remove_user_parameter $p $core }
}

# interfaces present only with their block
foreach {intf cond} {s_axis_raw {$HAS_CSI2RX == 0} m_axis_video {$HAS_FRMBUF == 0} m_axi_mm_video {$HAS_FRMBUF == 1}} {
    set bi [ipx::get_bus_interfaces -quiet $intf -of_objects $core]
    if {[llength $bi]} {
        set_property enablement_dependency $cond $bi
    } else {
        puts "WARNING: bus interface $intf not inferred"
    }
}
# ports present only with their block; an input left out is tied (driver_value)
proc port_if {core port cond {tie ""}} {
    set p [ipx::get_ports $port -of_objects $core]
    set_property enablement_dependency $cond $p
    if {$tie ne ""} { set_property driver_value $tie $p }
}
foreach {port tie} {dphy_clk 0 dphy_core_rst "" rxbyteclkhs 0 cl_stopstate 1 cl_rxclkactivehs 0 cl_enable ""
                    csi_irq ""} {
    port_if $core $port {$HAS_CSI2RX == 1} $tie
}
port_if $core fb_irq {$HAS_FRMBUF == 1}
port_if $core fb_resetn {$HAS_FRMBUF == 1} 1
foreach l {0 1 2 3} {
    foreach {s tie} {rxdatahs 0 rxvalidhs 0 rxactivehs 0 rxsynchs 0 stopstate 1 errsoths 0 errsotsynchs 0 enable ""
                     forcerxmode ""} {
        port_if $core dl${l}_$s {$HAS_CSI2RX == 1} $tie
    }
}

puts "d9isp_top bus interfaces: [join [lsort [get_property NAME [ipx::get_bus_interfaces -of_objects $core]]] {, }]"
ipx::create_xgui_files $core
ipx::update_checksums $core
ipx::check_integrity $core
ipx::save_core $core
close_project
file delete -force $tmp
puts "d9isp_top IP: $out"
