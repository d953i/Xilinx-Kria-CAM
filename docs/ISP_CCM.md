# Colour correction matrix (d9isp_ccm)

`sources/isp/d9isp_ccm.v` applies a 3x3 colour correction matrix (CCM) to the linear RGB of the IAS1 AR1335
pipeline, between `v_demosaic` and `v_gamma_lut`. It replaced the VPSS CSC (`v_proc_ss` in CSC-only mode) that
sat after the gamma LUT, in the `IAS-AR1335` and `DUAL-AR1335` designs. `RPI-IMX219` keeps the CSC.

```
AR1335 -> CSI-2 RX -> d9isp_awb -> d9isp_ae -> v_demosaic -> d9isp_ccm -> v_gamma_lut -> (10 -> 8 bit) -> scaler -> frame buffer
                      (Bayer, white balance, exposure)   (linear RGB, 10 bit)   (display gamma)
```

## Why a CCM, and why here

The colour filters of the sensor overlap: a red pixel also sees some green and blue light, and so on. After
white balance and demosaic the picture is in "camera RGB": washed out, with shifted hues. The CCM mixes the
three channels to undo that crosstalk:

```
R' = M00 R + M01 G + M02 B + OFF_R
G' = M10 R + M11 G + M12 B + OFF_G
B' = M20 R + M21 G + M22 B + OFF_B
```

A typical matrix has about 1.5-1.9 on the diagonal and -0.2 to -0.6 off it. With each row summing to 1.0,
greys (R = G = B) stay grey, so the matrix does not fight the white balance. The matrix is only valid on
linear light, so it has to come after white balance and demosaic and before the gamma curve.

The VPSS CSC could not do this job: it sat after the gamma LUT (on gamma-encoded data, where a matrix changes
hue and saturation differently in shadows and highlights), it saw 8-bit data after the cut from 10 bits,
and its Linux driver rebuilds its coefficients from five V4L2 controls (brightness = gain on all
coefficients, contrast = common offset, R/G/B gains = row scaling) at every stream start, with no way to
load a matrix. In this RGB-only design it ran at identity and cost 24 DSPs, 1516 LUTs and 1463 registers.
`d9isp_ccm` needs 18 DSPs, 980 LUTs and 1547 registers (2 pixels per clock, 10 bits; out of context, 300 MHz:
WNS +0.718 ns).

## Data path

- AXI4-Stream video in and out, `PPC` pixels per beat (2 in 4K-UHD, 1 in FullHD), `BPC` bits per component
  (10 with `ISP_10BIT`, else 8). Pixel k, component c at `TDATA[(3k + c) * BPC +: BPC]` with c = 0 G, 1 B,
  2 R (Xilinx RGB order, media bus `RBG888_1X24`). TKEEP, TSTRB, TID, TDEST, TUSER (SOF) and TLAST pass
  through with the beat; padding bits above `3 * PPC * BPC` leave as zero.
- Per pixel: 9 multiplies (one DSP48E2 each), sum, offset, rounding (`(sum + 512) >> 10`, i.e. half rounds
  up), clamp to `[0, 2^BPC - 1]`.
- Skid buffer (registered `s_tready`) and six pipeline stages that stall together: inputs and coefficients,
  products (DSP M), products (DSP P), partial sums, sums, round/shift/clamp.
- Coefficients and enable change only at a frame start (SOF beat), never inside a frame.

## Registers (AXI4-Lite, 4 KB at 0xA003_0000)

| Offset | Name | Bits | Reset | Description |
|---|---|---|---|---|
| 0x00 | CTRL | [0] ENABLE | 1 | 0: identity matrix, zero offsets (from the next frame) |
| 0x04 | STATUS | [0] FRAME W1C, [1] COMMIT_PENDING, [2] ENABLE in effect | 0 | |
| 0x08 | COMMIT | [0] | 0 | Write 1: M00..OFF_B are copied and take effect at the next SOF. Reads 1 while pending. |
| 0x10-0x30 | M00 M01 M02 M10 M11 M12 M20 M21 M22 | [15:0] signed | identity | Coefficients, 10 fractional bits (0x0400 = 1.0, range -32.0 .. +31.999); row = output R, G, B, column = input R, G, B |
| 0x34-0x3C | OFF_R OFF_G OFF_B | [11:0] signed | 0 | Offsets in pixel units (-2048 .. 2047) |
| 0x40-0x60 | CUR_M00 .. CUR_M22 | RO, sign-extended | | Matrix of the current frame |
| 0x64-0x6C | CUR_OFF_R/G/B | RO, sign-extended | | Offsets of the current frame |
| 0x70 | FRAMES | RO | | Frame starts seen |
| 0x78 | BYPASS | [0] BYPASS, [8] ACTIVE (RO) | 0x101 | 1: from the next SOF the video leaves unmodified (raw TDATA, same latency) |
| 0x7C | ID | RO | 0x43434D31 | "CCM1" |

Writes to M00..OFF_B without a COMMIT change nothing; a frame never mixes two matrices. Like `d9isp_awb` and
`d9isp_ae`, the block comes out of reset in BYPASS until software clears it.

## Linux

The block is not a V4L2 entity: the media graph is demosaic -> gamma LUT -> scaler, and the CCM sits between
demosaic and gamma LUT in hardware. `_build_scripts` `ar1335-ias.dts` has a `xlnx,generic-uio` node
`isp_ccm@a0030000` (no interrupt). `_build_scripts/_configs_v4l2/configure_ccm.sh` programs it with devmem:

```
./configure_ccm.sh                    # default matrix (CCM_DEFAULT: IAS1 calibrated, see "Calibration with a chart"; RPi identity)
SAT=1.3 ./configure_ccm.sh            # more saturation: S(SAT) x matrix, row sums kept
CCM="1.6 -0.4 -0.2  -0.3 1.5 -0.2  -0.1 -0.5 1.6" ./configure_ccm.sh
./configure_ccm.sh identity | bypass | normal | status
```

`camera_to_dp.sh ias1` runs it after `configure_ae_awb.sh`. The CSC controls (`csc_brightness`, ...) are gone
with the CSC; `v4l2_ar1335.sh` only sets them when an older bitstream still has the CSC.

## V4L2 (planned driver)

The block is meant to get a V4L2 sub-device driver later, so that applications set the colour through V4L2 controls
like the other pipeline stages. The hardware already has what such a driver needs, so no RTL change is planned:

- **Atomic updates while streaming.** A driver writes the nine coefficients and three offsets, then COMMIT; the set
  takes effect at the next frame start, so `s_ctrl` can run at any time without a frame mixing two matrices.
- **No reset or re-init per stream.** The registers keep their values across streams (static reset); `s_stream` has
  nothing to do. At probe the driver loads its default matrix and clears BYPASS (the block comes out of reset
  bypassed).
- **Read-back and identification.** CUR_M*/CUR_OFF* show the set in use, ID (0x7C) identifies the block.
- **Format independent.** Any frame size; the media bus format on both pads is `MEDIA_BUS_FMT_RBG888_1X24` like the
  demosaic and gamma LUT (the data is 10-bit, as there). Pixels per clock and bits per component come from the DT
  (`xlnx,pix-per-clk`, `xlnx,video-width`), as for the Xilinx video IP drivers.

Planned driver (`xilinx-isp-ccm.c`, built like `xilinx-gamma.c` on the `xvip` helpers), pad 0 sink, pad 1 source,
entity function `MEDIA_ENT_F_PROC_VIDEO_ISP` (there is no colour-matrix function; `..._PIXEL_ENC_CONV` is for
encoding changes such as RGB to YUV, and the Xilinx IP drivers leave the function unset, which is where the
"Entity type ... was not initialized" boot messages come from). Controls, exposed on the video node through
xilinx-video like the gamma controls (V4L2 array controls, available since 3.17):

| Control | Type | Maps to |
|---|---|---|
| `V4L2_CID_SATURATION` (standard) | integer 0..200, default 100 (= 1.0) | the driver multiplies a saturation matrix (luminance weights 0.2126/0.7152/0.0722) into the matrix, as `configure_ccm.sh SAT=` does |
| `ccm_matrix` (custom) | integer array 3x3, -32768..32767, 1024 = 1.0 | M00..M22 (rows output R, G, B; columns input R, G, B) |
| `ccm_offsets` (custom) | integer array 3, -2048..2047 | OFF_R/G/B |
| `bypass_ccm` (custom, AMD's ISP driver uses the same name) | boolean | BYPASS |

AMD's own ISP pipeline driver (`xilinx-isppipeline.c`) only has `bypass_ccm` and a `select_ccm` menu of ten
matrices compiled into the driver; the array control lets user space (for example a calibration tool or a
libcamera-style IPA) load any matrix.

Switching from UIO to the driver changes only the device tree and the scripts:

```dts
isp_ccm_0: isp_ccm@a0030000 {
	compatible = "<vendor>,isp-ccm-1.0";        /* the driver's, instead of xlnx,generic-uio */
	reg = <0x0 0xa0030000 0x0 0x1000>;
	clocks = <&misc_clk_1>;
	xlnx,pix-per-clk = <2>;
	ports {
		#address-cells = <1>;
		#size-cells = <0>;
		port@0 { reg = <0>; xlnx,video-width = <10>; ccm_in: endpoint { remote-endpoint = <&demosaic_out>; }; };
		port@1 { reg = <1>; xlnx,video-width = <10>; ccm_out: endpoint { remote-endpoint = <&gamma_lut_in>; }; };
	};
};
```

with the demosaic's source endpoint pointing at `ccm_in` and the gamma LUT's sink at `ccm_out`. The node may only
join the media graph together with the driver: xilinx-video waits for a sub-device behind every endpoint, so a
graph node without a driver would keep the whole video device from registering. `configure_ar1335_ias.sh` then
sets the format on the new entity (`"a0030000.isp_ccm":1 [fmt:RBG888_1X24/...]`), and `configure_ccm.sh` either
switches to `v4l2-ctl -c ccm_matrix=...` or stays out of the way: devmem writes would fight the driver.

## Build

`scripts/create_project.tcl`, `IAS_PIPE` designs: `isp_ccm_0` (module reference, `PPC`/`BPC` from `MODE` and
`ISP_10BIT`) between `v_demosaic_0` and `v_gamma_lut_0`, on the CSC's `vpss_interconnect` port M04 and at its
address 0xA0030000, static reset (`isp_reset/peripheral_aresetn`); EMIO GPIO 5 (the CSC's reset) is no longer
used. With `ISP_10BIT` the 10 -> 8 bit converter after the gamma LUT feeds the scaler directly.

## Simulation

```sh
cd sim/isp
ISP_TOP=tb_d9isp_ccm ISP_PPC=2 ISP_BPC=10 python run_sim.py      # also PPC 1, BPC 8
```

`test_ccm.py` compares every output pixel bit-exactly with a numpy model, with random input gaps and output
back-pressure: reset state, bypass out of reset (padding bits included), identity, random matrices with
negative coefficients and offsets (both clamps, coefficient and offset extremes), neutral rows, a commit inside
a frame (takes effect with the next frame; writes without COMMIT do nothing), ENABLE and BYPASS switching at
frame starts. 8/8 pass for PPC 1 and 2, BPC 8 and 10 (Verilator 5.048, cocotb 2).

## On the KV260 (2026-12-06)

`Kria-DUAL-AR1335` (4K-UHD mode, PPC 2, ISP_10BIT) built with the CCM: WNS +0.015 ns, WHS +0.010 ns. On the board
with the matching DTB, IAS1 at 1920x1080 (camera aimed at a printed colour-bar chart, AE/AWB running):

| Check | Result |
|---|---|
| ID register | 0x43434D31 ("CCM1") |
| Media graph | csi2_rx -> demosaic -> gamma_lut -> scaler, no CSC entity; IAS0 (AP1302) graph unchanged |
| Identity vs bypass | same picture (mean difference per pixel 3.4-4.2 codes, the frame-to-frame noise) |
| R/B swap matrix | output R = identity's B per pixel (4.96 codes, noise level; 17.9 against identity's R) |
| Grey matrix (all 1/3) | R = G = B in every pixel (max difference 0) |
| Frame rate | 30.01 fps, as with the CSC |

The matrix stayed at identity until the chart calibration below (2026-12-17): the printed colour bars have no
known values, and the IAS0 (AP1302) picture is no reference.

## Calibration with a chart (IAS1, 2026-12-17)

Chart: Pixel Perfect "24 Standard Color Calibration Chart", a ColorChecker Classic clone (same 24 colours and
layout, black surround), plus its 18% grey card. The IAS1 module has an IR-cut filter (a TV remote does not show
on the picture), so no IR term is needed. Tools: `kv_ccm_chart.sh` on the board, `ccm_cal.py` + `ccm_chart.py`
(numpy) on a PC (`M:\kria_isp_check\hw`; vmapache14 `~/tools/ccm-venv`).

1. Chart flat and square to the camera, filling about 2/3 of the frame; one light source from the side (no window
   or lamp in the frame, no glare on the patches). `AE_TARGET=90 ./kv_ccm_chart.sh` stops the live view, sets
   CCM identity and gamma 1.0, captures 6 linear RGB frames (`ccm_chart_linear.rgb`) and one viewing frame, and
   restarts the live view. AE_TARGET 140 clipped the white patches.
2. Without moving camera, light or stand: the grey card in the chart's place, the same capture again. A smooth 2D
   cubic per channel fitted to the card is the light falling on the chart (lamp fall-off and lens vignetting
   together); the chart frames are divided by it, normalised at the chart centre.
3. `ccm_cal.py chart_flat.rgb --view ccm_chart_view.rgb --corners "..." --no-flat`. The script's own flat field
   samples white paper around the card, which this chart does not have, hence `--no-flat` and the grey card.
   `--corners` comes from the patch centres of patches 1, 6, 24 and 19 in the viewing frame, mapped through the
   `ccm_chart.py` geometry (the clone's patch spacing differs; only the patch centres matter).
4. `CCM="..." ./configure_ccm.sh` on the live view; the result went into `CCM_DEFAULT` for ias1.

| Capture | Mean dE76 (18 colours), identity → CCM | Grey ramp (camera / target) | Flare estimate |
|---|---|---|---|
| Window behind the chart, room light | 28.5 → 9.4 | 0.82 .. 1.10 | 8.7 % |
| Side lamp, no flat field | 22.4 → 11.5 | 0.69 .. 1.20 | 23 % |
| **Side lamp, grey-card flat field** | **28.1 → 7.0** | **0.95 .. 1.10** | **6.8 %** |

The light on the chart varied 0.43 .. 1.0 from corner to centre; without the grey card the fit reads that as flare
and skews the matrix. Matrix (rows output R, G, B), noise gain R 2.52 G 1.66 B 2.64:

```
 2.2068 -1.2252  0.0184
-0.2674  1.6013 -0.3339
-0.2582 -1.1210  2.3792
```

Worst patches after the CCM: foliage 13.9, dark skin 13.2, blue 13.1, cyan 11.2; without measured values of this
print, camera and print error cannot be separated. The grey card did not quite cover the right-most patch column
(extrapolated there). The grey-card frame is not a lens-shading calibration: it mixes lamp fall-off with the
vignetting. The RPi IMX519 is not calibrated (identity). Captures: `M:\kria_isp_check\hw\ccm_cal5`.

Default look (`configure_ccm.sh` ias1, `v4l2_ar1335.sh`): this matrix, saturation 1.0, offsets 0, gamma 0.6. The
gamma also starts at 0.6 without scripts: `_build_scripts` kernel patch 0017 reads `d9isp,gamma-default = <6>` from
the IAS1 gamma node (on the KV260 2026-12-17: controls 6 after boot, RPi 10; soak `kv_p1_soak.sh 10 30` passed). A
black offset of -80 with saturation 1.2 looked better on the lit chart and was dropped the same day: in a dim room
the linear signal is only ~60 codes, so the offset removed R and B first and the picture turned green (means
R 14 G 46 B 26 of 255). Any black or flare offset has to follow the scene, not be fixed. The bitstream can carry the
matrix as reset value (`d9isp_ccm` `M_DEFAULT` / `O_DEFAULT` / `BYPASS_DEFAULT`, set for IAS1 by
`create_project.tcl` through `d9isp_top` `CCM_*_DEFAULT`), so the colours are right without software.
On the KV260 2026-12-17 (build `Kria-TRIPLE-CAM_ccm`, WNS +0.087 / WHS +0.010): right after boot, before any
script, the IAS1 CCM reads back the calibrated matrix (shadow and active `08D4 FB19 0013 FEEE 0668 FEAA FEF8 FB84
0984`), offsets 0, BYPASS 0; RPi identity. VCU encode and the chart look right in a lit room; soak
`kv_p1_soak.sh 10 30` passed (30.00 / 9.00 / 8.61 fps, I2C 3054/0, 30 cycles 0 failures, IAS1 bit 18 as before).
In a dark room AE runs into maximum exposure and gain and the picture turns dim, striped and tinted: that is the
sensor at its limit, not the matrix.
