// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Gamma LUT with the output bit cut built in, register compatible with AMD's v_gamma_lut (Linux xilinx-gamma-lut:
// AP_CTRL 0x00, WIDTH 0x10, HEIGHT 0x18, VIDEO_FORMAT 0x20, LUT 0 / 1 / 2 at 0x800 / 0x1000 / 0x1800), so it replaces
// v_gamma_lut + the axis_subset_converter after it (create_project.tcl GAMMA own). Built for 400 MHz on a -2LV part.
//
// Stream: AXI4-Stream video, PPC RGB pixels per beat, pixel k = {R, B, G} in TDATA[3*k*IN_BPC +: 3*IN_BPC] (G in the
// low bits). Each component goes through its channel's table: out = LUT[in][IN_BPC-1 -: OUT_BPC] (the table holds
// IN_BPC-bit values; OUT_BPC < IN_BPC keeps the MSBs, as the subset converter did). TUSER[0] SOF, TLAST EOL.
//
// Tables: 2^IN_BPC entries of 16 bits per channel, two per 32-bit word (entry 2i in [15:0], 2i+1 in [31:16]), as the
// driver writes them. LUT n serves the component LUT_C<n> (0 = bits [IN_BPC-1:0] = G, 1 = B, 2 = R); the defaults
// follow the driver's names (LUT 0 = red, 1 = green, 2 = blue), which is what v_gamma_lut does (hardware solid-colour
// test, 2026-12-06: each driver control moves only its own colour). Table reads over AXI return 0.
// Each channel has ceil(PPC/2) copies in true dual-port RAM (two pixels per copy). A table write waits for a clock
// with no pixel in the read stage, so writes while video runs never disturb a pixel (the AXI write waits).
// Shadow tables (P10 of docs/D9ISP_PLAN.md, 2026-12-20): each table has two banks. Writes go to the bank not in use;
// writing a table's word 0 starts a new table there, writing its last word (NWORD - 1) completes it. Completed tables
// take effect together at the next frame start (or at once between frames) once no table write has come for 4096
// clocks, so the driver's three tables, written back to back, change in the same frame and no frame mixes an old and
// a new table. A table must be written whole, in order (both drivers do). TABLES 0x7C (read only): [2:0] bank in use
// per table, [6:4] completed tables waiting. Banks and tables survive ap_rst_n.
//
// Frames: a frame starts at an SOF beat while ap_start is set (before that the SOF beat waits); beats outside a frame
// are dropped. A frame ends after HEIGHT lines (ap_done) or when the next SOF arrives first (HEIGHT 0: never ends).
// AP_CTRL: [0] ap_start, [1] ap_done (clear on read), [2] ap_idle, [7] auto_restart. GIE 0x04, IER 0x08, ISR 0x0C.
// Own addition (no v_gamma_lut register, the driver does not use it): BYPASS 0x78, [0] requested (1: no table, each
// component's OUT_BPC MSBs pass unchanged), [8] in effect (read only). Taken at each frame start (SOF), so a frame
// is never half bypassed; after configuration BYPASS_DEFAULT (0: the tables are used, as the driver expects). Like the
// tables, the request survives ap_rst_n (the driver pulses it at stream on / off), so it can be set before streaming.
//
// Pipeline (no clock enable, d9isp_axis_stage.v): input slice -> table address -> RAM (2 cycles, output register)
// -> pixel register -> output FIFO.

module d9isp_gamma #
(
    parameter PPC         = 4,                  // pixels per beat: 1, 2 or 4
    parameter IN_BPC      = 10,                 // bits per component in (table size 2^IN_BPC)
    parameter OUT_BPC     = 8,                  // bits per component out (<= IN_BPC)
    parameter LUT_C0      = 2,                  // component served by LUT 0 / 1 / 2 (0 G, 1 B, 2 R)
    parameter LUT_C1      = 0,
    parameter LUT_C2      = 1,
    parameter BYPASS_DEFAULT = 0,               // 1: bypassed out of reset (see BYPASS)
    parameter IN_TDATA_W  = ((3 * PPC * IN_BPC + 7) / 8) * 8,
    parameter TDATA_W     = ((3 * PPC * OUT_BPC + 7) / 8) * 8
)
(
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis_video:m_axis_video:s_axi_CTRL, ASSOCIATED_RESET ap_rst_n" *)
    input  wire                  ap_clk,
    input  wire                  ap_rst_n,

    input  wire [IN_TDATA_W-1:0] s_axis_video_tdata,
    input  wire [IN_TDATA_W/8-1:0] s_axis_video_tkeep,     // TKEEP / TSTRB / TID / TDEST ignored (as v_gamma_lut)
    input  wire [IN_TDATA_W/8-1:0] s_axis_video_tstrb,
    input  wire [0:0]            s_axis_video_tuser,
    input  wire [0:0]            s_axis_video_tid,
    input  wire [0:0]            s_axis_video_tdest,
    input  wire                  s_axis_video_tlast,
    input  wire                  s_axis_video_tvalid,
    output wire                  s_axis_video_tready,

    output wire [TDATA_W-1:0]    m_axis_video_tdata,
    output wire [TDATA_W/8-1:0]  m_axis_video_tkeep,
    output wire [TDATA_W/8-1:0]  m_axis_video_tstrb,
    output wire [0:0]            m_axis_video_tuser,
    output wire [0:0]            m_axis_video_tid,
    output wire [0:0]            m_axis_video_tdest,
    output wire                  m_axis_video_tlast,
    output wire                  m_axis_video_tvalid,
    input  wire                  m_axis_video_tready,

    input  wire [12:0]           s_axi_CTRL_awaddr,
    input  wire                  s_axi_CTRL_awvalid,
    output reg                   s_axi_CTRL_awready,
    input  wire [31:0]           s_axi_CTRL_wdata,
    input  wire [3:0]            s_axi_CTRL_wstrb,
    input  wire                  s_axi_CTRL_wvalid,
    output reg                   s_axi_CTRL_wready,
    output wire [1:0]            s_axi_CTRL_bresp,
    output reg                   s_axi_CTRL_bvalid,
    input  wire                  s_axi_CTRL_bready,
    input  wire [12:0]           s_axi_CTRL_araddr,
    input  wire                  s_axi_CTRL_arvalid,
    output reg                   s_axi_CTRL_arready,
    output reg  [31:0]           s_axi_CTRL_rdata,
    output wire [1:0]            s_axi_CTRL_rresp,
    output reg                   s_axi_CTRL_rvalid,
    input  wire                  s_axi_CTRL_rready,

    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 interrupt INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                  interrupt
);

localparam NCOPY = (PPC + 1) / 2;               // RAM copies per channel (two pixels each)
localparam DEPTH = 1 << IN_BPC;
localparam NWORD = DEPTH / 2;                   // table words per channel
localparam WAW   = IN_BPC - 1;                  // table word address width

// ap_rst_n comes from a PS GPIO (the driver pulses it at stream off): synchronised here
(* ASYNC_REG = "TRUE" *) reg [1:0] rst_s = 2'b11;
(* max_fanout = 50 *) reg rst = 1'b1;
always @(posedge ap_clk) begin
    rst_s <= {rst_s[0], !ap_rst_n};
    rst   <= rst_s[1];
end

// ------------------------------------------------------------------------------------------------ AXI-Lite
assign s_axi_CTRL_bresp = 2'b00;
assign s_axi_CTRL_rresp = 2'b00;

reg         ap_start, ap_done, auto_restart, gie;
reg  [1:0]  ier, isr;
reg  [15:0] c_width, c_height, c_format;
reg         frame_on;
wire        frame_end;
reg         c_bypass = BYPASS_DEFAULT[0];       // BYPASS requested (not reset: kept over the driver's stream reset)
reg         act_bypass;                         // in effect (taken at SOF)

reg  [2:0]  act_bk = 3'd0;                      // bank in use per table (P10; not reset, like the tables)
reg  [2:0]  tab_pend = 3'd0;                    // table completed in the other bank, waiting for a frame start
reg  [11:0] quiet;                              // clocks since the last table write (saturating)
wire        tab_swap;                           // the waiting tables take effect in this clock
reg         lut_pend;                           // a table write waits for a free RAM slot
reg  [1:0]  lut_ch;                             // 0..2
reg  [WAW-1:0] lut_wa;
reg  [15:0] lut_lo, lut_hi;
wire        lut_do;                             // written in this clock

reg         wr_en;                              // a write, registered
reg  [10:0] wr_idx;                             // its word index
reg  [31:0] wr_data;
reg  [10:0] rd_idx;
reg         rd_pend;

always @(posedge ap_clk) begin
    if (rst) begin
        s_axi_CTRL_awready <= 1'b0; s_axi_CTRL_wready <= 1'b0; s_axi_CTRL_bvalid <= 1'b0;
        s_axi_CTRL_arready <= 1'b0; s_axi_CTRL_rvalid <= 1'b0; s_axi_CTRL_rdata <= 32'd0; rd_pend <= 1'b0;
        rd_idx <= 11'd0; wr_en <= 1'b0; wr_idx <= 11'd0; wr_data <= 32'd0;
        ap_start <= 1'b0; ap_done <= 1'b0; auto_restart <= 1'b0; gie <= 1'b0; ier <= 2'd0; isr <= 2'd0;
        c_width <= 16'd0; c_height <= 16'd0; c_format <= 16'd0;
        lut_pend <= 1'b0; lut_ch <= 2'd0; lut_wa <= {WAW{1'b0}}; lut_lo <= 16'd0; lut_hi <= 16'd0;
    end else begin
        // ---- frame events
        if (frame_end) begin
            ap_done <= 1'b1;
            if (!auto_restart) ap_start <= 1'b0;
            if (ier[0]) isr[0] <= 1'b1;
        end
        if (lut_do) lut_pend <= 1'b0;

        // ---- write channel: AW and W together; a table write waits until the previous one is in the RAM.
        // Address and data are registered (wr_idx, wr_data) before anything decodes them: they come from the
        // interconnect's clock crossing, whose routing already takes most of the period. wr_en is high in the clock
        // after the handshake, while BVALID still holds off the next write, so lut_pend is up in time.
        wr_en <= 1'b0;
        if (s_axi_CTRL_awready) begin
            s_axi_CTRL_awready <= 1'b0;
            s_axi_CTRL_wready  <= 1'b0;
            s_axi_CTRL_bvalid  <= 1'b1;
            wr_en   <= 1'b1;
            wr_idx  <= s_axi_CTRL_awaddr[12:2];
            wr_data <= s_axi_CTRL_wdata;
        end else if (s_axi_CTRL_awvalid && s_axi_CTRL_wvalid && !s_axi_CTRL_bvalid && !lut_pend) begin
            s_axi_CTRL_awready <= 1'b1;
            s_axi_CTRL_wready  <= 1'b1;
        end
        if (s_axi_CTRL_bvalid && s_axi_CTRL_bready) s_axi_CTRL_bvalid <= 1'b0;

        if (wr_en) begin
            if (wr_idx[10:9] != 2'b00) begin
                if (wr_idx[8:0] < NWORD) begin
                    lut_pend <= 1'b1;
                    lut_ch   <= wr_idx[10:9] - 2'd1;
                    lut_wa   <= wr_idx[0 +: WAW];
                    lut_lo   <= wr_data[15:0];
                    lut_hi   <= wr_data[31:16];
                end
            end else begin
                case (wr_idx[8:0])
                9'd0: begin if (wr_data[0]) ap_start <= 1'b1; auto_restart <= wr_data[7]; end
                9'd1: gie      <= wr_data[0];
                9'd2: ier      <= wr_data[1:0];
                // toggle on write; a frame end of this clock still sets its bit (R11, review 2026-12-17)
                9'd3: isr      <= (isr ^ wr_data[1:0]) | {1'b0, frame_end && ier[0]};
                9'd4: c_width  <= wr_data[15:0];
                9'd6: c_height <= wr_data[15:0];
                9'd8: c_format <= wr_data[15:0];
                9'd30: c_bypass <= wr_data[0];
                default: ;
                endcase
            end
        end

        // ---- read channel
        if (s_axi_CTRL_arready) begin
            s_axi_CTRL_arready <= 1'b0;
            rd_pend <= 1'b1;
        end else if (s_axi_CTRL_arvalid && !s_axi_CTRL_rvalid && !rd_pend) begin
            s_axi_CTRL_arready <= 1'b1;
            rd_idx <= s_axi_CTRL_araddr[12:2];
        end
        if (rd_pend) begin
            rd_pend <= 1'b0;
            s_axi_CTRL_rvalid <= 1'b1;
            case (rd_idx)
            11'd0: begin
                s_axi_CTRL_rdata <= {24'd0, auto_restart, 4'd0, !ap_start && !frame_on, ap_done, ap_start};
                if (!frame_end) ap_done <= 1'b0;                     // clear on read
            end
            11'd1: s_axi_CTRL_rdata <= {31'd0, gie};
            11'd2: s_axi_CTRL_rdata <= {30'd0, ier};
            11'd3: s_axi_CTRL_rdata <= {30'd0, isr};
            11'd4: s_axi_CTRL_rdata <= {16'd0, c_width};
            11'd6: s_axi_CTRL_rdata <= {16'd0, c_height};
            11'd8: s_axi_CTRL_rdata <= {16'd0, c_format};
            11'd30: s_axi_CTRL_rdata <= {23'd0, act_bypass, 7'd0, c_bypass};
            11'd31: s_axi_CTRL_rdata <= {25'd0, tab_pend, 1'b0, act_bk};             // TABLES (P10)
            default: s_axi_CTRL_rdata <= 32'd0;
            endcase
        end
        if (s_axi_CTRL_rvalid && s_axi_CTRL_rready) s_axi_CTRL_rvalid <= 1'b0;
    end
end

assign interrupt = gie && |(isr & ier);

// ------------------------------------------------------------------------------------------------ input, frames
localparam IBW = IN_TDATA_W + 2;
wire [IBW-1:0] i_beat;
wire           i_valid;
wire           i_take;
wire           room;
d9isp_axis_in #(.W(IBW)) u_in (
    .clk(ap_clk), .rst(rst),
    .s_data({s_axis_video_tdata, s_axis_video_tuser[0], s_axis_video_tlast}), .s_valid(s_axis_video_tvalid),
    .s_ready(s_axis_video_tready),
    .m_data(i_beat), .m_valid(i_valid), .m_ready(i_take)
);
wire i_sof = i_beat[1];
wire i_eol = i_beat[0];

reg  [15:0] row;
reg         row_last;                           // the line in progress is line HEIGHT
always @(posedge ap_clk) row_last <= (c_height != 16'd0) && (row + 16'd1 == c_height);

wire s_drop = !frame_on && i_valid && !i_sof;                    // outside a frame
wire s_pix  = i_valid && room && (frame_on ? 1'b1 : (i_sof && ap_start));
assign i_take    = s_drop || s_pix;
// frame end: last beat of line HEIGHT, or an SOF while a frame is still open
assign frame_end = s_pix && ((frame_on && i_sof && row != 16'd0) || (i_eol && row_last));

always @(posedge ap_clk) begin
    if (rst) begin
        frame_on <= 1'b0; row <= 16'd0; act_bypass <= c_bypass;
    end else if (s_pix) begin
        if (i_sof) begin row <= 16'd0; act_bypass <= c_bypass; end
        if (i_eol && row_last) begin
            frame_on <= 1'b0; row <= 16'd0;
        end else begin
            frame_on <= 1'b1;
            if (i_eol) row <= (i_sof ? 16'd0 : row) + 16'd1;
        end
    end
end

// ------------------------------------------------------------------------------------------------ shadow tables (P10)
// the completed tables swap at a frame start (the SOF beat already reads the new bank) or between frames, after
// 4096 clocks without a table write (no table write is waiting then either)
wire sof_take = s_pix && i_sof;
assign tab_swap = (tab_pend != 3'd0) && (&quiet) && (sof_take || !frame_on);
always @(posedge ap_clk) begin
    if (rst) quiet <= 12'd0;
    else if (wr_en && wr_idx[10:9] != 2'b00) quiet <= 12'd0;
    else if (!(&quiet)) quiet <= quiet + 12'd1;
    if (tab_swap) begin
        act_bk <= act_bk ^ tab_pend; tab_pend <= 3'd0;
    end else if (lut_do) begin
        if (lut_wa == {WAW{1'b0}}) tab_pend[lut_ch] <= 1'b0;                      // a new table: not complete
        if (lut_wa == NWORD - 1)   tab_pend[lut_ch] <= 1'b1;                      // its last word: complete
    end
end

// ------------------------------------------------------------------------------------------------ tables
// read stage 1: addresses (one per pixel component), stage 2: RAM latch, stage 3: RAM output register
reg              v1, v2, v3, v4;
reg  [1:0]       f1, f2, f3, f4;                // {sof, eol}
reg  [IN_TDATA_W-1:0] px1, px2, px3;            // bypass: the input pixels, aligned with the RAM output register
reg              b1, b2, b3;                    // bypass of the beat
reg  [2:0]       bk1;                           // table banks of the beat in stage 1 (P10)
assign lut_do = lut_pend && !v1;

always @(posedge ap_clk) begin
    v1 <= !rst && s_pix;
    v2 <= !rst && v1;
    v3 <= !rst && v2;
    v4 <= !rst && v3;
    f1 <= {i_sof, i_eol}; f2 <= f1; f3 <= f2; f4 <= f3;
    px1 <= i_beat[2 +: IN_TDATA_W]; px2 <= px1; px3 <= px2;
    b1  <= (s_pix && i_sof) ? c_bypass : act_bypass; b2 <= b1; b3 <= b2;
    bk1 <= tab_swap ? act_bk ^ tab_pend : act_bk;
end

wire [3*PPC*OUT_BPC-1:0] o_rgb;
genvar c, k;
generate
for (c = 0; c < 3; c = c + 1) begin : g_ch
    // table number serving this component
    localparam integer LN = (LUT_C0 == c) ? 0 : (LUT_C1 == c) ? 1 : 2;
    wire we = lut_do && (lut_ch == LN);
    for (k = 0; k < NCOPY; k = k + 1) begin : g_cp
        localparam integer PA = 2 * k;                         // pixel on port A
        localparam integer PB = (2 * k + 1 < PPC) ? 2 * k + 1 : 2 * k;
        // Off 2026-12-20 (P10): reg [IN_BPC-1:0] ram [0:DEPTH-1]; aa / ab without the bank bit
        (* ram_style = "block" *) reg [IN_BPC-1:0] ram [0:2*DEPTH-1];        // two banks (P10)
        reg  [IN_BPC-1:0] qa, qb, qa_r, qb_r;
        wire [IN_BPC-1:0] ra = px1[(3 * PA + c) * IN_BPC +: IN_BPC];
        wire [IN_BPC-1:0] rb = px1[(3 * PB + c) * IN_BPC +: IN_BPC];
        wire              wbk = !act_bk[LN];                                  // writes: the bank not in use
        wire [IN_BPC:0]   aa = lut_do ? {wbk, lut_wa, 1'b0} : {bk1[LN], ra};
        wire [IN_BPC:0]   ab = lut_do ? {wbk, lut_wa, 1'b1} : {bk1[LN], rb};
        always @(posedge ap_clk) begin
            if (we) ram[aa] <= lut_lo[IN_BPC-1:0];
            qa <= ram[aa];
            qa_r <= qa;
        end
        always @(posedge ap_clk) begin
            if (we) ram[ab] <= lut_hi[IN_BPC-1:0];
            qb <= ram[ab];
            qb_r <= qb;
        end
        // pixel register: the OUT_BPC MSBs of the table values (bypass: of the input)
        wire [IN_BPC-1:0] pa = px3[(3 * PA + c) * IN_BPC +: IN_BPC];
        wire [IN_BPC-1:0] pb = px3[(3 * PB + c) * IN_BPC +: IN_BPC];
        reg [OUT_BPC-1:0] oa, ob;
        always @(posedge ap_clk) begin
            oa <= b3 ? pa[IN_BPC-1 -: OUT_BPC] : qa_r[IN_BPC-1 -: OUT_BPC];
            ob <= b3 ? pb[IN_BPC-1 -: OUT_BPC] : qb_r[IN_BPC-1 -: OUT_BPC];
        end
        assign o_rgb[(3 * PA + c) * OUT_BPC +: OUT_BPC] = oa;
        if (2 * k + 1 < PPC) begin : g_b
            assign o_rgb[(3 * PB + c) * OUT_BPC +: OUT_BPC] = ob;
        end
    end
end
endgenerate

// ------------------------------------------------------------------------------------------------ output FIFO
// one reservation per pixel beat; it is written 4 clocks after it was taken (address, RAM, RAM register, pixel)
wire [TDATA_W-1:0] o_data = o_rgb;              // zero padded
d9isp_axis_out #(.W(TDATA_W + 2), .AW(4)) u_out (
    .clk(ap_clk), .rst(rst),
    .room(room), .take(s_pix),
    .wr_data({o_data, f4}), .wr_en(v4),
    .m_data({m_axis_video_tdata, m_axis_video_tuser, m_axis_video_tlast}),
    .m_valid(m_axis_video_tvalid), .m_ready(m_axis_video_tready)
);
assign m_axis_video_tkeep = {(TDATA_W/8){1'b1}};
assign m_axis_video_tstrb = {(TDATA_W/8){1'b1}};
assign m_axis_video_tid   = 1'b0;
assign m_axis_video_tdest = 1'b0;

endmodule
