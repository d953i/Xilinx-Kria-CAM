
#
# To create Vivado 2025.2 project run create_project.tcl in Vivado "Tcl Console"
#
# source D:/Projects/_github/Xilinx-Kria-CAM/scripts/create_project.tcl
#
# To create and build (bitstream + bd_wrapper.xsa) see scripts/build_project.tcl
#

########################### Project Configuration ##############################
# Each setting can be preset before sourcing this script (build_project.tcl does that).

#set CAMERA RPI-IMX219
if {![info exists CAMERA]} { set CAMERA IAS-AR1335 }
#set CAMERA ISP-AR1335
# Both AR1335 cameras: IAS-AR1335 (sensor on IAS1, FPGA AE/AWB, demosaic) plus the AR1335 behind the
# AP1302 ISP on IAS0 (YUV422, as ISP-AR1335) in a second pipeline
#set CAMERA DUAL-AR1335
# The 16 MP IMX519 (Arducam module) on the Raspberry Pi connector, through the same raw pipeline as IAS-AR1335
# (AE/AWB, demosaic, CCM, gamma LUT, scaler, frame buffer writer), 2 lanes at 816 Mb/s; the camera power enable
# RPI_PWR_EN is EMIO GPIO 6 (IAS1_RST of the AR1335 designs). docs/ISP_PLAN.md, Phase 1b.
#set CAMERA RPI-IMX519
# All three cameras at once: DUAL-AR1335 plus the IMX519 of RPI-IMX519 in a third pipeline (own cores, 2 pixels per
# clock at the AXI clock, grouped as ISP2); needs CSI_RX own. docs/ISP_PLAN.md, Phase 1b.
#set CAMERA TRIPLE-CAM

#set MODE FullHD
if {![info exists MODE]} { set MODE 4K-UHD }

if {![info exists JTAG2AXI]} { set JTAG2AXI 1 }
if {![info exists EMMC]} { set EMMC 1 }

# Auto white balance + auto exposure (sources/isp) in the RAW10 Bayer path, IAS-AR1335 only
if {![info exists AE_AWB]} { set AE_AWB 1 }

# Defect pixel correction (sources/isp/d9isp_dpc.v, docs/ISP_DPC.md) between the CSI-2 receiver and AWB in both raw
# pipelines (IAS1 / RPI-IMX519, and the RPi one of TRIPLE-CAM); needs AE_AWB 1. 0 = without it.
if {![info exists DPC]} { set DPC 1 }

# Lens shading correction (sources/isp/d9isp_lsc.v, docs/ISP_LSC.md) after the DPC (or the receiver) in both raw
# pipelines; needs AE_AWB 1. 0 = without it.
if {![info exists LSC]} { set LSC 1 }

# Bayer noise reduction (sources/isp/d9isp_bnr.v, docs/ISP_BNR.md) after the LSC (or the DPC / receiver) in both raw
# pipelines; needs AE_AWB 1. 0 = without it.
if {![info exists BNR]} { set BNR 1 }

# Sharpening (sources/isp/d9isp_sharp.v, docs/ISP_SHARP.md) between the gamma LUT and the scaler in both raw pipelines
# (IAS1 with GAMMA own, and the RPi one); 0 = without it.
if {![info exists SHARP]} { set SHARP 1 }

# d9isp_top (sources/isp/d9isp_top.v, docs/ISP_TOP.md): the listed raw pipelines as one d9isp_top each, with one
# AXI-Lite register port (1 MB) in place of the single cores: ias1 = the IAS1 pipeline (IAS-AR1335, DUAL-AR1335,
# TRIPLE-CAM; RPI-IMX519), rpi = the RPi IMX519 pipeline of TRIPLE-CAM. The block design is built with the single cores
# first; the "D9ISP_TOP" section then puts a d9isp_top into the pipeline's CSI-2 RX hierarchy (next to the AMD D-PHY)
# and hands it their clocks, resets, GPIO resets and interrupts (same interrupt numbers). Register addresses: IAS1
# 0xB0400000, RPi 0xB0500000 (device tree _build_scripts triple-cam-top.dts). Needs the own cores (CSI_RX .. FRMBUF own,
# SCALER_CLK isp) and AE_AWB 1. Empty = the single cores.
if {![info exists D9ISP_TOP]} { set D9ISP_TOP {} }

# 10-bit demosaic + gamma LUT; the data is cut to 8 bits only after the gamma LUT, IAS-AR1335 only
# (0 = cut RAW10 to RAW8 before the demosaic, as before)
if {![info exists ISP_10BIT]} { set ISP_10BIT 1 }

# Where the IAS1 pipeline goes from 10 to 8 bits per component (with ISP_10BIT):
#   writer: as late as possible: gamma LUT, scaler and frame buffer writer are 10-bit; the writer drops the two LSBs
#           only when it writes an 8-bit memory format (RGB888, YUV 8-bit, ...) and can also write 10-bit RGB
#           (xbgr2101010, V4L2 XBGR30: scaler source pad RBG101010_1X30)
#   gamma:  right after the gamma LUT (axis_subset_conv1 or d9isp_gamma OUT_BPC 8), scaler and writer 8-bit
if {![info exists ISP_8BIT_AT]} { set ISP_8BIT_AT writer }

# IAS-AR1335 and DUAL-AR1335 have a colour correction matrix (sources/isp/d9isp_ccm.v, docs/ISP_CCM.md) on the
# linear RGB between v_demosaic and v_gamma_lut, in place of the VPSS CSC that sat after the gamma LUT; it takes
# over the CSC's AXI-Lite port and address (0xA0030000). RPI-IMX219 keeps the CSC.

# Clocks in MHz (docs/ISP_PLAN.md, "Design decisions"), both from the cpu_clk MMCM (see "CLOCKS" below):
#   AXI_CLK_MHZ: every AXI memory-mapped path (PS ports HPM0/HPM1/HPC0/LPD, all AXI interconnects, AXI-Lite
#     peripherals), both frame buffer writers, the IAS0 pipeline and the AMD video cores of the IAS1 pipeline
#     (except the IAS1 writer, fb_interconnect and HPC0: FRMBUF_CLK_MHZ below, 300 MHz by default);
#   ISP_CLK_MHZ: the own IAS1 cores from the CSI-2 receiver's video side up to the first AMD video core (own CSI-2
#     receiver required), followed by one AXI4-Stream clock crossing. Equal values: one clock for everything.
# Off 2026-12-22 (the default follows FRMBUF_CLK_MHZ, see "ISP clock default" below it): if {![info exists ISP_CLK_MHZ]} { set ISP_CLK_MHZ 400 }
if {![info exists AXI_CLK_MHZ]} { set AXI_CLK_MHZ 200 }

# IAS1 pipeline (IAS-AR1335, DUAL-AR1335): pixels per clock of every core from the CSI-2 receiver to the frame
# buffer writer (1, 2 or 4), and the longest line in pixels (16 MP sensors: 4656). 4K-UHD default 2 (since
# 2026-12-08, Phase 1 of docs/ISP_PLAN.md): with the own cores 800 Mpixel/s on the 400 MHz ISP clock and 600 at the
# writer's 300 MHz, against the AR1335's 398 Mpixel/s peak. 4 was needed while AMD cores ran on the 200 MHz AXI
# clock (800 Mpixel/s there); keep 4 if any of CSI_RX .. FRMBUF below is set to amd. The device tree
# (_build_scripts ar1335-ias.dts: scaler xlnx,pix-per-clk, frame buffer xlnx,pixels-per-clock) must match.
if {![info exists ISP_PPC]} { set ISP_PPC [expr {$MODE == "4K-UHD" ? 2 : 1}] }
if {![info exists ISP_MAX_COLS]} { set ISP_MAX_COLS 5120 }

# CSI-2 receivers of the AR1335 pipelines (IAS-AR1335, DUAL-AR1335): amd = AMD MIPI CSI-2 RX Subsystem; own = AMD
# MIPI D-PHY IP + our controller sources/isp/d9isp_csi2rx.v (docs/CSI2_RX_PLAN.md), in a hierarchy with the
# subsystem's name, pins and register addresses (controller at +0x0000, D-PHY registers at +0x1000).
# The video cores below default to own since 2026-12-08 (each passed its A/B against the AMD core on the KV260).
if {![info exists CSI_RX]} { set CSI_RX own }

# Demosaic of the AR1335 pipelines (IAS-AR1335, DUAL-AR1335): amd = axis_subset_converter (RAW10 bit remap) + AMD
# v_demosaic; own = sources/isp/d9isp_demosaic.v, remap + Malvar-He-Cutler demosaic in one core built for 450 MHz
# with v_demosaic's registers, cell name and address (same Linux driver and device tree), docs/ISP_DEMOSAIC.md.
if {![info exists DEMOSAIC]} { set DEMOSAIC own }

# Gamma LUT of the AR1335 pipelines: amd = AMD v_gamma_lut (+ axis_subset_converter cutting 10 to 8 bits with
# ISP_10BIT); own = sources/isp/d9isp_gamma.v, LUT + bit cut in one core built for 400 MHz, with v_gamma_lut's
# registers, cell name and address (same Linux driver and device tree), docs/ISP_GAMMA.md. With the own demosaic
# and the split clock it runs on the ISP clock, and the clock crossing moves behind it.
if {![info exists GAMMA]} { set GAMMA own }

# Scaler of the IAS1 pipeline (IAS-AR1335, DUAL-AR1335): amd = AMD VPSS (v_proc_ss scaler-only); own =
# sources/isp/d9isp_scaler.v, 6-tap polyphase V + H scaler and RGB -> YUV 4:4:4 built for 400 MHz, bit-exact with the
# VPSS for the driver's tables, with its registers, cell name and address (same Linux driver and device tree),
# docs/ISP_SCALER.md. With the own gamma LUT on the ISP clock it runs there too, and the clock crossing moves
# behind it (in front of the frame buffer writer).
if {![info exists SCALER]} { set SCALER own }
# Clock of the own scaler: isp = the ISP clock (needs the own gamma LUT on it; the clock crossing moves behind the
# scaler, in front of the frame buffer writer; Kria-DUAL-AR1335_scl at 400 MHz, 4 ppc: WNS +0.033 ns); axi = the AXI
# clock (AXI_CLK_MHZ, as the VPSS; the crossing stays in front of it; 4 ppc at 200 MHz = the writer's 800 Mpixel/s).
if {![info exists SCALER_CLK]} { set SCALER_CLK isp }

# Scaler of the IAS0 pipeline (DUAL-AR1335: AP1302 YUV 4:2:2): amd = AMD VPSS (v_proc_ss scaler-only with CSC); own =
# sources/isp/d9isp_scaler.v with YUV 4:2:2 in (IN422, YUV -> RGB, 4:2:2 / 4:2:0 out), bit-exact with that VPSS
# (docs/ISP_SCALER.md), under its cell name and address (same Linux driver and device tree), on the AXI clock.
# none (2026-12-22, size: -4.6k LUT, -7.1k FF, -68 DSP, -5 URAM) = no scaler: the CSI-2 receiver's YUV 4:2:2 stream
# goes straight into the frame buffer writer (d9isp_frmbuf_wr IN422: YUYV / UYVY / NV16 / NV12, NV12 from the even
# lines' chroma; needs FRMBUF own). The AP1302 scales to the size asked for, so the sizes stay; RGB from IAS0 and
# sizes the AP1302 cannot make are gone. No scaler node in the device tree (the video node links to the receiver).
# Default: none with KV260_PLC (the fullest design; Android's kv260_plc device trees take the overlay without the
# IAS0 scaler, zynqmp-kv260-vcu-nosc.dtso), else own (Linux device trees and kv260_vcu describe the scaler).
# Off 2026-12-22 (SCALER0 none): if {![info exists SCALER0]} { set SCALER0 own }
if {![info exists SCALER0]} { set SCALER0 [expr {[info exists KV260_PLC] && $KV260_PLC ? "none" : "own"}] }

# IAS1 frame buffer writer (v_frmbuf_wr_0, 256-bit AXI to HPC0): burst length in beats (2..256) and write
# transactions in flight (2..32). The IP's defaults (16, 4: 2 KB in flight) held 10-bit RGB (4 bytes/pixel) at
# 4208x3600 and 4800x3600 x 30 fps (1.8 / 2.1 GB/s) to 28 fps; with 128, 16 (64 KB in flight) 4208x3600 and
# 4800x3120 run at 30 fps and 4800x3600 at 29.4 fps (KV260 2026-12-07, docs/ISP_SCALER.md, "Board results"); with
# FRMBUF_CLK_MHZ 300 below 4800x3600 too.
if {![info exists FRMBUF_BURST]} { set FRMBUF_BURST 128 }
if {![info exists FRMBUF_OUTSTANDING]} { set FRMBUF_OUTSTANDING 16 }
# Clock in MHz of the IAS1 frame buffer writer, fb_interconnect (its crossbar and HPC0 side) and the PS port HPC0
# (see "CLOCKS" below); empty or equal to AXI_CLK_MHZ = the AXI clock. The PS-PL ports take up to 333 MHz. HPC0 is
# 128 bits wide: 3.2 GB/s raw at 200 MHz, which carried about 2.03 GB/s in practice, short of the 2.07 GB/s of 10-bit
# RGB 4800x3600 x 30 fps; at 300 MHz (Kria-DUAL-AR1335_fb300, WNS +0.003 ns) 4800x3600 runs exact at 30 fps, and
# 5120x3840 (2.4 GB/s) with IAS0 alongside too (KV260 2026-12-07, docs/ISP_SCALER.md). Default 300 (user 2026-12-07);
# 333.333 (the PS-PL port maximum, as the VCU designs use; user 2026-12-17) needs its own MMCM (fb_clk, "CLOCKS").
if {![info exists FRMBUF_CLK_MHZ]} { set FRMBUF_CLK_MHZ 333.333 }

# VCU (H.264 / H.265 encoder + decoder hard block of the K26), as in the zcu104_vcu design: 1 = on (user 2026-12-17:
# an option, off unless set). Encoder 0/1 -> HP0/HP1, decoder 0/1 -> HP2/HP3 (128-bit), MCU -> HPC1 (32-bit), each
# through two AXI register slices (VCU side / PS side) at 333.333 MHz (the writer clock fb_clk when FRMBUF_CLK_MHZ is
# 333.333, else an MMCM vcu_clk of its own); registers on HPM0_LPD at 0x80000000 (1 MB) at 100 MHz, the VCU's own
# AXI-Lite clock (no crossing); PLL reference 33.333 MHz; reset EMIO GPIO 19 (Linux gpio 97, high = reset; the VCU
# runs by default); interrupt on the next free pl_ps_irq input. Linux: devicetree-kv260 triple-cam-*-vcu.dtsi.
if {![info exists KV260_VCU]} { set KV260_VCU 0 }

# Display compositor + RGBA -> NV12 converter for Android (user 2026-12-19: "add pl composer and nv12 converter to
# Kria triple cam design same way it done in zcu104"), from the zcu104_vcu design: sources/display/pl_compositor.v
# (KV260_PLC planes, 1..8, 0 = off; DRM "aosp,pl-compositor", feeds the DisplayPort live video input, Android's
# hardware composer puts its layers on these planes instead of composing them on the GPU) and
# sources/display/rgba2nv12.v ("aosp,rgba2nv12", screen frames for the VCU encoder). Needs KV260_VCU: both run on the
# VCU's 333.333 MHz clock, read/write PS DDR through a 3:1 SmartConnect with the VCU MCU on HPC1 (now 128-bit), and sit
# [2026-12-19, user: MCU and rgba2nv12 to the LPD port: compositor alone on HPC1 (128-bit), rgba2nv12 + VCU MCU through a
# 2:1 SmartConnect on S_AXI_LPD (128-bit); the MCU's 32-bit HPC1 of KV260_VCU alone is unchanged]
# [later 2026-12-19, user: no SmartConnect: rgba2nv12 alone on S_AXI_LPD, the VCU MCU on a slave port of fb_interconnect
# (the camera writers' AXI Interconnect -> HPC0); the 2:1 SmartConnect was 5.6k LUTs / 7.2k FFs]
# on the zcu104_vcu register bus: HPM0_LPD at 333.333 MHz -> SmartConnect -> VCU (asynchronous clock converter to its
# 100 MHz AXI-Lite), rgba2nv12 0x80100000, compositor 0x80110000 (64 KB each, as on the ZCU104). Interrupts: every
# pl_ps_irq input is taken, so they replace the two gamma LUT interrupts (no Linux driver requests those: v_gamma_lut
# and d9isp_gamma are configured by register only): compositor = IAS1's gamma line (pl_ps_irq0[3], SPI 92), rgba2nv12 =
# the RPi's (pl_ps_irq1[4], SPI 108); the build log prints them ("PLC IRQ"). Constraints: constraints/kv260_plc.xdc.
if {![info exists KV260_PLC]} { set KV260_PLC 0 }
if {$KV260_PLC && !$KV260_VCU} { error "KV260_PLC needs KV260_VCU 1 (its clock, HPC1 port and register bus)" }

# ISP clock default (2026-12-22, user: "switch all isp to 333 clock"): the writer clock FRMBUF_CLK_MHZ when there is
# one, else 400. Equal to FRMBUF_CLK_MHZ = the IAS1 pipeline runs on the writer clock itself (the MMCM fb_clk): no
# third cpu_clk output, no stream clock crossing in front of the writer (d9isp_top MEM_ASYNC 0). At 333.333 MHz and
# 2 pixels per clock that is 667 Mpixel/s against the AR1335's 398 Mpixel/s peak (442 link maximum), and 0.5 ns more
# per path than at 400 MHz. ISP_CLK_MHZ 400 = as until 2026-12-22 (cpu_clk clk_out3, crossing in front of the writer).
if {![info exists ISP_CLK_MHZ]} {
    set ISP_CLK_MHZ [expr {$FRMBUF_CLK_MHZ ne "" && $FRMBUF_CLK_MHZ != $AXI_CLK_MHZ ? $FRMBUF_CLK_MHZ : 400}]
}
# Clock of the other two pipelines (2026-12-22): the RPi pipeline of TRIPLE-CAM (as d9isp_top: D9ISP_TOP rpi) and
# IAS0 (CSI-2 receiver's video side, scaler if any, writer; needs CSI_RX own and FRMBUF own, SCALER0 own or none).
#   fb  = the writer clock (FRMBUF_CLK_MHZ): their HPC0 ports need no AXI clock converter in fb_interconnect (396 LUT /
#         1138 FF each in Kria-TRIPLE-CAM_plc5p_sz3); the register ports stay on the AXI clock and cross inside
#         d9isp_top (ISP_ASYNC, MEM_LITE_ASYNC). A pipeline that does not meet the conditions stays on the AXI clock.
#   axi = the AXI clock (as until 2026-12-22)
if {![info exists PIPE_CLK]} { set PIPE_CLK fb }
# Register port of the IAS0 writer (d9isp_frmbuf_wr has one clock for data and registers):
#   fpd = 0xA00A0000 on vpss_interconnect (HPM0_FPD), which crosses to the writer's clock itself;
#   lpd = 0x80120000 on the 333.333 MHz register bus of KV260_PLC (vcu_lite_ic M03, HPM0_LPD): no crossing with
#         PIPE_CLK fb. With D9ISP_TOP ias1 rpi it was vpss_interconnect's last port: the interconnect (width
#         converter + protocol converter, about 1.2k LUT) goes and HPM0_FPD is switched off. Needs KV260_PLC and
#         PIPE_CLK fb. Device tree: the writer node's address (_build_scripts zynqmp-kv260-vcu-nosc.dtso).
# Default auto: lpd with KV260_PLC when IAS0 is on the writer clock, else fpd (the Linux device trees and kv260_vcu
# keep 0xA00A0000).
if {![info exists IAS0_REG]} { set IAS0_REG auto }

# Frame buffer writers of the AR1335 pipelines (IAS-AR1335, DUAL-AR1335: v_frmbuf_wr_0, and v_frmbuf_wr_ias0 of
# IAS0): amd = AMD v_frmbuf_wr; own = sources/isp/d9isp_frmbuf_wr.v (docs/ISP_FRMBUF.md) under their cell names and
# addresses (same Linux driver and device tree), 128-bit AXI; needs ISP_PPC 2 or 4 (4K-UHD).
if {![info exists FRMBUF]} { set FRMBUF own }

# Timing margin (docs/ISP_PLAN.md, "Timing margin"): extra setup uncertainty in ns on the PL clocks (cpu_clk) while
# placing (and phys_opt) and while routing; it is taken off again after post-route phys_opt, before the bitstream.
# Vivado stops optimizing once every path meets its constraint, so without it a build ends near WNS 0 however much
# room the design has. {0 0} = off. While it is on, the WNS in the log and in the routed / postroute_physopted reports
# is lower than the real one by these values; the real timing is impl_1/bd_wrapper_timing_summary_real.rpt
# ("TIMING_REAL" lines in runme.log).
if {![info exists TIMING_EXTRA]} { set TIMING_EXTRA {0.25 0.20} }

# Appended to the project name Kria-<CAMERA> (and its folder) to keep test builds apart from the main one,
# e.g. "_bypass" -> Kria-IAS-AR1335_bypass. Empty = the name _build_scripts/configure_UbuntuBase.sh uses.
if {![info exists PROJECT_SUFFIX]} { set PROJECT_SUFFIX "" }

######################## Project Global Variables ##############################
set OS [lindex $tcl_platform(os) 0]

set ProjectPart xck26-sfvc784-2LV-c
set ProjectBoard xilinx.com:kv260_som:part0:1.3
set BoardConnections {som240_1_connector xilinx.com:kv260_carrier:som240_1_connector:1.3}

set CAM_INTERFACE IAS
if {$::CAMERA == "RPI-IMX219"} {
    set CAM_INTERFACE RPI
} elseif {$::CAMERA == "ISP-AR1335"} {
    set CAM_INTERFACE ISP
}
# IAS_PIPE: the raw Bayer pipeline (IAS1 AR1335 in IAS-AR1335 and as the first camera of DUAL-AR1335; the RPi
#   IMX519 in RPI-IMX519; cell names and addresses are the same)
# RAW_RPI: that pipeline takes the IMX519 on the RPi connector instead of the AR1335 on IAS1 (RPI-IMX519)
# DUAL_AP1302: the second pipeline for the AP1302 + AR1335 on IAS0 (DUAL-AR1335, TRIPLE-CAM)
# RPI_PIPE: a third pipeline for the IMX519 on the RPi connector next to the two AR1335 ones (TRIPLE-CAM)
set IAS_PIPE [expr {$::CAMERA in {IAS-AR1335 DUAL-AR1335 RPI-IMX519 TRIPLE-CAM}}]
set RAW_RPI [expr {$::CAMERA == "RPI-IMX519"}]
set DUAL_AP1302 [expr {$::CAMERA in {DUAL-AR1335 TRIPLE-CAM}}]
set RPI_PIPE [expr {$::CAMERA == "TRIPLE-CAM"}]
if {$::RPI_PIPE && $::CSI_RX ne "own"} {
    # the RPi D-PHY is a second SupportLevel 0 client of the IAS0 one, only tried with the own receivers
    puts stdout "TRIPLE-CAM: CSI_RX own (was $::CSI_RX)"
    set ::CSI_RX own
}
if {$::RPI_PIPE && $::AE_AWB != 1} { error "TRIPLE-CAM is only built with AE_AWB 1 (IAS1 pipeline with AE/AWB)" }

#### Version Checking ##########################################################
set scriptName [file split [file rootname [ info script ]]]
puts stdout "scriptName is $scriptName"

set NameFields [split [lindex $scriptName end] _]
puts stdout "NameFields is $NameFields"
set Major [lindex $NameFields end-1]
puts stdout "Major is $Major"
set Minor [lindex $NameFields end]
puts stdout "Minor is $Minor"
set ToolsVersion [version -short]

if {[string compare [version -short] 2025.2] != 0} {
    return -code error [format "Unsupported Vivado version. Try 2025.2"]
}

#### Project Local Variables - Don't touch ! ###################################
set scrPath [file dirname [file normalize [info script]]]
set srcRoot [join [lrange [file split [file dirname [file normalize [info script]]]] 0 end-1] "/"]
#set srcRoot [join [lrange [file split [file dirname [info script]]] 0 end-1] "/"]

puts stdout "scrPath is ${scrPath}"
puts stdout "srcRoot is ${srcRoot}"

#return -code 1

#set origin_dir "."
set ProjectName Kria-${CAMERA}${PROJECT_SUFFIX}
set ProjectFolder $ProjectName
set ProjectIPRepos ${srcRoot}/_ip_repos/

#Remove unnecessary files.
set file_list [glob -nocomplain webtalk*.*]
foreach name $file_list {
    file delete $name
}

#Delete old project if folder already exists.
if {[file exists .Xil]} { 
    file delete -force .Xil
}

#Delete old project if folder already exists.
if {[file exists "$ProjectFolder"]} { 
    file delete -force $ProjectFolder
}

#return -code 1

variable GPIO0_count 0
global PS2PL_N_MI
global PS2PL_N_SI
set PS2PL_N_MI 0
set PS2PL_N_SI 1

proc connect_ps2pl {side block port {clk_source ""} {clk_name ""} {rsr_source ""} {rst_name ""}} {

    if {"" == [get_bd_cells ps2pl]} {
    
        #set_property -dict [list CONFIG.PSU__USE__M_AXI_GP2 {1} CONFIG.PSU__MAXIGP2__DATA_WIDTH {64}] [get_bd_cells cpu]
        set_property -dict [list CONFIG.PSU__USE__M_AXI_GP0 {1} CONFIG.PSU__MAXIGP0__DATA_WIDTH {128}] [get_bd_cells cpu]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins cpu/maxihpm1_fpd_aclk]
        
        create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 ps2pl
        set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells ps2pl]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins ps2pl/ACLK]
        connect_bd_net [get_bd_pins cpu_rst/interconnect_aresetn] [get_bd_pins ps2pl/ARESETN]
        connect_bd_intf_net [get_bd_intf_pins cpu/M_AXI_HPM1_FPD] -boundary_type upper [get_bd_intf_pins ps2pl/S00_AXI]

        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins ps2pl/S00_ACLK]
        connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins ps2pl/S00_ARESETN]
    
    }

    puts stdout "PS2PL_N_MI is $::PS2PL_N_MI"
    puts stdout "PS2PL_N_SI is $::PS2PL_N_SI"
    
    if {$side == "MASTER"} {
        set M2S_M1AXI M[format %02u $::PS2PL_N_MI]_AXI
        set M2S_M1CLK M[format %02u $::PS2PL_N_MI]_ACLK
        set M2S_M1RST M[format %02u $::PS2PL_N_MI]_ARESETN
        set_property CONFIG.NUM_MI [expr {$::PS2PL_N_MI + 1}] [get_bd_cells ps2pl]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins ps2pl/$M2S_M1AXI] [get_bd_intf_pins $block/$port]
        
        if {"" == $clk_source} {
            connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins ps2pl/$M2S_M1CLK]
            connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins ps2pl/$M2S_M1RST]
        } else {
            connect_bd_net [get_bd_pins $clk_source/$clk_name] [get_bd_pins ps2pl/$M2S_M1CLK]
            connect_bd_net [get_bd_pins $rsr_source/$rst_name] [get_bd_pins ps2pl/$M2S_M1RST]
        }
        
        set ::PS2PL_N_MI [expr $::PS2PL_N_MI + 1]
        
    } else {
        set M2S_M1AXI S[format %02u $::PS2PL_N_SI]_AXI
        set M2S_M1CLK S[format %02u $::PS2PL_N_SI]_ACLK
        set M2S_M1RST S[format %02u $::PS2PL_N_SI]_ARESETN
        set_property CONFIG.NUM_SI [expr {$::PS2PL_N_SI + 1}] [get_bd_cells ps2pl]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins ps2pl/$M2S_M1AXI] [get_bd_intf_pins $block/$port]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins ps2pl/$M2S_M1CLK]
        connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins ps2pl/$M2S_M1RST]
        set ::PS2PL_N_SI [expr $::PS2PL_N_SI + 1]
    }
}

global PL2PS_N_MI
global PL2PS_N_SI
set PL2PS_N_MI 1
set PL2PS_N_SI 0

proc connect_pl2ps {side block port} {

    if {"" == [get_bd_cells pl2ps]} {

        set_property -dict [list CONFIG.PSU__USE__S_AXI_GP6 {1} CONFIG.PSU__SAXIGP6__DATA_WIDTH {128}] [get_bd_cells cpu]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins cpu/maxihpm0_fpd_aclk]

        create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 pl2ps
        set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells pl2ps]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins pl2ps/ACLK]
        connect_bd_net [get_bd_pins cpu_rst/interconnect_aresetn] [get_bd_pins pl2ps/ARESETN]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins pl2ps/M00_AXI] [get_bd_intf_pins cpu/S_AXI_LPD]

        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins pl2ps/M00_ACLK]
        connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins pl2ps/M00_ARESETN]
    }

    if {$side == "SLAVE"} {
        set M2S_M1AXI S[format %02u $::PL2PS_N_SI]_AXI
        set M2S_M1CLK S[format %02u $::PL2PS_N_SI]_ACLK
        set M2S_M1RST S[format %02u $::PL2PS_N_SI]_ARESETN
        set_property CONFIG.NUM_SI [expr {$::PL2PS_N_SI + 1}] [get_bd_cells pl2ps]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins pl2ps/$M2S_M1AXI] [get_bd_intf_pins $block/$port]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins pl2ps/$M2S_M1CLK]
        connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins pl2ps/$M2S_M1RST]
        set ::PL2PS_N_SI [expr {$::PL2PS_N_SI + 1}]
    } else {
        set M2S_M1AXI S[format %02u $::PL2PS_N_MI]_AXI
        set M2S_M1CLK S[format %02u $::PL2PS_N_MI]_ACLK
        set M2S_M1RST S[format %02u $::PL2PS_N_MI]_ARESETN
        set_property CONFIG.NUM_MI [expr {$::PL2PS_N_MI + 1}] [get_bd_cells pl2ps]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins pl2ps/$M2S_M1AXI] [get_bd_intf_pins $block/$port]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins pl2ps/$M2S_M1CLK]
        connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins pl2ps/$M2S_M1RST]
        set ::PL2PS_N_MI [expr {$::PL2PS_N_MI + 1}]
    }
}

# AXI-Lite of the raw-domain ISP blocks of Phase 2 (d9isp_dpc, ...): isp_lite, one interconnect for all pipelines on a
# ps2pl port (HPM1), since the 16 ports of vpss_interconnect are all used in TRIPLE-CAM. All its ports run on the AXI
# clock; the ISP clock section puts a clock converter in front of a block that moves to the ISP clock.
proc connect_isp_lite {cell port} {
    if {"" == [get_bd_cells -quiet isp_lite]} {
        create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 isp_lite
        set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells isp_lite]
        foreach p {ACLK S00_ACLK} { connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_lite/$p] }
        foreach p {ARESETN S00_ARESETN} { connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins isp_lite/$p] }
        connect_ps2pl MASTER isp_lite S00_AXI
        set n 0
    } else {
        set n [get_property CONFIG.NUM_MI [get_bd_cells isp_lite]]
        set_property CONFIG.NUM_MI [expr {$n + 1}] [get_bd_cells isp_lite]
    }
    set m M[format %02u $n]
    connect_bd_intf_net -boundary_type upper [get_bd_intf_pins isp_lite/${m}_AXI] [get_bd_intf_pins $cell/$port]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_lite/${m}_ACLK]
    connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins isp_lite/${m}_ARESETN]
    puts stdout "ISP_LITE ${m}: $cell/$port"
}

proc connect_irq2ps {block port bd_port} {

    puts stdout "proc connect_irq2ps: $block $port"
    set num_ports 0
    set concat_id 0
    if {"" == [get_bd_cells concat_irq2ps0]} {
        #Add IP block.
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlconcat:2.1 concat_irq2ps0
        #Connect to PS and configure.
        set_property -dict [list CONFIG.PSU__USE__IRQ0 {1}] [get_bd_cells cpu]
        connect_bd_net [get_bd_pins concat_irq2ps0/dout] [get_bd_pins cpu/pl_ps_irq0]
        set_property CONFIG.NUM_PORTS 1 [get_bd_cells concat_irq2ps0]
    } else {
        set num_ports [get_property CONFIG.NUM_PORTS [get_bd_cells concat_irq2ps0]]
        if {$num_ports == 8} {
            set concat_id 1
            if {"" == [get_bd_cells concat_irq2ps1]} {
                #Add IP block.
                create_bd_cell -type ip -vlnv xilinx.com:ip:xlconcat:2.1 concat_irq2ps1
                #Connect to PS and configure.
                set_property -dict [list CONFIG.PSU__USE__IRQ1 {1}] [get_bd_cells cpu]
                connect_bd_net [get_bd_pins concat_irq2ps1/dout] [get_bd_pins cpu/pl_ps_irq1]
                set_property CONFIG.NUM_PORTS 1 [get_bd_cells concat_irq2ps1]
                set num_ports 0
            } else {
                set num_ports [get_property CONFIG.NUM_PORTS [get_bd_cells concat_irq2ps1]]
            }
        }
    }

    set_property CONFIG.NUM_PORTS [expr {$num_ports + 1}] [get_bd_cells concat_irq2ps${concat_id}]
    set IRQ_PORT In[format %01u $num_ports]
    
    if {$bd_port == 1} {
        connect_bd_net [get_bd_ports $port] [get_bd_pins concat_irq2ps${concat_id}/$IRQ_PORT]
    } else {
        connect_bd_net [get_bd_pins $block/$port] [get_bd_pins concat_irq2ps${concat_id}/$IRQ_PORT]
    }
}


#### Create Project ############################################################

create_project $ProjectName ./$ProjectName -part $ProjectPart
set_property board_part ${ProjectBoard} [current_project]

if {$BoardConnections != "0"} {
    set_property board_connections ${BoardConnections} [current_project]
}

set_param synth.maxThreads 8
set_param general.maxThreads 12
auto_detect_xpm -verbose
catch {set_param xicom.use_bitstream_version_check false}
catch {set_param synth.elaboration.rodinMoreOptions "rt::set_parameter max_loop_limit 524288"}
catch {set_param synth.elaboration.rodinMoreOptions "rt::set_parameter var_size_limit 4194304"}

create_bd_design "bd"

#Add required IP repo's
set_property  ip_repo_paths $srcRoot/interfaces [current_project]
#set_property ip_repo_paths [concat [get_property ip_repo_paths [current_project]] "$::ProjectIPRepos/iic_multiplexer_v1.2"] [current_project]
#set_property ip_repo_paths [concat [get_property ip_repo_paths [current_project]] "$::ProjectIPRepos/managed_ip_project"] [current_project]

#return -code 1

if {$::CAM_INTERFACE == "RPI"} {
    add_files -norecurse $srcRoot/sources/rpi_cam_ctrl.v
    add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_rpi_imx219.xdc
    set_property used_in_synthesis false [get_files */kria_rpi_imx219.xdc]
    set_property used_in_implementation true [get_files */kria_rpi_imx219.xdc]
} elseif {$::CAM_INTERFACE == "IAS"} {
    # sources/isp: AE/AWB, d9isp_ccm and the own CSI-2 RX are module references (d9isp_ccm is always there)
    add_files -norecurse [glob $srcRoot/sources/isp/*.v]
    if {$::CSI_RX eq "own"} {
        add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_isp_csi2rx.tcl
        set_property used_in_synthesis false [get_files */kria_isp_csi2rx.tcl]
        set_property used_in_implementation true [get_files */kria_isp_csi2rx.tcl]
    }
    if {[llength $::D9ISP_TOP]} {
        # clock crossings inside d9isp_top (its receiver's: kria_isp_csi2rx.tcl above)
        add_files -fileset constrs_1 -norecurse $srcRoot/constraints/d9isp_top.tcl
        set_property used_in_synthesis false [get_files */d9isp_top.tcl]
        set_property used_in_implementation true [get_files */d9isp_top.tcl]
    }
    # camera I2C pads, sensor reset / power enable and D-PHY I/O standards of the raw pipeline's connector
    set raw_xdc [expr {$::RAW_RPI ? "kria_rpi_imx519.xdc" : "kria_ias1_ar1335.xdc"}]
    add_files -fileset constrs_1 -norecurse $srcRoot/constraints/$raw_xdc
    set_property used_in_synthesis false [get_files */$raw_xdc]
    set_property used_in_implementation true [get_files */$raw_xdc]
    if {$::DUAL_AP1302} {
        add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_ias0_ap1302.xdc
        set_property used_in_synthesis false [get_files */kria_ias0_ap1302.xdc]
        set_property used_in_implementation true [get_files */kria_ias0_ap1302.xdc]
    }
    if {$::RPI_PIPE} {
        add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_triple_rpi.xdc
        set_property used_in_synthesis false [get_files */kria_triple_rpi.xdc]
        set_property used_in_implementation true [get_files */kria_triple_rpi.xdc]
    }
} elseif {$::CAM_INTERFACE == "ISP"} {
    add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_isp_ar1335.xdc
    set_property used_in_synthesis false [get_files */kria_isp_ar1335.xdc]
    set_property used_in_implementation true [get_files */kria_isp_ar1335.xdc]
}

if {$::KV260_VCU} {
    # register slices at the VCU / PS8 boundaries (pblocks)
    add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kv260_vcu.xdc
    set_property used_in_synthesis false [get_files */kv260_vcu.xdc]
    set_property used_in_implementation true [get_files */kv260_vcu.xdc]
}
if {$::KV260_PLC} {
    add_files -norecurse [list $srcRoot/sources/display/pl_compositor.v $srcRoot/sources/display/rgba2nv12.v]
    # pixel clock on a PS8 pin of the linked netlist, bus skew, VCU clock groups: implementation only
    add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kv260_plc.xdc
    set_property used_in_synthesis false [get_files */kv260_plc.xdc]
    set_property used_in_implementation true [get_files */kv260_plc.xdc]
}

update_ip_catalog
update_compile_order -fileset sources_1

create_bd_cell -type ip -vlnv xilinx.com:ip:zynq_ultra_ps_e:3.5 cpu
apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1" }  [get_bd_cells cpu]
set_property CONFIG.PSU__FPGA_PL1_ENABLE {0} [get_bd_cells cpu]
set_property CONFIG.PSU__USE__S_AXI_GP0 {1} [get_bd_cells cpu]
set_property CONFIG.PSU__SAXIGP0__DATA_WIDTH {128} [get_bd_cells cpu]
set_property -dict [list CONFIG.PSU__GPIO0_MIO__PERIPHERAL__ENABLE {0}] [get_bd_cells cpu]
set_property -dict [list CONFIG.PSU__GPIO1_MIO__PERIPHERAL__ENABLE {1}] [get_bd_cells cpu]
set_property -dict [list CONFIG.PSU__GPIO_EMIO__PERIPHERAL__ENABLE {1}] [get_bd_cells cpu]

if {$::EMMC == 1} {
    set_property -dict [list CONFIG.PSU__SD0__DATA_TRANSFER_MODE {8Bit} CONFIG.PSU__SD0__GRP_POW__ENABLE {0} \
        CONFIG.PSU__SD0__GRP_WP__ENABLE {0} CONFIG.PSU__SD0__PERIPHERAL__ENABLE {1} \
        CONFIG.PSU__SD0__PERIPHERAL__IO {MIO 13 .. 22} CONFIG.PSU__SD0__RESET__ENABLE {1} \
        CONFIG.PSU__SD0__SLOT_TYPE {eMMC}] [get_bd_cells cpu]
}

upgrade_ip [get_ips bd_cpu_0] -log ip_upgrade.log

#return -code 1

create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 cpu_clk
set_property -dict [list CONFIG.USE_LOCKED {false} CONFIG.USE_RESET {false}] [get_bd_cells cpu_clk]
set_property -dict [list CONFIG.NUM_OUT_CLKS {2}] [get_bd_cells cpu_clk]
connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins cpu_clk/clk_in1]
set_property -dict [list CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {200.000}] [get_bd_cells cpu_clk]
# clk_out1: D-PHY core clock (200 MHz), clk_out2: AXI clock (AXI_CLK_MHZ; the "300 MHz" clock of main),
# clk_out3: ISP clock (added under CLOCKS below when it differs), then the frame buffer writer clock
# (FRMBUF_CLK_MHZ, clk_out4 or clk_out3, likewise)
set_property -dict [list CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ $::AXI_CLK_MHZ] [get_bd_cells cpu_clk]

create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 cpu_rst
connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins cpu_rst/slowest_sync_clk]
connect_bd_net [get_bd_pins cpu/pl_resetn0] [get_bd_pins cpu_rst/ext_reset_in]

regenerate_bd_layout
save_bd_design

if {$::JTAG2AXI == 1} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag2axi
    set_property -dict [list CONFIG.M_AXI_ADDR_WIDTH {64} CONFIG.M_AXI_DATA_WIDTH {64}] [get_bd_cells jtag2axi]

    connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins jtag2axi/aclk]
    connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins jtag2axi/aresetn]

    connect_ps2pl SLAVE jtag2axi M_AXI

    regenerate_bd_layout
    save_bd_design
}

##### OWN CSI-2 RX (CSI_RX own) ################################################
#
# Hierarchy <name> with the pins of the CSI-2 RX Subsystem as this script uses them (lite_aclk, lite_aresetn,
# dphy_clk_200M, video_aclk, video_aresetn, csirxss_s_axi, video_out, mipi_phy_if, csirxss_csi_irq, and the
# shared D-PHY clock: clkoutphy_out / pll_lock_out with SupportLevel 1, clkoutphy_in / pll_lock_in with 0),
# holding the MIPI D-PHY IP configured like the subsystem's internal one, d9isp_csi2rx and an AXI crossbar for the
# two register blocks. The PPI goes over single nets (the D-PHY groups it in two bus interfaces).
# clk: clock lane pin; dl: data lane pins, lane 0 first (their number is the lane count, 1, 2 or 4).
proc create_csi2rx_hier {name dt ppc rate settle sl clk dl} {
    set h $name
    set lanes [llength $dl]
    create_bd_cell -type hier $h
    foreach p {lite_aclk dphy_clk_200M video_aclk} { create_bd_pin -dir I -type clk $h/$p }
    create_bd_pin -dir I -type rst $h/lite_aresetn
    create_bd_pin -dir I -type rst $h/video_aresetn
    create_bd_pin -dir O -type intr $h/csirxss_csi_irq
    create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 $h/csirxss_s_axi
    create_bd_intf_pin -mode Master -vlnv xilinx.com:interface:axis_rtl:1.0 $h/video_out
    create_bd_intf_pin -mode Slave -vlnv xilinx.com:interface:mipi_phy_rtl:1.0 $h/mipi_phy_if

    create_bd_cell -type ip -vlnv xilinx.com:ip:mipi_dphy:4.3 $h/phy
    set phy_cfg [list CONFIG.C_DPHY_MODE {SLAVE} CONFIG.C_DPHY_LANES $lanes CONFIG.DPHY_PRESET {CSI2RX_XLNX} \
        CONFIG.C_EN_REG_IF {true} CONFIG.HP_IO_BANK_SELECTION {66} CONFIG.C_IDLY_GROUP_NAME {mipi_csi2rx_idly_group} \
        CONFIG.C_HS_LINE_RATE $rate CONFIG.C_HS_SETTLE_NS $settle CONFIG.SupportLevel $sl CONFIG.CLK_LANE_IO_LOC $clk]
    for {set l 0} {$l < $lanes} {incr l} { lappend phy_cfg CONFIG.DATA_LANE${l}_IO_LOC [lindex $dl $l] }
    set_property -dict $phy_cfg [get_bd_cells $h/phy]
    create_bd_cell -type module -reference d9isp_csi2rx $h/csi
    # the block design does not re-derive PXW / TDATA_W from DT (they keep their RAW10 defaults): set all of them
    set pxw [expr {$dt == 42 ? 8 : $dt == 43 ? 10 : $dt == 44 ? 12 : 16}]
    # Line buffer: 2^12 words of 4 pixels (3.9 AR1335 lines) for the raw cameras. After a short frame the demosaic holds
    # the next one up for two rows at its start; with 2^11 words (1.95 lines) that dropped lines again, frame after frame
    # (sim/isp/test_raw_chain.py; found on the KV260 2026-12-15 with d9isp_dpc in the pipeline).
    set_property -dict [list CONFIG.DT $dt CONFIG.PPC $ppc CONFIG.LANES $lanes CONFIG.PXW $pxw \
        CONFIG.TDATA_W [expr {(($ppc * $pxw + 7) / 8) * 8}] CONFIG.AW [expr {$dt == 43 ? 12 : 11}]] [get_bd_cells $h/csi]
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 $h/xbar
    set_property CONFIG.NUM_MI {2} [get_bd_cells $h/xbar]

    connect_bd_intf_net [get_bd_intf_pins $h/mipi_phy_if] [get_bd_intf_pins $h/phy/rx_mipi_phy_if]
    connect_bd_intf_net [get_bd_intf_pins $h/csirxss_s_axi] [get_bd_intf_pins $h/xbar/S00_AXI]
    connect_bd_intf_net [get_bd_intf_pins $h/xbar/M00_AXI] [get_bd_intf_pins $h/csi/s_axi]
    connect_bd_intf_net [get_bd_intf_pins $h/xbar/M01_AXI] [get_bd_intf_pins $h/phy/s_axi]
    connect_bd_intf_net [get_bd_intf_pins $h/csi/video_out] [get_bd_intf_pins $h/video_out]
    connect_bd_net [get_bd_pins $h/lite_aclk] [get_bd_pins $h/csi/lite_aclk] [get_bd_pins $h/phy/s_axi_aclk] \
        [get_bd_pins $h/xbar/ACLK] [get_bd_pins $h/xbar/S00_ACLK] [get_bd_pins $h/xbar/M00_ACLK] [get_bd_pins $h/xbar/M01_ACLK]
    connect_bd_net [get_bd_pins $h/lite_aresetn] [get_bd_pins $h/csi/lite_aresetn] [get_bd_pins $h/phy/s_axi_aresetn] \
        [get_bd_pins $h/xbar/ARESETN] [get_bd_pins $h/xbar/S00_ARESETN] [get_bd_pins $h/xbar/M00_ARESETN] [get_bd_pins $h/xbar/M01_ARESETN]
    connect_bd_net [get_bd_pins $h/dphy_clk_200M] [get_bd_pins $h/phy/core_clk] [get_bd_pins $h/csi/dphy_clk]
    connect_bd_net [get_bd_pins $h/csi/dphy_core_rst] [get_bd_pins $h/phy/core_rst]
    connect_bd_net [get_bd_pins $h/video_aclk] [get_bd_pins $h/csi/video_aclk]
    connect_bd_net [get_bd_pins $h/video_aresetn] [get_bd_pins $h/csi/video_aresetn]
    connect_bd_net [get_bd_pins $h/csi/csirxss_csi_irq] [get_bd_pins $h/csirxss_csi_irq]
    connect_bd_net [get_bd_pins $h/phy/rxbyteclkhs] [get_bd_pins $h/csi/rxbyteclkhs]
    foreach s {cl_stopstate cl_rxclkactivehs} { connect_bd_net [get_bd_pins $h/phy/$s] [get_bd_pins $h/csi/$s] }
    connect_bd_net [get_bd_pins $h/csi/cl_enable] [get_bd_pins $h/phy/cl_enable]
    for {set l 0} {$l < $lanes} {incr l} {
        foreach s {rxdatahs rxvalidhs rxactivehs rxsynchs stopstate errsoths errsotsynchs} {
            connect_bd_net [get_bd_pins $h/phy/dl${l}_$s] [get_bd_pins $h/csi/dl${l}_$s]
        }
        foreach s {enable forcerxmode} { connect_bd_net [get_bd_pins $h/csi/dl${l}_$s] [get_bd_pins $h/phy/dl${l}_$s] }
    }
    # d9isp_csi2rx reads only lanes 0..LANES-1: the inputs of the others are tied to 0 here (else the block design ties
    # them off itself, with a critical warning)
    if {$lanes < 4} {
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 $h/zero8
        set_property -dict [list CONFIG.CONST_WIDTH {8} CONFIG.CONST_VAL {0}] [get_bd_cells $h/zero8]
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 $h/zero1
        set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {0}] [get_bd_cells $h/zero1]
        for {set l $lanes} {$l < 4} {incr l} {
            connect_bd_net [get_bd_pins $h/zero8/dout] [get_bd_pins $h/csi/dl${l}_rxdatahs]
            foreach s {rxvalidhs rxactivehs rxsynchs stopstate errsoths errsotsynchs} {
                connect_bd_net [get_bd_pins $h/zero1/dout] [get_bd_pins $h/csi/dl${l}_$s]
            }
        }
    }
    if {$sl == 1} {
        create_bd_pin -dir O -type clk $h/clkoutphy_out
        create_bd_pin -dir O $h/pll_lock_out
        connect_bd_net [get_bd_pins $h/phy/clkoutphy_out] [get_bd_pins $h/clkoutphy_out]
        connect_bd_net [get_bd_pins $h/phy/pll_lock_out] [get_bd_pins $h/pll_lock_out]
    } else {
        create_bd_pin -dir I -type clk $h/clkoutphy_in
        create_bd_pin -dir I $h/pll_lock_in
        connect_bd_net [get_bd_pins $h/clkoutphy_in] [get_bd_pins $h/phy/clkoutphy_in]
        connect_bd_net [get_bd_pins $h/pll_lock_in] [get_bd_pins $h/phy/pll_lock_in]
    }
    puts stdout "OWN CSI-2 RX $h: DT $dt, $ppc ppc, $lanes lanes at $rate Mb/s (settle $settle ns),\
        SupportLevel $sl, clock lane $clk, data lanes $dl"
}

# Fixed register addresses of an own CSI-2 RX hierarchy: controller at base, D-PHY registers at base + 0x1000
proc assign_csi2rx_addr {h base} {
    assign_bd_address -offset $base -range 4K -target_address_space /cpu/Data \
        [get_bd_addr_segs -of_objects [get_bd_intf_pins $h/csi/s_axi]] -force
    assign_bd_address -offset [expr {$base + 0x1000}] -range 4K -target_address_space /cpu/Data \
        [get_bd_addr_segs -of_objects [get_bd_intf_pins $h/phy/s_axi]] -force
}

# Fixed register address of a d9isp_top (D9ISP_TOP) in CSI-2 RX hierarchy <h>: 1 MB at base (the D-PHY registers
# behind it at base + 0x1000, through its m_axi_dphy); its frame writes go to HPC0 DDR low only
proc assign_d9isp_top_addr {h base} {
    assign_bd_address -offset $base -range 1M -target_address_space /cpu/Data \
        [get_bd_addr_segs -of_objects [get_bd_intf_pins $h/d9isp/s_axi]] -force
    assign_bd_address -offset 0 -range 4K -target_address_space [get_bd_addr_spaces $h/d9isp/m_axi_dphy] \
        [get_bd_addr_segs -of_objects [get_bd_intf_pins $h/phy/s_axi]] -force
    set as [get_bd_addr_spaces $h/d9isp/m_axi_mm_video]
    assign_bd_address -target_address_space $as [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_LOW] -force
    foreach seg {HPC0_QSPI HPC0_DDR_HIGH HPC0_LPS_OCM} {
        exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/$seg] -target_address_space $as
    }
}

set own_csi [expr {$::CSI_RX eq "own" && $::IAS_PIPE}]
set own_dmsc [expr {$::DEMOSAIC eq "own" && $::IAS_PIPE}]
set own_gamma [expr {$::GAMMA eq "own" && $::IAS_PIPE}]
set own_scaler [expr {$::SCALER eq "own" && $::IAS_PIPE}]
set own_scaler0 [expr {$::SCALER0 eq "own" && $::DUAL_AP1302}]
set own_frmbuf  [expr {$::FRMBUF eq "own" && $::IAS_PIPE && $::ISP_PPC >= 2}]
set own_frmbuf0 [expr {$::FRMBUF eq "own" && $::DUAL_AP1302}]
set no_scaler0  [expr {$::SCALER0 eq "none" && $::DUAL_AP1302}]
if {$no_scaler0 && !($own_frmbuf0 && $own_csi)} {
    error "SCALER0 none needs FRMBUF own and CSI_RX own (the writer takes the receiver's 32-bit YUV 4:2:2 stream)"
}
if {$::FRMBUF eq "own" && $::IAS_PIPE && !$own_frmbuf} { puts "WARNING: FRMBUF own needs ISP_PPC 2 or 4: IAS1 writer stays AMD" }
# names of the writers' AXI master address spaces (module reference or AMD IP)
set fbw_as   [expr {$own_frmbuf ? "m_axi_mm_video" : "Data_m_axi_mm_video"}]
set fbw0_as  [expr {$own_frmbuf0 ? "m_axi_mm_video" : "Data_m_axi_mm_video"}]
set cut_late [expr {$::ISP_10BIT && $::ISP_8BIT_AT eq "writer" && $::IAS_PIPE}]
# ISP clock domain (see the settings): own CSI-2 receiver, AE/AWB, and with the own demosaic also demosaic and CCM
# (and the own gamma LUT)
set isp_split [expr {$::ISP_CLK_MHZ != $::AXI_CLK_MHZ && $own_csi}]
set isp_fast_dmsc [expr {$isp_split && $own_dmsc}]
# own clock of the IAS1 frame buffer writer and HPC0 (FRMBUF_CLK_MHZ)
set fb_split [expr {$::FRMBUF_CLK_MHZ ne "" && $::FRMBUF_CLK_MHZ != $::AXI_CLK_MHZ}]
# 2026-12-22: the IAS1 ISP clock is the writer clock (ISP_CLK_MHZ equal to FRMBUF_CLK_MHZ); the RPi pipeline and IAS0
# on the writer clock (PIPE_CLK fb, where the pipeline can); the IAS0 writer's registers on vcu_lite_ic (IAS0_REG lpd)
set isp_on_fb [expr {$isp_split && $fb_split && abs($::ISP_CLK_MHZ - $::FRMBUF_CLK_MHZ) < 0.01}]
set rpi_on_fb [expr {$::PIPE_CLK eq "fb" && $fb_split && $::RPI_PIPE && "rpi" in $::D9ISP_TOP}]
set ias0_on_fb [expr {$::PIPE_CLK eq "fb" && $fb_split && $::DUAL_AP1302 && $own_csi && $own_frmbuf0 &&
                      ($no_scaler0 || $own_scaler0)}]
set ias0_lpd [expr {$::DUAL_AP1302 && ($::IAS0_REG eq "lpd" || ($::IAS0_REG eq "auto" && $::KV260_PLC && $ias0_on_fb))}]
if {$ias0_lpd && !($::KV260_PLC && $ias0_on_fb)} {
    error "IAS0_REG lpd needs KV260_PLC and IAS0 on the writer clock (PIPE_CLK fb, CSI_RX own, FRMBUF own); else set IAS0_REG fpd"
}

# axis_subset_converter TDATA_REMAP that keeps the upper 8 bits of each of n 10-bit components
proc remap_10to8 {n} {
    set f {}
    for {set j [expr {$n - 1}]} {$j >= 0} {incr j -1} { lappend f "tdata\[[expr {10 * $j + 9}]:[expr {10 * $j + 2}]\]" }
    return [join $f ,]
}
# ... and the one that passes n 10-bit components unchanged, zero padded to whole bytes
proc remap_10 {n} {
    set pad [expr {(10 * $n + 7) / 8 * 8 - 10 * $n}]
    set r "tdata\[[expr {10 * $n - 1}]:0\]"
    return [expr {$pad ? "${pad}'b[string repeat 0 $pad],$r" : $r}]
}

##### VIDEO PROCESSING PIPELINE ################################################

if {$own_csi && $::RAW_RPI} {
    # RPi IMX519: RAW10, 2 lanes at 816 Mb/s (link frequency 408 MHz of the Linux driver; pins of
    # som240_1_connector_mipi_csi_raspi, byte group T2L of bank 66), HS settle = the D-PHY IP's default for the rate
    create_csi2rx_hier mipi_csi2_rx_subsyst_0 43 $::ISP_PPC 816 147 1 D7 {E5 G6}
} elseif {$own_csi} {
    # IAS1 AR1335: RAW10, 4 lanes at 1104 Mb/s (pins of som240_1_connector_mipi_csi_ias); with DUAL-AR1335 the
    # D-PHY takes its clock from the IAS0 one (SupportLevel 0, see the DUAL section below)
    create_csi2rx_hier mipi_csi2_rx_subsyst_0 43 $::ISP_PPC 1104 144 \
        [expr {$::DUAL_AP1302 ? 0 : 1}] C1 {A2 B3 B4 D4}
} else {
    create_bd_cell -type ip -vlnv xilinx.com:ip:mipi_csi2_rx_subsystem:6.0 mipi_csi2_rx_subsyst_0
}

if {$own_frmbuf} {
    # d9isp_frmbuf_wr under v_frmbuf_wr's name and port names: PPC and BPC of the IAS1 stream (10 bits with
    # ISP_8BIT_AT writer, which also gives XBGR30); derived parameters set explicitly
    create_bd_cell -type module -reference d9isp_frmbuf_wr v_frmbuf_wr_0
    set fbw_bpc [expr {$cut_late ? 10 : 8}]
    set_property -dict [list CONFIG.PPC $::ISP_PPC CONFIG.BPC $fbw_bpc CONFIG.HAS_RGBX10 [expr {$cut_late ? 1 : 0}] \
        CONFIG.TDATA_W [expr {((3 * $::ISP_PPC * $fbw_bpc + 7) / 8) * 8}]] [get_bd_cells v_frmbuf_wr_0]
    puts stdout "IAS1 FRAME BUFFER WRITER: own d9isp_frmbuf_wr (PPC $::ISP_PPC, BPC $fbw_bpc, 128-bit AXI)"
} else {
    create_bd_cell -type ip -vlnv xilinx.com:ip:v_frmbuf_wr:3.0 v_frmbuf_wr_0
    set_property -dict [list CONFIG.HAS_BGR8 {1} CONFIG.HAS_BGRX8 {1} CONFIG.HAS_RGBX8 {1} CONFIG.HAS_UYVY8 {1} \
        CONFIG.HAS_Y8 {1} CONFIG.HAS_YUV8 {1} CONFIG.HAS_YUVX8 {1} CONFIG.HAS_YUYV8 {1} \
        CONFIG.HAS_Y_UV8 {1} CONFIG.HAS_Y_UV8_420 {1} CONFIG.HAS_Y_U_V8 {1} CONFIG.HAS_Y_U_V8_420 {1}] [get_bd_cells v_frmbuf_wr_0]
    set_property -dict [list CONFIG.AXIMM_BURST_LENGTH $::FRMBUF_BURST CONFIG.AXIMM_NUM_OUTSTANDING $::FRMBUF_OUTSTANDING] \
        [get_bd_cells v_frmbuf_wr_0]
    puts stdout "IAS1 FRAME BUFFER WRITER: bursts of $::FRMBUF_BURST beats, $::FRMBUF_OUTSTANDING writes in flight"
}

make_bd_intf_pins_external  [get_bd_intf_pins mipi_csi2_rx_subsyst_0/mipi_phy_if]

create_bd_cell -type ip -vlnv xilinx.com:ip:axis_subset_converter:1.1 axis_subset_conv0
connect_bd_intf_net [get_bd_intf_pins mipi_csi2_rx_subsyst_0/video_out] [get_bd_intf_pins axis_subset_conv0/S_AXIS]

connect_bd_net [get_bd_pins cpu_clk/clk_out1] [get_bd_pins mipi_csi2_rx_subsyst_0/dphy_clk_200M]
connect_ps2pl MASTER mipi_csi2_rx_subsyst_0 csirxss_s_axi
connect_irq2ps mipi_csi2_rx_subsyst_0 csirxss_csi_irq 0
connect_irq2ps v_frmbuf_wr_0 interrupt 0
connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins mipi_csi2_rx_subsyst_0/lite_aresetn]

#### Interconnect ####
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 vpss_interconnect
set_property CONFIG.NUM_MI {2} [get_bd_cells vpss_interconnect]

connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins cpu/maxihpm0_fpd_aclk]
connect_bd_intf_net [get_bd_intf_pins cpu/M_AXI_HPM0_FPD] -boundary_type upper [get_bd_intf_pins vpss_interconnect/S00_AXI]

connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/ACLK]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/S00_ACLK]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/M00_ACLK]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/M01_ACLK]
connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/M00_AXI] [get_bd_intf_pins v_frmbuf_wr_0/s_axi_CTRL]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins cpu/saxihpc0_fpd_aclk]

connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins mipi_csi2_rx_subsyst_0/lite_aclk]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins mipi_csi2_rx_subsyst_0/video_aclk]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins axis_subset_conv0/aclk]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_frmbuf_wr_0/ap_clk]

create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 isp_reset
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_reset/slowest_sync_clk]
connect_bd_net [get_bd_pins cpu/pl_resetn0] [get_bd_pins isp_reset/ext_reset_in]
connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins axis_subset_conv0/aresetn]

connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/ARESETN]
connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/S00_ARESETN]
connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/M00_ARESETN]
connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/M01_ARESETN]

create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 fb_interconnect
set_property CONFIG.NUM_MI {1} [get_bd_cells fb_interconnect]
set_property CONFIG.S00_HAS_DATA_FIFO {1} [get_bd_cells fb_interconnect]
connect_bd_intf_net [get_bd_intf_pins v_frmbuf_wr_0/m_axi_mm_video] -boundary_type upper [get_bd_intf_pins fb_interconnect/S00_AXI]
connect_bd_intf_net -boundary_type upper [get_bd_intf_pins fb_interconnect/M00_AXI] [get_bd_intf_pins cpu/S_AXI_HPC0_FPD]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins fb_interconnect/ACLK]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins fb_interconnect/S00_ACLK]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins fb_interconnect/M00_ACLK]
connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins fb_interconnect/ARESETN]
connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins fb_interconnect/S00_ARESETN]
connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins fb_interconnect/M00_ARESETN]

create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 xlslice_0
set_property CONFIG.DIN_WIDTH {95} [get_bd_cells xlslice_0]
set_property -dict [list CONFIG.DIN_FROM {0} CONFIG.DIN_TO {0}] [get_bd_cells xlslice_0]
connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins xlslice_0/Din]

create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 xlslice_1
set_property CONFIG.DIN_WIDTH {95} [get_bd_cells xlslice_1]
set_property -dict [list CONFIG.DIN_FROM {1} CONFIG.DIN_TO {1}] [get_bd_cells xlslice_1]
connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins xlslice_1/Din]

create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 xlslice_2
set_property CONFIG.DIN_WIDTH {95} [get_bd_cells xlslice_2]
set_property -dict [list CONFIG.DIN_FROM {2} CONFIG.DIN_TO {2}] [get_bd_cells xlslice_2]
connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins xlslice_2/Din]

connect_bd_net [get_bd_pins xlslice_0/Dout] [get_bd_pins mipi_csi2_rx_subsyst_0/video_aresetn]
connect_bd_net [get_bd_pins xlslice_1/Dout] [get_bd_pins v_frmbuf_wr_0/ap_rst_n]

if {$own_scaler} {
    # d9isp_scaler under the VPSS's name and pin names (aclk_axis, aclk_ctrl, aresetn_ctrl, s_axi_ctrl, s_axis,
    # m_axis); 10-bit with ISP_8BIT_AT writer, else 8-bit; PPC and line length below. Derived parameters are set
    # explicitly (the block design does not re-derive them).
    create_bd_cell -type module -reference d9isp_scaler v_proc_ss_1
    set scl_bpc [expr {$cut_late ? 10 : 8}]
    # TDATA_W and S_TDATA_W (input bus) both set: the block design keeps the RTL defaults' values (4 ppc) otherwise
    set scl_tdw [expr {((3 * $::ISP_PPC * $scl_bpc + 7) / 8) * 8}]
    set_property -dict [list CONFIG.PPC $::ISP_PPC CONFIG.BPC $scl_bpc CONFIG.MAX_COLS $::ISP_MAX_COLS \
        CONFIG.URAM 1 CONFIG.CSC 1 CONFIG.TDATA_W $scl_tdw CONFIG.S_TDATA_W $scl_tdw] [get_bd_cells v_proc_ss_1]
} else {
    create_bd_cell -type ip -vlnv xilinx.com:ip:v_proc_ss:2.3 v_proc_ss_1
    set_property -dict [list CONFIG.C_ENABLE_CSC {true} CONFIG.C_TOPOLOGY {0}] [get_bd_cells v_proc_ss_1]
}
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_1/aclk_axis]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_1/aclk_ctrl]
connect_bd_net [get_bd_pins xlslice_2/Dout] [get_bd_pins v_proc_ss_1/aresetn_ctrl]

connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/M01_AXI] [get_bd_intf_pins v_proc_ss_1/s_axi_ctrl]


set csc_cell v_proc_ss_0             ;# colour stage after the demosaic: VPSS CSC, or isp_ccm_0 (IAS_PIPE)
if {$::CAM_INTERFACE != "ISP"} {
    if {$own_dmsc} {
        # d9isp_demosaic under v_demosaic's name; it takes the RAW10 stream itself (axis_subset_conv0 is removed
        # after the ISP configuration below). Derived parameters are set explicitly (the block design does not
        # re-derive them).
        create_bd_cell -type module -reference d9isp_demosaic v_demosaic_0
        set dmsc_ppc $::ISP_PPC
        set dmsc_bpc [expr {$::ISP_10BIT ? 10 : 8}]
        set_property -dict [list CONFIG.PPC $dmsc_ppc CONFIG.IN_BPC 10 CONFIG.BPC $dmsc_bpc \
            CONFIG.MAX_COLS $::ISP_MAX_COLS \
            CONFIG.IN_TDATA_W [expr {(($dmsc_ppc * 10 + 7) / 8) * 8}] \
            CONFIG.TDATA_W [expr {((3 * $dmsc_ppc * $dmsc_bpc + 7) / 8) * 8}] \
            CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 CONFIG.BAYER_DEFAULT [expr {$::RAW_RPI ? 0 : 1}]] \
            [get_bd_cells v_demosaic_0]
    } else {
        create_bd_cell -type ip -vlnv xilinx.com:ip:v_demosaic:1.1 v_demosaic_0
    }

    if {$own_gamma} {
        # d9isp_gamma under v_gamma_lut's name: table and the cut to 8 bits in one core (no axis_subset_conv1)
        create_bd_cell -type module -reference d9isp_gamma v_gamma_lut_0
        set gam_ppc $::ISP_PPC
        set gam_bpc [expr {$::ISP_10BIT ? 10 : 8}]
        set gam_obpc [expr {$cut_late ? 10 : 8}]
        set_property -dict [list CONFIG.PPC $gam_ppc CONFIG.IN_BPC $gam_bpc CONFIG.OUT_BPC $gam_obpc \
            CONFIG.IN_TDATA_W [expr {((3 * $gam_ppc * $gam_bpc + 7) / 8) * 8}] \
            CONFIG.TDATA_W [expr {((3 * $gam_ppc * $gam_obpc + 7) / 8) * 8}]] [get_bd_cells v_gamma_lut_0]
    } else {
        create_bd_cell -type ip -vlnv xilinx.com:ip:v_gamma_lut:1.1 v_gamma_lut_0
    }

    connect_bd_intf_net [get_bd_intf_pins axis_subset_conv0/M_AXIS] [get_bd_intf_pins v_demosaic_0/s_axis_video]
    if {$::IAS_PIPE} {
        # Colour correction matrix on the linear RGB from the demosaic (10 bits with ISP_10BIT), before the
        # gamma LUT; the gamma LUT then feeds the scaler directly (no VPSS CSC). Static reset like d9isp_awb/d9isp_ae.
        create_bd_cell -type module -reference d9isp_ccm isp_ccm_0
        set_property -dict [list CONFIG.PPC $::ISP_PPC \
            CONFIG.BPC [expr {$::ISP_10BIT ? 10 : 8}]] [get_bd_cells isp_ccm_0]
        connect_bd_intf_net [get_bd_intf_pins v_demosaic_0/m_axis_video] [get_bd_intf_pins isp_ccm_0/s_axis]
        connect_bd_intf_net [get_bd_intf_pins isp_ccm_0/m_axis] [get_bd_intf_pins v_gamma_lut_0/s_axis_video]
        connect_bd_intf_net [get_bd_intf_pins v_gamma_lut_0/m_axis_video] [get_bd_intf_pins v_proc_ss_1/s_axis]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_ccm_0/aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins isp_ccm_0/aresetn]
        set csc_cell isp_ccm_0
        set csc_axi  isp_ccm_0/s_axi
    } else {
        create_bd_cell -type ip -vlnv xilinx.com:ip:v_proc_ss:2.3 v_proc_ss_0
        set_property CONFIG.C_TOPOLOGY {3} [get_bd_cells v_proc_ss_0]
        connect_bd_intf_net [get_bd_intf_pins v_demosaic_0/m_axis_video] [get_bd_intf_pins v_gamma_lut_0/s_axis_video]
        connect_bd_intf_net [get_bd_intf_pins v_gamma_lut_0/m_axis_video] [get_bd_intf_pins v_proc_ss_0/s_axis]
        connect_bd_intf_net [get_bd_intf_pins v_proc_ss_0/m_axis] [get_bd_intf_pins v_proc_ss_1/s_axis]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_0/aclk]
        set csc_cell v_proc_ss_0
        set csc_axi  v_proc_ss_0/s_axi_ctrl
    }
    connect_bd_intf_net [get_bd_intf_pins v_proc_ss_1/m_axis] [get_bd_intf_pins v_frmbuf_wr_0/s_axis_video]

    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_demosaic_0/ap_clk]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_gamma_lut_0/ap_clk]

    connect_irq2ps v_demosaic_0 interrupt 0
    connect_irq2ps v_gamma_lut_0 interrupt 0
    #connect_irq2ps v_frmbuf_wr_0 interrupt 0
    
    #connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins axis_subset_conv0/aresetn]
    #connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins v_demosaic_0/ap_rst_n]
    #connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins v_gamma_lut_0/ap_rst_n]
    #connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins v_proc_ss_0/aresetn]
    #connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins v_proc_ss_1/aresetn_ctrl]
    #connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins v_frmbuf_wr_0/ap_rst_n]
        
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 xlslice_3
    set_property CONFIG.DIN_WIDTH {95} [get_bd_cells xlslice_3]
    set_property -dict [list CONFIG.DIN_FROM {3} CONFIG.DIN_TO {3}] [get_bd_cells xlslice_3]
    connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins xlslice_3/Din]
    
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 xlslice_4
    set_property CONFIG.DIN_WIDTH {95} [get_bd_cells xlslice_4]
    set_property -dict [list CONFIG.DIN_FROM {4} CONFIG.DIN_TO {4}] [get_bd_cells xlslice_4]
    connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins xlslice_4/Din]
    
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 xlslice_5
    set_property CONFIG.DIN_WIDTH {95} [get_bd_cells xlslice_5]
    set_property -dict [list CONFIG.DIN_FROM {5} CONFIG.DIN_TO {5}] [get_bd_cells xlslice_5]
    connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins xlslice_5/Din]

    connect_bd_net [get_bd_pins xlslice_3/Dout] [get_bd_pins v_demosaic_0/ap_rst_n]
    connect_bd_net [get_bd_pins xlslice_4/Dout] [get_bd_pins v_gamma_lut_0/ap_rst_n]
    if {!$::IAS_PIPE} {
        connect_bd_net [get_bd_pins xlslice_5/Dout] [get_bd_pins v_proc_ss_0/aresetn]   ;# EMIO 5 unused with d9isp_ccm
    }
    
    #create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 vpss_interconnect
    set_property CONFIG.NUM_MI {5} [get_bd_cells vpss_interconnect]
    

    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/M02_ACLK]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/M03_ACLK]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/M04_ACLK]
    connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/M02_AXI] [get_bd_intf_pins v_demosaic_0/s_axi_CTRL]
    connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/M03_AXI] [get_bd_intf_pins v_gamma_lut_0/s_axi_CTRL]
    connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/M04_AXI] [get_bd_intf_pins $csc_axi]

    connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/M02_ARESETN]
    connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/M03_ARESETN]
    connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/M04_ARESETN]

} else {
    
    connect_bd_intf_net [get_bd_intf_pins axis_subset_conv0/M_AXIS] [get_bd_intf_pins v_proc_ss_1/s_axis]
    connect_bd_intf_net [get_bd_intf_pins v_proc_ss_1/m_axis] [get_bd_intf_pins v_frmbuf_wr_0/s_axis_video]
    
}

#return -code 1

##### AXI_I2C for CAMERA #######################################################
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_iic:2.1 iic2cam
connect_ps2pl MASTER iic2cam S_AXI
connect_irq2ps iic2cam iic2intc_irpt 0
connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins iic2cam/s_axi_aclk]
connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins iic2cam/s_axi_aresetn]
make_bd_intf_pins_external  [get_bd_intf_pins iic2cam/IIC]
set_property name IIC_CAM [get_bd_intf_ports IIC_0]
#return -code 1

##### AUTO WHITE BALANCE + AUTO EXPOSURE (IAS-AR1335) ##########################
#
# mipi_csi2_rx video_out (RAW10) -> d9isp_dpc (DPC 1) -> d9isp_lsc (LSC 1) -> d9isp_awb -> d9isp_ae -> axis_subset_conv0 -> v_demosaic
#
# d9isp_dpc replaces hot and dead pixels before anything measures or amplifies them; its AXI-Lite is on isp_lite.
# Both blocks work on the 10-bit Bayer data (ISP_10BIT 0: cut to RAW8 right after them).
# Control: AXI-Lite on vpss_interconnect (300 MHz), one interrupt each.
# d9isp_ae does not touch the camera I2C: it posts the sensor integration time and analog gain it wants (interrupt) and
# the Linux driver d9isp-ae sets them through the sensor driver (_build_scripts linux-xlnx-6.18).
# Register map and usage: docs/ISP_AE_AWB.md
if {$::IAS_PIPE && ($::AE_AWB == 1)} {

    # Line limit and lines in effect out of reset (the Linux driver sets the sensor's real range and values):
    # AR1335 13MP/12MP/4K modes use frame_length_lines 0x0C4E, 1080p60 uses 0x0626 (driver mode tables).
    # IMX519 (RAW_RPI; Linux driver imx519.c): integration lines up to frame length - 32 (16 MP at 9 fps: 3747,
    # 1080p60: 1180), driver default exposure 1000 lines.
    set isp_ppc $::ISP_PPC
    if {$::RAW_RPI} {
        set isp_lines_max [expr {$::MODE == "4K-UHD" ? 3715 : 1148}]
        set isp_lines 1000
    } elseif {$::MODE == "4K-UHD"} {
        set isp_lines_max 3149
        set isp_lines 3118
    } else {
        set isp_lines_max 1573
        set isp_lines 1512
    }

    create_bd_cell -type module -reference d9isp_awb isp_awb_0
    create_bd_cell -type module -reference d9isp_ae isp_ae_0
    # CFA phase 1 = GRBG: the AR1335 driver sets SGRBG10 (whatever media-ctl asks for) and v_demosaic is
    # programmed to match (checked on the KV260); the IMX519 driver sends SRGGB10 without flips (phase 0).
    # Both blocks come out of reset in BYPASS (Verilog default).
    set_property -dict [list CONFIG.PPC $isp_ppc CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 \
        CONFIG.BAYER_DEFAULT [expr {$::RAW_RPI ? 0 : 1}]] [get_bd_cells isp_awb_0]
    set_property -dict [list CONFIG.PPC $isp_ppc CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 \
        CONFIG.LINES_MAX_DEFAULT $isp_lines_max CONFIG.LINES_DEFAULT $isp_lines] [get_bd_cells isp_ae_0]
    if {$::RAW_RPI} {
        # IMX519 analog gain up to 16.0 (Sony code 960) out of reset
        set_property CONFIG.AGAIN_MAX_DEFAULT 0x4000 [get_bd_cells isp_ae_0]
        puts stdout "RPI-IMX519 AE: lines $isp_lines (max $isp_lines_max), analog gain up to 16.0 out of reset"
    }

    delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins axis_subset_conv0/S_AXIS]]
    set raw_out mipi_csi2_rx_subsyst_0/video_out
    if {$::DPC} {
        create_bd_cell -type module -reference d9isp_dpc isp_dpc_0
        set_property -dict [list CONFIG.PPC $isp_ppc CONFIG.BPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 \
            CONFIG.TUSER_W 1 CONFIG.TDEST_W 10] [get_bd_cells isp_dpc_0]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_dpc_0/aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins isp_dpc_0/aresetn]
        connect_bd_intf_net [get_bd_intf_pins $raw_out] [get_bd_intf_pins isp_dpc_0/s_axis]
        connect_isp_lite isp_dpc_0 s_axi
        set raw_out isp_dpc_0/m_axis
    }
    if {$::LSC} {
        create_bd_cell -type module -reference d9isp_lsc isp_lsc_0
        set_property -dict [list CONFIG.PPC $isp_ppc CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10] \
            [get_bd_cells isp_lsc_0]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_lsc_0/aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins isp_lsc_0/aresetn]
        connect_bd_intf_net [get_bd_intf_pins $raw_out] [get_bd_intf_pins isp_lsc_0/s_axis]
        connect_isp_lite isp_lsc_0 s_axi
        set raw_out isp_lsc_0/m_axis
    }
    if {$::BNR} {
        create_bd_cell -type module -reference d9isp_bnr isp_bnr_0
        set_property -dict [list CONFIG.PPC $isp_ppc CONFIG.BPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 \
            CONFIG.TUSER_W 1 CONFIG.TDEST_W 10] [get_bd_cells isp_bnr_0]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_bnr_0/aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins isp_bnr_0/aresetn]
        connect_bd_intf_net [get_bd_intf_pins $raw_out] [get_bd_intf_pins isp_bnr_0/s_axis]
        connect_isp_lite isp_bnr_0 s_axi
        set raw_out isp_bnr_0/m_axis
    }
    if {$::SHARP && $own_gamma && [llength [get_bd_cells -quiet v_proc_ss_1]]} {
        # between the gamma LUT and the scaler: same pixels (RGB, gam_obpc bits), TDEST 1 bit as the gamma LUT's
        create_bd_cell -type module -reference d9isp_sharp isp_sharp_0
        set_property -dict [list CONFIG.PPC $::ISP_PPC CONFIG.BPC $gam_obpc CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 \
            CONFIG.TUSER_W 1 CONFIG.TDEST_W 1 CONFIG.TDATA_W [expr {((3 * $::ISP_PPC * $gam_obpc + 7) / 8) * 8}]] \
            [get_bd_cells isp_sharp_0]
        delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins v_gamma_lut_0/m_axis_video]]
        connect_bd_intf_net [get_bd_intf_pins v_gamma_lut_0/m_axis_video] [get_bd_intf_pins isp_sharp_0/s_axis]
        connect_bd_intf_net [get_bd_intf_pins isp_sharp_0/m_axis] [get_bd_intf_pins v_proc_ss_1/s_axis]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins isp_sharp_0/aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins isp_sharp_0/aresetn]
        connect_isp_lite isp_sharp_0 s_axi
    }
    connect_bd_intf_net [get_bd_intf_pins $raw_out] [get_bd_intf_pins isp_awb_0/s_axis]
    connect_bd_intf_net [get_bd_intf_pins isp_awb_0/m_axis] [get_bd_intf_pins isp_ae_0/s_axis]
    connect_bd_intf_net [get_bd_intf_pins isp_ae_0/m_axis] [get_bd_intf_pins axis_subset_conv0/S_AXIS]

    set isp_mi [get_property CONFIG.NUM_MI [get_bd_cells vpss_interconnect]]
    set_property CONFIG.NUM_MI [expr {$isp_mi + 2}] [get_bd_cells vpss_interconnect]
    foreach isp_cell {isp_awb_0 isp_ae_0} {
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins $isp_cell/aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins $isp_cell/aresetn]
        set isp_m M[format %02u $isp_mi]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/${isp_m}_AXI] [get_bd_intf_pins $isp_cell/s_axi]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/${isp_m}_ACLK]
        connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/${isp_m}_ARESETN]
        connect_irq2ps $isp_cell irq 0
        incr isp_mi
    }

    regenerate_bd_layout
    save_bd_design
}

##### SECOND CAMERA: AR1335 BEHIND THE AP1302 ISP ON IAS0 (DUAL-AR1335) #######
#
# The AP1302 (I2C 0x3C on mux channel 0) sends YUV422 8-bit over 4 MIPI lanes:
#   mipi_csi2_rx_subsyst_1 -> v_proc_ss_ias0 (scaler + CSC) -> v_frmbuf_wr_ias0
#   (SCALER0 amd: axis_subset_conv_ias0 in front of the VPSS widens the receiver's 32 bits to its 48-bit bus)
# Settings as the ISP-AR1335 variant (CSI-2 line buffer 4096: 8192 misses 300 MHz in 2025.2). It shares
# the camera I2C (mux 0x74), the AXI-Lite (vpss_interconnect), the HPC0 port (fb_interconnect) and the
# interrupt concats with the IAS1 pipeline; it is grouped as ISP0.
# Both D-PHYs are in HP bank 66 (all three KV260 camera connectors are). They must share one PLL, as in
# AMD's two-camera platform kv260_ispMipiRx_rpiMipiRx_DP: this CSI-2 RX keeps the D-PHY shared logic
# (SupportLevel 1) and the IAS1 one takes clkoutphy/pll_lock from it (SupportLevel 0, see IAS_PIPE below).
# With a PLL in each core the IAS1 receiver saw no packets after its first stream until the IAS0 D-PHY was
# reset again (KV260, 2026-12-06). The D-PHY reset is video_aresetn, so this master gets the static PL reset
# instead of a GPIO: a reset of the shared PLL would also stop the IAS1 receiver. The Linux driver then
# leaves the core enabled and only soft-resets it (no video-reset-gpios in ar1335-dual.dts).
# EMIO GPIO (the IAS1 pipeline uses 0..6): 7 IAS0_RST (AP1302 reset), 8 IAS0_STDBY (AP1302 standby),
# 10 frame buffer reset, 11 scaler reset (9, 12, 13 unused).
# Fixed addresses for the device tree (_build_scripts ar1335-dual.dts): see the address section below.
set isp0_cells {}
if {$::DUAL_AP1302} {

    if {$own_csi} {
        # AP1302: YUV422 8-bit, 4 lanes at 896 Mb/s (pins of som240_1_connector_mipi_csi_isp), PLL master
        create_csi2rx_hier mipi_csi2_rx_subsyst_1 30 2 896 146 1 G1 {E1 F2 G3 E4}
    } else {
        create_bd_cell -type ip -vlnv xilinx.com:ip:mipi_csi2_rx_subsystem:6.0 mipi_csi2_rx_subsyst_1
        set_property -dict [list CONFIG.SupportLevel {1} \
            CONFIG.DPHYRX_BOARD_INTERFACE {som240_1_connector_mipi_csi_isp}] [get_bd_cells mipi_csi2_rx_subsyst_1]
        set_property -dict [list CONFIG.CMN_PXL_FORMAT {YUV422_8bit} CONFIG.CMN_VC {0} CONFIG.CSI_BUF_DEPTH {4096} \
            CONFIG.C_CSI_EN_ACTIVELANES {true} CONFIG.C_CSI_FILTER_USERDATATYPE {true} CONFIG.DPY_LINE_RATE {896} \
            CONFIG.CMN_NUM_PIXELS {2}] [get_bd_cells mipi_csi2_rx_subsyst_1]
    }
    make_bd_intf_pins_external [get_bd_intf_pins mipi_csi2_rx_subsyst_1/mipi_phy_if]
    set_property name mipi_phy_if_ias0 [get_bd_intf_ports -of_objects \
        [get_bd_intf_nets -of_objects [get_bd_intf_pins mipi_csi2_rx_subsyst_1/mipi_phy_if]]]

    connect_bd_net [get_bd_pins cpu_clk/clk_out1] [get_bd_pins mipi_csi2_rx_subsyst_1/dphy_clk_200M]
    connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins mipi_csi2_rx_subsyst_1/lite_aclk]
    connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins mipi_csi2_rx_subsyst_1/lite_aresetn]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins mipi_csi2_rx_subsyst_1/video_aclk]
    connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins mipi_csi2_rx_subsyst_1/video_aresetn]
    connect_ps2pl MASTER mipi_csi2_rx_subsyst_1 csirxss_s_axi

    # Scaler with CSC: YUV422 in, RGB (or YUV) out at the display size
    # Off 2026-12-22 (SCALER0 none): the chain started with "if {$own_scaler0}"
    if {$no_scaler0} {
        # no scaler: the receiver's stream goes straight into the frame buffer writer (below)
    } elseif {$own_scaler0} {
        # d9isp_scaler with YUV 4:2:2 in under the VPSS's name and pin names; AP1302 lines up to 4096 pixels, 4:2:0
        # output lines up to 8192 (the VPSS's maximum). Derived parameters set explicitly. It takes the receiver's
        # 32-bit YUV422 bus (TDEST 10 bits) as it is: no width converter in between.
        create_bd_cell -type module -reference d9isp_scaler v_proc_ss_ias0
        set_property -dict [list CONFIG.PPC 2 CONFIG.BPC 8 CONFIG.MAX_COLS 4096 CONFIG.URAM 1 CONFIG.CSC 2 \
            CONFIG.IN422 1 CONFIG.MAX_OUT 8192 CONFIG.TDATA_W 48 CONFIG.S_TDATA_W 32 CONFIG.S_TDEST_W 10] \
            [get_bd_cells v_proc_ss_ias0]
        connect_bd_intf_net [get_bd_intf_pins mipi_csi2_rx_subsyst_1/video_out] [get_bd_intf_pins v_proc_ss_ias0/s_axis]
    } else {
        # YUV422 2 pixels per clock (32 bits) onto the 48-bit 8-bit 2 ppc video bus of the VPSS
        create_bd_cell -type ip -vlnv xilinx.com:ip:axis_subset_converter:1.1 axis_subset_conv_ias0
        connect_bd_intf_net [get_bd_intf_pins mipi_csi2_rx_subsyst_1/video_out] [get_bd_intf_pins axis_subset_conv_ias0/S_AXIS]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins axis_subset_conv_ias0/aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins axis_subset_conv_ias0/aresetn]
        set_property -dict [list CONFIG.S_TDATA_NUM_BYTES.VALUE_SRC USER CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC USER \
            CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells axis_subset_conv_ias0]
        set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {4} CONFIG.M_TDATA_NUM_BYTES {6} \
            CONFIG.TDATA_REMAP {16'b0000000000000000,tdata[31:0]} CONFIG.M_TDEST_WIDTH {1}] [get_bd_cells axis_subset_conv_ias0]
        lappend isp0_cells [get_bd_cells axis_subset_conv_ias0]

        create_bd_cell -type ip -vlnv xilinx.com:ip:v_proc_ss:2.3 v_proc_ss_ias0
        set_property -dict [list CONFIG.C_TOPOLOGY {0} CONFIG.C_ENABLE_CSC {true}] [get_bd_cells v_proc_ss_ias0]
        set_property -dict [list CONFIG.C_MAX_DATA_WIDTH {8} CONFIG.C_SAMPLES_PER_CLK {2} CONFIG.C_MAX_COLS {8192} \
            CONFIG.C_MAX_ROWS {4320} CONFIG.C_COLORSPACE_SUPPORT {0} CONFIG.C_SCALER_ALGORITHM {2}] [get_bd_cells v_proc_ss_ias0]
        connect_bd_intf_net [get_bd_intf_pins axis_subset_conv_ias0/M_AXIS] [get_bd_intf_pins v_proc_ss_ias0/s_axis]
    }
    # Off 2026-12-22 (SCALER0 none): connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_ias0/aclk_axis]
    # Off 2026-12-22 (SCALER0 none): connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_ias0/aclk_ctrl]
    if {!$no_scaler0} {
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_ias0/aclk_axis]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_ias0/aclk_ctrl]
    }

    if {$no_scaler0} {
        # the 4:2:2-only writer on the receiver's bus: 32 bits ({C, Y} pixels, 2 per beat), TDEST 10 bits
        create_bd_cell -type module -reference d9isp_frmbuf_wr v_frmbuf_wr_ias0
        set_property -dict [list CONFIG.PPC 2 CONFIG.BPC 8 CONFIG.HAS_RGBX10 0 CONFIG.IN422 1 CONFIG.TDATA_W 32 \
            CONFIG.TDEST_W 10] [get_bd_cells v_frmbuf_wr_ias0]
    } elseif {$own_frmbuf0} {
        create_bd_cell -type module -reference d9isp_frmbuf_wr v_frmbuf_wr_ias0
        set_property -dict [list CONFIG.PPC 2 CONFIG.BPC 8 CONFIG.HAS_RGBX10 0 CONFIG.TDATA_W 48] \
            [get_bd_cells v_frmbuf_wr_ias0]
    } else {
        create_bd_cell -type ip -vlnv xilinx.com:ip:v_frmbuf_wr:3.0 v_frmbuf_wr_ias0
        set_property -dict [list CONFIG.HAS_BGR8 {1} CONFIG.HAS_BGRX8 {1} CONFIG.HAS_RGBX8 {1} CONFIG.HAS_UYVY8 {1} \
            CONFIG.HAS_Y8 {1} CONFIG.HAS_YUV8 {1} CONFIG.HAS_YUVX8 {1} CONFIG.HAS_YUYV8 {1} \
            CONFIG.HAS_Y_UV8 {1} CONFIG.HAS_Y_UV8_420 {1} CONFIG.HAS_Y_U_V8 {1} CONFIG.HAS_Y_U_V8_420 {1}] [get_bd_cells v_frmbuf_wr_ias0]
        set_property -dict [list CONFIG.AXIMM_ADDR_WIDTH {64} CONFIG.SAMPLES_PER_CLOCK {2} CONFIG.MAX_COLS {8192} \
            CONFIG.MAX_ROWS {4320}] [get_bd_cells v_frmbuf_wr_ias0]
    }
    # Off 2026-12-22 (SCALER0 none): connect_bd_intf_net [get_bd_intf_pins v_proc_ss_ias0/m_axis] [get_bd_intf_pins v_frmbuf_wr_ias0/s_axis_video]
    if {$no_scaler0} {
        connect_bd_intf_net [get_bd_intf_pins mipi_csi2_rx_subsyst_1/video_out] [get_bd_intf_pins v_frmbuf_wr_ias0/s_axis_video]
    } else {
        connect_bd_intf_net [get_bd_intf_pins v_proc_ss_ias0/m_axis] [get_bd_intf_pins v_frmbuf_wr_ias0/s_axis_video]
    }
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_frmbuf_wr_ias0/ap_clk]

    # AXI-Lite of the scaler and the frame buffer on vpss_interconnect (300 MHz), frames to HPC0
    set isp0_mi [get_property CONFIG.NUM_MI [get_bd_cells vpss_interconnect]]
    # Off 2026-12-22 (SCALER0 none): set_property CONFIG.NUM_MI [expr {$isp0_mi + 2}] [get_bd_cells vpss_interconnect]
    # Off 2026-12-22 (SCALER0 none): the loop was over the fixed list {v_frmbuf_wr_ias0 s_axi_CTRL v_proc_ss_ias0 s_axi_ctrl}
    set isp0_lite {v_frmbuf_wr_ias0 s_axi_CTRL}
    if {!$no_scaler0} { lappend isp0_lite v_proc_ss_ias0 s_axi_ctrl }
    set_property CONFIG.NUM_MI [expr {$isp0_mi + [llength $isp0_lite] / 2}] [get_bd_cells vpss_interconnect]
    foreach {isp0_cell isp0_port} $isp0_lite {
        set isp0_m M[format %02u $isp0_mi]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/${isp0_m}_AXI] [get_bd_intf_pins $isp0_cell/$isp0_port]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins vpss_interconnect/${isp0_m}_ACLK]
        connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/${isp0_m}_ARESETN]
        incr isp0_mi
    }
    set_property CONFIG.NUM_SI {2} [get_bd_cells fb_interconnect]
    set_property CONFIG.S01_HAS_DATA_FIFO {1} [get_bd_cells fb_interconnect]
    connect_bd_intf_net [get_bd_intf_pins v_frmbuf_wr_ias0/m_axi_mm_video] -boundary_type upper [get_bd_intf_pins fb_interconnect/S01_AXI]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins fb_interconnect/S01_ACLK]
    connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins fb_interconnect/S01_ARESETN]

    # Interrupts after the IAS1 pipeline's seven: CSI-2 RX -> pl_ps_irq0[7], frame buffer -> pl_ps_irq1[0]
    connect_irq2ps mipi_csi2_rx_subsyst_1 csirxss_csi_irq 0
    connect_irq2ps v_frmbuf_wr_ias0 interrupt 0

    # EMIO GPIO 7, 8, 10, 11: AP1302 reset and standby (pins), frame buffer / scaler resets
    # Off 2026-12-22 (SCALER0 none: GPIO 11 unused): the loop was over the fixed list {7 IAS0_RST 8 IAS0_STDBY 10 ap_rst_n 11 aresetn_ctrl}
    set isp0_gpio {7 IAS0_RST 8 IAS0_STDBY 10 ap_rst_n}
    if {!$no_scaler0} { lappend isp0_gpio 11 aresetn_ctrl }
    foreach {isp0_bit isp0_name} $isp0_gpio {
        set isp0_slice xlslice_ias0_$isp0_bit
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 $isp0_slice
        set_property -dict [list CONFIG.DIN_WIDTH {95} CONFIG.DIN_FROM $isp0_bit CONFIG.DIN_TO $isp0_bit] [get_bd_cells $isp0_slice]
        connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins $isp0_slice/Din]
        lappend isp0_cells [get_bd_cells $isp0_slice]
    }
    foreach isp0_port {IAS0_RST IAS0_STDBY} isp0_bit {7 8} {
        create_bd_port -dir O -from 0 -to 0 $isp0_port
        connect_bd_net [get_bd_pins xlslice_ias0_$isp0_bit/Dout] [get_bd_ports $isp0_port]
    }
    connect_bd_net [get_bd_pins xlslice_ias0_10/Dout] [get_bd_pins v_frmbuf_wr_ias0/ap_rst_n]
    # Off 2026-12-22 (SCALER0 none): connect_bd_net [get_bd_pins xlslice_ias0_11/Dout] [get_bd_pins v_proc_ss_ias0/aresetn_ctrl]
    if {!$no_scaler0} { connect_bd_net [get_bd_pins xlslice_ias0_11/Dout] [get_bd_pins v_proc_ss_ias0/aresetn_ctrl] }

    # Off 2026-12-22 (SCALER0 none): lappend isp0_cells [get_bd_cells mipi_csi2_rx_subsyst_1] [get_bd_cells v_proc_ss_ias0] [get_bd_cells v_frmbuf_wr_ias0]
    lappend isp0_cells [get_bd_cells mipi_csi2_rx_subsyst_1] [get_bd_cells v_frmbuf_wr_ias0]
    if {!$no_scaler0} { lappend isp0_cells [get_bd_cells v_proc_ss_ias0] }

    regenerate_bd_layout
    save_bd_design
}

##### THIRD CAMERA: IMX519 ON THE RPI CONNECTOR (TRIPLE-CAM) ##################
#
# The raw pipeline of RPI-IMX519 with the own cores only, next to the two cameras of DUAL-AR1335, on the AXI clock
# with 2 pixels per clock (the IMX519's 2 lanes at 816 Mb/s bring at most 163 Mpixel/s), 10 bits up to the writer:
#   mipi_csi2_rx_subsyst_2 -> isp_dpc_rpi -> isp_awb_rpi -> isp_ae_rpi -> v_demosaic_rpi -> isp_ccm_rpi ->
#   v_gamma_lut_rpi -> v_proc_ss_rpi -> v_frmbuf_wr_rpi, grouped as ISP2 (same cores and register maps as IAS1).
# D-PHY: a second client of the IAS0 D-PHY's PLL (SupportLevel 0; bank 66 byte group T2L), static video reset.
# The camera I2C stays with Linux alone: isp_ae_rpi's sensor requests go to the d9isp-ae driver like isp_ae_0's.
# EMIO GPIO 14 RPI_PWR_EN (pin), 15 frame buffer, 16 scaler, 17 demosaic, 18 gamma LUT resets.
# Interrupts pl_ps_irq1[1..6] (GIC SPI 105..110): CSI-2 RX, frame buffer, demosaic, gamma LUT, AWB, AE.
# Fixed addresses for the device tree (_build_scripts triple-cam.dts): CSI-2 RX 0xB0030000 (D-PHY +0x1000),
# demosaic 0xA0100000, frame buffer 0xA0110000, gamma LUT 0xA0120000, CCM 0xA0130000, scaler 0xA0140000 (256 KB),
# AWB 0xA0180000, AE 0xA0190000, DPC 0xB0180000 (address section below).
set rpi_cells {}
if {$::RPI_PIPE} {
    set rp 2
    set rtd [expr {((3 * $rp * 10 + 7) / 8) * 8}]       ;# RGB 3 x 10 bits per pixel
    set rclk [get_bd_pins cpu_clk/clk_out2]
    set rrst [get_bd_pins isp_reset/peripheral_aresetn]

    # CSI-2 RX: RAW10, 2 lanes at 816 Mb/s, PLL of the IAS0 D-PHY
    create_csi2rx_hier mipi_csi2_rx_subsyst_2 43 $rp 816 147 0 D7 {E5 G6}
    make_bd_intf_pins_external [get_bd_intf_pins mipi_csi2_rx_subsyst_2/mipi_phy_if]
    set_property name mipi_phy_if_rpi [get_bd_intf_ports -of_objects \
        [get_bd_intf_nets -of_objects [get_bd_intf_pins mipi_csi2_rx_subsyst_2/mipi_phy_if]]]
    connect_bd_net [get_bd_pins cpu_clk/clk_out1] [get_bd_pins mipi_csi2_rx_subsyst_2/dphy_clk_200M]
    connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins mipi_csi2_rx_subsyst_2/lite_aclk]
    connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins mipi_csi2_rx_subsyst_2/lite_aresetn]
    connect_bd_net $rclk [get_bd_pins mipi_csi2_rx_subsyst_2/video_aclk]
    connect_bd_net $rrst [get_bd_pins mipi_csi2_rx_subsyst_2/video_aresetn]
    connect_bd_net [get_bd_pins mipi_csi2_rx_subsyst_1/clkoutphy_out] [get_bd_pins mipi_csi2_rx_subsyst_2/clkoutphy_in]
    connect_bd_net [get_bd_pins mipi_csi2_rx_subsyst_1/pll_lock_out] [get_bd_pins mipi_csi2_rx_subsyst_2/pll_lock_in]
    connect_ps2pl MASTER mipi_csi2_rx_subsyst_2 csirxss_s_axi

    # AWB / AE: IMX519 RGGB; out of reset analog gain up to 16.0 and integration lines up to 3715 (16 MP mode at
    # 9 fps; the d9isp-ae driver sets the sensor's real ranges)
    create_bd_cell -type module -reference d9isp_awb isp_awb_rpi
    create_bd_cell -type module -reference d9isp_ae isp_ae_rpi
    set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 CONFIG.BAYER_DEFAULT 0] \
        [get_bd_cells isp_awb_rpi]
    set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 \
        CONFIG.LINES_MAX_DEFAULT 3715 CONFIG.LINES_DEFAULT 1000 CONFIG.AGAIN_MAX_DEFAULT 0x4000] \
        [get_bd_cells isp_ae_rpi]

    # demosaic (RAW10 in), colour matrix, gamma LUT, scaler and frame buffer writer, all 10-bit (the writer drops the
    # LSBs for 8-bit formats, as IAS1 with ISP_8BIT_AT writer)
    create_bd_cell -type module -reference d9isp_demosaic v_demosaic_rpi
    set_property -dict [list CONFIG.PPC $rp CONFIG.IN_BPC 10 CONFIG.BPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS \
        CONFIG.IN_TDATA_W [expr {(($rp * 10 + 7) / 8) * 8}] CONFIG.TDATA_W $rtd \
        CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 CONFIG.BAYER_DEFAULT 0] [get_bd_cells v_demosaic_rpi]
    create_bd_cell -type module -reference d9isp_ccm isp_ccm_rpi
    set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10] [get_bd_cells isp_ccm_rpi]
    create_bd_cell -type module -reference d9isp_gamma v_gamma_lut_rpi
    set_property -dict [list CONFIG.PPC $rp CONFIG.IN_BPC 10 CONFIG.OUT_BPC 10 CONFIG.IN_TDATA_W $rtd \
        CONFIG.TDATA_W $rtd] [get_bd_cells v_gamma_lut_rpi]
    create_bd_cell -type module -reference d9isp_scaler v_proc_ss_rpi
    set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 CONFIG.CSC 1 \
        CONFIG.TDATA_W $rtd CONFIG.S_TDATA_W $rtd] [get_bd_cells v_proc_ss_rpi]
    create_bd_cell -type module -reference d9isp_frmbuf_wr v_frmbuf_wr_rpi
    set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.HAS_RGBX10 1 CONFIG.TDATA_W $rtd] \
        [get_bd_cells v_frmbuf_wr_rpi]

    # defect pixel correction and lens shading correction between the receiver and AWB
    set rpi_out mipi_csi2_rx_subsyst_2/video_out
    if {$::DPC} {
        create_bd_cell -type module -reference d9isp_dpc isp_dpc_rpi
        set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 \
            CONFIG.TUSER_W 1 CONFIG.TDEST_W 10] [get_bd_cells isp_dpc_rpi]
        connect_bd_net $rclk [get_bd_pins isp_dpc_rpi/aclk]
        connect_bd_net $rrst [get_bd_pins isp_dpc_rpi/aresetn]
        connect_isp_lite isp_dpc_rpi s_axi
        lappend rpi_cells [get_bd_cells isp_dpc_rpi]
        connect_bd_intf_net [get_bd_intf_pins $rpi_out] [get_bd_intf_pins isp_dpc_rpi/s_axis]
        set rpi_out isp_dpc_rpi/m_axis
    }
    if {$::LSC} {
        create_bd_cell -type module -reference d9isp_lsc isp_lsc_rpi
        set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10] \
            [get_bd_cells isp_lsc_rpi]
        connect_bd_net $rclk [get_bd_pins isp_lsc_rpi/aclk]
        connect_bd_net $rrst [get_bd_pins isp_lsc_rpi/aresetn]
        connect_isp_lite isp_lsc_rpi s_axi
        lappend rpi_cells [get_bd_cells isp_lsc_rpi]
        connect_bd_intf_net [get_bd_intf_pins $rpi_out] [get_bd_intf_pins isp_lsc_rpi/s_axis]
        set rpi_out isp_lsc_rpi/m_axis
    }
    if {$::BNR} {
        create_bd_cell -type module -reference d9isp_bnr isp_bnr_rpi
        set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 \
            CONFIG.TUSER_W 1 CONFIG.TDEST_W 10] [get_bd_cells isp_bnr_rpi]
        connect_bd_net $rclk [get_bd_pins isp_bnr_rpi/aclk]
        connect_bd_net $rrst [get_bd_pins isp_bnr_rpi/aresetn]
        connect_isp_lite isp_bnr_rpi s_axi
        lappend rpi_cells [get_bd_cells isp_bnr_rpi]
        connect_bd_intf_net [get_bd_intf_pins $rpi_out] [get_bd_intf_pins isp_bnr_rpi/s_axis]
        set rpi_out isp_bnr_rpi/m_axis
    }
    connect_bd_intf_net [get_bd_intf_pins $rpi_out] [get_bd_intf_pins isp_awb_rpi/s_axis]
    set g2s {v_gamma_lut_rpi/m_axis_video v_proc_ss_rpi/s_axis}
    if {$::SHARP} {
        create_bd_cell -type module -reference d9isp_sharp isp_sharp_rpi
        set_property -dict [list CONFIG.PPC $rp CONFIG.BPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 \
            CONFIG.TUSER_W 1 CONFIG.TDEST_W 1 CONFIG.TDATA_W $rtd] [get_bd_cells isp_sharp_rpi]
        connect_bd_net $rclk [get_bd_pins isp_sharp_rpi/aclk]
        connect_bd_net $rrst [get_bd_pins isp_sharp_rpi/aresetn]
        connect_isp_lite isp_sharp_rpi s_axi
        lappend rpi_cells [get_bd_cells isp_sharp_rpi]
        set g2s {v_gamma_lut_rpi/m_axis_video isp_sharp_rpi/s_axis  isp_sharp_rpi/m_axis v_proc_ss_rpi/s_axis}
    }
    foreach {from to} [list isp_awb_rpi/m_axis isp_ae_rpi/s_axis \
                       isp_ae_rpi/m_axis v_demosaic_rpi/s_axis_video  v_demosaic_rpi/m_axis_video isp_ccm_rpi/s_axis \
                       isp_ccm_rpi/m_axis v_gamma_lut_rpi/s_axis_video  {*}$g2s \
                       v_proc_ss_rpi/m_axis v_frmbuf_wr_rpi/s_axis_video] {
        connect_bd_intf_net [get_bd_intf_pins $from] [get_bd_intf_pins $to]
    }
    foreach p {isp_awb_rpi/aclk isp_ae_rpi/aclk v_demosaic_rpi/ap_clk isp_ccm_rpi/aclk v_gamma_lut_rpi/ap_clk
               v_proc_ss_rpi/aclk_axis v_proc_ss_rpi/aclk_ctrl v_frmbuf_wr_rpi/ap_clk} {
        connect_bd_net $rclk [get_bd_pins $p]
    }
    foreach p {isp_awb_rpi/aresetn isp_ae_rpi/aresetn isp_ccm_rpi/aresetn} { connect_bd_net $rrst [get_bd_pins $p] }

    # EMIO GPIO 14 camera power (pin RPI_PWR_EN), 15..18 core resets (the Linux drivers' reset-gpios)
    foreach {bit pin} {14 {} 15 v_frmbuf_wr_rpi/ap_rst_n 16 v_proc_ss_rpi/aresetn_ctrl 17 v_demosaic_rpi/ap_rst_n
                       18 v_gamma_lut_rpi/ap_rst_n} {
        set s xlslice_rpi_$bit
        create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 $s
        set_property -dict [list CONFIG.DIN_WIDTH {95} CONFIG.DIN_FROM $bit CONFIG.DIN_TO $bit] [get_bd_cells $s]
        connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins $s/Din]
        if {$pin ne ""} { connect_bd_net [get_bd_pins $s/Dout] [get_bd_pins $pin] }
        lappend rpi_cells [get_bd_cells $s]
    }
    create_bd_port -dir O -from 0 -to 0 RPI_PWR_EN
    connect_bd_net [get_bd_pins xlslice_rpi_14/Dout] [get_bd_ports RPI_PWR_EN]

    # AXI-Lite on vpss_interconnect (AXI clock), frames to HPC0 through fb_interconnect S02 (it crosses to the writer
    # clock of its crossbar, as S01 does for IAS0)
    set rmi [get_property CONFIG.NUM_MI [get_bd_cells vpss_interconnect]]
    set rpi_lite {v_frmbuf_wr_rpi s_axi_CTRL v_demosaic_rpi s_axi_CTRL v_gamma_lut_rpi s_axi_CTRL isp_ccm_rpi s_axi
                  v_proc_ss_rpi s_axi_ctrl isp_awb_rpi s_axi isp_ae_rpi s_axi}
    set_property CONFIG.NUM_MI [expr {$rmi + [llength $rpi_lite] / 2}] [get_bd_cells vpss_interconnect]
    foreach {cell port} $rpi_lite {
        set m M[format %02u $rmi]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/${m}_AXI] [get_bd_intf_pins $cell/$port]
        connect_bd_net $rclk [get_bd_pins vpss_interconnect/${m}_ACLK]
        connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins vpss_interconnect/${m}_ARESETN]
        incr rmi
    }
    set_property -dict [list CONFIG.NUM_SI {3} CONFIG.S02_HAS_DATA_FIFO {1}] [get_bd_cells fb_interconnect]
    connect_bd_intf_net [get_bd_intf_pins v_frmbuf_wr_rpi/m_axi_mm_video] -boundary_type upper \
        [get_bd_intf_pins fb_interconnect/S02_AXI]
    connect_bd_net $rclk [get_bd_pins fb_interconnect/S02_ACLK]
    connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins fb_interconnect/S02_ARESETN]

    # interrupts after IAS0's frame buffer (pl_ps_irq1[0]): pl_ps_irq1[1..6]
    foreach {cell port} {mipi_csi2_rx_subsyst_2 csirxss_csi_irq v_frmbuf_wr_rpi interrupt v_demosaic_rpi interrupt
                         v_gamma_lut_rpi interrupt isp_awb_rpi irq isp_ae_rpi irq} {
        connect_irq2ps $cell $port 0
        puts stdout "TRIPLE-CAM IRQ: $cell/$port -> pl_ps_irq1\[[expr {[get_property CONFIG.NUM_PORTS [get_bd_cells concat_irq2ps1]] - 1}]\]"
    }

    lappend rpi_cells [get_bd_cells mipi_csi2_rx_subsyst_2] [get_bd_cells isp_awb_rpi] [get_bd_cells isp_ae_rpi] \
        [get_bd_cells v_demosaic_rpi] [get_bd_cells isp_ccm_rpi] [get_bd_cells v_gamma_lut_rpi] \
        [get_bd_cells v_proc_ss_rpi] [get_bd_cells v_frmbuf_wr_rpi]
    puts stdout "TRIPLE-CAM RPi pipeline: $rp ppc at $::AXI_CLK_MHZ MHz, vpss_interconnect M[format %02u [expr {$rmi - 7}]]..M[format %02u [expr {$rmi - 1}]]"
    regenerate_bd_layout
    save_bd_design
}

##### CLOCKS (AXI_CLK_MHZ, ISP_CLK_MHZ) ########################################
#
# All clocks come from cpu_clk (one MMCM on pl_clk0): clk_out1 D-PHY core clock, clk_out2 AXI clock (AXI_CLK_MHZ),
# clk_out3 ISP clock (ISP_CLK_MHZ), then the frame buffer writer clock (FRMBUF_CLK_MHZ).
#
# AXI clock: what ran on pl_clk0 (the ps2pl / pl2ps interconnects with the PS ports HPM1 and LPD, AXI IIC, the CSI-2
# register ports, JTAG-to-AXI, cpu_rst) moves to clk_out2, which already clocks HPM0, HPC0, vpss_interconnect,
# fb_interconnect, both frame buffer writers, the IAS0 pipeline and the AMD video cores. pl_clk0 then only feeds
# the MMCM.
set pl0 [get_bd_pins cpu/pl_clk0]
set axi_moved {}
foreach pin [get_bd_pins -of_objects [get_bd_nets -of_objects $pl0]] {
    set p [string trimleft $pin /]
    if {$pin eq $pl0 || $p eq "cpu_clk/clk_in1"} { continue }
    disconnect_bd_net [get_bd_nets -of_objects $pin] $pin
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] $pin
    lappend axi_moved $p
}
puts stdout "AXI CLOCK $::AXI_CLK_MHZ MHz (was pl_clk0): [join [lsort $axi_moved] {, }]"

# ISP clock: the own IAS1 cores from the CSI-2 receiver's video side up to the first AMD video core (isp_split,
# isp_fast_dmsc above) move to clk_out3 and to a reset synchronised to it (isp_hs_reset). Their AXI-Lite ports get
# an asynchronous AXI clock converter each (<cell>_cc); the interconnects stay on the AXI clock. After the last of
# them an AXI4-Stream clock converter (isp_cdc) takes the stream back to the AXI clock.
#
# 2026-12-22: with ISP_CLK_MHZ equal to FRMBUF_CLK_MHZ (isp_on_fb) the ISP clock is the writer clock: no clk_out3 and
# no isp_hs_reset (the writer clock's fb_reset serves), and no isp_cdc when the last ISP core feeds the writer. The
# writer clock is therefore made first ("Frame buffer writer clock" below, first half), the moves onto it come after
# this block (second half).
set isp_extra_cells {}
set isp_video_rst ISP/isp_reset/peripheral_aresetn
if {$isp_split && !$isp_on_fb} {
    set_property -dict [list CONFIG.NUM_OUT_CLKS {3} CONFIG.CLKOUT3_USED {true} \
        CONFIG.CLKOUT3_REQUESTED_OUT_FREQ $::ISP_CLK_MHZ] [get_bd_cells cpu_clk]
}

# Frame buffer writer clock (fb_split, FRMBUF_CLK_MHZ), first half: the clock and its reset (the comment of the
# second half below describes what moves to it)
if {$fb_split} {
    set fb_out [expr {$isp_split && !$isp_on_fb ? 4 : 3}]
    set_property -dict [list CONFIG.NUM_OUT_CLKS $fb_out CONFIG.CLKOUT${fb_out}_USED {true} \
        CONFIG.CLKOUT${fb_out}_REQUESTED_OUT_FREQ $::FRMBUF_CLK_MHZ] [get_bd_cells cpu_clk]
    # Does one VCO (800..1600 MHz, 100 MHz in, integer multiplier) give every cpu_clk output with an integer divider
    # (0.1 %)? (The block design's FREQ_HZ shows the wizard's result only after validation, so it is worked out here.)
    set fb_freqs [list 200 $::AXI_CLK_MHZ $::FRMBUF_CLK_MHZ]
    if {$isp_split && !$isp_on_fb} { lappend fb_freqs $::ISP_CLK_MHZ }
    # isp_on_fb: always the own MMCM. cpu_clk could make 200 and 333.333 MHz from one VCO (1000 MHz), but its outputs
    # are synchronous to each other (200 against 333.333: edges 1 ns apart), and the VCU block takes its 333.333 /
    # 33.333 / 100 MHz from fb_clk: the ISP pipelines, HPC0 and the VCU side stay one clock, asynchronous to the AXI
    # clock, as the writer clock was with ISP_CLK_MHZ 400.
    set fb_own 1
    for {set m 8} {$m <= 16 && $fb_own && !$isp_on_fb} {incr m} {
        set ok 1
        foreach f $fb_freqs {
            set d [expr {round(100.0 * $m / $f)}]
            if {$d < 1 || abs(100.0 * $m / $d - $f) > 0.001 * $f} { set ok 0 }
        }
        if {$ok} { set fb_own 0 }
    }
    if {$fb_own} {
        # cpu_clk's VCO (shared with the D-PHY, AXI and ISP clocks) has no divider for it (333.333 MHz next to 400 and
        # 200 gives 320): an MMCM of its own on pl_clk0 (fb_clk, VCO 1000 MHz for 333.333). The writer clock domain
        # crosses asynchronously everywhere (isp_cdc / fb_cdc, the interconnects' converters, d9isp_top MEM_ASYNC).
        set_property -dict [list CONFIG.NUM_OUT_CLKS [expr {$fb_out - 1}] CONFIG.CLKOUT${fb_out}_USED {false}] [get_bd_cells cpu_clk]
        create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 fb_clk
        set_property -dict [list CONFIG.USE_LOCKED {true} CONFIG.USE_RESET {false} CONFIG.NUM_OUT_CLKS {1} \
            CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $::FRMBUF_CLK_MHZ] [get_bd_cells fb_clk]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins fb_clk/clk_in1]
        set clk_fb [get_bd_pins fb_clk/clk_out1]
        puts stdout "FRAME BUFFER WRITER CLOCK: [expr {$isp_on_fb ? "ISP clock = writer clock" : "no cpu_clk VCO for {$fb_freqs} MHz"}]: own MMCM fb_clk"
    } else {
        set clk_fb [get_bd_pins cpu_clk/clk_out$fb_out]
    }
    create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 fb_reset
    connect_bd_net $clk_fb [get_bd_pins fb_reset/slowest_sync_clk]
    connect_bd_net [get_bd_pins cpu/pl_resetn0] [get_bd_pins fb_reset/ext_reset_in]
    if {$fb_own} { connect_bd_net [get_bd_pins fb_clk/locked] [get_bd_pins fb_reset/dcm_locked] }
    set rst_fb_ic [get_bd_pins fb_reset/interconnect_aresetn]
    set rst_fb [get_bd_pins fb_reset/peripheral_aresetn]
}

# the stream of the last ISP core goes straight into the writer (isp_on_fb, set in the ISP block)
set fb_direct 0
if {$isp_split} {
    # Off 2026-12-22 (isp_on_fb; the clk_out3 setting moved above the writer clock's first half):
    #set_property -dict [list CONFIG.NUM_OUT_CLKS 3 CONFIG.CLKOUT3_USED true CONFIG.CLKOUT3_REQUESTED_OUT_FREQ $::ISP_CLK_MHZ] [get_bd_cells cpu_clk]
    #create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 isp_hs_reset
    #connect_bd_net [get_bd_pins cpu_clk/clk_out3] [get_bd_pins isp_hs_reset/slowest_sync_clk]
    #connect_bd_net [get_bd_pins cpu/pl_resetn0] [get_bd_pins isp_hs_reset/ext_reset_in]
    if {$isp_on_fb} {
        set clk_isp $clk_fb
        set rst_isp $rst_fb
        set rst_isp_ic $rst_fb_ic
    } else {
        create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 isp_hs_reset
        connect_bd_net [get_bd_pins cpu_clk/clk_out3] [get_bd_pins isp_hs_reset/slowest_sync_clk]
        connect_bd_net [get_bd_pins cpu/pl_resetn0] [get_bd_pins isp_hs_reset/ext_reset_in]
        set clk_isp [get_bd_pins cpu_clk/clk_out3]
        set rst_isp [get_bd_pins isp_hs_reset/peripheral_aresetn]
        set rst_isp_ic [get_bd_pins isp_hs_reset/interconnect_aresetn]
    }

    # cells of the ISP clock domain (stream order) and the stream output of the last one
    set fast {}
    set cross_from {}
    foreach {cell out} {mipi_csi2_rx_subsyst_0 video_out isp_dpc_0 m_axis isp_lsc_0 m_axis isp_bnr_0 m_axis isp_awb_0 m_axis isp_ae_0 m_axis} {
        if {[llength [get_bd_cells -quiet $cell]]} { lappend fast $cell; set cross_from $cell/$out }
    }
    if {$isp_fast_dmsc} {
        # axis_subset_conv0 is removed later with DEMOSAIC own (the demosaic then follows isp_ae_0 directly)
        set chain {axis_subset_conv0 M_AXIS v_demosaic_0 m_axis_video isp_ccm_0 m_axis}
        if {$own_gamma} {
            lappend chain v_gamma_lut_0 m_axis_video isp_sharp_0 m_axis
            if {$own_scaler && $::SCALER_CLK eq "isp"} { lappend chain v_proc_ss_1 m_axis }
        }
        foreach {cell out} $chain {
            if {[llength [get_bd_cells -quiet $cell]]} { lappend fast $cell; set cross_from $cell/$out }
        }
    }
    set clk_axi [get_bd_pins cpu_clk/clk_out2]
    set rst_axi [get_bd_pins isp_reset/peripheral_aresetn]
    set isp_moved {}
    foreach cell $fast {
        set pins [get_bd_pins -quiet -of_objects [get_bd_cells $cell]]
        if {$cell eq "mipi_csi2_rx_subsyst_0"} {
            # only the receiver's video side (its register side stays on the AXI clock)
            set pins [get_bd_pins [list $cell/video_aclk $cell/video_aresetn]]
        }
        foreach pin $pins {
            set net [get_bd_nets -quiet -of_objects $pin]
            if {![llength $net]} { continue }
            set drivers [get_bd_pins -quiet -of_objects $net -filter {DIR == O}]
            if {$clk_axi in $drivers} {
                disconnect_bd_net $net $pin
                # Off 2026-12-22 (isp_on_fb): connect_bd_net [get_bd_pins cpu_clk/clk_out3] $pin
                connect_bd_net $clk_isp $pin
                lappend isp_moved [string trimleft $pin /]
            } elseif {$rst_axi in $drivers} {
                disconnect_bd_net $net $pin
                # Off 2026-12-22 (isp_on_fb): connect_bd_net [get_bd_pins isp_hs_reset/peripheral_aresetn] $pin
                connect_bd_net $rst_isp $pin
            }
        }
        # AXI-Lite port of this cell: its interconnect master port stays on the AXI clock, an AXI clock converter
        # (<cell>_cc, asynchronous) crosses. Moving the master port to the ISP clock instead (until 2026-12-15) let the
        # interconnect cross by itself, and as both clocks come from one MMCM at 1:2 it did that synchronously: 4 logic
        # levels from the crossbar, and the routes into the cores, in one 2.5 ns ISP clock period. Those were the
        # slowest paths of the whole design (docs/ISP_PLAN.md, "Timing margin").
        foreach ip [get_bd_intf_pins -quiet -of_objects [get_bd_cells $cell] -filter {MODE == Slave && VLNV =~ *aximm*}] {
            foreach peer [get_bd_intf_pins -quiet -of_objects [get_bd_intf_nets -quiet -of_objects $ip]] {
                if {![regexp {^/(vpss_interconnect|isp_lite)/(M\d\d)_AXI$} $peer -> ic m]} { continue }
                set cc ${cell}_cc
                delete_bd_objs [get_bd_intf_nets -of_objects $ip]
                create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 $cc
                set_property -dict [list CONFIG.PROTOCOL {AXI4LITE} CONFIG.ACLK_ASYNC {1}] [get_bd_cells $cc]
                connect_bd_intf_net -boundary_type upper [get_bd_intf_pins $peer] [get_bd_intf_pins $cc/S_AXI]
                connect_bd_intf_net [get_bd_intf_pins $cc/M_AXI] [get_bd_intf_pins $ip]
                connect_bd_net $clk_axi [get_bd_pins $cc/s_axi_aclk]
                connect_bd_net [get_bd_pins isp_reset/interconnect_aresetn] [get_bd_pins $cc/s_axi_aresetn]
                # Off 2026-12-22 (isp_on_fb): connect_bd_net [get_bd_pins cpu_clk/clk_out3] [get_bd_pins $cc/m_axi_aclk]
                # Off 2026-12-22 (isp_on_fb): connect_bd_net [get_bd_pins isp_hs_reset/interconnect_aresetn] [get_bd_pins $cc/m_axi_aresetn]
                connect_bd_net $clk_isp [get_bd_pins $cc/m_axi_aclk]
                connect_bd_net $rst_isp_ic [get_bd_pins $cc/m_axi_aresetn]
                lappend isp_extra_cells [get_bd_cells $cc]
                lappend isp_moved "$cc ($ic/${m}_AXI)"
                break
            }
        }
    }
    # stream back to the AXI clock
    set net [get_bd_intf_nets -of_objects [get_bd_intf_pins $cross_from]]
    set cross_to [lsearch -inline -not -exact [get_bd_intf_pins -of_objects $net] /$cross_from]
    # Off 2026-12-22 (isp_on_fb): the lines from "delete_bd_objs $net" to the isp_cdc reset connections ran always, with
    # cpu_clk/clk_out3 and isp_hs_reset/peripheral_aresetn on the isp_cdc slave side
    if {$isp_on_fb && [string match /v_frmbuf_wr_0/* $cross_to]} {
        # ISP clock = writer clock and the last ISP core feeds the writer: no crossing at all
        set fb_direct 1
        puts stdout "ISP CLOCK $::ISP_CLK_MHZ MHz = writer clock: [join [lsort $isp_moved] {, }]; $cross_from feeds the writer directly"
    } else {
        delete_bd_objs $net
        create_bd_cell -type ip -vlnv xilinx.com:ip:axis_clock_converter:1.1 isp_cdc
        connect_bd_intf_net [get_bd_intf_pins $cross_from] [get_bd_intf_pins isp_cdc/S_AXIS]
        connect_bd_intf_net [get_bd_intf_pins isp_cdc/M_AXIS] $cross_to
        connect_bd_net $clk_isp [get_bd_pins isp_cdc/s_axis_aclk]
        connect_bd_net $rst_isp [get_bd_pins isp_cdc/s_axis_aresetn]
        connect_bd_net $clk_axi [get_bd_pins isp_cdc/m_axis_aclk]
        connect_bd_net $rst_axi [get_bd_pins isp_cdc/m_axis_aresetn]
        puts stdout "ISP CLOCK $::ISP_CLK_MHZ MHz: [join [lsort $isp_moved] {, }]; back to $::AXI_CLK_MHZ MHz after $cross_from"
        lappend isp_extra_cells [get_bd_cells isp_cdc]
    }
    # Off 2026-12-22 (isp_on_fb): lappend isp_extra_cells [get_bd_cells isp_hs_reset] [get_bd_cells isp_cdc]
    # video reset of the IAS1 CSI-2 receiver (DUAL section): synchronous to the ISP clock
    # Off 2026-12-22 (isp_on_fb): set isp_video_rst ISP/isp_hs_reset/peripheral_aresetn
    if {$isp_on_fb} {
        set isp_video_rst ISP/fb_reset/peripheral_aresetn
    } else {
        lappend isp_extra_cells [get_bd_cells isp_hs_reset]
        set isp_video_rst ISP/isp_hs_reset/peripheral_aresetn
    }
    regenerate_bd_layout
    save_bd_design
}

# Frame buffer writer clock (fb_split, FRMBUF_CLK_MHZ): the IAS1 frame buffer writer, fb_interconnect (crossbar,
# writer and HPC0 sides) and the PS port HPC0 move to the next free cpu_clk output and to a reset synchronised to it
# (fb_reset), together with the vpss_interconnect master port of the writer's AXI-Lite (the interconnect crosses
# the clocks). The IAS0 writer stays on the AXI clock (fb_interconnect S01 crosses it); the writer's own reset
# stays on its GPIO (xlslice_1). The stream into the writer crosses in isp_cdc when that feeds it (ISP clock ->
# writer clock), else in a clock converter of its own (fb_cdc, AXI clock -> writer clock).
#
# 2026-12-22: this is the second half; the clock (clk_fb: fb_clk or a cpu_clk output) and fb_reset are made in the
# first half, above the ISP clock block. With isp_on_fb and the last ISP core feeding the writer (fb_direct) the
# stream needs no crossing. PIPE_CLK fb: the RPi pipeline and IAS0 move to the writer clock too (below).
if {$fb_split} {
    set fb_moves [list v_frmbuf_wr_0/ap_clk $clk_fb cpu/saxihpc0_fpd_aclk $clk_fb \
        fb_interconnect/ACLK $clk_fb fb_interconnect/S00_ACLK $clk_fb fb_interconnect/M00_ACLK $clk_fb \
        fb_interconnect/ARESETN $rst_fb_ic fb_interconnect/S00_ARESETN $rst_fb_ic fb_interconnect/M00_ARESETN $rst_fb_ic]
    # AXI-Lite master port of vpss_interconnect that serves the writer
    foreach peer [get_bd_intf_pins -quiet -of_objects [get_bd_intf_nets -of_objects [get_bd_intf_pins v_frmbuf_wr_0/s_axi_CTRL]]] {
        if {[regexp {^/vpss_interconnect/(M\d\d)_AXI$} $peer -> m]} {
            lappend fb_moves vpss_interconnect/${m}_ACLK $clk_fb vpss_interconnect/${m}_ARESETN $rst_fb_ic
        }
    }
    # stream into the writer
    set fb_in /v_frmbuf_wr_0/s_axis_video
    set fb_net [get_bd_intf_nets -of_objects [get_bd_intf_pins $fb_in]]
    set fb_src [lsearch -inline -not -exact [get_bd_intf_pins -of_objects $fb_net] $fb_in]
    if {$fb_src eq "/isp_cdc/M_AXIS"} {
        lappend fb_moves isp_cdc/m_axis_aclk $clk_fb isp_cdc/m_axis_aresetn $rst_fb
    } elseif {$fb_direct} {
        # ISP clock = writer clock: $fb_src is the last ISP core, already on clk_fb
    } else {
        delete_bd_objs $fb_net
        create_bd_cell -type ip -vlnv xilinx.com:ip:axis_clock_converter:1.1 fb_cdc
        connect_bd_intf_net [get_bd_intf_pins $fb_src] [get_bd_intf_pins fb_cdc/S_AXIS]
        connect_bd_intf_net [get_bd_intf_pins fb_cdc/M_AXIS] [get_bd_intf_pins $fb_in]
        connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins fb_cdc/s_axis_aclk]
        connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins fb_cdc/s_axis_aresetn]
        connect_bd_net $clk_fb [get_bd_pins fb_cdc/m_axis_aclk]
        connect_bd_net $rst_fb [get_bd_pins fb_cdc/m_axis_aresetn]
        lappend isp_extra_cells [get_bd_cells fb_cdc]
    }
    set fb_moved {}
    foreach {p src} $fb_moves {
        set pin [get_bd_pins $p]
        set net [get_bd_nets -quiet -of_objects $pin]
        if {[llength $net]} { disconnect_bd_net $net $pin }
        connect_bd_net $src $pin
        if {[string match -nocase *clk* $p]} { lappend fb_moved $p }
    }
    # (2026-12-22, fb_direct: the text in brackets had two cases, isp_cdc or fb_cdc)
    puts stdout "FRAME BUFFER WRITER CLOCK $::FRMBUF_CLK_MHZ MHz ([string trimleft $clk_fb /]): [join [lsort $fb_moved] {, }]\
        ([expr {$fb_src eq "/isp_cdc/M_AXIS" ? "isp_cdc" : $fb_direct ? "no crossing after $fb_src" : "fb_cdc after $fb_src"}])"
    lappend isp_extra_cells [get_bd_cells fb_reset]

    # PIPE_CLK fb (2026-12-22): the other pipelines on the writer clock, each with its fb_interconnect slave port
    # (same clock as the crossbar: no AXI clock converter in that coupler).
    #   RPi (rpi_on_fb): the pipeline becomes one d9isp_top in the D9ISP_TOP section, which takes isp_clk from the
    #     receiver hierarchy's video_aclk and mem_clk from the writer's ap_clk: those two pins move here (the single
    #     cores in between go there; d9isp_top gets ISP_ASYNC / MEM_LITE_ASYNC 1 and fb_reset).
    #   IAS0 (ias0_on_fb): the receiver's video side (clock and reset), the scaler if there is one, the writer; the
    #     vpss_interconnect ports of the scaler and the writer go with them (the interconnect crosses the clocks;
    #     with IAS0_REG lpd the writer's port moves to vcu_lite_ic in the KV260_PLC block). The writer's reset stays
    #     on its GPIO. (SCALER0 own on the writer clock is not built yet: Kria-TRIPLE-CAM_plc5p_333b has SCALER0 none.)
    set pipe_moves {}
    set pipe_fbw {}
    if {$rpi_on_fb} {
        lappend pipe_moves mipi_csi2_rx_subsyst_2/video_aclk $clk_fb v_frmbuf_wr_rpi/ap_clk $clk_fb
        lappend pipe_fbw v_frmbuf_wr_rpi
    }
    if {$ias0_on_fb} {
        lappend pipe_moves mipi_csi2_rx_subsyst_1/video_aclk $clk_fb mipi_csi2_rx_subsyst_1/video_aresetn $rst_fb \
            v_frmbuf_wr_ias0/ap_clk $clk_fb
        lappend pipe_fbw v_frmbuf_wr_ias0
        set pipe_lite {v_frmbuf_wr_ias0/s_axi_CTRL}
        if {!$no_scaler0} {
            lappend pipe_moves v_proc_ss_ias0/aclk_axis $clk_fb v_proc_ss_ias0/aclk_ctrl $clk_fb
            lappend pipe_lite v_proc_ss_ias0/s_axi_ctrl
        }
        foreach ip $pipe_lite {
            foreach peer [get_bd_intf_pins -quiet -of_objects [get_bd_intf_nets -of_objects [get_bd_intf_pins $ip]]] {
                if {[regexp {^/vpss_interconnect/(M\d\d)_AXI$} $peer -> m]} {
                    lappend pipe_moves vpss_interconnect/${m}_ACLK $clk_fb vpss_interconnect/${m}_ARESETN $rst_fb_ic
                }
            }
        }
    }
    foreach w $pipe_fbw {
        foreach peer [get_bd_intf_pins -quiet -of_objects [get_bd_intf_nets -of_objects [get_bd_intf_pins $w/m_axi_mm_video]]] {
            if {[regexp {^/fb_interconnect/(S\d\d)_AXI$} $peer -> s]} {
                lappend pipe_moves fb_interconnect/${s}_ACLK $clk_fb fb_interconnect/${s}_ARESETN $rst_fb_ic
            }
        }
    }
    set pipe_moved {}
    foreach {p src} $pipe_moves {
        set pin [get_bd_pins $p]
        set net [get_bd_nets -quiet -of_objects $pin]
        if {[llength $net]} { disconnect_bd_net $net $pin }
        connect_bd_net $src $pin
        if {[string match -nocase *clk* $p]} { lappend pipe_moved $p }
    }
    if {[llength $pipe_moved]} {
        puts stdout "PIPE CLOCK fb ([string trimleft $clk_fb /]): [join [lsort $pipe_moved] {, }]"
    }
    regenerate_bd_layout
    save_bd_design
}

##### VCU (KV260_VCU) ###########################################################
#
# Taken from the zcu104_vcu design (its scripts/create_project.tcl and constraints), which met 333 MHz on the ZCU104's
# XCZU7EV: the VCU -> PS8 hard-block routes are long, so each master goes through two register slices (vcu_rs_*_v next
# to the VCU, vcu_rs_*_p next to the PS8; pblocks in constraints/kv260_vcu.xdc). The register port is HPM0_LPD on the
# VCU's AXI-Lite clock (100 MHz: its pulse-width limit is 125 MHz) with an AXI4 -> AXI4-Lite protocol converter, so
# no register access crosses a clock. Resets: vcu_rst (AXI clock: the register slices), vcu_lite_rst (100 MHz: the
# converter), vcu_core_rst (100 MHz, + EMIO GPIO 19: vcu_resetn).
if {$::KV260_VCU} {
    set_property -dict [list \
        CONFIG.PSU__USE__S_AXI_GP1 {1} CONFIG.PSU__SAXIGP1__DATA_WIDTH {32} \
        CONFIG.PSU__USE__S_AXI_GP2 {1} CONFIG.PSU__SAXIGP2__DATA_WIDTH {128} \
        CONFIG.PSU__USE__S_AXI_GP3 {1} CONFIG.PSU__SAXIGP3__DATA_WIDTH {128} \
        CONFIG.PSU__USE__S_AXI_GP4 {1} CONFIG.PSU__SAXIGP4__DATA_WIDTH {128} \
        CONFIG.PSU__USE__S_AXI_GP5 {1} CONFIG.PSU__SAXIGP5__DATA_WIDTH {128} \
        CONFIG.PSU__USE__M_AXI_GP2 {1} CONFIG.PSU__MAXIGP2__DATA_WIDTH {32}] [get_bd_cells cpu]
    # KV260_PLC: HPC1 at 128 bit, shared by the MCU with the compositor and rgba2nv12 (their 128-bit masters)
    # Off 2026-12-19 (user: MCU and rgba2nv12 to the LPD port): HPC1 128 bit for the compositor alone, S_AXI_LPD
    # (SAXIGP6) 128 bit for rgba2nv12 + the MCU (the 3:1 SmartConnect on HPC1 was 6.3k LUTs / 9.2k FFs at CLB 99.6%)
    #if {$::KV260_PLC} { set_property CONFIG.PSU__SAXIGP1__DATA_WIDTH {128} [get_bd_cells cpu] }
    if {$::KV260_PLC} {
        set_property -dict [list CONFIG.PSU__SAXIGP1__DATA_WIDTH {128} \
            CONFIG.PSU__USE__S_AXI_GP6 {1} CONFIG.PSU__SAXIGP6__DATA_WIDTH {128}] [get_bd_cells cpu]
    }

    # clocks: 333.333 (AXI), 33.333 (PLL reference), 100 (AXI-Lite); fb_clk has them from its 1000 MHz VCO
    if {[llength [get_bd_cells -quiet fb_clk]] && abs($::FRMBUF_CLK_MHZ - 333.333) < 0.01} {
        set vclk fb_clk
    } else {
        set vclk vcu_clk
        create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 vcu_clk
        set_property -dict [list CONFIG.USE_LOCKED {true} CONFIG.USE_RESET {false} CONFIG.NUM_OUT_CLKS {1} \
            CONFIG.CLKOUT1_USED {true} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {333.333}] [get_bd_cells vcu_clk]
        connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins vcu_clk/clk_in1]
    }
    set_property -dict [list CONFIG.NUM_OUT_CLKS {3} \
        CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {33.333} \
        CONFIG.CLKOUT3_USED {true} CONFIG.CLKOUT3_REQUESTED_OUT_FREQ {100.000}] [get_bd_cells $vclk]
    set v_axi  [get_bd_pins $vclk/clk_out1]
    set v_ref  [get_bd_pins $vclk/clk_out2]
    set v_lite [get_bd_pins $vclk/clk_out3]

    foreach {r c} [list vcu_rst $v_axi vcu_lite_rst $v_lite vcu_core_rst $v_lite] {
        create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 $r
        connect_bd_net $c [get_bd_pins $r/slowest_sync_clk]
        connect_bd_net [get_bd_pins cpu/pl_resetn0] [get_bd_pins $r/ext_reset_in]
        connect_bd_net [get_bd_pins $vclk/locked] [get_bd_pins $r/dcm_locked]
    }
    # EMIO GPIO 19, high = reset (Linux xlnx_vcu reset-gpios, active low on vcu_resetn); asynchronous to the PL, so
    # through vcu_core_rst's synchronizing aux input
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 vcu_gpio_19
    set_property -dict [list CONFIG.DIN_WIDTH {95} CONFIG.DIN_FROM {19} CONFIG.DIN_TO {19}] [get_bd_cells vcu_gpio_19]
    connect_bd_net [get_bd_pins cpu/emio_gpio_o] [get_bd_pins vcu_gpio_19/Din]
    set_property CONFIG.C_AUX_RESET_HIGH {1} [get_bd_cells vcu_core_rst]
    connect_bd_net [get_bd_pins vcu_gpio_19/Dout] [get_bd_pins vcu_core_rst/aux_reset_in]

    create_bd_cell -type ip -vlnv xilinx.com:ip:vcu:1.2 vcu
    set_property -dict [list CONFIG.ENABLE_ENCODER {TRUE} CONFIG.ENABLE_DECODER {TRUE} CONFIG.ENC_BUFFER_EN {FALSE}] \
        [get_bd_cells vcu]
    connect_bd_net $v_ref [get_bd_pins vcu/pll_ref_clk]
    connect_bd_net [get_bd_pins vcu_core_rst/peripheral_aresetn] [get_bd_pins vcu/vcu_resetn]
    foreach p {m_axi_enc_aclk m_axi_dec_aclk m_axi_mcu_aclk} { connect_bd_net $v_axi [get_bd_pins vcu/$p] }
    foreach {vp pp pc} {M_AXI_ENC0 S_AXI_HP0_FPD saxihp0_fpd_aclk  M_AXI_ENC1 S_AXI_HP1_FPD saxihp1_fpd_aclk
                        M_AXI_DEC0 S_AXI_HP2_FPD saxihp2_fpd_aclk  M_AXI_DEC1 S_AXI_HP3_FPD saxihp3_fpd_aclk
                        M_AXI_MCU  S_AXI_HPC1_FPD saxihpc1_fpd_aclk} {
        set rs vcu_rs_[string tolower [string range $vp 6 end]]
        foreach s {_v _p} {
            create_bd_cell -type ip -vlnv xilinx.com:ip:axi_register_slice:2.1 $rs$s
            set_property -dict [list CONFIG.REG_AW {1} CONFIG.REG_AR {1} CONFIG.REG_W {1} CONFIG.REG_R {1} \
                CONFIG.REG_B {1}] [get_bd_cells $rs$s]
            connect_bd_net $v_axi [get_bd_pins $rs$s/aclk]
            connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins $rs$s/aresetn]
        }
        connect_bd_intf_net [get_bd_intf_pins vcu/$vp] [get_bd_intf_pins ${rs}_v/S_AXI]
        connect_bd_intf_net [get_bd_intf_pins ${rs}_v/M_AXI] [get_bd_intf_pins ${rs}_p/S_AXI]
        # (KV260_PLC: the MCU reaches HPC1 through the SmartConnect vcu_hpc1_ic, connected in the KV260_PLC block)
        # (2026-12-19: KV260_PLC: the MCU reaches S_AXI_LPD through the SmartConnect vcu_lpd_ic, KV260_PLC block;
        # HPC1 then carries the compositor, its clock stays connected here)
        # (later 2026-12-19: the MCU reaches HPC0 through fb_interconnect instead, KV260_PLC block; no SmartConnect)
        if {!($::KV260_PLC && $vp eq "M_AXI_MCU")} {
            connect_bd_intf_net [get_bd_intf_pins ${rs}_p/M_AXI] [get_bd_intf_pins cpu/$pp]
        }
        connect_bd_net $v_axi [get_bd_pins cpu/$pc]
    }

    if {!$::KV260_PLC} {
    # registers: HPM0_LPD (100 MHz) -> AXI4-Lite -> the VCU's AXI-Lite port
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_protocol_converter:2.1 vcu_lite_pc
    set_property -dict [list CONFIG.SI_PROTOCOL {AXI4} CONFIG.MI_PROTOCOL {AXI4LITE} CONFIG.DATA_WIDTH {32} \
        CONFIG.TRANSLATION_MODE {2}] [get_bd_cells vcu_lite_pc]
    connect_bd_net $v_lite [get_bd_pins vcu_lite_pc/aclk]
    connect_bd_net [get_bd_pins vcu_lite_rst/interconnect_aresetn] [get_bd_pins vcu_lite_pc/aresetn]
    connect_bd_net $v_lite [get_bd_pins cpu/maxihpm0_lpd_aclk]
    connect_bd_net $v_lite [get_bd_pins vcu/s_axi_lite_aclk]
    connect_bd_intf_net [get_bd_intf_pins cpu/M_AXI_HPM0_LPD] [get_bd_intf_pins vcu_lite_pc/S_AXI]
    connect_bd_intf_net [get_bd_intf_pins vcu_lite_pc/M_AXI] [get_bd_intf_pins vcu/S_AXI_LITE]
    } else {
    # registers with KV260_PLC, the zcu104_vcu register bus: HPM0_LPD (333.333 MHz) -> register slice vcu_rs_lpd (next
    # to the PS8) -> SmartConnect vcu_lite_ic (AXI4 -> AXI4-Lite, one clock) -> M00 asynchronous AXI clock converter
    # vcu_cc -> the VCU's AXI-Lite port (100 MHz), M01 rgba2nv12, M02 compositor (KV260_PLC block below). The converter
    # is the only register-bus crossing; its 100 MHz side has its own reset (vcu_lite_rst), so a VCU reset pulse
    # (vcu_core_rst, EMIO 19) cannot reset it in the middle of an access.
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_register_slice:2.1 vcu_rs_lpd_p
    set_property -dict [list CONFIG.REG_AW {1} CONFIG.REG_AR {1} CONFIG.REG_W {1} CONFIG.REG_R {1} CONFIG.REG_B {1}] \
        [get_bd_cells vcu_rs_lpd_p]
    connect_bd_net $v_axi [get_bd_pins vcu_rs_lpd_p/aclk]
    connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins vcu_rs_lpd_p/aresetn]
    create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 vcu_lite_ic
    set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {3} CONFIG.NUM_CLKS {1}] [get_bd_cells vcu_lite_ic]
    connect_bd_net $v_axi [get_bd_pins vcu_lite_ic/aclk]
    connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins vcu_lite_ic/aresetn]
    connect_bd_net $v_axi [get_bd_pins cpu/maxihpm0_lpd_aclk]
    connect_bd_intf_net [get_bd_intf_pins cpu/M_AXI_HPM0_LPD] [get_bd_intf_pins vcu_rs_lpd_p/S_AXI]
    connect_bd_intf_net [get_bd_intf_pins vcu_rs_lpd_p/M_AXI] [get_bd_intf_pins vcu_lite_ic/S00_AXI]
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 vcu_cc
    set_property -dict [list CONFIG.PROTOCOL {AXI4LITE} CONFIG.ACLK_ASYNC {1} CONFIG.DATA_WIDTH {32}] \
        [get_bd_cells vcu_cc]
    connect_bd_net $v_axi [get_bd_pins vcu_cc/s_axi_aclk]
    connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins vcu_cc/s_axi_aresetn]
    connect_bd_net $v_lite [get_bd_pins vcu_cc/m_axi_aclk]
    connect_bd_net [get_bd_pins vcu_lite_rst/interconnect_aresetn] [get_bd_pins vcu_cc/m_axi_aresetn]
    connect_bd_intf_net [get_bd_intf_pins vcu_lite_ic/M00_AXI] [get_bd_intf_pins vcu_cc/S_AXI]
    connect_bd_intf_net [get_bd_intf_pins vcu_cc/M_AXI] [get_bd_intf_pins vcu/S_AXI_LITE]
    connect_bd_net $v_lite [get_bd_pins vcu/s_axi_lite_aclk]
    }

    connect_irq2ps vcu vcu_host_interrupt 0
    puts stdout "VCU: AXI [string trimleft $v_axi /], reference [string trimleft $v_ref /], AXI-Lite\
        [string trimleft $v_lite /]; reset EMIO 19"
    regenerate_bd_layout
    save_bd_design
}

##### DISPLAY COMPOSITOR + RGBA2NV12 (KV260_PLC) ###############################
#
# As in the zcu104_vcu design (scripts/create_project.tcl "engines", constraints/zcu104_vcu.xdc): both engines on the
# VCU AXI clock (333.333 MHz) and its reset, 128-bit AXI4 masters -> 3:1 SmartConnect vcu_hpc1_ic (with the VCU MCU) ->
# HPC1 (non-coherent) [2026-12-19: compositor -> HPC1 alone, rgba2nv12 -> S_AXI_LPD alone, MCU -> fb_interconnect -> HPC0]; registers on vcu_lite_ic M01 / M02 (VCU block above). Compositor pixel side on the PS
# dp_video_ref_clk (Linux sets it from the display mode) -> DisplayPort live video input (PSU__USE__VIDEO).
# Interrupts: on the pl_ps_irq inputs of the two gamma LUTs (unused by Linux, see KV260_PLC at the top); the gamma
# interrupt outputs stay unconnected (d9isp_top_replace then finds no sink for gamma_irq and leaves it open).
proc plc_take_irq {src} {
    # the concat_irq2ps input <src> drives: disconnect it from <src>, return it
    set p [get_bd_pins $src]
    set n [get_bd_nets -quiet -of_objects $p]
    if {![llength $n]} { error "KV260_PLC: $src drives no interrupt input" }
    set sink {}
    foreach q [get_bd_pins -of_objects $n] {
        if {[string match concat_irq2ps* [get_property NAME [get_bd_cells -of_objects $q]]]} { lappend sink $q }
    }
    if {[llength $sink] != 1} { error "KV260_PLC: $src: no single concat_irq2ps input ($sink)" }
    disconnect_bd_net $n $sink
    return $sink
}
if {$::KV260_PLC} {
    set_property CONFIG.PSU__USE__VIDEO {1} [get_bd_cells cpu]

    create_bd_cell -type module -reference rgba2nv12 rgba2nv12
    create_bd_cell -type module -reference pl_compositor plc
    set_property CONFIG.NL $::KV260_PLC [get_bd_cells plc]
    # YUV layers (2026-12-19): the module reference takes NYUV's default from NL's (4), not from CONFIG.NL: all
    # layers explicitly (the converter is shared, a layer costs only its plane 1 address)
    set_property CONFIG.NYUV $::KV260_PLC [get_bd_cells plc]
    # Off 2026-12-19 (user: MCU and rgba2nv12 to the LPD port): 3:1 SmartConnect on HPC1
    #create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 vcu_hpc1_ic
    #set_property -dict [list CONFIG.NUM_SI {3} CONFIG.NUM_MI {1} CONFIG.NUM_CLKS {1}] [get_bd_cells vcu_hpc1_ic]
    #foreach c {rgba2nv12/aclk plc/aclk vcu_hpc1_ic/aclk} { connect_bd_net $v_axi [get_bd_pins $c] }
    #connect_bd_net [get_bd_pins vcu_rst/peripheral_aresetn] [get_bd_pins rgba2nv12/aresetn]
    #connect_bd_net [get_bd_pins vcu_rst/peripheral_aresetn] [get_bd_pins plc/aresetn]
    #connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins vcu_hpc1_ic/aresetn]
    #connect_bd_intf_net [get_bd_intf_pins plc/m_axi] [get_bd_intf_pins vcu_hpc1_ic/S00_AXI]
    #connect_bd_intf_net [get_bd_intf_pins rgba2nv12/m_axi] [get_bd_intf_pins vcu_hpc1_ic/S01_AXI]
    #connect_bd_intf_net [get_bd_intf_pins vcu_rs_mcu_p/M_AXI] [get_bd_intf_pins vcu_hpc1_ic/S02_AXI]
    #connect_bd_intf_net [get_bd_intf_pins vcu_hpc1_ic/M00_AXI] [get_bd_intf_pins cpu/S_AXI_HPC1_FPD]
    # 2026-12-19: compositor -> register slice vcu_rs_plc_p (next to the PS8: kv260_vcu.xdc pb_ps_side takes
    # *_i/vcu_rs_*_p) -> HPC1 alone; rgba2nv12 + the MCU (vcu_rs_mcu_p) -> 2:1 SmartConnect vcu_lpd_ic -> S_AXI_LPD
    foreach c {rgba2nv12/aclk plc/aclk} { connect_bd_net $v_axi [get_bd_pins $c] }
    connect_bd_net [get_bd_pins vcu_rst/peripheral_aresetn] [get_bd_pins rgba2nv12/aresetn]
    connect_bd_net [get_bd_pins vcu_rst/peripheral_aresetn] [get_bd_pins plc/aresetn]
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_register_slice:2.1 vcu_rs_plc_p
    set_property -dict [list CONFIG.REG_AW {1} CONFIG.REG_AR {1} CONFIG.REG_W {1} CONFIG.REG_R {1} CONFIG.REG_B {1}] \
        [get_bd_cells vcu_rs_plc_p]
    connect_bd_net $v_axi [get_bd_pins vcu_rs_plc_p/aclk]
    connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins vcu_rs_plc_p/aresetn]
    connect_bd_intf_net [get_bd_intf_pins plc/m_axi] [get_bd_intf_pins vcu_rs_plc_p/S_AXI]
    connect_bd_intf_net [get_bd_intf_pins vcu_rs_plc_p/M_AXI] [get_bd_intf_pins cpu/S_AXI_HPC1_FPD]
    # Off 2026-12-19 (user: drop the SmartConnect, 5.6k LUTs / 7.2k FFs in the routed plc5): 2:1 vcu_lpd_ic on S_AXI_LPD
    #create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 vcu_lpd_ic
    #set_property -dict [list CONFIG.NUM_SI {2} CONFIG.NUM_MI {1} CONFIG.NUM_CLKS {1}] [get_bd_cells vcu_lpd_ic]
    #connect_bd_net $v_axi [get_bd_pins vcu_lpd_ic/aclk]
    #connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins vcu_lpd_ic/aresetn]
    #connect_bd_intf_net [get_bd_intf_pins rgba2nv12/m_axi] [get_bd_intf_pins vcu_lpd_ic/S00_AXI]
    #connect_bd_intf_net [get_bd_intf_pins vcu_rs_mcu_p/M_AXI] [get_bd_intf_pins vcu_lpd_ic/S01_AXI]
    #connect_bd_intf_net [get_bd_intf_pins vcu_lpd_ic/M00_AXI] [get_bd_intf_pins cpu/S_AXI_LPD]
    # 2026-12-19: rgba2nv12 -> register slice vcu_rs_r2n_p (next to the PS8, pb_ps_side) -> S_AXI_LPD alone; the VCU MCU
    # (vcu_rs_mcu_p, 32 bit, firmware and code fetches only) -> one more slave port of fb_interconnect (the camera
    # writers' AXI Interconnect, HPC0 128 bit; it upsizes 32 -> 128). Same clock when the VCU AXI clock is fb_clk
    # (FRMBUF_CLK_MHZ 333.333); otherwise fb_interconnect adds the clock converter itself.
    create_bd_cell -type ip -vlnv xilinx.com:ip:axi_register_slice:2.1 vcu_rs_r2n_p
    set_property -dict [list CONFIG.REG_AW {1} CONFIG.REG_AR {1} CONFIG.REG_W {1} CONFIG.REG_R {1} CONFIG.REG_B {1}] \
        [get_bd_cells vcu_rs_r2n_p]
    connect_bd_net $v_axi [get_bd_pins vcu_rs_r2n_p/aclk]
    connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins vcu_rs_r2n_p/aresetn]
    connect_bd_intf_net [get_bd_intf_pins rgba2nv12/m_axi] [get_bd_intf_pins vcu_rs_r2n_p/S_AXI]
    connect_bd_intf_net [get_bd_intf_pins vcu_rs_r2n_p/M_AXI] [get_bd_intf_pins cpu/S_AXI_LPD]
    connect_bd_net $v_axi [get_bd_pins cpu/saxi_lpd_aclk]
    set fb_si [get_property CONFIG.NUM_SI [get_bd_cells fb_interconnect]]
    set fb_s [format S%02d $fb_si]
    set_property CONFIG.NUM_SI [expr {$fb_si + 1}] [get_bd_cells fb_interconnect]
    connect_bd_intf_net [get_bd_intf_pins vcu_rs_mcu_p/M_AXI] -boundary_type upper \
        [get_bd_intf_pins fb_interconnect/${fb_s}_AXI]
    connect_bd_net $v_axi [get_bd_pins fb_interconnect/${fb_s}_ACLK]
    connect_bd_net [get_bd_pins vcu_rst/interconnect_aresetn] [get_bd_pins fb_interconnect/${fb_s}_ARESETN]
    puts stdout "PLC: VCU MCU -> fb_interconnect/${fb_s}_AXI (HPC0)"
    # 2026-12-20: register slice on fb_interconnect M00 (Outer = at the HPC0 port). Without it the PS8's WREADY
    # (SAXIGP0, large clock-to-out) fanned out through the crossbar to hundreds of upsizer / data FIFO enables in the
    # couplers: the worst fb_clk paths of Kria-TRIPLE-CAM_plc5l (0.000 after phys_opt, -0.25 in another run).
    # constraints/kv260_vcu.xdc keeps fb_interconnect next to the PS8 (pb_ps_side).
    set_property CONFIG.M00_HAS_REGSLICE {1} [get_bd_cells fb_interconnect]
    connect_bd_intf_net [get_bd_intf_pins vcu_lite_ic/M01_AXI] [get_bd_intf_pins rgba2nv12/s_axi]
    connect_bd_intf_net [get_bd_intf_pins vcu_lite_ic/M02_AXI] [get_bd_intf_pins plc/s_axi]
    # 2026-12-22 (IAS0_REG lpd): the IAS0 writer's register port on vcu_lite_ic M03. The writer runs on this bus's
    # clock (PIPE_CLK fb), so nothing crosses. Its vpss_interconnect port is left open: the D9ISP_TOP section frees it
    # (d9_compact_ic) and removes the interconnect when it was the last one.
    if {$ias0_lpd} {
        delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins v_frmbuf_wr_ias0/s_axi_CTRL]]
        set_property CONFIG.NUM_MI {4} [get_bd_cells vcu_lite_ic]
        connect_bd_intf_net [get_bd_intf_pins vcu_lite_ic/M03_AXI] [get_bd_intf_pins v_frmbuf_wr_ias0/s_axi_CTRL]
        puts stdout "PLC: IAS0 writer registers -> vcu_lite_ic/M03_AXI (HPM0_LPD, 0x80120000)"
    }

    # compositor pixel side: PS video reference clock in, DisplayPort live video out (the DPSUB only transmits)
    connect_bd_net [get_bd_pins cpu/dp_video_ref_clk] [get_bd_pins plc/pclk]
    connect_bd_net [get_bd_pins cpu/dp_video_ref_clk] [get_bd_pins cpu/dp_video_in_clk]
    connect_bd_net [get_bd_pins plc/vid_pixel] [get_bd_pins cpu/dp_live_video_in_pixel1]
    connect_bd_net [get_bd_pins plc/vid_hsync] [get_bd_pins cpu/dp_live_video_in_hsync]
    connect_bd_net [get_bd_pins plc/vid_vsync] [get_bd_pins cpu/dp_live_video_in_vsync]
    connect_bd_net [get_bd_pins plc/vid_de]    [get_bd_pins cpu/dp_live_video_in_de]

    foreach {src eng} {v_gamma_lut_0/interrupt plc/irq  v_gamma_lut_rpi/interrupt rgba2nv12/irq} {
        set sink [plc_take_irq $src]
        connect_bd_net [get_bd_pins $eng] $sink
        set ci [get_bd_cells -of_objects $sink]
        set bit [string range [get_property NAME $sink] 2 end]
        set spi [expr {([string index [get_property NAME $ci] end] eq "0" ? 89 : 104) + $bit}]
        puts stdout "PLC IRQ: $eng -> pl_ps_irq[string index [get_property NAME $ci] end]\[$bit\] (GIC SPI $spi), was $src"
    }
    #puts stdout "PLC: compositor $::KV260_PLC planes 0x80110000, rgba2nv12 0x80100000, both on [string trimleft $v_axi /], HPC1 128-bit"
    #puts stdout "PLC: compositor $::KV260_PLC planes 0x80110000 -> HPC1, rgba2nv12 0x80100000 + VCU MCU -> S_AXI_LPD, all on [string trimleft $v_axi /], 128-bit"
    puts stdout "PLC: compositor $::KV260_PLC planes 0x80110000 -> HPC1, rgba2nv12 0x80100000 -> S_AXI_LPD, VCU MCU -> HPC0, all on [string trimleft $v_axi /], 128-bit"
    regenerate_bd_layout
    save_bd_design
}

if {[llength [get_bd_cells -quiet isp_awb_0]]} {
    lappend isp_extra_cells [get_bd_cells isp_awb_0] [get_bd_cells isp_ae_0]
}
foreach c {isp_dpc_0 isp_lsc_0 isp_bnr_0 isp_sharp_0 isp_lite} {
    if {[llength [get_bd_cells -quiet $c]]} { lappend isp_extra_cells [get_bd_cells $c] }
}

group_bd_cells RESET_SLICE [get_bd_cells xlslice_0] [get_bd_cells xlslice_1] [get_bd_cells xlslice_2] [get_bd_cells xlslice_3] [get_bd_cells xlslice_4] [get_bd_cells xlslice_5]
group_bd_cells ISP [get_bd_cells fb_interconnect]  [get_bd_cells isp_reset] [get_bd_cells v_proc_ss_1] [get_bd_cells mipi_csi2_rx_subsyst_0] [get_bd_cells RESET_SLICE] [get_bd_cells axis_subset_conv0] [get_bd_cells v_frmbuf_wr_0] [get_bd_cells v_demosaic_0] [get_bd_cells concat_irq2ps0] [get_bd_cells v_gamma_lut_0] [get_bd_cells $csc_cell] [get_bd_cells vpss_interconnect] {*}$isp_extra_cells
if {[llength $isp0_cells]} {
    group_bd_cells ISP0 {*}$isp0_cells
}
if {[llength $rpi_cells]} {
    group_bd_cells ISP2 {*}$rpi_cells
}

regenerate_bd_layout
save_bd_design

if {$::CAMERA == "RPI-IMX219"} {

    create_bd_cell -type module -reference RPI_CAM_CTRL RPI_CAM_CTRL
    connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins RPI_CAM_CTRL/ACLOCK]
    connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins RPI_CAM_CTRL/RESETN]
    make_bd_pins_external  [get_bd_pins RPI_CAM_CTRL/IAS0_EN]
    make_bd_pins_external  [get_bd_pins RPI_CAM_CTRL/IAS1_EN]
    make_bd_pins_external  [get_bd_pins RPI_CAM_CTRL/RPI_PWR_EN]
    make_bd_pins_external  [get_bd_pins RPI_CAM_CTRL/RPI_LED_EN]
    set_property name IAS0_EN [get_bd_ports IAS0_EN_0]
    set_property name IAS1_EN [get_bd_ports IAS1_EN_0]
    set_property name RPI_PWR_EN [get_bd_ports RPI_PWR_EN_0]
    set_property name RPI_LED_EN [get_bd_ports RPI_LED_EN_0]
    
    set_property -dict [list CONFIG.CLK_LANE_IO_LOC {D7} CONFIG.CMN_NUM_LANES {2} \
      CONFIG.CMN_PXL_FORMAT {RAW8} CONFIG.CSI_BUF_DEPTH {8192} \
      CONFIG.C_CSI_EN_CRC {false} CONFIG.C_EN_CSI_V2_0 {true} \
      CONFIG.DATA_LANE0_IO_LOC {E5} CONFIG.DATA_LANE1_IO_LOC {G6} \
      CONFIG.DPHYRX_BOARD_INTERFACE {som240_1_connector_mipi_csi_raspi} CONFIG.DPY_LINE_RATE {912} \
      CONFIG.HP_IO_BANK_SELECTION {66} CONFIG.SupportLevel {1}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
   
    set_property -dict [list CONFIG.S_TDEST_WIDTH.VALUE_SRC USER CONFIG.M_HAS_TLAST.VALUE_SRC \
        USER CONFIG.S_HAS_TLAST.VALUE_SRC USER CONFIG.S_TUSER_WIDTH.VALUE_SRC \
        USER CONFIG.M_TUSER_WIDTH.VALUE_SRC USER CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC \
     USER CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
    
    set_property -dict [list CONFIG.M_HAS_TLAST {1} CONFIG.M_TDEST_WIDTH {10} CONFIG.M_TUSER_WIDTH {1} CONFIG.S_HAS_TLAST {1} \
        CONFIG.S_TDEST_WIDTH {10} CONFIG.S_TUSER_WIDTH {1} CONFIG.TDEST_REMAP {tdest[9:0]}] [get_bd_cells ISP/axis_subset_conv0]
    
    set_property -dict [list CONFIG.MAX_DATA_WIDTH {8} CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_demosaic_0]
    set_property -dict [list CONFIG.MAX_DATA_WIDTH {8} CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_gamma_lut_0]
    set_property -dict [list CONFIG.C_MAX_DATA_WIDTH {8} CONFIG.C_SAMPLES_PER_CLK {1} CONFIG.C_MAX_COLS {3840} CONFIG.C_MAX_ROWS {2160}] [get_bd_cells ISP/v_proc_ss_0]
    set_property -dict [list CONFIG.C_MAX_DATA_WIDTH {8} CONFIG.C_SAMPLES_PER_CLK {1} CONFIG.C_MAX_COLS {3840} CONFIG.C_MAX_ROWS {2160}] [get_bd_cells ISP/v_proc_ss_1]
    set_property -dict [list CONFIG.AXIMM_ADDR_WIDTH {64} CONFIG.SAMPLES_PER_CLOCK {1}  CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_frmbuf_wr_0]
} 

if {$::IAS_PIPE} {

    if {!$own_csi && $::RAW_RPI} {     # RPi IMX519, see the own CSI-2 RX call
        set_property -dict [list CONFIG.CLK_LANE_IO_LOC {D7} CONFIG.CMN_NUM_LANES {2} CONFIG.CMN_PXL_FORMAT {RAW10} \
            CONFIG.DATA_LANE0_IO_LOC {E5} CONFIG.DATA_LANE1_IO_LOC {G6} \
            CONFIG.DPHYRX_BOARD_INTERFACE {som240_1_connector_mipi_csi_raspi} CONFIG.DPY_LINE_RATE {816} \
            CONFIG.HP_IO_BANK_SELECTION {66} CONFIG.SupportLevel {1}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        set_property CONFIG.C_CSI_EN_CRC {false} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        set_property CONFIG.C_CSI_EN_ACTIVELANES {false} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    } elseif {!$own_csi} {             # (own CSI-2 RX: configured in create_csi2rx_hier)
        set_property -dict [list CONFIG.CLK_LANE_IO_LOC {C1} CONFIG.CMN_NUM_LANES {4} CONFIG.CMN_PXL_FORMAT {RAW10} \
            CONFIG.DATA_LANE0_IO_LOC {A2} CONFIG.DATA_LANE1_IO_LOC {B3} CONFIG.DATA_LANE2_IO_LOC {B4} CONFIG.DATA_LANE3_IO_LOC {D4} \
            CONFIG.DPHYRX_BOARD_INTERFACE {som240_1_connector_mipi_csi_ias} CONFIG.DPY_LINE_RATE {1104} CONFIG.HP_IO_BANK_SELECTION {66} \
            CONFIG.SupportLevel {1}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]

        set_property CONFIG.C_CSI_EN_CRC {false} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        set_property CONFIG.C_CSI_EN_ACTIVELANES {false} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    }
    
    set_property -dict [list CONFIG.S_TDATA_NUM_BYTES.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
    set_property -dict [list CONFIG.S_TDEST_WIDTH.VALUE_SRC USER CONFIG.M_HAS_TLAST.VALUE_SRC \
        USER CONFIG.S_HAS_TLAST.VALUE_SRC USER CONFIG.S_TUSER_WIDTH.VALUE_SRC \
        USER CONFIG.M_TUSER_WIDTH.VALUE_SRC USER CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC \
     USER CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
        
    set_property -dict [list CONFIG.M_HAS_TLAST {1} CONFIG.M_TDEST_WIDTH {10} CONFIG.M_TUSER_WIDTH {1} CONFIG.S_HAS_TLAST {1} \
        CONFIG.S_TDEST_WIDTH {10} CONFIG.S_TUSER_WIDTH {1} CONFIG.TDEST_REMAP {tdest[9:0]}] [get_bd_cells ISP/axis_subset_conv0]

    if {!$own_dmsc} {                  # (d9isp_demosaic: configured where it is created)
        set_property -dict [list CONFIG.MAX_DATA_WIDTH {8} CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_demosaic_0]
    }
    if {!$own_gamma} {                 # (d9isp_gamma: likewise)
        set_property -dict [list CONFIG.MAX_DATA_WIDTH {8} CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_gamma_lut_0]
    }
    if {!$own_scaler} {                # (d9isp_scaler: configured where it is created)
        set_property -dict [list CONFIG.C_MAX_DATA_WIDTH {8} CONFIG.C_SAMPLES_PER_CLK {1} CONFIG.C_MAX_COLS {3840} CONFIG.C_MAX_ROWS {2160}] [get_bd_cells ISP/v_proc_ss_1]
        set_property CONFIG.C_COLORSPACE_SUPPORT {2} [get_bd_cells ISP/v_proc_ss_1]
    }
    if {!$own_frmbuf} {                # (d9isp_frmbuf_wr: configured where it is created)
        set_property -dict [list CONFIG.AXIMM_ADDR_WIDTH {64} CONFIG.SAMPLES_PER_CLOCK {1}  CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_frmbuf_wr_0]
    }

    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 ISP/xlslice_0
    set_property -dict [list CONFIG.DIN_FROM {6} CONFIG.DIN_TO {6} CONFIG.DIN_WIDTH {95}] [get_bd_cells ISP/xlslice_0]
    connect_bd_net [get_bd_pins ISP/Din] [get_bd_pins ISP/xlslice_0/Din]
    make_bd_pins_external  [get_bd_pins ISP/xlslice_0/Dout]
    # EMIO 6: AR1335 reset (IAS1_RST), or the RPi camera power enable (RPI_PWR_EN, active high; DT regulator)
    set_property name [expr {$::RAW_RPI ? "RPI_PWR_EN" : "IAS1_RST"}] [get_bd_ports Dout_0]

    # ISP_10BIT: v_demosaic and v_gamma_lut work on the full RAW10 data, d9isp_ccm runs at 10 bits before the gamma
    # LUT. The cut to 8 bits (ISP_8BIT_AT):
    #   writer: scaler (v_proc_ss_1) and frame buffer writer 10-bit; the writer keeps the upper 8 bits for 8-bit
    #     memory formats and also writes 10-bit RGB (HAS_RGBX10). The Linux media bus formats stay RBG888_1X24
    #     for 8-bit capture (the drivers program no bit depth); for 10-bit capture the scaler's source pad is
    #     set to RBG101010_1X30 and the video node to XBGR30 (DT: "xbgr2101010" in xlnx,vid-formats).
    #   gamma: axis_subset_conv1 after v_gamma_lut keeps the upper 8 bits of each colour (GAMMA own: d9isp_gamma
    #     with OUT_BPC 8), scaler and writer 8-bit.
    # Linux needs xlnx,video-width = <10> on the gamma_lut ports either way.
    if {$::ISP_10BIT} {
        if {!$own_dmsc} {
            set_property CONFIG.MAX_DATA_WIDTH {10} [get_bd_cells ISP/v_demosaic_0]
        }
        if {!$own_gamma} {
            set_property CONFIG.MAX_DATA_WIDTH {10} [get_bd_cells ISP/v_gamma_lut_0]
        }
    }
    if {$cut_late} {
        if {!$own_scaler} { set_property CONFIG.C_MAX_DATA_WIDTH {10} [get_bd_cells ISP/v_proc_ss_1] }
        if {!$own_frmbuf} { set_property -dict [list CONFIG.MAX_DATA_WIDTH {10} CONFIG.HAS_RGBX10 {1}] [get_bd_cells ISP/v_frmbuf_wr_0] }
        puts "ISP_8BIT_AT writer: gamma LUT, scaler and frame buffer writer 10-bit"
    }
    if {$::ISP_10BIT && !$own_gamma && !$cut_late} {
        create_bd_cell -type ip -vlnv xilinx.com:ip:axis_subset_converter:1.1 ISP/axis_subset_conv1
        delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins ISP/v_gamma_lut_0/m_axis_video]]
        connect_bd_intf_net [get_bd_intf_pins ISP/v_gamma_lut_0/m_axis_video] [get_bd_intf_pins ISP/axis_subset_conv1/S_AXIS]
        connect_bd_intf_net [get_bd_intf_pins ISP/axis_subset_conv1/M_AXIS] [get_bd_intf_pins ISP/v_proc_ss_1/s_axis]
        connect_bd_net [get_bd_pins ISP/v_gamma_lut_0/ap_clk] [get_bd_pins ISP/axis_subset_conv1/aclk]
        connect_bd_net [get_bd_pins ISP/v_gamma_lut_0/ap_rst_n] [get_bd_pins ISP/axis_subset_conv1/aresetn]
        set_property -dict [list CONFIG.S_TDATA_NUM_BYTES.VALUE_SRC USER CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC USER] \
            [get_bd_cells ISP/axis_subset_conv1]
    }

    # Pixels per clock (ISP_PPC) and sizes of the IAS1 pipeline. The demosaic and the gamma LUT take sensor lines
    # (ISP_MAX_COLS, 16 MP: 4656 pixels); scaler and frame buffer writer up to 8192 x 4320 (FullHD: 3840 x 2160).
    set ppc $::ISP_PPC
    set sz_cols [expr {$::MODE == "4K-UHD" ? 8192 : 3840}]
    set sz_rows [expr {$::MODE == "4K-UHD" ? 4320 : 2160}]
    if {$::ISP_10BIT} {
        # RAW10, pixel k in [10k+9:10k], passed unchanged to v_demosaic (DEMOSAIC amd)
        set_property -dict [list CONFIG.S_TDATA_NUM_BYTES [expr {(10 * $ppc + 7) / 8}] \
            CONFIG.M_TDATA_NUM_BYTES [expr {(10 * $ppc + 7) / 8}] CONFIG.TDATA_REMAP [remap_10 $ppc]] \
            [get_bd_cells ISP/axis_subset_conv0]
        # RGB 3 x 10 bits per pixel -> the upper 8 bits of each component (ISP_8BIT_AT gamma, AMD gamma LUT)
        if {[llength [get_bd_cells -quiet ISP/axis_subset_conv1]]} {
            set_property -dict [list CONFIG.S_TDATA_NUM_BYTES [expr {(30 * $ppc + 7) / 8}] \
                CONFIG.M_TDATA_NUM_BYTES [expr {3 * $ppc}] CONFIG.TDATA_REMAP [remap_10to8 [expr {3 * $ppc}]]] \
                [get_bd_cells ISP/axis_subset_conv1]
        }
    } else {
        set_property -dict [list CONFIG.S_TDATA_NUM_BYTES [expr {(10 * $ppc + 7) / 8}] CONFIG.M_TDATA_NUM_BYTES $ppc \
            CONFIG.TDATA_REMAP [remap_10to8 $ppc]] [get_bd_cells ISP/axis_subset_conv0]
    }
    set_property -dict [list CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
    set_property -dict [list CONFIG.M_TDEST_WIDTH {1}] [get_bd_cells ISP/axis_subset_conv0]

    if {!$own_csi} {
        set_property CONFIG.CMN_NUM_PIXELS $ppc [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        # 4096 holds a 13MP RAW10 line several times over; 8192 (cascade of 8 BRAMs in the
        # CSI-2 RX 6.0 line buffer) misses 300 MHz on the -2LV part (WNS -0.33 ns in 2025.2)
        set_property -dict [list CONFIG.C_CSI_FILTER_USERDATATYPE [expr {$::MODE == "4K-UHD" ? "true" : "false"}] \
            CONFIG.CSI_BUF_DEPTH [expr {$::MODE == "4K-UHD" ? 4096 : 2048}]] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    }
    if {!$own_dmsc} {
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK $ppc CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.MAX_ROWS $sz_rows] \
            [get_bd_cells ISP/v_demosaic_0]
    }
    if {!$own_gamma} {
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK $ppc CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.MAX_ROWS $sz_rows] \
            [get_bd_cells ISP/v_gamma_lut_0]
    } else {
        puts "GAMMA own: d9isp_gamma (PPC [get_property CONFIG.PPC [get_bd_cells ISP/v_gamma_lut_0]],\
            IN_BPC [get_property CONFIG.IN_BPC [get_bd_cells ISP/v_gamma_lut_0]],\
            OUT_BPC [get_property CONFIG.OUT_BPC [get_bd_cells ISP/v_gamma_lut_0]]) -> v_proc_ss_1"
    }
    if {!$own_scaler} {
        set_property -dict [list CONFIG.C_SAMPLES_PER_CLK $ppc CONFIG.C_MAX_COLS $sz_cols CONFIG.C_MAX_ROWS $sz_rows] \
            [get_bd_cells ISP/v_proc_ss_1]
    } else {
        puts "SCALER own: d9isp_scaler (PPC [get_property CONFIG.PPC [get_bd_cells ISP/v_proc_ss_1]],\
            BPC [get_property CONFIG.BPC [get_bd_cells ISP/v_proc_ss_1]],\
            input lines up to [get_property CONFIG.MAX_COLS [get_bd_cells ISP/v_proc_ss_1]]) -> v_frmbuf_wr_0"
    }
    if {$own_frmbuf} {
        set fbw_bpc [get_property CONFIG.BPC [get_bd_cells ISP/v_frmbuf_wr_0]]
        set_property -dict [list CONFIG.PPC $ppc CONFIG.TDATA_W [expr {((3 * $ppc * $fbw_bpc + 7) / 8) * 8}]] \
            [get_bd_cells ISP/v_frmbuf_wr_0]
    } else {
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK $ppc CONFIG.MAX_COLS $sz_cols CONFIG.MAX_ROWS $sz_rows] \
            [get_bd_cells ISP/v_frmbuf_wr_0]
    }
    puts stdout "IAS1 PIPELINE: $ppc pixels per clock, sensor lines up to $::ISP_MAX_COLS, output up to ${sz_cols}x$sz_rows"

    # DEMOSAIC own: d9isp_demosaic does the RAW10 bit remap itself, so axis_subset_conv0 goes and the demosaic
    # takes the stream from d9isp_ae (or straight from the CSI-2 receiver without AE/AWB)
    if {$own_dmsc} {
        set dmsc_src [expr {$::AE_AWB == 1 ? "ISP/isp_ae_0/m_axis" : "ISP/mipi_csi2_rx_subsyst_0/video_out"}]
        delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins ISP/axis_subset_conv0/S_AXIS]] \
            [get_bd_intf_nets -of_objects [get_bd_intf_pins ISP/axis_subset_conv0/M_AXIS]]
        delete_bd_objs [get_bd_cells ISP/axis_subset_conv0]
        connect_bd_intf_net [get_bd_intf_pins $dmsc_src] [get_bd_intf_pins ISP/v_demosaic_0/s_axis_video]
        puts "DEMOSAIC own: $dmsc_src -> d9isp_demosaic (PPC [get_property CONFIG.PPC [get_bd_cells ISP/v_demosaic_0]],\
            BPC [get_property CONFIG.BPC [get_bd_cells ISP/v_demosaic_0]])"
    }

}

# DUAL-AR1335: the IAS1 D-PHY uses the PLL of the IAS0 one (same bank 66, see the ISP0 block above). Like both
# receivers in AMD's reference it gets the static PL reset instead of its GPIO (EMIO 0 unused): with the GPIO it
# came out of reset seconds after the shared PLL had locked and never received a packet (KV260, 2026-12-06).
# The D-PHY register interface (CSI-2 RX base + 0x1000: lane states, init_done, error counters) is on in both.
if {$::DUAL_AP1302} {
    if {!$own_csi} {
        set_property CONFIG.SupportLevel {0} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    }
    connect_bd_net [get_bd_pins ISP0/mipi_csi2_rx_subsyst_1/clkoutphy_out] [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/clkoutphy_in]
    connect_bd_net [get_bd_pins ISP0/mipi_csi2_rx_subsyst_1/pll_lock_out] [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/pll_lock_in]
    delete_bd_objs [get_bd_nets -of_objects [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/video_aresetn]]
    connect_bd_net [get_bd_pins $isp_video_rst] [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/video_aresetn]
    if {!$own_csi} {
        set_property CONFIG.DPY_EN_REG_IF {true} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        set_property CONFIG.DPY_EN_REG_IF {true} [get_bd_cells ISP0/mipi_csi2_rx_subsyst_1]
        puts "DUAL-AR1335 D-PHY: IAS1 [get_property CONFIG.SupportLevel [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]] \
            ([join [get_bd_pins -quiet ISP/mipi_csi2_rx_subsyst_0/*_in] {, }]),\
            IAS0 [get_property CONFIG.SupportLevel [get_bd_cells ISP0/mipi_csi2_rx_subsyst_1]]"
    } else {
        puts "DUAL-AR1335 D-PHY (own CSI-2 RX): IAS1 [get_property CONFIG.SupportLevel [get_bd_cells ISP/mipi_csi2_rx_subsyst_0/phy]],\
            IAS0 [get_property CONFIG.SupportLevel [get_bd_cells ISP0/mipi_csi2_rx_subsyst_1/phy]]"
    }
}

# RPI-IMX519: the CSI-2 receiver gets the static PL reset as in DUAL-AR1335 (no video-reset-gpios in the device
# tree, the driver soft-resets it), and the D-PHY register interface is on
if {$::RAW_RPI} {
    delete_bd_objs [get_bd_nets -of_objects [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/video_aresetn]]
    connect_bd_net [get_bd_pins $isp_video_rst] [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/video_aresetn]
    if {!$own_csi} {
        set_property CONFIG.DPY_EN_REG_IF {true} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    }
    puts "RPI-IMX519: CSI-2 receiver on the static reset $isp_video_rst"
}

if {$::CAMERA == "ISP-AR1335"} {
    
    #return -code 1
    
    set_property -dict [list CONFIG.SupportLevel {1}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    set_property -dict [list CONFIG.DPHYRX_BOARD_INTERFACE {som240_1_connector_mipi_csi_isp}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    set_property -dict [list CONFIG.CMN_PXL_FORMAT {YUV422_8bit} CONFIG.CMN_VC {0} CONFIG.CSI_BUF_DEPTH {8192}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    set_property -dict [list CONFIG.C_CSI_EN_ACTIVELANES {true} CONFIG.C_CSI_FILTER_USERDATATYPE {true} CONFIG.DPY_LINE_RATE {896}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    set_property -dict [list  CONFIG.CMN_NUM_PIXELS {2}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    
    #save_bd_design
    
    set_property -dict [list CONFIG.S_TDATA_NUM_BYTES.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
    set_property CONFIG.S_TDATA_NUM_BYTES {4} [get_bd_cells ISP/axis_subset_conv0]
    
    set_property -dict [list CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
    set_property CONFIG.M_TDATA_NUM_BYTES {6} [get_bd_cells ISP/axis_subset_conv0]
    
    #set_property -dict [list CONFIG.TDATA_REMAP {8'b00000000,tdata[15:0]}] [get_bd_cells ISP/axis_subset_conv0]
    set_property -dict [list CONFIG.TDATA_REMAP {16'b00000000,tdata[31:0]}] [get_bd_cells ISP/axis_subset_conv0]
    
    set_property -dict [list CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
    set_property -dict [list CONFIG.M_TDEST_WIDTH {1}] [get_bd_cells ISP/axis_subset_conv0]
    
    set_property -dict [list CONFIG.C_MAX_DATA_WIDTH {8} CONFIG.C_SAMPLES_PER_CLK {2} CONFIG.C_MAX_COLS {8192} CONFIG.C_MAX_ROWS {4320}] [get_bd_cells ISP/v_proc_ss_1]
    set_property -dict [list CONFIG.C_COLORSPACE_SUPPORT {0} CONFIG.C_SCALER_ALGORITHM {2}] [get_bd_cells ISP/v_proc_ss_1]
    set_property -dict [list CONFIG.AXIMM_ADDR_WIDTH {64} CONFIG.SAMPLES_PER_CLOCK {2}  CONFIG.MAX_COLS {8192} CONFIG.MAX_ROWS {4320}] [get_bd_cells ISP/v_frmbuf_wr_0]

    ###################
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 ISP/xlslice_isp_reset
    set_property -dict [list CONFIG.DIN_FROM {6} CONFIG.DIN_TO {6} CONFIG.DIN_WIDTH {95}] [get_bd_cells ISP/xlslice_isp_reset]
    connect_bd_net [get_bd_pins ISP/Din] [get_bd_pins ISP/xlslice_isp_reset/Din]
    make_bd_pins_external  [get_bd_pins ISP/xlslice_isp_reset/Dout]
    set_property name IAS0_RST [get_bd_ports Dout_0]
    
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 ISP/xlslice_isp_stndby
    set_property -dict [list CONFIG.DIN_FROM {7} CONFIG.DIN_TO {7} CONFIG.DIN_WIDTH {95}] [get_bd_cells ISP/xlslice_isp_stndby]
    connect_bd_net [get_bd_pins ISP/Din] [get_bd_pins ISP/xlslice_isp_stndby/Din]
    make_bd_pins_external  [get_bd_pins ISP/xlslice_isp_stndby/Dout]
    set_property name IAS0_STDBY [get_bd_ports Dout_0]
    
}

##### D9ISP_TOP ################################################################
#
# Each pipeline listed in D9ISP_TOP becomes one d9isp_top (see the setting). Its cores were built above as single
# cells; here a d9isp_top goes into the pipeline's CSI-2 RX hierarchy <h> in place of d9isp_csi2rx and its AXI
# crossbar, next to the D-PHY (PPI, D-PHY registers through m_axi_dphy). New hierarchy pins carry what the other cores
# had: the writer clock and reset, the EMIO GPIO resets of demosaic / gamma LUT / scaler / writer, the interrupts (same
# concat inputs, so the same numbers in the device tree) and the frame writes (same fb_interconnect port). The cores,
# their clock converters (<cell>_cc, isp_cdc, fb_cdc) and the interconnect ports they used go. The register port is
# the one the CSI-2 RX had (ps2pl, AXI clock).

# a pin to connect to so that <pin> joins the net it is on now: another pin of that net that does not belong to a
# cell (or interconnect) whose path starts with one of <skip> (cells about to go, ports about to be rewired)
proc d9_src {pin skip} {
    set p [get_bd_pins $pin]
    set n [get_bd_nets -quiet -of_objects $p]
    if {![llength $n]} { error "D9ISP_TOP: $pin is not connected" }
    foreach q [get_bd_pins -of_objects $n] {
        if {$q eq $p} { continue }
        set ok 1
        foreach s $skip { if {[string match $s/* [string trimleft $q /]]} { set ok 0; break } }
        if {$ok} { return $q }
    }
    error "D9ISP_TOP: no source for $pin"
}
# pins on the net of <pin> other than <pin> itself
proc d9_peers {pin} {
    set p [get_bd_pins $pin]
    set n [get_bd_nets -quiet -of_objects $p]
    if {![llength $n]} { return {} }
    return [lsearch -all -inline -not -exact [get_bd_pins -of_objects $n] $p]
}
proc d9_intf_peer {pin} {
    set p [get_bd_intf_pins $pin]
    set n [get_bd_intf_nets -quiet -of_objects $p]
    if {![llength $n]} { return {} }
    return [lsearch -inline -not -exact [get_bd_intf_pins -of_objects $n] $p]
}

# AXI interconnect <ic>: the master ports still connected move down to M00, M01, ... with their clocks and resets;
# returns how many are left (0: the caller deletes the interconnect)
proc d9_compact_ic {ic} {
    set n [get_property CONFIG.NUM_MI [get_bd_cells $ic]]
    set keep {}
    set gone 0
    for {set i 0} {$i < $n} {incr i} {
        set m M[format %02u $i]
        set peer [d9_intf_peer $ic/${m}_AXI]
        if {[llength $peer]} {
            lappend keep [list $peer [d9_src $ic/${m}_ACLK [list $ic]] [d9_src $ic/${m}_ARESETN [list $ic]]]
        } else {
            incr gone
        }
    }
    if {![llength $keep]} { return 0 }
    if {!$gone} { return [llength $keep] }
    for {set i 0} {$i < $n} {incr i} {
        set m M[format %02u $i]
        set inet [get_bd_intf_nets -quiet -of_objects [get_bd_intf_pins $ic/${m}_AXI]]
        if {[llength $inet]} { delete_bd_objs $inet }
        foreach s {ACLK ARESETN} {
            set pin [get_bd_pins $ic/${m}_$s]
            set net [get_bd_nets -quiet -of_objects $pin]
            if {[llength $net]} { disconnect_bd_net $net $pin }
        }
    }
    set_property CONFIG.NUM_MI [llength $keep] [get_bd_cells $ic]
    set j 0
    foreach k $keep {
        lassign $k peer clk rst
        set m M[format %02u $j]
        connect_bd_intf_net -boundary_type upper [get_bd_intf_pins $ic/${m}_AXI] $peer
        connect_bd_net $clk [get_bd_pins $ic/${m}_ACLK]
        connect_bd_net $rst [get_bd_pins $ic/${m}_ARESETN]
        incr j
    }
    puts stdout "D9ISP_TOP: $ic $n -> $j master ports"
    return $j
}

# g: group of the pipeline's cells (ISP, ISP2); h: its CSI-2 RX hierarchy; cells: role -> cell name in g (dpc lsc bnr
# sharp may be missing); cfg: CONFIG of d9isp_top; isp_rst: static reset of the ISP clock domain; mem_rst: that of the
# writer's; lanes: D-PHY data lanes. Both resets are output pins of proc_sys_reset cells.
proc d9isp_top_replace {g h cells cfg isp_rst mem_rst lanes} {
    set t $h/d9isp
    foreach k {awb ae dmsc ccm gamma scaler fb} { set $k $g/[dict get $cells $k] }

    # what goes: the single cores, their clock converters, receiver and crossbar of the hierarchy
    set del [list $h/csi $h/xbar]
    dict for {k c} $cells {
        lappend del $g/$c
        if {[llength [get_bd_cells -quiet $g/${c}_cc]]} { lappend del $g/${c}_cc }
    }
    foreach c {isp_cdc fb_cdc} {
        if {[llength [get_bd_cells -quiet $g/$c]]} { lappend del $g/$c }
    }

    # sources of the new hierarchy inputs (from the cores' nets) and sinks of its outputs
    set srcs [dict create]
    foreach {p donor} [list mem_clk $fb/ap_clk dmsc_resetn $dmsc/ap_rst_n gamma_resetn $gamma/ap_rst_n \
                            scaler_resetn $scaler/aresetn_ctrl fb_resetn $fb/ap_rst_n] {
        dict set srcs $p [d9_src $donor $del]
    }
    set sinks [dict create]
    foreach {p donor} [list awb_irq $awb/irq ae_irq $ae/irq dmsc_irq $dmsc/interrupt gamma_irq $gamma/interrupt \
                            fb_irq $fb/interrupt] {
        dict set sinks $p [d9_peers $donor]
    }
    set mm_peer [d9_intf_peer $fb/m_axi_mm_video]

    puts stdout "D9ISP_TOP $t replaces: [join [lsort $del] {, }]"
    delete_bd_objs {*}[lmap c $del {get_bd_cells $c}]
    set vo [get_bd_intf_pins $h/video_out]
    set vn [get_bd_intf_nets -quiet -of_objects $vo]
    if {[llength $vn]} { delete_bd_objs $vn }
    delete_bd_objs $vo

    # ISP clock domain on its static reset (not the receiver's video reset GPIO: that would reset every block)
    set vr [get_bd_pins $h/video_aresetn]
    set vrn [get_bd_nets -quiet -of_objects $vr]
    if {[llength $vrn]} { disconnect_bd_net $vrn $vr }
    connect_bd_net [get_bd_pins $isp_rst] $vr

    dict for {p src} $srcs {
        create_bd_pin -dir I -type [expr {$p eq "mem_clk" ? "clk" : "rst"}] $h/$p
        connect_bd_net $src [get_bd_pins $h/$p]
    }
    create_bd_pin -dir I -type rst $h/mem_aresetn
    connect_bd_net [get_bd_pins $mem_rst] [get_bd_pins $h/mem_aresetn]

    create_bd_cell -type module -reference d9isp_top $t
    set_property -dict $cfg [get_bd_cells $t]
    connect_bd_intf_net [get_bd_intf_pins $h/csirxss_s_axi] [get_bd_intf_pins $t/s_axi]
    connect_bd_intf_net [get_bd_intf_pins $t/m_axi_dphy] [get_bd_intf_pins $h/phy/s_axi]
    foreach {from to} [list $h/lite_aclk $t/s_axi_aclk $h/lite_aresetn $t/s_axi_aresetn $h/dphy_clk_200M $t/dphy_clk \
                            $t/dphy_core_rst $h/phy/core_rst $h/video_aclk $t/isp_clk $h/video_aresetn $t/isp_aresetn \
                            $h/mem_clk $t/mem_clk $h/mem_aresetn $t/mem_aresetn $h/dmsc_resetn $t/dmsc_resetn \
                            $h/gamma_resetn $t/gamma_resetn $h/scaler_resetn $t/scaler_resetn $h/fb_resetn $t/fb_resetn \
                            $t/csi_irq $h/csirxss_csi_irq $h/phy/rxbyteclkhs $t/rxbyteclkhs \
                            $h/phy/cl_stopstate $t/cl_stopstate $h/phy/cl_rxclkactivehs $t/cl_rxclkactivehs \
                            $t/cl_enable $h/phy/cl_enable] {
        connect_bd_net [get_bd_pins $from] [get_bd_pins $to]
    }
    for {set l 0} {$l < 4} {incr l} {
        foreach s {rxdatahs rxvalidhs rxactivehs rxsynchs stopstate errsoths errsotsynchs} {
            if {$l < $lanes} {
                connect_bd_net [get_bd_pins $h/phy/dl${l}_$s] [get_bd_pins $t/dl${l}_$s]
            } else {
                connect_bd_net [get_bd_pins $h/[expr {$s eq "rxdatahs" ? "zero8" : "zero1"}]/dout] [get_bd_pins $t/dl${l}_$s]
            }
        }
        if {$l < $lanes} {
            foreach s {enable forcerxmode} { connect_bd_net [get_bd_pins $t/dl${l}_$s] [get_bd_pins $h/phy/dl${l}_$s] }
        }
    }
    dict for {p peers} $sinks {
        create_bd_pin -dir O -type intr $h/$p
        connect_bd_net [get_bd_pins $t/$p] [get_bd_pins $h/$p]
        if {[llength $peers]} { connect_bd_net [get_bd_pins $h/$p] {*}$peers }
    }
    create_bd_intf_pin -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 $h/m_axi_mm_video
    connect_bd_intf_net [get_bd_intf_pins $t/m_axi_mm_video] [get_bd_intf_pins $h/m_axi_mm_video]
    connect_bd_intf_net -boundary_type upper [get_bd_intf_pins $h/m_axi_mm_video] $mm_peer
    # raw stream input: unused with the own receiver (HAS_CSI2RX 1)
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 $h/raw_off
    set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {0}] [get_bd_cells $h/raw_off]
    connect_bd_net [get_bd_pins $h/raw_off/dout] [get_bd_pins $t/s_axis_raw_tvalid]
    puts stdout "D9ISP_TOP $t: [join [lmap {k v} $cfg {format %s=%s [string range $k 7 end] $v}] {, }]"
}

# Group pins left dangling by the cores that went (e.g. the RPi cores' AXI-Lite ports at ISP2's boundary, then the
# ISP boundary pins of the vpss_interconnect ports that led there): a pin of a top-level hierarchy whose inner or outer
# net reaches nothing else is removed, repeated until none is left; d9_compact_ic then frees the interconnect ports.
# (distinct ends: inside a hierarchy the ports of a net include the hierarchy's own pin, which is also one of its pins)
proc d9_net_ends {n intf} {
    if {![llength $n]} { return 0 }
    if {$intf} {
        set e [concat [get_bd_intf_pins -quiet -of_objects $n] [get_bd_intf_ports -quiet -of_objects $n]]
    } else {
        set e [concat [get_bd_pins -quiet -of_objects $n] [get_bd_ports -quiet -of_objects $n]]
    }
    return [llength [lsort -unique $e]]
}
proc d9_prune_groups {} {
    while 1 {
        set gone {}
        # plain hierarchies only (an AXI interconnect is a hierarchy too, its ports are not ours to remove)
        foreach g [get_bd_cells -quiet -filter {TYPE == hier && VLNV !~ "*axi_interconnect*"}] {
            foreach ip [get_bd_intf_pins -quiet -of_objects $g] {
                if {[d9_net_ends [get_bd_intf_nets -quiet -boundary_type lower -of_objects $ip] 1] < 2 ||
                    [d9_net_ends [get_bd_intf_nets -quiet -boundary_type upper -of_objects $ip] 1] < 2} { lappend gone $ip }
            }
            # plain pins only: the member pins of an interface pin have no nets of their own
            foreach pn [get_bd_pins -quiet -of_objects $g -filter {INTF != TRUE}] {
                if {[d9_net_ends [get_bd_nets -quiet -boundary_type lower -of_objects $pn] 0] < 2 ||
                    [d9_net_ends [get_bd_nets -quiet -boundary_type upper -of_objects $pn] 0] < 2} { lappend gone $pn }
            }
        }
        if {![llength $gone]} { return }
        puts stdout "D9ISP_TOP: unused group pins removed: [join [lsort $gone] {, }]"
        delete_bd_objs {*}$gone
    }
}

set top_ias1 [expr {"ias1" in $::D9ISP_TOP && $::IAS_PIPE}]
set top_rpi  [expr {"rpi" in $::D9ISP_TOP && $::RPI_PIPE}]
if {$top_ias1 || $top_rpi} {
    if {!($own_csi && $own_dmsc && $own_gamma && $own_scaler && $own_frmbuf && $::AE_AWB == 1 && $::ISP_10BIT)} {
        error "D9ISP_TOP needs the own cores (CSI_RX, DEMOSAIC, GAMMA, SCALER, FRMBUF own, ISP_PPC 2 or 4), AE_AWB 1 and ISP_10BIT 1"
    }
    if {$top_ias1 && $isp_split && $::SCALER_CLK ne "isp"} { error "D9ISP_TOP ias1 needs SCALER_CLK isp" }
}
if {$top_ias1} {
    # clocks: AXI (clk_out2), ISP (clk_out3 with isp_split), writer (FRMBUF_CLK_MHZ with fb_split)
    # Off 2026-12-22 (isp_on_fb: ISP clock = writer clock): set mem_ne_isp [expr {$fb_split || $isp_split}]
    set mem_ne_isp [expr {($fb_split || $isp_split) && !$isp_on_fb}]
    set ias1_cfg [list CONFIG.PPC $::ISP_PPC CONFIG.LANES [expr {$::RAW_RPI ? 2 : 4}] CONFIG.OBPC $gam_obpc \
        CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 CONFIG.CSI_AW 12 CONFIG.HAS_CSI2RX 1 CONFIG.HAS_DPC $::DPC \
        CONFIG.HAS_LSC $::LSC CONFIG.HAS_BNR $::BNR CONFIG.HAS_SHARP $::SHARP CONFIG.HAS_FRMBUF 1 \
        CONFIG.HAS_RGBX10 $cut_late CONFIG.ISP_ASYNC $isp_split CONFIG.MEM_ASYNC $mem_ne_isp \
        CONFIG.MEM_LITE_ASYNC $fb_split CONFIG.BAYER_DEFAULT [expr {$::RAW_RPI ? 0 : 1}] \
        CONFIG.AE_LINES_MAX_DEFAULT $isp_lines_max CONFIG.AE_LINES_DEFAULT $isp_lines \
        CONFIG.AE_AGAIN_MAX_DEFAULT [expr {$::RAW_RPI ? 0x4000 : 0x1F00}] \
        CONFIG.RTW [expr {(($::ISP_PPC * 10 + 7) / 8) * 8}] CONFIG.OTW [expr {((3 * $::ISP_PPC * $gam_obpc + 7) / 8) * 8}]]
    if {!$::RAW_RPI} {
        # AR1335 colour matrix out of reset, processing on (docs/ISP_CCM.md "Calibration with a chart", 2026-12-17):
        # the calibrated matrix, zero offsets, as configure_ccm.sh loads for ias1. M22 .. M00 (Q5.10, two's complement)
        lappend ias1_cfg CONFIG.CCM_BYPASS_DEFAULT 0 \
            CONFIG.CCM_M_DEFAULT 0x0984FB84FEF8FEAA0668FEEE0013FB1908D4 CONFIG.CCM_O_DEFAULT 0x000000000
    }
    set ias1_cells [dict create awb isp_awb_0 ae isp_ae_0 dmsc v_demosaic_0 ccm isp_ccm_0 gamma v_gamma_lut_0 \
        scaler v_proc_ss_1 fb v_frmbuf_wr_0]
    foreach {k c} {dpc isp_dpc_0 lsc isp_lsc_0 bnr isp_bnr_0 sharp isp_sharp_0} {
        if {[llength [get_bd_cells -quiet ISP/$c]]} { dict set ias1_cells $k $c }
    }
    # Off 2026-12-22 (isp_on_fb): set ias1_isp_rst [expr {$isp_split ? "ISP/isp_hs_reset/peripheral_aresetn" : "ISP/isp_reset/peripheral_aresetn"}]
    set ias1_isp_rst [expr {$isp_on_fb ? "ISP/fb_reset/peripheral_aresetn" : $isp_split ?
        "ISP/isp_hs_reset/peripheral_aresetn" : "ISP/isp_reset/peripheral_aresetn"}]
    set ias1_mem_rst [expr {$fb_split ? "ISP/fb_reset/peripheral_aresetn" : "ISP/isp_reset/peripheral_aresetn"}]
    d9isp_top_replace ISP ISP/mipi_csi2_rx_subsyst_0 $ias1_cells $ias1_cfg $ias1_isp_rst $ias1_mem_rst \
        [expr {$::RAW_RPI ? 2 : 4}]
}
if {$top_rpi} {
    # one clock: the AXI clock (2 ppc)
    # 2026-12-22 (rpi_on_fb, PIPE_CLK fb): isp_clk = mem_clk = the writer clock (moved in "CLOCKS"), the register port
    # stays on the AXI clock: ISP_ASYNC and MEM_LITE_ASYNC 1, MEM_ASYNC 0, resets from fb_reset
    # Off 2026-12-22 (rpi_on_fb): the list had CONFIG.ISP_ASYNC 0 and CONFIG.MEM_LITE_ASYNC 0
    set rpi_cfg [list CONFIG.PPC 2 CONFIG.LANES 2 CONFIG.OBPC 10 CONFIG.MAX_COLS $::ISP_MAX_COLS CONFIG.URAM 1 \
        CONFIG.CSI_AW 12 CONFIG.HAS_CSI2RX 1 CONFIG.HAS_DPC $::DPC CONFIG.HAS_LSC $::LSC CONFIG.HAS_BNR $::BNR \
        CONFIG.HAS_SHARP $::SHARP CONFIG.HAS_FRMBUF 1 CONFIG.HAS_RGBX10 1 CONFIG.ISP_ASYNC $rpi_on_fb CONFIG.MEM_ASYNC 0 \
        CONFIG.MEM_LITE_ASYNC $rpi_on_fb CONFIG.BAYER_DEFAULT 0 CONFIG.AE_LINES_MAX_DEFAULT 3715 CONFIG.AE_LINES_DEFAULT 1000 \
        CONFIG.AE_AGAIN_MAX_DEFAULT 0x4000 CONFIG.RTW 24 CONFIG.OTW 64]
    set rpi_rst [expr {$rpi_on_fb ? "ISP/fb_reset/peripheral_aresetn" : "ISP/isp_reset/peripheral_aresetn"}]
    set rpi_cells [dict create awb isp_awb_rpi ae isp_ae_rpi dmsc v_demosaic_rpi ccm isp_ccm_rpi gamma v_gamma_lut_rpi \
        scaler v_proc_ss_rpi fb v_frmbuf_wr_rpi]
    foreach {k c} {dpc isp_dpc_rpi lsc isp_lsc_rpi bnr isp_bnr_rpi sharp isp_sharp_rpi} {
        if {[llength [get_bd_cells -quiet ISP2/$c]]} { dict set rpi_cells $k $c }
    }
    # Off 2026-12-22 (rpi_on_fb): both resets were ISP/isp_reset/peripheral_aresetn
    d9isp_top_replace ISP2 ISP2/mipi_csi2_rx_subsyst_2 $rpi_cells $rpi_cfg $rpi_rst $rpi_rst 2
}
# Off 2026-12-22 (IAS0_REG lpd leaves a vpss_interconnect port open too): if {$top_ias1 || $top_rpi} ...
if {$top_ias1 || $top_rpi || $ias0_lpd} {
    d9_prune_groups
    # interconnect ports of the cores that went (vpss_interconnect, isp_lite, and ps2pl's port of isp_lite)
    foreach ic {ISP/isp_lite ISP/vpss_interconnect} {
        if {[llength [get_bd_cells -quiet $ic]] && [d9_compact_ic $ic] == 0} {
            puts stdout "D9ISP_TOP: $ic has no master port left, removed"
            delete_bd_objs [get_bd_cells $ic]
            # 2026-12-22: vpss_interconnect was all there is on HPM0_FPD: the PS port is switched off (left on, it
            # would be an AXI master without a slave)
            if {$ic eq "ISP/vpss_interconnect"} {
                set hp [get_bd_pins -quiet cpu/maxihpm0_fpd_aclk]
                set hn [get_bd_nets -quiet -of_objects $hp]
                if {[llength $hn]} { disconnect_bd_net $hn $hp }
                set_property CONFIG.PSU__USE__M_AXI_GP0 {0} [get_bd_cells cpu]
                puts stdout "D9ISP_TOP: M_AXI_HPM0_FPD unused, switched off"
            }
        }
    }
    d9_prune_groups
    d9_compact_ic ps2pl
    regenerate_bd_layout
    save_bd_design
}

if { ($::CAMERA == "RPI-IMX219") || $::IAS_PIPE} {

    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs iic2cam/S_AXI/Reg] -force
    if {$top_ias1} {
        assign_d9isp_top_addr ISP/mipi_csi2_rx_subsyst_0 0xB0400000
    } elseif {$own_csi} {
        assign_csi2rx_addr ISP/mipi_csi2_rx_subsyst_0 0xB0010000
    } else {
        assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/mipi_csi2_rx_subsyst_0/csirxss_s_axi/Reg] -force
    }
    if {!$top_ias1} {
        if {$own_dmsc} {
            # d9isp_demosaic at v_demosaic's address (_build_scripts ar1335-ias.dts: v_demosaic@a0000000)
            assign_bd_address -offset 0xA0000000 -range 64K -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_demosaic_0/s_axi_CTRL/reg0] -force
        } else {
            assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_demosaic_0/s_axi_CTRL/Reg] -force
        }
        if {$own_frmbuf} {
            # d9isp_frmbuf_wr at v_frmbuf_wr's address (_build_scripts ar1335-ias.dts: v_frmbuf_wr@a0010000)
            assign_bd_address -offset 0xA0010000 -range 64K -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_frmbuf_wr_0/s_axi_CTRL/reg0] -force
        } else {
            assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_frmbuf_wr_0/s_axi_CTRL/Reg] -force
        }
        if {$own_gamma} {
            # d9isp_gamma at v_gamma_lut's address (_build_scripts ar1335-ias.dts: gamma_lut@a0020000)
            assign_bd_address -offset 0xA0020000 -range 64K -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_gamma_lut_0/s_axi_CTRL/reg0] -force
        } else {
            assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_gamma_lut_0/s_axi_CTRL/Reg] -force
        }
        if {$::IAS_PIPE} {
            # d9isp_ccm at the old CSC address (_build_scripts ar1335-ias.dts: isp_ccm@a0030000)
            assign_bd_address -offset 0xA0030000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_ccm_0/s_axi/reg0] -force
        } else {
            assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_proc_ss_0/s_axi_ctrl/Reg] -force
        }
        if {$own_scaler} {
            # d9isp_scaler at the VPSS address, 256 KB (_build_scripts ar1335-ias.dts: scaler@a0040000)
            assign_bd_address -offset 0xA0040000 -range 256K -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_proc_ss_1/s_axi_ctrl/reg0] -force
        } else {
            assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_proc_ss_1/s_axi_ctrl/Reg] -force
        }
        assign_bd_address -target_address_space /ISP/v_frmbuf_wr_0/$fbw_as [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_LOW] -force
        exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_QSPI] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/$fbw_as]
        exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_HIGH] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/$fbw_as]
        exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_LPS_OCM] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/$fbw_as]

        # Fixed addresses for the device tree (_build_scripts ar1335-ias.dts: isp_awb@a0080000, isp_ae@a0090000)
        if {[llength [get_bd_cells -quiet ISP/isp_awb_0]]} {
            assign_bd_address -offset 0xA0080000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_awb_0/s_axi/reg0] -force
            assign_bd_address -offset 0xA0090000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_ae_0/s_axi/reg0] -force
        }
        # Raw-domain blocks of Phase 2 on isp_lite (HPM1), fixed for the device tree (ar1335-ias.dts: isp_dpc@b0080000); the
        # RPi pipeline of TRIPLE-CAM 0x00100000 higher
        if {[llength [get_bd_cells -quiet ISP/isp_dpc_0]]} {
            assign_bd_address -offset 0xB0080000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_dpc_0/s_axi/reg0] -force
        }
        # isp_lsc@b0090000: registers 0x0000.., gain table 0x4000..0x7FFF
        if {[llength [get_bd_cells -quiet ISP/isp_lsc_0]]} {
            assign_bd_address -offset 0xB0090000 -range 32K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_lsc_0/s_axi/reg0] -force
        }
        if {[llength [get_bd_cells -quiet ISP/isp_bnr_0]]} {
            assign_bd_address -offset 0xB00A0000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_bnr_0/s_axi/reg0] -force
        }
        if {[llength [get_bd_cells -quiet ISP/isp_sharp_0]]} {
            assign_bd_address -offset 0xB00B0000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_sharp_0/s_axi/reg0] -force
        }
    }

    # Second camera (DUAL-AR1335), fixed for the device tree (_build_scripts ar1335-dual.dts):
    # CSI-2 RX 0xB0020000 (HPM1, next to the IAS1 one at 0xB0010000), frame buffer 0xA00A0000, scaler 0xA00C0000
    if {$::DUAL_AP1302} {
        if {$own_csi} {
            assign_csi2rx_addr ISP0/mipi_csi2_rx_subsyst_1 0xB0020000
        } else {
            assign_bd_address -offset 0xB0020000 -target_address_space /cpu/Data [get_bd_addr_segs ISP0/mipi_csi2_rx_subsyst_1/csirxss_s_axi/Reg] -force
        }
        if {$ias0_lpd} {
            # 2026-12-22 (IAS0_REG lpd): on vcu_lite_ic (HPM0_LPD), after rgba2nv12 0x80100000 and the compositor 0x80110000
            assign_bd_address -offset 0x80120000 -range 64K -target_address_space /cpu/Data [get_bd_addr_segs ISP0/v_frmbuf_wr_ias0/s_axi_CTRL/reg0] -force
        } elseif {$own_frmbuf0} {
            assign_bd_address -offset 0xA00A0000 -range 64K -target_address_space /cpu/Data [get_bd_addr_segs ISP0/v_frmbuf_wr_ias0/s_axi_CTRL/reg0] -force
        } else {
            assign_bd_address -offset 0xA00A0000 -target_address_space /cpu/Data [get_bd_addr_segs ISP0/v_frmbuf_wr_ias0/s_axi_CTRL/Reg] -force
        }
        # Off 2026-12-22 (SCALER0 none): the chain started with "if {$own_scaler0}"
        if {$no_scaler0} {
            # no scaler: 0xA00C0000 is free
        } elseif {$own_scaler0} {
            assign_bd_address -offset 0xA00C0000 -range 256K -target_address_space /cpu/Data [get_bd_addr_segs ISP0/v_proc_ss_ias0/s_axi_ctrl/reg0] -force
        } else {
            assign_bd_address -offset 0xA00C0000 -target_address_space /cpu/Data [get_bd_addr_segs ISP0/v_proc_ss_ias0/s_axi_ctrl/Reg] -force
        }
        assign_bd_address -target_address_space /ISP0/v_frmbuf_wr_ias0/$fbw0_as [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_LOW] -force
        foreach isp0_seg {HPC0_QSPI HPC0_DDR_HIGH HPC0_LPS_OCM} {
            exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/$isp0_seg] -target_address_space [get_bd_addr_spaces ISP0/v_frmbuf_wr_ias0/$fbw0_as]
        }
    }

    # Third camera (TRIPLE-CAM), fixed for the device tree (_build_scripts triple-cam.dts): the IAS1 layout moved up by
    # 0x00100000, CSI-2 RX 0xB0030000
    if {$::RPI_PIPE} {
        if {$top_rpi} {
            assign_d9isp_top_addr ISP2/mipi_csi2_rx_subsyst_2 0xB0500000
        } else {
            assign_csi2rx_addr ISP2/mipi_csi2_rx_subsyst_2 0xB0030000
            foreach {cell seg off range} {v_demosaic_rpi s_axi_CTRL 0xA0100000 64K  v_frmbuf_wr_rpi s_axi_CTRL 0xA0110000 64K
                                          v_gamma_lut_rpi s_axi_CTRL 0xA0120000 64K  isp_ccm_rpi s_axi 0xA0130000 4K
                                          v_proc_ss_rpi s_axi_ctrl 0xA0140000 256K  isp_awb_rpi s_axi 0xA0180000 4K
                                          isp_ae_rpi s_axi 0xA0190000 4K} {
                assign_bd_address -offset $off -range $range -target_address_space /cpu/Data \
                    [get_bd_addr_segs ISP2/$cell/$seg/reg0] -force
            }
            if {[llength [get_bd_cells -quiet ISP2/isp_dpc_rpi]]} {
                assign_bd_address -offset 0xB0180000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP2/isp_dpc_rpi/s_axi/reg0] -force
            }
            if {[llength [get_bd_cells -quiet ISP2/isp_lsc_rpi]]} {
                assign_bd_address -offset 0xB0190000 -range 32K -target_address_space /cpu/Data [get_bd_addr_segs ISP2/isp_lsc_rpi/s_axi/reg0] -force
            }
            if {[llength [get_bd_cells -quiet ISP2/isp_bnr_rpi]]} {
                assign_bd_address -offset 0xB01A0000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP2/isp_bnr_rpi/s_axi/reg0] -force
            }
            if {[llength [get_bd_cells -quiet ISP2/isp_sharp_rpi]]} {
                assign_bd_address -offset 0xB01B0000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP2/isp_sharp_rpi/s_axi/reg0] -force
            }
            assign_bd_address -target_address_space /ISP2/v_frmbuf_wr_rpi/m_axi_mm_video [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_LOW] -force
            foreach rpi_seg {HPC0_QSPI HPC0_DDR_HIGH HPC0_LPS_OCM} {
                exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/$rpi_seg] -target_address_space [get_bd_addr_spaces ISP2/v_frmbuf_wr_rpi/m_axi_mm_video]
            }
        }
    }

} elseif { $::CAMERA == "ISP-AR1335" } {
    
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs iic2cam/S_AXI/Reg] -force
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/mipi_csi2_rx_subsyst_0/csirxss_s_axi/Reg] -force
    #assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_demosaic_0/s_axi_CTRL/Reg] -force
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_frmbuf_wr_0/s_axi_CTRL/Reg] -force
    #assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_gamma_lut_0/s_axi_CTRL/Reg] -force
    #assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_proc_ss_0/s_axi_ctrl/Reg] -force
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_proc_ss_1/s_axi_ctrl/Reg] -force
    assign_bd_address -target_address_space /ISP/v_frmbuf_wr_0/Data_m_axi_mm_video [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_LOW] -force
    exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_QSPI] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/Data_m_axi_mm_video]
    exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_HIGH] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/Data_m_axi_mm_video]
    exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_LPS_OCM] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/Data_m_axi_mm_video]
    
}

#return -code 1

# The resets wait for the MMCM to lock: cpu_clk locked -> dcm_locked of every proc_sys_reset (they all reset logic on
# cpu_clk outputs; cpu_rst is clocked by pl_clk0 but resets the AXI-Lite side of the 200 MHz clock)
set_property CONFIG.USE_LOCKED {true} [get_bd_cells cpu_clk]
foreach psr [get_bd_cells -hierarchical -filter {VLNV =~ xilinx.com:ip:proc_sys_reset:*}] {
    # (fb_reset on an own fb_clk waits for that one: connected above)
    if {[llength [get_bd_nets -quiet -of_objects [get_bd_pins $psr/dcm_locked]]]} { continue }
    connect_bd_net [get_bd_pins cpu_clk/locked] [get_bd_pins $psr/dcm_locked]
}

if {$::KV260_VCU} {
    # VCU registers on HPM0_LPD (0x8000_0000..0x9FFF_FFFF), as in zcu104_vcu: encoder MCU SRAM +0, encoder +0x9000,
    # VCU_SLCR +0x40000, logicore settings +0x41000; its masters see the whole PS address map (assign_bd_address)
    assign_bd_address -offset 0x80000000 -range 1M -target_address_space [get_bd_addr_spaces cpu/Data] \
        [get_bd_addr_segs vcu/S_AXI_LITE/Reg] -force
}
if {$::KV260_PLC} {
    # same addresses as zcu104_vcu; their masters (compositor HPC1, rgba2nv12 S_AXI_LPD, VCU MCU HPC0) see the PS address map
    # (assign_bd_address)
    assign_bd_address -offset 0x80100000 -range 64K -target_address_space [get_bd_addr_spaces cpu/Data] \
        [get_bd_addr_segs rgba2nv12/s_axi/reg0] -force
    assign_bd_address -offset 0x80110000 -range 64K -target_address_space [get_bd_addr_spaces cpu/Data] \
        [get_bd_addr_segs plc/s_axi/reg0] -force
}

assign_bd_address
regenerate_bd_layout
save_bd_design

foreach isp_seg [get_bd_addr_segs -quiet cpu/Data/SEG_isp_*] {
    puts stdout "AE/AWB register block: $isp_seg at [get_property OFFSET $isp_seg] range [get_property RANGE $isp_seg]"
}
# Address map of the PL peripherals, for the device tree
foreach pl_seg [lsort [get_bd_addr_segs -quiet cpu/Data/SEG_*]] {
    puts stdout "PL ADDRESS: [get_property OFFSET $pl_seg] [get_property RANGE $pl_seg] $pl_seg"
}

# make_wrapper returns the wrapper path (<project>.gen/sources_1/bd/bd/hdl/bd_wrapper.v)
add_files -norecurse [make_wrapper -files [get_files bd.bd] -top]
update_compile_order -fileset sources_1
set_property top bd_wrapper [current_fileset]

#assign_bd_address
save_bd_design

set_property strategy Flow_PerfOptimized_high [get_runs synth_1]
set_property strategy Performance_RefinePlacement [get_runs impl_1]
set_property STEPS.OPT_DESIGN.ARGS.DIRECTIVE ExploreWithRemap [get_runs impl_1]
set_property STEPS.PLACE_DESIGN.TCL.PRE {} [get_runs impl_1]
set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE WLDrivenBlockPlacement [get_runs impl_1]
set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE ExploreWithAggressiveHoldFix [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE ExploreWithAggressiveHoldFix [get_runs impl_1]

set_property STEPS.SYNTH_DESIGN.ARGS.GATED_CLOCK_CONVERSION auto [get_runs synth_1]
set_property STEPS.SYNTH_DESIGN.ARGS.RETIMING true [get_runs synth_1]
#set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE ExploreWithHoldFix [get_runs impl_1]
set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE ExtraPostPlacementOpt [get_runs impl_1]
set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE AggressiveExplore [get_runs impl_1]

# TIMING_EXTRA: hook scripts of the implementation steps, written into the project folder
if {[lindex $::TIMING_EXTRA 0] > 0 || [lindex $::TIMING_EXTRA 1] > 0} {
    foreach {hook ns step} [list \
        place [lindex $::TIMING_EXTRA 0] STEPS.PLACE_DESIGN.TCL.PRE \
        route [lindex $::TIMING_EXTRA 1] STEPS.ROUTE_DESIGN.TCL.PRE \
        off   0.0                        STEPS.POST_ROUTE_PHYS_OPT_DESIGN.TCL.POST] {
        set hook_file [file join [get_property DIRECTORY [current_project]] timing_extra_$hook.tcl]
        set fh [open $hook_file w]
        puts $fh "# Written by create_project.tcl (TIMING_EXTRA): setup uncertainty $ns ns on the cpu_clk clocks"
        puts $fh "set extra_clks \[get_clocks -quiet clk_out*_bd_cpu_clk_0\]"
        puts $fh "foreach c \$extra_clks {"
        puts $fh "    set_clock_uncertainty -setup $ns \$c"
        puts $fh "    foreach d \$extra_clks { if {\$c ne \$d} { set_clock_uncertainty -setup $ns -from \$c -to \$d } }"
        puts $fh "}"
        puts $fh "puts \"TIMING_EXTRA: $ns ns on \[join \$extra_clks {, }\]\""
        if {$hook eq "off"} {
            # Vivado writes the step's reports (bd_wrapper_timing_summary_routed / _postroute_physopted.rpt) before
            # this hook: those still contain the extra uncertainty (UU in the path reports). The real timing:
            puts $fh "report_timing_summary -max_paths 10 -report_unconstrained -warn_on_violation -file bd_wrapper_timing_summary_real.rpt"
            puts $fh "foreach c \$extra_clks {"
            puts $fh "    set p \[get_timing_paths -quiet -setup -group \$c -max_paths 1 -nworst 1\]"
            puts $fh "    if {\[llength \$p\]} { puts \[format {TIMING_REAL %-24s WNS %6.3f} \[get_property NAME \$c\] \[get_property SLACK \$p\]\] }"
            puts $fh "}"
            puts $fh "puts \"TIMING_REAL WNS \[get_property SLACK \[get_timing_paths -setup\]\] WHS \[get_property SLACK \[get_timing_paths -hold\]\] (bd_wrapper_timing_summary_real.rpt)\""
        }
        close $fh
        set_property $step $hook_file [get_runs impl_1]
    }
}

save_bd_design

auto_detect_xpm

#update_compile_order -fileset sources_1
#launch_runs impl_1 -to_step write_bitstream -jobs 10

#write_hw_platform -fixed -include_bit -force -file ${ProjectFolder}/NG_UltraZed_IOCC.runs/impl_1/bd_wrapper.xsa
