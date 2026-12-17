// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Testbench top: RGB video stream -> d9isp_ccm -> sink (test_ccm.py)
`timescale 1ns/1ps
module tb_d9isp_ccm #
(
    parameter PPC = 2,
    parameter BPC = 10,
    parameter BYPASS_DEFAULT = 1,
    parameter [143:0] M_DEFAULT = 144'h0400_0000_0000_0000_0400_0000_0000_0000_0400,
    parameter [35:0]  O_DEFAULT = 36'h000_000_000
)
(
    input  wire                           aclk,
    input  wire                           aresetn,

    input  wire [((3*PPC*BPC+7)/8)*8-1:0] s_tdata,
    input  wire [((3*PPC*BPC+7)/8)-1:0]   s_tkeep,
    input  wire [((3*PPC*BPC+7)/8)-1:0]   s_tstrb,
    input  wire                           s_tuser,
    input  wire                           s_tid,
    input  wire                           s_tdest,
    input  wire                           s_tlast,
    input  wire                           s_tvalid,
    output wire                           s_tready,

    output wire [((3*PPC*BPC+7)/8)*8-1:0] m_tdata,
    output wire [((3*PPC*BPC+7)/8)-1:0]   m_tkeep,
    output wire [((3*PPC*BPC+7)/8)-1:0]   m_tstrb,
    output wire                           m_tuser,
    output wire                           m_tid,
    output wire                           m_tdest,
    output wire                           m_tlast,
    output wire                           m_tvalid,
    input  wire                           m_tready,

    input  wire [7:0]  ccm_awaddr, input wire ccm_awvalid, output wire ccm_awready,
    input  wire [31:0] ccm_wdata,  input wire [3:0] ccm_wstrb, input wire ccm_wvalid, output wire ccm_wready,
    output wire [1:0]  ccm_bresp,  output wire ccm_bvalid, input wire ccm_bready,
    input  wire [7:0]  ccm_araddr, input wire ccm_arvalid, output wire ccm_arready,
    output wire [31:0] ccm_rdata,  output wire [1:0] ccm_rresp, output wire ccm_rvalid, input wire ccm_rready
);

d9isp_ccm #(.PPC(PPC), .BPC(BPC), .BYPASS_DEFAULT(BYPASS_DEFAULT), .M_DEFAULT(M_DEFAULT), .O_DEFAULT(O_DEFAULT)) u_ccm (
    .aclk(aclk), .aresetn(aresetn),
    .s_axis_tdata(s_tdata), .s_axis_tkeep(s_tkeep), .s_axis_tstrb(s_tstrb), .s_axis_tuser(s_tuser),
    .s_axis_tid(s_tid), .s_axis_tdest(s_tdest), .s_axis_tlast(s_tlast), .s_axis_tvalid(s_tvalid),
    .s_axis_tready(s_tready),
    .m_axis_tdata(m_tdata), .m_axis_tkeep(m_tkeep), .m_axis_tstrb(m_tstrb), .m_axis_tuser(m_tuser),
    .m_axis_tid(m_tid), .m_axis_tdest(m_tdest), .m_axis_tlast(m_tlast), .m_axis_tvalid(m_tvalid),
    .m_axis_tready(m_tready),
    .s_axi_awaddr(ccm_awaddr), .s_axi_awvalid(ccm_awvalid), .s_axi_awready(ccm_awready),
    .s_axi_wdata(ccm_wdata), .s_axi_wstrb(ccm_wstrb), .s_axi_wvalid(ccm_wvalid), .s_axi_wready(ccm_wready),
    .s_axi_bresp(ccm_bresp), .s_axi_bvalid(ccm_bvalid), .s_axi_bready(ccm_bready),
    .s_axi_araddr(ccm_araddr), .s_axi_arvalid(ccm_arvalid), .s_axi_arready(ccm_arready),
    .s_axi_rdata(ccm_rdata), .s_axi_rresp(ccm_rresp), .s_axi_rvalid(ccm_rvalid), .s_axi_rready(ccm_rready)
);

endmodule
