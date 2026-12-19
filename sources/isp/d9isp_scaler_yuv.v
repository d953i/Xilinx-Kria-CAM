// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// YUV 4:2:2 parts of d9isp_scaler (IAS0 pipeline: the AP1302's YUV 4:2:2 into the scaler), as AMD's VPSS scaler does
// it with YUV 4:2:2 in (v_vscaler + v_hscaler, fitted to hardware captures, docs/ISP_SCALER.md):
//   d9isp_scaler_up422: 4:2:2 -> 4:4:4 between the vertical and the horizontal part. Even pixels take their pair's
//     Cb / Cr, odd pixels the rounded mean of their pair's and the next pair's, (a + b + 1) >> 1 (the line's last
//     pair uses its own).
//   d9isp_scaler_fmt: the output format after the horizontal part. RGB / YUV 4:4:4 pass. YUV 4:2:2: the chroma
//     filtered (c[2k-1] + 2 c[2k] + c[2k+1] + 2) >> 2 at each even pixel (c[-1] = c[0]); Cb goes to pixel 2k, Cr to
//     2k + 1. YUV 4:2:0: that 4:2:2 chroma filtered once more down the columns, (d[2r-1] + 2 d[2r] + d[2r+1] + 2) >> 2
//     (rows clamped to the frame), sent on the even lines; the odd lines carry chroma 0 (AXI4-Stream video 4:2:0,
//     UG934; measured on hardware with the AMD core writing the 4:2:0 stream as 4:2:2). An even line needs the
//     line after it, so the 4:2:0 output runs one line behind the input (line buffer of Y and chroma).
// Pixels: RGB / 4:4:4 pixel k = {comp 2, comp 1, comp 0} at [3k*BPC +: 3*BPC] (YUV: Y, U, V from the low bits);
// 4:2:2 / 4:2:0 pixel k = {C, Y} at [2k*BPC +: 2*BPC], Cb on even pixels. PPC must be even.

module d9isp_scaler_up422 #
(
    parameter PPC = 2,
    parameter BPC = 8
)
(
    input  wire                 clk,
    input  wire                 rst,

    input  wire [PPC*2*BPC-1:0] i_data,
    input  wire                 i_sof,
    input  wire                 i_last,
    input  wire                 i_eol,
    input  wire                 i_valid,
    output wire                 i_take,

    output wire [PPC*3*BPC-1:0] o_data,
    output wire                 o_sof,
    output wire                 o_last,
    output wire                 o_eol,
    output wire                 o_valid,
    input  wire                 o_take
);

localparam NP = PPC / 2;                    // pairs per beat
localparam IW = PPC * 2 * BPC;
localparam OW = PPC * 3 * BPC;
integer m;

// the held beat waits for the next one (its last pair needs the next pair's chroma), or for its line end
reg           hv, hs, hl, he;
reg  [IW-1:0] hd;
reg  [1:0]    cnt;                          // output FIFO fill (2 entries)
wire          push = hv && (he || i_valid) && (cnt != 2'd2);
assign i_take = i_valid && (!hv || push);

function [BPC-1:0] avg;
    input [BPC-1:0] a, b;
    reg   [BPC:0]   s;
    begin s = {1'b0, a} + {1'b0, b} + 1'b1; avg = s[BPC:1]; end
endfunction

reg [OW-1:0] ub;
reg [BPC-1:0] cb, cr, cbn, crn;
always @(*) begin
    ub = {OW{1'b0}};
    for (m = 0; m < NP; m = m + 1) begin
        cb  = hd[(4*m+1)*BPC +: BPC];
        cr  = hd[(4*m+3)*BPC +: BPC];
        if (m < NP - 1) begin
            cbn = hd[(4*m+5)*BPC +: BPC];
            crn = hd[(4*m+7)*BPC +: BPC];
        end else begin
            cbn = he ? cb : i_data[1*BPC +: BPC];
            crn = he ? cr : i_data[3*BPC +: BPC];
        end
        ub[(6*m)*BPC   +: 3*BPC] = {cr, cb, hd[(4*m)*BPC +: BPC]};
        ub[(6*m+3)*BPC +: 3*BPC] = {avg(cr, crn), avg(cb, cbn), hd[(4*m+2)*BPC +: BPC]};
    end
end

reg [OW+2:0] f0, f1;
wire         pop = o_take;
always @(posedge clk) begin
    if (rst) begin
        hv <= 1'b0; cnt <= 2'd0;
    end else begin
        if (i_take) begin
            hv <= 1'b1; hd <= i_data; hs <= i_sof; hl <= i_last; he <= i_eol;
        end else if (push) begin
            hv <= 1'b0;
        end
        case ({push, pop})
        2'b10: cnt <= cnt + 2'd1;
        2'b01: cnt <= cnt - 2'd1;
        default: ;
        endcase
        if (pop) begin
            if (cnt == 2'd2) f0 <= f1;
            else if (push)   f0 <= {ub, hs, hl, he};
        end else if (push) begin
            if (cnt == 2'd0) f0 <= {ub, hs, hl, he};
            else             f1 <= {ub, hs, hl, he};
        end
   end
end
assign o_data  = f0[OW+2:3];
assign o_sof   = f0[2];
assign o_last  = f0[1];
assign o_eol   = f0[0];
assign o_valid = (cnt != 2'd0);

endmodule


module d9isp_scaler_fmt #
(
    parameter PPC     = 2,
    parameter BPC     = 8,
    parameter MAX_OUT = 8192,               // longest output line for 4:2:0 (line buffer)
    parameter URAM    = 1,                  // line buffer in UltraRAM (else block RAM)
    parameter TDATA_W = ((3 * PPC * BPC + 7) / 8) * 8
)
(
    input  wire                 clk,
    input  wire                 rst,
    input  wire [1:0]           cfg_mode,   // 0 pass (RGB / 4:4:4), 1 YUV 4:2:2, 2 YUV 4:2:0; taken at frame starts

    input  wire [PPC*3*BPC-1:0] s_data,
    input  wire                 s_user,     // the frame's first beat
    input  wire                 s_last,     // a line's last beat
    input  wire                 s_eof,      // the frame's last beat
    input  wire                 s_valid,
    output wire                 s_ready,

    output wire [TDATA_W-1:0]   m_tdata,
    output wire                 m_tuser,
    output wire                 m_tlast,
    output wire                 m_eof,
    output wire                 m_tvalid,
    input  wire                 m_tready
);

localparam RW3 = PPC * 3 * BPC;
localparam RW2 = PPC * 2 * BPC;
localparam BW  = PPC * BPC;
localparam NB  = (MAX_OUT + PPC - 1) / PPC;
localparam AW  = (NB <= 2) ? 1 : $clog2(NB);
localparam M_PASS = 2'd0, M_422 = 2'd1, M_420 = 2'd2;
integer s;

// ------------------------------------------------------------------------------------------------ stage A
// One beat per clock, input or flush, while the output FIFO has room for everything in flight.
wire        room;
reg         fl_on;                          // flushing the frame's last line (4:2:0)
reg  [AW:0] fx, nbl;                        // flush beat, beats in the last line
reg         fl_even, fl_l0;                 // the flushed line is an even one, line 0
wire        a_in = s_valid && room && !fl_on;
wire        a_fl = fl_on && room;
assign s_ready = room && !fl_on;

reg  [1:0]  f_mode;
reg  [15:0] n;                              // line of the beat taken (0 at the frame's first beat)
reg  [AW:0] x;                              // beat in the line
reg         sol;                            // the next beat starts a line
reg  [BPC-1:0] pu, pv;                      // U, V of the previous beat's last pixel
wire [1:0]  mode_a = s_user ? cfg_mode : f_mode;
wire [15:0] n_a    = s_user ? 16'd0 : n;
wire [AW:0] x_a    = (s_user || sol) ? {(AW+1){1'b0}} : x;

// 4:2:2 chroma of this beat
reg  [RW2-1:0] d2;
reg  [BPC-1:0] um, vm, up_, vp;
reg  [BPC+1:0] su, sv;
always @(*) begin
    d2 = {RW2{1'b0}};
    for (s = 0; s < PPC; s = s + 2) begin
        um  = (s == 0) ? ((s_user || sol) ? s_data[BPC +: BPC] : pu) : s_data[(3*(s-1)+1)*BPC +: BPC];
        vm  = (s == 0) ? ((s_user || sol) ? s_data[2*BPC +: BPC] : pv) : s_data[(3*(s-1)+2)*BPC +: BPC];
        up_ = s_data[(3*(s+1)+1)*BPC +: BPC];
        vp  = s_data[(3*(s+1)+2)*BPC +: BPC];
        su  = {2'b00, um} + {1'b0, s_data[(3*s+1)*BPC +: BPC], 1'b0} + {2'b00, up_} + 2'd2;
        sv  = {2'b00, vm} + {1'b0, s_data[(3*s+2)*BPC +: BPC], 1'b0} + {2'b00, vp} + 2'd2;
        d2[(2*s)*BPC   +: 2*BPC] = {su[BPC+1:2], s_data[(3*s)*BPC +: BPC]};
        d2[(2*s+2)*BPC +: 2*BPC] = {sv[BPC+1:2], s_data[(3*(s+1))*BPC +: BPC]};
    end
end

// pipeline A -> P1 -> P2 -> P3 -> P4 (= R, aligned with the line buffer read issued at A)
// Off 2026-12-19 (400 MHz, OUT422 in the IAS1 pipeline: one more read stage): localparam PL = 3;
localparam PL = 4;
reg  [PL-1:0]  pv_v, pv_fl;
reg  [1:0]     pm   [0:PL-1];
reg  [RW3-1:0] p3d  [0:PL-1];               // the 4:4:4 / RGB beat (pass)
reg  [RW2-1:0] p2d  [0:PL-1];               // the 4:2:2 beat
reg  [5:0]     pfl  [0:PL-1];               // {user, last, eof, line 0, emit even line, ...}
reg  [AW:0]    pxa  [0:PL-1];

always @(posedge clk) begin
    if (rst) begin
        fl_on <= 1'b0; f_mode <= M_PASS; n <= 16'd0; x <= {(AW+1){1'b0}}; sol <= 1'b1;
    end else begin
        if (a_in) begin
            f_mode <= mode_a;
            pu <= s_data[(3*(PPC-1)+1)*BPC +: BPC];
            pv <= s_data[(3*(PPC-1)+2)*BPC +: BPC];
            sol <= s_last;
            if (s_last) begin
                n <= n_a + 16'd1; x <= {(AW+1){1'b0}};
            end else begin
                n <= n_a; x <= x_a + 1'b1;
            end
            if (s_eof && mode_a == M_420) begin
                fl_on <= 1'b1; fx <= {(AW+1){1'b0}}; nbl <= x_a + 1'b1; fl_even <= !n_a[0]; fl_l0 <= (n_a == 16'd0);
            end
        end
        if (a_fl) begin
            fx <= fx + 1'b1;
            if (fx + 1'b1 == nbl) fl_on <= 1'b0;
        end
    end
end

always @(posedge clk) begin
    pv_v  <= rst ? {PL{1'b0}} : {pv_v[PL-2:0], a_in || a_fl};
    pv_fl <= {pv_fl[PL-2:0], a_fl};
    pm[0]  <= a_fl ? M_420 : mode_a;
    p3d[0] <= s_data;
    p2d[0] <= d2;
    // user, last, eof, line 0, emitted line even (4:2:0), the input beat's line is odd
    pfl[0] <= a_fl ? {1'b0, fx + 1'b1 == nbl, fx + 1'b1 == nbl, 1'b0, fl_even, fl_l0 && fx == 0}
                   : {s_user, s_last, s_eof, n_a == 16'd0, n_a[0], n_a == 16'd1 && x_a == 0};
    pxa[0] <= a_fl ? fx : x_a;
    for (s = 1; s < PL; s = s + 1) begin
        pm[s] <= pm[s-1]; p3d[s] <= p3d[s-1]; p2d[s] <= p2d[s-1]; pfl[s] <= pfl[s-1]; pxa[s] <= pxa[s-1];
    end
end

// ------------------------------------------------------------------------------------------------ line buffer
// LB[x] = {Y of line n-1, chroma of line n-1, chroma of line n-2}; read at A (address register, RAM, output
// register, fabric register: data at R), written at R with line n. A beat is read again one line later, so lines
// need at least 5 beats (4 fail in sim since 2026-12-19; the driver's 64-pixel minimum is 16 beats at PPC 4).
// 2026-12-19: the fabric register rq1 -> rq added for 400 MHz (IAS1 with OUT422): placed and routed, phys_opt moved
// the URAM output register into the fabric and left URAM clock-to-out (1.7 ns) + route in one cycle (-0.04 ns).
reg  [AW-1:0]   ra;
// Off 2026-12-19: reg  [3*BW-1:0] rq0, rq;
reg  [3*BW-1:0] rq0, rq1, rq;
reg             we;
reg  [AW-1:0]   wa;
reg  [3*BW-1:0] wd;
generate
if (URAM) begin : g_u
    (* ram_style = "ultra" *) reg [3*BW-1:0] lb [0:(1 << AW) - 1];
    always @(posedge clk) begin
        if (we) lb[wa] <= wd;
        rq0 <= lb[ra];
    end
end else begin : g_b
    (* ram_style = "block" *) reg [3*BW-1:0] lb [0:(1 << AW) - 1];
    always @(posedge clk) begin
        if (we) lb[wa] <= wd;
        rq0 <= lb[ra];
    end
end
endgenerate
always @(posedge clk) begin
    ra <= a_fl ? fx[AW-1:0] : x_a[AW-1:0];
    // Off 2026-12-19: rq <= rq0;
    rq1 <= rq0;
    rq  <= rq1;
end

// ------------------------------------------------------------------------------------------------ stage R
wire [RW2-1:0] r2  = p2d[PL-1];
wire [5:0]     rfl = pfl[PL-1];
wire           rfl_ = pv_fl[PL-1];
reg  [BW-1:0]  ry, rd, ly, l1, l2;          // this line's Y / chroma, the buffer's line n-1 Y / chroma, line n-2 chroma
reg  [RW2-1:0] e420;
reg  [BPC+1:0] sc;
always @(*) begin
    for (s = 0; s < PPC; s = s + 1) begin
        ry[s*BPC +: BPC] = r2[(2*s)*BPC +: BPC];
        rd[s*BPC +: BPC] = r2[(2*s+1)*BPC +: BPC];
    end
    ly = rq[2*BW +: BW];
    l1 = rq[BW +: BW];
    l2 = rq[0 +: BW];
    for (s = 0; s < PPC; s = s + 1) begin
        sc = {2'b00, l2[s*BPC +: BPC]} + {1'b0, l1[s*BPC +: BPC], 1'b0} +
             {2'b00, (rfl_ ? l1[s*BPC +: BPC] : rd[s*BPC +: BPC])} + 2'd2;
        e420[(2*s)*BPC +: 2*BPC] = {(rfl[1] ? sc[BPC+1:2] : {BPC{1'b0}}), ly[s*BPC +: BPC]};
    end
end

reg          w_en;
reg  [RW3+2:0] w_d;
wire         r_v   = pv_v[PL-1];
wire [1:0]   r_m   = pm[PL-1];
always @(posedge clk) begin
    we <= !rst && r_v && !rfl_ && r_m == M_420;
    wa <= pxa[PL-1][AW-1:0];
    wd <= {ry, rd, rfl[2] ? rd : l1};       // line 0: its own chroma stands for line -1
    w_en <= !rst && r_v && (r_m != M_420 || rfl_ || !rfl[2]);
    case (r_m)
    M_PASS:  w_d <= {p3d[PL-1], rfl[5], rfl[4], rfl[3]};
    M_422:   w_d <= {{(RW3-RW2){1'b0}}, r2, rfl[5], rfl[4], rfl[3]};
    default: w_d <= {{(RW3-RW2){1'b0}}, e420, rfl[0], rfl[4], rfl_ ? rfl[3] : 1'b0};
    endcase
end

// ------------------------------------------------------------------------------------------------ output FIFO
localparam FAW = 4;
localparam FD  = 1 << FAW;
localparam LAT = PL + 3;                    // A -> R -> w_en, plus the registered room
(* ram_style = "distributed" *) reg [RW3+2:0] fm [0:FD-1];
reg  [FAW:0] fw, fr;
reg  [RW3+2:0] o_d;
reg          o_v, room_r;
wire [FAW:0] fcnt = fw - fr;
wire         pop  = o_v && m_tready;
wire         load = (fw != fr) && (!o_v || m_tready);
always @(posedge clk) room_r <= !rst && (fcnt < FD - LAT - 1);
assign room = room_r;
always @(posedge clk) begin
    if (w_en) fm[fw[FAW-1:0]] <= w_d;
    if (load) o_d <= fm[fr[FAW-1:0]];
end
always @(posedge clk) begin
    if (rst) begin
        fw <= {(FAW+1){1'b0}}; fr <= {(FAW+1){1'b0}}; o_v <= 1'b0;
    end else begin
        if (w_en) fw <= fw + 1'b1;
        if (load) begin
            fr <= fr + 1'b1; o_v <= 1'b1;
        end else if (pop) begin
            o_v <= 1'b0;
        end
    end
end

generate
if (TDATA_W > RW3) begin : g_pad
    assign m_tdata = {{(TDATA_W - RW3){1'b0}}, o_d[RW3+2:3]};
end else begin : g_nopad
    assign m_tdata = o_d[RW3+2:3];
end
endgenerate
assign m_tuser  = o_d[2];
assign m_tlast  = o_d[1];
assign m_eof    = o_d[0];
assign m_tvalid = o_v;

endmodule
