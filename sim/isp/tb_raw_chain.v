// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Raw front end as a chain, as the IAS1 pipeline of the block design: d9isp_csi2rx -> d9isp_dpc -> d9isp_lsc -> d9isp_bnr ->
// d9isp_demosaic -> d9isp_sharp, for what only shows between the cores (stalls that run back into the receiver's line
// buffer, the frame ends of the three 5x5 windows in a row). d9isp_awb / d9isp_ae after the BNR and d9isp_ccm /
// d9isp_gamma before the sharpening, which the design has too, are left out: pixel pipelines without frame-end logic.
// Sensor side: D-PHY PPI; behind the sharpening: m_tready of the test. LSC, BNR and sharpening are bypassed out of reset
// (same flow, same latency); the BNR's registers are written by the test (FLUSH, BYPASS), the sharpening keeps its reset
// FLUSH.

module tb_raw_chain #
(
    parameter PPC   = 2,
    parameter AW    = 12,                       // receiver line buffer: 2^AW words of 4 pixels
    parameter FLUSH = 16384                     // idle clocks that end a frame in d9isp_dpc (d9isp_bnr: its register)
)
(
    input  wire        rxbyteclkhs, cl_stopstate, cl_rxclkactivehs, dphy_clk,
    input  wire [7:0]  dl0_rxdatahs, dl1_rxdatahs, dl2_rxdatahs, dl3_rxdatahs,
    input  wire        dl0_rxvalidhs, dl0_rxactivehs, dl0_rxsynchs, dl0_stopstate, dl0_errsoths, dl0_errsotsynchs,
    input  wire        dl1_rxvalidhs, dl1_rxactivehs, dl1_rxsynchs, dl1_stopstate, dl1_errsoths, dl1_errsotsynchs,
    input  wire        dl2_rxvalidhs, dl2_rxactivehs, dl2_rxsynchs, dl2_stopstate, dl2_errsoths, dl2_errsotsynchs,
    input  wire        dl3_rxvalidhs, dl3_rxactivehs, dl3_rxsynchs, dl3_stopstate, dl3_errsoths, dl3_errsotsynchs,

    input  wire        video_aclk, video_aresetn,
    output wire        m_tvalid, m_tuser, m_tlast,
    input  wire        m_tready,

    input  wire        lite_aclk, lite_aresetn,             // registers of the receiver
    input  wire [7:0]  s_axi_awaddr, s_axi_araddr,
    input  wire        s_axi_awvalid, s_axi_wvalid, s_axi_bready, s_axi_arvalid, s_axi_rready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    output wire        s_axi_awready, s_axi_wready, s_axi_bvalid, s_axi_arready, s_axi_rvalid,
    output wire [1:0]  s_axi_bresp, s_axi_rresp,
    output wire [31:0] s_axi_rdata,

    input  wire [5:0]  dm_awaddr,                           // registers of the demosaic (write only here), video clock
    input  wire        dm_awvalid, dm_wvalid,
    input  wire [31:0] dm_wdata,
    output wire        dm_awready, dm_wready,

    input  wire [7:0]  bn_awaddr,                           // registers of d9isp_bnr (write only here), video clock
    input  wire        bn_awvalid, bn_wvalid,
    input  wire [31:0] bn_wdata,
    output wire        bn_awready, bn_wready,

    output wire [15:0] dpc_rows,                            // rows of d9isp_dpc's last frame
    output wire [31:0] dpc_frames,
    output wire        dpc_late,                            // STATUS.LATE: lines dropped after a flush
    output wire [15:0] bnr_rows,
    output wire [31:0] bnr_frames,
    output wire        bnr_late,
    output wire [15:0] shp_rows,
    output wire [31:0] shp_frames,
    output wire        shp_late
);

localparam TW = ((PPC * 10 + 7) / 8) * 8;
wire [TW-1:0] r_d, p_d, l_d, n_d;
wire          r_u, r_l, r_v, r_r, p_u, p_l, p_v, p_r, l_u, l_l, l_v, l_r, n_u, n_l, n_v, n_r;
wire [9:0]    r_dest, p_dest, l_dest, n_dest;
localparam DW = ((3 * PPC * 10 + 7) / 8) * 8;
wire [DW-1:0] d_d;
wire          d_u, d_l, d_v, d_r;

d9isp_csi2rx #(.PPC(PPC), .DT(43), .AW(AW)) u_csi (
    .rxbyteclkhs(rxbyteclkhs), .cl_stopstate(cl_stopstate), .cl_rxclkactivehs(cl_rxclkactivehs), .cl_enable(),
    .dl0_rxdatahs(dl0_rxdatahs), .dl0_rxvalidhs(dl0_rxvalidhs), .dl0_rxactivehs(dl0_rxactivehs),
    .dl0_rxsynchs(dl0_rxsynchs), .dl0_stopstate(dl0_stopstate), .dl0_errsoths(dl0_errsoths),
    .dl0_errsotsynchs(dl0_errsotsynchs), .dl0_enable(), .dl0_forcerxmode(),
    .dl1_rxdatahs(dl1_rxdatahs), .dl1_rxvalidhs(dl1_rxvalidhs), .dl1_rxactivehs(dl1_rxactivehs),
    .dl1_rxsynchs(dl1_rxsynchs), .dl1_stopstate(dl1_stopstate), .dl1_errsoths(dl1_errsoths),
    .dl1_errsotsynchs(dl1_errsotsynchs), .dl1_enable(), .dl1_forcerxmode(),
    .dl2_rxdatahs(dl2_rxdatahs), .dl2_rxvalidhs(dl2_rxvalidhs), .dl2_rxactivehs(dl2_rxactivehs),
    .dl2_rxsynchs(dl2_rxsynchs), .dl2_stopstate(dl2_stopstate), .dl2_errsoths(dl2_errsoths),
    .dl2_errsotsynchs(dl2_errsotsynchs), .dl2_enable(), .dl2_forcerxmode(),
    .dl3_rxdatahs(dl3_rxdatahs), .dl3_rxvalidhs(dl3_rxvalidhs), .dl3_rxactivehs(dl3_rxactivehs),
    .dl3_rxsynchs(dl3_rxsynchs), .dl3_stopstate(dl3_stopstate), .dl3_errsoths(dl3_errsoths),
    .dl3_errsotsynchs(dl3_errsotsynchs), .dl3_enable(), .dl3_forcerxmode(),
    .dphy_clk(dphy_clk), .dphy_core_rst(),
    .video_aclk(video_aclk), .video_aresetn(video_aresetn),
    .video_out_tdata(r_d), .video_out_tuser(r_u), .video_out_tlast(r_l), .video_out_tdest(r_dest),
    .video_out_tvalid(r_v), .video_out_tready(r_r),
    .lite_aclk(lite_aclk), .lite_aresetn(lite_aresetn),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .csirxss_csi_irq()
);

d9isp_dpc #(.PPC(PPC), .FLUSH_DEFAULT(FLUSH)) u_dpc (
    .aclk(video_aclk), .aresetn(video_aresetn),
    .s_axis_tdata(r_d), .s_axis_tuser(r_u), .s_axis_tdest(r_dest), .s_axis_tlast(r_l),
    .s_axis_tvalid(r_v), .s_axis_tready(r_r),
    .m_axis_tdata(p_d), .m_axis_tuser(p_u), .m_axis_tdest(p_dest), .m_axis_tlast(p_l),
    .m_axis_tvalid(p_v), .m_axis_tready(p_r),
    .s_axi_awaddr(8'd0), .s_axi_awvalid(1'b0), .s_axi_awready(), .s_axi_wdata(32'd0), .s_axi_wstrb(4'd0),
    .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1),
    .s_axi_araddr(8'd0), .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(),
    .s_axi_rready(1'b1)
);
assign dpc_rows   = u_dpc.size_h;
assign dpc_frames = u_dpc.frame_cnt;
assign dpc_late   = u_dpc.st_late;

d9isp_lsc #(.PPC(PPC)) u_lsc (
    .aclk(video_aclk), .aresetn(video_aresetn),
    .s_axis_tdata(p_d), .s_axis_tuser(p_u), .s_axis_tdest(p_dest), .s_axis_tlast(p_l),
    .s_axis_tvalid(p_v), .s_axis_tready(p_r),
    .m_axis_tdata(l_d), .m_axis_tuser(l_u), .m_axis_tdest(l_dest), .m_axis_tlast(l_l),
    .m_axis_tvalid(l_v), .m_axis_tready(l_r),
    .s_axi_awaddr(15'd0), .s_axi_awvalid(1'b0), .s_axi_awready(), .s_axi_wdata(32'd0), .s_axi_wstrb(4'd0),
    .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1),
    .s_axi_araddr(15'd0), .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(),
    .s_axi_rready(1'b1)
);

d9isp_bnr #(.PPC(PPC)) u_bnr (
    .aclk(video_aclk), .aresetn(video_aresetn),
    .s_axis_tdata(l_d), .s_axis_tuser(l_u), .s_axis_tdest(l_dest), .s_axis_tlast(l_l),
    .s_axis_tvalid(l_v), .s_axis_tready(l_r),
    .m_axis_tdata(n_d), .m_axis_tuser(n_u), .m_axis_tdest(n_dest), .m_axis_tlast(n_l),
    .m_axis_tvalid(n_v), .m_axis_tready(n_r),
    .s_axi_awaddr(bn_awaddr), .s_axi_awvalid(bn_awvalid), .s_axi_awready(bn_awready), .s_axi_wdata(bn_wdata),
    .s_axi_wstrb(4'hF), .s_axi_wvalid(bn_wvalid), .s_axi_wready(bn_wready), .s_axi_bresp(), .s_axi_bvalid(),
    .s_axi_bready(1'b1),
    .s_axi_araddr(8'd0), .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(),
    .s_axi_rready(1'b1)
);
assign bnr_rows   = u_bnr.size_h;
assign bnr_frames = u_bnr.frame_cnt;
assign bnr_late   = u_bnr.st_late;

d9isp_demosaic #(.PPC(PPC), .TDEST_W(10)) u_dmsc (
    .ap_clk(video_aclk), .ap_rst_n(video_aresetn),
    .s_axis_video_tdata(n_d), .s_axis_video_tuser(n_u), .s_axis_video_tdest(n_dest), .s_axis_video_tlast(n_l),
    .s_axis_video_tvalid(n_v), .s_axis_video_tready(n_r),
    .m_axis_video_tdata(d_d), .m_axis_video_tkeep(), .m_axis_video_tstrb(), .m_axis_video_tid(), .m_axis_video_tdest(),
    .m_axis_video_tuser(d_u), .m_axis_video_tlast(d_l), .m_axis_video_tvalid(d_v),
    .m_axis_video_tready(d_r),
    .s_axi_CTRL_awaddr(dm_awaddr), .s_axi_CTRL_awvalid(dm_awvalid), .s_axi_CTRL_awready(dm_awready),
    .s_axi_CTRL_wdata(dm_wdata), .s_axi_CTRL_wstrb(4'hF), .s_axi_CTRL_wvalid(dm_wvalid),
    .s_axi_CTRL_wready(dm_wready), .s_axi_CTRL_bresp(), .s_axi_CTRL_bvalid(), .s_axi_CTRL_bready(1'b1),
    .s_axi_CTRL_araddr(6'd0), .s_axi_CTRL_arvalid(1'b0), .s_axi_CTRL_arready(), .s_axi_CTRL_rdata(),
    .s_axi_CTRL_rresp(), .s_axi_CTRL_rvalid(), .s_axi_CTRL_rready(1'b1),
    .interrupt()
);

d9isp_sharp #(.PPC(PPC), .BPC(10), .TDEST_W(1)) u_shp (
    .aclk(video_aclk), .aresetn(video_aresetn),
    .s_axis_tdata(d_d), .s_axis_tuser(d_u), .s_axis_tdest(1'b0), .s_axis_tlast(d_l),
    .s_axis_tvalid(d_v), .s_axis_tready(d_r),
    .m_axis_tdata(), .m_axis_tuser(m_tuser), .m_axis_tdest(), .m_axis_tlast(m_tlast),
    .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready),
    .s_axi_awaddr(8'd0), .s_axi_awvalid(1'b0), .s_axi_awready(), .s_axi_wdata(32'd0), .s_axi_wstrb(4'd0),
    .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1),
    .s_axi_araddr(8'd0), .s_axi_arvalid(1'b0), .s_axi_arready(), .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(),
    .s_axi_rready(1'b1)
);
assign shp_rows   = u_shp.size_h;
assign shp_frames = u_shp.frame_cnt;
assign shp_late   = u_shp.st_late;

endmodule
