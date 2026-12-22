# Bayer noise reduction (d9isp_bnr)

Edge-preserving smoothing of the raw Bayer stream, in both raw pipelines (IAS1 AR1335 and RPi IMX519 of TRIPLE-CAM),
after lens shading and before AWB / AE and the demosaic:

    CSI-2 RX -> d9isp_dpc -> d9isp_lsc -> d9isp_bnr -> d9isp_awb -> d9isp_ae -> demosaic -> ...

Source `sources/isp/d9isp_bnr.v`, tests `sim/isp/test_bnr.py`, block design `scripts/create_project.tcl` (`BNR 1`,
default), Linux `_build_scripts/_configs_v4l2/configure_bnr.sh` (device tree nodes `isp_bnr@b00a0000`, RPi
`isp_bnr@b01a0000`, generic-uio). Phase 2 of [ISP_PLAN.md](ISP_PLAN.md#phase-2-new-isp-modules).

Why: the AR1335 is noisy in low light (ISP_DPC.md "Thresholds on the real sensors": 3 to 6 codes at room light, more at
full gain), and the Malvar-He-Cutler demosaic keeps that noise. Filtering before the demosaic works on each colour plane
alone, where the noise is still independent from pixel to pixel; after AWB gains and the demosaic it would be scaled
differently per channel and spread into the neighbours.

## Algorithm

A pixel C and its 8 neighbours n_i of the same colour, two rows / columns away (the 5x5 window `d9isp_win5.v`, the same
taps as d9isp_dpc; at the frame borders the neighbour on the other side counts twice). Each neighbour is weighted by how
close it is to C, in units of the noise expected at C's level (a range filter, like the range part of a bilateral
filter; the 8 neighbours are equally near, so there is no spatial weight):

| Step | Arithmetic |
|---|---|
| difference | e_i = n_i - C |
| index | idx_i = min(15, floor(\|e_i\| x SCALE[C >> (BPC - 4)] / 64)): 16 level bands, SCALE 64 = one code per step |
| weight | w_i = WEIGHT[idx_i], 0..255 |
| result | out = C + floor((sum w_i x e_i + 1024) / 2048) |

The denominator is fixed (8 x 256), so no divider is needed:

- all weights 228 give about the mean of the 9 pixels (centre weight 1 - 8 x 228 / 2048 = 0.11), 255 nearly the mean of
  the 8 neighbours alone;
- where only some neighbours are similar (an edge, texture) only those pull, and the pixel moves less than a normalised
  bilateral filter would move it: weaker smoothing next to edges, never a blend across them;
- out lies between C and its neighbours (w_i < 256), so it cannot leave the code range.

SCALE follows the noise of the sensor: shot noise grows with the level, so brighter bands get a smaller SCALE (a larger
distance per step). WEIGHT is the shape and strength. Black level is not subtracted (the bands are raw codes), the
Bayer phase does not matter.

`configure_bnr.sh` makes both tables from a noise model, variance A + B x (level - black) in raw codes²:
WEIGHT[i] = STRENGTH x exp(-(i / 5)²) and SCALE[band] = 64 / (WIDTH x sigma(band centre)). With WIDTH 0.5 (default)
an index step is half a noise sigma, and the weight halves at about 2 sigma. Defaults from the noise measured for
d9isp_dpc: AR1335 4.2 codes at level 152 (gain 5.25) -> `4 0.25`, black 42; IMX519 14.7 codes at level 238 (gain 16)
-> `4 1.2`, black 64. The noise grows with the analog gain (A with its square, B with it): the tables are for one gain
range; following the AE's gain is a possible later step.

## Registers

| Offset | Name | Bits | Reset | Meaning |
|---|---|---|---|---|
| 0x04 | STATUS | [0] FRAME, [1] LATE | 0 | a frame has passed; lines dropped after a flush. Write 1 to clear |
| 0x10 | FLUSH | [19:0] clocks | 32768 | idle time that ends a frame; 0: only the next frame. Above d9isp_dpc's FLUSH, see Frame end |
| 0x20..0x2C | WEIGHT | 4 entries per word, entry 4j + k in byte k of word j | 228 219 194 159 120 84 54 32 18 9 4 2 1 0 0 0 | 228 x exp(-(idx / 5)²) |
| 0x30..0x3C | SCALE | as WEIGHT, one entry per 1/16 of the code range | 16 each | 16: the index is the distance / 4 |
| 0x40 | CHANGED | [31:0] | 0 | pixels of the last complete frame that the filter changes (counted in BYPASS too; 32 bits, no wrap on any frame size, 24 bits before review R9) |
| 0x48 | FRAME_CNT | [31:0] | 0 | complete frames since reset |
| 0x4C | SIZE | [15:0] width, [31:16] height | 0 | of the last complete frame |
| 0x78 | BYPASS | [0] BYPASS, [8] ACTIVE (RO) | 0x101 | 1: pixels leave unmodified (same latency); CHANGED keeps counting |
| 0x7C | ID | RO | 0x424E5231 | "BNR1" |

All settings, the tables included, are taken at each frame start. (Since 2026-12-21 the tables are two banks of
distributed RAM: the registers are copied into the bank not in use, one entry per clock, and a frame's first beat
switches banks. A frame still has one table from its first beat to its last; a table write less than 16 clocks
before that beat may reach that frame only in part and the next one in full. Each neighbour has its own copy of
WEIGHT: one RAM with 16 read ports Vivado builds from registers. At 2 pixels per clock, synthesis alone: 2054 ->
1689 LUT, 2390 -> 2139 FF.) Out of reset the block is bypassed, like the other
d9isp blocks.

## Frame end

As d9isp_dpc (the same window): the last two rows leave FLUSH clocks after the last line, or at the next SOF; FLUSH must
lie between the line period and the vertical blanking ([ISP_DPC.md](ISP_DPC.md#frame-end)).

Behind d9isp_dpc it must also be longer than the DPC's FLUSH plus a line period: the DPC sends a frame's last two rows
only after its own flush, so they reach this block that much later than the row before them. With the same 16384
clocks in both (the first board build), BNR ended every frame first and dropped those two rows as late: 3118 rows in
SIZE, STATUS.LATE, the last two rows missing from every frame. Default now 32768 clocks (82 us at
400 MHz, 164 us at 200 MHz); the two flushes together, 123 us on IAS1, stay well inside its 317 us vertical blanking.
configure_bnr.sh writes 32768 too (the Kria-TRIPLE-CAM_bnr bitstream still has 16384 as its reset value).

## Structure

Input slice, `d9isp_win5` (2 rows of line buffer in UltraRAM), 13 pipeline stages, output FIFO (32 beats; a beat holds
its place 6 + 13 + 3 clocks). Per pixel and neighbour: the difference, the distance x SCALE product (DSP), the index,
the WEIGHT lookup and the weight x difference product (DSP); then a 3-stage adder tree, the result and the output mux.
16 DSP slices per pixel: 64 at 4 pixels per clock (IAS1), 32 at 2 (RPi). The adder tree is kept out of DSP slices
(`use_dsp = "no"`): Vivado had put it into 28 more DSPs, and the DSP-to-DSP hops were the worst paths.

Out of context (xck26 -2LV, `M:\kria_isp_check\bnr\bnr_ooc.tcl`, 2026-12-15):

| | LUT | FF | UltraRAM | DSP | WNS |
|---|---:|---:|---:|---:|---|
| 4 pixels per clock (IAS1) | 3333 | 4261 | 3 | 64 | +0.070 ns at 400 MHz, +0.002 ns at 450 MHz |
| 2 pixels per clock (RPi) | 1979 | 2496 | 2 | 32 | +0.073 ns at 400 MHz |

At 400 MHz the worst path is the window's UltraRAM output register (d9isp_win5, no logic level), at 450 MHz the WEIGHT
lookup into the DSP input.

## On the KV260

2026-12-15, `Kria-TRIPLE-CAM_bnr` (WNS +0.068 / WHS +0.010 ns, all constraints met, 0 critical warnings; BIN md5
c9c55cfd, DTB 4bffef0b = the `_ae2` one plus the two isp_bnr nodes), test `M:\kria_isp_check\bnr\kv_bnr_test.sh`,
check `bnr_board_check.py` on u4x:

- Both blocks answer (ID 0x424E5231, bypassed after boot); all three cameras with BNR on at 30.01 / 8.60 / 9.00 fps.
- IAS1 test patterns 2 and 3 at 4208 x 3120 (XR30, the demosaic passes each pixel's own CFA sample): every frame the same
  md5; against the model of the bypassed frames 0 pixels differ, with the default tables (3.11 M pixels changed in
  pattern 3) and with strong ones (STRENGTH 255, NOISE `400 0`: 3.19 M). Pattern 2 is flat: nothing changes.
- First run with FLUSH 16384: SIZE 3118 / 3494 rows and LATE in both pipelines, the frames' last two rows dropped (see
  Frame end); with 32768 whole frames.
- RPi: filter switched on while streaming.
- 10 min soak and 30 start/stop cycles with BNR on in both pipelines (`kv_p1_soak.sh 10 30`): 17999 / 5398 / 5176
  frames (29.95 / 8.98 / 8.61 fps), 0 failures, no receiver error bit while streaming, no kernel message; afterwards
  both BNRs at 4208 x 3120 and 4656 x 3496, no LATE.

2026-12-15, `Kria-TRIPLE-CAM_bnr2` (FLUSH reset value 32768; WNS +0.207 / WHS +0.009 ns, 0 critical warnings; BIN md5
a47abc4c, same DTB): both blocks read FLUSH 0x8000 right after boot; frame rates and whole frames as above; pattern 3
bit-exact against the model again (default tables 3.11 M pixels changed, strong 3.19 M, 0 differ); 10 min soak and 30
start/stop cycles: 17999 / 5398 / 5160 frames (30.00 / 9.00 / 8.60 fps), 0 failures, no receiver error bit while
streaming.

Not done yet: tuning on real low-light pictures (the noise model is the one measured for d9isp_dpc), following the AE's
analog gain with the tables.

## Simulation

`ISP_TOP=d9isp_bnr python run_sim.py` (cocotb, Verilator; `M:\kria_isp_check\bnr\u4x_bnr_sim.sh` runs PPC 1, 2, 4 and
PPC 2 at 8 bits on u4x). Every output pixel and the CHANGED counter against a numpy model of the table above, with random
input gaps and output back-pressure:

| Test | What |
|---|---|
| registers | reset values, both tables read back, ID, FRAME / frame counter, bypass in effect from the next frame |
| smoothing | default tables: noise of a gentle gradient (uniform +-8) from about 4.9 to 2.0 codes RMS; a 400-code step keeps 95 % of its height; zero weights = identity |
| tables | full weights with SCALE 0 (every index 0) and 255, a single weight, ramps, per-band SCALE, on random, 0 / full-scale, few-level, noisy and edge pictures; bypass |
| index_steps | distances just below and at index steps 1, 7, 15 in bands 0, 5, 15 |
| settings_per_frame | table writes in the middle of a frame apply from the next one |
| back_to_back, late_lines, sizes, reset_mid_frame, throughput | frame handling of d9isp_win5 (as test_dpc.py): no blanking, FLUSH 0, lines after a flush, other sizes and TDEST, 4656-pixel lines, reset in a frame, one beat per clock |
| random_regression | random sizes, tables, gaps and stalls |

2026-12-15: 11 of 11 at PPC 1, 2, 4 (10 bit) and PPC 2 (8 bit), no Verilator warning in d9isp_bnr.

Chain: `ISP_TOP=tb_raw_chain python run_sim.py` (test_raw_chain.py; `M:\kria_isp_check\bnr\u4x_chain_sim.sh`): the IAS1 raw path
d9isp_csi2rx -> d9isp_dpc -> d9isp_lsc -> d9isp_bnr -> d9isp_demosaic at the AR1335's line length and timing (4208 pixels,
10.58 us per line, 400 MHz, PPC 2 and 4), and with `ISP_CHAIN=rpi` at the IMX519's (4656 pixels, 29.7 us, 200 MHz).
`frame_ends` reproduces the board fault: BNR FLUSH 16384 gives 12 of 14 rows in the BNR and out of the demosaic and sets
LATE, in both timings; 32768 gives whole frames with the sensor's blanking and with a blanking shorter than both flushes
(2 lines: the next SOF ends the frame). `recovers_after_a_stall` (a stall behind the demosaic makes the receiver drop
lines in one frame only) passes through the BNR too. 2026-12-15: 2 of 2 in all four runs (IAS1 PPC 2, PPC 4, AW 11,
RPi).
