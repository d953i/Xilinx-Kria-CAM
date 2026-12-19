// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Bayer demosaic with the input bit remap built in, for 450 MHz on a -2LV part. Register compatible with AMD's
// v_demosaic (Linux xilinx-demosaic: AP_CTRL 0x00, WIDTH 0x10, HEIGHT 0x18, INPUT_BAYER_FORMAT 0x28), so it
// replaces axis_subset_converter + v_demosaic in the IAS1 pipeline (create_project.tcl DEMOSAIC own).
//
// Input:  AXI4-Stream video, PPC Bayer pixels per beat, pixel k in TDATA[k*IN_BPC +: IN_BPC] (CSI-2 RX / d9isp_ae
//         layout). The BPC most significant bits of each pixel are used (the remap: RAW10 -> 10 or 8 bits).
// Output: AXI4-Stream video, PPC RGB pixels per beat, pixel k = {R, B, G} in TDATA[3*k*BPC +: 3*BPC] (G in the
//         low bits, as v_demosaic and d9isp_ccm). TUSER[0] start of frame, TLAST end of line.
//
// Algorithm: Malvar-He-Cutler gradient-corrected bilinear interpolation (5x5 kernels, integer weights / 16,
// rounded half up, clamped). Borders are mirrored (column -1 = column 1, row -2 = row 2, ...), which keeps the
// CFA phase. Bayer phase from INPUT_BAYER_FORMAT: 0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR. HEIGHT >= 4 rows, lines of the
// same length, at least 8 beats, at most MAX_COLS pixels; WIDTH is stored only (lines end at TLAST).
//
// Structure. Every register runs free (no clock enable from back-pressure); see d9isp_axis_stage.v.
//   slot issue -> line buffer read (3 cycles) -> 5-row column (border rows, write-back) -> window shift
//   -> 13 taps per pixel (border columns) -> 6 adder stages -> output FIFO (d9isp_axis_out)
// A slot is one column beat: an input beat, a beat of one of the two bottom rows produced from the line buffer
// after the last input row, or one of the K beats after each line that move its last pixels to the window centre.
// A slot that brings an output beat to the centre needs room in the output FIFO. The output lags the input by
// two rows: after HEIGHT rows (or when the next SOF arrives first) the two last rows come from the line buffer.
// The line buffer holds the 4 previous rows of each column beat in one word, read and written back.
//
// AP_CTRL: [0] ap_start, [1] ap_done (clear on read), [2] ap_idle, [7] auto_restart. A frame starts only while
// ap_start is set (before that its SOF beat waits); beats outside a frame are dropped. GIE 0x04, IER 0x08,
// ISR 0x0C (toggle on write), interrupt on ap_done.

module d9isp_demosaic #
(
    parameter PPC        = 2,                   // pixels per beat: 1, 2 or 4
    parameter IN_BPC     = 10,                  // input bits per pixel
    parameter BPC        = 10,                  // bits per component used and output (<= IN_BPC)
    parameter MAX_COLS   = 5120,                // longest line in pixels (16 MP sensors: 4656)
    parameter IN_TDATA_W = ((PPC * IN_BPC + 7) / 8) * 8,
    parameter TDATA_W    = ((3 * PPC * BPC + 7) / 8) * 8,
    parameter TUSER_W    = 1,
    parameter TDEST_W    = 10,
    parameter BAYER_DEFAULT = 1,                // GRBG (what the AR1335 driver sends)
    parameter URAM       = 1                    // line buffer in UltraRAM (else block RAM)
)
(
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis_video:m_axis_video:s_axi_CTRL, ASSOCIATED_RESET ap_rst_n" *)
    input  wire                  ap_clk,
    input  wire                  ap_rst_n,

    input  wire [IN_TDATA_W-1:0] s_axis_video_tdata,
    input  wire [TUSER_W-1:0]    s_axis_video_tuser,
    input  wire [TDEST_W-1:0]    s_axis_video_tdest,
    input  wire                  s_axis_video_tlast,
    input  wire                  s_axis_video_tvalid,
    output wire                  s_axis_video_tready,

    output wire [TDATA_W-1:0]    m_axis_video_tdata,
    output wire [TDATA_W/8-1:0]  m_axis_video_tkeep,     // all ones; TKEEP/TSTRB/TID/TDEST as v_demosaic
    output wire [TDATA_W/8-1:0]  m_axis_video_tstrb,
    output wire [0:0]            m_axis_video_tid,
    output wire [0:0]            m_axis_video_tdest,
    output wire [0:0]            m_axis_video_tuser,
    output wire                  m_axis_video_tlast,
    output wire                  m_axis_video_tvalid,
    input  wire                  m_axis_video_tready,

    input  wire [5:0]            s_axi_CTRL_awaddr,
    input  wire                  s_axi_CTRL_awvalid,
    output wire                  s_axi_CTRL_awready,
    input  wire [31:0]           s_axi_CTRL_wdata,
    input  wire [3:0]            s_axi_CTRL_wstrb,
    input  wire                  s_axi_CTRL_wvalid,
    output wire                  s_axi_CTRL_wready,
    output wire [1:0]            s_axi_CTRL_bresp,
    output wire                  s_axi_CTRL_bvalid,
    input  wire                  s_axi_CTRL_bready,
    input  wire [5:0]            s_axi_CTRL_araddr,
    input  wire                  s_axi_CTRL_arvalid,
    output wire                  s_axi_CTRL_arready,
    output wire [31:0]           s_axi_CTRL_rdata,
    output wire [1:0]            s_axi_CTRL_rresp,
    output wire                  s_axi_CTRL_rvalid,
    input  wire                  s_axi_CTRL_rready,

    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 interrupt INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                  interrupt
);

localparam K   = (PPC >= 2) ? 1 : 2;           // beats of context on each side of the centre beat
localparam NB  = 2 * K + 1;                    // window width in beats
localparam AWL = $clog2((MAX_COLS + PPC - 1) / PPC);
localparam RW  = PPC * BPC;                    // one row of a beat
localparam LBW = 4 * RW;                       // line buffer word: 4 rows
localparam SW  = BPC + 6;                      // kernel sums, signed
localparam [BPC-1:0] PMAX = {BPC{1'b1}};

// ap_rst_n comes from a PS GPIO (the driver pulses it at stream off): synchronised here
(* ASYNC_REG = "TRUE" *) reg [1:0] rst_s = 2'b11;
(* max_fanout = 50 *) reg rst = 1'b1;
always @(posedge ap_clk) begin
    rst_s <= {rst_s[0], !ap_rst_n};
    rst   <= rst_s[1];
end

// ------------------------------------------------------------------------------------------------ registers
wire        wr_en;
wire [3:0]  wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_data;

d9isp_axil_regs #(.AW(6)) u_regs (
    .clk(ap_clk), .rstn(!rst),
    .s_axi_awaddr(s_axi_CTRL_awaddr), .s_axi_awvalid(s_axi_CTRL_awvalid), .s_axi_awready(s_axi_CTRL_awready),
    .s_axi_wdata(s_axi_CTRL_wdata), .s_axi_wstrb(s_axi_CTRL_wstrb), .s_axi_wvalid(s_axi_CTRL_wvalid),
    .s_axi_wready(s_axi_CTRL_wready), .s_axi_bresp(s_axi_CTRL_bresp), .s_axi_bvalid(s_axi_CTRL_bvalid),
    .s_axi_bready(s_axi_CTRL_bready), .s_axi_araddr(s_axi_CTRL_araddr), .s_axi_arvalid(s_axi_CTRL_arvalid),
    .s_axi_arready(s_axi_CTRL_arready), .s_axi_rdata(s_axi_CTRL_rdata), .s_axi_rresp(s_axi_CTRL_rresp),
    .s_axi_rvalid(s_axi_CTRL_rvalid), .s_axi_rready(s_axi_CTRL_rready),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb), .rd_idx(rd_idx), .rd_data(rd_data)
);

reg         ap_start, ap_done, auto_restart, gie;
reg  [1:0]  ier, isr;
reg  [15:0] c_width, c_height;
reg  [1:0]  c_bayer;
reg         frame_on;                          // inside a frame
wire        frame_end;                         // last slot of a frame issued
reg         rd_cap;                            // the read of rd_idx is being captured
always @(posedge ap_clk) rd_cap <= !rst && s_axi_CTRL_arvalid && s_axi_CTRL_arready;

always @(posedge ap_clk) begin
    if (rst) begin
        ap_start <= 1'b0; ap_done <= 1'b0; auto_restart <= 1'b0; gie <= 1'b0; ier <= 2'd0; isr <= 2'd0;
        c_width <= 16'd0; c_height <= 16'd0; c_bayer <= BAYER_DEFAULT[1:0];
    end else begin
        if (rd_cap && rd_idx == 4'd0) ap_done <= 1'b0;
        if (frame_end) begin
            ap_done <= 1'b1;
            if (!auto_restart) ap_start <= 1'b0;
            if (ier[0]) isr[0] <= 1'b1;
        end
        if (wr_en) begin
            case (wr_idx)
            4'd0:  begin if (wr_data[0]) ap_start <= 1'b1; auto_restart <= wr_data[7]; end
            4'd1:  gie      <= wr_data[0];
            4'd2:  ier      <= wr_data[1:0];
            // toggle on write; a frame end of this clock still sets its bit (R11, review 2026-12-17)
            4'd3:  isr      <= (isr ^ wr_data[1:0]) | {1'b0, frame_end && ier[0]};
            4'd4:  c_width  <= wr_data[15:0];
            4'd6:  c_height <= wr_data[15:0];
            4'd10: c_bayer  <= wr_data[1:0];
            default: ;
            endcase
        end
    end
end

always @(*) begin
    case (rd_idx)
    4'd0:    rd_data = {24'd0, auto_restart, 4'd0, !ap_start && !frame_on, ap_done, ap_start};
    4'd1:    rd_data = {31'd0, gie};
    4'd2:    rd_data = {30'd0, ier};
    4'd3:    rd_data = {30'd0, isr};
    4'd4:    rd_data = {16'd0, c_width};
    4'd6:    rd_data = {16'd0, c_height};
    4'd10:   rd_data = {30'd0, c_bayer};
    default: rd_data = 32'd0;
    endcase
end

assign interrupt = gie && |(isr & ier);

// ------------------------------------------------------------------------------------------------ input slice
localparam IBW = IN_TDATA_W + 2;
wire [IBW-1:0] i_beat;
wire           i_valid;
wire           i_take;
d9isp_axis_in #(.W(IBW)) u_in (
    .clk(ap_clk), .rst(rst),
    .s_data({s_axis_video_tdata, s_axis_video_tuser[0], s_axis_video_tlast}), .s_valid(s_axis_video_tvalid),
    .s_ready(s_axis_video_tready),
    .m_data(i_beat), .m_valid(i_valid), .m_ready(i_take)
);
wire          i_sof = i_beat[1];
wire          i_eol = i_beat[0];
wire [RW-1:0] i_px;                            // the remap: BPC MSBs of each input pixel
genvar g, t;
generate
for (g = 0; g < PPC; g = g + 1) begin : g_remap
    assign i_px[g*BPC +: BPC] = i_beat[2 + g*IN_BPC + IN_BPC - BPC +: BPC];
end
endgenerate

// ------------------------------------------------------------------------------------------------ slot issue
localparam M_IDLE = 2'd0, M_DATA = 2'd1, M_CFL = 2'd2, M_RFL = 2'd3;
// how the 5-row column of a slot is made (rows -2..+2 around the output row)
localparam C_NONE = 3'd0, C_Y2 = 3'd2, C_Y3 = 3'd3, C_YN = 3'd4, C_F1 = 3'd5, C_F2 = 3'd6;

wire          room;                            // the output FIFO takes one more output beat
reg  [1:0]    mode;
reg  [AWL:0]  col;                             // beat in the line
reg  [AWL:0]  left;                            // beats after this one in a flushed row
reg  [AWL:0]  wlast;                           // index of the last beat of the last input line
reg  [15:0]   row;                             // input row; while flushing: the last input row
reg  [2:0]    rc;                              // input rows so far, saturating at 4
reg  [1:0]    fl;                              // 0 input rows, 1/2 first/second flushed row
reg  [1:0]    cfl;                             // column flush slots left
reg           trunc;                           // the line was cut by an early SOF: it is the last one
reg           row_last;                        // row + 1 == HEIGHT
reg  [K-1:0]  hist;                            // per column slot issued: does its beat give an output

always @(posedge ap_clk) row_last <= (c_height != 16'd0) && (row + 16'd1 == c_height);

wire       out_due = hist[K-1];                // the beat reaching the centre with this slot gives an output
wire       can     = !out_due || room;

wire s_disc  = (mode == M_IDLE) && i_valid && !i_sof;
wire s_start = (mode == M_IDLE) && i_valid && i_sof && ap_start && can;
wire s_early = (mode == M_DATA) && i_valid && i_sof;
wire s_dat   = ((mode == M_DATA) && i_valid && !i_sof && can) || s_start;
wire s_cfl   = (mode == M_CFL) && can;
wire s_rfl   = (mode == M_RFL) && can;
wire s_col   = s_dat || s_cfl || s_rfl;        // a column slot: the window shifts
wire s_row   = s_dat || s_rfl;                 // a slot with a beat of a row (line buffer read and write)
assign i_take = s_disc || s_dat;

wire [2:0] row_cat  = (rc == 3'd2) ? C_Y2 : (rc == 3'd3) ? C_Y3 : (rc == 3'd4) ? C_YN : C_NONE;
wire [2:0] slot_cat = s_rfl ? ((fl == 2'd1) ? C_F1 : C_F2) : row_cat;
wire       slot_out = s_row && (slot_cat != C_NONE);
wire       slot_lst = s_rfl ? (left == 0) : (s_dat && i_eol);
wire       slot_par = s_rfl ? row[0] ^ (fl == 2'd1) : row[0];      // parity of the output row

assign frame_end = s_cfl && (cfl == 2'd1) && (fl == 2'd2);

always @(posedge ap_clk) begin
    if (rst) begin
        mode <= M_IDLE; col <= 0; left <= 0; wlast <= 0; row <= 16'd0; rc <= 3'd0; fl <= 2'd0; cfl <= 2'd0;
        trunc <= 1'b0; hist <= {K{1'b0}}; frame_on <= 1'b0;
    end else begin
        if (s_col) hist <= (hist << 1) | slot_out;
        case (mode)
        M_IDLE: if (s_start) begin
            frame_on <= 1'b1;
            if (i_eol) begin wlast <= 0; col <= 0; cfl <= K; mode <= M_CFL; end
            else       begin col <= 1; mode <= M_DATA; end
        end
        M_DATA: if (s_early) begin
            if (col != 0) begin                                   // line cut short: finish it as the last one
                wlast <= col - 1'b1; col <= 0; cfl <= K; trunc <= 1'b1; mode <= M_CFL;
            end else if (rc >= 3'd2) begin                        // fewer rows than HEIGHT: flush now
                row <= row - 16'd1; fl <= 2'd1; col <= 0; left <= wlast; mode <= M_RFL;
            end else begin                                        // under 2 rows: drop the frame
                row <= 16'd0; rc <= 3'd0; mode <= M_IDLE; frame_on <= 1'b0;
            end
        end else if (s_dat) begin
            if (i_eol) begin wlast <= col; col <= 0; cfl <= K; mode <= M_CFL; end
            else col <= col + 1'b1;
        end
        M_CFL: if (s_cfl) begin
            cfl <= cfl - 2'd1;
            if (cfl == 2'd1) begin
                if (fl == 2'd2) begin                             // frame complete
                    fl <= 2'd0; row <= 16'd0; rc <= 3'd0; mode <= M_IDLE; frame_on <= 1'b0;
                end else if (fl == 2'd1) begin
                    fl <= 2'd2; col <= 0; left <= wlast; mode <= M_RFL;
                end else if (row_last || trunc) begin
                    trunc <= 1'b0;
                    if (rc >= 3'd2) begin fl <= 2'd1; col <= 0; left <= wlast; mode <= M_RFL; end
                    else begin row <= 16'd0; rc <= 3'd0; mode <= M_IDLE; frame_on <= 1'b0; end
                end else begin
                    row <= row + 16'd1; rc <= (rc == 3'd4) ? 3'd4 : rc + 3'd1; mode <= M_DATA;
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
// slot attributes: {column slot, row slot, first, last, out, cat[2:0], row parity, column parity}
localparam AT = 10;
localparam A_COL = 9, A_ROW = 8, A_FST = 7, A_LST = 6, A_OUT = 5, A_YP = 1, A_XP = 0;
reg  [AT-1:0]  at0, at1, at2, at3;
reg  [AWL-1:0] ad0, ad1, ad2, ad3;
reg  [RW-1:0]  px0, px1, px2, px3;

always @(posedge ap_clk) begin
    if (rst) begin
        at0 <= {AT{1'b0}}; at1 <= {AT{1'b0}}; at2 <= {AT{1'b0}}; at3 <= {AT{1'b0}};
    end else begin
        at0 <= {s_col, s_row, s_row && (col == 0), slot_lst, slot_out, slot_cat, slot_par, col[0]};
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
    always @(posedge ap_clk) begin
        if (lb_we) lb[lb_wa] <= lb_wd;
    end
    always @(posedge ap_clk) begin
        q1 <= lb[ad0];
        q2 <= q1;
        q3 <= q2;
    end
end else begin : g_bram
    (* ram_style = "block" *) reg [LBW-1:0] lb [0:(1 << AWL) - 1];
    reg [LBW-1:0] q1, q2;
    always @(posedge ap_clk) begin
        if (lb_we) lb[lb_wa] <= lb_wd;
    end
    always @(posedge ap_clk) begin
        q1 <= lb[ad0];
        q2 <= q1;
        q3 <= q2;
    end
end
endgenerate

// ------------------------------------------------------------------------------------------------ 5-row column
wire           a_col = at3[A_COL];
wire           a_row = at3[A_ROW];
wire [2:0]     a_cat = at3[4:2];
wire [RW-1:0]  r1 = q3[0*RW +: RW], r2 = q3[1*RW +: RW], r3 = q3[2*RW +: RW], r4 = q3[3*RW +: RW];
reg  [RW-1:0]  cur, t2, t1;                    // newest row (+2), rows -2 and -1; r2 is the centre row, r1 +1
always @(*) begin
    cur = (a_cat == C_F1) ? r2 : (a_cat == C_F2) ? r4 : px3;   // bottom border: row H = H-2, row H+1 = H-3
    t2  = (a_cat == C_Y2) ? cur : (a_cat == C_Y3) ? r2 : r4;   // top border: row -2 = 2, row -1 = 1
    t1  = (a_cat == C_Y2) ? r1  : r3;
end

// window: per row NB beats side by side, the newest beat in the top bits; column u of the window is pixel
// u - K*PPC relative to the first pixel of the centre beat
reg  [NB*RW-1:0] F [0:4];
reg  [AT-1:0]    WA [0:NB-1];                  // beat attributes, WA[0] newest
integer j;
always @(posedge ap_clk) begin
    lb_we <= !rst && a_row;
    lb_wa <= ad3;
    lb_wd <= {r3, r2, r1, cur};
    if (a_col) begin
        F[0] <= {t2,  F[0][NB*RW-1:RW]};
        F[1] <= {t1,  F[1][NB*RW-1:RW]};
        F[2] <= {r2,  F[2][NB*RW-1:RW]};
        F[3] <= {r1,  F[3][NB*RW-1:RW]};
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
always @(posedge ap_clk) b_go <= !rst && a_col && WA[K-1][A_OUT];

wire       c_first = WA[K][A_FST];
wire       c_last  = WA[K][A_LST];
wire       c_sec   = WA[K+1][A_FST];           // PPC 1: the beat before the centre is the first one
wire       c_pen   = WA[K-1][A_LST];           // PPC 1: the beat after the centre is the last one
wire [2:0] c_cat   = WA[K][4:2];
wire       c_ypar  = WA[K][A_YP];
wire       c_xpar  = WA[K][A_XP];

// ------------------------------------------------------------------------------------------------ taps
// order: C, N1, S1, W1, E1, N2, S2, W2, E2, NW, NE, SW, SE
function integer tap_r;                        // window row
    input integer tt;
    case (tt)
    1, 9, 10:  tap_r = 1;
    2, 11, 12: tap_r = 3;
    5:         tap_r = 0;
    6:         tap_r = 4;
    default:   tap_r = 2;
    endcase
endfunction
function integer tap_c;                        // column offset
    input integer tt;
    case (tt)
    3, 9, 11:  tap_c = -1;
    4, 10, 12: tap_c = 1;
    7:         tap_c = -2;
    8:         tap_c = 2;
    default:   tap_c = 0;
    endcase
endfunction

reg t_go, t_sof, t_eol;
always @(posedge ap_clk) begin
    t_go  <= !rst && b_go;
    t_sof <= c_first && (c_cat == C_Y2);
    t_eol <= c_last;
end

// output flags: taps (t_*) -> stages 1 .. 6
reg [5:0] go_p, sof_p, eol_p;
always @(posedge ap_clk) begin
    go_p  <= rst ? 6'd0 : {go_p[4:0], t_go};
    sof_p <= {sof_p[4:0], t_sof};
    eol_p <= {eol_p[4:0], t_eol};
end

wire [3*PPC*BPC-1:0] o_rgb;

generate
for (g = 0; g < PPC; g = g + 1) begin : g_px
    for (t = 0; t < 13; t = t + 1) begin : g_t
        localparam integer R  = tap_r(t);
        localparam integer P  = g + tap_c(t);              // pixel position relative to the centre beat
        localparam integer U0 = P + K * PPC;
        reg [BPC-1:0] q;
        if (P < -1 && PPC == 1) begin : g_m
            always @(posedge ap_clk)
                q <= c_first ? F[R][(-P + K*PPC)*BPC +: BPC] :
                     c_sec   ? F[R][(-P - 2 + K*PPC)*BPC +: BPC] : F[R][U0*BPC +: BPC];
        end else if (P < 0) begin : g_m
            always @(posedge ap_clk)
                q <= c_first ? F[R][(-P + K*PPC)*BPC +: BPC] : F[R][U0*BPC +: BPC];
        end else if (P > 1 && PPC == 1) begin : g_m
            always @(posedge ap_clk)
                q <= c_last ? F[R][(2*(PPC-1) - P + K*PPC)*BPC +: BPC] :
                     c_pen  ? F[R][(2 - P + K*PPC)*BPC +: BPC] : F[R][U0*BPC +: BPC];
        end else if (P > PPC - 1) begin : g_m
            always @(posedge ap_clk)
                q <= c_last ? F[R][(2*(PPC-1) - P + K*PPC)*BPC +: BPC] : F[R][U0*BPC +: BPC];
        end else begin : g_m
            always @(posedge ap_clk)
                q <= F[R][U0*BPC +: BPC];
        end
    end

    // CFA colour of this pixel: 0 R, 1 G in an R row, 2 G in a B row, 3 B
    reg [1:0] tc;
    always @(posedge ap_clk)
        tc <= {c_ypar ^ c_bayer[1], ((PPC == 1) ? c_xpar : (g % 2 == 1)) ^ c_bayer[0]};

    // Malvar-He-Cutler, x16, +8 for rounding:
    //   KG (G at R/B)           = 8C + 4(N1+S1+W1+E1) - 2(N2+S2+W2+E2)
    //   KH (colour left/right)  = 10C + 8(W1+E1) - 2(W2+E2) - 2(NW+NE+SW+SE) + (N2+S2)
    //   KV (colour up/down)     = 10C + 8(N1+S1) - 2(N2+S2) - 2(NW+NE+SW+SE) + (W2+E2)
    //   KD (colour diagonal)    = 12C + 4(NW+NE+SW+SE) - 3(N2+S2+W2+E2)
    // stage 1: pairs
    reg [BPC:0]   v1, h1, v2, h2, d1, d2;
    reg [BPC-1:0] c1;
    reg [1:0]     tc1;
    always @(posedge ap_clk) begin
        v1 <= g_t[1].q + g_t[2].q;   h1 <= g_t[3].q + g_t[4].q;
        v2 <= g_t[5].q + g_t[6].q;   h2 <= g_t[7].q + g_t[8].q;
        d1 <= g_t[9].q + g_t[10].q;  d2 <= g_t[11].q + g_t[12].q;
        c1 <= g_t[0].q;              tc1 <= tc;
    end
    // stage 2: groups of four, centre terms
    reg signed [SW-1:0] a1, a2, dd, v1b, h1b, v2b, h2b, c8r, c2x, c4x;
    reg [1:0]     tc2;
    reg [BPC-1:0] cc2;
    always @(posedge ap_clk) begin
        a1  <= $signed({5'd0, v1}) + $signed({5'd0, h1});
        a2  <= $signed({5'd0, v2}) + $signed({5'd0, h2});
        dd  <= $signed({5'd0, d1}) + $signed({5'd0, d2});
        v1b <= $signed({5'd0, v1});  h1b <= $signed({5'd0, h1});
        v2b <= $signed({5'd0, v2});  h2b <= $signed({5'd0, h2});
        c8r <= $signed({2'd0, {1'b0, c1} + {{BPC{1'b0}}, 1'b1}, 3'd0});     // 8C + 8
        c2x <= $signed({5'd0, c1, 1'b0});                                    // 2C
        c4x <= $signed({4'd0, c1, 2'b00});                                   // 4C
        cc2 <= c1;  tc2 <= tc1;
    end
    // stage 3: partial sums, two operands each
    reg signed [SW-1:0] g1, gm, h1s, h2s, h3s, v2s, v3s, d1s, d2s;
    reg [1:0]     tc3;
    reg [BPC-1:0] cc3;
    always @(posedge ap_clk) begin
        g1  <= c8r + (a1 <<< 2);            // 8C + 8 + 4A1
        gm  <= -(a2 <<< 1);                 // -2A2 (KG and KD)
        h1s <= c8r + c2x;                   // 10C + 8 (KH and KV)
        h2s <= (h1b <<< 3) - (dd <<< 1);    // 8(W1+E1) - 2D
        h3s <= v2b - (h2b <<< 1);           // (N2+S2) - 2(W2+E2)
        v2s <= (v1b <<< 3) - (dd <<< 1);    // 8(N1+S1) - 2D
        v3s <= h2b - (v2b <<< 1);           // (W2+E2) - 2(N2+S2)
        d1s <= c8r + c4x;                   // 12C + 8
        d2s <= (dd <<< 2) - a2;             // 4D - A2
        cc3 <= cc2; tc3 <= tc2;
    end
    // stage 4
    reg signed [SW-1:0] kg, kh_a, kh_b, kv_a, kv_b, kd_a, kd_b;
    reg [1:0]     tc4;
    reg [BPC-1:0] cc4;
    always @(posedge ap_clk) begin
        kg   <= g1 + gm;
        kh_a <= h1s + h2s;  kh_b <= h3s;
        kv_a <= h1s + v2s;  kv_b <= v3s;
        kd_a <= d1s + d2s;  kd_b <= gm;
        cc4 <= cc3; tc4 <= tc3;
    end
    // stage 5
    reg signed [SW-1:0] kg5, kh, kv, kd;
    reg [1:0]     tc5;
    reg [BPC-1:0] cc5;
    always @(posedge ap_clk) begin
        kg5 <= kg;
        kh  <= kh_a + kh_b;
        kv  <= kv_a + kv_b;
        kd  <= kd_a + kd_b;
        cc5 <= cc4; tc5 <= tc4;
    end
    // stage 6: / 16, clamp, R/G/B by the CFA colour
    reg [BPC-1:0] rr, gg, bb;
    wire [BPC-1:0] cg = kg5[SW-1] ? {BPC{1'b0}} : (|kg5[SW-2:BPC+4]) ? PMAX : kg5[BPC+3:4];
    wire [BPC-1:0] ch = kh[SW-1]  ? {BPC{1'b0}} : (|kh[SW-2:BPC+4])  ? PMAX : kh[BPC+3:4];
    wire [BPC-1:0] cv = kv[SW-1]  ? {BPC{1'b0}} : (|kv[SW-2:BPC+4])  ? PMAX : kv[BPC+3:4];
    wire [BPC-1:0] cd = kd[SW-1]  ? {BPC{1'b0}} : (|kd[SW-2:BPC+4])  ? PMAX : kd[BPC+3:4];
    always @(posedge ap_clk) begin
        case (tc5)
        2'd0:    begin rr <= cc5; gg <= cg;  bb <= cd;  end   // R site
        2'd1:    begin rr <= ch;  gg <= cc5; bb <= cv;  end   // G, R left/right
        2'd2:    begin rr <= cv;  gg <= cc5; bb <= ch;  end   // G, B left/right
        default: begin rr <= cd;  gg <= cg;  bb <= cc5; end   // B site
        endcase
    end
    assign o_rgb[3*g*BPC +: 3*BPC] = {rr, bb, gg};
end
endgenerate

// ------------------------------------------------------------------------------------------------ output FIFO
// one reservation per slot that brings an output beat to the centre; the beat is written 12 cycles later
wire [TDATA_W-1:0] o_data = o_rgb;                       // zero padded
assign m_axis_video_tkeep = {(TDATA_W/8){1'b1}};
assign m_axis_video_tstrb = {(TDATA_W/8){1'b1}};
assign m_axis_video_tid   = 1'b0;
assign m_axis_video_tdest = 1'b0;
d9isp_axis_out #(.W(TDATA_W + 2), .AW(4)) u_out (
    .clk(ap_clk), .rst(rst),
    .room(room), .take(s_col && out_due),
    .wr_data({o_data, sof_p[5], eol_p[5]}), .wr_en(go_p[5]),
    .m_data({m_axis_video_tdata, m_axis_video_tuser, m_axis_video_tlast}),
    .m_valid(m_axis_video_tvalid), .m_ready(m_axis_video_tready)
);

endmodule
