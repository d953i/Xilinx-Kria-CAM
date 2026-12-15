// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// CSI-2 RX lane alignment and merging (PPI byte clock domain), part of d9isp_csi2rx.
//
// The MIPI D-PHY IP delivers one byte per lane and byte clock while rxvalidhs is high, starting after a one-cycle
// rxsynchs pulse. It does not align the lanes to each other: each lane can start a few byte clocks later than
// lane 0. Every active lane writes its bytes into a small FIFO; once all active lanes hold a byte, one byte of
// each is taken per cycle (lane 0 = first byte of the packet) and packed into 32-bit words, byte 0 first.
// A burst ends when all active lanes have dropped rxactivehs; then the FIFOs and the packer are cleared (the
// D-PHY passes trailer bytes after the packet, the packet parser ignores them by the word count).
//
// Active lanes: cfg_lanes 1, 2 or 4 (lanes 0 .. cfg_lanes-1).

module d9isp_csi2_lanes #
(
    parameter LANES = 4                         // lanes wired from the D-PHY (1, 2 or 4)
)
(
    input  wire               clk,              // rxbyteclkhs
    input  wire               rst,
    input  wire [2:0]         cfg_lanes,        // active lanes: 1, 2, 4

    input  wire [8*LANES-1:0] rxdatahs,
    input  wire [LANES-1:0]   rxvalidhs,
    input  wire [LANES-1:0]   rxactivehs,
    input  wire [LANES-1:0]   rxsynchs,

    output reg                w_valid,          // a 32-bit word of the burst
    output reg  [31:0]        w_data,           // byte 0 (first) in [7:0]
    output reg                w_first,          // first word of the burst (packet header)
    output reg                burst_end         // one cycle: all active lanes left HS
);

localparam FAW = 3;                             // lane FIFO 8 deep: up to ~6 byte clocks of skew

// ------------------------------------------------------------------ registered PPI
reg [8*LANES-1:0] d_r;
reg [LANES-1:0]   v_r, a_r, s_r;
always @(posedge clk) begin
    d_r <= rxdatahs;
    v_r <= rxvalidhs;
    a_r <= rxactivehs;
    s_r <= rxsynchs;
end

wire [3:0] act_mask = (cfg_lanes >= 3'd4) ? 4'b1111 : (cfg_lanes >= 3'd2) ? 4'b0011 : 4'b0001;
wire [LANES-1:0] amask = act_mask[LANES-1:0];

reg  in_burst;                                  // a burst started and is not cleared yet
reg  [1:0] idle;                                // cycles since the last active lane left HS
wire any_act = |(a_r & amask);
wire ended   = in_burst && !any_act && (idle == 2'd2);   // 3 idle cycles: the last pops are through
wire clr     = rst || ended;                    // burst over: drop what is left (trailer bytes)

always @(posedge clk) begin
    if (rst) begin
        in_burst  <= 1'b0;
        idle      <= 2'd0;
        burst_end <= 1'b0;
    end else begin
        burst_end <= ended;
        if (any_act) begin
            in_burst <= 1'b1;
            idle     <= 2'd0;
        end else if (in_burst) begin
            if (ended) in_burst <= 1'b0;
            else       idle     <= idle + 2'd1;
        end
    end
end

// ------------------------------------------------------------------ lane FIFOs
reg  [7:0]     mem  [0:LANES-1][0:(1<<FAW)-1];
reg  [FAW:0]   wp   [0:LANES-1];
reg  [FAW:0]   rp   [0:LANES-1];
wire [LANES-1:0] nonempty;
wire           pop;

genvar l;
generate
for (l = 0; l < LANES; l = l + 1) begin : g_lane
    assign nonempty[l] = (wp[l] != rp[l]);
    always @(posedge clk) begin
        if (clr) begin
            wp[l] <= {(FAW+1){1'b0}};
            rp[l] <= {(FAW+1){1'b0}};
        end else begin
            if (v_r[l] && amask[l]) begin
                mem[l][wp[l][FAW-1:0]] <= d_r[8*l +: 8];
                wp[l] <= wp[l] + 1'b1;
            end
            if (pop && amask[l])
                rp[l] <= rp[l] + 1'b1;
        end
    end
end
endgenerate

assign pop = in_burst && ((nonempty & amask) == amask);

// ------------------------------------------------------------------ packer
wire [31:0] lane_bytes;
generate
for (l = 0; l < 4; l = l + 1) begin : g_lb
    if (l < LANES) begin : g_have
        assign lane_bytes[8*l +: 8] = mem[l][rp[l][FAW-1:0]];
    end else begin : g_none
        assign lane_bytes[8*l +: 8] = 8'd0;
    end
end
endgenerate

reg [1:0]  fill;                                // bytes already in pk (0..3)
reg [23:0] pk;
reg        first_pend;                          // next word is the first of the burst

always @(posedge clk) begin
    w_valid <= 1'b0;
    w_first <= 1'b0;
    if (clr) begin
        // burst over with a half-packed word (1 or 2 lanes): hand it out, it may hold the packet's last bytes
        if (!rst && fill != 2'd0) begin
            w_valid <= 1'b1;
            w_data  <= {8'd0, fill == 2'd3 ? pk[23:16] : 8'd0, fill >= 2'd2 ? pk[15:8] : 8'd0, pk[7:0]};
            w_first <= first_pend;
        end
        fill       <= 2'd0;
        first_pend <= 1'b1;
    end else if (pop) begin
        if (cfg_lanes >= 3'd4) begin
            w_valid    <= 1'b1;
            w_data     <= lane_bytes;
            w_first    <= first_pend;
            first_pend <= 1'b0;
        end else if (cfg_lanes >= 3'd2) begin
            if (fill == 2'd0) begin
                pk[15:0] <= lane_bytes[15:0];
                fill     <= 2'd2;
            end else begin
                w_valid    <= 1'b1;
                w_data     <= {lane_bytes[15:0], pk[15:0]};
                w_first    <= first_pend;
                first_pend <= 1'b0;
                fill       <= 2'd0;
            end
        end else begin
            case (fill)
            2'd0: pk[7:0]   <= lane_bytes[7:0];
            2'd1: pk[15:8]  <= lane_bytes[7:0];
            2'd2: pk[23:16] <= lane_bytes[7:0];
            default: begin
                w_valid    <= 1'b1;
                w_data     <= {lane_bytes[7:0], pk[23:0]};
                w_first    <= first_pend;
                first_pend <= 1'b0;
            end
            endcase
            fill <= fill + 2'd1;
        end
    end
end

endmodule
