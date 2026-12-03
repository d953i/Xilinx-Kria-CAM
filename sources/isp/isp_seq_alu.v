// Small sequential unsigned multiplier / divider for the per-frame control
// loops (AE/AWB). Runs once per frame, so area and timing matter, latency does not.
//
//   op_div = 0 : y = a * b        (32 cycles, saturates to all-ones on overflow)
//   op_div = 1 : y = a / b        (48 cycles, b == 0 gives all-ones)
//
// Pulse 'start' while !busy; 'done' pulses for one cycle with 'y' valid.
module isp_seq_alu
(
    input  wire        clk,
    input  wire        rst,
    input  wire        start,
    input  wire        op_div,
    input  wire [47:0] a,
    input  wire [31:0] b,
    output reg         busy,
    output reg         done,
    output reg  [47:0] y
);

reg        mode_div;
reg  [6:0] cnt;
reg [79:0] acc;      // mul: product accumulator
reg [79:0] a_sh;     // mul: shifted multiplicand
reg [31:0] b_sh;     // mul: multiplier bits / div: divisor
reg [47:0] num;      // div: numerator shift register -> quotient
reg [32:0] rem;      // div: partial remainder

wire [32:0] rem_sh  = {rem[31:0], num[47]};
wire [33:0] rem_sub = {1'b0, rem_sh} - {2'b00, b_sh};

always @(posedge clk) begin
    if (rst) begin
        busy     <= 1'b0;
        done     <= 1'b0;
        y        <= 48'd0;
        mode_div <= 1'b0;
        cnt      <= 7'd0;
        acc      <= 80'd0;
        a_sh     <= 80'd0;
        b_sh     <= 32'd0;
        num      <= 48'd0;
        rem      <= 33'd0;
    end else begin
        done <= 1'b0;
        if (!busy) begin
            if (start) begin
                busy     <= 1'b1;
                mode_div <= op_div;
                acc      <= 80'd0;
                a_sh     <= {32'd0, a};
                b_sh     <= b;
                num      <= a;
                rem      <= 33'd0;
                cnt      <= op_div ? 7'd48 : 7'd32;
            end
        end else if (cnt != 7'd0) begin
            cnt <= cnt - 7'd1;
            if (mode_div) begin
                // restoring division, one quotient bit per cycle
                if (!rem_sub[33]) begin
                    rem <= rem_sub[32:0];
                    num <= {num[46:0], 1'b1};
                end else begin
                    rem <= rem_sh;
                    num <= {num[46:0], 1'b0};
                end
            end else begin
                if (b_sh[0])
                    acc <= acc + a_sh;
                a_sh <= {a_sh[78:0], 1'b0};
                b_sh <= {1'b0, b_sh[31:1]};
            end
        end else begin
            busy <= 1'b0;
            done <= 1'b1;
            if (mode_div)
                y <= (b_sh == 32'd0) ? {48{1'b1}} : num;
            else
                y <= (acc[79:48] != 32'd0) ? {48{1'b1}} : acc[47:0];
        end
    end
end

endmodule
