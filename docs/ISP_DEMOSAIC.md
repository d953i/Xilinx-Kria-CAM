# d9isp_demosaic: bit remap + Bayer demosaic in one core

`sources/isp/d9isp_demosaic.v` replaces `axis_subset_conv0` (RAW10 bit remap) and AMD's `v_demosaic` in the
IAS1 AR1335 pipeline (IAS-AR1335, DUAL-AR1335). It was written for the 450 MHz video clock
(branch `feature/isp-450mhz`, docs/ISP_CLOCK_450.md), where v_demosaic is one of the AMD HLS cores that fail.

| | v_demosaic + axis_subset_conv0 | d9isp_demosaic |
|---|---|---|
| Algorithm | AMD HLS (PG286) | Malvar-He-Cutler 5x5, gradient corrected |
| Fmax on the -2LV K26, alone | fails at 450 MHz in the full design | 450 MHz +0.112 ns, 500 MHz +0.081 ns (out of context) |
| Resources (4K, 2 ppc, 10 bit, synthesis in the DUAL-AR1335 build) | 7576 LUT, 10247 FF, 12 BRAM tiles, 4 URAM, 16 DSP | 1119 LUT, 1839 FF, 2 URAM, 0 BRAM, 0 DSP |
| Registers | v_demosaic | v_demosaic (same Linux driver, device tree node and address) |

## Use

`create_project.tcl` setting `DEMOSAIC` (`amd` default, `own`), or the 6th argument of `build_project.tcl`:

    vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _dmsc 300 own own

With `own` the block design gets `d9isp_demosaic` as a module reference under the name `v_demosaic_0`, at
0xA0000000 (64K), with the same interrupt input of the PS concat and the same reset (EMIO GPIO 3, `xlslice_3`).
`axis_subset_conv0` is removed: the demosaic takes the stream from `isp_ae_0` (or the CSI-2 receiver when
AE_AWB is 0). Nothing changes in Linux: the xilinx-demosaic driver, `xlnx,v-demosaic` node, `reset-gpios` and
media pipeline stay as they are.

Parameters, set by create_project.tcl from ISP_PPC, ISP_MAX_COLS and ISP_10BIT:

| Parameter | Value (4K-UHD build) | Meaning |
|---|---|---|
| PPC | ISP_PPC: 4 (FullHD: 1) | pixels per beat (1, 2 or 4) |
| IN_BPC | 10 | input bits per pixel |
| BPC | 10 (8 with ISP_10BIT 0) | bits per component used and output: the remap takes the BPC MSBs |
| MAX_COLS | ISP_MAX_COLS: 5120 (module default too) | longest line; 16 MP sensors have 4656 pixels |
| IN_TDATA_W, TDATA_W | 40, 120 at 4 ppc (24, 64 at 2 ppc) | must be set with PPC/BPC (block designs do not re-derive them) |
| TUSER_W, TDEST_W | 1, 10 | input side (TDEST ignored) |
| BAYER_DEFAULT | 1 | GRBG until the driver writes INPUT_BAYER_FORMAT |
| URAM | 1 | line buffer in UltraRAM (0: block RAM): 2 URAM at 2 ppc, 3 at 4 ppc (160-bit words) |

The device tree must carry the same line length: `xlnx,max-width = <5120>` on the demosaic node.

## Streams

- Input: pixel k in `TDATA[k*IN_BPC +: IN_BPC]` (the CSI-2 RX / d9isp_ae layout), TUSER[0] = SOF, TLAST = EOL.
- Output: pixel k = {R, B, G} in `TDATA[3k*BPC +: 3*BPC]` (G in the low bits, as v_demosaic, d9isp_ccm and
  v_gamma_lut expect), TUSER[0] = SOF, TLAST = EOL; TKEEP/TSTRB all ones, TID/TDEST 0 (as v_demosaic).
- The output lags the input by two rows. After HEIGHT input rows the two last output rows are made from the
  line buffer at once; if the next SOF arrives before HEIGHT rows (or HEIGHT is 0), that SOF triggers them.
  Rows beyond HEIGHT and beats before the first SOF are dropped. An SOF in the middle of a line ends the frame
  (garbage out, no hang).
- Lines end at TLAST (WIDTH is stored only); all lines of a frame must have the same length, at least 8 beats.
  HEIGHT at least 4 rows.

## Algorithm

Malvar, He, Cutler, "High-quality linear interpolation for demosaicing of Bayer-patterned color images"
(ICASSP 2004): bilinear interpolation plus a correction from the Laplacian of the centre colour. Weights x16,
`+8` and `>> 4` (round half up, floor for negatives), clamped to 0..2^BPC-1:

| Output | Kernel (x16) |
|---|---|
| G at R or B | 8C + 4(N1+S1+W1+E1) - 2(N2+S2+W2+E2) |
| R/B at G, that colour left/right | 10C + 8(W1+E1) - 2(W2+E2) - 2(NW+NE+SW+SE) + (N2+S2) |
| R/B at G, that colour up/down | 10C + 8(N1+S1) - 2(N2+S2) - 2(NW+NE+SW+SE) + (W2+E2) |
| B at R, R at B | 12C + 4(NW+NE+SW+SE) - 3(N2+S2+W2+E2) |

N1/N2 = 1/2 rows up, W1/W2 = 1/2 columns left, and so on. Borders are mirrored without repeating the edge
(column -1 = column 1, column -2 = column 2, row H = row H-2, ...), which keeps the CFA phase, so every kernel
sees the right colours at the edges too. The CFA phase comes from INPUT_BAYER_FORMAT.

## Design

All registers run free, without a clock enable from back-pressure (the d9isp_axis_stage.v scheme used by
d9isp_ccm and d9isp_px_gain): a registered input slice (`d9isp_axis_in`), then

1. **Slot issue.** One slot per clock at most. A slot is a column beat: an input beat, a beat of one of the two
   bottom rows made from the line buffer after the last input row, or one of the K beats after each line
   (K = 1 for PPC >= 2, 2 for PPC 1) that move the last pixels of the line into the window centre. A slot that
   brings an output beat into the centre needs room in the output FIFO (`d9isp_axis_out` reservation).
2. **Line buffer**, read 3 cycles (URAM with output register): one word per column beat holding the 4 previous
   rows; written back with the newest row added (read-modify-write, one RAM).
3. **5-row column**: top border rows for output rows 0 and 1, bottom border rows for the two flushed rows.
4. **Window**: NB = 2K+1 beats x 5 rows shift registers.
5. **Taps**: 13 per pixel (C, N1, S1, W1, E1, N2, S2, W2, E2, NW, NE, SW, SE), the left/right border mirroring
   is a 2:1 or 3:1 mux per tap chosen at elaboration.
6. **Kernels**: 6 adder stages, two operands per adder, then clamp and the R/G/B select by CFA colour.
7. **Output FIFO**: 16-deep LUTRAM (`d9isp_axis_out`), 12 cycles after the slot.

Throughput: one input beat per clock plus K slots per line and two rows per frame (4208x3120 at 2 ppc:
2105 slots per line, about 6.6 Mslots per frame, 22 ms at 300 MHz, 15 ms at 450 MHz).

## Registers (AXI4-Lite, v_demosaic map)

| Offset | Name | Bits |
|---|---|---|
| 0x00 | AP_CTRL | [0] ap_start (set by writing 1; cleared at the end of a frame unless auto restart), [1] ap_done (end of frame, clear on read), [2] ap_idle (not started and no frame in progress), [7] auto_restart. The driver writes 0x81. |
| 0x04 | GIE | [0] global interrupt enable |
| 0x08 | IER | [0] ap_done interrupt enable |
| 0x0C | ISR | [0] ap_done interrupt status (write 1 to toggle, as HLS cores) |
| 0x10 | WIDTH | [15:0] stored only |
| 0x18 | HEIGHT | [15:0] input rows per frame (0: flush on the next SOF only) |
| 0x28 | INPUT_BAYER_FORMAT | [1:0] 0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR |

A frame starts only while ap_start is set; until then its SOF beat waits (back-pressure), as with v_demosaic.
`ap_rst_n` (EMIO GPIO 3, pulsed by the driver at stream off) is synchronised inside and resets everything.

## Verification

`sim/isp/test_demosaic.py` (cocotb + Verilator, `ISP_TOP=d9isp_demosaic python run_sim.py`), every output pixel
compared bit-exactly with a numpy model of the kernels above:

| Test | What |
|---|---|
| regs | read-back, BAYER_DEFAULT, ap_start/ap_done/ap_idle, single frame vs auto restart, interrupt, SOF waits until started |
| bayer_phases | all 4 CFA phases x random, hard edges (both clamps), single colour plane |
| sizes | 4 to 12 rows, 16 to 64 columns, back-to-back frames without blanking |
| early_sof | HEIGHT 0 and HEIGHT > rows: the next SOF flushes the last two rows |
| junk_and_extra_rows | beats before the first SOF and rows beyond HEIGHT are dropped |
| truncated_line | SOF in the middle of a line and after one row: no hang, next frames exact |
| reset_mid_frame | ap_rst_n inside a frame (driver stream off), then an exact frame |
| throughput | one beat per clock without gaps: 512 beats + 8 line slots in 519 cycles (PPC 2) |
| random_regression | random sizes, phases, gaps 0-60 %, back-pressure 0-60 %, seeds 1-5 |

All pass for PPC 1, 2, 4 with BPC 10 and 8 (input gaps and output back-pressure random throughout).

The numpy model itself was checked against an independent implementation, `demosaicing_CFA_Bayer_Malvar2004`
of colour-demosaicing 0.2.7 (float, rounded to nearest): identical on every interior pixel for all four CFA
phases, random and smooth images (the borders differ by design: colour-demosaicing repeats the edge pixel).

Out of context (`M:\kria_isp_check\ooc450\dmsc_ooc.tcl`, Vivado 2025.2, xck26-sfvc784-2LV-c, PPC 2, BPC 10,
-retiming, placed and routed): 450 MHz WNS +0.112 ns (worst: row counter -> HEIGHT compare, 5 levels),
500 MHz WNS +0.081 ns (worst: URAM -> write-back register). WHS +0.012 ns.

## Board results

Build `DUAL-AR1335 4K-UHD _dmsc 300 own own` (both CSI-2 receivers and the demosaic ours): WNS +0.010 ns,
WHS +0.010 ns.

KV260, 2026-12-06 (BITSTREAM.BIN on the SD boot partition, kernel and device tree unchanged):

- The unchanged xilinx-demosaic driver probes and runs it; IAS1 4208x3120 -> 1920x1080 at 30.01 fps, IAS0 still
  9.3 fps. Registers while streaming: AP_CTRL 0x83 (started, auto restart, frames completing), WIDTH 4208,
  HEIGHT 3120, INPUT_BAYER_FORMAT 1 (GRBG); after stream off (reset GPIO pulse) AP_CTRL 0x04, sizes 0.
- AR1335 colour bar test pattern through the pipeline (AWB/AE and CCM bypassed, linear gamma, `~/kv_dmsc_test.sh`):
  4 identical frames. Against the same capture through v_demosaic: the bar interiors are the input level exactly
  (v_demosaic is 1 LSB higher in three bars), 99.0 % of the pixels are within 1 LSB, 0.97 % differ by more than 2,
  and 79 % of those lie within 5 output pixels of a bar edge: the two algorithms differ only at the saturated
  colour edges (both show a thin fringe at the red/blue edge).
- Real scene (AE/AWB and CCM on): same colours; more high-frequency detail than v_demosaic (high-pass standard
  deviation 13.1 vs 9.8), i.e. sharper, and it keeps more of the sensor noise.
