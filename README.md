# Example camera designs for Xilinx Kria KV260 devkit

Complete ISP (Image Signal Processing) pipeline supported for Baremetal and Linux using opensource drivers from AMD (Xilinx).
Tested in Linux (Ubuntu BaseP) using V4L2 subsystem with output to frame buffer and to filesystem.
  
Currently supported cameras:
  - AR1335 on Kria IAS connector (directly to FPGA, not thru ISP AR1302)
  - IMX219 on Kria RPi connector

AR1335 on IAS includes FPGA auto white balance and auto exposure (sources/isp, switched by `AE_AWB` in
create_project.tcl). Both work on the RAW10 Bayer stream between the CSI-2 receiver and the demosaic.
AE can also set the sensor integration time over I2C. See [docs/ISP_AE_AWB.md](docs/ISP_AE_AWB.md).
Both blocks come out of reset in bypass (raw video, no sensor writes) until software clears their BYPASS
register; `_build_scripts/_configs_v4l2/configure_ae_awb.sh` does.
The demosaic and gamma LUT are 10-bit (`ISP_10BIT`); the data is cut to 8 bits after the gamma LUT.

How to use (Vivado 2025.2):
  - Select camera by uncommenting appropriate define in create_project.tcl script
  - Create project by sourcesing create_project.tcl script in Vivado TCL console
  - Run Synth/Implementation and Generate bitstream
  - Or create and build in one go (bitstream + bd_wrapper.xsa), from the folder that should hold the project
    (D:\Projects\HW-Xilinx-HDL, the VivadoFolder of _build_scripts/configure_UbuntuBase.sh):
    vivado -mode batch -source scripts/build_project.tcl [-tclargs IAS-AR1335 4K-UHD|FullHD [_suffix]]
  - Both scripts delete an existing ./Kria-<CAMERA> project folder first
  - Test builds: add a suffix (third argument, or PROJECT_SUFFIX) to get ./Kria-<CAMERA><suffix>, e.g.
    Kria-IAS-AR1335_bypass, next to the main project instead of replacing it
    
