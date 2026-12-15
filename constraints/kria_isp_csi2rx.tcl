# Clock domain crossings inside d9isp_csi2rx (create_project.tcl CSI_RX own), implementation only.
#
# The D-PHY byte clock (rxbyteclkhs, from the MIPI clock lane), the video clock, the AXI-Lite clock and the D-PHY
# core clock are unrelated. Every crossing in d9isp_csi2rx is synchronised: Gray-coded line buffer pointers and
# toggles through ASYNC_REG flops, snapshots read only after their toggle has been synchronised, quasi-static
# configuration, reset synchronisers asserted asynchronously. Those paths have to settle within the shorter of the
# two clock periods: datapath-only maximum delay for paths that end inside d9isp_csi2rx. Towards the slower clock
# one destination period would be more than one source period, so two steps of a Gray pointer could overlap.
foreach csi [get_cells -quiet -hierarchical -filter {ORIG_REF_NAME == d9isp_csi2rx || REF_NAME == d9isp_csi2rx}] {
    set cells [get_cells -quiet -hierarchical -filter "NAME =~ $csi/* && IS_SEQUENTIAL"]
    set clks {}
    foreach p {rxbyteclkhs video_aclk lite_aclk dphy_clk} {
        set c [get_clocks -quiet -of_objects [get_pins -quiet $csi/$p]]
        if {[llength $c]} { lappend clks [lindex $c 0] }
    }
    foreach to $clks {
        set per_to [get_property PERIOD $to]
        set to_cells [get_cells -quiet $cells -filter "NAME !~ $csi/u_fifo/mem_reg*"]
        foreach from $clks {
            if {$from eq $to} continue
            set per [expr {min($per_to, [get_property PERIOD $from])}]
            set_max_delay -datapath_only -from $from -to $to_cells $per
        }
    }
    puts "d9isp_csi2rx CDC constraints: $csi ([join $clks {, }])"
}
