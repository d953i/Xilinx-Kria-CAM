// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// CSI-2 RX registers (AXI-Lite clock domain), part of d9isp_csi2rx.
//
// The subset of the AMD MIPI CSI-2 RX Subsystem controller registers that the Linux driver xilinx-csi2rxss
// (linux-xlnx 6.18) uses, at the same offsets, so the driver and the device tree stay as they are:
//   0x00 CCR      [0] enable, [1] soft reset
//   0x04 PCR      [1:0] active lanes - 1, [4:3] max lanes - 1 (RO)
//   0x10 CSR      [31:16] long packet count, [3] SP FIFO full, [2] SP FIFO not empty, [1] line buffer full
//                 (sticky until soft reset), [0] RIPCD: soft reset in progress (16 clocks after SOFTRESET is set,
//                 independent of the sensor clock: the driver polls it with SOFTRESET still set)
//   0x20 GIER     [0] global interrupt enable
//   0x24 ISR      write 1 to clear: [31] frame received, [22] word count corruption, [21] incorrect lane
//                 configuration, [20] SP FIFO full, [19] SP FIFO not empty (set while not empty), [18] line buffer
//                 full (line dropped), [17] stop state, [13] SoT error, [12] SoT sync error, [11] ECC 2-bit,
//                 [10] ECC 1-bit (corrected), [9] CRC, [8] data ID, [7..0] VC3..VC0 frame sync / frame level
//   0x28 IER      same bits
//   0x30 SPKTR    generic short packet FIFO (16 deep), read pops: [23:8] data, [7:6] VC, [5:0] DT
//   0x34 VCXR     0 (no VC extension)
//   0x3C CLKINFR  [1] clock lane stop state
//   0x40+4n DLxINFR  lane n: [5] stop state, [1] SoT error, [0] SoT sync error (sticky until soft reset)
//   0x60+8v VCxINF1  VC v: [31:16] lines of the last frame, [15:0] word count of its last long packet
//   0x64+8v VCxINF2  VC v: [5:0] data type of the last long packet
// Byte clock events cross as toggles (the byte clock may stop between bursts); the per-VC information and short
// packets cross as snapshots with a toggle.

module d9isp_csi2_regs #
(
    parameter LANES = 4
)
(
    input  wire              clk,              // AXI-Lite clock
    input  wire              rstn,

    input  wire [7:0]        s_axi_awaddr,
    input  wire              s_axi_awvalid,
    output wire              s_axi_awready,
    input  wire [31:0]       s_axi_wdata,
    input  wire [3:0]        s_axi_wstrb,
    input  wire              s_axi_wvalid,
    output wire              s_axi_wready,
    output wire [1:0]        s_axi_bresp,
    output wire              s_axi_bvalid,
    input  wire              s_axi_bready,
    input  wire [7:0]        s_axi_araddr,
    input  wire              s_axi_arvalid,
    output wire              s_axi_arready,
    output wire [31:0]       s_axi_rdata,
    output wire [1:0]        s_axi_rresp,
    output wire              s_axi_rvalid,
    input  wire              s_axi_rready,
    output wire              irq,

    output reg               cfg_en,
    output reg               core_rst,         // soft reset (or AXI-Lite reset) for the byte / video sides
    output reg  [2:0]        cfg_lanes,

    // from the byte clock domain: toggles (flip once per event)
    input  wire [15:0]       ev_t,             // see EV_* below
    input  wire [LANES-1:0]  sot_t,
    input  wire [LANES-1:0]  sotsync_t,
    input  wire              info_t,           // vc_info changed (frame end)
    input  wire [151:0]      vc_info,          // {dt 4x6, bytes 4x16, lines 4x16}
    input  wire              gsp_t,            // generic short packet in gsp_word
    input  wire [23:0]       gsp_word,
    // asynchronous D-PHY levels
    input  wire              cl_stop,
    input  wire [LANES-1:0]  dl_stop
);

localparam EV_FE = 0, EV_LPKT = 1, EV_ECC1 = 2, EV_ECC2 = 3, EV_CRC = 4, EV_WCC = 5, EV_DATAID = 6, EV_SLBF = 7;
// 8..11 frame level VC0..3, 12..15 frame sync VC0..3

// ------------------------------------------------------------------ synchronisers
(* ASYNC_REG = "TRUE" *) reg [15:0] ev_s1, ev_s2;
(* ASYNC_REG = "TRUE" *) reg [LANES-1:0] sot_s1, sot_s2, sos_s1, sos_s2;
(* ASYNC_REG = "TRUE" *) reg info_s1, info_s2, gsp_s1, gsp_s2;
(* ASYNC_REG = "TRUE" *) reg cl_s1, cl_s2;
(* ASYNC_REG = "TRUE" *) reg [LANES-1:0] dl_s1, dl_s2;
reg [15:0]      ev_s3;
reg [LANES-1:0] sot_s3, sos_s3;
reg             info_s3, gsp_s3;

always @(posedge clk) begin
    ev_s1 <= ev_t;        ev_s2 <= ev_s1;      ev_s3 <= ev_s2;
    sot_s1 <= sot_t;      sot_s2 <= sot_s1;    sot_s3 <= sot_s2;
    sos_s1 <= sotsync_t;  sos_s2 <= sos_s1;    sos_s3 <= sos_s2;
    info_s1 <= info_t;    info_s2 <= info_s1;  info_s3 <= info_s2;
    gsp_s1 <= gsp_t;      gsp_s2 <= gsp_s1;    gsp_s3 <= gsp_s2;
    cl_s1 <= cl_stop;     cl_s2 <= cl_s1;
    dl_s1 <= dl_stop;     dl_s2 <= dl_s1;
end

wire [15:0]      ev     = ev_s2 ^ ev_s3;
wire [LANES-1:0] ev_sot = sot_s2 ^ sot_s3;
wire [LANES-1:0] ev_sos = sos_s2 ^ sos_s3;
wire             ev_info = info_s2 ^ info_s3;
wire             ev_gsp  = gsp_s2 ^ gsp_s3;

// ------------------------------------------------------------------ register bus
wire        wr_en;
wire [5:0]  wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_data;

d9isp_axil_regs #(.AW(8)) u_axil (
    .clk(clk), .rstn(rstn),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb),
    .rd_idx(rd_idx), .rd_data(rd_data)
);

reg rd_cap;                                    // the read data is captured this cycle (d9isp_axil_regs rd_pend)
always @(posedge clk) rd_cap <= rstn && s_axi_arvalid && s_axi_arready;

// ------------------------------------------------------------------ registers
reg         c_srst, gie;
reg  [1:0]  c_act;
reg  [4:0]  rip_cnt;
reg  [31:0] isr, ier;
reg  [15:0] pktcnt;
reg         slbf;
reg  [LANES-1:0] l_sot, l_sos;
reg  [151:0] info;
reg         cl_prev_stop;

// short packet FIFO
reg  [23:0] spf [0:15];
reg  [4:0]  sp_wp, sp_rp;
wire        sp_ne   = (sp_wp != sp_rp);
wire        sp_full = (sp_wp - sp_rp) == 5'd16;
wire        sp_pop  = rd_cap && (rd_idx == 6'd12) && sp_ne;

wire        ripcd = c_srst && (rip_cnt != 5'd16);
assign irq       = gie && |(isr & ier);

// signals that cross into the byte / video domains: registered here (no logic in front of their synchronisers)
always @(posedge clk) begin
    core_rst  <= !rstn || c_srst;
    cfg_lanes <= (c_act == 2'd3) ? 3'd4 : (c_act == 2'd1) ? 3'd2 : 3'd1;
end

// generic short packet: the byte-domain snapshot is captured into flops first (clock-enable crossing)
reg  [23:0] gsp_cap;
reg         gsp_new;
always @(posedge clk) begin
    gsp_new <= ev_gsp;
    if (ev_gsp) gsp_cap <= gsp_word;
end

wire [1:0]  max_l   = (LANES >= 4) ? 2'd3 : (LANES >= 2) ? 2'd1 : 2'd0;
wire        all_stop = cl_s2 && &dl_s2;

integer i;
always @(posedge clk) begin
    if (!rstn) begin
        cfg_en <= 1'b0; c_srst <= 1'b0; gie <= 1'b0; c_act <= max_l;
        rip_cnt <= 5'd0; isr <= 32'd0; ier <= 32'd0; pktcnt <= 16'd0; slbf <= 1'b0;
        l_sot <= {LANES{1'b0}}; l_sos <= {LANES{1'b0}}; info <= 152'd0; cl_prev_stop <= 1'b0;
        sp_wp <= 5'd0; sp_rp <= 5'd0;
    end else begin
        // soft reset: RIPCD for 16 clocks, the core side stays in reset while SOFTRESET is set
        if (!c_srst)                  rip_cnt <= 5'd0;
        else if (rip_cnt != 5'd16)    rip_cnt <= rip_cnt + 5'd1;

        if (ev_info) info <= vc_info;
        if (ev[EV_LPKT]) pktcnt <= pktcnt + 16'd1;
        if (ev[EV_SLBF]) slbf   <= 1'b1;
        l_sot <= l_sot | ev_sot;
        l_sos <= l_sos | ev_sos;
        cl_prev_stop <= all_stop;

        // short packet FIFO
        if (gsp_new && !sp_full) begin
            spf[sp_wp[3:0]] <= gsp_cap;
            sp_wp <= sp_wp + 5'd1;
        end
        if (sp_pop) sp_rp <= sp_rp + 5'd1;

        // interrupt status: write 1 to clear, events set (setting wins)
        if (wr_en && wr_idx == 6'd9) isr <= isr & ~wr_data;
        if (ev[EV_FE])     isr[31] <= 1'b1;
        if (ev[EV_WCC])    isr[22] <= 1'b1;
        if (gsp_new && sp_full) isr[20] <= 1'b1;
        if (sp_ne)         isr[19] <= 1'b1;
        if (ev[EV_SLBF])   isr[18] <= 1'b1;
        if (all_stop && !cl_prev_stop) isr[17] <= 1'b1;
        if (|ev_sot)       isr[13] <= 1'b1;
        if (|ev_sos)       isr[12] <= 1'b1;
        if (ev[EV_ECC2])   isr[11] <= 1'b1;
        if (ev[EV_ECC1])   isr[10] <= 1'b1;
        if (ev[EV_CRC])    isr[9]  <= 1'b1;
        if (ev[EV_DATAID]) isr[8]  <= 1'b1;
        for (i = 0; i < 4; i = i + 1) begin
            if (ev[8 + i])  isr[2*i]     <= 1'b1;  // frame level
            if (ev[12 + i]) isr[2*i + 1] <= 1'b1;  // frame sync
        end

        if (wr_en) begin
            case (wr_idx)
            6'd0: begin
                cfg_en <= wr_data[0];
                c_srst <= wr_data[1];
            end
            6'd1: begin
                c_act <= wr_data[1:0];
                if (wr_data[1:0] > max_l || wr_data[1:0] == 2'd2) isr[21] <= 1'b1;   // 3 lanes not supported
            end
            6'd8:  gie <= wr_data[0];
            6'd10: ier <= wr_data;
            default: ;
            endcase
        end

        if (c_srst) begin                            // soft reset clears the sticky status
            slbf  <= 1'b0;
            l_sot <= {LANES{1'b0}};
            l_sos <= {LANES{1'b0}};
            sp_wp <= 5'd0;
            sp_rp <= 5'd0;
            pktcnt <= 16'd0;
        end
    end
end

always @(*) begin
    rd_data = 32'd0;
    case (rd_idx)
    6'd0:  rd_data = {30'd0, c_srst, cfg_en};
    6'd1:  rd_data = {27'd0, max_l, 1'b0, c_act};
    6'd4:  rd_data = {pktcnt, 12'd0, sp_full, sp_ne, slbf, ripcd};
    6'd8:  rd_data = {31'd0, gie};
    6'd9:  rd_data = isr;
    6'd10: rd_data = ier;
    6'd12: rd_data = sp_ne ? {8'd0, spf[sp_rp[3:0]]} : 32'd0;
    6'd15: rd_data = {30'd0, cl_s2, 1'b0};
    default: begin
        if (rd_idx >= 6'd16 && rd_idx < 6'd16 + LANES)
            rd_data = {26'd0, dl_s2[rd_idx - 6'd16], 3'd0, l_sot[rd_idx - 6'd16], l_sos[rd_idx - 6'd16]};
        else if (rd_idx >= 6'd24 && rd_idx < 6'd32) begin
            if (!rd_idx[0])
                rd_data = {info[16*(rd_idx[2:1]) +: 16], info[64 + 16*(rd_idx[2:1]) +: 16]};
            else
                rd_data = {26'd0, info[128 + 6*(rd_idx[2:1]) +: 6]};
        end
    end
    endcase
end

endmodule
