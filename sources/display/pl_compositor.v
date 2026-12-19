`timescale 1ns / 1ps
//Hardware display compositor for Android (drm_hwcomposer planes) on the ZynqMP DisplayPort live video input.
//NL layers (layer 0 at the bottom) are read from PS DDR line by line and blended over a background colour into
//one RGB video stream with its own timing; the DPSUB then only transmits it (DP, audio, AUX/DDC stay in the PS).
//
//Clocks: aclk (333 MHz in zcu104_vcu) = AXI-Lite registers + 128-bit AXI4 read master (line fetch); pclk = pixel clock (PS
//dp_video_ref_clk, set by the driver from the DRM mode) = timing generator, blending, live video output. One pixel
//per clock up to 300 MHz (the DPSUB live input's limit): every DP mode the DPSUB drives, 3840x2160@30 and
//2560x1440@60 included, up to 4096 pixels wide. Fetch bandwidth (~4 GB/s raw on HPC1) is the practical limit at the
//high modes: the sum of the layer rows per line must be read within one line time (the driver checks it).
//
//Line fetch: at the start of line y the pixel side asks for line y+1 (line 0 at the last blanking line). The
//fetcher reads that row of every layer covering it into the layer's line buffer bank (y+1)&1, while line y is
//shown from bank y&1. A request still running at the next request = underrun (counted, the line shows stale data).
//
//Blending per layer, bottom to top, 8 bits per channel (a = pixel alpha, 255 for X formats; pa = plane alpha):
//  NONE:     ae = pa,          fg = c * pa
//  PREMULTI: ae = a * pa/255,  fg = c * pa        (Android's default: colour already multiplied by alpha)
//  COVERAGE: ae = a * pa/255,  fg = c * ae
//  out = sat((fg + out * (255 - ae)) / 255), /255 rounded as (x + 128 + ((x + 128) >> 8)) >> 8
//
//Limits: layer width + start pixel offset within 16 bytes <= 2^LB_AW * 4 pixels (32 bpp) or * 8 (16 bpp) and
//<= 8191 (13-bit coordinates);
//strides multiples of 16 bytes; addresses multiples of the pixel size; no scaling, no rotation.
//
//Registers (byte offsets). Layer registers are shadow registers: CTRL.COMMIT copies all of them to the active set at
//the next vertical blanking (immediately while ENABLE = 0); STATUS.COMMIT_DONE + IRQ then report it.
//  0x000 ID        RO 0x504C4301
//  0x004 CTRL      [0] ENABLE (timing generator + output), [1] VBLANK_IRQ_EN, [2] COMMIT (write 1; reads 1 until
//                  latched), [3] DONE_IRQ_EN
//  0x008 STATUS    [0] VBLANK, [1] COMMIT_DONE, [2] UNDERRUN, [3] AXI_ERROR (all write 1 to clear),
//                  [8] COMMIT pending RO, [9] fetch busy RO
//  0x00C FRAMES    RO vertical blanking count       0x010 UNDERRUNS RO underrun count
//  0x014 CONFIG    RO [3:0] NL, [31:16] line buffer pixels (32 bpp)
//  0x020 H_TIMING  [12:0] HACTIVE  [28:16] HTOTAL         (DRM hdisplay, htotal)
//  0x024 H_SYNC    [12:0] HSYNC_START [28:16] HSYNC_END   (DRM hsync_start, hsync_end)
//  0x028 V_TIMING  [12:0] VACTIVE  [28:16] VTOTAL
//  0x02C V_SYNC    [12:0] VSYNC_START [28:16] VSYNC_END
//                  timing registers are copied by the pixel side only while ENABLE = 0
//  0x030 OUTPUT    [0] HSYNC active low, [1] VSYNC active low, [6:4] LANE_ORDER (0: R,G,B on bits 35:24, 23:12,
//                  11:0; 1: R,B,G; 2: G,R,B; 3: G,B,R; 4: B,R,G; 5: B,G,R), [8] LSB_ALIGN (8-bit value in bits
//                  7:0 of each 12-bit lane; default MSB aligned, low 4 bits = top 4 bits)
//  0x034 BG_COLOR  [23:16] R [15:8] G [7:0] B
//  0x100 + 0x20*n  layer n:
//    +0x00 CTRL    [0] ENABLE, [3:1] FORMAT (0 ABGR8888, 1 XBGR8888, 2 ARGB8888, 3 XRGB8888, 4 RGB565, 5 BGR565;
//                  DRM fourcc names, little endian), [5:4] BLEND (0 NONE, 1 PREMULTI, 2 COVERAGE), [15:8] ALPHA
//    +0x04 POS     [12:0] X  [28:16] Y   (screen position of the top left pixel)
//    +0x08 SIZE    [12:0] W  [28:16] H
//    +0x0C STRIDE  bytes
//    +0x10/0x14    address of the top left pixel lo/hi
//
//Claude 2026-12-13

module pl_compositor #
(
    parameter ADDR_W = 49,
    parameter NL     = 4,           //layers, 1..8
    parameter LB_AW  = 10           //line buffer bank = 2^LB_AW 128-bit words (1024 = 4096 pixels at 32 bpp)
)
(
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:m_axi, ASSOCIATED_RESET aresetn" *)
    input  wire              aclk,
    input  wire              aresetn,
    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq INTERRUPT" *)
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH" *)
    output wire              irq,

    //AXI4-Lite registers
    input  wire [15:0]       s_axi_awaddr,
    input  wire [2:0]        s_axi_awprot,
    input  wire              s_axi_awvalid,
    output wire              s_axi_awready,
    input  wire [31:0]       s_axi_wdata,
    input  wire [3:0]        s_axi_wstrb,
    input  wire              s_axi_wvalid,
    output wire              s_axi_wready,
    output wire [1:0]        s_axi_bresp,
    output wire              s_axi_bvalid,
    input  wire              s_axi_bready,
    input  wire [15:0]       s_axi_araddr,
    input  wire [2:0]        s_axi_arprot,
    input  wire              s_axi_arvalid,
    output wire              s_axi_arready,
    output wire [31:0]       s_axi_rdata,
    output wire [1:0]        s_axi_rresp,
    output wire              s_axi_rvalid,
    input  wire              s_axi_rready,

    //AXI4 read master, 128-bit, to PS DDR
    output wire [ADDR_W-1:0] m_axi_araddr,
    output wire [7:0]        m_axi_arlen,
    output wire [2:0]        m_axi_arsize,
    output wire [1:0]        m_axi_arburst,
    output wire [3:0]        m_axi_arcache,
    output wire [2:0]        m_axi_arprot,
    output wire              m_axi_arvalid,
    input  wire              m_axi_arready,
    input  wire [127:0]      m_axi_rdata,
    input  wire [1:0]        m_axi_rresp,
    input  wire              m_axi_rlast,
    input  wire              m_axi_rvalid,
    output wire              m_axi_rready,

    //Pixel clock and live video to the DPSUB (dp_live_video_in_*)
    input  wire              pclk,
    output reg  [35:0]       vid_pixel,
    output reg               vid_hsync,
    output reg               vid_vsync,
    output reg               vid_de
);

    localparam LW = 4;              //layer index width (fits NL <= 8 plus the end marker)
    localparam [3:0] NL4 = NL;

    //================================================================ aclk: registers
    reg        en, virq_en, dirq_en, commit_pend, latch_req;
    reg        st_vbl, st_done, st_unr, st_err;
    reg [31:0] frame_cnt, unr_cnt;
    reg [12:0] t_hact, t_htot, t_hsb, t_hse, t_vact, t_vtot, t_vsb, t_vse;
    reg        t_hneg, t_vneg, t_lsb;
    reg [2:0]  t_perm;
    reg [23:0] t_bg;

    reg [15:0]       sh_ctrl   [0:NL-1];
    reg [12:0]       sh_x      [0:NL-1];
    reg [12:0]       sh_y      [0:NL-1];
    reg [12:0]       sh_w      [0:NL-1];
    reg [12:0]       sh_h      [0:NL-1];
    reg [19:0]       sh_stride [0:NL-1];
    reg [63:0]       sh_addr   [0:NL-1];

    reg [15:0]       act_ctrl   [0:NL-1];
    reg [12:0]       act_x      [0:NL-1];
    reg [12:0]       act_y      [0:NL-1];
    reg [12:0]       act_w      [0:NL-1];
    reg [12:0]       act_h      [0:NL-1];
    reg [19:0]       act_stride [0:NL-1];
    reg [ADDR_W-1:0] act_addr   [0:NL-1];

    wire vbl_p, unr_p, fetch_idle, err_p;
    //A commit is latched only while the pixel side is in the vertical blanking, clear of the line where it copies the
    //active set (latch_win, below): a fetcher still busy at the vertical blanking (underrun) delays the latch, and
    //without the window it could land in the active video (fetcher and pixel side on different layer sets for a
    //frame) or on the pixel side's copy. A latch that misses the window waits for the next frame's.
    wire latch_win;
    wire latch_now = ((latch_req && latch_win) || (commit_pend && !en)) && fetch_idle;

    reg         bvalid_r, rvalid_r;
    reg  [31:0] rdata_r;
    wire        wr_fire = s_axi_awvalid & s_axi_wvalid & ~bvalid_r;
    wire        rd_fire = s_axi_arvalid & ~rvalid_r;
    wire [2:0]  wl = s_axi_awaddr[7:5];
    wire [2:0]  rl = s_axi_araddr[7:5];

    assign s_axi_awready = wr_fire;
    assign s_axi_wready  = wr_fire;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_bvalid  = bvalid_r;
    assign s_axi_arready = rd_fire;
    assign s_axi_rdata   = rdata_r;
    assign s_axi_rresp   = 2'b00;
    assign s_axi_rvalid  = rvalid_r;

    assign irq = (st_vbl & virq_en) | (st_done & dirq_en);

    integer i;
    always @(posedge aclk) begin
        if (!aresetn) begin
            bvalid_r <= 1'b0;
            en <= 1'b0; virq_en <= 1'b0; dirq_en <= 1'b0; commit_pend <= 1'b0; latch_req <= 1'b0;
            st_vbl <= 1'b0; st_done <= 1'b0; st_unr <= 1'b0; st_err <= 1'b0;
            frame_cnt <= 32'd0; unr_cnt <= 32'd0;
            t_hact <= 13'd1280; t_htot <= 13'd1650; t_hsb <= 13'd1390; t_hse <= 13'd1430;
            t_vact <= 13'd720;  t_vtot <= 13'd750;  t_vsb <= 13'd725;  t_vse <= 13'd730;
            t_hneg <= 1'b0; t_vneg <= 1'b0; t_lsb <= 1'b0; t_perm <= 3'd0; t_bg <= 24'd0;
            for (i = 0; i < NL; i = i + 1) begin
                sh_ctrl[i] <= 16'hFF00; sh_x[i] <= 13'd0; sh_y[i] <= 13'd0; sh_w[i] <= 13'd0; sh_h[i] <= 13'd0;
                sh_stride[i] <= 20'd0; sh_addr[i] <= 64'd0;
                act_ctrl[i] <= 16'hFF00; act_x[i] <= 13'd0; act_y[i] <= 13'd0; act_w[i] <= 13'd0; act_h[i] <= 13'd0;
                act_stride[i] <= 20'd0; act_addr[i] <= {ADDR_W{1'b0}};
            end
        end else begin
            //status events
            if (vbl_p) begin
                st_vbl    <= 1'b1;
                frame_cnt <= frame_cnt + 32'd1;
                if (commit_pend) latch_req <= 1'b1;
            end
            if (unr_p) begin st_unr <= 1'b1; unr_cnt <= unr_cnt + 32'd1; end
            if (err_p) st_err <= 1'b1;
            //commit: shadow -> active at vertical blanking once the fetcher is idle (at once while disabled)
            if (latch_now) begin
                for (i = 0; i < NL; i = i + 1) begin
                    act_ctrl[i] <= sh_ctrl[i]; act_x[i] <= sh_x[i]; act_y[i] <= sh_y[i];
                    act_w[i] <= sh_w[i]; act_h[i] <= sh_h[i]; act_stride[i] <= sh_stride[i];
                    act_addr[i] <= sh_addr[i][ADDR_W-1:0];
                end
                commit_pend <= 1'b0;
                latch_req   <= 1'b0;
                st_done     <= 1'b1;
            end
            //register writes (after the events: a COMMIT written in the cycle of a latch stays pending)
            if (s_axi_bready) bvalid_r <= 1'b0;
            if (wr_fire) begin
                bvalid_r <= 1'b1;
                if (s_axi_awaddr[15:9] != 7'd0) begin
                    //past the register block: no aliases
                end else if (!s_axi_awaddr[8]) begin
                    case (s_axi_awaddr[7:2])
                        6'h01: begin
                            en      <= s_axi_wdata[0];
                            virq_en <= s_axi_wdata[1];
                            if (s_axi_wdata[2]) commit_pend <= 1'b1;
                            dirq_en <= s_axi_wdata[3];
                        end
                        6'h02: begin
                            if (s_axi_wdata[0]) st_vbl  <= 1'b0;
                            if (s_axi_wdata[1]) st_done <= 1'b0;
                            if (s_axi_wdata[2]) st_unr  <= 1'b0;
                            if (s_axi_wdata[3]) st_err  <= 1'b0;
                        end
                        6'h08: begin t_hact <= s_axi_wdata[12:0]; t_htot <= s_axi_wdata[28:16]; end
                        6'h09: begin t_hsb  <= s_axi_wdata[12:0]; t_hse  <= s_axi_wdata[28:16]; end
                        6'h0A: begin t_vact <= s_axi_wdata[12:0]; t_vtot <= s_axi_wdata[28:16]; end
                        6'h0B: begin t_vsb  <= s_axi_wdata[12:0]; t_vse  <= s_axi_wdata[28:16]; end
                        6'h0C: begin t_hneg <= s_axi_wdata[0]; t_vneg <= s_axi_wdata[1];
                                     t_perm <= s_axi_wdata[6:4]; t_lsb <= s_axi_wdata[8]; end
                        6'h0D: t_bg <= s_axi_wdata[23:0];
                        default: ;
                    endcase
                end else if (wl < NL) begin
                    case (s_axi_awaddr[4:2])
                        3'd0: sh_ctrl[wl]   <= s_axi_wdata[15:0];
                        3'd1: begin sh_x[wl] <= s_axi_wdata[12:0]; sh_y[wl] <= s_axi_wdata[28:16]; end
                        3'd2: begin sh_w[wl] <= s_axi_wdata[12:0]; sh_h[wl] <= s_axi_wdata[28:16]; end
                        3'd3: sh_stride[wl] <= s_axi_wdata[19:0];
                        3'd4: sh_addr[wl][31:0]  <= s_axi_wdata;
                        3'd5: sh_addr[wl][63:32] <= s_axi_wdata;
                        default: ;
                    endcase
                end
            end
            //status bits: an event in the cycle of its write-1-to-clear is kept (a lost COMMIT_DONE would leave a
            //page flip waiting)
            if (vbl_p)     st_vbl  <= 1'b1;
            if (unr_p)     st_unr  <= 1'b1;
            if (err_p)     st_err  <= 1'b1;
            if (latch_now) st_done <= 1'b1;
        end
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            rvalid_r <= 1'b0;
            rdata_r  <= 32'd0;
        end else begin
            if (s_axi_rready) rvalid_r <= 1'b0;
            if (rd_fire) begin
                rvalid_r <= 1'b1;
                rdata_r  <= 32'd0;
                if (s_axi_araddr[15:9] != 7'd0) begin
                    //past the register block: reads 0
                end else if (!s_axi_araddr[8]) begin
                    case (s_axi_araddr[7:2])
                        6'h00: rdata_r <= 32'h504C4301;
                        6'h01: rdata_r <= {28'd0, dirq_en, commit_pend, virq_en, en};
                        6'h02: rdata_r <= {22'd0, ~fetch_idle, commit_pend, 4'd0, st_err, st_unr, st_done, st_vbl};
                        6'h03: rdata_r <= frame_cnt;
                        6'h04: rdata_r <= unr_cnt;
                        6'h05: rdata_r <= {(16'd4 << LB_AW), 12'd0, NL4};
                        6'h08: rdata_r <= {3'd0, t_htot, 3'd0, t_hact};
                        6'h09: rdata_r <= {3'd0, t_hse, 3'd0, t_hsb};
                        6'h0A: rdata_r <= {3'd0, t_vtot, 3'd0, t_vact};
                        6'h0B: rdata_r <= {3'd0, t_vse, 3'd0, t_vsb};
                        6'h0C: rdata_r <= {23'd0, t_lsb, 1'b0, t_perm, 2'd0, t_vneg, t_hneg};
                        6'h0D: rdata_r <= {8'd0, t_bg};
                        default: ;
                    endcase
                end else if (rl < NL) begin
                    case (s_axi_araddr[4:2])
                        3'd0: rdata_r <= {16'd0, sh_ctrl[rl]};
                        3'd1: rdata_r <= {3'd0, sh_y[rl], 3'd0, sh_x[rl]};
                        3'd2: rdata_r <= {3'd0, sh_h[rl], 3'd0, sh_w[rl]};
                        3'd3: rdata_r <= {12'd0, sh_stride[rl]};
                        3'd4: rdata_r <= sh_addr[rl][31:0];
                        3'd5: rdata_r <= sh_addr[rl][63:32];
                        default: ;
                    endcase
                end
            end
        end
    end

    //================================================================ clock domain crossings
    //pclk reset from aresetn
    (* ASYNC_REG = "TRUE" *) reg [2:0] prst_s;
    always @(posedge pclk or negedge aresetn)
        if (!aresetn) prst_s <= 3'b111;
        else          prst_s <= {prst_s[1:0], 1'b0};
    wire prst = prst_s[2];

    (* ASYNC_REG = "TRUE" *) reg [2:0] en_s;
    always @(posedge pclk) en_s <= {en_s[1:0], en};
    wire p_en = en_s[2];

    //pixel side -> aclk events (toggles)
    reg vbl_tog, unr_tog, req_tog;
    (* ASYNC_REG = "TRUE" *) reg [2:0] vbl_s, unr_s, req_s;
    reg vbl_d, unr_d, req_d;
    //both ends of every toggle reset together (aresetn / prst from it): a lone toggle would desynchronise the
    //request/acknowledge handshake for good
    always @(posedge aclk) begin
        if (!aresetn) begin
            vbl_s <= 3'd0; unr_s <= 3'd0; req_s <= 3'd0; vbl_d <= 1'b0; unr_d <= 1'b0; req_d <= 1'b0;
        end else begin
            vbl_s <= {vbl_s[1:0], vbl_tog};
            unr_s <= {unr_s[1:0], unr_tog};
            req_s <= {req_s[1:0], req_tog};
            vbl_d <= vbl_s[2];
            unr_d <= unr_s[2];
            req_d <= req_s[2];
        end
    end
    assign vbl_p = vbl_s[2] ^ vbl_d;
    assign unr_p = unr_s[2] ^ unr_d;
    wire   req_p = req_s[2] ^ req_d;

    //pixel side -> aclk: commit window (level)
    reg win_p;
    (* ASYNC_REG = "TRUE" *) reg [2:0] win_s;
    always @(posedge aclk)
        if (!aresetn) win_s <= 3'd0;
        else          win_s <= {win_s[1:0], win_p};
    assign latch_win = win_s[2];

    //aclk -> pixel side: fetch acknowledge
    reg ack_tog;
    (* ASYNC_REG = "TRUE" *) reg [2:0] ack_s;
    always @(posedge pclk)
        if (prst) ack_s <= 3'd0;
        else      ack_s <= {ack_s[1:0], ack_tog};

    //================================================================ aclk: line fetch
    reg [12:0] req_line;            //pclk registers, stable while a request is outstanding
    reg        req_bank;

    localparam F_IDLE = 3'd0, F_CHK = 3'd1, F_MUL = 3'd2, F_MUL2 = 3'd6, F_ADDR = 3'd3, F_BURST = 3'd4, F_WAIT = 3'd5;
    localparam F_SEL = 3'd7;        //2026-12-19: second half of the layer check (F_CHK)
    reg              c_en;          //F_CHK -> F_SEL: the layer's enable, top, bottom (exclusive), stride
    reg [12:0]       c_y;
    reg [13:0]       c_ye;
    reg [19:0]       c_stride;
    reg [8:0]        f_len_r;       //2026-12-19: f_len registered (burst length), f_len_ok: valid
    reg              f_len_ok;
    reg [2:0]        fst;
    reg [LW-1:0]     li;
    reg [12:0]       f_line;
    reg              f_bank;
    reg [12:0]       f_row;
    reg [19:0]       f_stride;
    reg [32:0]       f_off;
    reg [ADDR_W-1:0] f_addr;        //next burst address (16-byte aligned)
    reg [LB_AW:0]    f_beats;       //beats left in this layer's row
    reg [LB_AW-1:0]  f_word;        //next line buffer word
    reg              ar_v;
    reg [ADDR_W-1:0] ar_a;
    reg [7:0]        ar_l;

    //burst descriptors in flight (single ID: R data returns in AR order)
    localparam DQ = 16;
    reg [LW-1:0]    dq_layer [0:DQ-1];
    reg             dq_bank  [0:DQ-1];
    reg [LB_AW-1:0] dq_word  [0:DQ-1];
    reg [3:0]       dq_wp, dq_rp;
    reg [4:0]       dq_cnt;
    reg [LB_AW-1:0] r_beat;

    wire [2:0]  li_fmt   = act_ctrl[li[2:0]][3:1];
    wire        li_16    = li_fmt[2];   //4, 5 = 16 bpp
    wire [15:0] li_bytes = li_16 ? {2'd0, act_w[li[2:0]], 1'b0} : {1'd0, act_w[li[2:0]], 2'b00};
    wire [12:0] f_4k     = 13'd4096 - {1'b0, f_addr[11:0]};
    wire [8:0]  f_4k_b   = f_4k[12:4];                      //beats to the 4 KB boundary, 1..256
    wire [8:0]  f_len_a  = (f_beats > 16) ? 9'd16 : {4'd0, f_beats[4:0]};
    wire [8:0]  f_len    = (f_len_a > f_4k_b) ? f_4k_b : f_len_a;
    wire        dq_full  = (dq_cnt >= DQ - 1);

    assign fetch_idle = (fst == F_IDLE);

    always @(posedge aclk) begin
        if (!aresetn) begin
            fst <= F_IDLE; li <= 0; ar_v <= 1'b0; ack_tog <= 1'b0;
            dq_wp <= 4'd0; f_line <= 13'd0; f_bank <= 1'b0;
        end else begin
            //2026-12-19: burst length registered; not valid the clock after f_addr / f_beats change (set to 0 below)
            f_len_r  <= f_len;
            f_len_ok <= 1'b1;
            case (fst)
                F_IDLE: if (req_p) begin
                    f_line <= req_line;
                    f_bank <= req_bank;
                    li     <= 0;
                    fst    <= F_CHK;
                end
                // Off 2026-12-19 (K26 -2LV at 333 MHz: layer select + add + compares -> the DSP operand enables, 7
                // logic levels, -0.40 ns): the check in one state; now F_CHK registers the layer's values, F_SEL checks
                //F_CHK: if (li == NL) begin
                //    fst <= F_WAIT;
                //end else if (act_ctrl[li[2:0]][0] && f_line >= act_y[li[2:0]] &&
                //             {1'b0, f_line} < {1'b0, act_y[li[2:0]]} + {1'b0, act_h[li[2:0]]} &&
                //             act_w[li[2:0]] != 13'd0) begin
                //    f_row    <= f_line - act_y[li[2:0]];
                //    f_stride <= act_stride[li[2:0]];
                //    fst      <= F_MUL;
                //end else begin
                //    li <= li + 1'b1;
                //end
                F_CHK: if (li == NL) begin
                    fst <= F_WAIT;
                end else begin
                    c_en     <= act_ctrl[li[2:0]][0] && act_w[li[2:0]] != 13'd0;
                    c_y      <= act_y[li[2:0]];
                    c_ye     <= {1'b0, act_y[li[2:0]]} + {1'b0, act_h[li[2:0]]};
                    c_stride <= act_stride[li[2:0]];
                    fst      <= F_SEL;
                end
                F_SEL: if (c_en && f_line >= c_y && {1'b0, f_line} < c_ye) begin
                    f_row    <= f_line - c_y;
                    f_stride <= c_stride;
                    fst      <= F_MUL;
                end else begin
                    li  <= li + 1'b1;
                    fst <= F_CHK;
                end
                F_MUL: begin
                    f_off <= f_row * f_stride;  //registered operands and product (DSP)
                    fst   <= F_MUL2;
                end
                F_MUL2: fst <= F_ADDR;
                F_ADDR: begin : addr_blk
                    reg [ADDR_W-1:0] a;
                    reg [16:0]       nb;
                    a       = act_addr[li[2:0]] + f_off;
                    nb      = {13'd0, a[3:0]} + {1'b0, li_bytes} + 17'd15;
                    f_addr  <= {a[ADDR_W-1:4], 4'd0};
                    f_beats <= nb[LB_AW+4:4];
                    f_word  <= {LB_AW{1'b0}};
                    f_len_ok <= 1'b0;
                    fst     <= F_BURST;
                end
                F_BURST: begin
                    if (ar_v) begin
                        if (m_axi_arready) ar_v <= 1'b0;
                    end else if (f_beats == 0) begin
                        li  <= li + 1'b1;
                        fst <= F_CHK;
                    // Off 2026-12-19: f_len (4 KB / 16-beat limits from f_addr, f_beats) straight into the 48-bit
                    // f_addr add (-0.051 ns at 333 MHz on the K26 -2LV); now registered (f_len_r, valid with f_len_ok)
                    //end else if (!dq_full) begin
                    //    ar_l <= f_len[7:0] - 8'd1; ... f_addr <= f_addr + {f_len, 4'd0}; f_word <= f_word + f_len;
                    //    f_beats <= f_beats - f_len;
                    end else if (!dq_full && f_len_ok) begin
                        ar_v   <= 1'b1;
                        ar_a   <= f_addr;
                        ar_l   <= f_len_r[7:0] - 8'd1;
                        dq_layer[dq_wp] <= li;
                        dq_bank[dq_wp]  <= f_bank;
                        dq_word[dq_wp]  <= f_word;
                        dq_wp   <= dq_wp + 4'd1;
                        f_addr  <= f_addr + {f_len_r, 4'd0};
                        f_word  <= f_word + f_len_r;
                        f_beats <= f_beats - f_len_r;
                        f_len_ok <= 1'b0;
                    end
                end
                F_WAIT: if (dq_cnt == 0 && !ar_v) begin
                    ack_tog <= ~ack_tog;
                    fst     <= F_IDLE;
                end
                default: fst <= F_IDLE;
            endcase
        end
    end

    assign m_axi_araddr  = ar_a;
    assign m_axi_arlen   = ar_l;
    assign m_axi_arvalid = ar_v;
    assign m_axi_arsize  = 3'd4;        //16 bytes
    assign m_axi_arburst = 2'b01;       //INCR
    assign m_axi_arcache = 4'b0011;     //normal non-cacheable bufferable
    assign m_axi_arprot  = 3'b000;
    assign m_axi_rready  = 1'b1;        //line buffers always accept

    //R beats -> line buffer writes (registered once for the fan-out to the layer RAMs)
    wire dq_push = ar_v & m_axi_arready;            //descriptor counted when its AR is accepted
    wire r_fire  = m_axi_rvalid;
    reg              lw_we;
    reg [LW-1:0]     lw_layer;
    reg [LB_AW:0]    lw_addr;
    reg [127:0]      lw_data;
    assign err_p = r_fire & (m_axi_rresp != 2'b00);

    always @(posedge aclk) begin
        if (!aresetn) begin
            dq_rp <= 4'd0; dq_cnt <= 5'd0; r_beat <= {LB_AW{1'b0}}; lw_we <= 1'b0;
        end else begin
            lw_we <= r_fire;
            if (r_fire) begin
                lw_layer <= dq_layer[dq_rp];
                lw_addr  <= {dq_bank[dq_rp], dq_word[dq_rp] + r_beat};
                lw_data  <= m_axi_rdata;
                if (m_axi_rlast) begin
                    r_beat <= {LB_AW{1'b0}};
                    dq_rp  <= dq_rp + 4'd1;
                end else begin
                    r_beat <= r_beat + 1'b1;
                end
            end
            dq_cnt <= dq_cnt + (dq_push ? 5'd1 : 5'd0) - ((r_fire && m_axi_rlast) ? 5'd1 : 5'd0);
        end
    end

    //================================================================ pclk: timing generator
    reg [12:0] p_hact, p_htot, p_hsb, p_hse, p_vact, p_vtot, p_vsb, p_vse;
    reg        p_hneg, p_vneg, p_lsb;
    reg [2:0]  p_perm;
    reg [23:0] p_bg;
    reg [12:0] hc, vc;
    reg        run;

    //layer geometry for the frame being shown (copied from the active set before line 0 is requested)
    reg [12:0] pg_x   [0:NL-1];
    reg [12:0] pg_y   [0:NL-1];
    reg [12:0] pg_w   [0:NL-1];
    reg [12:0] pg_h   [0:NL-1];
    reg [15:0] pg_ctrl[0:NL-1];
    reg [2:0]  pg_off [0:NL-1];     //pixels before the first one in the first 16-byte word
    reg [13:0] pg_xe  [0:NL-1];     //x + w, y + h: window ends
    reg [13:0] pg_ye  [0:NL-1];
    reg [14:0] pg_xo  [0:NL-1];     //x - start pixel offset (two's complement): line buffer pixel = x0 - pg_xo

    reg        req_pend;
    reg        win_vbl, win_end;
    reg [12:0] pend_line;
    wire       req_busy = req_tog ^ ack_s[2];

    always @(posedge pclk) begin
        if (prst) begin
            run <= 1'b0; hc <= 13'd0; vc <= 13'd0;
            vbl_tog <= 1'b0; unr_tog <= 1'b0; req_tog <= 1'b0; req_pend <= 1'b0;
            req_line <= 13'd0; req_bank <= 1'b0; pend_line <= 13'd0;
            win_vbl <= 1'b0; win_end <= 1'b0; win_p <= 1'b0;
            for (i = 0; i < NL; i = i + 1) pg_ctrl[i] <= 16'd0;
        end else begin
            if (!p_en) begin
                //timing registers are only taken while stopped
                run <= 1'b0; hc <= 13'd0; vc <= p_vtot - 13'd1;     //start in the last blanking line
                p_hact <= t_hact; p_htot <= t_htot; p_hsb <= t_hsb; p_hse <= t_hse;
                p_vact <= t_vact; p_vtot <= t_vtot; p_vsb <= t_vsb; p_vse <= t_vse;
                p_hneg <= t_hneg; p_vneg <= t_vneg; p_lsb <= t_lsb; p_perm <= t_perm;
                p_bg   <= t_bg;
                for (i = 0; i < NL; i = i + 1) pg_ctrl[i] <= 16'd0;
            end else begin
                run <= 1'b1;
                if (run) begin
                    if (hc == p_htot - 13'd1) begin
                        hc <= 13'd0;
                        vc <= (vc == p_vtot - 13'd1) ? 13'd0 : vc + 13'd1;
                    end else begin
                        hc <= hc + 13'd1;
                    end
                end
            end
            //commit window: from the start of the vertical blanking to the end of the active part of its last line
            //but one, i.e. closed a horizontal blanking (far more than the synchronizer delay) before the copy below
            win_vbl  <= run && vc >= p_vact;
            win_end  <= (vc == p_vtot - 13'd1) || (vc == p_vtot - 13'd2 && hc >= p_hact);
            win_p    <= win_vbl & ~win_end;

            //line events at the first pixel clock of each line
            if (run && hc == 13'd0) begin
                if (vc == p_vact) vbl_tog <= ~vbl_tog;
                if (vc == p_vtot - 13'd1) begin
                    //background colour with the layer set: once per frame (and while stopped), not every clock
                    p_bg <= t_bg;
                    for (i = 0; i < NL; i = i + 1) begin
                        pg_x[i] <= act_x[i]; pg_y[i] <= act_y[i]; pg_w[i] <= act_w[i]; pg_h[i] <= act_h[i];
                        pg_ctrl[i] <= act_ctrl[i];
                        pg_off[i]  <= act_ctrl[i][3] ? act_addr[i][3:1] : {1'b0, act_addr[i][3:2]};
                        pg_xe[i]   <= {1'b0, act_x[i]} + {1'b0, act_w[i]};
                        pg_ye[i]   <= {1'b0, act_y[i]} + {1'b0, act_h[i]};
                        pg_xo[i]   <= {2'b00, act_x[i]} - {12'd0, act_ctrl[i][3] ? act_addr[i][3:1]
                                                                                  : {1'b0, act_addr[i][3:2]}};
                    end
                end
                if (vc + 13'd1 < p_vact || vc == p_vtot - 13'd1) begin
                    if (req_busy || req_pend) begin
                        //the line now starting was not fetched in time
                        unr_tog   <= ~unr_tog;
                        req_pend  <= 1'b1;
                        pend_line <= (vc == p_vtot - 13'd1) ? 13'd0 : vc + 13'd1;
                    end else begin
                        req_line <= (vc == p_vtot - 13'd1) ? 13'd0 : vc + 13'd1;
                        req_bank <= (vc == p_vtot - 13'd1) ? 1'b0 : ~vc[0];
                        req_tog  <= ~req_tog;
                    end
                end
            end else if (req_pend && !req_busy) begin
                req_pend <= 1'b0;
                req_line <= pend_line;
                req_bank <= pend_line[0];
                req_tog  <= ~req_tog;
            end
        end
    end

    //================================================================ pclk: pixel pipeline
    //p0: position, sync, data enable
    reg [12:0] x0, y0;
    reg        de0, hs0, vs0;
    always @(posedge pclk) begin
        x0  <= hc;
        y0  <= vc;
        de0 <= run && hc < p_hact && vc < p_vact;
        hs0 <= run && hc >= p_hsb && hc < p_hse;
        //VSYNC changes with the leading edge of HSYNC (CEA-861 / VESA DMT), in the lines VSYNC_START and VSYNC_END
        if (!run)
            vs0 <= 1'b0;
        else if (hc == p_hsb) begin
            if (vc == p_vsb)      vs0 <= 1'b1;
            else if (vc == p_vse) vs0 <= 1'b0;
        end
    end

    //per layer (pipelined for a 300 MHz pixel clock): p1 window test + read address, p2 RAM data, p3 RAM output
    //register, p4 unpacked pixel, p5 alpha product, p6 + rounding, p7 effective alpha, p8 blend factors; then 4*k
    //cycles of delay into blend stage k (4 cycles per stage)
    localparam LAT_L = 8;                   //p0 -> first blend stage input (layer data at p8)
    localparam LAT   = LAT_L + 4 * NL + 1;  //p0 -> video output
    wire [42*NL-1:0] lay_v;                 //per layer at its stage: {ins, c[23:0], fg[7:0], inv[7:0]}

    genvar gi;
    generate
        for (gi = 0; gi < NL; gi = gi + 1) begin : g_lay
            (* ram_style = "block" *) reg [127:0] lb [0:(2 << LB_AW) - 1];
            always @(posedge aclk)
                if (lw_we && lw_layer == gi) lb[lw_addr] <= lw_data;

            wire [15:0] ctl = pg_ctrl[gi];
            wire        l16 = ctl[3];
            //p1: window bounds precomputed per frame (pg_xe/pg_ye end, pg_xo = x - start pixel offset)
            reg             ins1;
            reg [LB_AW:0]   ra1;
            reg [2:0]       lane1;
            wire [14:0]     px0 = {2'b00, x0} - pg_xo[gi];
            always @(posedge pclk) begin
                ins1  <= de0 && ctl[0] && x0 >= pg_x[gi] && {1'b0, x0} < pg_xe[gi] &&
                         y0 >= pg_y[gi] && {1'b0, y0} < pg_ye[gi];
                ra1   <= {y0[0], l16 ? px0[LB_AW+2:3] : px0[LB_AW+1:2]};
                lane1 <= l16 ? px0[2:0] : {1'b0, px0[1:0]};
            end
            //p2, p3
            reg [127:0] rq2, rq3;
            reg         ins2, ins3;
            reg [2:0]   lane2, lane3;
            always @(posedge pclk) begin
                rq2 <= lb[ra1];
                rq3 <= rq2;
                ins2 <= ins1;  ins3 <= ins2;
                lane2 <= lane1; lane3 <= lane2;
            end
            //p4: unpack to R, G, B, A
            wire [31:0] w32 = rq3[{lane3[1:0], 5'd0} +: 32];
            wire [15:0] w16 = rq3[{lane3, 4'd0} +: 16];
            wire [7:0]  r5  = {w16[15:11], w16[15:13]};
            wire [7:0]  g6  = {w16[10:5], w16[10:9]};
            wire [7:0]  b5  = {w16[4:0], w16[4:2]};
            reg  [7:0]  r4, g4, b4, a4;
            reg         ins4;
            always @(posedge pclk) begin
                ins4 <= ins3;
                case (ctl[3:1])
                    3'd0, 3'd1: begin r4 <= w32[7:0];   g4 <= w32[15:8]; b4 <= w32[23:16]; end
                    3'd2, 3'd3: begin r4 <= w32[23:16]; g4 <= w32[15:8]; b4 <= w32[7:0];   end
                    3'd5:       begin r4 <= b5; g4 <= g6; b4 <= r5; end
                    default:    begin r4 <= r5; g4 <= g6; b4 <= b5; end
                endcase
                a4 <= (ctl[3:1] == 3'd0 || ctl[3:1] == 3'd2) ? w32[31:24] : 8'd255;
            end
            //p5 alpha product, p6 + 128, p7 effective alpha (/255), p8 foreground and background factors
            reg [15:0] ap5;
            reg [16:0] ap6;
            reg [7:0]  ae7, fg8, inv8;
            reg [23:0] c5, c6, c7, c8;
            reg        ins5, ins6, ins7, ins8;
            always @(posedge pclk) begin
                ap5  <= a4 * ctl[15:8];
                ap6  <= {1'b0, ap5} + 17'd128;
                ae7  <= (ctl[5:4] == 2'd0) ? ctl[15:8] : ((ap6 + (ap6 >> 8)) >> 8);
                fg8  <= (ctl[5:4] == 2'd2) ? ae7 : ctl[15:8];
                inv8 <= 8'd255 - ae7;
                c5 <= {r4, g4, b4}; c6 <= c5; c7 <= c6; c8 <= c7;
                ins5 <= ins4; ins6 <= ins5; ins7 <= ins6; ins8 <= ins7;
            end
            //delay to blend stage gi (4 cycles per stage below it)
            if (gi == 0) begin : g_nd
                assign lay_v[42*gi +: 42] = {1'b0, ins8, c8, fg8, inv8};
            end else begin : g_dl
                reg [40:0] dl [0:4*gi-1];
                integer k;
                always @(posedge pclk) begin
                    dl[0] <= {ins8, c8, fg8, inv8};
                    for (k = 1; k < 4 * gi; k = k + 1) dl[k] <= dl[k-1];
                end
                assign lay_v[42*gi +: 42] = {1'b0, dl[4*gi-1]};
            end
        end
    endgenerate

    //background at the first blend stage (p0 + LAT_L)
    reg [LAT_L-1:0] de_d;
    always @(posedge pclk) de_d <= {de_d[LAT_L-2:0], de0};

    wire [24*(NL+1)-1:0] acc_v;
    assign acc_v[23:0] = de_d[LAT_L-1] ? p_bg : 24'd0;

    //blend stage: s1 products (DSP), s2 sum + 128, s3 /255, s4 saturate or pass the layer below through
    generate
        for (gi = 0; gi < NL; gi = gi + 1) begin : g_bl
            wire [40:0] lv  = lay_v[42*gi +: 41];
            wire        ins = lv[40];
            wire [23:0] c   = lv[39:16];
            wire [7:0]  fg  = lv[15:8];
            wire [7:0]  inv = lv[7:0];
            wire [23:0] acc = acc_v[24*gi +: 24];
            reg  [15:0] f_r, f_g, f_b, b_r, b_g, b_b;
            reg  [17:0] s_r, s_g, s_b;
            reg  [9:0]  q_r, q_g, q_b;
            reg  [23:0] acc1, acc2, acc3, acc_o;
            reg         ins1, ins2, ins3;
            always @(posedge pclk) begin
                f_r <= c[23:16] * fg;  b_r <= acc[23:16] * inv;
                f_g <= c[15:8]  * fg;  b_g <= acc[15:8]  * inv;
                f_b <= c[7:0]   * fg;  b_b <= acc[7:0]   * inv;
                acc1 <= acc; ins1 <= ins;
                s_r <= f_r + b_r + 18'd128;
                s_g <= f_g + b_g + 18'd128;
                s_b <= f_b + b_b + 18'd128;
                acc2 <= acc1; ins2 <= ins1;
                q_r <= (s_r + (s_r >> 8)) >> 8;
                q_g <= (s_g + (s_g >> 8)) >> 8;
                q_b <= (s_b + (s_b >> 8)) >> 8;
                acc3 <= acc2; ins3 <= ins2;
                acc_o <= !ins3 ? acc3 : {(q_r > 255) ? 8'd255 : q_r[7:0],
                                         (q_g > 255) ? 8'd255 : q_g[7:0],
                                         (q_b > 255) ? 8'd255 : q_b[7:0]};
            end
            assign acc_v[24*(gi+1) +: 24] = acc_o;
        end
    endgenerate

    //sync and data enable delayed to the output
    reg [LAT-2:0] de_o, hs_o, vs_o;
    always @(posedge pclk) begin
        de_o <= {de_o[LAT-3:0], de0};
        hs_o <= {hs_o[LAT-3:0], hs0};
        vs_o <= {vs_o[LAT-3:0], vs0};
    end

    //output: lanes 2, 1, 0 = bits 35:24, 23:12, 11:0
    wire [23:0] fin = acc_v[24*NL +: 24];
    wire [7:0]  fr = fin[23:16], fgc = fin[15:8], fb = fin[7:0];
    reg  [7:0]  l2, l1, l0;
    always @(*) begin
        case (p_perm)
            3'd1:    begin l2 = fr;  l1 = fb;  l0 = fgc; end
            3'd2:    begin l2 = fgc; l1 = fr;  l0 = fb;  end
            3'd3:    begin l2 = fgc; l1 = fb;  l0 = fr;  end
            3'd4:    begin l2 = fb;  l1 = fr;  l0 = fgc; end
            3'd5:    begin l2 = fb;  l1 = fgc; l0 = fr;  end
            default: begin l2 = fr;  l1 = fgc; l0 = fb;  end
        endcase
    end
    always @(posedge pclk) begin
        vid_de    <= de_o[LAT-2];
        vid_hsync <= hs_o[LAT-2] ^ p_hneg;
        vid_vsync <= vs_o[LAT-2] ^ p_vneg;
        vid_pixel <= p_lsb ? {4'd0, l2, 4'd0, l1, 4'd0, l0}
                           : {l2, l2[7:4], l1, l1[7:4], l0, l0[7:4]};
    end

endmodule
