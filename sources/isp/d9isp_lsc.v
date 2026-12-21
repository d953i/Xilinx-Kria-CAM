// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Lens shading correction for a raw Bayer AXI4-Stream, between d9isp_dpc and d9isp_awb.
//
// Each of the four Bayer positions P = {row parity, column parity} has its own grid of gains, 32 x 32 nodes, node
// (i, j) at pixel (y, x) = (i << LY, j << LX): cells of 2^LX x 2^LY pixels (CELL register). A pixel's gain g is
// interpolated bilinearly between the four nodes around it in its own grid:
//   vertical    V[j] = G[i][j] + round((G[i+1][j] - G[i][j]) * fy / 1024)      fy = (y mod 2^LY) * 1024 / 2^LY
//   horizontal  g    = V[j]    + round((V[j+1]   - V[j])     * fx / 1024)      fx likewise from x and LX
//   pixel       out  = clamp(BLACK + round((p - BLACK) * g / 4096), 0, max)   g: unsigned 4.12, 1.0 = 4096
// The black level is kept where it is (its noise stays symmetric for d9isp_awb, which subtracts it); set BLACK to
// the AWB's black level. The grids must cover the frame: nodes up to i = ceil(H / 2^LY), j = ceil(W / 2^LX). Rows
// and columns past node 31 (CELL too small for the frame) take the gains of node 31 (the last cell stretched, no wrap
// to node 0) and set STATUS bit 1 (GRID, write 1 to clear) (review R6).
// The Bayer phase does not matter: a grid belongs to a pixel position, the calibration fills it by position.
//
// Gains: table at byte offset 0x4000 + P * 0x1000 + (i * 32 + j) * 4, bits 15:0 (block RAM, 1.0 after
// configuration).
// Off 2026-12-20 (P10): "write-only table ... Writes take effect at once (a table changed during a frame can tear it)."
// Shadow table (P10 of docs/D9ISP_PLAN.md, 2026-12-20): two banks of all four grids. Writes go to the bank not in use;
// the write of grid 0 node (0, 0) starts a new table there, the write of grid 3 node (31, 31) completes it, and a
// completed table takes effect at the next frame start (STATUS bit 2 while it waits): no frame is shaded with two
// tables. The table is written whole, in this order (the driver does). Reads return the table that is (or, waiting,
// will be) in effect; a read in the clock of a table write returns that write's bank. STATUS bit 3 = 1: this core
// has the shadow table (the driver then need not bypass the core during a load).
// Settings (CELL, BLACK, BYPASS) are taken at each frame start. BYPASS (0x78) bit 0: pixels unmodified, same latency;
// out of reset BYPASS = BYPASS_DEFAULT (1), like the other d9ISP cores. Register map: docs/ISP_LSC.md.
//
// Node columns: for the row of the next beat the core keeps V of the cell's left and right node column and of the
// column after them (both colours of the row), from a fetch unit (2 table reads per column, then the vertical
// interpolation, 9 clocks). At each line start it loads the first three columns (the input waits about 16 clocks);
// when a beat enters a new cell the cache shifts and the next column is fetched, which needs >= 16 beats per cell:
// LX >= 4 + log2(PPC) (enforced when CELL is written), LY >= 3.
//
// Handshake as d9isp_px_gain: d9isp_axis_in, free-running 10-stage pipeline (two DSP multiplications per pixel),
// d9isp_axis_out.

module d9isp_lsc #
(
    parameter PPC            = 2,               // pixels per beat: 1, 2 or 4
    parameter BPC            = 10,              // bits per pixel
    parameter TUSER_W        = 1,
    parameter TDEST_W        = 10,
    parameter BLACK_DEFAULT  = 0,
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

    input  wire [14:0]                         s_axi_awaddr,
    input  wire                                s_axi_awvalid,
    output wire                                s_axi_awready,
    input  wire [31:0]                         s_axi_wdata,
    input  wire [3:0]                          s_axi_wstrb,
    input  wire                                s_axi_wvalid,
    output wire                                s_axi_wready,
    output wire [1:0]                          s_axi_bresp,
    output wire                                s_axi_bvalid,
    input  wire                                s_axi_bready,
    input  wire [14:0]                         s_axi_araddr,
    input  wire                                s_axi_arvalid,
    output wire                                s_axi_arready,
    output wire [31:0]                         s_axi_rdata,
    output wire [1:0]                          s_axi_rresp,
    output wire                                s_axi_rvalid,
    input  wire                                s_axi_rready
);

localparam TDATA_W = ((PPC*BPC+7)/8)*8;
localparam [31:0]    ID     = 32'h4C534331;     // "LSC1"
localparam [BPC-1:0] PMAX   = {BPC{1'b1}};
localparam [BPC-1:0] BLACK_D = BLACK_DEFAULT;
localparam [15:0]    ONE    = 16'd4096;         // gain 1.0
localparam GF     = 12;                         // gain fraction bits
localparam FF     = 10;                         // interpolation weight bits
localparam LPPC   = (PPC == 4) ? 2 : (PPC == 2) ? 1 : 0;
localparam [3:0] LX_MIN = 4 + LPPC;
localparam [3:0] LY_MIN = 3;
localparam [3:0] L_MAX  = 10;
localparam IW     = TDATA_W + TUSER_W + TDEST_W + 1;

(* max_fanout = 50 *) reg rst = 1'b1;
always @(posedge aclk) rst <= !aresetn;

// ------------------------------------------------------------------ registers
wire        wr_en;
wire [12:0] wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_data;

d9isp_axil_regs #(.AW(15)) u_regs (
    .clk(aclk), .rstn(aresetn),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb),
    .rd_idx(rd_idx), .rd_data(rd_data)
);

function [3:0] clamp_l;
    input [3:0] v, lo;
    clamp_l = (v < lo) ? lo : (v > L_MAX) ? L_MAX : v;
endfunction

reg  [3:0]     c_lx, c_ly;
reg  [BPC-1:0] c_black;
reg            c_bypass;
reg  [3:0]     act_lx, act_ly;
reg  [BPC-1:0] act_black;
reg            act_bypass;
reg            st_frame;
reg            st_grid;                         // a pixel outside the grid (sticky, write 1 to clear)
reg            grid_out;                        // pulse: a row or cell past node 31
reg  [15:0]    size_w, size_h;
reg  [31:0]    frame_cnt;
wire           frame_start;                    // an SOF beat taken into the pipeline

// table writes: word index 0x1000.. = byte 0x4000..
reg        t_we;
reg  [1:0] t_pos;
reg  [9:0] t_addr;
reg  [15:0] t_data;
reg        act_bk = 1'b0;                       // bank in use (P10)
reg        tab_pend = 1'b0;                     // a completed table waits in the other bank
wire       tab_swap;                            // it takes effect in this clock (a frame start)

always @(posedge aclk) begin
    t_we   <= wr_en && wr_idx[12];
    t_pos  <= wr_idx[11:10];
    t_addr <= wr_idx[9:0];
    t_data <= wr_data[15:0];
    // P10: banks (no swap in a clock with a table write: tab_swap excludes it)
    if (tab_swap) begin
        act_bk <= !act_bk; tab_pend <= 1'b0;
    end else if (t_we) begin
        if (t_pos == 2'd0 && t_addr == 10'd0)    tab_pend <= 1'b0;            // a new table: not complete
        if (t_pos == 2'd3 && t_addr == 10'd1023) tab_pend <= 1'b1;            // its last node: complete
    end
    if (rst) begin
        c_lx <= 4'd8; c_ly <= 4'd8;
        c_black  <= BLACK_D;
        c_bypass <= (BYPASS_DEFAULT != 0);
        st_frame <= 1'b0;
        st_grid  <= 1'b0;
    end else begin
        if (wr_en && !wr_idx[12]) begin
            case (wr_idx[5:0])
            6'd0:  begin c_lx <= clamp_l(wr_data[3:0], LX_MIN); c_ly <= clamp_l(wr_data[11:8], LY_MIN); end
            6'd1:  begin                                            // write 1 to clear
                if (wr_data[0]) st_frame <= 1'b0;
                if (wr_data[1]) st_grid  <= 1'b0;
            end
            6'd2:  c_black <= wr_data[BPC-1:0];
            6'd30: c_bypass <= wr_data[0];
            default: ;
            endcase
        end
        if (frame_start) st_frame <= 1'b1;                          // (an event wins over its clear)
        if (grid_out)    st_grid  <= 1'b1;
    end
end

wire [63:0] tq_b;                              // table read-back: port B of the four grids (P10)
always @(*) begin
    rd_data = 32'd0;
    if (rd_idx[12]) begin
        rd_data[15:0] = tq_b[rd_idx[11:10]*16 +: 16];
    end else begin
        case (rd_idx[5:0])
        6'd0:  rd_data = {20'd0, c_ly, 4'd0, c_lx};
        // Off 2026-12-20 (P10): 6'd1: rd_data = {30'd0, st_grid, st_frame};
        6'd1:  rd_data = {28'd0, 1'b1, tab_pend, st_grid, st_frame};
        6'd2:  rd_data[BPC-1:0] = c_black;
        6'd3:  rd_data = {size_h, size_w};
        6'd4:  rd_data = frame_cnt;
        6'd30: rd_data = {23'd0, act_bypass, 7'd0, c_bypass};
        6'd31: rd_data = ID;
        default: ;
        endcase
    end
end

// ------------------------------------------------------------------ input slice
wire [IW-1:0]      h_bus;
wire               h_valid;
wire               take;
wire [TDATA_W-1:0] h_px   = h_bus[IW-1 -: TDATA_W];
wire [TUSER_W-1:0] h_user = h_bus[TUSER_W+TDEST_W : TDEST_W+1];
wire [TDEST_W-1:0] h_dest = h_bus[TDEST_W:1];
wire               h_eol  = h_bus[0];
wire               h_sof  = h_user[0];

d9isp_axis_in #(.W(IW)) u_in (
    .clk(aclk), .rst(rst),
    .s_data({s_axis_tdata, s_axis_tuser, s_axis_tdest, s_axis_tlast}), .s_valid(s_axis_tvalid),
    .s_ready(s_axis_tready),
    .m_data(h_bus), .m_valid(h_valid), .m_ready(take)
);

// ------------------------------------------------------------------ gain table: four grids, 32 x 32 x 16 bit
reg  [9:0]  f_addr;
wire [63:0] tq;                                 // read data of the four grids (two clocks after f_addr)

// Off 2026-12-20 (P10): one bank, mem [0:1023], written at t_addr and read at f_addr in one process
// Port A: the column fetch (bank act_bk). Port B: table writes (the other bank) and AXI reads (rd_idx is stable from
// the clock it is set until RDATA is taken two clocks later: the RAM read in between is in time).
genvar gp;
generate
for (gp = 0; gp < 4; gp = gp + 1) begin : g_tab
    (* ram_style = "block" *) reg [15:0] mem [0:2047];
    reg [15:0] q1, q2, qb;
    integer n;
    initial for (n = 0; n < 2048; n = n + 1) mem[n] = ONE;
    wire       we_b = t_we && t_pos == gp;
    wire [10:0] ab  = t_we ? {!act_bk, t_addr} : {act_bk ^ tab_pend, rd_idx[9:0]};
    always @(posedge aclk) begin
        q1 <= mem[{act_bk, f_addr}];
        q2 <= q1;
    end
    always @(posedge aclk) begin
        if (we_b) mem[ab] <= t_data;
        qb <= mem[ab];
    end
    assign tq[gp*16 +: 16]   = q2;
    assign tq_b[gp*16 +: 16] = qb;
end
endgenerate

// ------------------------------------------------------------------ column fetch: V[col] of both colours of the row
// request at clock c (>= 2 clocks apart): table row fi at c+1, fi+1 at c+2; G[fi] at q2 in c+3, G[fi+1] in c+4;
// difference, weight product (DSP: A/B, M, P), sum; result written in c+9 to dst (0 left, 1 right, 2 next).
reg        f_req;
reg  [4:0] f_col;
reg  [1:0] f_dst;
reg        f_last;                              // last column of a line start: the cache is complete
reg  [4:0] fi;                                  // node row of the current row
reg  [FF-1:0] fy;                               // its weight
reg        rpar;                                // row parity: grids {rpar, 0} (even columns) and {rpar, 1}

reg        fa_v;
reg  [4:0] fa_col;
reg  [8:0] tv = 9'd0;                           // tag valid, per clock after the request
reg  [1:0] tdst [0:8];
reg  [8:0] tlast;
wire [15:0] q_e = rpar ? tq[47:32] : tq[15:0];
wire [15:0] q_o = rpar ? tq[63:48] : tq[31:16];
reg  [15:0] g0_e, g0_o, g1_e, g1_o, g2_e, g2_o, g3_e, g3_o, g4_e, g4_o;
reg  signed [16:0] fd_e, fd_o, fa_e, fa_o;
reg  [FF-1:0] fw;
reg  signed [27:0] fm_e, fm_o, fp_e, fp_o;
reg  [15:0] fv_e, fv_o;
wire       fetch_idle = !f_req && !fa_v && (tv == 9'd0);

integer s;
always @(posedge aclk) begin
    // addresses
    fa_v <= f_req;
    if (f_req) begin
        fa_col <= f_col;
        f_addr <= {fi, f_col};
    end else if (fa_v) begin
        f_addr <= {(fi == 5'd31) ? 5'd31 : fi + 5'd1, fa_col};         // past the last node row: node 31
    end
    // tags
    tv <= rst ? 9'd0 : {tv[7:0], f_req};
    tdst[0] <= f_dst; tlast <= {tlast[7:0], f_last};
    for (s = 1; s < 9; s = s + 1) tdst[s] <= tdst[s-1];
    // c+3: G[fi]
    g0_e <= q_e; g0_o <= q_o;
    // c+4: difference to G[fi+1]
    fd_e <= $signed({1'b0, q_e}) - $signed({1'b0, g0_e});
    fd_o <= $signed({1'b0, q_o}) - $signed({1'b0, g0_o});
    g1_e <= g0_e; g1_o <= g0_o;
    // c+5..c+7: DSP
    fa_e <= fd_e; fa_o <= fd_o; fw <= fy; g2_e <= g1_e; g2_o <= g1_o;
    fm_e <= fa_e * $signed({1'b0, fw}); fm_o <= fa_o * $signed({1'b0, fw}); g3_e <= g2_e; g3_o <= g2_o;
    fp_e <= fm_e + 28'sd512; fp_o <= fm_o + 28'sd512; g4_e <= g3_e; g4_o <= g3_o;
    // c+8: V
    fv_e <= g4_e + fp_e[25:10]; fv_o <= g4_o + fp_o[25:10];
end
// tv[k] is 1 in clock c+1+k: G[fi] at tv[1] (q2 in c+3 is sampled at its end), V valid in fv at tv[7] + 1 = tv[8]
wire       f_wr   = tv[8];
wire [1:0] f_wdst = tdst[8];
wire       f_wlast = tlast[8];

// ------------------------------------------------------------------ positions, cache, line-start loading
reg  [15:0] xpos, ypos;
reg         x_bnd;                              // the next beat (not SOF) is the first of a new cell
reg  [4:0]  ccol;                               // cell of the last beat
reg  [15:0] le, lo, re, ro, ne, no;             // V of the left, right and next node column, even / odd columns
reg         rdy, prep_sof, prepping;
reg  [2:0]  pstep;

wire [15:0] bx  = h_sof ? 16'd0 : xpos;
wire [15:0] by  = h_sof ? 16'd0 : ypos;
wire        bnd = !h_sof && x_bnd;
wire        need = h_valid && (!rdy || (h_sof && !prep_sof)) && !prepping;
wire        room;
assign take = h_valid && room && rdy && (!h_sof || prep_sof);
// P10: a completed table takes effect where the frame's settings are taken (its first line is prepared next); not in
// a clock with a table write (that write belongs to a new table, which clears tab_pend)
assign tab_swap = tab_pend && need && h_sof && !t_we && !(wr_en && wr_idx[12]);
assign frame_start = take && h_sof;

wire [3:0]  ly_n = h_sof ? c_ly : act_ly;       // settings of the row being prepared
wire        byp_n = h_sof ? c_bypass : act_bypass;
wire [15:0] fi_n = by >> ly_n;                  // node row; past 31: saturated, GRID
wire [5:0]  ncol = {1'b0, ccol} + 6'd3;          // node column fetched at a new cell; past 31: saturated
wire [15:0] nx   = bx + PPC;
wire [15:0] mx   = (16'd1 << act_lx) - 16'd1;

always @(posedge aclk) begin
    f_req    <= 1'b0;
    grid_out <= 1'b0;
    if (rst) begin
        rdy <= 1'b0; prep_sof <= 1'b0; prepping <= 1'b0; pstep <= 3'd0;
        xpos <= 16'd0; ypos <= 16'd0; x_bnd <= 1'b0; ccol <= 5'd0;
        act_lx <= 4'd8; act_ly <= 4'd8; act_black <= BLACK_D; act_bypass <= (BYPASS_DEFAULT != 0);
        size_w <= 16'd0; size_h <= 16'd0; frame_cnt <= 32'd0;
    end else begin
        // line start: settings (at a frame start), node row, weight, then columns 0, 1, 2
        if (need) begin
            prepping <= 1'b1;
            rdy      <= 1'b0;
            pstep    <= 3'd0;
            prep_sof <= h_sof;
            if (h_sof) begin
                act_lx <= c_lx; act_ly <= c_ly; act_black <= c_black; act_bypass <= c_bypass;
            end
            fi   <= (fi_n > 16'd31) ? 5'd31 : fi_n[4:0];
            grid_out <= (fi_n >= 16'd31) && !byp_n;     // the row needs node row 32 or later
            fy   <= (by << (FF - ly_n)) & ((1 << FF) - 1);
            rpar <= by[0];
            ccol <= 5'd0;
        end else if (prepping && pstep != 3'd6) begin
            if (pstep != 3'd0 || fetch_idle) pstep <= pstep + 3'd1;
            if (pstep == 3'd1 || pstep == 3'd3 || pstep == 3'd5) begin
                f_req  <= 1'b1;
                f_col  <= {3'd0, pstep[2:1]};           // 0, 1, 2
                f_dst  <= pstep[2:1];
                f_last <= (pstep == 3'd5);
            end
        end
        if (f_wr) begin
            case (f_wdst)
            2'd0: begin le <= fv_e; lo <= fv_o; end
            2'd1: begin re <= fv_e; ro <= fv_o; end
            default: begin ne <= fv_e; no <= fv_o; end
            endcase
            if (f_wlast) begin rdy <= 1'b1; prepping <= 1'b0; end
        end
        // beat taken
        if (take) begin
            if (h_sof) begin
                prep_sof  <= 1'b0;
                frame_cnt <= frame_cnt + 32'd1;
            end
            if (h_eol) begin
                rdy   <= 1'b0;
                xpos  <= 16'd0;
                x_bnd <= 1'b0;
                ypos  <= by + 16'd1;
                size_w <= nx;                            // width of the last line, rows so far
                size_h <= by + 16'd1;
            end else begin
                xpos  <= nx;
                x_bnd <= (nx & mx) == 16'd0;
                ypos  <= by;
            end
            if (bnd) begin                               // new cell: shift, fetch the column after the next
                le <= re; lo <= ro; re <= ne; ro <= no;
                ccol   <= (ccol == 5'd31) ? 5'd31 : ccol + 5'd1;
                grid_out <= (ccol >= 5'd30) && !act_bypass;  // cell 31 or later: needs node column 32
                f_req  <= 1'b1;
                f_col  <= (ncol > 6'd31) ? 5'd31 : ncol[4:0];
                f_dst  <= 2'd2;
                f_last <= 1'b0;
            end
        end
    end
end

// ------------------------------------------------------------------ pixel pipeline
// p0 beat and its node values; p1 weight, difference, p - BLACK; p2..p4 DSP (A/B, M, P); p5 gain;
// p6..p8 DSP; p9 result
localparam NS = 10;
reg               pv   [0:NS-1];
reg [TDATA_W-1:0] praw [0:NS-1];
reg [TUSER_W-1:0] puser[0:NS-1];
reg [TDEST_W-1:0] pdest[0:NS-1];
reg               peol [0:NS-1];
reg               pbyp [0:NS-1];
reg [15:0]        p0_bx;
reg [15:0]        p0_le, p0_lo, p0_re, p0_ro;
reg [3:0]         p0_lx;
reg [BPC-1:0]     p0_black, pk_black [1:8];

integer t;
always @(posedge aclk) begin
    pv[0]    <= take && !rst;
    praw[0]  <= h_px; puser[0] <= h_user; pdest[0] <= h_dest; peol[0] <= h_eol;
    pbyp[0]  <= act_bypass;                    // latched when the row was prepared
    p0_bx    <= bx;
    p0_le    <= bnd ? re : le;  p0_lo <= bnd ? ro : lo;
    p0_re    <= bnd ? ne : re;  p0_ro <= bnd ? no : ro;
    p0_lx    <= act_lx;
    p0_black <= act_black;
    pk_black[1] <= p0_black;
    for (t = 2; t <= 8; t = t + 1) pk_black[t] <= pk_black[t-1];
    for (t = 1; t < NS; t = t + 1) begin
        pv[t]    <= rst ? 1'b0 : pv[t-1];
        praw[t]  <= praw[t-1]; puser[t] <= puser[t-1]; pdest[t] <= pdest[t-1];
        peol[t]  <= peol[t-1]; pbyp[t]  <= pbyp[t-1];
    end
end

wire [PPC*BPC-1:0] res;

genvar k;
generate
for (k = 0; k < PPC; k = k + 1) begin : g_px
    wire               par = (PPC == 1) ? p0_bx[0] : k[0];
    wire [15:0]        xk  = p0_bx | k;            // p0_bx is a multiple of PPC
    reg  signed [16:0] d1, a2;
    reg  [15:0]        l1, l2, l3, l4;
    reg  [FF-1:0]      w1, b2;
    reg  signed [BPC:0] e1, e2, e3, e4, e5, a6;
    reg  signed [27:0] m3, m4;
    reg  [15:0]        g5, b6;
    reg  signed [BPC+17:0] m7, m8;
    reg  [BPC-1:0]     o9;
    wire signed [BPC+17:0] r8 = m8 + (1 <<< (GF - 1));
    wire signed [BPC+18:0] v8 = $signed({1'b0, pk_black[8]}) + (r8 >>> GF);
    always @(posedge aclk) begin
        // p1
        l1 <= par ? p0_lo : p0_le;
        d1 <= $signed({1'b0, par ? p0_ro : p0_re}) - $signed({1'b0, par ? p0_lo : p0_le});
        w1 <= (xk << (FF - p0_lx)) & ((1 << FF) - 1);
        e1 <= $signed({1'b0, praw[0][k*BPC +: BPC]}) - $signed({1'b0, p0_black});
        // p2..p4
        a2 <= d1; b2 <= w1; l2 <= l1; e2 <= e1;
        m3 <= a2 * $signed({1'b0, b2}); l3 <= l2; e3 <= e2;
        m4 <= m3 + 28'sd512; l4 <= l3; e4 <= e3;
        // p5
        g5 <= l4 + m4[25:10]; e5 <= e4;
        // p6..p8
        a6 <= e5; b6 <= g5;
        m7 <= a6 * $signed({1'b0, b6});
        m8 <= m7;
        // p9
        o9 <= pbyp[8] ? praw[8][k*BPC +: BPC] : (v8 < 0) ? {BPC{1'b0}} : (v8 > PMAX) ? PMAX : v8[BPC-1:0];
    end
    assign res[k*BPC +: BPC] = o9;
end
endgenerate

wire [TDATA_W-1:0] out_px = res;                // zero padding above PPC * BPC bits

d9isp_axis_out #(.W(IW), .AW(4)) u_out (
    .clk(aclk), .rst(rst),
    .room(room), .take(take),
    .wr_data({out_px, puser[NS-1], pdest[NS-1], peol[NS-1]}), .wr_en(pv[NS-1]),
    .m_data({m_axis_tdata, m_axis_tuser, m_axis_tdest, m_axis_tlast}), .m_valid(m_axis_tvalid),
    .m_ready(m_axis_tready)
);

endmodule
