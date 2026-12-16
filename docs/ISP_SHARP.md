# Sharpening (d9isp_sharp)

Unsharp mask on the brightness of the RGB stream, in both raw pipelines (IAS1 AR1335 and RPi IMX519 of TRIPLE-CAM),
after the gamma LUT and before the scaler:

    ... -> demosaic -> d9isp_ccm -> d9isp_gamma -> d9isp_sharp -> d9isp_scaler -> frame buffer

Source `sources/isp/d9isp_sharp.v`, tests `sim/isp/test_sharp.py`, block design `scripts/create_project.tcl` (`SHARP 1`,
default; IAS1 needs `GAMMA own`), Linux `_build_scripts/_configs_v4l2/configure_sharp.sh` (device tree nodes
`isp_sharp@b00b0000`, RPi `isp_sharp@b01b0000`, generic-uio). Phase 2 of [ISP_PLAN.md](ISP_PLAN.md#phase-2-new-isp-modules).

Why: the demosaic interpolates, the lenses are soft at the corners and the noise reduction smooths; a little sharpening
brings back the edges. After the gamma LUT the codes are close to perceived brightness, so one threshold and one limit
fit dark and bright areas alike; before the scaler, the full-resolution picture is sharpened and the scaler's
downscaling does not see details that the sharpening would then exaggerate.

## Algorithm

Per pixel, with the brightness Y = (R + 2G + B + 2) >> 2 and its 5x5 neighbourhood (the window `d9isp_win5.v`, as in
d9isp_dpc / d9isp_bnr; at the frame borders the row or column on the other side of the centre stands in):

| Step | Arithmetic |
|---|---|
| blur | blur = (sum k_r x k_c x Y_rc + 128) >> 8, k = 1 4 6 4 1 (Gaussian, sum 256) |
| detail | d = Y - blur, signed |
| coring | c = max(\|d\| - THRESH, 0): details up to THRESH codes (noise) are left alone |
| gain | a = min((c x STRENGTH) >> 6, LIMIT): STRENGTH 64 = 1.0; LIMIT caps over- / undershoot (halos) |
| result | R, G, B each + sign(d) x a, clamped to 0..2^BPC - 1 |

The same amount goes to the three components: edges get steeper, the hue stays (sharpening each channel alone would
also sharpen colour noise and fringes). With STRENGTH 0, LIMIT 0 or a THRESH above every detail the block is the
identity.

## Registers

| Offset | Name | Bits | Reset | Meaning |
|---|---|---|---|---|
| 0x04 | STATUS | [0] FRAME, [1] LATE | 0 | a frame has passed; lines dropped after a flush. Write 1 to clear |
| 0x10 | FLUSH | [19:0] clocks | 98304 | idle time that ends a frame; 0: only the next frame. See Frame end |
| 0x20 | STRENGTH | [7:0] | 64 | gain of the detail in 1/64 (64 = 1.0, 255 ~ 4.0) |
| 0x24 | THRESH | [BPC-1:0] codes | 4 | coring threshold (at BPC > 10: 4 << (BPC - 10)) |
| 0x28 | LIMIT | [BPC-1:0] codes | 64 | largest change of a pixel (at BPC > 10: 64 << (BPC - 10)) |
| 0x40 | CHANGED | [23:0] | 0 | pixels of the last complete frame that the filter changes (counted in BYPASS too) |
| 0x48 | FRAME_CNT | [31:0] | 0 | complete frames since reset |
| 0x4C | SIZE | [15:0] width, [31:16] height | 0 | of the last complete frame |
| 0x78 | BYPASS | [0] BYPASS, [8] ACTIVE (RO) | 0x101 | 1: pixels leave unmodified (same latency); CHANGED keeps counting |
| 0x7C | ID | RO | 0x53485031 | "SHP1" |

All settings are taken at each frame start. Out of reset the block is bypassed, like the other d9isp blocks;
`configure_sharp.sh` writes the defaults and clears BYPASS.

## Frame end

As d9isp_dpc / d9isp_bnr (the same window): the last two rows leave FLUSH clocks after the last line, or at the next
SOF. Behind them the input's last rows come late: the DPC sends its last two rows after its FLUSH, the BNR its own after
its FLUSH, and the demosaic, which knows the height, follows at once. So FLUSH must be longer than both flushes plus a
couple of line periods: 16384 + 32768 + 2 lines, about 58 k clocks on IAS1 (400 MHz) and 61 k on the RPi (200 MHz).
Default 98304 (246 us at 400 MHz, 492 us at 200 MHz). On IAS1 the gap and the flush together are longer than the
AR1335's vertical blanking (317 us), so the next SOF ends the frame there: still whole, only without the idle flush.
On the RPi (7.4 ms blanking) the flush ends it.

## Structure

Brightness in front of the input slice, `d9isp_win5` on Y only (2 rows of line buffer in UltraRAM), the RGB pixels in a
FIFO of 2 rows + 64 beats next to it (UltraRAM; written with each beat that enters the frame, read with each window
beat; each frame's first read starts at that frame's SOF beat, so a frame cut short by an early SOF cannot shift the
next ones), 14 pipeline stages: column sums (2), row sum (2), blur, detail, absolute value, coring, product (DSP, 2),
limit, signed amount, add + clamp per component, output mux; output FIFO (32 beats). One DSP slice per pixel.

Out of context (xck26 -2LV, `M:\kria_isp_check\sharp\sharp_ooc.tcl`, 2026-12-16):

| | LUT | FF | UltraRAM | DSP | WNS |
|---|---:|---:|---:|---:|---|
| 4 pixels per clock (IAS1) | 2582 | 4052 | 5 | 4 | +0.266 ns at 400 MHz, +0.128 ns at 450 MHz |
| 2 pixels per clock (RPi) | 1524 | 2494 | 4 | 2 | +0.172 ns at 400 MHz |

At 400 MHz the worst paths are the input slice (4 ppc) and the window's line buffer (2 ppc), at 450 MHz the window's
UltraRAM output register; none in the filter.

## On the KV260

2026-12-16, `Kria-TRIPLE-CAM_shp` (sharpening in both raw pipelines; WNS +0.222 / WHS +0.010 ns real, +0.022 in the
report with the extra uncertainty of TIMING_EXTRA (ISP_PLAN.md, Timing margin), 0 critical warnings; BIN md5 d347041e, DTB c25eec57 = the `_byp` one plus the two isp_sharp nodes), test
`M:\kria_isp_check\sharp\kv_shp_test.sh`, check `shp_check.py` on u4x:

- Both blocks answer (ID 0x53485031) and are bypassed after boot with FLUSH 98304 and the default settings.
- IAS1 test patterns 2 and 3 at 4208 x 3120 (XR30, gamma and scaler bypassed): every frame the same md5. Against the
  model of the bypassed frames 0 of 13.1 M pixels differ, with the defaults (71760 / 166136 pixels changed) and with
  STRENGTH 255, THRESH 0, LIMIT 1023 (149760 / 4.29 M). CHANGED and SIZE (4208 x 3120) equal the model's. The
  counters have to be read while streaming: stopping the stream cuts the last frame (first run: SIZE 1675 rows, CHANGED
  in proportion).
- Switched on while streaming (`configure_sharp.sh`, IAS1 and RPi): 30.01 / 9.17 / 9.00 fps, whole frames (4208 x 3120,
  4656 x 3496), no LATE, no kernel message.
- 10 min soak and 30 start/stop cycles with sharpening on in both pipelines (`kv_p1_soak.sh 10 30`): 17998 / 5398 /
  5196 frames (30.00 / 9.00 / 8.66 fps), 0 failures, no receiver error bit while streaming (IAS1 bit 18 at the first
  read, as in every soak since `_cdc`); afterwards both blocks still on, 20777 / 5732 frames, whole sizes.

Not done yet: tuning the strength on real pictures (with the colour chart session); following the AE's gain with the
coring threshold.

## Simulation

`ISP_TOP=d9isp_sharp python run_sim.py` (cocotb, Verilator; `M:\kria_isp_check\sharp\u4x_sharp_sim.sh` runs PPC 1, 2,
4 and PPC 4 at 8 bits on u4x, with `all` also d9isp_dpc / d9isp_bnr, which share the window). Every output pixel and the
CHANGED counter against a numpy model of the table above, with random input gaps and output back-pressure:

| Test | What |
|---|---|
| registers | reset values, read-back, ID, FRAME / frame counter, bypass in effect from the next frame |
| sharpening | defaults: an edge gets steeper (step 314 -> 442 codes in a noisy gradient); STRENGTH 0 and THRESH full scale = identity |
| corners | full strength without coring and limit, LIMIT 1, STRENGTH 1, strong coring, LIMIT 0, defaults on random, 0 / full-scale, grey, noisy and edge pictures (clamping at both ends); bypass |
| settings_per_frame | writes in the middle of a frame apply from the next one |
| back_to_back | no blanking, frames of different heights in a row (the RGB FIFO across frames), FLUSH 0 |
| cut_frames | SOF in the middle of a line or after one row, then whole frames: the RGB FIFO re-syncs |
| late_lines, sizes, reset_mid_frame, throughput | frame handling of d9isp_win5: lines after a flush, other sizes and TDEST, 4208 / 4656 / 5120-pixel lines (the FIFO holds two of them), reset in a frame, one beat per clock |
| random_regression | random sizes, settings, gaps and stalls |

2026-12-16: 11 of 11 at PPC 1, 2, 4 (10 bit) and PPC 4 (8 bit); d9isp_dpc 14 of 14 and d9isp_bnr 11 of 11 again with
the window's new `i_dat` output.

Chain: `tb_raw_chain` now ends with d9isp_sharp behind the demosaic (`M:\kria_isp_check\bnr\u4x_chain_sim.sh`).
`frame_ends`: with BNR FLUSH 32768 the sharpening passes 14 of 14 rows per frame at the AR1335's blanking (the next SOF
ends the frame) and at a 2-line blanking, in both timings; with BNR FLUSH 16384 it gets the BNR's 12 rows and loses
two more (the gap is then longer than expected). `recovers_after_a_stall`: the sharpening's SIZE follows the BNR's.
2026-12-16: 2 of 2 in all four runs (IAS1 PPC 2, PPC 4, AW 11, RPi).
