// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// d9ISP top level: one camera pipeline, from the D-PHY PPI (RAW10) to frames in memory, with one AXI4-Lite register
// port. docs/ISP_TOP.md has the register map, the clocks and the use in other designs.
//
//   PPI -> d9isp_csi2rx -> d9isp_dpc -> d9isp_lsc -> d9isp_bnr -> d9isp_awb -> d9isp_ae -> d9isp_demosaic ->
//   d9isp_ccm -> d9isp_gamma -> d9isp_sharp -> d9isp_scaler -> d9isp_frmbuf_wr -> AXI4 (128 bit)
//
// HAS_* leave a block out (its register window then answers DECERR); HAS_CSI2RX 0 takes the raw stream from
// s_axis_raw instead of the PPI, HAS_FRMBUF 0 sends the scaler's output to m_axis_video instead of memory.
//
// Clocks: s_axi_aclk (register port, the receiver's register side, the D-PHY register pass-through), isp_clk (the
// receiver's video side and every pixel block), mem_clk (frame buffer writer and its AXI4 master), plus the D-PHY's
// rxbyteclkhs and dphy_clk (core clock, 200 MHz) for the receiver. ISP_ASYNC: isp_clk is not s_axi_aclk (an
// AXI4-Lite clock crossing in front of the pixel blocks' registers); MEM_ASYNC: mem_clk is not isp_clk (a stream
// FIFO in front of the writer); MEM_LITE_ASYNC: mem_clk is not s_axi_aclk (a register crossing to the writer). With
// all three 0 the three clocks are one. The crossings are constrained by constraints/d9isp_top.tcl.
//
// Resets: s_axi_aresetn, isp_aresetn, mem_aresetn (synchronous to their clocks, active low); dmsc_resetn,
// gamma_resetn, scaler_resetn, fb_resetn: the resets the Linux drivers of the demosaic, gamma LUT, scaler and frame
// buffer writer drive (reset-gpios; asynchronous, synchronised inside those blocks), tie to 1 if unused.
//
// Register map (byte offsets in a 1 MB window; each block's own map in its docs/ISP_*.md):
//   0x00000 d9isp_csi2rx      0x01000 D-PHY (m_axi_dphy)   0x02000 top information (ID, configuration)
//   0x10000 d9isp_dpc         0x20000 d9isp_lsc            0x30000 d9isp_bnr       0x40000 d9isp_awb
//   0x50000 d9isp_ae          0x60000 d9isp_demosaic       0x70000 d9isp_ccm       0x80000 d9isp_gamma
//   0x90000 d9isp_sharp       0xA0000 d9isp_frmbuf_wr      0xC0000 d9isp_scaler (256 KB)

module d9isp_top #
(
    parameter PPC                  = 2,         // pixels per clock: 2 or 4 (1 without the frame buffer writer)
    parameter LANES                = 4,         // D-PHY data lanes wired (1, 2, 4)
    parameter OBPC                 = 10,        // bits per component after the gamma LUT (8 or 10)
    parameter MAX_COLS             = 5120,      // longest line in pixels
    parameter URAM                 = 1,         // line buffers in UltraRAM (else block RAM)
    parameter CSI_AW               = 12,        // receiver line buffer: 2^CSI_AW words of 4 pixels
    parameter HAS_CSI2RX           = 1,
    parameter HAS_DPC              = 1,
    parameter HAS_LSC              = 1,
    parameter HAS_BNR              = 1,
    parameter HAS_SHARP            = 1,
    parameter HAS_FRMBUF           = 1,
    parameter HAS_RGBX10           = 1,         // writer: XR30 (10-bit RGB) memory format
    parameter HAS_SUB_OUT          = 1,         // scaler: YUV 4:2:2 / 4:2:0 out (NV12 / NV16 / YUYV / UYVY), even PPC
    parameter ISP_ASYNC            = 0,
    parameter MEM_ASYNC            = 0,
    parameter MEM_LITE_ASYNC       = 0,
    parameter BAYER_DEFAULT        = 0,         // CFA phase out of reset (AWB, demosaic): 0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR
    parameter AE_LINES_MAX_DEFAULT = 3149,
    parameter AE_LINES_DEFAULT     = 3118,
    parameter AE_AGAIN_MAX_DEFAULT = 16'h1F00,
    parameter DPC_FLUSH_DEFAULT    = 16384,
    parameter BNR_FLUSH_DEFAULT    = 32768,
    parameter SHARP_FLUSH_DEFAULT  = 98304,
    parameter CCM_BYPASS_DEFAULT   = 1,         // colour matrix out of reset: 1 raw video until software clears BYPASS,
    parameter [143:0] CCM_M_DEFAULT = 144'h0400_0000_0000_0000_0400_0000_0000_0000_0400,  // 0 with this matrix
    parameter [35:0]  CCM_O_DEFAULT = 36'h000_000_000,                                    // and offsets (d9isp_ccm)
    parameter MEM_FIFO_AW          = 5,         // stream FIFO in front of the writer (MEM_ASYNC): 2^MEM_FIFO_AW beats
    parameter MEM_ADDR_W           = 49,        // writer address bits used, 33..64 (ZynqMP HP / HPC: 49; the rest 0)
    // register access timeout (a block that does not answer: SLVERR, review R22): 2^REG_TO_W isp_clk clocks in the
    // pixel block decoder, 2^(REG_TO_W+1) in the crossings, 2^(REG_TO_W+2) s_axi_aclk clocks in the register port
    // decoder (the inner ones answer first while s_axi_aclk is at most twice isp_clk and mem_clk); 0 none
    parameter REG_TO_W             = 16,
    // derived
    parameter RTW                  = ((PPC * 10 + 7) / 8) * 8,          // raw TDATA
    parameter OTW                  = ((3 * PPC * OBPC + 7) / 8) * 8     // RGB / YUV TDATA after the gamma LUT
)
(
    // ------------------------------------------------------------------ register port
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:m_axi_dphy, ASSOCIATED_RESET s_axi_aresetn" *)
    input  wire                 s_axi_aclk,
    input  wire                 s_axi_aresetn,
    input  wire [19:0]          s_axi_awaddr,
    input  wire                 s_axi_awvalid,
    output wire                 s_axi_awready,
    input  wire [31:0]          s_axi_wdata,
    input  wire [3:0]           s_axi_wstrb,
    input  wire                 s_axi_wvalid,
    output wire                 s_axi_wready,
    output wire [1:0]           s_axi_bresp,
    output wire                 s_axi_bvalid,
    input  wire                 s_axi_bready,
    input  wire [19:0]          s_axi_araddr,
    input  wire                 s_axi_arvalid,
    output wire                 s_axi_arready,
    output wire [31:0]          s_axi_rdata,
    output wire [1:0]           s_axi_rresp,
    output wire                 s_axi_rvalid,
    input  wire                 s_axi_rready,

    // D-PHY registers (offset 0x01000), s_axi_aclk
    output wire [11:0]          m_axi_dphy_awaddr,
    output wire                 m_axi_dphy_awvalid,
    input  wire                 m_axi_dphy_awready,
    output wire [31:0]          m_axi_dphy_wdata,
    output wire [3:0]           m_axi_dphy_wstrb,
    output wire                 m_axi_dphy_wvalid,
    input  wire                 m_axi_dphy_wready,
    input  wire [1:0]           m_axi_dphy_bresp,
    input  wire                 m_axi_dphy_bvalid,
    output wire                 m_axi_dphy_bready,
    output wire [11:0]          m_axi_dphy_araddr,
    output wire                 m_axi_dphy_arvalid,
    input  wire                 m_axi_dphy_arready,
    input  wire [31:0]          m_axi_dphy_rdata,
    input  wire [1:0]           m_axi_dphy_rresp,
    input  wire                 m_axi_dphy_rvalid,
    output wire                 m_axi_dphy_rready,

    // ------------------------------------------------------------------ clocks and resets
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis_raw:m_axis_video, ASSOCIATED_RESET isp_aresetn" *)
    input  wire                 isp_clk,
    input  wire                 isp_aresetn,
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF m_axi_mm_video, ASSOCIATED_RESET mem_aresetn" *)
    input  wire                 mem_clk,
    input  wire                 mem_aresetn,
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 dmsc_resetn,
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 gamma_resetn,
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 scaler_resetn,
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                 fb_resetn,

    // ------------------------------------------------------------------ D-PHY PPI (HAS_CSI2RX)
    input  wire                 dphy_clk,
    (* X_INTERFACE_IGNORE = "true" *)   // active high, to the D-PHY's core_rst (no reset interface: no polarity check)
    output wire                 dphy_core_rst,
    input  wire                 rxbyteclkhs,
    input  wire                 cl_stopstate,
    input  wire                 cl_rxclkactivehs,
    output wire                 cl_enable,
    input  wire [7:0]           dl0_rxdatahs,
    input  wire                 dl0_rxvalidhs,
    input  wire                 dl0_rxactivehs,
    input  wire                 dl0_rxsynchs,
    input  wire                 dl0_stopstate,
    input  wire                 dl0_errsoths,
    input  wire                 dl0_errsotsynchs,
    output wire                 dl0_enable,
    output wire                 dl0_forcerxmode,
    input  wire [7:0]           dl1_rxdatahs,
    input  wire                 dl1_rxvalidhs,
    input  wire                 dl1_rxactivehs,
    input  wire                 dl1_rxsynchs,
    input  wire                 dl1_stopstate,
    input  wire                 dl1_errsoths,
    input  wire                 dl1_errsotsynchs,
    output wire                 dl1_enable,
    output wire                 dl1_forcerxmode,
    input  wire [7:0]           dl2_rxdatahs,
    input  wire                 dl2_rxvalidhs,
    input  wire                 dl2_rxactivehs,
    input  wire                 dl2_rxsynchs,
    input  wire                 dl2_stopstate,
    input  wire                 dl2_errsoths,
    input  wire                 dl2_errsotsynchs,
    output wire                 dl2_enable,
    output wire                 dl2_forcerxmode,
    input  wire [7:0]           dl3_rxdatahs,
    input  wire                 dl3_rxvalidhs,
    input  wire                 dl3_rxactivehs,
    input  wire                 dl3_rxsynchs,
    input  wire                 dl3_stopstate,
    input  wire                 dl3_errsoths,
    input  wire                 dl3_errsotsynchs,
    output wire                 dl3_enable,
    output wire                 dl3_forcerxmode,

    // raw input instead of the receiver (HAS_CSI2RX 0), isp_clk
    input  wire [RTW-1:0]       s_axis_raw_tdata,
    input  wire [0:0]           s_axis_raw_tuser,
    input  wire [9:0]           s_axis_raw_tdest,
    input  wire                 s_axis_raw_tlast,
    input  wire                 s_axis_raw_tvalid,
    output wire                 s_axis_raw_tready,

    // ------------------------------------------------------------------ frames to memory (HAS_FRMBUF), mem_clk
    output wire [63:0]          m_axi_mm_video_awaddr,
    output wire [7:0]           m_axi_mm_video_awlen,
    output wire [2:0]           m_axi_mm_video_awsize,
    output wire [1:0]           m_axi_mm_video_awburst,
    output wire [0:0]           m_axi_mm_video_awlock,
    output wire [3:0]           m_axi_mm_video_awcache,
    output wire [2:0]           m_axi_mm_video_awprot,
    output wire [3:0]           m_axi_mm_video_awqos,
    output wire [3:0]           m_axi_mm_video_awregion,
    output wire                 m_axi_mm_video_awvalid,
    input  wire                 m_axi_mm_video_awready,
    output wire [127:0]         m_axi_mm_video_wdata,
    output wire [15:0]          m_axi_mm_video_wstrb,
    output wire                 m_axi_mm_video_wlast,
    output wire                 m_axi_mm_video_wvalid,
    input  wire                 m_axi_mm_video_wready,
    input  wire [1:0]           m_axi_mm_video_bresp,
    input  wire                 m_axi_mm_video_bvalid,
    output wire                 m_axi_mm_video_bready,
    output wire [63:0]          m_axi_mm_video_araddr,
    output wire [7:0]           m_axi_mm_video_arlen,
    output wire [2:0]           m_axi_mm_video_arsize,
    output wire [1:0]           m_axi_mm_video_arburst,
    output wire [0:0]           m_axi_mm_video_arlock,
    output wire [3:0]           m_axi_mm_video_arcache,
    output wire [2:0]           m_axi_mm_video_arprot,
    output wire [3:0]           m_axi_mm_video_arqos,
    output wire [3:0]           m_axi_mm_video_arregion,
    output wire                 m_axi_mm_video_arvalid,
    input  wire                 m_axi_mm_video_arready,
    input  wire [127:0]         m_axi_mm_video_rdata,
    input  wire [1:0]           m_axi_mm_video_rresp,
    input  wire                 m_axi_mm_video_rlast,
    input  wire                 m_axi_mm_video_rvalid,
    output wire                 m_axi_mm_video_rready,

    // scaler output instead of the writer (HAS_FRMBUF 0), isp_clk
    output wire [OTW-1:0]       m_axis_video_tdata,
    output wire [0:0]           m_axis_video_tuser,
    output wire                 m_axis_video_tlast,
    output wire                 m_axis_video_tvalid,
    input  wire                 m_axis_video_tready,

    // ------------------------------------------------------------------ interrupts
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 csi_irq,
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 awb_irq,
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 ae_irq,
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 dmsc_irq,
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 gamma_irq,
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                 fb_irq
);

localparam CTW = ((3 * PPC * 10 + 7) / 8) * 8;          // RGB TDATA from the demosaic up to the gamma LUT

// ================================================================== register port, s_axi_aclk
// ports: 0 receiver, 1 D-PHY, 2 information, 3 frame buffer writer, 4 pixel blocks (the rest)
localparam NA = 5;
localparam [NA*20-1:0] A_BASE = {20'h00000, 20'hA0000, 20'h02000, 20'h01000, 20'h00000};
localparam [NA*20-1:0] A_MASK = {20'h00000, 20'hF0000, 20'hFF000, 20'hFF000, 20'hFF000};

wire [19:0]      a_awaddr, a_araddr;
wire [NA-1:0]    a_awvalid, a_awready, a_wvalid, a_wready, a_bvalid, a_bready;
wire [NA-1:0]    a_arvalid, a_arready, a_rvalid, a_rready;
wire [31:0]      a_wdata;
wire [3:0]       a_wstrb;
wire [2*NA-1:0]  a_bresp, a_rresp;
wire [32*NA-1:0] a_rdata;
wire [NA-1:0]    a_timeout;
localparam       TO_A = (REG_TO_W > 0) ? REG_TO_W + 2 : 0;
localparam       TO_X = (REG_TO_W > 0) ? REG_TO_W + 1 : 0;

d9isp_axil_dec #(.N(NA), .AW(20), .BASE(A_BASE), .MASK(A_MASK), .DEF(4), .TO_W(TO_A)) u_dec_a (
    .clk(s_axi_aclk), .rstn(s_axi_aresetn), .timeout(a_timeout),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .m_axi_awaddr(a_awaddr), .m_axi_awvalid(a_awvalid), .m_axi_awready(a_awready),
    .m_axi_wdata(a_wdata), .m_axi_wstrb(a_wstrb), .m_axi_wvalid(a_wvalid), .m_axi_wready(a_wready),
    .m_axi_bresp(a_bresp), .m_axi_bvalid(a_bvalid), .m_axi_bready(a_bready),
    .m_axi_araddr(a_araddr), .m_axi_arvalid(a_arvalid), .m_axi_arready(a_arready),
    .m_axi_rdata(a_rdata), .m_axi_rresp(a_rresp), .m_axi_rvalid(a_rvalid), .m_axi_rready(a_rready)
);

// port 1: D-PHY pass-through
assign m_axi_dphy_awaddr  = a_awaddr[11:0];
assign m_axi_dphy_awvalid = a_awvalid[1];
assign a_awready[1]       = m_axi_dphy_awready;
assign m_axi_dphy_wdata   = a_wdata;
assign m_axi_dphy_wstrb   = a_wstrb;
assign m_axi_dphy_wvalid  = a_wvalid[1];
assign a_wready[1]        = m_axi_dphy_wready;
assign a_bresp[3:2]       = m_axi_dphy_bresp;
assign a_bvalid[1]        = m_axi_dphy_bvalid;
assign m_axi_dphy_bready  = a_bready[1];
assign m_axi_dphy_araddr  = a_araddr[11:0];
assign m_axi_dphy_arvalid = a_arvalid[1];
assign a_arready[1]       = m_axi_dphy_arready;
assign a_rdata[63:32]     = m_axi_dphy_rdata;
assign a_rresp[3:2]       = m_axi_dphy_rresp;
assign a_rvalid[1]        = m_axi_dphy_rvalid;
assign m_axi_dphy_rready  = a_rready[1];

// port 2: information (read only): 0x00 ID "D9IS", 0x04 version, 0x08 configuration, 0x0C MAX_COLS, 0x10 register
// port timeouts (sticky until s_axi_aresetn: [0] receiver, [1] D-PHY, [3] writer, [4] pixel blocks)
wire [5:0]  info_ridx;
reg  [31:0] info_rd;
always @(*) begin
    case (info_ridx)
    6'd0:    info_rd = 32'h44394953;
    6'd1:    info_rd = 32'h00010000;
    // [3:0] PPC, [11:8] OBPC, [14:12] LANES, [15] URAM, [16] receiver, [17] DPC, [18] LSC, [19] BNR,
    // [20] sharpening, [21] writer, [22] XR30, [23] 4:2:2 / 4:2:0 out (2026-12-19), [24] ISP_ASYNC, [25] MEM_ASYNC,
    // [26] MEM_LITE_ASYNC, [27] CSC_MATRIX 3 / 4 = limited range (2026-12-20; always in this version)
    // Off 2026-12-20 (bit 27): 6'd2:    info_rd = {5'd0, MEM_LITE_ASYNC[0], MEM_ASYNC[0], ISP_ASYNC[0],
    6'd2:    info_rd = {4'd0, 1'b1, MEM_LITE_ASYNC[0], MEM_ASYNC[0], ISP_ASYNC[0],
                        HAS_SUB_OUT[0], HAS_RGBX10[0], HAS_FRMBUF[0], HAS_SHARP[0], HAS_BNR[0], HAS_LSC[0], HAS_DPC[0],
                        HAS_CSI2RX[0], URAM[0], LANES[2:0], OBPC[3:0], 4'd0, PPC[3:0]};
    6'd3:    info_rd = MAX_COLS;
    6'd4:    info_rd = {{(32-NA){1'b0}}, a_timeout};
    default: info_rd = 32'd0;
    endcase
end
d9isp_axil_regs #(.AW(8)) u_info (
    .clk(s_axi_aclk), .rstn(s_axi_aresetn),
    .s_axi_awaddr(a_awaddr[7:0]), .s_axi_awvalid(a_awvalid[2]), .s_axi_awready(a_awready[2]),
    .s_axi_wdata(a_wdata), .s_axi_wstrb(a_wstrb), .s_axi_wvalid(a_wvalid[2]), .s_axi_wready(a_wready[2]),
    .s_axi_bresp(a_bresp[5:4]), .s_axi_bvalid(a_bvalid[2]), .s_axi_bready(a_bready[2]),
    .s_axi_araddr(a_araddr[7:0]), .s_axi_arvalid(a_arvalid[2]), .s_axi_arready(a_arready[2]),
    .s_axi_rdata(a_rdata[95:64]), .s_axi_rresp(a_rresp[5:4]), .s_axi_rvalid(a_rvalid[2]), .s_axi_rready(a_rready[2]),
    .wr_en(), .wr_idx(), .wr_data(), .wr_strb(), .rd_idx(info_ridx), .rd_data(info_rd)
);

// ================================================================== pixel block registers, isp_clk
// ports: 0 DPC, 1 LSC, 2 BNR, 3 AWB, 4 AE, 5 demosaic, 6 CCM, 7 gamma, 8 sharpening, 9 scaler
localparam NI = 10;
localparam [NI*20-1:0] I_BASE = {20'hC0000, 20'h90000, 20'h80000, 20'h70000, 20'h60000,
                                 20'h50000, 20'h40000, 20'h30000, 20'h20000, 20'h10000};
localparam [NI*20-1:0] I_MASK = {20'hC0000, {9{20'hF0000}}};

// the crossing (or not) from port 4 of the register port
wire [19:0] x_awaddr, x_araddr;
wire        x_awvalid, x_awready, x_wvalid, x_wready, x_bvalid, x_bready;
wire        x_arvalid, x_arready, x_rvalid, x_rready;
wire [31:0] x_wdata, x_rdata;
wire [3:0]  x_wstrb;
wire [1:0]  x_bresp, x_rresp;

generate
if (ISP_ASYNC) begin : g_isp_cdc
    d9isp_axil_cdc #(.AW(20), .TO_W(TO_X)) u_cdc (
        .s_clk(s_axi_aclk), .s_aresetn(s_axi_aresetn),
        .s_axi_awaddr(a_awaddr), .s_axi_awvalid(a_awvalid[4]), .s_axi_awready(a_awready[4]),
        .s_axi_wdata(a_wdata), .s_axi_wstrb(a_wstrb), .s_axi_wvalid(a_wvalid[4]), .s_axi_wready(a_wready[4]),
        .s_axi_bresp(a_bresp[9:8]), .s_axi_bvalid(a_bvalid[4]), .s_axi_bready(a_bready[4]),
        .s_axi_araddr(a_araddr), .s_axi_arvalid(a_arvalid[4]), .s_axi_arready(a_arready[4]),
        .s_axi_rdata(a_rdata[159:128]), .s_axi_rresp(a_rresp[9:8]), .s_axi_rvalid(a_rvalid[4]),
        .s_axi_rready(a_rready[4]),
        .m_clk(isp_clk), .m_aresetn(isp_aresetn),
        .m_axi_awaddr(x_awaddr), .m_axi_awvalid(x_awvalid), .m_axi_awready(x_awready),
        .m_axi_wdata(x_wdata), .m_axi_wstrb(x_wstrb), .m_axi_wvalid(x_wvalid), .m_axi_wready(x_wready),
        .m_axi_bresp(x_bresp), .m_axi_bvalid(x_bvalid), .m_axi_bready(x_bready),
        .m_axi_araddr(x_araddr), .m_axi_arvalid(x_arvalid), .m_axi_arready(x_arready),
        .m_axi_rdata(x_rdata), .m_axi_rresp(x_rresp), .m_axi_rvalid(x_rvalid), .m_axi_rready(x_rready)
    );
end else begin : g_isp_direct
    assign x_awaddr = a_awaddr;           assign x_awvalid = a_awvalid[4];    assign a_awready[4] = x_awready;
    assign x_wdata  = a_wdata;            assign x_wstrb   = a_wstrb;
    assign x_wvalid = a_wvalid[4];        assign a_wready[4] = x_wready;
    assign a_bresp[9:8] = x_bresp;        assign a_bvalid[4] = x_bvalid;      assign x_bready = a_bready[4];
    assign x_araddr = a_araddr;           assign x_arvalid = a_arvalid[4];    assign a_arready[4] = x_arready;
    assign a_rdata[159:128] = x_rdata;    assign a_rresp[9:8] = x_rresp;
    assign a_rvalid[4] = x_rvalid;        assign x_rready = a_rready[4];
end
endgenerate

wire [19:0]      i_awaddr, i_araddr;
wire [NI-1:0]    i_awvalid, i_awready, i_wvalid, i_wready, i_bvalid, i_bready;
wire [NI-1:0]    i_arvalid, i_arready, i_rvalid, i_rready;
wire [31:0]      i_wdata;
wire [3:0]       i_wstrb;
wire [2*NI-1:0]  i_bresp, i_rresp;
wire [32*NI-1:0] i_rdata;

d9isp_axil_dec #(.N(NI), .AW(20), .BASE(I_BASE), .MASK(I_MASK), .DEF(NI), .TO_W(REG_TO_W)) u_dec_i (
    .clk(isp_clk), .rstn(isp_aresetn), .timeout(),
    .s_axi_awaddr(x_awaddr), .s_axi_awvalid(x_awvalid), .s_axi_awready(x_awready),
    .s_axi_wdata(x_wdata), .s_axi_wstrb(x_wstrb), .s_axi_wvalid(x_wvalid), .s_axi_wready(x_wready),
    .s_axi_bresp(x_bresp), .s_axi_bvalid(x_bvalid), .s_axi_bready(x_bready),
    .s_axi_araddr(x_araddr), .s_axi_arvalid(x_arvalid), .s_axi_arready(x_arready),
    .s_axi_rdata(x_rdata), .s_axi_rresp(x_rresp), .s_axi_rvalid(x_rvalid), .s_axi_rready(x_rready),
    .m_axi_awaddr(i_awaddr), .m_axi_awvalid(i_awvalid), .m_axi_awready(i_awready),
    .m_axi_wdata(i_wdata), .m_axi_wstrb(i_wstrb), .m_axi_wvalid(i_wvalid), .m_axi_wready(i_wready),
    .m_axi_bresp(i_bresp), .m_axi_bvalid(i_bvalid), .m_axi_bready(i_bready),
    .m_axi_araddr(i_araddr), .m_axi_arvalid(i_arvalid), .m_axi_arready(i_arready),
    .m_axi_rdata(i_rdata), .m_axi_rresp(i_rresp), .m_axi_rvalid(i_rvalid), .m_axi_rready(i_rready)
);

// ================================================================== raw stream: receiver, DPC, LSC, BNR, AWB, AE
wire [RTW-1:0] r0_d, r1_d, r2_d, r3_d, r4_d, r5_d;
wire [9:0]     r0_t, r1_t, r2_t, r3_t, r4_t, r5_t;
wire           r0_u, r1_u, r2_u, r3_u, r4_u, r5_u;
wire           r0_l, r1_l, r2_l, r3_l, r4_l, r5_l;
wire           r0_v, r1_v, r2_v, r3_v, r4_v, r5_v;
wire           r0_r, r1_r, r2_r, r3_r, r4_r, r5_r;

generate
if (HAS_CSI2RX) begin : g_csi
    d9isp_csi2rx #(.LANES(LANES), .PPC(PPC), .DT(43), .AW(CSI_AW)) u_csi (
        .rxbyteclkhs(rxbyteclkhs), .cl_stopstate(cl_stopstate), .cl_rxclkactivehs(cl_rxclkactivehs),
        .cl_enable(cl_enable),
        .dl0_rxdatahs(dl0_rxdatahs), .dl0_rxvalidhs(dl0_rxvalidhs), .dl0_rxactivehs(dl0_rxactivehs),
        .dl0_rxsynchs(dl0_rxsynchs), .dl0_stopstate(dl0_stopstate), .dl0_errsoths(dl0_errsoths),
        .dl0_errsotsynchs(dl0_errsotsynchs), .dl0_enable(dl0_enable), .dl0_forcerxmode(dl0_forcerxmode),
        .dl1_rxdatahs(dl1_rxdatahs), .dl1_rxvalidhs(dl1_rxvalidhs), .dl1_rxactivehs(dl1_rxactivehs),
        .dl1_rxsynchs(dl1_rxsynchs), .dl1_stopstate(dl1_stopstate), .dl1_errsoths(dl1_errsoths),
        .dl1_errsotsynchs(dl1_errsotsynchs), .dl1_enable(dl1_enable), .dl1_forcerxmode(dl1_forcerxmode),
        .dl2_rxdatahs(dl2_rxdatahs), .dl2_rxvalidhs(dl2_rxvalidhs), .dl2_rxactivehs(dl2_rxactivehs),
        .dl2_rxsynchs(dl2_rxsynchs), .dl2_stopstate(dl2_stopstate), .dl2_errsoths(dl2_errsoths),
        .dl2_errsotsynchs(dl2_errsotsynchs), .dl2_enable(dl2_enable), .dl2_forcerxmode(dl2_forcerxmode),
        .dl3_rxdatahs(dl3_rxdatahs), .dl3_rxvalidhs(dl3_rxvalidhs), .dl3_rxactivehs(dl3_rxactivehs),
        .dl3_rxsynchs(dl3_rxsynchs), .dl3_stopstate(dl3_stopstate), .dl3_errsoths(dl3_errsoths),
        .dl3_errsotsynchs(dl3_errsotsynchs), .dl3_enable(dl3_enable), .dl3_forcerxmode(dl3_forcerxmode),
        .dphy_clk(dphy_clk), .dphy_core_rst(dphy_core_rst),
        .video_aclk(isp_clk), .video_aresetn(isp_aresetn),
        .video_out_tdata(r0_d), .video_out_tuser(r0_u), .video_out_tlast(r0_l), .video_out_tdest(r0_t),
        .video_out_tvalid(r0_v), .video_out_tready(r0_r),
        .lite_aclk(s_axi_aclk), .lite_aresetn(s_axi_aresetn),
        .s_axi_awaddr(a_awaddr[7:0]), .s_axi_awvalid(a_awvalid[0]), .s_axi_awready(a_awready[0]),
        .s_axi_wdata(a_wdata), .s_axi_wstrb(a_wstrb), .s_axi_wvalid(a_wvalid[0]), .s_axi_wready(a_wready[0]),
        .s_axi_bresp(a_bresp[1:0]), .s_axi_bvalid(a_bvalid[0]), .s_axi_bready(a_bready[0]),
        .s_axi_araddr(a_araddr[7:0]), .s_axi_arvalid(a_arvalid[0]), .s_axi_arready(a_arready[0]),
        .s_axi_rdata(a_rdata[31:0]), .s_axi_rresp(a_rresp[1:0]), .s_axi_rvalid(a_rvalid[0]),
        .s_axi_rready(a_rready[0]),
        .csirxss_csi_irq(csi_irq)
    );
    assign s_axis_raw_tready = 1'b0;
end else begin : g_raw_in
    assign r0_d = s_axis_raw_tdata;   assign r0_u = s_axis_raw_tuser;   assign r0_t = s_axis_raw_tdest;
    assign r0_l = s_axis_raw_tlast;   assign r0_v = s_axis_raw_tvalid;  assign s_axis_raw_tready = r0_r;
    assign {cl_enable, dl0_enable, dl0_forcerxmode, dl1_enable, dl1_forcerxmode} = 5'd0;
    assign {dl2_enable, dl2_forcerxmode, dl3_enable, dl3_forcerxmode, dphy_core_rst} = 5'd0;
    assign csi_irq = 1'b0;
    assign a_awready[0] = 1'b1;  assign a_wready[0] = 1'b1;  assign a_bvalid[0] = 1'b1;  assign a_bresp[1:0] = 2'b11;
    assign a_arready[0] = 1'b1;  assign a_rvalid[0] = 1'b1;  assign a_rresp[1:0] = 2'b11; assign a_rdata[31:0] = 32'd0;
end
endgenerate

// an absent block's register window: every access answered with DECERR
`define D9ISP_I_STUB(n) \
    assign i_awready[n] = 1'b1; assign i_wready[n] = 1'b1; assign i_bvalid[n] = 1'b1; \
    assign i_bresp[2*(n) +: 2] = 2'b11; assign i_arready[n] = 1'b1; assign i_rvalid[n] = 1'b1; \
    assign i_rresp[2*(n) +: 2] = 2'b11; assign i_rdata[32*(n) +: 32] = 32'd0;

generate
if (HAS_DPC) begin : g_dpc
    d9isp_dpc #(.PPC(PPC), .BPC(10), .MAX_COLS(MAX_COLS), .URAM(URAM), .TUSER_W(1), .TDEST_W(10),
                .FLUSH_DEFAULT(DPC_FLUSH_DEFAULT)) u_dpc (
        .aclk(isp_clk), .aresetn(isp_aresetn),
        .s_axis_tdata(r0_d), .s_axis_tuser(r0_u), .s_axis_tdest(r0_t), .s_axis_tlast(r0_l),
        .s_axis_tvalid(r0_v), .s_axis_tready(r0_r),
        .m_axis_tdata(r1_d), .m_axis_tuser(r1_u), .m_axis_tdest(r1_t), .m_axis_tlast(r1_l),
        .m_axis_tvalid(r1_v), .m_axis_tready(r1_r),
        .s_axi_awaddr(i_awaddr[7:0]), .s_axi_awvalid(i_awvalid[0]), .s_axi_awready(i_awready[0]),
        .s_axi_wdata(i_wdata), .s_axi_wstrb(i_wstrb), .s_axi_wvalid(i_wvalid[0]), .s_axi_wready(i_wready[0]),
        .s_axi_bresp(i_bresp[1:0]), .s_axi_bvalid(i_bvalid[0]), .s_axi_bready(i_bready[0]),
        .s_axi_araddr(i_araddr[7:0]), .s_axi_arvalid(i_arvalid[0]), .s_axi_arready(i_arready[0]),
        .s_axi_rdata(i_rdata[31:0]), .s_axi_rresp(i_rresp[1:0]), .s_axi_rvalid(i_rvalid[0]),
        .s_axi_rready(i_rready[0])
    );
end else begin : g_no_dpc
    assign r1_d = r0_d; assign r1_u = r0_u; assign r1_t = r0_t; assign r1_l = r0_l; assign r1_v = r0_v;
    assign r0_r = r1_r;
    `D9ISP_I_STUB(0)
end

if (HAS_LSC) begin : g_lsc
    d9isp_lsc #(.PPC(PPC), .BPC(10), .TUSER_W(1), .TDEST_W(10)) u_lsc (
        .aclk(isp_clk), .aresetn(isp_aresetn),
        .s_axis_tdata(r1_d), .s_axis_tuser(r1_u), .s_axis_tdest(r1_t), .s_axis_tlast(r1_l),
        .s_axis_tvalid(r1_v), .s_axis_tready(r1_r),
        .m_axis_tdata(r2_d), .m_axis_tuser(r2_u), .m_axis_tdest(r2_t), .m_axis_tlast(r2_l),
        .m_axis_tvalid(r2_v), .m_axis_tready(r2_r),
        .s_axi_awaddr(i_awaddr[14:0]), .s_axi_awvalid(i_awvalid[1]), .s_axi_awready(i_awready[1]),
        .s_axi_wdata(i_wdata), .s_axi_wstrb(i_wstrb), .s_axi_wvalid(i_wvalid[1]), .s_axi_wready(i_wready[1]),
        .s_axi_bresp(i_bresp[3:2]), .s_axi_bvalid(i_bvalid[1]), .s_axi_bready(i_bready[1]),
        .s_axi_araddr(i_araddr[14:0]), .s_axi_arvalid(i_arvalid[1]), .s_axi_arready(i_arready[1]),
        .s_axi_rdata(i_rdata[63:32]), .s_axi_rresp(i_rresp[3:2]), .s_axi_rvalid(i_rvalid[1]),
        .s_axi_rready(i_rready[1])
    );
end else begin : g_no_lsc
    assign r2_d = r1_d; assign r2_u = r1_u; assign r2_t = r1_t; assign r2_l = r1_l; assign r2_v = r1_v;
    assign r1_r = r2_r;
    `D9ISP_I_STUB(1)
end

if (HAS_BNR) begin : g_bnr
    d9isp_bnr #(.PPC(PPC), .BPC(10), .MAX_COLS(MAX_COLS), .URAM(URAM), .TUSER_W(1), .TDEST_W(10),
                .FLUSH_DEFAULT(BNR_FLUSH_DEFAULT)) u_bnr (
        .aclk(isp_clk), .aresetn(isp_aresetn),
        .s_axis_tdata(r2_d), .s_axis_tuser(r2_u), .s_axis_tdest(r2_t), .s_axis_tlast(r2_l),
        .s_axis_tvalid(r2_v), .s_axis_tready(r2_r),
        .m_axis_tdata(r3_d), .m_axis_tuser(r3_u), .m_axis_tdest(r3_t), .m_axis_tlast(r3_l),
        .m_axis_tvalid(r3_v), .m_axis_tready(r3_r),
        .s_axi_awaddr(i_awaddr[7:0]), .s_axi_awvalid(i_awvalid[2]), .s_axi_awready(i_awready[2]),
        .s_axi_wdata(i_wdata), .s_axi_wstrb(i_wstrb), .s_axi_wvalid(i_wvalid[2]), .s_axi_wready(i_wready[2]),
        .s_axi_bresp(i_bresp[5:4]), .s_axi_bvalid(i_bvalid[2]), .s_axi_bready(i_bready[2]),
        .s_axi_araddr(i_araddr[7:0]), .s_axi_arvalid(i_arvalid[2]), .s_axi_arready(i_arready[2]),
        .s_axi_rdata(i_rdata[95:64]), .s_axi_rresp(i_rresp[5:4]), .s_axi_rvalid(i_rvalid[2]),
        .s_axi_rready(i_rready[2])
    );
end else begin : g_no_bnr
    assign r3_d = r2_d; assign r3_u = r2_u; assign r3_t = r2_t; assign r3_l = r2_l; assign r3_v = r2_v;
    assign r2_r = r3_r;
    `D9ISP_I_STUB(2)
end

if (!HAS_SHARP) begin : g_no_sharp_regs
    `D9ISP_I_STUB(8)
end
endgenerate

d9isp_awb #(.PPC(PPC), .BPC(10), .TUSER_W(1), .TDEST_W(10), .BAYER_DEFAULT(BAYER_DEFAULT)) u_awb (
    .aclk(isp_clk), .aresetn(isp_aresetn),
    .s_axis_tdata(r3_d), .s_axis_tuser(r3_u), .s_axis_tdest(r3_t), .s_axis_tlast(r3_l),
    .s_axis_tvalid(r3_v), .s_axis_tready(r3_r),
    .m_axis_tdata(r4_d), .m_axis_tuser(r4_u), .m_axis_tdest(r4_t), .m_axis_tlast(r4_l),
    .m_axis_tvalid(r4_v), .m_axis_tready(r4_r),
    .s_axi_awaddr(i_awaddr[7:0]), .s_axi_awvalid(i_awvalid[3]), .s_axi_awready(i_awready[3]),
    .s_axi_wdata(i_wdata), .s_axi_wstrb(i_wstrb), .s_axi_wvalid(i_wvalid[3]), .s_axi_wready(i_wready[3]),
    .s_axi_bresp(i_bresp[7:6]), .s_axi_bvalid(i_bvalid[3]), .s_axi_bready(i_bready[3]),
    .s_axi_araddr(i_araddr[7:0]), .s_axi_arvalid(i_arvalid[3]), .s_axi_arready(i_arready[3]),
    .s_axi_rdata(i_rdata[127:96]), .s_axi_rresp(i_rresp[7:6]), .s_axi_rvalid(i_rvalid[3]),
    .s_axi_rready(i_rready[3]),
    .irq(awb_irq)
);

d9isp_ae #(.PPC(PPC), .BPC(10), .TUSER_W(1), .TDEST_W(10), .LINES_MAX_DEFAULT(AE_LINES_MAX_DEFAULT),
           .LINES_DEFAULT(AE_LINES_DEFAULT), .AGAIN_MAX_DEFAULT(AE_AGAIN_MAX_DEFAULT)) u_ae (
    .aclk(isp_clk), .aresetn(isp_aresetn),
    .s_axis_tdata(r4_d), .s_axis_tuser(r4_u), .s_axis_tdest(r4_t), .s_axis_tlast(r4_l),
    .s_axis_tvalid(r4_v), .s_axis_tready(r4_r),
    .m_axis_tdata(r5_d), .m_axis_tuser(r5_u), .m_axis_tdest(r5_t), .m_axis_tlast(r5_l),
    .m_axis_tvalid(r5_v), .m_axis_tready(r5_r),
    .s_axi_awaddr(i_awaddr[7:0]), .s_axi_awvalid(i_awvalid[4]), .s_axi_awready(i_awready[4]),
    .s_axi_wdata(i_wdata), .s_axi_wstrb(i_wstrb), .s_axi_wvalid(i_wvalid[4]), .s_axi_wready(i_wready[4]),
    .s_axi_bresp(i_bresp[9:8]), .s_axi_bvalid(i_bvalid[4]), .s_axi_bready(i_bready[4]),
    .s_axi_araddr(i_araddr[7:0]), .s_axi_arvalid(i_arvalid[4]), .s_axi_arready(i_arready[4]),
    .s_axi_rdata(i_rdata[159:128]), .s_axi_rresp(i_rresp[9:8]), .s_axi_rvalid(i_rvalid[4]),
    .s_axi_rready(i_rready[4]),
    .irq(ae_irq)
);

// ================================================================== RGB: demosaic, CCM, gamma LUT, sharpening, scaler
wire [CTW-1:0]   d_d, c_d;
wire [CTW/8-1:0] d_k, d_s, c_k, c_s;
wire             d_u, d_i, d_t, d_l, d_v, d_r;
wire             c_u, c_i, c_t, c_l, c_v, c_r;
wire [OTW-1:0]   g_d, h_d, s_d;
wire [OTW/8-1:0] g_k, g_s, h_k, h_s;
wire             g_u, g_i, g_t, g_l, g_v, g_r;
wire             h_u, h_i, h_t, h_l, h_v, h_r;
wire             s_u, s_l, s_v, s_r;

d9isp_demosaic #(.PPC(PPC), .IN_BPC(10), .BPC(10), .MAX_COLS(MAX_COLS), .IN_TDATA_W(RTW), .TDATA_W(CTW),
                 .TUSER_W(1), .TDEST_W(10), .BAYER_DEFAULT(BAYER_DEFAULT), .URAM(URAM)) u_dmsc (
    .ap_clk(isp_clk), .ap_rst_n(dmsc_resetn & isp_aresetn),
    .s_axis_video_tdata(r5_d), .s_axis_video_tuser(r5_u), .s_axis_video_tdest(r5_t), .s_axis_video_tlast(r5_l),
    .s_axis_video_tvalid(r5_v), .s_axis_video_tready(r5_r),
    .m_axis_video_tdata(d_d), .m_axis_video_tkeep(d_k), .m_axis_video_tstrb(d_s), .m_axis_video_tid(d_i),
    .m_axis_video_tdest(d_t), .m_axis_video_tuser(d_u), .m_axis_video_tlast(d_l), .m_axis_video_tvalid(d_v),
    .m_axis_video_tready(d_r),
    .s_axi_CTRL_awaddr(i_awaddr[5:0]), .s_axi_CTRL_awvalid(i_awvalid[5]), .s_axi_CTRL_awready(i_awready[5]),
    .s_axi_CTRL_wdata(i_wdata), .s_axi_CTRL_wstrb(i_wstrb), .s_axi_CTRL_wvalid(i_wvalid[5]),
    .s_axi_CTRL_wready(i_wready[5]), .s_axi_CTRL_bresp(i_bresp[11:10]), .s_axi_CTRL_bvalid(i_bvalid[5]),
    .s_axi_CTRL_bready(i_bready[5]), .s_axi_CTRL_araddr(i_araddr[5:0]), .s_axi_CTRL_arvalid(i_arvalid[5]),
    .s_axi_CTRL_arready(i_arready[5]), .s_axi_CTRL_rdata(i_rdata[191:160]), .s_axi_CTRL_rresp(i_rresp[11:10]),
    .s_axi_CTRL_rvalid(i_rvalid[5]), .s_axi_CTRL_rready(i_rready[5]),
    .interrupt(dmsc_irq)
);

d9isp_ccm #(.PPC(PPC), .BPC(10), .TUSER_W(1), .TDEST_W(1), .TID_W(1), .BYPASS_DEFAULT(CCM_BYPASS_DEFAULT),
            .M_DEFAULT(CCM_M_DEFAULT), .O_DEFAULT(CCM_O_DEFAULT)) u_ccm (
    .aclk(isp_clk), .aresetn(isp_aresetn),
    .s_axis_tdata(d_d), .s_axis_tkeep(d_k), .s_axis_tstrb(d_s), .s_axis_tuser(d_u), .s_axis_tid(d_i),
    .s_axis_tdest(d_t), .s_axis_tlast(d_l), .s_axis_tvalid(d_v), .s_axis_tready(d_r),
    .m_axis_tdata(c_d), .m_axis_tkeep(c_k), .m_axis_tstrb(c_s), .m_axis_tuser(c_u), .m_axis_tid(c_i),
    .m_axis_tdest(c_t), .m_axis_tlast(c_l), .m_axis_tvalid(c_v), .m_axis_tready(c_r),
    .s_axi_awaddr(i_awaddr[7:0]), .s_axi_awvalid(i_awvalid[6]), .s_axi_awready(i_awready[6]),
    .s_axi_wdata(i_wdata), .s_axi_wstrb(i_wstrb), .s_axi_wvalid(i_wvalid[6]), .s_axi_wready(i_wready[6]),
    .s_axi_bresp(i_bresp[13:12]), .s_axi_bvalid(i_bvalid[6]), .s_axi_bready(i_bready[6]),
    .s_axi_araddr(i_araddr[7:0]), .s_axi_arvalid(i_arvalid[6]), .s_axi_arready(i_arready[6]),
    .s_axi_rdata(i_rdata[223:192]), .s_axi_rresp(i_rresp[13:12]), .s_axi_rvalid(i_rvalid[6]),
    .s_axi_rready(i_rready[6])
);

d9isp_gamma #(.PPC(PPC), .IN_BPC(10), .OUT_BPC(OBPC), .IN_TDATA_W(CTW), .TDATA_W(OTW)) u_gamma (
    .ap_clk(isp_clk), .ap_rst_n(gamma_resetn & isp_aresetn),
    .s_axis_video_tdata(c_d), .s_axis_video_tkeep(c_k), .s_axis_video_tstrb(c_s), .s_axis_video_tuser(c_u),
    .s_axis_video_tid(c_i), .s_axis_video_tdest(c_t), .s_axis_video_tlast(c_l), .s_axis_video_tvalid(c_v),
    .s_axis_video_tready(c_r),
    .m_axis_video_tdata(g_d), .m_axis_video_tkeep(g_k), .m_axis_video_tstrb(g_s), .m_axis_video_tuser(g_u),
    .m_axis_video_tid(g_i), .m_axis_video_tdest(g_t), .m_axis_video_tlast(g_l), .m_axis_video_tvalid(g_v),
    .m_axis_video_tready(g_r),
    .s_axi_CTRL_awaddr(i_awaddr[12:0]), .s_axi_CTRL_awvalid(i_awvalid[7]), .s_axi_CTRL_awready(i_awready[7]),
    .s_axi_CTRL_wdata(i_wdata), .s_axi_CTRL_wstrb(i_wstrb), .s_axi_CTRL_wvalid(i_wvalid[7]),
    .s_axi_CTRL_wready(i_wready[7]), .s_axi_CTRL_bresp(i_bresp[15:14]), .s_axi_CTRL_bvalid(i_bvalid[7]),
    .s_axi_CTRL_bready(i_bready[7]), .s_axi_CTRL_araddr(i_araddr[12:0]), .s_axi_CTRL_arvalid(i_arvalid[7]),
    .s_axi_CTRL_arready(i_arready[7]), .s_axi_CTRL_rdata(i_rdata[255:224]), .s_axi_CTRL_rresp(i_rresp[15:14]),
    .s_axi_CTRL_rvalid(i_rvalid[7]), .s_axi_CTRL_rready(i_rready[7]),
    .interrupt(gamma_irq)
);

generate
if (HAS_SHARP) begin : g_sharp
    d9isp_sharp #(.PPC(PPC), .BPC(OBPC), .MAX_COLS(MAX_COLS), .URAM(URAM), .TUSER_W(1), .TDEST_W(1),
                  .FLUSH_DEFAULT(SHARP_FLUSH_DEFAULT), .TDATA_W(OTW)) u_sharp (
        .aclk(isp_clk), .aresetn(isp_aresetn),
        .s_axis_tdata(g_d), .s_axis_tuser(g_u), .s_axis_tdest(g_t), .s_axis_tlast(g_l),
        .s_axis_tvalid(g_v), .s_axis_tready(g_r),
        .m_axis_tdata(h_d), .m_axis_tuser(h_u), .m_axis_tdest(h_t), .m_axis_tlast(h_l),
        .m_axis_tvalid(h_v), .m_axis_tready(h_r),
        .s_axi_awaddr(i_awaddr[7:0]), .s_axi_awvalid(i_awvalid[8]), .s_axi_awready(i_awready[8]),
        .s_axi_wdata(i_wdata), .s_axi_wstrb(i_wstrb), .s_axi_wvalid(i_wvalid[8]), .s_axi_wready(i_wready[8]),
        .s_axi_bresp(i_bresp[17:16]), .s_axi_bvalid(i_bvalid[8]), .s_axi_bready(i_bready[8]),
        .s_axi_araddr(i_araddr[7:0]), .s_axi_arvalid(i_arvalid[8]), .s_axi_arready(i_arready[8]),
        .s_axi_rdata(i_rdata[287:256]), .s_axi_rresp(i_rresp[17:16]), .s_axi_rvalid(i_rvalid[8]),
        .s_axi_rready(i_rready[8])
    );
    assign h_k = {(OTW/8){1'b1}};
    assign h_s = {(OTW/8){1'b1}};
    assign h_i = 1'b0;
end else begin : g_no_sharp
    assign h_d = g_d; assign h_k = g_k; assign h_s = g_s; assign h_u = g_u; assign h_i = g_i; assign h_t = g_t;
    assign h_l = g_l; assign h_v = g_v; assign g_r = h_r;
end
endgenerate

// Off 2026-12-19 (HAS_SUB_OUT): d9isp_scaler #(.PPC(PPC), .BPC(OBPC), .MAX_COLS(MAX_COLS), .URAM(URAM), .CSC(1),
//     .TDATA_W(OTW), .S_TDATA_W(OTW)) u_scaler (
d9isp_scaler #(.PPC(PPC), .BPC(OBPC), .MAX_COLS(MAX_COLS), .URAM(URAM), .CSC(1), .OUT422(HAS_SUB_OUT),
               .TDATA_W(OTW), .S_TDATA_W(OTW)) u_scaler (
    .aclk_axis(isp_clk), .aclk_ctrl(isp_clk), .aresetn_ctrl(scaler_resetn & isp_aresetn),
    .s_axis_tdata(h_d), .s_axis_tkeep(h_k), .s_axis_tstrb(h_s), .s_axis_tuser(h_u), .s_axis_tid(h_i),
    .s_axis_tdest(h_t), .s_axis_tlast(h_l), .s_axis_tvalid(h_v), .s_axis_tready(h_r),
    .m_axis_tdata(s_d), .m_axis_tkeep(), .m_axis_tstrb(), .m_axis_tuser(s_u), .m_axis_tid(), .m_axis_tdest(),
    .m_axis_tlast(s_l), .m_axis_tvalid(s_v), .m_axis_tready(s_r),
    .s_axi_ctrl_awaddr(i_awaddr[17:0]), .s_axi_ctrl_awvalid(i_awvalid[9]), .s_axi_ctrl_awready(i_awready[9]),
    .s_axi_ctrl_wdata(i_wdata), .s_axi_ctrl_wstrb(i_wstrb), .s_axi_ctrl_wvalid(i_wvalid[9]),
    .s_axi_ctrl_wready(i_wready[9]), .s_axi_ctrl_bresp(i_bresp[19:18]), .s_axi_ctrl_bvalid(i_bvalid[9]),
    .s_axi_ctrl_bready(i_bready[9]), .s_axi_ctrl_araddr(i_araddr[17:0]), .s_axi_ctrl_arvalid(i_arvalid[9]),
    .s_axi_ctrl_arready(i_arready[9]), .s_axi_ctrl_rdata(i_rdata[319:288]), .s_axi_ctrl_rresp(i_rresp[19:18]),
    .s_axi_ctrl_rvalid(i_rvalid[9]), .s_axi_ctrl_rready(i_rready[9])
);

// ================================================================== frame buffer writer, mem_clk
generate
if (HAS_FRMBUF) begin : g_fb
    // stream into the writer's clock
    wire [OTW-1:0] f_d;
    wire           f_u, f_l, f_v, f_r;
    if (MEM_ASYNC) begin : g_cdc
        d9isp_axis_cdc #(.W(OTW + 2), .AW(MEM_FIFO_AW)) u_cdc (
            .s_clk(isp_clk), .s_aresetn(isp_aresetn), .s_data({s_l, s_u, s_d}), .s_valid(s_v), .s_ready(s_r),
            .m_clk(mem_clk), .m_aresetn(mem_aresetn), .m_data({f_l, f_u, f_d}), .m_valid(f_v), .m_ready(f_r)
        );
    end else begin : g_direct
        assign f_d = s_d; assign f_u = s_u; assign f_l = s_l; assign f_v = s_v; assign s_r = f_r;
    end

    // registers into the writer's clock
    wire [6:0]  w_awaddr, w_araddr;
    wire        w_awvalid, w_awready, w_wvalid, w_wready, w_bvalid, w_bready;
    wire        w_arvalid, w_arready, w_rvalid, w_rready;
    wire [31:0] w_wdata, w_rdata;
    wire [3:0]  w_wstrb;
    wire [1:0]  w_bresp, w_rresp;
    if (MEM_LITE_ASYNC) begin : g_lite_cdc
        wire [19:0] w_awaddr20, w_araddr20;
        d9isp_axil_cdc #(.AW(20), .TO_W(TO_X)) u_lite (
            .s_clk(s_axi_aclk), .s_aresetn(s_axi_aresetn),
            .s_axi_awaddr(a_awaddr), .s_axi_awvalid(a_awvalid[3]), .s_axi_awready(a_awready[3]),
            .s_axi_wdata(a_wdata), .s_axi_wstrb(a_wstrb), .s_axi_wvalid(a_wvalid[3]), .s_axi_wready(a_wready[3]),
            .s_axi_bresp(a_bresp[7:6]), .s_axi_bvalid(a_bvalid[3]), .s_axi_bready(a_bready[3]),
            .s_axi_araddr(a_araddr), .s_axi_arvalid(a_arvalid[3]), .s_axi_arready(a_arready[3]),
            .s_axi_rdata(a_rdata[127:96]), .s_axi_rresp(a_rresp[7:6]), .s_axi_rvalid(a_rvalid[3]),
            .s_axi_rready(a_rready[3]),
            .m_clk(mem_clk), .m_aresetn(mem_aresetn),
            .m_axi_awaddr(w_awaddr20), .m_axi_awvalid(w_awvalid), .m_axi_awready(w_awready),
            .m_axi_wdata(w_wdata), .m_axi_wstrb(w_wstrb), .m_axi_wvalid(w_wvalid), .m_axi_wready(w_wready),
            .m_axi_bresp(w_bresp), .m_axi_bvalid(w_bvalid), .m_axi_bready(w_bready),
            .m_axi_araddr(w_araddr20), .m_axi_arvalid(w_arvalid), .m_axi_arready(w_arready),
            .m_axi_rdata(w_rdata), .m_axi_rresp(w_rresp), .m_axi_rvalid(w_rvalid), .m_axi_rready(w_rready)
        );
        assign w_awaddr = w_awaddr20[6:0];
        assign w_araddr = w_araddr20[6:0];
    end else begin : g_lite_direct
        assign w_awaddr = a_awaddr[6:0];    assign w_awvalid = a_awvalid[3];   assign a_awready[3] = w_awready;
        assign w_wdata  = a_wdata;          assign w_wstrb   = a_wstrb;
        assign w_wvalid = a_wvalid[3];      assign a_wready[3] = w_wready;
        assign a_bresp[7:6] = w_bresp;      assign a_bvalid[3] = w_bvalid;     assign w_bready = a_bready[3];
        assign w_araddr = a_araddr[6:0];    assign w_arvalid = a_arvalid[3];   assign a_arready[3] = w_arready;
        assign a_rdata[127:96] = w_rdata;   assign a_rresp[7:6] = w_rresp;
        assign a_rvalid[3] = w_rvalid;      assign w_rready = a_rready[3];
    end

    d9isp_frmbuf_wr #(.PPC(PPC), .BPC(OBPC), .TDATA_W(OTW), .HAS_RGBX10(HAS_RGBX10), .ADDR_W(MEM_ADDR_W)) u_fb (
        .ap_clk(mem_clk), .ap_rst_n(fb_resetn & mem_aresetn), .interrupt(fb_irq),
        .s_axi_CTRL_AWADDR(w_awaddr), .s_axi_CTRL_AWVALID(w_awvalid), .s_axi_CTRL_AWREADY(w_awready),
        .s_axi_CTRL_WDATA(w_wdata), .s_axi_CTRL_WSTRB(w_wstrb), .s_axi_CTRL_WVALID(w_wvalid),
        .s_axi_CTRL_WREADY(w_wready), .s_axi_CTRL_BRESP(w_bresp), .s_axi_CTRL_BVALID(w_bvalid),
        .s_axi_CTRL_BREADY(w_bready), .s_axi_CTRL_ARADDR(w_araddr), .s_axi_CTRL_ARVALID(w_arvalid),
        .s_axi_CTRL_ARREADY(w_arready), .s_axi_CTRL_RDATA(w_rdata), .s_axi_CTRL_RRESP(w_rresp),
        .s_axi_CTRL_RVALID(w_rvalid), .s_axi_CTRL_RREADY(w_rready),
        .s_axis_video_TDATA(f_d), .s_axis_video_TKEEP({(OTW/8){1'b1}}), .s_axis_video_TSTRB({(OTW/8){1'b1}}),
        .s_axis_video_TUSER(f_u), .s_axis_video_TID(1'b0), .s_axis_video_TDEST(1'b0), .s_axis_video_TLAST(f_l),
        .s_axis_video_TVALID(f_v), .s_axis_video_TREADY(f_r),
        .m_axi_mm_video_AWADDR(m_axi_mm_video_awaddr), .m_axi_mm_video_AWLEN(m_axi_mm_video_awlen),
        .m_axi_mm_video_AWSIZE(m_axi_mm_video_awsize), .m_axi_mm_video_AWBURST(m_axi_mm_video_awburst),
        .m_axi_mm_video_AWLOCK(m_axi_mm_video_awlock), .m_axi_mm_video_AWCACHE(m_axi_mm_video_awcache),
        .m_axi_mm_video_AWPROT(m_axi_mm_video_awprot), .m_axi_mm_video_AWQOS(m_axi_mm_video_awqos),
        .m_axi_mm_video_AWREGION(m_axi_mm_video_awregion), .m_axi_mm_video_AWVALID(m_axi_mm_video_awvalid),
        .m_axi_mm_video_AWREADY(m_axi_mm_video_awready), .m_axi_mm_video_WDATA(m_axi_mm_video_wdata),
        .m_axi_mm_video_WSTRB(m_axi_mm_video_wstrb), .m_axi_mm_video_WLAST(m_axi_mm_video_wlast),
        .m_axi_mm_video_WVALID(m_axi_mm_video_wvalid), .m_axi_mm_video_WREADY(m_axi_mm_video_wready),
        .m_axi_mm_video_BRESP(m_axi_mm_video_bresp), .m_axi_mm_video_BVALID(m_axi_mm_video_bvalid),
        .m_axi_mm_video_BREADY(m_axi_mm_video_bready), .m_axi_mm_video_ARADDR(m_axi_mm_video_araddr),
        .m_axi_mm_video_ARLEN(m_axi_mm_video_arlen), .m_axi_mm_video_ARSIZE(m_axi_mm_video_arsize),
        .m_axi_mm_video_ARBURST(m_axi_mm_video_arburst), .m_axi_mm_video_ARLOCK(m_axi_mm_video_arlock),
        .m_axi_mm_video_ARCACHE(m_axi_mm_video_arcache), .m_axi_mm_video_ARPROT(m_axi_mm_video_arprot),
        .m_axi_mm_video_ARQOS(m_axi_mm_video_arqos), .m_axi_mm_video_ARREGION(m_axi_mm_video_arregion),
        .m_axi_mm_video_ARVALID(m_axi_mm_video_arvalid), .m_axi_mm_video_ARREADY(m_axi_mm_video_arready),
        .m_axi_mm_video_RDATA(m_axi_mm_video_rdata), .m_axi_mm_video_RRESP(m_axi_mm_video_rresp),
        .m_axi_mm_video_RLAST(m_axi_mm_video_rlast), .m_axi_mm_video_RVALID(m_axi_mm_video_rvalid),
        .m_axi_mm_video_RREADY(m_axi_mm_video_rready)
    );
    assign m_axis_video_tdata = {OTW{1'b0}};
    assign {m_axis_video_tuser, m_axis_video_tlast, m_axis_video_tvalid} = 3'd0;
end else begin : g_no_fb
    assign m_axis_video_tdata  = s_d;
    assign m_axis_video_tuser  = s_u;
    assign m_axis_video_tlast  = s_l;
    assign m_axis_video_tvalid = s_v;
    assign s_r = m_axis_video_tready;
    assign fb_irq = 1'b0;
    assign {m_axi_mm_video_awaddr, m_axi_mm_video_awlen, m_axi_mm_video_awsize, m_axi_mm_video_awburst} = 77'd0;
    assign {m_axi_mm_video_awlock, m_axi_mm_video_awcache, m_axi_mm_video_awprot, m_axi_mm_video_awqos} = 12'd0;
    assign {m_axi_mm_video_awregion, m_axi_mm_video_awvalid, m_axi_mm_video_wdata} = 133'd0;
    assign {m_axi_mm_video_wstrb, m_axi_mm_video_wlast, m_axi_mm_video_wvalid, m_axi_mm_video_bready} = 19'd0;
    assign {m_axi_mm_video_araddr, m_axi_mm_video_arlen, m_axi_mm_video_arsize, m_axi_mm_video_arburst} = 77'd0;
    assign {m_axi_mm_video_arlock, m_axi_mm_video_arcache, m_axi_mm_video_arprot, m_axi_mm_video_arqos} = 12'd0;
    assign {m_axi_mm_video_arregion, m_axi_mm_video_arvalid, m_axi_mm_video_rready} = 6'd0;
    assign a_awready[3] = 1'b1;  assign a_wready[3] = 1'b1;  assign a_bvalid[3] = 1'b1;  assign a_bresp[7:6] = 2'b11;
    assign a_arready[3] = 1'b1;  assign a_rvalid[3] = 1'b1;  assign a_rresp[7:6] = 2'b11;
    assign a_rdata[127:96] = 32'd0;
end
endgenerate

`undef D9ISP_I_STUB

endmodule
