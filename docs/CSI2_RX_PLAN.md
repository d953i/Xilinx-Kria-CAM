# Plan: own CSI-2 RX controller on AMD's MIPI D-PHY IP

Status: implemented and on the board (2026-12-06), progress below. Background: [ISP_CLOCK_450.md](ISP_CLOCK_450.md).

## Progress (2026-12-06)

| | Status |
|---|---|
| M0 | done (below) |
| M1-M5 | done: RTL in sources/isp (d9isp_csi2rx*.v, d9isp_afifo.v), 13 cocotb tests pass for RAW8/10/12, YUV422, PPC 1/2/4, 2 lanes, 200/450 MHz clocks; OOC byte 200 MHz +0.849 ns, video 450 MHz +0.185 ns, no URAM ([ISP_CSI2RX.md](ISP_CSI2RX.md)) |
| M6 | done: xsim of the D-PHY IP example (TX D-PHY looped back to the IAS1 RX configuration, 1104 Mb/s, 4 lanes) with d9isp_csi2rx on the RX PPI: 13 packets (2 frames 64x4 / 128x3 RAW10, embedded data, a generic short packet) give 7 lines bit-identical to the model, ISR without error bits ([ISP_CSI2RX.md](ISP_CSI2RX.md)) |
| M7 | done: `CSI_RX own`; DUAL-AR1335 4K-UHD at 300 MHz: WNS -0.003 ns on one AMD path (PS HPM0 -> v_gamma_lut control RAM), byte clocks +0.553 / +0.828 ns, CDC met |
| M8 | done: IAS1 colour bar test pattern bit-identical to the AMD controller (md5 equal, 4 of 4 frames), 30.01 fps; IAS0 YUV422 streams, picture identical to the AMD one; soak 60 min both cameras + 100 start/stop cycles, no errors, no lost frames ([ISP_CSI2RX.md](ISP_CSI2RX.md)). Not tested: 4208x3120 <-> 1080p60 mode switch |
| M9 | docs/ISP_CSI2RX.md |

## M0 results (2026-12-06, branch feature/isp-csi2rx)

- **D-PHY IP**: standalone `mipi_dphy` 4.3 (with its HSSIO sub-core 3.6) shows licence "Included" in Vivado 2025.2;
  both cameras' configurations generate and synthesise (about 2.3k LUT, 3.9k FF each). Configuration copied from
  the subsystems' internal D-PHYs: SLAVE, 4 lanes, `DPHY_PRESET CSI2RX_XLNX`, register interface on,
  `C_IDLY_GROUP_NAME mipi_csi2rx_idly_group`; IAS1 1104 Mb/s, pins C1/A2/B3/B4/D4, SupportLevel 0, HS settle
  144 ns; IAS0 896 Mb/s, pins G1/E1/F2/G3/E4, SupportLevel 1, HS settle 146 ns. PPI ports identical to the
  subsystem's D-PHY (IAS0 `clkoutphy_out`, `pll_lock_out`, `system_rst_out`; IAS1 `clkoutphy_in`, `pll_lock_in`).
- **PPI (PG202)**: `rxsynchs` is a one-cycle pulse, valid bytes follow; no throttling; the D-PHY does no
  alignment between lanes (the AMD controller tolerates 2 byte clocks of skew); after the last byte of a burst
  the D-PHY still presents trailer bytes with `rxvalidhs` high, so each packet ends on its word count and the
  rest of the burst is ignored (CSI-2: one packet per HS burst). `rxbyteclkhs` stops while the clock lane is in
  LP (non-continuous clock), so nothing may depend on it running (resets, soft-reset handshake).
- **video_out** (subsystem in VFB mode): TDATA 24 bits (RAW10, 2 ppc: pixel k in [10k+9:10k]) or 32 bits
  (YUV422 8-bit, 2 ppc: pixel k = {C, Y} in [16k+15:16k], Cb on even pixels), TUSER 1 bit (SOF), TLAST (EOL),
  TDEST 10 bits (VC [3:0], data type [9:4]; not used downstream here), no TKEEP/TSTRB.
- **Driver**: soft reset = set CCR.SOFTRESET, poll CSR.RIPCD (1 ms timeout) with SOFTRESET still set, then
  clear it: RIPCD must clear on its own within microseconds, also without byte clock. Interrupt enable mask
  0xd07e3fff without STOP and VCXFE.
- **Line buffer**: async FIFO in BRAM, 2048 words of 4 pixels; a line is only accepted when the FIFO has room for
  all of it (word count known from the header), otherwise the whole line is dropped and SLBF set, so the video
  side never sees a partial line.

## Goal

Replace `mipi_csi2_rx_subsystem` (AMD CSI-2 RX controller + embedded D-PHY) on both cameras with

- AMD's **MIPI D-PHY IP** (`mipi_dphy`, RX, UltraScale+ native mode): the same D-PHY that sits inside the
  subsystem today, with the same bank-66 PLL sharing (IAS0 shared logic in core, IAS1 `clkoutphy_in` /
  `pll_lock_in`), and
- our own **CSI-2 controller** `d9isp_csi2rx` (Verilog, this repo's licence) on the D-PHY's PPI.

Why: the subsystem's line buffer URAM runs without its output register and limits the video clock to 404 MHz
on -2LV (pulse width), plus failing paths inside the encrypted core at 400/450 MHz. An own controller has no
such RAM, follows the 400+ MHz rules of `d9isp_axis_stage.v`, and exposes its counters and errors.

Not in scope: C-PHY, CSI-2 v2.0 virtual channel extension (more than 4 VCs), RAW14/16/20, compressed data
types, deskew calibration (only above 1.5 Gb/s), LP escape mode / ULPS.

## Requirements

| | IAS1 (AR1335 direct) | IAS0 (AP1302 + AR1335) |
|---|---|---|
| lanes, line rate | 4 x 1104 Mb/s (byte clock 138 MHz) | 4 x 896 Mb/s (112 MHz) |
| data type | RAW10 (0x2B); other DTs (e.g. embedded data 0x12) dropped | YUV422 8-bit (0x1E) |
| frames | 4208x3120 @ 30, 1080p60 mode | up to 4096x3072 |
| output | 2 pixels per clock, RAW10 in [19:0] (24-bit TDATA) | 2 pixels per clock, 32-bit TDATA |
| D-PHY | SupportLevel 0, clock from IAS0 | SupportLevel 1 (PLL master) |

- **Video output** identical to the subsystem's `video_out` (AXI4-Stream video: TUSER[0] SOF, TLAST EOL,
  TDEST with VC and data type), so `d9isp_awb` (IAS1) and `axis_subset_conv_ias0` (IAS0) stay as they are.
  Exact TDEST/TKEEP layout from PG232 (M0).
- **Registers**: the subset the linux-xlnx 6.18 driver `xilinx-csi2rxss.c` uses, at the same offsets, so the
  driver, the DT nodes (`xlnx,mipi-csi2-rx-subsystem-5.0/6.0`, `xlnx,csi-pxl-format`, `xlnx,vfb`,
  `xlnx,en-active-lanes`) and the media graph stay unchanged:

  | Offset | Register | Used fields |
  |---|---|---|
  | 0x00 | CCR | ENABLE, SOFTRESET |
  | 0x04 | PCR | active lanes [1:0], max lanes [4:3] |
  | 0x10 | CSR | RIPCD (reset in progress), SLBF, SP FIFO not empty / full, packet count [31:16] |
  | 0x20 | GIER | GIE |
  | 0x24 / 0x28 | ISR (W1C) / IER | FR, WCC, ILC, SP FIFO, SLBF, STOP, SOTERR, SOTSYNCERR, ECC2B, ECC1B, CRC, DATAIDERR, VC0..3 frame sync / level |
  | 0x30 | SPKTR | short packet FIFO: data, VC, DT |
  | 0x3C | CLKINFR | clock lane stop state |
  | 0x40 + 4n | DLxINFR | per lane: stop state, SoT error, SoT sync error |
  | 0x60 + 8v | VCxINF1/2 | per VC: line count, byte count, data type |

  The driver does not read a version register or the D-PHY registers; the D-PHY IP's own register interface
  (`DPY_EN_REG_IF`) gets a fixed address at base + 0x1000 as today, for debugging.
- **Clocks**: PPI byte clock (`rxbyteclkhs`), video clock (300 MHz now, `ISP_CLK_MHZ` on the 450 branch),
  AXI-Lite on pl_clk0 (100 MHz), D-PHY `core_clk` 200 MHz (`cpu_clk/clk_out1`), all as today.

## Architecture

```
            byte clock (112/138 MHz)                                 | video clock (300-450 MHz) | AXI-Lite
 PPI -> ppi_in -> lane_align -> lane_merge -> pkt_parse -> unpack -> afifo -> axis_out -> video_out
                                               |  (ECC, CRC,        (gearbox to PPC)
                                               |   short packets)
                                               +-> status/counters ---------------------------> regs -> IRQ
```

| Block (file) | Function |
|---|---|
| `ppi_in` (d9isp_csi2_lanes.v) | registers the PPI of the enabled lanes, lane enables / forcerxmode, SoT errors and stop states to the status |
| `lane_align` | per-lane 8-deep FIFO: lanes whose `rxvalidhs` rises on different byte clocks start together; end of burst on `rxactivehs` |
| `lane_merge` | 1, 2 or 4 lanes -> 32-bit words with byte enables (word count not a multiple of the lanes) |
| `pkt_parse` (d9isp_csi2_pkt.v) | packet header: DI (VC, DT), WC, ECC (correct 1 bit, detect 2 bits -> drop); short packets FS/FE/LS/LE/generic (SP FIFO, per-VC frame state and errors); long packets: payload with byte count, CRC-16 (x^16+x^12+x^5+1, init 0xFFFF), word count check; VC/DT filter |
| `unpack` (d9isp_csi2_unpack.v) | RAW8, RAW10 (5 bytes -> 4 pixels), YUV422 8-bit (UYVY), optional RAW12; gearbox to PPC pixels per beat; SOF on the first pixel after FS, EOL on the last pixel of a line |
| `afifo` (d9isp_afifo.v) | byte -> video clock, gray-coded pointers (XPM CDC or own synchronisers), BRAM with output register or LUTRAM; depth for downstream stalls only (input at most 442 Mpixel/s, output 600+ Mpixel/s); overflow drops the rest of the line and sets SLBF |
| `axis_out` | registered AXI4-Stream video (pattern of d9isp_axis_stage.v) |
| `regs` (d9isp_csi2_regs.v) | register map above, status crossing into the AXI-Lite clock (toggle / gray synchronisers), interrupt |

Top `d9isp_csi2rx.v` with parameters LANES (1/2/4), PPC (1/2/4), DT (default data type), BUF_DEPTH. All in
`sources/isp/`, so `create_project.tcl` and `sim/isp/run_sim.py` pick the files up without changes.

## Verification

1. **Unit and block tests** (cocotb + Verilator on u4x, as `sim/isp`): `csi2_model.py` sends CSI-2 at PPI level
   (per-lane bytes, `rxvalidhs` / `rxactivehs` / `rxsynchs`, 0-3 bytes lane skew, LP gaps between bursts) and
   decodes into reference frames. Tests (`test_csi2rx.py`, `tb_csi2rx.v`):
   - ECC: all 24 single-bit header errors corrected (ECC1B), double-bit errors detected (ECC2B), packet dropped;
     spec example vectors.
   - CRC: good and corrupted payloads, odd word counts.
   - 1, 2 and 4 lanes; word counts not a multiple of the lanes; minimum-size packets.
   - RAW8 / RAW10 / YUV422 bit-exact against the model at PPC 1, 2, 4.
   - frame structure: FS/LS/LE/FE, missing FS or FE (frame sync / level errors), line and byte counts,
     embedded-data packets and other VCs filtered.
   - back-pressure on `video_out`; FIFO overflow (line dropped, SLBF, recovery at the next line / frame).
   - clock ratios: byte 112/138 MHz against video 300/400/450 MHz, random phase.
   - registers: the driver's sequence (soft reset until RIPCD clears, enable, IER/GIER, ISR write-1-to-clear,
     SP FIFO read).
   - throughput probe (`test_tput.py` pattern): full line rate on 4 lanes without loss.
   - long random regression: many frames with random errors.
2. **D-PHY IP in the loop** (Vivado xsim, the IP is encrypted): `mipi_dphy` TX + RX as in the IP's example
   design, a small SV packet generator on the TX PPI, `d9isp_csi2rx` on the RX PPI. Confirms the PPI assumptions
   (byte alignment, `rxvalidhs` / `rxsynchs` timing, lane skew) before the board.
3. **Timing**: OOC of `d9isp_csi2rx` with byte clock 200 MHz (margin over 138) and video clock 450 MHz; full
   DUAL-AR1335 build with the own controller at 300 MHz and at `ISP_CLK_MHZ` 400/450.
4. **KV260**:
   - bitstream variant through a `create_project.tcl` setting `CSI_RX` (`amd` default, `own`), test build
     suffix `_csi2`;
   - bring-up with the AR1335 test pattern (colour bars / walking ones, register 0x0600) for an exact frame
     compare, then live video; System ILA on the PPI and `pkt_parse` for the first bring-up only;
   - A/B against the AMD controller: same scene with both bitstreams, frame statistics (exact with the test
     pattern), `v4l2-ctl --log-status` counters;
   - both cameras at once (shared PLL): IAS1 30.01 fps, IAS0 13 fps at 3840x2160 as today;
   - soak: 1 h+ streaming of both, 100 start/stop cycles, sensor reset, 4208x3120 <-> 1080p60, no error counts.

## Integration

- `create_project.tcl` `CSI_RX own`: per camera a `mipi_dphy` (RX, 4 lanes, line rate, HP bank 66 pins from the
  board interfaces `som240_1_connector_mipi_csi_ias` / `_isp`, IAS0 shared logic, IAS1 clock from IAS0,
  register interface on) and an `d9isp_csi2rx` module reference; D-PHY `core_rst` from the static reset as in
  the DUAL fix; same base addresses (0xB0010000 IAS1, 0xB0020000 IAS0, D-PHY at +0x1000), same interrupt
  positions, video side on the pipeline clock.
- Constraints: the D-PHY IP brings its own; the async FIFO uses XPM CDC (scoped constraints) or
  `set_max_delay -datapath_only` on the gray pointers.
- `_build_scripts`: nothing if the registers are compatible (driver, DTS, media-ctl scripts unchanged; check
  the D-PHY window and `xlnx,vfb`). Fallback: a small V4L2 subdev driver.
- `CSI_RX amd` stays the default until the board tests (M8) pass.

## Milestones

| | Work | Exit criterion | Effort |
|---|---|---|---|
| M0 | spec freeze: PG232 `video_out` layout (TDEST, TKEEP, TDATA per format), PG202 PPI timing, register subset, licence of the standalone D-PHY IP in 2025.2, FIFO type and depth | open questions below answered | 0.5 d |
| M1 | `csi2_model.py`, test bench, first tests | model round-trips frames | 1-1.5 d |
| M2 | byte-clock RTL: ppi_in, lane_align, lane_merge, pkt_parse (ECC, CRC, short packets) | packet tests pass at 1/2/4 lanes | 2 d |
| M3 | unpack, gearbox, afifo, axis_out | pixel-exact frames, back-pressure, clock ratios | 1.5 d |
| M4 | regs, interrupt, driver-sequence test | register tests pass | 1 d |
| M5 | full regression, throughput, OOC timing | all tests pass, OOC met at 200 / 450 MHz | 1 d |
| M6 | xsim with the D-PHY IP (TX -> RX -> d9isp_csi2rx) | frames through the real PPI | 1 d |
| M7 | Vivado integration (`CSI_RX`), builds at 300 and 400/450 MHz | timing met at 300; no CSI paths failing at the ISP clock | 1 d + builds |
| M8 | KV260 bring-up, A/B, both cameras, soak | pattern frames exact, live video, zero error counts over the soak | 1.5-2 d |
| M9 | docs (`docs/ISP_CSI2RX.md`), `_build_scripts` if needed | | 0.5 d |

About 11-13 working days; the hardware milestones depend on the board and sensor behaviour.

## Risks and open questions

- PPI behaviour of the D-PHY IP (when `rxvalidhs` rises per lane, skew, end of burst): xsim with the IP (M6)
  and ILA at bring-up.
- Two standalone D-PHY IPs in bank 66: the same shared-PLL scheme the subsystems use now (SupportLevel 1 / 0,
  static resets); test both cameras together early in M8.
- Driver compatibility details: RIPCD timing after soft reset, packet count, SP FIFO; driver-sequence test in
  M4, `--log-status` on the board.
- Packets the AR1335 sends besides RAW10 (embedded data, generic short packets) and the AP1302's: filter by
  VC/DT, count them.
- 1080p60 mode line rate (driver mode tables) and non-continuous clock behaviour: covered by the D-PHY IP,
  checked on the board.
- Licence: the subsystem (which contains the D-PHY IP) builds here; confirm the standalone `mipi_dphy` is
  usable the same way (M0).
- Branch: implementation on its own branch (e.g. `feature/isp-csi2rx`) from `feature/isp-450mhz`, which has
  the clock split and `d9isp_axis_stage.v`.
