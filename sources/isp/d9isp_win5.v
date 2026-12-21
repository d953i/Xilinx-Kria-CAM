// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// 5x5 window generator for one-component (Bayer) video: every pixel with its 24 neighbours, for filters in the raw
// domain (d9isp_dpc). The slot scheme is that of d9isp_demosaic, without its registers and HEIGHT.
//
// Input:  beats of PPC pixels from a d9isp_axis_in slice, with SOF and EOL flags. Lines of the same length, at
//         least 8 beats, at most MAX_COLS pixels; at least 4 rows. Beats outside a frame are dropped.
// Output: one beat per input beat, in order, two rows later: w_tap holds the window of each of its PPC pixels,
//         tap (r, c) of pixel g at w_tap[(g*25 + r*5 + c)*BPC +: BPC], r and c 0..4, centre (2, 2). A row or column
//         outside the frame is replaced by the one at the same distance on the other side of the centre (offset -2
//         by +2, -1 by +1, ...): same CFA colour, and never the centre itself, which plain mirroring at the frame
//         border gives for the second row and column (column -1 = column 1).
//         Registered; taps that a filter does not use are removed by synthesis.
//
// Frame end: the stream does not say which line is the last one, and the last two rows need the rows after them
// (their stand-ins come from the line buffer). They are flushed when no beat has come for `flush` clocks between two lines
// (longer than the sensor's line period, shorter than its vertical blanking), or when the next SOF comes first, which
// then waits. flush = 0: only the next SOF. Lines that still come after a flush are dropped and flagged (late).
// Row count (P1 of docs/D9ISP_PLAN.md, 2026-12-20): the rows of each frame are counted (lines dropped after its end
// included) up to the next SOF. When two frames in a row had the same count, the next frames end at that row: their
// last two rows leave right after it, and the idle timer is off (a line period above `flush` no longer ends a frame
// after each line, and the blocks' FLUSH values no longer need to be ordered). A frame with another count clears it:
// the idle timer and the next SOF end frames again until two frames agree.
//
// Every register runs free (no clock enable from back-pressure, see d9isp_axis_stage.v): a slot that brings an
// output beat to the window centre needs `room` in the user's output FIFO and takes one reservation (`take`); its
// window is at w_tap with w_go 6 clocks after that slot.

module d9isp_win5 #
(
    parameter PPC      = 2,                     // pixels per beat: 1, 2 or 4
    parameter BPC      = 10,                    // bits per pixel
    parameter MAX_COLS = 5120,                  // longest line in pixels
    parameter URAM     = 1                      // line buffer in UltraRAM (else block RAM)
)
(
    input  wire                  clk,
    input  wire                  rst,
    input  wire [19:0]           flush,         // idle clocks between lines that end a frame, 0: never

    input  wire [PPC*BPC-1:0]    i_px,
    input  wire                  i_sof,
    input  wire                  i_eol,
    input  wire                  i_valid,
    output wire                  i_take,
    output wire                  i_dat,         // i_take of a beat that enters the frame (gives an output beat later)

    input  wire                  room,
    output wire                  take,

    output reg                   w_go,          // a window beat, with:
    output reg                   w_sof,         //   first beat of the frame
    output reg                   w_eol,         //   last beat of its row
    output reg                   w_eof,         //   last beat of the frame
    output wire [PPC*25*BPC-1:0] w_tap,
    output reg                   late           // pulse: beat dropped after a flush by the idle time
);

localparam K   = (PPC >= 2) ? 1 : 2;           // beats of context on each side of the centre beat
localparam NB  = 2 * K + 1;                    // window width in beats
localparam AWL = $clog2((MAX_COLS + PPC - 1) / PPC);
localparam RW  = PPC * BPC;                    // one row of a beat
localparam LBW = 4 * RW;                       // line buffer word: 4 rows

// ------------------------------------------------------------------------------------------------ slot issue
// A slot is one column beat: an input beat, a beat of one of the two flushed rows (from the line buffer), or one
// of the K beats after each line that move its last pixels to the window centre.
localparam M_IDLE = 2'd0, M_DATA = 2'd1, M_CFL = 2'd2, M_RFL = 2'd3;
// how the 5-row column of a slot is made (rows -2..+2 around the output row)
localparam C_NONE = 3'd0, C_Y2 = 3'd2, C_Y3 = 3'd3, C_YN = 3'd4, C_F1 = 3'd5, C_F2 = 3'd6;

reg  [1:0]    mode;
reg  [AWL:0]  col;                             // beat in the line
reg  [AWL:0]  left;                            // beats after this one in a flushed row
reg  [AWL:0]  wlast;                           // index of the last beat of the last input line
reg  [2:0]    rc;                              // input rows so far, saturating at 4
reg  [1:0]    fl;                              // 0 input rows, 1/2 first/second flushed row
reg  [1:0]    cfl;                             // column flush slots left
reg           trunc;                           // the line was cut by an early SOF: it is the last one
reg  [K-1:0]  hist;                            // per column slot issued: does its beat give an output
reg  [19:0]   idle;                            // clocks without a beat between two lines
reg           idle_hit;
reg           flushed;                         // the last frame was ended by the idle time (or its row count)
reg  [15:0]   rows;                            // rows of this frame so far (and lines dropped after its end)
reg  [15:0]   rows_prev;                       // rows of the frame before
reg  [15:0]   rows_exp;                        // learned rows per frame, 0: not known (P1)
reg           rows_v;                          // rows counts from an SOF
reg           last_in;                         // the line in its column flush is the frame's last (row count)
reg  [AWL:0]  w_cur, w_exp;                    // last beat index of the first line: this frame / the frame before

wire       out_due = hist[K-1];                // the beat reaching the centre with this slot gives an output
wire       can     = !out_due || room;

wire s_disc  = (mode == M_IDLE) && i_valid && !i_sof;
wire s_start = (mode == M_IDLE) && i_valid && i_sof && can;
wire s_early = (mode == M_DATA) && i_valid && i_sof;
// Off 2026-12-20 (P1): wire s_idle = (mode == M_DATA) && !i_valid && idle_hit;
wire s_idle  = (mode == M_DATA) && !i_valid && idle_hit && (rows_exp == 16'd0);   // only with col == 0 (idle counts there)
wire s_dat   = ((mode == M_DATA) && i_valid && !i_sof && can) || s_start;
// the line this beat ends is the frame's last by the row count (P1); nxt_last is registered (a line has >= 8 beats,
// so it is current again before the next line ends; a 1-row count is never learned: such frames are dropped)
reg  nxt_last;
wire s_last  = s_dat && i_eol && !s_start && nxt_last;
wire s_cfl   = (mode == M_CFL) && can;
wire s_rfl   = (mode == M_RFL) && can;
wire s_col   = s_dat || s_cfl || s_rfl;        // a column slot: the window shifts
wire s_row   = s_dat || s_rfl;                 // a slot with a beat of a row (line buffer read and write)
assign i_take = s_disc || s_dat;
assign i_dat  = s_dat;                         // output beats follow these in order, one each (d9isp_sharp's RGB FIFO)
assign take   = s_col && out_due;

wire [2:0] row_cat  = (rc == 3'd2) ? C_Y2 : (rc == 3'd3) ? C_Y3 : (rc == 3'd4) ? C_YN : C_NONE;
wire [2:0] slot_cat = s_rfl ? ((fl == 2'd1) ? C_F1 : C_F2) : row_cat;
wire       slot_out = s_row && (slot_cat != C_NONE);
wire       slot_lst = s_rfl ? (left == 0) : (s_dat && i_eol);

always @(posedge clk) begin
    if (rst) begin
        mode <= M_IDLE; col <= 0; left <= 0; wlast <= 0; rc <= 3'd0; fl <= 2'd0; cfl <= 2'd0;
        trunc <= 1'b0; hist <= {K{1'b0}}; idle <= 20'd0; idle_hit <= 1'b0; flushed <= 1'b0; late <= 1'b0;
        rows <= 16'd0; rows_prev <= 16'd0; rows_exp <= 16'd0; rows_v <= 1'b0; last_in <= 1'b0; nxt_last <= 1'b0;
        w_cur <= 0; w_exp <= 0;
    end else begin
        if (s_col) hist <= (hist << 1) | slot_out;
        // row count (P1): learned when two frames in a row had the same number of rows (2 or more)
        nxt_last <= (rows_exp != 16'd0) && (rows + 16'd1 == rows_exp);
        if (s_start) begin
            rows_exp  <= (rows_v && rows == rows_prev && rows >= 16'd2) ? rows : 16'd0;
            rows_prev <= rows_v ? rows : 16'd0;
            rows_v    <= 1'b1;
            rows      <= i_eol ? 16'd1 : 16'd0;
            w_exp     <= w_cur;
        end else if ((s_dat || s_disc) && i_eol && !(&rows)) begin
            rows <= rows + 16'd1;
        end
        // a first line of another width than the last frame's: another mode, the count does not hold
        if (s_dat && i_eol && !s_start && rows == 16'd0) begin
            w_cur <= col;
            if (col != w_exp) rows_exp <= 16'd0;
        end
        if (s_last) last_in <= 1'b1;
        late <= s_disc && flushed;
        if (mode != M_DATA || col != 0 || i_valid) begin
            idle <= 20'd0; idle_hit <= 1'b0;
        end else begin
            if (!(&idle)) idle <= idle + 20'd1;
            idle_hit <= (flush != 20'd0) && (idle >= flush);
        end
        case (mode)
        M_IDLE: if (s_start) begin
            flushed <= 1'b0;
            if (i_eol) begin wlast <= 0; col <= 0; cfl <= K; mode <= M_CFL; end
            else       begin col <= 1; mode <= M_DATA; end
        end
        M_DATA: if (s_early || s_idle) begin
            if (col != 0) begin                                   // line cut short: finish it as the last one
                wlast <= col - 1'b1; col <= 0; cfl <= K; trunc <= 1'b1; mode <= M_CFL;
            end else if (rc >= 3'd2) begin                        // the frame is over: flush its last two rows
                fl <= 2'd1; left <= wlast; flushed <= s_idle; mode <= M_RFL;
            end else begin                                        // under 2 rows: drop the frame
                rc <= 3'd0; flushed <= s_idle; mode <= M_IDLE;
            end
        end else if (s_dat) begin
            if (i_eol) begin wlast <= col; col <= 0; cfl <= K; mode <= M_CFL; end
            else col <= col + 1'b1;
        end
        M_CFL: if (s_cfl) begin
            cfl <= cfl - 2'd1;
            if (cfl == 2'd1) begin
                if (fl == 2'd2) begin                             // frame complete
                    fl <= 2'd0; rc <= 3'd0; mode <= M_IDLE;
                end else if (fl == 2'd1) begin
                    fl <= 2'd2; col <= 0; left <= wlast; mode <= M_RFL;
                end else if (trunc) begin
                    trunc <= 1'b0;
                    if (rc >= 3'd2) begin fl <= 2'd1; col <= 0; left <= wlast; mode <= M_RFL; end
                    else begin rc <= 3'd0; mode <= M_IDLE; end
                end else if (last_in) begin                       // the last row by the row count (P1): flush now,
                    last_in <= 1'b0; flushed <= 1'b1;             // as at an idle end after it
                    if (rc >= 3'd1) begin
                        rc <= (rc == 3'd4) ? 3'd4 : rc + 3'd1; fl <= 2'd1; col <= 0; left <= wlast; mode <= M_RFL;
                    end else begin
                        rc <= 3'd0; mode <= M_IDLE;
                    end
                end else begin
                    rc <= (rc == 3'd4) ? 3'd4 : rc + 3'd1; mode <= M_DATA;
                end
            end
        end
        M_RFL: if (s_rfl) begin
            if (left == 0) begin col <= 0; cfl <= K; mode <= M_CFL; end
            else begin col <= col + 1'b1; left <= left - 1'b1; end
        end
        endcase
    end
end

// ------------------------------------------------------------------------------------------------ line buffer read
// slot attributes: {column slot, row slot, first, last, out, cat[2:0]}
localparam AT = 8;
localparam A_COL = 7, A_ROW = 6, A_FST = 5, A_LST = 4, A_OUT = 3;
reg  [AT-1:0]  at0, at1, at2, at3;
reg  [AWL-1:0] ad0, ad1, ad2, ad3;
reg  [RW-1:0]  px0, px1, px2, px3;

always @(posedge clk) begin
    if (rst) begin
        at0 <= {AT{1'b0}}; at1 <= {AT{1'b0}}; at2 <= {AT{1'b0}}; at3 <= {AT{1'b0}};
    end else begin
        at0 <= {s_col, s_row, s_row && (col == 0), slot_lst, slot_out, slot_cat};
        at1 <= at0; at2 <= at1; at3 <= at2;
    end
    ad0 <= col[AWL-1:0]; ad1 <= ad0; ad2 <= ad1; ad3 <= ad2;
    px0 <= i_px;         px1 <= px0; px2 <= px1; px3 <= px2;
end

reg  [LBW-1:0] q3;
reg            lb_we;
reg  [AWL-1:0] lb_wa;
reg  [LBW-1:0] lb_wd;
generate
if (URAM) begin : g_uram
    (* ram_style = "ultra" *) reg [LBW-1:0] lb [0:(1 << AWL) - 1];
    reg [LBW-1:0] q1, q2;
    always @(posedge clk) begin
        if (lb_we) lb[lb_wa] <= lb_wd;
    end
    always @(posedge clk) begin
        q1 <= lb[ad0];
        q2 <= q1;
        q3 <= q2;
    end
end else begin : g_bram
    (* ram_style = "block" *) reg [LBW-1:0] lb [0:(1 << AWL) - 1];
    reg [LBW-1:0] q1, q2;
    always @(posedge clk) begin
        if (lb_we) lb[lb_wa] <= lb_wd;
    end
    always @(posedge clk) begin
        q1 <= lb[ad0];
        q2 <= q1;
        q3 <= q2;
    end
end
endgenerate

// ------------------------------------------------------------------------------------------------ 5-row column
wire           a_col = at3[A_COL];
wire           a_row = at3[A_ROW];
wire [2:0]     a_cat = at3[2:0];
wire [RW-1:0]  r1 = q3[0*RW +: RW], r2 = q3[1*RW +: RW], r3 = q3[2*RW +: RW], r4 = q3[3*RW +: RW];
reg  [RW-1:0]  cur, b1, t2, t1;                // rows +2 (newest), +1, -2 and -1; r2 is the centre row
always @(*) begin
    cur = (a_cat == C_F1 || a_cat == C_F2) ? r4 : px3;         // bottom border: +2 = -2, last row: +1 = -1
    b1  = (a_cat == C_F2) ? r3 : r1;
    t2  = (a_cat == C_Y2 || a_cat == C_Y3) ? cur : r4;         // top border: -2 = +2, first row: -1 = +1
    t1  = (a_cat == C_Y2) ? r1 : r3;
end

// window: per row NB beats side by side, the newest beat in the top bits; column u of the window is pixel
// u - K*PPC relative to the first pixel of the centre beat
reg  [NB*RW-1:0] F [0:4];
reg  [AT-1:0]    WA [0:NB-1];                  // beat attributes, WA[0] newest
integer j;
always @(posedge clk) begin
    lb_we <= !rst && a_row;
    lb_wa <= ad3;
    lb_wd <= {r3, r2, r1, cur};
    if (a_col) begin
        F[0] <= {t2,  F[0][NB*RW-1:RW]};
        F[1] <= {t1,  F[1][NB*RW-1:RW]};
        F[2] <= {r2,  F[2][NB*RW-1:RW]};
        F[3] <= {b1,  F[3][NB*RW-1:RW]};
        F[4] <= {cur, F[4][NB*RW-1:RW]};
    end
    if (rst) begin
        for (j = 0; j < NB; j = j + 1) WA[j] <= {AT{1'b0}};
    end else if (a_col) begin
        for (j = NB - 1; j > 0; j = j - 1) WA[j] <= WA[j-1];
        WA[0] <= at3;
    end
end

// the beat that reached the centre with the last shift
reg b_go;
always @(posedge clk) b_go <= !rst && a_col && WA[K-1][A_OUT];

wire       c_first = WA[K][A_FST];
wire       c_last  = WA[K][A_LST];
wire       c_sec   = WA[K+1][A_FST];           // PPC 1: the beat before the centre is the first one
wire       c_pen   = WA[K-1][A_LST];           // PPC 1: the beat after the centre is the last one
wire [2:0] c_cat   = WA[K][2:0];

// ------------------------------------------------------------------------------------------------ taps
always @(posedge clk) begin
    w_go  <= !rst && b_go;
    w_sof <= c_first && (c_cat == C_Y2);
    w_eol <= c_last;
    w_eof <= c_last && (c_cat == C_F2);
end

genvar g, r, c;
generate
for (g = 0; g < PPC; g = g + 1) begin : g_px
    for (r = 0; r < 5; r = r + 1) begin : g_r
        for (c = 0; c < 5; c = c + 1) begin : g_c
            localparam integer P  = g + c - 2;             // pixel position relative to the centre beat
            localparam integer U0 = P + K * PPC;
            reg [BPC-1:0] q;
            localparam integer U1 = g - (c - 2) + K * PPC; // the stand-in on the other side of the centre
            if (P < 0) begin : g_m
                wire out = c_first || (PPC == 1 && c == 0 && c_sec);
                always @(posedge clk)
                    q <= out ? F[r][U1*BPC +: BPC] : F[r][U0*BPC +: BPC];
            end else if (P > PPC - 1) begin : g_m
                wire out = c_last || (PPC == 1 && c == 4 && c_pen);
                always @(posedge clk)
                    q <= out ? F[r][U1*BPC +: BPC] : F[r][U0*BPC +: BPC];
            end else begin : g_m
                always @(posedge clk)
                    q <= F[r][U0*BPC +: BPC];
            end
            assign w_tap[(g*25 + r*5 + c)*BPC +: BPC] = q;
        end
    end
end
endgenerate

endmodule
