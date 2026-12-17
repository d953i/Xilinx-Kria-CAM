# Clock domain crossings inside d9isp_csi2rx (create_project.tcl CSI_RX own), implementation only.
#
# The D-PHY byte clock (rxbyteclkhs, from the MIPI clock lane), the video clock, the AXI-Lite clock and the D-PHY
# core clock are unrelated. Every crossing in d9isp_csi2rx is synchronised: Gray-coded line buffer pointers and
# toggles through ASYNC_REG flops, snapshots read only after their toggle has been synchronised, quasi-static
# configuration, reset synchronisers asserted asynchronously. Those paths have to settle within the shorter of the
# two clock periods: datapath-only maximum delay for paths that end inside d9isp_csi2rx. Towards the slower clock
# one destination period would be more than one source period, so two steps of a Gray pointer could overlap.
# The destinations are the receiver's registers of the destination clock only: until 2026-12-15 they were all of its
# registers, so the constraint also caught paths inside one clock (e.g. byte clock -> byte clock), which were then
# timed datapath-only, without clock skew and against the wrong limit (report_methodology TIMING-16, "point 7").
foreach csi [get_cells -quiet -hierarchical -filter {ORIG_REF_NAME == d9isp_csi2rx || REF_NAME == d9isp_csi2rx}] {
    # The clocks of the receiver's own registers, not of named ports: inside d9isp_top the ports are isp_clk /
    # s_axi_aclk (video_aclk / lite_aclk in the stand-alone IP), and a port list missed them (build _vcu 2026-12-17:
    # reset and snapshot crossings timed as synchronous, -3.3 ns)
    set clks [lsort -unique [get_clocks -quiet -of_objects [get_pins -quiet -hierarchical -filter "NAME =~ $csi/* && IS_CLOCK"]]]
    foreach to $clks {
        set per_to [get_property PERIOD $to]
        set to_cells [get_cells -quiet [all_registers -cells -clock $to] -filter "NAME =~ $csi/* && NAME !~ $csi/u_fifo/mem_reg*"]
        if {[llength $to_cells] == 0} continue
        foreach from $clks {
            if {$from eq $to} continue
            set per [expr {min($per_to, [get_property PERIOD $from])}]
            set_max_delay -datapath_only -from $from -to $to_cells $per
        }
    }
    puts "d9isp_csi2rx CDC constraints: $csi ([join $clks {, }])"
}
