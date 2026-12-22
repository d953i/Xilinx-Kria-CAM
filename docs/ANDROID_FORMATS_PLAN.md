# NV12 and other YUV formats for the Android PL designs (kv260_vcu / kv260_plc): plan

2026-12-19. Scope: the PL designs the AOSP17 KV260 images load (`_build_scripts/_configs_zynqmp_aosp17/kv260_pl.conf`:
`kv260_vcu` = Kria-TRIPLE-CAM with the VCU, `kv260_plc` = that plus the PL compositor and the RGBA -> NV12
converter): the cameras into Android's camera HAL and the VCU, and the display path.

## Where it stands

| Path | Today | Consequence |
|---|---|---|
| IAS1 (AR1335) and RPi (IMX519) d9ISP pipelines, `d9isp.ko` | The scaler is built with `CSC 1`, `IN422 0`: out RGB or YUV 4:4:4 only (`d9isp_scaler_fmt`, the 4:2:2 / 4:2:0 output stage, is generated only with `IN422`). The writer is built with `HAS_SEMI 1` / `HAS_PLANAR 1` (defaults, not set by `d9isp_top`), so its NV12 / NV16 / YUYV / UYVY / YUV 4:4:4 planar logic is already in the bitstream, but nothing can feed it 4:2:x. `d9isp-video.c` lists 7 formats: RGB24, BGR24, BGRX32, XBGR32, XBGR30, VUY24, XVUY32. | The camera HAL gets RGB24 only, through `hardware/interfaces` patch 0001 (libyuv RAWToI420 per frame on the CPU, then a second copy into the output buffer). Recording and VCU encoding of these cameras need a CPU colour conversion. |
| IAS0 (AP1302 YUV 4:2:2), xilinx-dma + frame writer | The IAS0 scaler (`IN422 1`, `CSC 2`) gives NV12 through the writer (`xlnx,vid-formats` includes nv12). | Works: NV12 1080p 30 fps in the HAL (2026-12-18). |
| PL compositor (`pl_compositor.v`, `drivers/gpu/drm/pl_compositor`) | Layer formats ABGR8888, XBGR8888, ARGB8888, XRGB8888, RGB565, BGR565 (CTRL [3:1]). No YUV. | The VCU decoder's NV12 output and camera previews are composed by the GPU into an RGBA layer (`c2.vcu.*`, zero-copy only up to the GPU); none of them can be a hardware plane. |
| RGBA -> NV12 converter (`rgba2nv12.v`, `/dev/rgba2nv12`) | RGBA in, NV12 out for the encoder (screen recording, scrcpy). | Fine for 8-bit 4:2:0; no NV16 / 10-bit. |
| VCU encoder `c2.v4l2.avc.encoder` | NV12 input. | Camera frames must reach it as NV12 in a buffer the encoder can import. |

Colour: the d9ISP CSC (`d9isp_scaler_h.v`) had BT.601 luma, Y = (306 R + 601 G + 117 B) >> 10, but AMD's analog
U / V scale (504 / 898, not 578 / 730; D9ISP_PLAN P8): a BT.601 decoder shows blue ~13 % weak, red ~23 % strong.
Android's camera stack assumes BT.601 full range (JFIF) for YCbCr_420_888 / JPEG. Since 2026-12-19 the scaler has a
`CSC_MATRIX` register (0 AMD, 1 BT.601 full, 2 BT.709 full; ISP_SCALER.md) and the driver sets 1 (2 for
`V4L2_YCBCR_ENC_709`). Limited range: CSC_MATRIX 3 / 4 since 2026-12-20 (open questions below).

## Plan

### Phase 1: NV12 / NV16 / YUYV / UYVY from the IAS1 and RPi pipelines (the main item)

**Status 2026-12-19**: steps 1, 2 and 5 (HAL) done in sim / compile, not on the board yet. `d9isp_scaler`:
`OUT422` + `CSC_MATRIX`; `d9isp_top`: `HAS_SUB_OUT` (default 1), INFO [23]; sims: `test_scaler_out422` 7/7 (PPC 4 /
BPC 10, PPC 2 / BPC 8, incl. all matrices and saturated colours), `test_scaler` 16/16, `test_scaler422` 6/6, `test_top`
async / sync / min 4/4 (`nv12_frames`: NV12 bit-exact through the writer), `test_isp` 19/19. `d9isp_scaler_fmt`: one more
line-buffer read stage for 400 MHz: OOC 400 MHz WNS 0.000 ns with the 0.2 ns extra uncertainty (was +0.103 without
OUT422), +536 LUT / +813 FF / +2 URAM per pipeline (ISP_SCALER.md). Driver: NV12 / NV16 / YUYV / UYVY (first in ENUM_FMT when INFO [23]),
W=1 clean, both copies identical. HAL: `hardware/interfaces` 0003 ranks MJPEG < RGB24 < YUV at equal size / fps
(the sort was unstable: NV12 vs RGB24 at one size was a coin toss). Next: the bitstream (user), step 4 board tests.

1. **RTL: the 4:2:x output stage behind the RGB -> YUV conversion.** `d9isp_scaler`: a parameter (e.g.
   `OUT422 = 1`) that generates `d9isp_scaler_fmt` after the CSC 1 path too (today `if (IN422)`); `COLORMODEOUT`
   2 (4:2:2) and 3 (4:2:0) then accepted with `COLORMODE` RGB. `d9isp_scaler_fmt` already takes 4:4:4 and gives
   {C, Y} pixels, 4:2:0 chroma on the even lines, one line behind, exactly what the writer's NV12 / NV16 / YUYV /
   UYVY formats take (that is the IAS0 path, on the board). `d9isp_top`: pass it (`SCALER_SUB_OUT`), report it in
   the INFO word 2 (a free bit, e.g. [23]) so the driver offers the formats only when present.
   - Cost: the 4:2:0 line buffer (Y + chroma of one output line; IAS0's `u_fmt` is in UltraRAM) and the chroma
     filters, per pipeline. URAM in `kv260_plc`: 41 / 64, so +2 to +4 fits. LUT/FF: measure (IAS0's block is the
     reference). CLB use is 99 % in `kv260_plc`: watch placement.
   - Timing risk: IAS1's scaler runs on isp_clk 400 MHz; `d9isp_scaler_fmt` has been timed only at 200 MHz (IAS0).
     First an OOC run at 400 MHz of `d9isp_scaler` with the stage, then the full build.
   - Width / height of 4:2:x must be even (the fmt stage pairs pixels and lines): the driver aligns.
   - Sims: `test_scaler` gets the CSC 1 + 4:2:2 / 4:2:0 cases (bit-exact against a Python model built from the
     existing 4:2:2 model), `test_top` / `test_isp` an NV12 frame end to end through the writer.
2. **Driver (`d9isp-video.c`, both copies: `_configs_kernel` master and the AOSP17 copy, kept identical).**
   - Formats: NV12 (writer id 19), NV16 (18), YUYV (12), UYVY (28); optionally YUV444M / YUV 4:4:4 planar (42).
     The table gets the plane layout (bytes per pixel of plane 0, a second plane with its vertical subsampling);
     `bytesperline` = Y stride, `sizeimage` = Y + UV plane, plane 1 address = plane 0 + stride x height (aligned to
     16) into `FB_ADDR2` (0x3C); single-planar NV12 first (the HAL supports NV12 and NV12M; NV12M later if needed).
   - Media bus codes on the scaler source pad: `MEDIA_BUS_FMT_UYVY8_1X16` / `UYVY10_1X20` (4:2:2) and
     `MEDIA_BUS_FMT_VYYUYY8_1X24` / `VYYUYY10_4X20` (4:2:0, AMD's choice for the VPSS), `d9isp_code_fits` and
     `d9isp_scaler_start` (`COLORMODEOUT` 2 / 3).
   - Format order: NV12 first in ENUM_FMT, so the camera HAL and GStreamer pick it; `d9isp_aosp_format` (merged
     0047) prefers NV12. Colorspace fields: `V4L2_COLORSPACE_SRGB` / `V4L2_YCBCR_ENC_601` / `V4L2_QUANTIZATION_FULL_RANGE`.
   - Even width / height enforced for 4:2:x in try_fmt; `aosp,frame-sizes` are all even already.
3. **Device trees**: nothing for the d9ISP nodes (formats come from the INFO word). Check the old
   `xlnx,axi-frmbuf-wr-v2.2` nodes of IAS1 / RPi in `zynqmp-kv260-vcu.dtso` are not bound (the d9isp node owns the
   writer).
4. **Board tests**: v4l2-ctl NV12 / NV16 / YUYV / UYVY at every `aosp,frame-sizes` size on IAS1 and RPi
   (pixel check against the RGB capture converted with the same matrix: a `kv_fbw1_ab.sh`-style A/B), 30 fps steady,
   `kv_p1_soak.sh 10 30` on Ubuntu, then the AOSP HAL: preview + still + video with NV12, CPU load before / after
   (RGB24 path vs NV12), fps.
   **Ubuntu done 2026-12-20** (plc5p bitstream, Ubuntu SD card, d9isp.ko from `_configs_kernel`):
   - A/B (`kv_yuv_ab.sh` on the board, `yuv_ab.py` with numpy): the XR30 capture of the same frame (10-bit scaler RGB
     = the CSC input) through the sim model (`test_scaler.csc` MATRICES 1 / 3, `test_scaler422.down`, the 4:2:0
     column filter, upper 8 bits) against NV12 / NV16 / YUYV / UYVY and NV12 limited range, at 1920x1080, 1280x720
     and 640x480. IAS1 colour bars and IMX519 colour bars + PN9: **45 of 45 bit-exact** (Y and C, max difference 0).
     XR30 word order: B in bits 29:20, R in 9:0 (the writer's XBGR order, not V4L2's XRGB2101010 description).
   - IAS1 PN9 (AR1335 0x0600 = 4): no frames reach memory while PN9 is on. Not a d9ISP fault: the AR1335 sends its
     PN9 link test pattern with CSI-2 data type 0x33 (user defined), same size (3120 lines of 5260 bytes); the
     receiver (`d9isp_csi2rx`, DT 43) passes RAW10 only, so the DPC sees no frame. The IMX519 PN9 is RAW10 and
     streams. IAS1 second pattern instead: 3 (fade-to-grey bars), **15 of 15 bit-exact** (60 in all). The sysfs
     `status` now shows the receiver's last VC0 data type and size (`csi2 vc0 data type 0x2b, 3120 lines, ...`).
   - `kv_p1_soak.sh 10 30` (RGB24, 3 cameras): passed, 30 start/stop cycles without failure, no receiver error bits,
     AE requests all answered, 2724 I2C reads without failure; one "AE Request Timeout: 8" line at the log dump.
5. **Camera HAL**: with NV12 offered, `hardware/interfaces` 0001 (RGB24 input) is no longer used by the d9ISP nodes;
   keep it as a fallback until the board test passes, then decide (comment it out in the patch list, not delete).
   **Done 2026-12-20**: `a17_3_prep_device.sh` skips 0001 (the file stays); 0002-0006 apply without it (line
   offsets only). RGB24-only bitstreams (before 2026-12-19) then have no colour format in Android: drop the skip.

### Phase 2: camera to encoder without CPU conversion

**Status 2026-12-19**: step 6 measured on the KV260 (Open Camera, IMX519 1080p30 recording + 720p preview: Camera
API1 / MediaRecorder CameraSource, recording stream 1920x1080 YCbCr_420_888 = NV12 on minigbm, `c2.v4l2.avc.encoder`
surface input). CPU per second: camera HAL output thread 500 ms (NV12 -> I420 of the frame, I420 -> NV12 per output,
scale for the preview), encoder component thread 414 ms (75 % in `NalParser::locateNextNal`: the SPS / PPS cache
scanned every whole frame byte by byte in the uncached VCU output buffer, not a pixel copy), system 57 % of 4 cores.
Step 7: `hardware/interfaces` patch 0005 (NV12 frame -> NV12 outputs cropped / scaled straight from the V4L2 buffer,
libyuv CopyPlane / NV12Scale) and `external/v4l2_codec2` patch 0004 (SPS / PPS from the first 4 KB up to the first
slice) in `_configs_zynqmp_aosp17`. On the board 2026-12-20 (same recording): HAL output thread 336 ms, encoder
component thread 128 ms, system 47 %; the video decodes (282 frames, 1080p30) and photos (JPEG through the YU12 path)
look right, no HAL errors. Step 8 (Ubuntu) done 2026-12-20, see below.

6. **Recording path check**: Camera2 -> MediaRecorder / MediaCodec input surface -> gralloc buffer
   (IMPLEMENTATION_DEFINED with VIDEO_ENCODER usage) -> `c2.v4l2.avc.encoder`. Find what gralloc gives for that
   usage (must be NV12, physically contiguous / dma-heap so the encoder can import it) and how many copies the
   external camera HAL still makes (V4L2 buffer -> its YU12 frame -> output buffer: two with NV12 input, NV12 ->
   I420 -> NV12).
7. **Fewer copies in the HAL** (only if step 6 shows the CPU is the limit): an NV12 -> NV12 fast path in
   `ExternalCameraDeviceSession` (copy the V4L2 NV12 frame straight into an NV12 output buffer, skip the YU12
   frame), as a further `hardware/interfaces` patch. True zero copy (export the V4L2 buffers as dma-bufs and hand
   them to gralloc) needs an own camera HAL: out of scope here, noted.
8. **Ubuntu side, same RTL**: GStreamer `v4l2src ! video/x-raw,format=NV12 ! omxh264enc` without a CPU
   `videoconvert` from RGB; d9isp-qt shows NV12 (or keeps RGB).
   **Done 2026-12-20** (GStreamer 1.28, `v4l2h264enc` on allegro; there is no omx): `_configs_v4l2/camera_to_h264.sh`
   sets the d9isp source pad to 4:2:0 (0x2100) and asks v4l2src for `NV12,colorimetry=bt601` when the video node
   lists NV12 (`RGB=1` keeps the videoconvert path). `d9isp-video.c` (both copies) keeps the colorspace SMPTE170M /
   REC709 for YUV when asked: v4l2src failed with "does not support bt601 colorimetry" when the driver answered
   sRGB. The recording is limited range end to end (Y 16..235, MP4 `color_range=tv`, `bt470bg`).

   | Camera, 1920x1080 | Path | Frame rate | CPU (4 cores, whole run) |
   |---|---|---|---|
   | IAS1 | NV12 from the ISP | 30 fps (600 frames in 20.0 s) | 15 % |
   | IAS1 | RGB + videoconvert | 4.8 fps | 77 % |
   | IMX519 | NV12 from the ISP | 9 fps (the full-resolution sensor mode `configure_imx519_rpi.sh` sets) | 5 % |
   | IMX519 | RGB + videoconvert | 5.0 fps | 75 % |

   The MP4s decode clean (Constrained Baseline, 599 / 599 frames). d9isp-qt shows NV12 since 2026-12-20: zero copy
   on the DisplayPort video plane (kernel patch 0019, `ISP_DRIVER.md`), 1 % CPU against 95 % for RGB.

### Phase 3: YUV layers in the PL compositor (`kv260_plc`)

**Status 2026-12-19**: step 9 RTL done in sim (`sources/display/pl_compositor.v`, `sources/display/sim`): one
shared converter on the aclk side, so every layer can take YUV (`NYUV` = `NL` by default, CONFIG[7:4]); NV12 / NV21 /
NV16 / NV61 / YUYV / YVYU / UYVY / VYUY, BT.601 / BT.709, limited / full (Q12, within 1 of floating point); Verilator
bit-exact for NL 4 / 5 / 8 and NYUV 1, negative controls fail. Converter 4 pixels per aclk, R held meanwhile (RREADY).
Step 10 driver done (compiles W=1; old cores report NYUV 0 and keep RGB only; on the board with the old bitstream
2026-12-20, home layers stay DEVICE). Before (old bitstream): Next Player, HEVC 1080p30, the video layer is CLIENT
(GPU), SurfaceFlinger 332 ms CPU/s, about 8 missed frames/s. OOC NL 5: WNS +0.135 ns, +1.1k LUT, +1.2k FF, +2 BRAM,
+12 DSP. Full build `Kria-TRIPLE-CAM_plc5y` (NL 5, NYUV 4: the block design's module reference took NYUV's
own default; `create_project.tcl` now sets `CONFIG.NYUV`): WNS +0.040 ns, WHS +0.002 ns, LUT 73.6k (62.8 %, +1.3k),
CLB 98.3 %, BRAM 63.9 %, DSP 34.9 %. On the board 2026-12-20 (kernel #29): step 11 done: the 720p H.264 clip's
video layer is DEVICE, plane 0 scans out the VCU decoder's NV12 buffer (BT.709 limited from the stream),
SurfaceFlinger 126 ms CPU/s (was 214, no RenderEngine work), 22 missed frames per run (was 38); decoders unchanged
(AVC 32.8 / HEVC 65.7 fps); colours on the monitor checked by eye (right). 1080p on the 720p mode stays CLIENT:
the compositor does not scale. A compositor scaler is **not planned** (dropped 2026-12-20): the GPU path holds 60 fps
(table below) and the design is at 98 % CLB.
Frame intervals 2026-12-20 (`Kria-TRIPLE-CAM_plc5p`, 1280x720 at 60 Hz, Next Player, 30 s H.264 High test clips (testsrc2)
at 60 fps, 20 s measured, SurfaceFlinger timestats present-to-present of the video layer: every frame counted):

| Clip | Video layer | Frames/s | 15-17 ms | 18 ms+ | 25 ms+ | Dropped | surfaceflinger CPU |
|---|---|---|---|---|---|---|---|
| 1080p60 | CLIENT (GPU scales) | 60 | 96.6 % | 2.2 % | 0 | 0 | 374 ms/s |
| 720p60 | DEVICE (plane 0, NV12) | 60 | 99.6 % | 0.4 % | 0.24 % (3 x 31-33 ms) | 3 | 230 ms/s |

Against the 2026-12-15 reference (all but ~2 % of the intervals under 25 ms): 1080p60 now has none of them at 25 ms
or more (a second run: 1 of 1267), and 720p60 on the YUV plane is steady at 16-17 ms. The VCU decoder process takes
about 200 ms CPU/s in both; the player app itself about 800 ms/s.

**Compositor size, 2026-12-21** (in the ZCU104 and KV260 designs and on both boards since 2026-12-21). Same registers and same
pixels out; out of context for the ZCU104 part, 8 layers / 8 YUV layers, 333 MHz aclk / 300 MHz pclk, placed and
routed: 5695 -> 3194 LUT, 6884 -> 3359 FF, 344 -> 139 CARRY8, 61 -> 77 DSP, BRAM unchanged (62); WNS +0.116 ns
(was +0.212). What changed:

- layer registers in distributed RAM (shadow set as written, active set as its readers need it); a commit copies
  them layer by layer (11 aclk per layer, register accesses wait meanwhile);
- the fetcher unpacks every format, the line buffers always hold A, B, G, R: no format multiplexer per layer on the
  pixel side; RGB565 / BGR565 beats take two clocks like packed YUV (the driver's line budget counts them as 2x);
- window test per layer by start / end flags and a pixel counter, the lines worked out one layer per pixel clock;
- alpha product and its rounding in a DSP per layer, the YUV sums in DSP post-adders (`plc_mac`).

For software: the commit window closes one line earlier, so a mode needs 3 or more blanking lines (driver:
`MODE_VBLANK_NARROW`); a VSYNC that ends with the frame is programmed with end line 0. Test: `tb_pl_compositor.sv`
phase 6 (window edges, 3 blanking lines, late commit, read-latency sweep), layer register read-back; Verilator
8/8, 8/4, 4/4, 5/5 PASS, 13 of 13 injected faults fail. ZCU104 full build: WNS +0.268 ns (was +0.139), 10.8k LUT (was
13.2k); on the board 12 display modes without underrun, video and UI frame rates as before.

KV260, 2026-12-21, build `Kria-TRIPLE-CAM_plc5p_sz` (plc5p_rv4 with this compositor, 5 planes): WNS +0.071 ns (rv4
+0.063), WHS +0.002; LUT 72.9k (62.3 %, -1.7k), FF 105.5k (-2.4k), DSP 452 (+13), BRAM 99, CLB 97.9 %; the compositor
alone 4292 -> 2738 LUT, 4749 -> 2652 FF (synthesis). On the board under Android, the same tests before and after: 12
display modes without underrun, 720p60 video on an NV12 plane, rgba2nv12 bit-exact to 4K, VCU decoder AVC 1080p 32.4 /
HEVC 720p 64.6 fps, IAS0 30 / IMX519 60 / IAS1 30 fps, 35 d9ISP control cases; 10 min with the three cameras and video
together plus 30 start/stop cycles: 0 underruns, 0 AXI errors, no CSI-2 error bits, 0 failures.

9. **RTL**: NV12 (and NV16, YUYV / UYVY) layers, on a subset of the 8 layers (e.g. 2 video layers, a parameter
   `NYUV`), to keep DSP / LUT use down:
   - fetch: plane 0 row + plane 1 row (4:2:0: the chroma row of line y / 2, fetched on every line or kept for two);
     the line buffers fit (NV12 is 1.5 B per pixel, less than 4);
   - chroma up-sampling: horizontal linear (or replicate), vertical replicate for 4:2:0 at first;
   - YCbCr -> RGB, BT.601 / BT.709, full / limited range (3x3 matrix + offsets, 8-bit out), selected per layer;
   - layer registers: FORMAT codes 6.. for the YUV formats, a CSC field in CTRL, plane 1 address in +0x18 / +0x1C
     (free in the 0x20 layer window).
   - Timing: pclk is 300 MHz at the PS8 limit (slack +0.067 on the blend today): the CSC must be pipelined ahead of
     the blend, on aclk at the line buffer write side if possible (convert while filling the line buffer, so the
     pixel side stays RGB and unchanged).
10. **DRM driver (`pl_compositor.c`)**: the YUV formats on the video planes, plane properties `COLOR_ENCODING` /
    `COLOR_RANGE` (drm_plane_create_color_properties), two-plane framebuffers (gem dma, offsets / pitches of plane 1).
11. **drm_hwcomposer**: it assigns a layer to a plane when the plane lists the format; check that the VCU decoder's
    output (NV12, `c2.vcu.*` zero-copy buffers) gets a hardware plane (dumpsys SurfaceFlinger: DEVICE, not CLIENT),
    that the buffers are contiguous (the compositor has no IOMMU / scatter-gather) and that the dataspace from the
    stream (BT.709 limited for most video) reaches COLOR_ENCODING / COLOR_RANGE. Measure GPU load and frame
    intervals in the player before / after (1080p60 H.264, 2026-12-15 reference: all but ~2 % under 25 ms).

Phase 4 (further formats on demand: XV15 / XV20 10-bit for HEVC Main10, Y8 / GREY, NV16 / NV21 from rgba2nv12)
removed from the plan 2026-12-20.

## Order and checks

Phase 1 steps 1-2 first (RTL in sim + OOC 400 MHz, driver W=1), then one bitstream for both `kv260_vcu` and
`kv260_plc` (replaces `bitstreams/*.bit`), board tests (Ubuntu, then Android). Phase 2 needs only software. Phase 3
is a separate RTL + kernel + hwcomposer change on `kv260_plc` (the other session's design: coordinate).

Open questions:
- Should IAS1 / RPi keep RGB24 as well (Ubuntu d9isp-qt, the A/B tests): yes, the formats are added, nothing taken out.
- Full vs limited range for the encoder: Android's camera path is full range (JFIF); the VCU stream signals what
  the encoder is told. Check what `c2.v4l2.avc.encoder` writes into the VUI before choosing.
  **Checked 2026-12-20**: the recording said `color_range=tv` (limited, BT.601) while Y spanned 0..255: the VCU
  driver (allegro) writes the VUI from the raw queue's colour fields, `c2.v4l2` sets none (default = limited), and
  the camera's preview / video streams have dataspace 0, which SurfaceFlinger / RenderEngine and Codec2 treat as
  limited range too. Fix (user's choice): the d9ISP gives limited range (scaler CSC_MATRIX 3 / 4, INFO [27]), the
  driver when asked (`V4L2_QUANTIZATION_LIM_RANGE`), the camera HAL asks (`hardware/interfaces` 0006) and makes the
  JPEG (and CPU-read YUV outputs) from a full range copy. Sims bit-exact; build `Kria-TRIPLE-CAM_plc5l`.
  The HAL must set a valid colorspace (sRGB) and, single-planar, `priv = V4L2_PIX_FMT_PRIV_MAGIC`: the V4L2 core
  otherwise drops the quantization. Build: impl_1 missed timing (CLB 98.5 %, placement variance; utilization as
  plc5y), the AltSpreadLogic_high placement plus a post-route phys_opt met it (ISP clock +0.142 without the 0.20
  build margin, fb_clk 0.000, WHS +0.004). **On the board 2026-12-20**: HAL "YUV limited range" for IMX519 and IAS1;
  raw d9ISP NV12 Y 16..84 (mean 30.0) vs full range 0..83 (mean 16.2) on the same dark scene; recording flagged
  `tv`, decoded Y mean 27 (rare dips below 16 are coding noise); the photo is full range (`pc`, Y from 0); the 720p
  video layer stays DEVICE. Old bitstreams: the driver answers full range and the HAL keeps the JFIF path.
  Timing follow-up 2026-12-20: the worst fb_clk paths ran from the PS8 HPC0 port (WREADY) into fb_interconnect couplers
  that the placer had put in X0Y0, a region away from the PS8 interface. `constraints/kv260_vcu.xdc` now keeps
  fb_interconnect in `pb_ps_side` (alone: fb_clk +0.071 on the impl_3 flow) and `create_project.tcl` adds an M00
  register slice. `Kria-TRIPLE-CAM_plc5p` met on the default directives (ISP clock +0.205 without the build margin,
  fb_clk +0.008, WHS +0.010; the same directives gave -0.249 before) and works on the board (recording, playback).
- IAS1 with the AR1335 PN9 test pattern: **answered 2026-12-20**, the sensor sends it as CSI-2 data type 0x33 and
  the RAW10 receiver drops it (Phase 1 step 4 above). Nothing to change in the RTL.
- Ubuntu with the plc5p (or any KV260_VCU) bitstream needs the AFI widths the AOSP17 `pl.scr` writes (FD615000
  [11:8] = 0xA, FF419000 [9:8] = 0, AFIFM0-5 RD/WRCTRL [1:0] = 0) in its boot.scr before booting the kernel: the
  QSPI Image A FSBL leaves LPD AFI at 0x200 and the VCU registers behind HPM0_LPD hang the AXI bus (all four A53 stop
  after systemd-logind). U-Boot's hush took the `setexpr ... '&' / '|'` lines at the top level of the script, not
  inside `setenv` macros.
