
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

#set MODE FullHD
if {![info exists MODE]} { set MODE 4K-UHD }

if {![info exists JTAG2AXI]} { set JTAG2AXI 1 }
if {![info exists EMMC]} { set EMMC 1 }

# Auto white balance + auto exposure (sources/isp) in the RAW10 Bayer path, IAS-AR1335 only
if {![info exists AE_AWB]} { set AE_AWB 1 }

# 10-bit demosaic + gamma LUT; the data is cut to 8 bits only after the gamma LUT, IAS-AR1335 only
# (0 = cut RAW10 to RAW8 before the demosaic, as before)
if {![info exists ISP_10BIT]} { set ISP_10BIT 1 }

# IAS-AR1335 and DUAL-AR1335 have a colour correction matrix (sources/isp/isp_ccm.v, docs/ISP_CCM.md) on the
# linear RGB between v_demosaic and v_gamma_lut, in place of the VPSS CSC that sat after the gamma LUT; it takes
# over the CSC's AXI-Lite port and address (0xA0030000). RPI-IMX219 keeps the CSC.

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
# IAS_PIPE: the IAS1 AR1335 pipeline (IAS-AR1335, and the first camera of DUAL-AR1335)
# DUAL_AP1302: the second pipeline for the AP1302 + AR1335 on IAS0 (DUAL-AR1335)
set IAS_PIPE [expr {$::CAMERA in {IAS-AR1335 DUAL-AR1335}}]
set DUAL_AP1302 [expr {$::CAMERA == "DUAL-AR1335"}]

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
    if {$::AE_AWB == 1} {
        add_files -norecurse [glob $srcRoot/sources/isp/*.v]
    }
    add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_ias1_ar1335.xdc
    set_property used_in_synthesis false [get_files */kria_ias1_ar1335.xdc]
    set_property used_in_implementation true [get_files */kria_ias1_ar1335.xdc]
    if {$::DUAL_AP1302} {
        add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_ias0_ap1302.xdc
        set_property used_in_synthesis false [get_files */kria_ias0_ap1302.xdc]
        set_property used_in_implementation true [get_files */kria_ias0_ap1302.xdc]
    }
} elseif {$::CAM_INTERFACE == "ISP"} {
    add_files -fileset constrs_1 -norecurse $srcRoot/constraints/kria_isp_ar1335.xdc
    set_property used_in_synthesis false [get_files */kria_isp_ar1335.xdc]
    set_property used_in_implementation true [get_files */kria_isp_ar1335.xdc]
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
set_property -dict [list CONFIG.CLKOUT2_USED {true} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {300.000}] [get_bd_cells cpu_clk]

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

##### VIDEO PROCESSING PIPELINE ################################################

create_bd_cell -type ip -vlnv xilinx.com:ip:mipi_csi2_rx_subsystem:6.0 mipi_csi2_rx_subsyst_0

create_bd_cell -type ip -vlnv xilinx.com:ip:v_frmbuf_wr:3.0 v_frmbuf_wr_0
set_property -dict [list CONFIG.HAS_BGR8 {1} CONFIG.HAS_BGRX8 {1} CONFIG.HAS_RGBX8 {1} CONFIG.HAS_UYVY8 {1} \
    CONFIG.HAS_Y8 {1} CONFIG.HAS_YUV8 {1} CONFIG.HAS_YUVX8 {1} CONFIG.HAS_YUYV8 {1} \
    CONFIG.HAS_Y_UV8 {1} CONFIG.HAS_Y_UV8_420 {1} CONFIG.HAS_Y_U_V8 {1} CONFIG.HAS_Y_U_V8_420 {1}] [get_bd_cells v_frmbuf_wr_0]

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

create_bd_cell -type ip -vlnv xilinx.com:ip:v_proc_ss:2.3 v_proc_ss_1
set_property -dict [list CONFIG.C_ENABLE_CSC {true} CONFIG.C_TOPOLOGY {0}] [get_bd_cells v_proc_ss_1]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_1/aclk_axis]
connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_1/aclk_ctrl]
connect_bd_net [get_bd_pins xlslice_2/Dout] [get_bd_pins v_proc_ss_1/aresetn_ctrl]

connect_bd_intf_net -boundary_type upper [get_bd_intf_pins vpss_interconnect/M01_AXI] [get_bd_intf_pins v_proc_ss_1/s_axi_ctrl]


set csc_cell v_proc_ss_0             ;# colour stage after the demosaic: VPSS CSC, or isp_ccm_0 (IAS_PIPE)
if {$::CAM_INTERFACE != "ISP"} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:v_demosaic:1.1 v_demosaic_0

    create_bd_cell -type ip -vlnv xilinx.com:ip:v_gamma_lut:1.1 v_gamma_lut_0

    connect_bd_intf_net [get_bd_intf_pins axis_subset_conv0/M_AXIS] [get_bd_intf_pins v_demosaic_0/s_axis_video]
    if {$::IAS_PIPE} {
        # Colour correction matrix on the linear RGB from the demosaic (10 bits with ISP_10BIT), before the
        # gamma LUT; the gamma LUT then feeds the scaler directly (no VPSS CSC). Static reset like isp_awb/isp_ae.
        create_bd_cell -type module -reference isp_ccm isp_ccm_0
        set_property -dict [list CONFIG.PPC [expr {$::MODE == "4K-UHD" ? 2 : 1}] \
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
        connect_bd_net [get_bd_pins xlslice_5/Dout] [get_bd_pins v_proc_ss_0/aresetn]   ;# EMIO 5 unused with isp_ccm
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
# mipi_csi2_rx video_out (RAW10) -> isp_awb -> isp_ae -> axis_subset_conv0 -> v_demosaic
#
# Both blocks work on the 10-bit Bayer data (ISP_10BIT 0: cut to RAW8 right after them).
# Control: AXI-Lite on vpss_interconnect (300 MHz), one interrupt each.
# The sensor I2C passes through isp_ae (AXI IIC wired-AND with its exposure writer).
# Register map and usage: docs/ISP_AE_AWB.md
if {$::IAS_PIPE && ($::AE_AWB == 1)} {

    # Sensor limits follow the AR1335 mode tables of the KV260 Linux driver (_build_scripts):
    # 13MP/12MP/4K modes use frame_length_lines 0x0C4E, 1080p60 uses 0x0626.
    if {$::MODE == "4K-UHD"} {
        set isp_ppc 2
        set isp_lines_max 3149
        set isp_lines 3118
    } else {
        set isp_ppc 1
        set isp_lines_max 1573
        set isp_lines 1512
    }

    create_bd_cell -type module -reference isp_awb isp_awb_0
    create_bd_cell -type module -reference isp_ae isp_ae_0
    # CFA phase 1 = GRBG: the AR1335 driver sets SGRBG10 (whatever media-ctl asks for) and v_demosaic is
    # programmed to match (checked on the KV260). Both blocks come out of reset in BYPASS (Verilog default).
    set_property -dict [list CONFIG.PPC $isp_ppc CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 \
        CONFIG.BAYER_DEFAULT 1] [get_bd_cells isp_awb_0]
    set_property -dict [list CONFIG.PPC $isp_ppc CONFIG.BPC 10 CONFIG.TUSER_W 1 CONFIG.TDEST_W 10 \
        CONFIG.CLK_HZ 300000000 CONFIG.LINES_MAX_DEFAULT $isp_lines_max CONFIG.LINES_DEFAULT $isp_lines] [get_bd_cells isp_ae_0]

    delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins axis_subset_conv0/S_AXIS]]
    connect_bd_intf_net [get_bd_intf_pins mipi_csi2_rx_subsyst_0/video_out] [get_bd_intf_pins isp_awb_0/s_axis]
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

    # Camera I2C: AXI IIC -> isp_ae_0 (shared with the AE exposure writer) -> IIC_CAM pads
    delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_ports IIC_CAM]]
    connect_bd_intf_net [get_bd_intf_pins iic2cam/IIC] [get_bd_intf_pins isp_ae_0/IIC_S]
    connect_bd_intf_net [get_bd_intf_pins isp_ae_0/IIC_M] [get_bd_intf_ports IIC_CAM]

    regenerate_bd_layout
    save_bd_design
}

##### SECOND CAMERA: AR1335 BEHIND THE AP1302 ISP ON IAS0 (DUAL-AR1335) #######
#
# The AP1302 (I2C 0x3C on mux channel 0) sends YUV422 8-bit over 4 MIPI lanes:
#   mipi_csi2_rx_subsyst_1 -> axis_subset_conv_ias0 -> v_proc_ss_ias0 (scaler + CSC) -> v_frmbuf_wr_ias0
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
# 10 frame buffer reset, 11 scaler reset (9 unused).
# Fixed addresses for the device tree (_build_scripts ar1335-dual.dts): see the address section below.
set isp0_cells {}
if {$::DUAL_AP1302} {

    create_bd_cell -type ip -vlnv xilinx.com:ip:mipi_csi2_rx_subsystem:6.0 mipi_csi2_rx_subsyst_1
    set_property -dict [list CONFIG.SupportLevel {1} \
        CONFIG.DPHYRX_BOARD_INTERFACE {som240_1_connector_mipi_csi_isp}] [get_bd_cells mipi_csi2_rx_subsyst_1]
    set_property -dict [list CONFIG.CMN_PXL_FORMAT {YUV422_8bit} CONFIG.CMN_VC {0} CONFIG.CSI_BUF_DEPTH {4096} \
        CONFIG.C_CSI_EN_ACTIVELANES {true} CONFIG.C_CSI_FILTER_USERDATATYPE {true} CONFIG.DPY_LINE_RATE {896} \
        CONFIG.CMN_NUM_PIXELS {2}] [get_bd_cells mipi_csi2_rx_subsyst_1]
    make_bd_intf_pins_external [get_bd_intf_pins mipi_csi2_rx_subsyst_1/mipi_phy_if]
    set_property name mipi_phy_if_ias0 [get_bd_intf_ports -of_objects \
        [get_bd_intf_nets -of_objects [get_bd_intf_pins mipi_csi2_rx_subsyst_1/mipi_phy_if]]]

    connect_bd_net [get_bd_pins cpu_clk/clk_out1] [get_bd_pins mipi_csi2_rx_subsyst_1/dphy_clk_200M]
    connect_bd_net [get_bd_pins cpu/pl_clk0] [get_bd_pins mipi_csi2_rx_subsyst_1/lite_aclk]
    connect_bd_net [get_bd_pins cpu_rst/peripheral_aresetn] [get_bd_pins mipi_csi2_rx_subsyst_1/lite_aresetn]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins mipi_csi2_rx_subsyst_1/video_aclk]
    connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins mipi_csi2_rx_subsyst_1/video_aresetn]
    connect_ps2pl MASTER mipi_csi2_rx_subsyst_1 csirxss_s_axi

    # YUV422 2 pixels per clock (32 bits) onto the 48-bit 8-bit 2 ppc video bus of the VPSS
    create_bd_cell -type ip -vlnv xilinx.com:ip:axis_subset_converter:1.1 axis_subset_conv_ias0
    connect_bd_intf_net [get_bd_intf_pins mipi_csi2_rx_subsyst_1/video_out] [get_bd_intf_pins axis_subset_conv_ias0/S_AXIS]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins axis_subset_conv_ias0/aclk]
    connect_bd_net [get_bd_pins isp_reset/peripheral_aresetn] [get_bd_pins axis_subset_conv_ias0/aresetn]
    set_property -dict [list CONFIG.S_TDATA_NUM_BYTES.VALUE_SRC USER CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC USER \
        CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells axis_subset_conv_ias0]
    set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {4} CONFIG.M_TDATA_NUM_BYTES {6} \
        CONFIG.TDATA_REMAP {16'b0000000000000000,tdata[31:0]} CONFIG.M_TDEST_WIDTH {1}] [get_bd_cells axis_subset_conv_ias0]

    # Scaler with CSC: YUV422 in, RGB (or YUV) out at the display size
    create_bd_cell -type ip -vlnv xilinx.com:ip:v_proc_ss:2.3 v_proc_ss_ias0
    set_property -dict [list CONFIG.C_TOPOLOGY {0} CONFIG.C_ENABLE_CSC {true}] [get_bd_cells v_proc_ss_ias0]
    set_property -dict [list CONFIG.C_MAX_DATA_WIDTH {8} CONFIG.C_SAMPLES_PER_CLK {2} CONFIG.C_MAX_COLS {8192} \
        CONFIG.C_MAX_ROWS {4320} CONFIG.C_COLORSPACE_SUPPORT {0} CONFIG.C_SCALER_ALGORITHM {2}] [get_bd_cells v_proc_ss_ias0]
    connect_bd_intf_net [get_bd_intf_pins axis_subset_conv_ias0/M_AXIS] [get_bd_intf_pins v_proc_ss_ias0/s_axis]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_ias0/aclk_axis]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_proc_ss_ias0/aclk_ctrl]

    create_bd_cell -type ip -vlnv xilinx.com:ip:v_frmbuf_wr:3.0 v_frmbuf_wr_ias0
    set_property -dict [list CONFIG.HAS_BGR8 {1} CONFIG.HAS_BGRX8 {1} CONFIG.HAS_RGBX8 {1} CONFIG.HAS_UYVY8 {1} \
        CONFIG.HAS_Y8 {1} CONFIG.HAS_YUV8 {1} CONFIG.HAS_YUVX8 {1} CONFIG.HAS_YUYV8 {1} \
        CONFIG.HAS_Y_UV8 {1} CONFIG.HAS_Y_UV8_420 {1} CONFIG.HAS_Y_U_V8 {1} CONFIG.HAS_Y_U_V8_420 {1}] [get_bd_cells v_frmbuf_wr_ias0]
    set_property -dict [list CONFIG.AXIMM_ADDR_WIDTH {64} CONFIG.SAMPLES_PER_CLOCK {2} CONFIG.MAX_COLS {8192} \
        CONFIG.MAX_ROWS {4320}] [get_bd_cells v_frmbuf_wr_ias0]
    connect_bd_intf_net [get_bd_intf_pins v_proc_ss_ias0/m_axis] [get_bd_intf_pins v_frmbuf_wr_ias0/s_axis_video]
    connect_bd_net [get_bd_pins cpu_clk/clk_out2] [get_bd_pins v_frmbuf_wr_ias0/ap_clk]

    # AXI-Lite of the scaler and the frame buffer on vpss_interconnect (300 MHz), frames to HPC0
    set isp0_mi [get_property CONFIG.NUM_MI [get_bd_cells vpss_interconnect]]
    set_property CONFIG.NUM_MI [expr {$isp0_mi + 2}] [get_bd_cells vpss_interconnect]
    foreach {isp0_cell isp0_port} {v_frmbuf_wr_ias0 s_axi_CTRL v_proc_ss_ias0 s_axi_ctrl} {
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
    foreach {isp0_bit isp0_name} {7 IAS0_RST 8 IAS0_STDBY 10 ap_rst_n 11 aresetn_ctrl} {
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
    connect_bd_net [get_bd_pins xlslice_ias0_11/Dout] [get_bd_pins v_proc_ss_ias0/aresetn_ctrl]

    lappend isp0_cells [get_bd_cells mipi_csi2_rx_subsyst_1] [get_bd_cells axis_subset_conv_ias0] \
        [get_bd_cells v_proc_ss_ias0] [get_bd_cells v_frmbuf_wr_ias0]

    regenerate_bd_layout
    save_bd_design
}

set isp_extra_cells {}
if {[llength [get_bd_cells -quiet isp_awb_0]]} {
    lappend isp_extra_cells [get_bd_cells isp_awb_0] [get_bd_cells isp_ae_0]
}

group_bd_cells RESET_SLICE [get_bd_cells xlslice_0] [get_bd_cells xlslice_1] [get_bd_cells xlslice_2] [get_bd_cells xlslice_3] [get_bd_cells xlslice_4] [get_bd_cells xlslice_5]
group_bd_cells ISP [get_bd_cells fb_interconnect]  [get_bd_cells isp_reset] [get_bd_cells v_proc_ss_1] [get_bd_cells mipi_csi2_rx_subsyst_0] [get_bd_cells RESET_SLICE] [get_bd_cells axis_subset_conv0] [get_bd_cells v_frmbuf_wr_0] [get_bd_cells v_demosaic_0] [get_bd_cells concat_irq2ps0] [get_bd_cells v_gamma_lut_0] [get_bd_cells $csc_cell] [get_bd_cells vpss_interconnect] {*}$isp_extra_cells
if {[llength $isp0_cells]} {
    group_bd_cells ISP0 {*}$isp0_cells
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

    set_property -dict [list CONFIG.CLK_LANE_IO_LOC {C1} CONFIG.CMN_NUM_LANES {4} CONFIG.CMN_PXL_FORMAT {RAW10} \
        CONFIG.DATA_LANE0_IO_LOC {A2} CONFIG.DATA_LANE1_IO_LOC {B3} CONFIG.DATA_LANE2_IO_LOC {B4} CONFIG.DATA_LANE3_IO_LOC {D4} \
        CONFIG.DPHYRX_BOARD_INTERFACE {som240_1_connector_mipi_csi_ias} CONFIG.DPY_LINE_RATE {1104} CONFIG.HP_IO_BANK_SELECTION {66} \
        CONFIG.SupportLevel {1}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]

    set_property CONFIG.C_CSI_EN_CRC {false} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    set_property CONFIG.C_CSI_EN_ACTIVELANES {false} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    
    set_property -dict [list CONFIG.S_TDATA_NUM_BYTES.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
    set_property -dict [list CONFIG.S_TDEST_WIDTH.VALUE_SRC USER CONFIG.M_HAS_TLAST.VALUE_SRC \
        USER CONFIG.S_HAS_TLAST.VALUE_SRC USER CONFIG.S_TUSER_WIDTH.VALUE_SRC \
        USER CONFIG.M_TUSER_WIDTH.VALUE_SRC USER CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC \
     USER CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
        
    set_property -dict [list CONFIG.M_HAS_TLAST {1} CONFIG.M_TDEST_WIDTH {10} CONFIG.M_TUSER_WIDTH {1} CONFIG.S_HAS_TLAST {1} \
        CONFIG.S_TDEST_WIDTH {10} CONFIG.S_TUSER_WIDTH {1} CONFIG.TDEST_REMAP {tdest[9:0]}] [get_bd_cells ISP/axis_subset_conv0]
    
    set_property -dict [list CONFIG.MAX_DATA_WIDTH {8} CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_demosaic_0]
    set_property -dict [list CONFIG.MAX_DATA_WIDTH {8} CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_gamma_lut_0]
    set_property -dict [list CONFIG.C_MAX_DATA_WIDTH {8} CONFIG.C_SAMPLES_PER_CLK {1} CONFIG.C_MAX_COLS {3840} CONFIG.C_MAX_ROWS {2160}] [get_bd_cells ISP/v_proc_ss_1]
    set_property -dict [list CONFIG.AXIMM_ADDR_WIDTH {64} CONFIG.SAMPLES_PER_CLOCK {1}  CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_frmbuf_wr_0]
    set_property CONFIG.C_COLORSPACE_SUPPORT {2} [get_bd_cells ISP/v_proc_ss_1]
    
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 ISP/xlslice_0
    set_property -dict [list CONFIG.DIN_FROM {6} CONFIG.DIN_TO {6} CONFIG.DIN_WIDTH {95}] [get_bd_cells ISP/xlslice_0]
    connect_bd_net [get_bd_pins ISP/Din] [get_bd_pins ISP/xlslice_0/Din]
    make_bd_pins_external  [get_bd_pins ISP/xlslice_0/Dout]
    set_property name IAS1_RST [get_bd_ports Dout_0]

    # ISP_10BIT: v_demosaic and v_gamma_lut work on the full RAW10 data. The gamma LUT is what
    # spreads the dark codes apart, so the cut to 8 bits moves behind it (axis_subset_conv1 keeps
    # the upper 8 bits of each colour). isp_ccm runs at 10 bits before the gamma LUT; scaler, frame buffer
    # and the Linux media bus formats (RBG888_1X24) stay 8-bit; Linux only needs xlnx,video-width = <10> on
    # the gamma_lut ports.
    if {$::ISP_10BIT} {
        set_property CONFIG.MAX_DATA_WIDTH {10} [get_bd_cells ISP/v_demosaic_0]
        set_property CONFIG.MAX_DATA_WIDTH {10} [get_bd_cells ISP/v_gamma_lut_0]

        create_bd_cell -type ip -vlnv xilinx.com:ip:axis_subset_converter:1.1 ISP/axis_subset_conv1
        delete_bd_objs [get_bd_intf_nets -of_objects [get_bd_intf_pins ISP/v_gamma_lut_0/m_axis_video]]
        connect_bd_intf_net [get_bd_intf_pins ISP/v_gamma_lut_0/m_axis_video] [get_bd_intf_pins ISP/axis_subset_conv1/S_AXIS]
        connect_bd_intf_net [get_bd_intf_pins ISP/axis_subset_conv1/M_AXIS] [get_bd_intf_pins ISP/v_proc_ss_1/s_axis]
        connect_bd_net [get_bd_pins ISP/v_gamma_lut_0/ap_clk] [get_bd_pins ISP/axis_subset_conv1/aclk]
        connect_bd_net [get_bd_pins ISP/v_gamma_lut_0/ap_rst_n] [get_bd_pins ISP/axis_subset_conv1/aresetn]
        set_property -dict [list CONFIG.S_TDATA_NUM_BYTES.VALUE_SRC USER CONFIG.M_TDATA_NUM_BYTES.VALUE_SRC USER] \
            [get_bd_cells ISP/axis_subset_conv1]
    }

    if {$::MODE == "4K-UHD"} {

        if {$::ISP_10BIT} {
            # RAW10, 2 pixels per clock: pixel 0 in [9:0], pixel 1 in [19:10]
            set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {3} CONFIG.M_TDATA_NUM_BYTES {3}] [get_bd_cells ISP/axis_subset_conv0]
            set_property -dict [list CONFIG.TDATA_REMAP {4'b0000,tdata[19:0]}] [get_bd_cells ISP/axis_subset_conv0]
            # RGB 3 x 10 bits per pixel, 2 pixels per clock -> upper 8 bits of each component
            set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {8} CONFIG.M_TDATA_NUM_BYTES {6}] [get_bd_cells ISP/axis_subset_conv1]
            set_property -dict [list CONFIG.TDATA_REMAP \
                {tdata[59:52],tdata[49:42],tdata[39:32],tdata[29:22],tdata[19:12],tdata[9:2]}] [get_bd_cells ISP/axis_subset_conv1]
        } else {
            set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {3} CONFIG.M_TDATA_NUM_BYTES {2}] [get_bd_cells ISP/axis_subset_conv0]
            set_property -dict [list CONFIG.TDATA_REMAP {tdata[19:12],tdata[9:2]}] [get_bd_cells ISP/axis_subset_conv0]
        }
        set_property -dict [list CONFIG.M_TDEST_WIDTH.VALUE_SRC USER] [get_bd_cells ISP/axis_subset_conv0]
        set_property -dict [list CONFIG.M_TDEST_WIDTH {1}] [get_bd_cells ISP/axis_subset_conv0]
        
        set_property CONFIG.C_CSI_FILTER_USERDATATYPE {true} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        set_property CONFIG.CMN_NUM_PIXELS {2} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        # 4096 holds a 13MP RAW10 line several times over; 8192 (cascade of 8 BRAMs in the
        # CSI-2 RX 6.0 line buffer) misses 300 MHz on the -2LV part (WNS -0.33 ns in 2025.2)
        set_property -dict [list CONFIG.CSI_BUF_DEPTH {4096}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        # Demosaic line buffers are MAX_COLS/2 deep. 4224 covers the AR1335's 4208-pixel lines and
        # maps each large buffer to one URAM; 8192 gives 4K-deep RAMB36 cascades that barely meet
        # 300 MHz with 10-bit data.
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK {2} CONFIG.MAX_COLS {4224} CONFIG.MAX_ROWS {4320}] [get_bd_cells ISP/v_demosaic_0]
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK {2} CONFIG.MAX_COLS {4224} CONFIG.MAX_ROWS {4320}] [get_bd_cells ISP/v_gamma_lut_0]
        set_property -dict [list CONFIG.C_SAMPLES_PER_CLK {2} CONFIG.C_MAX_COLS {8192} CONFIG.C_MAX_ROWS {4320}] [get_bd_cells ISP/v_proc_ss_1]
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK {2}  CONFIG.MAX_COLS {8192} CONFIG.MAX_ROWS {4320}] [get_bd_cells ISP/v_frmbuf_wr_0]
        
    } else {

        if {$::ISP_10BIT} {
            set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {2} CONFIG.M_TDATA_NUM_BYTES {2}] [get_bd_cells ISP/axis_subset_conv0]
            set_property -dict [list CONFIG.TDATA_REMAP {6'b000000,tdata[9:0]}] [get_bd_cells ISP/axis_subset_conv0]
            set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {4} CONFIG.M_TDATA_NUM_BYTES {3}] [get_bd_cells ISP/axis_subset_conv1]
            set_property -dict [list CONFIG.TDATA_REMAP {tdata[29:22],tdata[19:12],tdata[9:2]}] [get_bd_cells ISP/axis_subset_conv1]
        } else {
            set_property -dict [list CONFIG.S_TDATA_NUM_BYTES {2} CONFIG.M_TDATA_NUM_BYTES {1}] [get_bd_cells ISP/axis_subset_conv0]
            set_property -dict [list CONFIG.TDATA_REMAP {tdata[9:2]}] [get_bd_cells ISP/axis_subset_conv0]
        }

        set_property CONFIG.C_CSI_FILTER_USERDATATYPE {false} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        set_property -dict [list CONFIG.CSI_BUF_DEPTH {2048}] [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_demosaic_0]
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_gamma_lut_0]
        set_property -dict [list CONFIG.C_SAMPLES_PER_CLK {1} CONFIG.C_MAX_COLS {3840} CONFIG.C_MAX_ROWS {2160}] [get_bd_cells ISP/v_proc_ss_1]
        set_property -dict [list CONFIG.SAMPLES_PER_CLOCK {1} CONFIG.MAX_COLS {3840} CONFIG.MAX_ROWS {2160}] [get_bd_cells ISP/v_frmbuf_wr_0]

    }

}

# DUAL-AR1335: the IAS1 D-PHY uses the PLL of the IAS0 one (same bank 66, see the ISP0 block above). Like both
# receivers in AMD's reference it gets the static PL reset instead of its GPIO (EMIO 0 unused): with the GPIO it
# came out of reset seconds after the shared PLL had locked and never received a packet (KV260, 2026-12-06).
# The D-PHY register interface (CSI-2 RX base + 0x1000: lane states, init_done, error counters) is on in both.
if {$::DUAL_AP1302} {
    set_property CONFIG.SupportLevel {0} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    connect_bd_net [get_bd_pins ISP0/mipi_csi2_rx_subsyst_1/clkoutphy_out] [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/clkoutphy_in]
    connect_bd_net [get_bd_pins ISP0/mipi_csi2_rx_subsyst_1/pll_lock_out] [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/pll_lock_in]
    delete_bd_objs [get_bd_nets -of_objects [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/video_aresetn]]
    connect_bd_net [get_bd_pins ISP/isp_reset/peripheral_aresetn] [get_bd_pins ISP/mipi_csi2_rx_subsyst_0/video_aresetn]
    set_property CONFIG.DPY_EN_REG_IF {true} [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]
    set_property CONFIG.DPY_EN_REG_IF {true} [get_bd_cells ISP0/mipi_csi2_rx_subsyst_1]
    puts "DUAL-AR1335 D-PHY: IAS1 [get_property CONFIG.SupportLevel [get_bd_cells ISP/mipi_csi2_rx_subsyst_0]] \
        ([join [get_bd_pins -quiet ISP/mipi_csi2_rx_subsyst_0/*_in] {, }]),\
        IAS0 [get_property CONFIG.SupportLevel [get_bd_cells ISP0/mipi_csi2_rx_subsyst_1]]"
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

if { ($::CAMERA == "RPI-IMX219") || $::IAS_PIPE} {

    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs iic2cam/S_AXI/Reg] -force
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/mipi_csi2_rx_subsyst_0/csirxss_s_axi/Reg] -force
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_demosaic_0/s_axi_CTRL/Reg] -force
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_frmbuf_wr_0/s_axi_CTRL/Reg] -force
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_gamma_lut_0/s_axi_CTRL/Reg] -force
    if {$::IAS_PIPE} {
        # isp_ccm at the old CSC address (_build_scripts ar1335-ias.dts: isp_ccm@a0030000)
        assign_bd_address -offset 0xA0030000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_ccm_0/s_axi/reg0] -force
    } else {
        assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_proc_ss_0/s_axi_ctrl/Reg] -force
    }
    assign_bd_address -target_address_space /cpu/Data [get_bd_addr_segs ISP/v_proc_ss_1/s_axi_ctrl/Reg] -force
    assign_bd_address -target_address_space /ISP/v_frmbuf_wr_0/Data_m_axi_mm_video [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_LOW] -force
    exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_QSPI] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/Data_m_axi_mm_video]
    exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_HIGH] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/Data_m_axi_mm_video]
    exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/HPC0_LPS_OCM] -target_address_space [get_bd_addr_spaces ISP/v_frmbuf_wr_0/Data_m_axi_mm_video]

    # Fixed addresses for the device tree (_build_scripts ar1335-ias.dts: isp_awb@a0080000, isp_ae@a0090000)
    if {[llength [get_bd_cells -quiet ISP/isp_awb_0]]} {
        assign_bd_address -offset 0xA0080000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_awb_0/s_axi/reg0] -force
        assign_bd_address -offset 0xA0090000 -range 4K -target_address_space /cpu/Data [get_bd_addr_segs ISP/isp_ae_0/s_axi/reg0] -force
    }

    # Second camera (DUAL-AR1335), fixed for the device tree (_build_scripts ar1335-dual.dts):
    # CSI-2 RX 0xB0020000 (HPM1, next to the IAS1 one at 0xB0010000), frame buffer 0xA00A0000, scaler 0xA00C0000
    if {$::DUAL_AP1302} {
        assign_bd_address -offset 0xB0020000 -target_address_space /cpu/Data [get_bd_addr_segs ISP0/mipi_csi2_rx_subsyst_1/csirxss_s_axi/Reg] -force
        assign_bd_address -offset 0xA00A0000 -target_address_space /cpu/Data [get_bd_addr_segs ISP0/v_frmbuf_wr_ias0/s_axi_CTRL/Reg] -force
        assign_bd_address -offset 0xA00C0000 -target_address_space /cpu/Data [get_bd_addr_segs ISP0/v_proc_ss_ias0/s_axi_ctrl/Reg] -force
        assign_bd_address -target_address_space /ISP0/v_frmbuf_wr_ias0/Data_m_axi_mm_video [get_bd_addr_segs cpu/SAXIGP0/HPC0_DDR_LOW] -force
        foreach isp0_seg {HPC0_QSPI HPC0_DDR_HIGH HPC0_LPS_OCM} {
            exclude_bd_addr_seg [get_bd_addr_segs cpu/SAXIGP0/$isp0_seg] -target_address_space [get_bd_addr_spaces ISP0/v_frmbuf_wr_ias0/Data_m_axi_mm_video]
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

save_bd_design

auto_detect_xpm

#update_compile_order -fileset sources_1
#launch_runs impl_1 -to_step write_bitstream -jobs 10

#write_hw_platform -fixed -include_bit -force -file ${ProjectFolder}/NG_UltraZed_IOCC.runs/impl_1/bd_wrapper.xsa
