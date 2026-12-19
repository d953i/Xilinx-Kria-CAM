# KV260 display compositor + rgba2nv12 (create_project.tcl KV260_PLC), implementation only. From the zcu104_vcu
# design's constraints/zcu104_vcu.xdc.
#
# Compositor pixel clock: the PS dp_video_ref_clk, set by Linux from the display mode. Constrained at the DisplayPort
# live video input's maximum, 300 MHz (3840x2160@30, 2560x1440@60 and every lower mode fit), so every mode the driver
# accepts meets timing. It is asynchronous to the PL clocks (the RTL crosses with synchronizers / toggles).
create_clock -period 3.333 -name dp_video_pclk [get_pins -hier -filter {REF_PIN_NAME == DPVIDEOREFCLK}]
set_clock_groups -asynchronous -group [get_clocks dp_video_pclk]

# The one multi-bit crossing of the compositor that is not quasi-static: the line fetch request. The pixel side sets
# req_line / req_bank and flips req_tog in the same pixel clock; the AXI side takes line and bank when the toggle has
# passed its 3-flop synchronizer. Bound the skew between them to one 333 MHz period (set_bus_skew is not overridden
# by set_clock_groups).
set_bus_skew -from [get_cells -hier -filter {NAME =~ */plc/* && (NAME =~ */req_line_reg[*] || NAME =~ */req_bank_reg || NAME =~ */req_tog_reg)}] \
             -to   [get_cells -hier -filter {NAME =~ */plc/* && (NAME =~ */f_line_reg[*] || NAME =~ */f_bank_reg || NAME =~ */req_s_reg[0])}] 3.000

# VCU AXI-Lite clock (100 MHz) vs the 333 MHz AXI clock (same MMCM, no common period worth timing): with KV260_PLC the
# register bus crosses between them in the asynchronous AXI clock converter vcu_cc (XPM CDC; its own bus skew
# constraints still apply) and the resets in proc_sys_reset synchronizers (vcu_lite_rst / vcu_core_rst on 100 MHz).
set_clock_groups -asynchronous \
    -group [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *_i/vcu_cc/s_axi_aclk}]] \
    -group [get_clocks -of_objects [get_pins -hier -filter {NAME =~ *_i/vcu_cc/m_axi_aclk}]]
