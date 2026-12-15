// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Small sequential unsigned multiplier / divider for the per-frame control
// loops (AE/AWB). Runs once per frame, so area and timing matter, latency does not.
//
//   op_div = 0 : y = a * b        (32 cycles, saturates to all-ones on overflow)
//   op_div = 1 : y = a / b        (48 cycles, b == 0 gives all-ones)
//
// Two more clocks finish an operation: the saturation is decided, then y is written. Counter test and saturation
// are flops, so nothing but a 3:1 select is in front of y (400 MHz).
// Pulse 'start' while !busy; 'done' pulses for one cycle with 'y' valid.
module d9isp_seq_alu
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
reg        run;      // cnt != 0: steps left
reg        fin;      // steps done and 'sat' valid: write y in this clock
reg        sat;      // the result is all-ones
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
        run      <= 1'b0;
        fin      <= 1'b0;
        sat      <= 1'b0;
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
                run      <= 1'b1;
            end
        end else if (run) begin
            cnt <= cnt - 7'd1;
            run <= (cnt != 7'd1);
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
        end else if (!fin) begin
            fin <= 1'b1;
            sat <= mode_div ? (b_sh == 32'd0) : (acc[79:48] != 32'd0);
        end else begin
            fin  <= 1'b0;
            busy <= 1'b0;
            done <= 1'b1;
            y    <= sat ? {48{1'b1}} : mode_div ? num : acc[47:0];
        end
    end
end

endmodule
