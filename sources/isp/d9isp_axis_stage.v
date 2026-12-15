// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// AXI4-Stream ends of a free-running pixel pipeline (d9isp_px_gain, d9isp_ccm).
//
// d9isp_axis_in: fully registered 2-entry input slice. s_ready and the beat handed to the pipeline (m_data,
// m_valid) are flops, so neither the upstream data nor the downstream acceptance passes combinationally.
//
// d9isp_axis_out: the pipeline behind d9isp_axis_in never stalls (no clock enable on its registers or DSPs). It
// writes every beat it carries into a small LUTRAM FIFO here. A reservation counter counts the beats taken into
// the pipeline and not yet handed out at m_*; the pipeline takes a beat only while room = (resv < 2^AW), so the
// FIFO cannot overflow. Only the output register, the read pointer and the counter see m_ready. A beat holds its
// reservation for (pipeline latency + 3) cycles: 2^AW at least that keeps one beat per clock.

module d9isp_axis_in #
(
    parameter W = 32
)
(
    input  wire         clk,
    input  wire         rst,
    input  wire [W-1:0] s_data,
    input  wire         s_valid,
    output wire         s_ready,
    output wire [W-1:0] m_data,
    output wire         m_valid,
    input  wire         m_ready
);

reg [W-1:0] d0, d1;                 // d0: beat offered to the pipeline, d1: skid
(* max_fanout = 64 *) reg v0, v1;   // select W data bits

assign s_ready = !v1;
assign m_data  = d0;
assign m_valid = v0;

always @(posedge clk) begin
    if (rst) begin
        v0 <= 1'b0;
        v1 <= 1'b0;
    end else if (!v0) begin
        v0 <= s_valid;                              // empty (v1 is 0 then): take the input directly
    end else if (m_ready) begin
        if (v1)       v1 <= 1'b0;                   // skid moves to d0
        else          v0 <= s_valid;                // refill d0 from the input, or empty
    end else if (s_valid && !v1) begin
        v1 <= 1'b1;                                 // pipeline busy: park the accepted beat
    end
end

always @(posedge clk) begin
    if (!v0 || m_ready)
        d0 <= (v0 && v1) ? d1 : s_data;
    if (!v1)
        d1 <= s_data;
end

endmodule


module d9isp_axis_out #
(
    parameter W  = 32,
    parameter AW = 4                // FIFO depth 2^AW >= pipeline latency + 3
)
(
    input  wire         clk,
    input  wire         rst,
    output wire         room,       // the pipeline may take a beat this cycle
    input  wire         take,       // it takes one (room && a beat offered)
    input  wire [W-1:0] wr_data,    // beat leaving the pipeline
    input  wire         wr_en,
    output wire [W-1:0] m_data,
    output wire         m_valid,
    input  wire         m_ready
);

localparam DEPTH = 1 << AW;

(* ram_style = "distributed" *) reg [W-1:0] mem [0:DEPTH-1];
reg  [AW:0]  resv;                  // 0 .. DEPTH
reg  [AW:0]  wptr, rptr;
reg  [W-1:0] o_d;
reg          o_v;
wire         pop  = o_v && m_ready;
wire         load = (wptr != rptr) && (!o_v || m_ready);

assign room    = !resv[AW];
assign m_data  = o_d;
assign m_valid = o_v;

always @(posedge clk) begin
    if (wr_en) mem[wptr[AW-1:0]] <= wr_data;
    if (load)  o_d <= mem[rptr[AW-1:0]];
end

always @(posedge clk) begin
    if (rst) begin
        resv <= {(AW+1){1'b0}};
        wptr <= {(AW+1){1'b0}};
        rptr <= {(AW+1){1'b0}};
        o_v  <= 1'b0;
    end else begin
        resv <= resv + {{AW{1'b0}}, take} - {{AW{1'b0}}, pop};
        if (wr_en) wptr <= wptr + 1'b1;
        if (load) begin
            rptr <= rptr + 1'b1;
            o_v  <= 1'b1;
        end else if (pop) begin
            o_v  <= 1'b0;
        end
    end
end

endmodule
