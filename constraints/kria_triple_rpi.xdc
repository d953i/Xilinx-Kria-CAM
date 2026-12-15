# Xilinx design constraints (XDC) file for Kria KV Carrier Card - Rev 1
#
# Third camera of the TRIPLE-CAM design: IMX519 on the Raspberry Pi connector (J9), added to kria_ias1_ar1335.xdc
# (camera I2C, IAS1) and kria_ias0_ap1302.xdc (IAS0).

# RPi camera power enable (carrier RPI_PWR_EN), from EMIO GPIO 14
set_property PACKAGE_PIN F11 [get_ports "RPI_PWR_EN[0]"]
set_property IOSTANDARD LVCMOS33 [get_ports "RPI_PWR_EN[0]"]
set_property SLEW SLOW [get_ports "RPI_PWR_EN[0]"]
set_property DRIVE 4   [get_ports "RPI_PWR_EN[0]"]

# RPi MIPI CSI: clock D7/D6, lane 0 E5/D5, lane 1 G6/F6 (bank 66, byte group T2L); the D-PHY IP places them
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_rpi_data_p[1]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_rpi_data_n[1]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_rpi_data_p[0]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_rpi_data_n[0]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_rpi_clk_p"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_rpi_clk_n"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_rpi_clk_n"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_rpi_clk_p"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_rpi_data_n[0]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_rpi_data_p[0]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_rpi_data_n[1]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_rpi_data_p[1]"]
