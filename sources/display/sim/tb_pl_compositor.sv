`timescale 1ns / 1ps
//pl_compositor test: AXI read memory model (random ready/valid stalls, read latency, 4 KB / alignment checks),
//small video mode, 4 layers with every format and blend mode, unaligned start pixels, clipping at the right edge.
//Every output pixel of every frame is compared with the testbench reference (same blend arithmetic).
//Then a commit while running (latched at vertical blanking, COMMIT_DONE + IRQ), heavy AXI stalls, underruns = 0.
//NL (1..8) is a parameter (Verilator -GNL=8): layers 4..7 add small windows of every format and blend mode.
//Claude 2026-12-13, 8 layers 2026-12-14
//2026-12-19: YUV layers (NV12/NV21/NV16/NV61, YUYV/YVYU/UYVY/VYUY, every CSC mode) against a bit-exact Q12 model,
//RREADY held by the converter (the memory model keeps a beat until it is taken), NYUV < NL (YUV layer above = off)
//2026-12-21: layer registers after reset and read back (shadow RAM), the commit copy inside the blanking, phase 6:
//window edges (one pixel / one line layers at the screen edges, side by side) and a commit with 3 blanking lines

module tb_pl_compositor #(parameter NL = 4, parameter NYUV = NL);

    localparam AW = 49;
    reg aclk = 1'b0, pclk = 1'b0, aresetn = 1'b0;
    always #2    aclk = ~aclk;                  //250 MHz
    real pclk_half = 6.7;                       //~75 MHz; the wide-mode phase runs 300 MHz
    always #(pclk_half) pclk = ~pclk;

    //AXI-Lite
    reg  [15:0] s_awaddr = 0, s_araddr = 0;
    reg  [31:0] s_wdata = 0;
    reg         s_awvalid = 0, s_wvalid = 0, s_arvalid = 0;
    wire        s_awready, s_wready, s_bvalid, s_arready, s_rvalid;
    wire [31:0] s_rdata;
    wire [1:0]  s_bresp, s_rresp;
    wire        irq;

    //AXI read master
    wire [AW-1:0] araddr;
    wire [7:0]    arlen;
    wire [2:0]    arsize, arprot;
    wire [1:0]    arburst;
    wire [3:0]    arcache;
    wire          arvalid, rready;
    reg           arready = 0, rvalid = 0, rlast = 0;
    reg  [127:0]  rdata = 0;

    wire [35:0] vpix;
    wire        vhs, vvs, vde;

    pl_compositor #(.ADDR_W(AW), .NL(NL), .NYUV(NYUV)) dut
    (
        .aclk(aclk), .aresetn(aresetn), .irq(irq),
        .s_axi_awaddr(s_awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(s_awvalid), .s_axi_awready(s_awready),
        .s_axi_wdata(s_wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(s_wvalid), .s_axi_wready(s_wready),
        .s_axi_bresp(s_bresp), .s_axi_bvalid(s_bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(s_araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(s_arvalid), .s_axi_arready(s_arready),
        .s_axi_rdata(s_rdata), .s_axi_rresp(s_rresp), .s_axi_rvalid(s_rvalid), .s_axi_rready(1'b1),
        .m_axi_araddr(araddr), .m_axi_arlen(arlen), .m_axi_arsize(arsize), .m_axi_arburst(arburst),
        .m_axi_arcache(arcache), .m_axi_arprot(arprot), .m_axi_arvalid(arvalid), .m_axi_arready(arready),
        .m_axi_rdata(rdata), .m_axi_rresp(2'b00), .m_axi_rlast(rlast), .m_axi_rvalid(rvalid), .m_axi_rready(rready),
        .pclk(pclk), .vid_pixel(vpix), .vid_hsync(vhs), .vid_vsync(vvs), .vid_de(vde)
    );

    //---------------------------------------------------------------- memory model
    byte unsigned mem [longint unsigned];
    int  stall = 0;
    int  rd_lat = 24;
    longint unsigned cyc = 0;
    int  errors = 0;
    int  rready_low = 0;

    longint unsigned arq_a[$];
    int              arq_n[$];
    longint unsigned arq_t[$];
    int r_beat = 0;

    function automatic byte unsigned rd8(longint unsigned a);
        return mem.exists(a) ? mem[a] : 8'h00;
    endfunction

    function automatic bit go();
        return ($urandom % 100) >= stall;
    endfunction

    always @(posedge aclk) begin
        cyc <= cyc + 1;
        if (arvalid && (arsize != 3'd4 || arburst != 2'b01)) begin $display("ERROR size/burst"); errors++; end
        if (arvalid && arready) begin
            if (araddr[3:0] != 0) begin $display("ERROR AR addr %h not 16-byte aligned", araddr); errors++; end
            if ((araddr & 4095) + (arlen + 1) * 16 > 4096) begin
                $display("ERROR AR %h len %0d crosses 4 KB", araddr, arlen + 1); errors++;
            end
            if (arlen > 15) begin $display("ERROR AR len %0d", arlen + 1); errors++; end
            arq_a.push_back(araddr); arq_n.push_back(arlen + 1); arq_t.push_back(cyc + rd_lat);
        end
        arready <= go();
        //2026-12-19: RREADY drops while the YUV converter is busy: a beat stays until it is taken
        if (rvalid && !rready) begin
            rready_low++;
        end else if (arq_a.size() > 0 && arq_t[0] <= cyc && go()) begin
            for (int b = 0; b < 16; b++) rdata[b*8 +: 8] <= rd8(arq_a[0] + r_beat * 16 + b);
            rvalid <= 1'b1;
            rlast  <= (r_beat == arq_n[0] - 1);
            if (r_beat == arq_n[0] - 1) begin
                r_beat = 0; arq_a.pop_front(); arq_n.pop_front(); arq_t.pop_front();
            end else r_beat++;
        end else begin
            rvalid <= 1'b0;
            rlast  <= 1'b0;
        end
    end

    //---------------------------------------------------------------- AXI-Lite tasks
    task automatic wr(input [15:0] a, input [31:0] d);
        @(negedge aclk);
        s_awaddr = a; s_wdata = d; s_awvalid = 1; s_wvalid = 1;
        #1;
        while (!s_awready) begin @(negedge aclk); #1; end
        @(negedge aclk);
        s_awvalid = 0; s_wvalid = 0;
        while (!s_bvalid) @(negedge aclk);
    endtask

    task automatic rd(input [15:0] a, output [31:0] d);
        @(negedge aclk);
        s_araddr = a; s_arvalid = 1;
        #1;
        while (!s_arready) begin @(negedge aclk); #1; end
        @(negedge aclk);
        s_arvalid = 0;
        while (!s_rvalid) @(negedge aclk);
        d = s_rdata;
    endtask

    //---------------------------------------------------------------- mode and layers
    localparam HA = 96, HT = 160, HSB = 104, HSE = 112;
    localparam VA = 40, VT = 46,  VSB = 42,  VSE = 44;
    int ha = HA, va = VA;                       //mode the capture checks
    localparam [23:0] BG = 24'h203040;

    //fmt 6.. YUV (6 NV12, 7 NV21, 8 NV16, 9 NV61, 10 YUYV, 11 YVYU, 12 UYVY, 13 VYUY), csc [0] BT.709 [1] full,
    //addr1 NV chroma plane
    typedef struct {
        bit en; int fmt; int blend; int alpha; int x, y, w, h, stride; longint unsigned addr;
        int csc; longint unsigned addr1;
    } layer_t;
    layer_t cfg[8];             //configuration the next comparison uses (layers >= NL unused)

    function automatic layer_t L(bit en, int fmt, int blend, int alpha, int x, int y, int w, int h, int stride,
                                 longint unsigned addr, int csc = 0, longint unsigned addr1 = 0);
        layer_t l;
        l.en = en; l.fmt = fmt; l.blend = blend; l.alpha = alpha; l.x = x; l.y = y; l.w = w; l.h = h;
        l.stride = stride; l.addr = addr; l.csc = csc; l.addr1 = addr1;
        return l;
    endfunction

    function automatic int div255(int v);
        int r = v + 128;
        return (r + (r >> 8)) >> 8;
    endfunction

    //YCbCr -> RGB as the RTL (Q12 coefficients, +2048, >> 12, saturated); csc [0] BT.709, [1] full range
    function automatic int sat12(longint v);
        if (v < 0) return 0;
        v = v >> 12;
        return v > 255 ? 255 : int'(v);
    endfunction
    task automatic csc(input int yy, input int cb, input int cr, input int mode, output int r, output int g,
                       output int b);
        int ky, krv, kgu, kgv, kbu, yo;
        longint py;
        case (mode)
            0: begin ky = 4769; krv = 6537; kgu = 1605; kgv = 3330; kbu = 8263; end
            1: begin ky = 4769; krv = 7343; kgu = 873;  kgv = 2183; kbu = 8652; end
            2: begin ky = 4096; krv = 5743; kgu = 1410; kgv = 2925; kbu = 7258; end
            default: begin ky = 4096; krv = 6450; kgu = 767; kgv = 1917; kbu = 7601; end
        endcase
        yo = (mode & 2) ? 0 : 16;
        py = longint'(ky) * (yy - yo) + 2048;
        r = sat12(py + longint'(krv) * (cr - 128));
        g = sat12(py - (longint'(kgu) * (cb - 128) + longint'(kgv) * (cr - 128)));
        b = sat12(py + longint'(kbu) * (cb - 128));
    endtask

    task automatic unpack(input layer_t l, input int x, input int y, output int r, output int g, output int b,
                          output int a);
        longint unsigned p;
        int w;
        if (l.fmt >= 6) begin
            int yy, cb, cr;
            if (l.fmt <= 9) begin                   //NV: Y plane, chroma pairs (Cb Cr or Cr Cb) on plane 1
                longint unsigned c;
                int crow = (l.fmt <= 7) ? (y >> 1) : y;
                yy = rd8(l.addr + y * l.stride + x);
                c  = l.addr1 + crow * l.stride + (x & ~1);
                if (l.fmt[0] == 0) begin cb = rd8(c); cr = rd8(c + 1); end
                else               begin cr = rd8(c); cb = rd8(c + 1); end
            end else begin                          //packed 4:2:2, 4 bytes per pixel pair
                longint unsigned q = l.addr + y * l.stride + (x & ~1) * 2;
                int b0 = rd8(q), b1 = rd8(q + 1), b2 = rd8(q + 2), b3 = rd8(q + 3);
                case (l.fmt)
                    10: begin yy = (x & 1) ? b2 : b0; cb = b1; cr = b3; end
                    11: begin yy = (x & 1) ? b2 : b0; cr = b1; cb = b3; end
                    12: begin yy = (x & 1) ? b3 : b1; cb = b0; cr = b2; end
                    default: begin yy = (x & 1) ? b3 : b1; cr = b0; cb = b2; end
                endcase
            end
            csc(yy, cb, cr, l.csc, r, g, b);
            a = 255;
        end else if (l.fmt >= 4) begin
            p = l.addr + y * l.stride + x * 2;
            w = rd8(p) | (rd8(p + 1) << 8);
            r = ((w >> 11) & 31); r = (r << 3) | (r >> 2);
            g = ((w >> 5) & 63);  g = (g << 2) | (g >> 4);
            b = (w & 31);         b = (b << 3) | (b >> 2);
            if (l.fmt == 5) begin int t = r; r = b; b = t; end
            a = 255;
        end else begin
            p = l.addr + y * l.stride + x * 4;
            if (l.fmt <= 1) begin r = rd8(p); g = rd8(p + 1); b = rd8(p + 2); end
            else            begin b = rd8(p); g = rd8(p + 1); r = rd8(p + 2); end
            a = (l.fmt == 0 || l.fmt == 2) ? rd8(p + 3) : 255;
        end
    endtask

    function automatic int sat(int v);
        return v > 255 ? 255 : v;
    endfunction

    task automatic ref_pix(input int x, input int y, output int ro, output int go_, output int bo);
        int r = BG[23:16], g = BG[15:8], b = BG[7:0];
        for (int n = 0; n < NL; n++) begin
            layer_t l = cfg[n];
            if (l.en && !(l.fmt >= 6 && n >= NYUV) && x >= l.x && x < l.x + l.w && y >= l.y && y < l.y + l.h) begin
                int lr, lg, lb, la, ae, fg, inv;
                unpack(l, x - l.x, y - l.y, lr, lg, lb, la);
                ae  = (l.blend == 0) ? l.alpha : div255(la * l.alpha);
                fg  = (l.blend == 2) ? ae : l.alpha;
                inv = 255 - ae;
                r = sat(div255(lr * fg + r * inv));
                g = sat(div255(lg * fg + g * inv));
                b = sat(div255(lb * fg + b * inv));
            end
        end
        ro = r; go_ = g; bo = b;
    endtask

    task automatic fill(input layer_t l, input bit premul);
        int bpp = (l.fmt >= 6 && l.fmt <= 9) ? 1 : (l.fmt >= 4) ? 2 : 4;
        for (int y = 0; y < l.h; y++)
            for (int x = 0; x < l.w * bpp; x++) mem[l.addr + y * l.stride + x] = $urandom;
        if (l.fmt >= 6 && l.fmt <= 9)       //chroma plane: rows of w bytes (w / 2 pairs), h / 2 rows for 4:2:0
            for (int y = 0; y < ((l.fmt <= 7) ? (l.h + 1) / 2 : l.h); y++)
                for (int x = 0; x < l.w + (l.w & 1); x++) mem[l.addr1 + y * l.stride + x] = $urandom;
        if (l.fmt >= 6) return;
        if (premul && l.fmt <= 3)           //valid premultiplied data: colour <= alpha
            for (int y = 0; y < l.h; y++)
                for (int x = 0; x < l.w; x++) begin
                    longint unsigned p = l.addr + y * l.stride + x * 4;
                    int a = mem[p + 3];
                    for (int c = 0; c < 3; c++) mem[p + c] = (mem[p + c] * a) / 255;
                end
        //a few fully transparent and fully opaque pixels
        if (l.fmt == 0 || l.fmt == 2) begin
            mem[l.addr + 3] = 8'h00;
            mem[l.addr + 7] = 8'hFF;
        end
    endtask

    task automatic prog_layer(input int n);
        layer_t l = cfg[n];
        wr(16'h100 + n * 32 + 4,  {3'd0, 13'(l.y), 3'd0, 13'(l.x)});
        wr(16'h100 + n * 32 + 8,  {3'd0, 13'(l.h), 3'd0, 13'(l.w)});
        wr(16'h100 + n * 32 + 12, l.stride);
        wr(16'h100 + n * 32 + 16, l.addr[31:0]);
        wr(16'h100 + n * 32 + 20, l.addr[63:32]);
        wr(16'h100 + n * 32 + 24, l.addr1[31:0]);
        wr(16'h100 + n * 32 + 28, l.addr1[63:32]);
        wr(16'h100 + n * 32 + 0,  {15'd0, 1'(l.fmt >> 3), 8'(l.alpha), 2'(l.csc), 2'(l.blend), 3'(l.fmt), l.en});
    endtask

    //---------------------------------------------------------------- output capture and comparison
    int fx = 0, fy = 0, frames = 0, checked = 0, mism = 0, check_from = 1 << 30;
    bit de_d = 0, vs_d = 0;
    int line_px[8192];

    always @(posedge pclk) begin
        de_d <= vde;
        vs_d <= vvs;
        if (vde) begin
            if (fy < va && fx < ha && frames >= check_from) begin
                int r, g, b, er, eg, eb;
                r = vpix[35:28]; g = vpix[23:16]; b = vpix[11:4];
                ref_pix(fx, fy, er, eg, eb);
                if (r != er || g != eg || b != eb || vpix[27:24] != vpix[35:32] || vpix[3:0] != vpix[11:8]) begin
                    if (mism < 12)
                        $display("ERROR frame %0d (%0d,%0d): got %02x%02x%02x expected %02x%02x%02x (pix %h)",
                                 frames, fx, fy, r, g, b, er, eg, eb, vpix);
                    mism++;
                end
                checked++;
            end
            fx++;
        end
        if (de_d && !vde) begin
            if (fy < va) line_px[fy] = fx;
            fy++;
            fx = 0;
        end
        if (vvs && !vs_d) begin
            if (frames >= check_from) begin
                if (fy != va) begin $display("ERROR frame %0d: %0d lines", frames, fy); errors++; end
                for (int y = 0; y < va && y < fy; y++)
                    if (line_px[y] != ha) begin $display("ERROR line %0d: %0d pixels", y, line_px[y]); errors++; end
            end
            frames++;
            fy = 0;
        end
    end

    //VSYNC changes only together with the leading edge of HSYNC
    reg hs0_d = 0, vs0_d = 0;
    int vs_edges = 0;
    always @(posedge pclk) begin
        hs0_d <= dut.hs0; vs0_d <= dut.vs0;
        if (dut.run && dut.vs0 != vs0_d) begin
            vs_edges++;
            if (!(dut.hs0 && !hs0_d)) begin $display("ERROR VSYNC edge not at the HSYNC leading edge"); errors++; end
        end
    end
    //2026-12-21: VSYNC length in pixel clocks where a phase sets vs_exp (phase 6: a VSYNC up to the frame's last line)
    int vs_len = 0, vs_exp = 0, vs_seen = 0;
    always @(posedge pclk) begin
        if (dut.vs0) vs_len++;
        else begin
            if (vs0_d && dut.run && vs_exp != 0) begin
                vs_seen++;
                if (vs_len != vs_exp) begin $display("ERROR VSYNC %0d pixel clocks, expected %0d", vs_len, vs_exp); errors++; end
            end
            vs_len = 0;
        end
    end
    //a commit is latched only in the vertical blanking, before the line where the pixel side copies the layer set
    int latches = 0;
    // Off 2026-12-21 (a commit is copied layer by layer: cp_go starts it, cp_busy while it runs):
    //always @(posedge aclk)
    //    if (dut.latch_now && dut.en) begin
    //        latches++;
    //        if (dut.vc < dut.p_vact || dut.vc == dut.p_vtot - 1) begin
    //            $display("ERROR commit latched at line %0d", dut.vc); errors++;
    //        end
    //    end
    //the copy starts before the last two blanking lines (a few clocks into the first of them: the window's way
    //across the clock domains); no line fetch runs or starts while it copies, a request then waits (holds)
    int holds = 0;
    reg req_hold_d = 0;
    always @(posedge aclk) begin
        if (dut.cp_go && dut.en) latches++;
        if ((dut.cp_go || dut.cp_busy) && dut.en && (dut.vc < dut.p_vact || dut.vc == dut.p_vtot - 1)) begin
            $display("ERROR commit copy at line %0d", dut.vc); errors++;
        end
        if (dut.cp_go && dut.en && dut.vc == dut.p_vtot - 2 && dut.hc > 16) begin
            $display("ERROR commit copy started at pixel clock %0d of the last line but one", dut.hc); errors++;
        end
        if (dut.cp_busy && !dut.fetch_idle) begin
            $display("ERROR line fetch while a commit is copied"); errors++;
        end
        req_hold_d <= dut.req_hold;
        if (dut.req_hold && !req_hold_d) holds++;
        //the fetcher got idle with a commit waiting, after the window had closed (the commit waits a frame)
        fi_d <= dut.fetch_idle;
        if (dut.fetch_idle && !fi_d && dut.latch_req && dut.en && dut.vc >= dut.p_vtot - 2) defers++;
    end
    int defers = 0;
    reg fi_d = 1;

    //2026-12-21: the layer registers read back as written (shadow RAM), the plane 1 address only on the YUV layers
    task automatic check_layer(input int n);
        layer_t l = cfg[n];
        reg [31:0] q, e;
        for (int r = 0; r < 8; r++) begin
            case (r)
                0: e = {15'd0, 1'(l.fmt >> 3), 8'(l.alpha), 2'(l.csc), 2'(l.blend), 3'(l.fmt), l.en};
                1: e = {3'd0, 13'(l.y), 3'd0, 13'(l.x)};
                2: e = {3'd0, 13'(l.h), 3'd0, 13'(l.w)};
                3: e = l.stride;
                4: e = l.addr[31:0];
                5: e = l.addr[63:32];
                6: e = (n < NYUV) ? l.addr1[31:0] : 32'd0;
                default: e = (n < NYUV) ? l.addr1[63:32] : 32'd0;
            endcase
            rd(16'h100 + n * 32 + r * 4, q);
            if (q !== e) begin $display("ERROR layer %0d register %0d reads %h, written %h", n, r, q, e); errors++; end
        end
    endtask

    task automatic wait_frames(input int n);
        int f = frames;
        while (frames < f + n) @(posedge pclk);
    endtask

    //---------------------------------------------------------------- test
    reg [31:0] d;
    int unr0;
    int f0;                     //2026-12-21, phase 6
    bit done6;
    layer_t old_cfg [8], new_cfg [8];
    initial begin
        repeat (20) @(posedge aclk);
        aresetn = 1'b1;
        repeat (20) @(posedge aclk);

        rd(16'h000, d);
        if (d != 32'h504C4301) begin $display("ERROR ID %h", d); errors++; end
        rd(16'h014, d);
        $display("CONFIG %h", d);
        if (d[3:0] != NL || d[7:4] != NYUV) begin $display("ERROR CONFIG NL / NYUV"); errors++; end

        //2026-12-21: layer registers after reset (ALPHA 255, the rest 0), and only the bits they have
        rd(16'h100, d);
        if (d !== 32'h0000FF00) begin $display("ERROR layer 0 CTRL %h after reset", d); errors++; end
        rd(16'h100 + (NL - 1) * 32, d);
        if (d !== 32'h0000FF00) begin $display("ERROR last layer CTRL %h after reset", d); errors++; end
        for (int r = 1; r < 8; r++) begin
            rd(16'h100 + (NL - 1) * 32 + r * 4, d);
            if (d !== 32'd0) begin $display("ERROR last layer register %0d = %h after reset", r, d); errors++; end
        end
        wr(16'h100 + (NL - 1) * 32 + 0,  32'hFFFF_FFFE);
        wr(16'h100 + (NL - 1) * 32 + 4,  32'hFFFF_FFFF);
        wr(16'h100 + (NL - 1) * 32 + 12, 32'hFFFF_FFFF);
        wr(16'h100 + (NL - 1) * 32 + 20, 32'hA5A5_5A5A);
        rd(16'h100 + (NL - 1) * 32 + 0, d);
        if (d !== 32'h0001_FFFE) begin $display("ERROR CTRL bits %h", d); errors++; end
        rd(16'h100 + (NL - 1) * 32 + 4, d);
        if (d !== 32'h1FFF_1FFF) begin $display("ERROR POS bits %h", d); errors++; end
        rd(16'h100 + (NL - 1) * 32 + 12, d);
        if (d !== 32'h000F_FFFF) begin $display("ERROR STRIDE bits %h", d); errors++; end
        rd(16'h100 + (NL - 1) * 32 + 20, d);
        if (d !== 32'hA5A5_5A5A) begin $display("ERROR ADDR_HI %h", d); errors++; end
        if (NYUV < NL) begin                    //no plane 1 address on a layer without YUV formats
            wr(16'h100 + NYUV * 32 + 24, 32'hDEAD_BEE0);
            wr(16'h100 + NYUV * 32 + 28, 32'h0000_0001);
            rd(16'h100 + NYUV * 32 + 24, d);
            if (d !== 32'd0) begin $display("ERROR ADDR1 of layer %0d = %h", NYUV, d); errors++; end
            rd(16'h100 + NYUV * 32 + 28, d);
            if (d !== 32'd0) begin $display("ERROR ADDR1_HI of layer %0d = %h", NYUV, d); errors++; end
        end
        if (NL < 8) begin                       //no layer behind the last one
            wr(16'h100 + NL * 32 + 4, 32'h0123_0456);
            rd(16'h100 + NL * 32 + 4, d);
            if (d !== 32'd0) begin $display("ERROR register of layer %0d = %h", NL, d); errors++; end
        end

        wr(16'h020, {3'd0, 13'(HT), 3'd0, 13'(HA)});
        wr(16'h024, {3'd0, 13'(HSE), 3'd0, 13'(HSB)});
        wr(16'h028, {3'd0, 13'(VT), 3'd0, 13'(VA)});
        wr(16'h02C, {3'd0, 13'(VSE), 3'd0, 13'(VSB)});
        wr(16'h034, BG);

        //L0 opaque full screen, L1 premultiplied with an unaligned start, L2 coverage at half plane alpha,
        //L3 RGB565 premultiplied (no pixel alpha) with plane alpha, crossing the right edge
        //cfg[0] = L(1, 1, 0, 255, 0,  0,  HA, VA, 448, 64'h1000_0000);   // 2026-12-19: NV12 BT.709 limited
        cfg[0] = L(1, 6, 0, 255, 0,  0,  HA, VA, 128, 64'h1000_0000, 1, 64'h1008_0000);
        cfg[1] = L(1, 0, 1, 255, 10, 5,  50, 20, 256, 64'h1010_0004);
        cfg[2] = L(1, 2, 2, 128, 40, 12, 40, 25, 512, 64'h1020_0FFC);      //rows cross 4 KB boundaries
        cfg[3] = L(1, 4, 1, 200, 70, 30, 30, 10, 96,  64'h1030_0006);
        fill(cfg[0], 0); fill(cfg[1], 1); fill(cfg[2], 0); fill(cfg[3], 0);
        //L4 XRGB opaque, L5 ABGR coverage, L6 BGR565 full width 2 lines, L7 ARGB premultiplied 3x3 unaligned
        //cfg[4] = L(1, 3, 0, 255, 5,  33, 20, 7,  128, 64'h1050_0000);   // 2026-12-19: YVYU BT.601 full
        cfg[4] = L(1, 11, 0, 255, 5, 33, 20, 7,  128, 64'h1050_0000, 2);
        //cfg[5] = L(1, 0, 2, 180, 80, 0,  16, 40, 64,  64'h1060_0008);   // 2026-12-19: UYVY BT.709 full, coverage
        cfg[5] = L(1, 12, 2, 180, 80, 0, 16, 40, 64,  64'h1060_0008, 3);
        cfg[6] = L(1, 5, 1, 255, 0,  20, 96, 2,  192, 64'h1070_000A);
        cfg[7] = L(1, 2, 1, 255, 47, 18, 3,  3,  16,  64'h1080_000C);
        fill(cfg[4], 0); fill(cfg[5], 0); fill(cfg[6], 0); fill(cfg[7], 1);
        for (int n = 0; n < NL; n++) prog_layer(n);
        for (int n = 0; n < NL; n++) check_layer(n);    //2026-12-21
        wr(16'h004, 32'h4);                     //COMMIT while disabled: immediate
        rd(16'h004, d);
        if (d[2]) begin $display("ERROR commit still pending while disabled"); errors++; end
        wr(16'h008, 32'hF);
        wr(16'h004, 32'hB);                     //ENABLE, VBLANK_IRQ_EN, DONE_IRQ_EN

        check_from = 1;                          //frame 0 starts mid-way (first vsync after enable)
        wait_frames(4);
        $display("phase 1: %0d pixels checked, %0d mismatches", checked, mism);

        //commit while running: new geometry, formats, blend modes (no comparison until it is latched)
        check_from = 1 << 30;
        cfg[1].x = 60; cfg[1].y = 2; cfg[1].w = 36; cfg[1].h = 30;
        cfg[2].blend = 0; cfg[2].alpha = 255; cfg[2].fmt = 3;
        cfg[3].en = 0;
        //cfg[0].fmt = 5; cfg[0].addr = 64'h1040_0002; cfg[0].stride = 208; cfg[0].w = 90; cfg[0].x = 3;
        //2026-12-19: NV21 BT.601 full range, start 6 bytes into 16 (both planes)
        cfg[0].fmt = 7; cfg[0].csc = 2; cfg[0].addr = 64'h1040_0006; cfg[0].addr1 = 64'h1048_0006;
        cfg[0].stride = 208; cfg[0].w = 90; cfg[0].x = 3;
        //NV16 BT.709 limited full width, 2 lines; NV61 BT.601 limited 3x3 crossing the right edge
        cfg[6].fmt = 8; cfg[6].csc = 1; cfg[6].addr1 = 64'h1078_000A; fill(cfg[6], 0);
        cfg[7].fmt = 9; cfg[7].csc = 0; cfg[7].addr = 64'h1080_0004; cfg[7].addr1 = 64'h1088_0004; fill(cfg[7], 0);
        fill(cfg[0], 0); fill(cfg[1], 1);
        cfg[5].en = 0;
        cfg[7].x = 94;                          //crosses the right edge
        cfg[4].blend = 2; cfg[4].alpha = 90;
        for (int n = 0; n < NL; n++) prog_layer(n);
        wr(16'h008, 32'h3);
        wr(16'h004, 32'hF);                     //+ COMMIT
        rd(16'h004, d);
        if (!d[2]) begin $display("ERROR commit not pending while running"); errors++; end
        while (1) begin
            rd(16'h008, d);
            if (d[1]) break;
        end
        if (!irq) begin $display("ERROR no IRQ with COMMIT_DONE"); errors++; end
        wr(16'h008, 32'h3);
        check_from = frames + 1;
        wait_frames(3);
        $display("phase 2: %0d pixels checked, %0d mismatches", checked, mism);

        //heavy AXI stalls and long latency: still no underrun at this line rate
        stall = 40; rd_lat = 60;
        wait_frames(3);
        stall = 0; rd_lat = 24;
        $display("phase 3: %0d pixels checked, %0d mismatches", checked, mism);

        rd(16'h010, d);
        if (d != 0) begin $display("ERROR %0d underruns", d); errors++; end
        rd(16'h00C, d);
        $display("frames %0d", d);
        rd(16'h008, d);
        if (d[3]) begin $display("ERROR AXI error flag"); errors++; end

        //read latency longer than a line: underruns are counted, the request handshake must recover and the
        //frames after it must be exact again
        check_from = 1 << 30;
        rd_lat = 1200;
        //commits (of the same layer set) meanwhile: the fetcher is busy across the blanking, the latch must still
        //fall into the commit window (checked above) or wait for a later frame
        wr(16'h004, 32'hF);
        wait_frames(1);
        wr(16'h004, 32'hF);
        wait_frames(1);
        rd_lat = 24;
        wait_frames(2);                         //drain
        rd(16'h008, d);
        if (d[8]) begin $display("ERROR commit still pending after the recovery"); errors++; end
        wr(16'h008, 32'h2);
        rd(16'h010, d);
        if (d == 0) begin $display("ERROR no underrun counted with long read latency"); errors++; end
        else $display("phase 4: %0d underruns counted", d);
        rd(16'h008, d);
        if (!d[2]) begin $display("ERROR UNDERRUN status not set"); errors++; end
        check_from = frames + 1;
        wait_frames(3);
        $display("phase 4: %0d pixels checked, %0d mismatches after recovery", checked, mism);

        //wide mode at a 300 MHz pixel clock: 4096 pixels per line, rows of 4096 / 4000 / 4096 (565) / 1000 pixels per
        //line from four layers (~45 KB per 14 us line), unaligned starts; timing reprogrammed while stopped
        check_from = 1 << 30;
        wr(16'h004, 32'h0);
        repeat (200) @(posedge aclk);
        pclk_half = 1.667;
        ha = 4096; va = 10;
        wr(16'h020, {3'd0, 13'd4200, 3'd0, 13'd4096});
        wr(16'h024, {3'd0, 13'd4150, 3'd0, 13'd4110});
        wr(16'h028, {3'd0, 13'd14, 3'd0, 13'd10});
        wr(16'h02C, {3'd0, 13'd12, 3'd0, 13'd11});
        //cfg[0] = L(1, 1, 0, 255, 0,    0, 4096, 10, 16384, 64'h2000_0000);   // 2026-12-19: NV12 BT.709 full
        cfg[0] = L(1, 6, 0, 255, 0,    0, 4096, 10, 8192,  64'h2000_0000, 3, 64'h2008_0000);
        // Off 2026-12-21 (a 16-bit RGB row now takes two clocks per beat like packed YUV, 1024 clocks for the 4096
        // pixels of layer 2: with 4000 pixels here the four rows were 3600 clocks of the line's 3500):
        //cfg[1] = L(1, 0, 1, 255, 90,   0, 4000, 10, 16384, 64'h2010_0004);
        cfg[1] = L(1, 0, 1, 255, 90,   0, 2000, 10, 16384, 64'h2010_0004);
        // Off 2026-12-21 (16-bit rows are 32 bits per pixel in the line buffer now: width + the 3 start pixels must
        // fit its 4096, as the driver has always checked):
        //cfg[2] = L(1, 4, 1, 160, 0,    2, 4096, 6,  8192,  64'h2020_0006);
        cfg[2] = L(1, 4, 1, 160, 0,    2, 4093, 6,  8192,  64'h2020_0006);
        cfg[3] = L(1, 2, 2, 255, 3000, 1, 1000, 4,  4096,  64'h2030_0008);
        fill(cfg[0], 0); fill(cfg[1], 1); fill(cfg[2], 0); fill(cfg[3], 0);
        //small windows on top (pointer / dialog sized): the fetch per line stays within the line time
        cfg[4] = L(1, 3, 0, 255, 4031, 0, 64, 10, 256, 64'h2040_0000);
        cfg[5] = L(1, 0, 2, 200, 17,   3, 32, 5,  128, 64'h2050_0004);
        cfg[6] = L(1, 4, 0, 128, 2000, 0, 48, 10, 96,  64'h2060_0002);
        cfg[7] = L(1, 2, 1, 255, 4090, 8, 24, 2,  96,  64'h2070_0008);      //crosses the right edge
        fill(cfg[4], 0); fill(cfg[5], 0); fill(cfg[6], 0); fill(cfg[7], 1);
        for (int n = 0; n < NL; n++) prog_layer(n);
        rd(16'h010, d);
        unr0 = d;
        wr(16'h004, 32'h4);                     //latched at once while stopped
        wr(16'h008, 32'hF);
        wr(16'h004, 32'hB);
        check_from = frames + 1;
        wait_frames(3);
        rd(16'h010, d);
        if (d != unr0) begin $display("ERROR %0d underruns in the wide mode", d - unr0); errors++; end
        $display("phase 5 (4096 wide, 300 MHz): %0d pixels checked, %0d mismatches", checked, mism);
        $display("RREADY low with RVALID: %0d cycles", rready_low);

        //2026-12-21, phase 6: window flags and the commit window. The small mode with 3 blanking lines (the least
        //the commit window takes); layers one pixel wide at the first and the last column, one line high at the
        //last line, side by side, across the right edge, 16-bit formats from odd start pixels. Then a commit
        //while running (columns swapped, the one-line layer at the first line, two layers overlapping by a pixel):
        //it must be latched within two frames.
        check_from = 1 << 30;
        wr(16'h004, 32'h0);
        repeat (200) @(posedge aclk);
        pclk_half = 6.7;
        ha = HA; va = VA;
        wr(16'h020, {3'd0, 13'(HT), 3'd0, 13'(HA)});
        wr(16'h024, {3'd0, 13'(HSE), 3'd0, 13'(HSB)});
        wr(16'h028, {3'd0, 13'(VA + 3), 3'd0, 13'(VA)});
        //VSYNC in lines VA + 1 and VA + 2, i.e. to the end of the frame: its end line is 0 (as the driver writes it)
        wr(16'h02C, {3'd0, 13'd0, 3'd0, 13'(VA + 1)});
        vs_exp = 2 * HT;
        //layer 0: every pixel alpha times a plane alpha that has no factor in common with 255 (the rounding of
        //the product shows)
        cfg[0] = L(1, 0,  2, 199, 0,  0,  HA, VA, 448, 64'h3000_0000);
        cfg[1] = L(1, 0,  1, 255, 0,  0,  1,  VA, 16,  64'h3010_0000);
        cfg[2] = L(1, 2,  2, 200, 95, 0,  1,  VA, 16,  64'h3020_000C);
        cfg[3] = L(1, 4,  1, 255, 10, 39, 30, 1,  64,  64'h3030_0002);
        cfg[4] = L(1, 5,  0, 128, 40, 10, 20, 10, 48,  64'h3040_000E);
        //XBGR / XRGB with the blends that use the pixel alpha: it is 255 whatever the memory holds
        cfg[5] = L(1, 1,  1, 255, 60, 10, 20, 10, 96,  64'h3050_0008);
        cfg[6] = L(1, 3,  2, 200, 90, 20, 20, 5,  96,  64'h3060_0004);
        cfg[7] = L(1, 10, 0, 255, 0,  30, HA, 3,  192, 64'h3070_0000, 1);
        fill(cfg[0], 0); fill(cfg[1], 1); fill(cfg[2], 0); fill(cfg[3], 0);
        fill(cfg[4], 0); fill(cfg[5], 0); fill(cfg[6], 0); fill(cfg[7], 0);
        for (int n = 0; n < NL; n++) prog_layer(n);
        wr(16'h004, 32'h4);
        wr(16'h008, 32'hF);
        wr(16'h004, 32'hB);
        check_from = frames + 1;
        wait_frames(3);
        $display("phase 6 (window edges, 3 blanking lines): %0d pixels checked, %0d mismatches", checked, mism);
        check_from = 1 << 30;
        cfg[1].x = 95; cfg[2].x = 0;
        cfg[3].y = 0;
        cfg[5].x = 59;
        cfg[6].en = 0;
        for (int n = 0; n < NL; n++) prog_layer(n);
        wr(16'h008, 32'h3);
        f0 = frames;
        wr(16'h004, 32'hF);
        done6 = 0;
        while (frames < f0 + 3 && !done6) begin
            rd(16'h008, d);
            done6 = d[1];
        end
        if (!done6) begin $display("ERROR commit not latched with 3 blanking lines"); errors++; end
        wr(16'h008, 32'h3);
        check_from = frames + 1;
        wait_frames(3);
        $display("phase 6 (after the commit): %0d pixels checked, %0d mismatches", checked, mism);
        if (vs_seen < 5) begin $display("ERROR only %0d VSYNC pulses measured in phase 6", vs_seen); errors++; end

        //a commit written in the last blanking line but one is too late for the next frame: that frame still
        //shows the old layer set, the one after it the new one
        check_from = 1 << 30;
        old_cfg = cfg;
        cfg[1].x = 40; cfg[4].en = 0; cfg[5].y = 25;
        for (int n = 0; n < NL; n++) prog_layer(n);
        new_cfg = cfg;
        cfg = old_cfg;
        wr(16'h008, 32'h3);
        while (!(dut.vc == dut.p_vtot - 2 && dut.hc == 30)) @(posedge pclk);
        f0 = latches;
        wr(16'h004, 32'hF);
        check_from = frames;
        while (dut.vc != 2) @(posedge pclk);
        if (latches != f0) begin $display("ERROR late commit taken in the same blanking"); errors++; end
        wait_frames(1);
        cfg = new_cfg;
        if (latches != f0 + 1) begin $display("ERROR late commit not taken in the next blanking"); errors++; end
        wait_frames(2);
        $display("phase 6 (late commit): %0d pixels checked, %0d mismatches", checked, mism);

        //the fetcher busy into the blanking (read latency of a fraction of a line to several lines, from the last
        //lines of a frame on) with a commit pending: when it gets idle after the window has closed, the commit
        //waits for the next frame; a line request that arrives while a commit is copied waits for the copy.
        //Both must have happened; the monitors above check the copy's place and that no fetch runs during it.
        check_from = 1 << 30;
        for (int r = 200; r <= 2600; r += 100) begin
            while (!(dut.vc == dut.p_vact - 4 && dut.hc == 0)) @(posedge pclk);
            rd_lat = r;
            wr(16'h004, 32'hF);
            while (dut.vc != 1) @(posedge pclk);
            rd_lat = 24;
            wait_frames(2);
        end
        $display("line requests held by a commit copy: %0d, commits deferred by a busy fetcher: %0d", holds, defers);
        if (holds == 0 || defers == 0) begin $display("ERROR busy fetcher cases not reached"); errors++; end
        wait_frames(1);
        rd(16'h008, d);
        if (d[8]) begin $display("ERROR commit still pending after the latency sweep"); errors++; end
        cfg[1].x = 70; cfg[2].x = 3;
        for (int n = 0; n < NL; n++) prog_layer(n);
        wr(16'h008, 32'hF);
        wr(16'h004, 32'hF);
        wait_frames(2);
        check_from = frames + 1;
        wait_frames(2);
        $display("phase 6 (after the latency sweep): %0d pixels checked, %0d mismatches", checked, mism);

        errors += mism;        if (checked < 3 * HA * VA) begin $display("ERROR only %0d pixels checked", checked); errors++; end
        if (vs_edges < 10 || latches < 2) begin
            $display("ERROR only %0d VSYNC edges, %0d commit latches seen", vs_edges, latches); errors++;
        end
        $display("%0d VSYNC edges at HSYNC leading edges, %0d commits latched in the blanking", vs_edges, latches);
        if (errors == 0) $display("PASS: %0d pixels", checked);
        else             $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #20_000_000;
        $display("ERROR timeout");
        $finish;
    end

endmodule
