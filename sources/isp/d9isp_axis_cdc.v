// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// AXI4-Stream clock domain crossing for d9isp_top (the stream into the frame buffer writer when it runs on its own
// clock): d9isp_afifo (Gray pointers through ASYNC_REG flops, block RAM) with READY from its free count, one beat per
// clock on both sides. W = the payload (TDATA, TUSER, TLAST, ... packed by the caller). Resets: each side's reset
// also resets the other side through a synchroniser, so both sides are in reset together and the read side leaves
// last (d9isp_afifo's rule); beats inside the FIFO at a reset are lost.

module d9isp_axis_cdc #
(
    parameter W  = 64,
    parameter AW = 5                            // 2^AW beats
)
(
    input  wire         s_clk,
    input  wire         s_aresetn,
    input  wire [W-1:0] s_data,
    input  wire         s_valid,
    output wire         s_ready,

    input  wire         m_clk,
    input  wire         m_aresetn,
    output wire [W-1:0] m_data,
    output wire         m_valid,
    input  wire         m_ready
);

(* ASYNC_REG = "TRUE" *) reg [1:0] m_rst_in_s = 2'b11;
(* ASYNC_REG = "TRUE" *) reg [1:0] s_rst_in_m = 2'b11;
reg s_rst_r = 1'b1, m_rst_r = 1'b1;
always @(posedge s_clk) begin
    m_rst_in_s <= {m_rst_in_s[0], ~m_aresetn};
    s_rst_r    <= ~s_aresetn | m_rst_in_s[1];
end
always @(posedge m_clk) begin
    s_rst_in_m <= {s_rst_in_m[0], ~s_aresetn};
    m_rst_r    <= ~m_aresetn | s_rst_in_m[1];
end

wire [AW:0] wfree;
assign s_ready = !s_rst_r && (wfree > 1);      // wfree counts the writes up to the clock before: one beat of margin

d9isp_afifo #(.W(W), .AW(AW)) u_fifo (
    .wclk(s_clk), .wrst(s_rst_r), .wr(s_valid && s_ready), .wdata(s_data), .wfree(wfree),
    .rclk(m_clk), .rrst(m_rst_r), .m_data(m_data), .m_valid(m_valid), .m_ready(m_ready)
);

endmodule
