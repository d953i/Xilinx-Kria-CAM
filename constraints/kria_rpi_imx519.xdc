# Xilinx design constraints (XDC) file for Kria KV Carrier Card - Rev 1
# RPI-IMX519: the raw pipeline (create_project.tcl, IAS_PIPE) on the Raspberry Pi camera connector (J9)

set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.PUDC_B Pulldown [current_design]

# Camera I2C (mux PCA9546 0x74; the RPi camera is on channel 2), as kria_ias1_ar1335.xdc
set_property PACKAGE_PIN F10 [get_ports {IIC_CAM_sda_io}]     ;# Bank  45 VCCO - som240_1_b13 - IO_L5N_HDGC_45 (som240_1_d17)
set_property PACKAGE_PIN G11 [get_ports {IIC_CAM_scl_io}]     ;# Bank  45 VCCO - som240_1_b13 - IO_L5P_HDGC_45 (som240_1_d16)
set_property IOSTANDARD LVCMOS33 [get_ports {IIC_CAM_sda_io}] ;# Net name HDA01 (som240_1_d17)
set_property IOSTANDARD LVCMOS33 [get_ports {IIC_CAM_scl_io}] ;# Net name HDA00_CC (som240_1_d16)
set_property SLEW SLOW [get_ports {IIC_CAM_sda_io}]
set_property SLEW SLOW [get_ports {IIC_CAM_scl_io}]
set_property DRIVE 4   [get_ports {IIC_CAM_sda_io}]
set_property DRIVE 4   [get_ports {IIC_CAM_scl_io}]

# Camera I2C is asynchronous (open drain), sampled by AXI IIC through its synchronizers: do not time the paths
# through the bidirectional pads.
set_false_path -through [get_ports {IIC_CAM_scl_io IIC_CAM_sda_io}]

# RPi camera power enable (carrier RPI_PWR_EN, as kria_rpi_imx219.xdc), from EMIO GPIO 6
set_property PACKAGE_PIN F11 [get_ports "RPI_PWR_EN[0]"]
set_property IOSTANDARD LVCMOS33 [get_ports "RPI_PWR_EN[0]"]
set_property SLEW SLOW [get_ports "RPI_PWR_EN[0]"]
set_property DRIVE 4   [get_ports "RPI_PWR_EN[0]"]

# RPi MIPI CSI: clock D7/D6, lane 0 E5/D5, lane 1 G6/F6 (bank 66, byte group T2L); the D-PHY IP places them
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_0_data_p[1]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_0_data_n[1]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_0_data_p[0]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_0_data_n[0]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_0_clk_p"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_0_clk_n"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_0_clk_n"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_0_clk_p"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_0_data_n[0]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_0_data_p[0]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_0_data_n[1]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_0_data_p[1]"]
