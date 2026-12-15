// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Bayer pixel gain pipeline: out = clamp(((max(in - offset, 0) * gain) + 0.5) >> GF)
//
// AXI4-Stream video in/out (TUSER[0] = SOF, TLAST = EOL), PPC pixels of BPC bits
// per beat, pixel k in TDATA[k*BPC +: BPC]; padding bits above PPC*BPC are output
// as zero. Gain is selected per pixel by its Bayer colour (0 = R, 1 = Gr,
// 2 = Gb, 3 = B), derived from the pixel position and the CFA phase
// (0 = RGGB, 1 = GRBG, 2 = GBRG, 3 = BGGR, same encoding as v_demosaic).
//
// Handshake (d9isp_axis_stage.v): a fully registered input slice (s_tready and
// the beat entering the pipeline are flops), a free-running 4-stage pipeline
// (DSP-friendly: A/B, M, P, clamp registers; no clock enable) and a 16-deep
// output FIFO whose free space decides when the pipeline takes the next beat.
// Back-pressure therefore reaches only the output register, the FIFO pointers
// and the input slice, never the pipeline registers (400+ MHz).
//
// The parent supplies gain4/offset for the beat entering the pipeline (they
// may change on an SOF beat) and gets that beat and its position/colour to
// collect statistics.
//
// bypass (also per beat, latched by the parent on SOF): the beat leaves the
// pipeline unmodified. Its raw TDATA (padding bits included) travels through
// the same four stages next to the arithmetic and replaces the result at the
// output, so a frame is either fully processed or fully raw and the latency
// does not change.
module d9isp_px_gain #
(
    parameter PPC     = 2,
    parameter BPC     = 10,
    parameter TDATA_W = 24,
    parameter TUSER_W = 1,
    parameter TDEST_W = 10,
    parameter GW      = 16,   // gain width
    parameter GF      = 10    // gain fractional bits (1.0 = 1 << GF)
)
(
    input  wire                 clk,
    input  wire                 rst,

    input  wire [TDATA_W-1:0]   s_tdata,
    input  wire [TUSER_W-1:0]   s_tuser,
    input  wire [TDEST_W-1:0]   s_tdest,
    input  wire                 s_tlast,
    input  wire                 s_tvalid,
    output wire                 s_tready,

    output wire [TDATA_W-1:0]   m_tdata,
    output wire [TUSER_W-1:0]   m_tuser,
    output wire [TDEST_W-1:0]   m_tdest,
    output wire                 m_tlast,
    output wire                 m_tvalid,
    input  wire                 m_tready,

    input  wire [1:0]           cfa_phase,
    input  wire [4*GW-1:0]      gain4,      // {B, Gb, Gr, R}
    input  wire [BPC-1:0]       offset,
    input  wire                 bypass,     // 1: pass this beat through unmodified

    // beat entering the pipeline (from the input slice)
    output wire                 fire,       // beat accepted into the pipeline
    output wire [TDATA_W-1:0]   in_tdata,
    output wire                 in_tlast,
    output wire                 in_sof,
    output wire [15:0]          in_x,       // x of pixel 0
    output wire [15:0]          in_y,
    output wire [2*PPC-1:0]     in_color    // colour of each pixel
);

localparam SW   = TUSER_W + TDEST_W + 1;
localparam BW   = TDATA_W + SW;
localparam PW   = BPC + GW;                 // product width
localparam [BPC-1:0] PMAX  = {BPC{1'b1}};
localparam [15:0]    PPC16 = PPC;
localparam [PW-1:0]  RND   = 1 << (GF - 1);

// ---------------------------------------------------------------- input slice
wire [BW-1:0] i_beat;
wire          i_valid;
wire          room;                          // output FIFO has space for one more beat in flight

d9isp_axis_in #(.W(BW)) u_in (
    .clk(clk), .rst(rst),
    .s_data({s_tdata, s_tuser, s_tdest, s_tlast}), .s_valid(s_tvalid), .s_ready(s_tready),
    .m_data(i_beat), .m_valid(i_valid), .m_ready(room)
);

assign fire = i_valid && room;

wire [TUSER_W-1:0] i_tuser = i_beat[SW-1:TDEST_W+1];
assign in_tdata = i_beat[BW-1:SW];
assign in_tlast = i_beat[0];

// ---------------------------------------------------------------- position
reg [15:0] x_cnt;
reg [15:0] y_cnt;

assign in_sof = i_tuser[0];
assign in_x   = in_sof ? 16'd0 : x_cnt;
assign in_y   = in_sof ? 16'd0 : y_cnt;

always @(posedge clk) begin
    if (rst) begin
        x_cnt <= 16'd0;
        y_cnt <= 16'd0;
    end else if (fire) begin
        x_cnt <= in_tlast ? 16'd0 : in_x + PPC16;
        y_cnt <= in_tlast ? in_y + 16'd1 : in_y;
    end
end

// ---------------------------------------------------------------- pipeline (free running)
reg            v1, v2, v3, v4;
reg [SW-1:0]   sb1, sb2, sb3, sb4;
reg [BPC-1:0]  px1  [0:PPC-1];
reg [GW-1:0]   g1   [0:PPC-1];
reg [PW-1:0]   m2   [0:PPC-1];
reg [PW-1:0]   p3   [0:PPC-1];
reg [BPC-1:0]  o4   [0:PPC-1];
reg [TDATA_W-1:0] td1, td2, td3, td4;       // raw beat, for bypass
reg            bp1, bp2, bp3, bp4;
wire [TDATA_W-1:0] o_tdata;                 // processed beat

genvar k;
generate
for (k = 0; k < PPC; k = k + 1) begin : g_px
    wire [BPC-1:0] px_in = in_tdata[k*BPC +: BPC];
    wire           k_odd = (k % 2) == 1;
    wire           col_c = in_x[0] ^ k_odd ^ cfa_phase[0];
    wire           row_c = in_y[0] ^ cfa_phase[1];
    wire [1:0]     color = {row_c, col_c};
    wire [PW-1:0]  p_shift = p3[k] >> GF;
    assign in_color[2*k +: 2] = color;

    always @(posedge clk) begin
        px1[k] <= (px_in > offset) ? (px_in - offset) : {BPC{1'b0}};
        g1[k]  <= gain4[color*GW +: GW];
        m2[k]  <= px1[k] * g1[k];
        p3[k]  <= m2[k] + RND;
        o4[k]  <= (p_shift > {{GW{1'b0}}, PMAX}) ? PMAX : p_shift[BPC-1:0];
    end
    assign o_tdata[k*BPC +: BPC] = o4[k];
end
if (TDATA_W > PPC*BPC) begin : g_pad
    assign o_tdata[TDATA_W-1:PPC*BPC] = {(TDATA_W-PPC*BPC){1'b0}};
end
endgenerate

always @(posedge clk) begin
    td1 <= in_tdata; td2 <= td1; td3 <= td2; td4 <= td3;
    bp1 <= bypass;   bp2 <= bp1; bp3 <= bp2; bp4 <= bp3;
    sb1 <= i_beat[SW-1:0]; sb2 <= sb1; sb3 <= sb2; sb4 <= sb3;
end

always @(posedge clk) begin
    if (rst) begin
        v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0;
    end else begin
        v1 <= fire; v2 <= v1; v3 <= v2; v4 <= v3;
    end
end

// ---------------------------------------------------------------- output FIFO
d9isp_axis_out #(.W(TDATA_W + SW), .AW(4)) u_out (
    .clk(clk), .rst(rst),
    .room(room), .take(fire),
    .wr_data({bp4 ? td4 : o_tdata, sb4}), .wr_en(v4),
    .m_data({m_tdata, m_tuser, m_tdest, m_tlast}), .m_valid(m_tvalid), .m_ready(m_tready)
);

endmodule
