# d9isp_csi2rx: own MIPI CSI-2 RX controller on AMD's MIPI D-PHY IP

Replaces the controller part of AMD's `mipi_csi2_rx_subsystem` for the AR1335 pipelines (IAS-AR1335,
DUAL-AR1335). The D-PHY stays AMD's (`mipi_dphy` 4.3, licence "Included"), configured exactly like the
subsystem's internal one. Plan, decisions and milestones: [CSI2_RX_PLAN.md](CSI2_RX_PLAN.md).

Why: the subsystem's line buffer runs a URAM without output register, which caps the video clock at 404 MHz
on the -2LV KV260 part, and its encrypted logic misses 400/450 MHz ([ISP_CLOCK_450.md](ISP_CLOCK_450.md)).
`d9isp_csi2rx` has no URAM, follows the rules of `d9isp_axis_stage.v`, and every counter and error is visible.

## Use

`create_project.tcl` setting `CSI_RX` (`amd` default, `own`); `build_project.tcl` takes it as fifth argument:

    vivado -mode batch -source scripts/build_project.tcl -tclargs DUAL-AR1335 4K-UHD _csi2 300 own

With `own`, each camera's `mipi_csi2_rx_subsyst_N` is a block design hierarchy with the subsystem's pins (so the
rest of the script is unchanged) holding the D-PHY, `d9isp_csi2rx` and an AXI crossbar: controller registers at
the subsystem's base address (IAS1 0xB0010000, IAS0 0xB0020000), D-PHY registers at base + 0x1000. Linux
needs no change: the registers are the subset the linux-xlnx 6.18 driver `xilinx-csi2rxss` uses, at the same
offsets, so driver, device tree and the media-ctl scripts stay as they are.

| | IAS1 (AR1335) | IAS0 (AP1302) |
|---|---|---|
| D-PHY | 4 lanes 1104 Mb/s, pins C1/A2/B3/B4/D4, SupportLevel 0 (clock from IAS0) | 4 lanes 896 Mb/s, pins G1/E1/F2/G3/E4, SupportLevel 1 |
| `d9isp_csi2rx` | DT 43 (0x2B RAW10), PPC 2 (4K-UHD) / 1 (FullHD) | DT 30 (0x1E YUV422 8-bit), PPC 2 |

## Design (sources/isp)

```
PPI (rxbyteclkhs) -> d9isp_csi2_lanes -> d9isp_csi2_pkt -> d9isp_csi2_unpack -> d9isp_afifo -> pixel split -> video_out
                                               |                                               (video_aclk)
                                               +-> events, image info -> d9isp_csi2_regs (lite_aclk) -> irq
```

| File | Clock | Function |
|---|---|---|
| d9isp_csi2_lanes.v | byte | registered PPI; per-lane 8-deep FIFOs align lanes that start on different byte clocks (the D-PHY does not); 1/2/4 lanes packed into 32-bit words; burst end after 3 idle cycles clears the D-PHY trailer bytes |
| d9isp_csi2_pkt.v | byte | header ECC (correct 1, detect 2 bits), short packets (FS/FE per VC with frame level / sync errors, generic short packets), long packets: payload of the selected data type, CRC-16 on every long packet, truncated packet = word count corruption; one packet per HS burst |
| d9isp_csi2_unpack.v | byte | RAW8 / RAW10 / RAW12 / YUV422 8-bit to words of 4 pixels; a line is taken only if the line buffer has room for all of it, otherwise dropped whole (SLBF); a frame whose first line is dropped is dropped whole, later dropped lines go in pairs (see Dropped lines) |
| d9isp_afifo.v | byte -> video | line buffer of 2^AW words of 4 pixels in BRAM with output register, Gray-coded pointers; AW 11, since 2026-12-15 12 (3.9 AR1335 lines) for the raw cameras: ISP_DPC.md "Receiver line buffer" |
| d9isp_csi2rx.v | video | 4-pixel words to PPC beats, registered `video_out`; reset synchronisers (the byte clock may stop between bursts); D-PHY `core_rst` from `video_aresetn` |
| d9isp_csi2_regs.v | AXI-Lite | registers below; events cross as toggles, image information and short packets as snapshots |

`video_out`: AXI4-Stream video as the subsystem's in VFB mode: pixel k in TDATA[k*PXW +: PXW] (RAW10: 10 bits,
YUV422: {C, Y} with Cb on even pixels), TUSER[0] SOF, TLAST EOL, TDEST {DT, 2'b00, VC}.

### Registers (offsets as in the subsystem)

| Offset | Register | Bits |
|---|---|---|
| 0x00 | CCR | [0] enable, [1] soft reset |
| 0x04 | PCR | [1:0] active lanes - 1 (1, 2, 4), [4:3] max lanes - 1 |
| 0x10 | CSR | [31:16] long packets, [3] SP FIFO full, [2] SP FIFO not empty, [1] line buffer full (sticky), [0] RIPCD (16 clocks after SOFTRESET, without sensor clock) |
| 0x20 | GIER | [0] |
| 0x24 / 0x28 | ISR (W1C) / IER | [31] frame received, [22] word count corruption, [21] lane configuration, [20] SP FIFO full, [19] SP FIFO not empty, [18] line dropped, [17] stop state, [13] SoT, [12] SoT sync, [11] ECC 2-bit, [10] ECC 1-bit, [9] CRC, [8] data ID, [7:0] VC3..0 frame sync / level |
| 0x30 | SPKTR | generic short packets (16 deep), read pops: [23:8] data, [7:6] VC, [5:0] DT |
| 0x3C | CLKINFR | [1] clock lane stop state |
| 0x40 + 4n | DLxINFR | [5] stop state, [1] SoT error, [0] SoT sync error |
| 0x60 + 8v / 0x64 + 8v | VCxINF1 / 2 | lines of the last frame, word count of its last long packet / data type |

## Verification

- **Simulation** (cocotb + Verilator, `sim/isp`, `ISP_TOP=d9isp_csi2rx python run_sim.py`): `csi2_model.py`
  sends CSI-2 at PPI level like the D-PHY IP (sync pulse, lane skew, trailer bytes, optional stopped byte clock);
  its CRC matches the CSI-2 specification examples. 17 tests: registers and the driver's soft reset, frames with
  back-pressure, 1/2 lanes, ECC correction / detection, CRC, filtering of other data types / VCs and generic
  short packets, truncated lines, line buffer overflow (whole lines only; a frame whose first line is dropped is
  dropped whole; later drops in line pairs; random stalls over many frames), frame errors, stopped byte clock, SoT
  errors, a random regression mixing all of it, throughput at full line rate. All pass for RAW8, RAW10, RAW12,
  YUV422, PPC 1/2/4, a 2-lane build and byte / video clocks of 200 / 450 MHz.
- **Timing** out of context (xck26 -2LV): byte clock 200 MHz +0.849 ns (needs 138), video clock 450 MHz +0.185 ns,
  1421 LUT, 1535 FF, 3 RAMB36, no URAM. Clock crossings checked with report_cdc; implementation constraints in
  `constraints/kria_isp_csi2rx.tcl`.
- **Full design** (DUAL-AR1335 4K-UHD, 300 MHz, both cameras on `d9isp_csi2rx`): WNS -0.003 ns on one path outside
  the receivers (PS HPM0 into the v_gamma_lut control RAM, +0.015 ns in the AMD-controller build), D-PHY byte
  clocks +0.553 / +0.828 ns, all receiver clock crossings met.
- **KV260** (2026-12-06, `~/kv_csi2_ab.sh`): IAS1 AR1335 colour bar test pattern (register 0x0600 = 2) through the
  pipeline with AWB/AE and CCM bypassed and linear gamma gives bit-identical frames with the AMD controller and
  with `d9isp_csi2rx` (md5 b632f7ce..., 4 of 4 frames); IAS1 30.01 fps; IAS0 (AP1302 YUV422) streams with the same
  picture (colour order right); the unchanged Linux driver probes and runs both. VC0 image information reads
  3120 lines x 5260 bytes (IAS1) and 3072 x 8192 (IAS0).
- **Soak** (KV260, 2026-12-06, `~/kv_csi2_soak.sh 60 100`): both cameras streaming together for 60 min (IAS1
  108000 frames at 30.01 fps, IAS0 31018 frames, 8.6 fps), then 100 start/stop cycles of each camera without a
  failure; the interrupt status kept only the bits it had from the first stream start (SLBF + stop state on IAS1,
  as the AMD controller), no ECC/CRC/SoT/frame errors. IAS0's frame rate is the AP1302's own: the controller
  received 8.58 frames/s of long packets while v4l2 delivered 8.60 fps (`~/kv_ias0_rate.sh`), so no frame is lost
  in the receiver (the 9.26 vs 9.6 fps seen before was the AP1302, which changes its rate with the scene).
- **D-PHY IP in the loop** (xsim, M6, 2026-12-06): the MIPI D-PHY IP example design (encrypted, xsim only) with its
  TX D-PHY looped back to an RX D-PHY in the IAS1 configuration (1104 Mb/s, 4 lanes); the TX PPI is driven from
  CSI-2 packets made by `csi2_model.py`, d9isp_csi2rx sits on the RX PPI. 13 packets (two RAW10 frames of 64x4 and
  128x3, an embedded-data long packet, a generic short packet) give the 7 expected lines bit-exactly with SOF/EOL,
  the embedded data dropped, the short packet in the FIFO and no error bits in ISR (0x800A0000: frame received,
  short packet FIFO not empty, stop state). Test bench notes: the example's TX data-lane init flags rise only
  after a first HS transfer, its escape-mode steps (ULPS, LPDT, trigger) must be held off, and the wave window
  slows xsim several times.

## Dropped lines

When the video side falls behind, a line that finds no room in the line buffer is dropped whole (ISR SLBF). Per
virtual channel, `d9isp_csi2_unpack` keeps the frame's row parity (Bayer CFA phase):

- **First line of a frame dropped** (frame start still pending): the whole frame is dropped, up to the next frame
  start of that VC, including lines that would fit once the video side has caught up. Downstream never sees
  it: the frame is lost cleanly. This is the usual case under overload, since the pipeline is busiest when it
  is still finishing the previous frame.
- **Later line dropped**: lines go in pairs. After an odd number of dropped lines the next line is dropped too,
  even if it fits; the frame comes out an even number of lines short, every row in its right phase (the demosaic
  and the scaler end a short frame at the next SOF; the scaler repeats the last line to the output height).
- SLBF is set only for lines dropped for want of room, not for the ones dropped on purpose.

**At stream off** (found 2026-12-15): the sensor finishes the frame it is sending (AR1335: up to one frame, ~30 ms) after
the stream bit is cleared, while the drivers have already reset the demosaic, gamma and scaler behind the receiver. The
demosaic holds that frame's SOF until it is started again, so the receiver fills up and drops the rest of the frame: SLBF
set with the interrupts already off. Neither this core nor AMD's clears ISR on a soft reset, so the next stream start
enabled the interrupts on the stale bit and the driver logged "Stream Line Buffer Full!" as if the new stream had
overflowed (29 of 30 start/stop cycles). Register samples during the start (`M:\kria_isp_check\slbf`, slbf_probe.py:
receiver ISR / CSR packet count, DPC, ap_ctrl of demosaic, gamma, CSC, scaler, writer every ~30 us) show no overflow there
and whole frames; the first frame of a stream equals the next ones. The stale fragment in front of the demosaic starts a
frame that the new SOF cuts short at once (demosaic ap_done 4 lines in); the scaler and the writer drop it. Fix in the
driver (_build_scripts 6.18 patch 0010): the ISR is cleared after the soft reset, before the interrupts are enabled.

Before the fix (found 2026-12-07 with the 10-bit 4800x3600 scaler output, which overloads the IAS1 write path by
about 2 %, [ISP_SCALER.md](ISP_SCALER.md)), the frame start stayed pending over a dropped line and SOF went on
the next line taken. A frame whose first line was dropped started one sensor row late, and the demosaic decoded
all of it in the wrong Bayer phase: green and magenta swapped, white and black right.

Simulation: `test_drop_first_line`, `test_drop_keeps_row_parity`, `test_drop_random` (random video-side stalls
over 24 frames: every frame arrives not at all or from its first line, in order, an even number of lines missing
before each line). With the old drop handling put back, all three fail. All 17 tests pass in all 8 configurations
(RAW10 PPC 1/2/4, YUV422, RAW8, RAW12, 2 lanes, byte / video clocks 200 / 450 MHz); the random test there drops
1 to 18 whole frames and cuts line pairs from 2 to 9.

**Lines outside a frame** (review R24, 2026-12-18): a line is passed on only between a frame start and a frame end of
its VC. After the core is enabled (CCR), after a frame end, and out of reset, the lines of a VC are dropped until its
next frame start. The cases: enabling in the middle of a frame (the rest of that frame used to come out without TUSER,
glued to the frame before), lines between FE and FS, and a frame start lost to a double-bit ECC error (its lines are
dropped now, not appended to the previous frame). Lines dropped this way do not set SLBF. `test_lines_outside_frame`
runs the four cases (enable mid-frame, lines between frames also on VC1, FS with a double-bit ECC error, disable and
enable inside a frame), each followed by a whole frame that must arrive exactly. With the old logic it fails on the
first case (3 lines of the frame the core was enabled in). 19 tests pass in RAW10 PPC 4 / 2 lanes, RAW10 PPC 2 / 4 lanes,
RAW12 PPC 1, YUV422; tb_raw_chain 2 of 2.

Board (2026-12-07, `Kria-DUAL-AR1335_csi`, WNS +0.067 ns): normal operation unchanged: scaler A/B 27 of 29 frames
identical to the VPSS as before, IAS1 30.01 fps with no line dropped (ISR 0x80020000), 1920x1080 colour bars
md5 0cdabc27 on 4 of 4 frames (= AMD pipeline), IAS0 streams. Under the 10-bit 4800x3600 overload the frames that
arrive now have the right colours, every other frame is dropped (15.00 fps), and the ones that arrive are still
mostly padding: the pipeline after the receiver locks into it. The scaler's frame drop (`Kria-DUAL-AR1335_drop`)
ends that: whole pictures at 15 fps, about 2.6 % of the lines lost in pairs ([ISP_SCALER.md](ISP_SCALER.md)).
With the IAS1 frame buffer writer and HPC0 at 300 MHz (`FRMBUF_CLK_MHZ 300`, `Kria-DUAL-AR1335_fb300`) the write
path keeps up and the receiver drops nothing at that size (ISR 0, 30.01 fps, frames identical to the VPSS); the
drop handling stays for real overload.
