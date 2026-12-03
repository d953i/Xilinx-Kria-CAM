// Multi-master safe I2C register-write sequencer for sensor exposure updates.
//
// Writes up to five transactions per 'start':
//   1. mux select   : [mux_addr W] [mux_val]                     (mux_en)
//   2. group hold on: [dev W] [hold_reg H] [hold_reg L] [0x01]  (hold_en)
//   3. exposure     : [dev W] [exp_reg H] [exp_reg L] [val H] [val L]     (exp_en)
//   4. analog gain  : [dev W] [gain_reg H] [gain_reg L] [val H] [val L]   (gain_en)
//   5. group hold off: [dev W] [hold_reg H] [hold_reg L] [0x00] (hold_en)
//
// The bus is shared (wired-AND) with another master (AXI IIC used by Linux):
// a transaction starts only after STOP + bus-free time, arbitration loss is
// detected on SDA and the transaction is retried after the other master's STOP,
// and SCL stretching is honoured. A NACK aborts the transaction (STOP) and the
// sequence continues, so a group hold is always released.
//
// Timing: tq clocks per quarter SCL period, SCL ~ clk / (4 * tq).
// tq must be > 2 * FILT (input glitch filter length).
module isp_i2c_seq #
(
    parameter FILT = 15                 // input glitch filter, clk cycles
)
(
    input  wire        clk,
    input  wire        rst,
    input  wire [15:0] tq,

    input  wire        start,
    input  wire [6:0]  dev_addr,
    input  wire        mux_en,
    input  wire [6:0]  mux_addr,
    input  wire [7:0]  mux_val,
    input  wire        hold_en,
    input  wire [15:0] hold_reg,
    input  wire        exp_en,
    input  wire [15:0] exp_reg,
    input  wire [15:0] exp_val,
    input  wire        gain_en,
    input  wire [15:0] gain_reg,
    input  wire [15:0] gain_val,

    output reg         busy,
    output reg         done,            // pulse: sequence finished
    output reg         nack,            // pulse: byte not acknowledged
    output reg         arb_lost,        // pulse: arbitration lost (will retry)

    input  wire        scl_i,           // bus (pad) levels
    input  wire        sda_i,
    output reg         scl_low,         // 1 = pull SCL low
    output reg         sda_low          // 1 = pull SDA low
);

// ------------------------------------------------------------ bus monitor
(* ASYNC_REG = "TRUE" *) reg [1:0] scl_sync, sda_sync;
reg [4:0] scl_fc, sda_fc;
reg       scl_f, sda_f, scl_p, sda_p;
reg       bus_busy;
reg [19:0] idle_cnt;

wire [19:0] t_free    = {2'b00, tq, 2'b00};      // 4 tq of idle before START
wire [19:0] t_timeout = {tq, 4'b0000};           // 16 tq idle clears busy

always @(posedge clk) begin
    if (rst) begin
        scl_sync <= 2'b11; sda_sync <= 2'b11;
        scl_fc <= 5'd0; sda_fc <= 5'd0;
        scl_f <= 1'b1; sda_f <= 1'b1; scl_p <= 1'b1; sda_p <= 1'b1;
        bus_busy <= 1'b0;
        idle_cnt <= 20'd0;
    end else begin
        scl_sync <= {scl_sync[0], scl_i};
        sda_sync <= {sda_sync[0], sda_i};

        if (scl_sync[1] == scl_f) scl_fc <= 5'd0;
        else if (scl_fc == FILT) begin scl_f <= scl_sync[1]; scl_fc <= 5'd0; end
        else scl_fc <= scl_fc + 5'd1;

        if (sda_sync[1] == sda_f) sda_fc <= 5'd0;
        else if (sda_fc == FILT) begin sda_f <= sda_sync[1]; sda_fc <= 5'd0; end
        else sda_fc <= sda_fc + 5'd1;

        scl_p <= scl_f;
        sda_p <= sda_f;

        if (scl_f && scl_p && sda_p && !sda_f)       // START / repeated START
            bus_busy <= 1'b1;
        else if (scl_f && scl_p && !sda_p && sda_f)  // STOP
            bus_busy <= 1'b0;
        else if (idle_cnt >= t_timeout)
            bus_busy <= 1'b0;

        if (scl_f && sda_f) begin
            if (idle_cnt != 20'hFFFFF) idle_cnt <= idle_cnt + 20'd1;
        end else
            idle_cnt <= 20'd0;
    end
end

wire bus_free = !bus_busy && (idle_cnt >= t_free);

// ------------------------------------------------------------ transactions
reg [7:0]  txb [0:24];        // 5 transactions x 5 bytes
reg [2:0]  txl [0:4];         // bytes per transaction, 0 = skip
reg [2:0]  tx;                // current transaction
reg [2:0]  bi;                // byte index
reg [3:0]  bit_n;             // 7..0 data, 8 = ACK
reg [7:0]  sh;                // shift register (MSB first)
reg [15:0] tmr;
reg [3:0]  retry;
reg        tx_last;           // current transaction is the last one

localparam S_IDLE   = 4'd0,
           S_NEXT   = 4'd1,
           S_WAIT   = 4'd2,
           S_STA_A  = 4'd3,
           S_STA_B  = 4'd4,
           S_LO     = 4'd5,
           S_RISE   = 4'd6,
           S_HI     = 4'd7,
           S_FALL   = 4'd8,
           S_STO_A  = 4'd9,
           S_STO_B  = 4'd10,
           S_STO_C  = 4'd11;

reg [3:0] st;
integer i;

wire [4:0] cur_idx   = {tx, 2'b00} + {2'b00, tx} + {2'b00, bi};   // tx*5 + bi
wire [7:0] cur_byte  = txb[cur_idx];
wire [7:0] next_byte = txb[cur_idx + 5'd1];

always @(posedge clk) begin
    if (rst) begin
        st <= S_IDLE;
        busy <= 1'b0; done <= 1'b0; nack <= 1'b0; arb_lost <= 1'b0;
        scl_low <= 1'b0; sda_low <= 1'b0;
        tx <= 3'd0; bi <= 3'd0; bit_n <= 4'd0; sh <= 8'd0; tmr <= 16'd0;
        retry <= 4'd0; tx_last <= 1'b0;
        for (i = 0; i < 25; i = i + 1) txb[i] <= 8'd0;
        for (i = 0; i < 5; i = i + 1) txl[i] <= 3'd0;
    end else begin
        done <= 1'b0; nack <= 1'b0; arb_lost <= 1'b0;
        if (tmr != 16'd0) tmr <= tmr - 16'd1;

        case (st)
        S_IDLE: begin
            scl_low <= 1'b0; sda_low <= 1'b0;
            if (start) begin
                busy <= 1'b1;
                txb[0]  <= {mux_addr, 1'b0};  txb[1]  <= mux_val;
                txb[5]  <= {dev_addr, 1'b0};  txb[6]  <= hold_reg[15:8]; txb[7]  <= hold_reg[7:0]; txb[8]  <= 8'h01;
                txb[10] <= {dev_addr, 1'b0};  txb[11] <= exp_reg[15:8];  txb[12] <= exp_reg[7:0];  txb[13] <= exp_val[15:8];  txb[14] <= exp_val[7:0];
                txb[15] <= {dev_addr, 1'b0};  txb[16] <= gain_reg[15:8]; txb[17] <= gain_reg[7:0]; txb[18] <= gain_val[15:8]; txb[19] <= gain_val[7:0];
                txb[20] <= {dev_addr, 1'b0};  txb[21] <= hold_reg[15:8]; txb[22] <= hold_reg[7:0]; txb[23] <= 8'h00;
                txl[0] <= mux_en  ? 3'd2 : 3'd0;
                txl[1] <= hold_en ? 3'd4 : 3'd0;
                txl[2] <= exp_en  ? 3'd5 : 3'd0;
                txl[3] <= gain_en ? 3'd5 : 3'd0;
                txl[4] <= hold_en ? 3'd4 : 3'd0;
                tx <= 3'd0;
                st <= S_NEXT;
            end
        end

        S_NEXT: begin
            // skip empty transactions; finish after the last one
            if (txl[tx] == 3'd0) begin
                if (tx == 3'd4) begin
                    busy <= 1'b0; done <= 1'b1; st <= S_IDLE;
                end else
                    tx <= tx + 3'd1;
            end else begin
                tx_last <= (tx == 3'd4);
                retry   <= 4'd0;
                st      <= S_WAIT;
            end
        end

        S_WAIT: begin
            scl_low <= 1'b0; sda_low <= 1'b0;
            if (bus_free) begin
                sda_low <= 1'b1;                 // START: SDA falls while SCL high
                bi  <= 3'd0;
                tmr <= {tq[14:0], 1'b0};
                st  <= S_STA_A;
            end
        end

        S_STA_A: begin
            if (tmr == 16'd0) begin
                scl_low <= 1'b1;
                tmr <= tq;
                st  <= S_STA_B;
            end
        end

        S_STA_B: begin
            if (tmr == 16'd0) begin
                sh      <= cur_byte;
                sda_low <= ~cur_byte[7];
                bit_n   <= 4'd7;
                tmr     <= tq;
                st      <= S_LO;
            end
        end

        S_LO: begin                              // SCL low, data set up
            if (tmr == 16'd0) begin
                scl_low <= 1'b0;
                st      <= S_RISE;
            end
        end

        S_RISE: begin                            // wait for SCL high (stretching)
            if (scl_f) begin
                tmr <= {tq[14:0], 1'b0};
                st  <= S_HI;
            end
        end

        S_HI: begin
            if (bit_n != 4'd8 && !sda_low && !sda_f) begin
                // we released SDA but it is low: another master won
                scl_low <= 1'b0; sda_low <= 1'b0;
                arb_lost <= 1'b1;
                retry <= retry + 4'd1;
                if (retry != 4'd15)
                    st <= S_WAIT;                // retry after the winner's STOP
                else begin
                    nack <= 1'b1;                // give up this transaction
                    if (tx_last) begin
                        busy <= 1'b0; done <= 1'b1; st <= S_IDLE;
                    end else begin
                        tx <= tx + 3'd1;
                        st <= S_NEXT;
                    end
                end
            end else if (tmr == 16'd0) begin
                if (bit_n == 4'd8 && sda_f)
                    nack <= 1'b1;
                bit_n   <= (bit_n == 4'd8 && sda_f) ? 4'd15 : bit_n;   // 15 marks NACK
                scl_low <= 1'b1;
                tmr     <= tq;
                st      <= S_FALL;
            end
        end

        S_FALL: begin                            // SCL low, SDA held
            if (tmr == 16'd0) begin
                tmr <= tq;
                if (bit_n == 4'd15) begin        // NACK -> STOP
                    sda_low <= 1'b1;
                    st <= S_STO_A;
                end else if (bit_n == 4'd8) begin
                    if (bi == txl[tx] - 3'd1) begin
                        sda_low <= 1'b1;         // last byte acknowledged -> STOP
                        st <= S_STO_A;
                    end else begin
                        bi      <= bi + 3'd1;
                        bit_n   <= 4'd7;
                        sh      <= next_byte;
                        sda_low <= ~next_byte[7];
                        st <= S_LO;
                    end
                end else if (bit_n == 4'd0) begin
                    bit_n   <= 4'd8;             // ACK slot: release SDA
                    sda_low <= 1'b0;
                    st <= S_LO;
                end else begin
                    bit_n   <= bit_n - 4'd1;
                    sda_low <= ~sh[bit_n[2:0] - 3'd1];
                    st <= S_LO;
                end
            end
        end

        S_STO_A: begin                           // SCL low, SDA low
            if (tmr == 16'd0) begin
                scl_low <= 1'b0;
                st <= S_STO_B;
            end
        end

        S_STO_B: begin
            if (scl_f && tmr == 16'd0) begin
                tmr <= tq;
                st  <= S_STO_C;
            end else if (!scl_f)
                tmr <= tq;
        end

        S_STO_C: begin
            if (tmr == 16'd0) begin
                sda_low <= 1'b0;                 // STOP: SDA rises while SCL high
                if (tx_last) begin
                    busy <= 1'b0; done <= 1'b1; st <= S_IDLE;
                end else begin
                    tx <= tx + 3'd1;
                    st <= S_NEXT;
                end
            end
        end

        default: st <= S_IDLE;
        endcase
    end
end

endmodule
