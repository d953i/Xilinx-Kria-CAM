// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Asynchronous FIFO for d9isp_csi2rx: line buffer from the PPI byte clock to the video clock.
//
// Block RAM with its output register (two-cycle read latency, no clock enable on the RAM: fine above 400 MHz on
// -2LV, unlike a RAM read without output register). Pointers cross as Gray code through two ASYNC_REG flops.
// The read side issues RAM reads into d9isp_axis_out (free-running read pipeline + small FIFO), which gives a
// registered first-word-fall-through AXI-Stream style output.
//
// Write side: wfree = free words as seen from the write clock (conservative). The writer must not write when
// wfree is 0 (d9isp_csi2_unpack only takes a line that fits).
// Both sides must be in reset at the same time, and the read side must leave it last (d9isp_csi2rx holds the read
// side in reset until a handshake shows the write side has been through its reset, also with a stopped write clock).

module d9isp_afifo #
(
    parameter W  = 46,
    parameter AW = 11                          // 2^AW words
)
(
    input  wire          wclk,
    input  wire          wrst,
    input  wire          wr,
    input  wire [W-1:0]  wdata,
    output reg  [AW:0]   wfree,

    input  wire          rclk,
    input  wire          rrst,
    output wire [W-1:0]  m_data,
    output wire          m_valid,
    input  wire          m_ready
);

localparam DEPTH = 1 << AW;

function [AW:0] bin2gray;
    input [AW:0] b;
    bin2gray = b ^ (b >> 1);
endfunction

function [AW:0] gray2bin;
    input [AW:0] g;
    integer i;
    begin
        gray2bin[AW] = g[AW];
        for (i = AW - 1; i >= 0; i = i - 1)
            gray2bin[i] = gray2bin[i + 1] ^ g[i];
    end
endfunction

// cascade_height 1: at 2^12 words Vivado otherwise chains four RAMB36 (1K x 36 each), and the chain from the RAM latch
// through three cascade multiplexers took 2.15 ns of the 2.5 ns; side by side (4K x 9 each) no chain is needed and
// the RAM count is the same.
(* ram_style = "block", cascade_height = 1 *) reg [W-1:0] mem [0:DEPTH-1];

// ------------------------------------------------------------------ write side
reg  [AW:0] wptr, wptr_g;
(* ASYNC_REG = "TRUE" *) reg [AW:0] rptr_g_s1, rptr_g_s2;
wire [AW:0] rptr_w = gray2bin(rptr_g_s2);

always @(posedge wclk) begin
    if (wr) mem[wptr[AW-1:0]] <= wdata;
end

always @(posedge wclk) begin
    rptr_g_s1 <= rptr_g;
    rptr_g_s2 <= rptr_g_s1;
    if (wrst) begin
        wptr   <= {(AW+1){1'b0}};
        wptr_g <= {(AW+1){1'b0}};
        wfree  <= DEPTH[AW:0];
    end else begin
        wptr   <= wptr + {{AW{1'b0}}, wr};
        wptr_g <= bin2gray(wptr + {{AW{1'b0}}, wr});
        wfree  <= DEPTH[AW:0] - ((wptr + {{AW{1'b0}}, wr}) - rptr_w);
    end
end

// ------------------------------------------------------------------ read side
reg  [AW:0] rptr, rptr_g;
(* ASYNC_REG = "TRUE" *) reg [AW:0] wptr_g_s1, wptr_g_s2;
wire [AW:0] wptr_r = gray2bin(wptr_g_s2);
wire        room;
wire        issue = (rptr != wptr_r) && room;
reg  [W-1:0] q1, q2;                           // RAM output, RAM output register
reg         v1, v2;

always @(posedge rclk) begin
    q1 <= mem[rptr[AW-1:0]];
    q2 <= q1;
end

always @(posedge rclk) begin
    wptr_g_s1 <= wptr_g;
    wptr_g_s2 <= wptr_g_s1;
    if (rrst) begin
        rptr   <= {(AW+1){1'b0}};
        rptr_g <= {(AW+1){1'b0}};
        v1     <= 1'b0;
        v2     <= 1'b0;
    end else begin
        rptr   <= rptr + {{AW{1'b0}}, issue};
        rptr_g <= bin2gray(rptr + {{AW{1'b0}}, issue});
        v1     <= issue;
        v2     <= v1;
    end
end

d9isp_axis_out #(.W(W), .AW(3)) u_out (
    .clk(rclk), .rst(rrst),
    .room(room), .take(issue),
    .wr_data(q2), .wr_en(v2),
    .m_data(m_data), .m_valid(m_valid), .m_ready(m_ready)
);

endmodule
