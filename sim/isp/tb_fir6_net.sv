// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial

// d9isp_scaler_fir6 after synthesis against its RTL (fir6_net.tcl writes the netlist as fir_net and the RTL as fir_rtl):
// the delay of a one-clock impulse through every tap, then random pixels and coefficients, compared every clock.
// Reason: on 2026-12-22 Vivado lost a register of the middle pair (taps 2 and 3 one clock early) and no RTL simulation
// could show it.
`timescale 1ns / 1ps
module tb_fir6_net #(parameter BPC = 10);
    localparam [BPC-1:0] PULSE = 201;
    reg clk = 0;  always #2 clk = ~clk;
    reg  [6*BPC-1:0] x = 0;
    reg  [95:0]      c = 0;
    wire [BPC-1:0]   yn, yr;
    fir_net            u_n (.clk(clk), .x(x), .c(c), .y(yn));
    fir_rtl #(.BPC(BPC)) u_r (.clk(clk), .x(x), .c(c), .y(yr));
    integer t, n, dn, dr, bad = 0, tot = 0;
    initial begin
        #200;                                       // global reset of the DSP models
        repeat (20) @(posedge clk);
        for (t = 0; t < 6; t = t + 1) begin
            #0.5 c = 96'd0; c[t*16 +: 16] = 16'd4096; x = 0;
            repeat (20) @(posedge clk);
            #0.5 x[t*BPC +: BPC] = PULSE;
            dn = -1; dr = -1;
            for (n = 1; n <= 14; n = n + 1) begin
                @(posedge clk); #0.5;
                x = 0;
                if (dn < 0 && yn == PULSE) dn = n;
                if (dr < 0 && yr == PULSE) dr = n;
            end
            if (dn != dr || dr != 8) bad = bad + 1;
            $display("%0d bits, tap %0d: RTL %0d clocks, netlist %0d clocks", BPC, t, dr, dn);
        end
        for (n = 0; n < 20000; n = n + 1) begin
            @(posedge clk); #0.5;
            if (n > 20) begin
                tot = tot + 1;
                if (yn !== yr) bad = bad + 1;
            end
            for (t = 0; t < 6; t = t + 1) begin
                x[t*BPC +: BPC] = $random;
                c[t*16 +: 16]   = ($random & 16'h1fff) - 16'd2048;
            end
        end
        if (bad == 0) $display("FIR6_NET PASS: %0d bits, %0d random samples equal", BPC, tot);
        else          $display("FIR6_NET FAIL: %0d bits, %0d differences", BPC, bad);
        $finish;
    end
endmodule
