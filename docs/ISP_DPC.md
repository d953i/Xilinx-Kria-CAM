# Defect pixel correction (d9isp_dpc)

`sources/isp/d9isp_dpc.v` finds hot and dead pixels in the raw Bayer stream and replaces them with a value made from
their neighbours, every frame anew (no defect list, no calibration). First module of Phase 2 (ISP_PLAN.md). It sits in
front of everything that measures or amplifies the pixels, in both raw pipelines (`DPC 1` in create_project.tcl, the
default; needs `AE_AWB 1`):

```
CSI-2 RX -> d9isp_dpc -> d9isp_awb -> d9isp_ae -> demosaic -> ...
```

A defect that reaches the demosaic turns into a coloured cross of 5x5 pixels, is multiplied by the white balance and
AE gains, and counts in the AWB / AE statistics; here it is still one pixel of one colour.

## Algorithm

Each pixel C is compared with its 8 neighbours of the same CFA colour, two rows / columns away:

```
 n . n . n
 . . . . .
 n . C . n        sorted: n0 <= n1 <= ... <= n7
 . . . . .
 n . n . n
```

| Step | Arithmetic |
|---|---|
| limits | HI = n7, LO = n0; with PAIR: HI = n6, LO = n1 |
| hot | C - HI > HOT_ABS + floor(HI x HOT_REL / 256) |
| cold | LO - C > COLD_ABS + floor(LO x COLD_REL / 256) |
| replacement | MODE 0: the median of the neighbours, floor((n3 + n4 + 1) / 2); MODE 1: the limit that was crossed (HI or LO); MODE 2: full scale |

- A pixel that lies between its neighbours is never touched, so edges, lines and gradients pass unchanged; what can be
  lost is detail of a single pixel (a star, the end of a one-pixel line). MODE 1 changes such a pixel least.
- The absolute part of the threshold covers the read noise, the relative part the photon noise and texture, which grow
  with the level. Values are raw codes, black level included.
- PAIR lets one of the 8 neighbours be defective too, so two defects of the same colour next to each other are both
  found. Price: the ends of one-pixel lines look like pairs.
- MODE 2 paints what is detected white: a check of the thresholds on the live picture.
- Neighbours are the received pixels, never corrected ones.
- At the frame border a neighbour outside the frame is replaced by the one on the other side of the pixel (offset -2 by
  +2). Plain mirroring would make a pixel of the second row or column its own neighbour, and a defect there could never
  be found.

The Bayer phase does not matter: pixels two apart have the same colour.

## Frame end

A 5x5 window needs the two rows below a pixel, so the output runs two rows behind the input. The stream does not say
which row is the last one, and this core has no Linux driver to tell it the height. So the last two rows leave when
no pixel has come for `FLUSH` clocks between two lines, or when the next frame starts, whichever is first. `FLUSH` must be
longer than the sensor's line period and shorter than its vertical blanking:

| | line period | vertical blanking | FLUSH default (16384 clocks) |
|---|---|---|---|
| IAS1 AR1335, 13 MP at 30 fps, 400 MHz | 10.6 us | 317 us (30 lines) | 41 us |
| RPi IMX519, 16 MP at 9 fps, 200 MHz | 29.7 us | 7.4 ms (251 lines) | 82 us |

Lines that come after such a flush (a gap inside the frame longer than `FLUSH`) are dropped and flagged in STATUS.LATE.
`FLUSH` = 0 waits for the next frame: then the end of a frame is delivered one frame late.

## Registers

AXI4-Lite, 32 bit; IAS1 at 0xB0080000, RPi pipeline of TRIPLE-CAM at 0xB0180000 (interconnect `isp_lite` on HPM1). The
settings CTRL, HOT_THR, COLD_THR and BYPASS take effect together at the next frame start.

| Offset | Name | Bits | Reset | Meaning |
|---|---|---|---|---|
| 0x00 | CTRL | [0] HOT, [1] COLD, [2] PAIR, [5:4] MODE | 0x03 | correct hot / cold pixels; see Algorithm |
| 0x04 | STATUS | [0] FRAME, [1] LATE | 0 | a frame has passed; lines dropped after a flush. Write 1 to clear |
| 0x08 | HOT_THR | [9:0] ABS, [23:16] REL | 0x00200020 | 32 codes + 1/8 of the limit |
| 0x0C | COLD_THR | [9:0] ABS, [23:16] REL | 0x00200020 | |
| 0x10 | FLUSH | [19:0] clocks | 16384 | idle time that ends a frame; 0: only the next frame |
| 0x40 | HOT_CNT | [31:0] | 0 | hot pixels of the last complete frame (32 bits, no wrap on any frame size; 24 bits before review R9) |
| 0x44 | COLD_CNT | [31:0] | 0 | cold pixels of the last complete frame (32 bits) |
| 0x48 | FRAME_CNT | [31:0] | 0 | complete frames since reset |
| 0x4C | SIZE | [15:0] width, [31:16] height | 0 | of the last complete frame |
| 0x78 | BYPASS | [0] BYPASS, [8] ACTIVE (RO) | 0x101 | 1: pixels leave unmodified (same latency); detection and counters keep running |
| 0x7C | ID | RO | 0x44504331 | "DPC1" |

Out of reset the core is in BYPASS, like d9isp_awb, d9isp_ae and d9isp_ccm. Since the counters also run in BYPASS, the
thresholds can be judged before anything is changed.

## Structure

- `d9isp_win5.v`: line buffer (the 4 previous rows of each beat in one word, UltraRAM or block RAM) and 5x5 window with
  border handling and frame end, for any raw-domain filter; the slot scheme of d9isp_demosaic. Latency two rows; each
  line takes one extra clock (two at 1 pixel per clock).
- per pixel: sort of 8 values in 6 pipeline stages (Batcher's odd-even merge sort, 19 comparators), limits and median,
  differences, threshold (one DSP), decision, output mux: 13 stages, free running, behind it the output FIFO of
  d9isp_axis_stage.v.

Parameters: `PPC` 1 / 2 / 4, `BPC` 10, `MAX_COLS` 5120, `URAM` 1, `FLUSH_DEFAULT`, `BYPASS_DEFAULT`. Lines of at least
8 beats, frames of at least 4 rows.

Placed and routed alone (xck26 -2LV, 10 bits, 5120-pixel lines, UltraRAM line buffer, 2026-12-15):

| | LUT | FF | UltraRAM | DSP | WNS |
|---|---:|---:|---:|---:|---|
| 2 pixels per clock (both pipelines) | 1286 | 2259 | 2 | 2 | +0.161 ns at 400 MHz, +0.135 ns at 450 MHz |
| 4 pixels per clock | 2200 | 3806 | 3 | 4 | +0.218 ns at 400 MHz |

The window takes 356 of the 1286 LUTs, the register slave 102.

## On the KV260

`Kria-TRIPLE-CAM_dpc`, first build, 2026-12-15 (WNS +0.009 / WHS +0.010 ns, no critical warnings, 55.1k LUT, 35 BRAM, 29
UltraRAM, 280 DSP: 2.9k LUT, 4 UltraRAM and 4 DSP more than without the two blocks):

- All three cameras at once at their usual rates (30.01 / 9.17 / 9.00 fps); both blocks see whole frames, no late lines
  while streaming.
- IAS1 colour bars and fade at 1920x1080 and 4208x3120, RGB24 and XR30: frames with the correction on identical to those
  with it bypassed (no single-pixel detail in the patterns), 0 defects counted.
- Live counts as predicted by the model from raw frames: AR1335 2..3, IMX519 380..480 hot pixels per frame at the default
  threshold (gain 16); at 128 codes + 1/8 still 14 on the IMX519.
- IMX519 picture: of the single bright dots that stand out by more than 80 of 255 levels in a 1920x1080 crop, 13 without and
  0 with the correction.

### Receiver line buffer

The same build showed a fault that does not come from this core alone: in the first stream after a camera setup, IAS1
frames had 3118 instead of 3120 rows in every frame of the stream (two rows near the top missing, the end padded by the
scaler). Cause, reproduced in `sim/isp/test_raw_chain.py`:

1. A stall at the stream start makes the CSI-2 receiver drop a pair of lines: a short frame.
2. The demosaic waits for the missing rows until the next SOF, then emits its last two rows and holds the new frame up
   for about 10.5 us, nearly one line period.
3. The receiver's line buffer (2^11 words, 1.95 lines of 4208 pixels) has no room for the next line and drops a pair
   again: the new frame is short as well, and so on until the stream stops.

Without d9isp_dpc the next line just fitted. Fix: 2^12 words (3.9 lines, 3 more RAMB36) in the raw cameras' receivers; then
only the stalled frame is short. In the receiver's ISR such drops are bit 18 (0x24), in its CSR bit 1.

Second build with it (same day, WNS +0.002 / WHS +0.008 ns, all constraints met, 55.1k LUT, 40 BRAM; the tightest path is an
AXI-Lite write from vpss_interconnect, 200 MHz, into d9isp_gamma at 400 MHz): 3120 rows in every stream, also the first one
after a setup (3 of 3), no overflow while streaming; test patterns with the correction off and on equal to the captures of
the design without d9isp_dpc (8 of 8, one differed before in its last row). The kernel message "Stream Line Buffer Full"
at nearly every stream start (STATUS.LATE here) turned out to belong to the stream before (2026-12-15): at stream off the
sensor finishes its frame after the pipeline has stopped, the receiver drops those lines, and the driver reported the
stale status at the next start ([ISP_CSI2RX.md](ISP_CSI2RX.md#dropped-lines), kernel patch 0010). The frames of the new
stream are whole.

Soak with the correction on (kv_p1_soak.sh, 20 min, all three cameras, both raw ones at full resolution into memory, exposure
and gain switched every 10 s): 36002 / 10800 / 10339 frames at 30.0 / 9.0 / 8.6 fps (IAS1 / RPi / IAS0), no receiver error
or line buffer overflow in any of the 19 minutes read, 755 sensor requests all answered, 6158 I2C reads without a failure,
frames whole at the end (3120 and 3496 rows). Then 30 start/stop cycles of all three: 0 failures; the kernel logged 29
overflows on IAS1 in them, about one per stream start, as before.

## Thresholds on the real sensors

Three consecutive raw frames each of the IAS1 AR1335 (13 MP) and the RPi IMX519 (16 MP), 10 bits, captured 2026-12-15
without this core through the pipeline with AWB, AE and CCM bypassed (the demosaic passes the raw value of each pixel on),
run through the numpy model. "Persistent" = the same pixel in all three frames, "once" = noise, in one of them only:

| Frames | noise (median) | hot pixels at 16 + 32/256: first frame / persistent / once | at 32 + 32/256 (default) | at 48 + 32/256 |
|---|---|---|---|---|
| AR1335, room, AE: 3149 lines, gain 5.25, mean 152 | 4.2 codes | 153 / 4 / 450 | 2 / 2 / 1 | 1 / 1 / 0 |
| AR1335, maximum gain 7.75, mean 200 | 6.3 codes | 3443 / 57 / 8608 | 22 / 3 / 52 | 2 / 1 / 0 |
| AR1335, dark: 20 lines, gain 7.75, mean 45 (pedestal 42) | 3.2 codes | 7070 / 827 / 13674 | 538 / 10 / 1315 | 4 / 1 / 5 |
| IMX519, room: 3715 lines, gain 16, mean 238 | 14.7 codes | 5270 / 206 / 14199 | 779 / 80 / 1586 | 270 / 34 / 448 |
| IMX519, dark: 20 lines, gain 16, mean 65 (pedestal 64) | 3.2 codes | 174 / 0 / 535 | 8 / 0 / 35 | 1 / 0 / 5 |

This AR1335 has very few defects (up to about 10 in 13 million; whether its on-chip correction is on was not checked),
none of them cold. At the default threshold it finds the persistent ones and touches at most 41 pixels per million of
noise, in the dark at full gain; lower thresholds mostly correct noise. One of the persistent ones is in column 0.

The IMX519 has many more, and they grow with the exposure time (none in the 20-line frames): 779 hot pixels per frame
at the default threshold with 110 ms exposure and gain 16, 80 of them in all three frames. Of the 35 per frame that stand
out by more than 128 codes + 1/8, only 6 are in all three: many of its hot pixels blink, and a fixed list would miss them.

## Simulation

```sh
cd sim/isp
ISP_TOP=d9isp_dpc ISP_PPC=2 python run_sim.py          # also 1 and 4; ISP_SEED, ISP_RUNS for the random test
```

`test_dpc.py` compares every output pixel, the counters and the framing with a numpy model of the arithmetic above: defects
at every border position, all modes and switches, thresholds met exactly and exceeded by one, settings written in the
middle of a frame, frames without blanking, line gaps just under and over `FLUSH`, cut frames, reset in a frame,
4656-pixel lines, throughput, random sizes and settings. 14 tests pass at 1, 2 and 4 pixels per clock, with 12 more
random seeds.
