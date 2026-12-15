// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// AXI4-Lite slave -> simple register bus.
//
// One outstanding write and one outstanding read. Writes are accepted when
// both AW and W are valid; wr_en pulses for one cycle with the word index.
// Reads present rd_idx to the parent, which returns rd_data combinationally;
// it is registered into RDATA one cycle later.
module d9isp_axil_regs #
(
    parameter AW = 8                       // byte address width (2^AW bytes)
)
(
    input  wire          clk,
    input  wire          rstn,

    input  wire [AW-1:0] s_axi_awaddr,
    input  wire          s_axi_awvalid,
    output reg           s_axi_awready,
    input  wire [31:0]   s_axi_wdata,
    input  wire [3:0]    s_axi_wstrb,
    input  wire          s_axi_wvalid,
    output reg           s_axi_wready,
    output wire [1:0]    s_axi_bresp,
    output reg           s_axi_bvalid,
    input  wire          s_axi_bready,
    input  wire [AW-1:0] s_axi_araddr,
    input  wire          s_axi_arvalid,
    output reg           s_axi_arready,
    output reg  [31:0]   s_axi_rdata,
    output wire [1:0]    s_axi_rresp,
    output reg           s_axi_rvalid,
    input  wire          s_axi_rready,

    output reg           wr_en,
    output reg  [AW-3:0] wr_idx,
    output reg  [31:0]   wr_data,
    output reg  [3:0]    wr_strb,
    output reg  [AW-3:0] rd_idx,
    input  wire [31:0]   rd_data
);

assign s_axi_bresp = 2'b00;
assign s_axi_rresp = 2'b00;

reg rd_pend;

always @(posedge clk) begin
    if (!rstn) begin
        s_axi_awready <= 1'b0;
        s_axi_wready  <= 1'b0;
        s_axi_bvalid  <= 1'b0;
        s_axi_arready <= 1'b0;
        s_axi_rvalid  <= 1'b0;
        s_axi_rdata   <= 32'd0;
        rd_pend       <= 1'b0;
        wr_en         <= 1'b0;
        wr_idx        <= {(AW-2){1'b0}};
        wr_data       <= 32'd0;
        wr_strb       <= 4'd0;
        rd_idx        <= {(AW-2){1'b0}};
    end else begin
        // ---- write channel ----
        wr_en <= 1'b0;
        if (s_axi_awready) begin
            // AW and W handshakes complete in this cycle
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;
            s_axi_bvalid  <= 1'b1;
            wr_en         <= 1'b1;
            wr_idx        <= s_axi_awaddr[AW-1:2];
            wr_data       <= s_axi_wdata;
            wr_strb       <= s_axi_wstrb;
        end else if (s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid) begin
            s_axi_awready <= 1'b1;
            s_axi_wready  <= 1'b1;
        end
        if (s_axi_bvalid && s_axi_bready)
            s_axi_bvalid <= 1'b0;

        // ---- read channel ----
        if (s_axi_arready) begin
            s_axi_arready <= 1'b0;
            rd_pend       <= 1'b1;
        end else if (s_axi_arvalid && !s_axi_rvalid && !rd_pend) begin
            s_axi_arready <= 1'b1;
            rd_idx        <= s_axi_araddr[AW-1:2];
        end
        if (rd_pend) begin
            rd_pend      <= 1'b0;
            s_axi_rdata  <= rd_data;
            s_axi_rvalid <= 1'b1;
        end
        if (s_axi_rvalid && s_axi_rready)
            s_axi_rvalid <= 1'b0;
    end
end

endmodule
