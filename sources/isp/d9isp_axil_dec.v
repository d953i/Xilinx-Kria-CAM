// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// AXI4-Lite address decoder for d9isp_top: one slave port, N master ports, one transaction at a time (register
// access only). Port i takes the addresses with (addr & MASK[i]) == BASE[i] (the first match), port DEF the
// addresses no port matches (DEF >= N: none, DECERR). Address, write data and strobes are shared by the master
// ports; VALID / READY / responses are per port. Everything registered: a write takes AW and W together, issues
// both to the port, waits for B and answers; reads likewise. A read waiting next to a write goes first if the
// last transaction was a write (no starvation with one master that alternates).
//
// Timeout (TO_W > 0): a port that has not answered 2^TO_W clocks after the request (a block held in reset or reset
// under the transaction by its reset-gpio: its answer is gone) gets the request withdrawn and the master SLVERR (read
// data 0); timeout[i] is set and stays set until rstn. A port that answers after that has its late B / R taken as the
// answer of its next transaction: a port is expected to answer within a few clocks or never (review R22).

module d9isp_axil_dec #
(
    parameter            N    = 2,
    parameter            AW   = 20,
    parameter [N*AW-1:0] BASE = {N*AW{1'b0}},
    parameter [N*AW-1:0] MASK = {N*AW{1'b0}},
    parameter            DEF  = N,
    parameter            TO_W = 16              // timeout 2^TO_W clocks, 0 none
)
(
    input  wire              clk,
    input  wire              rstn,
    output reg  [N-1:0]      timeout,           // sticky: the port timed out

    input  wire [AW-1:0]     s_axi_awaddr,
    input  wire              s_axi_awvalid,
    output reg               s_axi_awready,
    input  wire [31:0]       s_axi_wdata,
    input  wire [3:0]        s_axi_wstrb,
    input  wire              s_axi_wvalid,
    output reg               s_axi_wready,
    output reg  [1:0]        s_axi_bresp,
    output reg               s_axi_bvalid,
    input  wire              s_axi_bready,
    input  wire [AW-1:0]     s_axi_araddr,
    input  wire              s_axi_arvalid,
    output reg               s_axi_arready,
    output reg  [31:0]       s_axi_rdata,
    output reg  [1:0]        s_axi_rresp,
    output reg               s_axi_rvalid,
    input  wire              s_axi_rready,

    output wire [AW-1:0]     m_axi_awaddr,
    output reg  [N-1:0]      m_axi_awvalid,
    input  wire [N-1:0]      m_axi_awready,
    output reg  [31:0]       m_axi_wdata,
    output reg  [3:0]        m_axi_wstrb,
    output reg  [N-1:0]      m_axi_wvalid,
    input  wire [N-1:0]      m_axi_wready,
    input  wire [2*N-1:0]    m_axi_bresp,
    input  wire [N-1:0]      m_axi_bvalid,
    output reg  [N-1:0]      m_axi_bready,
    output wire [AW-1:0]     m_axi_araddr,
    output reg  [N-1:0]      m_axi_arvalid,
    input  wire [N-1:0]      m_axi_arready,
    input  wire [32*N-1:0]   m_axi_rdata,
    input  wire [2*N-1:0]    m_axi_rresp,
    input  wire [N-1:0]      m_axi_rvalid,
    output reg  [N-1:0]      m_axi_rready
);

localparam [1:0] DECERR = 2'b11, SLVERR = 2'b10;
localparam       TCW     = (TO_W > 0) ? TO_W + 1 : 1;
localparam       HAS_DEF = (DEF < N) ? 1 : 0;
localparam       DEF_I   = (DEF < N) ? DEF : 0;     // (a valid index also without a default port)
localparam [2:0] S_IDLE = 3'd0, S_W = 3'd1, S_B = 3'd2, S_BRESP = 3'd3, S_AR = 3'd4, S_R = 3'd5, S_RRESP = 3'd6;

function [N-1:0] decode;
    input [AW-1:0] a;
    integer i;
    reg     found;
    begin
        decode = {N{1'b0}};
        found  = 1'b0;
        for (i = 0; i < N; i = i + 1) begin
            if (!found && i != DEF && (a & MASK[i*AW +: AW]) == BASE[i*AW +: AW]) begin
                decode[i] = 1'b1;
                found     = 1'b1;
            end
        end
        if (!found && HAS_DEF)
            decode[DEF_I] = 1'b1;
    end
endfunction

reg  [2:0]    st;
reg  [AW-1:0] addr;
reg  [N-1:0]  sel;
reg           last_wr;
wire [N-1:0]  dec_aw = decode(s_axi_awaddr);
wire [N-1:0]  dec_ar = decode(s_axi_araddr);
wire [N-1:0]  aw_left = m_axi_awvalid & ~m_axi_awready;
wire [N-1:0]  w_left  = m_axi_wvalid & ~m_axi_wready;
wire [N-1:0]  ar_left = m_axi_arvalid & ~m_axi_arready;
reg  [TCW-1:0] to_cnt;                          // clocks since the request; MSB: timed out
wire          waiting = (st == S_W) || (st == S_B) || (st == S_AR) || (st == S_R);
wire          to_hit  = (TO_W > 0) && to_cnt[TCW-1] && waiting;

assign m_axi_awaddr = addr;
assign m_axi_araddr = addr;

// response of the selected port (one-hot select)
reg [1:0]  sel_bresp, sel_rresp;
reg [31:0] sel_rdata;
integer k;
always @(*) begin
    sel_bresp = 2'b00;
    sel_rresp = 2'b00;
    sel_rdata = 32'd0;
    for (k = 0; k < N; k = k + 1) begin
        if (sel[k]) begin
            sel_bresp = sel_bresp | m_axi_bresp[2*k +: 2];
            sel_rresp = sel_rresp | m_axi_rresp[2*k +: 2];
            sel_rdata = sel_rdata | m_axi_rdata[32*k +: 32];
        end
    end
end

always @(posedge clk) begin
    s_axi_awready <= 1'b0;
    s_axi_wready  <= 1'b0;
    s_axi_arready <= 1'b0;
    if (!rstn) begin
        st            <= S_IDLE;
        sel           <= {N{1'b0}};
        last_wr       <= 1'b0;
        m_axi_awvalid <= {N{1'b0}};
        m_axi_wvalid  <= {N{1'b0}};
        m_axi_bready  <= {N{1'b0}};
        m_axi_arvalid <= {N{1'b0}};
        m_axi_rready  <= {N{1'b0}};
        s_axi_bvalid  <= 1'b0;
        s_axi_rvalid  <= 1'b0;
        s_axi_bresp   <= 2'b00;
        s_axi_rresp   <= 2'b00;
        s_axi_rdata   <= 32'd0;
        timeout       <= {N{1'b0}};
        to_cnt        <= {TCW{1'b0}};
    end else begin
        to_cnt <= waiting ? to_cnt + 1'b1 : {TCW{1'b0}};
        case (st)
        S_IDLE:
            if (s_axi_awvalid && s_axi_wvalid && !(s_axi_arvalid && last_wr)) begin
                s_axi_awready <= 1'b1;
                s_axi_wready  <= 1'b1;
                addr          <= s_axi_awaddr;
                m_axi_wdata   <= s_axi_wdata;
                m_axi_wstrb   <= s_axi_wstrb;
                sel           <= dec_aw;
                last_wr       <= 1'b1;
                if (|dec_aw) begin
                    m_axi_awvalid <= dec_aw;
                    m_axi_wvalid  <= dec_aw;
                    st            <= S_W;
                end else begin
                    s_axi_bresp  <= DECERR;
                    s_axi_bvalid <= 1'b1;
                    st           <= S_BRESP;
                end
            end else if (s_axi_arvalid) begin
                s_axi_arready <= 1'b1;
                addr          <= s_axi_araddr;
                sel           <= dec_ar;
                last_wr       <= 1'b0;
                if (|dec_ar) begin
                    m_axi_arvalid <= dec_ar;
                    st            <= S_AR;
                end else begin
                    s_axi_rdata  <= 32'd0;
                    s_axi_rresp  <= DECERR;
                    s_axi_rvalid <= 1'b1;
                    st           <= S_RRESP;
                end
            end
        S_W: begin
            m_axi_awvalid <= aw_left;
            m_axi_wvalid  <= w_left;
            if (!(|aw_left) && !(|w_left)) begin
                m_axi_bready <= sel;
                st           <= S_B;
            end
        end
        S_B:
            if (|(m_axi_bvalid & m_axi_bready)) begin
                m_axi_bready <= {N{1'b0}};
                s_axi_bresp  <= sel_bresp;
                s_axi_bvalid <= 1'b1;
                st           <= S_BRESP;
            end
        S_BRESP:
            if (s_axi_bready) begin
                s_axi_bvalid <= 1'b0;
                st           <= S_IDLE;
            end
        S_AR: begin
            m_axi_arvalid <= ar_left;
            if (!(|ar_left)) begin
                m_axi_rready <= sel;
                st           <= S_R;
            end
        end
        S_R:
            if (|(m_axi_rvalid & m_axi_rready)) begin
                m_axi_rready <= {N{1'b0}};
                s_axi_rdata  <= sel_rdata;
                s_axi_rresp  <= sel_rresp;
                s_axi_rvalid <= 1'b1;
                st           <= S_RRESP;
            end
        S_RRESP:
            if (s_axi_rready) begin
                s_axi_rvalid <= 1'b0;
                st           <= S_IDLE;
            end
        default: st <= S_IDLE;
        endcase
        // no answer: withdraw the request, SLVERR (overrides the states above)
        if (to_hit) begin
            m_axi_awvalid <= {N{1'b0}};
            m_axi_wvalid  <= {N{1'b0}};
            m_axi_bready  <= {N{1'b0}};
            m_axi_arvalid <= {N{1'b0}};
            m_axi_rready  <= {N{1'b0}};
            timeout       <= timeout | sel;
            if (st == S_W || st == S_B) begin
                s_axi_bresp  <= SLVERR;
                s_axi_bvalid <= 1'b1;
                st           <= S_BRESP;
            end else begin
                s_axi_rdata  <= 32'd0;
                s_axi_rresp  <= SLVERR;
                s_axi_rvalid <= 1'b1;
                st           <= S_RRESP;
            end
        end
    end
end

endmodule
