// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Testbench top: CSI-2 RX stream -> d9isp_awb -> d9isp_ae -> sink.
// The sensor and the Linux driver that answers d9isp_ae's sensor requests are modelled in the cocotb test
// (test_isp.py, class Kernel).
`timescale 1ns/1ps
module tb_d9isp #
(
    parameter PPC = 2,
    parameter BPC = 10
)
(
    input  wire                         aclk,
    input  wire                         aresetn,

    input  wire [((PPC*BPC+7)/8)*8-1:0] s_tdata,
    input  wire                         s_tuser,
    input  wire [9:0]                   s_tdest,
    input  wire                         s_tlast,
    input  wire                         s_tvalid,
    output wire                         s_tready,

    output wire [((PPC*BPC+7)/8)*8-1:0] m_tdata,
    output wire                         m_tuser,
    output wire [9:0]                   m_tdest,
    output wire                         m_tlast,
    output wire                         m_tvalid,
    input  wire                         m_tready,

    input  wire [7:0]  awb_awaddr, input wire awb_awvalid, output wire awb_awready,
    input  wire [31:0] awb_wdata,  input wire [3:0] awb_wstrb, input wire awb_wvalid, output wire awb_wready,
    output wire [1:0]  awb_bresp,  output wire awb_bvalid, input wire awb_bready,
    input  wire [7:0]  awb_araddr, input wire awb_arvalid, output wire awb_arready,
    output wire [31:0] awb_rdata,  output wire [1:0] awb_rresp, output wire awb_rvalid, input wire awb_rready,

    input  wire [7:0]  ae_awaddr,  input wire ae_awvalid, output wire ae_awready,
    input  wire [31:0] ae_wdata,   input wire [3:0] ae_wstrb, input wire ae_wvalid, output wire ae_wready,
    output wire [1:0]  ae_bresp,   output wire ae_bvalid, input wire ae_bready,
    input  wire [7:0]  ae_araddr,  input wire ae_arvalid, output wire ae_arready,
    output wire [31:0] ae_rdata,   output wire [1:0] ae_rresp, output wire ae_rvalid, input wire ae_rready,

    output wire        awb_irq,
    output wire        ae_irq
);

localparam TDATA_W = ((PPC*BPC+7)/8)*8;

wire [TDATA_W-1:0] w_tdata;
wire               w_tuser, w_tlast, w_tvalid, w_tready;
wire [9:0]         w_tdest;

d9isp_awb #(.PPC(PPC), .BPC(BPC)) u_awb (
    .aclk(aclk), .aresetn(aresetn),
    .s_axis_tdata(s_tdata), .s_axis_tuser(s_tuser), .s_axis_tdest(s_tdest),
    .s_axis_tlast(s_tlast), .s_axis_tvalid(s_tvalid), .s_axis_tready(s_tready),
    .m_axis_tdata(w_tdata), .m_axis_tuser(w_tuser), .m_axis_tdest(w_tdest),
    .m_axis_tlast(w_tlast), .m_axis_tvalid(w_tvalid), .m_axis_tready(w_tready),
    .s_axi_awaddr(awb_awaddr), .s_axi_awvalid(awb_awvalid), .s_axi_awready(awb_awready),
    .s_axi_wdata(awb_wdata), .s_axi_wstrb(awb_wstrb), .s_axi_wvalid(awb_wvalid), .s_axi_wready(awb_wready),
    .s_axi_bresp(awb_bresp), .s_axi_bvalid(awb_bvalid), .s_axi_bready(awb_bready),
    .s_axi_araddr(awb_araddr), .s_axi_arvalid(awb_arvalid), .s_axi_arready(awb_arready),
    .s_axi_rdata(awb_rdata), .s_axi_rresp(awb_rresp), .s_axi_rvalid(awb_rvalid), .s_axi_rready(awb_rready),
    .irq(awb_irq)
);

d9isp_ae #(.PPC(PPC), .BPC(BPC)) u_ae (
    .aclk(aclk), .aresetn(aresetn),
    .s_axis_tdata(w_tdata), .s_axis_tuser(w_tuser), .s_axis_tdest(w_tdest),
    .s_axis_tlast(w_tlast), .s_axis_tvalid(w_tvalid), .s_axis_tready(w_tready),
    .m_axis_tdata(m_tdata), .m_axis_tuser(m_tuser), .m_axis_tdest(m_tdest),
    .m_axis_tlast(m_tlast), .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready),
    .s_axi_awaddr(ae_awaddr), .s_axi_awvalid(ae_awvalid), .s_axi_awready(ae_awready),
    .s_axi_wdata(ae_wdata), .s_axi_wstrb(ae_wstrb), .s_axi_wvalid(ae_wvalid), .s_axi_wready(ae_wready),
    .s_axi_bresp(ae_bresp), .s_axi_bvalid(ae_bvalid), .s_axi_bready(ae_bready),
    .s_axi_araddr(ae_araddr), .s_axi_arvalid(ae_arvalid), .s_axi_arready(ae_arready),
    .s_axi_rdata(ae_rdata), .s_axi_rresp(ae_rresp), .s_axi_rvalid(ae_rvalid), .s_axi_rready(ae_rready),
    .irq(ae_irq)
);

endmodule
