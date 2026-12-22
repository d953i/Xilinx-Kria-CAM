# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# Synthesizes d9isp_scaler_fir6 alone and compares the netlist with its RTL (tb_fir6_net.sv), about a minute per width:
#   vivado -mode batch -source <repo>/sim/isp/fir6_net.tcl -tclargs <10|8> [filter.v]
# Run it in an empty directory (netlist, copies and xsim files go there). Prints FIR6_NET PASS or FAIL; exit code 1 when
# it fails. Run it after every change of the filter and for a new Vivado version (see the note in the filter).
set here [file dirname [file normalize [info script]]]
set bpc  [expr {[llength $argv] > 0 ? [lindex $argv 0] : 10}]
set rtl  [expr {[llength $argv] > 1 ? [lindex $argv 1] : "$here/../../sources/isp/d9isp_scaler_fir6.v"}]

read_verilog $rtl
synth_design -top d9isp_scaler_fir6 -mode out_of_context -part xck26-sfvc784-2LV-c -generic BPC=$bpc
puts "FIR6_NET DSP slices: [llength [get_cells -hier -filter {REF_NAME == DSP48E2}]] (6 expected)"
rename_ref -ref d9isp_scaler_fir6 -to fir_net
write_verilog -force -mode funcsim fir_net.v

set f [open $rtl]; set s [read $f]; close $f
set f [open fir_rtl.v w]
puts -nonewline $f [string map {"module d9isp_scaler_fir6" "module fir_rtl"} $s]
close $f

set vd  $::env(XILINX_VIVADO)
set ext [expr {$::tcl_platform(platform) eq "windows" ? ".bat" : ""}]
proc tool {name args} {
    global vd ext
    set cmd [list $vd/bin/$name$ext {*}$args]
    if {$ext ne ""} { set cmd [list cmd /c {*}$cmd] }
    if {[catch {exec {*}$cmd 2>@1} out]} { puts $out; puts "FIR6_NET FAIL: $name"; exit 1 }
    return $out
}
tool xvlog -nolog $vd/data/verilog/src/glbl.v fir_net.v fir_rtl.v
# the width goes in with a wrapper: a Windows batch file splits its arguments at '='
set f [open fir6_top.sv w]
puts $f "module fir6_top; tb_fir6_net #(.BPC($bpc)) u_tb (); endmodule"
close $f
tool xvlog -nolog -sv $here/tb_fir6_net.sv fir6_top.sv
tool xelab -nolog -L unisims_ver fir6_top glbl -s fir6_net_s -timescale 1ns/1ps
set out [tool xsim fir6_net_s -nolog -R]
puts $out
exit [expr {[string match "*FIR6_NET PASS*" $out] ? 0 : 1}]
