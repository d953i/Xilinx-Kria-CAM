`timescale 1ns / 1ps
//RGBA8888 -> NV12 colour conversion engine for the ZynqMP VCU encoder input (the VCU takes YUV only, PG252).
//Board independent (ZCU104, KV260, any ZynqMP EV device).
//Memory to memory: reads the RGBA frame from PS DDR over a 128-bit AXI4 master, writes the Y plane and the
//interleaved UV plane (4:2:0, 2x2 average) back. One clock (the PL AXI clock, 333 MHz in zcu104_vcu). Registers on
//AXI4-Lite.
//
//Limits: width multiple of 4, 32..4096; height even, 2..4096; addresses and strides multiples of 16 bytes.
//Bursts never cross a 4 KB boundary. Rows past the width are not written (partial beats use WSTRB).
//Colour: Y = (CY_R*R + CY_G*G + CY_B*B + Y_OFF) >> 8, U/V the same from the 2x2 sums with >> 10 and 4*OFF,
//coefficients signed Q8 (11 bits), defaults BT.601 limited range (libyuv ABGRToNV12).
//
//Registers (byte offsets):
//  0x00 ID       RO 0x52324E01
//  0x04 CTRL     [0] START (write 1, self-clearing), [1] IRQ_EN, [2] SWAP_RB (0: bytes R,G,B,A = Android RGBA_8888;
//                1: B,G,R,A), [31] SOFT_RESET (write 1, self-clearing: aborts a run. No new bursts are issued, the
//                ones already on the bus complete (AXI has no cancel), then the FIFOs are cleared and BUSY drops,
//                without DONE. The buffers stay in use until BUSY reads 0: poll it before releasing them.)
//  0x08 STATUS   [0] BUSY RO, [1] DONE (write 1 to clear; IRQ = DONE & IRQ_EN), [2] ERROR (AXI SLVERR/DECERR or
//                bad geometry: size outside the limits, address or stride not a multiple of 16, stride shorter
//                than a row; write 1 to clear)
//  0x0C WIDTH    pixels           0x10 HEIGHT  rows
//  0x14 SRC_STRIDE bytes          0x18 DST_STRIDE bytes (Y and UV planes)
//  0x20/0x24 SRC address lo/hi    0x28/0x2C DST_Y lo/hi    0x30/0x34 DST_UV lo/hi
//  0x38 CYCLES   RO clock cycles of the last run
//  0x40 Y_RG [10:0] CY_R [26:16] CY_G    0x44 Y_B_OFF [10:0] CY_B [31:16] Y_OFF (Q8, includes the rounding 0.5)
//  0x48 U_RG     0x4C U_B_OFF            0x50 V_RG     0x54 V_B_OFF
//The configuration registers (0x0C..0x18, 0x20..0x34, 0x40..0x54) read back as written, from a small RAM next to
//them (2026-12-22); ID, CTRL, STATUS and CYCLES come from the logic, every other offset reads 0. A reset without a
//new bitstream puts the coefficients back to their defaults while their read-back keeps the last values written.
//
//Claude 2026-12-13

module rgba2nv12 #
(
    parameter ADDR_W = 49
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

    //AXI4 master, 128-bit, to PS DDR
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
    output wire [ADDR_W-1:0] m_axi_awaddr,
    output wire [7:0]        m_axi_awlen,
    output wire [2:0]        m_axi_awsize,
    output wire [1:0]        m_axi_awburst,
    output wire [3:0]        m_axi_awcache,
    output wire [2:0]        m_axi_awprot,
    output wire              m_axi_awvalid,
    input  wire              m_axi_awready,
    output wire [127:0]      m_axi_wdata,
    output wire [15:0]       m_axi_wstrb,
    output wire              m_axi_wlast,
    output wire              m_axi_wvalid,
    input  wire              m_axi_wready,
    input  wire [1:0]        m_axi_bresp,
    input  wire              m_axi_bvalid,
    output wire              m_axi_bready
);

    //---------------------------------------------------------------- registers
    reg        irq_en, swap_rb, start_p, soft_rst_p;
    reg        st_done, st_err;
    reg [12:0] width, height;
    reg [19:0] src_stride, dst_stride;
    reg [63:0] src_addr, dsty_addr, dstuv_addr;
    reg [10:0] cy_r, cy_g, cy_b, cu_r, cu_g, cu_b, cv_r, cv_g, cv_b;
    reg [15:0] y_off, u_off, v_off;

    wire        busy, done_p, err_p;
    wire [31:0] cycles;

    reg         bvalid_r, rvalid_r;
    reg  [31:0] rdata_r;
    wire        wr_fire = s_axi_awvalid & s_axi_wvalid & ~bvalid_r;
    wire        rd_fire = s_axi_arvalid & ~rvalid_r;

    assign s_axi_awready = wr_fire;
    assign s_axi_wready  = wr_fire;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_bvalid  = bvalid_r;
    assign s_axi_arready = rd_fire;
    assign s_axi_rdata   = rdata_r;
    assign s_axi_rresp   = 2'b00;
    assign s_axi_rvalid  = rvalid_r;

    assign irq = st_done & irq_en;

    always @(posedge aclk) begin
        if (!aresetn) begin
            bvalid_r <= 1'b0; irq_en <= 1'b0; swap_rb <= 1'b0; start_p <= 1'b0; soft_rst_p <= 1'b0;
            st_done <= 1'b0; st_err <= 1'b0;
            width <= 13'd0; height <= 13'd0; src_stride <= 20'd0; dst_stride <= 20'd0;
            src_addr <= 64'd0; dsty_addr <= 64'd0; dstuv_addr <= 64'd0;
            cy_r <= 11'd66;    cy_g <= 11'd129;   cy_b <= 11'd25;   y_off <= 16'h1080;
            cu_r <= -11'sd38;  cu_g <= -11'sd74;  cu_b <= 11'd112;  u_off <= 16'h8080;
            cv_r <= 11'd112;   cv_g <= -11'sd94;  cv_b <= -11'sd18; v_off <= 16'h8080;
        end else begin
            start_p    <= 1'b0;
            soft_rst_p <= 1'b0;
            if (s_axi_bready) bvalid_r <= 1'b0;
            if (wr_fire) begin
                bvalid_r <= 1'b1;
                //(no aliases past the register block)
                if (s_axi_awaddr[15:8] == 8'd0) case (s_axi_awaddr[7:2])
                    6'h01: begin
                        start_p    <= s_axi_wdata[0];
                        irq_en     <= s_axi_wdata[1];
                        swap_rb    <= s_axi_wdata[2];
                        soft_rst_p <= s_axi_wdata[31];
                    end
                    6'h02: begin
                        if (s_axi_wdata[1]) st_done <= 1'b0;
                        if (s_axi_wdata[2]) st_err  <= 1'b0;
                    end
                    6'h03: width      <= s_axi_wdata[12:0];
                    6'h04: height     <= s_axi_wdata[12:0];
                    6'h05: src_stride <= s_axi_wdata[19:0];
                    6'h06: dst_stride <= s_axi_wdata[19:0];
                    6'h08: src_addr[31:0]    <= s_axi_wdata;
                    6'h09: src_addr[63:32]   <= s_axi_wdata;
                    6'h0A: dsty_addr[31:0]   <= s_axi_wdata;
                    6'h0B: dsty_addr[63:32]  <= s_axi_wdata;
                    6'h0C: dstuv_addr[31:0]  <= s_axi_wdata;
                    6'h0D: dstuv_addr[63:32] <= s_axi_wdata;
                    6'h10: begin cy_r <= s_axi_wdata[10:0]; cy_g  <= s_axi_wdata[26:16]; end
                    6'h11: begin cy_b <= s_axi_wdata[10:0]; y_off <= s_axi_wdata[31:16]; end
                    6'h12: begin cu_r <= s_axi_wdata[10:0]; cu_g  <= s_axi_wdata[26:16]; end
                    6'h13: begin cu_b <= s_axi_wdata[10:0]; u_off <= s_axi_wdata[31:16]; end
                    6'h14: begin cv_r <= s_axi_wdata[10:0]; cv_g  <= s_axi_wdata[26:16]; end
                    6'h15: begin cv_b <= s_axi_wdata[10:0]; v_off <= s_axi_wdata[31:16]; end
                    default: ;
                endcase
            end
            //after the write-1-to-clear: an event in the cycle of a clear is kept
            if (done_p) st_done <= 1'b1;
            if (err_p)  st_err  <= 1'b1;
        end
    end

    //2026-12-22 (size): the configuration registers read back from a 32 x 32 distributed RAM written along with them.
    //The multiplexer over all the registers was 180 LUTs, and address bits 63:ADDR_W were kept for it alone (now
    //they have no load and synthesis removes them).
    (* ram_style = "distributed" *) reg [31:0] shadow [0:31];
    integer si;
    initial begin
        for (si = 0; si < 32; si = si + 1) shadow[si] = 32'd0;
        shadow[5'h10] = {5'd0, 11'd129, 5'd0, 11'd66};      //the reset values of the coefficients
        shadow[5'h11] = {16'h1080, 5'd0, 11'd25};
        shadow[5'h12] = {5'd0, 11'h7B6, 5'd0, 11'h7DA};     //-74, -38
        shadow[5'h13] = {16'h8080, 5'd0, 11'd112};
        shadow[5'h14] = {5'd0, 11'h7A2, 5'd0, 11'd112};     //-94
        shadow[5'h15] = {16'h8080, 5'd0, 11'h7EE};          //-18
    end
    always @(posedge aclk)
        if (wr_fire && (s_axi_awaddr[15:7] == 9'd0)) shadow[s_axi_awaddr[6:2]] <= s_axi_wdata;

    wire [4:0]  ra       = s_axi_araddr[6:2];
    wire        ra_low   = (s_axi_araddr[15:7] == 9'd0);
    wire        ra_cfg   = ra_low & (((ra >= 5'h03) & (ra <= 5'h06)) | ((ra >= 5'h08) & (ra <= 5'h0D)) |
                                     ((ra >= 5'h10) & (ra <= 5'h15)));
    wire [31:0] shadow_q = shadow[ra];

    always @(posedge aclk) begin
        if (!aresetn) begin
            rvalid_r <= 1'b0;
            rdata_r  <= 32'd0;
        end else begin
            if (s_axi_rready) rvalid_r <= 1'b0;
            if (rd_fire) begin
                rvalid_r <= 1'b1;
                // Off 2026-12-22 (size): a case over every register (6'h03: {19'd0, width} ... 6'h15: {v_off, 5'd0,
                // cv_b}); the configuration registers now come from the shadow RAM
                //if (s_axi_araddr[15:8] != 8'd0) rdata_r <= 32'd0;
                //else case (s_axi_araddr[7:2]) ...
                if (ra_cfg)       rdata_r <= shadow_q;
                else if (!ra_low) rdata_r <= 32'd0;
                else case (ra)
                    5'h00:   rdata_r <= 32'h52324E01;
                    5'h01:   rdata_r <= {29'd0, swap_rb, irq_en, 1'b0};
                    5'h02:   rdata_r <= {29'd0, st_err, st_done, busy};
                    5'h0E:   rdata_r <= cycles;
                    default: rdata_r <= 32'd0;
                endcase
            end
        end
    end

    //---------------------------------------------------------------- engine
    reg core_rst;
    always @(posedge aclk) core_rst <= ~aresetn;

    //SOFT_RESET is an abort request, not a reset: a reset in the middle of a run would drop AxVALID before its
    //ready, leave a W burst unfinished and lose count of the outstanding R beats and B responses
    r2n_core #(.ADDR_W(ADDR_W)) core
    (
        .clk(aclk), .rst(core_rst), .abort(soft_rst_p), .start(start_p), .swap_rb(swap_rb),
        .width(width), .height(height), .src_stride(src_stride), .dst_stride(dst_stride),
        .src_addr(src_addr[ADDR_W-1:0]), .dsty_addr(dsty_addr[ADDR_W-1:0]), .dstuv_addr(dstuv_addr[ADDR_W-1:0]),
        .cy_r(cy_r), .cy_g(cy_g), .cy_b(cy_b), .y_off(y_off),
        .cu_r(cu_r), .cu_g(cu_g), .cu_b(cu_b), .u_off(u_off),
        .cv_r(cv_r), .cv_g(cv_g), .cv_b(cv_b), .v_off(v_off),
        .busy(busy), .done_p(done_p), .err_p(err_p), .cycles(cycles),
        .araddr(m_axi_araddr), .arlen(m_axi_arlen), .arvalid(m_axi_arvalid), .arready(m_axi_arready),
        .rdata(m_axi_rdata), .rresp(m_axi_rresp), .rvalid(m_axi_rvalid),
        .awaddr(m_axi_awaddr), .awlen(m_axi_awlen), .awvalid(m_axi_awvalid), .awready(m_axi_awready),
        .wdata(m_axi_wdata), .wstrb(m_axi_wstrb), .wlast(m_axi_wlast), .wvalid(m_axi_wvalid), .wready(m_axi_wready),
        .bresp(m_axi_bresp), .bvalid(m_axi_bvalid)
    );

    assign m_axi_arsize  = 3'd4;        //16 bytes
    assign m_axi_arburst = 2'b01;       //INCR
    assign m_axi_arcache = 4'b0011;     //normal non-cacheable bufferable
    assign m_axi_arprot  = 3'b000;
    assign m_axi_rready  = 1'b1;        //the read FIFO always has room (credits)
    assign m_axi_awsize  = 3'd4;
    assign m_axi_awburst = 2'b01;
    assign m_axi_awcache = 4'b0011;
    assign m_axi_awprot  = 3'b000;
    assign m_axi_bready  = 1'b1;

endmodule


//Engine: read engine (AR bursts within the read FIFO credits) -> pixel pipeline (Y per pixel, UV per 2x2 from a
//line buffer of the even row's pair sums) -> Y and UV packers -> FIFOs -> write engine (AW/W bursts per plane row).
module r2n_core #
(
    parameter ADDR_W = 49
)
(
    input  wire              clk,
    input  wire              rst,
    input  wire              abort,     //pulse: stop issuing, let the bus finish, clear, busy low (no done_p)
    input  wire              start,
    input  wire              swap_rb,
    input  wire [12:0]       width,
    input  wire [12:0]       height,
    input  wire [19:0]       src_stride,
    input  wire [19:0]       dst_stride,
    input  wire [ADDR_W-1:0] src_addr,
    input  wire [ADDR_W-1:0] dsty_addr,
    input  wire [ADDR_W-1:0] dstuv_addr,
    input  wire [10:0]       cy_r, cy_g, cy_b,
    input  wire [15:0]       y_off,
    input  wire [10:0]       cu_r, cu_g, cu_b,
    input  wire [15:0]       u_off,
    input  wire [10:0]       cv_r, cv_g, cv_b,
    input  wire [15:0]       v_off,
    output reg               busy,
    output reg               done_p,
    output reg               err_p,
    output reg  [31:0]       cycles,

    output reg  [ADDR_W-1:0] araddr,
    output reg  [7:0]        arlen,
    output reg               arvalid,
    input  wire              arready,
    input  wire [127:0]      rdata,
    input  wire [1:0]        rresp,
    input  wire              rvalid,
    output reg  [ADDR_W-1:0] awaddr,
    output reg  [7:0]        awlen,
    output reg               awvalid,
    input  wire              awready,
    output wire [127:0]      wdata,
    output wire [15:0]       wstrb,
    output wire              wlast,
    output wire              wvalid,
    input  wire              wready,
    input  wire [1:0]        bresp,
    input  wire              bvalid
);
    localparam RCRED_MAX = 11'd500;     //read FIFO 512 deep
    localparam OCC_MAX   = 10'd476;     //Y/UV FIFOs 512 deep, pipeline + packer + 1-cycle-late check margin

    //Timing (333 MHz next to the PS): every AXI output comes from a register (W through a skid buffer, R
    //registered on the way in), burst length / last-in-row / next address / credit checks are precomputed one
    //and two cycles ahead; after a burst request the requester waits 2 cycles (cool) until they are valid again.

    //frame geometry, latched at start
    reg [10:0] in_beats, in_beats_m1;   //RGBA beats per row (width / 4), up to 1024
    reg [8:0]  out_beats;               //Y (= UV) beats per row, ceil(width / 16), up to 256
    reg [12:0] rows_m1;
    reg [11:0] uv_rows_m1;
    // Off 2026-12-22 (size): reg [19:0] sstride, dstride;  (added to the row-base registers, which are gone)
    reg [19:0] sgap, dgap;              //bytes from the end of a row's data to the start of the next row
    reg [2:0]  last_sg;                 //byte strobes of a row's last output beat: bytes 15:12, 11:8, 7:4
    reg        swap;
    wire [12:0] w_up = width + 13'd15;  //[12:4]: output beats per row

    //min(16, rem, beats to the next 4 KB boundary)
    function [4:0] burst_len;
        input [10:0] rem;
        input [7:0]  a11_4;
        reg   [8:0]  to4k;
        reg   [4:0]  m;
        begin
            to4k = 9'd256 - {1'b0, a11_4};
            m = (rem < 11'd16) ? rem[4:0] : 5'd16;
            burst_len = (to4k < {4'd0, m}) ? to4k[4:0] : m;
        end
    endfunction

    //---------------------------------------------------------------- R input register
    reg         r_v;
    // Off 2026-12-22 (size): reg [127:0] r_d;  the alpha bytes are not used: 32 flip-flops and half a RAMB36 of the
    // read FIFO
    reg [95:0]  r_d;
    reg         r_err;
    always @(posedge clk) begin
        r_v   <= rvalid & ~rst;
        r_d   <= {rdata[119:96], rdata[87:64], rdata[55:32], rdata[23:0]};
        r_err <= rvalid & rresp[1];
    end

    //---------------------------------------------------------------- read engine
    reg              rd_active;
    reg [12:0]       rd_row;
    reg [10:0]       rd_beat;
    // Off 2026-12-22 (size): rd_base, rd_base_next (and wy_ / wu_): a row started at base + stride, which took two
    // more ADDR_W-bit registers and an adder per engine. Now the address runs on to the end of the row's data and the
    // gap to the next row (stride - row bytes) is added by the address adder in two cycles (*_gap, *_gap2).
    //reg [ADDR_W-1:0] rd_addr, rd_base;
    reg [ADDR_W-1:0] rd_addr;
    reg              rd_gap, rd_gap2;
    reg [10:0]       rcred;             //outstanding read beats + read FIFO occupancy
    reg [4:0]        rd_len_r;
    reg              rd_ok_r, rd_last_r;
    reg [ADDR_W-1:0] rd_addr_inc;
    reg [1:0]        rd_cool;
    wire             px_take;
    //Abort: no new bursts (the *_ok_r flags are a cycle late, hence the gate), read beats still on their way are
    //taken out of the read FIFO and dropped, write bursts already announced finish from their FIFO (a burst is
    //only announced when all its beats are there); when the bus is quiet the FIFOs are cleared (flush).
    reg              aborting, flush, abort_idle_r;
    wire             rf_valid;
    wire             rf_pop   = px_take | (aborting & rf_valid);
    wire             rd_issue = ~arvalid & (rd_cool == 2'd0) & rd_ok_r & ~aborting;
    wire [10:0]      rcred_n  = rcred + (rd_issue ? {6'd0, rd_len_r} : 11'd0) - (rf_pop ? 11'd1 : 11'd0);
    wire             frst     = rst | flush;

    always @(posedge clk) begin
        rd_len_r     <= burst_len(in_beats - rd_beat, rd_addr[11:4]);
        rd_ok_r      <= rd_active & ~rd_issue & (rcred_n + {6'd0, rd_len_r} <= RCRED_MAX);
        rd_last_r    <= (rd_beat + {6'd0, rd_len_r} == in_beats);
        // Off 2026-12-22 (size): rd_addr_inc <= rd_addr + {rd_len_r, 4'd0};  rd_base_next <= rd_base + sstride;
        rd_addr_inc  <= rd_addr + {{(ADDR_W-20){1'b0}}, (rd_gap ? sgap : {11'd0, rd_len_r, 4'd0})};
    end

    //---------------------------------------------------------------- read FIFO
    wire [95:0]  rf_dout;
    r2n_fifo #(.W(96), .AW(9)) rfifo
    (
        .clk(clk), .rst(frst), .wr_en(r_v), .din(r_d), .rd_en(rf_pop), .dout(rf_dout), .valid(rf_valid)
    );

    //---------------------------------------------------------------- pixel pipeline
    reg        px_active;
    reg [12:0] px_row;
    reg [10:0] px_beat;
    reg [9:0]  y_occ, uv_occ;           //pushed - popped beats of the Y / UV FIFOs
    reg        occ_ok_r;
    assign px_take = px_active & rf_valid & occ_ok_r;
    wire px_last = (px_beat == in_beats_m1);

    //line buffer: pair sums (2 pairs x R,G,B x 9 bits) of the even row, one entry per RGBA beat
    (* ram_style = "block" *) reg [53:0] lb [0:1023];
    reg [53:0] lb_q;

    //stage 1: pixels (R,G,B per pixel, 24 bits each), line buffer read data
    reg        s1_v, s1_odd, s1_last;
    reg [9:0]  s1_beat;
    //2026-12-19: dont_touch keeps s1_pix / s3_s (was s2_s) in fabric next to their adders and read FIFO / line buffer, so synthesis
    //cannot pull them into the DSPs' input registers (that left the read FIFO / line buffer output -> adder -> DSP input
    //in one cycle, -0.83 ns at 333 MHz on the K26 -2LV); the DSPs get their own input register stage (stage 2 / 3).
    (* dont_touch = "true" *)
    reg [95:0] s1_pix;
    integer i;
    always @(posedge clk) begin
        lb_q <= lb[px_beat[9:0]];
        s1_v <= px_take & ~rst;
        if (px_take) begin
            s1_odd  <= px_row[0];
            s1_last <= px_last;
            s1_beat <= px_beat[9:0];
            for (i = 0; i < 4; i = i + 1)
                s1_pix[i*24 +: 24] <= swap ? {rf_dout[i*24 +: 8], rf_dout[i*24+8 +: 8], rf_dout[i*24+16 +: 8]}
                                           : rf_dout[i*24 +: 24];
        end
    end
    //s1_pix per pixel: [7:0] R, [15:8] G, [23:16] B

    //stage 2: pair sums (line buffer write on even rows), 2x2 sums on odd rows
    reg        s2_v, s2_odd, s2_last;
    reg [9:0]  s2_beat;
    reg [53:0] s2_ps;
    //Off 2026-12-19 (line buffer RAM output -> 3-input add -> s2_s, -0.034 ns at 333 MHz on the K26 -2LV): the 2x2
    //sums here; now the RAM data is registered again (lb_q2, the block RAM's output register) and summed in stage 3
    //(* dont_touch = "true" *)
    //reg [59:0] s2_s;                    //2 pairs x R,G,B x 10 bits
    reg [53:0] lb_q2;
    integer p, c;
    always @(posedge clk) begin
        s2_v    <= s1_v & ~rst;
        s2_odd  <= s1_odd;
        s2_last <= s1_last;
        s2_beat <= s1_beat;
        for (p = 0; p < 2; p = p + 1)
            for (c = 0; c < 3; c = c + 1) begin
                s2_ps[p*27 + c*9 +: 9] <= {1'b0, s1_pix[(2*p)*24 + c*8 +: 8]} + {1'b0, s1_pix[(2*p+1)*24 + c*8 +: 8]};
                //s2_s[p*30 + c*10 +: 10] <= {2'b0, s1_pix[(2*p)*24 + c*8 +: 8]} + {2'b0, s1_pix[(2*p+1)*24 + c*8 +: 8]}
                //                         + {1'b0, lb_q[p*27 + c*9 +: 9]};
            end
        lb_q2 <= lb_q;
        if (s2_v & ~s2_odd)
            lb[s2_beat] <= s2_ps;
    end

    //stage 3 (2026-12-19): 2x2 sums on odd rows (pair sums of this row + the even row's from the line buffer)
    (* dont_touch = "true" *)
    reg [59:0] s3_s;                    //2 pairs x R,G,B x 10 bits
    always @(posedge clk)
        for (p = 0; p < 2; p = p + 1)
            for (c = 0; c < 3; c = c + 1)
                s3_s[p*30 + c*10 +: 10] <= {1'b0, s2_ps[p*27 + c*9 +: 9]} + {1'b0, lb_q2[p*27 + c*9 +: 9]};

    //stages 3..8 metadata (2026-12-19: stages 6, 7, 8 added: DSP input, product and sum stages for the K26 -2LV at 333 MHz)
    reg s3_v, s4_v, s5_v, s3_odd, s4_odd, s5_odd, s3_last, s4_last, s5_last;
    reg s6_v, s6_odd, s6_last, s7_v, s7_odd, s7_last, s8_v, s8_odd, s8_last;
    always @(posedge clk) begin
        s3_v <= s2_v & ~rst;  s4_v <= s3_v & ~rst;  s5_v <= s4_v & ~rst;
        s3_odd <= s2_odd;     s4_odd <= s3_odd;     s5_odd <= s4_odd;
        s3_last <= s2_last;   s4_last <= s3_last;   s5_last <= s4_last;
        s6_v <= s5_v & ~rst;  s6_odd <= s5_odd;     s6_last <= s5_last;
        s7_v <= s6_v & ~rst;  s7_odd <= s6_odd;     s7_last <= s6_last;
        s8_v <= s7_v & ~rst;  s8_odd <= s7_odd;     s8_last <= s7_last;
    end

    //coefficients: local copies for the DSPs' A input registers (the register block's copies are far away and fan out
    //to 18 DSPs). Software writes them only while the engine is idle, START is several bus cycles later.
    reg [10:0] k_cy_r, k_cy_g, k_cy_b, k_cu_r, k_cu_g, k_cu_b, k_cv_r, k_cv_g, k_cv_b;
    always @(posedge clk) begin
        k_cy_r <= cy_r;  k_cy_g <= cy_g;  k_cy_b <= cy_b;
        k_cu_r <= cu_r;  k_cu_g <= cu_g;  k_cu_b <= cu_b;
        k_cv_r <= cv_r;  k_cv_g <= cv_g;  k_cv_b <= cv_b;
    end

    //Off 2026-12-19 (K26 -2LV at 333 MHz: DSP input, product and sum each in their own stage; output at stage 7):
    //  Y: stage 2 products, 3 sum, 4 clamp, 5 delay; U, V per pair: stage 3 products, 4 sum, 5 clamp
    //      pr <= $signed(cy_r) * r; ... ys <= pr + pg + pb + $signed({7'd0, y_off});
    //      ur <= $signed(cu_r) * sr; ... us <= ur + ug + ub + $signed({6'd0, u_off, 2'b00});
    //Y: stage 2 DSP inputs, 3 products, 4 partial sums, 5 sum, 6 clamp, 7, 8 delay
    wire [31:0] y5;
    genvar gi;
    generate
        for (gi = 0; gi < 4; gi = gi + 1) begin : g_y
            reg  signed [8:0] r, g, b;
            reg  signed [19:0] pr, pg, pb;
            reg  signed [22:0] ys, ys_a, ys_b;
            reg  [7:0] yc;              // Off 2026-12-22 (size): yd, ye (the Y packer takes stage 6)
            always @(posedge clk) begin
                r  <= {1'b0, s1_pix[gi*24 +: 8]};
                g  <= {1'b0, s1_pix[gi*24+8 +: 8]};
                b  <= {1'b0, s1_pix[gi*24+16 +: 8]};
                pr <= $signed(k_cy_r) * r;
                pg <= $signed(k_cy_g) * g;
                pb <= $signed(k_cy_b) * b;
                ys_a <= pr + pg;
                ys_b <= pb + $signed({7'd0, y_off});
                ys <= ys_a + ys_b;
                yc <= ys[22] ? 8'd0 : (|ys[21:16]) ? 8'hFF : ys[15:8];
                //yd <= yc;
                //ye <= yd;
            end
            assign y5[gi*8 +: 8] = yc;
        end
    endgenerate

    //U, V per pair: stage 3 2x2 sums, 4 DSP inputs, 5 products, 6 partial sums, 7 sum, 8 clamp
    wire [31:0] uv5;                    //U0 V0 U1 V1 (bytes, low first)
    generate
        for (gi = 0; gi < 2; gi = gi + 1) begin : g_uv
            reg  signed [10:0] sr, sg, sb;
            reg  signed [21:0] ur, ug, ub, vr, vg, vb;
            reg  signed [23:0] us, vs;
            reg  signed [23:0] us_a, us_b, vs_a, vs_b;
            reg  [7:0] uc, vc;
            always @(posedge clk) begin
                sr <= {1'b0, s3_s[gi*30 +: 10]};
                sg <= {1'b0, s3_s[gi*30+10 +: 10]};
                sb <= {1'b0, s3_s[gi*30+20 +: 10]};
                ur <= $signed(k_cu_r) * sr;  ug <= $signed(k_cu_g) * sg;  ub <= $signed(k_cu_b) * sb;
                vr <= $signed(k_cv_r) * sr;  vg <= $signed(k_cv_g) * sg;  vb <= $signed(k_cv_b) * sb;
                us_a <= ur + ug;  us_b <= ub + $signed({6'd0, u_off, 2'b00});
                vs_a <= vr + vg;  vs_b <= vb + $signed({6'd0, v_off, 2'b00});
                us <= us_a + us_b;
                vs <= vs_a + vs_b;
                uc <= us[23] ? 8'd0 : (|us[22:18]) ? 8'hFF : us[17:10];
                vc <= vs[23] ? 8'd0 : (|vs[22:18]) ? 8'hFF : vs[17:10];
            end
            assign uv5[gi*16 +: 16] = {vc, uc};
        end
    endgenerate

    //---------------------------------------------------------------- packers (4 RGBA beats -> 1 output beat)
    // Off 2026-12-22 (size): each packer put the new 4 bytes into the word in front of its FIFO (y_dn = y_acc with slot
    // y_k replaced by y5: a 128-bit multiplexer per packer) and kept the byte strobes with the data (16 bits through
    // the FIFOs and the W skid buffer). Now a slot is loaded with its enable alone and the word goes into the FIFO a
    // cycle later, from the register; the strobes of a row's last beat follow from the width (last_sg, at the W
    // output). Y is taken at stage 6 (it was delayed to stage 8 only to line it up with UV).
    //reg  [127:0] y_acc, uv_acc;  reg [15:0] y_stb, uv_stb;  reg [1:0] y_k, uv_k;
    //reg  [127:0] y_dn, uv_dn;    reg [15:0] y_sn, uv_sn;
    //always @(*) begin
    //    y_dn = y_acc;   y_sn = y_stb;   y_dn[y_k*32 +: 32] = y5;     y_sn[y_k*4 +: 4]   = 4'hF;
    //    uv_dn = uv_acc; uv_sn = uv_stb; uv_dn[uv_k*32 +: 32] = uv5;  uv_sn[uv_k*4 +: 4] = 4'hF;
    //end
    //wire y_push  = s8_v & ((y_k == 2'd3) | s8_last);
    //wire uv_push = s8_v & s8_odd & ((uv_k == 2'd3) | s8_last);
    //always @(posedge clk) begin
    //    if (rst | (start & ~busy)) begin
    //        y_k <= 2'd0;  y_stb <= 16'd0;  uv_k <= 2'd0;  uv_stb <= 16'd0;
    //    end else begin
    //        if (s8_v) begin
    //            if (y_push) begin y_k <= 2'd0; y_stb <= 16'd0; end
    //            else        begin y_k <= y_k + 2'd1; y_stb <= y_sn; y_acc <= y_dn; end
    //        end
    //        if (s8_v & s8_odd) begin
    //            if (uv_push) begin uv_k <= 2'd0; uv_stb <= 16'd0; end
    //            else         begin uv_k <= uv_k + 2'd1; uv_stb <= uv_sn; uv_acc <= uv_dn; end
    //        end
    //    end
    //end
    reg  [127:0] y_acc, uv_acc;
    reg  [1:0]   y_k, uv_k;
    reg          y_push, uv_push;                   //the word in y_acc / uv_acc is complete: into the FIFO now
    wire         y_in    = s6_v;                    //Y of an RGBA beat (stage 6)
    wire         uv_in   = s8_v & s8_odd;           //U, V of an RGBA beat of an odd row (stage 8)
    wire         y_full  = (y_k == 2'd3) | s6_last;
    wire         uv_full = (uv_k == 2'd3) | s8_last;

    //A slot written in the cycle of a push belongs to the next word: the FIFO takes the old value on that clock edge.
    //The slots a row's short last word does not fill keep older bytes; their strobes are off.
    always @(posedge clk) begin
        if (y_in)  y_acc[y_k*32 +: 32]   <= y5;
        if (uv_in) uv_acc[uv_k*32 +: 32] <= uv5;
    end

    always @(posedge clk) begin
        if (rst | (start & ~busy)) begin
            y_k <= 2'd0;  uv_k <= 2'd0;  y_push <= 1'b0;  uv_push <= 1'b0;
        end else begin
            y_push  <= y_in & y_full;
            uv_push <= uv_in & uv_full;
            if (y_in)  y_k  <= y_full  ? 2'd0 : y_k + 2'd1;
            if (uv_in) uv_k <= uv_full ? 2'd0 : uv_k + 2'd1;
        end
    end
    //---------------------------------------------------------------- output FIFOs
    wire [127:0] yf_dout, uf_dout;
    wire         yf_valid, uf_valid;
    wire         yf_pop, uf_pop;
    r2n_fifo #(.W(128), .AW(9)) yfifo
    (
        .clk(clk), .rst(frst), .wr_en(y_push), .din(y_acc), .rd_en(yf_pop), .dout(yf_dout), .valid(yf_valid)
    );
    r2n_fifo #(.W(128), .AW(9)) uvfifo
    (
        .clk(clk), .rst(frst), .wr_en(uv_push), .din(uv_acc), .rd_en(uf_pop), .dout(uf_dout), .valid(uf_valid)
    );

    //---------------------------------------------------------------- write engine
    reg              wy_active, wu_active;
    reg [12:0]       wy_row;
    reg [11:0]       wu_row;
    reg [8:0]        wy_beat, wu_beat;
    reg [ADDR_W-1:0] wy_addr, wu_addr;  // Off 2026-12-22 (size): wy_base, wu_base
    reg              wy_gap, wy_gap2, wu_gap, wu_gap2;
    reg [4:0]        wy_len_r, wu_len_r;
    reg              y_ok_r, u_ok_r, wy_last_r, wu_last_r;
    reg [ADDR_W-1:0] wy_addr_inc, wu_addr_inc;
    reg [1:0]        w_cool;

    reg              w_data;            //W beats of the current burst still to come out of the FIFO
    reg              w_sel;             //0: Y, 1: UV
    reg [4:0]        w_left;
    reg              w_prio;            //UV first next time
    // Off 2026-12-22 (size): reg [15:0] bcnt;  6 bits, and no new burst while 32 or more wait for their response
    reg [5:0]        bcnt;              //bursts without a B response yet
    reg              w_rowlast;         //the current burst is the last one of its row

    wire             w_pick   = busy & ~aborting & ~w_data & ~awvalid & (w_cool == 2'd0) & (y_ok_r | u_ok_r);
    wire             w_pickuv = u_ok_r & (~y_ok_r | w_prio);

    //W skid buffer: registered W outputs and a registered ready towards the FIFOs
    reg          wo_v, wb_v;
    // Off 2026-12-22 (size): 145 bits {last, 16 strobes, data}. The first 4 bytes of a beat are always written and
    // the other three groups of 4 need one bit each: on, except in a row's last beat (last_sg).
    //reg  [144:0] wo_d, wb_d;            //{last, strobes, data}
    //wire [144:0] s_d     = {(w_left == 5'd1), w_sel ? uf_dout : yf_dout};
    reg  [131:0] wo_d, wb_d;            //{last, strobes of bytes 15:12, 11:8, 7:4, data}
    wire         s_valid = w_data & (w_sel ? uf_valid : yf_valid);
    wire         s_last  = (w_left == 5'd1);
    wire [131:0] s_d     = {s_last, (w_rowlast & s_last) ? last_sg : 3'b111, w_sel ? uf_dout : yf_dout};
    wire         s_fire  = s_valid & ~wb_v;
    assign wvalid = wo_v;
    assign wdata  = wo_d[127:0];
    assign wstrb  = {{4{wo_d[130]}}, {4{wo_d[129]}}, {4{wo_d[128]}}, 4'hF};
    assign wlast  = wo_d[131];
    assign yf_pop = s_fire & ~w_sel;
    assign uf_pop = s_fire & w_sel;

    always @(posedge clk) begin
        if (rst) begin
            wo_v <= 1'b0; wb_v <= 1'b0;
        end else if (wo_v & wready) begin
            if (wb_v)        begin wo_d <= wb_d; wb_v <= 1'b0; end
            else if (s_fire) wo_d <= s_d;
            else             wo_v <= 1'b0;
        end else if (s_fire) begin
            if (!wo_v) begin wo_d <= s_d; wo_v <= 1'b1; end
            else       begin wb_d <= s_d; wb_v <= 1'b1; end
        end
    end

    wire [9:0] y_occ_n  = y_occ  + (y_push  ? 10'd1 : 10'd0) - (yf_pop ? 10'd1 : 10'd0);
    wire [9:0] uv_occ_n = uv_occ + (uv_push ? 10'd1 : 10'd0) - (uf_pop ? 10'd1 : 10'd0);

    always @(posedge clk) begin
        wy_len_r     <= burst_len({2'd0, out_beats - wy_beat}, wy_addr[11:4]);
        wu_len_r     <= burst_len({2'd0, out_beats - wu_beat}, wu_addr[11:4]);
        y_ok_r       <= wy_active & ~w_pick & ~bcnt[5] & (y_occ_n  >= {5'd0, wy_len_r});
        u_ok_r       <= wu_active & ~w_pick & ~bcnt[5] & (uv_occ_n >= {5'd0, wu_len_r});
        wy_last_r    <= (wy_beat + {4'd0, wy_len_r} == out_beats);
        wu_last_r    <= (wu_beat + {4'd0, wu_len_r} == out_beats);
        // Off 2026-12-22 (size): w?_addr_inc <= w?_addr + {w?_len_r, 4'd0};  w?_base_next <= w?_base + dstride;
        wy_addr_inc  <= wy_addr + {{(ADDR_W-20){1'b0}}, (wy_gap ? dgap : {11'd0, wy_len_r, 4'd0})};
        wu_addr_inc  <= wu_addr + {{(ADDR_W-20){1'b0}}, (wu_gap ? dgap : {11'd0, wu_len_r, 4'd0})};
        occ_ok_r     <= (y_occ_n < OCC_MAX) & (uv_occ_n < OCC_MAX);
    end

    //---------------------------------------------------------------- control
    // Off 2026-12-19: + s6_v, s7_v: wire pipe_empty = ~(s1_v | s2_v | s3_v | s4_v | s5_v);
    // 2026-12-22: + y_push, uv_push (the packers' words go into their FIFOs a cycle after the last stage; the abort's
    // flush comes two cycles after pipe_empty and would be late enough without them)
    wire pipe_empty = ~(s1_v | s2_v | s3_v | s4_v | s5_v | s6_v | s7_v | s8_v | y_push | uv_push);
    //Geometry check, registered (the registers are written in earlier bus cycles than START): size limits, and what
    //the engine relies on for staying inside its rows: 16-byte aligned addresses and strides, strides not shorter
    //than a row
    reg  geom_ok;
    always @(posedge clk)
        geom_ok <= (width >= 13'd32) && (width <= 13'd4096) && (width[1:0] == 2'd0) &&
                   (height >= 13'd2) && (height <= 13'd4096) && ~height[0] &&
                   (src_stride[3:0] == 4'd0) && (dst_stride[3:0] == 4'd0) &&
                   (src_stride >= {5'd0, width, 2'b00}) && (dst_stride >= {7'd0, width}) &&
                   (src_addr[3:0] == 4'd0) && (dsty_addr[3:0] == 4'd0) && (dstuv_addr[3:0] == 4'd0);
    reg  idle_r;

    always @(posedge clk) begin
        if (rst) begin
            busy <= 1'b0; done_p <= 1'b0; err_p <= 1'b0; cycles <= 32'd0;
            rd_active <= 1'b0; px_active <= 1'b0; wy_active <= 1'b0; wu_active <= 1'b0;
            arvalid <= 1'b0; awvalid <= 1'b0; w_data <= 1'b0; w_prio <= 1'b0;
            rcred <= 11'd0; y_occ <= 10'd0; uv_occ <= 10'd0; bcnt <= 6'd0;
            rd_gap <= 1'b0; rd_gap2 <= 1'b0; wy_gap <= 1'b0; wy_gap2 <= 1'b0; wu_gap <= 1'b0; wu_gap2 <= 1'b0;
            rd_cool <= 2'd0; w_cool <= 2'd0; idle_r <= 1'b0;
            aborting <= 1'b0; flush <= 1'b0; abort_idle_r <= 1'b0;
        end else begin
            done_p <= 1'b0;
            err_p  <= 1'b0;
            flush  <= 1'b0;
            if (busy) cycles <= cycles + 32'd1;
            if (rd_cool != 2'd0) rd_cool <= rd_cool - 2'd1;
            if (w_cool  != 2'd0) w_cool  <= w_cool - 2'd1;

            //Row gaps (2026-12-22): in the cycle after a row's last burst the adder gives the address (the end of the
            //row's data) + gap, a cycle later that is the address of the next row. Cool again as after a burst: the
            //length and the checks of the first burst are worked out from the new address.
            rd_gap2 <= rd_gap & ~rd_gap2;
            wy_gap2 <= wy_gap & ~wy_gap2;
            wu_gap2 <= wu_gap & ~wu_gap2;
            if (rd_gap2) begin rd_addr <= rd_addr_inc; rd_gap <= 1'b0; rd_cool <= 2'd2; end
            if (wy_gap2) begin wy_addr <= wy_addr_inc; wy_gap <= 1'b0; w_cool  <= 2'd2; end
            if (wu_gap2) begin wu_addr <= wu_addr_inc; wu_gap <= 1'b0; w_cool  <= 2'd2; end

            if (start & ~busy) begin
                if (geom_ok) begin
                    busy        <= 1'b1;
                    cycles      <= 32'd0;
                    in_beats    <= width[12:2];
                    in_beats_m1 <= width[12:2] - 11'd1;
                    out_beats   <= (width + 13'd15) >> 4;
                    rows_m1     <= height - 13'd1;
                    uv_rows_m1  <= height[12:1] - 12'd1;
                    // Off 2026-12-22 (size): sstride <= src_stride;  dstride <= dst_stride;
                    sgap        <= src_stride - {5'd0, width, 2'b00};
                    dgap        <= dst_stride - {7'd0, w_up[12:4], 4'd0};
                    last_sg     <= {width[3:2] == 2'd0, (width[3:2] == 2'd0) | (width[3:2] == 2'd3),
                                    width[3:2] != 2'd1};
                    swap        <= swap_rb;
                    rd_cool     <= 2'd2;
                    w_cool      <= 2'd2;
                    rd_active <= 1'b1; rd_row <= 13'd0; rd_beat <= 11'd0; rd_addr <= src_addr;
                    rd_gap <= 1'b0; rd_gap2 <= 1'b0; wy_gap <= 1'b0; wy_gap2 <= 1'b0; wu_gap <= 1'b0; wu_gap2 <= 1'b0;
                    px_active <= 1'b1; px_row <= 13'd0; px_beat <= 11'd0;
                    wy_active <= 1'b1; wy_row <= 13'd0; wy_beat <= 9'd0; wy_addr <= dsty_addr;
                    wu_active <= 1'b1; wu_row <= 12'd0; wu_beat <= 9'd0; wu_addr <= dstuv_addr;
                end else begin
                    done_p <= 1'b1;
                    err_p  <= 1'b1;
                end
            end

            //read requests
            if (arvalid & arready) arvalid <= 1'b0;
            if (rd_issue) begin
                araddr  <= rd_addr;
                arlen   <= {3'd0, rd_len_r - 5'd1};
                arvalid <= 1'b1;
                rd_cool <= 2'd2;
                rd_addr <= rd_addr_inc;
                if (rd_last_r) begin
                    rd_beat <= 11'd0;
                    rd_row  <= rd_row + 13'd1;
                    // Off 2026-12-22 (size): rd_base <= rd_base_next;  rd_addr <= rd_base_next;
                    rd_gap  <= 1'b1;
                    if (rd_row == rows_m1) rd_active <= 1'b0;
                end else begin
                    rd_beat <= rd_beat + {6'd0, rd_len_r};
                end
            end
            rcred <= rcred_n;
            if (r_err) err_p <= 1'b1;

            //pixel position
            if (px_take) begin
                if (px_last) begin
                    px_beat <= 11'd0;
                    px_row  <= px_row + 13'd1;
                    if (px_row == rows_m1) px_active <= 1'b0;
                end else
                    px_beat <= px_beat + 11'd1;
            end
            y_occ  <= y_occ_n;
            uv_occ <= uv_occ_n;

            //write bursts: AW, then the burst's beats from its FIFO through the W skid buffer
            if (awvalid & awready) awvalid <= 1'b0;
            if (w_pick) begin
                awvalid <= 1'b1;
                w_data  <= 1'b1;
                w_sel   <= w_pickuv;
                w_prio  <= ~w_pickuv;
                w_cool  <= 2'd2;
                if (w_pickuv) begin
                    awaddr <= wu_addr;
                    awlen  <= {3'd0, wu_len_r - 5'd1};
                    w_left <= wu_len_r;
                    w_rowlast <= wu_last_r;
                    wu_addr <= wu_addr_inc;
                    if (wu_last_r) begin
                        wu_beat <= 9'd0;
                        wu_row  <= wu_row + 12'd1;
                        // Off 2026-12-22 (size): wu_base <= wu_base_next;  wu_addr <= wu_base_next;
                        wu_gap  <= 1'b1;
                        if (wu_row == uv_rows_m1) wu_active <= 1'b0;
                    end else begin
                        wu_beat <= wu_beat + {4'd0, wu_len_r};
                    end
                end else begin
                    awaddr <= wy_addr;
                    awlen  <= {3'd0, wy_len_r - 5'd1};
                    w_left <= wy_len_r;
                    w_rowlast <= wy_last_r;
                    wy_addr <= wy_addr_inc;
                    if (wy_last_r) begin
                        wy_beat <= 9'd0;
                        wy_row  <= wy_row + 13'd1;
                        // Off 2026-12-22 (size): wy_base <= wy_base_next;  wy_addr <= wy_base_next;
                        wy_gap  <= 1'b1;
                        if (wy_row == rows_m1) wy_active <= 1'b0;
                    end else begin
                        wy_beat <= wy_beat + {4'd0, wy_len_r};
                    end
                end
            end
            if (s_fire) begin
                w_left <= w_left - 5'd1;
                if (w_left == 5'd1) w_data <= 1'b0;
            end
            bcnt <= bcnt + ((awvalid & awready) ? 6'd1 : 6'd0) - (bvalid ? 6'd1 : 6'd0);
            if (bvalid & bresp[1]) err_p <= 1'b1;

            //done: everything read, converted, written and acknowledged (registered, 1 cycle late)
            idle_r <= busy & ~rd_active & ~px_active & ~wy_active & ~wu_active & ~w_data & ~awvalid & ~arvalid &
                      ~wo_v & ~wb_v & (bcnt == 6'd0) & ~bvalid & pipe_empty & (rcred == 11'd0) & ~r_v &
                      ~(start & ~busy) & ~abort & ~aborting;
            if (busy & idle_r & ~abort & ~aborting) begin
                busy   <= 1'b0;
                done_p <= 1'b1;
                idle_r <= 1'b0;
            end

            //abort (after everything above: it overrides a start or a burst request of the same cycle, whose AR /
            //AW still goes out and is waited for like the earlier ones)
            if (abort & (busy | start)) begin
                aborting  <= 1'b1;
                rd_active <= 1'b0; px_active <= 1'b0; wy_active <= 1'b0; wu_active <= 1'b0;
            end
            abort_idle_r <= aborting & ~w_data & ~awvalid & ~arvalid & ~wo_v & ~wb_v & (bcnt == 6'd0) & ~bvalid &
                            pipe_empty & (rcred == 11'd0) & ~r_v & ~rf_valid;
            if (aborting & abort_idle_r) begin
                aborting     <= 1'b0;
                abort_idle_r <= 1'b0;
                busy         <= 1'b0;
                flush        <= 1'b1;       //what the pipeline still pushed into the Y / UV FIFOs
                y_occ        <= 10'd0;
                uv_occ       <= 10'd0;
            end
        end
    end

endmodule

//First-word-fall-through FIFO: block RAM with a 1-cycle read and a 2-entry output buffer, one word per cycle.
//No full flag: the writer keeps count (credits) and never overfills it.
module r2n_fifo #
(
    parameter W  = 128,
    parameter AW = 9
)
(
    input  wire         clk,
    input  wire         rst,
    input  wire         wr_en,
    input  wire [W-1:0] din,
    input  wire         rd_en,
    output wire [W-1:0] dout,
    output wire         valid
);
    (* ram_style = "block" *) reg [W-1:0] mem [0:(1<<AW)-1];
    reg [AW:0]  wp, rp;
    // Off 2026-12-21 (size): a 2-entry output buffer behind the RAM, i.e. two W-bit registers with a multiplexer
    // each per FIFO (146 LUTs and 288 flip-flops at W = 144). rd_en comes from registers alone (the core's W skid
    // buffer registers the ready), so the two read stages below with a load enable each do the same.
    //reg [W-1:0] rdat, q0, q1;
    //reg         m_v, v0, v1;
    //
    //wire pop   = rd_en & v0;
    //wire fetch = (wp != rp) & (({1'b0, v0} + {1'b0, v1} + {1'b0, m_v}) <= (pop ? 2'd2 : 2'd1));
    //
    //assign dout  = q0;
    //assign valid = v0;
    //
    //always @(posedge clk) begin
    //    if (wr_en) mem[wp[AW-1:0]] <= din;
    //    if (fetch) rdat <= mem[rp[AW-1:0]];
    //end
    //
    //always @(posedge clk) begin
    //    if (rst) begin
    //        wp <= 0; rp <= 0; m_v <= 1'b0; v0 <= 1'b0; v1 <= 1'b0;
    //    end else begin
    //        if (wr_en) wp <= wp + 1'b1;
    //        if (fetch) rp <= rp + 1'b1;
    //        m_v <= fetch;
    //        case ({pop, m_v})
    //            2'b01: if (!v0) begin q0 <= rdat; v0 <= 1'b1; end
    //                   else     begin q1 <= rdat; v1 <= 1'b1; end
    //            2'b10: begin q0 <= q1; v0 <= v1; v1 <= 1'b0; end
    //            2'b11: if (v1) begin q0 <= q1; q1 <= rdat; end
    //                   else    begin q0 <= rdat; end
    //            default: ;
    //        endcase
    //    end
    //end
    // 2026-12-21: read stage a = the RAM's read latch, b = its output register (dout); a word moves on when the
    // stage in front of it is free or is being read. One word per clock, the first one 3 clocks after its write.
    reg [W-1:0] a_d, b_d;
    reg         a_v, b_v;
    wire        pop    = rd_en & b_v;
    wire        load_b = a_v & (~b_v | pop);
    wire        load_a = (wp != rp) & (~a_v | load_b);

    assign dout  = b_d;
    assign valid = b_v;

    always @(posedge clk) begin
        if (wr_en)  mem[wp[AW-1:0]] <= din;
        if (load_a) a_d <= mem[rp[AW-1:0]];
        if (load_b) b_d <= a_d;
    end

    always @(posedge clk) begin
        if (rst) begin
            wp <= 0; rp <= 0; a_v <= 1'b0; b_v <= 1'b0;
        end else begin
            if (wr_en) wp <= wp + 1'b1;
            if (load_a) begin rp <= rp + 1'b1; a_v <= 1'b1; end
            else if (load_b) a_v <= 1'b0;
            if (load_b)   b_v <= 1'b1;
            else if (pop) b_v <= 1'b0;
        end
    end
endmodule
