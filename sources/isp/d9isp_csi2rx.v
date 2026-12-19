// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// MIPI CSI-2 RX controller on the PPI of AMD's MIPI D-PHY IP (replacement for the controller part of the
// mipi_csi2_rx_subsystem). Plan and decisions: docs/CSI2_RX_PLAN.md.
//
//   PPI (rxbyteclkhs) -> d9isp_csi2_lanes -> d9isp_csi2_pkt -> d9isp_csi2_unpack -> d9isp_afifo -> split -> video_out
//                                                  |                                (video_aclk)
//                                                  +-> events / image info -> d9isp_csi2_regs (lite_aclk) -> irq
//
// video_out is AXI4-Stream video like the subsystem's in VFB mode: PPC pixels per beat, pixel k in
// TDATA[k*PXW +: PXW] (RAW10: 10 bits, YUV422 8-bit: {C, Y}), TUSER[0] SOF, TLAST EOL, TDEST {DT, 2'b00, VC}.
// One data type (DT) is passed (all virtual channels); others are counted and dropped.
// Registers: the subset of the subsystem's controller registers the Linux driver uses (d9isp_csi2_regs.v).
//
// Resets: lite_aresetn and the soft reset (CCR) reset everything; video_aresetn resets the byte and video sides
// (both ends of the line buffer together). The byte clock may stop between bursts (non-continuous clock): its
// reset is asserted asynchronously and released on its own clock, and the video side stays in reset until a
// handshake shows that the byte side has been through its reset (see "Line buffer reset handshake").

module d9isp_csi2rx #
(
    parameter LANES = 4,                       // D-PHY lanes wired (1, 2, 4); active lanes from PCR
    parameter PPC   = 2,                       // pixels per video_out beat (1, 2, 4)
    parameter DT    = 43,                      // data type (integer): 43 = 0x2B RAW10, 42 = 0x2A RAW8, 44 = 0x2C RAW12,
                                               // 30 = 0x1E YUV422 8-bit
    parameter AW    = 11,                      // line buffer: 2^AW words of 4 pixels
    parameter PXW   = (DT == 8'h2A) ? 8 : (DT == 8'h2B) ? 10 : (DT == 8'h2C) ? 12 : 16,
    parameter TDATA_W = ((PPC * PXW + 7) / 8) * 8
)
(
    // ---- D-PHY PPI (names as on the MIPI D-PHY IP). The byte clock and the D-PHY core clock / reset are kept out
    // of the block design's interface inference: as clocks without a bus they would be associated with s_axi
    // and video_out too.
    (* X_INTERFACE_IGNORE = "true" *)
    input  wire               rxbyteclkhs,
    input  wire               cl_stopstate,
    input  wire               cl_rxclkactivehs,
    output wire               cl_enable,
    input  wire [7:0]         dl0_rxdatahs,
    input  wire               dl0_rxvalidhs,
    input  wire               dl0_rxactivehs,
    input  wire               dl0_rxsynchs,
    input  wire               dl0_stopstate,
    input  wire               dl0_errsoths,
    input  wire               dl0_errsotsynchs,
    output wire               dl0_enable,
    output wire               dl0_forcerxmode,
    input  wire [7:0]         dl1_rxdatahs,
    input  wire               dl1_rxvalidhs,
    input  wire               dl1_rxactivehs,
    input  wire               dl1_rxsynchs,
    input  wire               dl1_stopstate,
    input  wire               dl1_errsoths,
    input  wire               dl1_errsotsynchs,
    output wire               dl1_enable,
    output wire               dl1_forcerxmode,
    input  wire [7:0]         dl2_rxdatahs,
    input  wire               dl2_rxvalidhs,
    input  wire               dl2_rxactivehs,
    input  wire               dl2_rxsynchs,
    input  wire               dl2_stopstate,
    input  wire               dl2_errsoths,
    input  wire               dl2_errsotsynchs,
    output wire               dl2_enable,
    output wire               dl2_forcerxmode,
    input  wire [7:0]         dl3_rxdatahs,
    input  wire               dl3_rxvalidhs,
    input  wire               dl3_rxactivehs,
    input  wire               dl3_rxsynchs,
    input  wire               dl3_stopstate,
    input  wire               dl3_errsoths,
    input  wire               dl3_errsotsynchs,
    output wire               dl3_enable,
    output wire               dl3_forcerxmode,

    // ---- D-PHY core reset (video_aresetn, synchronised to the D-PHY core clock, as in the subsystem)
    (* X_INTERFACE_IGNORE = "true" *)
    input  wire               dphy_clk,
    (* X_INTERFACE_IGNORE = "true" *)
    output wire               dphy_core_rst,

    // ---- video
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF video_out, ASSOCIATED_RESET video_aresetn" *)
    input  wire               video_aclk,
    input  wire               video_aresetn,
    output wire [TDATA_W-1:0] video_out_tdata,
    output wire [0:0]         video_out_tuser,
    output wire               video_out_tlast,
    output wire [9:0]         video_out_tdest,
    output wire               video_out_tvalid,
    input  wire               video_out_tready,

    // ---- registers
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi, ASSOCIATED_RESET lite_aresetn" *)
    input  wire               lite_aclk,
    input  wire               lite_aresetn,
    input  wire [7:0]         s_axi_awaddr,
    input  wire               s_axi_awvalid,
    output wire               s_axi_awready,
    input  wire [31:0]        s_axi_wdata,
    input  wire [3:0]         s_axi_wstrb,
    input  wire               s_axi_wvalid,
    output wire               s_axi_wready,
    output wire [1:0]         s_axi_bresp,
    output wire               s_axi_bvalid,
    input  wire               s_axi_bready,
    input  wire [7:0]         s_axi_araddr,
    input  wire               s_axi_arvalid,
    output wire               s_axi_arready,
    output wire [31:0]        s_axi_rdata,
    output wire [1:0]         s_axi_rresp,
    output wire               s_axi_rvalid,
    input  wire               s_axi_rready,
    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 csirxss_csi_irq INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire               csirxss_csi_irq
);

localparam FW = 6 + 4 * PXW;                   // line buffer word
localparam [7:0] DT8 = DT;

// PXW and TDATA_W are parameters only because the port list needs them: a value that does not fit DT (e.g. a
// block design that kept the RAW10 defaults) stops elaboration here
localparam PXW_DT = (DT == 42) ? 8 : (DT == 43) ? 10 : (DT == 44) ? 12 : 16;
generate
if (PXW != PXW_DT || TDATA_W != ((PPC * PXW_DT + 7) / 8) * 8) begin : g_bad_params
    d9isp_csi2rx_PXW_or_TDATA_W_does_not_match_DT u_stop ();
end
endgenerate

// D-PHY lanes stay enabled (the driver keeps the core enabled; ignoring data is done here)
assign cl_enable = 1'b1;
assign {dl3_enable, dl2_enable, dl1_enable, dl0_enable} = 4'b1111;
assign {dl3_forcerxmode, dl2_forcerxmode, dl1_forcerxmode, dl0_forcerxmode} = 4'b0000;

wire [31:0] all_data  = {dl3_rxdatahs, dl2_rxdatahs, dl1_rxdatahs, dl0_rxdatahs};
wire [3:0]  all_valid = {dl3_rxvalidhs, dl2_rxvalidhs, dl1_rxvalidhs, dl0_rxvalidhs};
wire [3:0]  all_act   = {dl3_rxactivehs, dl2_rxactivehs, dl1_rxactivehs, dl0_rxactivehs};
wire [3:0]  all_sync  = {dl3_rxsynchs, dl2_rxsynchs, dl1_rxsynchs, dl0_rxsynchs};
wire [3:0]  all_sot   = {dl3_errsoths, dl2_errsoths, dl1_errsoths, dl0_errsoths};
wire [3:0]  all_sos   = {dl3_errsotsynchs, dl2_errsotsynchs, dl1_errsotsynchs, dl0_errsotsynchs};
wire [3:0]  all_stop  = {dl3_stopstate, dl2_stopstate, dl1_stopstate, dl0_stopstate};

// ------------------------------------------------------------------ resets
wire core_rst;                                 // lite domain register: AXI-Lite reset or soft reset

// each reset source gets its own synchroniser (asserted asynchronously, released on the destination clock);
// the two are combined after synchronisation, in the destination domain
(* ASYNC_REG = "TRUE" *) reg [1:0] bsr = 2'b11, bvr = 2'b11, vsr = 2'b11, vvr = 2'b11;
reg       brst = 1'b1, vrst = 1'b1;
always @(posedge rxbyteclkhs or posedge core_rst)
    if (core_rst) bsr <= 2'b11; else bsr <= {bsr[0], 1'b0};
always @(posedge rxbyteclkhs or negedge video_aresetn)
    if (!video_aresetn) bvr <= 2'b11; else bvr <= {bvr[0], 1'b0};
always @(posedge video_aclk or posedge core_rst)
    if (core_rst) vsr <= 2'b11; else vsr <= {vsr[0], 1'b0};
always @(posedge video_aclk or negedge video_aresetn)
    if (!video_aresetn) vvr <= 2'b11; else vvr <= {vvr[0], 1'b0};

// Line buffer reset handshake. The byte clock may stand still when a reset comes (the driver's soft reset at stream
// start, sensor still off): the write side then resets only when the clock returns. The read side therefore stays in
// reset until the write side has been in reset and has left it again (four-phase: v_req up, b_ack up, v_req down,
// b_ack down); otherwise the two pointers differ after the reset and the read side sends old words.
wire v_src = vsr[1] || vvr[1];
reg  [1:0] v_st  = 2'd1;                       // 0 running, 1 requesting the write side reset, 2 waiting for its end
reg        v_req = 1'b1;
reg        b_ack = 1'b0;
(* ASYNC_REG = "TRUE" *) reg [1:0] b_req_s = 2'b11;
(* ASYNC_REG = "TRUE" *) reg [1:0] v_ack_s = 2'b00;
always @(posedge rxbyteclkhs) begin
    b_req_s <= {b_req_s[0], v_req};
    brst    <= bsr[1] || bvr[1] || b_req_s[1];
    b_ack   <= b_req_s[1] && brst;
end
always @(posedge video_aclk) begin
    v_ack_s <= {v_ack_s[0], b_ack};
    if (v_src)                            v_st <= 2'd1;
    else if (v_st == 2'd1 && v_ack_s[1])  v_st <= 2'd2;
    else if (v_st == 2'd2 && !v_ack_s[1]) v_st <= 2'd0;
    v_req <= v_src || (v_st == 2'd1 && !v_ack_s[1]);
    vrst  <= v_src || (v_st != 2'd0);
end

(* ASYNC_REG = "TRUE" *) reg [1:0] drst_r = 2'b11;
always @(posedge dphy_clk or negedge video_aresetn)
    if (!video_aresetn) drst_r <= 2'b11; else drst_r <= {drst_r[0], 1'b0};
assign dphy_core_rst = drst_r[1];

// ------------------------------------------------------------------ configuration into the byte domain
wire       cfg_en_l;
wire [2:0] cfg_lanes_l;
(* ASYNC_REG = "TRUE" *) reg [3:0] cfg_s1, cfg_s2;
always @(posedge rxbyteclkhs) begin
    cfg_s1 <= {cfg_en_l, cfg_lanes_l};
    cfg_s2 <= cfg_s1;
end
wire       b_en    = cfg_s2[3];
wire [2:0] b_lanes = (cfg_s2[2:0] > LANES) ? LANES : cfg_s2[2:0];

// ------------------------------------------------------------------ byte domain
wire        w_valid, w_first, burst_end;
wire [31:0] w_data;

d9isp_csi2_lanes #(.LANES(LANES)) u_lanes (
    .clk(rxbyteclkhs), .rst(brst), .cfg_lanes(b_lanes),
    .rxdatahs(all_data[8*LANES-1:0]), .rxvalidhs(all_valid[LANES-1:0]),
    .rxactivehs(all_act[LANES-1:0]), .rxsynchs(all_sync[LANES-1:0]),
    .w_valid(w_valid), .w_data(w_data), .w_first(w_first), .burst_end(burst_end)
);

wire        ls_valid, p_valid, p_last, p_abort, fs_valid;
wire [15:0] ls_wc;
wire [1:0]  ls_vc, fs_vc, fe_vc;
wire [31:0] p_data;
wire [2:0]  p_n;
wire        ev_fe, ev_lpkt, ev_ecc1, ev_ecc2, ev_crc, ev_wcc, ev_dataid, ev_gsp, ev_slbf;
wire [3:0]  ev_flvl, ev_fsync;
wire [23:0] gsp_word;
wire [63:0] vc_lines, vc_bytes;
wire [23:0] vc_dt;

d9isp_csi2_pkt u_pkt (
    .clk(rxbyteclkhs), .rst(brst), .en(b_en), .cfg_dt(DT8[5:0]),
    .w_valid(w_valid), .w_data(w_data), .w_first(w_first), .burst_end(burst_end),
    .ls_valid(ls_valid), .ls_wc(ls_wc), .ls_vc(ls_vc),
    .p_valid(p_valid), .p_data(p_data), .p_n(p_n), .p_last(p_last), .p_abort(p_abort),
    .fs_valid(fs_valid), .fs_vc(fs_vc),
    .ev_fe(ev_fe), .fe_vc(fe_vc), .ev_lpkt(ev_lpkt), .ev_ecc1(ev_ecc1), .ev_ecc2(ev_ecc2), .ev_crc(ev_crc), .ev_wcc(ev_wcc),
    .ev_dataid(ev_dataid), .ev_flvl(ev_flvl), .ev_fsync(ev_fsync), .ev_gsp(ev_gsp), .gsp_word(gsp_word),
    .vc_lines(vc_lines), .vc_bytes(vc_bytes), .vc_dt(vc_dt)
);

wire          f_wr;
wire [FW-1:0] f_data;
wire [AW:0]   wfree;

d9isp_csi2_unpack #(.DT(DT), .AW(AW)) u_unpack (
    .clk(rxbyteclkhs), .rst(brst), .en(b_en),
    .ls_valid(ls_valid), .ls_wc(ls_wc), .ls_vc(ls_vc),
    .p_valid(p_valid), .p_data(p_data), .p_n(p_n), .p_last(p_last), .p_abort(p_abort),
    .fs_valid(fs_valid), .fs_vc(fs_vc), .fe_valid(ev_fe), .fe_vc(fe_vc),
    .wfree(wfree), .f_wr(f_wr), .f_data(f_data), .ev_slbf(ev_slbf)
);

// events -> toggles, image information and short packets -> snapshots (read by the register block).
// The toggles are not reset: the register block takes every change as an event, so clearing them would report each
// toggle that was 1 as a new one. In reset they only stop changing.
reg  [15:0]      ev_t = 16'd0;
reg  [LANES-1:0] sot_t = {LANES{1'b0}}, sos_t = {LANES{1'b0}};
reg              info_t = 1'b0, gsp_t = 1'b0;
reg  [151:0]     info_snap;
reg  [23:0]      gsp_snap;
reg  [LANES-1:0] sot_r, sos_r;
always @(posedge rxbyteclkhs) begin
    sot_r <= all_sot[LANES-1:0];
    sos_r <= all_sos[LANES-1:0];
    if (!brst) begin
        ev_t  <= ev_t ^ {ev_fsync, ev_flvl, ev_slbf, ev_dataid, ev_wcc, ev_crc, ev_ecc2, ev_ecc1, ev_lpkt, ev_fe};
        sot_t <= sot_t ^ sot_r;
        sos_t <= sos_t ^ sos_r;
        if (ev_fe) begin
            info_snap <= {vc_dt, vc_bytes, vc_lines};
            info_t    <= ~info_t;
        end
        if (ev_gsp) begin
            gsp_snap <= gsp_word;
            gsp_t    <= ~gsp_t;
        end
    end
end

// ------------------------------------------------------------------ line buffer
wire [FW-1:0] q_data;
wire          q_valid, q_ready;

d9isp_afifo #(.W(FW), .AW(AW)) u_fifo (
    .wclk(rxbyteclkhs), .wrst(brst), .wr(f_wr), .wdata(f_data), .wfree(wfree),
    .rclk(video_aclk), .rrst(vrst), .m_data(q_data), .m_valid(q_valid), .m_ready(q_ready)
);

// ------------------------------------------------------------------ video side: 4-pixel words -> PPC beats
localparam NB = 4 / PPC;                       // beats per full word
wire [1:0] q_vc   = q_data[FW-1 -: 2];
wire       q_sof  = q_data[FW-3];
wire       q_eol  = q_data[FW-4];
wire [1:0] q_cnt1 = q_data[FW-5 -: 2];         // pixels - 1
wire [4*PXW-1:0] q_px = q_data[4*PXW-1:0];
wire [1:0] q_last_beat = (PPC == 4) ? 2'd0 : (PPC == 2) ? {1'b0, q_cnt1[1]} : q_cnt1;

reg  [1:0] beat;
wire       o_ready;
wire       o_fire = q_valid && o_ready;
wire       q_done = (beat == q_last_beat);
assign q_ready = o_ready && q_done;

always @(posedge video_aclk) begin
    if (vrst)        beat <= 2'd0;
    else if (o_fire) beat <= q_done ? 2'd0 : beat + 2'd1;
end

wire [PPC*PXW-1:0] o_px   = q_px[beat * PPC * PXW +: PPC * PXW];
wire [TDATA_W-1:0] o_data = o_px;              // zero padding above PPC * PXW bits
wire               o_sof  = q_sof && (beat == 2'd0);
wire               o_eol  = q_eol && q_done;
wire [9:0]         o_dest = {DT8[5:0], 2'b00, q_vc};

d9isp_axis_in #(.W(TDATA_W + 12)) u_out (
    .clk(video_aclk), .rst(vrst),
    .s_data({o_data, o_sof, o_eol, o_dest}), .s_valid(q_valid), .s_ready(o_ready),
    .m_data({video_out_tdata, video_out_tuser, video_out_tlast, video_out_tdest}),
    .m_valid(video_out_tvalid), .m_ready(video_out_tready)
);

// ------------------------------------------------------------------ registers
d9isp_csi2_regs #(.LANES(LANES)) u_regs (
    .clk(lite_aclk), .rstn(lite_aresetn),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .irq(csirxss_csi_irq),
    .cfg_en(cfg_en_l), .core_rst(core_rst), .cfg_lanes(cfg_lanes_l),
    .ev_t(ev_t), .sot_t(sot_t), .sotsync_t(sos_t),
    .info_t(info_t), .vc_info(info_snap), .gsp_t(gsp_t), .gsp_word(gsp_snap),
    .cl_stop(cl_stopstate), .dl_stop(all_stop[LANES-1:0])
);

endmodule
