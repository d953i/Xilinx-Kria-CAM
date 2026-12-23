# Example camera designs for Xilinx Kria KV260 devkit

Complete ISP (Image Signal Processing) pipeline supported for Baremetal and Linux using opensource drivers from AMD (Xilinx).
Tested in Linux (Ubuntu BaseP) using V4L2 subsystem with output to frame buffer and to filesystem.
  
Currently supported cameras:
  - AR1335 on Kria IAS connector (directly to FPGA, not thru ISP AR1302)
  - IMX219 on Kria RPi connector
  - Both AR1335 cameras at once (`DUAL-AR1335`): the one above on IAS1, plus the AR1335 behind the AP1302 ISP
    on IAS0 (YUV422 from the AP1302 -> CSI-2 RX -> scaler/CSC -> frame buffer, grouped as ISP0). Two
    V4L2 capture devices; the device tree is `ar1335-dual.dts` in _build_scripts (linux-xlnx 6.18), which
    picks it when VivadoProject is `Kria-DUAL-AR1335`. The AP1302 needs its firmware in /lib/firmware
    (AMD's prebuilt `ap1302_ar1335_single_fw.bin`, github.com/Xilinx/ap1302-firmware).
    Both CSI-2 receivers are in HP bank 66 and share one D-PHY PLL (as in AMD's two-camera KV260 platform), with
    static video resets. Tested 2026-12-06 (4K-UHD build): both cameras at once, IAS1 30 fps with AE/AWB,
    IAS0 13 fps with the AP1302 at 3840x2160 (26.5 fps at 1920x1080), both shown on DP.
  - IMX519 (Arducam 16 MP) on the RPi connector (`RPI-IMX519`): the AR1335 raw pipeline of IAS1 (AE/AWB,
    demosaic, CCM, gamma LUT, scaler, frame buffer) with a 2-lane CSI-2 receiver on the RPi pins; device tree
    `imx519-rpi.dts` and the Raspberry Pi kernel's imx519 driver in _build_scripts (linux-xlnx 6.18). Tested
    2026-12-08: all five sensor modes stream at their rates (16 MP at 9 fps up to 720p at 80 fps), colour bars
    exact, AE/AWB working (docs/ISP_PLAN.md, "Phase 1b progress").
  - All three cameras at once (`TRIPLE-CAM`): DUAL-AR1335 plus the IMX519 through a third raw pipeline of our own
    cores (2 pixels per clock at 200 MHz), the three D-PHYs in bank 66 on one PLL, auto exposure on both raw
    pipelines; device tree `triple-cam.dts` in _build_scripts. Tested 2026-12-08: IAS1 13 MP at 30 fps,
    IAS0 (AP1302) and RPi 16 MP at 9 fps at the same time; a 70-minute soak with both raw cameras at full
    resolution into memory and constant sensor I2C traffic, without a lost frame, link or I2C error
    (docs/ISP_PLAN.md, "Phase 1 closing").

**d9ISP** is the name of this project's own ISP: the cores in `sources/isp` (CSI-2 receiver, AWB, AE, demosaic,
CCM, gamma LUT, scaler, frame buffer writer; files and modules `d9isp_*`), their simulations in `sim/isp` and their
Linux drivers (`d9isp-ae` so far, compatible `"d9isp,ae-2.0"`). The board-specific parts (block design scripts,
constraints, device trees, camera scripts) keep the Kria / KV260 names.

AR1335 on IAS includes FPGA auto white balance and auto exposure (sources/isp, switched by `AE_AWB` in
create_project.tcl). Both work on the RAW10 Bayer stream between the CSI-2 receiver and the demosaic.
AE also sets the sensor integration time and analog gain: it posts what it wants, and the Linux driver
d9isp-ae (_build_scripts) sets it through the sensor driver. See [docs/ISP_AE_AWB.md](docs/ISP_AE_AWB.md).
Both blocks come out of reset in bypass (raw video, no sensor requests) until software clears their BYPASS
register; `_build_scripts/_configs_v4l2/configure_ae_awb.sh` does.
The IAS1 pipeline is 10-bit (`ISP_10BIT`) up to the frame buffer writer, which drops the two LSBs only for 8-bit
memory formats and can also write 10-bit RGB (`ISP_8BIT_AT writer`; `gamma` cuts right after the gamma LUT).
Between them a colour correction matrix (sources/isp/d9isp_ccm.v) corrects the sensor's colour crosstalk on the
linear RGB; it replaced the VPSS CSC that sat after the gamma LUT. `_build_scripts/_configs_v4l2/configure_ccm.sh`
loads the matrix. See [docs/ISP_CCM.md](docs/ISP_CCM.md).
In front of AWB a defect pixel correction (sources/isp/d9isp_dpc.v, `DPC`) replaces hot and dead pixels in both raw
pipelines, see [docs/ISP_DPC.md](docs/ISP_DPC.md) (first module of Phase 2).
Every video core of the AR1335 pipelines is ours by default (since 2026-12-08), each selectable against the AMD
one it replaced (`amd` in create_project.tcl): CSI-2 receiver (`CSI_RX`, [docs/ISP_CSI2RX.md](docs/ISP_CSI2RX.md)),
demosaic (`DEMOSAIC`, [docs/ISP_DEMOSAIC.md](docs/ISP_DEMOSAIC.md)), gamma LUT (`GAMMA`,
[docs/ISP_GAMMA.md](docs/ISP_GAMMA.md)), scalers of IAS1 and IAS0 (`SCALER`, `SCALER0`,
[docs/ISP_SCALER.md](docs/ISP_SCALER.md); `SCALER0 none` leaves the IAS0 one out, the AP1302 scales) and frame buffer writers (`FRMBUF`, [docs/ISP_FRMBUF.md](docs/ISP_FRMBUF.md)).
All three pipelines run on the 333.333 MHz frame buffer writer clock with 2 pixels per clock (since 2026-12-22; `ISP_CLK_MHZ`, `PIPE_CLK`, `ISP_PPC`; before: IAS1 at 400 MHz, RPi and IAS0 at 200 MHz; 4 pixels per clock with the AMD cores).
Resources against the AMD cores: [docs/ISP_RESOURCES.md](docs/ISP_RESOURCES.md); modules of other open ISPs and
what to add next: [docs/ISP_PLAN.md](docs/ISP_PLAN.md).

Block diagram of the largest design, `TRIPLE-CAM` with the VCU and the display compositor (`KV260_VCU`, `KV260_PLC`;
build `Kria-TRIPLE-CAM_plc5p_333b`): major blocks, clock domains and AXI ports.

![KV260 PL design: blocks, clock domains and AXI ports](docs/kv260_plc_block_diagram.png)

How to use (Vivado 2025.2):
  - Select camera by uncommenting appropriate define in create_project.tcl script
  - Create project by sourcesing create_project.tcl script in Vivado TCL console
  - Run Synth/Implementation and Generate bitstream
  - Or create and build in one go (bitstream + bd_wrapper.xsa), from the folder that should hold the project
    (D:\Projects\HW-Xilinx-HDL, the VivadoFolder of _build_scripts/configure_UbuntuBase.sh):
    vivado -mode batch -source scripts/build_project.tcl [-tclargs IAS-AR1335|DUAL-AR1335|RPI-IMX519|TRIPLE-CAM 4K-UHD|FullHD [_suffix]]
  - Both scripts delete an existing ./Kria-<CAMERA> project folder first
  - Test builds: add a suffix (third argument, or PROJECT_SUFFIX) to get ./Kria-<CAMERA><suffix>, e.g.
    Kria-IAS-AR1335_bypass, next to the main project instead of replacing it

License:
  - Copyright (C) 2023-2026 Dmitriy Ivashin. d9ISP and the rest of this repository are dual-licensed
    (SPDX `CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial`): the CERN Open Hardware Licence Version 2 - Strongly
    Reciprocal ([LICENSE](LICENSE)), free for any use, products included, as long as the complete source of those
    products is published under the same licence; or a commercial licence for products whose design stays closed
    ([COMMERCIAL.md](COMMERCIAL.md)).
  - Source location: https://github.com/d953i/Xilinx-Kria-CAM
  - Versions published before 2026-12-08 were licensed under the LGPL-2.1 and stay available under it.
    
