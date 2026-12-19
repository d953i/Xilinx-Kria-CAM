// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Dynamic defect pixel correction for a raw Bayer AXI4-Stream, between the CSI-2 receiver and d9isp_awb.
//
// A pixel C is compared with its 8 neighbours of the same colour, two rows / columns away (5x5 window; at the frame
// borders the neighbour on the other side counts twice, d9isp_win5), sorted n0 <= .. <= n7:
//   hot   C - HI > HOT_ABS  + HI * HOT_REL  / 256     HI = n7 (PAIR = 1: n6)
//   cold  LO - C > COLD_ABS + LO * COLD_REL / 256     LO = n0 (PAIR = 1: n1)
// With PAIR one neighbour may be defective too. The relative part follows the photon noise and texture of bright
// areas. A defect is replaced by (MODE)
//   0  the median of the neighbours, (n3 + n4 + 1) / 2
//   1  the limit it crossed, HI or LO (the smallest change that makes it plausible)
//   2  full scale: shows on the picture what is detected, for setting the thresholds
// All other pixels pass unchanged. The Bayer phase does not matter (same colour = same phase), black level is not
// subtracted. Neighbours are the received pixels, not corrected ones.
//
// Settings are taken at each frame start. BYPASS (0x78) bit 0: from the next SOF the pixels leave unmodified (same
// latency); the counters keep counting what would be corrected. Out of reset BYPASS = BYPASS_DEFAULT (1), like
// d9isp_awb, d9isp_ae and d9isp_ccm.
//
// Latency: two rows (d9isp_win5), so the frame's last two rows leave after FLUSH clocks without input (d9isp_win5,
// "Frame end"): set it longer than the line period and shorter than the vertical blanking.
//
// Pipeline after the window: 6 sorting stages (Batcher's odd-even merge sort of 8), limits and median, differences,
// threshold product (one DSP per pixel, 2 stages), decision, output mux. Register map: docs/ISP_DPC.md.

module d9isp_dpc #
(
    parameter PPC            = 2,               // pixels per beat: 1, 2 or 4
    parameter BPC            = 10,              // bits per pixel
    parameter MAX_COLS       = 5120,            // longest line in pixels
    parameter URAM           = 1,               // line buffer in UltraRAM (else block RAM)
    parameter TUSER_W        = 1,
    parameter TDEST_W        = 10,
    parameter FLUSH_DEFAULT  = 16384,           // clocks: 41 us at 400 MHz, 82 us at 200 MHz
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
localparam [31:0]    ID   = 32'h44504331;       // "DPC1"
localparam [BPC-1:0] PMAX = {BPC{1'b1}};
localparam [BPC-1:0] ABS_D = 32;                // default thresholds: 32 codes + 1/8 of the limit
localparam [7:0]     REL_D = 8'd32;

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

reg            c_hot, c_cold, c_pair, c_bypass;
reg  [1:0]     c_mode;
reg  [BPC-1:0] c_habs, c_cabs;
reg  [7:0]     c_hrel, c_crel;
reg  [19:0]    c_flush;
reg            st_frame, st_late;
reg  [31:0]    cnt_hot, cnt_cold;              // of the last complete frame (32 bits: no wrap, review R9)
reg  [31:0]    frame_cnt;
reg  [15:0]    size_w, size_h;
reg            act_bypass;
wire           late;
reg            snap;                           // a frame has left the detection: counters copied

always @(posedge aclk) begin
    if (rst) begin
        c_hot <= 1'b1; c_cold <= 1'b1; c_pair <= 1'b0; c_mode <= 2'd0;
        c_habs <= ABS_D; c_cabs <= ABS_D; c_hrel <= REL_D; c_crel <= REL_D;
        c_flush  <= FLUSH_DEFAULT;
        c_bypass <= (BYPASS_DEFAULT != 0);
        st_frame <= 1'b0; st_late <= 1'b0;
    end else begin
        if (wr_en) begin
            case (wr_idx)
            6'd0:  begin c_hot <= wr_data[0]; c_cold <= wr_data[1]; c_pair <= wr_data[2]; c_mode <= wr_data[5:4]; end
            6'd1:  begin
                       if (wr_data[0]) st_frame <= 1'b0;                  // write 1 to clear
                       if (wr_data[1]) st_late  <= 1'b0;
                   end
            6'd2:  begin c_habs <= wr_data[BPC-1:0]; c_hrel <= wr_data[23:16]; end
            6'd3:  begin c_cabs <= wr_data[BPC-1:0]; c_crel <= wr_data[23:16]; end
            6'd4:  c_flush <= wr_data[19:0];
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
    6'd0:  rd_data = {26'd0, c_mode, 1'b0, c_pair, c_cold, c_hot};
    6'd1:  rd_data = {30'd0, st_late, st_frame};
    6'd2:  rd_data = {8'd0, c_hrel, {(16-BPC){1'b0}}, c_habs};
    6'd3:  rd_data = {8'd0, c_crel, {(16-BPC){1'b0}}, c_cabs};
    6'd4:  rd_data = {12'd0, c_flush};
    6'd16: rd_data = cnt_hot;
    6'd17: rd_data = cnt_cold;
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
// Taken at the first window beat of a frame, valid from stage 1 on. At least two rows of slots lie between the last
// beat of a frame and the first one of the next, more than the pipeline is long, so all stages use them directly.
reg            a_hot, a_cold, a_pair;
reg  [1:0]     a_mode;
reg  [BPC-1:0] a_habs, a_cabs;
reg  [7:0]     a_hrel, a_crel;
always @(posedge aclk) begin
    if (rst) begin
        act_bypass <= (BYPASS_DEFAULT != 0);
        a_hot <= 1'b0; a_cold <= 1'b0; a_pair <= 1'b0; a_mode <= 2'd0;
        a_habs <= {BPC{1'b0}}; a_cabs <= {BPC{1'b0}}; a_hrel <= 8'd0; a_crel <= 8'd0;
        dest_act <= {TDEST_W{1'b0}};
    end else if (w_go && w_sof) begin
        act_bypass <= c_bypass;
        a_hot <= c_hot; a_cold <= c_cold; a_pair <= c_pair; a_mode <= c_mode;
        a_habs <= c_habs; a_cabs <= c_cabs; a_hrel <= c_hrel; a_crel <= c_crel;
        dest_act <= dest_in;
    end
end

// ------------------------------------------------------------------ pipeline
// stages: 1..6 sort, 7 limits and median, 8 differences, 9 side, 10/11 threshold, 12 decision, 13 output mux
localparam ST = 13;
reg  [ST:1] go_p, sof_p, eol_p, eof_p;
always @(posedge aclk) begin
    go_p  <= rst ? {ST{1'b0}} : {go_p[ST-1:1], w_go};
    sof_p <= {sof_p[ST-1:1], w_sof};
    eol_p <= {eol_p[ST-1:1], w_eol};
    eof_p <= {eof_p[ST-1:1], w_eof};
end

wire [PPC*BPC-1:0] o_px;
wire [PPC-1:0]     def_h, def_c;                // stage 12: hot / cold defect

// window tap (row, column) of neighbour t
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

// partner of element e in sorting stage s (e itself: it only moves on), Batcher odd-even merge sort of 8
function integer partner;
    input integer s;
    input integer e;
    begin
        partner = e;
        case (s)
        1: partner = e ^ 1;                                                     // 01 23 45 67
        2: partner = e ^ 2;                                                     // 02 13 46 57
        3: partner = (e == 1) ? 2 : (e == 2) ? 1 : (e == 5) ? 6 : (e == 6) ? 5 : e;   // 12 56
        4: partner = e ^ 4;                                                     // 04 15 26 37
        5: partner = (e == 2) ? 4 : (e == 4) ? 2 : (e == 3) ? 5 : (e == 5) ? 3 : e;   // 24 35
        default: partner = (e == 0 || e == 7) ? e : (e % 2 == 1) ? e + 1 : e - 1;     // 12 34 56
        endcase
    end
endfunction

genvar g, s, e;
generate
for (g = 0; g < PPC; g = g + 1) begin : g_px
    // centre pixel along the pipeline
    reg [BPC-1:0] cc [1:12];
    integer q;
    always @(posedge aclk) begin
        cc[1] <= w_tap[(g*25 + 12)*BPC +: BPC];
        for (q = 2; q <= 12; q = q + 1) cc[q] <= cc[q-1];
    end

    // sort: n[s][e], ascending with e after stage 6
    for (s = 0; s <= 6; s = s + 1) begin : g_s
        wire [BPC-1:0] n [0:7];
        for (e = 0; e < 8; e = e + 1) begin : g_e
            if (s == 0) begin : g_in
                assign n[e] = w_tap[(g*25 + nb_tap(e))*BPC +: BPC];
            end else begin : g_cmp
                localparam integer P = partner(s, e);
                reg [BPC-1:0] r;
                wire [BPC-1:0] a = g_s[s-1].n[e], b = g_s[s-1].n[P];
                if (P == e) begin : g_mv
                    always @(posedge aclk) r <= a;
                end else if (P > e) begin : g_min
                    always @(posedge aclk) r <= (b < a) ? b : a;
                end else begin : g_max
                    always @(posedge aclk) r <= (a < b) ? b : a;
                end
                assign n[e] = r;
            end
        end
    end

    // 7: limits, median of the 8 (mean of the middle two)
    reg  [BPC-1:0] hi7, lo7, med7;
    wire [BPC:0]   msum = {1'b0, g_s[6].n[3]} + {1'b0, g_s[6].n[4]} + {{BPC{1'b0}}, 1'b1};
    always @(posedge aclk) begin
        hi7  <= a_pair ? g_s[6].n[6] : g_s[6].n[7];
        lo7  <= a_pair ? g_s[6].n[1] : g_s[6].n[0];
        med7 <= msum[BPC:1];
    end

    // 8: distance above HI and below LO (bit BPC: negative)
    reg  [BPC:0]   dh8, dl8;
    reg  [BPC-1:0] hi8, lo8, med8;
    always @(posedge aclk) begin
        dh8 <= {1'b0, cc[7]} - {1'b0, hi7};
        dl8 <= {1'b0, lo7} - {1'b0, cc[7]};
        hi8 <= hi7; lo8 <= lo7; med8 <= med7;
    end

    // 9: the side the pixel is on (a distance of 0 never exceeds a threshold)
    reg            h9, k9;
    reg  [BPC-1:0] d9, ref9, abs9, med9;
    reg  [7:0]     rel9;
    wire           up = !dh8[BPC];
    always @(posedge aclk) begin
        h9   <= up && a_hot;
        k9   <= !up && !dl8[BPC] && a_cold;
        d9   <= up ? dh8[BPC-1:0] : dl8[BPC-1:0];
        ref9 <= up ? hi8 : lo8;
        rel9 <= up ? a_hrel : a_crel;
        abs9 <= up ? a_habs : a_cabs;
        med9 <= med8;
    end

    // 10, 11: threshold x 256 = ABS * 256 + limit * REL (DSP: multiplier, adder)
    (* use_dsp = "yes" *) reg [BPC+8:0] p11;
    reg  [BPC+7:0] m10;
    reg  [BPC-1:0] abs10, d10, d11, ref10, ref11, med10, med11;
    reg            h10, h11, k10, k11;
    always @(posedge aclk) begin
        m10   <= ref9 * rel9;
        p11   <= {1'b0, m10} + {1'b0, abs10, 8'd0};
        abs10 <= abs9;
        d10   <= d9;   d11   <= d10;
        ref10 <= ref9; ref11 <= ref10;
        med10 <= med9; med11 <= med10;
        h10   <= h9;   h11   <= h10;
        k10   <= k9;   k11   <= k10;
    end

    // 12: decision and replacement value
    reg            dh12, dc12;
    reg  [BPC-1:0] rep12;
    wire           over = {1'b0, d11} > p11[BPC+8:8];
    always @(posedge aclk) begin
        dh12  <= h11 && over;
        dc12  <= k11 && over;
        rep12 <= (a_mode == 2'd0) ? med11 : (a_mode == 2'd1) ? ref11 : PMAX;
    end
    assign def_h[g] = dh12;
    assign def_c[g] = dc12;

    // 13: output
    reg  [BPC-1:0] o13;
    always @(posedge aclk) o13 <= ((dh12 || dc12) && !act_bypass) ? rep12 : cc[12];
    assign o_px[g*BPC +: BPC] = o13;
end
endgenerate

// ------------------------------------------------------------------ counters
// defects of the beat, then of the frame; copied with the frame's last beat
reg  [2:0]  n_hot, n_cold;                     // with stage 13
reg  [31:0] acc_hot, acc_cold;
reg  [15:0] cx, cy;
reg  [2:0]  ph, pc;
integer m;
always @(*) begin
    ph = 3'd0; pc = 3'd0;
    for (m = 0; m < PPC; m = m + 1) begin
        ph = ph + {2'd0, def_h[m]};
        pc = pc + {2'd0, def_c[m]};
    end
end
wire [31:0] sum_hot  = acc_hot  + {29'd0, n_hot};
wire [31:0] sum_cold = acc_cold + {29'd0, n_cold};
localparam [15:0] PPC16 = PPC;
always @(posedge aclk) begin
    n_hot  <= ph;
    n_cold <= pc;
    if (rst) begin
        acc_hot <= 32'd0; acc_cold <= 32'd0; cnt_hot <= 32'd0; cnt_cold <= 32'd0;
        cx <= 16'd0; cy <= 16'd0; size_w <= 16'd0; size_h <= 16'd0; frame_cnt <= 32'd0; snap <= 1'b0;
    end else begin
        snap <= go_p[ST] && eof_p[ST];
        if (go_p[ST]) begin
            acc_hot  <= eof_p[ST] ? 32'd0 : sum_hot;
            acc_cold <= eof_p[ST] ? 32'd0 : sum_cold;
            cx       <= eol_p[ST] ? 16'd0 : cx + PPC16;
            if (eol_p[ST]) cy <= eof_p[ST] ? 16'd0 : cy + 16'd1;
            if (eof_p[ST]) begin
                cnt_hot <= sum_hot; cnt_cold <= sum_cold;
                size_w  <= cx + PPC16; size_h <= cy + 16'd1;
                frame_cnt <= frame_cnt + 32'd1;
            end
        end
    end
end

// ------------------------------------------------------------------ output FIFO
// a beat is written 19 clocks after the slot that reserved its place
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
