# KV260 VCU (create_project.tcl KV260_VCU 1), implementation only. From the zcu104_vcu design's constraints.
#
# Hard-block boundaries at 333 MHz: on the K26 as on the XCZU7EV the VCU (VCU_X0Y0) sits in clock region X0Y0 and the
# PS8 (PS8_X0Y0) in X0Y1. Their pin paths have no logic but a large clock skew, so the register slices that face them
# must be close: the VCU-side slices next to the VCU, the PS-side ones next to the PS8 (on the ZCU104 the placer put
# some too far without these, missing 333 MHz by up to 0.09 ns in one run of three).
create_pblock pb_vcu_side
add_cells_to_pblock pb_vcu_side [get_cells -hier -filter {NAME =~ *_i/vcu_rs_*_v}]
resize_pblock pb_vcu_side -add {CLOCKREGION_X0Y0:CLOCKREGION_X1Y0}
create_pblock pb_ps_side
add_cells_to_pblock pb_ps_side [get_cells -hier -filter {NAME =~ *_i/vcu_rs_*_p}]
# 2026-12-20: the camera writers' AXI Interconnect (HPC0) too: the placer put most of its couplers and crossbar in
# X0Y0 (the VCU's region), a region away from the PS8 port, and the PS8 WREADY paths into them were the worst fb_clk
# paths of Kria-TRIPLE-CAM_plc5l.
add_cells_to_pblock pb_ps_side [get_cells -quiet -hier -filter {NAME =~ *_i/ISP/fb_interconnect}]
resize_pblock pb_ps_side -add {CLOCKREGION_X0Y1:CLOCKREGION_X1Y1}
