// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Colour correction matrix for linear RGB video (between v_demosaic and v_gamma_lut).
//
//   [R']   [M00 M01 M02] [R]   [OFF_R]
//   [G'] = [M10 M11 M12] [G] + [OFF_G]      each result rounded and clamped to [0, 2^BPC - 1]
//   [B']   [M20 M21 M22] [B]   [OFF_B]
//
// The matrix is only meaningful on linear data: after white balance (d9isp_awb) and demosaic, before
// the gamma LUT. With every row summing to 1.0, neutral colours stay neutral and AWB is not undone.
//
// Coefficients: signed 16 bit, 10 fractional bits (0x0400 = 1.0, range -32.0 .. +31.999).
// Offsets: signed 12 bit, in output pixel units.
// Software writes M00..M22 and OFF_R/G/B, then COMMIT = 1. The committed set takes effect at the
// next frame start (SOF beat), so a frame never mixes two matrices; writes without a COMMIT change
// nothing. ENABLE = 0 (latched at SOF too) gives the identity matrix.
//
// AXI4-Stream video in/out (TUSER[0] = SOF, TLAST = EOL), PPC pixels of 3 x BPC bits per beat in the
// Xilinx RGB order: pixel k, component c at TDATA[(3k + c) * BPC +: BPC] with c = 0 G, 1 B, 2 R
// (media bus RBG888_1X24). TKEEP/TSTRB/TID/TDEST/TUSER/TLAST travel with the beat unchanged; padding
// bits above 3 * PPC * BPC leave as zero.
//
// BYPASS (0x78) bit 0: from the next SOF the video leaves unmodified (raw TDATA, padding included,
// same latency). Out of reset BYPASS = BYPASS_DEFAULT (1), like d9isp_awb and d9isp_ae; the matrix and offsets
// out of reset are M_DEFAULT / O_DEFAULT (identity, zero unless the instance passes a calibrated set).
//
// Pipeline: a skid buffer (registered s_tready), then six stages that stall together:
//   1 pixel and coefficient registers, 2 products, 3 product registers (DSP48E2 M and P),
//   4 partial sums, 5 sums, 6 round, shift and clamp.
// 9 multipliers per pixel, one DSP48E2 each. Register map: docs/ISP_CCM.md.
module d9isp_ccm #
(
    parameter PPC            = 2,      // pixels per clock (1, 2, 4)
    parameter BPC            = 10,     // bits per colour component
    parameter TUSER_W        = 1,
    parameter TDEST_W        = 1,
    parameter TID_W          = 1,
    parameter ENABLE_DEFAULT = 1,
    parameter BYPASS_DEFAULT = 1,      // 1: video passes through unmodified out of reset until
                                       //    software clears BYPASS (configure_ccm.sh does)
    // matrix and offsets out of reset (all three register sets: written, committed, in use), so a calibrated
    // camera has its colours without software. M00 in the lowest 16 bits, then M01 .. M22; OFF_R lowest, then G, B
    parameter [9*16-1:0] M_DEFAULT = 144'h0400_0000_0000_0000_0400_0000_0000_0000_0400,   // identity
    parameter [3*12-1:0] O_DEFAULT = 36'h000_000_000
)
(
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis:m_axis:s_axi, ASSOCIATED_RESET aresetn" *)
    input  wire                                    aclk,
    input  wire                                    aresetn,

    input  wire [((3*PPC*BPC+7)/8)*8-1:0]          s_axis_tdata,
    input  wire [((3*PPC*BPC+7)/8)-1:0]            s_axis_tkeep,
    input  wire [((3*PPC*BPC+7)/8)-1:0]            s_axis_tstrb,
    input  wire [TUSER_W-1:0]                      s_axis_tuser,
    input  wire [TID_W-1:0]                        s_axis_tid,
    input  wire [TDEST_W-1:0]                      s_axis_tdest,
    input  wire                                    s_axis_tlast,
    input  wire                                    s_axis_tvalid,
    output wire                                    s_axis_tready,

    output wire [((3*PPC*BPC+7)/8)*8-1:0]          m_axis_tdata,
    output wire [((3*PPC*BPC+7)/8)-1:0]            m_axis_tkeep,
    output wire [((3*PPC*BPC+7)/8)-1:0]            m_axis_tstrb,
    output wire [TUSER_W-1:0]                      m_axis_tuser,
    output wire [TID_W-1:0]                        m_axis_tid,
    output wire [TDEST_W-1:0]                      m_axis_tdest,
    output wire                                    m_axis_tlast,
    output wire                                    m_axis_tvalid,
    input  wire                                    m_axis_tready,

    input  wire [7:0]                              s_axi_awaddr,
    input  wire                                    s_axi_awvalid,
    output wire                                    s_axi_awready,
    input  wire [31:0]                             s_axi_wdata,
    input  wire [3:0]                              s_axi_wstrb,
    input  wire                                    s_axi_wvalid,
    output wire                                    s_axi_wready,
    output wire [1:0]                              s_axi_bresp,
    output wire                                    s_axi_bvalid,
    input  wire                                    s_axi_bready,
    input  wire [7:0]                              s_axi_araddr,
    input  wire                                    s_axi_arvalid,
    output wire                                    s_axi_arready,
    output wire [31:0]                             s_axi_rdata,
    output wire [1:0]                              s_axi_rresp,
    output wire                                    s_axi_rvalid,
    input  wire                                    s_axi_rready
);

localparam TDATA_W = ((3*PPC*BPC+7)/8)*8;
localparam TK      = TDATA_W / 8;
localparam CW      = 16;                       // coefficient width
localparam CF      = 10;                       // coefficient fractional bits
localparam OW      = 12;                       // offset width
localparam PW      = BPC + 1 + CW;             // product width (signed)
localparam SUMW    = PW + 2;                   // sum width (signed)
localparam SBW     = 2*TK + TID_W + TDEST_W + TUSER_W + 1;   // keep, strb, id, dest, user, last
localparam [CW-1:0]  ONE  = 16'h0400;
localparam [31:0]    ID   = 32'h43434D31;      // "CCM1"
localparam [BPC-1:0] PMAX = {BPC{1'b1}};
localparam signed [SUMW-1:0] RND  = 1 <<< (CF - 1);
localparam signed [SUMW-1:0] SMAX = {{(SUMW-BPC-CF){1'b0}}, PMAX, {CF{1'b0}}};   // PMAX << CF

// Reset registered here and replicated: aresetn comes from one proc_sys_reset flop for the whole pipeline, whose
// route across the die does not fit one cycle of a 400+ MHz pipeline clock
(* max_fanout = 50 *) reg rst = 1'b1;
always @(posedge aclk) rst <= !aresetn;
integer i;

// ------------------------------------------------------------------ registers
wire        wr_en;
wire [5:0]  wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_data;

d9isp_axil_regs #(.AW(8)) u_regs (
    .clk(aclk), .rstn(aresetn),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb),
    .rd_idx(rd_idx), .rd_data(rd_data)
);

reg                 c_en, c_bypass, st_frame;
reg  signed [CW-1:0] sh_m  [0:8];              // written by software
reg  signed [OW-1:0] sh_o  [0:2];
reg  signed [CW-1:0] pd_m  [0:8];              // committed, waiting for the next SOF
reg  signed [OW-1:0] pd_o  [0:2];
reg                 pd_v;
reg  signed [CW-1:0] act_m [0:8];              // in use for the current frame
reg  signed [OW-1:0] act_o [0:2];
reg                 act_en, act_bypass;
reg  [31:0]         frame_cnt;

// beat entering the pipeline (after the skid buffer)
wire                fire, in_sof;

always @(posedge aclk) begin
    if (rst) begin
        c_en       <= (ENABLE_DEFAULT != 0);
        c_bypass   <= (BYPASS_DEFAULT != 0);
        st_frame   <= 1'b0;
        pd_v       <= 1'b0;
        act_en     <= (ENABLE_DEFAULT != 0);
        act_bypass <= (BYPASS_DEFAULT != 0);
        frame_cnt  <= 32'd0;
        for (i = 0; i < 9; i = i + 1) begin
            sh_m[i]  <= M_DEFAULT[16*i +: 16];
            pd_m[i]  <= M_DEFAULT[16*i +: 16];
            act_m[i] <= M_DEFAULT[16*i +: 16];
        end
        for (i = 0; i < 3; i = i + 1) begin
            sh_o[i]  <= O_DEFAULT[12*i +: 12];
            pd_o[i]  <= O_DEFAULT[12*i +: 12];
            act_o[i] <= O_DEFAULT[12*i +: 12];
        end
    end else begin
        // frame start: take the committed set, the enable and the bypass request
        if (fire && in_sof) begin
            st_frame   <= 1'b1;
            frame_cnt  <= frame_cnt + 32'd1;
            act_en     <= c_en;
            act_bypass <= c_bypass;
            if (pd_v) begin
                for (i = 0; i < 9; i = i + 1) act_m[i] <= pd_m[i];
                for (i = 0; i < 3; i = i + 1) act_o[i] <= pd_o[i];
                pd_v <= 1'b0;
            end
        end
        if (wr_en) begin
            if (wr_idx == 6'd0) c_en <= wr_data[0];
            // write 1 to clear; a frame start of this clock still sets it (R11, review 2026-12-17)
            if (wr_idx == 6'd1 && wr_data[0] && !(fire && in_sof)) st_frame <= 1'b0;
            if (wr_idx == 6'd2 && wr_data[0]) begin                       // COMMIT (wins over the SOF above)
                for (i = 0; i < 9; i = i + 1) pd_m[i] <= sh_m[i];
                for (i = 0; i < 3; i = i + 1) pd_o[i] <= sh_o[i];
                pd_v <= 1'b1;
            end
            if (wr_idx >= 6'd4 && wr_idx <= 6'd12) sh_m[wr_idx - 6'd4]  <= wr_data[CW-1:0];
            if (wr_idx >= 6'd13 && wr_idx <= 6'd15) sh_o[wr_idx - 6'd13] <= wr_data[OW-1:0];
            if (wr_idx == 6'd30) c_bypass <= wr_data[0];
        end
    end
end

always @(*) begin
    rd_data = 32'd0;
    if (rd_idx == 6'd0)                         rd_data = {31'd0, c_en};
    else if (rd_idx == 6'd1)                    rd_data = {29'd0, act_en, pd_v, st_frame};
    else if (rd_idx == 6'd2)                    rd_data = {31'd0, pd_v};
    else if (rd_idx >= 6'd4 && rd_idx <= 6'd12)   rd_data = {{(32-CW){sh_m[rd_idx - 6'd4][CW-1]}}, sh_m[rd_idx - 6'd4]};
    else if (rd_idx >= 6'd13 && rd_idx <= 6'd15)  rd_data = {{(32-OW){sh_o[rd_idx - 6'd13][OW-1]}}, sh_o[rd_idx - 6'd13]};
    else if (rd_idx >= 6'd16 && rd_idx <= 6'd24)  rd_data = {{(32-CW){act_m[rd_idx - 6'd16][CW-1]}}, act_m[rd_idx - 6'd16]};
    else if (rd_idx >= 6'd25 && rd_idx <= 6'd27)  rd_data = {{(32-OW){act_o[rd_idx - 6'd25][OW-1]}}, act_o[rd_idx - 6'd25]};
    else if (rd_idx == 6'd28)                   rd_data = frame_cnt;
    else if (rd_idx == 6'd30)                   rd_data = {23'd0, act_bypass, 7'd0, c_bypass};
    else if (rd_idx == 6'd31)                   rd_data = ID;
end

// ------------------------------------------------------------------ input slice
// Handshake (d9isp_axis_stage.v): registered input slice, free-running pipeline (no clock enable on its registers
// or DSPs), 16-deep output FIFO whose free space decides when the pipeline takes the next beat.
localparam BW = TDATA_W + SBW;

wire [BW-1:0]  i_beat;
wire           i_valid;
wire           room;                     // output FIFO has space for one more beat in flight

d9isp_axis_in #(.W(BW)) u_in (
    .clk(aclk), .rst(rst),
    .s_data({s_axis_tdata, s_axis_tkeep, s_axis_tstrb, s_axis_tid, s_axis_tdest, s_axis_tuser, s_axis_tlast}),
    .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
    .m_data(i_beat), .m_valid(i_valid), .m_ready(room)
);

assign fire = i_valid && room;

wire [TDATA_W-1:0] in_tdata = i_beat[BW-1:SBW];
wire [SBW-1:0]     in_sb    = i_beat[SBW-1:0];
assign in_sof = in_sb[1];                        // TUSER[0] sits above TLAST

// coefficients for the beat entering stage 1: a new frame may switch set, enable and bypass
wire use_new = in_sof && pd_v;
wire en_b    = in_sof ? c_en     : act_en;
wire byp_b   = in_sof ? c_bypass : act_bypass;

// ------------------------------------------------------------------ pipeline (free running)
reg                 v1, v2, v3, v4, v5, v6;
reg  [SBW-1:0]      sb1, sb2, sb3, sb4, sb5, sb6;
reg  [TDATA_W-1:0]  td1, td2, td3, td4, td5, td6;     // raw beat, for bypass
reg                 bp1, bp2, bp3, bp4, bp5, bp6;
reg  signed [OW-1:0] o1 [0:2], o2 [0:2], o3 [0:2];     // offsets with the beat
wire [TDATA_W-1:0]  o_tdata;

always @(posedge aclk) begin
    for (i = 0; i < 3; i = i + 1) begin
        o1[i] <= !en_b ? {OW{1'b0}} : (use_new ? pd_o[i] : act_o[i]);
        o2[i] <= o1[i];
        o3[i] <= o2[i];
    end
    td1 <= in_tdata; td2 <= td1; td3 <= td2; td4 <= td3; td5 <= td4; td6 <= td5;
    bp1 <= byp_b;    bp2 <= bp1; bp3 <= bp2; bp4 <= bp3; bp5 <= bp4; bp6 <= bp5;
    sb1 <= in_sb;    sb2 <= sb1; sb3 <= sb2; sb4 <= sb3; sb5 <= sb4; sb6 <= sb5;
end

always @(posedge aclk) begin
    if (rst) begin
        v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; v4 <= 1'b0; v5 <= 1'b0; v6 <= 1'b0;
    end else begin
        v1 <= fire; v2 <= v1; v3 <= v2; v4 <= v3; v5 <= v4; v6 <= v5;
    end
end

genvar k;
generate
for (k = 0; k < PPC; k = k + 1) begin : g_px
    // inputs and outputs in matrix order: 0 R, 1 G, 2 B
    wire [BPC-1:0] in_r = in_tdata[(3*k+2)*BPC +: BPC];
    wire [BPC-1:0] in_g = in_tdata[(3*k+0)*BPC +: BPC];
    wire [BPC-1:0] in_b = in_tdata[(3*k+1)*BPC +: BPC];

    reg  signed [BPC:0]    x1 [0:2];             // pixel, as signed (one zero bit on top)
    reg  signed [CW-1:0]   c1 [0:8];             // coefficients with the beat, one copy per pixel so that each
                                                 // can sit in its DSP's B input register (a shared copy feeds
                                                 // PPC DSPs from the fabric and missed 450 MHz in the design)
    reg  signed [PW-1:0]   m2 [0:8];             // products (DSP M register)
    reg  signed [PW-1:0]   p3 [0:8];             // products (DSP P register)
    reg  signed [SUMW-1:0] a4 [0:2], b4 [0:2];   // partial sums
    reg  signed [SUMW-1:0] s5 [0:2];             // sums, Q.CF
    reg  [BPC-1:0]         q6 [0:2];             // rounded, clamped

    integer r, c;
    always @(posedge aclk) begin
        for (r = 0; r < 9; r = r + 1)
            c1[r] <= !en_b ? ((r % 4 == 0) ? ONE : {CW{1'b0}}) : (use_new ? pd_m[r] : act_m[r]);
        x1[0] <= $signed({1'b0, in_r});
        x1[1] <= $signed({1'b0, in_g});
        x1[2] <= $signed({1'b0, in_b});
        for (r = 0; r < 3; r = r + 1) begin
            for (c = 0; c < 3; c = c + 1) begin
                m2[3*r+c] <= x1[c] * c1[3*r+c];
                p3[3*r+c] <= m2[3*r+c];
            end
            a4[r] <= p3[3*r] + p3[3*r+1];
            b4[r] <= p3[3*r+2] + ($signed(o3[r]) <<< CF) + RND;
            s5[r] <= a4[r] + b4[r];
            q6[r] <= (s5[r] < 0) ? {BPC{1'b0}} : (s5[r] >= SMAX) ? PMAX : s5[r][CF +: BPC];
        end
    end

    assign o_tdata[(3*k+2)*BPC +: BPC] = q6[0];
    assign o_tdata[(3*k+0)*BPC +: BPC] = q6[1];
    assign o_tdata[(3*k+1)*BPC +: BPC] = q6[2];
end
if (TDATA_W > 3*PPC*BPC) begin : g_pad
    assign o_tdata[TDATA_W-1:3*PPC*BPC] = {(TDATA_W-3*PPC*BPC){1'b0}};
end
endgenerate

// ------------------------------------------------------------------ output FIFO
d9isp_axis_out #(.W(BW), .AW(4)) u_out (
    .clk(aclk), .rst(rst),
    .room(room), .take(fire),
    .wr_data({bp6 ? td6 : o_tdata, sb6}), .wr_en(v6),
    .m_data({m_axis_tdata, m_axis_tkeep, m_axis_tstrb, m_axis_tid, m_axis_tdest, m_axis_tuser, m_axis_tlast}),
    .m_valid(m_axis_tvalid), .m_ready(m_axis_tready)
);

endmodule
