// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Horizontal part of d9isp_scaler: 6-tap, 64-phase polyphase filter along the lines from d9isp_scaler_v, then the
// optional RGB -> YUV 4:4:4 conversion, packed into PPC-pixel output beats.
//
// Output pixel j (0 .. WIDTHOUT-1) of a line sits at x = j * PIXELRATE (16.16, PIXELRATE = WIDTHIN * 65536 /
// WIDTHOUT); with i = x >> 16 and phase = x[15:10] it is  sum_t coef[phase][t] * px[clamp(i + t - 2, 0, WIDTHIN-1)]
// (d9isp_scaler_fir6). The driver's phase table (0x4000) describes the same schedule; it is not needed here.
//
// Window: the last NWB input beats of the line (WPX pixels). Before the first beat the window holds copies of the
// line's first pixel (left border), after the last beat copies of its last pixel come in as extra beats (right
// border). Output j can be made once the window holds pixel i + 3: while beat m is the newest, that is
// i < L = PPC*m + PPC - 3 (newest pixel - 2), and every output not made yet has i >= PPC*m - 3, so its taps lie in
// the window at T0 + ((i + 3) mod PPC) .. + 5. Per clock up to PPC outputs (lanes) are made; the next beat is taken
// once no further output can be made from the window.
// The control works per input beat (docs/ISP_SCALER.md): with F = position of the first output not made yet,
// relative to the window (newest pixel - 2), kept in [0, rate), a new beat gives q or q + 1 outputs (q, rem0 =
// quotient and remainder of PPC * 65536 / PIXELRATE, divided once per frame): q + 1 when F < rem0, and F becomes
// (F - rem0) mod rate. So the only loop is a subtract, its sign and a 2:1 select; the lane positions are registers
// that advance by PPC * rate within a beat. Outputs before the line start and past WIDTHOUT are made too and dropped
// by their index; NV border beats always follow the line's last beat. PW = 28 holds PIXELRATE up to 2^23.
//
// RGB -> YUV (cfg_csc: COLORMODE RGB in, COLORMODEOUT YUV 4:4:4), as AMD's v_hscaler does it (fitted to hardware
// captures of the VPSS scaler, docs/ISP_SCALER.md):
//   Y = (306 R + 601 G + 117 B) >> 10,  U = 2^(BPC-1) + (504 (B - Y)) >> 10,  V = 2^(BPC-1) + (898 (R - Y)) >> 10
// (shifts round down, results clamped); out: component 0 Y, 1 U, 2 V. Otherwise the components pass unchanged.
// cfg_mat (2026-12-19) picks the coefficients, latched at the frame start (change it between streams: the last
// beats of a frame still in the conversion take the new set):
//   0 the above (AMD VPSS: analog U / V scale, V clips for saturated reds), the reset default
//   1 BT.601 full range (JFIF, Android camera NV12 / YCbCr_420_888):  306 601 117, U 578, V 730
//   2 BT.709 full range:                                               218 732  74, U 552, V 650
//   3 BT.601 limited range, 4 BT.709 limited range (2026-12-20; Android treats the camera's preview / video NV12 with
//     an unknown dataspace as limited): Y from the full-range Y above, Y_lim = (Y * KYL + 2^11) >> 12 + 16 * 2^(BPC-8)
//     (KYL = 219 / 255 * 4096 for BPC 8, 876 / 1023 * 4096 for BPC 10: 16..235 / 64..940); U / V with the coefficients
//     scaled by 224 / 255 (BPC 8) or 896 / 1023 (BPC 10), computed from the exact BT values: 601 U 508 / 506, V 642 /
//     640; 709 U 485 / 483, V 571 / 570 (BPC 8 / 10)
// With CSC = 2 the conversion built is YUV -> RGB instead (cfg_csc: COLORMODE YUV in, COLORMODEOUT RGB; the IAS0
// pipeline, YUV 4:2:2 in), fitted to hardware captures of that pipeline's VPSS (docs/ISP_SCALER.md):
//   R = Y + (1733 v) >> 10,  G = Y - (404 u + 595 v) >> 10,  B = Y + (2081 u) >> 10,  u = U - 2^(BPC-1), v = V - 2^(BPC-1)
// (shifts round down, results clamped); in: component 0 Y, 1 U, 2 V; out: component 0 G, 1 B, 2 R.

module d9isp_scaler_h #
(
    parameter PPC     = 4,
    parameter BPC     = 10,
    parameter CSC     = 1,                  // 0 none, 1 RGB -> YUV 4:4:4, 2 YUV -> RGB
    parameter TDATA_W = ((3 * PPC * BPC + 7) / 8) * 8
)
(
    input  wire                 clk,
    input  wire                 rst,

    input  wire [15:0]          cfg_wout,   // latched at the frame's first line
    input  wire [31:0]          cfg_rate,   // PIXELRATE
    input  wire                 cfg_csc,
    // Off 2026-12-20 (limited range sets 3 / 4): input  wire [1:0]           cfg_mat,
    input  wire [2:0]           cfg_mat,    // RGB -> YUV coefficient set (CSC 1; see above)
input  wire                 cfg_bypass, // identity row instead of the table (latched with the frame's first line)

    input  wire                 cw_en,      // coefficient word: taps 2*cw_pair (low half) and 2*cw_pair + 1
    input  wire [5:0]           cw_phase,
    input  wire [1:0]           cw_pair,
    input  wire [31:0]          cw_data,

    input  wire [PPC*3*BPC-1:0] i_data,
    input  wire                 i_sof,
    input  wire                 i_last,     // beat of the frame's last line
    input  wire                 i_eol,
    input  wire                 i_valid,
    output wire                 i_take,

    output wire [TDATA_W-1:0]   m_tdata,
    output wire                 m_tuser,
    output wire                 m_tlast,
    output wire                 m_eof,      // the beat is the frame's last
    output wire                 m_tvalid,
    input  wire                 m_tready
);

localparam PXW  = 3 * BPC;
localparam RW   = PPC * PXW;
localparam PW   = 28;                       // position width (signed 16.16 relative positions)
localparam NWB  = 1 + (5 + PPC - 1) / PPC;  // window beats
localparam WPX  = NWB * PPC;                // window pixels
localparam T0   = WPX - PPC - 5;            // window pixel of tap 0 for (i + 3) mod PPC = 0
localparam LPPC = (PPC == 4) ? 2 : (PPC == 2) ? 1 : 0;
localparam SELW = (LPPC == 0) ? 1 : LPPC;
localparam [BPC-1:0] PMAX = {BPC{1'b1}};
localparam [BPC-1:0] HALF = {1'b1, {(BPC-1){1'b0}}};
// limited range (cfg_mat 3 / 4, see above): BPC 10 and 8 (other widths: the BPC 8 numbers)
localparam [11:0] KYL    = (BPC == 10) ? 12'd3507 : 12'd3518;
localparam [11:0] KU601L = (BPC == 10) ? 12'd506  : 12'd508;
localparam [11:0] KV601L = (BPC == 10) ? 12'd640  : 12'd642;
localparam [11:0] KU709L = (BPC == 10) ? 12'd483  : 12'd485;
localparam [11:0] KV709L = (BPC == 10) ? 12'd570  : 12'd571;
localparam [BPC-1:0] YOFF = 16 << (BPC - 8);
localparam signed [PW-1:0] SHW  = PPC * 65536;        // one window shift

genvar k, c, q;
integer s, d, u, j;

// ------------------------------------------------------------------------------------------------ coefficients
// per lane: three words per phase (taps 0/1, 2/3, 4/5), read every clock at the lane's phase
wire [95:0] lane_cf [0:PPC-1];
wire [5:0]  lane_ph [0:PPC-1];
generate
for (k = 0; k < PPC; k = k + 1) begin : g_cf
    (* ram_style = "distributed" *) reg [31:0] cr0 [0:63];
    (* ram_style = "distributed" *) reg [31:0] cr1 [0:63];
    (* ram_style = "distributed" *) reg [31:0] cr2 [0:63];
    // the write, registered per lane (fanout; keep: the copies of the lanes are equal and would be merged)
    (* keep = "true" *) reg        we0, we1, we2;
    (* keep = "true" *) reg [5:0]  wph;
    (* keep = "true" *) reg [31:0] wd;
    always @(posedge clk) begin
        we0 <= cw_en && cw_pair == 2'd0;
        we1 <= cw_en && cw_pair == 2'd1;
        we2 <= cw_en && cw_pair == 2'd2;
        wph <= cw_phase;
        wd  <= cw_data;
        if (we0) cr0[wph] <= wd;
        if (we1) cr1[wph] <= wd;
        if (we2) cr2[wph] <= wd;
    end
    assign lane_cf[k] = {cr2[lane_ph[k]], cr1[lane_ph[k]], cr0[lane_ph[k]]};
end
endgenerate

// ------------------------------------------------------------------------------------------------ line control
// Per-beat schedule. Positions are relative to L = newest pixel - 2 of the window (16.16); an output is in the
// window when its relative position is < 0. F = relative position of the first output not made yet, kept in
// [0, rate) (outputs past WIDTHOUT are made too and dropped by index). A window shift subtracts
// PPC * 65536; the beat brought in then gives  count = q + (F < rem0)  outputs (q, rem0 = quotient and remainder of
// PPC * 65536 / rate) and F becomes (F - rem0) mod rate. At the line start this recurrence is // replaced: the first beat with outputs (beat M0, L = 1) gives ceil(65536 / rate) of them and F = (-65536) mod rate;
// beats before it (PPC < 4) give none. Divisions: once per frame.
// Per clock up to PPC of the beat's outputs are made (lanes); lane positions are registers lp[l] (advance by
// PPC * rate, or reload at a shift). After the line's last beat NV border beats follow, then the line ends.
localparam H_IDLE = 2'd0, H_CFG = 2'd1, H_RUN = 2'd2;
localparam NV = (3 + PPC - 1) / PPC;        // border beats after the line's last beat
localparam DW = 19;                         // dividend bits: PPC * 65536 <= 2^18
localparam M0 = (4 - PPC) / PPC;            // beats before the first with outputs (L = 1 at beat M0)
reg  [1:0]   hst;
reg  [5:0]   hcnt;
reg          cfg_new;                       // the configuration was latched for the frame starting now
reg  [15:0]  l_wout;
reg  [31:0]  l_rate;
reg          l_csc, l_byp;
// Off 2026-12-20 (limited range sets): reg  [1:0]   l_mat;
reg  [2:0]   l_mat;

// per frame: divisions and start values
reg  [DW-1:0] dq3, dqp;                     // quotients of 65536 and PPC * 65536 by rate
reg  [25:0]   dr3, drp;                     // partial remainders
reg  signed [PW-1:0] rate_s, rem0, krp, kd2;  // rate, PPC*65536 mod rate, PPC*rate, rate - rem0
reg  signed [PW-1:0] kl [0:PPC-1];          // l * rate - SHW
reg  signed [PW-1:0] kl0 [0:PPC-1];         // l * rate - 65536: lane positions in beat M0
reg  [15:0]  qc, qc1;                       // count per beat: q or q + 1
reg  signed [PW-1:0] Fa0;                   // F after beat M0
reg  [15:0]  cnt0;                          // outputs of beat M0
reg  [PPC:0] c0g;                           // cnt0 > l
reg  [PPC:0] qcg, qc1g;                     // q > l, q + 1 > l
localparam [DW-1:0] N3 = 65536;              // dividends
localparam [DW-1:0] NP = PPC * 65536;
wire [4:0]  bi = DW - 1 - hcnt[4:0];         // dividend bit of this step
wire [25:0] t3 = {dr3[24:0], N3[bi]};
wire [25:0] tp = {drp[24:0], NP[bi]};
wire [25:0] rv = {1'b0, l_rate[24:0]};
always @(posedge clk) begin
    rate_s <= $signed({1'b0, l_rate[PW-2:0]});
    krp    <= $signed(l_rate[PW-1:0]) * PPC;
    for (s = 0; s < PPC; s = s + 1) kl[s]  <= $signed(l_rate[PW-1:0]) * s - SHW;
    for (s = 0; s < PPC; s = s + 1) kl0[s] <= $signed(l_rate[PW-1:0]) * s - 65536;
    kd2    <= rate_s - rem0;
    for (s = 0; s <= PPC; s = s + 1) begin
        qcg[s]  <= (qc > s);
        qc1g[s] <= (qc1 > s);
        c0g[s]  <= (cnt0 > s);
    end
end

// line state
reg  signed [PW-1:0] F;                     // first output not made yet, relative to L, in [0, rate)
reg  signed [PW-1:0] lp [0:PPC-1];          // lane positions of this clock, relative to L
reg  [15:0]  remb;                          // outputs of the current beat still to make
reg  [PPC:0] rg;                            // remb > l
reg  signed [16:0] jn;                      // index of the next output (negative before the line start)
reg  [1:0]   vcnt;                          // border beats shifted in
reg  [1:0]   pre;                           // beats still to come before beat M0
reg  [WPX*PXW-1:0] win;                     // pixel u at [u*PXW +: PXW], u = 0 oldest
reg          eol_seen, l_sof, l_lastl;
wire         room;

wire beat_done = !rg[PPC];                  // this clock makes the beat's last outputs (or none)
wire run      = (hst == H_RUN) && room;
wire do_real  = beat_done && !eol_seen && i_valid;
wire do_virt  = beat_done && eol_seen && (vcnt != NV);
wire l_end    = beat_done && eol_seen && (vcnt == NV);
wire shift    = run && (do_real || do_virt);
wire l_start  = (hst == H_IDLE) && i_valid && (cfg_new || !i_sof);
assign i_take = l_start || (run && do_real);

// the next beat's values, from F (register) only
wire signed [PW-1:0] Dm  = F - rem0;        // < 0: one more output
wire signed [PW-1:0] Dp  = F + kd2;         // F - rem0 + rate
wire                 neg = Dm[PW-1];
wire [15:0]          nl  = rg[PPC] ? PPC : remb;   // lanes made this clock

wire [PXW-1:0] w_last = win[(WPX-1)*PXW +: PXW];
wire [RW-1:0]  vbeat  = {PPC{w_last}};

always @(posedge clk) begin
    if (rst) begin
        hst <= H_IDLE; hcnt <= 6'd0; cfg_new <= 1'b0;
        l_wout <= 16'd0; l_rate <= 32'd0; l_csc <= 1'b0; l_byp <= 1'b0; l_mat <= 3'd0;
        remb <= 16'd0; rg <= {(PPC+1){1'b0}}; jn <= 17'sd0; vcnt <= 2'd0;
        eol_seen <= 1'b0; l_sof <= 1'b0; l_lastl <= 1'b0;
    end else begin
        case (hst)
        H_IDLE: begin
            if (i_valid && i_sof && !cfg_new) begin
                l_wout <= cfg_wout; l_rate <= cfg_rate; l_csc <= cfg_csc && (CSC != 0); l_byp <= cfg_bypass;
                l_mat <= cfg_mat;
                dq3 <= {DW{1'b0}}; dqp <= {DW{1'b0}}; dr3 <= 26'd0; drp <= 26'd0;
                hcnt <= 6'd0; hst <= H_CFG;
            end else if (l_start) begin           // beat 0 in: beat M0's start values, or none yet
                if (i_sof) cfg_new <= 1'b0;
                F    <= Fa0;
                remb <= (M0 == 0) ? cnt0 : 16'd0;
                rg   <= (M0 == 0) ? c0g : {(PPC+1){1'b0}};
                for (s = 0; s < PPC; s = s + 1) lp[s] <= kl0[s];
                pre      <= M0;
                jn       <= 17'sd0;
                vcnt     <= 2'd0;
                win      <= {i_data, {(WPX - PPC){i_data[0 +: PXW]}}};
                eol_seen <= i_eol;
                l_sof    <= i_sof;
                l_lastl  <= i_last;
                hst      <= H_RUN;
            end
        end
        H_CFG: begin                        // restoring divisions (DW steps), then the start values
            hcnt <= hcnt + 6'd1;
            if (hcnt < DW) begin
                if (t3 >= rv) begin dr3 <= t3 - rv; dq3 <= {dq3[DW-2:0], 1'b1}; end
                else          begin dr3 <= t3;      dq3 <= {dq3[DW-2:0], 1'b0}; end
                if (tp >= rv) begin drp <= tp - rv; dqp <= {dqp[DW-2:0], 1'b1}; end
                else          begin drp <= tp;      dqp <= {dqp[DW-2:0], 1'b0}; end
            end else if (hcnt == DW) begin
                Fa0  <= (dr3 == 26'd0) ? {PW{1'b0}} : rate_s - $signed({{(PW-26){1'b0}}, dr3});
                cnt0 <= dq3[15:0] + (dr3 != 26'd0);
                rem0 <= $signed({{(PW-26){1'b0}}, drp});
                qc   <= dqp[15:0];
                qc1  <= dqp[15:0] + 16'd1;
            end else if (hcnt == DW + 4) begin   // kd2, qcg, qc1g follow
                cfg_new <= 1'b1; hst <= H_IDLE;
            end
        end
        H_RUN: if (run) begin
            jn <= jn + $signed({1'b0, nl});
            if (shift && pre != 2'd0) begin          // the beats up to M0 (PPC < 4)
                pre  <= pre - 2'd1;
                remb <= (pre == 2'd1) ? cnt0 : 16'd0;
                rg   <= (pre == 2'd1) ? c0g : {(PPC+1){1'b0}};
            end else if (shift) begin
                F    <= neg ? Dp : Dm;
                remb <= neg ? qc1 : qc;
                rg   <= neg ? qc1g : qcg;
                for (s = 0; s < PPC; s = s + 1) lp[s] <= F + kl[s];
            end
            if (shift) begin
                win  <= {do_real ? i_data : vbeat, win[WPX*PXW-1:PPC*PXW]};
                if (do_real && i_eol) eol_seen <= 1'b1;
                if (do_virt) vcnt <= vcnt + 2'd1;
            end else if (rg[PPC]) begin                 // more of this beat next clock
                remb <= remb - PPC;
                for (s = 0; s <= PPC; s = s + 1) rg[s] <= (remb > s + PPC);
                for (s = 0; s < PPC; s = s + 1) lp[s] <= lp[s] + krp;
            end else begin                              // beat done, waiting for the next one
                remb <= 16'd0;
                rg   <= {(PPC+1){1'b0}};
            end
            if (l_end) hst <= H_IDLE;
        end
        default: hst <= H_IDLE;
        endcase
    end
end

// ------------------------------------------------------------------------------------------------ lanes
// decision (D) -> taps and coefficients registered (D+1) and again (D+2) -> filter (8) -> CSC (12) -> gearbox.
// D+1: the lanes made and the index of lane 0; D+2: lanes whose index is in 0 .. WIDTHOUT-1, the line's first and
// last output (l_wout is steady: a new frame's configuration is taken at least DW clocks after the previous
// line's last decision).
wire [PPC-1:0]  d1_v;
reg  [PPC-1:0]  d1_in, d1_lst;              // lane index jn + l < WIDTHOUT, == WIDTHOUT - 1
reg             d1_j0;                      // jn == 0
reg             d1_sofl, d1_lastl, d1_csc;
generate
for (k = 0; k < PPC; k = k + 1) begin : g_lane
    wire [SELW-1:0] sel = (PPC == 1) ? {SELW{1'b0}} : lp[k][16 +: SELW];
    reg              vr;
    reg  [6*PXW-1:0] tapr, tapr2;
    reg  [95:0]      cfr;
    assign lane_ph[k] = lp[k][15:10];
    always @(posedge clk) begin
        vr    <= !rst && run && rg[k];
        tapr  <= win[(T0 + sel) * PXW +: 6 * PXW];
        cfr   <= l_byp ? {48'd0, 16'h1000, 32'd0} : lane_cf[k];                // bypass: tap 2 = 4096
        tapr2 <= tapr;
    end
    assign d1_v[k] = vr;
end
endgenerate
always @(posedge clk) begin
    for (s = 0; s < PPC; s = s + 1) begin
        d1_in[s]  <= (jn + s < $signed({1'b0, l_wout}));
        d1_lst[s] <= (jn + s + 1 == $signed({1'b0, l_wout}));
    end
    d1_j0    <= (jn == 17'sd0);
    d1_sofl  <= l_sof;
    d1_lastl <= l_lastl;
    d1_csc   <= l_csc;
end

reg  [PPC-1:0]  d2_v;
reg             d2_first, d2_lastb, d2_eof, d2_csc;
wire            lb = |(d1_v & d1_lst);
wire            fb = d1_v[0] && d1_j0;
always @(posedge clk) begin
    for (s = 0; s < PPC; s = s + 1)
        d2_v[s] <= !rst && d1_v[s] && d1_in[s];
    d2_first <= d1_sofl && fb && (l_wout != 16'd0);
    d2_lastb <= lb;
    d2_eof   <= lb && d1_lastl;
    d2_csc   <= d1_csc;
end

wire [PXW-1:0] fy [0:PPC-1];               // filtered pixel {comp 2, 1, 0}
generate
for (k = 0; k < PPC; k = k + 1) begin : g_fir
    for (c = 0; c < 3; c = c + 1) begin : g_c
        wire [6*BPC-1:0] xv;
        (* keep = "true" *) reg [95:0] cfc; // second coefficient register, one copy per filter (not merged)
        always @(posedge clk) cfc <= g_lane[k].cfr;
        for (q = 0; q < 6; q = q + 1) begin : g_t
            assign xv[q*BPC +: BPC] = g_lane[k].tapr2[(3*q + c)*BPC +: BPC];
        end
        d9isp_scaler_fir6 #(.BPC(BPC)) u_fir (.clk(clk), .x(xv), .c(cfc), .y(fy[k][c*BPC +: BPC]));
    end
end
endgenerate

localparam FL = 8;                          // d2 -> fy: filter (8)
reg [PPC-1:0] fv [0:FL-1];
reg [3:0]     ff [0:FL-1];                  // {first, last of line, eof, csc}
always @(posedge clk) begin
    fv[0] <= rst ? {PPC{1'b0}} : d2_v;
    ff[0] <= {d2_first, d2_lastb, d2_eof, d2_csc};
    for (u = 1; u < FL; u = u + 1) begin
        fv[u] <= rst ? {PPC{1'b0}} : fv[u-1];
        ff[u] <= ff[u-1];
    end
end

localparam CL = 12;
reg [PPC-1:0] cv [0:CL-1];
reg [3:0]     cf [0:CL-1];
always @(posedge clk) begin
    cv[0] <= rst ? {PPC{1'b0}} : fv[FL-1];
    cf[0] <= ff[FL-1];
    for (u = 1; u < CL; u = u + 1) begin
        cv[u] <= rst ? {PPC{1'b0}} : cv[u-1];
        cf[u] <= cf[u-1];
    end
end
wire ff_csc = cf[CL-1][0];

// ------------------------------------------------------------------------------------------------ RGB -> YUV
// fy component 0 G, 1 B, 2 R; CL stages, also when the conversion is off (the components then pass). Products
// have operand, product and output registers (DSP A, M, P) and one more register before any fabric sum; B - Y and
// R - Y use the DSP pre-adder (D, A, AD registers).
//   1 operands  2 products  3 product registers  4 registers  5 R+G  6 +B = Y  7 pre-adder operands  8 B-Y, R-Y
//   9 products  10 product registers  11 registers  12 offset, clamp
wire [PXW-1:0] cy [0:PPC-1];
generate
for (k = 0; k < PPC; k = k + 1) begin : g_csc
  if (CSC == 2) begin : g_yr
    // YUV -> RGB in the same CL stages: 1 u, v  2 products  3 product registers  4 registers  5 404 u + 595 v
    // 6 Y + / - the shifted sums  7 clamp  8..12 registers
    reg  [BPC-1:0]         y1;
    reg  signed [BPC:0]    u1, v1;
    reg  signed [BPC+13:0] mr, mb, mgu, mgv, pr, pb, pgu, pgv, qr, qb, qgu, qgv, qr5, qb5;
    reg  signed [BPC+14:0] gs5;
    reg  [BPC-1:0]         yd [0:3];            // Y at stages 2 .. 5
    reg  signed [BPC+4:0]  r6, g6, b6;
    reg  [BPC-1:0]         r7, g7, b7;
    reg  [PXW-1:0]         od [0:4];            // {R, B, G} at stages 8 .. 12
    reg  [PXW-1:0]         dl [0:CL-1];         // the components unchanged, for the conversion off
    always @(posedge clk) begin
        y1  <= fy[k][0 +: BPC];
        u1  <= $signed({1'b0, fy[k][BPC +: BPC]})   - $signed({1'b0, HALF});
        v1  <= $signed({1'b0, fy[k][2*BPC +: BPC]}) - $signed({1'b0, HALF});
        mr  <= v1 * $signed(13'sd1733);  mb  <= u1 * $signed(13'sd2081);
        mgu <= u1 * $signed(13'sd404);   mgv <= v1 * $signed(13'sd595);
        pr  <= mr;   pb  <= mb;   pgu <= mgu;   pgv <= mgv;
        qr  <= pr;   qb  <= pb;   qgu <= pgu;   qgv <= pgv;
        gs5 <= qgu + qgv;   qr5 <= qr;   qb5 <= qb;
        yd[0] <= y1;
        for (u = 1; u < 4; u = u + 1) yd[u] <= yd[u-1];
        r6  <= $signed({5'b00000, yd[3]}) + (qr5 >>> 10);
        g6  <= $signed({5'b00000, yd[3]}) - (gs5 >>> 10);
        b6  <= $signed({5'b00000, yd[3]}) + (qb5 >>> 10);
        r7  <= r6[BPC+4] ? {BPC{1'b0}} : (|r6[BPC+3:BPC]) ? PMAX : r6[BPC-1:0];
        g7  <= g6[BPC+4] ? {BPC{1'b0}} : (|g6[BPC+3:BPC]) ? PMAX : g6[BPC-1:0];
        b7  <= b6[BPC+4] ? {BPC{1'b0}} : (|b6[BPC+3:BPC]) ? PMAX : b6[BPC-1:0];
        od[0] <= {r7, b7, g7};
        for (u = 1; u < 5; u = u + 1) od[u] <= od[u-1];
        dl[0] <= fy[k];
        for (u = 1; u < CL; u = u + 1) dl[u] <= dl[u-1];
    end
    assign cy[k] = ff_csc ? od[4] : dl[CL-1];
  end else begin : g_ry
    // coefficient set of the frame (l_mat), registered per lane: constants for the DSP B inputs
    reg  [9:0]             k_r, k_g, k_b;
    reg  [11:0]            k_u, k_v;
    reg                    lim;                 // limited range: Y scaled + offset (U / V through k_u / k_v)
    always @(posedge clk) begin
        case (l_mat)
        3'd1:    begin k_r <= 10'd306; k_g <= 10'd601; k_b <= 10'd117; k_u <= 12'd578;  k_v <= 12'd730;  end
        3'd2:    begin k_r <= 10'd218; k_g <= 10'd732; k_b <= 10'd74;  k_u <= 12'd552;  k_v <= 12'd650;  end
        3'd3:    begin k_r <= 10'd306; k_g <= 10'd601; k_b <= 10'd117; k_u <= KU601L; k_v <= KV601L; end
        3'd4:    begin k_r <= 10'd218; k_g <= 10'd732; k_b <= 10'd74;  k_u <= KU709L; k_v <= KV709L; end
        default: begin k_r <= 10'd306; k_g <= 10'd601; k_b <= 10'd117; k_u <= 12'd504;  k_v <= 12'd898;  end
        endcase
        lim <= (l_mat == 3'd3) || (l_mat == 3'd4);
    end
    reg  [BPC-1:0]         r1, g1, b1;
    reg  [BPC+9:0]         mr, mg, mb, pr, pg, pb, qr, qg, qb, s5, qb5;
    reg  [BPC+10:0]        s6;
    reg  signed [BPC+1:0]  ya7, bd7, rd7, adu, adv;
    reg  signed [BPC+12:0] mu, mv, pu, pv, qu, qv;
    reg  [BPC-1:0]         yd [0:4];
    reg  [BPC-1:0]         uo, vo;
    reg  [PXW-1:0]         dl [0:CL-1];         // the components unchanged, for the conversion off
    reg  [2*BPC-1:0]       rb [0:4];            // R, B to stage 7
    wire signed [BPC+12:0] us = (qu >>> 10) + $signed({3'b000, HALF});
    wire signed [BPC+12:0] vs = (qv >>> 10) + $signed({3'b000, HALF});
    always @(posedge clk) begin
        r1 <= fy[k][2*BPC +: BPC];  g1 <= fy[k][0*BPC +: BPC];  b1 <= fy[k][1*BPC +: BPC];
        // Off 2026-12-19 (cfg_mat): mr <= r1 * 10'd306;  mg <= g1 * 10'd601;  mb <= b1 * 10'd117;
        mr <= r1 * k_r;             mg <= g1 * k_g;             mb <= b1 * k_b;
        pr <= mr;                   pg <= mg;                   pb <= mb;
        qr <= pr;                   qg <= pg;                   qb <= pb;
        s5 <= qr + qg;              qb5 <= qb;
        s6 <= s5 + qb5;
        rb[0] <= {r1, b1};
        for (u = 1; u < 5; u = u + 1) rb[u] <= rb[u-1];
        ya7 <= $signed({2'b00, s6[BPC+9:10]});
        bd7 <= $signed({2'b00, rb[4][0 +: BPC]});
        rd7 <= $signed({2'b00, rb[4][BPC +: BPC]});
        adu <= bd7 - ya7;
        adv <= rd7 - ya7;
        // Off 2026-12-19 (cfg_mat): mu <= adu * $signed(12'sd504);  mv <= adv * $signed(12'sd898);
        mu  <= adu * $signed({1'b0, k_u[10:0]});
        mv  <= adv * $signed({1'b0, k_v[10:0]});
        pu  <= mu;   pv <= mv;
        qu  <= pu;   qv <= pv;
        yd[0] <= s6[BPC+9:10];
        for (u = 1; u < 5; u = u + 1) yd[u] <= yd[u-1];
        uo  <= us[BPC+12] ? {BPC{1'b0}} : (|us[BPC+11:BPC]) ? PMAX : us[BPC-1:0];
        vo  <= vs[BPC+12] ? {BPC{1'b0}} : (|vs[BPC+11:BPC]) ? PMAX : vs[BPC-1:0];
        dl[0] <= fy[k];
        for (u = 1; u < CL; u = u + 1) dl[u] <= dl[u-1];
    end
    // limited range Y: yd[0] -> product (DSP: M, P) -> + rounding -> >> 12 + offset, beside yd[1..4]
    reg  [BPC+11:0]        my, py, qy;
    reg  [BPC-1:0]         yl;
    always @(posedge clk) begin
        my <= yd[0] * KYL;
        py <= my;
        qy <= py + 2048;
        yl <= qy[BPC+11:12] + YOFF;             // <= 940 (BPC 10) / 235 (BPC 8): no clamp
    end
    reg [BPC-1:0] yo;
    // Off 2026-12-20 (limited range): always @(posedge clk) yo <= yd[4];
    always @(posedge clk) yo <= lim ? yl : yd[4];
    assign cy[k] = ff_csc ? {vo, uo, yo} : dl[CL-1];
  end
end
endgenerate

// ------------------------------------------------------------------------------------------------ gearbox
// lanes (a prefix of g_v) -> PPC-pixel beats; the line's last pixels leave in a padded beat with TLAST. A batch
// with the line's last output and pixels left over past a full beat flushes them in the next clock (the next
// line's first batch comes two clocks later at the earliest).
wire [PPC-1:0] g_v     = cv[CL-1];
wire           g_first = cf[CL-1][3];
wire           g_lastb = cf[CL-1][2];
wire           g_eof   = cf[CL-1][1];

reg  [PXW-1:0] gb [0:PPC-1];                // pixels waiting for a beat
reg  [LPPC:0]  gfill;
reg            t_pend, fl_pend, fl_eof;
function [LPPC:0] gn_c;                     // lanes set
    input [PPC-1:0] vv;
    integer z;
    begin
        gn_c = {(LPPC+1){1'b0}};
        for (z = 0; z < PPC; z = z + 1) gn_c = gn_c + vv[z];
    end
endfunction
reg  [LPPC:0]  gn;                          // lanes in the batch, counted one stage earlier
reg  [PPC-1:0] gn_ge, gn_eq;                // gn >= PPC - f, gn == PPC - f for gfill f
always @(posedge clk) begin
    gn <= gn_c(cv[CL-2]);
    for (s = 0; s < PPC; s = s + 1) begin
        gn_ge[s] <= (gn_c(cv[CL-2]) >= PPC - s);
        gn_eq[s] <= (gn_c(cv[CL-2]) == PPC - s);
    end
end
wire [LPPC+1:0] tot = gfill + gn;

// seq[x] = x < gfill ? gb[x] : lane x - gfill
reg  [PXW-1:0] seq [0:2*PPC-1];
integer gi_, li_;
always @(*) begin
    for (s = 0; s < 2 * PPC; s = s + 1) begin
        seq[s] = {PXW{1'b0}};
        for (d = 0; d < PPC; d = d + 1) begin
            gi_ = (s < PPC) ? s : PPC - 1;              // indices kept in range in the branches not taken
            li_ = (s - d < 0) ? 0 : (s - d > PPC - 1) ? PPC - 1 : s - d;
            if (gfill == d)
                seq[s] = (s < d) ? gb[gi_] : (s - d < PPC) ? cy[li_] : {PXW{1'b0}};
        end
    end
end

wire emit_full = gn_ge[gfill];              // tot >= PPC
wire left0     = gn_eq[gfill];              // tot == PPC
wire emit_part = !emit_full && g_lastb;
wire emit      = fl_pend || emit_full || emit_part;
wire [LPPC+1:0] left = tot - PPC;

reg  [RW-1:0]  e_px;
reg            e_user, e_last, e_eof;
always @(*) begin
    for (s = 0; s < PPC; s = s + 1)
        e_px[s*PXW +: PXW] = fl_pend ? ((s < gfill) ? gb[s] : {PXW{1'b0}}) :
                             emit_full ? seq[s] : ((s < tot) ? seq[s] : {PXW{1'b0}});
    e_user = !fl_pend && (t_pend || g_first);
    e_last = fl_pend || (emit_full ? (g_lastb && left0) : emit_part);
    e_eof  = fl_pend ? fl_eof : (emit_full ? (g_eof && left0) : g_eof);
end

always @(posedge clk) begin
    if (rst) begin
        gfill <= {(LPPC+1){1'b0}}; t_pend <= 1'b0; fl_pend <= 1'b0; fl_eof <= 1'b0;
    end else begin
        if (emit && !fl_pend) t_pend <= 1'b0;
        else if (g_first) t_pend <= 1'b1;
        if (fl_pend) begin
            gfill <= {(LPPC+1){1'b0}}; fl_pend <= 1'b0;
        end else if (emit_full) begin
            for (s = 0; s < PPC; s = s + 1) gb[s] <= seq[PPC + s];
            gfill <= left[LPPC:0];
            if (g_lastb && !left0) begin fl_pend <= 1'b1; fl_eof <= g_eof; end
        end else if (emit_part) begin
            gfill <= {(LPPC+1){1'b0}};
        end else begin
            for (s = 0; s < PPC; s = s + 1) gb[s] <= seq[s];
            gfill <= tot[LPPC:0];
        end
    end
end

// ------------------------------------------------------------------------------------------------ output FIFO
// The beat leaving the gearbox is registered, then written. The control runs only while the FIFO has room for
// everything in flight: one beat per clock of the LAT-clock pipeline (decision to FIFO write, plus the registered
// room) and a flush.
localparam LAT = 2 + FL + CL + 2 + 1;     // decision -> d1 -> d2 -> filter, CSC -> gearbox, w_d, room_r
localparam FAW = 5;
localparam FD  = 1 << FAW;
reg          w_en;
reg  [RW+2:0] w_d;
always @(posedge clk) begin
    w_en <= !rst && emit;
    w_d  <= {e_px, e_user, e_last, e_eof};
end
(* ram_style = "distributed" *) reg [RW+2:0] fm [0:FD-1];
reg  [FAW:0] fw;
(* max_fanout = 16 *) reg [FAW:0] fr;
reg  [RW+2:0] o_d;
reg          o_v;
reg          room_r;
wire [FAW:0] fcnt = fw - fr;
wire         pop  = o_v && m_tready;
wire         load = (fw != fr) && (!o_v || m_tready);
always @(posedge clk) room_r <= (fcnt < FD - LAT - 2);
assign room = room_r;

always @(posedge clk) begin
    if (w_en) fm[fw[FAW-1:0]] <= w_d;
    if (load) o_d <= fm[fr[FAW-1:0]];
end
always @(posedge clk) begin
    if (rst) begin
        fw <= {(FAW+1){1'b0}}; fr <= {(FAW+1){1'b0}}; o_v <= 1'b0;
    end else begin
        if (w_en) fw <= fw + 1'b1;
        if (load) begin
            fr <= fr + 1'b1; o_v <= 1'b1;
        end else if (pop) begin
            o_v <= 1'b0;
        end
    end
end

generate
if (TDATA_W > RW) begin : g_pad
    assign m_tdata = {{(TDATA_W - RW){1'b0}}, o_d[RW+2:3]};
end else begin : g_nopad
    assign m_tdata = o_d[RW+2:3];
end
endgenerate
assign m_tuser  = o_d[2];
assign m_tlast  = o_d[1];
assign m_eof    = o_d[0];
assign m_tvalid = o_v;

endmodule
