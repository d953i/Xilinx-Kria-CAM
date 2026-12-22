// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Bayer noise reduction for a raw Bayer AXI4-Stream, between d9isp_lsc and d9isp_awb.
//
// Edge-preserving smoothing of each colour plane: a pixel C and its 8 neighbours n_i of the same colour, two rows /
// columns away (5x5 window, d9isp_win5; at the frame borders the neighbour on the other side counts twice). Each
// neighbour gets a weight from how close it is to C, measured in units of the noise expected at C's level:
//   e_i   = n_i - C
//   idx_i = min(15, (|e_i| * SCALE[C >> (BPC - 4)]) >> 6)     SCALE: 16 levels of C, 8 bits (64 = one code per step)
//   w_i   = WEIGHT[idx_i]                                     WEIGHT: 16 entries, 0..255
//   out   = C + ((sum_i w_i * e_i + 1024) >> 11)              arithmetic shift (rounds half up)
// The denominator is fixed (8 x 256), so there is no divider: all weights 228 give about the mean of the 9 pixels,
// 255 nearly the mean of the 8 neighbours. Where only some neighbours are similar (edges, texture) the pixel moves
// less, which is the edge-preserving part. out stays between C and the neighbours (w_i < 256), no clipping needed.
// SCALE follows the noise of the sensor: shot noise grows with the level, so brighter levels get a smaller SCALE.
// The Bayer phase does not matter (same colour = same phase), black level is not subtracted.
//
// Settings (tables included) are taken at each frame start. BYPASS (0x78) bit 0: from the next SOF the pixels leave
// unmodified (same latency); CHANGED still counts the pixels the filter would change. Out of reset BYPASS =
// BYPASS_DEFAULT (1), like the other d9isp blocks.
//
// Latency: two rows (d9isp_win5), so the frame's last two rows leave after FLUSH clocks without input (d9isp_win5,
// "Frame end"): set it longer than the line period and shorter than the vertical blanking. Behind d9isp_dpc (same
// window) it must also be longer than the DPC's FLUSH plus a line period: the DPC sends its last two rows only after its
// own flush, and a shorter FLUSH here ends the frame first and drops them (seen on the KV260 2026-12-15: 3118 rows).
//
// Pipeline after the window: differences, SCALE, distance product (DSP, 2 stages), index, WEIGHT, weighted
// differences (DSP, 2 stages), 3 adder stages, result, output mux. Per pixel 16 DSP slices. Register map:
// docs/ISP_BNR.md.

module d9isp_bnr #
(
    parameter PPC            = 2,               // pixels per beat: 1, 2 or 4
    parameter BPC            = 10,              // bits per pixel
    parameter MAX_COLS       = 5120,            // longest line in pixels
    parameter URAM           = 1,               // line buffer in UltraRAM (else block RAM)
    parameter TUSER_W        = 1,
    parameter TDEST_W        = 10,
    parameter FLUSH_DEFAULT  = 32768,           // clocks: 82 us at 400 MHz, 164 us at 200 MHz (above d9isp_dpc's 16384)
    parameter BYPASS_DEFAULT = 1                // 1: video passes through unmodified out of reset
)
(
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis:m_axis:s_axi, ASSOCIATED_RESET aresetn" *)
    input  wire                                aclk,
    input  wire                                aresetn,

    input  wire [((PPC*BPC+7)/8)*8-1:0]        s_axis_tdata,
    input  wire [TUSER_W-1:0]                  s_axis_tuser,
    input  wire [TDEST_W-1:0]                  s_axis_tdest,
    input  wire                                s_axis_tlast,
    input  wire                                s_axis_tvalid,
    output wire                                s_axis_tready,

    output wire [((PPC*BPC+7)/8)*8-1:0]        m_axis_tdata,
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

localparam TDATA_W = ((PPC*BPC+7)/8)*8;
localparam [31:0] ID = 32'h424E5231;            // "BNR1"
// default tables: WEIGHT = round(228 * exp(-(idx / 5)^2)), SCALE = 16 (index = distance / 4: the weight halves at about 17 codes)
localparam [127:0] WEIGHT_D = {8'd0, 8'd0, 8'd0, 8'd1, 8'd2, 8'd4, 8'd9, 8'd18,            // entries 15..8
                               8'd32, 8'd54, 8'd84, 8'd120, 8'd159, 8'd194, 8'd219, 8'd228};  // 7..0
localparam [7:0]   SCALE_D  = 8'd16;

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

reg  [7:0]     c_wt [0:15];                    // WEIGHT, 0x20..0x2C: entry 4j+k in byte k of word j
reg  [7:0]     c_sc [0:15];                    // SCALE,  0x30..0x3C
reg  [19:0]    c_flush;
reg            c_bypass;
reg            st_frame, st_late;
reg  [31:0]    cnt_chg;                        // of the last complete frame (32 bits: no wrap, review R9)
reg  [31:0]    frame_cnt;
reg  [15:0]    size_w, size_h;
reg            act_bypass;
wire           late;
reg            snap;                           // a frame has left the filter: counter copied

integer t;
always @(posedge aclk) begin
    if (rst) begin
        for (t = 0; t < 16; t = t + 1) begin
            c_wt[t] <= WEIGHT_D[t*8 +: 8];
            c_sc[t] <= SCALE_D;
        end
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
            6'd8, 6'd9, 6'd10, 6'd11:
                   for (t = 0; t < 4; t = t + 1) c_wt[{wr_idx[1:0], 2'd0} + t] <= wr_data[t*8 +: 8];
            6'd12, 6'd13, 6'd14, 6'd15:
                   for (t = 0; t < 4; t = t + 1) c_sc[{wr_idx[1:0], 2'd0} + t] <= wr_data[t*8 +: 8];
            6'd30: c_bypass <= wr_data[0];
            default: ;
            endcase
        end
        if (snap) st_frame <= 1'b1;                                        // an event wins over the clear
        if (late) st_late  <= 1'b1;
    end
end

wire [3:0] rd_q = {rd_idx[1:0], 2'd0};
always @(*) begin
    case (rd_idx)
    6'd1:  rd_data = {30'd0, st_late, st_frame};
    6'd4:  rd_data = {12'd0, c_flush};
    6'd8, 6'd9, 6'd10, 6'd11:
           rd_data = {c_wt[rd_q + 4'd3], c_wt[rd_q + 4'd2], c_wt[rd_q + 4'd1], c_wt[rd_q]};
    6'd12, 6'd13, 6'd14, 6'd15:
           rd_data = {c_sc[rd_q + 4'd3], c_sc[rd_q + 4'd2], c_sc[rd_q + 4'd1], c_sc[rd_q]};
    6'd16: rd_data = cnt_chg;
    6'd18: rd_data = frame_cnt;
    6'd19: rd_data = {size_h, size_w};
    6'd30: rd_data = {23'd0, act_bypass, 7'd0, c_bypass};
    6'd31: rd_data = ID;
    default: rd_data = 32'd0;
    endcase
end

// ------------------------------------------------------------------ input slice and window
localparam IBW = PPC*BPC + 2;
wire [IBW-1:0] i_beat;
wire           i_valid, i_take, room, take;
wire           i_sof = i_beat[1];
wire [TDEST_W-1:0] i_dest;

d9isp_axis_in #(.W(IBW + TDEST_W)) u_in (
    .clk(aclk), .rst(rst),
    .s_data({s_axis_tdest, s_axis_tdata[PPC*BPC-1:0], s_axis_tuser[0], s_axis_tlast}),
    .s_valid(s_axis_tvalid), .s_ready(s_axis_tready),
    .m_data({i_dest, i_beat}), .m_valid(i_valid), .m_ready(i_take)
);

wire                  w_go, w_sof, w_eol, w_eof;
wire [PPC*25*BPC-1:0] w_tap;

d9isp_win5 #(.PPC(PPC), .BPC(BPC), .MAX_COLS(MAX_COLS), .URAM(URAM)) u_win (
    .clk(aclk), .rst(rst), .flush(c_flush),
    .i_px(i_beat[2 +: PPC*BPC]), .i_sof(i_sof), .i_eol(i_beat[0]), .i_valid(i_valid), .i_take(i_take), .i_dat(),
    .room(room), .take(take),
    .w_go(w_go), .w_sof(w_sof), .w_eol(w_eol), .w_eof(w_eof), .w_tap(w_tap), .late(late)
);

// TDEST (virtual channel and data type) is the same for a whole frame: that of its SOF beat
reg [TDEST_W-1:0] dest_in, dest_act;
always @(posedge aclk) if (i_take && i_sof) dest_in <= i_dest;

// ------------------------------------------------------------------ settings of the frame in the pipeline
// Taken at the first window beat of a frame, valid from stage 1 on (the tables are first read in stages 2 and 6). At
// least two rows of slots lie between the last beat of a frame and the first one of the next, more than the pipeline
// is long, so all stages use them directly.
// Off 2026-12-21 (size): two flip-flop tables copied at the frame's first beat; every pixel read WEIGHT through a
// 16:1 multiplexer per neighbour (512 LUTs at 2 pixels per clock) and SCALE through one more.
//reg  [7:0] a_wt [0:15];
//reg  [7:0] a_sc [0:15];
//integer u;
// 2026-12-21: both tables twice in distributed RAM (bank a_bank is the frame's, read by the pipeline). The registers
// are copied into the other bank all the time, one entry per clock, and a frame's first beat switches banks, so a
// frame still has one table from its first beat to its last. A register write less than 16 clocks before that beat
// may reach the frame after it only in part (the frame after that one has all of it); before, a frame could already
// start between the four register writes of a table.
// WEIGHT has one read per neighbour and pixel (16 at 2 pixels per clock): one RAM with that many read ports Vivado
// builds from registers ("DRAM implementation is not possible", 1152 LUTs), so each neighbour has its own copy
// (wt_m, below), all written alike.
(* ram_style = "distributed" *) reg [7:0] a_sc [0:31];
reg        a_bank;
reg  [3:0] cp_i;
wire [4:0] cp_a  = {~a_bank, cp_i};             // entry written this clock
wire [7:0] cp_wt = c_wt[cp_i];
always @(posedge aclk) begin
    cp_i <= rst ? 4'd0 : cp_i + 4'd1;
    a_sc[cp_a] <= c_sc[cp_i];
    if (rst)                a_bank <= 1'b0;
    else if (w_go && w_sof) a_bank <= ~a_bank;
end
always @(posedge aclk) begin
    if (rst) begin
        act_bypass <= (BYPASS_DEFAULT != 0);
        dest_act   <= {TDEST_W{1'b0}};
    end else if (w_go && w_sof) begin
        act_bypass <= c_bypass;
        dest_act   <= dest_in;
    end
    // Off 2026-12-21 (size, tables in distributed RAM above):
    //if (w_go && w_sof) begin
    //    for (u = 0; u < 16; u = u + 1) begin
    //        a_wt[u] <= c_wt[u];
    //        a_sc[u] <= c_sc[u];
    //    end
    //end
end

// ------------------------------------------------------------------ pipeline
// stages: 1 differences, 2 distance and SCALE, 3/4 distance x SCALE, 5 index, 6 WEIGHT, 7/8 weight x difference,
// 9..11 sum, 12 result, 13 output mux
localparam ST = 13;
localparam EW = BPC + 1;                        // signed difference
localparam PW = EW + 9;                         // weight (9 bits signed) x difference
localparam SW = PW + 3;                         // sum of 8
reg  [ST:1] go_p, sof_p, eol_p, eof_p;
always @(posedge aclk) begin
    go_p  <= rst ? {ST{1'b0}} : {go_p[ST-1:1], w_go};
    sof_p <= {sof_p[ST-1:1], w_sof};
    eol_p <= {eol_p[ST-1:1], w_eol};
    eof_p <= {eof_p[ST-1:1], w_eof};
end

wire [PPC*BPC-1:0] o_px;
wire [PPC-1:0]     chg;                         // stage 12: the filter changes the pixel

// window tap (row, column) of neighbour i
function integer nb_tap;
    input integer tt;
    case (tt)
    0:       nb_tap = 0*5 + 0;
    1:       nb_tap = 0*5 + 2;
    2:       nb_tap = 0*5 + 4;
    3:       nb_tap = 2*5 + 0;
    4:       nb_tap = 2*5 + 4;
    5:       nb_tap = 4*5 + 0;
    6:       nb_tap = 4*5 + 2;
    default: nb_tap = 4*5 + 4;
    endcase
endfunction

genvar g, i;
generate
for (g = 0; g < PPC; g = g + 1) begin : g_px
    // centre pixel along the pipeline
    reg [BPC-1:0] cc [1:12];
    integer q;
    always @(posedge aclk) begin
        cc[1] <= w_tap[(g*25 + 12)*BPC +: BPC];
        for (q = 2; q <= 12; q = q + 1) cc[q] <= cc[q-1];
    end

    // 2: SCALE of the centre's level
    reg [7:0] k2;
    // Off 2026-12-21: always @(posedge aclk) k2 <= a_sc[cc[1][BPC-1 -: 4]];
    always @(posedge aclk) k2 <= a_sc[{a_bank, cc[1][BPC-1 -: 4]}];

    wire signed [PW-1:0] p8w [0:7];
    for (i = 0; i < 8; i = i + 1) begin : g_nb
        // 1: difference
        reg signed [EW-1:0] e [1:6];
        integer r;
        always @(posedge aclk) begin
            e[1] <= $signed({1'b0, w_tap[(g*25 + nb_tap(i))*BPC +: BPC]}) - $signed({1'b0, w_tap[(g*25 + 12)*BPC +: BPC]});
            for (r = 2; r <= 6; r = r + 1) e[r] <= e[r-1];
        end
        // 2: distance
        reg [BPC-1:0] d2;
        always @(posedge aclk) d2 <= e[1][EW-1] ? -e[1][BPC-1:0] : e[1][BPC-1:0];
        // 3, 4: distance x SCALE (DSP: multiplier, output register)
        (* use_dsp = "yes" *) reg [BPC+7:0] m3, m4;
        always @(posedge aclk) begin
            m3 <= d2 * k2;
            m4 <= m3;
        end
        // 5: index, 6: weight
        reg [3:0] x5;
        reg [7:0] w6;
        always @(posedge aclk) begin
            x5 <= (|m4[BPC+7:10]) ? 4'd15 : m4[9:6];
            // Off 2026-12-21: w6 <= a_wt[x5];
            w6 <= wt_m[{a_bank, x5}];
        end
        (* ram_style = "distributed" *) reg [7:0] wt_m [0:31];     // 2026-12-21: this neighbour's copy of WEIGHT
        always @(posedge aclk) wt_m[cp_a] <= cp_wt;
        // 7, 8: weight x difference (DSP)
        (* use_dsp = "yes" *) reg signed [PW-1:0] p7, p8;
        always @(posedge aclk) begin
            p7 <= $signed({1'b0, w6}) * e[6];
            p8 <= p7;
        end
        assign p8w[i] = p8;
    end

    // 9..11: sum of the 8 weighted differences, in fabric (in DSP slices the DSP-to-DSP hops were the worst paths)
    (* use_dsp = "no" *) reg signed [SW-1:0] s9 [0:3];
    (* use_dsp = "no" *) reg signed [SW-1:0] s10 [0:1];
    (* use_dsp = "no" *) reg signed [SW-1:0] s11;
    integer j;
    always @(posedge aclk) begin
        for (j = 0; j < 4; j = j + 1) s9[j] <= p8w[2*j] + p8w[2*j+1];
        for (j = 0; j < 2; j = j + 1) s10[j] <= s9[2*j] + s9[2*j+1];
        s11 <= s10[0] + s10[1];
    end

    // 12: result C + (sum + 1024) >> 11; it lies between C and its neighbours
    wire signed [SW-1:0] rnd = s11 + $signed({{(SW-12){1'b0}}, 12'd1024});
    wire signed [SW-12:0] dlt = rnd[SW-1:11];
    wire signed [SW-11:0] sum12 = $signed({1'b0, cc[11]}) + dlt;
    reg  [BPC-1:0] o12;
    always @(posedge aclk) o12 <= sum12[BPC-1:0];
    assign chg[g] = (o12 != cc[12]);

    // 13: output
    reg  [BPC-1:0] o13;
    always @(posedge aclk) o13 <= act_bypass ? cc[12] : o12;
    assign o_px[g*BPC +: BPC] = o13;
end
endgenerate

// ------------------------------------------------------------------ counters
// changed pixels of the beat, then of the frame; copied with the frame's last beat
reg  [2:0]  n_chg;                             // with stage 13
reg  [31:0] acc_chg;
reg  [15:0] cx, cy;
reg  [2:0]  pch;
integer m;
always @(*) begin
    pch = 3'd0;
    for (m = 0; m < PPC; m = m + 1) pch = pch + {2'd0, chg[m]};
end
wire [31:0] sum_chg = acc_chg + {29'd0, n_chg};
localparam [15:0] PPC16 = PPC;
always @(posedge aclk) begin
    n_chg <= pch;
    if (rst) begin
        acc_chg <= 32'd0; cnt_chg <= 32'd0;
        cx <= 16'd0; cy <= 16'd0; size_w <= 16'd0; size_h <= 16'd0; frame_cnt <= 32'd0; snap <= 1'b0;
    end else begin
        snap <= go_p[ST] && eof_p[ST];
        if (go_p[ST]) begin
            acc_chg <= eof_p[ST] ? 32'd0 : sum_chg;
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
// a beat is written 19 clocks after the slot that reserved its place (6 window + 13 pipeline)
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
