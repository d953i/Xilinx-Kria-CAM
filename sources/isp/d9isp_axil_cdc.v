// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// AXI4-Lite clock domain crossing for d9isp_top (register access only, one transaction at a time; the clocks are
// unrelated). The slave side takes a write (AW and W together) or a read into hold registers and toggles req; the
// master side sees the toggle through two ASYNC_REG flops, issues the transaction from the hold registers (stable
// until the answer comes back), keeps the response in its own hold registers and toggles ack; the slave side sees
// ack the same way and answers. The hold registers cross as quasi-static data: datapath-only maximum delay of the
// shorter clock period (constraints/d9isp_top.tcl), far less than the two synchroniser stages they lead by.
// Resets: each side's reset also resets the other side (through a synchroniser), so the toggles always restart
// together; a transaction cut by a reset gets no answer (as with the AMD clock converter).

module d9isp_axil_cdc #
(
    parameter AW = 20
)
(
    input  wire          s_clk,
    input  wire          s_aresetn,
    input  wire [AW-1:0] s_axi_awaddr,
    input  wire          s_axi_awvalid,
    output reg           s_axi_awready,
    input  wire [31:0]   s_axi_wdata,
    input  wire [3:0]    s_axi_wstrb,
    input  wire          s_axi_wvalid,
    output reg           s_axi_wready,
    output reg  [1:0]    s_axi_bresp,
    output reg           s_axi_bvalid,
    input  wire          s_axi_bready,
    input  wire [AW-1:0] s_axi_araddr,
    input  wire          s_axi_arvalid,
    output reg           s_axi_arready,
    output reg  [31:0]   s_axi_rdata,
    output reg  [1:0]    s_axi_rresp,
    output reg           s_axi_rvalid,
    input  wire          s_axi_rready,

    input  wire          m_clk,
    input  wire          m_aresetn,
    output wire [AW-1:0] m_axi_awaddr,
    output reg           m_axi_awvalid,
    input  wire          m_axi_awready,
    output wire [31:0]   m_axi_wdata,
    output wire [3:0]    m_axi_wstrb,
    output reg           m_axi_wvalid,
    input  wire          m_axi_wready,
    input  wire [1:0]    m_axi_bresp,
    input  wire          m_axi_bvalid,
    output reg           m_axi_bready,
    output wire [AW-1:0] m_axi_araddr,
    output reg           m_axi_arvalid,
    input  wire          m_axi_arready,
    input  wire [31:0]   m_axi_rdata,
    input  wire [1:0]    m_axi_rresp,
    input  wire          m_axi_rvalid,
    output reg           m_axi_rready
);

// ------------------------------------------------------------------ resets (each side also in the other's reset)
(* ASYNC_REG = "TRUE" *) reg [1:0] m_rst_in_s = 2'b11;
(* ASYNC_REG = "TRUE" *) reg [1:0] s_rst_in_m = 2'b11;
always @(posedge s_clk) m_rst_in_s <= {m_rst_in_s[0], ~m_aresetn};
always @(posedge m_clk) s_rst_in_m <= {s_rst_in_m[0], ~s_aresetn};
wire s_rst = ~s_aresetn | m_rst_in_s[1];
wire m_rst = ~m_aresetn | s_rst_in_m[1];

// ------------------------------------------------------------------ slave side
reg          h_wr;                  // hold registers, slave clock -> master side
reg [AW-1:0] h_addr;
reg [31:0]   h_wdata;
reg [3:0]    h_wstrb;
reg          req_t;
reg [1:0]    r_resp;                // hold registers, master clock -> slave side
reg [31:0]   r_rdata;
reg          ack_t;
(* ASYNC_REG = "TRUE" *) reg ack_s1, ack_s2;
(* ASYNC_REG = "TRUE" *) reg req_s1, req_s2;

localparam [1:0] SS_IDLE = 2'd0, SS_WAIT = 2'd1, SS_RESP = 2'd2;
reg [1:0] sst;

always @(posedge s_clk) begin
    ack_s1 <= ack_t;
    ack_s2 <= ack_s1;
    s_axi_awready <= 1'b0;
    s_axi_wready  <= 1'b0;
    s_axi_arready <= 1'b0;
    if (s_rst) begin
        sst          <= SS_IDLE;
        req_t        <= 1'b0;
        h_wr         <= 1'b0;
        s_axi_bvalid <= 1'b0;
        s_axi_rvalid <= 1'b0;
        s_axi_bresp  <= 2'b00;
        s_axi_rresp  <= 2'b00;
        s_axi_rdata  <= 32'd0;
    end else begin
        case (sst)
        SS_IDLE:
            if (ack_s2 == req_t) begin      // (also waits out a toggle still on its way after a reset)
                if (s_axi_awvalid && s_axi_wvalid && !(s_axi_arvalid && h_wr)) begin
                    s_axi_awready <= 1'b1;
                    s_axi_wready  <= 1'b1;
                    h_wr          <= 1'b1;
                    h_addr        <= s_axi_awaddr;
                    h_wdata       <= s_axi_wdata;
                    h_wstrb       <= s_axi_wstrb;
                    req_t         <= ~req_t;
                    sst           <= SS_WAIT;
                end else if (s_axi_arvalid) begin
                    s_axi_arready <= 1'b1;
                    h_wr          <= 1'b0;
                    h_addr        <= s_axi_araddr;
                    req_t         <= ~req_t;
                    sst           <= SS_WAIT;
                end
            end
        SS_WAIT:
            if (ack_s2 == req_t) begin
                if (h_wr) begin
                    s_axi_bresp  <= r_resp;
                    s_axi_bvalid <= 1'b1;
                end else begin
                    s_axi_rresp  <= r_resp;
                    s_axi_rdata  <= r_rdata;
                    s_axi_rvalid <= 1'b1;
                end
                sst <= SS_RESP;
            end
        SS_RESP:
            if ((s_axi_bvalid && s_axi_bready) || (s_axi_rvalid && s_axi_rready)) begin
                s_axi_bvalid <= 1'b0;
                s_axi_rvalid <= 1'b0;
                sst          <= SS_IDLE;
            end
        default: sst <= SS_IDLE;
        endcase
    end
end

// ------------------------------------------------------------------ master side
assign m_axi_awaddr = h_addr;
assign m_axi_araddr = h_addr;
assign m_axi_wdata  = h_wdata;
assign m_axi_wstrb  = h_wstrb;

localparam [1:0] MS_IDLE = 2'd0, MS_ADDR = 2'd1, MS_RESP = 2'd2;
reg [1:0] mst;

always @(posedge m_clk) begin
    req_s1 <= req_t;
    req_s2 <= req_s1;
    if (m_rst) begin
        mst           <= MS_IDLE;
        ack_t         <= 1'b0;
        m_axi_awvalid <= 1'b0;
        m_axi_wvalid  <= 1'b0;
        m_axi_bready  <= 1'b0;
        m_axi_arvalid <= 1'b0;
        m_axi_rready  <= 1'b0;
        r_resp        <= 2'b00;
        r_rdata       <= 32'd0;
    end else begin
        case (mst)
        MS_IDLE:
            if (req_s2 != ack_t) begin
                m_axi_awvalid <= h_wr;
                m_axi_wvalid  <= h_wr;
                m_axi_arvalid <= ~h_wr;
                mst           <= MS_ADDR;
            end
        MS_ADDR: begin
            if (m_axi_awready) m_axi_awvalid <= 1'b0;
            if (m_axi_wready)  m_axi_wvalid  <= 1'b0;
            if (m_axi_arready) m_axi_arvalid <= 1'b0;
            if ((!m_axi_awvalid || m_axi_awready) && (!m_axi_wvalid || m_axi_wready) &&
                (!m_axi_arvalid || m_axi_arready)) begin
                m_axi_bready <= h_wr;
                m_axi_rready <= ~h_wr;
                mst          <= MS_RESP;
            end
        end
        MS_RESP:
            if (m_axi_bvalid && m_axi_bready) begin
                m_axi_bready <= 1'b0;
                r_resp       <= m_axi_bresp;
                ack_t        <= ~ack_t;
                mst          <= MS_IDLE;
            end else if (m_axi_rvalid && m_axi_rready) begin
                m_axi_rready <= 1'b0;
                r_resp       <= m_axi_rresp;
                r_rdata      <= m_axi_rdata;
                ack_t        <= ~ack_t;
                mst          <= MS_IDLE;
            end
        default: mst <= MS_IDLE;
        endcase
    end
end

endmodule
