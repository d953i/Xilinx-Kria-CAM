# VCU on the KV260 (`KV260_VCU`)

The K26's hard Video Codec Unit (H.264 / HEVC encoder and decoder) in the TRIPLE-CAM design, next to the cameras.
An option of `scripts/create_project.tcl`, off by default: `set KV260_VCU 1` before `build_project.tcl`. Added
2026-12-17. The block design follows the ZCU104 VCU design (`zcu104_vcu`), which already ran the same encoder and
decoder under AOSP 17.

## Block design

| Part | Setting |
|---|---|
| VCU | `vcu:1.2`, encoder and decoder, `ENC_BUFFER_EN FALSE` (no encoder buffer: URAM stays with the ISP) |
| Masters | encoder 0 / 1 -> S_AXI_HP0 / HP1, decoder 0 / 1 -> HP2 / HP3 (128 bit), MCU -> S_AXI_HPC1 (32 bit; with `KV260_PLC` to HPC0, see below) |
| Register slices | two per master: `vcu_rs_*_v` next to the VCU (clock region X0Y0), `vcu_rs_*_p` next to the PS8 (X0Y1); pblocks in `constraints/kv260_vcu.xdc` |
| Registers | 0x80000000, 1 MB, on M_AXI_HPM0_LPD (32 bit) through `vcu_lite_pc` (AXI4 -> AXI4-Lite) |
| Clocks | `fb_clk` (MMCM on pl_clk0): 333.333 MHz masters (shared with the frame buffer writer), 33.333 MHz PLL reference, 100 MHz AXI-Lite and HPM0_LPD (one clock: no crossing on the register path) |
| Resets | `vcu_rst` (333 MHz), `vcu_lite_rst` and `vcu_core_rst` (100 MHz); `vcu_core_rst` aux input = EMIO GPIO 19 (Linux gpio 97, high = VCU in reset) -> `vcu_resetn` |
| Interrupt | `pl_ps_irq1[7]` = GIC SPI 111, encoder and decoder share it |

Without `FRMBUF_CLK_MHZ 333.333` the VCU gets its own MMCM `vcu_clk`.

With `KV260_PLC` (display compositor and RGBA -> NV12 converter for Android) HPM0_LPD runs at 333.333 MHz into the
SmartConnect `vcu_lite_ic`: M00 the VCU at 0x80000000 (through `vcu_cc`, a clock converter to its 100 MHz), M01
rgba2nv12 0x80100000, M02 compositor 0x80110000, and since 2026-12-22 M03 the IAS0 frame buffer writer at
0x80120000 (`IAS0_REG lpd`; it was at 0xA00A0000 on HPM0_FPD). The camera pipelines then run on `fb_clk` too
(`ISP_CLK_MHZ` = `FRMBUF_CLK_MHZ`, `PIPE_CLK fb`, ISP_PLAN.md "Design decisions"), nothing is left on HPM0_FPD,
and the PS port is off.

The memory ports change with `KV260_PLC` too: the compositor has S_AXI_HPC1 to itself and rgba2nv12 has S_AXI_LPD, so
the VCU's MCU port goes from its slice `vcu_rs_mcu_p` to one more slave port of `fb_interconnect` (S03 in
`TRIPLE-CAM`), which widens it from 32 to 128 bit and shares S_AXI_HPC0 with the camera writers. It carries only
firmware and code fetches. HPC1 is then 128 bit, so of the two 32-bit ports named under "Boot firmware" below only
HPM0_LPD is left. The encoder and decoder ports (HP0 - HP3) stay as in the table.

![KV260 PL design with KV260_VCU and KV260_PLC: blocks, clock domains and AXI ports](kv260_plc_block_diagram.png)

Build `Kria-TRIPLE-CAM_vcu` (with `D9ISP_TOP {ias1 rpi}`): WNS +0.147 ns on the 333 MHz clock, WHS +0.010 ns.

## Linux (Ubuntu, linux-xlnx 6.18)

From `_build_scripts` `_configs_kernel/linux-xlnx-6.18` (see KV260_Linux_patches.md there):
- `xlnx_vcu` (clocks, reset, gasket): patch 0012, the codec clock mux parent `pll_ref`;
- encoder: mainline `allegro-dvt`, V4L2 mem2mem (`/dev/videoN` named "allegro", NV12 in, H.264 / HEVC out),
  firmware `al5e.fw` + `al5e_b.fw` (v2019.2). Patches 0014 / 0015 (from the AOSP 17 tree): a VCU without an encoder
  buffer gets channels without one, else the MCU refuses them ("resource unavailable (8e)"); multi-planar API;
- decoder: AMD's `al5d` (`/dev/allegroDecodeIP`, files/ + patches 0011 / 0013), firmware `al5d.fw` + `al5d_b.fw`,
  used by vcu-ctrl-sw (`AL_Decoder.exe`);
- device tree `triple-cam-top-vcu.dts`: the nodes need `interrupt-parent = <&gic>`, and both take their DMA
  buffers from `psmem_multimedia` (the default CMA pool of 128 MB had no free 64 MB block for the decoder, and the encoder's allocations there failed with -EBUSY; patch 0016 makes the encoder use `memory-region`).

## Boot firmware: PS-PL interface widths

The PS side of each PS-PL AXI port has a data-width register that the FSBL's psu_init sets (FPD / LPD `AFI_FS` for the
HPM masters, `AFIFMn` RD / WRCTRL for the HP / HPC slaves). The Kria SOM boot firmware writes none of them, so all are
128 bit after reset. The VCU register port (HPM0_LPD) and the MCU port (HPC1) are 32 bit here. With the PS side at
128 bit the register writes landed on the wrong byte lanes, the VCU stayed isolated, and the encoder driver's first
register write hung the CPU for good (no console output; JTAG could not halt core 0).

Fix: QSPI boot firmware with this design's widths. `_build_scripts` `a17_5_bootfw.sh kv260 kria_triple_cam_vcu`
keeps the SOM psu_init (DDR, PLLs, MIO) and adds the XSA's width writes to `psu_afi_config`. Written to Image A on
2026-12-17; Image B is still AMD's 1.08. Quick test without new firmware, from the U-Boot prompt: write 0 to bits 9:8
of 0xFF419000 and 2 to bits 1:0 of 0xFD370000 / 0xFD370014, then `boot`.

## Tests on the KV260 (2026-12-17)

```
v4l2-ctl -d /dev/video3 --set-fmt-video-out=width=1920,height=1080,pixelformat=NV12 --set-fmt-video=pixelformat=H264 \
    --stream-out-mmap 4 --stream-mmap 4 --stream-out-pattern 0 --stream-count 120 --stream-to enc.h264
sudo ~/vcu-ctrl-sw/bin/AL_Decoder.exe -i enc.h264 -avc -o dec.yuv
```

| Test | Result |
|---|---|
| Encode, 1080p H.264, test pattern | 99.7 fps |
| Decode of that stream | 117 frames, 0 concealed (the tool converts NV12 -> I420 in software and writes 364 MB, so it runs at 7 fps) |
| Cameras at the same time | soak 10 min: IAS1 29.95, RPi 8.98, IAS0 8.81 fps, no errors (ISP_PLAN.md, d9isp_top) |

## Camera to H.264 with GStreamer

`_build_scripts` `_configs_v4l2/camera_to_h264.sh` (Ubuntu's GStreamer 1.28, `v4l2h264enc`):

```
./camera_to_h264.sh ias0 -n 300 -b 10000000 -o ~/ias0.mp4     # MP4 file
./camera_to_h264.sh ias0 -n 0 -u 172.21.0.5                    # RTP/UDP port 5000 until Ctrl-C (prints an SDP)
./camera_to_h264.sh ias1 -n 90                                 # IAS1, NV12 made on the CPU
```

The pipeline for IAS0:

```
v4l2src device=/dev/video1 num-buffers=300 ! video/x-raw,format=NV12,width=1920,height=1080,framerate=9/1 \
  ! v4l2h264enc extra-controls=controls,frame_level_rate_control_enable=1,video_bitrate=10000000 \
  ! h264parse ! h264timestamper ! mp4mux ! filesink location=ias0.mp4
```

| What | Why |
|---|---|
| NV12 from the camera | the encoder takes NV12 only. The IAS0 scaler (`SCALER0 own`, `IN422`) writes YUV 4:2:0: its source pad set to `MEDIA_BUS_FMT_VYYUYY8_1X24` (0x2100, `v4l2-ctl --set-subdev-fmt`; media-ctl has no name for it), then the writer offers NV12. (With `SCALER0 none`, the default of `KV260_PLC` builds since 2026-12-22, there is no IAS0 scaler: the AP1302 scales, the writer takes the receiver's YUV 4:2:2 and writes NV12 from the chroma of the even lines; the video node then needs `aosp,dma-420-from-422`, a property of the Android kernel's xilinx-dma patch 0061, to offer NV12. A Linux build keeps `SCALER0 own`.) The d9ISP scalers of IAS1 and RPi output RGB / YUV 4:4:4 only, and GStreamer has no format for the writer's VU24 / XV32: RGB plus `videoconvert` on the CPU, about 4.7 fps at 1080p (the CPU reads the frames from uncached DMA memory) |
| `framerate` in the caps | v4l2src reports no rate and GStreamer took 120/1; the encoder's rate control shares the bitrate over that rate |
| `frame_level_rate_control_enable=1` | without it allegro-dvt encodes at constant QP 30 and ignores `video_bitrate` (0.6 Mbit/s whatever was asked) |
| `h264timestamper` | the encoder's buffers reach mp4mux without PTS otherwise ("Buffer has no PTS") |
| copy, not DMA-buf | the writer exports NV12 as two planes (NM12 comes first in its format list), the encoder imports one: "Got 2 dmabuf but needed 1". GStreamer copies the frame into the encoder's buffer (3 MB per frame, no limit at 9 fps) |
| kernel patch 0016 | 0014 put a filler NAL in front of every slice; h264parse took it as an access unit of its own, and the MP4 had an empty sample per frame. Now zero bytes; and the encoder's buffers come from `psmem_multimedia` (the default CMA pool failed with -EBUSY) |

Results on the KV260 (2026-12-17):

| Test | Result |
|---|---|
| IAS0, 270 frames, 10 Mbit/s | 269 frames, 9.4 Mbit/s, 8.6 fps (the AP1302 mode), ffmpeg decodes without a message; 2 Mbit/s asked: 2.2 |
| IAS1, 90 frames (CPU conversion) | 89 frames, 4.7 fps, clean |
| RTP to the board itself (`udpsrc ! rtph264depay`) | 60 frames 1920x1080, clean |
| three runs in a row, no cache drop | no CMA failure (patch 0016) |

Open: H.264 High profile (the mainline driver offers Baseline only), NV12 at 30 fps from IAS1 / RPi (a 4:2:0
output in d9isp_scaler, as the IAS0 scaler has, would give zero conversion), DMA-buf import (one-plane NV12 from the
writer).
