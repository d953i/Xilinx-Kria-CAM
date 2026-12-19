// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// CSI-2 RX pixel unpacking (PPI byte clock domain), part of d9isp_csi2rx.
//
// Payload bytes of the selected data type (from d9isp_csi2_pkt) are collected in a byte gearbox and turned into
// words of 4 pixels for the line buffer (d9isp_afifo): RAW8 (4 bytes per 4 pixels), RAW10 (5 bytes), RAW12 (6),
// YUV422 8-bit (8 bytes, pixel = {C, Y}, Cb on even pixels). 4 bytes come in per cycle, so at most one word
// goes out per cycle.
//
// A line is only taken when the line buffer has room for all of it (word count from the packet header, plus
// one word for a truncated line), otherwise the whole line is dropped and ev_slbf pulses: the video side never
// sees a partial line. A line that the burst cuts short (p_abort) is closed with an end-of-line word.
//
// Dropped lines keep the row parity of the frame (Bayer CFA phase, line pairs), per virtual channel:
//   - the first line of a frame (frame start pending) dropped: the whole frame is dropped, up to the next frame
//     start of that VC, so the video side never sees it (before, SOF went on the next line taken and the frame
//     started one row late: the demosaic then decoded all of it in the wrong Bayer phase);
//   - a later line dropped: lines go in pairs, i.e. after an odd number of dropped lines the next line is dropped
//     too, even if it fits; the frame comes out an even number of lines short, rows in the right phase.
// ev_slbf pulses only for lines dropped for want of room.
//
// Lines outside a frame are dropped (review R24): out of reset, while the core is disabled and after a frame end
// nothing is taken on a VC until its next frame start. An enable in the middle of a frame does not send the rest of
// it without SOF, and a frame whose frame start was lost (uncorrectable header) is not appended to the one before.
//
// Line buffer word: {VC[1:0], SOF, EOL, pixels - 1 [1:0], pixel 3 .. pixel 0 (PXW bits each)}.

module d9isp_csi2_unpack #
(
    parameter DT = 43,                         // data type: 42 RAW8, 43 RAW10, 44 RAW12, 30 YUV422 8-bit
    parameter AW = 11,                         // line buffer address width
    parameter PXW = (DT == 8'h2A) ? 8 : (DT == 8'h2B) ? 10 : (DT == 8'h2C) ? 12 : 16,
    parameter FW  = 6 + 4 * PXW
)
(
    input  wire          clk,
    input  wire          rst,
    input  wire          en,                   // core enable

    input  wire          ls_valid,
    input  wire [15:0]   ls_wc,
    input  wire [1:0]    ls_vc,
    input  wire          p_valid,
    input  wire [31:0]   p_data,
    input  wire [2:0]    p_n,
    input  wire          p_last,
    input  wire          p_abort,
    input  wire          fs_valid,
    input  wire [1:0]    fs_vc,
    input  wire          fe_valid,             // frame end
    input  wire [1:0]    fe_vc,

    input  wire [AW:0]   wfree,                // free line buffer words
    output reg           f_wr,
    output reg  [FW-1:0] f_data,
    output reg           ev_slbf               // line dropped: no room in the line buffer
);

localparam G = (PXW == 8) ? 4 : (PXW == 10) ? 5 : (PXW == 12) ? 6 : 8;   // bytes per 4 pixels

// ------------------------------------------------------------------ line admission
// free words x bytes per word, minus one word for a possible truncation word, against the word count
wire [AW+4:0] room_b = ({4'd0, wfree} - 1'b1) * G;
wire          fits   = (wfree != 0) && (room_b >= ls_wc);
reg           line_on;                         // the current line is taken
reg           first;                           // next word is the first of the line
reg  [1:0]    vc;
reg  [3:0]    sof_pend;                        // per VC: frame start seen, its first line not yet taken
reg  [3:0]    f_skip;                          // per VC: no frame open, or its first line dropped: drop lines
reg  [3:0]    f_odd;                           // per VC: an odd number of this frame's lines dropped so far
wire          l_skip = f_skip[ls_vc];
wire          l_odd  = f_odd[ls_vc];
wire          l_take = fits && !l_skip && !l_odd;

// ------------------------------------------------------------------ gearbox
reg  [95:0]   bb;                              // up to 11 bytes waiting, byte 0 first
reg  [3:0]    bn;                              // bytes in bb
reg           flush;                           // emit the rest of the line next cycle

function [4*PXW-1:0] px4;                      // G bytes -> 4 pixels
    input [63:0] g;
    integer k;
    begin
        px4 = {(4*PXW){1'b0}};
        for (k = 0; k < 4; k = k + 1) begin
            if (PXW == 8)
                px4[k*PXW +: PXW] = g[8*k +: 8];
            else if (PXW == 10)
                px4[k*PXW +: PXW] = {g[8*k +: 8], g[32 + 2*k +: 2]};
            else if (PXW == 12)
                px4[k*PXW +: PXW] = (k < 2) ? {g[8*k +: 8], g[16 + 4*k +: 4]}
                                            : {g[8*k + 8 +: 8], g[40 + 4*(k-2) +: 4]};
            else
                px4[k*PXW +: PXW] = {g[16*k +: 8], g[16*k + 8 +: 8]};
        end
    end
endfunction

// whole pixels in n leftover bytes (end of a line that is not a multiple of 4 pixels), minus one
function [1:0] last_cnt;
    input [3:0] n;
    reg [6:0] bits;
    reg [2:0] px;
    begin
        bits = {n, 3'b000};
        px   = (PXW == 8) ? n[2:0] : (PXW == 16) ? n[3:1] : (bits / PXW);
        if (px == 3'd0) px = 3'd1;
        last_cnt = px[1:0] - 2'd1;
    end
endfunction

wire [31:0]  pd    = p_data & ((p_n >= 3'd4) ? 32'hFFFFFFFF : (p_n == 3'd3) ? 32'h00FFFFFF :
                                (p_n == 3'd2) ? 32'h0000FFFF : 32'h000000FF);
wire [127:0] cat   = {32'd0, bb} | ({96'd0, pd} << (8 * bn));
wire [3:0]   cn    = bn + {1'b0, p_n};

always @(posedge clk) begin
    f_wr    <= 1'b0;
    ev_slbf <= 1'b0;
    if (rst) begin
        line_on  <= 1'b0;
        first    <= 1'b0;
        bb       <= 96'd0;
        bn       <= 4'd0;
        flush    <= 1'b0;
        sof_pend <= 4'd0;
        f_skip   <= 4'hF;
        f_odd    <= 4'd0;
    end else begin
        if (fs_valid) begin
            sof_pend[fs_vc] <= 1'b1;
            f_skip[fs_vc]   <= 1'b0;
            f_odd[fs_vc]    <= 1'b0;
        end
        if (fe_valid) begin
            sof_pend[fe_vc] <= 1'b0;
            f_skip[fe_vc]   <= 1'b1;
        end
        if (!en)
            f_skip <= 4'hF;

        if (ls_valid) begin
            line_on <= l_take;
            ev_slbf <= !fits && !l_skip;
            if (!fits && !l_skip) begin
                if (sof_pend[ls_vc]) begin                  // first line of the frame: drop the frame
                    f_skip[ls_vc]   <= 1'b1;
                    sof_pend[ls_vc] <= 1'b0;
                end else
                    f_odd[ls_vc]    <= !l_odd;
            end else if (!l_skip && l_odd)                  // fits, but pairs up with the line dropped before
                f_odd[ls_vc] <= 1'b0;
            first   <= 1'b1;
            vc      <= ls_vc;
            bb      <= 96'd0;
            bn      <= 4'd0;
            flush   <= 1'b0;
        end else if (flush) begin                       // partial last word of the line
            flush  <= 1'b0;
            f_wr   <= 1'b1;
            f_data <= {vc, first && sof_pend[vc], 1'b1, last_cnt(bn), px4(bb[63:0])};
            if (first) sof_pend[vc] <= 1'b0;
            first  <= 1'b0;
            bb     <= 96'd0;
            bn     <= 4'd0;
            line_on <= 1'b0;
        end else if (line_on && p_abort) begin          // burst ended inside the line: close it
            f_wr   <= 1'b1;
            f_data <= {vc, first && sof_pend[vc], 1'b1, last_cnt(bn), px4(bb[63:0])};
            if (first) sof_pend[vc] <= 1'b0;
            first   <= 1'b0;
            bb      <= 96'd0;
            bn      <= 4'd0;
            line_on <= 1'b0;
        end else if (line_on && p_valid) begin
            if (cn >= G) begin
                f_wr   <= 1'b1;
                f_data <= {vc, first && sof_pend[vc], p_last && (cn == G), 2'd3, px4(cat[63:0])};
                if (first) sof_pend[vc] <= 1'b0;
                first  <= 1'b0;
                bb     <= cat[127:0] >> (8 * G);
                bn     <= cn - G;
                flush  <= p_last && (cn != G);
            end else begin
                bb     <= cat[95:0];
                bn     <= cn;
                flush  <= p_last;
            end
            if (p_last && cn == G)
                line_on <= 1'b0;
        end
    end
end

endmodule
