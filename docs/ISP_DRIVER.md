# d9ISP Linux driver (`d9isp.ko`)

One kernel driver for a whole `d9isp_top` pipeline (`ISP_TOP.md`): CSI-2 receiver, defect pixel correction, lens
shading, Bayer noise reduction, AWB, AE (with the sensor side the separate `d9isp-ae` driver had), demosaic, colour
matrix, gamma, sharpening, scaler and frame buffer writer. It replaces, for `D9ISP_TOP` builds, the AMD drivers of the
compatible blocks (`xlnx,mipi-csi2-rx-subsystem`, `xlnx,v-demosaic`, `xlnx,v-gamma-lut`, `xlnx,v-vpss-scaler`,
`xlnx,axi-frmbuf-wr`, `xlnx,video`), `d9isp-ae` and the `uio`/`/dev/mem` access the scripts used for the own blocks.

Sources: `_build_scripts/_configs_kernel/linux-xlnx-6.18/files/drivers/media/platform/xilinx/d9isp/`, uAPI header
`files/include/uapi/linux/d9isp.h`, Kconfig patch `0018` (`VIDEO_D9ISP`, `KV260_Linux_patches.md` there). License
GPL-2.0, (C) Dmitriy Ivashin.

## Media graph

Each pipeline is its own media device:

```
sensor (ar1335 4-0036 / imx519 5-001a)  ->  b0400000.d9isp  ->  b0400000.d9isp video_cap  (/dev/videoN)
                                            pad 0 sink: SRGGB10/SGRBG10/SGBRG10/SBGGR10_1X10, width <= MAX_COLS
                                            pad 1 source: RBG888_1X24, RBG101010_1X30, VUY8_1X24, VUY10_1X30,
                                                          UYVY8_1X16, UYVY10_1X20, VYYUYY8_1X24, VYYUYY10_4X20
                                                          (INFO [23], HAS_SUB_OUT), any size up to 8192x4320
```

The sink format is the sensor's; the source format sets the scaler output and colour space (RGB, YUV 4:4:4 or,
with HAS_SUB_OUT, YUV 4:2:2 / 4:2:0). The video node takes NV12, NV16, YUYV, UYVY (HAS_SUB_OUT; listed first, so
camera HALs pick NV12), RGB24, BGR24, BGRX32, XBGR32, XBGR30 (10-bit build only), VUY24, XVUY32 matching the source
code; stride aligned to 16 bytes; NV12 / NV16 one buffer, the UV plane right after the Y plane (same stride, the
writer's second address); 4:2:x sizes even. YUV is full range, BT.601 (`V4L2_YCBCR_ENC_601`) unless the format asks
for `V4L2_YCBCR_ENC_709`: the driver sets the scaler's CSC_MATRIX (ISP_SCALER.md) at every stream on (2026-12-19;
before, YUV used AMD's analog U / V scale, and bitstreams without CSC_MATRIX still do). Limited range when the format
asks for `V4L2_QUANTIZATION_LIM_RANGE` and the bitstream has it (INFO [27], CSC_MATRIX 3 / 4, 2026-12-20; the Android
camera HAL asks for it); otherwise the driver answers `V4L2_QUANTIZATION_FULL_RANGE`. The default format stays
RGB24. Streaming starts the blocks in AMD's order (scaler, gamma, demosaic, receiver), then the
sensor. The driver programs the writer itself (vb2 dma-contig, ping-pong on its ready/done interrupts); when no
buffer is queued the next frame overwrites the last one, which is counted as dropped, so the sensor never stalls.

Stream off stops the writer first, while frames still arrive (it goes idle at the end of the frame in progress), then
the sensor and the blocks: one or two frame times. Only when no frame end comes (no input) the writer is flushed and
reset. The driver can be unbound while the nodes are open or streaming: the stream is stopped, the open files get
`ENODEV`, and the driver's data stays until the last one is closed.

The usual `media-ctl` / `v4l2-ctl` / GStreamer `v4l2src` commands work; `_configs_v4l2/configure_ar1335_ias.sh` and
`configure_imx519_rpi.sh` detect the d9isp graph.

## Device tree

```
d9isp@b0400000 {
    compatible = "d9isp,isp-1.0";
    reg = <0x0 0xb0400000 0x0 0x100000>;
    interrupts = <0 89 4>, <0 90 4>, <0 95 4>;      /* csi2rx, frmbuf, ae */
    interrupt-names = "csi2rx", "frmbuf", "ae";
    clocks = <&zynqmp_clk 71>, <&misc_clk_0>, <&misc_clk_1>;   /* AXI-Lite, ISP, writer */
    reset-gpios = <&gpio 81 1>, <&gpio 82 1>, <&gpio 80 1>, <&gpio 79 1>;  /* demosaic gamma scaler frmbuf */
    reset-names = "demosaic", "gamma", "scaler", "frmbuf";
    memory-region = <&...>;                         /* optional CMA pool */
    d9isp,black-level = <42>;                       /* defaults of the black-level controls */
    d9isp,gamma-default = <6>;                      /* out = in^(N/10) */
    d9isp,bnr-noise-b = <25>;
    d9isp,bypass = <0x20c>;                         /* optional: start-up bypass set (1 << D9ISP_BLK_*) */
    port { endpoint { remote-endpoint = <&sensor_out>; data-lanes = <1 2 3 4>; }; };
};
```

`devicetree-kv260/triple-cam-d9isp.dtsi` turns `triple-cam-top.dts` / `triple-cam-top-vcu.dts` into
`triple-cam-d9isp.dts` / `triple-cam-d9isp-vcu.dts` (IAS1 and RPi through d9isp, IAS0 unchanged on the AMD drivers);
`configure_UbuntuBase.sh` picks them with `KV260_D9ISP=1`. The `KV260_PLC` builds without an
IAS0 scaler (`_plc5p_333b` and later) need `triple-cam-d9isp-plc.dts`, picked by the `_plc` in the project name. The block set, pixels per clock, lanes and output bits
come from the `info` registers, not the device tree.

## Controls

On the subdev and on the video node (`v4l2-ctl -d /dev/videoN -l`). Every block's bypass is a control
(`dpc_bypass` ... `scaler_bypass`; applied at the next frame start, in effect bit in the status). The defaults
bypass LSC, BNR and sharpening (as the scripts did), `d9isp,bypass` changes that.

| Block | Controls |
|---|---|
| all | `*_bypass`, `bayer` (CFA phase: auto from the sink code, or forced) |
| DPC | `dpc_hot`, `dpc_cold`, `dpc_pair`, `dpc_mode`, `dpc_hot_abs/rel`, `dpc_cold_abs/rel`, `dpc_flush` |
| LSC | `lsc_cell_x/y`, `lsc_black` (table: ioctl) |
| BNR | `sharpness`-like `bnr_strength`, `bnr_width`, `bnr_noise_a/b`, `bnr_black`, `bnr_flush` (tables computed from the noise model, or raw by ioctl) |
| AWB | `white_balance_automatic`, `red_balance`, `blue_balance`, `awb_enable`, `awb_green`, `awb_black`, `awb_speed`, gain range, thresholds, `awb_min_count`, ROI |
| AE | `auto_exposure`, `ae_enable`, target, tolerance, speed, period, sensor delay, `ae_use_sensor`, `ae_use_again`, manual lines / analog gain / digital gain, digital gain range, highlight protection, `ae_req_timeout`, ROI |
| CCM | `saturation` (x100), `ccm_enable`, `ccm_m00` ... `ccm_m22` (Q5.10), `ccm_off_r/g/b` (one cluster: set together in one `VIDIOC_S_EXT_CTRLS`, they reach the hardware at one frame start) |
| gamma | `gamma_correction_for_red/green/blue` (N, out = in^(N/10); AMD's IDs and names) |
| sharpening | `sharpness` (64 = 1.0), `sharp_threshold`, `sharp_limit`, `sharp_flush` |

The CCM defaults are read from the hardware (the calibrated reset values, `ISP_CCM.md`); saturation multiplies them
(luma weights 0.2126 0.7152 0.0722, grey stays grey).

## ioctls and `d9isp-ctl`

`linux/d9isp.h`, on the subdev or the video node:

| ioctl | |
|---|---|
| `D9ISP_IOC_G_INFO` | ID, version, configuration word, pixels per clock, output bits, lanes, MAX_COLS, blocks present, sensor |
| `D9ISP_IOC_G_STATUS` | one snapshot of every block: receiver counters and errors, DPC hot/cold counts, AWB gains and means, AE mean/exposure/sensor requests, CCM in effect, frames and drops, bypass requested / in effect; since 2026-12-20 also the AE mean after the digital gain (`ae_mean_out`) and the frame writer status (P5: `fb_status`, `fb_last`, `fb_stall`, `fb_errors`, `fb_overflows`; `D9ISP_FB_ST_*` bits) |
| `D9ISP_IOC_S/G_BYPASS` | bypass of several blocks at once (mask + state) |
| `D9ISP_IOC_S/G_LSC` | lens shading table 4 x 32 x 32 (4.12), cell size, black level; loaded while streaming (cores before P10: the block is bypassed for the write; since P10, 2026-12-20, LSC STATUS bit 3: the table goes to the shadow bank and takes effect at the next frame start, no bypass) |
| `D9ISP_IOC_S/G_BNR` | noise reduction weight / scale tables (raw; the model controls are then ignored until an `S_BNR` with `raw = D9ISP_BNR_MODEL`) |
| `D9ISP_IOC_S/G_GAMMA_LUT` | three 1024-entry curves |
| `D9ISP_IOC_REG_READ/WRITE` | registers of the pipeline's window (`CAP_SYS_ADMIN`; absent blocks refused) |
| `D9ISP_IOC_CLR_ERRORS` | clear the receiver's error counters and (2026-12-20) the frame writer's STATUS |

`_build_scripts/_configs_v4l2/d9isp-ctl.c` wraps them (built on the board: `gcc -O2 -I <uapi dir> -o d9isp-ctl
d9isp-ctl.c`):

```
d9isp-ctl [-c ias1|rpi | -d /dev/v4l-subdevN] info | status | bypass [<block>=0|1 ...] | lsc-load <file>|flat |
          lsc-save <file> | bnr | bnr-load <w0,..,w15> <s0,..,s15> | bnr-model | gamma-save <file> |
          gamma-load <file> | reg <offset> [value] | clear
```

`lsc-load` reads the table files of `lsc_calibrate.py` / `lsc_load.py`.

Sysfs on the platform device (`/sys/bus/platform/devices/b0400000.d9isp/`): `status` (text snapshot), `ae_status`
(the `d9isp-ae` format, which `configure_ae_awb.sh` reads), `csi2_isr` (ISR bits seen; write to clear, used by
`kv_p1_soak.sh`).

## Qt control panel (`d9isp-qt`)

`_build_scripts/_configs_v4l2/d9isp-qt/`: a Qt 5.14 Widgets application for the DisplayPort framebuffer (linuxfb,
no X11), USB keyboard and mouse through evdev. Left: the live picture of the selected pipeline (the ISP scaler's
RGB24 output at 640x360 ... 1920x1080, V4L2 mmap capture) with fps, AE and AWB state; pipeline, sensor mode,
output size, start/stop, snapshot (PNG in the home folder). Right, one tab per block, built from the driver's
control list:

| Tab | |
|---|---|
| Pipeline | the nine bypasses (requested and in effect), bypass all / process all, Bayer phase, bitstream information |
| DPC, AWB, AE, Sharpen | the block's controls, "Defaults" per page |
| LSC | controls, the four 32 x 32 gain grids as colour maps, load / save table files (`lsc_calibrate.py` format), flat |
| BNR | noise model controls, the tables in use, raw tables, back to the model |
| CCM | saturation, offsets, the 3 x 3 matrix (written together), identity, calibrated defaults |
| Gamma | the three exponents, one for all, the curves, load / save LUT files (`d9isp-ctl` format) |
| Sensor | the sensor subdev's own controls (test pattern, ...) |
| Status | `D9ISP_IOC_G_STATUS` twice a second, clear CSI-2 errors |
| Registers | register read / write / block dump (root) |

```
d9isp-qt [--pipeline <index|b0500000|imx519>] [--mode WxH] [--size WxH] [--start] [--tab <name>] [--font <pt>]
         [--view nv12|rgb]
```

Zero-copy preview (2026-12-20, "View" = NV12 video plane, the default where available): the ISP's scaler 4:2:0
output (INFO [23]) as NV12, BT.601 full range, written by `isp_frmbuf_wr` straight into DRM dumb buffers imported
as dma-bufs (V4L2_MEMORY_DMABUF, `bytesperline` = the dumb buffer's pitch) and scanned out by the DisplayPort
controller's video layer (zynqmp-dpsub overlay plane, legacy SETPLANE per frame, two buffers held on screen). The
video layer has no position or scaling: the camera image sits at the screen's top-left, and the Qt UI (fbdev at
32 bpp, `video=1920x1080-32@60` in the Ubuntu `boot.scr`) clears the preview area to alpha 0. Per-pixel alpha
needs `_build_scripts` kernel patch `0019-drm-xlnx-zynqmp-kms-pixel-blend-mode` (graphics plane "pixel blend mode"
= Coverage; the app sets it while streaming, the kernel falls back to global alpha once the video plane is off).
Without fbdev at 32 bpp, the patch, NV12 in the bitstream or on VNC the app names the reason and paints RGB24 frames
as before. "Fit" output size (default): the largest 16:9 image in the preview area.

On the KV260 (2026-12-20, plc5p, IAS1 4208x3120 at 30 fps): NV12 1008x566 and 1920x1080 at 30 fps, no frames
dropped, the app at 1 % of one core (RGB24 at 1008x566: 95 %); framebuffer alpha 0 exactly over the image, blender
global alpha bit off while streaming and back on after the app exits (also after `kill`); picture, UI around it and
the overlay line checked on the monitor.

Qt 5.14.2 for the board is cross-built on vmapache14 by `_component_libqt/qt5.14.x/build_qtlib_kv260_cross.sh`
(qtbase only: linuxfb, VNC, evdev, udev, fontconfig; no OpenGL/X11): the Vitis 2025.2 aarch64 GCC 13.4 against a
copy of the board's Ubuntu 26.04 rootfs as sysroot, mkspec `linux-kv260-g++` (the Yocto compiler needs the Debian
multiarch directories, its own C++ headers and the sysroot's GCC runtime added). One source fix: `<limits>` in
`qglobal.h` for GCC 11+. On the board: `/opt/Qt/5.14` (`_rootfs_kv260`: `ld.so.conf.d`, `profile.d` with
`QT_QPA_PLATFORM=linuxfb`), the application in `/opt/d9isp-qt/bin`. The application builds with that Qt's `qmake`:

```
PATH=/tools/2025.2/Vitis/gnu/aarch64/lin/aarch64-linux/bin:$PATH ~/Projects/KriaKV260_Ubuntu/qt5.14.2-kv260/bin/qmake && make
```

On the KV260 (2026-12-17): IAS1 4208x3120 -> 1280x720 at 30 fps, RPi 4656x3496 at 8.7 fps and, after a sensor
mode change, 1920x1080 at 60 fps, CSI-2 errors 0; tabs, CCM identity / calibrated, bypass all / process all, gamma,
pipeline switch checked against `d9isp-ctl` through a uinput touchscreen.

## Results on the KV260 (2026-12-17, `Kria-TRIPLE-CAM_ccm`)

- Both pipelines probe; AE binds AR1335 and IMX519; IAS1 1920x1080 at 30 fps, RPi 4656x3496 to 1080p.
- A/B against the AMD drivers (`M:\kria_isp_check\d9isp\kv_d9isp_ab.sh`), AR1335 test patterns 1-3, AWB/AE/DPC/LSC/
  BNR/sharpening bypassed: 1920x1080 RGB24 gamma 0.6, gamma 2.2 and 4208x3120 XR30, all 9 frames bit-exact.
- All nine bypasses toggled while streaming, no frame lost; saturation 150 gives M00 3257 as computed by hand.
- VCU encode (`camera_to_h264.sh ias1`/`rpi`) and `kv_p1_soak.sh 10 30` with IAS0 on the AMD path at the same time.
- A spare frame buffer for "no buffer queued" took 49 MB of CMA at 16 MP and the RPi stream failed with -ENOMEM
  next to the other pipelines: the driver writes into the current buffer again instead.

Notes: the AE block's sensor request counter is in hardware and survives a module reload (the driver's "answered"
count restarts at 0). The AMD gamma driver swapped the blue and green controls; d9isp keeps AMD's IDs and names, so
the scripts' values land on the same channels. The RPi colour matrix is not calibrated (identity).
