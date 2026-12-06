# Xilinx design constraints (XDC) file for Kria KV Carrier Card - Rev 1
#
# Second camera of the DUAL-AR1335 design: AR1335 behind the AP1302 ISP on IAS0, added to
# kria_ias1_ar1335.xdc (camera I2C, IAS1). Same pins as kria_isp_ar1335.xdc (ISP-AR1335 variant).

set_property -dict {PACKAGE_PIN J11 IOSTANDARD LVCMOS33} [get_ports "IAS0_RST[0]"]
set_property -dict {PACKAGE_PIN J10 IOSTANDARD LVCMOS33} [get_ports "IAS0_STDBY[0]"]

# IAS0 MIPI CSI (lane locations from the board interface som240_1_connector_mipi_csi_isp)
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_p[3]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_n[3]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_p[2]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_n[2]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_p[1]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_n[1]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_p[0]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_data_n[0]"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_clk_p"]
set_property IOSTANDARD  MIPI_DPHY_DCI [get_ports "mipi_phy_if_ias0_clk_n"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_clk_n"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_clk_p"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_n[0]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_p[0]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_n[1]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_p[1]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_n[2]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_p[2]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_n[3]"]
set_property DIFF_TERM_ADV TERM_100 [get_ports "mipi_phy_if_ias0_data_p[3]"]
