# Video pipeline at 450 MHz (branch feature/isp-450mhz)

> **Superseded clocking (2026-12-06):** the design now uses 400 / 200 MHz from one MMCM (`ISP_CLK_MHZ`,
> `AXI_CLK_MHZ`) with 4 pixels per clock in IAS1 (`ISP_PPC`); only the own IAS1 cores run at 400 MHz, everything
> AXI memory mapped and the AMD video cores at 200 MHz. See ISP_PLAN.md, "Design decisions". The analysis below
> (why the AMD cores fail at 400-450 MHz) still holds.

## What the branch changes

`create_project.tcl` has a new setting `ISP_CLK_MHZ` (default 450 on this branch, 300 = the single-clock design
of main). With any value other than 300 a second MMCM (`isp_clk`, from pl_clk0) and a reset synchronised to it
(`ISP/isp_hs_reset`) drive every block of the video pipelines: both CSI-2 RX video sides, d9isp_awb, d9isp_ae,
v_demosaic, d9isp_ccm, v_gamma_lut, both v_proc_ss, both v_frmbuf_wr, the AXI-Stream subset converters, and the
pipeline-side ports of `vpss_interconnect` (M00..M08) and `fb_interconnect` (S00, S01). The PS ports HPM0 and HPC0
and the two interconnect crossbars stay at 300 MHz; the interconnects carry the clock crossing. `d9isp_ae` gets
`CLK_HZ` from the setting (I2C timing). `build_project.tcl` takes the clock as a fourth argument:

    vivado -mode batch -source scripts/build_project.tcl -tclargs DUAL-AR1335 4K-UHD _450 450

## Result (2026-12-06, DUAL-AR1335 4K-UHD, Vivado 2025.2, xck26 -2LV)

| | WNS | TNS | failing / total endpoints |
|---|---|---|---|
| 450 MHz pipeline clock | **-0.498 ns** | -3100 ns | 19261 / 187816 |
| 300 MHz (crossbars, PS ports) | +0.092 | 0 | 0 |
| 450 -> 300 / 300 -> 450 | +1.446 / +2.656 | 0 | 0 |
| hold | +0.006 | 0 | 0 |
| pulse width | **-0.249 ns** | | 2 (URAM in the CSI-2 RX) |

The clock split itself works (crossings met, skew -0.016 ns, uncertainty 0.064 ns); what fails is the logic in
the 450 MHz domain. Nearly every block ends at the same -0.45..-0.50 ns: the paths are short (2 logic levels
on average, 0.5-0.8 ns logic, 1.3-1.6 ns route), the tools spread the effort over all of them.

| Block (failing endpoints) | Worst | Typical failing path |
|---|---|---|
| v_frmbuf_wr IAS1 + IAS0 (4444 + 4290) | -0.496 | BRAM FIFO write enables, pixel muxes in MultiPixStream2Bytes |
| v_demosaic (2813) | -0.498 | adder (3 CARRY8) into a line buffer BRAM address |
| v_proc_ss IAS1 + IAS0 (2185 + 2398) | -0.497 | line buffer write enables (vcresampler), scaler phase RAM enables |
| d9isp_ccm (750 + 148 reset) | -0.452 | coefficient register into the DSP pre-adder/multiplier (no A/B input register) |
| d9isp_ae (676) | -0.495 | `c_period -> per_eff -> fst` (10 levels), FSM datapath |
| d9isp_awb (417 + 145 reset/input) | -0.472 | 40-bit statistics accumulator (6 CARRY8); CSI-2 RX data into the stats reset pin |
| CSI-2 RX IAS1 + IAS0 (268 + 280) | -0.492 | inside the encrypted core; line buffer URAM |
| v_gamma_lut (242 + 56 AXI) | -0.495 | AXI-side LUT BRAM (no output register) into the datapath LUT BRAM |
| resets, AXI-Lite | -0.36 | `isp_hs_reset` fanout (0 levels, 1.9 ns route); interconnect M ports into HLS control registers |

### Hard limits in the AMD IP

- **CSI-2 RX line buffer**: one URAM288 runs without its output register; its minimum period is 2.471 ns
  (404 MHz, DS925 UltraRAM FMAX_NOPIPELINE at 0.72 V). Inside the encrypted core, so the CSI-2 RX video side
  cannot run at 450 MHz on -2LV whatever the placement.
- **HLS video cores** (v_demosaic, v_gamma_lut, v_proc_ss, v_frmbuf_wr: ~16400 of the 19261 endpoints) are
  pre-generated HLS RTL scheduled for ~300 MHz: 2-5 logic levels into BRAM address/WE/DIN, BRAM outputs used
  without the output register (-2LV block RAM clock-to-out 1.46 ns of the 2.222 ns period). Not changeable here.

### Our blocks

Out of context at 450 MHz (PPC 2, BPC 10), before / after the fixes on this branch:

| | before | after | change |
|---|---|---|---|
| d9isp_ccm | +0.164 | - | (met alone; fails in the full design, see below) |
| d9isp_awb | -0.093 (21) | -0.043 (4) | per-beat colour sums registered before the 40-bit accumulators |
| d9isp_ae | -0.226 (15) | -0.129 (40) | `per_eff - 1` registered for the period compare |

The cocotb suite (9 tests) passes with PPC 1, 2 and 4 after both changes. Still open after the 450 MHz build
(the first two and the resets are done for the 400 MHz build below):

- d9isp_ccm: the coefficient should enter the DSP through its B input register.
- d9isp_awb: statistics from a registered copy of the input beat (the black-level compare now maps to the reset
  pin of `s1_px`, straight from the CSI-2 RX output); the stall (`skid_v`) fanout into the DSP register
  reset/enable in d9isp_px_gain; the divider's CE compare in d9isp_seq_alu.
- d9isp_ae: the per-frame FSM (one operation per state) has a long tail of ~2.3 ns paths (`e_next -> lines_new`
  clamp, `lines_wr` CE, I2C timer CE, ALU result into `g_tot`); a half-rate clock enable for the FSM and the ALU
  with multicycle constraints, or the control part on the 300 MHz clock with the statistics crossed over.
- Resets: a local reset register per block (`max_fanout`) instead of one `isp_hs_reset` output across the die.
- AXI-Lite: register slices on the `vpss_interconnect` M ports.

## 400 MHz with the custom-core fixes (2026-12-06)

Fixes in our cores for this build (cocotb: isp 9/9 at PPC 1, 2, 4; ccm 8/8 at PPC 1, 2, 4 BPC 10 and PPC 2 BPC 8):

- d9isp_awb: per-beat colour sums registered before the 40-bit accumulators; statistics start from a registered
  copy of the input beat (stage 0).
- d9isp_ae: `per_eff - 1` registered for the period compare.
- d9isp_ccm: one coefficient register set per pixel lane, so each sits in its DSP's B input register (0 coefficient
  flops left in the fabric).
- d9isp_ccm, d9isp_awb, d9isp_ae: reset registered locally and replicated (`max_fanout = 50`).

Out of context at 400 MHz all three meet: d9isp_ccm +0.303, d9isp_awb +0.089, d9isp_ae +0.059 ns.

Full design (`build_project.tcl ... _400 400`):

| | WNS | TNS | failing / total endpoints |
|---|---|---|---|
| 400 MHz pipeline clock | **-0.388 ns** | -804 ns | 7134 / 184206 (450 MHz: 19261) |
| 300 MHz | +0.060 | 0 | 0 |
| hold / pulse width | +0.010 / +0.029 | 0 | 0 (CSI-2 RX URAM now inside its 404 MHz) |

| Block (failing endpoints) | Worst | Typical failing path |
|---|---|---|
| v_frmbuf_wr IAS1 + IAS0 (1783 + 2182) | -0.388 | FIFO full flags, BRAM write enables (5 levels, 78 % route) |
| v_proc_ss IAS1 + IAS0 (1148 + 1097) | -0.382 | AXI-side coefficient RAM -> filter coefficient RAM; vertical scaler 32-bit offset adder (6 CARRY8) |
| v_gamma_lut (136) | -0.362 | AXI-side LUT BRAM (clock-to-out 1.5 ns) -> datapath LUT BRAM |
| v_demosaic (332) | -0.308 | adder into a line buffer BRAM address |
| fb_interconnect <-> frame buffers (~200) | -0.193 | AXI clock converter <-> m_axi of v_frmbuf_wr, route |
| CSI-2 RX IAS1 + IAS0 (28 + 45) | -0.164 | inside the core, URAM clock-to-out |
| d9isp_ae (75) | -0.233 | I2C sequencer: timer compare with the `c_tq` setting into the state CE (6 levels) |
| d9isp_ccm (40) | -0.134 | skid buffer valid and downstream tready into the CE / B input of all 18 DSPs (1.8 ns route) |
| d9isp_awb (31) | -0.176 | CSI-2 RX `sof` -> frame-start gain select -> DSP input (through the pass-through skid buffer) |

The AMD cores hold ~6700 of the 7134 endpoints and still miss by 0.31-0.39 ns, so 400 MHz does not close with
them. What is left in our cores comes from the AXI-Stream handshake: the skid buffers in d9isp_px_gain and
d9isp_ccm pass data through combinationally when not stalled (upstream data and the frame-start gain select go
straight into DSP input/reset pins of the next block), and the downstream tready drives one clock enable for the
whole pipeline. A fully registered input slice plus a free-running pipeline with a small output FIFO (input
accepted against free FIFO entries instead of a pipeline-wide CE) would remove both; the I2C timer compare needs
a pre-decoded terminal count.

## Open-source CSI-2 receivers (survey 2026-12-06)

The 404 MHz limit sits in the CSI-2 RX controller (its line buffer URAM), not in the D-PHY. Verilog/SystemVerilog
receivers on GitHub, checked against what this design needs (UltraScale+ HP bank 66, 4 lanes, 1104 Mb/s RAW10 on
IAS1, 896 Mb/s YUV422 from the AP1302 on IAS0, AXI4-Stream video with TUSER SOF / TLAST EOL, 2 pixels per clock,
licence compatible with this repo; then LGPL-2.1, since 2026-12-08 CERN-OHL-S-2.0 or commercial, which leaves
permissive licences only):

| Repo | Licence | PHY | Lanes | Packet layer | Fit |
|---|---|---|---|---|---|
| stevenbell/csirx (Verilog) | LGPL-3.0 | none: takes the PPI of AMD's MIPI D-PHY IP | 2 | header ECC, packet FSM, RAW10, AXI-Lite, 64-bit AXIS (no TUSER), unit tests | architecture fits best (keeps the D-PHY and its solved bank-66 PLL sharing); 2 lanes, IMX219 only |
| aquaxis/aq_mipi_csi2rx_ultrascaleplus (Verilog) | MIT | UltraScale+ native: IBUFDS_DPHY (MIPI_DPHY_DCI), IDELAYE3, ISERDESE3 1:8, BUFGCE_DIV | 2 | ECC generated but not checked, no CRC, RAW10 unpack, 32-bit AXIS | the only UltraScale+ PHY; minimal, no docs; component-mode rate at 1104 Mb/s on -2LV unverified |
| hellgate202/csi2_rx (SV) | GPL-3.0 | 7-series (IDELAYE2, ISERDESE2, BUFIO/BUFR) | 2 tested (Zybo Z7 + PCAM-5C), 4 in TB | header ECC with correction, CRC, RAW10 gearbox, AXI4-Stream video, CSR, statistics | most complete packet layer; GPL-3.0 would make the bitstream GPL; PHY needs porting |
| hdl-util/mipi-csi-2 (SV) | MIT / Apache-2.0 | fabric flops on the forwarded clock (MAX10, ~400 Mb/s) | 1, 2, 4 | no RAW10, no ECC, no CRC | not usable at 1.1 Gb/s |
| circuitvalley (Verilog, CrossLink-NX) | none (all rights reserved) | Lattice hard D-PHY | 4 | lane/byte aligners, RAW10/12, product-tested | not usable without the author's permission |
| gatecat/CSI2Rx | MIT | 7-series | 4 | 4K reference design | VHDL |

None is a drop-in for 4 lanes at 1.1 Gb/s. Best fit: keep AMD's MIPI D-PHY IP (already in the design, both
cameras verified) and replace only the CSI-2 controller with a PPI-based packet layer, as stevenbell/csirx does;
it has to grow to 4 lanes, YUV422, TUSER SOF and 2 pixels per clock. aquaxis is the reference if the D-PHY
should go as well.

## Proposal

1. **For more pixels per second, stay at 300 MHz and widen to 4 pixels per clock.** CSI-2 RX, v_demosaic,
   v_gamma_lut, v_proc_ss and v_frmbuf_wr all support 4 PPC, and d9isp_awb / d9isp_ae / d9isp_ccm are parameterised
   and simulated for PPC 4. 4 PPC at 300 MHz is 1.2 Gpixel/s, against 900 Mpixel/s for 2 PPC at 450 MHz, with
   every block inside its -2LV limits. (The IAS1 sensor delivers at most 4 lanes x 1104 Mbit/s / 10 bit =
   442 Mpixel/s, which 2 PPC at 300 MHz already covers.)
2. **Keep the CSI-2 RX video sides and the whole IAS0/AP1302 pipeline at 300 MHz** in any case (404 MHz URAM
   limit; the AP1302 pipeline needs no more), with an AXI-Stream clock converter after the IAS1 receiver if the
   ISP runs faster.
3. **If 450 MHz itself is the goal** (e.g. 1 PPC at 450 instead of 2 PPC at 300 to save logic), the four HLS
   cores have to be replaced: own RTL, or Vitis Vision library kernels synthesised for 450 MHz with registered
   RAM outputs. Plus the open items for our blocks above.
   Done so far: the CSI-2 controller (`d9isp_csi2rx`, docs/ISP_CSI2RX.md: byte side 200 MHz, video side 450 MHz
   out of context) and the demosaic with the RAW10 bit remap (`d9isp_demosaic`, docs/ISP_DEMOSAIC.md: 450 MHz
   +0.112 ns, 500 MHz +0.081 ns out of context). Left: v_gamma_lut, v_proc_ss, v_frmbuf_wr.
4. The ceiling of the current IP set: at 400 MHz the AMD cores still miss by up to 0.39 ns (paths up to
   ~2.9 ns), so it lies around 330-350 MHz on -2LV; a 350 MHz build would pin it down.

Analysis tools (not in the repo): `timing_blocks.tcl` groups the failing paths of a routed checkpoint by block
and clock pair; the OOC script builds d9isp_ccm/d9isp_awb/d9isp_ae alone at a given period.
