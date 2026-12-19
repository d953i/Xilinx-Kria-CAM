// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Auto Exposure for a raw Bayer AXI4-Stream (after AWB, before demosaic).
//
// Statistics (per frame, inside the ROI): sum and count of all Bayer pixels
// (mean ~ (R + 2G + B) / 4) and the number of pixels >= SAT_TH.
//
// Control (once every PERIOD frames, computed at the next frame start):
//   E      = total exposure, unsigned Q.10 in "sensor lines x analog gain x digital gain"
//   E_tgt  = L * A * TARGET / mean        (L = lines, A = analog gain in effect; 1 if not
//                                          controlled; the statistics are taken before the
//                                          digital gain of this block)
//            limited to 7/8 E when more than count >> SAT_SHIFT pixels saturate, and to E (no increase) while
//            more than count >> (SAT_SHIFT + 1) do (hysteresis: a scene just over the upper threshold does not
//            alternate between backing off and brightening again)
//   E     += (E_tgt - E) >> SPEED,  clamped to [Lmin * Amin * Gmin, Lmax * Amax * Gmax]
//   no update (CONVERGED) while |mean_out - TARGET| <= TOL and highlights are not over the upper threshold, or
//   while the image is darker than TARGET but held by the lower threshold. mean_out (MEAN_OUT) is the mean after
//   this block's digital gain of the frame the statistics come from: the output the target is meant for (the
//   statistics themselves are taken before the gain).
//
// SENSOR = 0: E is the digital gain applied by this block (Q6.10).
// SENSOR = 1: E is split, in this order of preference, into
//   - sensor integration lines: floor(E) within [Lmin, Lmax],
//   - with AGAIN, sensor analog gain: G = E / lines within [Amin, Amax],
//   - a residual digital gain G / A, A being the analog gain the sensor really gets (a sensor step at or
//     below G), applied DELAY frames later so that it lands on the same frame as the new sensor exposure.
//
// This block does not talk to the sensor. When the lines or the analog gain change it posts a sensor request
// (REQ, REQ_AGAIN; STATUS.REQ, interrupt with CTRL.REQ_IRQ) and software, the d9isp-ae Linux driver, sets
// them on the sensor through the sensor's own driver. Software answers through APPLY with the values it sets
// (lines within the sensor driver's exposure range, the analog gain rounded down to a sensor step); the
// residual digital gain is worked out from that answer. Without an answer within REQ_TMO frames the request
// lapses (STATUS.TMO) and the requested values count as applied. SYNC tells the block the sensor's values when
// something else changed them (the sensor driver at a mode change, a user): they become the values in effect, a
// pending request stays pending, and the next frame recomputes E from them. A write to LINES_LIMIT or AGAIN_LIMIT
// (new sensor ranges) makes the next frame split the unchanged E again within the new limits.
// Manual mode (AUTO = 0) requests MAN_LINES / MAN_AGAIN whenever they differ from the last request.
//
// BYPASS (0x78) bit 0: from the next SOF the video leaves unmodified (raw TDATA,
// TUSER/TDEST/TLAST as received, same latency), and from now on the control loop
// stops and no sensor request is posted (auto or manual); statistics keep
// running. Clearing it resynchronises E from the values in effect and requests both
// the integration time and the analog gain again on the next update.
//
// Gains are unsigned Q6.10 (0x0400 = 1.0). Register map: docs/ISP_AE_AWB.md.
module d9isp_ae #
(
    parameter PPC              = 2,
    parameter BPC              = 10,
    parameter TUSER_W          = 1,
    parameter TDEST_W          = 10,
    parameter ENABLE_DEFAULT   = 1,
    parameter AUTO_DEFAULT     = 1,
    parameter TARGET_DEFAULT   = 256,      // mean target, pixel units (25% of RAW10)
    parameter LINES_MAX_DEFAULT = 3149,    // Lmax out of reset (the Linux driver sets the sensor's exposure range)
    parameter LINES_DEFAULT    = 3118,     // integration lines in effect out of reset
    parameter AGAIN_MAX_DEFAULT = 16'h1F00,// Amax out of reset (the Linux driver sets the sensor's gain range)
    parameter AGAIN_DEFAULT    = 1,        // CTRL.AGAIN out of reset: 1 = analog gain requested from the sensor,
                                           //    0 = lines and digital gain only
    parameter BYPASS_DEFAULT  = 1         // 1: bypassed out of reset (video raw, no sensor requests)
                                           //    until software clears BYPASS
)
(
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axis:m_axis:s_axi, ASSOCIATED_RESET aresetn" *)
    input  wire                                aclk,
    input  wire                                aresetn,

    input  wire [((PPC*BPC+7)/8)*8-1:0]        s_axis_tdata,
    input  wire [TUSER_W-1:0]                  s_axis_tuser,
    input  wire [TDEST_W-1:0]                  s_axis_tdest,
    input  wire                                s_axis_tlast,
    input  wire                                s_axis_tvalid,
    output wire                                s_axis_tready,

    output wire [((PPC*BPC+7)/8)*8-1:0]        m_axis_tdata,
    output wire [TUSER_W-1:0]                  m_axis_tuser,
    output wire [TDEST_W-1:0]                  m_axis_tdest,
    output wire                                m_axis_tlast,
    output wire                                m_axis_tvalid,
    input  wire                                m_axis_tready,

    input  wire [7:0]                          s_axi_awaddr,
    input  wire                                s_axi_awvalid,
    output wire                                s_axi_awready,
    input  wire [31:0]                         s_axi_wdata,
    input  wire [3:0]                          s_axi_wstrb,
    input  wire                                s_axi_wvalid,
    output wire                                s_axi_wready,
    output wire [1:0]                          s_axi_bresp,
    output wire                                s_axi_bvalid,
    input  wire                                s_axi_bready,
    input  wire [7:0]                          s_axi_araddr,
    input  wire                                s_axi_arvalid,
    output wire                                s_axi_arready,
    output wire [31:0]                         s_axi_rdata,
    output wire [1:0]                          s_axi_rresp,
    output wire                                s_axi_rvalid,
    input  wire                                s_axi_rready,

    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire                                irq
);

localparam TDATA_W = ((PPC*BPC+7)/8)*8;
localparam GW      = 16;
localparam GF      = 10;
localparam [GW-1:0]  ONE    = 16'h0400;
localparam [31:0]    ID     = 32'h41455F32;     // "AE_2": sensor requests (no I2C writer)
localparam [BPC-1:0] PMAX   = {BPC{1'b1}};
localparam [BPC-1:0] TGT_D  = TARGET_DEFAULT;
localparam [BPC-1:0] SAT_D  = PMAX - 8;
localparam [15:0]    LMAX_D = LINES_MAX_DEFAULT;
localparam [15:0]    LINE_D = LINES_DEFAULT;
localparam [15:0]    AGMX_D = AGAIN_MAX_DEFAULT;
localparam [15:0]    PPC16  = PPC;

// Reset registered here and replicated: aresetn comes from one proc_sys_reset flop for the whole pipeline, whose
// route across the die does not fit one cycle of a 400+ MHz pipeline clock
(* max_fanout = 50 *) reg rst = 1'b1;
always @(posedge aclk) rst <= !aresetn;

// ------------------------------------------------------------------ registers
wire        wr_en;
wire [5:0]  wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_data;

d9isp_axil_regs #(.AW(8)) u_regs (
    .clk(aclk), .rstn(aresetn),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb),
    .rd_idx(rd_idx), .rd_data(rd_data)
);

reg            c_en, c_auto, c_sensor, c_req_irq, c_irq_en, c_again;
reg            c_bypass;        // BYPASS[0]: video raw from the next SOF, no sensor requests
reg            act_bypass;      // bypass state of the current frame
reg  [GW-1:0]  c_agmin, c_agmax, man_ag;
reg  [BPC-1:0] c_target, c_sat_th;
reg  [15:0]    c_tol;
reg  [2:0]     c_speed;
reg  [7:0]     c_period, c_delay, c_tmo;
reg  [GW-1:0]  c_dgmin, c_dgmax, man_dg;
reg  [15:0]    c_lmin, c_lmax, man_lines;
reg  [3:0]     c_sat_sh;
reg  [15:0]    roi_x0, roi_x1, roi_y0, roi_y1;
reg  [31:0]    c_min_cnt;
reg            st_frame, st_upd, st_tmo;
reg  [15:0]    ap_lines;        // APPLY: lines and analog gain software has set on the sensor
reg  [GW-1:0]  ap_ag;
reg            ap_pulse;        // APPLY was written (the clock after the write, with ap_* updated)
reg  [15:0]    sy_lines;        // SYNC: the sensor's values, changed by someone else
reg  [GW-1:0]  sy_ag;
reg            sy_pulse;        // SYNC was written
reg            lim_pulse;       // LINES_LIMIT or AGAIN_LIMIT was written

reg  [39:0]    snap_sum;
reg  [31:0]    snap_cnt, snap_sat;
reg  [15:0]    snap_w, snap_h;
reg            snap_pulse;
reg  [31:0]    frame_cnt;
reg  [23:0]    mean;            // Q.4
reg  [23:0]    mean_o;          // Q.4, mean x the digital gain of the statistics' frame (R1)
reg  [GW-1:0]  dg_last;         // digital gain of the frame that just ended (taken at its successor's SOF)
reg  [GW-1:0]  snap_dg;         // digital gain of the snapshot's frame
reg            converged;

reg  [39:0]    exp_q;           // total exposure, Q.10
reg  [15:0]    lines_cur;       // sensor lines in effect
reg  [GW-1:0]  dg_next;         // auto digital gain waiting to be applied
reg  [7:0]     dg_wait;         // frame starts to wait before applying dg_next
reg  [GW-1:0]  act_dg;          // digital gain of the current frame
reg  [GW-1:0]  again_cur;       // sensor analog gain in effect
reg            upd_pulse;
wire           fsm_busy;

// sensor request
reg            rq_pend;         // posted, no answer yet (STATUS.REQ)
reg            rq_valid;        // rq_* hold the last request since the last resync
reg            rq_gain_v;       // the request includes the analog gain (AGAIN)
reg  [15:0]    rq_lines;
reg  [GW-1:0]  rq_ag;
reg            tmo_pulse;       // the pending request lapsed
reg  [15:0]    rq_cnt;          // requests posted
reg  [7:0]     rq_tmos;         // requests lapsed (saturating)

always @(posedge aclk) begin
    ap_pulse  <= 1'b0;
    sy_pulse  <= 1'b0;
    lim_pulse <= 1'b0;
    if (rst) begin
        c_en       <= (ENABLE_DEFAULT != 0);
        c_auto     <= (AUTO_DEFAULT != 0);
        c_sensor   <= 1'b0;
        c_req_irq  <= 1'b0;
        c_irq_en   <= 1'b0;
        c_again    <= (AGAIN_DEFAULT != 0);
        c_bypass   <= (BYPASS_DEFAULT != 0);
        c_agmin    <= ONE;
        c_agmax    <= AGMX_D;
        man_ag     <= ONE;
        c_target   <= TGT_D;
        c_tol      <= 16'd8;
        c_speed    <= 3'd2;
        c_period   <= 8'd1;
        c_delay    <= 8'd2;
        c_tmo      <= 8'd8;
        c_dgmin    <= 16'h0100;         // 0.25
        c_dgmax    <= 16'h4000;         // 16.0
        c_lmin     <= 16'd8;
        c_lmax     <= LMAX_D;
        man_dg     <= ONE;
        man_lines  <= LINE_D;
        c_sat_th   <= SAT_D;
        c_sat_sh   <= 4'd6;             // > 1/64 of pixels saturated -> back off
        roi_x0     <= 16'd0;
        roi_x1     <= 16'hFFFF;
        roi_y0     <= 16'd0;
        roi_y1     <= 16'hFFFF;
        c_min_cnt  <= 32'd1024;
        ap_lines   <= LINE_D;
        ap_ag      <= ONE;
        sy_lines   <= LINE_D;
        sy_ag      <= ONE;
        st_frame <= 1'b0; st_upd <= 1'b0; st_tmo <= 1'b0;
    end else begin
        if (snap_pulse) st_frame <= 1'b1;
        if (upd_pulse)  st_upd   <= 1'b1;
        if (tmo_pulse)  st_tmo   <= 1'b1;
        if (wr_en) begin
            case (wr_idx)
            6'd0:  begin
                       c_en <= wr_data[0]; c_auto <= wr_data[1]; c_sensor <= wr_data[2];
                       c_req_irq <= wr_data[3]; c_irq_en <= wr_data[4]; c_again <= wr_data[6];
                   end
            6'd1:  begin                 // W1C; an event of this clock still sets its bit (R11, review 2026-12-17)
                       if (wr_data[0] && !snap_pulse) st_frame <= 1'b0;
                       if (wr_data[1] && !upd_pulse)  st_upd   <= 1'b0;
                       if (wr_data[3] && !tmo_pulse)  st_tmo   <= 1'b0;
                   end
            6'd2:  begin c_target <= wr_data[BPC-1:0]; c_tol <= wr_data[31:16]; end
            6'd3:  begin c_speed <= wr_data[2:0]; c_period <= wr_data[15:8]; c_delay <= wr_data[23:16]; end
            6'd4:  begin c_dgmin <= wr_data[15:0]; c_dgmax <= wr_data[31:16]; end
            6'd5:  begin c_lmin <= wr_data[15:0]; c_lmax <= wr_data[31:16]; lim_pulse <= 1'b1; end
            6'd6:  man_dg <= wr_data[15:0];
            6'd7:  man_lines <= wr_data[15:0];
            6'd8:  begin c_sat_th <= wr_data[BPC-1:0]; c_sat_sh <= wr_data[19:16]; end
            6'd9:  begin roi_x0 <= wr_data[15:0]; roi_x1 <= wr_data[31:16]; end
            6'd10: begin roi_y0 <= wr_data[15:0]; roi_y1 <= wr_data[31:16]; end
            6'd13: begin ap_lines <= wr_data[15:0]; ap_ag <= wr_data[31:16]; ap_pulse <= 1'b1; end
            6'd14: c_min_cnt <= wr_data;
            6'd15: begin c_agmin <= wr_data[15:0]; c_agmax <= wr_data[31:16]; lim_pulse <= 1'b1; end
            6'd25: c_tmo <= wr_data[7:0];
            6'd26: man_ag <= wr_data[15:0];
            6'd28: begin sy_lines <= wr_data[15:0]; sy_ag <= wr_data[31:16]; sy_pulse <= 1'b1; end
            6'd30: c_bypass <= wr_data[0];
            default: ;
            endcase
        end
    end
end

always @(*) begin
    case (rd_idx)
    6'd0:  rd_data = {25'd0, c_again, 1'b0, c_irq_en, c_req_irq, c_sensor, c_auto, c_en};
    6'd1:  rd_data = {22'd0, fsm_busy, 4'd0, converged, st_tmo, rq_pend, st_upd, st_frame};
    6'd2:  rd_data = {c_tol, {(16-BPC){1'b0}}, c_target};
    6'd3:  rd_data = {8'd0, c_delay, c_period, 5'd0, c_speed};
    6'd4:  rd_data = {c_dgmax, c_dgmin};
    6'd5:  rd_data = {c_lmax, c_lmin};
    6'd6:  rd_data = {16'd0, man_dg};
    6'd7:  rd_data = {16'd0, man_lines};
    6'd8:  rd_data = {12'd0, c_sat_sh, {(16-BPC){1'b0}}, c_sat_th};
    6'd9:  rd_data = {roi_x1, roi_x0};
    6'd10: rd_data = {roi_y1, roi_y0};
    6'd11: rd_data = {rq_pend, 14'd0, rq_gain_v, rq_lines};
    6'd12: rd_data = {16'd0, rq_ag};
    6'd13: rd_data = {ap_ag, ap_lines};
    6'd14: rd_data = c_min_cnt;
    6'd15: rd_data = {c_agmax, c_agmin};
    6'd16: rd_data = {8'd0, mean};
    6'd17: rd_data = snap_cnt;
    6'd18: rd_data = snap_sat;
    6'd19: rd_data = {16'd0, act_dg};
    6'd20: rd_data = {16'd0, lines_cur};
    6'd21: rd_data = exp_q[31:0];
    6'd22: rd_data = frame_cnt;
    6'd23: rd_data = {8'd0, rq_tmos, rq_cnt};
    6'd24: rd_data = {snap_h, snap_w};
    6'd25: rd_data = {24'd0, c_tmo};
    6'd26: rd_data = {16'd0, man_ag};
    6'd27: rd_data = {16'd0, again_cur};
    6'd28: rd_data = {sy_ag, sy_lines};
    6'd29: rd_data = {8'd0, mean_o};
    6'd30: rd_data = {23'd0, act_bypass, 7'd0, c_bypass};
    6'd31: rd_data = ID;
    default: rd_data = 32'd0;
    endcase
end

assign irq = (c_irq_en & st_frame) | (c_req_irq & rq_pend);

// ------------------------------------------------------------------ pixel path
wire             fire, in_sof, in_tlast;
wire [TDATA_W-1:0] in_tdata;
wire [15:0]      in_x, in_y;
wire [2*PPC-1:0] in_color;

wire          dg_apply = !c_en || !c_auto || (dg_wait == 8'd0);
wire [GW-1:0] pend_dg  = !c_en ? ONE : (c_auto ? dg_next : man_dg);
wire [GW-1:0] use_dg   = (in_sof && dg_apply) ? pend_dg : act_dg;
wire          sof_fire = fire && in_sof;
wire          use_bypass = in_sof ? c_bypass : act_bypass;

always @(posedge aclk) begin
    if (rst)
        act_dg <= ONE;
    else if (sof_fire && dg_apply)
        act_dg <= pend_dg;
end

// the gain the ending frame's pixels got (1.0 when it passed raw), for its statistics (snapshot at the same SOF,
// two clocks later)
always @(posedge aclk) begin
    if (rst)
        dg_last <= ONE;
    else if (sof_fire)
        dg_last <= act_bypass ? ONE : act_dg;
end

always @(posedge aclk) begin
    if (rst)
        act_bypass <= (BYPASS_DEFAULT != 0);
    else if (sof_fire)
        act_bypass <= c_bypass;
end

d9isp_px_gain #(
    .PPC(PPC), .BPC(BPC), .TDATA_W(TDATA_W), .TUSER_W(TUSER_W), .TDEST_W(TDEST_W),
    .GW(GW), .GF(GF)
) u_pipe (
    .clk(aclk), .rst(rst),
    .s_tdata(s_axis_tdata), .s_tuser(s_axis_tuser), .s_tdest(s_axis_tdest),
    .s_tlast(s_axis_tlast), .s_tvalid(s_axis_tvalid), .s_tready(s_axis_tready),
    .m_tdata(m_axis_tdata), .m_tuser(m_axis_tuser), .m_tdest(m_axis_tdest),
    .m_tlast(m_axis_tlast), .m_tvalid(m_axis_tvalid), .m_tready(m_axis_tready),
    .cfa_phase(2'b00),
    .gain4({4{use_dg}}),
    .offset({BPC{1'b0}}),
    .bypass(use_bypass),
    .fire(fire), .in_tdata(in_tdata), .in_tlast(in_tlast), .in_sof(in_sof), .in_x(in_x), .in_y(in_y), .in_color(in_color)
);

// ------------------------------------------------------------------ statistics
reg              s1_v, s1_sof, s1_eol;
reg  [15:0]      s1_x, s1_y;
reg  [BPC-1:0]   s1_px  [0:PPC-1];
reg              s1_inc [0:PPC-1];
reg              s1_sat [0:PPC-1];

genvar k;
generate
for (k = 0; k < PPC; k = k + 1) begin : g_st1
    localparam [15:0] K16 = k;
    wire [BPC-1:0] raw = in_tdata[k*BPC +: BPC];
    wire [15:0]    xk  = in_x + K16;
    wire           roi = (xk >= roi_x0) && (xk < roi_x1) && (in_y >= roi_y0) && (in_y < roi_y1);
    always @(posedge aclk) begin
        s1_px[k]  <= raw;
        s1_inc[k] <= roi;
        s1_sat[k] <= roi && (raw >= c_sat_th);
    end
end
endgenerate

always @(posedge aclk) begin
    if (rst) begin
        s1_v <= 1'b0; s1_sof <= 1'b0; s1_eol <= 1'b0; s1_x <= 16'd0; s1_y <= 16'd0;
    end else begin
        s1_v   <= fire;
        s1_sof <= in_sof;
        s1_eol <= in_tlast;
        s1_x   <= in_x;
        s1_y   <= in_y;
    end
end

reg  [39:0] acc_sum, add_sum;
reg  [31:0] acc_cnt, acc_sat, add_cnt, add_sat;
reg  [15:0] lw, lh;
integer j;
always @(*) begin
    add_sum = 40'd0; add_cnt = 32'd0; add_sat = 32'd0;
    for (j = 0; j < PPC; j = j + 1) begin
        if (s1_inc[j]) begin
            add_sum = add_sum + {{(40-BPC){1'b0}}, s1_px[j]};
            add_cnt = add_cnt + 32'd1;
        end
        if (s1_sat[j])
            add_sat = add_sat + 32'd1;
    end
end

// the beat's sums registered before the frame accumulators (at 4 ppc and 400 MHz the pixel adder tree and the
// 40-bit accumulate did not fit one clock)
reg              s2_v, s2_sof, s2_eol;
reg  [15:0]      s2_x, s2_y, s2_sum;
reg  [7:0]       s2_cnt, s2_sat;
always @(posedge aclk) begin
    if (rst) begin
        s2_v <= 1'b0; s2_sof <= 1'b0; s2_eol <= 1'b0; s2_x <= 16'd0; s2_y <= 16'd0;
        s2_sum <= 16'd0; s2_cnt <= 8'd0; s2_sat <= 8'd0;
    end else begin
        s2_v   <= s1_v;
        s2_sof <= s1_sof;
        s2_eol <= s1_eol;
        s2_x   <= s1_x;
        s2_y   <= s1_y;
        s2_sum <= add_sum[15:0];
        s2_cnt <= add_cnt[7:0];
        s2_sat <= add_sat[7:0];
    end
end

always @(posedge aclk) begin
    snap_pulse <= 1'b0;
    if (rst) begin
        acc_sum <= 40'd0; acc_cnt <= 32'd0; acc_sat <= 32'd0;
        snap_sum <= 40'd0; snap_cnt <= 32'd0; snap_sat <= 32'd0;
        snap_w <= 16'd0; snap_h <= 16'd0; lw <= 16'd0; lh <= 16'd0;
        frame_cnt <= 32'd0; snap_dg <= ONE;
    end else if (s2_v) begin
        if (s2_sof) begin
            snap_sum <= acc_sum; snap_cnt <= acc_cnt; snap_sat <= acc_sat; snap_dg <= dg_last;
            snap_w <= lw; snap_h <= lh;
            snap_pulse <= 1'b1;
            frame_cnt <= frame_cnt + 32'd1;
            acc_sum <= {24'd0, s2_sum}; acc_cnt <= {24'd0, s2_cnt}; acc_sat <= {24'd0, s2_sat};
        end else begin
            acc_sum <= acc_sum + {24'd0, s2_sum};
            acc_cnt <= acc_cnt + {24'd0, s2_cnt};
            acc_sat <= acc_sat + {24'd0, s2_sat};
        end
        if (s2_eol) begin
            lw <= s2_x + PPC16;
            lh <= s2_y + 16'd1;
        end
    end
end

// ------------------------------------------------------------------ control FSM
reg         alu_start, alu_op;
reg  [47:0] alu_a;
reg  [31:0] alu_b;
wire        alu_busy, alu_done;
wire [47:0] alu_y;

d9isp_seq_alu u_alu (
    .clk(aclk), .rst(rst), .start(alu_start), .op_div(alu_op),
    .a(alu_a), .b(alu_b), .busy(alu_busy), .done(alu_done), .y(alu_y)
);

localparam F_IDLE  = 6'd0,  F_MEAN = 6'd1,  F_PRE  = 6'd2,  F_CHK  = 6'd3,  F_RESYNC = 6'd4,
           F_NUM   = 6'd5,  F_DIV  = 6'd6,  F_SAT  = 6'd7,  F_DIFF = 6'd8,  F_STEP   = 6'd9,
           F_ADD   = 6'd10, F_EMIN = 6'd11, F_EMAX = 6'd12, F_CLO  = 6'd13, F_CHI    = 6'd14,
           F_DG    = 6'd15, F_LCL  = 6'd16, F_DG2  = 6'd17, F_GHI  = 6'd18, F_GLO    = 6'd19,
           F_APPLY = 6'd20, F_LA   = 6'd21, F_GMIN = 6'd22, F_GMAX = 6'd23, F_AREQ   = 6'd24,
           F_RQC   = 6'd25, F_ADIV = 6'd26, F_RES2 = 6'd27, F_REQ  = 6'd28, F_REQW   = 6'd29,
           F_CHW   = 6'd30, F_DG3  = 6'd31, F_MO   = 6'd32, F_PRE2 = 6'd33;

reg  [5:0]  fst;
reg         issued;
reg  [7:0]  per_cnt;
reg         sensor_prev, auto_prev, again_prev;
reg         bypass_prev;        // the loop was halted by BYPASS since the last resync
reg  [47:0] num;
reg  [39:0] e_tgt, e_next, e_min, e_max, e_bo;
reg  [39:0] la;                 // lines x analog gain in effect (Q.10)
reg  [31:0] g_min, g_max;       // Amin x Gmin, Amax x Gmax (Q.10)
reg  [23:0] g_tot;              // E / lines (Q.10)
reg  [GW-1:0] a_req, a_q;       // analog gain wanted / the sensor's (APPLY)
reg  signed [41:0] d40, s40;
reg  [23:0] err_r;
reg  [31:0] sat_lim, sat_lim2;   // upper / lower highlight thresholds: COUNT >> SAT_SHIFT, >> SAT_SHIFT + 1
reg         dark;               // mean_o below TARGET
reg  [15:0] lines_new;
reg  [GW-1:0] dg_new, dg_tmp;
reg         sat_over;           // over the upper threshold: back off to 7/8 E
reg         sat_hold;           // over the lower threshold: no increase of E (R3)
reg         rq_ne;              // this update's lines / analog gain differ from the last request
reg         rq_new;             // this update posted a request
reg  [7:0]  tmo_cnt;            // frame starts since the request was posted
reg         sync_pend;          // SYNC changed the values in effect: recompute E at the next frame
reg         resplit;            // new limits: split the unchanged E again at the next frame

// STATUS.BUSY, registered (the compare of fst fed the register readback mux at 400 MHz); one clock late
reg fsm_busy_q = 1'b0;
always @(posedge aclk) fsm_busy_q <= (fst != F_IDLE);
assign fsm_busy = fsm_busy_q;

// manual values against the last request (F_IDLE), registered for the 400+ MHz ISP clock; settings one clock
// earlier (switch-on edges)
reg         man_lines_ne, man_ag_ne;
reg         sensor_q = 1'b0, again_q = 1'b0, bypass_q = 1'b1;
always @(posedge aclk) begin
    man_lines_ne <= (man_lines != rq_lines);
    man_ag_ne    <= (man_ag != rq_ag);
    sensor_q     <= c_sensor;
    again_q      <= c_again;
    bypass_q     <= c_bypass;
end

wire        again_on   = c_sensor && c_again;
// ALU operands from the settings and the values in effect, registered (400 MHz: the c_sensor / c_again muxes were in
// front of alu_a / alu_b): one clock late, like an answer (APPLY / SYNC) one clock later; the loop reads them several
// clocks after a settings write
reg  [15:0] lines_eff, lmin_eff, lmax_eff;
reg  [GW-1:0] ag_eff, agmin_eff, agmax_eff;
always @(posedge aclk) begin
    lines_eff <= c_sensor ? lines_cur : 16'd1;
    lmin_eff  <= c_sensor ? c_lmin    : 16'd1;
    lmax_eff  <= c_sensor ? c_lmax    : 16'd1;
    ag_eff    <= again_on ? again_cur : ONE;
    agmin_eff <= again_on ? c_agmin   : ONE;
    agmax_eff <= again_on ? c_agmax   : ONE;
end
wire [7:0]  per_req    = (c_period == 8'd0) ? 8'd1 : c_period;
wire [7:0]  per_sens   = c_delay + 8'd1;
wire [7:0]  per_eff    = (c_sensor && per_sens > per_req) ? per_sens : per_req;
// last per_cnt value of a period and last tmo_cnt value, registered: they only depend on settings, and the
// compares below then have no adder or mux chain in front of them (450 MHz ISP clock)
reg  [7:0]  per_last, tmo_last;
always @(posedge aclk) begin
    per_last <= per_eff - 8'd1;
    tmo_last <= c_tmo - 8'd1;
end
// E against its limits, registered (40-bit compares in front of e_next's clock enable missed 400 MHz by a hair):
// e_min is set at least two clocks before F_CLO (F_EMAX takes an ALU run), e_next and e_max one clock before F_CHI
// (F_CHW between them), so the flags are current where they are used
reg         e_lt_min, e_gt_max;
always @(posedge aclk) begin
    e_lt_min <= (e_next < e_min);
    e_gt_max <= (e_next > e_max);
end
wire [23:0] tgt_q4     = {10'd0, c_target, 4'd0};
wire [23:0] tol_q4     = {4'd0, c_tol, 4'd0};
wire [39:0] e_lines    = {10'd0, e_next[39:10]};            // floor(E) in lines
wire        sat_hit    = (c_sat_sh != 4'd0) && (snap_sat > sat_lim);
wire        sat_hit2   = (c_sat_sh != 4'd0) && (snap_sat > sat_lim2);

// step = d >>> sh, at least one LSB towards the target
function signed [41:0] step42;
    input signed [41:0] d;
    input [2:0]         sh;
    reg   signed [41:0] s;
    begin
        s = d >>> sh;
        if (s == 0 && d > 0) s = 1;
        if (s == 0 && d < 0) s = -1;
        step42 = s;
    end
endfunction

// The loop runs once per frame: every arithmetic step gets its own state so the
// control path closes timing at the 300 MHz video clock.
always @(posedge aclk) begin
    alu_start <= 1'b0;
    upd_pulse <= 1'b0;
    tmo_pulse <= 1'b0;
    if (rst) begin
        fst <= F_IDLE; issued <= 1'b0; alu_op <= 1'b0; alu_a <= 48'd0; alu_b <= 32'd0;
        per_cnt <= 8'd0; sensor_prev <= 1'b0; auto_prev <= 1'b0; again_prev <= 1'b0;
        bypass_prev <= 1'b0;
        num <= 48'd0; e_tgt <= 40'd0; e_next <= 40'd0; e_min <= 40'd0; e_max <= 40'd0; e_bo <= 40'd0;
        la <= 40'd0; g_min <= 32'd0; g_max <= 32'd0; g_tot <= 24'd0;
        a_req <= ONE; a_q <= ONE;
        d40 <= 42'sd0; s40 <= 42'sd0; err_r <= 24'd0; sat_lim <= 32'd0; sat_lim2 <= 32'd0; dark <= 1'b0;
        lines_new <= 16'd0; dg_new <= ONE; dg_tmp <= ONE; sat_over <= 1'b0; sat_hold <= 1'b0;
        mean <= 24'd0; mean_o <= 24'd0; converged <= 1'b0;
        exp_q <= {24'd0, ONE};
        lines_cur <= LINE_D; again_cur <= ONE;
        dg_next <= ONE; dg_wait <= 8'd0;
        rq_pend <= 1'b0; rq_valid <= 1'b0; rq_gain_v <= 1'b0; rq_lines <= 16'd0; rq_ag <= ONE;
        rq_cnt <= 16'd0; rq_tmos <= 8'd0; rq_ne <= 1'b0; rq_new <= 1'b0; tmo_cnt <= 8'd0;
        sync_pend <= 1'b0; resplit <= 1'b0;
    end else begin
        // frame-start countdown for a pending digital gain
        if (sof_fire && dg_wait != 8'd0)
            dg_wait <= dg_wait - 8'd1;

        // SENSOR or AGAIN switched on, BYPASS cleared: request lines and analog gain again at the next chance,
        // changed or not (the sensor may have been set by hand meanwhile)
        if ((c_sensor && !sensor_q) || (c_again && !again_q) || (bypass_q && !c_bypass))
            rq_valid <= 1'b0;

        // the sensor's values changed by someone else (SYNC): in effect from now, E follows at the next frame;
        // a pending request stays pending
        if (sy_pulse) begin
            lines_cur <= sy_lines;
            again_cur <= sy_ag;
            sync_pend <= 1'b1;
            // auto: the sensor now has the synced values, so the next split compares against them (else a split
            // equal to the last request would post nothing and leave the sensor at the synced exposure)
            if (c_auto && !rq_pend) begin
                rq_lines <= sy_lines;
                rq_ag    <= sy_ag;
            end
        end
        if (lim_pulse)
            resplit <= 1'b1;

        // software's answer (or the sensor state it reports): the values in effect
        if (ap_pulse) begin
            lines_cur <= ap_lines;
            again_cur <= ap_ag;
            rq_pend   <= 1'b0;
        end

        // a request without an answer for REQ_TMO frame starts lapses: the requested values count as applied
        if (!rq_pend || ap_pulse)
            tmo_cnt <= 8'd0;
        else if (sof_fire && c_tmo != 8'd0) begin
            if (tmo_cnt == tmo_last) begin
                rq_pend   <= 1'b0;
                tmo_pulse <= 1'b1;
                tmo_cnt   <= 8'd0;
                lines_cur <= rq_lines;
                if (rq_gain_v) again_cur <= rq_ag;
                if (rq_tmos != 8'hFF) rq_tmos <= rq_tmos + 8'd1;
            end else
                tmo_cnt <= tmo_cnt + 8'd1;
        end

        case (fst)
        F_IDLE: begin
            if (!c_auto) begin
                dg_next <= man_dg;
                dg_wait <= 8'd0;
                // man_*_ne: registered compares (one clock behind; rq_pend covers the clocks after a request)
                if (c_sensor && !c_bypass && !rq_pend && !ap_pulse &&
                    (!rq_valid || man_lines_ne || (c_again && man_ag_ne))) begin
                    rq_lines  <= man_lines;             // manual sensor exposure / analog gain
                    rq_ag     <= man_ag;
                    rq_gain_v <= c_again;
                    rq_pend   <= 1'b1;
                    rq_valid  <= 1'b1;
                    rq_cnt    <= rq_cnt + 16'd1;
                end
            end
            if (snap_pulse) fst <= F_MEAN;
        end

        F_MEAN: begin                                    // mean = (sum << 4) / count
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= {4'd0, snap_sum, 4'd0};
                alu_b <= snap_cnt;
            end else if (alu_done) begin
                issued <= 1'b0;
                mean <= (alu_y[47:24] != 0) ? 24'hFFFFFF : alu_y[23:0];
                fst  <= F_MO;
            end
        end

        F_MO: begin                                      // mean_o = mean x the frame's digital gain (R1)
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b0; issued <= 1'b1;
                alu_a <= {24'd0, mean};
                alu_b <= {16'd0, snap_dg};
            end else if (alu_done) begin
                issued <= 1'b0;
                mean_o <= (alu_y[47:34] != 0) ? 24'hFFFFFF : alu_y[33:10];
                fst    <= F_PRE;
            end
        end

        F_PRE: begin
            // the dead band on the output's mean (R1, review 2026-12-17: on the raw mean a loop holding a digital
            // gain other than 1.0 never converged and kept adjusting E by a fraction of a line every period)
            err_r    <= (mean_o > tgt_q4) ? (mean_o - tgt_q4) : (tgt_q4 - mean_o);
            dark     <= (mean_o < tgt_q4);
            sat_lim  <= snap_cnt >> c_sat_sh;
            sat_lim2 <= snap_cnt >> ({1'b0, c_sat_sh} + 5'd1);
            e_bo     <= exp_q - {3'd0, exp_q[39:3]};     // 7/8 E
            fst      <= F_PRE2;
        end

        F_PRE2: begin                                    // the flags registered before F_CHK uses them
            sat_over  <= sat_hit;
            sat_hold  <= sat_hit2;
            // converged: in the dead band with highlights under the upper threshold, or darker than the target
            // and held there by the lower one (R3)
            converged <= ((err_r <= tol_q4) && !sat_hit) || (dark && sat_hit2 && !sat_hit);
            fst       <= F_CHK;
        end

        F_CHK: begin
            if (!c_en || c_bypass) begin
                if (c_bypass)
                    bypass_prev <= 1'b1;                 // resync when BYPASS is cleared
                fst <= F_IDLE;
            end else if (!c_auto || c_sensor != sensor_prev || c_auto != auto_prev || c_again != again_prev ||
                         bypass_prev || sync_pend) begin
                sensor_prev <= c_sensor;
                auto_prev   <= c_auto;
                again_prev  <= c_again;
                bypass_prev <= 1'b0;
                sync_pend   <= 1'b0;
                per_cnt     <= 8'd0;
                fst <= F_RESYNC;                         // E = L * A * current gain
            end else if (resplit && c_sensor) begin
                // new limits: split the unchanged E again (F_DG .. F_APPLY), without this frame's statistics
                resplit <= 1'b0;
                per_cnt <= 8'd0;
                e_next  <= exp_q;
                fst     <= F_DG;
            end else if (per_cnt < per_last) begin          // per_cnt + 1 < per_eff
                per_cnt <= per_cnt + 8'd1;
                fst <= F_IDLE;
            end else begin
                per_cnt <= 8'd0;
                if (snap_cnt < c_min_cnt || converged)
                    fst <= F_IDLE;
                else
                    fst <= F_LA;
            end
        end

        F_RESYNC, F_LA: begin                            // la = L * A (Q.10)
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b0; issued <= 1'b1;
                alu_a <= {32'd0, lines_eff};
                alu_b <= {16'd0, ag_eff};
            end else if (alu_done) begin
                issued <= 1'b0;
                la  <= alu_y[39:0];
                fst <= (fst == F_LA) ? F_NUM : F_RES2;
            end
        end

        F_RES2: begin                                    // E = la * current digital gain
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b0; issued <= 1'b1;
                alu_a <= {8'd0, la};
                alu_b <= {16'd0, c_auto ? act_dg : man_dg};
            end else if (alu_done) begin
                issued <= 1'b0;
                exp_q  <= {2'd0, alu_y[47:10]};
                dg_next <= c_auto ? act_dg : man_dg;
                fst <= F_IDLE;
            end
        end

        F_NUM: begin                                     // la * TARGET (Q.14)
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b0; issued <= 1'b1;
                alu_a <= {8'd0, la};
                alu_b <= {8'd0, tgt_q4};
            end else if (alu_done) begin
                issued <= 1'b0;
                num <= alu_y;
                fst <= F_DIV;
            end
        end

        F_DIV: begin                                     // E_tgt = num / mean (Q.10)
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= num;
                alu_b <= {8'd0, mean};
            end else if (alu_done) begin
                issued <= 1'b0;
                e_tgt <= (alu_y[47:40] != 0) ? {40{1'b1}} : alu_y[39:0];
                fst <= F_SAT;
            end
        end

        F_SAT: begin                                     // highlight protection, two thresholds (R3)
            if (sat_over && e_tgt > e_bo)
                e_tgt <= e_bo;
            else if (sat_hold && e_tgt > exp_q)
                e_tgt <= exp_q;
            fst <= F_DIFF;
        end

        F_DIFF: begin
            d40 <= $signed({2'b00, e_tgt}) - $signed({2'b00, exp_q});
            fst <= F_STEP;
        end

        F_STEP: begin
            s40 <= step42(d40, c_speed);
            fst <= F_ADD;
        end

        F_ADD: begin
            e_next <= exp_q + s40[39:0];
            fst <= F_GMIN;
        end

        F_GMIN, F_GMAX: begin                            // gain range Amin * Gmin, Amax * Gmax
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b0; issued <= 1'b1;
                alu_a <= {32'd0, (fst == F_GMIN) ? agmin_eff : agmax_eff};
                alu_b <= {16'd0, (fst == F_GMIN) ? c_dgmin   : c_dgmax};
            end else if (alu_done) begin
                issued <= 1'b0;
                if (fst == F_GMIN) begin g_min <= alu_y[41:10]; fst <= F_GMAX; end
                else               begin g_max <= alu_y[41:10]; fst <= F_EMIN; end
            end
        end

        F_EMIN, F_EMAX: begin
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b0; issued <= 1'b1;
                alu_a <= {32'd0, (fst == F_EMIN) ? lmin_eff : lmax_eff};
                alu_b <= (fst == F_EMIN) ? g_min : g_max;
            end else if (alu_done) begin
                issued <= 1'b0;
                if (fst == F_EMIN) begin e_min <= alu_y[39:0]; fst <= F_EMAX; end
                else               begin e_max <= alu_y[39:0]; fst <= F_CLO; end
            end
        end

        F_CLO: begin                                     // e_lt_min: registered compare (see above)
            if (e_lt_min) e_next <= e_min;
            fst <= F_CHW;
        end

        F_CHW: fst <= F_CHI;                             // e_gt_max takes the clamped e_next in

        F_CHI: begin
            if (e_gt_max) e_next <= e_max;
            fst <= F_DG;
        end

        F_DG: begin
            rq_new <= 1'b0;
            if (!c_sensor) begin
                // pure digital exposure: E is the gain
                dg_new    <= e_next[GW-1:0];
                lines_new <= lines_cur;
                fst <= F_APPLY;
            end else begin
                // sensor lines = floor(E) within [Lmin, Lmax]
                lines_new <= (e_lines[39:16] != 24'd0 || e_lines[15:0] > c_lmax) ? c_lmax : e_lines[15:0];
                fst <= F_LCL;
            end
        end

        F_LCL: begin
            if (lines_new < c_lmin) lines_new <= c_lmin;
            fst <= F_DG2;
        end

        F_DG2: begin                                     // G = E / lines (Q.10)
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= {8'd0, e_next};
                alu_b <= {16'd0, lines_new};
            end else if (alu_done) begin
                issued <= 1'b0;
                g_tot <= (alu_y[47:24] != 24'd0) ? 24'hFFFFFF : alu_y[23:0];
                fst <= F_AREQ;
            end
        end

        F_AREQ: begin                                    // analog part of G within its limits
            a_req  <= (g_tot < {8'd0, c_agmin}) ? c_agmin :
                      (g_tot > {8'd0, c_agmax}) ? c_agmax : g_tot[15:0];
            dg_tmp <= (g_tot[23:16] != 8'd0) ? 16'hFFFF : g_tot[15:0];   // all digital without AGAIN
            fst    <= F_RQC;
        end

        F_RQC: begin                                     // a manual request still pending is answered first
            if (!rq_pend) begin
                rq_ne <= !rq_valid || (lines_new != rq_lines) || (again_on && a_req != rq_ag);
                fst   <= F_REQ;
            end
        end

        F_REQ: begin
            if (rq_ne && !c_bypass) begin                // post the request, wait for the answer
                rq_lines  <= lines_new;
                rq_ag     <= again_on ? a_req : again_cur;
                rq_gain_v <= again_on;
                rq_pend   <= 1'b1;
                rq_valid  <= 1'b1;
                rq_new    <= 1'b1;
                rq_cnt    <= rq_cnt + 16'd1;
                fst       <= F_REQW;
            end else begin                               // nothing to change on the sensor
                lines_new <= lines_cur;
                a_q       <= again_cur;
                fst       <= F_DG3;
            end
        end

        F_REQW: begin
            if (ap_pulse) begin                          // software's answer: what the sensor gets
                lines_new <= ap_lines;
                a_q       <= ap_ag;
                fst       <= F_DG3;
            end else if (tmo_pulse) begin                // lapsed: as requested
                a_q       <= a_req;
                fst       <= F_DG3;
            end
        end

        F_DG3: begin                                     // G = E / lines again, with the lines in effect
            if (!issued) begin                           // (answer, sync or unchanged), not the split's
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= {8'd0, e_next};
                alu_b <= {16'd0, (lines_new == 16'd0) ? 16'd1 : lines_new};
            end else if (alu_done) begin
                issued <= 1'b0;
                g_tot  <= (alu_y[47:24] != 24'd0) ? 24'hFFFFFF : alu_y[23:0];
                dg_tmp <= (alu_y[47:16] != 32'd0) ? 16'hFFFF : alu_y[15:0];   // all digital without AGAIN
                fst    <= again_on ? F_ADIV : F_GHI;
            end
        end

        F_ADIV: begin                                    // residual digital gain = G / A
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= {14'd0, g_tot, 10'd0};
                alu_b <= {16'd0, (a_q == 16'd0) ? ONE : a_q};
            end else if (alu_done) begin
                issued <= 1'b0;
                dg_tmp <= (alu_y[47:16] != 32'd0) ? 16'hFFFF : alu_y[15:0];
                fst <= F_GHI;
            end
        end

        F_GHI: begin
            dg_new <= (dg_tmp > c_dgmax) ? c_dgmax : dg_tmp;
            fst <= F_GLO;
        end

        F_GLO: begin
            if (dg_new < c_dgmin) dg_new <= c_dgmin;
            fst <= F_APPLY;
        end

        F_APPLY: begin
            exp_q     <= e_next;
            dg_next   <= dg_new;
            lines_cur <= lines_new;
            if (again_on)
                again_cur <= a_q;
            // the request was answered in this frame (N); the sensor shows it in
            // frame N + DELAY, which is DELAY - 1 SOFs after the next one
            if (rq_new)
                dg_wait <= (c_delay == 8'd0) ? 8'd0 : c_delay - 8'd1;
            else
                dg_wait <= 8'd0;
            upd_pulse <= 1'b1;
            fst <= F_IDLE;
        end

        default: fst <= F_IDLE;
        endcase
    end
end
endmodule
