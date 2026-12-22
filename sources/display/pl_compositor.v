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
//Limits: layer width + start pixel offset within 16 bytes <= 2^LB_AW * 4 pixels (every format since 2026-12-21: the
//line buffers hold 32 bits per pixel) and <= 8191 (13-bit coordinates);
//strides multiples of 16 bytes; addresses multiples of the pixel size; no scaling, no rotation;
//a vertical blanking of 3 lines or more (the commit window, below).
//
//YUV layers (2026-12-19, layers 0 .. NYUV-1): NV12 / NV21 / NV16 / NV61 (plane 0 = Y, plane 1 = interleaved
//chroma, both with STRIDE) and the packed 4:2:2 YUYV / YVYU / UYVY / VYUY. The fetcher converts them to XBGR8888
//while filling the line buffer (aclk side; the pixel side sees an X format and stays as it is): plane 1's row (4:2:0:
//the chroma row of line / 2, fetched again for every line) goes to a chroma row buffer first, then each 16-pixel Y
//beat is converted with it, 4 pixels per aclk (R data is held meanwhile: RREADY drops, 4 aclk per 16 NV pixels and 2
//per 8 packed pixels). Chroma is replicated over the pixel pair (horizontal) and the line pair (4:2:0 vertical).
//  YCbCr -> RGB, Q12 coefficients, rounded and saturated: per layer CTRL.CSC [6] BT.709 (0: BT.601),
//  [7] full range (0: limited, Y 16..235, C 16..240).
//  Limits: plane 0 and plane 1 addresses with the same offset within 16 bytes, an even one for NV (pixel pairs);
//  packed formats 4-byte aligned; NV 4:2:0 layers start at an even source line (the driver checks these);
//  width + offset <= 2^LB_AW * 4 pixels.
//
//Size, 2026-12-21 (same pixels out; 8 layers were 5.8k LUT, 6.7k FF):
//  - layer registers in distributed RAM: the shadow set as written, the active set as its readers need it; a commit
//    copies layer by layer (11 clocks each, register accesses wait meanwhile), so the commit window closes a line
//    earlier than before
//  - line buffers always hold A, B, G, R (the fetcher unpacks; RGB565 / BGR565 beats are two words like packed YUV)
//  - pixel side: window flags (start / end compare, the lines worked out one layer per clock), alpha product in a DSP
//  - YUV sums in the DSPs (one multiply-add per pixel and colour)
//
//Registers (byte offsets). Layer registers are shadow registers: CTRL.COMMIT copies all of them to the active set at
//the next vertical blanking (immediately while ENABLE = 0); STATUS.COMMIT_DONE + IRQ then report it.
//  0x000 ID        RO 0x504C4301
//  0x004 CTRL      [0] ENABLE (timing generator + output), [1] VBLANK_IRQ_EN, [2] COMMIT (write 1; reads 1 until
//                  latched), [3] DONE_IRQ_EN
//  0x008 STATUS    [0] VBLANK, [1] COMMIT_DONE, [2] UNDERRUN, [3] AXI_ERROR (all write 1 to clear),
//                  [8] COMMIT pending RO, [9] fetch busy RO
//  0x00C FRAMES    RO vertical blanking count       0x010 UNDERRUNS RO underrun count
//  0x014 CONFIG    RO [3:0] NL, [7:4] NYUV (layers 0 .. NYUV-1 take YUV formats; 0 before 2026-12-19),
//                  [31:16] line buffer pixels (32 bpp)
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
//                  YUV layers: FORMAT = {[16], [3:1]}: 6 NV12, 7 NV21, 8 NV16, 9 NV61, 10 YUYV, 11 YVYU, 12 UYVY,
//                  13 VYUY (14, 15 and YUV on a layer >= NYUV: layer off); [7:6] CSC ([6] BT.709, [7] full range)
//    +0x04 POS     [12:0] X  [28:16] Y   (screen position of the top left pixel)
//    +0x08 SIZE    [12:0] W  [28:16] H
//    +0x0C STRIDE  bytes (both planes)
//    +0x10/0x14    address of the top left pixel lo/hi (NV: of plane 0, Y)
//    +0x18/0x1C    NV: address of plane 1 (chroma) at the top left pixel lo/hi (layers < NYUV)
//
//Claude 2026-12-13

module pl_compositor #
(
    parameter ADDR_W = 49,
    parameter NL     = 4,           //layers, 1..8
    parameter NYUV   = NL,          //layers 0 .. NYUV-1 take YUV formats (one shared converter: costs a plane 1 address each)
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
    localparam [3:0] NYUV4 = NYUV;

    //YUV formats (FORMAT = {CTRL[16], CTRL[3:1]}) and what the fetcher does with a beat (descriptor kind)
    localparam [1:0] K_RGB = 2'd0,  //R beat to the line buffer as it is
                     K_CH  = 2'd1,  //NV plane 1 (chroma) beat to the chroma row buffer
                     K_NVY = 2'd2,  //NV plane 0 (Y) beat: 16 pixels converted with the chroma buffer, 4 line buffer words
                     K_PK  = 2'd3;  //packed 4:2:2 beat: 8 pixels converted, 2 line buffer words
    function automatic [3:0] fmt_of(input [16:0] c);
        fmt_of = {c[16], c[3:1]};
    endfunction
    function automatic fmt_nv(input [3:0] f);       //NV12 NV21 NV16 NV61
        fmt_nv = (f >= 4'd6 && f <= 4'd9);
    endfunction
    function automatic fmt_pk(input [3:0] f);       //YUYV YVYU UYVY VYUY
        fmt_pk = (f >= 4'd10 && f <= 4'd13);
    endfunction

    //================================================================ aclk: registers
    reg        en, virq_en, dirq_en, commit_pend, latch_req;
    reg        st_vbl, st_done, st_unr, st_err;
    reg [31:0] frame_cnt, unr_cnt;
    reg [12:0] t_hact, t_htot, t_hsb, t_hse, t_vact, t_vtot, t_vsb, t_vse;
    reg        t_hneg, t_vneg, t_lsb;
    reg [2:0]  t_perm;
    reg [23:0] t_bg;

    // Off 2026-12-21 (size: the layer registers in distributed RAM, below):
    //// Off 2026-12-19 (CTRL[16] = FORMAT bit 3 for the YUV formats): reg [15:0] sh_ctrl, act_ctrl
    ////reg [15:0]       sh_ctrl   [0:NL-1];
    //reg [16:0]       sh_ctrl   [0:NL-1];
    //reg [12:0]       sh_x      [0:NL-1];
    //reg [12:0]       sh_y      [0:NL-1];
    //reg [12:0]       sh_w      [0:NL-1];
    //reg [12:0]       sh_h      [0:NL-1];
    //reg [19:0]       sh_stride [0:NL-1];
    //reg [63:0]       sh_addr   [0:NL-1];
    //reg [63:0]       sh_addr1  [0:NL-1];    //NV plane 1, written for layers < NYUV only (the rest stay 0)
    //
    ////reg [15:0]       act_ctrl   [0:NL-1];
    //reg [16:0]       act_ctrl   [0:NL-1];
    //reg [12:0]       act_x      [0:NL-1];
    //reg [12:0]       act_y      [0:NL-1];
    //reg [12:0]       act_w      [0:NL-1];
    //reg [12:0]       act_h      [0:NL-1];
    //reg [19:0]       act_stride [0:NL-1];
    //reg [ADDR_W-1:0] act_addr   [0:NL-1];
    //reg [ADDR_W-1:0] act_addr1  [0:NL-1];
    //Layer registers, 2026-12-21: the shadow set is a 64 x 32 distributed RAM at {layer, register}, written and read
    //back by AXI-Lite. A commit copies it layer by layer (cp_*) into the active set, which holds what its readers
    //need, already worked out:
    //  act_en   layer on: ENABLE, width > 0, a format this layer takes (flip-flops: reset, sampled by the pixel side)
    //  actf_p   [layer], fetcher: STRIDE, top line, bottom line (exclusive), row bytes, FORMAT, CSC
    //  actf_a   [{plane, layer}], fetcher: address of the top left pixel
    //  actp     [layer], pixel side (read with pclk, one layer per clock): x, x end, y, y end (exclusive), start
    //           pixel in the first line buffer word, BLEND, ALPHA
    localparam FP_W = 20 + 13 + 14 + 16 + 4 + 2;
    localparam PP_W = 13 + 14 + 13 + 14 + 4 + 2 + 8;
    (* ram_style = "distributed" *) reg [31:0]       sh_ram [0:63];
    (* ram_style = "distributed" *) reg [FP_W-1:0]   actf_p [0:7];
    (* ram_style = "distributed" *) reg [ADDR_W-1:0] actf_a [0:15];
    (* ram_style = "distributed" *) reg [PP_W-1:0]   actp   [0:7];
    reg  [NL-1:0] act_en;
    integer ri;
    initial begin
        for (ri = 0; ri < 64; ri = ri + 1) sh_ram[ri] = 32'd0;
        for (ri = 0; ri < 8;  ri = ri + 1) begin actf_p[ri] = {FP_W{1'b0}}; actp[ri] = {PP_W{1'b0}}; end
        for (ri = 0; ri < 16; ri = ri + 1) actf_a[ri] = {ADDR_W{1'b0}};
    end

    wire vbl_p, unr_p, fetch_idle, err_p;
    wire wr_idle;                   //2026-12-19: no beat left between R and the line buffers
    //A commit is latched only while the pixel side is in the vertical blanking, clear of the line where it copies the
    //active set (latch_win, below): a fetcher still busy at the vertical blanking (underrun) delays the latch, and
    //without the window it could land in the active video (fetcher and pixel side on different layer sets for a
    //frame) or on the pixel side's copy. A latch that misses the window waits for the next frame's.
    wire latch_win;
    wire latch_now = ((latch_req && latch_win) || (commit_pend && !en)) && fetch_idle;

    //commit copy (2026-12-21): cp_l layer, cp_s step (0..7 shadow registers read, 8 sums, 9..10 active set written);
    //in_*: the shadow set's reset values written after a reset
    reg         cp_busy, in_busy;
    reg  [2:0]  cp_l;
    reg  [3:0]  cp_s;
    reg  [5:0]  in_idx;
    wire        cp_go     = latch_now && !cp_busy;
    wire        reg_stall = cp_busy | in_busy;
    reg  [16:0] g_ctrl;             //the layer being copied
    reg  [12:0] g_x, g_y, g_w, g_h;
    reg  [13:0] g_xe, g_ye;
    reg  [19:0] g_stride;
    reg  [63:0] g_addr, g_addr1;

    reg         bvalid_r, rvalid_r;
    reg  [31:0] rdata_r;
    // Off 2026-12-21 (register accesses wait for a commit copy and the reset values):
    //wire        wr_fire = s_axi_awvalid & s_axi_wvalid & ~bvalid_r;
    //wire        rd_fire = s_axi_arvalid & ~rvalid_r;
    wire        wr_fire = s_axi_awvalid & s_axi_wvalid & ~bvalid_r & ~reg_stall;
    wire        rd_fire = s_axi_arvalid & ~rvalid_r & ~reg_stall;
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

    // Off 2026-12-21 (size: the shadow set in RAM, a commit copied layer by layer):
    //integer i;
    //always @(posedge aclk) begin
        //if (!aresetn) begin
            //bvalid_r <= 1'b0;
            //en <= 1'b0; virq_en <= 1'b0; dirq_en <= 1'b0; commit_pend <= 1'b0; latch_req <= 1'b0;
            //st_vbl <= 1'b0; st_done <= 1'b0; st_unr <= 1'b0; st_err <= 1'b0;
            //frame_cnt <= 32'd0; unr_cnt <= 32'd0;
            //t_hact <= 13'd1280; t_htot <= 13'd1650; t_hsb <= 13'd1390; t_hse <= 13'd1430;
            //t_vact <= 13'd720;  t_vtot <= 13'd750;  t_vsb <= 13'd725;  t_vse <= 13'd730;
            //t_hneg <= 1'b0; t_vneg <= 1'b0; t_lsb <= 1'b0; t_perm <= 3'd0; t_bg <= 24'd0;
            //for (i = 0; i < NL; i = i + 1) begin
                //sh_ctrl[i] <= 17'h0FF00; sh_x[i] <= 13'd0; sh_y[i] <= 13'd0; sh_w[i] <= 13'd0; sh_h[i] <= 13'd0;
                //sh_stride[i] <= 20'd0; sh_addr[i] <= 64'd0; sh_addr1[i] <= 64'd0;
                //act_ctrl[i] <= 17'h0FF00; act_x[i] <= 13'd0; act_y[i] <= 13'd0; act_w[i] <= 13'd0; act_h[i] <= 13'd0;
                //act_stride[i] <= 20'd0; act_addr[i] <= {ADDR_W{1'b0}}; act_addr1[i] <= {ADDR_W{1'b0}};
            //end
        //end else begin
            ////status events
            //if (vbl_p) begin
                //st_vbl    <= 1'b1;
                //frame_cnt <= frame_cnt + 32'd1;
                //if (commit_pend) latch_req <= 1'b1;
            //end
            //if (unr_p) begin st_unr <= 1'b1; unr_cnt <= unr_cnt + 32'd1; end
            //if (err_p) st_err <= 1'b1;
            ////commit: shadow -> active at vertical blanking once the fetcher is idle (at once while disabled)
            //if (latch_now) begin
                //for (i = 0; i < NL; i = i + 1) begin
                    //act_ctrl[i] <= sh_ctrl[i]; act_x[i] <= sh_x[i]; act_y[i] <= sh_y[i];
                    //act_w[i] <= sh_w[i]; act_h[i] <= sh_h[i]; act_stride[i] <= sh_stride[i];
                    //act_addr[i] <= sh_addr[i][ADDR_W-1:0];
                    //act_addr1[i] <= sh_addr1[i][ADDR_W-1:0];
                //end
                //commit_pend <= 1'b0;
                //latch_req   <= 1'b0;
                //st_done     <= 1'b1;
            //end
            ////register writes (after the events: a COMMIT written in the cycle of a latch stays pending)
            //if (s_axi_bready) bvalid_r <= 1'b0;
            //if (wr_fire) begin
                //bvalid_r <= 1'b1;
                //if (s_axi_awaddr[15:9] != 7'd0) begin
                    ////past the register block: no aliases
                //end else if (!s_axi_awaddr[8]) begin
                    //case (s_axi_awaddr[7:2])
                        //6'h01: begin
                            //en      <= s_axi_wdata[0];
                            //virq_en <= s_axi_wdata[1];
                            //if (s_axi_wdata[2]) commit_pend <= 1'b1;
                            //dirq_en <= s_axi_wdata[3];
                        //end
                        //6'h02: begin
                            //if (s_axi_wdata[0]) st_vbl  <= 1'b0;
                            //if (s_axi_wdata[1]) st_done <= 1'b0;
                            //if (s_axi_wdata[2]) st_unr  <= 1'b0;
                            //if (s_axi_wdata[3]) st_err  <= 1'b0;
                        //end
                        //6'h08: begin t_hact <= s_axi_wdata[12:0]; t_htot <= s_axi_wdata[28:16]; end
                        //6'h09: begin t_hsb  <= s_axi_wdata[12:0]; t_hse  <= s_axi_wdata[28:16]; end
                        //6'h0A: begin t_vact <= s_axi_wdata[12:0]; t_vtot <= s_axi_wdata[28:16]; end
                        //6'h0B: begin t_vsb  <= s_axi_wdata[12:0]; t_vse  <= s_axi_wdata[28:16]; end
                        //6'h0C: begin t_hneg <= s_axi_wdata[0]; t_vneg <= s_axi_wdata[1];
                                     //t_perm <= s_axi_wdata[6:4]; t_lsb <= s_axi_wdata[8]; end
                        //6'h0D: t_bg <= s_axi_wdata[23:0];
                        //default: ;
                    //endcase
                //end else if (wl < NL) begin
                    //case (s_axi_awaddr[4:2])
                        ////3'd0: sh_ctrl[wl]   <= s_axi_wdata[15:0];     // Off 2026-12-19: [16] FORMAT bit 3
                        //3'd0: sh_ctrl[wl]   <= s_axi_wdata[16:0];
                        //3'd1: begin sh_x[wl] <= s_axi_wdata[12:0]; sh_y[wl] <= s_axi_wdata[28:16]; end
                        //3'd2: begin sh_w[wl] <= s_axi_wdata[12:0]; sh_h[wl] <= s_axi_wdata[28:16]; end
                        //3'd3: sh_stride[wl] <= s_axi_wdata[19:0];
                        //3'd4: sh_addr[wl][31:0]  <= s_axi_wdata;
                        //3'd5: sh_addr[wl][63:32] <= s_axi_wdata;
                        //3'd6: if (wl < NYUV) sh_addr1[wl][31:0]  <= s_axi_wdata;
                        //3'd7: if (wl < NYUV) sh_addr1[wl][63:32] <= s_axi_wdata;
                        //default: ;
                    //endcase
                //end
            //end
            ////status bits: an event in the cycle of its write-1-to-clear is kept (a lost COMMIT_DONE would leave a
            ////page flip waiting)
            //if (vbl_p)     st_vbl  <= 1'b1;
            //if (unr_p)     st_unr  <= 1'b1;
            //if (err_p)     st_err  <= 1'b1;
            //if (latch_now) st_done <= 1'b1;
        //end
    //end
    //shadow set: AXI-Lite writes (bits a register does not have read 0; plane 1 addresses only on the YUV layers) and
    //the reset values after a reset; one read port, the commit copy's while it runs
    function automatic [31:0] sh_mask(input [2:0] r, input [31:0] d);
        case (r)
            3'd0:       sh_mask = {15'd0, d[16:0]};
            3'd1, 3'd2: sh_mask = {3'd0, d[28:16], 3'd0, d[12:0]};
            3'd3:       sh_mask = {12'd0, d[19:0]};
            default:    sh_mask = d;
        endcase
    endfunction
    wire        lay_wr = wr_fire && s_axi_awaddr[15:9] == 7'd0 && s_axi_awaddr[8] && wl < NL &&
                         (s_axi_awaddr[4:2] < 3'd6 || wl < NYUV);
    wire        sh_we  = in_busy | lay_wr;
    wire [5:0]  sh_wa  = in_busy ? in_idx : {wl, s_axi_awaddr[4:2]};
    wire [31:0] sh_wd  = in_busy ? ((in_idx[2:0] == 3'd0) ? 32'h0000FF00 : 32'd0)
                                 : sh_mask(s_axi_awaddr[4:2], s_axi_wdata);
    wire [5:0]  sh_ra  = cp_busy ? {cp_l, cp_s[2:0]} : s_axi_araddr[7:2];
    wire [31:0] sh_q   = sh_ram[sh_ra];
    always @(posedge aclk)
        if (sh_we) sh_ram[sh_wa] <= sh_wd;

    //the layer being copied, as the active set holds it
    wire [3:0]  g_fmt   = fmt_of(g_ctrl);
    wire        g_nv    = fmt_nv(g_fmt);
    wire        g_pk    = fmt_pk(g_fmt);
    wire        g_16    = (g_fmt == 4'd4 || g_fmt == 4'd5 || g_pk);
    wire        g_ok    = (g_fmt <= 4'd5) || ((g_nv || g_pk) && cp_l < NYUV);
    wire        g_en    = g_ctrl[0] && g_w != 13'd0 && g_ok;
    wire [15:0] g_bytes = g_nv ? {3'd0, g_w} : g_16 ? {2'd0, g_w, 1'b0} : {1'd0, g_w, 2'b00};
    wire [3:0]  g_o     = g_nv ? g_addr[3:0] : g_16 ? {1'b0, g_addr[3:1]} : {2'b00, g_addr[3:2]};
    always @(posedge aclk) begin
        if (cp_busy && cp_s == 4'd9) begin
            actf_p[cp_l] <= {g_stride, g_y, g_ye, g_bytes, g_fmt, g_ctrl[7:6]};
            actp[cp_l]   <= {g_x, g_xe, g_y, g_ye, g_o, g_ctrl[5:4], g_ctrl[15:8]};
        end
        if (cp_busy && (cp_s == 4'd9 || cp_s == 4'd10))
            actf_a[{cp_s[1], cp_l}] <= cp_s[1] ? g_addr1[ADDR_W-1:0] : g_addr[ADDR_W-1:0];
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            bvalid_r <= 1'b0;
            en <= 1'b0; virq_en <= 1'b0; dirq_en <= 1'b0; commit_pend <= 1'b0; latch_req <= 1'b0;
            st_vbl <= 1'b0; st_done <= 1'b0; st_unr <= 1'b0; st_err <= 1'b0;
            frame_cnt <= 32'd0; unr_cnt <= 32'd0;
            t_hact <= 13'd1280; t_htot <= 13'd1650; t_hsb <= 13'd1390; t_hse <= 13'd1430;
            t_vact <= 13'd720;  t_vtot <= 13'd750;  t_vsb <= 13'd725;  t_vse <= 13'd730;
            t_hneg <= 1'b0; t_vneg <= 1'b0; t_lsb <= 1'b0; t_perm <= 3'd0; t_bg <= 24'd0;
            cp_busy <= 1'b0; cp_l <= 3'd0; cp_s <= 4'd0; in_busy <= 1'b1; in_idx <= 6'd0;
            act_en <= {NL{1'b0}};
        end else begin
            //status events
            if (vbl_p) begin
                st_vbl    <= 1'b1;
                frame_cnt <= frame_cnt + 32'd1;
                if (commit_pend) latch_req <= 1'b1;
            end
            if (unr_p) begin st_unr <= 1'b1; unr_cnt <= unr_cnt + 32'd1; end
            if (err_p) st_err <= 1'b1;
            //shadow reset values (register accesses wait)
            if (in_busy) begin
                in_idx <= in_idx + 6'd1;
                if (in_idx == 6'd63) in_busy <= 1'b0;
            end
            //commit: shadow -> active at vertical blanking once the fetcher is idle (at once while disabled)
            if (cp_go) begin
                cp_busy <= 1'b1;
                cp_l    <= 3'd0;
                cp_s    <= 4'd0;
            end else if (cp_busy) begin
                cp_s <= cp_s + 4'd1;
                case (cp_s)
                    4'd0: g_ctrl <= sh_q[16:0];
                    4'd1: begin g_x <= sh_q[12:0]; g_y <= sh_q[28:16]; end
                    4'd2: begin g_w <= sh_q[12:0]; g_h <= sh_q[28:16]; end
                    4'd3: g_stride <= sh_q[19:0];
                    4'd4: g_addr[31:0]   <= sh_q;
                    4'd5: g_addr[63:32]  <= sh_q;
                    4'd6: g_addr1[31:0]  <= sh_q;
                    4'd7: g_addr1[63:32] <= sh_q;
                    4'd8: begin g_xe <= {1'b0, g_x} + {1'b0, g_w}; g_ye <= {1'b0, g_y} + {1'b0, g_h}; end
                    4'd9: act_en[cp_l] <= g_en;
                    default: begin
                        cp_s <= 4'd0;
                        if (cp_l == NL - 1) begin
                            cp_busy     <= 1'b0;
                            commit_pend <= 1'b0;
                            latch_req   <= 1'b0;
                            st_done     <= 1'b1;
                        end else begin
                            cp_l <= cp_l + 3'd1;
                        end
                    end
                endcase
            end
            //register writes (none while a commit is copied: it takes the shadow set as a whole)
            if (s_axi_bready) bvalid_r <= 1'b0;
            if (wr_fire) begin
                bvalid_r <= 1'b1;
                if (s_axi_awaddr[15:9] == 7'd0 && !s_axi_awaddr[8]) begin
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
                end
            end
            //status bits: an event in the cycle of its write-1-to-clear is kept (a lost COMMIT_DONE would leave a
            //page flip waiting)
            if (vbl_p) st_vbl <= 1'b1;
            if (unr_p) st_unr <= 1'b1;
            if (err_p) st_err <= 1'b1;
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
                        //6'h05: rdata_r <= {(16'd4 << LB_AW), 12'd0, NL4};      // Off 2026-12-19: + NYUV
                        6'h05: rdata_r <= {(16'd4 << LB_AW), 8'd0, NYUV4, NL4};
                        6'h08: rdata_r <= {3'd0, t_htot, 3'd0, t_hact};
                        6'h09: rdata_r <= {3'd0, t_hse, 3'd0, t_hsb};
                        6'h0A: rdata_r <= {3'd0, t_vtot, 3'd0, t_vact};
                        6'h0B: rdata_r <= {3'd0, t_vse, 3'd0, t_vsb};
                        6'h0C: rdata_r <= {23'd0, t_lsb, 1'b0, t_perm, 2'd0, t_vneg, t_hneg};
                        6'h0D: rdata_r <= {8'd0, t_bg};
                        default: ;
                    endcase
                // Off 2026-12-21 (the layer registers are read from the shadow RAM):
                //end else if (rl < NL) begin
                    //case (s_axi_araddr[4:2])
                        ////3'd0: rdata_r <= {16'd0, sh_ctrl[rl]};        // Off 2026-12-19: 17 bits
                        //3'd0: rdata_r <= {15'd0, sh_ctrl[rl]};
                        //3'd1: rdata_r <= {3'd0, sh_y[rl], 3'd0, sh_x[rl]};
                        //3'd2: rdata_r <= {3'd0, sh_h[rl], 3'd0, sh_w[rl]};
                        //3'd3: rdata_r <= {12'd0, sh_stride[rl]};
                        //3'd4: rdata_r <= sh_addr[rl][31:0];
                        //3'd5: rdata_r <= sh_addr[rl][63:32];
                        //3'd6: rdata_r <= sh_addr1[rl][31:0];
                        //3'd7: rdata_r <= sh_addr1[rl][63:32];
                        //default: ;
                    //endcase
                //end
                end else if (rl < NL) begin
                    rdata_r <= sh_q;                //the shadow RAM at {layer, register}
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
    reg [1:0]        c_kind;        //2026-12-19: beat kind of the layer's (plane 0) row: K_RGB, K_NVY, K_PK
    reg              c_420;         //NV 4:2:0: chroma row = line / 2
    reg [15:0]       c_bytes;       //bytes of a row (both planes for NV)
    reg              f_pl;          //fetching plane 1 (NV chroma) of the layer; plane 0 follows
    reg [12:0]       f_lrow;        //plane 0 row while plane 1 is fetched
    reg [8:0]        f_len_r;       //2026-12-19: f_len registered (burst length), f_len_ok: valid
    reg              f_len_ok;
    reg [3:0]        c_fmt;         //2026-12-21: the layer's FORMAT and CSC, with every burst to the beat converter
    reg [1:0]        c_csc;
    reg              req_hold;      //2026-12-21: a line request that arrived while a commit was copied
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
    reg [LB_AW-1:0] dq_word  [0:DQ-1];  //line buffer word (K_RGB), chroma buffer word (K_CH), source beat (K_NVY, K_PK)
    reg [1:0]       dq_kind  [0:DQ-1];
    reg [3:0]       dq_fmt   [0:DQ-1];  //2026-12-21: FORMAT and CSC of the burst's layer
    reg [1:0]       dq_csc   [0:DQ-1];
    reg [3:0]       dq_wp, dq_rp;
    reg [4:0]       dq_cnt;
    reg [LB_AW-1:0] r_beat;

    // Off 2026-12-19 (row bytes and beat kind per format, registered in F_CHK as c_bytes / c_kind):
    //wire [2:0]  li_fmt   = act_ctrl[li[2:0]][3:1];
    //wire        li_16    = li_fmt[2];   //4, 5 = 16 bpp
    //wire [15:0] li_bytes = li_16 ? {2'd0, act_w[li[2:0]], 1'b0} : {1'd0, act_w[li[2:0]], 2'b00};
    // Off 2026-12-21 (the layer's values from the active set RAM (actf_p), worked out by the commit copy):
    //wire [3:0]  li_fmt   = fmt_of(act_ctrl[li[2:0]]);
    //wire        li_nv    = fmt_nv(li_fmt);
    //wire        li_pk    = fmt_pk(li_fmt);
    //wire        li_fok   = (li_fmt <= 4'd5) || ((li_nv || li_pk) && li < NYUV);
    //wire        li_16    = (li_fmt == 4'd4 || li_fmt == 4'd5 || li_pk);
    //wire [15:0] li_bytes = li_nv ? {3'd0, act_w[li[2:0]]} :
                           //li_16 ? {2'd0, act_w[li[2:0]], 1'b0} : {1'd0, act_w[li[2:0]], 2'b00};
    wire [FP_W-1:0] li_p      = actf_p[li[2:0]];
    wire [1:0]      li_csc    = li_p[1:0];
    wire [3:0]      li_fmt    = li_p[5:2];
    wire [15:0]     li_bytes  = li_p[21:6];
    wire [13:0]     li_ye     = li_p[35:22];
    wire [12:0]     li_y      = li_p[48:36];
    wire [19:0]     li_stride = li_p[68:49];
    wire            li_nv     = fmt_nv(li_fmt);
    wire            li_pk     = fmt_pk(li_fmt);
    wire            li_565    = (li_fmt == 4'd4 || li_fmt == 4'd5);
    wire [12:0] f_4k     = 13'd4096 - {1'b0, f_addr[11:0]};
    wire [8:0]  f_4k_b   = f_4k[12:4];                      //beats to the 4 KB boundary, 1..256
    wire [8:0]  f_len_a  = (f_beats > 16) ? 9'd16 : {4'd0, f_beats[4:0]};
    wire [8:0]  f_len    = (f_len_a > f_4k_b) ? f_4k_b : f_len_a;
    wire        dq_full  = (dq_cnt >= DQ - 1);

    assign fetch_idle = (fst == F_IDLE);

    always @(posedge aclk) begin
        if (!aresetn) begin
            fst <= F_IDLE; li <= 0; ar_v <= 1'b0; ack_tog <= 1'b0; f_pl <= 1'b0;
            dq_wp <= 4'd0; f_line <= 13'd0; f_bank <= 1'b0;
            req_hold <= 1'b0;
        end else begin
            //2026-12-19: burst length registered; not valid the clock after f_addr / f_beats change (set to 0 below)
            f_len_r  <= f_len;
            f_len_ok <= 1'b1;
            if (req_p) req_hold <= 1'b1;
            case (fst)
                // Off 2026-12-21 (a request waits for a commit copy):
                //F_IDLE: if (req_p) begin
                F_IDLE: if ((req_p || req_hold) && !cp_busy && !cp_go) begin
                    req_hold <= 1'b0;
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
                    //c_en     <= act_ctrl[li[2:0]][0] && act_w[li[2:0]] != 13'd0;   // Off 2026-12-19: + format check
                    // Off 2026-12-21 (from the active set RAM; FORMAT and CSC go with the bursts):
                    //c_en     <= act_ctrl[li[2:0]][0] && act_w[li[2:0]] != 13'd0 && li_fok;
                    //c_y      <= act_y[li[2:0]];
                    //c_ye     <= {1'b0, act_y[li[2:0]]} + {1'b0, act_h[li[2:0]]};
                    //c_stride <= act_stride[li[2:0]];
                    //c_kind   <= li_nv ? K_NVY : li_pk ? K_PK : K_RGB;
                    //c_420    <= (li_fmt == 4'd6 || li_fmt == 4'd7);
                    //c_bytes  <= li_bytes;
                    c_en     <= act_en[li[2:0]];
                    c_y      <= li_y;
                    c_ye     <= li_ye;
                    c_stride <= li_stride;
                    c_kind   <= li_nv ? K_NVY : (li_pk || li_565) ? K_PK : K_RGB;   //16-bit RGB: 2 words per beat
                    c_420    <= (li_fmt == 4'd6 || li_fmt == 4'd7);
                    c_bytes  <= li_bytes;
                    c_fmt    <= li_fmt;
                    c_csc    <= li_csc;
                    fst      <= F_SEL;
                end
                F_SEL: if (c_en && f_line >= c_y && {1'b0, f_line} < c_ye) begin : sel_blk
                    reg [12:0] r;
                    r = f_line - c_y;
                    //f_row    <= f_line - c_y;     // Off 2026-12-19: NV layers fetch the chroma row first
                    f_row    <= (c_kind == K_NVY && c_420) ? {1'b0, r[12:1]} : r;
                    f_lrow   <= r;
                    f_pl     <= (c_kind == K_NVY);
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
                    // Off 2026-12-19: plane 1 for the NV chroma pass; row bytes registered (c_bytes)
                    //a       = act_addr[li[2:0]] + f_off;
                    //nb      = {13'd0, a[3:0]} + {1'b0, li_bytes} + 17'd15;
                    // Off 2026-12-21 (address from the active set RAM):
                    //a       = (f_pl ? act_addr1[li[2:0]] : act_addr[li[2:0]]) + f_off;
                    a       = actf_a[{f_pl, li[2:0]}] + f_off;
                    nb      = {13'd0, a[3:0]} + {1'b0, c_bytes} + 17'd15;
                    f_addr  <= {a[ADDR_W-1:4], 4'd0};
                    f_beats <= nb[LB_AW+4:4];
                    f_word  <= {LB_AW{1'b0}};
                    f_len_ok <= 1'b0;
                    fst     <= F_BURST;
                end
                F_BURST: begin
                    if (ar_v) begin
                        if (m_axi_arready) ar_v <= 1'b0;
                    end else if (f_beats == 0 && f_pl) begin
                        //NV: chroma row done, now the Y row (its beats convert with the chroma row buffer)
                        f_pl  <= 1'b0;
                        f_row <= f_lrow;
                        fst   <= F_MUL;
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
                        dq_kind[dq_wp]  <= f_pl ? K_CH : c_kind;
                        dq_fmt[dq_wp]   <= c_fmt;
                        dq_csc[dq_wp]   <= c_csc;
                        dq_wp   <= dq_wp + 4'd1;
                        f_addr  <= f_addr + {f_len_r, 4'd0};
                        f_word  <= f_word + f_len_r;
                        f_beats <= f_beats - f_len_r;
                        f_len_ok <= 1'b0;
                    end
                end
                //F_WAIT: if (dq_cnt == 0 && !ar_v) begin     // Off 2026-12-19: + the beat pipeline written out
                F_WAIT: if (dq_cnt == 0 && !ar_v && wr_idle) begin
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
    // Off 2026-12-19 (YUV beats take 2 or 4 clocks in the converter: R is held while its FIFO fills)
    //assign m_axi_rready  = 1'b1;        //line buffers always accept

    // Off 2026-12-19: R beats straight to the line buffer writes; now R -> beat FIFO -> converter / pass -> writes
    ////R beats -> line buffer writes (registered once for the fan-out to the layer RAMs)
    //wire dq_push = ar_v & m_axi_arready;            //descriptor counted when its AR is accepted
    //wire r_fire  = m_axi_rvalid;
    //reg              lw_we;
    //reg [LW-1:0]     lw_layer;
    //reg [LB_AW:0]    lw_addr;
    //reg [127:0]      lw_data;
    //assign err_p = r_fire & (m_axi_rresp != 2'b00);
    //
    //always @(posedge aclk) begin
    //    if (!aresetn) begin
    //        dq_rp <= 4'd0; dq_cnt <= 5'd0; r_beat <= {LB_AW{1'b0}}; lw_we <= 1'b0;
    //    end else begin
    //        lw_we <= r_fire;
    //        if (r_fire) begin
    //            lw_layer <= dq_layer[dq_rp];
    //            lw_addr  <= {dq_bank[dq_rp], dq_word[dq_rp] + r_beat};
    //            lw_data  <= m_axi_rdata;
    //            if (m_axi_rlast) begin
    //                r_beat <= {LB_AW{1'b0}};
    //                dq_rp  <= dq_rp + 4'd1;
    //            end else begin
    //                r_beat <= r_beat + 1'b1;
    //            end
    //        end
    //        dq_cnt <= dq_cnt + (dq_push ? 5'd1 : 5'd0) - ((r_fire && m_axi_rlast) ? 5'd1 : 5'd0);
    //    end
    //end

    //---------------------------------------------------------------- R beats -> beat FIFO (2026-12-19)
    //R beats with their descriptor (kind, layer, bank, word) into an 8-entry FIFO (distributed RAM); RREADY is a
    //register: low once 7 entries could be taken (one beat may still arrive after it is computed)
    // Off 2026-12-21 (+ FORMAT (4), CSC (2) of the beat's layer):
    //localparam FQ_W = 2 + LW + 1 + LB_AW + 128;
    localparam FQ_W = 4 + 2 + 2 + LW + 1 + LB_AW + 128;
    reg              r_rdy;
    wire dq_push = ar_v & m_axi_arready;            //descriptor counted when its AR is accepted
    wire r_fire  = m_axi_rvalid & r_rdy;
    assign m_axi_rready = r_rdy;
    assign err_p = r_fire & (m_axi_rresp != 2'b00);

    reg  [FQ_W-1:0] fq_mem [0:7];
    reg  [2:0]      fq_wp, fq_rp;
    reg  [3:0]      fq_cnt;
    reg  [2:0]      e_cnt;                          //converter: line buffer words left of the beat it holds
    wire            fq_pop = (fq_cnt != 4'd0) && (e_cnt <= 3'd1);
    wire [FQ_W-1:0] fq     = fq_mem[fq_rp];
    // Off 2026-12-21 (+ FORMAT, CSC):
    //wire [1:0]       fq_kind  = fq[FQ_W-1 -: 2];
    //wire [LW-1:0]    fq_layer = fq[FQ_W-3 -: LW];
    wire [3:0]       fq_fmt   = fq[FQ_W-1 -: 4];
    wire [1:0]       fq_csc   = fq[FQ_W-5 -: 2];
    wire [1:0]       fq_kind  = fq[FQ_W-7 -: 2];
    wire [LW-1:0]    fq_layer = fq[FQ_W-9 -: LW];
    wire             fq_bank  = fq[128 + LB_AW];
    wire [LB_AW-1:0] fq_word  = fq[128 +: LB_AW];
    wire [127:0]     fq_data  = fq[127:0];

    always @(posedge aclk)
        if (r_fire)
            // Off 2026-12-21 (+ FORMAT, CSC):
            //fq_mem[fq_wp] <= {dq_kind[dq_rp], dq_layer[dq_rp], dq_bank[dq_rp], dq_word[dq_rp] + r_beat, m_axi_rdata};
            fq_mem[fq_wp] <= {dq_fmt[dq_rp], dq_csc[dq_rp], dq_kind[dq_rp], dq_layer[dq_rp], dq_bank[dq_rp],
                              dq_word[dq_rp] + r_beat, m_axi_rdata};

    always @(posedge aclk) begin
        if (!aresetn) begin
            dq_rp <= 4'd0; dq_cnt <= 5'd0; r_beat <= {LB_AW{1'b0}};
            fq_wp <= 3'd0; fq_rp <= 3'd0; fq_cnt <= 4'd0; r_rdy <= 1'b0;
        end else begin : rq_blk
            reg [3:0] n;
            if (r_fire) begin
                fq_wp <= fq_wp + 3'd1;
                if (m_axi_rlast) begin
                    r_beat <= {LB_AW{1'b0}};
                    dq_rp  <= dq_rp + 4'd1;
                end else begin
                    r_beat <= r_beat + 1'b1;
                end
            end
            if (fq_pop) fq_rp <= fq_rp + 3'd1;
            n = fq_cnt + (r_fire ? 4'd1 : 4'd0) - (fq_pop ? 4'd1 : 4'd0);
            fq_cnt <= n;
            r_rdy  <= (n <= 4'd6);
            dq_cnt <= dq_cnt + (dq_push ? 5'd1 : 5'd0) - ((r_fire && m_axi_rlast) ? 5'd1 : 5'd0);
        end
    end

    //---------------------------------------------------------------- beat converter (2026-12-19)
    //Pops a beat when it has at most one line buffer word of the previous one left:
    //  K_RGB: 1 word as it is; K_CH: into the chroma row buffer, no word; K_NVY: 4 words, 4 pixels each, with chroma
    //  from the chroma row buffer (same beat index: planes with the same offset in 16 bytes); K_PK: 2 words.
    localparam CS_AW = LB_AW - 2;                   //chroma row buffer: Y beats of the widest NV row
    (* ram_style = "block" *) reg [127:0] cs_ram [0:(1 << CS_AW) - 1];
    reg  [127:0]     cs_q;
    reg  [1:0]       e_kind;
    reg  [1:0]       e_s;                           //word of the beat
    reg  [LW-1:0]    e_layer;
    reg              e_bank;
    reg  [LB_AW-1:0] e_word;
    reg  [127:0]     e_d;
    reg  [3:0]       e_fmt;
    reg  [1:0]       e_csc;

    always @(posedge aclk) begin
        if (fq_pop && fq_kind == K_CH)  cs_ram[fq_word[CS_AW-1:0]] <= fq_data;
        if (fq_pop && fq_kind == K_NVY) cs_q <= cs_ram[fq_word[CS_AW-1:0]];
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            e_cnt <= 3'd0; e_s <= 2'd0;
        end else if (fq_pop) begin
            e_kind  <= fq_kind;
            e_layer <= fq_layer;
            e_bank  <= fq_bank;
            e_word  <= fq_word;
            e_d     <= fq_data;
            // Off 2026-12-21 (with the beat, not from the layer registers):
            //e_fmt   <= fmt_of(act_ctrl[fq_layer[2:0]]);
            //e_csc   <= act_ctrl[fq_layer[2:0]][7:6];
            e_fmt   <= fq_fmt;
            e_csc   <= fq_csc;
            e_s     <= 2'd0;
            e_cnt   <= (fq_kind == K_NVY) ? 3'd4 : (fq_kind == K_PK) ? 3'd2 : (fq_kind == K_RGB) ? 3'd1 : 3'd0;
        end else if (e_cnt != 3'd0) begin
            e_cnt <= e_cnt - 3'd1;
            e_s   <= e_s + 2'd1;
        end
    end

    //c0: one line buffer word: 4 Y, 2 Cb, 2 Cr (pixel pairs) picked by format, its address; or the RGB word
    reg              c0_v, c0_rgb;
    reg  [LW-1:0]    c0_layer;
    reg  [LB_AW:0]   c0_addr;
    reg  [127:0]     c0_d;
    reg  [7:0]       c0_y0, c0_y1, c0_y2, c0_y3, c0_u0, c0_u1, c0_v0, c0_v1;
    reg  [1:0]       c0_csc;
    wire [31:0] e_yw = e_d[{e_s, 5'd0} +: 32];      //NV: Y of the 4 pixels, chroma pairs Cb Cr Cb Cr (NV12)
    wire [31:0] e_cw = cs_q[{e_s, 5'd0} +: 32];
    wire [63:0] e_pw = e_d[{e_s[0], 6'd0} +: 64];   //packed: 4 pixels, e.g. YUYV = Y0 U0 Y1 V0 Y2 U1 Y3 V1

    //2026-12-21 (this was a multiplexer per layer on the pixel side): every line buffer word holds 4 pixels A, B, G, R
    //(R in bits 7:0), A = 255 for the formats without alpha. The 32-bit formats are one word per beat (R and B
    //swapped for ARGB / XRGB), the 16-bit ones two words per beat like the packed YUV formats (h: the word's half).
    function automatic [127:0] unpack_rgb(input [127:0] d, input [63:0] h, input [3:0] f);
        integer j;
        reg [31:0] p;
        reg [15:0] q;
        reg [7:0]  r5, g6, b5;
        begin
            for (j = 0; j < 4; j = j + 1) begin
                p  = d[32*j +: 32];
                q  = h[16*j +: 16];
                r5 = {q[15:11], q[15:13]};
                g6 = {q[10:5], q[10:9]};
                b5 = {q[4:0], q[4:2]};
                if (f[2])       //RGB565 (4), BGR565 (5)
                    unpack_rgb[32*j +: 32] = f[0] ? {8'hFF, r5, g6, b5} : {8'hFF, b5, g6, r5};
                else            //ABGR (0), XBGR (1), ARGB (2), XRGB (3)
                    unpack_rgb[32*j +: 32] = {f[0] ? 8'hFF : p[31:24], f[1] ? p[7:0] : p[23:16], p[15:8],
                                              f[1] ? p[23:16] : p[7:0]};
            end
        end
    endfunction
    always @(posedge aclk) begin
        c0_v     <= (e_cnt != 3'd0);
        // Off 2026-12-21 (16-bit RGB beats are K_PK):
        //c0_rgb   <= (e_kind == K_RGB);
        c0_rgb   <= (e_fmt <= 4'd5);
        c0_layer <= e_layer;
        c0_addr  <= (e_kind == K_NVY) ? {e_bank, e_word[LB_AW-3:0], e_s} :
                    (e_kind == K_PK)  ? {e_bank, e_word[LB_AW-2:0], e_s[0]} : {e_bank, e_word};
        // Off 2026-12-21 (the RGB formats unpacked here):
        //c0_d     <= e_d;
        c0_d     <= unpack_rgb(e_d, e_pw, e_fmt);
        c0_csc   <= e_csc;
        if (e_kind == K_NVY) begin
            {c0_y3, c0_y2, c0_y1, c0_y0} <= e_yw;
            if (e_fmt[0]) begin     //NV21 (7), NV61 (9): Cr first
                c0_v0 <= e_cw[7:0];   c0_u0 <= e_cw[15:8];  c0_v1 <= e_cw[23:16]; c0_u1 <= e_cw[31:24];
            end else begin
                c0_u0 <= e_cw[7:0];   c0_v0 <= e_cw[15:8];  c0_u1 <= e_cw[23:16]; c0_v1 <= e_cw[31:24];
            end
        end else begin
            case (e_fmt)
                4'd10: begin        //YUYV
                    c0_y0 <= e_pw[7:0];   c0_u0 <= e_pw[15:8];  c0_y1 <= e_pw[23:16]; c0_v0 <= e_pw[31:24];
                    c0_y2 <= e_pw[39:32]; c0_u1 <= e_pw[47:40]; c0_y3 <= e_pw[55:48]; c0_v1 <= e_pw[63:56];
                end
                4'd11: begin        //YVYU
                    c0_y0 <= e_pw[7:0];   c0_v0 <= e_pw[15:8];  c0_y1 <= e_pw[23:16]; c0_u0 <= e_pw[31:24];
                    c0_y2 <= e_pw[39:32]; c0_v1 <= e_pw[47:40]; c0_y3 <= e_pw[55:48]; c0_u1 <= e_pw[63:56];
                end
                4'd12: begin        //UYVY
                    c0_u0 <= e_pw[7:0];   c0_y0 <= e_pw[15:8];  c0_v0 <= e_pw[23:16]; c0_y1 <= e_pw[31:24];
                    c0_u1 <= e_pw[39:32]; c0_y2 <= e_pw[47:40]; c0_v1 <= e_pw[55:48]; c0_y3 <= e_pw[63:56];
                end
                default: begin      //VYUY
                    c0_v0 <= e_pw[7:0];   c0_y0 <= e_pw[15:8];  c0_u0 <= e_pw[23:16]; c0_y1 <= e_pw[31:24];
                    c0_v1 <= e_pw[39:32]; c0_y2 <= e_pw[47:40]; c0_u1 <= e_pw[55:48]; c0_y3 <= e_pw[63:56];
                end
            endcase
        end
    end

    //c1: offsets removed, Q12 coefficients for the layer's CSC (BT.601 / BT.709, limited / full range):
    //  R = sat((KY*(Y-YO) + KRV*Cr' + 2048) >> 12), G = (KY*(Y-YO) - KGU*Cb' - KGV*Cr' ...), B = (... + KBU*Cb' ...)
    //  with Cb' = Cb - 128, Cr' = Cr - 128; YO 16 (limited) or 0 (full)
    reg signed [9:0]  c1_y0, c1_y1, c1_y2, c1_y3;
    reg signed [8:0]  c1_u0, c1_u1, c1_v0, c1_v1;
    reg signed [14:0] k_y, k_rv, k_gu, k_gv, k_bu;
    always @(posedge aclk) begin
        c1_y0 <= $signed({2'b00, c0_y0}) - (c0_csc[1] ? 10'sd0 : 10'sd16);
        c1_y1 <= $signed({2'b00, c0_y1}) - (c0_csc[1] ? 10'sd0 : 10'sd16);
        c1_y2 <= $signed({2'b00, c0_y2}) - (c0_csc[1] ? 10'sd0 : 10'sd16);
        c1_y3 <= $signed({2'b00, c0_y3}) - (c0_csc[1] ? 10'sd0 : 10'sd16);
        c1_u0 <= $signed({1'b0, c0_u0}) - 9'sd128;
        c1_u1 <= $signed({1'b0, c0_u1}) - 9'sd128;
        c1_v0 <= $signed({1'b0, c0_v0}) - 9'sd128;
        c1_v1 <= $signed({1'b0, c0_v1}) - 9'sd128;
        // Off 2026-12-21 (green coefficients negative):
        //case (c0_csc)
            //2'd0: begin k_y <= 15'sd4769; k_rv <= 15'sd6537; k_gu <= 15'sd1605; k_gv <= 15'sd3330; k_bu <= 15'sd8263; end
            //2'd1: begin k_y <= 15'sd4769; k_rv <= 15'sd7343; k_gu <= 15'sd873;  k_gv <= 15'sd2183; k_bu <= 15'sd8652; end
            //2'd2: begin k_y <= 15'sd4096; k_rv <= 15'sd5743; k_gu <= 15'sd1410; k_gv <= 15'sd2925; k_bu <= 15'sd7258; end
            //default: begin
                      //k_y <= 15'sd4096; k_rv <= 15'sd6450; k_gu <= 15'sd767;  k_gv <= 15'sd1917; k_bu <= 15'sd7601; end
        //endcase
        case (c0_csc)   //K_GU, K_GV negative since 2026-12-21: the green term is added
            2'd0: begin k_y <= 15'sd4769; k_rv <= 15'sd6537; k_gu <= -15'sd1605; k_gv <= -15'sd3330; k_bu <= 15'sd8263; end
            2'd1: begin k_y <= 15'sd4769; k_rv <= 15'sd7343; k_gu <= -15'sd873;  k_gv <= -15'sd2183; k_bu <= 15'sd8652; end
            2'd2: begin k_y <= 15'sd4096; k_rv <= 15'sd5743; k_gu <= -15'sd1410; k_gv <= -15'sd2925; k_bu <= 15'sd7258; end
            default: begin
                      k_y <= 15'sd4096; k_rv <= 15'sd6450; k_gu <= -15'sd767;  k_gv <= -15'sd1917; k_bu <= 15'sd7601; end
        endcase
    end

    // Off 2026-12-21 (size: the pixel sums in the DSPs):
    ////c2: products (DSP), c3: + rounding / green sum, c4: R G B sums, c5: saturated XBGR8888 word
    //reg signed [24:0] c2_y0, c2_y1, c2_y2, c2_y3, c2_rv0, c2_rv1, c2_gu0, c2_gu1, c2_gv0, c2_gv1, c2_bu0, c2_bu1;
    //reg signed [24:0] c3_y0, c3_y1, c3_y2, c3_y3, c3_r0, c3_r1, c3_g0, c3_g1, c3_b0, c3_b1;
    //reg signed [24:0] c4_r0, c4_g0, c4_b0, c4_r1, c4_g1, c4_b1, c4_r2, c4_g2, c4_b2, c4_r3, c4_g3, c4_b3;
    //reg        [127:0] c5_d;
    //always @(posedge aclk) begin
        //c2_y0  <= c1_y0 * k_y;   c2_y1  <= c1_y1 * k_y;   c2_y2 <= c1_y2 * k_y;   c2_y3 <= c1_y3 * k_y;
        //c2_rv0 <= c1_v0 * k_rv;  c2_rv1 <= c1_v1 * k_rv;
        //c2_gu0 <= c1_u0 * k_gu;  c2_gu1 <= c1_u1 * k_gu;
        //c2_gv0 <= c1_v0 * k_gv;  c2_gv1 <= c1_v1 * k_gv;
        //c2_bu0 <= c1_u0 * k_bu;  c2_bu1 <= c1_u1 * k_bu;
    //
        //c3_y0 <= c2_y0 + 25'sd2048; c3_y1 <= c2_y1 + 25'sd2048; c3_y2 <= c2_y2 + 25'sd2048; c3_y3 <= c2_y3 + 25'sd2048;
        //c3_r0 <= c2_rv0;            c3_r1 <= c2_rv1;
        //c3_g0 <= c2_gu0 + c2_gv0;   c3_g1 <= c2_gu1 + c2_gv1;
        //c3_b0 <= c2_bu0;            c3_b1 <= c2_bu1;
    //
        //c4_r0 <= c3_y0 + c3_r0;  c4_g0 <= c3_y0 - c3_g0;  c4_b0 <= c3_y0 + c3_b0;
        //c4_r1 <= c3_y1 + c3_r0;  c4_g1 <= c3_y1 - c3_g0;  c4_b1 <= c3_y1 + c3_b0;
        //c4_r2 <= c3_y2 + c3_r1;  c4_g2 <= c3_y2 - c3_g1;  c4_b2 <= c3_y2 + c3_b1;
        //c4_r3 <= c3_y3 + c3_r1;  c4_g3 <= c3_y3 - c3_g1;  c4_b3 <= c3_y3 + c3_b1;
    //
    //c2 .. c4, 2026-12-21 (the 12 pixel sums were LUT adders): the chroma terms with the rounding (c2 products, c3
    //sums), then one multiply-add per pixel and colour, K_Y * Y + chroma term (c3 product, c4 sum: a DSP each).
    //c5: saturated XBGR8888 word.
    reg  signed [9:0]  c2_y0, c2_y1, c2_y2, c2_y3;
    reg  signed [14:0] c2_ky;
    reg  signed [24:0] c2_rv0, c2_rv1, c2_gu0, c2_gu1, c2_gv0, c2_gv1, c2_bu0, c2_bu1;
    reg  signed [24:0] c3_r0, c3_r1, c3_g0, c3_g1, c3_b0, c3_b1;
    wire signed [24:0] c4_r0, c4_g0, c4_b0, c4_r1, c4_g1, c4_b1, c4_r2, c4_g2, c4_b2, c4_r3, c4_g3, c4_b3;
    reg         [127:0] c5_d;
    always @(posedge aclk) begin
        c2_y0  <= c1_y0;         c2_y1  <= c1_y1;         c2_y2 <= c1_y2;         c2_y3 <= c1_y3;
        c2_ky  <= k_y;
        c2_rv0 <= c1_v0 * k_rv;  c2_rv1 <= c1_v1 * k_rv;
        c2_gu0 <= c1_u0 * k_gu;  c2_gu1 <= c1_u1 * k_gu;
        c2_gv0 <= c1_v0 * k_gv;  c2_gv1 <= c1_v1 * k_gv;
        c2_bu0 <= c1_u0 * k_bu;  c2_bu1 <= c1_u1 * k_bu;

        c3_r0 <= c2_rv0 + 25'sd2048;            c3_r1 <= c2_rv1 + 25'sd2048;
        c3_g0 <= c2_gu0 + c2_gv0 + 25'sd2048;   c3_g1 <= c2_gu1 + c2_gv1 + 25'sd2048;
        c3_b0 <= c2_bu0 + 25'sd2048;            c3_b1 <= c2_bu1 + 25'sd2048;
    end
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_r0 (.clk(aclk), .a(c2_y0), .b(c2_ky), .c(c3_r0), .p(c4_r0));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_g0 (.clk(aclk), .a(c2_y0), .b(c2_ky), .c(c3_g0), .p(c4_g0));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_b0 (.clk(aclk), .a(c2_y0), .b(c2_ky), .c(c3_b0), .p(c4_b0));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_r1 (.clk(aclk), .a(c2_y1), .b(c2_ky), .c(c3_r0), .p(c4_r1));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_g1 (.clk(aclk), .a(c2_y1), .b(c2_ky), .c(c3_g0), .p(c4_g1));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_b1 (.clk(aclk), .a(c2_y1), .b(c2_ky), .c(c3_b0), .p(c4_b1));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_r2 (.clk(aclk), .a(c2_y2), .b(c2_ky), .c(c3_r1), .p(c4_r2));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_g2 (.clk(aclk), .a(c2_y2), .b(c2_ky), .c(c3_g1), .p(c4_g2));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_b2 (.clk(aclk), .a(c2_y2), .b(c2_ky), .c(c3_b1), .p(c4_b2));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_r3 (.clk(aclk), .a(c2_y3), .b(c2_ky), .c(c3_r1), .p(c4_r3));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_g3 (.clk(aclk), .a(c2_y3), .b(c2_ky), .c(c3_g1), .p(c4_g3));
    plc_mac #(.AW(10), .BW(15), .CW(25), .PW(25)) u_b3 (.clk(aclk), .a(c2_y3), .b(c2_ky), .c(c3_b1), .p(c4_b3));
    always @(posedge aclk) begin
        c5_d <= {8'hFF, sat12(c4_b3), sat12(c4_g3), sat12(c4_r3), 8'hFF, sat12(c4_b2), sat12(c4_g2), sat12(c4_r2),
                 8'hFF, sat12(c4_b1), sat12(c4_g1), sat12(c4_r1), 8'hFF, sat12(c4_b0), sat12(c4_g0), sat12(c4_r0)};
    end

    function automatic [7:0] sat12(input signed [24:0] v);
        sat12 = v[24] ? 8'd0 : (v[23:20] != 4'd0) ? 8'd255 : v[19:12];
    endfunction

    //word metadata and the RGB words (shift registers, SRL) alongside c1..c5
    localparam CL = 5;
    reg              m_v    [1:CL];
    reg              m_rgb  [1:CL];
    reg  [LW-1:0]    m_layer[1:CL];
    reg  [LB_AW:0]   m_addr [1:CL];
    reg  [127:0]     m_d    [1:CL];
    integer k;
    always @(posedge aclk) begin
        m_v[1] <= aresetn & c0_v; m_rgb[1] <= c0_rgb; m_layer[1] <= c0_layer; m_addr[1] <= c0_addr; m_d[1] <= c0_d;
        for (k = 2; k <= CL; k = k + 1) begin
            m_v[k] <= aresetn & m_v[k-1]; m_rgb[k] <= m_rgb[k-1]; m_layer[k] <= m_layer[k-1];
            m_addr[k] <= m_addr[k-1]; m_d[k] <= m_d[k-1];
        end
    end

    //line buffer writes (registered once for the fan-out to the layer RAMs)
    reg              lw_we;
    reg [LW-1:0]     lw_layer;
    reg [LB_AW:0]    lw_addr;
    reg [127:0]      lw_data;
    always @(posedge aclk) begin
        lw_we    <= aresetn & m_v[CL];
        lw_layer <= m_layer[CL];
        lw_addr  <= m_addr[CL];
        lw_data  <= m_rgb[CL] ? m_d[CL] : c5_d;
    end

    //the fetcher acknowledges a line only once all its beats are in the line buffers
    reg c_busy;
    always @(posedge aclk) begin : idle_blk
        reg b;
        integer j;
        b = c0_v | lw_we;
        for (j = 1; j <= CL; j = j + 1) b = b | m_v[j];
        c_busy <= b;
    end
    assign wr_idle = (fq_cnt == 4'd0) && (e_cnt == 3'd0) && !c_busy && !c0_v && !m_v[1];

    //================================================================ pclk: timing generator
    reg [12:0] p_hact, p_htot, p_hsb, p_hse, p_vact, p_vtot, p_vsb, p_vse;
    reg        p_hneg, p_vneg, p_lsb;
    reg [2:0]  p_perm;
    reg [23:0] p_bg;
    reg [12:0] hc, vc;
    reg        run;

    // Off 2026-12-21 (size: window flags and a pixel counter per layer, the set loaded one layer per clock):
    ////layer geometry for the frame being shown (copied from the active set before line 0 is requested)
    //reg [12:0] pg_x   [0:NL-1];
    //reg [12:0] pg_y   [0:NL-1];
    //reg [12:0] pg_w   [0:NL-1];
    //reg [12:0] pg_h   [0:NL-1];
    //reg [15:0] pg_ctrl[0:NL-1];
    ////reg [2:0]  pg_off [0:NL-1];   // Off 2026-12-19: NV layers start up to 15 pixels into the first 16 bytes
    //reg [3:0]  pg_off [0:NL-1];     //pixels before the first one in the first 16-byte word
    //reg [13:0] pg_xe  [0:NL-1];     //x + w, y + h: window ends
    //reg [13:0] pg_ye  [0:NL-1];
    //reg [14:0] pg_xo  [0:NL-1];     //x - start pixel offset (two's complement): line buffer pixel = x0 - pg_xo
    //Layer set for the frame being shown (2026-12-21): loaded from the active set (actp, act_en) one layer per pixel
    //clock in the last blanking line. The same scan runs in every line and works out, for the line after it, which
    //layers cover it (yin_n; yin from the end of the line on).
    reg [12:0]     pg_x  [0:NL-1];
    reg [13:0]     pg_xe [0:NL-1];      //x + w: window end
    reg [3:0]      pg_o  [0:NL-1];      //pixels before the first one in the first line buffer word
    reg [1:0]      pg_bl [0:NL-1];      //BLEND
    reg [7:0]      pg_al [0:NL-1];      //ALPHA
    reg [NL-1:0]   pg_en, yin, yin_n;
    reg [12:0]     nl;                  //the line after this one, nl_act: it is an active line; last_ln: this is
    reg            nl_act, last_ln;     //the last blanking line
    reg            ys_run, ys_v, ys_en; //scan: ys_i entry being read, ys_e / ys_en / ys_l the entry read (ys_v)
    reg [3:0]      ys_i;
    reg [2:0]      ys_l;
    reg [PP_W-1:0] ys_e;
    wire [7:0]     ys_al = ys_e[7:0];
    wire [1:0]     ys_bl = ys_e[9:8];
    wire [3:0]     ys_o  = ys_e[13:10];
    wire [13:0]    ys_ye = ys_e[27:14];
    wire [12:0]    ys_y  = ys_e[40:28];
    wire [13:0]    ys_xe = ys_e[54:41];
    wire [12:0]    ys_x  = ys_e[67:55];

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
            // Off 2026-12-21 (pg_ctrl is gone):
            //for (i = 0; i < NL; i = i + 1) pg_ctrl[i] <= 16'd0;
            pg_en <= {NL{1'b0}}; yin <= {NL{1'b0}}; yin_n <= {NL{1'b0}}; ys_run <= 1'b0; ys_v <= 1'b0;
        end else begin
            if (!p_en) begin
                //timing registers are only taken while stopped
                run <= 1'b0; hc <= 13'd0; vc <= p_vtot - 13'd1;     //start in the last blanking line
                p_hact <= t_hact; p_htot <= t_htot; p_hsb <= t_hsb; p_hse <= t_hse;
                p_vact <= t_vact; p_vtot <= t_vtot; p_vsb <= t_vsb; p_vse <= t_vse;
                p_hneg <= t_hneg; p_vneg <= t_vneg; p_lsb <= t_lsb; p_perm <= t_perm;
                p_bg   <= t_bg;
                // Off 2026-12-21 (pg_ctrl is gone):
                //for (i = 0; i < NL; i = i + 1) pg_ctrl[i] <= 16'd0;
                pg_en <= {NL{1'b0}}; yin <= {NL{1'b0}}; yin_n <= {NL{1'b0}};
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
            // Off 2026-12-21 (the window closes a line earlier: the commit copy takes 11 clocks per layer):
            ////commit window: from the start of the vertical blanking to the end of the active part of its last line
            ////but one, i.e. closed a horizontal blanking (far more than the synchronizer delay) before the copy below
            //win_vbl  <= run && vc >= p_vact;
            //win_end  <= (vc == p_vtot - 13'd1) || (vc == p_vtot - 13'd2 && hc >= p_hact);
            //commit window: from the start of the vertical blanking to the end of its last line but two, i.e. closed
            //a whole line (far more than the commit copy and the synchronizer delay take) before the scan below
            //loads the layer set in the last line
            win_vbl  <= run && vc >= p_vact;
            win_end  <= (vc == p_vtot - 13'd1) || (vc == p_vtot - 13'd2);
            win_p    <= win_vbl & ~win_end;

            //line events at the first pixel clock of each line
            if (run && hc == 13'd0) begin
                if (vc == p_vact) vbl_tog <= ~vbl_tog;
                if (vc == p_vtot - 13'd1) begin
                    //background colour with the layer set: once per frame (and while stopped), not every clock
                    p_bg <= t_bg;
                    // Off 2026-12-19: YUV layers are XBGR8888 in the line buffer (converted by the fetcher), with
                    // their own start pixel offset (NV: Y bytes, packed: 2 bytes per pixel)
                    //for (i = 0; i < NL; i = i + 1) begin
                    //    pg_x[i] <= act_x[i]; pg_y[i] <= act_y[i]; pg_w[i] <= act_w[i]; pg_h[i] <= act_h[i];
                    //    pg_ctrl[i] <= act_ctrl[i];
                    //    pg_off[i]  <= act_ctrl[i][3] ? act_addr[i][3:1] : {1'b0, act_addr[i][3:2]};
                    //    pg_xe[i]   <= {1'b0, act_x[i]} + {1'b0, act_w[i]};
                    //    pg_ye[i]   <= {1'b0, act_y[i]} + {1'b0, act_h[i]};
                    //    pg_xo[i]   <= {2'b00, act_x[i]} - {12'd0, act_ctrl[i][3] ? act_addr[i][3:1]
                    //                                                              : {1'b0, act_addr[i][3:2]}};
                    //end
                    // Off 2026-12-21 (size: the layer set is loaded one layer per clock by the scan below):
                    //for (i = 0; i < NL; i = i + 1) begin : pg_blk
                        //reg [3:0] f, o;
                        //reg       nv, pk, ok;
                        //f  = fmt_of(act_ctrl[i]);
                        //nv = fmt_nv(f);
                        //pk = fmt_pk(f);
                        //ok = (f <= 4'd5) || ((nv || pk) && i < NYUV);
                        //o  = nv ? act_addr[i][3:0] : (pk || f == 4'd4 || f == 4'd5) ? {1'b0, act_addr[i][3:1]}
                                                                                   //: {2'b00, act_addr[i][3:2]};
                        //pg_x[i] <= act_x[i]; pg_y[i] <= act_y[i]; pg_w[i] <= act_w[i]; pg_h[i] <= act_h[i];
                        //pg_ctrl[i] <= (nv || pk) ? {act_ctrl[i][15:4], 3'd1, act_ctrl[i][0] & ok}
                                                 //: {act_ctrl[i][15:1], act_ctrl[i][0] & ok};
                        //pg_off[i]  <= o;
                        //pg_xe[i]   <= {1'b0, act_x[i]} + {1'b0, act_w[i]};
                        //pg_ye[i]   <= {1'b0, act_y[i]} + {1'b0, act_h[i]};
                        //pg_xo[i]   <= {2'b00, act_x[i]} - {11'd0, o};
                    //end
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
            //2026-12-21: layer scan, from the second pixel clock of every line: entry ys_i of the active set is
            //registered (it only changes in the commit window: lines whose scan result is not used), then compared
            nl      <= (vc == p_vtot - 13'd1) ? 13'd0 : vc + 13'd1;
            nl_act  <= (vc == p_vtot - 13'd1) || (vc + 13'd1 < p_vact);
            last_ln <= (vc == p_vtot - 13'd1);
            ys_e    <= actp[ys_i[2:0]];
            ys_en   <= act_en[ys_i[2:0]];
            ys_l    <= ys_i[2:0];
            ys_v    <= ys_run;
            if (!p_en) begin
                ys_run <= 1'b0;
                ys_v   <= 1'b0;
            end else begin
                if (run && hc == 13'd1) begin
                    ys_run <= 1'b1;
                    ys_i   <= 4'd0;
                end else if (ys_run) begin
                    ys_i <= ys_i + 4'd1;
                    if (ys_i == NL - 1) ys_run <= 1'b0;
                end
                if (ys_v) begin
                    yin_n[ys_l] <= (last_ln ? ys_en : pg_en[ys_l]) && nl_act && nl >= ys_y && {1'b0, nl} < ys_ye;
                    if (last_ln) begin
                        pg_en[ys_l] <= ys_en;
                        pg_x[ys_l]  <= ys_x;
                        pg_xe[ys_l] <= ys_xe;
                        pg_o[ys_l]  <= ys_o;
                        pg_bl[ys_l] <= ys_bl;
                        pg_al[ys_l] <= ys_al;
                    end
                end
                if (run && hc == p_htot - 13'd1) yin <= yin_n;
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
    reg bank1;                      //p1: line buffer bank of the line shown
    always @(posedge pclk) bank1 <= y0[0];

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

            // Off 2026-12-21 (size: window flags, pixel counter, one pixel format, alpha product in a DSP):
            //wire [15:0] ctl = pg_ctrl[gi];
            //wire        l16 = ctl[3];
            ////p1: window bounds precomputed per frame (pg_xe/pg_ye end, pg_xo = x - start pixel offset)
            //reg             ins1;
            //reg [LB_AW:0]   ra1;
            //reg [2:0]       lane1;
            //wire [14:0]     px0 = {2'b00, x0} - pg_xo[gi];
            //always @(posedge pclk) begin
                //ins1  <= de0 && ctl[0] && x0 >= pg_x[gi] && {1'b0, x0} < pg_xe[gi] &&
                         //y0 >= pg_y[gi] && {1'b0, y0} < pg_ye[gi];
                //ra1   <= {y0[0], l16 ? px0[LB_AW+2:3] : px0[LB_AW+1:2]};
                //lane1 <= l16 ? px0[2:0] : {1'b0, px0[1:0]};
            //end
            ////p2, p3
            //reg [127:0] rq2, rq3;
            //reg         ins2, ins3;
            //reg [2:0]   lane2, lane3;
            //always @(posedge pclk) begin
                //rq2 <= lb[ra1];
                //rq3 <= rq2;
                //ins2 <= ins1;  ins3 <= ins2;
                //lane2 <= lane1; lane3 <= lane2;
            //end
            ////p4: unpack to R, G, B, A
            //wire [31:0] w32 = rq3[{lane3[1:0], 5'd0} +: 32];
            //wire [15:0] w16 = rq3[{lane3, 4'd0} +: 16];
            //wire [7:0]  r5  = {w16[15:11], w16[15:13]};
            //wire [7:0]  g6  = {w16[10:5], w16[10:9]};
            //wire [7:0]  b5  = {w16[4:0], w16[4:2]};
            //reg  [7:0]  r4, g4, b4, a4;
            //reg         ins4;
            //always @(posedge pclk) begin
                //ins4 <= ins3;
                //case (ctl[3:1])
                    //3'd0, 3'd1: begin r4 <= w32[7:0];   g4 <= w32[15:8]; b4 <= w32[23:16]; end
                    //3'd2, 3'd3: begin r4 <= w32[23:16]; g4 <= w32[15:8]; b4 <= w32[7:0];   end
                    //3'd5:       begin r4 <= b5; g4 <= g6; b4 <= r5; end
                    //default:    begin r4 <= r5; g4 <= g6; b4 <= b5; end
                //endcase
                //a4 <= (ctl[3:1] == 3'd0 || ctl[3:1] == 3'd2) ? w32[31:24] : 8'd255;
            //end
            ////p5 alpha product, p6 + 128, p7 effective alpha (/255), p8 foreground and background factors
            //reg [15:0] ap5;
            //reg [16:0] ap6;
            //reg [7:0]  ae7, fg8, inv8;
            //reg [23:0] c5, c6, c7, c8;
            //reg        ins5, ins6, ins7, ins8;
            //always @(posedge pclk) begin
                //ap5  <= a4 * ctl[15:8];
                //ap6  <= {1'b0, ap5} + 17'd128;
                //ae7  <= (ctl[5:4] == 2'd0) ? ctl[15:8] : ((ap6 + (ap6 >> 8)) >> 8);
                //fg8  <= (ctl[5:4] == 2'd2) ? ae7 : ctl[15:8];
                //inv8 <= 8'd255 - ae7;
                //c5 <= {r4, g4, b4}; c6 <= c5; c7 <= c6; c8 <= c7;
                //ins5 <= ins4; ins6 <= ins5; ins7 <= ins6; ins8 <= ins7;
            //end
            //p1: window flag (set at the layer's first pixel, held to its end; only in the layer's lines and the
            //active part of the line) and the line buffer pixel counter (the start pixel at the first pixel)
            reg             ins1;
            reg [LB_AW+1:0] pc1;
            wire            st = (x0 == pg_x[gi]);
            wire            sp = ({1'b0, x0} == pg_xe[gi]);
            always @(posedge pclk) begin
                ins1 <= de0 && yin[gi] && !sp && (st || ins1);
                pc1  <= st ? {{(LB_AW-2){1'b0}}, pg_o[gi]} : pc1 + 1'b1;
            end
            //p2, p3
            reg [127:0] rq2, rq3;
            reg         ins2, ins3;
            reg [1:0]   lane2, lane3;
            always @(posedge pclk) begin
                rq2 <= lb[{bank1, pc1[LB_AW+1:2]}];
                rq3 <= rq2;
                ins2 <= ins1;  ins3 <= ins2;
                lane2 <= pc1[1:0]; lane3 <= lane2;
            end
            //p4: the pixel (the fetcher wrote A, B, G, R; A = 255 for the formats without alpha)
            wire [31:0] w32 = rq3[{lane3, 5'd0} +: 32];
            reg  [7:0]  r4, g4, b4, a4;
            reg         ins4;
            always @(posedge pclk) begin
                ins4 <= ins3;
                {a4, b4, g4, r4} <= w32;
            end
            //p5 alpha product, p6 + 128 (one DSP), p7 effective alpha (/255), p8 foreground and background factors
            wire signed [17:0] ap6s;
            plc_mac #(.AW(9), .BW(9), .CW(9), .PW(18)) u_ap
                (.clk(pclk), .a({1'b0, a4}), .b({1'b0, pg_al[gi]}), .c(9'sd128), .p(ap6s));
            wire [16:0] ap6 = ap6s[16:0];
            reg [7:0]  ae7, fg8, inv8;
            reg [23:0] c5, c6, c7, c8;
            reg        ins5, ins6, ins7, ins8;
            always @(posedge pclk) begin
                ae7  <= (pg_bl[gi] == 2'd0) ? pg_al[gi] : ((ap6 + (ap6 >> 8)) >> 8);
                fg8  <= (pg_bl[gi] == 2'd2) ? ae7 : pg_al[gi];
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

//Multiply-add with the product and the sum registered: p = a * b + c two clocks after a and b, one after c. Its own
//hierarchy so that each one becomes one DSP (M and P registers), whatever else uses the same product.
(* keep_hierarchy = "yes" *)
module plc_mac #
(
    parameter AW = 10,
    parameter BW = 15,
    parameter CW = 25,
    parameter PW = 25
)
(
    input  wire                 clk,
    input  wire signed [AW-1:0] a,
    input  wire signed [BW-1:0] b,
    input  wire signed [CW-1:0] c,
    output reg  signed [PW-1:0] p
);
    (* use_dsp = "yes" *) reg signed [AW+BW-1:0] m;
    always @(posedge clk) begin
        m <= a * b;
        p <= m + c;
    end
endmodule
