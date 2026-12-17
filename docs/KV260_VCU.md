# VCU on the KV260 (`KV260_VCU`)

The K26's hard Video Codec Unit (H.264 / HEVC encoder and decoder) in the TRIPLE-CAM design, next to the cameras.
An option of `scripts/create_project.tcl`, off by default: `set KV260_VCU 1` before `build_project.tcl`. Added
2026-12-17. The block design follows the ZCU104 VCU design (`zcu104_vcu`), which already ran the same encoder and
decoder under AOSP 17.

## Block design

| Part | Setting |
|---|---|
| VCU | `vcu:1.2`, encoder and decoder, `ENC_BUFFER_EN FALSE` (no encoder buffer: URAM stays with the ISP) |
| Masters | encoder 0 / 1 -> S_AXI_HP0 / HP1, decoder 0 / 1 -> HP2 / HP3 (128 bit), MCU -> S_AXI_HPC1 (32 bit) |
| Register slices | two per master: `vcu_rs_*_v` next to the VCU (clock region X0Y0), `vcu_rs_*_p` next to the PS8 (X0Y1); pblocks in `constraints/kv260_vcu.xdc` |
| Registers | 0x80000000, 1 MB, on M_AXI_HPM0_LPD (32 bit) through `vcu_lite_pc` (AXI4 -> AXI4-Lite) |
| Clocks | `fb_clk` (MMCM on pl_clk0): 333.333 MHz masters (shared with the frame buffer writer), 33.333 MHz PLL reference, 100 MHz AXI-Lite and HPM0_LPD (one clock: no crossing on the register path) |
| Resets | `vcu_rst` (333 MHz), `vcu_lite_rst` and `vcu_core_rst` (100 MHz); `vcu_core_rst` aux input = EMIO GPIO 19 (Linux gpio 97, high = VCU in reset) -> `vcu_resetn` |
| Interrupt | `pl_ps_irq1[7]` = GIC SPI 111, encoder and decoder share it |

Without `FRMBUF_CLK_MHZ 333.333` the VCU gets its own MMCM `vcu_clk`.

Build `Kria-TRIPLE-CAM_vcu` (with `D9ISP_TOP {ias1 rpi}`): WNS +0.147 ns on the 333 MHz clock, WHS +0.010 ns.

## Linux (Ubuntu, linux-xlnx 6.18)

From `_build_scripts` `_configs_kernel/linux-xlnx-6.18` (see KV260_Linux_patches.md there):
- `xlnx_vcu` (clocks, reset, gasket): patch 0012, the codec clock mux parent `pll_ref`;
- encoder: mainline `allegro-dvt`, V4L2 mem2mem (`/dev/videoN` named "allegro", NV12 in, H.264 / HEVC out),
  firmware `al5e.fw` + `al5e_b.fw` (v2019.2). Patches 0014 / 0015 (from the AOSP 17 tree): a VCU without an encoder
  buffer gets channels without one, else the MCU refuses them ("resource unavailable (8e)"); multi-planar API;
- decoder: AMD's `al5d` (`/dev/allegroDecodeIP`, files/ + patches 0011 / 0013), firmware `al5d.fw` + `al5d_b.fw`,
  used by vcu-ctrl-sw (`AL_Decoder.exe`);
- device tree `triple-cam-top-vcu.dts`: the nodes need `interrupt-parent = <&gic>`, and the decoder takes its DMA
  buffers from `psmem_multimedia` (the default CMA pool of 128 MB had no free 64 MB block).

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

Not done yet: encoding camera frames (GStreamer), DMA-buf sharing between the frame buffer writers and the encoder.
