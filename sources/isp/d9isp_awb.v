// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Auto White Balance for a raw Bayer AXI4-Stream (MIPI CSI-2 RX video_out).
//
//   out = clamp((max(in - BLACK, 0) * gain[colour] + 0.5) >> 10)
//
// Statistics (per frame, inside the ROI, raw value within [LOW_TH, HIGH_TH]):
// sum and count of black-corrected R, G (Gr+Gb) and B pixels. At the start of
// the next frame a gray-world estimate is computed with a sequential divider:
//   gain_R = GAIN_G * mean_G / mean_R,  gain_B = GAIN_G * mean_G / mean_B
// clamped to [GAIN_MIN, GAIN_MAX] and smoothed (gain += (target - gain) >> SPEED).
// New gains take effect at a frame start (SOF), never mid-frame.
//
// BYPASS (0x78) bit 0: from the next SOF the video leaves unmodified (raw TDATA,
// TUSER/TDEST/TLAST as received, same latency); statistics keep running.
//
// Gains are unsigned Q6.10 (0x0400 = 1.0). Register map: docs/ISP_AE_AWB.md.
module d9isp_awb #
(
    parameter PPC            = 2,      // pixels per clock (1, 2, 4)
    parameter BPC            = 10,     // bits per pixel component (RAW10)
    parameter TUSER_W        = 1,
    parameter TDEST_W        = 10,
    parameter ENABLE_DEFAULT = 1,
    parameter AUTO_DEFAULT   = 1,
    parameter BAYER_DEFAULT  = 0,      // 0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR (match v_demosaic)
    parameter BLACK_DEFAULT  = 0,
    parameter BYPASS_DEFAULT = 1       // 1: video passes through unmodified out of reset until
                                       //    software clears BYPASS (configure_ae_awb.sh does)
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
localparam [GW-1:0] ONE = 16'h0400;
localparam [31:0]   ID  = 32'h41574231;          // "AWB1"
localparam [BPC-1:0] PMAX    = {BPC{1'b1}};
localparam [BPC-1:0] LO_D    = 8;
localparam [BPC-1:0] HI_D    = PMAX - 24;
localparam [BPC-1:0] BLACK_D = BLACK_DEFAULT;
localparam [1:0]     BAYER_D = BAYER_DEFAULT;
localparam [15:0]    PPC16   = PPC;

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

reg            c_en, c_auto, c_irq_en;
reg            c_bypass;                  // BYPASS[0]: requested, takes effect at the next SOF
reg  [1:0]     c_bayer;
reg  [BPC-1:0] c_black, c_lo, c_hi;
reg  [2:0]     c_speed;
reg  [GW-1:0]  c_gmin, c_gmax, man_r, man_g, man_b;
reg  [15:0]    roi_x0, roi_x1, roi_y0, roi_y1;
reg  [31:0]    c_min_cnt;
reg            st_frame, st_upd;

// statistics snapshot (written by the stats pipeline / control FSM)
reg  [39:0]    snap_sr, snap_sg, snap_sb;
reg  [31:0]    snap_cr, snap_cg, snap_cb;
reg  [15:0]    snap_w, snap_h;
reg            snap_pulse;
reg  [23:0]    mean_r, mean_g, mean_b;
reg  [31:0]    frame_cnt;

// gains
reg  [GW-1:0]  a_r, a_b;                  // auto gains (R, B; G = man_g)
reg  [GW-1:0]  act_r, act_g, act_b;       // applied in the current frame
reg  [BPC-1:0] act_black;
reg  [1:0]     act_bayer;
reg            act_bypass;                // bypass state of the current frame
reg            upd_pulse;
wire           fsm_busy;

always @(posedge aclk) begin
    if (rst) begin
        c_en      <= (ENABLE_DEFAULT != 0);
        c_auto    <= (AUTO_DEFAULT != 0);
        c_bypass  <= (BYPASS_DEFAULT != 0);
        c_irq_en  <= 1'b0;
        c_bayer   <= BAYER_D;
        c_black   <= BLACK_D;
        c_lo      <= LO_D;
        c_hi      <= HI_D;
        c_speed   <= 3'd3;
        c_gmin    <= 16'h0100;               // 0.25
        c_gmax    <= 16'h2000;               // 8.0
        man_r     <= ONE;
        man_g     <= ONE;
        man_b     <= ONE;
        roi_x0    <= 16'd0;
        roi_x1    <= 16'hFFFF;
        roi_y0    <= 16'd0;
        roi_y1    <= 16'hFFFF;
        c_min_cnt <= 32'd1024;
        st_frame  <= 1'b0;
        st_upd    <= 1'b0;
    end else begin
        if (snap_pulse) st_frame <= 1'b1;
        if (upd_pulse)  st_upd   <= 1'b1;
        if (wr_en) begin
            case (wr_idx)
            6'd0:  begin c_en <= wr_data[0]; c_auto <= wr_data[1]; c_bayer <= wr_data[3:2]; c_irq_en <= wr_data[4]; end
            6'd1:  begin
                       // write 1 to clear; an event of this clock still sets its bit (R11, review 2026-12-17)
                       if (wr_data[0] && !snap_pulse) st_frame <= 1'b0;
                       if (wr_data[1] && !upd_pulse)  st_upd   <= 1'b0;
                   end
            6'd2:  c_black <= wr_data[BPC-1:0];
            6'd3:  begin c_lo <= wr_data[BPC-1:0]; c_hi <= wr_data[16 +: BPC]; end
            6'd4:  c_speed <= wr_data[2:0];
            6'd5:  begin c_gmin <= wr_data[15:0]; c_gmax <= wr_data[31:16]; end
            6'd6:  man_r <= wr_data[15:0];
            6'd7:  man_g <= wr_data[15:0];
            6'd8:  man_b <= wr_data[15:0];
            6'd12: begin roi_x0 <= wr_data[15:0]; roi_x1 <= wr_data[31:16]; end
            6'd13: begin roi_y0 <= wr_data[15:0]; roi_y1 <= wr_data[31:16]; end
            6'd14: c_min_cnt <= wr_data;
            6'd30: c_bypass <= wr_data[0];
            default: ;
            endcase
        end
    end
end

always @(*) begin
    case (rd_idx)
    6'd0:  rd_data = {27'd0, c_irq_en, c_bayer, c_auto, c_en};
    6'd1:  rd_data = {23'd0, fsm_busy, 6'd0, st_upd, st_frame};
    6'd2:  rd_data = {{(32-BPC){1'b0}}, c_black};
    6'd3:  rd_data = {{(16-BPC){1'b0}}, c_hi, {(16-BPC){1'b0}}, c_lo};
    6'd4:  rd_data = {29'd0, c_speed};
    6'd5:  rd_data = {c_gmax, c_gmin};
    6'd6:  rd_data = {16'd0, man_r};
    6'd7:  rd_data = {16'd0, man_g};
    6'd8:  rd_data = {16'd0, man_b};
    6'd9:  rd_data = {16'd0, act_r};
    6'd10: rd_data = {16'd0, act_g};
    6'd11: rd_data = {16'd0, act_b};
    6'd12: rd_data = {roi_x1, roi_x0};
    6'd13: rd_data = {roi_y1, roi_y0};
    6'd14: rd_data = c_min_cnt;
    6'd16: rd_data = {8'd0, mean_r};
    6'd17: rd_data = {8'd0, mean_g};
    6'd18: rd_data = {8'd0, mean_b};
    6'd19: rd_data = snap_cr;
    6'd20: rd_data = snap_cg;
    6'd21: rd_data = snap_cb;
    6'd22: rd_data = frame_cnt;
    6'd23: rd_data = {snap_h, snap_w};
    6'd30: rd_data = {23'd0, act_bypass, 7'd0, c_bypass};
    6'd31: rd_data = ID;
    default: rd_data = 32'd0;
    endcase
end

assign irq = c_irq_en & st_frame;

// ------------------------------------------------------------------ pixel path
// Values the next frame will use; latched into act_* on the SOF beat.
wire [GW-1:0]  pend_r     = !c_en ? ONE : (c_auto ? a_r : man_r);
wire [GW-1:0]  pend_g     = !c_en ? ONE : man_g;
wire [GW-1:0]  pend_b     = !c_en ? ONE : (c_auto ? a_b : man_b);
wire [BPC-1:0] pend_black = c_en ? c_black : {BPC{1'b0}};

wire           fire, in_sof, in_tlast;
wire [TDATA_W-1:0] in_tdata;
wire [15:0]    in_x, in_y;
wire [2*PPC-1:0] in_color;

wire [GW-1:0]  use_r     = in_sof ? pend_r     : act_r;
wire [GW-1:0]  use_g     = in_sof ? pend_g     : act_g;
wire [GW-1:0]  use_b     = in_sof ? pend_b     : act_b;
wire [BPC-1:0] use_black = in_sof ? pend_black : act_black;
wire [1:0]     use_bayer = in_sof ? c_bayer    : act_bayer;
wire           use_bypass = in_sof ? c_bypass  : act_bypass;

always @(posedge aclk) begin
    if (rst) begin
        act_r <= ONE; act_g <= ONE; act_b <= ONE;
        act_black <= {BPC{1'b0}};
        act_bayer <= BAYER_D;
        act_bypass <= (BYPASS_DEFAULT != 0);
    end else if (fire && in_sof) begin
        act_r <= pend_r; act_g <= pend_g; act_b <= pend_b;
        act_black <= pend_black;
        act_bayer <= c_bayer;
        act_bypass <= c_bypass;
    end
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
    .cfa_phase(use_bayer),
    .gain4({use_b, use_g, use_g, use_r}),
    .offset(use_black),
    .bypass(use_bypass),
    .fire(fire), .in_tdata(in_tdata), .in_tlast(in_tlast), .in_sof(in_sof), .in_x(in_x), .in_y(in_y), .in_color(in_color)
);

// ------------------------------------------------------------------ statistics
// stage 0: the beat entering the gain pipeline, registered: the classification below then starts from flops, not
// from the skid buffer's input mux (CSI-2 RX output -> compares missed 450 MHz in the design)
reg                  s0_v, s0_sof, s0_eol;
reg  [15:0]          s0_x, s0_y;
reg  [PPC*BPC-1:0]   s0_px;
reg  [2*PPC-1:0]     s0_col;
reg  [BPC-1:0]       s0_black;

always @(posedge aclk) begin
    if (rst) begin
        s0_v <= 1'b0; s0_sof <= 1'b0; s0_eol <= 1'b0;
    end else begin
        s0_v <= fire; s0_sof <= in_sof; s0_eol <= in_tlast;
    end
    s0_x <= in_x; s0_y <= in_y;
    s0_px <= in_tdata[PPC*BPC-1:0]; s0_col <= in_color; s0_black <= use_black;
end

// stage 1: per-pixel classification (registered)
reg              s1_v, s1_sof, s1_eol;
reg  [15:0]      s1_x, s1_y;
reg  [BPC-1:0]   s1_px  [0:PPC-1];
reg  [1:0]       s1_col [0:PPC-1];
reg              s1_inc [0:PPC-1];

genvar k;
generate
for (k = 0; k < PPC; k = k + 1) begin : g_st1
    localparam [15:0] K16 = k;
    wire [BPC-1:0] raw = s0_px[k*BPC +: BPC];
    wire [15:0]    xk  = s0_x + K16;
    wire           roi = (xk >= roi_x0) && (xk < roi_x1) && (s0_y >= roi_y0) && (s0_y < roi_y1);
    always @(posedge aclk) begin
        s1_px[k]  <= (raw > s0_black) ? (raw - s0_black) : {BPC{1'b0}};
        s1_col[k] <= s0_col[2*k +: 2];
        s1_inc[k] <= roi && (raw >= c_lo) && (raw <= c_hi);
    end
end
endgenerate

always @(posedge aclk) begin
    if (rst) begin
        s1_v <= 1'b0; s1_sof <= 1'b0; s1_eol <= 1'b0; s1_x <= 16'd0; s1_y <= 16'd0;
    end else begin
        s1_v   <= s0_v;
        s1_sof <= s0_sof;
        s1_eol <= s0_eol;
        s1_x   <= s0_x;
        s1_y   <= s0_y;
    end
end

// stage 2: sums of the beat per colour (registered: the accumulators below then only add, which keeps the
// 40-bit carry chains alone in their cycle for 450 MHz)
localparam SW = BPC + 2;                 // sum of up to 4 pixels
reg              s2_v, s2_sof, s2_eol;
reg  [15:0]      s2_x, s2_y;
reg  [SW-1:0]    s2_sr, s2_sg, s2_sb;
reg  [2:0]       s2_cr, s2_cg, s2_cb;

reg  [SW-1:0] add_sr, add_sg, add_sb;
reg  [2:0]    add_cr, add_cg, add_cb;
integer j;
always @(*) begin
    add_sr = {SW{1'b0}}; add_sg = {SW{1'b0}}; add_sb = {SW{1'b0}};
    add_cr = 3'd0; add_cg = 3'd0; add_cb = 3'd0;
    for (j = 0; j < PPC; j = j + 1) begin
        if (s1_inc[j]) begin
            case (s1_col[j])
            2'd0:       begin add_sr = add_sr + {2'b00, s1_px[j]}; add_cr = add_cr + 3'd1; end
            2'd3:       begin add_sb = add_sb + {2'b00, s1_px[j]}; add_cb = add_cb + 3'd1; end
            default:    begin add_sg = add_sg + {2'b00, s1_px[j]}; add_cg = add_cg + 3'd1; end
            endcase
        end
    end
end

always @(posedge aclk) begin
    if (rst) begin
        s2_v <= 1'b0; s2_sof <= 1'b0; s2_eol <= 1'b0;
    end else begin
        s2_v <= s1_v; s2_sof <= s1_sof; s2_eol <= s1_eol;
    end
    s2_x  <= s1_x;   s2_y  <= s1_y;
    s2_sr <= add_sr; s2_sg <= add_sg; s2_sb <= add_sb;
    s2_cr <= add_cr; s2_cg <= add_cg; s2_cb <= add_cb;
end

// stage 3: accumulate; snapshot the previous frame on SOF
reg  [39:0] acc_sr, acc_sg, acc_sb;
reg  [31:0] acc_cr, acc_cg, acc_cb;
reg  [15:0] lw, lh;                      // last line width / line count
wire [39:0] inc_sr = {{(40-SW){1'b0}}, s2_sr}, inc_sg = {{(40-SW){1'b0}}, s2_sg}, inc_sb = {{(40-SW){1'b0}}, s2_sb};
wire [31:0] inc_cr = {29'd0, s2_cr}, inc_cg = {29'd0, s2_cg}, inc_cb = {29'd0, s2_cb};

always @(posedge aclk) begin
    snap_pulse <= 1'b0;
    if (rst) begin
        acc_sr <= 40'd0; acc_sg <= 40'd0; acc_sb <= 40'd0;
        acc_cr <= 32'd0; acc_cg <= 32'd0; acc_cb <= 32'd0;
        snap_sr <= 40'd0; snap_sg <= 40'd0; snap_sb <= 40'd0;
        snap_cr <= 32'd0; snap_cg <= 32'd0; snap_cb <= 32'd0;
        snap_w <= 16'd0; snap_h <= 16'd0; lw <= 16'd0; lh <= 16'd0;
        frame_cnt <= 32'd0;
    end else if (s2_v) begin
        if (s2_sof) begin
            snap_sr <= acc_sr; snap_sg <= acc_sg; snap_sb <= acc_sb;
            snap_cr <= acc_cr; snap_cg <= acc_cg; snap_cb <= acc_cb;
            snap_w  <= lw;     snap_h  <= lh;
            snap_pulse <= 1'b1;
            frame_cnt  <= frame_cnt + 32'd1;
            acc_sr <= inc_sr; acc_sg <= inc_sg; acc_sb <= inc_sb;
            acc_cr <= inc_cr; acc_cg <= inc_cg; acc_cb <= inc_cb;
        end else begin
            acc_sr <= acc_sr + inc_sr; acc_sg <= acc_sg + inc_sg; acc_sb <= acc_sb + inc_sb;
            acc_cr <= acc_cr + inc_cr; acc_cg <= acc_cg + inc_cg; acc_cb <= acc_cb + inc_cb;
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

localparam F_IDLE = 4'd0,  F_MR = 4'd1,  F_MG = 4'd2,  F_MB  = 4'd3,  F_CHK = 4'd4,
           F_RR   = 4'd5,  F_RB = 4'd6,  F_TR = 4'd7,  F_TB  = 4'd8,
           F_CL   = 4'd9,  F_CH = 4'd10, F_DF = 4'd11, F_ST  = 4'd12, F_UPD = 4'd13;

reg  [3:0]  fst;
reg         issued;
reg  [23:0] rat_r, rat_b;
reg  [29:0] tgt_r, tgt_b;
reg  [GW-1:0] tc_r, tc_b;                       // clamped targets
reg  signed [GW+1:0] d_r, d_b, s_r, s_b;        // target - gain, step

assign fsm_busy = (fst != F_IDLE);

// step = d >>> sh, at least one LSB towards the target
function signed [GW+1:0] stepf;
    input signed [GW+1:0] d;
    input [2:0]           sh;
    reg   signed [GW+1:0] s;
    begin
        s = d >>> sh;
        if (s == 0 && d > 0) s = 1;
        if (s == 0 && d < 0) s = -1;
        stepf = s;
    end
endfunction

always @(posedge aclk) begin
    alu_start <= 1'b0;
    upd_pulse <= 1'b0;
    if (rst) begin
        fst <= F_IDLE; issued <= 1'b0; alu_op <= 1'b0; alu_a <= 48'd0; alu_b <= 32'd0;
        mean_r <= 24'd0; mean_g <= 24'd0; mean_b <= 24'd0;
        rat_r <= 24'd0; rat_b <= 24'd0; tgt_r <= 30'd0; tgt_b <= 30'd0;
        tc_r <= ONE; tc_b <= ONE; d_r <= 0; d_b <= 0; s_r <= 0; s_b <= 0;
        a_r <= ONE; a_b <= ONE;
    end else begin
        case (fst)
        F_IDLE: begin
            if (!c_auto) begin
                a_r <= man_r;                 // auto starts from the manual gains
                a_b <= man_b;
            end
            if (snap_pulse) fst <= F_MR;
        end

        // means in Q.8: (sum << 8) / count
        F_MR, F_MG, F_MB: begin
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= (fst == F_MR) ? {snap_sr, 8'd0} : (fst == F_MG) ? {snap_sg, 8'd0} : {snap_sb, 8'd0};
                alu_b <= (fst == F_MR) ? snap_cr : (fst == F_MG) ? snap_cg : snap_cb;
            end else if (alu_done) begin
                issued <= 1'b0;
                case (fst)
                F_MR:    begin mean_r <= (alu_y[47:24] != 0) ? 24'hFFFFFF : alu_y[23:0]; fst <= F_MG; end
                F_MG:    begin mean_g <= (alu_y[47:24] != 0) ? 24'hFFFFFF : alu_y[23:0]; fst <= F_MB; end
                default: begin mean_b <= (alu_y[47:24] != 0) ? 24'hFFFFFF : alu_y[23:0]; fst <= F_CHK; end
                endcase
            end
        end

        F_CHK: begin
            if (!c_en || !c_auto ||
                snap_cr < c_min_cnt || snap_cg < c_min_cnt || snap_cb < c_min_cnt ||
                mean_r == 24'd0 || mean_g == 24'd0 || mean_b == 24'd0)
                fst <= F_IDLE;                // statistics only
            else
                fst <= F_RR;
        end

        // ratios in Q.10: (mean_G << 10) / mean_X
        F_RR, F_RB: begin
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= {14'd0, mean_g, 10'd0};
                alu_b <= {8'd0, (fst == F_RR) ? mean_r : mean_b};
            end else if (alu_done) begin
                issued <= 1'b0;
                if (fst == F_RR) begin rat_r <= (alu_y[47:24] != 0) ? 24'hFFFFFF : alu_y[23:0]; fst <= F_RB; end
                else             begin rat_b <= (alu_y[47:24] != 0) ? 24'hFFFFFF : alu_y[23:0]; fst <= F_TR; end
            end
        end

        // targets: ratio * GAIN_G >> 10
        F_TR, F_TB: begin
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b0; issued <= 1'b1;
                alu_a <= {24'd0, (fst == F_TR) ? rat_r : rat_b};
                alu_b <= {16'd0, man_g};
            end else if (alu_done) begin
                issued <= 1'b0;
                if (fst == F_TR) begin tgt_r <= (alu_y[47:40] != 0) ? 30'h3FFFFFFF : alu_y[39:10]; fst <= F_TB; end
                else             begin tgt_b <= (alu_y[47:40] != 0) ? 30'h3FFFFFFF : alu_y[39:10]; fst <= F_CL; end
            end
        end

        // gain += (clamp(target, GAIN_MIN, GAIN_MAX) - gain) >>> SPEED, one step per state
        F_CL: begin
            tc_r <= (tgt_r < {14'd0, c_gmin}) ? c_gmin : (tgt_r[29:16] != 14'd0) ? 16'hFFFF : tgt_r[15:0];
            tc_b <= (tgt_b < {14'd0, c_gmin}) ? c_gmin : (tgt_b[29:16] != 14'd0) ? 16'hFFFF : tgt_b[15:0];
            fst <= F_CH;
        end

        F_CH: begin
            if (tc_r > c_gmax) tc_r <= c_gmax;
            if (tc_b > c_gmax) tc_b <= c_gmax;
            fst <= F_DF;
        end

        F_DF: begin
            d_r <= $signed({2'b00, tc_r}) - $signed({2'b00, a_r});
            d_b <= $signed({2'b00, tc_b}) - $signed({2'b00, a_b});
            fst <= F_ST;
        end

        F_ST: begin
            s_r <= stepf(d_r, c_speed);
            s_b <= stepf(d_b, c_speed);
            fst <= F_UPD;
        end

        F_UPD: begin
            a_r <= a_r + s_r[GW-1:0];
            a_b <= a_b + s_b[GW-1:0];
            upd_pulse <= 1'b1;
            fst <= F_IDLE;
        end

        default: fst <= F_IDLE;
        endcase
    end
end

endmodule
