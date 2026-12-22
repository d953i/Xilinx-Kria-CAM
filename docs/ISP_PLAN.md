# d9ISP plan: own cores first, three cameras, then new ISP modules and the software side

d9ISP is the name of the own ISP (cores in `sources/isp`, their simulations, their Linux drivers; named
2026-12-08). Kria / KV260 names stay on the board bring-up parts only.

Order of work (decided 2026-12-06; three cameras added the same day):

1. **Phase 1:** convert the working DUAL-AR1335 design so that every video core in the IAS1 and IAS0 pipelines
   is ours, register compatible where Linux drives the AMD core, with the same pictures on the KV260. No new image
   processing in this phase.
2. **Phase 1b (alongside Phase 1):** a third camera, the 16 MP IMX519 on the Raspberry Pi connector, with its raw
   pipeline built from our cores, and all three cameras (IAS0, IAS1, RPi) streaming at the same time. Its first
   step (three D-PHYs in bank 66) comes early: it decides whether three cameras fit at all.
3. **Phase 2:** with the pipelines all ours, add the ISP modules that the other open ISPs have and this one lacks
   (survey below), in both raw pipelines (IAS1 and RPi).
4. **Phase 3 (added 2026-12-08):** the software and system side the other KV260 camera projects have and this one
   lacks: V4L2 drivers for our blocks, statistics to user space, libcamera, H.264 / H.265 recording with the VCU, a
   second output per camera (see [Phase 3](#phase-3-software-and-system-features)).
5. **Later:** the rest of the survey, only if a use case asks for it.

Survey of 2026-12-06.

## Cameras

| Connector | Sensor | MIPI | Data | Modes (Linux driver) | Peak pixel rate | ISP |
|---|---|---|---|---|---|---|
| IAS1 | AR1335, 13 MP | 4 lanes x 1104 Mb/s | RAW10 Bayer | 4208x3120 @ 30, 3840x2160 @ 30, 1920x1080 @ 60 | 398 Mpixel/s within a line | ours, in the PL |
| RPi | IMX519, 16 MP (Arducam module) | 2 lanes x 816 Mb/s (driver default link frequency 408 MHz) | RAW10 Bayer | 4656x3496 @ 10, 3840x2160 @ 21, 2328x1748 @ 30 (binned), 1920x1080 @ 60, 1280x720 @ 120 | about 163 Mpixel/s (the 2-lane link) | ours, in the PL |
| IAS0 | AR1335 behind the AP1302 on the carrier | 4 lanes x 896 Mb/s | YUV422 8-bit | AP1302: 3840x2160 @ 13, 1920x1080 @ 26.5 | about 224 Mpixel/s (link) | the AP1302 |

The IMX519 modes are those of the IMX519 Linux driver posted upstream in 2023 (2-lane only); 16 MP at 30 fps would
need about 2.45 Gb/s per lane on the RPi connector's 2 lanes, so the 16 MP camera runs at most 10 fps at full
resolution. Phase 2 does not touch the IAS0 pipeline (the AP1302 is its ISP).

## Design decisions (2026-12-06)

- **Clocks 400 / 200 MHz** (integer ratio, both from the same MMCM), plus 300 MHz for the IAS1 frame buffer writer:
  - 400 MHz (`ISP_CLK_MHZ`): only the IAS1 video cores that are ours, from the CSI-2 receiver's video side on
    (the one pipeline that needs the rate);
  - 200 MHz (`AXI_CLK_MHZ`): every AXI memory-mapped path (PS ports, all AXI interconnects, AXI-Lite
    peripherals), the IAS0 and RPi frame buffer writers, the whole RPi and IAS0 pipelines, and the AMD video cores
    of IAS1 until they are replaced. One AXI4-Stream clock crossing sits after the last own core of IAS1; it moves
    down the chain as the AMD cores are replaced.
  - 300 MHz (`FRMBUF_CLK_MHZ`, the default since 2026-12-07, same MMCM): the IAS1 frame buffer writer,
    `fb_interconnect` (crossbar and HPC0 side) and the PS port HPC0: at 200 MHz HPC0 carried about 2.03 GB/s,
    short of 10-bit 4800x3600 at 30 fps (2.07 GB/s); at 300 MHz it carries at least 2.6 GB/s
    (`Kria-DUAL-AR1335_fb300`, ISP_SCALER.md).
  - 333.333 MHz (`FRMBUF_CLK_MHZ` default since 2026-12-17, the PS-PL port maximum, as the VCU designs use): the
    same writer path on its own MMCM `fb_clk` (cpu_clk has no VCO for 400 / 200 / 333.333). With `KV260_VCU 1` the
    VCU's AXI masters run on it too ([KV260_VCU.md](KV260_VCU.md)).
  - **All three pipelines on the 333.333 MHz writer clock** (2026-12-22, user: "switch all isp to 333 clock"; the
    defaults now): `ISP_CLK_MHZ` follows `FRMBUF_CLK_MHZ`, so IAS1 runs on `fb_clk` itself (no 400 MHz clock, no
    stream crossing in front of the writer: d9isp_top `MEM_ASYNC` 0), and `PIPE_CLK fb` puts the RPi d9isp_top and
    IAS0 (receiver video side, writer) there too, so their HPC0 ports need no AXI clock converter. The register
    ports of the two d9isp_top stay at 200 MHz and cross inside (`ISP_ASYNC`, `MEM_LITE_ASYNC` 1). 2 pixels per
    clock x 333.333 MHz = 667 Mpixel/s: 1.67x IAS1's 398 Mpixel/s peak (1.5x the link maximum 442), 4.1x the RPi,
    3.0x IAS0. The thin case is upscaling the full 13 MP frame above the sensor size at 30 fps (4800x3600:
    about 520 Mpixel/s out of the scaler), which the memory write path limits anyway (ISP_SCALER.md, Board
    results). `ISP_CLK_MHZ 400` and `PIPE_CLK axi` give the 400 / 200 / 333 arrangement back. With `KV260_PLC` the
    IAS0 writer's registers move to the 333.333 MHz register bus (`IAS0_REG lpd`: `vcu_lite_ic` M03, 0x80120000),
    which leaves nothing on HPM0_FPD: `vpss_interconnect` goes and the PS port is switched off.
- **Pixels per clock per pipeline, not 4 everywhere.** 4 pixels per clock doubles the datapath of every core (DSPs,
  LUTs, line buffer width; the AMD scaler about doubles), and three pipelines share one K26. Rule: pixels per clock
  x clock >= 1.5 x the pipeline's peak pixel rate. All cores support 1, 2 and 4.

  | Pipeline | Peak | Now | After Phase 1 | Setting |
  |---|---|---|---|---|
  | IAS1 | 398 Mpixel/s | 4 ppc: needed by the AMD scaler / writer at 200 MHz (2 ppc there gives 400 Mpixel/s, no margin); our cores at 400 MHz would do with 2 | 2 ppc through the scaler at 400 MHz (800 Mpixel/s); writer at 200 MHz with 2 ppc for scaled output, 4 ppc behind a 2 -> 4 width converter only if full-resolution 13 MP capture at 30 fps is wanted | `ISP_PPC` |
  | RPi | 163 Mpixel/s | 2 ppc at 200 MHz (400 Mpixel/s, 2.4x) | same | `RPI_PPC` (new) |
  | IAS0 | 224 Mpixel/s | 2 ppc at 200 MHz (400 Mpixel/s, 1.8x) | same | fixed |
  Our cores at 400 MHz with 4 pixels per clock, each placed and routed alone (xck26 -2LV, 2026-12-06): d9isp_ccm
  +0.164 ns (36 DSP), d9isp_awb +0.205 ns, d9isp_ae +0.069 ns, d9isp_demosaic +0.366 ns (MAX_COLS 5120, 3 URAM),
  d9isp_csi2rx video side +0.411 ns (RAW10) / +0.361 ns (YUV422) with the byte clock at 200 MHz (+1.042 / +0.673 ns)
  and the register side at 200 MHz. All cores also pass their simulations at 4 pixels per clock with 4656-pixel
  lines.
- **10 bits until the memory write** (`ISP_8BIT_AT writer`, user 2026-12-06: "as late as possible / needed"): the
  IAS1 pipeline carries 10 bits per component from the CSI-2 receiver through gamma LUT and scaler into the frame
  buffer writer, which keeps the upper 8 bits only for 8-bit memory formats and also writes 10-bit RGB
  (`xbgr2101010`). The scaler filters at 10 bits (less rounding error in the downscale), and 10-bit frames can be
  captured for calibration and noise work. Own scaler and writer (Phase 1) follow the same rule. The IAS0 pipeline
  is 8-bit YUV from the AP1302 and stays 8-bit.
- **Line length up to `ISP_MAX_COLS` (5120 pixels)** in the demosaic and gamma LUT of both raw pipelines (IMX519
  lines are 4656 pixels, AR1335 4208).
- **Frame buffer writers**: first kept AMD (at 200 MHz, IAS1 300 MHz, no 400 MHz blocker); since 2026-12-07 our
  `d9isp_frmbuf_wr` in all three pipelines (about a quarter of the LUTs, fewer block RAMs; ISP_FRMBUF.md).
- **Camera I2C at 400 kHz** (Fast mode), **Linux the only master** (since 2026-12-08): AR1335 takes Fast mode plus,
  the PCA9546A mux 400 kHz, the AP1302 and IMX519 Fast mode. AXI IIC: device tree `clock-frequency = <400000>` with
  its real 200 MHz clock (_build_scripts `ar1335-ias.dts`); AP1302 firmware load (79 KB at boot) 1.9 s instead of
  7.2 s. The AE blocks set integration time and analog gain through the sensor drivers: they post sensor requests,
  the Linux driver `d9isp-ae` answers them (ISP_AE_AWB.md, "Sensor requests"). Until then d9isp_ae had its own I2C
  writer on the shared bus, which needed a bus lock with Linux over two EMIO GPIOs (kernel patches 0005/0006), an
  arbiter for the two AE blocks of TRIPLE-CAM, mux idle-state settings, a gain-code unit per sensor type and a
  rewrite after stream restarts; it worked (clean soaks), but every one of those pieces existed only because of
  the second master.

## The working design today (DUAL-AR1335)

| Pipeline | Stage | Core in use | Own core | Status |
|---|---|---|---|---|
| IAS1 | CSI-2 receiver | AMD MIPI CSI-2 RX Subsystem | d9isp_csi2rx on the AMD MIPI D-PHY IP (`CSI_RX own`) | done, on the board (ISP_CSI2RX.md); 2026-12-07 overload fix: a frame whose first line is dropped is dropped whole, later drops in line pairs (Bayer phase kept) |
| IAS1 | Black level, white balance gains, AWB statistics + control | d9isp_awb | d9isp_awb | done (ISP_AE_AWB.md) |
| IAS1 | Auto exposure (statistics, control loop, digital gain; sensor exposure / gain through the Linux driver d9isp-ae) | d9isp_ae | d9isp_ae | done (ISP_AE_AWB.md) |
| IAS1 | RAW10 bit remap | axis_subset_converter | inside d9isp_demosaic | done |
| IAS1 | Demosaic | v_demosaic | d9isp_demosaic (`DEMOSAIC own`) | done, on the board (ISP_DEMOSAIC.md) |
| IAS1 | Colour correction matrix | d9isp_ccm (replaced the VPSS CSC) | d9isp_ccm | done (ISP_CCM.md) |
| IAS1 | Gamma LUT | v_gamma_lut | d9isp_gamma (`GAMMA own`) | done, on the board: bit-identical to v_gamma_lut (ISP_GAMMA.md) |
| IAS1 | 10 -> 8 bit cut | axis_subset_converter after the gamma LUT | none: the frame buffer writer keeps 8 bits for 8-bit formats (`ISP_8BIT_AT writer`) | done, on the board: flat areas identical, gradients +-1 (scaler at 10 bits), 10-bit capture (XR30) exact; WNS +0.001 ns; +451 LUT, BRAM 101.5 -> 69.5, URAM 9 -> 21 (scaler line buffers in UltraRAM) |
| IAS1 | Scaler + RGB -> YUV | v_proc_ss (scaler topology) | d9isp_scaler (`SCALER own`, `SCALER_CLK isp`) | done, on the board at 400 MHz, 4 ppc: bit-identical to the VPSS on all 29 test frames at 10 bits since the frame buffer writer and HPC0 run at 300 MHz (`FRMBUF_CLK_MHZ 300`, `Kria-DUAL-AR1335_fb300`, WNS +0.003 ns); 4800x3600 at 10 bits (2.1 GB/s) runs exact at 30 fps, and so does 5120x3840 (2.4 GB/s) with IAS0 streaming alongside. At 200 MHz the two 4800x3600 frames exceeded the write path by about 2 %; from that: the receiver's wrong Bayer phase fixed (ISP_CSI2RX.md Dropped lines) and the scaler's frame drop for a frame whose SOF cuts the previous one short (no lock-in into frames of padding; under overload 15 fps of whole pictures), both kept as safety nets; upscaled frames exact at 8 bits (ISP_SCALER.md) |
| IAS1 | Frame buffer writer | v_frmbuf_wr | d9isp_frmbuf_wr (`FRMBUF own`) | done, on the board (`Kria-DUAL-AR1335_fbw`): every pixel byte as AMD's writer in all 7 formats except where AMD's is wrong (a half-full last beat; ours equals the scaler model), 10-bit 4800x3600 exact at 30 fps; 3,294 LUT / 2,895 FF / 6 RAMB36 vs 13,641 / 20,837 / 16 (ISP_FRMBUF.md) |
| IAS0 | CSI-2 receiver | AMD MIPI CSI-2 RX Subsystem | d9isp_csi2rx (YUV422) | done, on the board |
| IAS0 | YUV422 TDATA remap | none | d9isp_scaler takes the receiver's 32-bit bus (`S_TDATA_W`) | done 2026-12-08: axis_subset_conv_ias0 only with `SCALER0 amd` |
| IAS0 | Scaler + colour space | v_proc_ss | d9isp_scaler with `IN422` (`SCALER0 own`) | done, on the board (`Kria-DUAL-AR1335_scl0`): AMD's 4:2:2 arithmetic measured and reproduced (vertical on the 4:2:2 planes, upsampling, horizontal, YUV -> RGB with AMD's R factor, 4:2:2 [1 2 1], 4:2:0 on even lines); every frame equal to the model in RGB / 4:4:4 / 4:2:2 / 4:2:0 except 1.33x upscale from 1080p, where the AP1302's line bursts overload a 200 MHz 2 ppc scaler (AMD's too) (ISP_SCALER.md) |
| IAS0 | Frame buffer writer | v_frmbuf_wr | d9isp_frmbuf_wr (`FRMBUF own`) | done, on the board (`Kria-DUAL-AR1335_fbw`): all 10 formats the video node offers, 240 of 240 frames equal to the model; 2,848 LUT / 2,608 FF / 6 RAMB36 vs 8,212 / 11,406 / 12 (ISP_FRMBUF.md) |
| RPi | the whole pipeline | our cores (TRIPLE-CAM; RPI-IMX219 builds keep the AMD subsystem + v_demosaic + VPSS) | d9isp_csi2rx (2 lanes), d9isp_awb, d9isp_ae, d9isp_demosaic, d9isp_ccm, d9isp_gamma, d9isp_scaler, d9isp_frmbuf_wr | done (Phase 1b, below) |

AMD IP that stays (not video processing): Zynq UltraScale+ PS, MIPI D-PHY IP (the HP-bank I/O and its PLL),
clocking wizards, processor system resets, AXI interconnects, AXI IIC (sensor I2C), xlconcat/xlslice glue,
JTAG-to-AXI (debug).

## What each block does

In stream order. "Options" are what the core supports (existing cores) or is meant to support (planned ones).
All video cores pass AXI4-Stream video with TUSER = start of frame and TLAST = end of line, 1, 2 or 4 pixels per
clock (PPC), and are set up over AXI-Lite.

### IAS1 pipeline (AR1335, raw Bayer)

| Block | What it does to the image data | Options |
|---|---|---|
| MIPI D-PHY (AMD IP, stays) | turns the camera's differential lanes into one byte stream per lane (PPI), finds the start of each high-speed burst | 4 lanes at 1104 Mb/s (IAS1), HS settle time, lane / error status registers |
| CSI-2 receiver `d9isp_csi2rx` (done) | reassembles CSI-2 packets from the lanes, checks them, keeps the frame / line markers and unpacks the pixel payload (RAW10: 4 pixels from 5 bytes) into pixels | 1, 2 or 4 lanes (active lanes settable at run time); one data type per instance: RAW8, RAW10, RAW12 or YUV422 8-bit, other types and virtual channels dropped; header ECC (corrects 1 bit, detects 2), CRC-16 on every line; whole lines only into the line buffer (a line that does not fit is dropped and flagged); 16-deep FIFO for generic short packets; per-VC lines / bytes of the last frame; interrupts; registers of AMD's CSI-2 RX (same Linux driver) |
| Black level + white balance `d9isp_awb` (done) | subtracts the sensor's black pedestal, then multiplies each Bayer colour by its gain so that grey stays grey; measures the colour sums for the next frame | black level (one 10-bit value); gains R, G, B (Q6.10); auto mode: gray world, R/B gains move 1/2^SPEED of the way to the target each frame, limits 0.25..8; manual mode; statistics window (ROI), pixel range counted (excludes dark and clipped), minimum pixel count; Bayer phase (RGGB/GRBG/GBRG/BGGR); bypass; changes take effect at a frame start; frame interrupt |
| Auto exposure `d9isp_ae` (done) | measures the brightness of each frame and keeps it at a target: asks for the sensor's integration time and analog gain (the Linux driver d9isp-ae sets them through the sensor driver), and applies a digital gain to the pixels | target mean and dead band; loop speed, update period, sensor delay; integration lines and analog gain within limits the driver keeps on the sensor's ranges (AR1335 1.0..7.75, IMX519 1.0..16), digital gain 0.25..16 (Q6.10), each auto or manual; highlight limit (clipped pixel count); ROI; sensor requests with interrupt, timeout and SYNC; bypass; statistics |
| Demosaic `d9isp_demosaic` (done) | fills in the two missing colours at every pixel (each sensor pixel sees only R, G or B) from its 5x5 neighbourhood; also cuts the input to the bits used (the former bit remap) | Malvar-He-Cutler, mirrored borders; 10-bit in, 10 or 8 bits out; PPC 1/2/4; Bayer phase from the driver; up to `ISP_MAX_COLS` (5120) pixels per line (line buffer in UltraRAM or block RAM); HEIGHT ends the frame or the next frame start does; registers of AMD's v_demosaic (same Linux driver) |
| Colour correction `d9isp_ccm` (done) | mixes R, G, B with a 3x3 matrix (plus offsets) to remove the sensor's colour crosstalk and give correct colours for the white point | coefficients -32..+31.999 (10 fractional bits), per-channel offsets; new values take effect together at the next frame start (commit); 8 or 10 bits; PPC 1/2/4; enable / bypass |
| Gamma LUT `d9isp_gamma` (done) | maps the linear values through a curve per channel (display encoding, brightens the darks); with `ISP_8BIT_AT writer` it passes 10 bits on to the scaler | three lookup tables of 2^10 entries; 10 bits in, 10 or 8 out (`OUT_BPC`); PPC 1/2/4; tables loaded over AXI-Lite; registers of AMD's v_gamma_lut (same driver: per-channel gamma controls) |
| Scaler + colour space conversion `d9isp_scaler` (done) | resamples the frame to the output size (4208x3120 -> 1920x1080 and other sizes) and converts RGB to YUV 4:4:4 when the frame buffer format needs it | 6-tap, 64-phase polyphase vertical then horizontal filters with the driver's tables, down and up, any output size up to 65535 (input lines up to `ISP_MAX_COLS`); RGB -> YUV 4:4:4 (AMD's fixed BT.601-based matrix); PPC 1/2/4; registers of AMD's VPSS scaler (same driver); with `IN422` the IAS0 variant below |
| Frame buffer writer `d9isp_frmbuf_wr` (done) | writes every frame into the DDR buffers the Linux DMA driver hands over, in the requested memory format | the formats the design enables today: packed RGB / BGR 24 and 32 bit, YUV 4:4:4 (24 / 32 bit), YUYV / UYVY, Y8, NV16 / NV12 (semi-planar 4:2:2 / 4:2:0), planar 4:4:4 / 4:2:0; stride; one buffer address per frame; frame interrupts; registers of AMD's v_frmbuf_wr (same DMA driver) |

### IAS0 pipeline (AP1302, YUV422)

| Block | What it does to the image data | Options |
|---|---|---|
| MIPI D-PHY (AMD IP, stays) | as above; also supplies the PLL clock to the IAS1 D-PHY (same bank) | 4 lanes at 896 Mb/s |
| CSI-2 receiver `d9isp_csi2rx` (done) | as above, for the AP1302's YUV422 8-bit stream (pixel = Y + alternating Cb / Cr) | as above, data type YUV422 8-bit, PPC 2 |
| Scaler + colour space conversion `d9isp_scaler` with `IN422` (done) | as in IAS1, from YUV422 (AP1302 4K or 1080p output), taking the receiver's 32-bit bus directly (the YUV422 remap of the AMD design is gone) | as above, plus YUV -> RGB and 4:2:2 / 4:2:0 out, AMD's 4:2:2 arithmetic |
| Frame buffer writer `d9isp_frmbuf_wr` (done) | as in IAS1 | as above, 8-bit |

### RPi pipeline (IMX519, raw Bayer; Phase 1b)

Same blocks and cores as IAS1, all at 200 MHz with 2 pixels per clock; differences:

| Block | Difference to IAS1 |
|---|---|
| MIPI D-PHY (AMD IP, stays) | 2 lanes at 816 Mb/s (pins D7 / E5 / G6, bank 66), a second client of the bank PLL |
| CSI-2 receiver `d9isp_csi2rx` | 2 lanes, RAW10, PPC 2, video side on the AXI clock |
| Black level + white balance `d9isp_awb` | IMX519 pedestal and Bayer phase (the driver's media bus format) |
| Auto exposure `d9isp_ae` | IMX519 analog gain code at 0x0204, gain = 1024 / (1024 - code) instead of the AR1335 code at 0x305E: since the sensor control moved to Linux the d9isp-ae driver handles it (gain tables per sensor), the block only asks for a gain |
| Demosaic `d9isp_demosaic` | 4656-pixel lines (within `ISP_MAX_COLS` 5120) |
| Colour correction `d9isp_ccm` | its own calibration (IMX519 colour response) |
| Gamma, scaler, frame buffer writer | our cores as in IAS1, 2 ppc on the 200 MHz AXI clock |

### Phase 2 modules (IAS1 and RPi)

| Block | What it does to the image data | Planned options |
|---|---|---|
| Defect pixel correction | finds pixels much brighter or darker than all their same-colour neighbours (hot / dead pixels) and replaces them with a value from those neighbours | detection threshold; replacement by median of the same-colour neighbours; count of corrected pixels per frame; enable |
| Lens shading correction | multiplies each pixel by a gain that rises towards the corners, per Bayer colour, to undo the lens fall-off and colour shading | gain grid per colour (e.g. 17x13 points, bilinear between them) loaded over AXI-Lite from a flat-field calibration; enable |
| Bayer noise reduction | smooths each colour plane within a 5x5 window, weighting neighbours by how similar they are, so noise drops while edges stay | strength; similarity threshold / weight table; enable |
| Sharpening | adds back an amplified high-pass of the brightness to make edges crisper | strength; coring threshold (no sharpening of noise); limit on the added value; enable |
| Bayer-safe crop | passes only a rectangle of the frame (even offsets keep the Bayer phase) | X/Y offset, width, height |
| Statistics for tuning | histograms per colour and mean values over a grid of zones, for calibration and AE/AWB tuning | bins, zones, ROI; read over AXI-Lite each frame |
| Per-channel black level | subtracts a separate black level for R, Gr, Gb and B (in d9isp_awb) | four 10-bit levels |

## Modules in other projects

Projects looked at (licence, language, status):

| Short name | Project | Licence | Form | Notes |
|---|---|---|---|---|
| mini-isp | [amd/mini-isp](https://github.com/amd/mini-isp) | MIT | SystemVerilog, Vivado IPI | AMD, active (2026-12); 1/2/4 pixels per clock, up to 500 MHz, AXI4-Stream video + AXI-Lite |
| Infinite | [10x-Engineers Infinite-ISP](https://github.com/10x-Engineers/Infinite-ISP_ReferenceModel) | Apache-2.0 | Python model public; Verilog RTL on request | KV260 + AR1335 IAS1, 2048x1536 @ 30 fps, bare-metal; RM = reference model v2.0 only |
| xk-isp | [T-head-Semi/open_source_ISP](https://github.com/T-head-Semi/open_source_ISP) | MIT | HLS C++ (Vitis HLS, Catapult) | 12-bit raw, 25 stages; inactive since 2023; its README shows the pipeline only as a picture, the entries below come from the module file names |
| zynqmp-demo | [bxinquan/zynqmp_cam_isp_demo](https://github.com/bxinquan/zynqmp_cam_isp_demo) | MIT | Verilog | KV260 + AR1335 IAS1, 3 MP RAW10 @ 30 fps, own MIPI RX (D-PHY from IBUFDS_DPHY / ISERDES primitives, fixed data delay), bare-metal 2A; the ISP runs from DDR (RAW frame written, read back at 1 pixel per clock), fixed 2048x1536 at build time, 8-bit YUV out, two outputs (crop / 1/N downscale / OSD each); Linux in [zynqmp_cam_isp_demo_linux](https://github.com/bxinquan/zynqmp_cam_isp_demo_linux) (PetaLinux 2022.1: V4L2 drivers, statistics as a V4L2 metadata node, libcamera 0.0.2 through an adapted Raspberry Pi pipeline handler and IPA, VCU H.264); inactive since 2022; Infinite-ISP RTL started from it |
| Vitis Vision | [AMD Vitis Vision library](https://docs.amd.com/r/en-US/Vitis_Libraries/vision/overview.html_5_17) ISP pipelines | Apache-2.0 | HLS C++ | 8/10/12/16-bit input, 17-block "ISP 24-bit pipeline" |
| Antmicro | [antmicro/fpga-isp-core](https://github.com/antmicro/fpga-isp-core) | Apache-2.0 | Migen/LiteX | demosaic only (nearest, 3x3 bilinear, edge-directed), 8-bit, 1 ppc; inactive since 2023 |

Licences: d9ISP is CERN-OHL-S-2.0 or commercial (COMMERCIAL.md), so code taken into its files must allow both.
Permissive code (MIT, BSD, Apache-2.0) can be taken in with its copyright notice kept (Apache-2.0 also its NOTICE
and a note on changed files); copyleft code (GPL, LGPL, another author's CERN-OHL-S) cannot, because the commercial
licence could then not be granted: use it only as a reference.

Legend: ✓ implemented, p = planned by that project, - = not present. "AMD IP" = the Vivado video IP this design
uses or used (CSI-2 RX, v_demosaic, VPSS, v_gamma_lut, v_frmbuf_wr).

### Bayer (raw) domain

| Module | Ours | AMD IP | mini-isp | Infinite | xk-isp | zynqmp-demo | Vitis Vision |
|---|---|---|---|---|---|---|---|
| CSI-2 receiver | ✓ | ✓ | - | in the FPGA project (not public) | - | ✓ (own D-PHY logic) | - |
| Test pattern generator | sensor's | v_tpg | - | - | ✓ | - | - |
| Bayer-safe crop | - | - | - | ✓ | ✓ | ✓ (VIP) | - |
| HDR decompanding (PWL) | - | - | ✓ | - | - | - | ✓ |
| RGB-IR separation | - | - | - | - | - | - | ✓ |
| Black level correction | ✓ (one level) | - | ✓ | ✓ | - | ✓ (per channel) | ✓ |
| Defect pixel correction | ✓ (dynamic) | - | p | ✓ (dynamic) | ✓ | ✓ (5x5 median) | ✓ |
| Linearisation / OECF / degamma LUT | - | - | - | ✓ | - | - | ✓ |
| Lens shading correction | - | - | p | - | ✓ | - | ✓ |
| Green imbalance (Gr/Gb) | - | - | - | - | ✓ | - | - |
| Digital gain | ✓ (AE) | - | ✓ | ✓ | ✓ | ✓ | ✓ |
| White balance gains | ✓ | - | ✓ | ✓ | ✓ | ✓ | ✓ |
| AE statistics + control | ✓ (hardware loop; sensor through a Linux driver) | - | p | ✓ (RTL block) | ✓ | stats (control in software) | ✓ (histogram) |
| AWB statistics + control | ✓ (gray world, hardware loop) | - | p | ✓ (gray world) | ✓ | stats | ✓ |
| Auto-focus statistics | - | - | - | - | ✓ | - | - |
| Bayer noise reduction | - | - | - | ✓ (green-guided) | ✓ | ✓ (Gaussian) | - |
| Bayer global tone mapping | - | - | p (Kim-Kautz) | - | - | - | - |
| Demosaic | ✓ (Malvar-He-Cutler) | ✓ | ✓ (Malvar-He-Cutler) | ✓ (Malvar-He-Cutler) | ✓ | ✓ (edge/chroma adaptive) | ✓ |
| Chromatic aberration correction | - | - | - | - | ✓ | - | - |

(Antmicro: demosaic only.)

### RGB / YUV domain and output

| Module | Ours | AMD IP | mini-isp | Infinite | xk-isp | zynqmp-demo | Vitis Vision |
|---|---|---|---|---|---|---|---|
| Colour correction matrix | ✓ | VPSS CSC | ✓ | ✓ | ✓ | ✓ | ✓ |
| Global / local tone mapping, contrast (CLAHE) | - | - | p (CLAHE) | ✓ (LDCI, RM) | ✓ (gtm, ltm) | histogram equalisation (VIP) | ✓ (GTM, LTM) |
| Dehaze | - | - | - | - | ✓ | - | - |
| Gamma LUT | ✓ | v_gamma_lut | ✓ | ✓ | ✓ (lut) | ✓ | ✓ |
| 3D colour LUT | - | - | p | - | - | - | ✓ |
| RGB -> YUV | ✓ (in the scaler; YUV -> RGB for IAS0) | VPSS | - | ✓ | ✓ | ✓ | ✓ |
| Spatial noise reduction (RGB/YUV) | - | - | p (chroma) | ✓ (2DNR / NLM) | ✓ (yuvdns) | ✓ (7x7 bilateral) | - |
| Temporal noise reduction | - | - | - | - | ✓ | - | - |
| Sharpening / edge enhancement | - | - | - | ✓ (unsharp, RM) | ✓ | ✓ (3x3) | - |
| Saturation / effects | - | - | - | ✓ (RM) | ✓ (sde) | - | - |
| Scaler | ✓ (6-tap polyphase, down and up) | VPSS (polyphase) | - | ✓ (nearest) | ✓ (down) | ✓ (1/N down) | ✓ (resize) |
| OSD overlay | - | - | - | ✓ | - | ✓ | - |
| YUV 4:4:4 -> 4:2:2 / 4:2:0 | ✓ (scaler, writer) | VPSS / v_frmbuf_wr | - | ✓ | ✓ | ✓ | - |
| Frame buffer writer | ✓ | v_frmbuf_wr | - | in the FPGA project (not public) | - | v_frmbuf_wr | - |

### Software and system (KV260 projects)

Read 2026-12-08: zynqmp-demo from its Linux repo; Infinite has a separate
[Infinite-ISP_LinuxCameraStack](https://github.com/10x-Engineers/Infinite-ISP_LinuxCameraStack) repo (not read). "AMD"
= the AMD video IP drivers in linux-xlnx and AMD's Kria camera apps (smartcam: AP1302 camera, VCU encoding).

| Feature | Ours | AMD | zynqmp-demo |
|---|---|---|---|
| V4L2 driver per ISP block | AMD-compatible blocks use AMD's drivers; AE sensor control driver; AWB, CCM by devmem scripts | ✓ (xilinx-video) | ✓ (MIPI RX, ISP with one control per block, VIP) |
| Sensor driver with exposure / gain controls | ✓ (ar1335 controls added, imx519) | - (ar1335 had none) | ✓ (own ar1335) |
| Statistics to user space | registers (devmem) | - | ✓ (V4L2 metadata capture node) |
| AE / AWB | hardware loops in the PL | AP1302 | in software (libcamera IPA) |
| libcamera | - | - | ✓ (0.0.2, adapted Raspberry Pi pipeline handler and IPA; cam, libcamera-apps, GStreamer libcamerasrc) |
| Video encoding | - | ✓ (VCU H.264 / H.265, smartcam) | ✓ (VCU H.264; also a soft H.264 encoder in RTL) |
| Outputs per camera | 1 | 1 (smartcam: + a scaled copy for the AI) | 2 (each with crop, downscale, OSD) |
| Several cameras at once | ✓ (3) | 1 in the apps | 1 ISP (RPi input RAW capture only) |

## Phase 1: all video cores ours

Goal: the same working design (both cameras, same Linux, same pictures) with no AMD video core left, with the
IAS1 pipeline at 400 MHz. Done so far: CSI-2 receivers of both cameras, demosaic with the RAW10 remap, CCM,
AE/AWB, gamma LUT (item 1), 10 bits through to the frame buffer writer; the 400 / 200 MHz clocks with 4 pixels per clock (`Kria-DUAL-AR1335_400`: WNS +0.002 ns; on the KV260
2026-12-06 colour bars bit-identical to the 300 MHz 2 ppc build, IAS1 30.01 fps, IAS0 9.2 fps as before); camera
I2C at 400 kHz (see Design decisions). Left, in this order (smallest and simplest register map first):

| # | Core | Replaces | Linux driver it must keep working | Notes |
|---|---|---|---|---|
| 1 | Gamma LUT with the 10 -> 8 bit output | v_gamma_lut + axis_subset_conv1 (IAS1) | xilinx-gamma-lut (`xlnx,v-gamma-lut-1.1`) | **d9isp_gamma, `GAMMA own`** (docs/ISP_GAMMA.md): v_gamma_lut register map, table n serves the colour the driver names (checked on the board with the AMD core), sims bit-exact at 1/2/4 ppc, 400 MHz +0.465 ns alone at 4 ppc, 353 LUT / 3 BRAM vs 1153 LUT / 9 BRAM; with it the clock crossing moves behind the gamma LUT. **Done**: on the KV260 bit-identical to v_gamma_lut (six test-pattern frames, colour bars), full build WNS +0.032 ns |
| 2 | Frame buffer writer (optional, last) | v_frmbuf_wr (IAS1 and IAS0) | xilinx_frmbuf DMA engine (`xlnx,axi-frmbuf-wr-v2.2`, `xlnx,v-frmbuf-wr-2.2`) | not needed for 400 MHz (runs at 200 MHz); for resources (about 8.7k LUT, 11.7k FF, 12 BRAM each) and clean behaviour when DDR falls behind (drop a whole frame): AXI4 burst writer into DDR, v_frmbuf_wr register map, only the formats the pipelines use. Write bandwidth: the AMD writer with 128-beat bursts and 16 writes in flight (now the default, `FRMBUF_BURST` / `FRMBUF_OUTSTANDING`) takes 10-bit 4800x3120 at 30 fps; at 200 MHz 4800x3600 (2.1 GB/s) reached 29.4 fps, about 2 % short, and 16 instead of 8 AFI write commands on HPC0 made no difference (a rate limit, not latency). **Solved by the clock**: the writer, `fb_interconnect` and HPC0 at 300 MHz (`FRMBUF_CLK_MHZ 300`, `Kria-DUAL-AR1335_fb300`, 2026-12-07) run 4800x3600 exact at 30 fps and 5120x3840 (2.4 GB/s) with IAS0 at 3840x2160 alongside; HP1 (no CCI, video traffic class) not needed (ISP_SCALER.md). **d9isp_frmbuf_wr designed and simulated** (docs/ISP_FRMBUF.md, 2026-12-07): v_frmbuf_wr register map and port names, the 12 formats Linux can use here, 128-bit AXI, drops the stream instead of stalling it when idle; 7 tests pass at 4/10, 2/8, 4/8, 2/10; at 300 MHz out of context 3,294 LUT / 2,895 FF / 6 RAMB36 (IAS1 config, AMD 13,641 / 20,837 / 16) and 2,848 / 2,608 / 6 (IAS0, AMD 8,212 / 11,406 / 12); not yet in a board build |
| 3 | Scaler with colour space conversion | v_proc_ss scaler topology (IAS1 RGB, IAS0 YUV422) + axis_subset_conv_ias0 | xilinx-vpss-scaler (`xlnx,v-vpss-scaler-2.2`) | **d9isp_scaler, `SCALER own`** (docs/ISP_SCALER.md), IAS1 **done**: VPSS register map kept (no driver change; decided 2026-12-07); AMD's arithmetic measured on the KV260 (V then H, no centring, replicated borders, (acc + 2048) >> 12, a fixed RGB -> YUV 4:4:4 after H) and reproduced bit for bit; the horizontal control is a per-beat schedule (count = q or q + 1 outputs per input beat), which makes 4 ppc meet 400 MHz (alone +0.016 ns, in the design +0.033 ns; 2 ppc alone +0.120 ns); sims bit-exact at 1/2/4 ppc; 8 URAM / 164 DSP vs 12 URAM + 9 BRAM / 176 DSP. IAS0 **done** too (`SCALER0 own`, `IN422`: YUV 4:2:2 in; RGB / 4:4:4 / 4:2:2 / 4:2:0 out; AMD's 4:2:2 arithmetic measured on the board and reproduced; on the KV260 equal to the model in all formats, `Kria-DUAL-AR1335_scl0`, 2026-12-07) |
| 4 | Defaults | `CSI_RX`, `DEMOSAIC` and the new switches default to `own` | - | **done** 2026-12-08: `CSI_RX`, `DEMOSAIC`, `GAMMA`, `SCALER`, `SCALER0`, `FRMBUF` default to `own`, `ISP_PPC` to 2 (4K-UHD); `build_project.tcl TRIPLE-CAM 4K-UHD` builds the Phase 1 design (see "Phase 1 closing" below) |
| 5 | 400 MHz | the 400 MHz domain reaches from the IAS1 receiver to the scaler output once gamma and scaler are ours | - | **done** with `SCALER own` (`SCALER_CLK isp`, `Kria-DUAL-AR1335_scl`, WNS +0.033 ns); IAS0 pipeline and its frame buffer writer stay at 200 MHz; the IAS1 writer and HPC0 run at 300 MHz (`FRMBUF_CLK_MHZ`, see Design decisions) |

### Scaler: what the Linux driver touches (item 3)

linux-xlnx 6.18 `xilinx-vpss-scaler.c` (`xlnx,v-vpss-scaler-2.2`, flags CLK_PROP + HPHASE_FIX), one 256K window:

| Window offset | Sub-block | Registers the driver writes |
|---|---|---|
| 0x00000 | horizontal scaler (HLS) | AP_CTRL 0x00 (0x81 at stream on), HEIGHT 0x10 (output height), WIDTHIN 0x18, WIDTHOUT 0x20, COLORMODE 0x28 (from the V scaler: RGB / 444 / 422), PIXELRATE 0x30 = width_in x 65536 / width_out, COLORMODEOUT 0x38; coefficients at 0x800: 64 phases x taps/2 words, two signed 16-bit taps per word (padded to 12 taps centred); phase table at 0x4000 (v2.2): one entry per output clock, per pixel lane a 10-bit field {write enable [9], input array index [8:6], phase [5:0]} (4 ppc: 4 x 10 bits in two words) |
| 0x10000 | AXI GPIO "reset" | channel 1 data: bit 0 video-in reset, bit 1 IP AXIS reset (cleared at stream off, set at stream on) |
| 0x20000 | vertical scaler (HLS) | AP_CTRL 0x00, HEIGHTIN 0x10, WIDTH 0x18, HEIGHTOUT 0x20, LINERATE 0x28 = height_in x 65536 / height_out, COLORMODE 0x30; coefficients at 0x800 as the H scaler |

Coefficients are fixed tables in the driver (6/8/10/12 taps; for downscaling chosen by ratio x10: > 35 SR4,
> 25 SR3, > 15 SR2, else SR1.2; upscaling and 1:1 Lanczos-2 6 taps), 64 phases, Q12 (sum 4096). The phase table
is the HLS core's own schedule (which input sample each lane reads and whether it writes an output), computed by the
driver from PIXELRATE. An own scaler that keeps this map can take the coefficients as they are and either use the
phase table or ignore it and step the phase from PIXELRATE / LINERATE itself (the same 16.16 accumulator the driver
runs); the vertical scaler then holds `taps` lines (6 x 4208 x 30 bits at 4 ppc: block RAM or UltraRAM). Before
deciding: which colour modes the pipelines use (IAS1 RGB in and out, IAS0 YUV 4:2:2 in and out) and whether the
driver's 64-phase, 6-tap default is all we need (`xlnx,num-hori-taps = <6>`, `num-vert-taps = <6>` today).
Decided (2026-12-07): this map, the coefficients as the driver writes them, the phase table ignored; IAS1's AMD core
has ENABLE_422 / ENABLE_420 off, so RGB and YUV 4:4:4 are all the IAS1 pipeline needs (d9isp_scaler); IAS0's
(4:2:2 in and out, CSC, 4:2:0) follows.

Exit criteria for Phase 1: every video core ours in the IAS1 and IAS0 pipelines; colour bars bit-identical to the
AMD pipeline where the algorithm is the same (gamma, frame buffer) and differences explained where it is not
(scaler filter); both cameras live; a soak as for the CSI-2 receiver; the full design meeting 400 / 200 MHz;
IAS1 back to 2 pixels per clock; ISP_RESOURCES.md updated.

### Phase 1 closing (2026-12-08)

The defaults alone (`build_project.tcl TRIPLE-CAM 4K-UHD`) now give the Phase 1 design, with the third camera of
Phase 1b: `Kria-TRIPLE-CAM_p1b`, every video core ours in all three pipelines, IAS1 at 2 pixels per clock.

| Criterion | Result |
|---|---|
| Every video core ours | yes: the last AMD block in a video path, the IAS0 `axis_subset_conv_ias0` (zero-padding the receiver's 32-bit YUV422 bus to the scaler's 48 bits), is gone: `d9isp_scaler` has its own input width (`S_TDATA_W` 32, `S_TDEST_W` 10). AMD IP left: PS, D-PHYs, clocking, resets, AXI interconnect parts, one AXI4-Stream clock converter, AXI IIC, JTAG-to-AXI, glue (ISP_RESOURCES.md). Sims: scaler 46 of 46 (1, 2, 4 ppc, 4:2:2 with and without the 32-bit input), CSI-2 RX RAW10 4 lanes 2 ppc 17 of 17, writer 2 ppc 10-bit 8 of 8 |
| Timing | WNS +0.076 / WHS +0.010 ns (the 4 ppc build: +0.043), no critical warnings, CDC constraints on all three receivers. The configuration data equals that of the first 2 ppc build (`_2ppc`, which still had the converter: pure wiring, optimized away), so that build's board results below hold for it bit for bit |
| IAS1 at 2 ppc | device tree (`ar1335-ias.dts`): scaler `xlnx,pix-per-clk` and writer `xlnx,pixels-per-clock` 2 (dma-align stays 32, same strides). Scaler A/B 29 of 29 frames identical to the 4 ppc build (27 to AMD's VPSS + writer, the other 2 only in AMD's stride padding); writer A/B in all 7 formats x 3 sizes x 2 patterns: 34 identical to the 4 ppc / AMD set, the other 8 are 1366x768 24-bit and XR30 frames the driver refused at 4 ppc (1366 is no multiple of 4): each holds exactly the picture of the same session's 32-bit capture. IAS1 30.01 fps at 1920x1080, 4208x3120 RGB24, 4208x3120 / 4800x3600 / 5120x3840 XR30 (2.4 GB/s) |
| Three cameras, AE | all three at once 30.01 / 8.60 / 9.00 fps; every AE sensor request answered, none lapsed; sensor registers = V4L2 controls = AE state; IMX519 16 MP -> 1080p -> 16 MP round trip and IAS1 restart as before (kv_kae_test.sh) |
| Resources | 52.2k LUT, 35 BRAM, 25 URAM, 276 DSP (was 60.1k / 59 / 27 / 400); the IAS1 pipeline 17.5k LUT, 62 % below the AMD cores (ISP_RESOURCES.md) |
| IAS0 | own scaler (on the receiver's bus) and own writer together for the first time (earlier builds had one of them AMD); frame by frame against the scaler model (kv_p1_ias0.sh, model_states.py on u4x; ISP_SCALER.md "IAS0"): the AP1302 noise pattern **140 of 140 frames exact** in RGB, 4:4:4, 4:2:2 and 4:2:0 at 1:1, 960x540, 1280x720, 1366x768, 960x1080 and 1920x540. Colour bars as in the AMD-era checks: 122 of 188 (1080p in) and 63 of 88 (4096x3072 in) exact; every other frame is within 1..5 levels of a caught input picture all over the frame and repeats byte for byte (input pictures the AP1302 renders differently from stream to stream, not caught in that stream's 1:1 frames) |
| Soak | **passed** (kv_p1_soak.sh, 2026-12-08 21:15-22:26): all three cameras in full modes, both raw ones at full resolution into memory (IAS1 4208x3120 RGB24 30.01 fps, RPi 4656x3496 RGB24 9.00 fps, IAS0 1920x1080 8.60 fps), 70.5 min: 126928 / 38081 / 36392 frames, no CSI-2 error bit on any receiver (read every minute), both AE blocks switching between two manual exposure / gain settings every 10 s: 751 + 791 sensor requests, all answered, none lapsed, the last one in the sensor registers; Linux reading both sensors' IDs over the mux meanwhile: 18482 reads, 0 failed; PL 25..28 C. Then 50 start/stop cycles of all three together: 0 failures. Corrected 2026-12-15: the kernel log of those cycles has about 50 "Stream Line Buffer Full" messages on IAS1, one at nearly every stream start, not only one at the last stop; the soak itself had none (ISR bit 18 clear in all 59 minutes). See ISP_DPC.md "Receiver line buffer" for what such a start could lead to and the fix. IAS1 also keeps 30.01 fps at 5120x3840 XR30 with IAS0 streaming 3840x2160 alongside (about 2.7 GB/s into DDR) |

**Phase 1 is complete**, and with this soak the exit criteria of Phase 1b too (three cameras in their full modes, AE / AWB on both
raw pipelines, a soak with all three, timing met).

## Phase 1b: three cameras at the same time (IAS0, IAS1, RPi)

A new `CAMERA` value (e.g. `TRIPLE-CAM`: IAS0 AP1302 + IAS1 AR1335 + RPi IMX519) next to DUAL-AR1335. What has to be
solved, in this order:

| # | Item | Today | Needed | Risk / first check |
|---|---|---|---|---|
| 1 | D-PHYs: all three camera connectors are in HP bank 66 | IAS0 D-PHY owns the bank PLL (SupportLevel 1), IAS1 takes clkoutphy / pll_lock from it (SupportLevel 0); two cameras verified on the KV260 | the RPi D-PHY (2 lanes, pins D7 / E5 / G6) as a second SupportLevel 0 client, one IDELAYCTRL group, three line rates on one PLL (896 / 1104 / 816 Mb/s) | the main risk: a build with the three D-PHYs placed in bank 66 first (byte groups, BITSLICE_CONTROL, PLL sharing), then a link test with each camera alone and all three together |
| 2 | RPi raw pipeline | - | d9isp_csi2rx (2 lanes), d9isp_awb, d9isp_ae, d9isp_demosaic, d9isp_ccm at 200 MHz, 2 ppc; gamma / scaler / writer as IAS1; register addresses in a new block (e.g. 0xA0100000..) | the cores are tested for 2 lanes, 2 ppc and 4656-pixel lines |
| 3 | IMX519 auto exposure | d9isp_ae writes the AR1335 gain code | a sensor gain profile in d9isp_ae: SMIA analog gain code at 0x0204, gain = 1024 / (1024 - code) | simulation with an IMX519 sensor model like the AR1335 one |
| 4 | Sensor I2C | AXI IIC and the IAS1 d9isp_ae share the camera bus through the carrier's I2C mux (0x74) | the RPi sensor on another mux channel; two d9isp_ae writers must not switch the mux under each other: one I2C sequencer owns the mux for both AE blocks (or a lock between them), the AXI IIC keeps its arbitration | test: both AE loops writing while Linux talks to all three sensors |
| 5 | GPIO, resets, interrupts | EMIO 0..11 used; pl_ps_irq0 full, pl_ps_irq1 has one input | RPi camera enable and core resets on EMIO 12+; about six more interrupts on pl_ps_irq1 (8 inputs) | fits |
| 6 | Frames to DDR | two writers through fb_interconnect into HPC0 | three writers: IAS1 1080p30 0.19 GB/s (full 13 MP 1.18 GB/s), RPi full 16 MP at 10 fps 0.49 GB/s, IAS0 1080p 0.19 GB/s: at most about 1.9 GB/s | HPC0 is 3.2 GB/s raw at 200 MHz but carried only about 2.03 GB/s; with its side at 300 MHz (`FRMBUF_CLK_MHZ`) at least 2.6 GB/s (measured: IAS1 10-bit 5120x3840 at 30 fps plus IAS0 3840x2160, 2026-12-07); a second HP port if the PS side needs it |
| 7 | Resources (rough estimate) | DUAL today: 45.8k LUT (39 %), 71.5 BRAM (50 %), 14 URAM (22 %), 200 DSP (16 %) | IAS1 at 4 ppc: about +12k LUT, +12 BRAM, +110 DSP; RPi pipeline at 2 ppc: about +27k LUT, +40 BRAM, +8 URAM, +110 DSP; total about 85k LUT (73 %), 124 BRAM (86 %), 23 URAM, 420 DSP (34 %) | block RAM is the tight one: scaler line buffers in UltraRAM, fewer frame buffer formats, IAS1 back to 2 ppc after Phase 1, own scaler and writer smaller |
| 8 | Linux | AR1335 (IAS1) and AP1302 (IAS0) drivers | an IMX519 driver for kernel 6.18 (posted upstream in 2023, not merged; Arducam / Raspberry Pi kernels have it) as a patch in _build_scripts; device tree: the third pipeline (CSI-2, ISP cores, scaler, frame buffer, V4L2 video node), the sensor on its mux channel; scripts for the third /dev/video node | the driver's 2-lane modes and 408 MHz link frequency must match the D-PHY line rate |

Exit criteria for Phase 1b: all three cameras streaming at the same time at their full modes (IAS1 13 MP @ 30,
RPi 16 MP @ 10 or 4K @ 21, IAS0 1080p), AE / AWB running on both raw pipelines, a soak with all three, timing met.

### Phase 1b progress (started 2026-12-08)

First the IMX519 alone, then three cameras: `CAMERA RPI-IMX519` (create_project.tcl) runs the raw pipeline of
IAS-AR1335 unchanged (own CSI-2 RX, AE/AWB, demosaic, CCM, gamma LUT, scaler, frame buffer writer; same cell
names, addresses and device tree nodes) with the IMX519 on the RPi connector, so sensor, driver and link are
brought up on cores already proven on the board, apart from the three-D-PHY question.

| Item | Status |
|---|---|
| 1 D-PHYs | Bank 66 byte groups (Vivado `PIN_FUNC`): IAS0 = T0 (G1/F1 clock, E1 F2 G3 E4), IAS1 = T1 (C1/B1 clock, A2 B3 B4 D4), RPi = T2L (D7/D6 clock, E5/D5, G6/F6): no nibble shared by two D-PHYs. One PLL for different line rates works (DUAL-AR1335: 896 and 1104 Mb/s). TRIPLE-CAM: the RPi D-PHY is a second SupportLevel 0 client of the IAS0 PLL (static resets), placed and routed without problems, all three links clean on the board (below). |
| TRIPLE-CAM | `CAMERA TRIPLE-CAM` = DUAL-AR1335 + the IMX519 pipeline as `ISP2` (create_project.tcl "THIRD CAMERA"): own CSI-2 RX (2 lanes), d9isp_awb, d9isp_ae, d9isp_demosaic, d9isp_ccm, d9isp_gamma, d9isp_scaler, d9isp_frmbuf_wr at 2 ppc on the AXI clock (200 MHz), 10 bits up to the writer; forces CSI_RX own. Addresses = the IAS1 layout + 0x00100000 (0xA0100000..0xA0190000), CSI-2 RX 0xB0030000; interrupts pl_ps_irq1[1..6] = SPI 105..110; EMIO 14 RPI_PWR_EN, 15..18 core resets; vpss_interconnect M09..M15; frames through fb_interconnect S02 (crossing to the writer clock). constraints/kria_triple_rpi.xdc. Build Kria-TRIPLE-CAM (2026-12-08, the _fbw options): WNS +0.016 / WHS +0.010 ns, 61.0k LUT (52 %), 59 BRAM tiles (41 %), 27 URAM (42 %), 400 DSP (32 %): the RPi pipeline adds about 18.6k LUT, 10.5 BRAM, 10 URAM, 104 DSP. Device tree `triple-cam.dts`. On the KV260: three media devices; alone IAS1 30.01, IAS0 9.51 (AP1302 at 4096x3072), RPi 9.00 fps (16 MP); all three at once 30.01 / 9.00..9.23 / 9.00 fps (the IAS0 rate is the AP1302's own, it follows its exposure). 60 s soak with all three streaming, both AE writers forced to write every second and Linux reading the AR1335 and IMX519 IDs through the mux in a loop: 1386 Linux reads, all right; AE 132 + 98 write sequences, 0 NACK, 0 lost arbitration; no CSI-2 errors on IAS0 / RPi (542 frames each), one "stream line buffer full" on IAS1 that is not there mid-stream (a stream stop). Second build (d9isp_ae stream-restart rewrite, same day): WNS +0.037 / WHS +0.010 ns, no critical warnings (lane tie-offs in), on the board: IMX519 stream restart keeps the AE's 3715 lines / 16x in the sensor (one write at the new stream's start); 60 s soak in a dark room with the AE line limits toggled every second: 1320 Linux reads all right, AE 52 + 52 write sequences without NACK or lost arbitration, 30.01 / 8.60 / 9.00 fps. |
| 4 Sensor I2C | First (soak above): two AE writers in a wired-AND chain AXI IIC -> isp_ae_rpi -> isp_ae_0 -> pads, `isp_i2c_arb` between them, each selecting its own mux channel (CTRL.MUX), `i2c-mux-idle-disconnect` in `triple-cam.dts` because the pca954x driver skips the select when it believes the channel is set. Replaced the same day by sensor control in Linux (row "AE sensor control in Linux"): no FPGA I2C master, AXI IIC straight to the pads. |
| 5 GPIO / interrupts, 6 frames to DDR, 7 resources | As planned: EMIO 14..18, SPI 105..110, a third writer on HPC0 (fb_interconnect S02); resources as in the TRIPLE-CAM row, well under the estimate (85k LUT, 124 BRAM) thanks to the own writer and scaler. |
| AE and stream restarts | The imx519 driver writes its exposure / gain controls at every STREAMON. AE wrote the sensor only on changes, so after a restart at its limits it believed 3715 lines / 16x while the sensor ran 1000 lines / 1x (dark picture). First fix: d9isp_ae wrote lines and analog gain again after a frame gap of more than 1/4 s (verified on the board). Gone with sensor control in Linux: the controls now hold the AE's values, so the driver's STREAMON writes those. |
| AE sensor control in Linux | User 2026-12-08: move the AE's sensor I2C to a kernel driver, keep in RTL what makes sense. d9isp_ae ("AE_2") keeps statistics, loop, split and digital gain, and posts sensor requests (REQ / REQ_AGAIN / APPLY, interrupt, timeout); its I2C sequencer, `isp_ae_aq`, the restart logic and the I2C registers are gone, as are `isp_i2c_seq.v` and `isp_i2c_arb.v`, the EMIO bus-lock wiring and the I2C ports in create_project.tcl. New Linux driver `d9isp-ae` (_build_scripts 6.18, patch 0009): clamps / rounds per sensor (AR1335 and IMX519 gain tables), answers, sets `V4L2_CID_EXPOSURE` / `V4L2_CID_ANALOGUE_GAIN` inside the grouped hold, and on every frame interrupt keeps the AE's limits on the controls' ranges and sends SYNC when the controls changed without it (found on the board: after an IMX519 mode change the driver had clamped the exposure to 1147 lines while the AE, idle at its limits, still believed 3715; new limits also make the AE split its exposure again). The `ar1335` driver got those two controls (it had none) and writes them again after a mode table. Kernel patches 0005 / 0006 (xiic multi-master) and the mux idle settings in the device trees removed. 12/12 AE/AWB tests at 1, 2 and 4 ppc with a model of the driver; out of context (4 ppc) 2988 instead of 3927 LUT, WNS +0.286 ns at 400 MHz, +0.015 ns at 450 MHz. Build `Kria-TRIPLE-CAM_kae` (with SYNC): WNS +0.043 / WHS +0.010 ns, no critical warnings, 60.1k LUT (was 61.5k; d9isp_ae 2542 + 2336 LUT instead of 3270 + 3033). On the KV260 (kernel #9, 2026-12-08): both AE blocks bind to their sensors (AR1335 8..3149 lines / 1.0..7.75, IMX519 20..3715 / 1.0..16.0); all three cameras at 30.01 / 8.97 / 9.00 fps; every request answered, none lapsed, no I2C errors; sensor registers = V4L2 controls = AE state on both raw cameras, also after an IAS1 restart and an IMX519 1080p / 16 MP round trip (one SYNC, limit 1147 and back to 3715); manual exposure / gain steps move the raw mean as expected. Found on the way: the AR1335 ignored analog gain written in standby right after a mode table (first stream 3.7x too dark with identical registers): the ar1335 driver now lets the table's stream run 100 ms into the first frame. The room was too dark for AE to reach its target on either raw camera (both at maximum gain). |
| RPI-IMX519 | `create_csi2rx_hier` takes the data lane pins as a list (2 lanes: D-PHY C_DPHY_LANES 2, d9isp_csi2rx LANES 2; the non-continuous byte clock of the IMX519 was already a test case of test_csi2rx.py). D-PHY 816 Mb/s, HS settle 147 ns (the IP's default for that rate), SupportLevel 1. RPI_PWR_EN (F11) on EMIO 6 (IAS1_RST in the AR1335 designs), constraints/kria_rpi_imx519.xdc. CSI-2 RX on the static PL reset as in DUAL-AR1335. AE: sensor 0x1A, mux 0x04, lines 1000 (max 3540 = 0x0DF4 - 32), AWB / demosaic Bayer phase RGGB. First build Kria-RPI-IMX519 (2026-12-08, analog gain off): WNS +0.017 / WHS +0.010 ns, 30.0k LUT, 16 BRAM tiles, 11 URAM, 208 DSP. On the KV260 with imx519-rpi.dts (no driver yet): RPI_PWR_EN on, the IMX519 answers at 0x1A on mux channel 2 with chip ID 0x0519 (0x0016), the AK7375 at 0x0C, and a third device at 0x50 (probably the module's EEPROM). Second build (same day, d9isp_ae with AGAIN_TYPE): WNS +0.029 / WHS +0.011 ns. The unused lanes 2 and 3 of the 2-lane receiver are now tied to constants in `create_csi2rx_hier` (the block design had tied them off itself with critical warning BD 41-759; checked in a block-design-only run, not yet in a full build). |
| 3 IMX519 AE | Done in simulation: `AGAIN_TYPE` 1 in d9isp_ae (ISP_AE_AWB.md), test_ae_again_sony; all 13 AE/AWB tests pass at 1, 2 and 4 ppc. RPI-IMX519 builds after the first one have it on (GAIN_REG 0x0204, max 16.0). With it d9isp_ae missed 400 MHz at 4 ppc out of context (-0.114 ns: the statistics' 4-pixel sum and 40-bit accumulate in one clock, +0.069 ns before): the beat sums are now registered first, and so are the manual-mode compares against the values last written. Out of context, 4 ppc: WNS +0.253 ns at 400 MHz, +0.066 ns at 450 MHz, 3.9k LUT (the two gain units together about 600 LUT + FF). On the KV260 (second RPI-IMX519 build, 16 MP mode): AE converged at 3715 lines (the mode's limit, height + VBLANK - 32) and analog gain 2.50 (code 615 = 0x267), digital gain 1.001, the sensor's 0x0202 / 0x0204 read back the same; 14 write sequences, no NACK. |
| 8 Linux | Device tree `_build_scripts` linux-xlnx-6.18 `imx519-rpi.dts` (includes ar1335-ias.dts; sensor 0x1A and AK7375 focus 0x0C on mux channel 2, idle-state 2, 2 lanes, link 408 MHz, RPI_PWR_EN as an always-on regulator on gpio 84, no video-reset-gpios), picked by configure_UbuntuBase.sh for Kria-RPI-IMX519*; `configure_imx519_rpi.sh` (media-ctl, SIZE / OUT), `rpi` in kv260_media.sh and the capture scripts; configure_ae_awb.sh picks the sensor from the AE's I2C address. Driver: the Raspberry Pi kernel's `imx519.c` (branch rpi-6.18.y, Arducam, GPL-2.0) unchanged in files/, patches 0007 (Kconfig/Makefile) and 0008 (`MEDIA_BUS_FMT_SENSOR_DATA`, Raspberry Pi only, -> mainline `MEDIA_BUS_FMT_METADATA_FIXED`, the only build error), plus the mainline AK7375. On the KV260 (modules built against kernel #5): all five modes stream at the driver's rates (4656x3496 9.00 fps, 3840x2160 18.01, 2328x1748 30.00, 1920x1080 60.07, 1280x720 80.00), no CSI-2 errors, the sensor's colour bars exact, AE/AWB give a correct picture. |
| Tuning | Raspberry Pi tuning file imx519.json (libcamera): black level 4096 / 65536 = 64 in RAW10 (configure_ae_awb.sh default), colour matrices for 2890 to 7900 K for d9isp_ccm. |

## Phase 2: new ISP modules

Chosen for these sensors (AR1335 and IMX519: linear 10-bit, no HDR, no IR; the IMX519 module has autofocus), the
400 MHz video clock (streaming, small context) and what the current pictures show (low-light noise on IAS1,
vignetting). In both raw pipelines (IAS1 and RPi).

Their register ports are on `isp_lite`, an AXI interconnect of their own on a ps2pl port (HPM1), because the 16 ports of
vpss_interconnect are all used in TRIPLE-CAM: IAS1 blocks from 0xB0080000, the RPi pipeline's 0x00100000 higher. The
raw-domain filters share the 5x5 window `d9isp_win5.v`.

| Module | Where | Why | Reference / reuse |
|---|---|---|---|
| Defect pixel correction: **d9isp_dpc** (ISP_DPC.md), dynamic, 8 same-colour neighbours in 5x5; on the board 2026-12-15 | before d9isp_awb | hot pixels show in low light and long exposures | zynqmp-demo isp_dpc (MIT), Infinite RM |
| Lens shading correction: **d9isp_lsc** (ISP_LSC.md), 4 grids of 32 x 32 gains, bilinear; **done, on the board 2026-12-15** (`Kria-TRIPLE-CAM_lsc`, WNS +0.026 ns): flat table = bypass, a random test table bit-exact against the model on the IAS1 test patterns (0 of 16.2 M pixels differ), 10 min soak + 30 start/stop cycles with test tables loaded: 0 failures, no error bit, 0 line buffer messages; calibration tool `scripts/lsc_calibrate.py`, real flat-field calibration not done yet | after DPC | corner fall-off of the IAS module; needs a flat-field calibration (with the colour chart session) | xk-isp lsc (MIT), Vitis Vision |
| Bayer noise reduction: **d9isp_bnr** ([ISP_BNR.md](ISP_BNR.md)), range-weighted mean of the 8 same-colour neighbours in 5x5, weight from the distance in noise units (two 16-entry tables), fixed denominator; **on the board 2026-12-15** (`Kria-TRIPLE-CAM_bnr2`, WNS +0.207 ns, soak passed): bit-exact against the model on the IAS1 test patterns (0 of 3.1 M changed pixels differ, default and strong tables); its FLUSH must exceed the DPC's (16384 dropped two rows per frame; now 32768, shown in the chain simulation tb_raw_chain with LSC and BNR); default noise model from the DPC measurements, no tuning on real low-light pictures yet | after LSC, before AWB | IAS1 low-light noise; Malvar-He-Cutler keeps noise (sharper than v_demosaic) | Infinite RM (green-guided), zynqmp-demo isp_bnr (MIT) |
| Sharpening: **d9isp_sharp** ([ISP_SHARP.md](ISP_SHARP.md)), unsharp mask on Y = (R + 2G + B) / 4 with a 5x5 Gaussian, coring, strength, limit, the same amount added to R, G, B; sims bit-exact (PPC 1/2/4, 8 and 10 bit) and in the raw chain behind the demosaic (FLUSH 98304, above DPC + BNR), OOC +0.266 ns at 400 MHz; **on the board 2026-12-16** (`Kria-TRIPLE-CAM_shp`, real WNS +0.222 ns, soak passed): bit-exact against the model on the IAS1 test patterns (0 of 13.1 M pixels differ, default and strong settings), whole frames in both pipelines; strength not tuned on real pictures yet | after gamma, before the scaler | restores detail after noise reduction | Infinite RM, xk-isp ee (MIT) |
| Bayer-safe crop | after the CSI-2 receiver | sensor modes with dark/invalid border columns, ROI | zynqmp-demo vip_crop |
| Statistics for the tuning tools (histograms per channel) | d9isp_awb / d9isp_ae | calibration and AE/AWB tuning | zynqmp-demo isp_stat_* |
| Per-channel black level | in d9isp_awb | one level today; the sensor pedestal is the same on all four channels, so only if measurements show a difference | mini-isp, zynqmp-demo |
| Auto-focus statistics (contrast / sharpness per zone) | RPi pipeline, before or after the demosaic | the IMX519 module has a motorized lens (VCM driven over I2C); contrast AF in software needs per-zone sharpness each frame | xk-isp afc (MIT) |

### Timing margin

Started on 2026-12-15, before lens shading: the d9isp_dpc build met timing with only +0.002 ns (WNS).
**State 2026-12-16: the changes below are in every build since `_cdc` and on the board; the real margin of `_shp`
is +0.222 ns (see Reports below).**

What limited it (`Kria-TRIPLE-CAM_dpc`, 127 endpoints below 0.15 ns), and what was changed:

| Cause | Change | Alone at 2.5 ns |
|---|---|---|
| AXI-Lite crossings 200 -> 400 MHz: the interconnects crossed synchronously (both clocks from one MMCM, 1:2), so 4 logic levels and the routes had 2.5 ns | `create_project.tcl`: an asynchronous AXI clock converter `<cell>_cc` in front of each of the 7 cores on the ISP clock; the interconnects stay at 200 MHz. Block design validated, addresses unchanged | - |
| d9isp_gamma decoded the raw bus address in the same clock | write registered first, as in the other cores | +0.632 ns |
| d9isp_seq_alu (AWB, AE): counter -> result, 5 levels | saturation decided one clock earlier | AWB +0.479, AE +0.362 ns |
| d9isp_afifo with 2^12 words: chain of four block RAMs, 2.15 ns | `cascade_height = 1`, same RAM count | +0.509 ns |
| d9isp_scaler: UltraRAM output straight into the 8:1 tap select; per-lane copies merged | `keep` on the last output register and on the copies; coefficients one clock later, one copy per filter | +0.304 ns |
| Vivado stops optimizing once timing is met | `TIMING_EXTRA` (default `{0.25 0.20}`): extra setup uncertainty while placing / routing, removed after post-route phys_opt; on in every build since `_cdc`; `{0 0}` turns them off | - |

The extra uncertainty alone (0.15 / 0.10, old sources, place and route only) gave WNS +0.097 ns, limited by the RAM
chain that is now gone. Simulations of all changed cores: 18 of 18 runs pass (test_gamma.py: the interrupt falls one clock
after the write response, as in the other cores).

**Reports, 2026-12-16.** Vivado writes a step's reports before its TCL.POST hook, so `bd_wrapper_timing_summary_routed`
and `_postroute_physopted.rpt` of every build since `_cdc` still contain the extra 0.20 ns (UU in the path reports): the
WNS recorded for those builds (`_ae2` +0.015, `_lsc` +0.026, `_shp` +0.022, ...) is the WNS with the extra uncertainty,
not the real one. The bitstream is written after the hook, with the real constraints. Real timing of `_shp`
(`M:\kria_isp_check\timing\real.tcl` on the post-route checkpoint, extra uncertainty removed):

| Clock | WNS |
|---|---|
| clk_out1, 200 MHz (D-PHY cores) | +0.800 ns |
| clk_out2, 200 MHz (AXI interconnects, RPi pipeline) | +0.421 ns |
| clk_out3, 400 MHz (IAS1 ISP) | +0.245 ns |
| clk_out4, 300 MHz (frame buffer writers, memory crossbar) | +0.222 ns |

WHS +0.010 ns; no endpoint under 0.15 ns. The worst paths are spread over several blocks, none far ahead: the IAS1
frame buffer writer's address adder (14 levels, 8 of them carry) and its line FIFO into the crossbar's data FIFO at
300 MHz, the demosaic's column / row counters, d9isp_ae (`e_next`), the scaler's line counter and d9isp_lsc at
400 MHz (+0.245 to +0.27 ns). `create_project.tcl` now has the "off" hook write the real report as well:
`impl_1/bd_wrapper_timing_summary_real.rpt`, and `TIMING_REAL` lines (per clock and overall WNS / WHS) in `runme.log`;
tried on the `_shp` checkpoint (`M:\kria_isp_check\timing\hook_test.tcl`): the same numbers.

### Clock crossings

Review of all clock pairs on the routed d9isp_dpc design (report_cdc, methodology, synchronizer MTBF 1.3e13 years) and of
the sources, 2026-12-15. No unsafe data crossing reported, no pin without a clock; the streams cross in FIFOs at one
beat per clock, and no crossing looked superfluous. The first three were found by reading the code. **1 to 6 are fixed
in the sources, simulated and on the board (2026-12-15); 7 is open.**

| # | Point | Fix |
|---|---|---|
| 1 | d9isp_csi2rx, reset while the byte clock stands still (the driver's soft reset at every stream start, sensor still off): the read side of the line buffer resets at once, the write pointer only when the byte clock returns. The pointers then differ, so the read side sends old words into the pipeline. Suspected cause of the "Stream Line Buffer Full" at nearly every IAS1 stream start (it was not: stale ISR from the stream stop, kernel patch 0010) | **Done**: four-phase handshake (video `v_req` -> byte `b_ack`, both through ASYNC_REG pairs): the read side stays in reset until the write side has been in reset and has left it. New test `test_soft_reset_clock_stopped` (frame, clock stopped, soft reset, clock back, frame, three times): the committed receiver fails it ("old words with the byte clock stopped"), the new one passes |
| 2 | d9isp_csi2rx event toggles are cleared by the reset on the byte side only: each one that was 1 looks like a new event in the register block (false error bits and counts) | **Done**: the toggles are not reset (initial value 0), they only stop changing in reset. The same test leaves a CRC toggle at 1 before the reset and checks that ISR stays clear |
| 3 | d9isp_frmbuf_wr: `ap_rst_n` comes from a PS GPIO (asynchronous) into a single flop that drives about 400 others. report_cdc cannot see it (the GPIO has no clock). Gamma, demosaic and scaler synchronize theirs | **Done**: two ASYNC_REG flops, then the register that drives the core (as in d9isp_gamma) |
| 4 | `kria_isp_csi2rx.tcl` allows the Gray-coded pointers one period of the destination clock; towards the slower byte clock that is more than one source period, so two pointer steps could overlap | **Done**: the shorter of the two periods |
| 5 | reset synchronizers of d9isp_csi2rx have no ASYNC_REG (CDC-8, 7 places) | **Done** (bsr, bvr, vsr, vvr, drst_r and the two new handshake pairs) |
| 6 | the resets do not wait for the MMCM to lock (`USE_LOCKED false`) | **Done** in `create_project.tcl`: `cpu_clk` USE_LOCKED true, `locked` -> `dcm_locked` of every proc_sys_reset |
| 7 | report_methodology lists 391 setup violations of about -1 ns, 359 of them in the IAS1 receiver's byte clock, although report_timing has +0.75 ns there | **Found 2026-12-15** (`_lsc`: 451 TIMING-16, 275 in the IAS1 byte clock, 176 from the 200 MHz reset into the receiver's registers): `kria_isp_csi2rx.tcl` set its datapath-only maximum delay `-from <clock> -to` all of the receiver's registers, so paths inside one clock got it too, timed without clock skew and against the wrong limit (5.0 ns instead of the byte clock's 7.248 ns). The destinations are now only the registers of the destination clock (`all_registers -clock`). Timed correctly on the same routing (`M:\kria_isp_check\timing\p7_fix.tcl`): the byte clock paths +2.69 ns (the -1 ns was not real), but two paths the exception had hidden fail slightly there, IAS1 `u_fifo` after the pointer synchronizer at 400 MHz (-0.014 ns) and the reset recovery into the RPi receiver's `vvr` at 200 MHz (-0.187 ns); the next build sees them. `Kria-TRIPLE-CAM_ae2` (built with it): 0 TIMING-16, all constraints met (WNS +0.015, WHS +0.010 ns), both paths met |

Simulations 2026-12-15 (u4x, Verilator 5.048, `M:\kria_isp_check\cdc\u4x_cdc.sh`): d9isp_csi2rx RAW10 / YUV422 / RAW8 / RAW12,
RAW10 with 2 lanes, 1 lane PPC 1 and PPC 4: 18 of 18 tests each; raw chain AW 12 and 11; d9isp_frmbuf_wr PPC 4 / 10 bit and
PPC 2 / 8 bit: 8 of 8. The handshake costs a few byte clocks after the clock lane returns to HS (well inside the
clock lane's HS-zero / pre time before the first packet).

Not a problem: CDC-11 (one reset into the two receivers' own synchronizers), CDC-15 (snapshots taken with a
synchronized toggle, AMD FIFOs), CDC-6 (Gray pointers, independent toggles, quasi-static settings), TIMING-2 / -4 (clock
wizard redefines pl_clk0, which only feeds the MMCM).

Board 2026-12-15 (`Kria-TRIPLE-CAM_cdc`, WNS +0.225 / WHS +0.010 ns, all constraints met; BIN md5 99929830): test patterns
8 of 8 identical to the earlier captures, DPC on against off identical; all three cameras 30.0 / 9.2 / 9.0 fps; 20 min soak
and 30 start/stop cycles without a failure or receiver error bit. The receiver change did not stop the "Stream Line Buffer
Full" at stream start (still 29 in 30 cycles): it is not a start overflow but the stale status of the frame the sensor
finishes after stream off ([ISP_CSI2RX.md](ISP_CSI2RX.md#dropped-lines)). Fixed in the driver (_build_scripts 6.18 patch
0010, kernel #10): 10 min soak (17999 / 5399 / 5195 frames at 29.95 / 8.98 / 8.64 fps) and 30 start/stop cycles, 0
failures, 0 messages (the SLBF bit is still set at each stop, as expected, and cleared at the next start).

The 11 AXI clock converters in the routed `_lsc` netlist (`M:\kria_isp_check\timing\cc_p7.tcl`, `cc_tgt.tcl`): the 8
`<cell>_cc` take `clk_out2` (200 MHz, interconnect) to `clk_out3`, the 400 MHz clock of the block they feed (AWB, AE,
CCM, DPC, LSC, demosaic, gamma, scaler of IAS1); the interconnects' own `auto_cc` take the IAS0 and RPi frame buffer
writers (200 MHz) to the 300 MHz memory crossbar (`fb_interconnect` s01 / s02) and `vpss_interconnect` m00 to the
IAS1 writer at 300 MHz. All as intended.

All seven points are closed. `Kria-TRIPLE-CAM_ae2` (these constraints, AE timing): WNS +0.015 ns, now in the IAS1
frame buffer writer at 300 MHz (16 endpoints under 0.1 ns); at 400 MHz the AE has 12 (was 23), the CCM 42 and the AWB
40 (unchanged blocks; was 3 and 0 in `_ae`: placement). Lens shading followed
(on the board 2026-12-15, [ISP_LSC.md](ISP_LSC.md)); its build met timing with only +0.026 ns, the tightest path in
d9isp_ae (IAS1, `e_next` through three carry chains into a clock enable): a pipeline stage there is the next timing fix.

### One top level: d9isp_top

2026-12-17: the whole pipeline of one camera as one Verilog module, `sources/isp/d9isp_top.v`
([ISP_TOP.md](ISP_TOP.md)), so that d9ISP goes into other designs as one file list, one constraint file or one
Vivado IP (`scripts/package_d9isp_top.tcl`). In it:
- the receiver (PPI in) and every block up to the frame buffer writer (AXI4 out);
- one AXI4-Lite port with a fixed 1 MB map, the D-PHY registers passed through;
- an info block (ID, configuration);
- optional clock crossings (register port / ISP clock / writer clock);
- every block optional.

Verilator / cocotb (`test_top.py`): register map with DECERR, and frames bit-exact. It passes three clocks, one clock
and the minimal configuration, at 2 and 4 ppc.

In this design: `create_project.tcl` `D9ISP_TOP {ias1 rpi}` replaces the single cores of the IAS1 and RPi pipelines
with one d9isp_top each:
- IAS1 at 0xB0400000, async 400 / 200 / 333 MHz (the writer at 300 MHz before 2026-12-17);
- RPi at 0xB0500000, one clock at 200 MHz;
- device tree `triple-cam-top.dts`. The `_configs_v4l2` scripts now find every block through the device tree, so
  they serve both layouts.

Board build: `Kria-TRIPLE-CAM_vcu` (2026-12-17). It is d9isp_top plus the writer at 333 MHz plus the VCU
(`KV260_VCU 1`). The `_top` build without them was stopped in favour of it.

| Check | Result |
|---|---|
| Timing | WNS +0.147 ns (writer / VCU AXI 333 MHz), WHS +0.010 ns; ISP 400 MHz +0.190, AXI 200 MHz +0.428 |
| Clock crossings | the CDC scripts took the clocks of a cell by port name and missed them inside d9isp_top (-3.3 ns, timed as synchronous); they now take the clocks of the cell's own registers, and paths that start in d9isp_axil_cdc's hold registers are constrained too. All clock pairs safe |
| IAS1 test patterns | the six md5s (in / def / str, patterns 2 and 3) equal the `_shp` ones |
| Soak `kv_p1_soak.sh 10 30` | IAS1 29.95 fps, RPi 8.98, IAS0 8.81; 0 CSI-2 errors, 3050 / 0 I2C, 30 start / stop cycles without failures |
| VCU | 1080p H.264 encode 99.7 fps, decode 117 / 117 frames, 0 concealed ([KV260_VCU.md](KV260_VCU.md)) |

The board scripts must take every register address from the device tree: the soak still had the single-core
addresses, and a `devmem` to an address with nothing behind it hung the AXI bus (the board then needs a power cycle).

## Phase 3: software and system features

Added 2026-12-08 from the comparison with zynqmp-demo (table "Software and system" above): what makes the cameras
usable from standard Linux tools rather than our scripts, and recording. Mostly software; the PL changes are a
statistics DMA path and a second output.

| Feature | What | Why | Reference / reuse |
|---|---|---|---|
| V4L2 sub-device drivers for our blocks | AWB (black level, gains, mode), CCM (matrix, saturation; planned in ISP_CCM.md "V4L2"), AE settings (target, loop) as V4L2 controls; the blocks become entities of the media graph | the pipeline set up and tuned with `v4l2-ctl` / `media-ctl` instead of devmem scripts; prerequisite for libcamera | the AE sensor-control driver (2026-12-08), AMD xilinx-video drivers; zynqmp-demo xil-isp-lite.c (GPL-2.0) |
| Statistics to user space | per-frame statistics (AE / AWB sums, Phase 2 histograms and AF zones) as a V4L2 metadata capture node, written to DDR by the PL or copied by the driver at the frame interrupt | software AE / AWB / AF and tuning tools need them every frame without polling registers | zynqmp-demo `V4L2_META_FMT_XIL_ISP_LITE_STAT`, rkisp1 statistics node |
| libcamera | pipeline handler and IPA for the two raw pipelines: AE, AWB, CCM choice by colour temperature, (later) AF and lens shading from a tuning file; the hardware AE / AWB loops stay as the default and are put in manual mode when libcamera drives | standard camera stack: `cam`, `qcam`, GStreamer `libcamerasrc`, rpicam-apps style tools; the RPi tuning file of the IMX519 can be used | route A (zynqmp-demo): adapt the Raspberry Pi pipeline handler and IPA, quick but a fork; route B: own pipeline handler with libipa algorithms (as rkisp1), upstreamable |
| H.264 / H.265 recording | the ZynqMP VCU encodes the NV12 frames our writer already produces; GStreamer (omxh264enc / omxh265enc) or a V4L2 M2M path | recording and streaming (RTSP) on the board instead of raw frames | AMD smartcam app, zynqmp-demo; to check: DDR bandwidth with three cameras plus the encoder, URAM (the VCU encoder buffer can use URAM; the design uses 27 of 64) |
| Second output per camera | a second scaler + frame buffer writer on the same stream (after the gamma LUT), e.g. full-size record + 1080p preview, or a small copy for an AI model | preview and recording at different sizes from one camera | zynqmp-demo (two VIP outputs); AMD smartcam (scaled AI branch); cost about one d9isp_scaler + d9isp_frmbuf_wr per output |

## Later / not planned

| Module | Reason |
|---|---|
| Local tone mapping / CLAHE, 3D colour LUT | large context or memory; only if the tuning work asks for it |
| Spatial noise reduction in YUV (NLM, bilateral) | 2DNR is the largest block in Infinite-ISP (23k LUT); Bayer NR first (zynqmp-demo has a 7x7 bilateral on luma) |
| Temporal noise reduction | needs a frame store in DDR and its bandwidth |
| HDR decompanding / merge, RGB-IR, dehaze, chromatic aberration | not used by the AR1335 and IMX519 modules |
| OSD overlay, histogram equalisation, Sobel (zynqmp-demo VIP) | display effects, not camera processing; OSD is easier in the DP compositor or in software |
| Soft H.264 encoder in the PL (zynqmp-demo) | the ZynqMP VCU does it in hard logic (Phase 3) |

## How each core is done

The d9isp_demosaic pattern: register compatible with the AMD core it replaces where Linux drives one (no driver
or device tree change), bit-exact cocotb tests against a numpy model checked against an independent
implementation, 400 MHz out of context, a `<MODULE> amd|own` switch in create_project.tcl (and an argument of
build_project.tcl), A/B against the AMD core on the KV260, a doc in docs/.

Board A/B uses the AR1335's test patterns (register 0x0600: 1 solid colour from 0x0602..0x0608, 2 colour bars,
3 fade-to-grey bars), with AWB/AE and CCM bypassed: they are generated after the pixel array, so frames are
noise-free and repeat bit for bit, and one md5 per frame tells whether two cores agree (`kv_csi2_ab.sh`,
`kv_gamma_map.sh`, `kv_10bit_test.sh`). They also check the arithmetic of AWB gains, CCM and gamma against known
input values. They carry no lens or colour-filter response, so the CCM itself has to be calibrated on a real chart
(ISP_CCM.md).
