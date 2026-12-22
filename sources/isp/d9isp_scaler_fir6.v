// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// 6-tap filter of one colour component for d9isp_scaler (vertical and horizontal):
//
//   y = clamp((c0*x0 + c1*x1 + ... + c5*x5 + 2048) >> 12, 0, 2^BPC - 1)
//
// x unsigned BPC bits, c signed 16 bits with 12 fractional bits (the VPSS scaler driver's tables, sum 4096). This
// is the arithmetic of AMD's v_vscaler / v_hscaler (bit-exact against hardware captures, docs/ISP_SCALER.md).
// Free running, no clock enable: y is the result for the x and c presented 8 clocks earlier.
// Off 2026-12-22 (size): Stages: operand
// registers (DSP A/B), products (M), product registers (P), fabric registers (the sums start from them, not from
// the DSP outputs), pair sums, sum, rounded sum, clamp.
// 2026-12-22 (size): the taps are summed in pairs inside the DSPs. An even tap's DSP gives its product (the first
// one plus the rounding 2048); the odd tap's DSP takes its operands one clock later (second operand register) and
// adds its product to that in its post-adder (P cascade). Three pair sums are left for the fabric: one adder of
// three operands instead of five adders, same result in every bit (sums of 30 bits, no bit dropped before the
// clamp). Stages: operand registers (1; odd taps 1 and 2), products (2; odd taps 3), even tap's P (3), pair sum P
// (4), fabric registers (5), sum (6), overflow flags (7), clamp (8).

// The sum of the three pairs must stay in the fabric (2026-12-22): with use_dsp on the whole module Vivado 2025.2 put
// it into a seventh DSP, took the middle pair from the P cascade and lost its register f1: taps 2 and 3 were one clock
// early in the netlist (the RTL is right). Each scaler pass then mixed in pixels of the next beat, and the last pixels
// of every line were wrong. sim/isp/fir6_net.tcl compares the synthesized netlist with this RTL.
// Off 2026-12-22: (* use_dsp = "yes" *) on the module
module d9isp_scaler_fir6 #
(
    parameter BPC = 10
)
(
    input  wire             clk,
    input  wire [6*BPC-1:0] x,          // tap t in [t*BPC +: BPC]
    input  wire [6*16-1:0]  c,          // tap t in [t*16 +: 16], signed
    output reg  [BPC-1:0]   y
);

localparam PW = BPC + 17;               // (BPC+1)-bit signed x 16-bit signed
localparam SW = PW + 3;                 // sum of six
localparam [BPC-1:0] PMAX = {BPC{1'b1}};

// Off 2026-12-22 (size): six products registered three times, then five fabric adders
//reg signed [BPC:0]  xr [0:5];
//reg signed [15:0]   cr [0:5];
//reg signed [PW-1:0] m  [0:5];
//reg signed [PW-1:0] p  [0:5];
//reg signed [PW-1:0] f  [0:5];
//reg signed [SW-1:0] a0, a1, a2, b0, b1, s;
//integer t;
//
//always @(posedge clk) begin
//    for (t = 0; t < 6; t = t + 1) begin
//        xr[t] <= $signed({1'b0, x[t*BPC +: BPC]});
//        cr[t] <= $signed(c[t*16 +: 16]);
//        m[t]  <= xr[t] * cr[t];
//        p[t]  <= m[t];
//        f[t]  <= p[t];
//    end
//    a0 <= f[0] + f[1];
//    a1 <= f[2] + f[3];
//    a2 <= f[4] + f[5];
//    b0 <= a0 + a1;
//    b1 <= a2 + $signed(32'sd2048);
//    s  <= b0 + b1;
//    y  <= s[SW-1] ? {BPC{1'b0}} : (|s[SW-2:12+BPC]) ? PMAX : s[12 +: BPC];
//end

wire signed [SW-1:0] pair [0:2];        // taps 2k and 2k+1 (pair 0 with the rounding), stage 4

genvar k;
generate
for (k = 0; k < 3; k = k + 1) begin : g_pair
    // even tap: A / B registers, M, P = product (+ 2048 in pair 0)
    reg signed [BPC:0]  xe;
    reg signed [15:0]   ce;
    (* use_dsp = "yes" *) reg signed [PW-1:0] me;
    (* use_dsp = "yes" *) reg signed [SW-1:0] pe;
    // odd tap: two A / B registers, M, P = product + the even tap's P
    reg signed [BPC:0]  xo1, xo;
    reg signed [15:0]   co1, co;
    (* use_dsp = "yes" *) reg signed [PW-1:0] mo;
    (* use_dsp = "yes" *) reg signed [SW-1:0] po;
    always @(posedge clk) begin
        xe  <= $signed({1'b0, x[(2*k)*BPC +: BPC]});
        ce  <= $signed(c[(2*k)*16 +: 16]);
        me  <= xe * ce;
        pe  <= me + ((k == 0) ? $signed(32'sd2048) : $signed(32'sd0));
        xo1 <= $signed({1'b0, x[(2*k+1)*BPC +: BPC]});
        co1 <= $signed(c[(2*k+1)*16 +: 16]);
        xo  <= xo1;
        co  <= co1;
        mo  <= xo * co;
        po  <= mo + pe;
    end
    assign pair[k] = po;
end
endgenerate

(* keep = "true" *) reg signed [SW-1:0] f0, f1, f2;     // stage 5
(* use_dsp = "no" *) reg signed [SW-1:0] s;               // stage 6
reg                 neg, ovf;           // stage 7
reg  [BPC-1:0]      v;

always @(posedge clk) begin
    f0  <= pair[0];
    f1  <= pair[1];
    f2  <= pair[2];
    s   <= f0 + f1 + f2;
    neg <= s[SW-1];
    ovf <= |s[SW-2:12+BPC];
    v   <= s[12 +: BPC];
    y   <= neg ? {BPC{1'b0}} : ovf ? PMAX : v;
end

endmodule
