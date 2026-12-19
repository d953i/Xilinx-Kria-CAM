# Auto White Balance and Auto Exposure for AR1335 on the IAS connector

Two Verilog blocks in `sources/isp/` add auto white balance (AWB) and auto exposure (AE)
to the `IAS-AR1335` design. The sensor connects directly to the FPGA through the IAS1 connector, not through the AP1302 ISP.
Both blocks work on the raw 10-bit Bayer stream. With `ISP_10BIT` (the default) the demosaic and the
gamma LUT stay 10-bit too, and the data is cut to 8 bits only after the gamma LUT (see
[10-bit demosaic and gamma](#10-bit-demosaic-and-gamma-isp_10bit)).

```
AR1335 --MIPI 4L RAW10--> mipi_csi2_rx_subsyst_0 --video_out--> isp_awb_0 --> isp_ae_0 --> axis_subset_conv0 (RAW10)
                                                                   |            |   --> v_demosaic (10) --> isp_ccm_0 (10) --> v_gamma_lut (10)
                                                                   |            |   --> axis_subset_conv1 (10->8) --> scaler --> v_frmbuf_wr
                                                         AXI-Lite + irq   AXI-Lite + irq
                                                                                |  sensor request (lines, analog gain)
                                                    Linux d9isp-ae <---------+  answer (APPLY)
                                                         | V4L2_CID_EXPOSURE / _ANALOGUE_GAIN
                                                    ar1335 driver --> iic2cam (AXI IIC) --> IIC_CAM pads --> AR1335
```

`scripts/create_project.tcl` inserts the blocks when `CAMERA` is `IAS-AR1335` or `DUAL-AR1335` (the same IAS1
pipeline plus the AP1302 camera on IAS0) and `AE_AWB` is `1` (the default). Both modes are supported. `4K-UHD` uses 2 pixels per clock (TDATA 24 bits) and
`FullHD` uses 1 pixel per clock (TDATA 16 bits). The video, the register interfaces and the interrupts all run on
`cpu_clk/clk_out2` (300 MHz). The AXI-Lite slaves hang off `vpss_interconnect` (M05 = AWB, M06 = AE).
The register blocks sit at fixed addresses: **AWB at 0xA008_0000** and **AE at 0xA009_0000** (4 KB each),
right after the scaler at 0xA004_0000. The interrupts take the next `concat_irq2ps0` inputs after `iic2cam`:
**GIC SPI 94** (AWB) and **SPI 95** (AE). The CSI-2 RX through IIC already use SPI 89–93.

Out of reset, with no software involvement:

* Both blocks are in **BYPASS** (`BYPASS_DEFAULT = 1`): the video passes unmodified and AE asks for no sensor
  change, so the raw sensor image reaches the demosaic. Statistics run. `configure_ae_awb.sh` clears BYPASS
  and sets up the blocks; see [Bypass](#bypass-0x78-in-both-blocks).
* Once BYPASS is cleared without further setup: AWB runs in auto mode, gray-world with black level 0 and the CFA
  phase of `BAYER_DEFAULT` (GRBG in the KV260 build, see `BAYER` below). AE runs in auto mode with digital gain
  only, target mean 256 (25 % of RAW10).
* Sensor control is **off** (CTRL.SENSOR = 0) until the Linux driver `d9isp-ae` probes: it sets the block's
  limits from the sensor driver's controls and switches SENSOR, REQ_IRQ and AGAIN on. AE never touches the camera
  I2C itself; see [Sensor requests](#sensor-requests-and-the-d9isp-ae-driver).

## Files

| File | Purpose |
| --- | --- |
| `sources/isp/d9isp_awb.v` | AWB top (BD module reference) |
| `sources/isp/d9isp_ae.v` | AE top (BD module reference): statistics, control loop, sensor requests |
| `sources/isp/d9isp_px_gain.v` | Skid buffer, Bayer position and colour, and the 4-stage gain pipeline (DSP) |
| `sources/isp/d9isp_seq_alu.v` | Sequential multiply/divide for the per-frame control loops |
| `sources/isp/d9isp_axil_regs.v` | AXI4-Lite slave to register bus |
| `sim/isp/` | Verilator + cocotb testbench (`tb_d9isp.v`, `test_isp.py` with a model of the Linux driver, `run_sim.py`) |
| `_build_scripts` `linux-xlnx-6.18/files/drivers/media/platform/xilinx/d9isp-ae.c` | Linux driver that answers the sensor requests (patch 0009, `CONFIG_VIDEO_D9ISP_AE`) |

## Stream format

The stream uses AXI4-Stream video, as produced by the CSI-2 RX Video Format Bridge.
`TUSER[0]` marks the start of frame (SOF) and `TLAST` the end of line. `TDEST` (10 bits: data type and virtual channel) passes through unchanged.
Pixel `k` of a beat is `TDATA[k*10 +: 10]`. The blocks set the padding bits to zero.

New gains, black level and CFA phase take effect only on an SOF beat, never in the middle of a frame. Each block
adds 4 clock cycles of latency. Back-pressure is supported, and `s_axis_tready` is registered by a
skid buffer, so cascading the blocks adds no combinational `tready` path.

The statistics of frame *N* are frozen when the SOF of frame *N+1* arrives. The control loop then runs
for a few hundred clock cycles, and its result applies from the SOF of frame *N+2*.

## Auto white balance (`d9isp_awb`)

The pixel path is `out = clamp(((max(raw - BLACK, 0) * GAIN[colour]) + 0.5) >> 10)`. The gains are unsigned
Q6.10, where `0x0400` = 1.0 and the maximum is about 63.999.

Statistics are collected per frame, inside the ROI. Only pixels whose raw value lies in `[LOW, HIGH]` count, which leaves out
black and clipped pixels. For each of R, G (Gr + Gb) and B the block records the sum and count of the black-corrected values.

In auto mode the block applies the gray-world algorithm:

```
mean_X   = sum_X / count_X                      (MEAN_* registers, Q.8)
target_R = GAIN_G * mean_G / mean_R             target_B = GAIN_G * mean_G / mean_B
target   = clamp(target, GAIN_MIN, GAIN_MAX)
gain    += (target - gain) >> SPEED             (moves at least 1 LSB toward the target)
```

`GAIN_G` stays the manual value (default 1.0), so it acts as a global gain. A frame does not update
the gains if any channel count is below `MIN_COUNT` or any mean is 0.

The `BAYER` field must match the phase the `xilinx-demosaic` driver programs into v_demosaic:
0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR (the same encoding as v_demosaic). With that, AWB balances exactly the
channels the demosaic produces. On the KV260 that is GRBG (1): `configure_ar1335_ias.sh` asks for
`SRGGB10_1X10`, but the AR1335 driver answers with `SGRBG10_1X10` (its mode tables declare `BAYER_GRBG`), which
media-ctl propagates through the CSI-2 RX to the demosaic sink pad. `configure_ae_awb.sh` therefore defaults to
`AWB_BAYER=1`. Checked on the board (2026-12-05): with RGGB the AWB put its R/B gains (0.68) on the green pixels and
the picture turned magenta; with GRBG the R/G/B output means came out equal (67.7/67.8/67.7 of 255).

`BLACK` must be the sensor's data pedestal in 10-bit units. The driver's register tables do not set
`data_pedestal` (0x301E), so the sensor default applies. To measure it, cover the lens and read `MEAN_G / 256`
with `BLACK = 0`. On the KV260 AR1335 0x301E reads 0x2A (42), and `configure_ae_awb.sh` uses 42 by default.
Without it the pedestal is multiplied by AE's digital gain: on a printed colour chart in a dim room (digital
gain 4-13x, which was the AE/sensor desync described under "media-ctl and AE" below) black came out at 118 and
white at 160 of 255 with `BLACK = 0`, at 90 and 226 with `BLACK = 42`.

### AWB registers

| Offset | Name | Bits | Reset | Description |
| --- | --- | --- | --- | --- |
| 0x00 | CTRL | [0] ENABLE, [1] AUTO, [3:2] BAYER, [4] IRQ_EN | 0x03 (KV260 build 0x07: `BAYER_DEFAULT` 1) | ENABLE = 0 is pass-through. AUTO = 0 applies the GAIN_R/G/B registers. |
| 0x04 | STATUS | [0] FRAME (W1C), [1] UPDATED (W1C), [8] BUSY (RO) | 0 | FRAME: new statistics are ready. `irq = IRQ_EN & FRAME`. |
| 0x08 | BLACK | [9:0] | 0 | Black level subtracted before the gains |
| 0x0C | THRESH | [9:0] LOW, [25:16] HIGH | 8 / 999 | Raw value range counted in the statistics |
| 0x10 | SPEED | [2:0] | 3 | Each update closes 1/2^SPEED of the gap to the target |
| 0x14 | GAIN_LIMIT | [15:0] MIN, [31:16] MAX | 0.25 / 8.0 | Limits on the auto R/B gains |
| 0x18 | GAIN_R | [15:0] | 1.0 | Manual R gain |
| 0x1C | GAIN_G | [15:0] | 1.0 | G gain, in both manual and auto mode |
| 0x20 | GAIN_B | [15:0] | 1.0 | Manual B gain |
| 0x24/28/2C | CUR_GAIN_R/G/B | [15:0] RO | | Gains applied to the current frame |
| 0x30 | ROI_X | [15:0] X0, [31:16] X1 | 0 / 0xFFFF | Statistics window, `X0 <= x < X1` (pixels) |
| 0x34 | ROI_Y | [15:0] Y0, [31:16] Y1 | 0 / 0xFFFF | Statistics window, `Y0 <= y < Y1` (lines) |
| 0x38 | MIN_COUNT | [31:0] | 1024 | Minimum pixel count per channel for an update |
| 0x40/44/48 | MEAN_R/G/B | [23:0] RO | | Last frame's means, Q.8 (divide by 256) |
| 0x4C/50/54 | COUNT_R/G/B | RO | | Last frame's pixel counts |
| 0x58 | FRAME_COUNT | RO | | Frames seen |
| 0x5C | FRAME_SIZE | [15:0] width, [31:16] lines, RO | | Measured from the stream |
| 0x78 | BYPASS | [0] BYPASS, [8] ACTIVE (RO) | 0x101 | See [Bypass](#bypass-0x78-in-both-blocks) |
| 0x7C | ID | RO | 0x41574231 | "AWB1" |

## Auto exposure (`d9isp_ae`)

The pixel path is `out = clamp((in * DGAIN + 0.5) >> 10)`, with the digital gain in Q6.10.

Statistics cover every pixel inside the ROI. AE sits after AWB, so it measures white-balanced data. Per
frame the block records the sum, the count, and the number of pixels `>= SAT_TH`. The mean of all Bayer pixels
is about (R + 2G + B) / 4.

The control loop runs once every `PERIOD` frames, or every `SENSOR_DELAY + 1` frames if that is longer
and SENSOR is on:

```
E      = total exposure, Q.10 in "sensor lines x analog gain x digital gain"   (EXPOSURE register)
L      = sensor lines in effect (1 when SENSOR = 0)
A      = sensor analog gain in effect (1.0 unless SENSOR = 1 and AGAIN = 1)
E_tgt  = L * A * TARGET / mean          (the statistics are taken before this block's digital gain)
         if SAT_COUNT > COUNT >> SAT_SHIFT:              E_tgt = min(E_tgt, 7/8 E)   (highlight protection)
         else if SAT_COUNT > COUNT >> (SAT_SHIFT + 1):   E_tgt = min(E_tgt, E)       (hysteresis: no increase)
E     += (E_tgt - E) >> SPEED,
         clamped to [LINES_MIN * AGAIN_MIN * DGAIN_MIN, LINES_MAX * AGAIN_MAX * DGAIN_MAX]
mean_o = mean x the digital gain of the frame the statistics come from          (MEAN_OUT register)
no update (CONVERGED) while |mean_o - TARGET| <= TOLERANCE and highlights are not over the upper limit,
         or while mean_o < TARGET and highlights are between the two limits
```

The dead band is on the output's mean: on the raw mean (before 2026-12-18) a loop that holds a digital gain other
than 1.0 never converged and stepped E every period (IAS1 on the board: mean 231.7, digital gain 1.10). SAT_TH
compares the pixels after AWB, which subtracts the black level: a clipped green pixel arrives as 1023 - BLACK, so the
d9isp driver's default for SAT_TH is 1015 - BLACK (black level from the device tree) instead of the reset value 1015.

* **SENSOR = 0:** E is the digital gain. This mode is fully automatic, needs no software, and does not
  touch the sensor. Because it only uses gain, it cannot recover highlights that the sensor already clipped.
* **SENSOR = 1:** E is split in this order, so that the sensor collects as much light as it can before
  anything amplifies it:
  1. integration lines, `lines = clamp(floor(E), LINES_MIN, LINES_MAX)`;
  2. with AGAIN = 1, analog gain: `G = E / lines`, clamped to [AGAIN_MIN, AGAIN_MAX];
  3. digital gain for the rest, `G / A`, where A is the analog gain the sensor really gets: the driver rounds G
     **down** to a sensor step (AR1335 `2^(c-1) * (1 + f/16)`, 1.0 to 7.75 in steps of 1/16 to 1/4; IMX519
     `1024 / (1024 - code)`, 1.0 to 16.0 in steps of 0.1 % to 1.6 %). While A is inside its limits the digital
     gain is only the rounding remainder (AR1335 1.0 to 1.0625). Beyond AGAIN_MAX it carries the extra gain.

  Analog gain is applied before the ADC, so it raises the signal without the quantization steps a digital
  gain on 10-bit data leaves behind. When the lines or the analog gain change, the block posts a sensor request
  and the driver sets both on the sensor (next section). The new digital gain applies `SENSOR_DELAY` frames
  after the frame in which the request was answered, so it lands on the same frame as the new exposure. The
  testbench sensor model uses 2 frames for both.

With `AUTO = 0`, the block applies the manual `DGAIN` and, with SENSOR = 1, requests the manual `LINES` (and,
with AGAIN = 1, the manual `AGAIN`) whenever they differ from the last request. When AUTO is switched on, the loop
starts from the lines and analog gain in effect and the current digital gain. Switching SENSOR or AGAIN on, or
clearing BYPASS, makes the next chance request both again even if they did not change. Switching AGAIN off leaves
the sensor at the last analog gain set. The loop still converges, because it measures the result and treats A
as 1.0.

### Sensor requests and the d9isp-ae driver

`d9isp_ae` does not drive the camera I2C. The sensor driver stays the only master of its sensor; the FPGA block and
the Linux driver `d9isp-ae` (`_build_scripts`, `linux-xlnx-6.18/files/drivers/media/platform/xilinx/
d9isp-ae.c`, patch 0009) share the work:

| FPGA (`d9isp_ae`) | Linux (`d9isp-ae`) |
|---|---|
| statistics, the exposure loop, the split into lines / analog / digital gain, the digital gain and its timing | sensor knowledge: exposure range, analog gain steps (code table per sensor), grouped parameter hold, power state |
| posts a request when lines or analog gain change: `REQ` (lines, gain flag, pending), `REQ_AGAIN`, STATUS.REQ, interrupt with CTRL.REQ_IRQ | on the interrupt: clamps the lines to `V4L2_CID_EXPOSURE`'s range, rounds the gain down to a `V4L2_CID_ANALOGUE_GAIN` code |
| takes the answer (`APPLY`): those values are in effect, the residual digital gain comes from them | writes `APPLY` first, then sets both controls on the sensor subdev (inside the sensor's grouped hold `0x0104` while it streams) |
| line / gain limits in `LINES_LIMIT`, `AGAIN_LIMIT`; a write to either makes the next frame split the unchanged E again | keeps them on the controls' ranges, at every request and every frame interrupt (CTRL.IRQ), so a mode change moves them |
| `SYNC`: values in effect set by someone else; the next frame recomputes E from them | on every frame interrupt: if the sensor's exposure or gain control is not what it last told the block (the sensor driver clamped the exposure at a mode change, a user set a control), writes SYNC |

The request protocol:

* A request is posted only while SENSOR is on and BYPASS off, and only one is pending at a time. In auto mode the
  control FSM waits for the answer before it works out the digital gain; in manual mode it is posted whenever
  `LINES` / `AGAIN` differ from the last request.
* `APPLY` (0x34) `[15:0]` lines, `[31:16]` analog gain (Q6.10) answers the pending request and clears STATUS.REQ
  (and with it the interrupt). Written while nothing is pending, it only sets the values in effect.
* `SYNC` (0x70), same format, sets the values in effect and never answers a request, so the driver can write it
  without racing a request the block posts at that moment. The next frame recomputes E from them (as when SENSOR
  is switched on). The driver writes it at probe and whenever the sensor's controls changed without it.
* Limits: a write to `LINES_LIMIT` or `AGAIN_LIMIT` makes the next frame split the unchanged E again (lines first,
  then analog gain, then digital gain) and request the result. Without that, an AE that sits at its old line limit
  in a converged loop would keep the extra digital gain when a mode allows more lines (it posts nothing while it
  is converged).
* Without an answer for `REQ_TMO` (0x64) frame starts (8 out of reset, 0 = wait forever) the request lapses:
  STATUS.TMO, the lapsed count in `REQ_STAT`, and the requested values count as applied. Without the driver the
  loop thus keeps running on its own numbers; `configure_ae_awb.sh` leaves SENSOR off when the driver is not bound.
* The driver answers within the frame: its interrupt thread reads two registers, writes one and then does the
  I2C writes (about 0.5 ms at 400 kHz). The sensor drivers skip the I2C write while the sensor is powered down
  (`imx519` runtime PM) and keep the value; the driver writes the hold only when the sensor is in use.

Because the values go through the sensor driver's controls, the controls always show what the sensor has
(`v4l2-ctl -d /dev/v4l-subdevN -C exposure,analogue_gain`), and the sensor driver writes them again whenever it
reprograms the sensor: `imx519` at every STREAMON, `ar1335` after a mode table (`set_fmt`). A stream restart can
therefore no longer leave the sensor at the driver's defaults while the AE believes its own values, which the
previous design had to work around (below). A mode change can still change the controls themselves (the `imx519`
driver clamps the exposure to the new frame length); the frame-interrupt check covers that: on the KV260 the first
version without it left the AE at 3715 lines and its old limit while the IMX519 ran 1080p at 1147 lines, because at
its limits the AE had nothing new to request.

**AR1335 controls.** The KV260 `ar1335` driver is a VeriSilicon `vvcam` port that had no V4L2 controls (exposure and
gain only through `VVSENSORIOC_*` ioctls). `_build_scripts` adds `V4L2_CID_EXPOSURE` (0x0202, up to the mode table's
`frame_length_lines` - 1, default the table's integration time) and `V4L2_CID_ANALOGUE_GAIN` (code `c << 4 | f`,
0x10..0x3F = 1.0..7.75, written as `0x305E = 0x2000 | code`: sensor digital gain 1.0). `set_fmt` writes the mode
table and then both controls again. The `imx519` driver (Raspberry Pi kernel) has both controls already
(analog gain code 0..960 at 0x0204).

**Before 2026-12-08** `d9isp_ae` wrote the sensor itself: an I2C write sequencer (`isp_i2c_seq.v`) wired-AND with the
AXI IIC, a bus lock with Linux over two EMIO GPIOs (kernel patch 0006), `isp_i2c_arb.v` for the two AE blocks of
TRIPLE-CAM, CTRL.MUX and mux idle-state settings, the Sony gain code in `isp_ae_aq`, and a rewrite after a stream
pause. All of it worked on the board (soaks without failed transfers), but every one of those pieces existed only
because two masters shared one bus and the FPGA had to know each sensor's registers. Moving the I2C to Linux removed
them: `d9isp_ae` went from 3927 to 2988 LUTs (out of context, 4 ppc, 400 MHz: WNS +0.073 -> +0.286 ns). The old
design is in the git history (docs and soak results in this file's history).

**2026-12-15:** in the TRIPLE-CAM build with lens shading (`Kria-TRIPLE-CAM_lsc`, WNS +0.026 ns at 400 MHz) the
tightest path was IAS1's `d9isp_ae`: `e_next` through the 40-bit compares with E_MIN / E_MAX (F_CLO / F_CHI) into
`e_next`'s clock enable, 6 logic levels. The two compares are now registered every clock (`e_lt_min`, `e_gt_max`) and
a wait state F_CHW between the two clamps lets the second compare see the clamped E: same results, one clock more
in a loop that runs once per frame. The committed and the new block pass the same 13 tests (with the new
`test_ae_limits`, the first to reach those clamps). The build with it (`Kria-TRIPLE-CAM_ae`) still had 23 of the 32
endpoints under 0.1 ns at 400 MHz in this block: the settings muxes in front of the ALU operands (`c_sensor` ->
`alu_b`, +0.038 ns) and STATUS.BUSY (`fst != F_IDLE`) in the register readback (+0.032 ns). Both are registered now
(`lines_eff`, `lmin_eff`, `lmax_eff`, `ag_eff`, `agmin_eff`, `agmax_eff`, `fsm_busy`): one clock later, like an answer
one clock later; 13 of 13 tests again (`Kria-TRIPLE-CAM_ae2`). In that build the AE's worst path is +0.053 ns
(`dg_new` count enable, 3 levels), 12 endpoints under 0.1 ns; the design's worst is elsewhere (+0.015 ns, frame buffer
writer). On the board (BIN md5 fc867dc7) the AE loop answered every request in the soak, no errors.

### AE registers

| Offset | Name | Bits | Reset | Description |
| --- | --- | --- | --- | --- |
| 0x00 | CTRL | [0] ENABLE, [1] AUTO, [2] SENSOR, [3] REQ_IRQ, [4] IRQ_EN, [6] AGAIN | 0x43 | SENSOR: lines (and with AGAIN analog gain) go to the sensor through requests; REQ_IRQ: interrupt while a request is pending; IRQ_EN: interrupt per frame (the driver's check). The driver sets SENSOR, REQ_IRQ, IRQ_EN and AGAIN at probe and clears the first three at removal. AGAIN's reset value is the `AGAIN_DEFAULT` parameter (1). |
| 0x04 | STATUS | [0] FRAME W1C, [1] UPDATED W1C, [2] REQ (RO), [3] TMO W1C, [4] CONVERGED, [9] BUSY | 0 | `irq = IRQ_EN & FRAME | REQ_IRQ & REQ`. REQ: a sensor request waits for APPLY; TMO: a request lapsed |
| 0x08 | TARGET | [9:0] TARGET, [31:16] TOLERANCE | 256 / 8 | Target mean and dead band, in pixel units |
| 0x0C | LOOP | [2:0] SPEED, [15:8] PERIOD, [23:16] SENSOR_DELAY | 2 / 1 / 2 | |
| 0x10 | DGAIN_LIMIT | [15:0] MIN, [31:16] MAX | 0.25 / 16.0 | Q6.10 |
| 0x14 | LINES_LIMIT | [15:0] MIN, [31:16] MAX | 8 / `LINES_MAX_DEFAULT` (3149; FullHD build 1573; IMX519 3715) | Sensor integration lines. The driver writes the sensor's exposure range here (and again after a mode change). |
| 0x18 | DGAIN | [15:0] | 1.0 | Manual digital gain |
| 0x1C | LINES | [15:0] | `LINES_DEFAULT` (3118; FullHD build 1512; IMX519 1000) | Manual lines |
| 0x20 | SAT | [9:0] SAT_TH, [19:16] SAT_SHIFT | 1015 / 6 | Highlight limits COUNT >> SAT_SHIFT (back off) and COUNT >> (SAT_SHIFT + 1) (no increase). SAT_SHIFT = 0 disables them. Set SAT_TH to at most 1023 - BLACK - 8 |
| 0x24 | ROI_X | [15:0] X0, [31:16] X1 | 0 / 0xFFFF | |
| 0x28 | ROI_Y | [15:0] Y0, [31:16] Y1 | 0 / 0xFFFF | |
| 0x2C | REQ | [15:0] lines, [16] analog gain requested (AGAIN), [31] pending, RO | 0 | The sensor request |
| 0x30 | REQ_AGAIN | [15:0] RO | 1.0 | Analog gain requested, Q6.10, within AGAIN_LIMIT (not rounded) |
| 0x34 | APPLY | [15:0] lines, [31:16] analog gain Q6.10 | `LINES_DEFAULT` / 1.0 | Software's answer: what the sensor gets. Completes a pending request; without one it sets the values in effect |
| 0x38 | MIN_COUNT | [31:0] | 1024 | |
| 0x3C | AGAIN_LIMIT | [15:0] MIN, [31:16] MAX | 1.0 / `AGAIN_MAX_DEFAULT` (7.75; IMX519 16.0) | Analog gain range, Q6.10. The driver writes the gains of the sensor's lowest and highest code here |
| 0x40 | MEAN | [23:0] RO | | Last frame's mean, Q.4 (divide by 16) |
| 0x44 | COUNT | RO | | |
| 0x48 | SAT_COUNT | RO | | |
| 0x4C | CUR_DGAIN | [15:0] RO | | Gain applied to the current frame |
| 0x50 | CUR_LINES | [15:0] RO | | Lines in effect (the last answer) |
| 0x54 | EXPOSURE | RO | | E, low 32 bits |
| 0x58 | FRAME_COUNT | RO | | |
| 0x5C | REQ_STAT | [15:0] requests, [23:16] lapsed, RO | 0 | The lapsed count saturates at 255 |
| 0x60 | FRAME_SIZE | [15:0] width, [31:16] lines | | |
| 0x64 | REQ_TMO | [7:0] | 8 | Frame starts a request waits for APPLY before it lapses; 0 = forever |
| 0x68 | AGAIN | [15:0] | 1.0 | Manual analog gain, Q6.10 |
| 0x6C | CUR_AGAIN | [15:0] RO | 1.0 | Analog gain in effect (the last answer), Q6.10 |
| 0x70 | SYNC | [15:0] lines, [31:16] analog gain Q6.10 | `LINES_DEFAULT` / 1.0 | The sensor's values, changed by someone else: in effect at once, E recomputed at the next frame; a pending request stays pending |
| 0x74 | MEAN_OUT | [23:0] RO | | Last frame's mean after its digital gain, Q.4: what TARGET and TOLERANCE are compared with |
| 0x78 | BYPASS | [0] BYPASS, [8] ACTIVE (RO) | 0x101 | See below |
| 0x7C | ID | RO | 0x41455F32 | "AE_2" (sensor requests; "AE_1" had its own I2C writer) |

### Bypass (0x78 in both blocks)

BYPASS takes a block out of the picture completely, for image tests:

* **Video.** From the next frame start the block outputs each beat exactly as it came in: TDATA bit for bit
  (padding included), TUSER, TDEST and TLAST unchanged. The raw beat travels through the same four pipeline
  stages next to the arithmetic and replaces its result at the output, so the latency stays the same and a
  frame is never mixed: it is either fully processed or fully raw. ACTIVE (bit 8) shows the state of the frame
  in the block now; it follows BYPASS at the next SOF.
* **AE and the sensor.** While BYPASS is set, AE stops its control loop and posts no sensor request, in auto
  or manual mode (a request already pending is still answered). The sensor keeps its last values; Linux can set
  exposure and gain through the sensor's controls without AE undoing it. Clearing BYPASS resynchronises: AE
  computes E from the lines and gains in effect and requests the integration time and the analog gain again at
  the next chance, even if they did not change.
* **Statistics** keep running in both blocks (they are taken from the input), so the raw means, counts and
  frame size can still be read.
* ENABLE = 0 is different: the block still runs its datapath with unity gains (also bit-exact), and AE in
  manual sensor mode still posts requests.

`_build_scripts/_configs_v4l2/configure_ae_awb.sh bypass [awb|ae]` and `... normal [awb|ae]` set and clear it;
the normal setup also clears it. Out of reset both blocks are bypassed (`BYPASS_DEFAULT = 1` in both modules;
set it to 0 to start with processing on).

Checked on the KV260 (2026-12-05, `Kria-IAS-AR1335_bypass`, 4208x3120 at 30 fps): after boot both blocks read
0x101, AE had sent no I2C sequence and the sensor kept the driver's 3118 lines and gain; the image was the raw
sensor picture (dark, green). `configure_ae_awb.sh` turned processing on (R/G/B output means 123/121/123).
`configure_ae_awb.sh bypass` while streaming took effect at the next frame and the AE sequence count and the
sensor's 0x0202/0x305E stayed unchanged for the next 4 s; `bypass awb` alone kept AE converging (mean 255) with
raw colours.

## Using it on the KV260 (Ubuntu from `_build_scripts`)

The blocks are transparent to the V4L2 media graph. `configure_ar1335_ias.sh` (media-ctl) and the
yavta scripts work unchanged, because the device tree still links `mipi_csi2_rx` straight to the demosaic.

`_build_scripts` provides:

* **Device tree.** `_configs_kernel/linux-xlnx-6.18/devicetree-kv260{,_1080P}/ar1335-ias.dts` have
  `isp_awb@a0080000` (`xlnx,generic-uio`, SPI 94) and `isp_ae@a0090000` (`d9isp,ae-2.0`, SPI 95,
  `sensor = <&ar1335_ias1>`; `imx519-rpi.dts` points it at the IMX519, `triple-cam.dts` adds `isp_ae@a0190000`
  with the IMX519). The bootargs pass `uio_pdrv_genirq.of_id=xlnx,generic-uio`, so after `modprobe
  uio_pdrv_genirq` AWB appears as `/dev/uio*`; devmem works on both (`STRICT_DEVMEM` is off). The `d9isp-ae`
  module loads from the compatible; `/sys/bus/platform/drivers/d9isp-ae/a0090000.isp_ae/status` shows the
  sensor, the last lines and gain code and the request counts.
* **`_configs_v4l2/configure_ae_awb.sh`.** Run it after `configure_ar1335_ias.sh`. It checks both IDs (AE must be
  "AE_2"), takes the sensor from the AE node's `sensor` phandle, sets AWB (Bayer phase, black level, speed) and
  turns AE on; the sensor bits of CTRL stay as the driver set them. Every setting can be overridden through an
  environment variable (`AE_SENSOR=0`, `AE_AGAIN=0`, `AE_TARGET=320`, `AWB_BAYER=0`, ...).
* **`_configs_v4l2/v4l2_ar1335.sh`.** The colour correction matrix (`d9isp_ccm`, [ISP_CCM.md](ISP_CCM.md)) replaced
  the VPSS CSC; on bitstreams from before it, keep the CSC controls at 50, which is unity. The VPSS CSC driver
  scales the colour matrix by `(2*v+20)/120` for brightness and for each RGB gain, so the old 100/100 setting
  gave 3.36x and, with AE holding the RAW mean at 25 %, a white picture. The script only sets them when the
  CSC exists.
* **media-ctl and AE.** Setting the sensor format reprograms the mode table (`0x0202 = 3118`); the `ar1335`
  driver then writes its exposure and gain controls again, i.e. the AE's last values, so the sensor and the AE
  agree after `configure_ar1335_ias.sh` (with the old I2C writer the sensor sat at the table's 1x while AE believed
  7.75x, and `configure_ae_awb.sh` had to pass through manual mode). `configure_ae_awb.sh status` prints the frame
  size, the gains, the AE mean, the lines and limits, the CTRL sensor bits, the request counts and the driver's
  status line.

Manual access with devmem2 (`AWB=0xA0080000`, `AE=0xA0090000`):

```sh
devmem2 $((AWB + 0x08)) w 42            # black level (measure it first, see above)
devmem2 $((AWB + 0x00)) w 0x07          # enable | auto | GRBG
devmem2 $((AE + 0x08))  w 0x00080140    # target 320, tolerance 8
devmem2 $((AE + 0x00))  w 0x4F          # enable | auto | sensor | request irq | analog gain (driver bound)
devmem2 $((AE + 0x40))                  # mean * 16
devmem2 $((AE + 0x4C))                  # digital gain * 1024
devmem2 $((AE + 0x50))                  # sensor integration lines in effect
devmem2 $((AE + 0x6C))                  # analog gain in effect * 1024
devmem2 $((AE + 0x5C))                  # [15:0] sensor requests, [23:16] lapsed
```

U-Boot (`_configs_uboot/boot_kriakv260.scr`) loads `BITSTREAM.BIN` with `fpga load ... ${filesize}`, so a
bitstream of any size works. The old fixed `bit_size=0x7723bc` is gone.

## 10-bit demosaic and gamma (`ISP_10BIT`)

`ISP_10BIT 1` (the default in `create_project.tcl`) builds `v_demosaic` and `v_gamma_lut` with
`MAX_DATA_WIDTH 10`. `axis_subset_conv0` passes the RAW10 data through unchanged, and a new
`axis_subset_conv1` between the gamma LUT and the scaler keeps the upper 8 bits of each colour (the colour
matrix before the gamma LUT works on the 10 bits).
`ISP_10BIT 0` gives the old pipeline: RAW10 cut to RAW8 before the demosaic.

Why: a gamma curve stretches the dark end. When the cut to 8 bits comes before the LUT, the darkest
linear codes 0, 1, 2, 3, 4 become 0, 16, 23, 28, 32 (8-bit, gamma control 5). The shadows posterize, and
any AE digital gain makes it worse. With the LUT at 10 bits the same range spans 17 linear codes and comes out as
0, 8, 11, 13, 16, 18, 19, 21, 22, … (one to three codes apart after the first step), four times as many output levels in the
shadows. With a linear LUT (gamma control 10) both pipelines give the same picture.

Linux (`_build_scripts`, 6.1 tree):

* Only the gamma driver depends on the width. It reads `xlnx,video-width` from its ports and with `10` loads
  its 1024-entry curves, so both `ar1335-ias.dts` files say `<10>` on the demosaic and gamma ports.
  The demosaic driver only programs the Bayer phase.
* The media bus formats do not change. The gamma driver forces `RBG888_1X24` on both of its pads at any
  width, so `configure_ar1335_ias.sh` keeps its Bayer format into the demosaic (the driver makes it
  `SGRBG10_1X10`) and `RBG888_1X24` after it. The scaler, frame buffer and all capture formats stay 8-bit.
* Gamma control value N gives `out = in^(N/10)`. The default 10 is linear, and larger values darken.
  `v4l2_ar1335.sh` sets all three to 5 (`in^0.5`, near the 1/2.2 display curve). AE's 25 % target then shows as
  about 50 % brightness instead of 25 %.

## Build (Vivado 2025.2)

Run from `D:\Projects\HW-Xilinx-HDL`, the `VivadoFolder` of `configure_UbuntuBase.sh`:

```
vivado -mode batch -source D:/Projects/_github/Xilinx-Kria-CAM/scripts/build_project.tcl
```

This creates `Kria-IAS-AR1335/` (it deletes an existing folder of that name first) and builds
`Kria-IAS-AR1335.runs/impl_1/bd_wrapper.bit`, `bd_wrapper.xsa`, `timing_summary.rpt` and `utilization.rpt`.
Test builds keep the standard name with a suffix (third argument), next to the main project in the same folder:
`-tclargs IAS-AR1335 4K-UHD _bypass` builds `Kria-IAS-AR1335_bypass/` and leaves `Kria-IAS-AR1335/` alone;
`_build_scripts` picks it with `VivadoProject=Kria-IAS-AR1335_bypass ./configure_UbuntuBase.sh`.
The 4K-UHD build needs `CSI_BUF_DEPTH 4096`. With 8192 the CSI-2 RX 6.0 line buffer becomes a cascade of 8 block RAMs,
which misses 300 MHz on the -2LV part by 0.33 ns. A 4096-word buffer still holds a full 13MP line.
For the same reason `v_demosaic` and `v_gamma_lut` use `MAX_COLS 4224` (the AR1335's widest line is 4208 pixels).
With 8192 the demosaic's 10-bit line buffers were 4K-deep RAMB36 cascades and the design met 300 MHz with only 0.008 ns
of slack. With 4224 they fit in one URAM each: 42 instead of 84 block RAM tiles, 11 instead of 7 URAMs, and +0.046 ns of slack.
The 4K `ar1335-ias.dts` (`devicetree-kv260`) sets `xlnx,max-width = <4224>` on the demosaic and gamma LUT nodes to match.

## Simulation

The testbench runs on any Linux machine with Verilator 5.036 or later, cocotb 2.x and numpy:

```sh
cd sim/isp
python run_sim.py               # PPC=2 (4K-UHD configuration)
ISP_PPC=1 python run_sim.py     # PPC=1 (FullHD configuration)
```

The tests cover the following, each with random input gaps and random output back-pressure. Except for
`test_bypass_video`, each test first clears BYPASS in both blocks (they come out of reset bypassed).

* `test_ids_and_bypass`: register IDs, bit-exact pass-through when disabled, and TUSER/TLAST/TDEST handling.
* `test_manual_gains_exact`: manual WB gains, black level, CFA phase and digital gain, bit-exact against a
  Python model while the gains change mid-stream (they must apply only at SOF).
* `test_awb_gray_world`: a scene with a colour cast, a sensor pedestal and clipped pixels. The gains settle
  within 0.05 % of the ideal gray-world gains, and the R/G/B output means come out equal.
* `test_ae_digital`: a dark scene (gain about 4.3) and a bright scene (gain about 0.48) both converge to the target.
* `test_ae_limits`: digital gain only, DGLIM 0.75 .. 2.0. A scene that needs about 20x ends at exactly DGMAX
  (output bit-exact against the model with that gain), a lower DGMAX written at the limit takes effect, and a scene
  that needs about 0.35x ends at exactly DGMIN. Without SENSOR, E is the gain, so this exercises the clamps of E
  (F_CLO / F_CHI), which no other test reached.
Sensor tests run against `Kernel` in `test_isp.py`, a model of the `d9isp-ae` driver and the sensor: on the
interrupt it reads the request after a random 20-1500 clocks, clamps the lines to its exposure range, rounds the
gain to an AR1335 or Sony code, answers through APPLY and keeps those values as the sensor's (visible 2 frames
later); like the driver it handles the frame interrupt (LINES_LIMIT when its range changes, SYNC when its sensor
values are not what it last told the AE) and writes the limits and SYNC at start.

* `test_ae_sensor_lines`: integration time only. The loop converges to 341 lines with a residual gain of 1.00;
  every request answered, none lapsed.
* `test_ae_request_protocol`: REQ / REQ_AGAIN contents, the interrupt only with REQ_IRQ, APPLY clears it and
  sets the values in effect (the answer, not the request), no re-request of unchanged manual values; SYNC sets the
  values in effect and leaves a pending request pending; an unanswered request lapses after REQ_TMO frames
  (STATUS.TMO, REQ_STAT, the requested values in effect), and the auto loop keeps going without answers.
* `test_ae_analog_gain`: lines capped at 200 by the model. A dark scene settles at 200 lines, analog gain about
  1.7 (an AR1335 code) and digital gain under 1.0625. A 6x darker scene drives the analog gain to 7.75 and the
  digital gain carries the rest. Then manual 180 lines and 2.75 give code 0x26.
* `test_ae_again_sony`: the same with the Sony code (the IMX519): about 1.7 in range with digital gain 1.001,
  16.0 at the limit (code 960) with digital gain 1.60, then manual gains from 1.0 to 16 (2.75 = code 651, gain
  2811 / 1024).
* `test_ae_mode_change`: the AE sits at its line limit 2000 with digital gain 1.06 (no requests) when the model's
  exposure range drops to 150 and its sensor clamps to 150 (a mode change, as the IMX519 at 1080p): the frame
  interrupt brings LINES_LIMIT 150 and one SYNC, and the loop settles at 150 lines, digital gain 14.3, mean on
  target. The range back at 2000 (sensor value unchanged): the new limit alone makes the AE split E again, one
  request, 2000 lines and digital gain 1.06 at the same brightness.
* `test_bypass_video`: both blocks come out of reset bypassed (BYPASS reads 0x101, the first frames are raw).
  BYPASS of each block is then cleared and set in the middle of frames, separately and together.
  Every frame is either processed or raw as a whole, the switch lands on the next SOF, the output matches the
  model of the blocks that were active (raw input when both are bypassed), and ACTIVE reads back.
* `test_bypass_ae_sensor`: with AE bypassed, new manual values and then auto mode on a dark scene post no sensor
  request. Clearing BYPASS requests the unchanged integration time and analog gain once more.

All 12 tests pass at PPC 4, 2 and 1 (u4x, Verilator 5.048, cocotb 2.1, 2026-12-08); all 13 (with `test_ae_limits`)
on 2026-12-15, after the registered limit compares.
