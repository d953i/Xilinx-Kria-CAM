# Clock domain crossings inside d9isp_top, implementation only (read_xdc -unmanaged, or a Tcl constraints file with
# USED_IN_SYNTHESIS false). d9isp_csi2rx's own crossings: kria_isp_csi2rx.tcl, which finds it inside d9isp_top too.
#
# d9isp_axil_cdc (register port -> ISP clock, register port -> memory clock): the request (address, data, strobes)
# and the response (data, response) sit in hold registers while a toggle crosses through two ASYNC_REG flops; the
# other side reads them only after the toggle. d9isp_axis_cdc (ISP clock -> memory clock): d9isp_afifo, Gray
# pointers through ASYNC_REG flops; its RAM is written on the source clock and read on the destination clock.
# Resets cross through synchronisers in both. Every path that ends in a destination-clock register inside one of
# them has to settle within the shorter of the two periods (as in kria_isp_csi2rx.tcl): datapath-only maximum delay.
# Paths inside one clock keep normal timing: the destinations are the cell's registers of the destination clock only.
foreach cdc [get_cells -quiet -hierarchical -filter {ORIG_REF_NAME == d9isp_axil_cdc || REF_NAME == d9isp_axil_cdc ||
                                                     ORIG_REF_NAME == d9isp_axis_cdc || REF_NAME == d9isp_axis_cdc}] {
    # The clocks of the cell's own registers (its ports are isp_clk / mem_clk / s_axi_aclk, not one fixed pair)
    set clks [lsort -unique [get_clocks -quiet -of_objects [get_pins -quiet -hierarchical -filter "NAME =~ $cdc/* && IS_CLOCK"]]]
    if {[llength $clks] < 2} {
        puts "d9isp_top CDC constraints: $cdc has one clock ($clks), nothing to do"
        continue
    }
    foreach to $clks {
        set per_to [get_property PERIOD $to]
        set to_cells [get_cells -quiet [all_registers -cells -clock $to] -filter "NAME =~ $cdc/* && NAME !~ $cdc/u_fifo/mem_reg*"]
        if {[llength $to_cells] == 0} continue
        foreach from $clks {
            if {$from eq $to} continue
            set per [expr {min($per_to, [get_property PERIOD $from])}]
            set_max_delay -datapath_only -from $from -to $to_cells $per
        }
        # The hold registers of d9isp_axil_cdc (request address / data / strobes) are read after the toggle by
        # registers outside the cell (the block's register file): paths that start in the cell on the other clock.
        # Not the FIFO RAM: it is clocked on both sides, and -from the cell would take its same-clock read paths
        # (and their hold checks) out of normal timing (review 2026-12-17)
        foreach from $clks {
            if {$from eq $to} continue
            set from_cells [get_cells -quiet [all_registers -cells -clock $from] -filter "NAME =~ $cdc/* && NAME !~ $cdc/u_fifo/mem_reg*"]
            if {[llength $from_cells] == 0} continue
            set per [expr {min($per_to, [get_property PERIOD $from])}]
            set_max_delay -datapath_only -from $from_cells -to $to $per
        }
    }
    puts "d9isp_top CDC constraints: $cdc ([join $clks {, }])"
}
