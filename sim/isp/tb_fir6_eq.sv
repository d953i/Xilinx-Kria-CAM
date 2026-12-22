// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// d9isp_scaler_fir6 against its version before 2026-12-22 (d9isp_scaler_fir6_old): the same y in every clock for
// random operands, the extremes, filter-like tables and sums around both clamps and the rounding (2 M clocks).
// Run in sim/isp, on one line (also with -GBPC=8):
//   $ verilator --binary -Wno-fatal -Wno-WIDTH -GBPC=10 --top-module tb_fir6_eq --Mdir obj_fir6 tb_fir6_eq.sv
//         ../../sources/isp/d9isp_scaler_fir6.v d9isp_scaler_fir6_ref.v
//   $ ./obj_fir6/Vtb_fir6_eq
// Prints "FIR6_EQ PASS" or "FIR6_EQ FAIL".
`timescale 1ns/1ps
module tb_fir6_eq #(parameter BPC = 10);
    reg clk = 0;
    always #1 clk = ~clk;
    reg  [6*BPC-1:0] x = 0;
    reg  [6*16-1:0]  c = 0;
    wire [BPC-1:0]   y_new, y_old;
    d9isp_scaler_fir6     #(.BPC(BPC)) u_new (.clk(clk), .x(x), .c(c), .y(y_new));
    d9isp_scaler_fir6_old #(.BPC(BPC)) u_old (.clk(clk), .x(x), .c(c), .y(y_old));

    integer n = 0, bad = 0, t, mode, nz = 0, nmax = 0, nmid = 0;
    reg [15:0] cv;
    always @(posedge clk) begin
        n <= n + 1;
        mode = (n / 4096) % 8;
        for (t = 0; t < 6; t = t + 1) begin
            case (mode)
            0, 1, 2: begin x[t*BPC +: BPC] <= $urandom; cv = $urandom; end                     // everything random
            3: begin x[t*BPC +: BPC] <= ($urandom & 1) ? {BPC{1'b1}} : {BPC{1'b0}};            // extremes
                     cv = ($urandom & 1) ? 16'h7FFF : 16'h8000; end
            4: begin x[t*BPC +: BPC] <= $urandom;                                              // filter-like: sum 4096
                     cv = (t == 2) ? 16'd3000 + ($urandom % 800) : (t == 3) ? 16'd1300 : -16'sd60 + ($urandom % 100); end
            5: begin x[t*BPC +: BPC] <= {BPC{1'b1}}; cv = $urandom % 16'd2000; end             // around the upper clamp
            6: begin x[t*BPC +: BPC] <= $urandom; cv = -($urandom % 16'd300); end              // negative sums
            default: begin x[t*BPC +: BPC] <= $urandom % 4; cv = $urandom % 16'd64; end        // around the rounding
            endcase
            c[t*16 +: 16] <= cv;
        end
        if (n > 12) begin
            if (y_new !== y_old) begin
                bad = bad + 1;
                if (bad < 10) $display("MISMATCH n=%0d new=%0d old=%0d", n, y_new, y_old);
            end
            if (y_old == 0) nz = nz + 1;
            else if (y_old == {BPC{1'b1}}) nmax = nmax + 1;
            else nmid = nmid + 1;
        end
        if (n == 2000000) begin
            $display("fir6 BPC %0d: %0d clocks, %0d mismatches; y = 0 %0d times, max %0d, between %0d", BPC, n - 12, bad,
                     nz, nmax, nmid);
            if (bad == 0 && nz > 1000 && nmax > 1000 && nmid > 1000) $display("FIR6_EQ PASS");
            else $display("FIR6_EQ FAIL");
            $finish;
        end
    end
endmodule
