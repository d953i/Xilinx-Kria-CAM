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
`V4L2_YCBCR_ENC_709`). Limited range: not done (Phase 4 if the encoder needs it).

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
5. **Camera HAL**: with NV12 offered, `hardware/interfaces` 0001 (RGB24 input) is no longer used by the d9ISP nodes;
   keep it as a fallback until the board test passes, then decide (comment it out in the patch list, not delete).

### Phase 2: camera to encoder without CPU conversion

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

### Phase 3: YUV layers in the PL compositor (`kv260_plc`)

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

### Phase 4: further formats (on demand)

12. **10-bit 4:2:0 for the VCU** (HEVC Main10): writer format XV15 (`Y_UV10_420`, 3 x 10 bits in 32, id 23 in
    `xilinx_frmbuf`) and XV20 (`Y_UV10`, 4:2:2, id 22): the pipelines are 10 bits up to the writer (OBPC 10 on IAS1), so only
    the writer's packing is new. Driver formats `V4L2_PIX_FMT_XV15` / `XV20` (Xilinx fourccs in the BSP kernel),
    the encoder's 10-bit input in Codec2 (`c2.v4l2` profile support) to check first. P010 is what Android's gralloc
    knows (YCBCR_P010); XV15 would need a conversion or gralloc support, so check before building.
13. **Y8 / GREY** (mono, e.g. for computer vision): the writer's plane 0 of NV12 alone (id 24); cheap.
14. **rgba2nv12**: NV16 / NV21 out only if an encoder input needs them; nothing asks for it now.

## Order and checks

Phase 1 steps 1-2 first (RTL in sim + OOC 400 MHz, driver W=1), then one bitstream for both `kv260_vcu` and
`kv260_plc` (replaces `bitstreams/*.bit`), board tests (Ubuntu, then Android). Phase 2 needs only software. Phase 3
is a separate RTL + kernel + hwcomposer change on `kv260_plc` (the other session's design: coordinate). Phase 4 when
a use needs it.

Open questions:
- Should IAS1 / RPi keep RGB24 as well (Ubuntu d9isp-qt, the A/B tests): yes, the formats are added, nothing taken out.
- Full vs limited range for the encoder: Android's camera path is full range (JFIF); the VCU stream signals what
  the encoder is told. Check what `c2.v4l2.avc.encoder` writes into the VUI before choosing.
