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
                                                                                |
                               iic2cam (AXI IIC, Linux) --IIC_S--> isp_ae_0 --IIC_M--> IIC_CAM pads --> AR1335
```

`scripts/create_project.tcl` inserts the blocks when `CAMERA` is `IAS-AR1335` or `DUAL-AR1335` (the same IAS1
pipeline plus the AP1302 camera on IAS0) and `AE_AWB` is `1` (the default). Both modes are supported. `4K-UHD` uses 2 pixels per clock (TDATA 24 bits) and
`FullHD` uses 1 pixel per clock (TDATA 16 bits). The video, the register interfaces and the interrupts all run on
`cpu_clk/clk_out2` (300 MHz). The AXI-Lite slaves hang off `vpss_interconnect` (M05 = AWB, M06 = AE).
The register blocks sit at fixed addresses: **AWB at 0xA008_0000** and **AE at 0xA009_0000** (4 KB each),
right after the scaler at 0xA004_0000. The interrupts take the next `concat_irq2ps0` inputs after `iic2cam`:
**GIC SPI 94** (AWB) and **SPI 95** (AE). The CSI-2 RX through IIC already use SPI 89–93.

Out of reset, with no software involvement:

* Both blocks are in **BYPASS** (`BYPASS_DEFAULT = 1`): the video passes unmodified and AE writes nothing to
  the sensor, so the raw sensor image reaches the demosaic. Statistics run. `configure_ae_awb.sh` clears BYPASS
  and sets up the blocks; see [Bypass](#bypass-0x78-in-both-blocks).
* Once BYPASS is cleared without further setup: AWB runs in auto mode, gray-world with black level 0 and the CFA
  phase of `BAYER_DEFAULT` (GRBG in the KV260 build, see `BAYER` below). AE runs in auto mode with digital gain
  only, target mean 256 (25 % of RAW10).
* Direct sensor writes from AE are **off** (CTRL.SENSOR = 0). The sensor keeps the integration time its mode table
  programs (3118 of 3150 lines in the 4K/12MP/13MP modes, which is nearly the whole frame time).
  Once SENSOR is on, AE also drives the sensor's analog gain (CTRL.AGAIN, on out of reset).

## Files

| File | Purpose |
| --- | --- |
| `sources/isp/isp_awb.v` | AWB top (BD module reference) |
| `sources/isp/isp_ae.v` | AE top (BD module reference), contains the I2C bus sharing |
| `sources/isp/isp_px_gain.v` | Skid buffer, Bayer position and colour, and the 4-stage gain pipeline (DSP) |
| `sources/isp/isp_seq_alu.v` | Sequential multiply/divide for the per-frame control loops |
| `sources/isp/isp_i2c_seq.v` | Multi-master-safe I2C write sequencer (group hold + exposure) |
| `sources/isp/isp_axil_regs.v` | AXI4-Lite slave to register bus |
| `sim/isp/` | Verilator + cocotb testbench (`tb_isp.v`, `test_isp.py`, `run_sim.py`) |

## Stream format

The stream uses AXI4-Stream video, as produced by the CSI-2 RX Video Format Bridge.
`TUSER[0]` marks the start of frame (SOF) and `TLAST` the end of line. `TDEST` (10 bits: data type and virtual channel) passes through unchanged.
Pixel `k` of a beat is `TDATA[k*10 +: 10]`. The blocks set the padding bits to zero.

New gains, black level and CFA phase take effect only on an SOF beat, never in the middle of a frame. Each block
adds 4 clock cycles of latency. Back-pressure is supported, and `s_axis_tready` is registered by a
skid buffer, so cascading the blocks adds no combinational `tready` path.

The statistics of frame *N* are frozen when the SOF of frame *N+1* arrives. The control loop then runs
for a few hundred clock cycles, and its result applies from the SOF of frame *N+2*.

## Auto white balance (`isp_awb`)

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

## Auto exposure (`isp_ae`)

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
         if SAT_COUNT > COUNT >> SAT_SHIFT:  E_tgt = min(E_tgt, 7/8 E)     (highlight protection)
E     += (E_tgt - E) >> SPEED,
         clamped to [LINES_MIN * AGAIN_MIN * DGAIN_MIN, LINES_MAX * AGAIN_MAX * DGAIN_MAX]
no update while |mean - TARGET| <= TOLERANCE and highlights are not over the limit (CONVERGED)
```

* **SENSOR = 0:** E is the digital gain. This mode is fully automatic, needs no software, and does not
  touch the sensor. Because it only uses gain, it cannot recover highlights that the sensor already clipped.
* **SENSOR = 1:** E is split in this order, so that the sensor collects as much light as it can before
  anything amplifies it:
  1. integration lines, `lines = clamp(floor(E), LINES_MIN, LINES_MAX)`;
  2. with AGAIN = 1, analog gain: `G = E / lines`, clamped to [AGAIN_MIN, AGAIN_MAX] and rounded **down** to
     an AR1335 step `2^(c-1) * (1 + f/16)` (coarse c = 1..3, fine f = 0..15, so 1.0 to 7.75 in steps of
     1/16, 1/8 and 1/4);
  3. digital gain for the rest, `G / A`. While A is inside its limits this is 1.0 to 1.0625, i.e. only the
     rounding remainder. Beyond AGAIN_MAX it carries the extra gain.

  Analog gain is applied before the ADC, so it raises the signal without the quantization steps a digital
  gain on 10-bit data leaves behind. When the lines or the gain code change, the block writes them in one
  grouped hold: `[0x0104] = 1`, `[EXP_REG] = lines`, `[GAIN_REG] = GAIN_BASE | c << 4 | f`, `[0x0104] = 0`,
  leaving out whichever of the two did not change. The new digital gain applies `SENSOR_DELAY` frames after
  the frame in which the write went out, so it lands on the same frame as the new exposure. The KV260 driver
  gives the same one-frame latency for integration time and gain, and the testbench sensor model uses 2 for
  both.
  `LINES_MAX` must not exceed the mode's `frame_length_lines` minus the sensor's integration margin;
  otherwise the sensor stretches the frame and the frame rate drops.

With `AUTO = 0`, the block applies the manual `DGAIN` and, with SENSOR = 1, writes the manual `LINES` (and,
with AGAIN = 1, the manual `AGAIN` rounded to a sensor step) whenever they change. When AUTO is switched on,
the loop starts from the current lines, analog gain and digital gain. Switching SENSOR or AGAIN on makes the
next update write the gain code even if it did not change. Switching AGAIN off leaves the sensor at the
last analog gain written. The loop still converges, because it measures the result and treats A as 1.0.

### Sensor I2C sharing

`isp_ae` sits between `iic2cam` (AXI IIC) and the `IIC_CAM` pads. The two masters are
wired-AND, and both see the real bus level. The exposure writer:

* starts only after a STOP and 4 quarter-periods (10 us at 100 kHz) of idle bus,
* detects arbitration loss and retries after the other master's STOP (up to 15 times),
* honours clock stretching, and filters glitches shorter than 15 clocks (50 ns),
* on a NACK, aborts that transaction with a STOP and continues, so the group hold is always released.

The Linux `xiic` driver checks bus-busy before it starts a transfer, so in practice the two masters do not
collide.

On the KV260, the AR1335 is at 0x36 behind a PCA9546 I2C mux at 0x74, on channel 1 (`i2c@1` in
`ar1335-ias.dts`; Linux names the sensor `ar1335 5-0036`). The defaults match that setup:

* device address 0x36,
* `coarse_integration_time` at **0x0202**, the CCS address the KV260 `ar1335` driver writes (0x3012 is the onsemi alias),
* `global_gain` at **0x305E**, written the way the driver's `ar1335_set_gain()` writes it. The analog code is
  in bits [6:0], and bits [15:7] are the sensor's digital gain in 1/64 steps, left at 64 (1.0) through
  GAIN_BASE = 0x2000.
* `grouped_parameter_hold` at 0x0104,
* mux 0x74 with value 0x02 (channel 1).

Under Linux, leave `MUX` off. The `pca954x` driver has no idle-state in `ar1335-ias.dts`, so channel 1 stays
selected after the driver programs the sensor. Turning `MUX` on would leave the driver's cached
channel stale. Use `MUX = 1` only for bare-metal designs.

With the second camera (`DUAL-AR1335`) Linux also talks to the AP1302 at 0x3C on channel 0. `ar1335-dual.dts`
therefore sets `idle-state = <1>` on the mux: after every Linux transfer on either channel the driver selects
channel 1 again, so AE finds the sensor there. An AE sequence that starts while Linux has channel 0 selected
finds no device at 0x36: it NACKs (counted in I2C_STAT), is aborted with a STOP, and the next frame writes
again. Measured on the KV260 (2026-12-06): with the AE target toggled every second and Linux reading the AP1302
about 12 times a second, 3 of 20 AE sequences NACKed and were repeated; no arbitration losses, no lost frames.

The KV260 `ar1335` driver is a VeriSilicon `vvcam` port. Its exposure and gain functions are reachable only through
`VVSENSORIOC_*` ioctls, which nothing calls on this board, and it has no V4L2 exposure control. So
SENSOR = 1 does not conflict with any software AE. The driver sets up the mode, and `isp_ae` owns the
integration time and (with AGAIN) the analog gain. `ar1335_set_fps()` used to write the frame length into 0x3012
(the integration-time alias). `_build_scripts` fixes it to write `frame_length_lines` (0x0340).

### AE registers

| Offset | Name | Bits | Reset | Description |
| --- | --- | --- | --- | --- |
| 0x00 | CTRL | [0] ENABLE, [1] AUTO, [2] SENSOR, [3] HOLD, [4] IRQ_EN, [5] MUX, [6] AGAIN | 0x4B | HOLD wraps the sensor writes in a grouped parameter hold. AGAIN (with SENSOR) drives the analog gain. |
| 0x04 | STATUS | [0] FRAME W1C, [1] UPDATED W1C, [2] I2C_NACK W1C, [3] I2C_ARB W1C, [4] CONVERGED, [8] I2C_BUSY, [9] BUSY | 0 | `irq = IRQ_EN & FRAME` |
| 0x08 | TARGET | [9:0] TARGET, [31:16] TOLERANCE | 256 / 8 | Target mean and dead band, in pixel units |
| 0x0C | LOOP | [2:0] SPEED, [15:8] PERIOD, [23:16] SENSOR_DELAY | 2 / 1 / 2 | |
| 0x10 | DGAIN_LIMIT | [15:0] MIN, [31:16] MAX | 0.25 / 16.0 | Q6.10 |
| 0x14 | LINES_LIMIT | [15:0] MIN, [31:16] MAX | 8 / 3149 (FullHD build: 1573) | Sensor integration lines. MAX = `frame_length_lines` - 1: 0x0C4E for the 13MP/12MP/4K modes, 0x0626 for 1080p60. |
| 0x18 | DGAIN | [15:0] | 1.0 | Manual digital gain |
| 0x1C | LINES | [15:0] | 3118 (FullHD build: 1512) | Manual lines, and the starting value when SENSOR is enabled (what the mode table programs) |
| 0x20 | SAT | [9:0] SAT_TH, [19:16] SAT_SHIFT | 1015 / 6 | Highlight limit is COUNT >> SAT_SHIFT. SAT_SHIFT = 0 disables it. |
| 0x24 | ROI_X | [15:0] X0, [31:16] X1 | 0 / 0xFFFF | |
| 0x28 | ROI_Y | [15:0] Y0, [31:16] Y1 | 0 / 0xFFFF | |
| 0x2C | I2C_CFG | [6:0] DEV_ADDR, [31:16] TQ | 0x36 / 750 | SCL is about aclk / (4 * TQ). 750 gives 100 kHz at 300 MHz. TQ must be more than 30. |
| 0x30 | I2C_REGS | [15:0] EXP_REG, [31:16] HOLD_REG | 0x0202 / 0x0104 | |
| 0x34 | I2C_MUX | [6:0] MUX_ADDR, [15:8] MUX_VAL | 0x74 / 0x02 | Used only with CTRL.MUX = 1 |
| 0x38 | MIN_COUNT | [31:0] | 1024 | |
| 0x3C | AGAIN_LIMIT | [15:0] MIN, [31:16] MAX | 1.0 / 7.75 | Analog gain range, Q6.10 (7.75 is the AR1335 maximum, as in the driver's `max_again`) |
| 0x40 | MEAN | [23:0] RO | | Last frame's mean, Q.4 (divide by 16) |
| 0x44 | COUNT | RO | | |
| 0x48 | SAT_COUNT | RO | | |
| 0x4C | CUR_DGAIN | [15:0] RO | | Gain applied to the current frame |
| 0x50 | CUR_LINES | [15:0] RO | | Lines commanded to the sensor |
| 0x54 | EXPOSURE | RO | | E, low 32 bits |
| 0x58 | FRAME_COUNT | RO | | |
| 0x5C | I2C_STAT | [15:0] sequences, [23:16] NACKs, [31:24] arbitration losses | | NACK and arbitration counts saturate at 255 |
| 0x60 | FRAME_SIZE | [15:0] width, [31:16] lines | | |
| 0x64 | GAIN_REG | [15:0] register, [31:16] GAIN_BASE | 0x305E / 0x2000 | Sensor gain register and the value the analog code (bits [6:0]) is ORed into |
| 0x68 | AGAIN | [15:0] | 1.0 | Manual analog gain, Q6.10, rounded down to a sensor step |
| 0x6C | CUR_AGAIN | [15:0] gain, [31:16] code, RO | | Analog gain commanded (Q6.10, after rounding) and the last value written to GAIN_REG (0 = none yet) |
| 0x78 | BYPASS | [0] BYPASS, [8] ACTIVE (RO) | 0x101 | See below |
| 0x7C | ID | RO | 0x41455F31 | "AE_1" |

### Bypass (0x78 in both blocks)

BYPASS takes a block out of the picture completely, for image tests:

* **Video.** From the next frame start the block outputs each beat exactly as it came in: TDATA bit for bit
  (padding included), TUSER, TDEST and TLAST unchanged. The raw beat travels through the same four pipeline
  stages next to the arithmetic and replaces its result at the output, so the latency stays the same and a
  frame is never mixed: it is either fully processed or fully raw. ACTIVE (bit 8) shows the state of the frame
  in the block now; it follows BYPASS at the next SOF.
* **AE and the sensor.** While BYPASS is set, AE stops its control loop and writes nothing to the sensor,
  in auto or manual mode (a sequence already started finishes). The sensor keeps its last values; Linux can
  set exposure and gain through the driver or `i2ctransfer` without AE undoing it. Clearing BYPASS
  resynchronises: AE computes E from its last lines and gains and writes the integration time and the analog
  gain again on the next update, even if they did not change.
* **Statistics** keep running in both blocks (they are taken from the input), so the raw means, counts and
  frame size can still be read.
* ENABLE = 0 is different: the block still runs its datapath with unity gains (also bit-exact), and AE in
  manual sensor mode still writes the sensor.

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

* **Device tree.** `_configs_kernel/linux-xlnx-6.1/devicetree-kv260{,_1080P}/ar1335-ias.dts` have
  `isp_awb@a0080000` and `isp_ae@a0090000` nodes (`xlnx,generic-uio`, SPI 94/95). The bootargs already pass
  `uio_pdrv_genirq.of_id=xlnx,generic-uio`, so after `modprobe uio_pdrv_genirq` the blocks appear as
  `/dev/uio*`. That gives interrupt-driven access; devmem works without it (`STRICT_DEVMEM` is off).
* **`_configs_v4l2/configure_ae_awb.sh`.** Run it after `configure_ar1335_ias.sh`. It checks both IDs, sets
  AWB (GRBG, black level, speed), and turns AE on with control of the sensor's integration time and analog gain.
  Every setting can be overridden through an environment variable
  (`AE_SENSOR=0`, `AE_AGAIN=0`, `AE_TARGET=320`, `AWB_BAYER=0`, `AE_LINES_MAX=1573` for 1080p60, ...).
* **`_configs_v4l2/v4l2_ar1335.sh`.** The colour correction matrix (`isp_ccm`, [ISP_CCM.md](ISP_CCM.md)) replaced
  the VPSS CSC; on bitstreams from before it, keep the CSC controls at 50, which is unity. The VPSS CSC driver
  scales the colour matrix by `(2*v+20)/120` for brightness and for each RGB gain, so the old 100/100 setting
  gave 3.36x and, with AE holding the RAW mean at 25 %, a white picture. The script only sets them when the
  CSC exists.
* **media-ctl and AE.** Setting the sensor format reprograms the mode table: `0x0202 = 3118` and
  `0x305E = 0x2010` (analog gain 1.0). AE sends the integration time and the analog gain only when its values
  change, so after `configure_ar1335_ias.sh` it kept its last values while the sensor ran the mode table's. At
  its limits (3149 lines, 7.75x) it never wrote again and made up the missing 7.75x with digital gain: on the
  KV260 (2026-12-06, dim room) the sensor sat at 1x, raw green mean 17, and AE's digital gain at 13-16x, a
  flat, noisy picture. `configure_ae_awb.sh` therefore passes through manual mode before it enables auto: in
  manual mode AE takes LINES, AGAIN and DGAIN (3118, 1.0, 1.0) at once and writes them to the sensor, without
  waiting for a frame, and auto mode starts from the sensor's real state. The same scene afterwards: 3149 lines,
  7.75x analog, 1.9x digital, sensor registers equal to AE's. Run `configure_ae_awb.sh` after every
  `configure_ar1335_ias.sh` (`camera_to_dp.sh` does). Starting streams does not touch `0x305E`.
  `configure_ae_awb.sh status` prints the frame size, the gains (analog gain and its 0x305E code), the AE mean,
  the lines and the I2C counters.

Manual access with devmem2 (`AWB=0xA0080000`, `AE=0xA0090000`):

```sh
devmem2 $((AWB + 0x08)) w 42            # black level (measure it first, see above)
devmem2 $((AWB + 0x00)) w 0x07          # enable | auto | GRBG
devmem2 $((AE + 0x08))  w 0x00080140    # target 320, tolerance 8
devmem2 $((AE + 0x00))  w 0x4F          # enable | auto | sensor | hold | analog gain
devmem2 $((AE + 0x40))                  # mean * 16
devmem2 $((AE + 0x4C))                  # digital gain * 1024
devmem2 $((AE + 0x50))                  # sensor integration lines
devmem2 $((AE + 0x6C))                  # [31:16] global_gain code, [15:0] analog gain * 1024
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
* `test_ae_sensor_i2c`: sensor mode against an I2C slave model (grouped hold, 2-frame latency). The loop
  converges to the right integration time, with a residual gain of 1.00 and no NACKs.
* `test_ae_analog_gain`: lines capped at 200. A dark scene settles at 200 lines, analog gain about 1.7
  (a valid AR1335 code) and digital gain under 1.0625. A 6x darker scene drives the analog gain to 7.75 and
  the digital gain carries the rest. Then a manual 2.75 is written as code 0x2026 together with the manual
  lines, in one grouped hold.
* `test_i2c_shared_bus`: the writer waits while the other master owns the bus, then writes correctly.
  Also covers the optional mux select.
* `test_bypass_video`: both blocks come out of reset bypassed (BYPASS reads 0x101, the first frames are raw).
  BYPASS of each block is then cleared and set in the middle of frames, separately and together.
  Every frame is either processed or raw as a whole, the switch lands on the next SOF, the output matches the
  model of the blocks that were active (raw input when both are bypassed), and ACTIVE reads back.
* `test_bypass_ae_sensor`: with AE bypassed, new manual values and then auto mode on a dark scene produce no
  I2C sequence. Clearing BYPASS writes the unchanged integration time and analog gain once more.
