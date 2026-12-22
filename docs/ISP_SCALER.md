# d9isp_scaler: VPSS-compatible scaler (6-tap polyphase, RGB -> YUV 4:4:4, YUV 4:2:2 in)

`sources/isp/d9isp_scaler.v` (+ `d9isp_scaler_v.v`, `d9isp_scaler_h.v`, `d9isp_scaler_fir6.v`, `d9isp_scaler_yuv.v`) replaces
AMD's VPSS in the scaler-only topology (`v_proc_ss_1`: v_vscaler + v_hscaler with CSC, 6 taps, 64 phases) in the
IAS1 AR1335 pipeline (IAS-AR1335, DUAL-AR1335), and with YUV 4:2:2 in (`IN422`) the VPSS of the IAS0 AP1302
pipeline (`v_proc_ss_ias0`, DUAL-AR1335). Phase 1, item 3 of docs/ISP_PLAN.md: with it the 400 MHz ISP clock reaches
the scaler output, and the clock crossing to 200 MHz moves in front of the frame buffer writer.

| | v_proc_ss (scaler only, CSC) | d9isp_scaler |
|---|---|---|
| Function | V then H 6-tap polyphase filter, coefficients from the driver, RGB -> YUV 4:4:4 | the same, bit for bit (fitted to KV260 captures of the AMD core, below) |
| Fmax on the -2LV K26 | runs at 200 MHz in the design | alone at 400 MHz: 4 ppc +0.016 ns, 2 ppc +0.120 ns (placed and routed, out of context) |
| Resources, 4 ppc, 10 bits | 9.3k LUT (1.2k LUTRAM), 9.4k FF, 9 BRAM tiles, 12 URAM, 176 DSP (synthesis of the VPSS subcores in `Kria-DUAL-AR1335_i2c`) | 9.1k LUT (93 LUTRAM), 12.5k FF, 0 BRAM, 8 URAM, 164 DSP (out of context, placed); 2 ppc: 5.4k LUT, 6.7k FF, 8 URAM, 82 DSP |
| Registers | VPSS (Linux xilinx-vpss-scaler, `xlnx,v-vpss-scaler-2.2`) | the same map, cell name and address: no driver or device tree change |
| Formats | IAS1 core: RGB / YUV 4:4:4 in, RGB / YUV 4:4:4 out (ENABLE_422 / ENABLE_420 off) | the same (`CSC` 1) |
| Formats, IAS0 | IAS0 core (`v_proc_ss_ias0`, AP1302): YUV 4:2:2 in, RGB / YUV 4:4:4 / 4:2:2 / 4:2:0 out | the same, bit for bit (`IN422` 1, `CSC` 2; YUV 4:2:2 in, below) |

## Use

`create_project.tcl` setting `SCALER` (`amd` default, `own`), or the 10th argument of `build_project.tcl`:

    vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _scl 400 own own 200 4 own own

With `own` the block design gets `d9isp_scaler` as a module reference under the name `v_proc_ss_1` with the VPSS pin
names (`aclk_axis`, `aclk_ctrl`, `aresetn_ctrl`, `s_axi_ctrl`, `s_axis`, `m_axis`), at 0xA0040000 (256K), reset
from EMIO GPIO 2 (`xlslice_2`, the driver's `reset-gpios`). `SCALER_CLK` (11th argument) picks its clock: `isp`
(default; needs the own gamma LUT on the ISP clock) puts it into the ISP clock domain, `isp_cdc` then sits between it
and `v_frmbuf_wr_0`, so the 400 MHz domain runs from the CSI-2 receiver to the scaler output; `axi` keeps it on the
AXI clock like the VPSS, with `isp_cdc` in front of it (4 ppc at 200 MHz = 800 Mpixel/s, the writer's rate).
Nothing changes in
Linux: the xilinx-vpss-scaler driver, its device tree node (6 taps, `xlnx,pix-per-clk`, max 8192 x 4320) and the
media pipeline stay as they are.

The IAS0 pipeline's scaler (DUAL-AR1335, AP1302 YUV 4:2:2) is replaced the same way with `SCALER0 own` (13th
argument of `build_project.tcl`): `d9isp_scaler` under the name `v_proc_ss_ias0` at 0xA00C0000 (256K), reset from
EMIO GPIO 11, on the AXI clock (200 MHz, as the VPSS), with PPC 2, BPC 8, MAX_COLS 4096 (AP1302 lines), `IN422` 1,
`CSC` 2, MAX_OUT 8192. Until 2026-12-08 `axis_subset_conv_ias0` stayed in front of it (its remap only placed the
receiver's 32 bits in the low part of the 48-bit bus); since then the scaler's input bus has its own width
(`S_TDATA_W` 32, `S_TDEST_W` 10) and takes the receiver's stream directly, so that AMD core is gone from the IAS0
pipeline too (it stays in front of the VPSS with `SCALER0 amd`).

`SCALER0 none` (2026-12-22, the default with `KV260_PLC`) builds the IAS0 pipeline without a scaler: the AP1302
scales to the size asked for (its output pad takes 24..4224 x 16..4092) and the frame buffer writer takes the
receiver's YUV 4:2:2 stream (`d9isp_frmbuf_wr` `IN422`, docs/ISP_FRMBUF.md). Lost: RGB / YUV 4:4:4 from IAS0, sizes
the AP1302 cannot make, the [1 2 1] chroma filter of the 4:2:0 output (NV12 takes the chroma of the even lines).
No cell at 0xA00C0000, EMIO GPIO 11 unused, one master less on `vpss_interconnect`. The device tree has no scaler
node: the video node links to the receiver.

Parameters, set by create_project.tcl:

| Parameter | Value (4K-UHD build) | Meaning |
|---|---|---|
| PPC | ISP_PPC: 4 (FullHD: 1) | pixels per beat (1, 2 or 4) |
| BPC | 10 with `ISP_8BIT_AT writer` (default), 8 with `gamma` | bits per component in and out |
| MAX_COLS | ISP_MAX_COLS (5120) | longest input line (line ring); outputs up to 65535 wide |
| URAM | 1 | line ring (and the 4:2:0 line buffer) in UltraRAM (0: block RAM) |
| CSC | 1 | colour conversion built: 1 RGB -> YUV 4:4:4 (IAS1), 2 YUV -> RGB (IAS0), 0 none |
| IN422 | 0 (IAS0: 1) | input YUV 4:2:2 (pixel {C, Y}); outputs RGB / 4:4:4 / 4:2:2 / 4:2:0; PPC 2 or 4 |
| MAX_OUT | 8192 | longest 4:2:0 output line (IN422 only: line buffer) |
| TDATA_W | 120 at 4 ppc, 10 bits | must be set with PPC/BPC (block designs do not re-derive it); IAS0: 48 |
| S_TDATA_W | TDATA_W | input TDATA width, at least the input pixel bits (PPC x 3 or 2 x BPC); IAS0: 32 (the receiver's YUV422 bus) |
| S_TDEST_W | 1 | input TDEST width (ignored); IAS0: 10 (the receiver's VC + data type) |

## What the AMD core computes (measured)

The HLS sources of v_vscaler / v_hscaler are encrypted, so the arithmetic was measured on the KV260 with the AMD core
(`Kria-DUAL-AR1335_i2c`, 2026-12-07): AR1335 test patterns (colour bars, fade-to-grey bars, solid colours) with
AWB/AE and CCM bypassed and the gamma linear, captured at 10 bits (XR30) at 1:1 (4208x3120: phase 0 of the
upscale table is {0, 0, 4096, 0, 0, 0}, so this is the scaler's input) and at 1920x1080, 1280x720, 3840x2160,
640x480, 2104x3120 (H only), 4208x1560 (V only), 4800x3600 and 4208x3600 (upscale), plus YUV 4:4:4 (VU24) frames
(`kv_scaler_ref.sh`, fits on u4x: `scaler_fit.py`, `scaler_check.py`, `csc_fit.py`, `csc_check.py` in
`M:\kria_isp_check\scaler`). The model below reproduces **all 18 RGB frames and all YUV frames bit for bit**:

- **Order**: vertical first (lines of the input width), then horizontal, each rounded to BPC bits; then the
  colour conversion. (Horizontal first differs in 4-12 % of the pixels.)
- **Position**: output n of a direction sits at p = n x RATE (16.16; the driver's LINERATE / PIXELRATE =
  in x 65536 / out, truncated), i = p >> 16, phase = (p >> 10) & 63. No half-pixel centring: output 0 is at input 0.
- **Taps**: out = sum over t = 0..5 of coef[phase][t] x in[i + t - 2], taps beyond the frame **replicate** the
  first / last line or column (mirroring and zero borders differ at the borders).
- **Rounding**: (sum + 2048) >> 12, clamped to [0, 2^BPC - 1].
- **RGB -> YUV 4:4:4** (COLORMODE RGB in, COLORMODEOUT YUV 4:4:4), full range, BT.601 luma with the analog
  U / V scale (0.492, 0.877):

      Y = (306 R + 601 G + 117 B) >> 10
      U = 2^(BPC-1) + (504 (B - Y)) >> 10        V = 2^(BPC-1) + (898 (R - Y)) >> 10      (shifts round down)

  exact for all 29139 distinct colours of the fade / bar patterns (U / V are compared at 8 bits: the frame buffer
  keeps their upper 8 bits, so equivalent forms such as 126 / 256 cannot be told apart).
  This is not standard YCbCr: a BT.601 decoder shows blue about 13 % weak and red 23 % strong, and V clips for
  saturated reds. Since 2026-12-19 `CSC_MATRIX` (H 0x40, own register) selects the set; the above is set 0 (the
  reset value, AMD's), and the driver uses the standard full-range ones (same form, same rounding):

  | CSC_MATRIX | Y (R, G, B) | U | V |
  |---|---|---|---|
  | 0 AMD VPSS | 306, 601, 117 | 504 | 898 |
  | 1 BT.601 full range (JFIF; Android's camera NV12 / YCbCr_420_888) | 306, 601, 117 | 578 | 730 |
  | 2 BT.709 full range | 218, 732, 74 | 552 | 650 |
  | 3 BT.601 limited range (2026-12-20) | 306, 601, 117, then Y scaled | 506 (BPC 10) / 508 (BPC 8) | 640 / 642 |
  | 4 BT.709 limited range (2026-12-20) | 218, 732, 74, then Y scaled | 483 / 485 | 570 / 571 |

  Limited range (sets 3 / 4; `d9isp_top` INFO [27]): U / V from the full-range Y as above with the scales x 896 /
  1023 (BPC 10) or 224 / 255 (BPC 8), rounded from the exact BT values; Y_lim = (Y x KYL + 2^11) >> 12 + 16 x 2^(BPC-8)
  with KYL 3507 (876 / 1023) or 3518 (219 / 255): black 64 / 16, white 940 / 235, one more DSP per lane (Y path, same
  latency). Within 1.6 codes of the floating-point BT.601 / BT.709 limited range formulas at 10 bits. Android's
  preview / video NV12 (dataspace unknown) is shown and encoded as limited range, so the camera HAL asks for it.

- **RGB in, 4:2:2 / 4:2:0 out** (`OUT422`, 2026-12-19; `d9isp_top` `HAS_SUB_OUT`, the IAS1 and RPi pipelines): the
  4:4:4 -> 4:2:2 / 4:2:0 stage of the IAS0 path below (`d9isp_scaler_fmt`) after the RGB -> YUV conversion, for
  COLORMODEOUT 2 and 3 (the writer's YUYV / UYVY / NV16 / NV12). Not measured against an AMD core (AMD's IAS1 VPSS had
  4:2:2 / 4:2:0 off): the arithmetic is the IAS0 core's as measured below. `sim/isp/test_scaler_out422.py`.
- The driver's 6-tap tables (Lanczos-2 for upscale and 1:1; SR1.2 / SR2 / SR3 / SR4 by the ratio for downscale) are
  data written through the registers; the core is table-agnostic.

### With YUV 4:2:2 in (IAS0, measured)

The IAS0 VPSS (`v_proc_ss_ias0`: 2 ppc, 8 bits, CSC, 4:2:2 / 4:2:0 enabled) gets the AP1302's UYVY; the driver
sets V and H COLORMODE 2 (4:2:2) and COLORMODEOUT by the source pad: 0 RGB, 1 4:4:4, 2 4:2:2, 3 4:2:0. Measured on
the KV260 (`Kria-DUAL-AR1335_fb300`, 2026-12-07) with the AP1302 test patterns (2 pseudo-random noise, 3 colour bars;
`kv_scaler0_ref.sh`, `kv_scaler0_multi.sh`, fits on u4x: `fit0_*.py`, `model0.py` in `M:\kria_isp_check\scaler0`):

- **Order**: vertical on the 4:2:2 planes (Y, and Cb / Cr at half width, each column on its own), then 4:2:2 ->
  4:4:4, then horizontal on Y, U, V, then the output conversion. (Upsampling before the vertical part, or scaling
  the half-width chroma horizontally, differ in 6-80 % of the chroma.)
- **4:2:2 -> 4:4:4**: even pixels keep their pair's sample, odd pixels (s[k] + s[k+1] + 1) >> 1, the line's last
  pair its own. The 1:1 4:4:4 output shows it directly (its even chroma is the input, its odd chroma that mean,
  exact on every pixel).
- **YUV -> RGB** (COLORMODEOUT 0), exact for all 672k colours of the noise and bar frames:

      R = Y + (1733 v) >> 10      G = Y - (404 u + 595 v) >> 10      B = Y + (2081 u) >> 10      (u, v = U, V - 128)

  shifts round down, clamped. G and B are the inverse of the analog YUV scale (0.492, 0.877) of the IAS1 core's
  RGB -> YUV; R is not (1.692 where that inverse is 1.140): AMD's, kept as it is (Phase 1: the same pictures).
- **4:4:4 -> 4:2:2** (COLORMODEOUT 2): chroma (c[2k-1] + 2 c[2k] + c[2k+1] + 2) >> 2 at each even pixel (c[-1] =
  c[0]), Cb on pixel 2k, Cr on 2k + 1. So even 1:1 4:2:2 is not a copy of the input: its chroma is this filter of
  the upsampled chroma.
- **4:2:0** (COLORMODEOUT 3): that 4:2:2 chroma once more down the columns, (d[2r-1] + 2 d[2r] + d[2r+1] + 2) >> 2
  (rows clamped), on the even lines; the odd lines carry chroma 0 (UG934's 4:2:0 convention). Seen by switching
  COLORMODEOUT to 3 in the middle of a 4:2:2 stream: the frame buffer then writes the 4:2:0 stream as YUYV.
- Positions, taps, borders and rounding of the two filters as above. With this model all frames that AMD gives the
  same way twice are exact: one-direction scales (1600, 1920, 640 x 720; 1280 x 900, 1080, 360 from 1280 x 720)
  and two-direction ones (960 x 540, 1280 x 720, 1366 x 768, 960 x 1080, 1920 x 540, 2560 x 1440 from 1920 x
  1080), in RGB, 4:4:4, 4:2:2 and 4:2:0.
- What does not fit is AMD's, not the model's: (1) the AP1302 noise pattern cycles through three pictures (1, 2, 2
  frames), so a stream can start on another one; (2) exactly 2x upscales (2560 or 1440 from 1280 x 720, 3840 x 2160
  from 1920 x 1080) differ from frame to frame within one stream: AMD's core at 2 ppc / 200 MHz needs 6.4 us per
  input line there, the AP1302 delivers its lines in faster bursts, and lines are dropped in pairs (deviating
  pixels hold the value of the line two rows away; exact up to the first drop, row 177 / 225). 1.5x needs 4.8 us
  and is exact.

## Streams

- Input: pixel k = {comp 2, comp 1, comp 0} in `TDATA[3k*BPC +: 3*BPC]` (RGB: {R, B, G}), TUSER[0] = SOF,
  TLAST = EOL. Lines of WIDTH pixels, a multiple of PPC, at most MAX_COLS. TKEEP / TSTRB / TID / TDEST ignored.
- Output: the same layout (YUV 4:4:4: component 0 Y, 1 U, 2 V), zero padded to whole bytes, TKEEP / TSTRB all ones.
  Lines of WIDTHOUT pixels; if WIDTHOUT is not a multiple of PPC the last beat of a line is padded with zero pixels.
- IN422: the input pixel k = {C, Y} in `TDATA[2k*BPC +: 2*BPC]`, Cb on even pixels, the upper bits ignored (IAS0:
  48-bit bus, the receiver's 32 bits in the low half). Outputs RGB / 4:4:4 as above; 4:2:2 and 4:2:0 as {C, Y}
  pixels in the low 2*PPC*BPC bits (4:2:0: chroma 0 on the odd lines). 4:2:2 / 4:2:0 widths even; 4:2:0 lines of
  more than 2 beats. The 4:2:0 output runs one line behind the input (the last line leaves after the frame's input).
- Frames: a frame starts at an SOF beat while both cores are started (AP_CTRL) and GPIO [0] (video in) is set;
  until then that beat waits (back-pressure, as the AMD core). Beats outside a frame are dropped. The frame has
  HEIGHTIN lines; lines beyond are dropped, and an SOF that comes early ends the frame (its lines then stand for
  the whole frame: the clamp uses the last line received). The output always has HEIGHTOUT lines.
- The input waits (back-pressure) only when the line ring is full (upscaling, or the output side behind), and
  between frames until the previous frame has left the vertical filter.
- **Frame drop** (own behaviour, 2026-12-07): an SOF that cuts a frame short while that frame still has more than
  `WAIT_LINES` (parameter, 2) output lines to go drops its own frame whole: the SOF beat and the rest of the frame
  are taken at full speed and discarded, counted at 0x20040, and the next SOF is looked at afresh. After a frame
  cut short the output side has to make the rest of it from its last line, up to a frame time when a stall upstream
  made the frame lose most of its lines; a sensor cannot wait that long, so waiting made the next frame lose its
  lines too, frame after frame (seen on the KV260: 10-bit 4800x3600, Board results). Complete frames are not
  affected: after one, the next SOF waits for the output side however long it takes, as before.

## Design

Every register runs free (no clock enable from back-pressure, as the other cores); the stages decide from FIFO room.

**Vertical (d9isp_scaler_v)**
- Line ring: 8 slots of ceil(MAX_COLS / PPC) beats (input line k in slot k mod 8), two slots per true dual-port
  RAM, one port each: a slot is either written by the input or read by the output, never both. 4 ppc, 10 bits,
  MAX_COLS 5120: 4 RAMs of 4096 x 120 = 8 UltraRAMs.
- Input side: writes lines as they come while line k < (lowest line the current output line needs) + 8.
- Output side, per output line: position, phase and needed line (i + 3, clamped), wait until that line is complete
  (or the input frame ended), slot of each tap (clamped line mod 8) and the line's coefficients (LUTRAM, read
  once per line), then one beat per clock: all 8 slots read at the same address (port addresses registered, RAM
  read latency 4), each tap takes its slot (two registers), PPC x 3 filters (`d9isp_scaler_fir6`, latency 8; since
  2026-12-22 the sums are in the DSPs: three tap pairs, in each the even tap's DSP makes its product (pair 0 adds the
  rounding 2048) and the odd tap's DSP, whose operands come one clock later, adds its product to it in its own
  adder; the three pair sums are registered and added by one three-input adder in LUTs (not in a DSP: Vivado 2025.2
  then loses a register; `sim/isp/fir6_net.tcl` compares the synthesized filter with the RTL), then
  clamp. Before: 6 multipliers with a fabric register each and a fabric adder tree. Same values out for every
  input, `sim/isp/tb_fir6_eq.sv` compares the two). Issue to output FIFO: 15
  clocks; 10 clocks of overhead per output line. Output FIFO with a reservation per issued beat (`d9isp_axis_out`).
  The flags the input side needs every clock (line below the ring limit, column within the line, last line) are
  registers computed from the next values of their operands.

**Horizontal (d9isp_scaler_h)**
- Window of the last NWB beats of the line (4 ppc: 3 beats = 12 pixels). Before the first beat it holds copies of
  pixel 0, after the line's last beat extra beats of copies of the last pixel come in (borders).
- Output j can be made once the window holds pixel i + 3; while beat m is the newest that is i <= PPC m + PPC - 4,
  and every output not yet made has i >= PPC m - 3, so its six taps lie in the window at a position given by
  (i + 3) mod PPC alone (4:1 mux at 4 ppc). Per clock up to PPC outputs (lanes) are made; the next input beat is
  taken once the window gives no further output (upscaling: several clocks per beat).
- Control per input beat (a Bresenham-type schedule). Positions are kept relative to the window, x - (newest
  pixel - 2) x 65536, so an output is in the window when its relative position is negative; its tap offset is
  then bits [16 +: log2 PPC] and its phase bits [15:10]. F = relative position of the first output not made yet,
  always in [0, rate). A window shift moves everything by -PPC x 65536, and the beat brought in gives exactly
  q or q + 1 outputs, q and rem0 being quotient and remainder of PPC x 65536 / PIXELRATE: q + 1 when F < rem0, and F
  becomes (F - rem0) mod rate. That is the only loop: a subtract, its sign, a 2:1 select. q, rem0 and the start
  values come from two small sequential dividers at each frame start (19 clocks). The first beat with outputs
  (where newest - 2 = 1; beat 0 at 4 ppc) gives ceil(65536 / rate) outputs and F = (-65536) mod rate.
- Within a beat a counter of its outputs left (with precomputed "> l" flags) makes up to PPC per clock (lanes);
  the lane positions are registers that advance by PPC x rate, or reload from F at a shift. After the line's last
  beat ceil(3 / PPC) border beats always follow; outputs past WIDTHOUT made in them are dropped by their index (the
  valid lanes stay a prefix), as are the line's first and last outputs marked for TUSER / TLAST.
- Each lane: taps and coefficients (per-lane LUTRAM copy, read at the lane's phase) registered twice (the second
  coefficient register once per filter), 3 filters (latency 8), the colour conversion (12 stages: DSP operand,
  product and output registers and a fabric register before each sum; B - Y and R - Y in the DSP pre-adder; a
  delay of the same length when off), then a gearbox packing the lanes into PPC-pixel beats (TUSER on the frame's
  first, TLAST on each line's last, a padded beat for the remainder), a register, and a 32-deep output FIFO; the
  decision runs only while that FIFO has room for everything in flight (decision to FIFO: 24 clocks).

**YUV 4:2:2 in (IN422, `d9isp_scaler_yuv.v`)**
- The vertical part filters NC = 2 components per pixel (Y and C; a column's chroma is all Cb or all Cr): 2 ppc x 2
  filters, ring beats of 2 x 16 bits (4 UltraRAMs at MAX_COLS 4096).
- `d9isp_scaler_up422` between the vertical and the horizontal part: holds one beat until the next one (its last
  pair needs the next pair's chroma) or its line end, makes the 4:4:4 beat, and puts it into a 2-entry FIFO whose
  fill is a register (the horizontal part's take does not reach back into the vertical part combinationally).
- The horizontal part with `CSC` 2: YUV -> RGB in the same 12 stages as the RGB -> YUV of `CSC` 1 (u, v; four
  products with DSP A / M / P and a fabric register; 404 u + 595 v; Y plus / minus the shifted sums; clamp).
- `d9isp_scaler_fmt` after the horizontal part's FIFO: one beat per clock while its own 16-deep FIFO has room for
  everything in flight. 4:2:2: the [1 2 1] chroma filter over the beat and the previous beat's last pixel. 4:2:0: a
  line buffer LB[x] = {Y of line n-1, chroma of line n-1, chroma of line n-2} (1 UltraRAM at MAX_OUT 8192, 2 ppc);
  each beat of line n reads LB[x], writes {Y, chroma of line n, chroma of line n-1} back, and sends line n-1 (with
  the vertical [1 2 1] of lines n-2, n-1, n on even lines, chroma 0 on odd ones); after the frame's last beat the
  last line is sent from the buffer alone (its next line clamped to itself). Read at the beat's first stage, write
  three clocks later: a beat is read again one line later, so lines need more than 2 beats.

The driver's phase table (0x4000, per output clock the input index and phase of each lane) describes the same
schedule for the HLS core; d9isp_scaler derives it from PIXELRATE and ignores the table writes.

## Registers (AXI4-Lite, 256 KB, VPSS scaler-only map)

| Offset | Name | Use |
|---|---|---|
| 0x00000 | H AP_CTRL | [0] ap_start, [1] ap_done (end of frame, clear on read), [2] ap_idle, [7] auto_restart; the driver writes 0x81 at stream on |
| 0x00004 / 08 / 0C | H GIE / IER / ISR | as HLS cores (no interrupt output: the DT has none) |
| 0x00010 | H HEIGHT | output height, stored only |
| 0x00018 | H WIDTHIN | stored only (lines come from the vertical part) |
| 0x00020 | H WIDTHOUT | output width |
| 0x00028 | H COLORMODE | stored only |
| 0x00030 | H PIXELRATE | WIDTHIN x 65536 / WIDTHOUT |
| 0x00038 | H COLORMODEOUT | 1 (YUV 4:4:4) with V COLORMODE 0 (RGB): colour conversion on; with `OUT422` also 2 (4:2:2) and 3 (4:2:0), converted and subsampled |
| 0x00040 | H CSC_MATRIX | own addition (2026-12-19): RGB -> YUV coefficients, 0 AMD VPSS (out of reset, `CSC_MATRIX_DEFAULT`), 1 BT.601 full range, 2 BT.709 full range, 3 BT.601 limited range, 4 BT.709 limited range (2026-12-20); 5..7 are taken as 0 (before 2026-12-20 two bits, 3 taken as 0). Taken at each frame start; reset by `aresetn_ctrl` (the driver writes it at every stream on) |
| 0x00800 | H coefficients | 64 phases x 3 words, word 3 x phase + j = {tap 2j+1, tap 2j}, signed 16 bits, write only |
| 0x04000 | H phase table | accepted and ignored |
| 0x10000 | GPIO DATA | [0] video in (frames may start), [1] IP AXIS (0 holds the stream part in reset); read back |
| 0x10004 | GPIO TRI | stored only |
| 0x20000 | V AP_CTRL | as H AP_CTRL (both are set and cleared by the same frames) |
| 0x20004 / 08 / 0C | V GIE / IER / ISR | as H |
| 0x20010 | V HEIGHTIN | input height |
| 0x20018 | V WIDTH | input width (line length) |
| 0x20020 | V HEIGHTOUT | output height |
| 0x20028 | V LINERATE | HEIGHTIN x 65536 / HEIGHTOUT |
| 0x20030 | V COLORMODE | 0 RGB in |
| 0x20040 | V frames dropped | own addition, read only: frames dropped at the input (Frame drop above); 0 after aresetn_ctrl |
| 0x20078 | BYPASS | own addition (the driver does not use it): [0] requested, [8] in effect (read only). Bypassed, both filters take the identity row (tap 2 = 4096) instead of the tables: at 1:1 every pixel passes unchanged, scaled each output pixel is the input pixel at its position (nearest, rounded down). Colour conversion and output format stay as configured. Taken at each frame start. After configuration 0 (BYPASS_DEFAULT): filtered, as the driver expects. Like the coefficients, the request survives aresetn_ctrl (pulsed by the driver at stream off), so it can be set before streaming. |
| 0x20800 | V coefficients | as H, write only |

Sizes, rates and colour modes are taken at each frame start; coefficient writes take effect at once (the driver
writes them before ap_start). `aresetn_ctrl` (pulsed by the driver at stream off) is synchronised and resets
everything but the coefficient tables; the driver then sets GPIO [1] again, and [0] at stream on.

## Verification

`sim/isp/test_scaler.py` (cocotb + Verilator, `ISP_TOP=d9isp_scaler python run_sim.py`), every output pixel compared
bit-exactly with a numpy model of the arithmetic above; coefficients are own Lanczos-2 tables and random tables
(signed, any sum: exercises the clamps); the driver's tables are not part of the repo.

| Test | What |
|---|---|
| regs | register read-back, GPIO, coefficient reads 0, a single frame: ap_done / ap_idle, clear on read |
| downscale | 64x40 -> 28x18, 96x30 -> 40x13, 128x64 -> 16x8 (8:1), 80x48 -> 64x44; random and smooth images, Lanczos and random tables |
| upscale_and_mixed | 32x20 -> 72x46, 64x16 -> 40x37 (H down, V up), 24x40 -> 64x18 (H up, V down) |
| wide_lines | sensor-length lines: 4208x4 -> 4800x5 (H and V up), 4208x5 -> 1920x3, 4656x3 -> 4656x3 |
| long_output_stalls | output ready in bursts (ready 20-400 clocks, then not ready 50-600): 4208x6 -> 4800x7, 4208x5 -> 4208x5, 4208x6 -> 1920x3, two frames each |
| v_upscale_board_ratio | the board's vertical ratio (3120 -> 3600 = 0.8667): 64x78 -> 64x90, 256x39 -> 256x45, 4208x13 -> 4208x15, two frames each, 60 % output stalls |
| identity_and_csc | 1:1 with the phase-0 identity row returns the input; RGB -> YUV 4:4:4 at 1:1 and scaled |
| odd_output_width | WIDTHOUT 30, 29, 13 at PPC 4: padded last beat, TLAST |
| frames_and_boundaries | SOF waits for ap_start, back-to-back frames, junk before SOF, extra lines, a frame cut short by the next SOF (that frame dropped, counter 1), the frame after it exact |
| cut_frame_drops_next | the board's lock-in back to back, 64x20 -> 72x24, 30 % output stalls: F0 whole, F1 cut short (10 of 20 lines), F2 dropped at full input speed, F3 whole and exact (it waits for F1's rest) |
| cut_frame_short_rest_waits | 2:1 down, a frame cut short with exactly 2 output lines left: the cutting SOF waits, both frames exact, nothing dropped |
| back_pressure_keeps_whole_frames | three whole 4208x6 -> 4800x7 frames back to back under the bursty output stalls: all exact, nothing dropped |
| reset_paths | GPIO IP AXIS reset and aresetn_ctrl inside a frame, then exact frames with the tables kept |
| throughput | 1:1 and 2:1 at full rate: 256x24 at 4 ppc, 1536 input beats in 1646 / 1537 cycles (the 1:1 overhead is the vertical part's 10 clocks per line) |

All 14 pass for PPC 4, 2, 1 at 10 bits and PPC 2 at 8 bits (56 of 56, 2026-12-07, with the frame drop; again
after the YUV 4:2:2 additions). With the frame drop taken out, frames_and_boundaries and cut_frame_drops_next fail.

`sim/isp/test_scaler422.py` (`ISP_TOP=d9isp_scaler ISP_IN422=1 python run_sim.py`: IN422 1, CSC 2) does the same for
the IAS0 configuration: random Y / Cb / Cr frames, every output pixel against the numpy model of "With YUV 4:2:2
in", in all four output formats.

| Test | What |
|---|---|
| regs_and_identity | colour modes read back; 1:1 with the identity row in RGB, 4:4:4, 4:2:2, 4:2:0 (the chroma conversions alone) |
| scaled_all_modes | 64x40 -> 40x24, 32x20 -> 56x34, 64x16 -> 40x30, 48x30 -> 64x18, 96x24 -> 24x12, Lanczos and random tables, every output format, two frames each |
| ias0_sizes | 4096-pixel AP1302 lines to 1920 (RGB, 4:2:0), 1920 to 3840 (4:2:0, 4:2:2) |
| yuv420_lines | 4:2:0 with odd and even heights, one-line frames, three frames back to back, mode changes between frames |
| output_stalls | the bursty output (ready 20-400 clocks, then 50-600 not) with 4:2:0 and RGB, 512x6 -> 640x7 |
| throughput | 1:1 512x12 at full rate: 3072 input beats in 3073 clocks (RGB and 4:2:0) |

All 6 pass at PPC 2 / 8 bits (the IAS0 configuration), PPC 4 / 8 bits and PPC 2 / 10 bits (2026-12-07).

Out of context (`M:\kria_isp_check\ooc450\scaler_ooc.tcl`, Vivado 2025.2, xck26-sfvc784-2LV-c, -retiming, placed and
routed, 2.5 ns, BPC 10, MAX_COLS 5120): see the table below. How the horizontal control got there: the first
version missed 400 MHz by 1.51 ns (RGB -> YUV sum of three products in one clock through a DSP cascade), then by
0.62 ns (a per-clock decision loop with full compares; Vivado folding the tap, coefficient and URAM output
registers into the DSP A/B inputs, so that URAM / LUTRAM / mux outputs drove DSP inputs directly; DSP outputs
straight into fabric adders; the AXI read mux), then by 0.64 ns ("outputs left in the line" in the loop). Positions
relative to the window (sign bit = in the window) gave +0.083 ns alone at 4 ppc but -0.063 ns in the full design,
and with the line-end bookkeeping out of the loop -0.077 ns alone: a loop that decides from up to PPC + 1 positions
per clock how many outputs to make and then selects the next positions (adder -> one-hot select, wide fanout) does
not fit 2.5 ns at 4 ppc on the -2LV part. 2 ppc met it (+0.059 ns). The per-beat schedule above replaces that loop
by a subtract-and-select per beat.

| Horizontal control | PPC 4 | PPC 2 |
|---|---|---|
| per clock, positions relative to the window (line end out of the loop) | -0.077 ns | +0.059 ns |
| per beat schedule (this version) | +0.016 ns: 9092 LUT (93 LUTRAM), 12473 FF, 8 URAM, 164 DSP | +0.120 ns: 5382 LUT (55 LUTRAM), 6661 FF, 8 URAM, 82 DSP |

OUT422 and CSC_MATRIX (2026-12-19): `test_scaler_out422` (`ISP_OUT422=1`) 7 of 7 at PPC 4 / 10 bits and PPC 2 / 8 bits
(all modes, all three matrices with saturated colours, camera sizes 4208 -> 1920 / 1440, 1920 -> 3840, 4:2:0 line
handling and mode changes, output stalls, throughput); `test_scaler` 16 of 16 with and without OUT422;
`test_scaler422` 6 of 6. `d9isp_scaler_fmt` got one more line-buffer read stage for 400 MHz (PL 4: lines need at least 5
beats; the tests' 16-pixel 4:2:0 case is now 24, the driver's minimum is 64). Out of context at 400 MHz with the 0.2 ns
extra uncertainty (`M:\kria_isp_check\o422\ooc.tcl`, PPC 4, BPC 10, MAX_COLS 5120, URAM, no -retiming):

| Build | WNS | LUT | FF | URAM | DSP |
|---|---|---|---|---|---|
| OUT422 0 (IAS1 before) | +0.103 ns | 9471 | 14494 | 8 | 164 |
| OUT422 1, read stage as before | -0.041 ns (URAM out -> fabric) | 10007 | 15361 | 10 | 164 |
| OUT422 1 + CSC_MATRIX | -0.011 ns (same path) | 9969 | 15347 | 10 | 164 |
| OUT422 1 + CSC_MATRIX + read stage (this version) | 0.000 ns (same path, 0 logic levels) | 9988 | 15307 | 10 | 164 |

Synthesis takes two of the read registers into the URAM; phys_opt then moves one into the fabric, so the URAM's
clock-to-out (1.7 ns) is the worst path; the full design build is the final check. The matrix select costs no DSP.

With the per-beat schedule the worst paths at 4 ppc are the fanout of the per-clock "take the next beat" decision
(beat done, input valid, FIFO room) to the beat counter, the lane positions and the input FIFO; at 2 ppc the URAM
output -> tap select.
BYPASS (2026-12-16): test `bypass` (identity row at 1:1, scaled and with RGB -> YUV; frames alternate, a write
mid-frame waits for the next frame), 15 of 15 at PPC 1, 2, 4 and 8 bit; test_scaler422 6 of 6 at PPC 2 and 4. Out of
context at 400 MHz (4 ppc, 10 bit, `M:\kria_isp_check\bypass\gs_ooc.tcl`): WNS +0.180 ns (worst path in the
horizontal lane schedule, not in the bypass); coefficient registers with the bypass mux +0.302 (H) / +0.366 (V) ns.
On the KV260 2026-12-16 (`Kria-TRIPLE-CAM_byp`, WNS +0.215 ns, `M:\kria_isp_check\bypass\kv_byp_test.sh` +
`byp_check.py`): BYPASS 0 after boot; IAS1 test patterns 2 / 3, XR30: bypassed 4208 x 3120 -> 1920 x 1080 (H rate
0x23111, V rate 0x2E38E) equals the nearest pixel of the bypassed 1:1 frame in every pixel (0 of 2.07 M differ),
filtered differs; at 1:1 filtered and bypassed are the same (the driver's phase-0 row is the identity). Written before
streaming the setting holds through the driver's reset; switched on while streaming in all three pipelines, the frame
rates stay (IAS1 30.01, IAS0 9.17, RPi 9.00 fps). 10 min soak and 30 start/stop cycles with BYPASS on in all five cores
(`kv_p1_soak.sh 10 30`): 17998 / 5398 / 5178 frames, 0 failures, BYPASS still 0x101 everywhere afterwards.

## Board results

KV260, 2026-12-07, kernel and device tree unchanged (`devicetree_lock.dtb`, kernel #5). `~/kv_scaler_ab.sh own`
captures the same frames as the AMD reference set (`~/scaler_amd`: `kv_scaler_ref.sh amd` on
`Kria-DUAL-AR1335_i2c`) and compares them file by file; `RGB=1 kv_scaler_ref.sh` captures 8-bit RGB, checked
against the model (`rgb_check.py`).

- The driver probes and programs the core unchanged (GPIO 0x2 after probe, AP_CTRL 0x4 idle).
- Two earlier builds with the per-clock decision loop, `Kria-DUAL-AR1335_scl`: scaler on the ISP clock (WNS -0.063 ns) and
  on the AXI clock (`SCALER_CLK axi`, WNS +0.009 ns). Both: **all frames that do not upscale are bit-identical**
  to the VPSS: colour bars and fade-to-grey at 1:1 (4208x3120), 1920x1080, 1280x720, 3840x2160, 640x480, 2104x3120
  (H only), 4208x1560 (V only), YUV 4:4:4 at 4208x3120 and 1920x1080, all seven solid colours.
- The 10-bit (XR30, 4 bytes per pixel) upscaled frames, 4800x3600 and 4208x3600, differed in both builds. At these
  sizes the stream ran at 27.9 fps instead of 30.01 (1.8 / 2.1 GB/s into DDR). The same sizes in 8-bit RGB (RGB3,
  3 bytes per pixel) run at 30.01 fps, and **all six RGB3 frames (bars and fade at 4208x3600, 4800x3600, 1920x1080)
  are bit-identical to the model**, i.e. to the VPSS arithmetic.
- **Per-beat schedule, scaler at 400 MHz** (`Kria-DUAL-AR1335_scl`, `... 200 4 own own isp`, WNS +0.033 ns, WHS
  +0.010 ns): 27 of 29 XR30 frames bit-identical to the VPSS, now including 4208x3600 (the faster scaler no longer
  adds to the back-pressure there); only the two 4800x3600 XR30 frames (the DDR overload) differ. The six RGB3
  frames are identical to the ones checked exact against the model (same md5s, both upscale sizes included).
- IAS1 30.01 fps at 1920x1080, 4208x3120, 1280x720 (RGB3); 1920x1080 colour bars md5 0cdabc27, the same as the
  AMD pipeline.
- **Frame buffer writer bursts** (`Kria-DUAL-AR1335_fb`: the build above with `FRMBUF_BURST` 16 -> 128 and
  `FRMBUF_OUTSTANDING` 4 -> 16, i.e. 2 KB -> 64 KB of writes in flight to HPC0; WNS +0.026 ns): 10-bit 4208x3600
  27.99 -> 30.01 fps, 4800x3600 27.92 -> 29.43 fps; 4800x1800 and 4800x3120 at 10 bits (1.0 / 1.8 GB/s) run at 30.01 fps
  and are exact against the model, so horizontal upscaling at 10 bits is correct. The A/B is unchanged (27 of 29
  identical). Only 10-bit 4800x3600, the one case still below 30 fps, comes out wrong. The writer settings
  128 / 16 are now the defaults.
- **Why 10-bit 4800x3600 fails** (2026-12-07, `~/kv_wrissue_test.sh`, `~/kv_llp_test.sh`, `x30_shift.py`): not the
  scaler, and not transactions in flight.
  - The same frames with the AR1335 line time stretched by 5 % (line_length_pck 4672 -> 4905, 28.8 fps) are
    bit-identical to the VPSS; so are +10, 20, 25, 50 and 100 %. The write path is about 2 % short of the
    2.07 GB/s at the full line rate (29.43 fps).
  - Raising the HPC0 AFI write issuing capability from 8 to 16 commands (WRISSUE, 0xFD360018 = 0xF, changeable at
    run time) changes nothing: 29.51 fps, same md5s. The limit is a rate, not latency.
  - Two things go wrong. (1) The first frame captured was decoded in the wrong Bayer phase: white and black right,
    green and magenta swapped, the two outer components equal (533 = mean of 1023 and 42). Its first line had
    found no room in the CSI-2 line buffer, and `d9isp_csi2rx` put SOF on the next line it took, so the frame
    started on an odd sensor row. Fixed in `d9isp_csi2_unpack`: such a frame is now dropped whole, later drops go in
    line pairs ([ISP_CSI2RX.md](ISP_CSI2RX.md), Dropped lines).
  - (2) The pipeline locks into delivering almost empty frames (`kv_csi_drop_test.sh`, `x30_rows.py`,
    `x30_map.py`; the same md5 in frames 2-6 before and after the receiver fix): output lines 6 to 3599 of a
    delivered frame are all one line, i.e. the scaler got about 7 input lines and repeated the last one to the
    output height. A frame that loses lines ends at the scaler only at the next SOF; the padding then keeps the
    output side busy for most of a frame time, the next frame's SOF waits, the receiver drops that frame's lines
    (or, since the fix, the whole frame), and so on. With the fix: 15.00 fps (every other frame dropped), colours
    right, frames still mostly padding. Not fixable in the receiver: the write path must keep up (with only
    ~8 lines of buffering, a 2 % shortfall leaves room for at most every other frame to be whole), and under
    overload a stage should drop a whole frame at its start instead of stalling.
  - Fixed with the scaler's frame drop (Frame drop under Streams; `Kria-DUAL-AR1335_drop`, WNS +0.008 ns, on the
    board 2026-12-07): 15.00 fps, the scaler drops every other frame (0x20040 counts 15 per second), and the
    frames that come out are whole pictures: bars output lines 0-3506 bit-identical to the VPSS, the last 93
    lines the clamp of the last line received (about 80 input lines, 2.6 %, lost in pairs during the frame; in
    the fade pattern they show as small vertical shifts). That is as good as it gets at this size with the write
    path 2 % short: exact 10-bit 4800x3600 at 30 fps needs a faster write path. Unchanged elsewhere: 10-bit
    4208x3600 (the size just within the write path) 12 of 12 frames identical, 30.01 fps, no frame dropped, no
    line dropped; A/B 27 of 29 as before; 30.01 fps at 1920x1080, 4208x3120, 1280x720; colour bars md5 0cdabc27.
  - PS side as read on the board (`kv_qos_dump.sh`): both frame buffer writers on HPC0 -> CCI -> DDR ports 1/2
    (shared with the APU, all writes normal class); HP0..HP3 unused; ports 3..5 typed video; AFI static QoS 0 and
    8 commands on all ports.
  - **Solved with a faster write path** (`FRMBUF_CLK_MHZ 300`, now the default: the IAS1 writer, `fb_interconnect`'s crossbar and
    HPC0 side, and HPC0 on a 300 MHz clock of their own; `isp_cdc` crosses 400 -> 300 MHz, the IAS0 writer stays at
    200 MHz behind the interconnect's own crossing). `Kria-DUAL-AR1335_fb300`, WNS +0.003 ns (300 MHz domain
    +0.004 ns, pulse width +0.167 ns), on the board 2026-12-07:
    - 10-bit 4800x3600: 24 of 24 frames (12 bars, 12 fade) bit-identical to the VPSS, 30.01 fps, CSI-2 ISR 0, no
      frame dropped by the scaler (`N=12 kv_csi_drop_test.sh`).
    - Headroom: 10-bit 5120x3600 (2.21 GB/s) and 5120x3840 (2.36 GB/s, 2.38 while lines arrive) at 30.01 fps, no
      line or frame dropped, every frame of a pattern the same md5, the whole frame there (`kv_size_check.sh`: right
      size, the last 400 rows all different, i.e. no padding). With IAS0 streaming 3840x2160 RGB24 at the same time
      (`kv_dual_load_test.sh`, 0.21 GB/s more through HPC0): 4800x3600 still 6 + 6 of 6 identical, 5120x3840
      unchanged, IAS0 8.60 fps with and without IAS1 (the AP1302 rate today; the `_drop` build gives 8.60 too).
    - Regressions: A/B **29 of 29** identical (the two 4800x3600 frames now included), 30.01 fps at 1920x1080,
      4208x3120, 1280x720; colour bars md5 0cdabc27 4 of 4.
    - So the limit scaled with the clock of the PL side (writer, interconnect, HPC0's PL port: about 2.03 GB/s
      of the 3.2 GB/s raw at 200 MHz), not something in the CCI or DDR; HP1 is not needed. The receiver's drop
      handling and the scaler's frame drop stay as safety nets for real overload.

### IAS0 (YUV 4:2:2 in)

`Kria-DUAL-AR1335_scl0` (the `_fb300` design with `SCALER0 own`; WNS +0.027 ns, 200 MHz domain +0.195 ns), KV260
2026-12-07: the driver probes and programs the core unchanged (AP_CTRL 0x4, GPIO 0x2 after probe).

- A file-by-file A/B against the AMD set of an earlier boot (`kv_scaler0_ab.sh`) does not work for IAS0: after a
  reboot the AP1302 test patterns come out differently (colour bars' white at 175 / 176 instead of 247, with
  either scaler) and cycle through a few pictures frame by frame. So the check is within one session against the
  model, which reproduces AMD's frames bit for bit (above): `kv_scaler0_multi.sh` captures, per pattern and output
  format, the 1:1 4:4:4 frames (the input pictures: Y, and Cb / Cr at the even pixels, which 4:4:4 passes
  unchanged; their odd chroma is checked against the model's upsampling) and N consecutive frames at each size;
  `model_states.py` (u4x `~/kria_scaler0`) requires every frame to equal the model of one input picture.
- From the AP1302 at 1920x1080, outputs 960x540, 1280x720, 1366x768, 960x1080, 1920x540 and 1:1 in RGB, 4:4:4,
  4:2:2 and 4:2:0: **every frame exact** for the noise pattern, and for the bars every frame whose input picture
  was among those captured (the bars cycle through more than the 8 caught); 4:4:4 1:1 odd chroma = model in 8 of 8
  pictures. From the AP1302 at 4096x3072 (the camera's mode): 1920x1080, 3840x2160 and 1:1 in all four formats
  exact likewise (57 of 72 frames; the others' input pictures were not among the 6 caught).
- 2560x1440 from 1920x1080 (1.33x up) is not exact: rows match down to output row 45, after that each row is the
  model's row 2-3 further down, i.e. the receiver dropped line pairs. The AP1302 delivers its lines in bursts that
  a 2 ppc, 200 MHz scaler cannot take at this upscale; AMD's core is overloaded there too (21.5 fps), but in that
  earlier session it lost whole frames and kept the rest exact. A faster clock for this scaler (it meets 400 MHz)
  would remove the overload.
- IAS1 unchanged: A/B 29 of 29, 30.01 fps; colour bars 0cdabc27 4 of 4; both cameras together (IAS1 10-bit
  4800x3600 exact at 30 fps while IAS0 streams 3840x2160).
- `Kria-TRIPLE-CAM_p1b` (2026-12-08: the scaler on the receiver's 32-bit bus, `S_TDATA_W` 32, no
  `axis_subset_conv_ias0`, and the own frame buffer writer behind it): noise pattern 140 of 140 frames exact in RGB,
  4:4:4, 4:2:2 and 4:2:0 at 1:1 and five scaled sizes; the bars as above (frames whose input picture was not
  caught stay unmatched, each within 1..5 levels of a caught one and repeating byte for byte). IAS1 at 2 pixels per
  clock: A/B 29 of 29 against the 4 ppc build.