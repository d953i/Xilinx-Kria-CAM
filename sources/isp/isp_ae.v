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
//            limited to 7/8 E when more than count >> SAT_SHIFT pixels saturate
//   E     += (E_tgt - E) >> SPEED,  clamped to [Lmin * Amin * Gmin, Lmax * Amax * Gmax]
//   no update while |mean - TARGET| <= TOL (and highlights are not saturated)
//
// SENSOR_EN = 0: E is the digital gain applied by this block (Q6.10).
// SENSOR_EN = 1: E is split, in this order of preference, into
//   - sensor integration lines (EXP_REG),
//   - with AGAIN_EN, sensor analog gain (GAIN_REG): G = E / lines, clamped to
//     [Amin, Amax] and rounded down to the AR1335 steps 2^(c-1) * (1 + f/16)
//     (coarse c = 1..3 in code bits [6:4], fine f = 0..15 in bits [3:0], ORed into
//     GAIN_BASE, whose bits [15:7] are the sensor's own digital gain, 0x2000 = 1.0),
//   - a residual digital gain (G / A, about 1.0..1.0625 while A is in range),
//     which is applied SENSOR_DELAY frames later so that it lands on the same
//     frame as the new sensor exposure.
//   Lines and gain are written over I2C inside one grouped-parameter hold.
//
// The sensor I2C bus is shared with the AXI IIC that Linux uses: IIC_S takes
// the AXI IIC pins, IIC_M goes to the pads; the two masters are wired-AND and
// the internal writer waits for bus free / handles arbitration loss.
//
// BYPASS (0x78) bit 0: from the next SOF the video leaves unmodified (raw TDATA,
// TUSER/TDEST/TLAST as received, same latency), and from now on the control loop
// stops and nothing is written to the sensor (auto or manual); statistics keep
// running. Clearing it resynchronises E from the sensor state and rewrites both
// the integration time and the analog gain on the next update.
//
// Gains are unsigned Q6.10 (0x0400 = 1.0). Register map: docs/ISP_AE_AWB.md.
module isp_ae #
(
    parameter PPC              = 2,
    parameter BPC              = 10,
    parameter TUSER_W          = 1,
    parameter TDEST_W          = 10,
    parameter CLK_HZ           = 300000000,
    parameter ENABLE_DEFAULT   = 1,
    parameter AUTO_DEFAULT     = 1,
    parameter TARGET_DEFAULT   = 256,      // mean target, pixel units (25% of RAW10)
    parameter I2C_DEV_DEFAULT  = 7'h36,    // sensor 7-bit I2C address
    parameter EXP_REG_DEFAULT  = 16'h0202, // coarse_integration_time (CCS address, as the AR1335 driver)
    parameter HOLD_REG_DEFAULT = 16'h0104, // grouped_parameter_hold
    parameter MUX_ADDR_DEFAULT = 7'h74,    // KV260 camera I2C mux (PCA9546)
    parameter MUX_VAL_DEFAULT  = 8'h02,    // channel 1 = IAS1 AR1335
    parameter LINES_MAX_DEFAULT = 3149,    // AR1335 13MP/12MP/4K: frame_length_lines 0x0C4E - 1
    parameter LINES_DEFAULT    = 3118,     // integration lines the driver's mode tables program
    parameter GAIN_REG_DEFAULT = 16'h305E, // AR1335 global_gain (as the driver's set_gain)
    parameter GAIN_BASE_DEFAULT = 16'h2000,// global_gain bits [15:7]: sensor digital gain 64/64
    parameter AGAIN_MAX_DEFAULT = 16'h1F00,// 7.75 = 4 x (1 + 15/16), the driver's max_again
    parameter BYPASS_DEFAULT   = 1,        // 1: bypassed out of reset (video raw, no sensor writes)
                                           //    until software clears BYPASS
    parameter I2C_HZ           = 100000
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
    output wire                                irq,

    // I2C from AXI IIC (mirrored master interface)
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_S SCL_I" *)
    (* X_INTERFACE_MODE = "slave" *)
    output wire                                iic_s_scl_i,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_S SCL_O" *)
    input  wire                                iic_s_scl_o,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_S SCL_T" *)
    input  wire                                iic_s_scl_t,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_S SDA_I" *)
    output wire                                iic_s_sda_i,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_S SDA_O" *)
    input  wire                                iic_s_sda_o,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_S SDA_T" *)
    input  wire                                iic_s_sda_t,

    // I2C to the camera pads
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_M SCL_I" *)
    (* X_INTERFACE_MODE = "master" *)
    input  wire                                iic_m_scl_i,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_M SCL_O" *)
    output wire                                iic_m_scl_o,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_M SCL_T" *)
    output wire                                iic_m_scl_t,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_M SDA_I" *)
    input  wire                                iic_m_sda_i,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_M SDA_O" *)
    output wire                                iic_m_sda_o,
    (* X_INTERFACE_INFO = "xilinx.com:interface:iic:1.0 IIC_M SDA_T" *)
    output wire                                iic_m_sda_t
);

localparam TDATA_W = ((PPC*BPC+7)/8)*8;
localparam GW      = 16;
localparam GF      = 10;
localparam [GW-1:0]  ONE    = 16'h0400;
localparam [31:0]    ID     = 32'h41455F31;     // "AE_1"
localparam [BPC-1:0] PMAX   = {BPC{1'b1}};
localparam [BPC-1:0] TGT_D  = TARGET_DEFAULT;
localparam [BPC-1:0] SAT_D  = PMAX - 8;
localparam [6:0]     DEV_D  = I2C_DEV_DEFAULT;
localparam [15:0]    EXPR_D = EXP_REG_DEFAULT;
localparam [15:0]    HLDR_D = HOLD_REG_DEFAULT;
localparam [6:0]     MUXA_D = MUX_ADDR_DEFAULT;
localparam [7:0]     MUXV_D = MUX_VAL_DEFAULT;
localparam [15:0]    LMAX_D = LINES_MAX_DEFAULT;
localparam [15:0]    LINE_D = LINES_DEFAULT;
localparam [15:0]    GREG_D = GAIN_REG_DEFAULT;
localparam [15:0]    GBAS_D = GAIN_BASE_DEFAULT;
localparam [15:0]    AGMX_D = AGAIN_MAX_DEFAULT;
localparam [31:0]    TQ_32  = CLK_HZ / (4 * I2C_HZ);
localparam [15:0]    TQ_D   = TQ_32[15:0];
localparam [15:0]    PPC16  = PPC;

wire rst = !aresetn;

// ------------------------------------------------------------------ registers
wire        wr_en;
wire [5:0]  wr_idx, rd_idx;
wire [31:0] wr_data;
wire [3:0]  wr_strb;
reg  [31:0] rd_data;

isp_axil_regs #(.AW(8)) u_regs (
    .clk(aclk), .rstn(aresetn),
    .s_axi_awaddr(s_axi_awaddr), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
    .s_axi_araddr(s_axi_araddr), .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
    .wr_en(wr_en), .wr_idx(wr_idx), .wr_data(wr_data), .wr_strb(wr_strb),
    .rd_idx(rd_idx), .rd_data(rd_data)
);

reg            c_en, c_auto, c_sensor, c_hold, c_irq_en, c_mux, c_again;
reg            c_bypass;        // BYPASS[0]: video raw from the next SOF, no sensor writes
reg            act_bypass;      // bypass state of the current frame
reg  [GW-1:0]  c_agmin, c_agmax, man_ag;
reg  [15:0]    c_gain_reg, c_gain_base;
reg  [BPC-1:0] c_target, c_sat_th;
reg  [15:0]    c_tol;
reg  [2:0]     c_speed;
reg  [7:0]     c_period, c_delay;
reg  [GW-1:0]  c_dgmin, c_dgmax, man_dg;
reg  [15:0]    c_lmin, c_lmax, man_lines;
reg  [3:0]     c_sat_sh;
reg  [15:0]    roi_x0, roi_x1, roi_y0, roi_y1;
reg  [6:0]     c_dev, c_mux_addr;
reg  [7:0]     c_mux_val;
reg  [15:0]    c_tq, c_exp_reg, c_hold_reg;
reg  [31:0]    c_min_cnt;
reg            st_frame, st_upd, st_nack, st_arb;

reg  [39:0]    snap_sum;
reg  [31:0]    snap_cnt, snap_sat;
reg  [15:0]    snap_w, snap_h;
reg            snap_pulse;
reg  [31:0]    frame_cnt;
reg  [23:0]    mean;            // Q.4
reg            converged;

reg  [39:0]    exp_q;           // total exposure, Q.10
reg  [15:0]    lines_cur;       // sensor lines in effect / commanded
reg  [15:0]    lines_wr;        // last value written to the sensor
reg  [GW-1:0]  dg_next;         // auto digital gain waiting to be applied
reg  [7:0]     dg_wait;         // frame starts to wait before applying dg_next
reg  [GW-1:0]  act_dg;          // digital gain of the current frame
reg  [GW-1:0]  again_cur;       // sensor analog gain in effect / commanded (quantized)
reg  [15:0]    code_wr;         // last gain code written to the sensor
reg            code_valid;      // code_wr was written since the last (re)start
reg            upd_pulse;
wire           fsm_busy;

wire           i2c_busy, i2c_done, i2c_nack, i2c_arb;
reg  [15:0]    i2c_writes;
reg  [7:0]     i2c_nacks, i2c_arbs;

always @(posedge aclk) begin
    if (rst) begin
        c_en       <= (ENABLE_DEFAULT != 0);
        c_auto     <= (AUTO_DEFAULT != 0);
        c_sensor   <= 1'b0;
        c_hold     <= 1'b1;
        c_irq_en   <= 1'b0;
        c_mux      <= 1'b0;
        c_again    <= 1'b1;
        c_bypass   <= (BYPASS_DEFAULT != 0);
        c_agmin    <= ONE;
        c_agmax    <= AGMX_D;
        man_ag     <= ONE;
        c_gain_reg <= GREG_D;
        c_gain_base <= GBAS_D;
        c_target   <= TGT_D;
        c_tol      <= 16'd8;
        c_speed    <= 3'd2;
        c_period   <= 8'd1;
        c_delay    <= 8'd2;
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
        c_dev      <= DEV_D;
        c_tq       <= TQ_D;
        c_exp_reg  <= EXPR_D;
        c_hold_reg <= HLDR_D;
        c_mux_addr <= MUXA_D;
        c_mux_val  <= MUXV_D;
        c_min_cnt  <= 32'd1024;
        st_frame <= 1'b0; st_upd <= 1'b0; st_nack <= 1'b0; st_arb <= 1'b0;
    end else begin
        if (snap_pulse) st_frame <= 1'b1;
        if (upd_pulse)  st_upd   <= 1'b1;
        if (i2c_nack)   st_nack  <= 1'b1;
        if (i2c_arb)    st_arb   <= 1'b1;
        if (wr_en) begin
            case (wr_idx)
            6'd0:  begin
                       c_en <= wr_data[0]; c_auto <= wr_data[1]; c_sensor <= wr_data[2];
                       c_hold <= wr_data[3]; c_irq_en <= wr_data[4]; c_mux <= wr_data[5];
                       c_again <= wr_data[6];
                   end
            6'd1:  begin
                       if (wr_data[0]) st_frame <= 1'b0;
                       if (wr_data[1]) st_upd   <= 1'b0;
                       if (wr_data[2]) st_nack  <= 1'b0;
                       if (wr_data[3]) st_arb   <= 1'b0;
                   end
            6'd2:  begin c_target <= wr_data[BPC-1:0]; c_tol <= wr_data[31:16]; end
            6'd3:  begin c_speed <= wr_data[2:0]; c_period <= wr_data[15:8]; c_delay <= wr_data[23:16]; end
            6'd4:  begin c_dgmin <= wr_data[15:0]; c_dgmax <= wr_data[31:16]; end
            6'd5:  begin c_lmin <= wr_data[15:0]; c_lmax <= wr_data[31:16]; end
            6'd6:  man_dg <= wr_data[15:0];
            6'd7:  man_lines <= wr_data[15:0];
            6'd8:  begin c_sat_th <= wr_data[BPC-1:0]; c_sat_sh <= wr_data[19:16]; end
            6'd9:  begin roi_x0 <= wr_data[15:0]; roi_x1 <= wr_data[31:16]; end
            6'd10: begin roi_y0 <= wr_data[15:0]; roi_y1 <= wr_data[31:16]; end
            6'd11: begin c_dev <= wr_data[6:0]; c_tq <= wr_data[31:16]; end
            6'd12: begin c_exp_reg <= wr_data[15:0]; c_hold_reg <= wr_data[31:16]; end
            6'd13: begin c_mux_addr <= wr_data[6:0]; c_mux_val <= wr_data[15:8]; end
            6'd14: c_min_cnt <= wr_data;
            6'd15: begin c_agmin <= wr_data[15:0]; c_agmax <= wr_data[31:16]; end
            6'd25: begin c_gain_reg <= wr_data[15:0]; c_gain_base <= wr_data[31:16]; end
            6'd26: man_ag <= wr_data[15:0];
            6'd30: c_bypass <= wr_data[0];
            default: ;
            endcase
        end
    end
end

always @(*) begin
    case (rd_idx)
    6'd0:  rd_data = {25'd0, c_again, c_mux, c_irq_en, c_hold, c_sensor, c_auto, c_en};
    6'd1:  rd_data = {22'd0, fsm_busy, i2c_busy, 3'd0, converged, st_arb, st_nack, st_upd, st_frame};
    6'd2:  rd_data = {c_tol, {(16-BPC){1'b0}}, c_target};
    6'd3:  rd_data = {8'd0, c_delay, c_period, 5'd0, c_speed};
    6'd4:  rd_data = {c_dgmax, c_dgmin};
    6'd5:  rd_data = {c_lmax, c_lmin};
    6'd6:  rd_data = {16'd0, man_dg};
    6'd7:  rd_data = {16'd0, man_lines};
    6'd8:  rd_data = {12'd0, c_sat_sh, {(16-BPC){1'b0}}, c_sat_th};
    6'd9:  rd_data = {roi_x1, roi_x0};
    6'd10: rd_data = {roi_y1, roi_y0};
    6'd11: rd_data = {c_tq, 9'd0, c_dev};
    6'd12: rd_data = {c_hold_reg, c_exp_reg};
    6'd13: rd_data = {16'd0, c_mux_val, 1'b0, c_mux_addr};
    6'd14: rd_data = c_min_cnt;
    6'd15: rd_data = {c_agmax, c_agmin};
    6'd16: rd_data = {8'd0, mean};
    6'd17: rd_data = snap_cnt;
    6'd18: rd_data = snap_sat;
    6'd19: rd_data = {16'd0, act_dg};
    6'd20: rd_data = {16'd0, lines_cur};
    6'd21: rd_data = exp_q[31:0];
    6'd22: rd_data = frame_cnt;
    6'd23: rd_data = {i2c_arbs, i2c_nacks, i2c_writes};
    6'd24: rd_data = {snap_h, snap_w};
    6'd25: rd_data = {c_gain_base, c_gain_reg};
    6'd26: rd_data = {16'd0, man_ag};
    6'd27: rd_data = {code_valid ? code_wr : 16'd0, again_cur};
    6'd30: rd_data = {23'd0, act_bypass, 7'd0, c_bypass};
    6'd31: rd_data = ID;
    default: rd_data = 32'd0;
    endcase
end

assign irq = c_irq_en & st_frame;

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

always @(posedge aclk) begin
    if (rst)
        act_bypass <= (BYPASS_DEFAULT != 0);
    else if (sof_fire)
        act_bypass <= c_bypass;
end

isp_px_gain #(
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

always @(posedge aclk) begin
    snap_pulse <= 1'b0;
    if (rst) begin
        acc_sum <= 40'd0; acc_cnt <= 32'd0; acc_sat <= 32'd0;
        snap_sum <= 40'd0; snap_cnt <= 32'd0; snap_sat <= 32'd0;
        snap_w <= 16'd0; snap_h <= 16'd0; lw <= 16'd0; lh <= 16'd0;
        frame_cnt <= 32'd0;
    end else if (s1_v) begin
        if (s1_sof) begin
            snap_sum <= acc_sum; snap_cnt <= acc_cnt; snap_sat <= acc_sat;
            snap_w <= lw; snap_h <= lh;
            snap_pulse <= 1'b1;
            frame_cnt <= frame_cnt + 32'd1;
            acc_sum <= add_sum; acc_cnt <= add_cnt; acc_sat <= add_sat;
        end else begin
            acc_sum <= acc_sum + add_sum;
            acc_cnt <= acc_cnt + add_cnt;
            acc_sat <= acc_sat + add_sat;
        end
        if (s1_eol) begin
            lw <= s1_x + PPC16;
            lh <= s1_y + 16'd1;
        end
    end
end

// ------------------------------------------------------------------ I2C
reg         i2c_start;
reg         i2c_req;
reg  [15:0] i2c_val, i2c_gval;
reg         i2c_exp_en, i2c_gain_en;
wire        ae_scl_low, ae_sda_low;

isp_i2c_seq u_i2c (
    .clk(aclk), .rst(rst), .tq(c_tq),
    .start(i2c_start), .dev_addr(c_dev),
    .mux_en(c_mux), .mux_addr(c_mux_addr), .mux_val(c_mux_val),
    .hold_en(c_hold), .hold_reg(c_hold_reg),
    .exp_en(i2c_exp_en), .exp_reg(c_exp_reg), .exp_val(i2c_val),
    .gain_en(i2c_gain_en), .gain_reg(c_gain_reg), .gain_val(i2c_gval),
    .busy(i2c_busy), .done(i2c_done), .nack(i2c_nack), .arb_lost(i2c_arb),
    .scl_i(iic_m_scl_i), .sda_i(iic_m_sda_i),
    .scl_low(ae_scl_low), .sda_low(ae_sda_low)
);

// wired-AND of the AXI IIC and the exposure writer
wire axi_scl_low = !iic_s_scl_t && !iic_s_scl_o;
wire axi_sda_low = !iic_s_sda_t && !iic_s_sda_o;
assign iic_m_scl_o = 1'b0;
assign iic_m_sda_o = 1'b0;
assign iic_m_scl_t = !(axi_scl_low || ae_scl_low);
assign iic_m_sda_t = !(axi_sda_low || ae_sda_low);
assign iic_s_scl_i = iic_m_scl_i;
assign iic_s_sda_i = iic_m_sda_i;

always @(posedge aclk) begin
    if (rst) begin
        i2c_writes <= 16'd0; i2c_nacks <= 8'd0; i2c_arbs <= 8'd0;
    end else begin
        if (i2c_done)                       i2c_writes <= i2c_writes + 16'd1;
        if (i2c_nack && i2c_nacks != 8'hFF) i2c_nacks  <= i2c_nacks + 8'd1;
        if (i2c_arb  && i2c_arbs  != 8'hFF) i2c_arbs   <= i2c_arbs + 8'd1;
    end
end

// ------------------------------------------------------------------ analog gain steps
// AR1335 global_gain analog part: 2^(c-1) * (1 + f/16), coarse c = 1..3, fine f = 0..15
// (1.0 .. 7.75). Rounds down (below 1.0 gives 1.0). Returns {c, f, gain Q6.10}.
function [22:0] again_q;
    input [15:0] a;
    reg   [15:0] d;
    reg   [3:0]  f;
    begin
        if (a >= 16'h1000) begin
            d = (a - 16'h1000) >> 8;
            f = (d > 16'd15) ? 4'd15 : d[3:0];
            again_q = {3'd3, f, 16'h1000 + {4'd0, f, 8'd0}};
        end else if (a >= 16'h0800) begin
            d = (a - 16'h0800) >> 7;
            f = d[3:0];
            again_q = {3'd2, f, 16'h0800 + {5'd0, f, 7'd0}};
        end else if (a >= 16'h0400) begin
            d = (a - 16'h0400) >> 6;
            f = d[3:0];
            again_q = {3'd1, f, 16'h0400 + {6'd0, f, 6'd0}};
        end else
            again_q = {3'd1, 4'd0, 16'h0400};
    end
endfunction

// manual analog gain, registered (two cycles behind MAN_AGAIN / GAIN_BASE writes)
reg  [22:0] man_aq;
reg  [15:0] man_code;
always @(posedge aclk) begin
    man_aq   <= again_q(man_ag);
    man_code <= c_gain_base | {9'd0, man_aq[22:16]};
end

// ------------------------------------------------------------------ control FSM
reg         alu_start, alu_op;
reg  [47:0] alu_a;
reg  [31:0] alu_b;
wire        alu_busy, alu_done;
wire [47:0] alu_y;

isp_seq_alu u_alu (
    .clk(aclk), .rst(rst), .start(alu_start), .op_div(alu_op),
    .a(alu_a), .b(alu_b), .busy(alu_busy), .done(alu_done), .y(alu_y)
);

localparam F_IDLE  = 5'd0,  F_MEAN = 5'd1,  F_PRE  = 5'd2,  F_CHK  = 5'd3,  F_RESYNC = 5'd4,
           F_NUM   = 5'd5,  F_DIV  = 5'd6,  F_SAT  = 5'd7,  F_DIFF = 5'd8,  F_STEP   = 5'd9,
           F_ADD   = 5'd10, F_EMIN = 5'd11, F_EMAX = 5'd12, F_CLO  = 5'd13, F_CHI    = 5'd14,
           F_DG    = 5'd15, F_LCL  = 5'd16, F_DG2  = 5'd17, F_GHI  = 5'd18, F_GLO    = 5'd19,
           F_APPLY = 5'd20, F_LA   = 5'd21, F_GMIN = 5'd22, F_GMAX = 5'd23, F_AREQ   = 5'd24,
           F_AQ    = 5'd25, F_ADIV = 5'd26, F_RES2 = 5'd27;

reg  [4:0]  fst;
reg         issued;
reg  [7:0]  per_cnt;
reg         sensor_prev, auto_prev, again_prev;
reg         bypass_prev;        // the loop was halted by BYPASS since the last resync
reg  [47:0] num;
reg  [39:0] e_tgt, e_next, e_min, e_max, e_bo;
reg  [39:0] la;                 // lines x analog gain in effect (Q.10)
reg  [31:0] g_min, g_max;       // Amin x Gmin, Amax x Gmax (Q.10)
reg  [23:0] g_tot;              // E / lines (Q.10)
reg  [GW-1:0] a_req, a_q;       // analog gain wanted / after rounding to a sensor step
reg  [6:0]  a_code;
reg  [15:0] a_full;             // GAIN_BASE | code
reg  signed [41:0] d40, s40;
reg  [23:0] err_r;
reg  [31:0] sat_lim;
reg  [15:0] lines_new;
reg  [GW-1:0] dg_new, dg_tmp;
reg         sat_over;

assign fsm_busy = (fst != F_IDLE);

wire [15:0] lines_eff  = c_sensor ? lines_cur : 16'd1;
wire [15:0] lmin_eff   = c_sensor ? c_lmin    : 16'd1;
wire [15:0] lmax_eff   = c_sensor ? c_lmax    : 16'd1;
wire        again_on   = c_sensor && c_again;
wire [GW-1:0] ag_eff    = again_on ? again_cur : ONE;
wire [GW-1:0] agmin_eff = again_on ? c_agmin   : ONE;
wire [GW-1:0] agmax_eff = again_on ? c_agmax   : ONE;
wire [7:0]  per_req    = (c_period == 8'd0) ? 8'd1 : c_period;
wire [7:0]  per_sens   = c_delay + 8'd1;
wire [7:0]  per_eff    = (c_sensor && per_sens > per_req) ? per_sens : per_req;
wire [23:0] tgt_q4     = {10'd0, c_target, 4'd0};
wire [23:0] tol_q4     = {4'd0, c_tol, 4'd0};
wire [39:0] e_lines    = {10'd0, e_next[39:10]};            // floor(E) in lines
wire        sat_hit    = (c_sat_sh != 4'd0) && (snap_sat > sat_lim);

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
    i2c_start <= 1'b0;
    if (rst) begin
        fst <= F_IDLE; issued <= 1'b0; alu_op <= 1'b0; alu_a <= 48'd0; alu_b <= 32'd0;
        per_cnt <= 8'd0; sensor_prev <= 1'b0; auto_prev <= 1'b0; again_prev <= 1'b0;
        bypass_prev <= 1'b0;
        num <= 48'd0; e_tgt <= 40'd0; e_next <= 40'd0; e_min <= 40'd0; e_max <= 40'd0; e_bo <= 40'd0;
        la <= 40'd0; g_min <= 32'd0; g_max <= 32'd0; g_tot <= 24'd0;
        a_req <= ONE; a_q <= ONE; a_code <= 7'd0; a_full <= 16'd0;
        d40 <= 42'sd0; s40 <= 42'sd0; err_r <= 24'd0; sat_lim <= 32'd0;
        lines_new <= 16'd0; dg_new <= ONE; dg_tmp <= ONE; sat_over <= 1'b0;
        mean <= 24'd0; converged <= 1'b0;
        exp_q <= {24'd0, ONE};
        lines_cur <= LINE_D; lines_wr <= 16'd0;
        again_cur <= ONE; code_wr <= 16'd0; code_valid <= 1'b0;
        dg_next <= ONE; dg_wait <= 8'd0;
        i2c_req <= 1'b0; i2c_val <= 16'd0; i2c_gval <= 16'd0;
        i2c_exp_en <= 1'b0; i2c_gain_en <= 1'b0;
    end else begin
        // frame-start countdown for a pending digital gain
        if (sof_fire && dg_wait != 8'd0)
            dg_wait <= dg_wait - 8'd1;

        // issue queued sensor writes when the I2C sequencer is free
        if (i2c_req && !i2c_busy && !i2c_start) begin
            i2c_start <= 1'b1;
            i2c_req   <= 1'b0;
        end

        case (fst)
        F_IDLE: begin
            if (!c_auto || !c_sensor)
                lines_cur <= man_lines;
            if (!c_auto) begin
                dg_next <= man_dg;
                dg_wait <= 8'd0;
                if (again_on)
                    again_cur <= man_aq[15:0];
                if (c_sensor && !c_bypass && !i2c_req && !i2c_busy &&
                    (man_lines != lines_wr || (c_again && (!code_valid || man_code != code_wr)))) begin
                    i2c_val     <= man_lines;           // manual sensor exposure / analog gain
                    i2c_gval    <= man_code;
                    i2c_exp_en  <= (man_lines != lines_wr);
                    i2c_gain_en <= c_again && (!code_valid || man_code != code_wr);
                    lines_wr    <= man_lines;
                    if (c_again) begin
                        code_wr    <= man_code;
                        code_valid <= 1'b1;
                    end
                    i2c_req     <= 1'b1;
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
                fst  <= F_PRE;
            end
        end

        F_PRE: begin
            err_r   <= (mean > tgt_q4) ? (mean - tgt_q4) : (tgt_q4 - mean);
            sat_lim <= snap_cnt >> c_sat_sh;
            e_bo    <= exp_q - {3'd0, exp_q[39:3]};      // 7/8 E
            fst     <= F_CHK;
        end

        F_CHK: begin
            sat_over  <= sat_hit;
            converged <= (err_r <= tol_q4);
            if (!c_en || c_bypass) begin
                if (c_bypass)
                    bypass_prev <= 1'b1;                 // resync when BYPASS is cleared
                fst <= F_IDLE;
            end else if (!c_auto || c_sensor != sensor_prev || c_auto != auto_prev || c_again != again_prev ||
                         bypass_prev) begin
                sensor_prev <= c_sensor;
                auto_prev   <= c_auto;
                again_prev  <= c_again;
                bypass_prev <= 1'b0;
                per_cnt     <= 8'd0;
                if (c_sensor != sensor_prev || c_again != again_prev || bypass_prev)
                    code_valid <= 1'b0;                  // (re)write the analog gain
                if (bypass_prev)
                    lines_wr <= 16'd0;                   // and the integration time: the sensor
                                                         // may have been set by hand meanwhile
                fst <= F_RESYNC;                         // E = L * A * current gain
            end else if (per_cnt + 8'd1 < per_eff) begin
                per_cnt <= per_cnt + 8'd1;
                fst <= F_IDLE;
            end else begin
                per_cnt <= 8'd0;
                if (snap_cnt < c_min_cnt || (err_r <= tol_q4 && !sat_hit))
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

        F_SAT: begin                                     // highlight protection
            if (sat_over && e_tgt > e_bo) e_tgt <= e_bo;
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

        F_CLO: begin
            if (e_next < e_min) e_next <= e_min;
            fst <= F_CHI;
        end

        F_CHI: begin
            if (e_next > e_max) e_next <= e_max;
            fst <= F_DG;
        end

        F_DG: begin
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
            if (!again_on) begin
                dg_tmp <= (g_tot[23:16] != 8'd0) ? 16'hFFFF : g_tot[15:0];
                fst    <= F_GHI;
            end else begin
                a_req  <= (g_tot < {8'd0, c_agmin}) ? c_agmin :
                          (g_tot > {8'd0, c_agmax}) ? c_agmax : g_tot[15:0];
                fst    <= F_AQ;
            end
        end

        F_AQ: begin                                      // round down to a sensor gain step
            {a_code, a_q} <= again_q(a_req);
            fst <= F_ADIV;
        end

        F_ADIV: begin                                    // residual digital gain = G / A
            if (!issued) begin
                alu_start <= 1'b1; alu_op <= 1'b1; issued <= 1'b1;
                alu_a <= {14'd0, g_tot, 10'd0};
                alu_b <= {16'd0, a_q};
                a_full <= c_gain_base | {9'd0, a_code};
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
            if ((c_sensor && lines_new != lines_wr) || (again_on && (!code_valid || a_full != code_wr))) begin
                i2c_val     <= lines_new;
                i2c_gval    <= a_full;
                // a request still waiting for the bus keeps its writes
                i2c_exp_en  <= (c_sensor && lines_new != lines_wr) || (i2c_req && i2c_exp_en);
                i2c_gain_en <= (again_on && (!code_valid || a_full != code_wr)) || (i2c_req && i2c_gain_en);
                lines_wr    <= lines_new;
                if (again_on) begin
                    code_wr    <= a_full;
                    code_valid <= 1'b1;
                end
                i2c_req     <= 1'b1;
                // the write goes out in this frame (N); the sensor shows it in
                // frame N + SENSOR_DELAY, which is SENSOR_DELAY - 1 SOFs after the next one
                dg_wait     <= (c_delay == 8'd0) ? 8'd0 : c_delay - 8'd1;
            end else
                dg_wait     <= 8'd0;
            upd_pulse <= 1'b1;
            fst <= F_IDLE;
        end

        default: fst <= F_IDLE;
        endcase
    end
end
endmodule
