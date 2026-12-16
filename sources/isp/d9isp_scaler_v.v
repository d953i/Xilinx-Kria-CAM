// This file is part of d9ISP.
// Copyright (C) 2026 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// Vertical part of d9isp_scaler: 6-tap, 64-phase polyphase filter over a ring of 8 input lines.
//
// Output line j (0 .. HEIGHTOUT-1) sits at y = j * LINERATE (16.16, LINERATE = HEIGHTIN * 65536 / HEIGHTOUT); with
// i = y >> 16 and phase = y[15:10] it is  sum_t coef[phase][t] * line[clamp(i + t - 2, 0, HEIGHTIN - 1)],  every
// column, every component (d9isp_scaler_fir6). The output lines have the input's length (WIDTH pixels).
//
// Input side: input line k goes into slot k mod 8 of the line ring, as fast as it comes, as long as the output
// side no longer needs the line it overwrites (k < lowest line needed + 8); otherwise the input waits. A frame
// starts at an SOF beat while `run` is set and the previous frame has left the output side; beats outside a frame
// are dropped. The frame ends after HEIGHTIN lines, or when an SOF arrives first (the lines received so far then
// stand for the whole frame, the output side repeats the last one).
// After a complete frame the next SOF beat waits for the output side, as long as it takes. An SOF that cuts a
// frame short is different: the output side then still has to produce the rest of that frame from its last line
// (up to a whole frame of lines when a stall upstream made the frame lose most of its lines), and a sensor cannot
// wait that long: its lines would be dropped upstream, the new frame would be cut short in turn, and so on (seen
// on hardware with an overloaded frame buffer writer). So if more than WAIT_LINES output lines of the cut frame
// are left, the new frame is dropped whole: its SOF beat and the rest of it are taken and discarded (frame_skip
// pulses), and the next SOF is looked at afresh. With WAIT_LINES or fewer left the SOF beat waits.
// Output side: one output line after the other; line j starts once input line min(i + 3, last) is complete,
// then reads one beat per clock from all 8 slots (each tap takes its line's slot) into the filters.
//
// Line ring: 8 slots of ceil(MAX_COLS / PPC) beats, two slots per true dual-port RAM (one port each). A slot is
// either being written by the input or read by the output, never both.
//
// Pixels have NC components (3: RGB / YUV 4:4:4; 2: YUV 4:2:2 as {C, Y}, chroma Cb / Cr on even / odd pixels):
// pixel k, component c at [(NC*k + c)*BPC +: BPC]. Each component is filtered on its own (for 4:2:2 the chroma of
// a column is Cb or Cr throughout, so this filters the Cb and Cr planes separately, as AMD's v_vscaler does).

module d9isp_scaler_v #
(
    parameter PPC      = 4,
    parameter BPC      = 10,
    parameter NC       = 3,                 // components per pixel: 3, or 2 for YUV 4:2:2
    parameter MAX_COLS = 5120,              // longest input line in pixels
    parameter URAM     = 1,                 // line ring in UltraRAM (else block RAM)
    parameter WAIT_LINES = 2                // an SOF that cuts a frame short waits for at most this many output
                                            // lines of it, else its frame is dropped
)
(
    input  wire                 clk,
    input  wire                 rst,

    input  wire [15:0]          cfg_width,  // pixels per line (latched at the frame start)
    input  wire [15:0]          cfg_hin,
    input  wire [15:0]          cfg_hout,
    input  wire [31:0]          cfg_rate,   // LINERATE
input  wire                 cfg_bypass, // identity row instead of the table (latched at the frame start)
    input  wire                 run,        // a frame may start
    output wire                 frame_start,
    output wire                 frame_skip, // an SOF beat dropped with its frame (it cut the previous one short)
    output wire                 busy,

    input  wire                 cw_en,      // coefficient word: taps 2*cw_pair (low half) and 2*cw_pair + 1
    input  wire [5:0]           cw_phase,
    input  wire [1:0]           cw_pair,
    input  wire [31:0]          cw_data,

    input  wire [PPC*NC*BPC-1:0] i_data,
    input  wire                 i_sof,
    input  wire                 i_eol,
    input  wire                 i_valid,
    output wire                 i_take,

    output wire [PPC*NC*BPC-1:0] o_data,
    output wire                 o_sof,      // first beat of the frame
    output wire                 o_last,     // beat of the frame's last line
    output wire                 o_eol,      // last beat of a line
    output wire                 o_valid,
    input  wire                 o_ready
);

localparam RW    = PPC * NC * BPC;
localparam NBMAX = (MAX_COLS + PPC - 1) / PPC;
localparam AWL   = (NBMAX <= 2) ? 1 : $clog2(NBMAX);
localparam LPPC  = (PPC == 4) ? 2 : (PPC == 2) ? 1 : 0;

// ------------------------------------------------------------------------------------------------ input side
reg          in_on;                         // receiving a frame
reg          in_any;                        // a beat of it taken
reg          in_done;                       // all its lines received (or cut short)
reg          out_busy;                      // the output side has a frame
reg  [15:0]  in_line;                       // line being received
reg  [15:0]  lines_done;                    // complete lines
reg  [15:0]  in_last;                       // last line, once in_done
reg  [15:0]  lim_line;                      // the input may write lines < lim_line
reg  [AWL:0] in_col;                        // beat in the line (saturating)
reg  [15:0]  f_hin, f_hout, f_nb;
reg  [31:0]  f_rate;
reg          f_byp;                         // bypass of the frame (identity row)
reg          in_ok;                         // in_line < lim_line
reg          col_ok;                        // in_col < beats per line (and < NBMAX)
reg          l_last;                        // in_line + 1 == f_hin
reg          o_far;                         // the output side has more than WAIT_LINES lines of its frame left
reg          cut_pend;                      // the waiting SOF beat cut the previous frame short
wire [15:0]  lim_next;                      // lim_line in the next clock (output side)

wire s_start = !in_on && !out_busy && i_valid && i_sof && run;     // the SOF beat is taken in a later clock
wire s_skip  = !in_on && cut_pend && out_busy && o_far && i_valid && i_sof && run;   // drop this frame
wire s_drop  = !in_on && i_valid && !i_sof;
wire s_cut   = in_on && in_any && i_valid && i_sof;                // early SOF (not taken)
wire s_dat   = in_on && i_valid && !(in_any && i_sof) && in_ok;

// the flags follow the next values of their operands
wire [15:0] line_next = s_start ? 16'd0 : (s_dat && i_eol) ? in_line + 16'd1 : in_line;
reg  [15:0] lrem;                           // lines after the current one (f_hin - 1 - in_line)
wire        l_adv = s_dat && i_eol;
always @(posedge clk) begin
    in_ok  <= !rst && (line_next < lim_next);
    lrem   <= s_start ? cfg_hin - 16'd1 : l_adv ? lrem - 16'd1 : lrem;
    l_last <= s_start ? (cfg_hin == 16'd1) : l_adv ? (lrem == 16'd1) : (lrem == 16'd0);
    if (s_start)
        col_ok <= (cfg_width != 16'd0);
    else if (s_dat && i_eol)
        col_ok <= (f_nb != 16'd0);
    else if (s_dat)
        col_ok <= ({{(15-AWL){1'b0}}, in_col} + 16'd1 < f_nb) && (in_col + 1'b1 < NBMAX);
end
assign i_take      = s_drop || s_dat || s_skip;
assign frame_start = s_start;
assign frame_skip  = s_skip;
assign busy        = in_on || out_busy;

always @(posedge clk) begin
    if (rst) begin
        in_on <= 1'b0; in_any <= 1'b0; in_done <= 1'b0; cut_pend <= 1'b0;
        in_line <= 16'd0; lines_done <= 16'd0; in_last <= 16'd0; in_col <= {(AWL+1){1'b0}};
        f_hin <= 16'd0; f_hout <= 16'd0; f_nb <= 16'd0; f_rate <= 32'd0; f_byp <= 1'b0;
    end else begin
        if (s_cut)
            cut_pend <= 1'b1;
        else if (s_start || s_skip || s_drop)       // that SOF beat has been taken (or was not one)
            cut_pend <= 1'b0;
        if (s_start) begin
            in_on <= 1'b1; in_any <= 1'b0; in_done <= 1'b0;
            in_line <= 16'd0; lines_done <= 16'd0; in_col <= {(AWL+1){1'b0}};
            f_hin <= cfg_hin; f_hout <= cfg_hout; f_rate <= cfg_rate; f_byp <= cfg_bypass;
            f_nb <= (cfg_width + PPC - 1) >> LPPC;
        end
        if (s_cut) begin
            in_on <= 1'b0; in_done <= 1'b1;
            if (in_col != 0) begin
                lines_done <= in_line + 16'd1; in_last <= in_line;
            end else begin
                in_last <= in_line - 16'd1;
            end
        end
        if (s_dat) begin
            in_any <= 1'b1;
            if (i_eol) begin
                in_col <= {(AWL+1){1'b0}};
                in_line <= in_line + 16'd1;
                lines_done <= in_line + 16'd1;
                if (l_last) begin
                    in_on <= 1'b0; in_done <= 1'b1; in_last <= in_line;
                end
            end else if (in_col != {(AWL+1){1'b1}}) begin
                in_col <= in_col + 1'b1;
            end
        end
    end
end

// a beat to write now (its slot and column); the RAM port signals are registered from it below
wire           w_now  = s_dat && col_ok;
wire [2:0]     w_slot = in_line[2:0];
reg  [RW-1:0]  wr_data;
always @(posedge clk) wr_data <= i_data;

// ------------------------------------------------------------------------------------------------ coefficients
// three words per phase (taps 0/1, 2/3, 4/5), read once per output line
(* ram_style = "distributed" *) reg [31:0] cr0 [0:63];
(* ram_style = "distributed" *) reg [31:0] cr1 [0:63];
(* ram_style = "distributed" *) reg [31:0] cr2 [0:63];
always @(posedge clk) begin
    if (cw_en && cw_pair == 2'd0) cr0[cw_phase] <= cw_data;
    if (cw_en && cw_pair == 2'd1) cr1[cw_phase] <= cw_data;
    if (cw_en && cw_pair == 2'd2) cr2[cw_phase] <= cw_data;
end

// ------------------------------------------------------------------------------------------------ output side
localparam O_IDLE = 3'd0, O_NEED = 3'd1, O_WAIT = 3'd2, O_SET1 = 3'd3, O_SET2 = 3'd4, O_ISSUE = 3'd5,
           O_NEXT = 3'd6, O_NEED2 = 3'd7;
reg  [2:0]   ost;
reg  [31:0]  pos;                           // j * LINERATE
reg  [15:0]  oj;                            // output line
reg  [15:0]  li;                            // pos >> 16
reg  [15:0]  need;                          // input line that must be complete
reg  [15:0]  last_l;                        // last input line for the clamp
reg  [5:0]   oph;
reg  [15:0]  ob;                            // beat being issued
reg  [15:0]  f_nbm1;                        // f_nb - 1
reg  [1:0]   ocnt;
reg          o_lastl;                       // the line being issued is the frame's last
reg  signed [17:0] lt [0:5];                // li + t - 2
(* max_fanout = 32 *) reg [2:0] tslot [0:5];   // slot of each tap's line (selects 8:1 over RW bits)
reg  [95:0]  cline, cline2;                 // the line's coefficients, tap t in [t*16 +: 16]
wire         room;
wire         iss = (ost == O_ISSUE) && room;
integer t;

always @(posedge clk) begin
    f_nbm1 <= f_nb - 16'd1;
    cline2 <= cline;
    o_far  <= !rst && out_busy && ({1'b0, oj} + WAIT_LINES < {1'b0, f_hout});
end

// lim_line: the lowest line the current output line needs + 8 (all lines once the output frame is done)
assign lim_next = rst ? 16'd8 :
                  (ost == O_IDLE && s_start) ? 16'd8 :
                  (ost == O_NEED2) ? ((li >= 16'd2) ? li + 16'd6 : 16'd8) :
                  (ost == O_NEXT && ocnt == 2'd0 && o_lastl) ? 16'hFFFF : lim_line;
always @(posedge clk) lim_line <= lim_next;

always @(posedge clk) begin
    if (rst) begin
        ost <= O_IDLE; out_busy <= 1'b0;
        pos <= 32'd0; oj <= 16'd0; li <= 16'd0; need <= 16'd0; last_l <= 16'd0; oph <= 6'd0;
        ob <= 16'd0; ocnt <= 2'd0; o_lastl <= 1'b0;
    end else begin
        case (ost)
        O_IDLE: if (s_start) begin
            pos <= 32'd0; oj <= 16'd0; out_busy <= 1'b1; ost <= O_NEED;
        end
        O_NEED: begin
            li   <= pos[31:16];
            oph  <= pos[15:10];
            o_lastl <= (oj + 16'd1 >= f_hout);
            ost  <= O_NEED2;
        end
        O_NEED2: begin
            need <= ({1'b0, li} + 17'd3 < {1'b0, f_hin}) ? li + 16'd3 : f_hin - 16'd1;
            ost  <= O_WAIT;
        end
        O_WAIT: if (in_done || (lines_done > need)) begin
            last_l <= in_done ? in_last : f_hin - 16'd1;
            ost <= O_SET1;
        end
        O_SET1: begin
            for (t = 0; t < 6; t = t + 1)
                lt[t] <= $signed({2'b00, li}) + t - 2;
            ost <= O_SET2;
        end
        O_SET2: begin
            for (t = 0; t < 6; t = t + 1)
                tslot[t] <= lt[t][17] ? 3'd0 : (lt[t] > $signed({2'b00, last_l})) ? last_l[2:0] : lt[t][2:0];
            cline <= f_byp ? {48'd0, 16'h1000, 32'd0} : {cr2[oph], cr1[oph], cr0[oph]};   // bypass: tap 2 = 4096
            ob <= 16'd0;
            ost <= O_ISSUE;
        end
        O_ISSUE: if (room) begin
            ob <= ob + 16'd1;
            if (ob == f_nbm1 || f_nb == 16'd0) begin
                ocnt <= 2'd3; ost <= O_NEXT;
            end
        end
        O_NEXT: begin                       // let the last reads of the line leave the RAMs
            if (ocnt != 2'd0) begin
                ocnt <= ocnt - 2'd1;
            end else begin
                pos <= pos + f_rate;
                oj  <= oj + 16'd1;
                if (o_lastl) begin
                    // done; input lines still to come (needed by no output) may overwrite any slot
                    out_busy <= 1'b0; ost <= O_IDLE;
                end else begin
                    ost <= O_NEED;
                end
            end
        end
        default: ost <= O_IDLE;
        endcase
    end
end

// ------------------------------------------------------------------------------------------------ line ring
// issue (T) -> port address registers (T+1) -> RAM (T+2) -> 3 output registers (T+5) -> tap select (T+6)
// -> second tap register (T+7). A port writes when the input writes its slot, else it reads at the issue address.
wire [RW-1:0] q [0:7];
genvar g, k, c;
generate
for (g = 0; g < 4; g = g + 1) begin : g_ram
    reg          wea, web;
    reg [AWL-1:0] aa, ab;
    always @(posedge clk) begin
        wea <= !rst && w_now && (w_slot == 2 * g);
        web <= !rst && w_now && (w_slot == 2 * g + 1);
        aa  <= (w_now && w_slot == 2 * g)     ? in_col[AWL-1:0] : ob[AWL-1:0];
        ab  <= (w_now && w_slot == 2 * g + 1) ? in_col[AWL-1:0] : ob[AWL-1:0];
    end
    d9isp_scaler_tdp #(.W(RW), .AW(AWL + 1), .URAM(URAM)) u_ram (
        .clk(clk),
        .wea(wea), .addra({1'b0, aa}), .dina(wr_data), .qa(q[2 * g]),
        .web(web), .addrb({1'b1, ab}), .dinb(wr_data), .qb(q[2 * g + 1])
    );
end
endgenerate

reg [RW-1:0] tap [0:5];
reg [RW-1:0] tap2 [0:5];
always @(posedge clk) begin
    for (t = 0; t < 6; t = t + 1) begin
        tap[t]  <= q[tslot[t]];
        tap2[t] <= tap[t];
    end
end

// ------------------------------------------------------------------------------------------------ filters
// second tap register (T+7) -> filter (8) -> T+15: output FIFO write
wire [RW-1:0] y;
generate
for (k = 0; k < PPC; k = k + 1) begin : g_px
    for (c = 0; c < NC; c = c + 1) begin : g_c
        wire [6*BPC-1:0] xv = {tap2[5][(NC*k+c)*BPC +: BPC], tap2[4][(NC*k+c)*BPC +: BPC],
                               tap2[3][(NC*k+c)*BPC +: BPC], tap2[2][(NC*k+c)*BPC +: BPC],
                               tap2[1][(NC*k+c)*BPC +: BPC], tap2[0][(NC*k+c)*BPC +: BPC]};
        // one copy of the line's coefficients per filter (keep: not merged), they are far apart. They arrive at
        // O_SET2 + 3 and are steady for the line: its first beat is here at O_SET2 + 8, the previous line's last
        // one left at least 3 clocks before O_SET2 + 1.
        (* keep = "true" *) reg [95:0] cfc;
        always @(posedge clk) cfc <= cline2;
        d9isp_scaler_fir6 #(.BPC(BPC)) u_fir (.clk(clk), .x(xv), .c(cfc), .y(y[(NC*k+c)*BPC +: BPC]));
    end
end
endgenerate

localparam LAT = 15;
reg [LAT-1:0] pv;
reg [2:0]     pf [0:LAT-1];                 // {sof, last line, eol}
always @(posedge clk) begin
    pv <= rst ? {LAT{1'b0}} : {pv[LAT-2:0], iss};
    pf[0] <= {(oj == 16'd0) && (ob == 16'd0), o_lastl, ob == f_nbm1 || f_nb == 16'd0};
    for (t = 1; t < LAT; t = t + 1) pf[t] <= pf[t-1];
end

d9isp_axis_out #(.W(RW + 3), .AW(5)) u_out (
    .clk(clk), .rst(rst),
    .room(room), .take(iss),
    .wr_data({y, pf[LAT-1]}), .wr_en(pv[LAT-1]),
    .m_data({o_data, o_sof, o_last, o_eol}), .m_valid(o_valid), .m_ready(o_ready)
);

endmodule


// True dual-port RAM for the line ring, one clock, no read during a write on the same port (NO_CHANGE).
// Read latency 4: RAM output latch + 3 output registers. The UltraRAM takes the first two (output and cascade
// registers); the last one stays in the fabric (keep: Vivado put it into the RAM as well, which left the RAM's 1.0 ns
// clock to out in front of the 8:1 tap select).
module d9isp_scaler_tdp #
(
    parameter W    = 120,
    parameter AW   = 12,
    parameter URAM = 1
)
(
    input  wire          clk,
    input  wire          wea,
    input  wire [AW-1:0] addra,
    input  wire [W-1:0]  dina,
    output wire [W-1:0]  qa,
    input  wire          web,
    input  wire [AW-1:0] addrb,
    input  wire [W-1:0]  dinb,
    output wire [W-1:0]  qb
);

reg [W-1:0] qa0, qa1, qa2, qb0, qb1, qb2;
(* keep = "true" *) reg [W-1:0] qa3, qb3;
assign qa = qa3;
assign qb = qb3;
generate
if (URAM) begin : g_u
    (* ram_style = "ultra" *) reg [W-1:0] mem [0:(1 << AW) - 1];
    always @(posedge clk) begin
        if (wea) mem[addra] <= dina;
        else     qa0 <= mem[addra];
    end
    always @(posedge clk) begin
        if (web) mem[addrb] <= dinb;
        else     qb0 <= mem[addrb];
    end
end else begin : g_b
    (* ram_style = "block" *) reg [W-1:0] mem [0:(1 << AW) - 1];
    always @(posedge clk) begin
        if (wea) mem[addra] <= dina;
        else     qa0 <= mem[addra];
    end
    always @(posedge clk) begin
        if (web) mem[addrb] <= dinb;
        else     qb0 <= mem[addrb];
    end
end
endgenerate

always @(posedge clk) begin
    qa1 <= qa0; qa2 <= qa1; qa3 <= qa2;
    qb1 <= qb0; qb2 <= qb1; qb3 <= qb2;
end

endmodule
