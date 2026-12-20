// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Video scaler, register compatible with AMD's VPSS in the scaler-only topology (v_proc_ss, Linux
// xilinx-vpss-scaler, "xlnx,v-vpss-scaler-2.2"), so it replaces v_proc_ss_1 in the IAS1 pipeline and
// v_proc_ss_ias0 in the IAS0 pipeline under those cell names (create_project.tcl SCALER / SCALER0 own). Built for
// 400 MHz on a -2LV part. Bit-exact with AMD's v_vscaler + v_hscaler for the driver's 6-tap tables (hardware
// captures, docs/ISP_SCALER.md).
//
// Stream: AXI4-Stream video, PPC pixels per beat, pixel k = {comp 2, comp 1, comp 0} in TDATA[3*k*BPC +: 3*BPC]
// (RGB: G, B, R from the low bits; YUV 4:4:4: Y, U, V). TUSER[0] SOF, TLAST EOL. Lines of WIDTH pixels (a
// multiple of PPC), at most MAX_COLS (line buffer). TKEEP / TSTRB / TID / TDEST in are ignored. The input bus can
// be narrower than the output (S_TDATA_W, at least the pixel bits PPC * 3 or 2 * BPC) and take a wider TDEST
// (S_TDEST_W), so a CSI-2 receiver's YUV 4:2:2 stream connects without a width converter (IAS0: 32 bits, TDEST 10).
// Processing: vertical filter (d9isp_scaler_v, HEIGHTIN -> HEIGHTOUT), then horizontal (d9isp_scaler_h, WIDTHIN ->
// WIDTHOUT), then RGB -> YUV 4:4:4 when COLORMODE (V) is RGB and COLORMODEOUT (H) is YUV 4:4:4 (CSC 1: the IAS1
// pipeline, whose AMD core has ENABLE_422 / ENABLE_420 off).
// IN422 = 1 (the IAS0 pipeline, AP1302 YUV 4:2:2): the input is YUV 4:2:2, pixel k = {C, Y} in
// TDATA[2*k*BPC +: 2*BPC], Cb on even pixels. The vertical part filters Y and C, d9isp_scaler_up422 makes 4:4:4 of
// it, the horizontal part filters Y, U, V, then YUV -> RGB when COLORMODEOUT is RGB (CSC 2), and d9isp_scaler_fmt
// gives the output format: RGB / 4:4:4 as they are, 4:2:2 (COLORMODEOUT 2) and 4:2:0 (3) as {C, Y} pixels
// (4:2:0: chroma on the even lines, 0 on the odd ones; the output runs one line behind the input), all as AMD's
// VPSS with 4:2:2 in (docs/ISP_SCALER.md).
// OUT422 = 1 (2026-12-19, CSC 1, RGB in: NV12 / NV16 / YUYV / UYVY for the IAS1 and RPi pipelines): d9isp_scaler_fmt
// after the RGB -> YUV conversion too; COLORMODEOUT 1 / 2 / 3 = YUV 4:4:4 / 4:2:2 / 4:2:0 out, all converted.
// CSC_MATRIX (0x00040, own register, 2026-12-19, CSC 1): the RGB -> YUV coefficients, 0 AMD VPSS (analog U / V
// scale, CSC_MATRIX_DEFAULT), 1 BT.601 full range (JFIF), 2 BT.709 full range, 3 BT.601 limited range, 4 BT.709
// limited range (2026-12-20; 5..7 read back 0); taken at the frame start, reset by aresetn_ctrl (the driver writes it
// at every stream start).
//
// Register window (AXI-Lite, 256 KB), as the driver uses it:
//   0x00000 H scaler: AP_CTRL 0x00, GIE 0x04, IER 0x08, ISR 0x0C, HEIGHT 0x10, WIDTHIN 0x18, WIDTHOUT 0x20,
//           COLORMODE 0x28, PIXELRATE 0x30 (= WIDTHIN * 65536 / WIDTHOUT), COLORMODEOUT 0x38,
//           coefficients 0x800: 64 phases x 3 words, word = {tap 2j+1, tap 2j} (signed 16 bits, Q12);
//           phase table 0x4000: accepted and ignored (the core derives the schedule from PIXELRATE)
//   0x10000 reset GPIO (AXI GPIO channel 1): DATA 0x0 [0] video in, [1] IP AXIS (1 = running), TRI 0x4
//   0x20000 V scaler: AP_CTRL 0x00, GIE 0x04, IER 0x08, ISR 0x0C, HEIGHTIN 0x10, WIDTH 0x18, HEIGHTOUT 0x20,
//           LINERATE 0x28 (= HEIGHTIN * 65536 / HEIGHTOUT), COLORMODE 0x30, coefficients 0x800 as the H scaler;
//           own additions (no VPSS registers, the driver does not use them): 0x40 frames dropped (read only, 32 bits),
//           BYPASS 0x78: [0] requested, [8] in effect (read only). Bypassed, both filters take the identity row
//           (tap 2 = 4096) instead of the tables: at 1:1 every pixel passes unchanged, otherwise each output pixel is
//           the input pixel at its position (nearest, rounded down). Colour conversion and output format stay as
//           configured. Taken at each frame start; after configuration BYPASS_DEFAULT (0: filtered, as the driver
//           expects). Like the coefficients, the request survives aresetn_ctrl (pulsed by the driver at stream off).
// AP_CTRL: [0] ap_start, [1] ap_done (clear on read), [2] ap_idle, [7] auto_restart. A frame starts at an SOF beat
// while both cores are started and GPIO [0] is set (before that the SOF beat waits); beats outside a frame are
// dropped. A frame whose SOF cuts the previous frame short while more than WAIT_LINES output lines of that one
// are left is dropped whole (d9isp_scaler_v; counted at 0x20040), so the rest of a cut frame never stalls the
// sensor stream for long. GPIO [1] = 0 holds the stream part in reset (registers and tables kept). aresetn_ctrl
// (the driver's reset-gpios, pulsed at stream off) resets everything but the tables. Coefficient and phase-table
// reads return 0.
// The sizes, rates and colour modes are taken at each frame start; coefficient writes take effect at once.
// The core runs on aclk_axis; aclk_ctrl must be the same clock (it is not used).

module d9isp_scaler #
(
    parameter PPC      = 4,                 // pixels per beat: 1, 2 or 4
    parameter BPC      = 10,                // bits per component
    parameter MAX_COLS = 5120,              // longest input line
    parameter URAM     = 1,                 // line ring in UltraRAM (else block RAM)
    parameter CSC      = 1,                 // colour conversion: 0 none, 1 RGB -> YUV 4:4:4, 2 YUV -> RGB
    parameter IN422    = 0,                 // input YUV 4:2:2 (output RGB / 4:4:4 / 4:2:2 / 4:2:0); PPC 2 or 4
    parameter OUT422   = 0,                 // RGB in (CSC 1): also YUV 4:2:2 / 4:2:0 out (d9isp_scaler_fmt); PPC 2 or 4
    parameter MAX_OUT  = 8192,              // longest 4:2:0 output line (IN422: line buffer)
    parameter WAIT_LINES = 2,               // see d9isp_scaler_v: SOF after a frame cut short, else frame dropped
    parameter BYPASS_DEFAULT = 0,           // 1: filters bypassed out of reset (see BYPASS)
    parameter CSC_MATRIX_DEFAULT = 0,       // CSC_MATRIX (0x00040) out of reset: 0 AMD VPSS, 1 BT.601, 2 BT.709 full
    parameter TDATA_W  = ((3 * PPC * BPC + 7) / 8) * 8,
    parameter S_TDATA_W = TDATA_W,          // input TDATA width (>= the input pixel bits, see the header)
    parameter S_TDEST_W = 1                 // input TDEST width (ignored)
)
(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk_axis CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis:m_axis:s_axi_ctrl, ASSOCIATED_RESET aresetn_ctrl" *)
    input  wire                 aclk_axis,
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk_ctrl CLK" *)
    input  wire                 aclk_ctrl,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn_ctrl RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 aresetn_ctrl,

    input  wire [S_TDATA_W-1:0]   s_axis_tdata,
    input  wire [S_TDATA_W/8-1:0] s_axis_tkeep,
    input  wire [S_TDATA_W/8-1:0] s_axis_tstrb,
    input  wire [0:0]           s_axis_tuser,
    input  wire [0:0]           s_axis_tid,
    input  wire [S_TDEST_W-1:0] s_axis_tdest,
    input  wire                 s_axis_tlast,
    input  wire                 s_axis_tvalid,
    output wire                 s_axis_tready,

    output wire [TDATA_W-1:0]   m_axis_tdata,
    output wire [TDATA_W/8-1:0] m_axis_tkeep,
    output wire [TDATA_W/8-1:0] m_axis_tstrb,
    output wire [0:0]           m_axis_tuser,
    output wire [0:0]           m_axis_tid,
    output wire [0:0]           m_axis_tdest,
    output wire                 m_axis_tlast,
    output wire                 m_axis_tvalid,
    input  wire                 m_axis_tready,

    input  wire [17:0]          s_axi_ctrl_awaddr,
    input  wire                 s_axi_ctrl_awvalid,
    output wire                 s_axi_ctrl_awready,
    input  wire [31:0]          s_axi_ctrl_wdata,
    input  wire [3:0]           s_axi_ctrl_wstrb,
    input  wire                 s_axi_ctrl_wvalid,
    output wire                 s_axi_ctrl_wready,
    output wire [1:0]           s_axi_ctrl_bresp,
    output wire                 s_axi_ctrl_bvalid,
    input  wire                 s_axi_ctrl_bready,
    input  wire [17:0]          s_axi_ctrl_araddr,
    input  wire                 s_axi_ctrl_arvalid,
    output wire                 s_axi_ctrl_arready,
    output wire [31:0]          s_axi_ctrl_rdata,
    output wire [1:0]           s_axi_ctrl_rresp,
    output wire                 s_axi_ctrl_rvalid,
    input  wire                 s_axi_ctrl_rready
);

localparam RW  = PPC * 3 * BPC;             // 3 components per pixel (horizontal part, output)
localparam NCI = IN422 ? 2 : 3;             // components per pixel at the input (vertical part)
localparam RWI = PPC * NCI * BPC;
wire clk = aclk_axis;
generate if (S_TDATA_W < RWI) begin : g_stop
    d9isp_scaler_S_TDATA_W_narrower_than_the_input_pixels u_stop ();
end endgenerate
generate if ((IN422 || OUT422) && (PPC % 2 != 0)) begin : g_stop_ppc
    d9isp_scaler_4_2_x_needs_an_even_PPC u_stop ();
end endgenerate
generate if (OUT422 && CSC != 1) begin : g_stop_csc
    d9isp_scaler_OUT422_needs_CSC_1 u_stop ();
end endgenerate

// aresetn_ctrl comes from a PS GPIO: synchronised here
(* ASYNC_REG = "TRUE" *) reg [1:0] rst_s = 2'b11;
(* max_fanout = 50 *) reg rst = 1'b1;
always @(posedge clk) begin
    rst_s <= {rst_s[0], !aresetn_ctrl};
    rst   <= rst_s[1];
end

// ------------------------------------------------------------------------------------------------ registers
wire        wr_en;
wire [15:0] wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_data;                        // registered read data (rd_mux of rd_idx)
reg  [31:0] rd_mux;

d9isp_axil_regs #(.AW(18)) u_regs (
    .clk(clk), .rstn(!rst),
    .s_axi_awaddr(s_axi_ctrl_awaddr), .s_axi_awvalid(s_axi_ctrl_awvalid), .s_axi_awready(s_axi_ctrl_awready),
    .s_axi_wdata(s_axi_ctrl_wdata), .s_axi_wstrb(s_axi_ctrl_wstrb), .s_axi_wvalid(s_axi_ctrl_wvalid),
    .s_axi_wready(s_axi_ctrl_wready), .s_axi_bresp(s_axi_ctrl_bresp), .s_axi_bvalid(s_axi_ctrl_bvalid),
    .s_axi_bready(s_axi_ctrl_bready), .s_axi_araddr(s_axi_ctrl_araddr), .s_axi_arvalid(s_axi_ctrl_arvalid),
    .s_axi_arready(s_axi_ctrl_arready), .s_axi_rdata(s_axi_ctrl_rdata), .s_axi_rresp(s_axi_ctrl_rresp),
    .s_axi_rvalid(s_axi_ctrl_rvalid), .s_axi_rready(s_axi_ctrl_rready),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb), .rd_idx(rd_idx), .rd_data(rd_data)
);

wire [1:0]  wr_blk = wr_idx[15:14];         // 0 H scaler, 1 GPIO, 2 V scaler
wire [13:0] wr_off = wr_idx[13:0];          // word in the block
wire [1:0]  rd_blk = rd_idx[15:14];
wire [13:0] rd_off = rd_idx[13:0];

reg         h_start, h_done, h_auto, h_gie, v_start, v_done, v_auto, v_gie;
reg  [1:0]  h_ier, h_isr, v_ier, v_isr;
reg  [15:0] h_height, h_win, h_wout, v_hin, v_width, v_hout;
reg  [7:0]  h_cm, h_cmo, v_cm;
// Off 2026-12-20 (limited range sets 3 / 4): reg  [1:0]  h_mat;
reg  [2:0]  h_mat;                          // CSC_MATRIX (0x00040, own register, 2026-12-19)
reg  [31:0] h_rate, v_rate;
reg  [31:0] gpio_d, gpio_t;
reg         frame_on;
reg  [31:0] v_dropped;                      // frames dropped at the input (0x20040)
reg         c_bypass = BYPASS_DEFAULT[0];   // BYPASS (0x20078) requested (not reset: kept over the driver's reset)
reg         act_bypass;                     // in effect (taken at the frame start)
wire        frame_start, frame_end, frame_skip;
// a read: rd_idx is set with ARREADY (A), valid from A+1; rd_data is registered (valid A+2) and taken into
// RDATA at the end of A+2 (d9isp_axil_regs). AP_CTRL's ap_done is cleared at that point too (rd_cap2).
reg         rd_cap, rd_cap2, rd_hap, rd_vap;
always @(posedge clk) begin
    rd_cap  <= !rst && s_axi_ctrl_arvalid && s_axi_ctrl_arready;
    rd_cap2 <= rd_cap;
    rd_hap  <= (rd_idx == 16'h0000);
    rd_vap  <= (rd_idx == 16'h8000);
end

always @(posedge clk) begin
    if (rst) begin
        h_start <= 1'b0; h_done <= 1'b0; h_auto <= 1'b0; h_gie <= 1'b0; h_ier <= 2'd0; h_isr <= 2'd0;
        v_start <= 1'b0; v_done <= 1'b0; v_auto <= 1'b0; v_gie <= 1'b0; v_ier <= 2'd0; v_isr <= 2'd0;
        h_height <= 16'd0; h_win <= 16'd0; h_wout <= 16'd0; h_cm <= 8'd0; h_cmo <= 8'd0; h_rate <= 32'd0;
        h_mat <= CSC_MATRIX_DEFAULT[2:0];
        v_hin <= 16'd0; v_width <= 16'd0; v_hout <= 16'd0; v_cm <= 8'd0; v_rate <= 32'd0;
        gpio_d <= 32'd0; gpio_t <= 32'd0; frame_on <= 1'b0; v_dropped <= 32'd0;
        act_bypass <= c_bypass;
    end else begin
        if (frame_skip) v_dropped <= v_dropped + 32'd1;
        if (rd_cap2 && rd_hap) h_done <= 1'b0;
        if (rd_cap2 && rd_vap) v_done <= 1'b0;
        if (frame_start) begin frame_on <= 1'b1; act_bypass <= c_bypass; end
        if (frame_end) begin
            frame_on <= 1'b0;
            h_done <= 1'b1; v_done <= 1'b1;
            if (!h_auto) h_start <= 1'b0;
            if (!v_auto) v_start <= 1'b0;
            if (h_ier[0]) h_isr[0] <= 1'b1;
            if (v_ier[0]) v_isr[0] <= 1'b1;
        end
        if (wr_en && wr_blk == 2'd0) begin
            case (wr_off)
            14'd0:  begin if (wr_data[0]) h_start <= 1'b1; h_auto <= wr_data[7]; end
            14'd1:  h_gie    <= wr_data[0];
            14'd2:  h_ier    <= wr_data[1:0];
            // toggle on write; a frame end of this clock still sets its bit (R11, review 2026-12-17)
            14'd3:  h_isr    <= (h_isr ^ wr_data[1:0]) | {1'b0, frame_end && h_ier[0]};
            14'd4:  h_height <= wr_data[15:0];
            14'd6:  h_win    <= wr_data[15:0];
            14'd8:  h_wout   <= wr_data[15:0];
            14'd10: h_cm     <= wr_data[7:0];
            14'd12: h_rate   <= wr_data;
            14'd14: h_cmo    <= wr_data[7:0];
            // Off 2026-12-20: 14'd16: h_mat    <= (wr_data[1:0] == 2'd3) ? 2'd0 : wr_data[1:0];
            14'd16: h_mat    <= (wr_data[2:0] > 3'd4) ? 3'd0 : wr_data[2:0];
            default: ;
            endcase
        end
        if (wr_en && wr_blk == 2'd1) begin
            if (wr_off == 14'd0) gpio_d <= wr_data;
            if (wr_off == 14'd1) gpio_t <= wr_data;
        end
        if (wr_en && wr_blk == 2'd2) begin
            case (wr_off)
            14'd0:  begin if (wr_data[0]) v_start <= 1'b1; v_auto <= wr_data[7]; end
            14'd1:  v_gie   <= wr_data[0];
            14'd2:  v_ier   <= wr_data[1:0];
            14'd3:  v_isr   <= (v_isr ^ wr_data[1:0]) | {1'b0, frame_end && v_ier[0]};
            14'd4:  v_hin   <= wr_data[15:0];
            14'd6:  v_width <= wr_data[15:0];
            14'd8:  v_hout  <= wr_data[15:0];
            14'd10: v_rate  <= wr_data;
            14'd12: v_cm    <= wr_data[7:0];
            14'd30: c_bypass <= wr_data[0];
            default: ;
            endcase
        end
    end
end

always @(posedge clk) rd_data <= rd_mux;
always @(*) begin
    rd_mux = 32'd0;
    case (rd_blk)
    2'd0: case (rd_off)
        14'd0:  rd_mux = {24'd0, h_auto, 4'd0, !h_start && !frame_on, h_done, h_start};
        14'd1:  rd_mux = {31'd0, h_gie};
        14'd2:  rd_mux = {30'd0, h_ier};
        14'd3:  rd_mux = {30'd0, h_isr};
        14'd4:  rd_mux = {16'd0, h_height};
        14'd6:  rd_mux = {16'd0, h_win};
        14'd8:  rd_mux = {16'd0, h_wout};
        14'd10: rd_mux = {24'd0, h_cm};
        14'd12: rd_mux = h_rate;
        14'd14: rd_mux = {24'd0, h_cmo};
        14'd16: rd_mux = {29'd0, h_mat};
        default: ;
        endcase
    2'd1: rd_mux = (rd_off == 14'd0) ? gpio_d : (rd_off == 14'd1) ? gpio_t : 32'd0;
    2'd2: case (rd_off)
        14'd0:  rd_mux = {24'd0, v_auto, 4'd0, !v_start && !frame_on, v_done, v_start};
        14'd1:  rd_mux = {31'd0, v_gie};
        14'd2:  rd_mux = {30'd0, v_ier};
        14'd3:  rd_mux = {30'd0, v_isr};
        14'd4:  rd_mux = {16'd0, v_hin};
        14'd6:  rd_mux = {16'd0, v_width};
        14'd8:  rd_mux = {16'd0, v_hout};
        14'd10: rd_mux = v_rate;
        14'd12: rd_mux = {24'd0, v_cm};
        14'd16: rd_mux = v_dropped;
        14'd30: rd_mux = {23'd0, act_bypass, 7'd0, c_bypass};
        default: ;
        endcase
    default: ;
    endcase
end

// coefficient words (0x800 + 4 * (3 * phase + pair)) -> phase, pair; three clocks later; tables are not reset
reg         cw_h, cw_v, cw_h1, cw_v1, cw_h2, cw_v2;
reg  [7:0]  cw_w, cw_w1;
reg  [15:0] cw_m;                           // w * 171: floor(w / 3) = (w * 171) >> 9 for w < 512
reg  [31:0] cw_d, cw_d1, cw_d2;
reg  [5:0]  cw_ph;
reg  [1:0]  cw_pr;
always @(posedge clk) begin
    cw_h  <= !rst && wr_en && wr_blk == 2'd0 && wr_off >= 14'h200 && wr_off < 14'h2C0;
    cw_v  <= !rst && wr_en && wr_blk == 2'd2 && wr_off >= 14'h200 && wr_off < 14'h2C0;
    cw_w  <= wr_off[7:0];                   // 0x200 .. 0x2BF -> 0 .. 191
    cw_d  <= wr_data;
    cw_m  <= cw_w * 8'd171;
    cw_w1 <= cw_w;
    cw_h1 <= cw_h;  cw_v1 <= cw_v;  cw_d1 <= cw_d;
    cw_ph <= cw_m[14:9];
    cw_pr <= cw_w1 - 8'd3 * cw_m[14:9];
    cw_h2 <= cw_h1; cw_v2 <= cw_v1; cw_d2 <= cw_d1;
end

// ------------------------------------------------------------------------------------------------ stream
wire dp_rst = rst || !gpio_d[1];
wire run    = h_start && v_start && gpio_d[0];

wire [RWI+1:0] i_beat;
wire          i_valid, i_take;
d9isp_axis_in #(.W(RWI + 2)) u_in (
    .clk(clk), .rst(dp_rst),
    .s_data({s_axis_tdata[RWI-1:0], s_axis_tuser[0], s_axis_tlast}), .s_valid(s_axis_tvalid),
    .s_ready(s_axis_tready),
    .m_data(i_beat), .m_valid(i_valid), .m_ready(i_take)
);

wire [RWI-1:0] v_data;
wire          v_sof, v_last, v_eol, v_valid, v_take, v_busy;
d9isp_scaler_v #(.PPC(PPC), .BPC(BPC), .NC(NCI), .MAX_COLS(MAX_COLS), .URAM(URAM), .WAIT_LINES(WAIT_LINES)) u_v (
    .clk(clk), .rst(dp_rst),
    .cfg_width(v_width), .cfg_hin(v_hin), .cfg_hout(v_hout), .cfg_rate(v_rate), .cfg_bypass(c_bypass),
    .run(run), .frame_start(frame_start), .frame_skip(frame_skip), .busy(v_busy),
    .cw_en(cw_v2), .cw_phase(cw_ph), .cw_pair(cw_pr), .cw_data(cw_d2),
    .i_data(i_beat[RWI+1:2]), .i_sof(i_beat[1]), .i_eol(i_beat[0]), .i_valid(i_valid), .i_take(i_take),
    .o_data(v_data), .o_sof(v_sof), .o_last(v_last), .o_eol(v_eol), .o_valid(v_valid), .o_ready(v_take)
);

// 4:2:2 in: 4:4:4 for the horizontal part
wire [RW-1:0] u_data;
wire          u_sof, u_last, u_eol, u_valid, u_take;
generate
if (IN422) begin : g_up
    d9isp_scaler_up422 #(.PPC(PPC), .BPC(BPC)) u_up (
        .clk(clk), .rst(dp_rst),
        .i_data(v_data), .i_sof(v_sof), .i_last(v_last), .i_eol(v_eol), .i_valid(v_valid), .i_take(v_take),
        .o_data(u_data), .o_sof(u_sof), .o_last(u_last), .o_eol(u_eol), .o_valid(u_valid), .o_take(u_take)
    );
end else begin : g_noup
    assign u_data = v_data; assign u_sof = v_sof; assign u_last = v_last; assign u_eol = v_eol;
    assign u_valid = v_valid; assign v_take = u_take;
end
endgenerate

wire [TDATA_W-1:0] h_tdata;
wire          h_tuser, h_tlast, h_eof, h_tvalid, h_tready;
// Off 2026-12-19 (OUT422): wire cfg_csc = (CSC == 2) ? (v_cm != 8'd0 && h_cmo == 8'd0) : (v_cm == 8'd0 && h_cmo == 8'd1);
// CSC 1 with OUT422: RGB -> YUV for every YUV output (4:4:4 1, 4:2:2 2, 4:2:0 3), the fmt stage then subsamples
wire          csc1_yuv = OUT422 ? (h_cmo == 8'd1 || h_cmo == 8'd2 || h_cmo == 8'd3) : (h_cmo == 8'd1);
wire          cfg_csc = (CSC == 2) ? (v_cm != 8'd0 && h_cmo == 8'd0) : (v_cm == 8'd0 && csc1_yuv);
d9isp_scaler_h #(.PPC(PPC), .BPC(BPC), .CSC(CSC), .TDATA_W(TDATA_W)) u_h (
    .clk(clk), .rst(dp_rst),
    .cfg_wout(h_wout), .cfg_rate(h_rate), .cfg_csc(cfg_csc), .cfg_mat(h_mat), .cfg_bypass(act_bypass),
    .cw_en(cw_h2), .cw_phase(cw_ph), .cw_pair(cw_pr), .cw_data(cw_d2),
    .i_data(u_data), .i_sof(u_sof), .i_last(u_last), .i_eol(u_eol), .i_valid(u_valid), .i_take(u_take),
    .m_tdata(h_tdata), .m_tuser(h_tuser), .m_tlast(h_tlast), .m_eof(h_eof),
    .m_tvalid(h_tvalid), .m_tready(h_tready)
);

// 4:2:2 in, or RGB in with OUT422: the output format (4:2:2 / 4:2:0 out)
wire m_eof;
generate
// Off 2026-12-19 (OUT422): if (IN422) begin : g_fmt
if (IN422 || OUT422) begin : g_fmt
    d9isp_scaler_fmt #(.PPC(PPC), .BPC(BPC), .MAX_OUT(MAX_OUT), .URAM(URAM), .TDATA_W(TDATA_W)) u_fmt (
        .clk(clk), .rst(dp_rst),
        .cfg_mode((h_cmo == 8'd2) ? 2'd1 : (h_cmo == 8'd3) ? 2'd2 : 2'd0),
        .s_data(h_tdata[RW-1:0]), .s_user(h_tuser), .s_last(h_tlast), .s_eof(h_eof), .s_valid(h_tvalid),
        .s_ready(h_tready),
        .m_tdata(m_axis_tdata), .m_tuser(m_axis_tuser[0]), .m_tlast(m_axis_tlast), .m_eof(m_eof),
        .m_tvalid(m_axis_tvalid), .m_tready(m_axis_tready)
    );
end else begin : g_nofmt
    assign m_axis_tdata = h_tdata; assign m_axis_tuser[0] = h_tuser; assign m_axis_tlast = h_tlast;
    assign m_eof = h_eof; assign m_axis_tvalid = h_tvalid; assign h_tready = m_axis_tready;
end
endgenerate
assign frame_end    = m_axis_tvalid && m_axis_tready && m_eof;
assign m_axis_tkeep = {(TDATA_W/8){1'b1}};
assign m_axis_tstrb = {(TDATA_W/8){1'b1}};
assign m_axis_tid   = 1'b0;
assign m_axis_tdest = 1'b0;

endmodule
