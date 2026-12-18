# d9ISP review and plan (2026-12-17)

Code review of the d9ISP RTL (`sources/isp/d9isp_*.v`, 30 files, `constraints/d9isp_top.tcl`,
`constraints/kria_isp_csi2rx.tcl`) and of the Linux driver (`_build_scripts/_configs_kernel/linux-xlnx-6.18/files/
drivers/media/platform/xilinx/d9isp/`, `include/uapi/linux/d9isp.h`), state of `Kria-TRIPLE-CAM_ccm` on the KV260.

Method: the code was read in full; nothing was simulated or built for this review. Each item carries a status:

- **confirmed**: checked against the source a second time (and against the board where noted);
- **reported**: found in the review, plausible, not checked a second time: confirm (simulation or a test on the board)
  before fixing;
- **fixed**: changed, with how it was checked in brackets.

RTL fixes of 2026-12-18 (R4, R29, R11 in the writer, R15, R16; constraint R21): Verilator 5.048 + cocotb 2.1 on
vmapache14, all pass: `test_isp` PPC 2 and 1 (15 tests each, with the new `test_ae_sync_at_limit` and
`test_ae_answer_clamped`), `test_frmbuf` PPC 4 / BPC 10 and PPC 2 / BPC 8 (8 tests each), `test_top` async PPC 4 and
sync PPC 2. The writer fixes have no test of their own (the existing ones show no regression). No bitstream has been
built with them and nothing has run on the board.

No defect was found in the normal image path. The defects are in the driver's start / stop / unbind handling, in the
auto exposure loop, in the frame writer's stop and error paths, and in robustness against irregular input.

## 1. Checked and found correct

- **Pixel blocks**: kernel arithmetic, widths, rounding and clamps (DPC sort network, LSC interpolation, BNR, demosaic,
  CCM, scaler FIR, sharpening); border replacement in `d9isp_win5` for PPC 2 and 4 with the Bayer phase kept; flag
  alignment; line buffer spacing; AWB / AE accumulator widths (40 bits against 1.7e10); `d9isp_seq_alu` divide by zero
  and saturation; bypass and settings switch at SOF only, latency unchanged.
- **Stream**: TVALID independent of TREADY in the stage, skid and CDC modules; FIFO depths cover the latencies.
- **CSI-2**: the 24 ECC syndrome columns, single-bit correction and double-bit detection; CRC-16 polynomial, initial
  value and byte order in all four tail alignments; RAW10 / RAW12 bit order; line admission (the line buffer cannot
  overflow); the reset handshake with a stopped byte clock.
- **Infrastructure**: async FIFO (Gray pointers, full / empty, depth, block RAM style); AXI4-Lite decoder (AW / W in
  either order, back to back, DECERR for unmapped addresses and absent blocks); the toggle handshake of
  `d9isp_axil_cdc` outside the reset case in 3.3.
- **Frame writer**: 4 KB burst limit, WLAST, WSTRB of a line's last word; it cannot write past
  (HEIGHT - 1) x STRIDE + line bytes of a plane; the scaler's line and pixel counts.
- **Driver**: ioctl structures (no padding, every G_ ioctl zeroed, register access range-checked and CAP_SYS_ADMIN);
  register offsets and bit fields against the RTL; lock order (`vlock` -> `isp->lock` -> sensor control lock); vb2
  buffers returned in every start error path and at stop; the address of frame N + 1 written at READY(N); the
  saturation matrix arithmetic.

## 2. Driver

| # | Status | Item | Where | Fix |
|---|---|---|---|---|
| D1 | **fixed** 2026-12-17 | **Phantom interrupt at the first stream start.** `FB_ISR` toggles on write (`r_isr <= r_isr ^ wr_data`), the driver writes 3 as if it cleared. First start after the module load: ISR 0 -> 3, the handler runs before any frame, the first buffer is counted as dropped and the buffers return out of order ("dropped 1" on a first start, 0 on the next, as seen on the board). | `d9isp-video.c:174`, `:201`; `d9isp_frmbuf_wr.v:200` | write back the value read (`isp_wr(ISR, isp_rd(ISR))`) in both places |
| D2 | **fixed** 2026-12-17 | **Every stop waits the 250 ms timeout.** `stop_streaming` stops sensor and pipeline first, then writes CTRL = 0; the writer goes idle only at a frame end, which no longer comes, so each stop falls through to flush + reset. | `d9isp-video.c:186-198`, `:310-311`; `d9isp_frmbuf_wr.v:197`, `:268` | stop the writer first while frames still flow (CTRL = 0, wait one frame), or flush at once when the input is already stopped |
| D3 | **fixed** 2026-12-17 | **Unbind while open / streaming: use after free.** `d9isp_remove()` does not stop the stream or the writer; `struct d9isp` is devm memory, `vdev->release` is empty. The writer keeps writing into a freed CMA buffer, the later close runs on freed memory. | `d9isp-core.c:697-718`; `d9isp-video.c:481`, `:502-507` | `vb2_video_unregister_device()`, stop / flush / reset the writer in remove, free `isp` from the video device release |
| D4 | **fixed** 2026-12-17 (code only) | **Probe reads the LSC window without `isp_has()`** (`d9isp_flat_lsc`, and the control default before the presence check). A bitstream with `HAS_LSC = 0` answers DECERR: external abort at probe. | `d9isp-core.c:532-534`; `d9isp-ctrls.c:287-290`, `:329` | guard with `isp_has(isp, D9ISP_BLK_LSC)`, presence check before the default |
| D5 | reported | `media_device_register()` in the notifier's `.complete`: a sensor driver rebind registers the media device a second time. | `d9isp-core.c:323-332` | register in probe, keep only `v4l2_device_register_subdev_nodes()` in `.complete` |
| D6 | reported | LSC cell width minimum: the control and `S_LSC` accept 4, the RTL clamps to 4 + log2(PPC) (6 at 4 ppc); the driver then reports a size the hardware does not use. | `d9isp-ctrls.c:69`, `:453`; `d9isp_lsc.v:92`, `:153` | minimum `4 + ilog2(isp->ppc)` |
| D7 | reported | `d9isp_check_format()` reads `isp->fmt[1]` without `isp->lock` before `streaming` is set; the source pad width is not aligned to PPC but the video width is (1282 at 4 ppc can never start, message at `dev_dbg` only). | `d9isp-video.c:266-292`; `d9isp-core.c:179-181` | check inside `d9isp_stream()` under the lock; align the pad width |
| D8 | reported | Sensor exposure above 65535 lines corrupts the gain field of `(gain << 16) + lines`. | `d9isp-3a.c:199`, `:293` | clamp to 0xffff as `d9isp_ae_limits()` does |
| D9 | reported | `ae_status` sysfs reads `ae->client` without the lock; unbind clears only `sens`. | `d9isp-core.c:355-365`; `d9isp-3a.c:307-312` | clear `ae` on unbind, take `isp->lock` in the show function |
| D10 | reported | State kept only in the driver goes stale after a module reload: the CCM matrix controls take the hardware shadow (which contains the saturation product) as default; `G_LSC` reports a flat table while the hardware holds the old one. | `d9isp-ctrls.c:295-298`; `d9isp-core.c:528-539` | reset matrix and tables at probe, or read them back |
| D11 | reported | Setter ioctls ignore access mode and priority (`S_LSC`, `S_BNR`, `S_GAMMA_LUT`, `S_BYPASS` on a read-only fd). | `d9isp-video.c:396` | check `FMODE_WRITE` / `valid_prio` |
| D12 | style | Dead code (`d9isp_bypass_set()`, `lsc_loaded`, `sensor_pad`, `ae_drv_bits`); ignored returns of `d9isp_lsc_write()`, `d9isp_csi2_init()`. | | remove / check |

## 3. RTL

### 3.1 Auto exposure, AWB, Bayer blocks

| # | Status | Item | Where | Fix |
|---|---|---|---|---|
| R1 | confirmed (code, board) | **AE dead band on the wrong quantity.** `err = abs(mean - TARGET)`, but `mean` is taken before this block's digital gain: the steady state is mean x dg = TARGET. With dg != 1 CONVERGED never sets and E is stepped every period (board: mean 231.7, dg 1.10, converged 0); with the raw mean within TOL of TARGET while dg is high the loop freezes too bright. | `d9isp_ae.v:654`, `:662`, `:687` | test `abs(E_tgt - E)` against a tolerance relative to E after F_DIV, or compare mean x act_dg with TARGET |
| R2 | reported | **Clipped green never counts as saturated** with the default SAT_TH (1015): AWB subtracts BLACK without rescaling, a clipped pixel reaches AE as 1023 - BLACK (981 with 42). Highlight protection sees only R / B with gain above about 1.035. | `d9isp_ae.v:116`, `:368`; `d9isp_px_gain.v:144`; driver default `d9isp-ctrls.c:115` | AWB gains scaled by 1023 / (1023 - BLACK), or SAT_TH <= (1023 - BLACK) x smallest gain (driver default from the black level) |
| R3 | reported | Highlight protection without hysteresis: a scene just over `COUNT >> SAT_SHIFT` alternates -E/8 and +(E_tgt - E): brightness breathing, a steady stream of sensor requests. | `d9isp_ae.v:543`, `:687`, `:744` | two thresholds; no increase of E while above the lower one |
| R4 | **fixed** 2026-12-18 (simulation) | Clamped lines in APPLY are not compensated: the residual gain corrects the analog rounding only, the output stays at TARGET x L_applied / L_requested. | `d9isp_ae.v:855`, `:862-865` | new state F_DG3: G = E / lines recomputed with the lines in effect (driver answer, lapse or unchanged) before the analog / digital split. Test `test_ae_answer_clamped` (answers clamped to 1500 of 2000: dgain 1.42, mean 258.8 of 256) |
| R29 | **fixed** 2026-12-18 (simulation) | Found with R4: **after a SYNC in auto mode the AE did not request its lines again** when its next split equalled its last request (e.g. at the 2000-line limit, sensor set to 1500 by hand): the sensor kept the synced lines with a digital gain computed for the requested ones, the output ~25 % dark. | `d9isp_ae.v` SYNC handling | a SYNC in auto mode (no request pending) also sets the last request to the synced values. Test `test_ae_sync_at_limit` (back to 2000 lines, dgain 2.14, mean 260.0) |
| R5 | reported | Driver never answers: REQ_TMO = 0 waits in F_REQW for ever (MEAN, CONVERGED frozen); REQ_TMO > 0 lets every request lapse "as applied", E winds to its clamp, the image stays dark. | `d9isp_ae.v:610`, `:837-841`, `:861` | minimum timeout; after N lapses fall back to digital gain only |
| R6 | reported | LSC grid index wraps (5 bits) when CELL does not cover the frame (LX = 7 on 4656 columns = 37 cells): a gain seam, no flag. | `d9isp_lsc.v:250`, `:311`, `:352-354` | saturate at 31, sticky error bit |
| R7 | reported | Frame end by idle timer (`FLUSH`): a line period above FLUSH clocks ends the frame after each line; the chain BNR > DPC + line, SHARP > both is fragile (already cost two rows once). | `d9isp_win5.v:116-121`; dpc / bnr / sharp parameters | proposal P1 |
| R8 | reported | A line cut by an early SOF leaves `d9isp_win5` (and the demosaic) without TLAST: one over-long row downstream, the next window generator can run past MAX_COLS. Error path only. | `d9isp_win5.v:129-130`; `d9isp_demosaic.v:237`, `:255-256` | mark the last issued beat, or drop the frame |
| R9 | reported | 24-bit per-frame counters (DPC, BNR "changed"): 16.28 M pixels against 16.78 M; 5120 columns above 3276 rows wrap. | `d9isp_dpc.v:367`; `d9isp_bnr.v:339` | 26 bits or saturate |
| R10 | reported | Live settings and unlatched statistics: ROI, LOW / HIGH_TH, SAT_TH, MIN_COUNT, the demosaic's Bayer phase are used live; MEAN_R/G/B, counts and FRAMES have no hold (a read sequence across an SOF mixes two frames). | `d9isp_awb.v:307-311`, `:475`; `d9isp_ae.v:364-368`; `d9isp_demosaic.v:457` | latch at SOF; snapshot hold or a sequence check on FRAMES |

### 3.2 Frame writer, scaler, RGB blocks

| # | Status | Item | Where | Fix |
|---|---|---|---|---|
| R11 | **fixed in the frame writer** 2026-12-18 (simulation, no dedicated test); confirmed (code) for the others | **An event in the clock of a status write is lost**: the set comes before the write case, the write wins. Frame writer ISR (toggle), and the same order in demosaic, gamma, scaler (reported), AE and AWB W1C status (reported). DPC, BNR, LSC and sharpening have the event win. | `d9isp_frmbuf_wr.v:186`, `:191`, `:200`; `d9isp_demosaic.v:148/155`; `d9isp_gamma.v:147/183`; `d9isp_scaler.v:199-226`; `d9isp_ae.v:234-247`; `d9isp_awb.v:167-175` | apply the set after the write (OR the event into the written value). Writer: ISR toggle ORs in the enabled `ev_start` / `ev_done` of the same clock (the IRQ handler's write-back of DONE meeting the next SOF lost READY). Demosaic, gamma, scaler, AE, AWB: open |
| R12 | reported | **An SOF in the middle of a line leaves the writer in F_DRAIN for ever**: the unfinished line is only offered in full bursts, `p_idle` stays low, `ev_done` never fires; all later frames are dropped until a flush or reset. HEIGHT = 0 does the same. | `d9isp_frmbuf_wr.v:312-313`, `:738-741`, `:755` | on `early` with `lx != 0` inject an end of line, or reset the planes once the AXI side is quiet |
| R13 | reported | **Flush can reset the plane FIFOs under a burst issued in the same clock**: `aw_quiet` is one clock old and does not include `issue`; an AW without data stays in the interconnect, every later burst is shifted by one. 2-clock window, needs a running stream at the flush. | `d9isp_frmbuf_wr.v:427`, `:464`, `:537-543` | `&& !issue` in `aw_quiet` / `drained_r`, gate `issue` with `!r_flush` |
| R14 | reported | Clear-on-read of CTRL one clock late: `ap_done` / `ap_ready` set between the sample and the clear is cleared unread (polling software only). | `d9isp_frmbuf_wr.v:174-176`, `:183`; `d9isp_scaler.v:191-192`, `:239` | clear in the clock RDATA is sampled |
| R15 | **fixed** 2026-12-18 (simulation, no dedicated test) | `drained_r` stale in the first F_DRAIN clock: `ev_done` can fire before the frame's last beat is written (one-beat frame, pause after a multiple of 16 words). | `d9isp_frmbuf_wr.v:271`, `:540` | `!b_in` in `drained_r` |
| R16 | **fixed** 2026-12-18 (simulation, no dedicated test) | Line-length FIFO without a full check: lines under 16 words with a long memory stall wrap it (32 lines read as empty). | `d9isp_frmbuf_wr.v:693`, `:697-701` | its fill level in `room`: `lcnt < 12` of 16 (4 slots for lines still in the pipe) |
| R17 | reported | Writer AXI side: BRESP ignored; a plane address or stride not a multiple of 16 gives full strobes on an unaligned AWADDR (up to 15 bytes before the buffer); `rst` clears `awv` / `wact` mid-burst. | `d9isp_frmbuf_wr.v:455`, `:471-473`, `:510`, `:522`, `:712` | sticky error bit; mask or reject the low 4 bits; hold the reset until the AXI side is quiet |
| R18 | reported | PIXELRATE trusted: 0 gives about 65535 outputs per beat (input stalled); a rate too large for WIDTHOUT gives no TLAST / EOF. | `d9isp_scaler_h.v:154`, `:229-233`, `:303`; `d9isp_scaler.v:364` | 0 as 65536; force TLAST / EOF at `l_end` |
| R19 | note | 4:2:2 / 4:2:0 memory formats (YUYV, UYVY, NV16, NV12) are not usable in `d9isp_top`: the scaler is built with IN422 = 0. The driver offers RGB24, BGR24, BGRX32, XBGR32, XBGR30, VUY24, XVUY32 only, so nothing is wrong today. | `d9isp_top.v:620-621`; `d9isp-video.c:29-35` | proposal P9 |
| R20 | style | Gamma: an SOF inside a frame starts the next frame without `ap_start`. Sharpening: THRESH / LIMIT defaults not scaled for BPC = 8. | `d9isp_gamma.v:245-259`; `d9isp_sharp.v:92-93` | |

### 3.3 Infrastructure, CSI-2, constraints

| # | Status | Item | Where | Fix |
|---|---|---|---|---|
| R21 | **fixed** 2026-12-18 (Tcl only: no Vivado run yet; check the timing report and the real WNS with the next build) | **CDC constraint: the FIFO RAM is excluded as destination, not as source.** `from_cells` contains `u_fifo/mem_reg*` of `d9isp_axis_cdc`; `-from <cell>` starts at all its clock pins, so the same-clock path RAM read port -> output registers becomes datapath-only (TIMING-16, as fixed before in `kria_isp_csi2rx.tcl`). | `constraints/d9isp_top.tcl:32-35` (exclusion at `:21`) | second loop for `d9isp_axil_cdc` only, or `&& NAME !~ $cdc/u_fifo/*`. Done: the `-from` cells exclude `$cdc/u_fifo/mem_reg*` |
| R22 | reported | **Register bus hang**: the decoder waits for B / R for ever; a slave reset from a GPIO (demosaic, gamma, scaler, writer) between the request and the response drops the answer, the whole port is dead until `s_axi_aresetn`. | `d9isp_axil_dec.v:181`, `:200`; `d9isp_axil_cdc.v:17`; `d9isp_demosaic.v:120` | timeout (about 2^16 clocks) with SLVERR; SLVERR from the slave side when the master side resets during `SS_WAIT` |
| R23 | reported, latent | CDC bridges assume a reset pulse long enough for the other side: `d9isp_axil_cdc` can replay the last write, `d9isp_axis_cdc` can send stale beats to the writer. Long pulses from `proc_sys_reset` today. | `d9isp_axil_cdc.v:67-72`, `:173`; `d9isp_axis_cdc.v:36-46` | reset stretched until the other side acknowledges (the scheme of `d9isp_csi2rx.v:168-190`) |
| R24 | reported | The receiver passes lines that belong to no frame: enable mid-frame gives the rest of the frame without TUSER; a frame start lost to a 2-bit ECC error appends the frame to the previous one. | `d9isp_csi2_unpack.v:127-129`; `d9isp_csi2_pkt.v:175-177` | `f_skip` reset to all ones, set at frame end, cleared by frame start only |
| R25 | reported | A soft reset cuts the stream mid-line without TLAST. | `d9isp_csi2rx.v:304-320` | see R8 / R12: downstream must take it |
| R26 | reported | 4 lanes: the last 1-3 bytes of a packet whose length is not a multiple of 4 (4208 RAW10: 5266 bytes) leave only when the shorter lanes deliver a trailer byte with `rxvalidhs` high. Holds on the board (`CSI2_RX_PLAN.md`). | `d9isp_csi2_lanes.v:107`, `:128-136` | at `ended`, one last word from the lanes still non-empty |
| R27 | reported | SoT error toggle flips every clock of a level (a 2-clock `errsoths` cancels itself); lane count crosses through plain 2-FF (two bits change from 1 to 4 lanes). | `d9isp_csi2rx.v:200-206`, `:267` | edge detect; change the lane count only while disabled |
| R28 | style | `wr_strb` ignored by all register files; `rxsynchs` registered and unused, lane FIFO overflow silent; per-VC counters include embedded and blanking data; no elaboration check on inconsistent clock options. | `d9isp_csi2_regs.v:194`; `d9isp_csi2_lanes.v:46`, `:51`; `d9isp_csi2_pkt.v:212-214`; `d9isp_top.v:52-54` | |

### 3.4 Timing paths to watch

- `d9isp_lsc.v:411-430`: DSP output -> +2048 -> `>>> 12` -> + black -> two compares in one clock (rounding constant
  into the DSP C port, register `v8`).
- `d9isp_awb.v:339-351`: up to four conditional 12-bit adds in series per colour at 4 ppc (pixels 0/2 and 1/3 share a
  colour: two adders and a 2:1 steer).
- `d9isp_frmbuf_wr.v:256-260`: TREADY combinational from TUSER / TVALID through to the CDC FIFO's pop.
- `d9isp_scaler_h.v:484-512`, `:547`: `cy` mux, `seq` select, `e_px` select into `w_d` on 120 bits.
- `d9isp_frmbuf_wr.v:612-657`: plane gearbox barrel shift plus the strobe mask.
- `d9isp_csi2_pkt.v:96-115`: header ECC (syndrome, 24-way compare, correction, FSM) in one byte clock, if the lane
  rate goes above 1104 Mb/s.
- `d9isp_ccm.v:296`: 29-bit three-input add per row (RND into the offset or the DSP C port).

## 4. Proposals

| # | Proposal | Gain |
|---|---|---|
| P1 | **Explicit end of frame through the pipeline** (`w_eof` of `d9isp_win5` as TUSER[1], or the row count of the previous frame), the idle timers as fallback only. | Removes the chained FLUSH timers (R7), their clock and line-period dependence and the 41 + 82 + 246 us tail; the last two rows no longer wait for the next SOF; the last frame before a stop completes. Raised by two independent parts of the review. |
| P2 | **Driver lifetime and stop order** (D2, D3); then the subdev active state (`v4l2_subdev_init_finalize`, `enable_streams`) in place of the private `fmt[]`. | Stream off and format changes in one frame; removes D7. |
| P3 | **AE in output terms**: relative dead band (R1), hysteresis (R3), saturation against a black-level-aware threshold or before AWB (R2), lines clamp (R4), fallback without a driver (R5). | Correct CONVERGED, no breathing, highlight protection that works. |
| P4 | **Register bus timeout** with SLVERR and a sticky "timeout, port n" bit in the information window (R22); one shared reset-handshake module for csi2rx, axil_cdc, axis_cdc (R23). | No dead register port. |
| P5 | **Writer robustness**: drop the rest of a frame when the plane FIFO is full and count it (today TREADY goes low into the scaler, which cuts lines upstream); status register with overflow, BRESP, short / long frame (R12, R13, R15-R17). | Recovery at the next frame, errors visible to the driver. |
| P6 | **Receiver frame gating and counters** (R24): lines dropped for room / parity, truncated lines, frames dropped; lane FIFO overflow flag. | Errors countable, not one sticky bit. |
| P7 | **AWB highlight handling**: smallest gain >= 1.0 and full scale to full scale after the black level; gate LOW / HIGH_TH per Bayer pair or quad. | No colour cast in clipped areas, white reaches 1023; unbiased gray world. |
| P8 | **Standard YCbCr**: programmable RGB -> YUV matrix (BT.601 578 / 730, BT.709) and range. Today the analog U / V scale (504 / 898, as the AMD core): a BT.601 decoder shows blue about 13 % low, red about 23 % high, V clips. | Correct colour in VUY24 / XVUY32 and the VCU path. |
| P9 | **NV12 / NV16 from the RGB pipeline**: build `d9isp_scaler_fmt` after the CSC in `d9isp_top` (R19). | VCU without a second conversion. |
| P10 | **Shadow tables swapped at SOF** for gamma (1024 x 3) and LSC, plus LSC read-back. | No frames with two tables mixed; `G_LSC` true after a reload (D10). |
| P11 | **Pre-filter above 2:1 downscale** (2x2 / 4x4 box stage before the vertical scaler); optional half-pixel centring. | No aliasing at 4656 -> 1280, shorter line ring. |
| P12 | **Do not hold the SOF while a block is not started** (demosaic, gamma, vertical scaler): drop the frame. | A start-order mistake cannot stall the sensor path. |
| P13 | Driver: sequence gaps for frames the writer skips, `V4L2_EVENT_FRAME_SYNC`; `isp->lock` not held across table loads (the AE interrupt thread waits on it); runtime PM; selection API for the ROIs; retire `d9isp-ae.c`. | |
| P14 | Image quality: LSC after BNR (or the LSC gain into BNR's index: corners are under-filtered today); DPC green with the four diagonal neighbours. | |
| P15 | Resources: win5 line buffer at PPC = 4 folded to half depth (URAMs in three instances), read enable on `lb`; `d9isp_axis_cdc` at 32 words in LUTRAM instead of about 2 RAMB36; `set_bus_skew` on the Gray pointers. | |

## 5. Order of work

1. **Driver only, no bitstream**: D1, D2, D3, D4; then D5-D11. Test: first start after module load without a dropped
   frame, stream off time, unbind while streaming, `kv_p1_soak.sh 10 30`.
2. **Constraint check, no RTL change**: R21 (Tcl fix done 2026-12-18; timing report of the RAM read path and the real
   WNS with the next build).
3. **RTL, one bitstream** (small and local): R11 in all blocks (writer done), R1 with R2 / R3 (AE), R12, R13, R15 and
   R16 (writer, done 2026-12-18 with R4 / R29 in the AE, simulation only),
   R22 (bus timeout), R24 (receiver gating), R6, R9. Simulation first (Verilator, the block test benches), then the
   board.
4. **RTL, structural**: P1 (explicit end of frame), then P5, P8 / P9, P10, P11.
5. Driver follow-up to step 3 / 4: status bits of the writer and receiver, the AE defaults, NV12.
