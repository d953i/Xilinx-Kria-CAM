# d9isp_lsc: lens shading correction

`sources/isp/d9isp_lsc.v`, Phase 2 module 2 (ISP_PLAN.md). In both raw pipelines after `d9isp_dpc` and before `d9isp_awb`
(`create_project.tcl` `LSC 1`, the default): IAS1 AR1335 at `0xB0090000` on the ISP clock (400 MHz), the RPi IMX519
pipeline of TRIPLE-CAM at `0xB0190000` (200 MHz), each 32 KB on `isp_lite`.

It corrects the fall-off of brightness and colour towards the corners (vignetting, colour shading of the lens and the
sensor's microlenses) with a gain per pixel, from a grid measured on a flat field.

## Arithmetic

Each of the four Bayer positions P = {row parity, column parity} has its own grid of 32 x 32 gains, node (i, j) at pixel
(y, x) = (i * 2^LY, j * 2^LX). The grid belongs to a pixel position, not to a colour, so the Bayer phase of the sensor
does not matter (the calibration fills it by position). A pixel's gain is interpolated between the four nodes around
it in its own grid, first vertically, then horizontally, with 10-bit weights:

```
fy = (y mod 2^LY) * 1024 / 2^LY                          fx likewise from x and LX
V[j] = G[i][j] + floor(((G[i+1][j] - G[i][j]) * fy + 512) / 1024)
g    = V[j]    + floor(((V[j+1]   - V[j])     * fx + 512) / 1024)
out  = clamp(BLACK + floor(((p - BLACK) * g + 2048) / 4096), 0, 1023)       g: unsigned 4.12, 1.0 = 4096
```

The black level stays where it is: below it the difference is negative and is scaled too, so the noise around black stays
symmetric for `d9isp_awb`, which subtracts the same level. Set BLACK to the AWB's black level (AR1335 42, IMX519 64).
The grid must cover the frame: nodes up to i = ceil(H / 2^LY) and j = ceil(W / 2^LX), at most 31. For 4208 x 3120
(AR1335) 2^LX = 256, 2^LY = 128 gives 18 x 26 nodes; for 4656 x 3496 (IMX519) 256 x 128 gives 20 x 29. If CELL is too
small for the frame, rows and columns past node 31 take the gains of node 31: the last cell is stretched instead of
wrapping to node 0 (before review R6 a seam). STATUS GRID is set then.

## Registers

| Offset | Name | Bits | |
|---|---|---|---|
| 0x00 | CELL | [3:0] LX, [11:8] LY | cell 2^LX x 2^LY pixels; LX 4 + log2(PPC) .. 10, LY 3 .. 10 (written values are clamped). Reset 8 / 8 |
| 0x04 | STATUS | [0] FRAME, [1] GRID, [2] PENDING, [3] SHADOW | FRAME: a frame has started. GRID: a pixel lay past node 31 (CELL too small for the frame, not counted in bypass). Write 1 to clear (FRAME, GRID); an event in the clock of the write stays set. PENDING (read only, 2026-12-20): a completed table waits for the next frame start. SHADOW (read only, 1): the core has the shadow table (P10) |
| 0x08 | BLACK | [9:0] | black level (reset: parameter BLACK_DEFAULT, 0) |
| 0x0C | SIZE | [15:0] width, [31:16] rows | of the current frame so far: after a frame its size |
| 0x10 | FRAMES | [31:0] | frames started |
| 0x78 | BYPASS | [0] requested, [8] in effect | pixels unmodified, same latency. Reset 1 (BYPASS_DEFAULT) |
| 0x7C | ID | | 0x4C534331 "LSC1" |
| 0x4000 + P * 0x1000 + (i * 32 + j) * 4 | gains | [15:0] | grid P, node (i, j). 1.0 after configuration. Reads return the table in effect, or the completed one waiting (before 2026-12-20 write-only, reads 0) |

CELL, BLACK and BYPASS are taken at each frame start.
Off 2026-12-20 (P10): "Gain writes take effect at once: a table written during a frame can tear that frame (load it
in bypass or between streams)."
Shadow table (P10 of `D9ISP_PLAN.md`, 2026-12-20): every grid has two banks (2048 x 16 instead of 1024 x 16). Writes
go to the bank not in use; the write of grid 0 node (0, 0) starts a new table, the write of grid 3 node (31, 31)
completes it, and a completed table takes effect at the next frame start (STATUS PENDING meanwhile). So the table is
written whole and in order (grids 0..3, rows, columns), as the driver does; a table started and not completed never
takes effect. No frame is shaded with two tables; the driver no longer bypasses the core during a load when SHADOW is
set. Port B of each grid RAM serves the writes and the AXI reads (the read address is stable for the two clocks
before RDATA). Test `shadow_table` (`test_lsc.py`): a table loaded during a slow frame leaves it on the old table,
the next frame uses the new one, read-back, an incomplete table; the RTL before P10 gives 9597 pixels of that frame
on the new table.

## Implementation

- d9isp_axis_in, a free-running 10-stage pixel pipeline (per pixel: weight and difference, DSP product, gain; DSP
  product with p - BLACK, clamp), d9isp_axis_out, as in d9isp_px_gain. Per pixel two DSP48E2.
- The four grids are four 1K x 16 block RAMs (RAMB18): one write port from AXI-Lite, one read port for the pipeline.
- Node columns: for the row of the beat at the input the core holds V of the left and right node column of the
  current cell and of the column after them, for both colours of the row. At a line start a fetch unit loads the first
  three columns (two table reads each, then the vertical interpolation on a DSP, 9 clocks per column): the input waits
  17 clocks per line (0.8 % of a 4208-pixel line at 2 ppc; the receiver delivers 13 MP at 30 fps in about half the
  clocks). When a beat enters a new cell the cache shifts and the next column is fetched in the background, which needs
  at least 16 beats per cell (hence LX >= 4 + log2(PPC)).
- No line buffer, no frame-end flush: latency 13 clocks.

## Calibration

`scripts/lsc_calibrate.py` makes a table from raw frames of a flat field: an evenly lit, featureless target filling the
view (a diffuser or opal glass on the lens, or a white card, out of focus is fine), exposure well below clipping, LSC
in bypass. On the KV260 `kv_raw_cap.sh` captures such frames as XR30 (at each pixel the component of its CFA colour is
the raw value). For each position the mean around every node (one cell wide) is compared with the centre:
gain = centre / node, so every colour is flattened against itself and the colour balance stays with AWB.
`--strength` below 1 corrects only part of the fall-off (gain^s), which keeps the corners less noisy.

```
lsc_calibrate.py flat_ias1.x30 4208 3120 16832 1 --black 42 -o lsc_ias1.txt     # AR1335, GRBG
lsc_calibrate.py flat_rpi.x30 4656 3496 18624 0 --black 64 -o lsc_rpi.txt       # IMX519, RGGB
```

It prints the flatness before and after (the hardware arithmetic applied to the frames). On a synthetic flat field
with 40-50 % corner fall-off, different per colour: 97 % after.

The table file: `#` comments, `d9isp-lsc <LX> <LY> <BLACK>`, then 128 lines of 32 gains (grid 0 rows 0..31, grid 1, ...).
On the board `_build_scripts/_configs_v4l2/configure_lsc.sh <table>` loads it (`lsc_load.py`, through /dev/mem) and
switches the correction on; without an argument it loads `~/lsc_<cam>.txt` if there is one (`camera_to_dp.sh` runs it).

## Verification

Simulation (`sim/isp/test_lsc.py`, Verilator, PPC 1 / 2 / 4, 5 tests each): every output pixel against a numpy model
of the arithmetic above: register defaults and limits, a radial correction on three cell sizes and black levels, random
and extreme gains (0 .. 0xFFFF, clamping at 0 and full scale), back-to-back lines at the smallest cell without gaps or
back-pressure (17 clocks per line start), bypass and settings changes between frames, odd frame sizes. 2026-12-15:
5 of 5 at each PPC. `grid_too_small` (R6, 2026-12-18): 34 cells across and 33 cells down with all 32 x 32 nodes
random give the node-31 gains past the grid and set GRID. A frame the grid just covers leaves GRID clear, and so does
a bypassed frame. With the old index logic 374 pixels differ (wrap to node 0). 6 of 6 at each PPC.

Block design check (`TRIPLE-CAM`): isp_lsc_0 at 2 ppc / 400 MHz between isp_dpc_0 and isp_awb_0, isp_lsc_rpi at 200 MHz
between isp_dpc_rpi and isp_awb_rpi, 0xB0090000 / 0xB0190000 (32 KB each).

Board (KV260, 2026-12-15, `Kria-TRIPLE-CAM_lsc`: WNS +0.026 / WHS +0.010 ns, all constraints met, BIN md5 40ecb6f4;
device tree with the two `isp_lsc` nodes; kernel #10; `M:\kria_isp_check\lsc\kv_lsc_test.sh`):

- Both blocks answer (ID 0x4C534331, bypass after reset); all three cameras with the correction on: 30.01 / 9.75 /
  9.00 fps (IAS1 / IAS0 / RPi), SIZE 4208x3120 and 4656x3496.
- IAS1 test patterns 2 and 3 (4208x3120 XR30, AWB / AE / CCM bypassed, gamma linear, so each pixel's own CFA component
  is the raw value): flat table = bypass (2 of 2 md5 identical). With a random smooth test table (gains 0.57 .. 2.44,
  black 42, 256 x 256 cells) every frame has the same md5, and every pixel equals `lsc_calibrate.apply()` of the bypassed
  frame (`lsc_board_check.py check` on u4x): 3,657,338 and 12,594,610 pixels changed, **0 differ from the model**.
- RPi: test table (0.55 .. 2.37, black 64) loaded while streaming, no error.
- Soak with the test tables loaded in both blocks (`kv_p1_soak.sh 10 30`): 17999 / 5398 / 5195 frames at 30.00 / 9.00 /
  8.66 fps in 10 min, then 30 start/stop cycles of all three cameras: 0 failures, no receiver error bit, 0 "Stream Line
  Buffer Full" messages; LSC SIZE 4208x3120 / 4656x3496 at the end, 19422 / 5727 frames.

The tightest path of this build is in d9isp_ae (IAS1, 400 MHz, `e_next` through three carry chains into a clock enable,
+0.026 ns), not in this core: the two new cores moved the placement. A pipeline stage there is the next timing fix.

Not done yet: a flat-field calibration of the real lenses (needs a diffuser or an evenly lit white card in front of each
camera).
