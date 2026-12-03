// Testbench top: CSI-2 RX stream -> isp_awb -> isp_ae -> sink
// plus an open-drain I2C bus with an AR1335-like slave model and a second
// master (stand-in for AXI IIC) driven from the cocotb test.
`timescale 1ns/1ps
module tb_isp #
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
    output wire        ae_irq,

    input  wire        om_scl_low,      // other master (AXI IIC stand-in)
    input  wire        om_sda_low,
    output wire        scl_pad,
    output wire        sda_pad,

    output reg  [15:0] sens_exp,        // committed exposure (after group hold)
    output reg  [15:0] sens_gain,       // committed global_gain 0x305E (0 = never written)
    output reg  [7:0]  sens_hold,
    output reg  [31:0] sens_commits,
    output reg  [31:0] sens_bytes,
    output reg  [7:0]  mux_reg,
    output reg  [31:0] bus_errors       // byte sequences the model did not expect
);

localparam TDATA_W = ((PPC*BPC+7)/8)*8;

wire [TDATA_W-1:0] w_tdata;
wire               w_tuser, w_tlast, w_tvalid, w_tready;
wire [9:0]         w_tdest;

isp_awb #(.PPC(PPC), .BPC(BPC)) u_awb (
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

wire m_scl_o, m_scl_t, m_sda_o, m_sda_t;
wire s_scl_i, s_sda_i;

// I2C writer timing for simulation: tq = 34 clocks (> 2 x 15 filter)
isp_ae #(.PPC(PPC), .BPC(BPC), .CLK_HZ(13600000), .I2C_HZ(100000)) u_ae (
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
    .irq(ae_irq),
    .iic_s_scl_i(s_scl_i), .iic_s_scl_o(1'b0), .iic_s_scl_t(!om_scl_low),
    .iic_s_sda_i(s_sda_i), .iic_s_sda_o(1'b0), .iic_s_sda_t(!om_sda_low),
    .iic_m_scl_i(scl_pad), .iic_m_scl_o(m_scl_o), .iic_m_scl_t(m_scl_t),
    .iic_m_sda_i(sda_pad), .iic_m_sda_o(m_sda_o), .iic_m_sda_t(m_sda_t)
);

// open-drain pads with pull-ups
reg  slv_sda_low;
assign scl_pad = (m_scl_t ? 1'b1 : m_scl_o);
assign sda_pad = (m_sda_t ? 1'b1 : m_sda_o) & !slv_sda_low;

// ---------------------------------------------------------------- I2C slave
// Devices: 0x36 (16-bit register address, auto-increment), 0x74 (mux, 1 byte).
// 0x0104 = grouped_parameter_hold; 0x0202/0x0203 (alias 0x3012/0x3013) = exposure and
// 0x305E/0x305F = global_gain, both committed on hold release.
reg        scl_q, sda_q, active, ack_phase, matched;
reg  [3:0] bitc;
reg  [7:0] shreg;
reg  [6:0] dev;
reg  [3:0] bidx;
reg  [15:0] raddr;
reg  [15:0] exp_shadow, gain_shadow;
reg        exp_pending, gain_pending;

wire start_c = scl_pad && scl_q && sda_q && !sda_pad;
wire stop_c  = scl_pad && scl_q && !sda_q && sda_pad;
wire rise    = scl_pad && !scl_q;
wire fall    = !scl_pad && scl_q;

task wr_reg;
    input [15:0] a;
    input [7:0]  d;
    begin
        if (a == 16'h0104) begin
            sens_hold <= d;
            if (d == 8'd0 && (exp_pending || gain_pending)) begin
                if (exp_pending)  sens_exp  <= exp_shadow;
                if (gain_pending) sens_gain <= gain_shadow;
                exp_pending <= 1'b0; gain_pending <= 1'b0; sens_commits <= sens_commits + 1;
            end
        end else if (a == 16'h305E) begin
            gain_shadow[15:8] <= d;
        end else if (a == 16'h305F) begin
            if (sens_hold == 8'd0) begin
                sens_gain <= {gain_shadow[15:8], d}; sens_commits <= sens_commits + 1;
            end else begin
                gain_shadow[7:0] <= d; gain_pending <= 1'b1;
            end
        end else if (a == 16'h0202 || a == 16'h3012) begin
            exp_shadow[15:8] <= d;
        end else if (a == 16'h0203 || a == 16'h3013) begin
            if (sens_hold == 8'd0) begin
                sens_exp <= {exp_shadow[15:8], d}; sens_commits <= sens_commits + 1;
            end else begin
                exp_shadow[7:0] <= d; exp_pending <= 1'b1;
            end
        end else
            bus_errors <= bus_errors + 1;
    end
endtask

always @(posedge aclk) begin
    if (!aresetn) begin
        scl_q <= 1'b1; sda_q <= 1'b1; active <= 1'b0; ack_phase <= 1'b0; matched <= 1'b0;
        bitc <= 4'd0; shreg <= 8'd0; dev <= 7'd0; bidx <= 4'd0; raddr <= 16'd0;
        slv_sda_low <= 1'b0;
        sens_exp <= 16'd0; sens_hold <= 8'd0; sens_commits <= 32'd0; sens_bytes <= 32'd0;
        mux_reg <= 8'd0; bus_errors <= 32'd0; exp_shadow <= 16'd0; exp_pending <= 1'b0;
        sens_gain <= 16'd0; gain_shadow <= 16'd0; gain_pending <= 1'b0;
    end else begin
        scl_q <= scl_pad;
        sda_q <= sda_pad;
        if (start_c) begin
            active <= 1'b1; ack_phase <= 1'b0; bitc <= 4'd0; bidx <= 4'd0; slv_sda_low <= 1'b0;
        end else if (stop_c) begin
            active <= 1'b0; ack_phase <= 1'b0; slv_sda_low <= 1'b0;
        end else if (active) begin
            if (rise && !ack_phase && bitc != 4'd8) begin
                shreg <= {shreg[6:0], sda_pad};
                bitc  <= bitc + 4'd1;
            end else if (fall && bitc == 4'd8 && !ack_phase) begin
                ack_phase <= 1'b1;
                sens_bytes <= sens_bytes + 1;
                if (bidx == 4'd0) begin
                    dev     <= shreg[7:1];
                    matched <= !shreg[0] && (shreg[7:1] == 7'h36 || shreg[7:1] == 7'h74);
                    slv_sda_low <= !shreg[0] && (shreg[7:1] == 7'h36 || shreg[7:1] == 7'h74);
                end else if (matched) begin
                    slv_sda_low <= 1'b1;
                    if (dev == 7'h74) mux_reg <= shreg;
                    else if (bidx == 4'd1) raddr[15:8] <= shreg;
                    else if (bidx == 4'd2) raddr[7:0]  <= shreg;
                    else begin
                        wr_reg(raddr, shreg);
                        raddr <= raddr + 16'd1;
                    end
                end
            end else if (fall && ack_phase) begin
                ack_phase   <= 1'b0;
                slv_sda_low <= 1'b0;
                bitc        <= 4'd0;
                bidx        <= bidx + 4'd1;
            end
        end
    end
end

endmodule
