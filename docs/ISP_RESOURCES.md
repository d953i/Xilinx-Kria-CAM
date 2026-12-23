# Resources: AMD cores vs our cores

## End of Phase 1: all video cores ours, IAS1 at 2 pixels per clock (2026-12-08)

`Kria-TRIPLE-CAM_p1b`: the create_project.tcl defaults since 2026-12-08 (every video core `own`, `ISP_PPC` 2, IAS0
scaler on the receiver's bus without `axis_subset_conv_ias0`), WNS +0.076 / WHS +0.010 ns, no critical warnings.
Routed, `report_utilization -hierarchical`; BRAM in RAMB36 tiles (a RAMB18 counts half).

| IAS1 stage (2 ppc, 400 MHz; writer 300 MHz) | LUT | FF | BRAM | URAM | DSP | at 4 ppc (table below): LUT / BRAM / URAM / DSP |
|---|---:|---:|---:|---:|---:|---|
| d9isp_csi2rx + D-PHY IP | 2434 | 3316 | 3 | 0 | 0 | 2486 / 3 / 0 / 0 |
| d9isp_demosaic | 1125 | 1839 | 0 | 2 | 0 | 1954 / 0 / 3 / 0 |
| d9isp_gamma | 272 | 477 | 1.5 | 0 | 0 | 398 / 3 / 0 / 0 |
| d9isp_scaler | 5298 | 6915 | 0 | 8 | 82 | 9499 / 0 / 8 / 164 |
| d9isp_frmbuf_wr | 2868 | 2619 | 6 | 0 | 0 | 3302 / 6 / 0 / 0 |
| d9isp_awb, d9isp_ae, d9isp_ccm, clock crossing | 5523 | 6492 | 0 | 0 | 22 | 6615 / 0 / 0 / 44 (with the AE_2 d9isp_ae) |
| **IAS1 pipeline** | **17520** | **21658** | **10.5** | **10** | **104** | 24254 / 12 / 11 / 208 |

Against the AMD cores at 4 ppc (45524 LUT, 52 BRAM, 21 URAM, 253 DSP, table below) the IAS1 pipeline now takes 62 %
fewer LUTs, a fifth of the block RAM and 59 % fewer DSPs, at twice the clock. Per camera: IAS1 hierarchy 21407 LUT
(with fb_interconnect 1788 and vpss_interconnect 2053) / 10.5 BRAM / 10 URAM / 104 DSP; IAS0 (own receiver, scaler
`IN422`, writer) 9824 / 10 / 5 / 68, was 10966 / 32.5 / 6 / 88 with AMD's VPSS; RPi IMX519 16660 / 10.5 / 10 / 104.
The whole design: 52207 LUT (45 %), 67190 FF, 35 BRAM (24 %), 25 URAM (39 %), 276 DSP (22 %); `Kria-TRIPLE-CAM_kae`
(4 ppc, AMD IAS0 scaler) had 60137 LUT, 59 BRAM, 27 URAM, 400 DSP. AMD IP left: PS, MIPI D-PHYs, clocking, resets,
AXI interconnect parts, one AXI4-Stream clock converter, AXI IIC, JTAG-to-AXI, slice / concat / constant glue.


Phase 2 on top of it: `d9isp_dpc` in both raw pipelines, its `isp_lite` interconnect and the raw receivers' larger line buffer
(`Kria-TRIPLE-CAM_dpc`, 2026-12-15, WNS +0.002 ns): 55126 LUT (47 %), 40 BRAM (28 %), 29 URAM (45 %), 280 DSP (22 %).

## Size round 2 (2026-12-21): writer strobes, BNR tables, rgba2nv12 FIFOs

`Kria-TRIPLE-CAM_plc5p_sz2` against `_plc5p_sz` (the same design with the smaller compositor), Vivado 2025.2.
Where the LUTs are, from the routed `_plc5p_sz` netlist (LUT cells per block, one raw pipeline): scaler 5.8k,
frame buffer writer 3.9k, AE 3.0k, AWB 2.1k, BNR 2.1k, sharpening 2.0k, DPC 2.0k, CSI-2 receiver 1.5k, CCM 1.2k,
demosaic 1.2k, LSC 0.8k, gamma 0.4k; rgba2nv12 2.4k.

| Module (synthesis) | LUT | FF | CARRY8 |
|---|---|---|---|
| d9isp IAS1 pipeline | 23370 -> 22625 | 30495 -> 30244 | 1376 -> 1289 |
| d9isp IMX519 pipeline | 23209 -> 22453 | 29989 -> 29738 | 1369 -> 1282 |
| d9isp_frmbuf_wr IAS0 | 2851 -> 2506 | 2623 | 180 -> 93 |
| rgba2nv12 | 1762 -> 1555 | 3315 -> 2544 | 82 |

Whole design, placed: 72939 -> 70886 LUT (60.5 %), 105453 -> 104260 FF, CARRY8 3593 -> 3332, CLB 97.85 -> 97.06 %,
BRAM / URAM / DSP unchanged; WNS +0.054 ns (was +0.071), WHS +0.010. On the KV260 2026-12-22 (Android): the tests of
the compositor build repeated (display modes, video plane, rgba2nv12 bit-exact, VCU, three cameras, 34 control
cases), BNR noise falls with its strength (9.2 / 8.7 / 7.8 at 0 / 128 / 255), 10 min soak + 30 start/stop cycles
without an underrun, CSI-2 error bit or failure.

- `d9isp_frmbuf_wr`: the byte strobes of a word from the line's byte count clamped to 0..16 (they were 16
  comparisons of the 19-bit count, three times per plane). Lesson: with the small counts (`pend_u`, `tot`) as
  separate byte-count wires Vivado no longer removed the gearbox registers a plane cannot use and the writer grew by
  470 LUT / 540 FF; the masks of those counts stay as they were written.
- `d9isp_bnr`: WEIGHT / SCALE in distributed RAM (docs/ISP_BNR.md).
- `rgba2nv12`: the two output FIFOs read through two stages with a load enable each (as the writer's plane FIFOs)
  instead of a 2-entry output buffer; the W skid buffer already registers the ready.

Looked at and left: scaler (tap selects over the ring of 8 lines and the FIR adder trees are what the filter is;
moving the sums into the DSPs needs a delay line per tap, no gain; done after all in round 4 with paired taps), DPC (the sort already shares each comparison),
register read-back multiplexers (about 1.1k LUT cells per raw pipeline over all blocks: possible with the
configuration registers in distributed RAM, a change in every block), AE (3.0k, 40-bit control arithmetic on a
sequential ALU already).

## Size round 3 (2026-12-22): rgba2nv12

`Kria-TRIPLE-CAM_plc5p_sz3` against `_plc5p_sz2`; only `rgba2nv12.v` changed. Same pixels out, same AXI behaviour,
same throughput (0.99 RGBA beats per clock).

| | LUT | FF | CARRY8 | BRAM | DSP |
|---|---|---|---|---|---|
| rgba2nv12 (synthesis) | 1555 -> 1233 (-21 %) | 2544 -> 2118 (-17 %) | 82 -> 67 | 7.5 -> 7 | 32 |
| Whole design, placed | 71003 -> 70582 | 104474 -> 104256 | 3332 -> 3317 | 99 -> 98.5 | 452 |

WNS +0.024 ns (was +0.054; the engine's clock +0.199), WHS +0.010.

- Packers: a 4-byte slot is loaded with its enable alone and the word goes into the FIFO a cycle later, from the
  register. Before, the new bytes were inserted in front of the FIFO: a 128-bit multiplexer per packer.
- Byte strobes: only a row's last beat is short, and how short follows from the width. Three strobe bits are made at
  the W output; the 16 strobes no longer travel through the FIFOs and the W skid buffer.
- Row addresses: the address runs on to the end of a row's data and the gap to the next row (stride - row bytes) is
  added by the same adder in two extra clocks per row. The row-base registers and their adders are gone (two
  49-bit registers and an adder in each of the three engines).
- Register read-back: the configuration registers read back from a 32 x 32 distributed RAM written along with them
  (the multiplexer over all registers was 180 LUTs). They read back as written; ID, CTRL, STATUS and CYCLES come
  from the logic. After a reset without a new bitstream the coefficients are the defaults again while their
  read-back keeps the last values written. The Linux driver reads ID, STATUS and CYCLES only.
- Y is packed at stage 6 (two delay stages less), the alpha bytes are dropped before the read FIFO (half a RAMB36),
  the counter of write bursts without a response is 6 bits and the engine holds back new bursts at 32.

Test bench (`zcu104_vcu/hdl/rgba2nv12/sim`, Verilator): the earlier cases and new ones for strides longer than the
rows on both sides, short last beats, a row that starts just before a 4 KB boundary, writes that lag or are held and
then released, slow write responses, register read-back: all pass; 15 of 15 injected faults in the changed code fail.

On the KV260 (AOSP17, bitstream `plc,2026-12-22,09:50`), the same tests before and after:

- `r2n_test` against the CPU reference, every Y / UV byte and the padding bytes, RGBA and BGRA: 1280x720, 1920x1080,
  3840x2160, 4096x2160, 1080x2400, 36x8, 44x8, 200x6, 272x8, 1364x768, 68x4096 (all four last-beat lengths, strides
  longer than the rows): 22 of 22 exact, before and after. Engine time unchanged: 720p 0.98 ms, 1080p 2.21 ms,
  4K 8.82 ms. Loops of 2000 x 1080p, 400 x 4K and 20000 x 44x8 conversions: exact at the end.
- Screen recording (the encoder's input goes through the engine): 20 s of 720p with the notification shade moving,
  628 frames, the picture is right.
- The design's other tests as before: 12 display modes with 0 underruns and 0 AXI errors, 720p60 video on an NV12
  plane, both VCU decoders, three cameras (26.5 / 60.1 / 30.0 fps), UI frame rates; soak of 10 minutes and 30
  start / stop cycles: 0 underruns, 0 AXI errors, 0 failed cycles. `report_cdc` as in the build before.
- Not checked on the board: register read-back (the Android kernel has no /dev/mem; test bench only).

## Size round 4 (2026-12-22): scaler filters in DSPs, IAS0 without the PL scaler, one 333 MHz clock

`Kria-TRIPLE-CAM_plc5p_333b` against `_plc5p_sz3`. Three changes in one build:

- `d9isp_scaler_fir6` (ISP_SCALER.md): the six taps as three DSP pairs (the second DSP of a pair adds its product
  to the first one's) and one 3-operand add in LUTs, instead of six multipliers and an adder tree in LUTs.
  Bit-exact, latency 8 as before (`_plc5p_333` had the add in a seventh DSP and wrong filters, see the end).
  The scaler alone at 2 ppc: 5712 -> 3984 LUT, 8632 -> 6496 FF, 84 -> 96 DSP. (Round 2 had left this: "needs a
  delay line per tap, no gain". With the taps paired only the odd tap's operands wait, one clock.)
- `SCALER0 none` (the default with `KV260_PLC`): IAS0 has no PL scaler, the AP1302 scales and the writer takes the
  receiver's YUV 4:2:2 (`IN422`, ISP_FRMBUF.md).
- All three pipelines on the 333.333 MHz writer clock (ISP_PLAN.md, Design decisions): no 400 MHz clock, no
  stream crossing in front of the IAS1 writer, no AXI clock converters on HPC0, the IAS0 writer's registers on
  `vcu_lite_ic`; `vpss_interconnect` and HPM0_FPD are gone.

| Module (synthesis, d9isp of `_plc5p_333`) | LUT | FF | CARRY8 | DSP |
|---|---|---|---|---|
| d9isp IAS1 pipeline | 22625 -> 20820 | 30244 -> 27979 | 1289 -> 1012 | 148 -> 160 |
| d9isp IMX519 pipeline | 22453 -> 20799 | 29738 -> 27915 | 1282 -> 1012 | 148 -> 160 |
| d9isp_frmbuf_wr IAS0 (`IN422`) | 2506 -> 1735 | 2623 -> 1960 | 93 -> 63 | 0 |
| IAS0 scaler, `vpss_interconnect`, two HPC0 clock converters | gone | | | 68 -> 0 |

| Whole design, placed | `_sz3` | `_333` (wrong filters) | `_333b` | `_333b` - `_sz3` |
|---|---|---|---|---|
| LUT | 70458 (60.2 %) | 59422 (50.7 %) | 60136 (51.4 %) | -10322 |
| FF | 103782 | 88013 | 90657 | -13125 |
| CARRY8 | 3317 | 2370 | 2466 | -851 |
| CLB | 14063 (96.1 %) | 12864 (87.9 %) | 13042 (89.1 %) | -1021 |
| BRAM tiles | 98.5 | 95.5 | 95.5 | -3 |
| URAM | 43 | 38 | 38 | -5 |
| DSP | 452 | 408 | 384 | -68 |

Timing of `_333b`: WNS +0.007 ns on the 333.333 MHz clock (no extra uncertainty on this clock), +0.729 ns on the
200 MHz register clock, WHS +0.010 ns, no failing endpoint; 0 critical warnings (`_333`: +0.022 ns). The
cancelled intermediate build `_plc5p_sz4` (the first two changes, clocks as before) placed at 61329 LUT / 91239 FF:
the clock change itself is 1.9k LUT and 3.2k FF, and no CLBs (the placer spreads).

Sims (Verilator + cocotb): the old and the new filter side by side on random taps and coefficients (10 and 8 bit,
2 M clocks) equal; scaler 58 tests, writer with `IN422` 14 of 14, d9isp_top in the new clock arrangement
(`ISP_TOP_CFG=fb`) 4 of 4 at 2 and 4 ppc, and with the writer's register crossing taken out 3 of them fail.
On the KV260 (2026-12-22): `_plc5p_333` ran, with **wrong filters** in both d9ISP scalers. Frame rates, soak (10 min and
30 start/stop cycles), compositor, rgba2nv12 and VCU passed, but the last 4 input pixels of every line were stale, and
the whole picture was filtered with taps 2 and 3 one clock early. `use_dsp` stood on the filter module: Vivado 2025.2
put the final add into a seventh DSP and lost the register of the middle pair. The RTL is right, so no RTL simulation
showed it, and the frame rate tests do not look at pixels. Fix: `use_dsp` only on the products and pair sums, the final
add kept in LUTs; `sim/isp/fir6_net.tcl` compares the synthesized filter with the RTL (fails on the old filter, passes
on the new one at 10 and 8 bits).

`_plc5p_333b` (corrected, 2026-12-22, kernel #37): all 24 filters in the netlist have 6 DSPs and their three sum
registers. IMX519 test patterns with every block but the scaler bypassed: colour bars and noise at 1280x720 (RGB, NV12),
1440x1080 and 1920x1080 are the same in every byte as on `_sz3`. At 3840x2160 `_333b` equals the scaler model within
the rounding of the 8-bit reference frame (largest difference 1.5 of 255 over the whole noise frame; the old filter
fault would differ in 97 % of the pixels), and `_sz3` does not: its RPi scaler had 2 ppc x 200 MHz = 400 Mpixel/s, 4K
at 60 fps needs about 500, so it lost source lines (from line 46 of the frame on) while still delivering 60 frames/s.
At 333 MHz it has 667 Mpixel/s. So before this build the RPi camera's 3840x2160 at 60 fps was not a right picture.
No stale pixels at the right edge of either camera. Soak (10 min, three cameras + video playback): IAS1 17992 / RPi
36037 / IAS0 17964 frames, 30.01 / 60.07 / 30.00 fps, 0 underruns, 0 AXI errors; 30 start/stop cycles, 0 failed. 13 MP
IAS1 29.9 fps, stray-write check (memcanary) 0 events, rgba2nv12 22 of 22, all display modes and the VCU decoder pass.

## IAS1 pipeline, placed and routed, 4 pixels per clock (2026-12-08)

Same settings on both sides: 4 ppc, 4K-UHD, 5120-pixel lines (`ISP_MAX_COLS`), 10 bits to the writer, writer clock
300 MHz; `report_utilization -hierarchical` of the routed designs. AMD: `Kria-IAS-AR1335_amdref` (CSI_RX, DEMOSAIC,
GAMMA, SCALER, FRMBUF amd; cores at 200 MHz, WNS +0.039 ns). Ours: the IAS1 pipeline of `Kria-TRIPLE-CAM` (cores at
400 MHz, WNS +0.037 ns). BRAM in RAMB36 tiles.

| Stage | AMD core | LUT | FF | BRAM | URAM | DSP | Our core | LUT | FF | BRAM | URAM | DSP | LUT |
|---|---|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|
| CSI-2 RX (incl. D-PHY) | MIPI CSI-2 RX Subsystem | 3015 | 4347 | 0 | 1 | 0 | d9isp_csi2rx + D-PHY IP | 2486 | 3355 | 3 | 0 | 0 | -18 % |
| Demosaic (+ RAW10 remap) | v_demosaic | 11679 | 13648 | 18 | 8 | 32 | d9isp_demosaic | 1954 | 3296 | 0 | 3 | 0 | -83 % |
| Gamma LUT | v_gamma_lut | 1128 | 1545 | 9 | 0 | 0 | d9isp_gamma | 398 | 777 | 3 | 0 | 0 | -65 % |
| Scaler + CSC | v_proc_ss (scaler) | 8974 | 9245 | 9 | 12 | 176 | d9isp_scaler | 9499 | 12821 | 0 | 8 | 164 | +6 % |
| Frame buffer writer | v_frmbuf_wr | 13583 | 20777 | 16 | 0 | 1 | d9isp_frmbuf_wr | 3302 | 2895 | 6 | 0 | 0 | -76 % |
| **Replaced cores** | | **38379** | **49562** | **52** | **21** | **209** | | **17639** | **23144** | **12** | **11** | **164** | **-54 %** |
| AWB, AE, CCM, clock crossing (ours in both) | | 7145 | 8295 | 0 | 0 | 44 | | 7343 | 8646 | 0 | 0 | 44 | +3 % |
| **IAS1 pipeline** | | **45524** | **57857** | **52** | **21** | **253** | | **24982** | **31790** | **12** | **11** | **208** | **-45 %** |

The own pipeline also runs at twice the clock (400 MHz). Per camera in `Kria-TRIPLE-CAM` (61.5k LUT, 59 BRAM,
27 URAM, 400 DSP in all): IAS1 24982 LUT / 12 BRAM / 11 URAM / 208 DSP, IAS0 (AP1302: CSI-2 RX, AMD VPSS, own
writer) 10966 / 32.5 / 6 / 88, RPi IMX519 (own cores, 2 ppc) 17361 / 10.5 / 10 / 104, shared interconnects and PS
glue 8217 LUT / 4 BRAM.

Same day, with the AE's sensor I2C moved to Linux (`d9isp_ae` "AE_2" posts sensor requests, `Kria-TRIPLE-CAM_kae`, WNS
+0.043 ns; ISP_AE_AWB.md): `isp_ae_0` 3270 -> 2542 LUT, 3306 -> 2577 FF; `isp_ae_rpi` 3033 -> 2336 LUT, 3073 -> 2381
FF; `isp_i2c_arb` gone; the whole design 61526 -> 60137 LUT. The IAS1 pipeline is then 24254 LUT, -47 % against
the AMD cores.

## Earlier per-core synthesis numbers (2026-12-06)

Out-of-context synthesis utilization (`*_utilization_synth.rpt` of each core's run) from the DUAL-AR1335 4K-UHD
builds of 2026-12-06 (Vivado 2025.2, xck26-sfvc784-2LV-c): `Kria-DUAL-AR1335` (AMD CSI-2 RX Subsystem),
`Kria-DUAL-AR1335_csi2` (CSI_RX own), `Kria-DUAL-AR1335_dmsc` (DEMOSAIC own). The VPSS CSC comes from the
IAS-AR1335 build of 2026-12-05, the last one that had it. All cores 2 pixels per clock. BRAM in RAMB36 tiles.
Device: 117120 LUT, 234240 FF, 144 BRAM tiles, 64 URAM, 1248 DSP.

## Replaced cores

| Function | AMD core | LUT | LUTRAM | FF | BRAM | URAM | DSP | Our core | LUT | LUTRAM | FF | BRAM | URAM | DSP |
|---|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|
| CSI-2 RX controller, IAS1 (RAW10) | MIPI CSI-2 RX Subsystem: rx + video format bridge + reset sync | 2534 | 74 | 4604 | 0 | 1 | 0 | d9isp_csi2rx (DT 0x2B) | 1257 | 76 | 1574 | 3 | 0 | 0 |
| CSI-2 RX controller, IAS0 (YUV422) | same | 2458 | 74 | 4412 | 0 | 1 | 0 | d9isp_csi2rx (DT 0x1E) | 1213 | 88 | 1637 | 4 | 0 | 0 |
| Demosaic + RAW10 bit remap | v_demosaic (10 bit, MAX_COLS 4224) + axis_subset_converter | 7576 | 519 | 10247 | 12 | 4 | 16 | d9isp_demosaic | 1119 | 99 | 1839 | 0 | 2 | 0 |
| Colour correction | v_proc_ss CSC only (8 bit) | 1516 | 97 | 1463 | 0 | 0 | 24 | d9isp_ccm (10 bit) | 1200 | 133 | 1746 | 0 | 0 | 18 |
| **Total** | | **14084** | **764** | **20726** | **12** | **6** | **40** | | **4789** | **396** | **6796** | **7** | **2** | **18** |

Our cores take 34 % of the LUTs, 33 % of the FFs and 45 % of the DSPs, with 5 fewer BRAM tiles and 4 fewer
URAMs: 9295 LUTs (7.9 % of the device), 13930 FFs (5.9 %) and 22 DSPs freed. They hold the 450 MHz video clock out of context (CSI-2 video side +0.185 ns,
demosaic +0.112 ns, CCM +0.174 ns; byte side 200 MHz +0.849 ns), where the AMD cores fail (v_demosaic -0.50 ns
at 450 MHz, CSI-2 RX line buffer URAM limited to 404 MHz; docs/ISP_CLOCK_450.md).

Shared by both CSI-2 variants (same AMD MIPI D-PHY IP, not in the totals):

| Part | AMD subsystem | Own hierarchy |
|---|---|---|
| MIPI D-PHY, IAS1 / IAS0 | 2238 LUT 3850 FF / 2344 LUT 3904 FF | same IP, same numbers |
| AXI-Lite crossbar (controller + D-PHY registers), each | 341 LUT, 1 LUTRAM, 464 FF | 161 LUT, 162 FF |

## 4 pixels per clock (400 / 200 MHz builds)

Synthesis, `Kria-DUAL-AR1335_400` (AMD gamma) and `Kria-DUAL-AR1335_gamma` (GAMMA own), both DUAL-AR1335 4K-UHD,
ISP_PPC 4, 2026-12-06:

| Function | AMD core | LUT | LUTRAM | FF | BRAM | URAM | DSP | Our core | LUT | LUTRAM | FF | BRAM | URAM | DSP |
|---|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|
| Gamma LUT + 10 -> 8 bit cut | v_gamma_lut (10 bit) + axis_subset_converter (wiring only) | 1153 | 144 | 1555 | 9 | 0 | 0 | d9isp_gamma | 353 | 58 | 727 | 3 | 0 | 0 |
| Scaler + RGB -> YUV 4:4:4 (10 bit) | v_proc_ss scaler only (vsc + hsc + FIFO + register slice + SmartConnect + reset GPIO), `Kria-DUAL-AR1335_i2c` | 9320 | 1203 | 9379 | 9 | 12 | 176 | d9isp_scaler (placed, out of context) | 9092 | 93 | 12473 | 0 | 8 | 164 |

d9isp_gamma holds 400 MHz alone (+0.465 ns placed and routed, docs/ISP_GAMMA.md); v_gamma_lut runs at 200 MHz.
d9isp_scaler runs at 400 MHz in the design (+0.033 ns, docs/ISP_SCALER.md); the VPSS at 200 MHz. At 2 ppc d9isp_scaler
is 5382 LUT (55 LUTRAM), 6661 FF, 8 URAM, 82 DSP.

10 bits up to the frame buffer writer (`ISP_8BIT_AT writer`: d9isp_gamma OUT_BPC 10, v_proc_ss scaler and
v_frmbuf_wr 10-bit with RGBX10), whole design placed, `Kria-DUAL-AR1335_gamma` -> `Kria-DUAL-AR1335_10bit`:
58087 -> 58538 LUT, 101.5 -> 69.5 BRAM tiles, 9 -> 21 URAM, 310 DSP both. Vivado puts the 10-bit scaler line
buffers into UltraRAM, so the change frees 32 block RAM tiles.

## Our cores without an AMD counterpart

| Core | LUT | LUTRAM | FF | BRAM | URAM | DSP |
|---|---:|---:|---:|---:|---:|---:|
| d9isp_awb (auto white balance: statistics + gains) | 1794 | 61 | 2057 | 0 | 0 | 2 |
| d9isp_ae (auto exposure + sensor I2C sequencer; the I2C moved to Linux on 2026-12-08, see the top section) | 2484 | 61 | 2630 | 0 | 0 | 2 |

## AMD cores still in the IAS1 pipeline

| Core | LUT | LUTRAM | FF | BRAM | URAM | DSP |
|---|---:|---:|---:|---:|---:|---:|
| v_gamma_lut (10 bit; replaced by d9isp_gamma with GAMMA own, see above) | 916 | 121 | 974 | 6 | 0 | 0 |
| v_proc_ss scaler (hsc + vsc + FIFO + SmartConnect + glue) | 6117 | 975 | 7314 | 22.5 | 6 | 88 |
| v_frmbuf_wr | 8728 | 530 | 11665 | 12 | 0 | 1 |

(The IAS0 pipeline has its own scaler and frame buffer writer of the same kind.)

Notes: synthesis estimates, not placed numbers. The IAS1 subsystem's reset-sync sub-core and the scaler's
`rst_axis` came from the IP cache without a report; the IAS0 reset sync (19 LUT, 1 LUTRAM, 40 FF) stands in for
the first, the second is a few flip-flops. Placement adds a few % of FFs for replication and moves some LUTs.
The d9isp_ccm figures are after the 450 MHz rework (before it: 1030 LUT, 1547 FF). The CSI-2 controllers
buffer lines in BRAM (3-4 RAMB36, a 4208-pixel RAW10 line and more) where the subsystem uses one URAM.
