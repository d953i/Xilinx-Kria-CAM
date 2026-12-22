# d9isp_frmbuf_wr: frame buffer writer (v_frmbuf_wr compatible)

`sources/isp/d9isp_frmbuf_wr.v` is an own Video Frame Buffer Write: AMD's register map (Linux `xilinx_frmbuf` DMA
engine, `xlnx,axi-frmbuf-wr-v2.2`) and v_frmbuf_wr's port names, so it can take the place of `v_frmbuf_wr_0`
(IAS1) and `v_frmbuf_wr_ias0` (IAS0) under their cell names without a driver or device tree change. Phase 1,
item 2 of docs/ISP_PLAN.md (optional: for resources and behaviour, not for the clock). Designed, simulated and on
the KV260 2026-12-07 (`create_project.tcl` `FRMBUF own`, 14th argument of `build_project.tcl`; Board results).

| | v_frmbuf_wr 3.0 (HLS) | d9isp_frmbuf_wr |
|---|---|---|
| Registers | v_frmbuf_wr map, Linux xilinx_frmbuf | the same (CTRL with flush / auto-restart, GIE / IER / ISR, WIDTH, HEIGHT, STRIDE, VIDEO_FORMAT, three plane addresses, FID registers read 0) |
| Formats (this design) | 13 enabled (`HAS_*`), 12 reachable from Linux | the 12 reachable: RGB24, BGR24, BGRX32, XBGR32, XBGR30 (IAS1), VUY24, XVUY32, YUYV, UYVY, NV16, NV12, YUV444 planar |
| AXI4 master | 256-bit (4 ppc) / 128-bit, bursts of 128 beats, 16 outstanding (our settings) | 128-bit (HPC0's width: no width converter), bursts of up to 16 beats, never across 4 KB, 16 outstanding |
| When not started | holds the stream (back-pressure upstream) | takes and drops the stream (never stalls the pipeline) |
| Frame start | registers taken at ap_start | registers taken at the frame's SOF (a buffer programmed after ap_done is used for the next frame) |
| Clock | 333.333 MHz (IAS1, `FRMBUF_CLK_MHZ`, since 2026-12-17; 300 before), 200 MHz (IAS0) | built for 333 MHz (the PS-PL port limit) |

## Function

- **Stream**: AXI4-Stream video, PPC pixels per beat. RGB / YUV 4:4:4 pixel k = {comp 2, 1, 0} in
  `TDATA[3k*BPC +: 3*BPC]` (RGB: G, B, R from the low bits); YUV 4:2:2 / 4:2:0 pixel k = {C, Y} in
  `TDATA[2k*BPC +: 2*BPC]` (as the IAS0 scaler sends them; 4:2:0 chroma on the even lines). 8-bit memory formats
  take the upper 8 bits of each component.
- **Frames**: after ap_start the first SOF beat starts a frame and the registers are latched; beats before it are
  dropped. HEIGHT lines of WIDTH pixels: a longer line is cut (beats up to its TLAST dropped), a shorter one written
  as far as it goes; an SOF inside the frame ends it (a line it cuts is written up to there; that SOF beat and the
  rest of its frame are dropped, with auto-restart the next frame is written). HEIGHT = 0 writes only the first
  line (or its first beat). Before 2026-12-18 an SOF inside a line left the writer waiting for that line's end for
  ever: no ap_done, every later frame dropped (R12 in `D9ISP_PLAN.md`). ap_done and ISR[0] (interrupt with GIE and
  IER[0]) when the frame's last write response is in; ap_start clears unless auto-restart. ap_ready / ISR[1] at the frame start.
- **Overflow cut and status** (P5 of `D9ISP_PLAN.md`, 2026-12-20): when the writer cannot take the stream for
  STALL_MAX clocks in a row (memory too slow, the plane FIFO full), the rest of the frame is dropped (TREADY high,
  beats discarded) instead of holding the stream up, which cut lines upstream; the frame ends as a short frame and
  the next one is written whole. Own registers, not in AMD's map:

| Offset | Name | Content |
|---|---|---|
| 0x70 | STATUS | sticky, write 1 to clear: [0] overflow cut, [1] write error (BRESP SLVERR / DECERR), [2] short frame (an SOF before HEIGHT lines), [3] long frame (more lines than HEIGHT), [4] short line, [5] long line. Writing bit 31 also clears the longest stall |
| 0x74 | LAST | the last finished frame: [5:0] its flags (as STATUS), [31:16] lines written |
| 0x78 | COUNT | [15:0] overflow cuts, [31:16] short frames (saturating); any write clears |
| 0x7C | STALL | [15:0] STALL_MAX (read / write; reset STALL_MAX_DEFAULT 8192 clocks, 0 = never cut, wait as before), [31:16] longest stall seen (clocks, saturating) |

  The driver returns a buffer whose frame had an overflow cut, a write error or a short frame as
  `VB2_BUF_STATE_ERROR`, counts them (`status`: "writer status ..., errors, overflow cuts, last frame, stall limit,
  longest"; `D9ISP_G_STATUS` fb_*), and clears STATUS / COUNT at stream start and with `CLR_ERRORS`. Test
  `overflow_cut` (`test_frmbuf.py`).
- **Flush** (the driver's stop: halt, flush, wait for flush_done, reset): the stream is dropped, bursts already
  issued finish, the FIFOs are emptied, flush_done is set (cleared with flush). No burst is issued while the flush
  is set, and one issued in the clock of the flush write finishes before the FIFOs are emptied (R13, 2026-12-18).
- **Memory layouts** (driver format ids; DRM names give the byte order):

| VIDEO_FORMAT | V4L2 | Bytes in memory |
|---|---|---|
| 20 RGB8 | RGB24 | R G B |
| 29 BGR8 | BGR24 | B G R |
| 10 RGBX8 | BGRX32 (DRM XBGR8888) | R G B 0 |
| 27 BGRX8 | XBGR32 (DRM XRGB8888) | B G R 0 |
| 15 RGBX10 | XBGR30 | 32-bit word: R [9:0], G [19:10], B [29:20] |
| 21 YUV8 | VUY24 | Y U V |
| 11 YUVX8 | XVUY32 | Y U V 0 |
| 12 YUYV8 | YUYV | Y0 U Y1 V |
| 28 UYVY8 | UYVY | U Y0 V Y1 |
| 18 Y_UV8 | NV16 | plane 0 Y; plane 1 U V, every line |
| 19 Y_UV8_420 | NV12 | plane 0 Y; plane 1 U V of the even lines |
| 42 Y_U_V8 | YUV444P / YUV444M | planes 0, 1, 2: Y, U, V |

  The unused bits of the 32-bit formats are written 0, as AMD's core does (XR30 frames it wrote: bits 31:30 all 0).
  Y8 (GREY) is left out: the video node offers it only for a mono media bus format, which no scaler of this
  design produces. Plane addresses and STRIDE must be multiples of 16 bytes (`xlnx,dma-align = <16>` in the device
  tree, as now).

  **`IN422` 1** (2026-12-22, the IAS0 writer without a scaler in front, `SCALER0 none`): the stream is YUV 4:2:2
  only, pixel k = {C, Y} in `TDATA[2k*BPC +: 2*BPC]` (`TDATA_W` = 2 x PPC x BPC rounded up to bytes: 32 for the
  CSI-2 receiver's bus; `TDEST_W` 10 for its VC + data type, ignored), Cb on the even pixels. Formats: 12 YUYV8,
  28 UYVY8, 18 NV16, 19 NV12 (chroma of the even lines, not filtered). Any other VIDEO_FORMAT is written as YUYV8
  (the register reads back as written). No third plane, no RGB / 4:4:4 paths: the formatter and gearbox for them
  are not built. Linux: `xlnx,vid-formats = "uyvy", "yuyv", "nv12", "nv16"`; the video node needs
  `aosp,dma-420-from-422` to offer NV12 on the receiver's UYVY8_1X16 bus (kernel patch 0061 of the Android tree).

  Address width (2026-12-19): parameter `ADDR_W` (default 49, the ZynqMP HP / HPC port width; `d9isp_top`
  `MEM_ADDR_W`) is the number of address bits used; AWADDR stays 64 bits with the bits from `ADDR_W` on 0. Inside,
  addresses are kept in 16-byte units (bits [ADDR_W-1:4]). The plane address registers keep the same bits: bits
  [3:0] and bits from `ADDR_W` on read back 0 (v_frmbuf_wr kept all 64). Before, every address register, the line
  address adders and the AW address were 64 bits wide.

## Design

- **Frame control**: idle / waiting for SOF / running / draining; line and beat counters; one clock without a beat
  after each line's last beat (the gearboxes may then flush a partial word; costs one clock per line).
- **Formatter** (two register stages): per pixel the bytes of plane 0 (1 to 4 per format) and one byte each for
  planes 1 and 2, packed pixel after pixel.
- **Per plane** (`d9isp_fb_plane`; 1 to 3 planes by `HAS_SEMI` / `HAS_PLANAR`):
  - a gearbox in units of PPC bytes (k = 1..4 units per beat into 16-byte words) with byte strobes: bytes past the
    line's length (WIDTH x bytes per pixel) are not written, the line's last word may be partial;
  - a FIFO of {strobes, word} (144 bits, 2^FAW = 512 deep: two RAMB36) with two read stages (RAM output latch, then an
    output register that drives WDATA; 2026-12-17, for 333 MHz: before, the first word fell through from the RAM);
  - a line-length FIFO (words per finished line);
  - the burst scheduler: line address (plane address + line x STRIDE; the next one, address + STRIDE, is computed a
    clock ahead since 2026-12-17), words offered in the line; a burst is up to
    16 words, never across 4 KB and never past the line end; within a line that is still coming only full bursts.
- **AXI4 write**: round robin over the planes with a burst ready, AW registered, a queue of (plane, length) in AW
  order feeds W from that plane's FIFO (W may come before its AW), up to MAXB = 16 bursts in flight, B counted;
  AR / R tied off. AxCACHE 0011, AxPROT 0, AxQOS 0.

## Verification

`sim/isp/test_frmbuf.py` (`ISP_TOP=d9isp_frmbuf_wr python run_sim.py`): random frames in, an AXI4 slave model with
random AW / W / B stalls (it checks 16-byte beats, at most 16 beats per burst, none across 4 KB, WLAST, W before
AW allowed) writes a byte memory, and every format is compared byte by byte with the driver's layout, the bytes
between the line end and the stride and after the last line checked untouched.

| Test | What |
|---|---|
| regs | register read-back, ap_idle, flush_done set and cleared |
| all_formats | all 12 formats at 64 x 4, 8 PPC + PPC x 5 (width not a multiple of 16 bytes), 6 PPC x 3 |
| strides_and_4k | strides above the line length, buffers starting just before a 4 KB boundary, 1000- and 1920-pixel lines |
| auto_restart_frames | NV12 with auto-restart, three frames into two buffers (addresses changed between frames) |
| stream_irregular | a frame before ap_start, junk before the SOF, lines longer and shorter than WIDTH, a frame cut short by an early SOF (3 lines written, nothing more), the next frame whole |
| flush_mid_frame | halt and flush in the middle of a planar frame with AXI busy, then a whole frame |
| isr_write_at_frame_events | ISR writes back to back while frames start and end: no event lost (R11) |
| early_sof_mid_line | frames cut by an SOF at a random beat of a random line, 8 formats (NV12 odd / even lines): the cut line written up to the cut, ap_done, the next frame whole; HEIGHT = 0 (R12) |
| flush_at_burst_issue | the flush written 0..15 clocks around the issue of the first burst on a quiet AXI side: no burst without data, the next frame whole (R13) |
| throughput | 32-bit pixels, AXI always ready: 2048 beats in 2051 clocks (16 bytes per clock: 4.8 GB/s at 300 MHz) |
| high_address | (ADDR_W, 2026-12-19) plane addresses near the top of the ADDR_W-bit space with the planes crossing a 4 GB boundary (carry into the high word), YUV 4:4:4 planar, NV12, XR30; address registers read back with bits [3:0] and from ADDR_W on as 0; no AWADDR bit from ADDR_W on |

| partial_last_beat | widths 1366 and 1365 (a partial last beat at PPC 4) in all 24- and 32-bit formats |

All 8 pass at PPC 4 / 10 bits (IAS1), PPC 2 / 8 bits (IAS0), PPC 4 / 8 and PPC 2 / 10 (2026-12-07; the first
seven also a second time with other random stalls). Two bugs found on the way: an SOF in the clock between ap_start and the wait state
was dropped as idle traffic (the frame was lost; the driver can hit that too), and the FIFO room and queue
fill compares were evaluated 32 bits wide, so wrapped pointers looked full.

## Resources and timing

AMD: per-instance utilization of the routed `Kria-DUAL-AR1335_fb300` (`M:\kria_isp_check\frmbuf\amd_util.tcl`).
Own: out of context, placed and routed at 3.333 ns (300 MHz), xck26-sfvc784-2LV-c, -retiming
(`M:\kria_isp_check\frmbuf\frmbuf_ooc.tcl`).

| Instance | CLB LUTs (LUTRAM) | Registers | Block RAM (RAMB36) | DSP | Timing |
|---|---|---|---|---|---|
| IAS1, AMD v_frmbuf_wr_0 (4 ppc, 10 bits, 13 formats, 256-bit AXI) | 13,641 (353) | 20,837 | 16 | 1 | 300 MHz in the design, +0.081 ns |
| IAS1, d9isp_frmbuf_wr (PPC 4, BPC 10, HAS_RGBX10) | **3,294** (30) | **2,895** | **6** | 0 | 300 MHz, +0.031 ns |
| IAS0, AMD v_frmbuf_wr_ias0 (2 ppc, 8 bits, 12 formats, 128-bit AXI) | 8,212 (502) | 11,406 | 12 | 1 | 200 MHz in the design |
| IAS0, d9isp_frmbuf_wr (PPC 2, BPC 8) | **2,848** (30) | **2,608** | **6** | 0 | 300 MHz, +0.073 ns |

So about a quarter of the LUTs, an eighth (IAS1) to a quarter (IAS0) of the registers and half (IAS0) to three
eighths (IAS1) of the block RAM; together about 15.7k LUT, 26.7k FF and 16 RAMB36 less for the two writers.
Out-of-context numbers against routed in-design ones; the AMD writers' FIFOs are 513 x 256 bits per plane, ours
512 x 144. The IAS1 worst path is the 64-bit line address update (line address + STRIDE, 13 levels); narrower
addresses (the KV260's DDR ends below 2^36) would give it room.

Address width (2026-12-19, `M:\kria_isp_check\fb_aw\ooc.tcl`: out of context, placed and routed at 3.000 ns / 333 MHz,
PPC 4, BPC 10, without -retiming; the old line is the committed RTL before ADDR_W):

| Version | CLB LUTs | Registers | CARRY8 | WNS | worst path into la / la_inc / bq_addr / awa |
|---|---|---|---|---|---|
| 64-bit addresses (before) | 3,523 | 3,155 | 186 | +0.274 | +0.393 / +0.818 / +0.664 / +0.638 |
| ADDR_W 49 (default) | 3,319 | 2,850 | 171 | +0.114 | +0.275 / +0.350 / +0.789 / +0.688 |
| ADDR_W 40 | 3,277 | 2,706 | 165 | +0.107 | +0.240 / +0.924 / +0.318 / +0.949 |

So 305 registers and 204 LUTs less per writer at 49 bits (449 / 246 at 40), but no timing gain: the address paths
are set by the take decision in front of the line address enable (5-6 levels), not by the adder width, and the WNS
of these runs moves with placement (the worst path is elsewhere in each: formatter, gearbox, burst counter).

The HPC0 interconnect (`fb_interconnect`, both writers, the IAS0 clock crossing and AMD's 256 -> 128 width
conversion) takes another 2,570 LUT (686 LUTRAM) and 4,213 FF; with a 128-bit IAS1 writer its width converter
goes.

## Board results

`Kria-DUAL-AR1335_fbw` (the `_fb300` design with `FRMBUF own`: both writers own, IAS0 scaler AMD; WNS +0.011 ns),
KV260 2026-12-07, kernel, driver and device tree unchanged: both writers probe (`xilinx-frmbuf ... Probed`), idle.

- **IAS1** (`kv_fbw1_ab.sh`, AR1335 colour bars and fade, every format the video node offers: RGB3, BGR3, RX24,
  XR24, XR30, VU24, XV32 at 1920x1080, 1366x768, 4208x3120, against the same set captured with AMD's writer on
  `_fb300`): the pixel bytes of 31 configurations identical; the 3 others (32-bit formats at 1366x768, whose last
  beat has 2 of 4 pixels) differ in the line's last two pixels in about a third of the lines, and there it is
  AMD's writer that is wrong: d9isp_frmbuf_wr's frames equal the scaler model (from the 1:1 capture) on every pixel,
  AMD's miss it in 268 pixels. The 24-bit and XR30 captures at 1366 come back empty with both writers (the driver
  refuses that width). Whole files differ more often because AMD's writer also fills the bytes between a line's
  end and its next 32-byte boundary (the stride) with left-over pixel values; d9isp_frmbuf_wr leaves them alone.
- The scaler A/B (`kv_scaler_ab.sh`, 29 frames against `scaler_amd`): 27 files identical, the other two (VU24 at
  4208x3120, stride 12640 for 12624 bytes of pixels) identical in every pixel byte: the same padding effect.
- 10-bit 4800x3600 at 30 fps (2.1 GB/s through the 128-bit writer): 12 of 12 frames identical to the VPSS, 30.01
  fps, no line or frame dropped; colour bars md5 0cdabc27 4 of 4; IAS1 30.01 fps at 1920x1080, 4208x3120, 1280x720.
- **IAS0** (AP1302 behind AMD's scaler): the AP1302 test pattern differs from boot to boot and cycles through a few
  pictures, so the check is against the scaler model within one session (`model_states.py`, ISP_SCALER.md): all
  ten formats the node offers (YUYV, UYVY, NV16, NV12, RGB3, BGR3, RX24, XR24, VU24, XV32) at 1:1, 1280x720,
  1366x768 and 960x540: **240 of 240 frames exact** (the 32-bit formats' unused byte 0, as AMD's).

## Driver: plane sizes and the one STRIDE (2026-12-22)

The writer (like AMD's v_frmbuf_wr) has one STRIDE for all planes; the Linux capture node (xilinx-dma.c, used by
IAS0) writes it with the bytes per line of plane 0. For the formats with one buffer per plane (NM12, NM16, ...)
the driver sized each plane from its own bytes per line, so a request that pads plane 0 only got a chroma plane
that was too small.

- **What happened:** after boot the node's default is YUYV with 3840 bytes per line and no plane count.
  `v4l2-ctl --set-fmt-video=...,pixelformat=NM12` clears the bytes per line of as many planes as the driver reports
  (none), so plane 0 kept 3840 and plane 1 got 1920 bytes per line and 1920 x 540 bytes. The writer placed the 540
  chroma lines 3840 bytes apart: 1 MB past the end of the plane with every frame. What lay there in the CMA area
  was sometimes memory of Android processes: launcher3, Settings and system_server crashed on pointers
  0x7f7f7f7f... (the chroma of a grey scene), 2026-12-21 20:57 and 2026-12-22 00:08.
- **How it was found:** `memcanary` (a process that holds 1.3 GB filled with an address pattern, compares it every
  few seconds and prints the physical address of every change) next to the test sequence after a boot. During the first
  IAS0 stream it reported 1920-byte runs 3840 bytes apart behind two chroma planes, and later 1 MB at once.
- **Fix:** kernel patch 0060 (`_build_scripts`): the other planes take plane 0's bytes per line (plane 1 is then
  3840 bytes per line and 2,073,600 bytes), the buffer queue drops a buffer whose plane is too small for its lines
  at that stride, the default format reports its plane count. The writer RTL is unchanged.
- **Test** (`kv_canary.sh`, phase `ias0p`: NM12 with `bytesperline=3840`, 150 frames, memcanary running):
  kernel #32 without the patch: memory changed in every run (up to 65,072 words per scan); kernel #34 with it: 0
  changes, also for the first stream after boot. A padded frame holds the same picture in the first 1920 bytes of
  each 3840-byte row of both planes, and the rest of each row stays untouched.
- The d9isp driver (IAS1, IMX519) is not affected: one buffer, sized from the bytes per line for both planes. The
  Ubuntu kernel on the SD card has the same AMD code and does not have the patch yet.