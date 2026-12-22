// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Reference for tb_fir6_eq.sv: sources/isp/d9isp_scaler_fir6.v as it was before 2026-12-22 (products in the DSPs, sums
// in fabric adders), module renamed d9isp_scaler_fir6_old. Not part of any design.
//
// 6-tap filter of one colour component for d9isp_scaler (vertical and horizontal):
//
//   y = clamp((c0*x0 + c1*x1 + ... + c5*x5 + 2048) >> 12, 0, 2^BPC - 1)
//
// x unsigned BPC bits, c signed 16 bits with 12 fractional bits (the VPSS scaler driver's tables, sum 4096). This
// is the arithmetic of AMD's v_vscaler / v_hscaler (bit-exact against hardware captures, docs/ISP_SCALER.md).
// Free running, no clock enable: y is the result for the x and c presented 8 clocks earlier. Stages: operand
// registers (DSP A/B), products (M), product registers (P), fabric registers (the sums start from them, not from
// the DSP outputs), pair sums, sum, rounded sum, clamp.

module d9isp_scaler_fir6_old #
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

reg signed [BPC:0]  xr [0:5];
reg signed [15:0]   cr [0:5];
reg signed [PW-1:0] m  [0:5];
reg signed [PW-1:0] p  [0:5];
reg signed [PW-1:0] f  [0:5];
reg signed [SW-1:0] a0, a1, a2, b0, b1, s;
integer t;

always @(posedge clk) begin
    for (t = 0; t < 6; t = t + 1) begin
        xr[t] <= $signed({1'b0, x[t*BPC +: BPC]});
        cr[t] <= $signed(c[t*16 +: 16]);
        m[t]  <= xr[t] * cr[t];
        p[t]  <= m[t];
        f[t]  <= p[t];
    end
    a0 <= f[0] + f[1];
    a1 <= f[2] + f[3];
    a2 <= f[4] + f[5];
    b0 <= a0 + a1;
    b1 <= a2 + $signed(32'sd2048);
    s  <= b0 + b1;
    y  <= s[SW-1] ? {BPC{1'b0}} : (|s[SW-2:12+BPC]) ? PMAX : s[12 +: BPC];
end

endmodule
