// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// CSI-2 RX packet layer (PPI byte clock domain), part of d9isp_csi2rx.
//
// Input: the 32-bit words of one HS burst from d9isp_csi2_lanes, the first word being the packet header
// {ECC, WC[15:8], WC[7:0], DI}. CSI-2 sends one packet per burst; everything after the packet (D-PHY trailer
// bytes) is ignored up to burst_end.
//
// Header: ECC checked and single-bit errors corrected (CSI-2 v1.x Hamming code, ECC[7:6] ignored); an
// uncorrectable header drops the burst. Short packets (DT 0x00-0x0F): frame start/end tracking per virtual
// channel (VC 0-3), generic short packets (0x08-0x0F) to the short packet FIFO. Long packets: payload handed
// out when DT matches cfg_dt, CRC-16 (x^16+x^12+x^5+1, init 0xFFFF, LSB first) checked on every long packet,
// a burst that ends before payload and CRC are complete counts as word count corruption.
//
// Events are one-cycle pulses for the register block (d9isp_csi2_regs.v); vc_* hold the image information per VC.

module d9isp_csi2_pkt
(
    input  wire        clk,
    input  wire        rst,
    input  wire        en,                     // core enable: bursts are ignored while 0
    input  wire [5:0]  cfg_dt,                 // data type handed to the unpacker

    input  wire        w_valid,
    input  wire [31:0] w_data,
    input  wire        w_first,
    input  wire        burst_end,

    // to the unpacker
    output reg         ls_valid,               // header of a long packet with DT == cfg_dt
    output reg  [15:0] ls_wc,
    output reg  [1:0]  ls_vc,
    output reg         p_valid,                // payload word of that packet
    output reg  [31:0] p_data,
    output reg  [2:0]  p_n,                    // payload bytes in p_data (1-4, from byte 0)
    output reg         p_last,
    output reg         p_abort,                // the burst ended before the payload was complete
    output reg         fs_valid,               // frame start (for SOF)
    output reg  [1:0]  fs_vc,

    // events (one cycle)
    output reg         ev_fe,                  // frame end
    output reg  [1:0]  fe_vc,                  // its virtual channel
    output reg         ev_lpkt,                // long packet
    output reg         ev_ecc1,
    output reg         ev_ecc2,
    output reg         ev_crc,
    output reg         ev_wcc,
    output reg         ev_dataid,
    output reg  [3:0]  ev_flvl,                // per VC: frame level error (FS in frame / FE outside)
    output reg  [3:0]  ev_fsync,               // per VC: FE frame number differs from FS
    output reg         ev_gsp,                 // generic short packet in gsp_word
    output reg  [23:0] gsp_word,               // {data[15:0], VC[1:0], DT[5:0]}

    // image information per VC (current frame): lines, last long packet word count and data type
    output reg  [63:0] vc_lines,               // 4 x 16
    output reg  [63:0] vc_bytes,               // 4 x 16
    output reg  [23:0] vc_dt                   // 4 x 6
);

// ------------------------------------------------------------------ ECC (CSI-2 v1.x)
// Syndrome column of each header data bit D0..D23 (parity bits P5..P0 it takes part in)
function [5:0] col;
    input integer i;
    begin
        case (i)
        0: col = 6'h07;  1: col = 6'h0B;  2: col = 6'h0D;  3: col = 6'h0E;  4: col = 6'h13;  5: col = 6'h15;
        6: col = 6'h16;  7: col = 6'h19;  8: col = 6'h1A;  9: col = 6'h1C; 10: col = 6'h23; 11: col = 6'h25;
       12: col = 6'h26; 13: col = 6'h29; 14: col = 6'h2A; 15: col = 6'h2C; 16: col = 6'h31; 17: col = 6'h32;
       18: col = 6'h34; 19: col = 6'h38; 20: col = 6'h1F; 21: col = 6'h2F; 22: col = 6'h37; default: col = 6'h3B;
        endcase
    end
endfunction

function [5:0] ecc_calc;
    input [23:0] d;
    integer i, j;
    reg [5:0] c;
    begin
        ecc_calc = 6'd0;
        for (i = 0; i < 24; i = i + 1) begin
            c = col(i);
            for (j = 0; j < 6; j = j + 1)
                if (c[j]) ecc_calc[j] = ecc_calc[j] ^ d[i];
        end
    end
endfunction

wire [23:0] h_d   = w_data[23:0];
wire [5:0]  h_syn = ecc_calc(h_d) ^ w_data[29:24];
reg  [23:0] h_fix;
reg         h_ok, h_corr;
integer b;
always @(*) begin
    h_fix  = h_d;
    h_ok   = (h_syn == 6'd0);
    h_corr = 1'b0;
    for (b = 0; b < 24; b = b + 1)
        if (h_syn == col(b)) begin
            h_fix[b] = ~h_d[b];
            h_ok     = 1'b1;
            h_corr   = 1'b1;
        end
    if (h_syn == 6'h01 || h_syn == 6'h02 || h_syn == 6'h04 || h_syn == 6'h08 || h_syn == 6'h10 || h_syn == 6'h20) begin
        h_ok   = 1'b1;                          // the error is in the ECC byte itself
        h_corr = 1'b1;
    end
end

wire [1:0]  h_vc = h_fix[7:6];
wire [5:0]  h_dt = h_fix[5:0];
wire [15:0] h_wc = h_fix[23:8];

// ------------------------------------------------------------------ CRC-16
function [15:0] crc_byte;
    input [15:0] c;
    input [7:0]  d;
    integer k;
    reg [15:0] x;
    begin
        x = c ^ {8'd0, d};
        for (k = 0; k < 8; k = k + 1)
            x = x[0] ? ((x >> 1) ^ 16'h8408) : (x >> 1);
        crc_byte = x;
    end
endfunction

reg  [15:0] crc;
wire [15:0] crc1 = crc_byte(crc,  w_data[7:0]);
wire [15:0] crc2 = crc_byte(crc1, w_data[15:8]);
wire [15:0] crc3 = crc_byte(crc2, w_data[23:16]);
wire [15:0] crc4 = crc_byte(crc3, w_data[31:24]);

// ------------------------------------------------------------------ packet FSM
localparam S_IDLE = 3'd0, S_PAY = 3'd1, S_CRC2 = 3'd2, S_CRC1 = 3'd3, S_DROP = 3'd4;

reg  [2:0]  st;
reg  [15:0] rem;                               // payload bytes still to come
reg         take;                              // payload goes to the unpacker
reg  [7:0]  crc_lo;
reg  [15:0] crc_fin;                           // CRC over the whole payload
reg  [1:0]  pk_vc;
reg  [3:0]  f_open;
reg  [15:0] f_num [0:3];

// data types that are not image data but no error either: generic long packets / embedded data, user defined
wire        h_dt_known = (h_dt == cfg_dt) || (h_dt[5:3] == 3'b010) || (h_dt[5:3] == 3'b110);

reg [2:0]  st_v;
reg [2:0]  n_v;
reg [15:0] crc_v;

always @(posedge clk) begin
    ls_valid <= 1'b0; p_valid <= 1'b0; p_abort <= 1'b0; fs_valid <= 1'b0;
    ev_fe <= 1'b0; ev_lpkt <= 1'b0; ev_ecc1 <= 1'b0; ev_ecc2 <= 1'b0; ev_crc <= 1'b0; ev_wcc <= 1'b0;
    ev_dataid <= 1'b0; ev_flvl <= 4'd0; ev_fsync <= 4'd0; ev_gsp <= 1'b0;
    if (rst) begin
        st <= S_IDLE; take <= 1'b0; f_open <= 4'd0; rem <= 16'd0; crc <= 16'hFFFF;
        vc_lines <= 64'd0; vc_bytes <= 64'd0; vc_dt <= 24'd0;
        f_num[0] <= 16'd0; f_num[1] <= 16'd0; f_num[2] <= 16'd0; f_num[3] <= 16'd0;
    end else begin
        st_v = st;
        if (w_valid) begin
            case (st)
            S_IDLE: if (w_first) begin
                if (!en) begin
                    st_v = S_DROP;
                end else if (!h_ok) begin
                    ev_ecc2 <= 1'b1;
                    st_v = S_DROP;
                end else begin
                    ev_ecc1 <= h_corr;
                    pk_vc   <= h_vc;
                    if (h_dt[5:4] == 2'b00) begin                       // short packet
                        st_v = S_DROP;
                        case (h_dt)
                        6'h00: begin                                    // frame start
                            if (f_open[h_vc]) ev_flvl[h_vc] <= 1'b1;
                            f_open[h_vc] <= 1'b1;
                            f_num[h_vc]  <= h_wc;
                            vc_lines[16*h_vc +: 16] <= 16'd0;
                            fs_valid <= 1'b1;
                            fs_vc    <= h_vc;
                        end
                        6'h01: begin                                    // frame end
                            if (!f_open[h_vc])              ev_flvl[h_vc]  <= 1'b1;
                            else if (h_wc != f_num[h_vc])   ev_fsync[h_vc] <= 1'b1;
                            f_open[h_vc] <= 1'b0;
                            ev_fe <= 1'b1;
                            fe_vc <= h_vc;
                        end
                        default: if (h_dt[3]) begin                     // generic short packet
                            ev_gsp   <= 1'b1;
                            gsp_word <= {h_wc, h_vc, h_dt};
                        end
                        endcase
                    end else begin                                      // long packet
                        ev_lpkt   <= 1'b1;
                        ev_dataid <= !h_dt_known;
                        take      <= (h_dt == cfg_dt);
                        ls_valid  <= (h_dt == cfg_dt);
                        ls_wc     <= h_wc;
                        ls_vc     <= h_vc;
                        rem       <= h_wc;
                        crc       <= 16'hFFFF;
                        vc_bytes[16*h_vc +: 16] <= h_wc;
                        vc_dt[6*h_vc +: 6]      <= h_dt;
                        vc_lines[16*h_vc +: 16] <= vc_lines[16*h_vc +: 16] + 16'd1;
                        st_v = (h_wc == 16'd0) ? S_CRC2 : S_PAY;
                        crc_fin <= 16'hFFFF;
                    end
                end
            end
            S_PAY: begin
                n_v   = (rem >= 16'd4) ? 3'd4 : rem[2:0];
                crc_v = (n_v == 3'd4) ? crc4 : (n_v == 3'd3) ? crc3 : (n_v == 3'd2) ? crc2 : crc1;
                crc     <= crc_v;
                rem     <= rem - {13'd0, n_v};
                p_valid <= take;
                p_data  <= w_data;
                p_n     <= n_v;
                p_last  <= (rem <= 16'd4);
                if (rem <= 16'd4) begin
                    crc_fin <= crc_v;
                    case (n_v)                                      // CRC bytes in this word: 4 - n
                    3'd1: begin ev_crc <= (w_data[23:8] != crc_v);  st_v = S_DROP; end
                    3'd2: begin ev_crc <= (w_data[31:16] != crc_v); st_v = S_DROP; end
                    3'd3: begin crc_lo <= w_data[31:24];            st_v = S_CRC1; end
                    default:                                        st_v = S_CRC2;
                    endcase
                end
            end
            S_CRC2: begin
                ev_crc <= (w_data[15:0] != crc_fin);
                st_v = S_DROP;
            end
            S_CRC1: begin
                ev_crc <= ({w_data[7:0], crc_lo} != crc_fin);
                st_v = S_DROP;
            end
            default: ;
            endcase
        end
        if (burst_end) begin
            if (st_v == S_PAY || st_v == S_CRC2 || st_v == S_CRC1) ev_wcc  <= 1'b1;
            if (st_v == S_PAY && take)                              p_abort <= 1'b1;
            st_v = S_IDLE;
        end
        st <= st_v;
    end
end

endmodule
