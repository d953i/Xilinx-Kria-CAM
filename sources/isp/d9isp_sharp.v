// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Sharpening (unsharp mask on the brightness) for an RGB AXI4-Stream, between d9isp_gamma and d9isp_scaler.
//
// Stream: PPC RGB pixels per beat, pixel k = {R, B, G} in TDATA[3*k*BPC +: 3*BPC] (G in the low bits, as d9isp_gamma
// gives it). TUSER[0] SOF, TLAST EOL, TDEST passed on (that of the frame's SOF beat).
//
// Per pixel, with Y = (R + 2G + B + 2) >> 2 and its 5x5 neighbourhood (d9isp_win5; at the frame borders the row or
// column on the other side of the centre stands in):
//   blur = (sum_rc k_r k_c Y_rc + 128) >> 8           k = 1 4 6 4 1 (Gaussian, sum 256)
//   d    = Y - blur                                   detail, signed
//   c    = max(|d| - THRESH, 0)                       coring: small details (noise) are not amplified
//   a    = min((c * STRENGTH) >> 6, LIMIT)            STRENGTH 64 = 1.0; LIMIT caps over- / undershoot (halos)
//   out  = clamp(R / G / B + sign(d) * a)             the same amount added to the three components keeps the hue
//
// Settings are taken at each frame start. BYPASS (0x78) bit 0: from the next SOF the pixels leave unmodified (same
// latency); CHANGED still counts the pixels the filter would change. Out of reset BYPASS = BYPASS_DEFAULT (1).
//
// Latency: two rows (d9isp_win5 on Y; the RGB pixels wait in a FIFO of 2 rows next to it, UltraRAM, so the window's
// line buffer holds Y only). The frame's last two rows leave after FLUSH clocks without input (d9isp_win5, "Frame
// end"). Behind d9isp_dpc and d9isp_bnr (the IAS1 / RPi pipelines) the input's last rows come late: the DPC sends its
// last two after its FLUSH, the BNR its own after its FLUSH, the demosaic follows them. FLUSH must be longer than that
// gap plus a line period (16384 + 32768 + 2 lines: about 58 k clocks at 400 MHz): 98304 by default. Gap and FLUSH
// together exceed the AR1335's vertical blanking (127 k clocks at 400 MHz), so there the next SOF ends the frame, whole
// (sim/isp/test_raw_chain.py frame_ends).
//
// Pipeline after the window: column sums (2 stages), row sum (2), blur, detail, distance, coring, product (DSP, 2
// stages), limit, signed amount, add + clamp, output mux. One DSP slice per pixel. Register map: docs/ISP_SHARP.md.

module d9isp_sharp #
(
    parameter PPC            = 4,               // pixels per beat: 1, 2 or 4
    parameter BPC            = 10,              // bits per component
    parameter MAX_COLS       = 5120,            // longest line in pixels
    parameter URAM           = 1,               // line buffer and RGB FIFO in UltraRAM (else block RAM)
    parameter TUSER_W        = 1,
    parameter TDEST_W        = 1,
    parameter FLUSH_DEFAULT  = 98304,           // clocks: 246 us at 400 MHz, 492 us at 200 MHz (see above)
    parameter BYPASS_DEFAULT = 1,               // 1: video passes through unmodified out of reset
    parameter TDATA_W        = ((3*PPC*BPC+7)/8)*8
)
(
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis:m_axis:s_axi, ASSOCIATED_RESET aresetn" *)
    input  wire                                aclk,
    input  wire                                aresetn,

    input  wire [TDATA_W-1:0]                  s_axis_tdata,
    input  wire [TUSER_W-1:0]                  s_axis_tuser,
    input  wire [TDEST_W-1:0]                  s_axis_tdest,
    input  wire                                s_axis_tlast,
    input  wire                                s_axis_tvalid,
    output wire                                s_axis_tready,

    output wire [TDATA_W-1:0]                  m_axis_tdata,
    output wire [TUSER_W-1:0]                  m_axis_tuser,
    output wire [TDEST_W-1:0]                  m_axis_tdest,
    output wire                                m_axis_tlast,
    output wire                                m_axis_tvalid,
    input  wire                                m_axis_tready,

    input  wire [7:0]                          s_axi_awaddr,
    input  wire                                s_axi_awvalid,
    output wire                                s_axi_awready,
    input  wire [31:0]                         s_axi_wdata,
    input  wire [3:0]                          s_axi_wstrb,
    input  wire                                s_axi_wvalid,
    output wire                                s_axi_wready,
    output wire [1:0]                          s_axi_bresp,
    output wire                                s_axi_bvalid,
    input  wire                                s_axi_bready,
    input  wire [7:0]                          s_axi_araddr,
    input  wire                                s_axi_arvalid,
    output wire                                s_axi_arready,
    output wire [31:0]                         s_axi_rdata,
    output wire [1:0]                          s_axi_rresp,
    output wire                                s_axi_rvalid,
    input  wire                                s_axi_rready
);

localparam PXW = 3*BPC;                         // one RGB pixel
localparam RW  = PPC*PXW;                       // one beat of RGB pixels
localparam [31:0] ID = 32'h53485031;            // "SHP1"
localparam [7:0]       STRENGTH_D = 8'd64;      // 1.0
localparam [BPC-1:0]   THRESH_D   = 4 << (BPC - 10 > 0 ? BPC - 10 : 0);
localparam [BPC-1:0]   LIMIT_D    = 64 << (BPC - 10 > 0 ? BPC - 10 : 0);
localparam [BPC-1:0]   PMAX       = {BPC{1'b1}};

(* max_fanout = 50 *) reg rst = 1'b1;
always @(posedge aclk) rst <= !aresetn;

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

reg  [7:0]     c_str;                          // STRENGTH 0x20
reg  [BPC-1:0] c_thr;                          // THRESH   0x24
reg  [BPC-1:0] c_lim;                          // LIMIT    0x28
reg  [19:0]    c_flush;                        // FLUSH    0x10
reg            c_bypass;
reg            st_frame, st_late;
reg  [23:0]    cnt_chg;                        // of the last complete frame
reg  [31:0]    frame_cnt;
reg  [15:0]    size_w, size_h;
reg            act_bypass;
wire           late;
reg            snap;                           // a frame has left the filter: counter copied

always @(posedge aclk) begin
    if (rst) begin
        c_str <= STRENGTH_D; c_thr <= THRESH_D; c_lim <= LIMIT_D;
        c_flush  <= FLUSH_DEFAULT;
        c_bypass <= (BYPASS_DEFAULT != 0);
        st_frame <= 1'b0; st_late <= 1'b0;
    end else begin
        if (wr_en) begin
            case (wr_idx)
            6'd1:  begin
                       if (wr_data[0]) st_frame <= 1'b0;                  // write 1 to clear
                       if (wr_data[1]) st_late  <= 1'b0;
                   end
            6'd4:  c_flush <= wr_data[19:0];
            6'd8:  c_str   <= wr_data[7:0];
            6'd9:  c_thr   <= wr_data[BPC-1:0];
            6'd10: c_lim   <= wr_data[BPC-1:0];
            6'd30: c_bypass <= wr_data[0];
            default: ;
            endcase
        end
        if (snap) st_frame <= 1'b1;                                        // an event wins over the clear
        if (late) st_late  <= 1'b1;
    end
end

always @(*) begin
    case (rd_idx)
    6'd1:  rd_data = {30'd0, st_late, st_frame};
    6'd4:  rd_data = {12'd0, c_flush};
    6'd8:  rd_data = {24'd0, c_str};
    6'd9:  rd_data = {{(32-BPC){1'b0}}, c_thr};
    6'd10: rd_data = {{(32-BPC){1'b0}}, c_lim};
    6'd16: rd_data = {8'd0, cnt_chg};
    6'd18: rd_data = frame_cnt;
    6'd19: rd_data = {size_h, size_w};
    6'd30: rd_data = {23'd0, act_bypass, 7'd0, c_bypass};
    6'd31: rd_data = ID;
    default: rd_data = 32'd0;
    endcase
end

// ------------------------------------------------------------------ input slice (with Y), window on Y, RGB FIFO
// Y of every input pixel is computed in front of the input slice (one 3-input add per pixel), so the window and the
// FIFO both take registered values.
wire [PPC*BPC-1:0] s_y;
genvar g;
generate
for (g = 0; g < PPC; g = g + 1) begin : g_y
    wire [BPC-1:0] sg = s_axis_tdata[g*PXW         +: BPC];
    wire [BPC-1:0] sb = s_axis_tdata[g*PXW + BPC   +: BPC];
    wire [BPC-1:0] sr = s_axis_tdata[g*PXW + 2*BPC +: BPC];
    wire [BPC+1:0] ys = {2'b00, sr} + {1'b0, sg, 1'b0} + {2'b00, sb} + 2;
    assign s_y[g*BPC +: BPC] = ys[BPC+1:2];
end
endgenerate

localparam IBW = PPC*BPC + RW + 2;
wire [IBW-1:0] i_beat;
wire           i_valid, i_take, i_dat, room, take;
wire           i_sof = i_beat[1];
wire [TDEST_W-1:0] i_dest;
wire [RW-1:0]  i_rgb = i_beat[2 +: RW];
wire [PPC*BPC-1:0] i_y = i_beat[2 + RW +: PPC*BPC];

d9isp_axis_in #(.W(IBW + TDEST_W)) u_in (
    .clk(aclk), .rst(rst),
    .s_data({s_axis_tdest, s_y, s_axis_tdata[RW-1:0], s_axis_tuser[0], s_axis_tlast}),
    .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
    .m_data({i_dest, i_beat}), .m_valid(i_valid), .m_ready(i_take)
);

wire                  w_go, w_sof, w_eol, w_eof;
wire [PPC*25*BPC-1:0] w_tap;

d9isp_win5 #(.PPC(PPC), .BPC(BPC), .MAX_COLS(MAX_COLS), .URAM(URAM)) u_win (
    .clk(aclk), .rst(rst), .flush(c_flush),
    .i_px(i_y), .i_sof(i_sof), .i_eol(i_beat[0]), .i_valid(i_valid), .i_take(i_take), .i_dat(i_dat),
    .room(room), .take(take),
    .w_go(w_go), .w_sof(w_sof), .w_eol(w_eol), .w_eof(w_eof), .w_tap(w_tap), .late(late)
);

// RGB of every beat the window takes, read back in the same order with its window beat (two rows later at most,
// plus a few beats: the FIFO holds 2 rows + 64 beats). Each frame's first window beat reads from where that frame's
// SOF beat was written, so a frame cut short (an early SOF) cannot shift the frames after it. The window issues all
// slots of a frame before it takes the next SOF beat, so one saved address is enough.
localparam FAW = $clog2(2 * ((MAX_COLS + PPC - 1) / PPC) + 64);
reg  [FAW-1:0] f_wa, f_ra, f_sa;
wire [FAW-1:0] f_rd = w_sof ? f_sa : f_ra;     // read address of a window beat
always @(posedge aclk) begin
    if (rst) begin
        f_wa <= {FAW{1'b0}}; f_ra <= {FAW{1'b0}}; f_sa <= {FAW{1'b0}};
    end else begin
        if (i_dat) f_wa <= f_wa + 1'b1;
        if (i_dat && i_sof) f_sa <= f_wa;
        if (w_go)  f_ra <= f_rd + 1'b1;
    end
end
reg  [RW-1:0] f_q1;                             // stage 1
generate
if (URAM) begin : g_fu
    (* ram_style = "ultra" *) reg [RW-1:0] fm [0:(1 << FAW) - 1];
    always @(posedge aclk) begin
        if (i_dat) fm[f_wa] <= i_rgb;
        f_q1 <= fm[f_rd];
    end
end else begin : g_fb
    (* ram_style = "block" *) reg [RW-1:0] fm [0:(1 << FAW) - 1];
    always @(posedge aclk) begin
        if (i_dat) fm[f_wa] <= i_rgb;
        f_q1 <= fm[f_rd];
    end
end
endgenerate

// TDEST is the same for a whole frame: that of its SOF beat
reg [TDEST_W-1:0] dest_in, dest_act;
always @(posedge aclk) if (i_take && i_sof) dest_in <= i_dest;

// ------------------------------------------------------------------ settings of the frame in the pipeline
// taken at the first window beat of a frame (two rows of slots lie between frames, more than the pipeline is long)
reg  [7:0]     a_str;
reg  [BPC-1:0] a_thr, a_lim;
always @(posedge aclk) begin
    if (rst) begin
        act_bypass <= (BYPASS_DEFAULT != 0);
        dest_act   <= {TDEST_W{1'b0}};
    end else if (w_go && w_sof) begin
        act_bypass <= c_bypass;
        dest_act   <= dest_in;
    end
    if (w_go && w_sof) begin
        a_str <= c_str; a_thr <= c_thr; a_lim <= c_lim;
    end
end

// ------------------------------------------------------------------ pipeline
// 1 row pairs, 2 column sums, 3 column pairs, 4 window sum, 5 blur, 6 detail, 7 distance, 8 coring, 9/10 x STRENGTH,
// 11 limit, 12 signed amount, 13 add + clamp, 14 output mux
localparam ST = 14;
localparam PW = BPC + 8;                        // cored detail x STRENGTH
reg  [ST:1] go_p, sof_p, eol_p, eof_p;
always @(posedge aclk) begin
    go_p  <= rst ? {ST{1'b0}} : {go_p[ST-1:1], w_go};
    sof_p <= {sof_p[ST-1:1], w_sof};
    eol_p <= {eol_p[ST-1:1], w_eol};
    eof_p <= {eof_p[ST-1:1], w_eof};
end

// RGB of the beat along the pipeline (stage 1 from the FIFO)
reg [RW-1:0] cq [2:13];
integer q;
always @(posedge aclk) begin
    cq[2] <= f_q1;
    for (q = 3; q <= 13; q = q + 1) cq[q] <= cq[q-1];
end

wire [RW-1:0]  o_px;
wire [PPC-1:0] chg;                             // stage 13: the filter changes the pixel

generate
for (g = 0; g < PPC; g = g + 1) begin : g_px
    // Y tap (row, column)
    wire [BPC-1:0] y [0:4][0:4];
    genvar r, c;
    for (r = 0; r < 5; r = r + 1) begin : g_r
        for (c = 0; c < 5; c = c + 1) begin : g_c
            assign y[r][c] = w_tap[(g*25 + r*5 + c)*BPC +: BPC];
        end
    end

    // 1: rows 0 + 4, 1 + 3, 6 x row 2, per column
    reg [BPC:0]   a1 [0:4];
    reg [BPC:0]   b1 [0:4];
    reg [BPC+2:0] m1 [0:4];
    reg [BPC-1:0] yc [1:5];
    integer k;
    always @(posedge aclk) begin
        for (k = 0; k < 5; k = k + 1) begin
            a1[k] <= {1'b0, y[0][k]} + {1'b0, y[4][k]};
            b1[k] <= {1'b0, y[1][k]} + {1'b0, y[3][k]};
            m1[k] <= {1'b0, y[2][k], 2'b00} + {2'b00, y[2][k], 1'b0};
        end
        yc[1] <= y[2][2];
        for (k = 2; k <= 5; k = k + 1) yc[k] <= yc[k-1];
    end
    // 2: column sums (weights 1 4 6 4 1, up to 16 x Y)
    reg [BPC+3:0] v2 [0:4];
    always @(posedge aclk)
        for (k = 0; k < 5; k = k + 1) v2[k] <= {3'b000, a1[k]} + {1'b0, b1[k], 2'b00} + {1'b0, m1[k]};
    // 3: columns 0 + 4, 1 + 3, 6 x column 2
    reg [BPC+4:0] a3, b3;
    reg [BPC+6:0] m3;
    always @(posedge aclk) begin
        a3 <= {1'b0, v2[0]} + {1'b0, v2[4]};
        b3 <= {1'b0, v2[1]} + {1'b0, v2[3]};
        m3 <= {1'b0, v2[2], 2'b00} + {2'b00, v2[2], 1'b0};
    end
    // 4: window sum (up to 256 x Y)
    reg [BPC+7:0] s4;
    always @(posedge aclk) s4 <= {3'b000, a3} + {1'b0, b3, 2'b00} + {1'b0, m3};
    // 5: blur
    wire [BPC+7:0] s4r = s4 + 128;
    reg  [BPC-1:0] bl5;
    always @(posedge aclk) bl5 <= s4r[BPC+7:8];
    // 6: detail (signed)
    reg signed [BPC:0] d6;
    always @(posedge aclk) d6 <= $signed({1'b0, yc[5]}) - $signed({1'b0, bl5});
    // 7: distance and sign
    reg [BPC-1:0] ad7;
    reg           sg [7:12];
    integer j;
    always @(posedge aclk) begin
        ad7   <= d6[BPC] ? -d6[BPC-1:0] : d6[BPC-1:0];
        sg[7] <= d6[BPC];
        for (j = 8; j <= 12; j = j + 1) sg[j] <= sg[j-1];
    end
    // 8: coring
    wire [BPC:0]  cd = {1'b0, ad7} - {1'b0, a_thr};
    reg  [BPC-1:0] co8;
    always @(posedge aclk) co8 <= cd[BPC] ? {BPC{1'b0}} : cd[BPC-1:0];
    // 9, 10: x STRENGTH (DSP: multiplier, output register)
    (* use_dsp = "yes" *) reg [PW-1:0] m9, m10;
    always @(posedge aclk) begin
        m9  <= co8 * a_str;
        m10 <= m9;
    end
    // 11: >> 6, limit
    wire [PW-7:0]  sh = m10[PW-1:6];
    reg  [BPC-1:0] a11;
    always @(posedge aclk) a11 <= (sh > {{(PW-6-BPC){1'b0}}, a_lim}) ? a_lim : sh[BPC-1:0];
    // 12: signed amount
    reg signed [BPC:0] dl12;
    always @(posedge aclk) dl12 <= sg[11] ? -$signed({1'b0, a11}) : $signed({1'b0, a11});
    // 13: add to R, G, B with clamp
    reg [PXW-1:0] o13;
    integer e;
    reg signed [BPC+1:0] t13;
    always @(posedge aclk)
        for (e = 0; e < 3; e = e + 1) begin
            t13 = $signed({2'b00, cq[12][g*PXW + e*BPC +: BPC]}) + dl12;
            o13[e*BPC +: BPC] <= t13[BPC+1] ? {BPC{1'b0}} : t13[BPC] ? PMAX : t13[BPC-1:0];
        end
    assign chg[g] = (o13 != cq[13][g*PXW +: PXW]);
    // 14: output
    reg [PXW-1:0] o14;
    always @(posedge aclk) o14 <= act_bypass ? cq[13][g*PXW +: PXW] : o13;
    assign o_px[g*PXW +: PXW] = o14;
end
endgenerate

// ------------------------------------------------------------------ counters
// changed pixels of the beat, then of the frame; copied with the frame's last beat
reg  [2:0]  n_chg;                             // with stage 14
reg  [23:0] acc_chg;
reg  [15:0] cx, cy;
reg  [2:0]  pch;
integer m;
always @(*) begin
    pch = 3'd0;
    for (m = 0; m < PPC; m = m + 1) pch = pch + {2'd0, chg[m]};
end
wire [23:0] sum_chg = acc_chg + {21'd0, n_chg};
localparam [15:0] PPC16 = PPC;
always @(posedge aclk) begin
    n_chg <= pch;
    if (rst) begin
        acc_chg <= 24'd0; cnt_chg <= 24'd0;
        cx <= 16'd0; cy <= 16'd0; size_w <= 16'd0; size_h <= 16'd0; frame_cnt <= 32'd0; snap <= 1'b0;
    end else begin
        snap <= go_p[ST] && eof_p[ST];
        if (go_p[ST]) begin
            acc_chg <= eof_p[ST] ? 24'd0 : sum_chg;
            cx      <= eol_p[ST] ? 16'd0 : cx + PPC16;
            if (eol_p[ST]) cy <= eof_p[ST] ? 16'd0 : cy + 16'd1;
            if (eof_p[ST]) begin
                cnt_chg   <= sum_chg;
                size_w    <= cx + PPC16; size_h <= cy + 16'd1;
                frame_cnt <= frame_cnt + 32'd1;
            end
        end
    end
end

// ------------------------------------------------------------------ output FIFO
// a beat is written 20 clocks after the slot that reserved its place (6 window + 14 pipeline)
wire [TDATA_W-1:0] o_data = o_px;              // zero padded
wire [TUSER_W-1:0] o_user = sof_p[ST];
d9isp_axis_out #(.W(TDATA_W + TUSER_W + TDEST_W + 1), .AW(5)) u_out (
    .clk(aclk), .rst(rst),
    .room(room), .take(take),
    .wr_data({o_data, o_user, dest_act, eol_p[ST]}), .wr_en(go_p[ST]),
    .m_data({m_axis_tdata, m_axis_tuser, m_axis_tdest, m_axis_tlast}),
    .m_valid(m_axis_tvalid), .m_ready(m_axis_tready)
);

endmodule
