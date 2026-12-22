# d9isp_top: the whole d9ISP pipeline as one module

`sources/isp/d9isp_top.v` puts one camera pipeline behind one AXI4-Lite register port. The input is the D-PHY PPI,
or a raw AXI4-Stream. The output is frames in memory over one AXI4 master, or an RGB AXI4-Stream:

    PPI -> d9isp_csi2rx -> d9isp_dpc -> d9isp_lsc -> d9isp_bnr -> d9isp_awb -> d9isp_ae -> d9isp_demosaic ->
    d9isp_ccm -> d9isp_gamma -> d9isp_sharp -> d9isp_scaler -> d9isp_frmbuf_wr -> AXI4 128-bit

It is the form to take d9ISP into another design: one Verilog top with its file list (`sources/isp/d9isp_top.f`), one
constraint file (`constraints/d9isp_top.tcl`), or a Vivado IP (`scripts/package_d9isp_top.tcl`). In this repository
`create_project.tcl` builds the KV260 pipelines with it when `D9ISP_TOP` is set (see "This design" below).

## Parameters

| Parameter | Default | Meaning |
|---|---|---|
| PPC | 2 | pixels per clock: 2 or 4 (1 only without the writer) |
| LANES | 4 | D-PHY data lanes wired: 1, 2 or 4 |
| OBPC | 10 | bits per colour after the gamma LUT: 10 or 8 |
| MAX_COLS | 5120 | longest line in pixels (line buffers of DPC, BNR, demosaic, sharpening, scaler) |
| URAM | 1 | line buffers in UltraRAM (0: block RAM) |
| CSI_AW | 12 | receiver line buffer: 2^CSI_AW words of 4 pixels |
| HAS_CSI2RX, HAS_DPC, HAS_LSC, HAS_BNR, HAS_SHARP, HAS_FRMBUF | 1 | 0 leaves the block out; its register window then answers DECERR |
| HAS_RGBX10 | 1 | writer: XR30 (10-bit RGB) memory format |
| ISP_ASYNC, MEM_ASYNC, MEM_LITE_ASYNC | 0 | clock crossings, see "Clocks" |
| BAYER_DEFAULT | 0 | CFA phase out of reset (AWB, demosaic): 0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR |
| AE_LINES_MAX_DEFAULT, AE_LINES_DEFAULT, AE_AGAIN_MAX_DEFAULT | 3149, 3118, 0x1F00 | AE limits out of reset (the d9isp-ae driver sets the sensor's) |
| DPC_FLUSH_DEFAULT, BNR_FLUSH_DEFAULT, SHARP_FLUSH_DEFAULT | 16384, 32768, 98304 | idle clocks that end a frame (FLUSH registers, docs/ISP_DPC.md etc.) |
| MEM_FIFO_AW | 5 | stream FIFO in front of the writer with MEM_ASYNC: 2^MEM_FIFO_AW beats |
| HAS_SUB_OUT | 1 | scaler YUV 4:2:2 / 4:2:0 out (`d9isp_scaler` `OUT422`): the writer's NV12 / NV16 / YUYV / UYVY reachable; INFO [23] (2026-12-19, docs/ANDROID_FORMATS_PLAN.md) |
| MEM_ADDR_W | 49 | writer address bits used, 33..64 (ZynqMP HP / HPC ports: 49); the rest of the 64-bit `m_axi_mm_video` address is 0 (2026-12-19, see ISP_FRMBUF.md) |
| RTW, OTW | derived | raw and RGB TDATA widths; set them along with PPC / OBPC in a block design (it does not re-derive them) |

`HAS_CSI2RX 0` takes the raw stream from `s_axis_raw_*` (RAW10, pixel k in bits [10k+9:10k], TUSER start of frame,
TLAST end of line). `HAS_FRMBUF 0` sends the scaler's output to `m_axis_video_*` (pixel k = {R, B, G}, OBPC bits each).

## Clocks and resets

| Clock | Drives |
|---|---|
| s_axi_aclk | register port, the receiver's register side, the D-PHY register pass-through, the info block |
| isp_clk | the receiver's video side and every pixel block (DPC .. scaler) |
| mem_clk | frame buffer writer and its AXI4 master |
| rxbyteclkhs, dphy_clk | from the D-PHY: byte clock and core clock (200 MHz) for the receiver |

- **ISP_ASYNC**: `isp_clk` is not `s_axi_aclk`. The registers of the pixel blocks are reached through an AXI4-Lite
  clock crossing (`d9isp_axil_cdc`, toggle handshake, one transaction at a time).
- **MEM_ASYNC**: `mem_clk` is not `isp_clk`. An asynchronous stream FIFO (`d9isp_axis_cdc`) sits in front of the writer.
- **MEM_LITE_ASYNC**: `mem_clk` is not `s_axi_aclk`. The writer's registers get their own AXI4-Lite crossing.
- With all three 0 the three clocks are one net.
- ISP_ASYNC and MEM_LITE_ASYNC 1 with MEM_ASYNC 0: `isp_clk` and `mem_clk` are one net, the register port has its
  own clock (the KV260 design since 2026-12-22: registers 200 MHz, pipeline and writer 333.333 MHz).

`constraints/d9isp_top.tcl` constrains the crossings: max delay, datapath only, the shorter of the two periods. Add it
as an implementation-only Tcl constraint file. The receiver's own crossings are in `constraints/kria_isp_csi2rx.tcl`.
Both find a crossing cell's clocks from the clock pins of its own registers, not from its port names (the ports have
other names inside d9isp_top than in the single cores). d9isp_top.tcl also covers the paths that start in
`d9isp_axil_cdc`'s hold registers: the block's register file reads them after the toggle. Check with
`report_clock_interaction`: no "unsafe" pair should remain.

Resets: `s_axi_aresetn`, `isp_aresetn` and `mem_aresetn` are active low, synchronous to their clocks, and cover every
block of that domain. `dmsc_resetn`, `gamma_resetn`, `scaler_resetn` and `fb_resetn` are the resets that the Linux
drivers of those four cores drive (`reset-gpios`). They are ANDed with the domain reset inside. Tie them to 1 when
unused. `dphy_core_rst` (output, active high) goes to the D-PHY's `core_rst`.

Register access timeout (review R22): a block that does not answer gets SLVERR instead of hanging the register port.
This covers a block held in its reset (`*_resetn` low), or one reset under an access, which loses its answer. The pixel
block decoder waits 2^REG_TO_W isp_clk clocks (default 16: 164 us at 400 MHz). The crossings wait 2^(REG_TO_W+1) clocks
of their master side (the writer's crossing covers `fb_resetn`). The register port decoder waits 2^(REG_TO_W+2)
s_axi_aclk clocks (the writer without a crossing, the receiver, the D-PHY). The inner timeouts answer first while
s_axi_aclk is at most twice isp_clk and mem_clk. A crossing whose master side is reset under an access answers SLVERR at
once. The request is withdrawn on a timeout; a block that answers after that has its late answer taken as the answer
of its next access (a block answers within a few clocks or never). On the A53 a SLVERR read is a synchronous external
abort (kernel oops) and a SLVERR write an SError: an error with a message instead of a frozen system. 0x2010 says which
register port decoder port timed out. `REG_TO_W = 0` switches the timeouts off.

## Register map

One 1 MB window (20-bit addresses); each block keeps its own map (docs/ISP_*.md):

| Offset | Block | Offset | Block |
|---|---|---|---|
| 0x00000 | d9isp_csi2rx (docs/ISP_CSI2RX.md) | 0x60000 | d9isp_demosaic |
| 0x01000 | D-PHY registers (passed through to `m_axi_dphy`) | 0x70000 | d9isp_ccm |
| 0x02000 | top information (below) | 0x80000 | d9isp_gamma |
| 0x10000 | d9isp_dpc | 0x90000 | d9isp_sharp |
| 0x20000 | d9isp_lsc (registers, gain table 0x4000..) | 0xA0000 | d9isp_frmbuf_wr |
| 0x30000 | d9isp_bnr | 0xC0000 | d9isp_scaler, 256 KB (H 0xC0000, GPIO 0xD0000, V 0xE0000) |
| 0x40000 | d9isp_awb | | |
| 0x50000 | d9isp_ae | | |

Holes and the windows of absent blocks answer DECERR.

Top information, read-only. The decode is 8 bits wide, so the four words repeat every 256 bytes:

| Offset | Content |
|---|---|
| 0x2000 | ID 0x44394953 ("D9IS") |
| 0x2004 | version 0x00010000 (1.0) |
| 0x2008 | configuration: [3:0] PPC, [11:8] OBPC, [14:12] LANES, [15] URAM, [16] receiver, [17] DPC, [18] LSC, [19] BNR, [20] sharpening, [21] writer, [22] XR30, [23] 4:2:2 / 4:2:0 out (HAS_SUB_OUT), [24] ISP_ASYNC, [25] MEM_ASYNC, [26] MEM_LITE_ASYNC |
| 0x200C | MAX_COLS |
| 0x2010 | register port timeouts, sticky until `s_axi_aresetn`: [0] receiver, [1] D-PHY, [3] writer (without MEM_LITE_ASYNC), [4] pixel blocks (only if their own decoder did not answer first) |

## Use in another design

- **Verilog**: the files of `sources/isp/d9isp_top.f` (all of `sources/isp`), top `d9isp_top`, plus
  `constraints/d9isp_top.tcl` and `constraints/kria_isp_csi2rx.tcl` (implementation only).
- **Vivado IP**: `vivado -mode batch -source scripts/package_d9isp_top.tcl [-tclargs <out dir> [<part>]]` packages it
  into `ip_repo/d9isp_top` (vendor d9isp, library isp, version 1.0, UltraScale+). The IP has parameter lists for
  PPC, LANES, OBPC and the switches. The ports of absent parts (`s_axis_raw` with the receiver, `m_axis_video` with
  the writer) are hidden and tied off, and the constraint files come with the IP.
- **Block design** (module reference): set the derived RTW / OTW along with PPC / OBPC. With the receiver, tie
  `s_axis_raw_tvalid` to 0 (`create_project.tcl` does this with an xlconstant). Wire the AMD MIPI D-PHY in slave
  mode with its register interface (`C_EN_REG_IF`) to `m_axi_dphy`, its PPI to the PPI ports, `core_clk` to
  `dphy_clk`, `core_rst` to `dphy_core_rst`. Then map `m_axi_dphy`'s 4 KB to the D-PHY's `s_axi` at offset 0.
- **Linux**: the AMD/Xilinx V4L2 drivers run the receiver, demosaic, gamma LUT, scaler and writer, as with the single
  cores. The d9ISP blocks are uio nodes or `d9isp,ae-2.0` (AE). Each block's device tree node sits at base + offset.
  `_build_scripts` `triple-cam-top.dts` is the example, and `_configs_v4l2/d9isp_dt.sh` finds the blocks by node name.

## Simulation

`ISP_TOP=d9isp_top python run_sim.py` in `sim/isp` (Verilator + cocotb, `test_top.py`). `ISP_TOP_CFG` selects:
- `async`: three clocks, ISP_ASYNC, MEM_ASYNC and MEM_LITE_ASYNC set;
- `fb` (2026-12-22): two clocks, the register port at 200 MHz, `isp_clk` = `mem_clk` at 333 MHz (ISP_ASYNC and
  MEM_LITE_ASYNC set, MEM_ASYNC 0), through a generated wrapper that ties `mem_clk` to `isp_clk`;
- `sync`: one clock, through a generated wrapper;
- `min`: no receiver, DPC, LSC, BNR, sharpening or writer.

`ISP_PPC=2/4`. The tests:
- **regs**: ID and configuration, read-back of every block, DECERR in the holes and in the windows of absent blocks,
  the D-PHY pass-through, interleaved accesses.
- **frames**: three 64x10 frames through the PPI (or `s_axis_raw`) into memory (or `m_axis_video`). They are
  compared bit-exact with the demosaic model, all other blocks in bypass.
- **reg_timeout** (R22): with the demosaic held in reset, a write and a read each get SLVERR (after 2^16 clocks), and
  the other blocks answer meanwhile. Then the demosaic's reset is pulsed at every clock of 12 or 24 accesses: each
  is answered, OKAY or SLVERR, and the demosaic works afterwards. Next the writer held in reset gets SLVERR (0x2010
  bit 3 in sync, from its crossing in async). Finally (async) a read waiting in the crossing is cut by `isp_aresetn`:
  SLVERR within 38 ns. With the old decoder and crossing the first write hangs (no BVALID).

All six combinations (async / sync / min at 2 and 4 ppc) pass, and `fb` at 2 and 4 ppc (2026-12-22, 4 tests each).
Fault check of `fb`: with MEM_LITE_ASYNC 0 (the writer's registers straight from the other clock) frames,
nv12_frames and reg_timeout fail ("write 0xa0010: no BVALID").

## This design (KV260, create_project.tcl `D9ISP_TOP`)

`set D9ISP_TOP {ias1 rpi}` before `build_project.tcl` (launcher: `set D9ISP_TOP ...`, then `set argv ...`) builds
the IAS1 and RPi pipelines of TRIPLE-CAM as one d9isp_top each, after the block design with the single cores
exists. `d9isp_top_replace` does the swap:
- the d9isp_top goes into the pipeline's CSI-2 RX hierarchy next to the AMD D-PHY, in place of d9isp_csi2rx and
  its crossbar;
- the single cores, their clock converters and the interconnect ports they used are removed;
- the interrupts keep their concat inputs, so the GIC numbers stay;
- the EMIO GPIO resets and the fb_interconnect port of the writer stay the same.

| Pipeline | Base | Clocks | Settings |
|---|---|---|---|
| IAS1 (AR1335) | 0xB0400000 | ISP_ASYNC, MEM_ASYNC, MEM_LITE_ASYNC: AXI 200, ISP 400, writer 333.333 MHz (own MMCM `fb_clk`; 300 MHz on cpu_clk before 2026-12-17) | PPC 2, 4 lanes, GRBG |
| RPi (IMX519) | 0xB0500000 | one clock, AXI 200 MHz | PPC 2, 2 lanes, RGGB, AE 3715 / 1000 / 0x4000 |

Since 2026-12-22 (defaults `ISP_CLK_MHZ` = `FRMBUF_CLK_MHZ`, `PIPE_CLK fb`) both run with ISP_ASYNC and
MEM_LITE_ASYNC 1, MEM_ASYNC 0: register port on the AXI clock (200 MHz), `isp_clk` = `mem_clk` = `fb_clk`
(333.333 MHz), ISP and writer resets from `fb_reset`. The table above is `ISP_CLK_MHZ 400` / `PIPE_CLK axi`.

The ISP clock domain runs on its static reset, so EMIO 0 (the old receiver video reset) is not connected and the
device tree has no `video-reset-gpios`.

- **Device tree**: `_build_scripts` `devicetree-kv260/triple-cam-top.dts`. `configure_UbuntuBase.sh` picks it for
  `Kria-TRIPLE-CAM*_top*` projects.
- **Board scripts** (`_configs_v4l2`): they find the blocks through the device tree (`d9isp_dt.sh`,
  `kv260_media.sh entity_of`), so the same scripts serve both layouts. A script with a fixed single-core address
  hangs the AXI bus on this layout (`devmem` to an address with nothing behind it).

### On the KV260 (2026-12-17, `Kria-TRIPLE-CAM_vcu`)

| Check | Result |
|---|---|
| Timing | WNS +0.147 ns, WHS +0.010 ns (with the VCU and the writer at 333 MHz) |
| Info blocks | IAS1 config 0x077FCA02, RPi 0x007FAA02, ID "D9IS", version 1.0; every block's BYPASS readable |
| IAS1 test patterns 2 / 3 | md5 of the frames (sharpening bypassed, defaults, strong) equal to the single-core `_shp` build |
| Soak 10 min + 30 start / stop cycles | IAS1 29.95 fps (4208x3120), RPi 8.98 fps (4656x3496), IAS0 8.81 fps; no receiver errors |
