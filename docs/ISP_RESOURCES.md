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
