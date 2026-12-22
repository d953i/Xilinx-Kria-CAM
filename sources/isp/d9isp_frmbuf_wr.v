// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Frame buffer writer, register compatible with AMD's Video Frame Buffer Write (v_frmbuf_wr; Linux xilinx_frmbuf DMA
// engine, "xlnx,axi-frmbuf-wr-v2.2"), with v_frmbuf_wr's port names, so it can replace v_frmbuf_wr_0 (IAS1) and
// v_frmbuf_wr_ias0 (IAS0) under their cell names (docs/ISP_FRMBUF.md).
//
// Stream in (AXI4-Stream video, PPC pixels per beat, TUSER[0] SOF, TLAST EOL):
//   RGB / YUV 4:4:4: pixel k = {comp 2, 1, 0} in TDATA[3k*BPC +: 3*BPC] (RGB: G, B, R from the low bits; YUV: Y, U, V)
//   YUV 4:2:2 / 4:2:0: pixel k = {C, Y} in TDATA[2k*BPC +: 2*BPC], Cb on even pixels (4:2:0: chroma on even lines)
// Memory formats (VIDEO_FORMAT, the driver's ids; 8-bit formats keep the upper 8 bits of each component):
//   20 RGB8 (V4L2 RGB24: R G B)   29 BGR8 (BGR24: B G R)   10 RGBX8 (BGRX32 / DRM XBGR8888: R G B 0)
//   27 BGRX8 (XBGR32 / DRM XRGB8888: B G R 0)   15 RGBX10 (XBGR30: R [9:0], G [19:10], B [29:20], HAS_RGBX10)
//   21 YUV8 (VUY24: Y U V)   11 YUVX8 (XVUY32: Y U V 0)   12 YUYV8 (Y0 U Y1 V)   28 UYVY8 (U Y0 V Y1)
//   18 Y_UV8 (NV16: Y plane, U V plane)   19 Y_UV8_420 (NV12: Y plane, U V plane from the even lines)   (HAS_SEMI)
//   42 Y_U_V8 (YUV 4:4:4 planar: Y, U, V planes)   (HAS_PLANAR)
// (Y8 is left out: it needs a mono stream, which no scaler of this design produces.)
// IN422 = 1 (2026-12-22, the IAS0 pipeline without a scaler: the CSI-2 receiver's AP1302 stream goes straight in):
// the stream is YUV 4:2:2 only, TDATA_W = 2 * PPC * BPC bits (rounded up to bytes), and only its four memory formats
// are built: YUYV8, UYVY8, NV16, NV12 (NV12 takes the chroma of the even lines, the odd lines' chroma is dropped).
// Any other VIDEO_FORMAT value is written as YUYV8 (the register reads back what was written). No third plane.
// TDEST_W: the width of the (ignored) TDEST input, 10 for a CSI-2 receiver's stream.
//
// Registers (AXI4-Lite, 7 address bits, v_frmbuf_wr map):
//   0x00 CTRL  [0] ap_start, [1] ap_done (clear on read), [2] ap_idle, [3] ap_ready (clear on read), [5] flush,
//              [6] flush_done, [7] auto_restart
//   0x04 GIE [0]   0x08 IER [1:0] (done, ready)   0x0C ISR [1:0] (toggle on write)   -> interrupt
//   0x10 WIDTH (pixels)   0x18 HEIGHT (lines)   0x20 STRIDE (bytes per line, all planes)   0x28 VIDEO_FORMAT
//   0x30 / 0x34 plane 0 address (low / high)   0x3C / 0x40 plane 1   0x54 / 0x58 plane 2
//   0x48 FID (reads 0)   0x50 FID_MODE (stored)   0x60 FID_OUT (reads 0)
// A frame starts at the first SOF beat after ap_start (beats before are taken and dropped: the writer never stalls
// the stream while idle); the registers are latched there. It ends after HEIGHT lines, or at an SOF that comes early
// (that beat is dropped; a line it cuts is written up to there); lines longer than WIDTH are cut, shorter ones written
// as they are. HEIGHT = 0 writes the first line (or its first beat) only. ap_done (and ISR[0])
// once its last write response is in; ap_start then clears unless auto_restart. flush: the writer drops the stream,
// lets the writes in flight finish, empties its FIFOs and sets flush_done (cleared with flush). Plane addresses and
// STRIDE must be multiples of 16 (DT xlnx,dma-align = <16>).
//
// Overflow and status (own additions, P5 of docs/D9ISP_PLAN.md, 2026-12-20; v_frmbuf_wr reads 0 there):
// when memory does not take the writes, the plane FIFOs fill and the writer holds the stream. A stall longer than
// STALL_MAX clocks inside a frame cuts the frame instead (like an early SOF: the partial line is closed, the rest of
// the frame is taken and dropped, ap_done comes once the writes are out), so the stream upstream keeps flowing and the
// loss is one frame the driver knows about, not lines lost somewhere upstream.
//   0x70 STATUS  sticky, write 1 to clear: [0] overflow cut, [1] write error (BRESP SLVERR / DECERR), [2] short frame
//                (early SOF), [3] long frame (beats after HEIGHT lines before the next SOF), [4] short line (TLAST
//                before WIDTH), [5] long line (cut at WIDTH); write [31]: clear the longest stall
//   0x74 LAST    the frame that ended last (latched with ap_done): [5:0] its flags (bits as STATUS, [3] always 0),
//                [31:16] lines it completed
//   0x78 COUNT   [15:0] frames cut by overflow, [31:16] short frames (saturating; any write clears both)
//   0x7C STALL   [15:0] STALL_MAX (0: never cut, the stall lasts as long as memory does), [31:16] longest stall
//                inside a frame, clocks (read only, saturating)
//
// AXI4 master: 128-bit data, 64-bit address, INCR bursts of up to 16 beats that do not cross 4 KB, up to MAXB bursts
// in flight, write only (AR / R tied off). One clock (ap_clk) for everything, built for 300 MHz.
// Addresses (2026-12-19): ADDR_W bits are used (ZynqMP HP / HPC ports: 49), kept in 16-byte units (bits
// [ADDR_W-1:4]); the plane address registers read back with bits [3:0] and bits from ADDR_W on as 0, and AWADDR has
// them 0. The 64-bit registers and carry chains cost ~0.4k flip-flops per writer and sat on its slowest paths.

module d9isp_frmbuf_wr #
(
    parameter PPC        = 4,               // pixels per beat: 2 or 4
    parameter BPC        = 10,              // bits per component: 8 or 10
    // Off 2026-12-22 (IN422): parameter TDATA_W    = ((3 * PPC * BPC + 7) / 8) * 8,
    parameter IN422      = 0,               // 1: YUV 4:2:2 stream only (YUYV8, UYVY8, NV16, NV12), see the header
    parameter TDATA_W    = (((IN422 ? 2 : 3) * PPC * BPC + 7) / 8) * 8,
    parameter TDEST_W    = 1,               // width of the TDEST input (ignored)
    parameter HAS_RGBX10 = 1,
    parameter HAS_SEMI   = 1,               // NV16 / NV12
    parameter HAS_PLANAR = 1,               // YUV 4:4:4 planar
    parameter FAW        = 9,               // plane FIFO depth 2^FAW words of 16 bytes
    parameter MAXB       = 16,              // bursts in flight
    parameter ADDR_W     = 49,              // address bits used, 33..64 (the rest of the 64-bit AWADDR is 0)
    // STALL_MAX after reset: 8192 clocks = 25 us at 333 MHz, below what the CSI-2 receiver's line buffer (about 3
    // lines of 10.6 us at IAS1 30 fps) absorbs; the driver may set its own
    parameter STALL_MAX_DEFAULT = 8192
)
(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 ap_clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi_CTRL:s_axis_video:m_axi_mm_video, ASSOCIATED_RESET ap_rst_n" *)
    input  wire                 ap_clk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 ap_rst_n RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 ap_rst_n,
    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 interrupt INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 interrupt,

    input  wire [6:0]           s_axi_CTRL_AWADDR,
    input  wire                 s_axi_CTRL_AWVALID,
    output wire                 s_axi_CTRL_AWREADY,
    input  wire [31:0]          s_axi_CTRL_WDATA,
    input  wire [3:0]           s_axi_CTRL_WSTRB,
    input  wire                 s_axi_CTRL_WVALID,
    output wire                 s_axi_CTRL_WREADY,
    output wire [1:0]           s_axi_CTRL_BRESP,
    output wire                 s_axi_CTRL_BVALID,
    input  wire                 s_axi_CTRL_BREADY,
    input  wire [6:0]           s_axi_CTRL_ARADDR,
    input  wire                 s_axi_CTRL_ARVALID,
    output wire                 s_axi_CTRL_ARREADY,
    output wire [31:0]          s_axi_CTRL_RDATA,
    output wire [1:0]           s_axi_CTRL_RRESP,
    output wire                 s_axi_CTRL_RVALID,
    input  wire                 s_axi_CTRL_RREADY,

    input  wire [TDATA_W-1:0]   s_axis_video_TDATA,
    input  wire [TDATA_W/8-1:0] s_axis_video_TKEEP,
    input  wire [TDATA_W/8-1:0] s_axis_video_TSTRB,
    input  wire [0:0]           s_axis_video_TUSER,
    input  wire [0:0]           s_axis_video_TID,
    // Off 2026-12-22 (TDEST_W): input  wire [0:0]           s_axis_video_TDEST,
    input  wire [TDEST_W-1:0]   s_axis_video_TDEST,
    input  wire                 s_axis_video_TLAST,
    input  wire                 s_axis_video_TVALID,
    output wire                 s_axis_video_TREADY,

    output wire [63:0]          m_axi_mm_video_AWADDR,
    output wire [7:0]           m_axi_mm_video_AWLEN,
    output wire [2:0]           m_axi_mm_video_AWSIZE,
    output wire [1:0]           m_axi_mm_video_AWBURST,
    output wire [0:0]           m_axi_mm_video_AWLOCK,
    output wire [3:0]           m_axi_mm_video_AWCACHE,
    output wire [2:0]           m_axi_mm_video_AWPROT,
    output wire [3:0]           m_axi_mm_video_AWQOS,
    output wire [3:0]           m_axi_mm_video_AWREGION,
    output wire                 m_axi_mm_video_AWVALID,
    input  wire                 m_axi_mm_video_AWREADY,
    output wire [127:0]         m_axi_mm_video_WDATA,
    output wire [15:0]          m_axi_mm_video_WSTRB,
    output wire                 m_axi_mm_video_WLAST,
    output wire                 m_axi_mm_video_WVALID,
    input  wire                 m_axi_mm_video_WREADY,
    input  wire [1:0]           m_axi_mm_video_BRESP,
    input  wire                 m_axi_mm_video_BVALID,
    output wire                 m_axi_mm_video_BREADY,
    output wire [63:0]          m_axi_mm_video_ARADDR,
    output wire [7:0]           m_axi_mm_video_ARLEN,
    output wire [2:0]           m_axi_mm_video_ARSIZE,
    output wire [1:0]           m_axi_mm_video_ARBURST,
    output wire [0:0]           m_axi_mm_video_ARLOCK,
    output wire [3:0]           m_axi_mm_video_ARCACHE,
    output wire [2:0]           m_axi_mm_video_ARPROT,
    output wire [3:0]           m_axi_mm_video_ARQOS,
    output wire [3:0]           m_axi_mm_video_ARREGION,
    output wire                 m_axi_mm_video_ARVALID,
    input  wire                 m_axi_mm_video_ARREADY,
    input  wire [127:0]         m_axi_mm_video_RDATA,
    input  wire [1:0]           m_axi_mm_video_RRESP,
    input  wire                 m_axi_mm_video_RLAST,
    input  wire                 m_axi_mm_video_RVALID,
    output wire                 m_axi_mm_video_RREADY
);

// Off 2026-12-22 (IN422): localparam NP  = 1 + ((HAS_SEMI || HAS_PLANAR) ? 1 : 0) + (HAS_PLANAR ? 1 : 0);
localparam PLANAR = (HAS_PLANAR != 0 && IN422 == 0) ? 1 : 0;        // YUV 4:4:4 planar built (not from a 4:2:2 stream)
localparam NP  = 1 + ((HAS_SEMI || PLANAR) ? 1 : 0) + (PLANAR ? 1 : 0);           // planes built
localparam UB  = 8 * PPC;                   // gearbox unit: one byte per pixel of a beat
localparam F_RGB8 = 6'd20, F_BGR8 = 6'd29, F_RGBX8 = 6'd10, F_BGRX8 = 6'd27, F_RGBX10 = 6'd15, F_YUV8 = 6'd21,
           F_YUVX8 = 6'd11, F_YUYV8 = 6'd12, F_UYVY8 = 6'd28, F_NV16 = 6'd18, F_NV12 = 6'd19, F_YUV444P = 6'd42;
integer i, j;
genvar p;

wire clk = ap_clk;
// ap_rst_n comes from a PS GPIO (no clock): two synchroniser flops, then the register that drives the core
(* ASYNC_REG = "TRUE" *) reg [1:0] rst_s = 2'b11;
reg  rst = 1'b1;
always @(posedge clk) begin
    rst_s <= {rst_s[0], !ap_rst_n};
    rst   <= rst_s[1];
end

// ------------------------------------------------------------------------------------------------ registers
wire        wr_en;
wire [4:0]  wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_mux;
d9isp_axil_regs #(.AW(7)) u_regs (
    .clk(clk), .rstn(!rst),
    .s_axi_awaddr(s_axi_CTRL_AWADDR), .s_axi_awvalid(s_axi_CTRL_AWVALID), .s_axi_awready(s_axi_CTRL_AWREADY),
    .s_axi_wdata(s_axi_CTRL_WDATA), .s_axi_wstrb(s_axi_CTRL_WSTRB), .s_axi_wvalid(s_axi_CTRL_WVALID),
    .s_axi_wready(s_axi_CTRL_WREADY), .s_axi_bresp(s_axi_CTRL_BRESP), .s_axi_bvalid(s_axi_CTRL_BVALID),
    .s_axi_bready(s_axi_CTRL_BREADY), .s_axi_araddr(s_axi_CTRL_ARADDR), .s_axi_arvalid(s_axi_CTRL_ARVALID),
    .s_axi_arready(s_axi_CTRL_ARREADY), .s_axi_rdata(s_axi_CTRL_RDATA), .s_axi_rresp(s_axi_CTRL_RRESP),
    .s_axi_rvalid(s_axi_CTRL_RVALID), .s_axi_rready(s_axi_CTRL_RREADY),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb), .rd_idx(rd_idx), .rd_data(rd_mux)
);

reg         r_start, r_done, r_ready, r_flush, r_fdone, r_auto, r_gie;
reg  [1:0]  r_ier, r_isr;
reg  [15:0] r_width, r_height, r_stride;
reg  [5:0]  r_fmt;
// Off 2026-12-19 (ADDR_W): reg  [63:0] r_a0, r_a1, r_a2;
reg  [ADDR_W-1:4] r_a0, r_a1, r_a2;            // plane addresses in 16-byte units
wire [63:0] r_a0x = {r_a0, 4'd0};               // as bytes, zero extended to 64 bits
wire [63:0] r_a1x = {r_a1, 4'd0};
wire [63:0] r_a2x = {r_a2, 4'd0};
// a write of the low / high word
wire [63:0] r_a0l = {r_a0x[63:32], wr_data}, r_a0h = {wr_data, r_a0x[31:0]};
wire [63:0] r_a1l = {r_a1x[63:32], wr_data}, r_a1h = {wr_data, r_a1x[31:0]};
wire [63:0] r_a2l = {r_a2x[63:32], wr_data}, r_a2h = {wr_data, r_a2x[31:0]};
reg  [1:0]  r_fidm;
wire        fst_idle;                       // no frame in progress
wire        ev_start, ev_done;              // a frame started (registers latched) / finished
wire        flush_ok;                       // the flush has drained everything
reg  [5:0]  st_flags;                       // STATUS (P5)
reg  [5:0]  fl_last;                        // LAST
reg  [15:0] ln_last;
reg  [15:0] n_ovf, n_short;                 // COUNT
reg  [15:0] c_smax;                         // STALL_MAX
reg  [15:0] stall_c, stall_hi;              // stall clocks now, longest
reg  [5:0]  fl_cur;                         // flags of the frame in progress
reg         ovf_go;                         // the stall reached STALL_MAX: cut the frame
reg         f_norm;                         // the last frame ended after HEIGHT lines; no SOF since
reg         rd_ctrl, rd_ctrl2;              // CTRL read: clear done / ready when RDATA is taken
always @(posedge clk) begin
    rd_ctrl  <= !rst && s_axi_CTRL_ARVALID && s_axi_CTRL_ARREADY && s_axi_CTRL_ARADDR[6:2] == 5'd0;
    rd_ctrl2 <= rd_ctrl;
end
always @(posedge clk) begin
    if (rst) begin
        r_start <= 1'b0; r_done <= 1'b0; r_ready <= 1'b0; r_flush <= 1'b0; r_fdone <= 1'b0; r_auto <= 1'b0;
        r_gie <= 1'b0; r_ier <= 2'd0; r_isr <= 2'd0; r_width <= 16'd0; r_height <= 16'd0; r_stride <= 16'd0;
        r_fmt <= 6'd0; r_a0 <= {(ADDR_W-4){1'b0}}; r_a1 <= {(ADDR_W-4){1'b0}}; r_a2 <= {(ADDR_W-4){1'b0}};
        r_fidm <= 2'd0;
    end else begin
        if (rd_ctrl2) begin r_done <= 1'b0; r_ready <= 1'b0; end
        if (ev_start) begin
            r_ready <= 1'b1;
            if (r_ier[1]) r_isr[1] <= 1'b1;
        end
        if (ev_done) begin
            r_done <= 1'b1;
            if (!r_auto) r_start <= 1'b0;
            if (r_ier[0]) r_isr[0] <= 1'b1;
        end
        if (r_flush && flush_ok) r_fdone <= 1'b1;
        if (!r_flush) r_fdone <= 1'b0;
        if (wr_en) begin
            case (wr_idx)
            5'd0:  begin r_start <= wr_data[0] | (r_start & !ev_done); r_flush <= wr_data[5]; r_auto <= wr_data[7]; end
            5'd1:  r_gie    <= wr_data[0];
            5'd2:  r_ier    <= wr_data[1:0];
            // toggle on write; an event of this clock still sets its bit (the IRQ handler's write-back of DONE
            // landing with the next SOF lost READY, review 2026-12-17)
            5'd3:  r_isr    <= (r_isr ^ wr_data[1:0]) | {ev_start && r_ier[1], ev_done && r_ier[0]};
            5'd4:  r_width  <= wr_data[15:0];
            5'd6:  r_height <= wr_data[15:0];
            5'd8:  r_stride <= wr_data[15:0];
            5'd10: r_fmt    <= wr_data[5:0];
            // Off 2026-12-19 (ADDR_W): r_aN[31:0] <= wr_data; r_aN[63:32] <= wr_data;
            5'd12: r_a0     <= r_a0l[ADDR_W-1:4];
            5'd13: r_a0     <= r_a0h[ADDR_W-1:4];
            5'd15: r_a1     <= r_a1l[ADDR_W-1:4];
            5'd16: r_a1     <= r_a1h[ADDR_W-1:4];
            5'd20: r_fidm   <= wr_data[1:0];
            5'd21: r_a2     <= r_a2l[ADDR_W-1:4];
            5'd22: r_a2     <= r_a2h[ADDR_W-1:4];
            default: ;
            endcase
        end
    end
end
always @(*) begin
    case (rd_idx)
    5'd0:  rd_mux = {24'd0, r_auto, r_fdone, r_flush, 1'b0, r_ready, fst_idle, r_done, r_start};
    5'd1:  rd_mux = {31'd0, r_gie};
    5'd2:  rd_mux = {30'd0, r_ier};
    5'd3:  rd_mux = {30'd0, r_isr};
    5'd4:  rd_mux = {16'd0, r_width};
    5'd6:  rd_mux = {16'd0, r_height};
    5'd8:  rd_mux = {16'd0, r_stride};
    5'd10: rd_mux = {26'd0, r_fmt};
    5'd12: rd_mux = r_a0x[31:0];
    5'd13: rd_mux = r_a0x[63:32];
    5'd15: rd_mux = r_a1x[31:0];
    5'd16: rd_mux = r_a1x[63:32];
    5'd20: rd_mux = {30'd0, r_fidm};
    5'd21: rd_mux = r_a2x[31:0];
    5'd22: rd_mux = r_a2x[63:32];
    5'd28: rd_mux = {26'd0, st_flags};
    5'd29: rd_mux = {ln_last, 10'd0, fl_last};
    5'd30: rd_mux = {n_short, n_ovf};
    5'd31: rd_mux = {stall_hi, c_smax};
    default: rd_mux = 32'd0;
    endcase
end
assign interrupt = r_gie && |(r_isr & r_ier);

// ------------------------------------------------------------------------------------------------ frame control
localparam F_IDLE = 2'd0, F_WAIT = 2'd1, F_RUN = 2'd2, F_DRAIN = 2'd3;
reg  [1:0]  fst;
reg  [15:0] f_w, f_h, f_stride, f_nb;       // latched per frame; f_nb = beats per line
reg  [5:0]  f_fmt;
reg  [15:0] ly;                             // line
reg  [15:0] lx;                             // beat in the line
reg         l_skip;                         // the line is complete: drop beats up to its TLAST
reg  [2:0]  f_k0;                           // plane 0 units per beat (bytes per pixel)
reg         f_p1, f_p2, f_420, f_l2;        // planes 1 / 2 used, plane 1 on even lines only, 2-component input
reg  [17:0] f_lb0, f_lb1;                   // bytes per line of plane 0 / planes 1, 2
reg         gap;                            // the clock after a line's last beat: no beat (a gearbox may flush)
wire        room;                           // all planes can take a beat
wire        tv = s_axis_video_TVALID;
wire        tu = s_axis_video_TUSER[0];
wire        tl = s_axis_video_TLAST;
// Off 2026-12-20 (P5): wire acc_run = (fst == F_RUN) && room && !gap && !r_flush;
wire        acc_run = (fst == F_RUN) && room && !gap && !r_flush && !ovf_go;   // (no beat in the clock of a cut)
wire        sof_mid = tu && (ly != 16'd0 || lx != 16'd0);           // an SOF inside the frame
wire        wt       = (fst == F_WAIT) || (fst == F_IDLE && r_start && !r_flush);   // waiting for an SOF
wire        acc_wait = wt && room && !r_flush;                     // (an SOF beat is taken only while it may start)
assign s_axis_video_TREADY = (fst == F_IDLE && !wt) || (fst == F_DRAIN) || r_flush ||
                             (wt && (acc_wait || !tu)) || (acc_run && !sof_mid);
wire        take    = tv && s_axis_video_TREADY;
wire        early   = (fst == F_RUN) && !r_flush && tv && sof_mid;  // the frame cut short: end it (beat dropped later)
wire        sof_ok  = wt && tv && tu && acc_wait && r_start;
wire        b_use   = take && acc_run && !l_skip;                   // a beat of the frame (F_RUN)
wire        b_eol   = tl || (lx + 16'd1 == f_nb);                   // its line ends with it
wire [15:0] f_nb_n  = (r_width + PPC - 1) / PPC;
wire        b_last0 = tl || (f_nb_n == 16'd1);                       // the frame's first beat ends its line
assign fst_idle = (fst == F_IDLE) && !r_start;
assign ev_start = sof_ok;
wire        drained;
assign ev_done  = (fst == F_DRAIN) && drained && !r_flush;
// the frame ends inside a line (an early SOF, or HEIGHT reached at line 0 with HEIGHT = 0): that line gets an end of
// line without data (a beat of zero units), so the planes write its partial word and finish it; without it the units
// stayed in the gearbox, the planes never went idle and ev_done never came: every later frame was dropped (R12,
// review 2026-12-17)
// ovf: the stall reached STALL_MAX, the frame is cut like at an early SOF (P5)
wire        ovf     = ovf_go && (fst == F_RUN) && !r_flush;
// Off 2026-12-20 (P5): wire f_end = (fst == F_RUN) && !r_flush && (early || (ly >= f_h && !l_skip));
wire        f_end   = (fst == F_RUN) && !r_flush && (early || ovf || (ly >= f_h && !l_skip));
wire        close   = f_end && (lx != 16'd0) && !l_skip;

// per-format layout (from the register value at the frame start)
function [2:0] k0_of;  input [5:0] f;
    case (f)
    F_RGB8, F_BGR8, F_YUV8: k0_of = 3'd3;
    F_YUYV8, F_UYVY8:       k0_of = 3'd2;
    F_NV16, F_NV12, F_YUV444P: k0_of = 3'd1;
    default:                k0_of = 3'd4;           // RGBX8, BGRX8, RGBX10, YUVX8
    endcase
endfunction
// Off 2026-12-22 (IN422): wire [5:0]  nf = r_fmt;
// Off 2026-12-22 (IN422): wire        n_p1  = (HAS_SEMI && (nf == F_NV16 || nf == F_NV12)) || (HAS_PLANAR && nf == F_YUV444P);
// Off 2026-12-22 (IN422): wire        n_p2  = HAS_PLANAR && nf == F_YUV444P;
// the format in use: IN422 knows its four, anything else is YUYV8
wire        r_422 = (r_fmt == F_YUYV8 || r_fmt == F_UYVY8 || r_fmt == F_NV16 || r_fmt == F_NV12);
wire [5:0]  nf    = (IN422 && !r_422) ? F_YUYV8 : r_fmt;
wire        n_p1  = (HAS_SEMI && (nf == F_NV16 || nf == F_NV12)) || (PLANAR && nf == F_YUV444P);
wire        n_p2  = PLANAR && nf == F_YUV444P;
wire        n_l2  = (nf == F_YUYV8 || nf == F_UYVY8 || nf == F_NV16 || nf == F_NV12);
reg  [17:0] lb0_m;                          // width * bytes per pixel, computed ahead
// Off 2026-12-22 (IN422): always @(posedge clk) lb0_m <= r_width * k0_of(r_fmt);
always @(posedge clk) lb0_m <= r_width * k0_of(nf);

always @(posedge clk) begin
    if (rst) begin
        fst <= F_IDLE; ly <= 16'd0; lx <= 16'd0; l_skip <= 1'b0; gap <= 1'b0;
    end else begin
        gap <= 1'b0;
        case (fst)
        F_IDLE, F_WAIT: begin
            if (fst == F_WAIT && (!r_start || r_flush)) fst <= F_IDLE;
            else if (!sof_ok && fst == F_IDLE && r_start && !r_flush) fst <= F_WAIT;
            else if (sof_ok) begin                          // the SOF beat is the frame's line 0, beat 0
                // Off 2026-12-22 (IN422: nf): f_w <= r_width; f_h <= r_height; f_stride <= r_stride; f_fmt <= r_fmt; f_nb <= f_nb_n;
                // Off 2026-12-22 (IN422: nf): f_k0 <= k0_of(r_fmt); f_p1 <= n_p1; f_p2 <= n_p2; f_420 <= (r_fmt == F_NV12); f_l2 <= n_l2;
                f_w <= r_width; f_h <= r_height; f_stride <= r_stride; f_fmt <= nf; f_nb <= f_nb_n;
                f_k0 <= k0_of(nf); f_p1 <= n_p1; f_p2 <= n_p2; f_420 <= (nf == F_NV12); f_l2 <= n_l2;
                f_lb0 <= lb0_m; f_lb1 <= {2'b00, r_width};
                if (b_last0) begin
                    ly <= 16'd1; lx <= 16'd0; l_skip <= !tl; gap <= 1'b1;
                    fst <= (r_height == 16'd1 && tl) ? F_DRAIN : F_RUN;
                end else begin
                    ly <= 16'd0; lx <= 16'd1; l_skip <= 1'b0;
                    fst <= F_RUN;
                end
            end
        end
        F_RUN: begin
            // Off 2026-12-20 (P5): if (r_flush || early) begin
            if (r_flush || early || ovf) begin
                fst <= F_DRAIN;                             // flush, or the frame was cut short (SOF, overflow)
            end else if (ly >= f_h && !l_skip) begin        // (>=: HEIGHT = 0 ends after the first beat or line)
                fst <= F_DRAIN;
            end else if (take && acc_run) begin
                if (l_skip) begin                           // the line reached WIDTH: wait for its TLAST
                    if (tl) begin
                        l_skip <= 1'b0;
                        if (ly == f_h) fst <= F_DRAIN;
                    end
                end else if (b_eol) begin
                    lx <= 16'd0; ly <= ly + 16'd1; gap <= 1'b1;
                    l_skip <= !tl;
                    if (ly + 16'd1 == f_h && tl) fst <= F_DRAIN;
                end else begin
                    lx <= lx + 16'd1;
                end
            end
        end
        F_DRAIN: begin
            if (ev_done) fst <= (r_auto && r_start) ? F_WAIT : F_IDLE;
            else if (r_flush && flush_ok) fst <= F_IDLE;
        end
        endcase
    end
end
wire        b_in   = b_use || sof_ok;
wire        b_last = sof_ok ? b_last0 : b_eol;
wire [15:0] b_line = sof_ok ? 16'd0 : ly;

// ------------------------------------------------------------------------------------------------ overflow, status (P5)
// stall: a beat waits in a frame because the planes have no room (memory is slow); counted per stall
wire        stall_now = (fst == F_RUN) && tv && !room && !r_flush;
// the frame ends after HEIGHT lines (the F_RUN branches that go to F_DRAIN without a cut, and a 1-line frame)
wire        h_end  = ((fst == F_RUN) && !r_flush && !early && !ovf &&
                      ((ly >= f_h && !l_skip) ||
                       (take && acc_run && l_skip && tl && ly == f_h) ||
                       (take && acc_run && !l_skip && b_eol && tl && ly + 16'd1 == f_h))) ||
                     (sof_ok && b_last0 && tl && r_height == 16'd1);
wire        ev_bresp = m_axi_mm_video_BVALID && m_axi_mm_video_BRESP[1];   // SLVERR / DECERR (BREADY is 1)
wire        ev_long  = take && !tu && f_norm && (fst != F_RUN) && !r_flush;
wire        ev_sline = (b_use && tl && (lx + 16'd1 != f_nb)) || (sof_ok && tl && (f_nb_n != 16'd1));
wire        ev_lline = (b_use && b_eol && !tl) || (sof_ok && b_last0 && !tl);
wire [5:0]  fl_ev    = {ev_lline, ev_sline, 1'b0, early, ev_bresp, ovf};
always @(posedge clk) begin
    if (rst) begin
        st_flags <= 6'd0; fl_last <= 6'd0; ln_last <= 16'd0; n_ovf <= 16'd0; n_short <= 16'd0;
        c_smax <= STALL_MAX_DEFAULT; stall_c <= 16'd0; stall_hi <= 16'd0; fl_cur <= 6'd0; ovf_go <= 1'b0;
        f_norm <= 1'b0;
    end else begin
        stall_c <= stall_now ? ((&stall_c) ? stall_c : stall_c + 16'd1) : 16'd0;
        if (stall_c > stall_hi) stall_hi <= stall_c;
        ovf_go  <= stall_now && (c_smax != 16'd0) && (stall_c >= c_smax);
        fl_cur  <= (sof_ok ? 6'd0 : fl_cur) | fl_ev;      // (a frame's B responses all come before its ap_done)
        if (ev_done) begin fl_last <= fl_cur | fl_ev; ln_last <= ly; end
        if (ovf   && !(&n_ovf))   n_ovf   <= n_ovf + 16'd1;
        if (early && !(&n_short)) n_short <= n_short + 16'd1;
        if (h_end) f_norm <= 1'b1;
        else if ((take && tu) || r_flush) f_norm <= 1'b0;
        st_flags <= (wr_en && wr_idx == 5'd28) ? (st_flags & ~wr_data[5:0]) | fl_ev | {2'b00, ev_long, 3'b000}
                                               : st_flags | fl_ev | {2'b00, ev_long, 3'b000};
        if (wr_en && wr_idx == 5'd28 && wr_data[31]) stall_hi <= 16'd0;
        if (wr_en && wr_idx == 5'd30) begin n_ovf <= 16'd0; n_short <= 16'd0; end
        if (wr_en && wr_idx == 5'd31) c_smax <= wr_data[15:0];
    end
end
// ------------------------------------------------------------------------------------------------ formatter
// stage 1: the beat registered; stage 2: plane bytes (registered) -> gearboxes
reg              s1_v, s1_eol, s1_even;
reg [TDATA_W-1:0] s1_d;
reg [5:0]        s1_fmt;
reg [2:0]        s1_k0;
reg              s1_p1, s1_p2, s1_l2, s1_420;
reg              s1_z;                      // the line's closing beat: no units, end of line (R12)
always @(posedge clk) begin
    s1_v    <= !rst && (b_in || close) && !r_flush;
    s1_z    <= close;
    s1_d    <= s_axis_video_TDATA;
    s1_eol  <= b_last || close;
    s1_even <= !b_line[0];
    // Off 2026-12-22 (IN422: nf): s1_fmt  <= sof_ok ? r_fmt : f_fmt;
    // Off 2026-12-22 (IN422: nf): s1_k0   <= close ? 3'd0 : sof_ok ? k0_of(r_fmt) : f_k0;
    s1_fmt  <= sof_ok ? nf : f_fmt;
    s1_k0   <= close ? 3'd0 : sof_ok ? k0_of(nf) : f_k0;
    s1_p1   <= sof_ok ? n_p1 : f_p1;
    s1_p2   <= sof_ok ? n_p2 : f_p2;
    s1_l2   <= sof_ok ? n_l2 : f_l2;
    // Off 2026-12-22 (IN422: nf): s1_420  <= sof_ok ? (r_fmt == F_NV12) : f_420;
    s1_420  <= sof_ok ? (nf == F_NV12) : f_420;
end

reg [32*PPC-1:0] q0;                        // plane 0: 4 bytes per pixel, packed by k0 below
reg [8*PPC-1:0]  q1, q2;                    // planes 1, 2: 1 byte per pixel
reg [31:0]       px4 [0:PPC-1];             // pixel k's 4 bytes (byte 0 low)
reg [9:0]        c0, c1, c2, cy, cc;
// 2026-12-22 (IN422): the beat at the 3-component width (a narrower 4:2:2 bus is zero extended, wider ones cut)
wire [3*PPC*BPC-1:0] s1_x = s1_d;
always @(*) begin
    for (i = 0; i < PPC; i = i + 1) begin
        // Off 2026-12-22 (IN422): c0 = s1_d[(3*i)*BPC +: BPC];   c1 = s1_d[(3*i+1)*BPC +: BPC];   c2 = s1_d[(3*i+2)*BPC +: BPC];
        // Off 2026-12-22 (IN422): cy = s1_d[(2*i)*BPC +: BPC];   cc = s1_d[(2*i+1)*BPC +: BPC];
        c0 = s1_x[(3*i)*BPC +: BPC];   c1 = s1_x[(3*i+1)*BPC +: BPC];   c2 = s1_x[(3*i+2)*BPC +: BPC];
        cy = s1_x[(2*i)*BPC +: BPC];   cc = s1_x[(2*i+1)*BPC +: BPC];
        if (BPC == 8) begin c0 = c0 << 2; c1 = c1 << 2; c2 = c2 << 2; cy = cy << 2; cc = cc << 2; end
        // 8-bit: [9:2] of the 10-bit view
        if (IN422) begin                    // s1_fmt is one of four
            case (s1_fmt)
            F_UYVY8:  px4[i] = {16'd0, cy[9:2], cc[9:2]};                   // C Y
            F_NV16, F_NV12: px4[i] = {24'd0, cy[9:2]};                     // Y
            default:  px4[i] = {16'd0, cc[9:2], cy[9:2]};                   // YUYV8: Y C
            endcase
        end else
        case (s1_fmt)
        F_RGB8:   px4[i] = {8'd0, c1[9:2], c0[9:2], c2[9:2]};               // R G B
        F_BGR8:   px4[i] = {8'd0, c2[9:2], c0[9:2], c1[9:2]};               // B G R
        F_BGRX8:  px4[i] = {8'd0, c2[9:2], c0[9:2], c1[9:2]};               // B G R 0
        F_RGBX10: px4[i] = HAS_RGBX10 ? {2'b00, c1, c0, c2} : {8'd0, c1[9:2], c0[9:2], c2[9:2]};
        F_YUV8, F_YUVX8, F_YUV444P:
                  px4[i] = {8'd0, c2[9:2], c1[9:2], c0[9:2]};               // Y U V (0)
        F_YUYV8:  px4[i] = {16'd0, cc[9:2], cy[9:2]};                       // Y C
        F_UYVY8:  px4[i] = {16'd0, cy[9:2], cc[9:2]};                       // C Y
        F_NV16, F_NV12: px4[i] = {24'd0, cy[9:2]};                         // Y
        default:  px4[i] = {8'd0, c1[9:2], c0[9:2], c2[9:2]};               // RGBX8: R G B 0
        endcase
        // Off 2026-12-22 (IN422): q1[8*i +: 8] = (s1_fmt == F_YUV444P) ? c1[9:2] : cc[9:2];
        // Off 2026-12-22 (IN422): q2[8*i +: 8] = c2[9:2];
        q1[8*i +: 8] = (!IN422 && s1_fmt == F_YUV444P) ? c1[9:2] : cc[9:2]; // U, or the 4:2:2 chroma
        q2[8*i +: 8] = IN422 ? 8'd0 : c2[9:2];                              // V
    end
    q0 = {(32*PPC){1'b0}};
    for (i = 0; i < PPC; i = i + 1)
        for (j = 0; j < 4; j = j + 1)
            if (j < s1_k0) q0[8*(s1_k0*i + j) +: 8] = px4[i][8*j +: 8];
end

reg              s2_v, s2_eol, s2_v1, s2_v2;
reg [32*PPC-1:0] s2_q0;
reg [8*PPC-1:0]  s2_q1, s2_q2;
reg [2:0]        s2_k0;
reg              s2_z;
always @(posedge clk) begin
    s2_z   <= s1_z;
    s2_v   <= !rst && s1_v && !r_flush;
    s2_v1  <= !rst && s1_v && !r_flush && s1_p1 && (!s1_420 || s1_even);
    s2_v2  <= !rst && s1_v && !r_flush && s1_p2;
    s2_eol <= s1_eol;
    s2_q0  <= q0;  s2_q1 <= q1;  s2_q2 <= q2;
    s2_k0  <= s1_k0;
end

// ------------------------------------------------------------------------------------------------ planes
// gearbox -> FIFO {strobes, word} + line-length FIFO -> burst scheduler
wire [NP-1:0]   g_busy_p, room_p, p_idle;
wire [NP-1:0]   bq_rdy;                     // a burst can be issued
wire [ADDR_W-1:4] bq_addr [0:NP-1];          // 16-byte units (was [63:0] before 2026-12-19)
wire [4:0]      bq_len  [0:NP-1];
wire [NP-1:0]   bq_take;
wire [NP-1:0]   wf_v;
wire [143:0]    wf_d [0:NP-1];
wire [NP-1:0]   wf_pop;
reg  [ADDR_W-1:4] f_a [0:2];                 // 16-byte units (was [63:0] before 2026-12-19)
reg             f_ld;                       // plane state loaded at the frame start
always @(posedge clk) begin
    f_ld <= sof_ok;
    if (sof_ok) begin f_a[0] <= r_a0; f_a[1] <= r_a1; f_a[2] <= r_a2; end
end
generate
for (p = 0; p < NP; p = p + 1) begin : g_pl
    wire        in_v  = (p == 0) ? s2_v : (p == 1) ? s2_v1 : s2_v2;
    wire [2:0]  in_k  = (p == 0) ? s2_k0 : s2_z ? 3'd0 : 3'd1;
    wire [32*PPC-1:0] in_d = (p == 0) ? s2_q0 : (p == 1) ? {{(24*PPC){1'b0}}, s2_q1} : {{(24*PPC){1'b0}}, s2_q2};
    d9isp_fb_plane #(.PPC(PPC), .FAW(FAW), .ADDR_W(ADDR_W)) u_pl (
        .clk(clk), .rst(rst || (r_flush && flush_ok)), .flush(r_flush),
        .ld(f_ld), .ld_addr(f_a[p]), .ld_lb((p == 0) ? f_lb0 : f_lb1), .stride(f_stride),
        .in_v(in_v), .in_k(in_k), .in_d(in_d), .in_eol(s2_eol),
        .busy(g_busy_p[p]), .room(room_p[p]), .idle(p_idle[p]),
        .bq_rdy(bq_rdy[p]), .bq_addr(bq_addr[p]), .bq_len(bq_len[p]), .bq_take(bq_take[p]),
        .wf_v(wf_v[p]), .wf_d(wf_d[p]), .wf_pop(wf_pop[p])
    );
end
endgenerate
assign room   = &room_p;

// ------------------------------------------------------------------------------------------------ AXI write
// AW: round robin over the planes with a burst ready; W: bursts in AW order from a queue of (plane, length).
localparam QAW = 5;
reg          awv;
reg  [ADDR_W-1:4] awa;                         // 16-byte units (was [63:0] before 2026-12-19)
wire [63:0]  awa_x = {awa, 4'd0};              // AWADDR, zero extended
reg  [3:0]   awl;
reg  [1:0]   rr;                            // next plane to look at
reg  [5:0]   ob;                            // bursts in flight (AW sent, B not yet)
reg  [1:0]   wq_p [0:(1 << QAW) - 1];
reg  [4:0]   wq_l [0:(1 << QAW) - 1];
reg  [QAW:0] wq_w, wq_r;
reg          wact;                          // a burst on W
reg  [1:0]   wpl;
reg  [4:0]   wleft;
reg          aw_hold;                       // one clock between issues (the plane's state settles)
wire         aw_hs = awv && m_axi_mm_video_AWREADY;
wire         w_hs  = m_axi_mm_video_WVALID && m_axi_mm_video_WREADY;
wire         b_hs  = m_axi_mm_video_BVALID;
reg  [1:0]   pick;
reg          pick_v;
always @(*) begin
    pick = 2'd0; pick_v = 1'b0;
    for (i = 2; i >= 0; i = i - 1)
        if (((rr + i) % 3) < NP && bq_rdy[(rr + i) % 3]) begin pick = (rr + i) % 3; pick_v = 1'b1; end
end
wire [QAW:0] wq_n = wq_w - wq_r;             // (sized: the pointers wrap)
// not during a flush: a burst issued in the clock the flush resets the planes would have no data (its AW stayed in
// the interconnect and every later burst took the next one's data; R13, review 2026-12-17). The bursts issued before
// the flush still write their data.
wire issue = !awv && !aw_hold && pick_v && (ob < MAXB) && (wq_n < (1 << QAW)) && !r_flush;
generate
for (p = 0; p < NP; p = p + 1) begin : g_bt
    assign bq_take[p] = issue && pick == p;
end
endgenerate
always @(posedge clk) begin
    if (rst) begin
        awv <= 1'b0; rr <= 2'd0; ob <= 6'd0; wq_w <= {(QAW+1){1'b0}}; wq_r <= {(QAW+1){1'b0}};
        wact <= 1'b0; aw_hold <= 1'b0;
    end else begin
        aw_hold <= issue;
        if (issue) begin
            awv <= 1'b1; awa <= bq_addr[pick]; awl <= bq_len[pick] - 5'd1;
            rr <= (pick == NP - 1) ? 2'd0 : pick + 2'd1;
            wq_p[wq_w[QAW-1:0]] <= pick; wq_l[wq_w[QAW-1:0]] <= bq_len[pick];
            wq_w <= wq_w + 1'b1;
        end else if (aw_hs) begin
            awv <= 1'b0;
        end
        case ({aw_hs, b_hs})
        2'b10: ob <= ob + 6'd1;
        2'b01: ob <= ob - 6'd1;
        default: ;
        endcase
        if (!wact) begin
            if (wq_w != wq_r) begin
                wact <= 1'b1; wpl <= wq_p[wq_r[QAW-1:0]]; wleft <= wq_l[wq_r[QAW-1:0]];
                wq_r <= wq_r + 1'b1;
            end
        end else if (w_hs) begin
            wleft <= wleft - 5'd1;
            if (wleft == 5'd1) wact <= 1'b0;
        end
    end
end
generate
for (p = 0; p < NP; p = p + 1) begin : g_wp
    assign wf_pop[p] = w_hs && wpl == p;
end
endgenerate
wire [143:0] wd_sel = (wpl == 2'd0 || NP == 1) ? wf_d[0] : (wpl == 2'd1 || NP == 2) ? wf_d[(NP > 1) ? 1 : 0] : wf_d[NP-1];
wire         wv_sel = (wpl == 2'd0 || NP == 1) ? wf_v[0] : (wpl == 2'd1 || NP == 2) ? wf_v[(NP > 1) ? 1 : 0] : wf_v[NP-1];

assign m_axi_mm_video_AWADDR   = awa_x;
assign m_axi_mm_video_AWLEN    = {4'd0, awl};
assign m_axi_mm_video_AWSIZE   = 3'd4;      // 16 bytes
assign m_axi_mm_video_AWBURST  = 2'b01;     // INCR
assign m_axi_mm_video_AWLOCK   = 1'b0;
assign m_axi_mm_video_AWCACHE  = 4'b0011;
assign m_axi_mm_video_AWPROT   = 3'b000;
assign m_axi_mm_video_AWQOS    = 4'd0;
assign m_axi_mm_video_AWREGION = 4'd0;
assign m_axi_mm_video_AWVALID  = awv;
assign m_axi_mm_video_WDATA    = wd_sel[127:0];
assign m_axi_mm_video_WSTRB    = wd_sel[143:128];
assign m_axi_mm_video_WLAST    = (wleft == 5'd1);
assign m_axi_mm_video_WVALID   = wact && wv_sel;
assign m_axi_mm_video_BREADY   = 1'b1;
assign m_axi_mm_video_ARADDR   = 64'd0;
assign m_axi_mm_video_ARLEN    = 8'd0;
assign m_axi_mm_video_ARSIZE   = 3'd4;
assign m_axi_mm_video_ARBURST  = 2'b01;
assign m_axi_mm_video_ARLOCK   = 1'b0;
assign m_axi_mm_video_ARCACHE  = 4'b0011;
assign m_axi_mm_video_ARPROT   = 3'b000;
assign m_axi_mm_video_ARQOS    = 4'd0;
assign m_axi_mm_video_ARREGION = 4'd0;
assign m_axi_mm_video_ARVALID  = 1'b0;
assign m_axi_mm_video_RREADY   = 1'b1;

// everything written: no burst queued, on W or in flight (flush_ok: a flush may then reset the planes); for the end of
// a frame also the stream part idle and all planes empty
reg drained_r, aw_quiet;
always @(posedge clk) begin
    aw_quiet  <= !rst && !awv && !aw_hold && (wq_w == wq_r) && !wact && (ob == 6'd0);
    // !b_in: the frame's last beat, taken this clock, is in s1 only next clock (without it ap_done could fire with
    // that beat still in the pipe when the line before it had drained, review 2026-12-17)
    drained_r <= !rst && !awv && !aw_hold && (wq_w == wq_r) && !wact && (ob == 6'd0) && !b_in && !close && !s1_v &&
                 !s2_v && (&p_idle);
end
assign drained  = drained_r;
// && !awv: aw_quiet is a clock old; a burst issued in the clock the flush was written (issue saw r_flush still 0) is
// in awv now and must finish first (R13)
assign flush_ok = aw_quiet && !awv;

endmodule


// One memory plane of d9isp_frmbuf_wr: a gearbox packs units of PPC bytes (k per beat, k <= 4) into 16-byte words
// with byte strobes (bytes past the line's length are not written; a line's last word may be partial), a FIFO
// holds {strobes, word}, a small FIFO the word count of each finished line, and the scheduler offers bursts: up to
// 16 words, not past 4 KB, not past the line end; within an unfinished line only full 16-word (or up to 4 KB)
// bursts. Line addresses advance by the stride.
module d9isp_fb_plane #
(
    parameter PPC    = 4,
    parameter FAW    = 9,
    parameter ADDR_W = 49                   // address bits; addresses here in 16-byte units, bits [ADDR_W-1:4]
)
(
    input  wire              clk,
    input  wire              rst,
    input  wire              flush,
    input  wire              ld,            // frame start: address, bytes per line
    input  wire [ADDR_W-1:4] ld_addr,
    input  wire [17:0]       ld_lb,
    input  wire [15:0]       stride,
    input  wire              in_v,
    input  wire [2:0]        in_k,
    input  wire [32*PPC-1:0] in_d,          // unit u (PPC bytes) at [u*8*PPC +: 8*PPC]
    input  wire              in_eol,
    output wire              busy,          // a partial word goes out this clock: no input next clock
    output wire              room,
    output wire              idle,
    output reg               bq_rdy,
    output reg  [ADDR_W-1:4] bq_addr,
    output reg  [4:0]        bq_len,
    input  wire              bq_take,
    output wire              wf_v,
    output wire [143:0]      wf_d,
    input  wire              wf_pop
);

localparam UB = 8 * PPC;                    // unit bits
localparam NU = 16 / PPC;                   // units per word
localparam LU = (NU == 8) ? 3 : 2;
integer i;

// ---------------------------------------------------------------------------- gearbox
reg  [2*NU*UB-1:0] gb;                      // units waiting, unit 0 first
reg  [LU:0]        gf;                      // units in gb
reg  signed [18:0] bl;                      // bytes left in the line
reg  [17:0]        lb;
reg  [12:0]        wc;                      // words pushed in the line
reg                pend;                    // a partial word to push next clock
reg  [NU*UB-1:0]   pend_d;
reg  [LU:0]        pend_u;
reg                w_v;
reg  [127:0]       w_d;
reg  [15:0]        w_s;
reg                l_v;                     // a line finished: its word count
reg  [12:0]        l_n;

function [15:0] smask;                      // strobes of the first n bytes (n >= 16: all)
    input signed [18:0] n;
    integer z;
    begin
        for (z = 0; z < 16; z = z + 1) smask[z] = (n > z);
    end
endfunction

// 2026-12-21 (size): the strobes from the line's byte count clamped to 0..16. smask(bl) on the 19-bit count was 16
// comparisons of 19 bits, three times per plane. The masks of the small counts (pend_u, tot) stay as they were written:
// with them as separate byte-count wires Vivado no longer removed the gearbox registers a plane cannot use (chroma
// planes: gb 116 -> 256, pend_d 0 -> 128 flip-flops), which cost more than the strobes saved.
wire        bl_pos  = !bl[18] && (|bl[17:0]);
wire        bl_ge16 = !bl[18] && (|bl[17:4]);
wire [4:0]  bl_c    = bl_ge16 ? 5'd16 : bl_pos ? {1'b0, bl[3:0]} : 5'd0;
function [15:0] smask5;                     // strobes of the first n bytes, n = 0..16
    input [4:0] n;
    integer z;
    begin
        for (z = 0; z < 16; z = z + 1) smask5[z] = (n > z);
    end
endfunction

reg  [2*NU*UB-1:0] nb;                      // gb with the beat's units appended
reg  [LU+1:0]      tot;
always @(*) begin
    nb = gb;
    for (i = 0; i < 4; i = i + 1)
        if (i < in_k) nb[(gf + i) * UB +: UB] = in_d[i * UB +: UB];
    tot = gf + in_k;
end

always @(posedge clk) begin
    w_v <= 1'b0; l_v <= 1'b0;
    if (rst) begin
        gf <= {(LU+1){1'b0}}; pend <= 1'b0; wc <= 13'd0; bl <= 19'sd0; lb <= 18'd0;
    end else begin
        if (ld) begin lb <= ld_lb; bl <= $signed({1'b0, ld_lb}); wc <= 13'd0; gf <= {(LU+1){1'b0}}; end
        if (pend) begin                                     // the line's partial last word
            pend <= 1'b0;
            if (bl > 0) begin
                // Off 2026-12-21 (size): w_s <= smask(bl) & smask(pend_u * PPC);
                w_v <= 1'b1; w_d <= pend_d; w_s <= smask5(bl_c) & smask(pend_u * PPC);
            end
            l_v <= 1'b1; l_n <= wc + (bl > 0);
            wc <= 13'd0; bl <= $signed({1'b0, lb});
        end else if (in_v) begin
            if (tot >= NU) begin
                if (bl > 0) begin
                    // Off 2026-12-21 (size): w_s <= smask(bl);
                    w_v <= 1'b1; w_d <= nb[0 +: NU * UB]; w_s <= smask5(bl_c);
                end
                if (in_eol && tot > NU) begin               // full word now, the rest next clock
                    pend <= 1'b1; pend_d <= nb[NU * UB +: NU * UB]; pend_u <= tot - NU;
                    bl <= bl - 19'sd16; wc <= wc + (bl > 0);
                    gf <= {(LU+1){1'b0}};
                end else if (in_eol) begin
                    l_v <= 1'b1; l_n <= wc + (bl > 0);
                    wc <= 13'd0; bl <= $signed({1'b0, lb}); gf <= {(LU+1){1'b0}};
                end else begin
                    gb <= {{(NU * UB){1'b0}}, nb[NU * UB +: NU * UB]};
                    gf <= tot - NU;
                    bl <= bl - 19'sd16; wc <= wc + (bl > 0);
                end
            end else if (in_eol) begin
                if (tot != 0 && bl > 0) begin
                    // Off 2026-12-21 (size): w_s <= smask(bl) & smask(tot * PPC);   (tot < NU here: < 16 bytes)
                    w_v <= 1'b1; w_d <= nb[0 +: NU * UB]; w_s <= smask5(bl_c) & smask(tot * PPC);
                end
                l_v <= 1'b1; l_n <= wc + (tot != 0 && bl > 0);
                wc <= 13'd0; bl <= $signed({1'b0, lb}); gf <= {(LU+1){1'b0}};
            end else begin
                gb <= nb; gf <= tot;
            end
        end
    end
end
assign busy = pend;

// ---------------------------------------------------------------------------- word FIFO (block RAM, first word falls through)
// Two read stages: the RAM's read latch (a) and its output register (b, wf_d), so the W data leaves a register and
// not the RAM's slow latch output (that path into the interconnect's FIFO limited the writer clock, 2026-12-17).
localparam FD = 1 << FAW;
(* ram_style = "block" *) reg [143:0] fm [0:FD-1];
reg  [FAW:0]  fw, fr;
reg  [143:0]  a_d, b_d;
reg           a_v, b_v;
wire          load_b = a_v && (!b_v || wf_pop);
wire          load_a = (fw != fr) && (!a_v || load_b);
always @(posedge clk) begin
    if (w_v) fm[fw[FAW-1:0]] <= {w_s, w_d};
    if (load_a) a_d <= fm[fr[FAW-1:0]];
    if (load_b) b_d <= a_d;
end
always @(posedge clk) begin
    if (rst) begin
        fw <= {(FAW+1){1'b0}}; fr <= {(FAW+1){1'b0}}; a_v <= 1'b0; b_v <= 1'b0;
    end else begin
        if (w_v) fw <= fw + 1'b1;
        if (load_a) begin fr <= fr + 1'b1; a_v <= 1'b1; end
        else if (load_b) a_v <= 1'b0;
        if (load_b) b_v <= 1'b1;
        else if (wf_pop) b_v <= 1'b0;
    end
end
assign wf_v = b_v;
assign wf_d = b_d;

// ---------------------------------------------------------------------------- line lengths
(* ram_style = "distributed" *) reg [12:0] ll [0:15];
reg  [4:0]  lw, lr;
always @(posedge clk) if (l_v) ll[lw[3:0]] <= l_n;
wire        lh_v = (lw != lr);
wire [12:0] lh   = ll[lr[3:0]];

// room: the word FIFO, and the line-length FIFO (16): narrow lines (4 words per NV12 line at width 64) could finish
// more than 16 lines while AW/W stall, and l_v would overwrite an unissued length (review 2026-12-17); 4 slots for
// lines still in the pipe
reg room_r;
wire [FAW:0] fcnt = fw - fr;                // (sized: the pointers wrap)
wire [4:0]   lcnt = lw - lr;
always @(posedge clk) room_r <= !rst && (fcnt < FD - 8) && (lcnt < 5'd12);
assign room = room_r;

// ---------------------------------------------------------------------------- burst scheduler
// Addresses in 16-byte units, ADDR_W - 4 bits (2026-12-19; were 64-bit byte addresses: la, la_inc, a_now, bq_addr)
localparam WA = ADDR_W - 4;
reg  [ADDR_W-1:4] la;                       // line address
// next line's address, registered (la <= la + stride directly put the take decision in front of a 64-bit carry
// chain, the writer's slowest path, 2026-12-17). Valid one clock after la changes: a take follows a change of la
// two clocks later at the earliest (offer registered, take_d), an empty line waits for it (la_new).
reg  [ADDR_W-1:4] la_inc;
reg          la_new;                        // la changed last clock: la_inc not yet valid
reg  [12:0]  wi;                            // words of the line offered
reg  [FAW+1:0] uw;                          // words in the FIFO not yet offered
// Off 2026-12-19 (ADDR_W): wire [63:0] a_now = la + {wi, 4'b0000}; to4k from a_now[11:4]
wire [ADDR_W-1:4] a_now = la + {{(WA-13){1'b0}}, wi};
wire [8:0]   to4k   = 9'd256 - {1'b0, a_now[11:4]};
wire [8:0]   cap    = (to4k < 9'd16) ? to4k : 9'd16;
wire [12:0]  rem    = lh - wi;
reg          take_d;
// the offered burst ends the line (2026-12-19): registered with the offer, = (lh_v && wi + bq_len == lh) at the take
// (an offer is renewed after every change of wi / lh_v: take, take_d, l_v), which put a 13-bit add + compare in front
// of the 64-bit la enable (KV260 kv260_plc build: -0.053 ns at 333 MHz)
reg          bq_last;
// Off 2026-12-19: wire la_step = (bq_take && lh_v && wi + bq_len == lh) || ...
wire         la_step = (bq_take && lh_v && bq_last) ||                          // the line is done
                       (lh_v && lh == 13'd0 && !bq_take && !la_new);            // an empty line
`ifndef SYNTHESIS
always @(posedge clk)
    if (!rst && bq_take && (bq_last != (lh_v && wi + bq_len == lh)))
        $error("d9isp_frmbuf_wr: bq_last %0d, line end %0d", bq_last, lh_v && wi + bq_len == lh);
`endif
always @(posedge clk) begin
    // Off 2026-12-19 (ADDR_W): la_inc <= la + {48'd0, stride};
    la_inc <= la + {{(WA-12){1'b0}}, stride[15:4]};    // the stride is a multiple of 16 bytes
    la_new <= rst || ld || la_step;
end
always @(posedge clk) begin
    if (rst) begin
        lw <= 5'd0; lr <= 5'd0; wi <= 13'd0; uw <= {(FAW+2){1'b0}}; bq_rdy <= 1'b0; take_d <= 1'b0;
    end else begin
        if (l_v) lw <= lw + 1'b1;
        if (ld) begin la <= ld_addr; wi <= 13'd0; end
        uw <= uw + w_v - (bq_take ? bq_len : 5'd0);
        take_d <= bq_take;
        // offer (registered; after a take the next offer waits a clock for wi / uw)
        if (bq_take || take_d || flush || l_v) begin
            bq_rdy <= 1'b0;
        end else if (lh_v) begin                            // the line is complete
            bq_addr <= a_now;
            bq_len  <= (rem < cap) ? rem[4:0] : cap[4:0];
            bq_last <= ({4'd0, cap} >= rem);                // bq_len = rem: this burst ends the line
            bq_rdy  <= (rem != 13'd0);
        end else begin
            bq_addr <= a_now;
            bq_len  <= cap[4:0];
            bq_last <= 1'b0;
            bq_rdy  <= (uw >= cap);
        end
        if (bq_take) begin
            // Off 2026-12-19: if (lh_v && wi + bq_len == lh) begin
            if (lh_v && bq_last) begin                      // the line is done
                lr <= lr + 1'b1; la <= la_inc; wi <= 13'd0;
            end else begin
                wi <= wi + bq_len;
            end
        end
        if (lh_v && lh == 13'd0 && !bq_take && !la_new) begin  // an empty line
            lr <= lr + 1'b1; la <= la_inc;
        end
    end
end
assign idle = !pend && (gf == 0) && (fw == fr) && !a_v && !b_v && !lh_v && (uw == 0) && !w_v && !l_v;

endmodule
