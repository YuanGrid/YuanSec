set_property PACKAGE_PIN AM25 [get_ports fpga_refclk_200_n]
set_property PACKAGE_PIN AL25 [get_ports fpga_refclk_200_p]

set_property IOSTANDARD LVDS [get_ports fpga_refclk_200_p]
set_property IOSTANDARD LVDS [get_ports fpga_refclk_200_n]

set_property PACKAGE_PIN N27 [get_ports {sfp_tx_dis[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_tx_dis[0]}]
set_property PACKAGE_PIN N28 [get_ports {sfp_rx_los[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_rx_los[0]}]
set_property PACKAGE_PIN M27 [get_ports {sfp_mod_abs[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_mod_abs[0]}]



set_property PACKAGE_PIN E30 [get_ports {sfp_tx_dis[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_tx_dis[1]}]
set_property PACKAGE_PIN F32 [get_ports {sfp_rx_los[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_rx_los[1]}]
set_property PACKAGE_PIN E31 [get_ports {sfp_mod_abs[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_mod_abs[1]}]




set_property PACKAGE_PIN AW24 [get_ports {sfp_tx_dis[2]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_tx_dis[2]}]
set_property PACKAGE_PIN AW26 [get_ports {sfp_rx_los[2]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_rx_los[2]}]
set_property PACKAGE_PIN AV26 [get_ports {sfp_mod_abs[2]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_mod_abs[2]}]




set_property PACKAGE_PIN AJ24 [get_ports {sfp_tx_dis[3]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_tx_dis[3]}]
set_property PACKAGE_PIN AG24 [get_ports {sfp_rx_los[3]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_rx_los[3]}]
set_property PACKAGE_PIN AF23 [get_ports {sfp_mod_abs[3]}]
set_property IOSTANDARD LVCMOS18 [get_ports {sfp_mod_abs[3]}]





set_property PACKAGE_PIN AA6 [get_ports pcie_refclk_n]
set_property PACKAGE_PIN AA7 [get_ports pcie_refclk_p]

set_property PACKAGE_PIN AJ31 [get_ports pcie_rstn]
set_property IOSTANDARD LVCMOS18 [get_ports pcie_rstn]
set_property PULLUP true [get_ports pcie_rstn]


set_property PACKAGE_PIN N34 [get_ports qsfp0_refclk_n]
set_property PACKAGE_PIN N33 [get_ports qsfp0_refclk_p]





set_property PACKAGE_PIN F35 [get_ports qsfp0_txp]
set_property PACKAGE_PIN D35 [get_ports qsfp1_txp]
set_property PACKAGE_PIN C33 [get_ports qsfp2_txp]
set_property PACKAGE_PIN A33 [get_ports qsfp3_txp]

set_property PACKAGE_PIN G38 [get_ports qsfp0_rxp]
set_property PACKAGE_PIN E38 [get_ports qsfp1_rxp]
set_property PACKAGE_PIN C38 [get_ports qsfp2_rxp]
set_property PACKAGE_PIN B36 [get_ports qsfp3_rxp]

set_property -dict {PACKAGE_PIN J28  IOSTANDARD LVCMOS18} [get_ports {qsfp1_act_led[0]}]
set_property -dict {PACKAGE_PIN J29  IOSTANDARD LVCMOS18} [get_ports {qsfp1_act_led[1]}]
set_property -dict {PACKAGE_PIN H32  IOSTANDARD LVCMOS18} [get_ports {qsfp1_act_led[2]}]
set_property -dict {PACKAGE_PIN H33  IOSTANDARD LVCMOS18} [get_ports {qsfp1_link_led[0]}]
set_property -dict {PACKAGE_PIN L27  IOSTANDARD LVCMOS18} [get_ports {qsfp1_link_led[1]}]
set_property -dict {PACKAGE_PIN K28  IOSTANDARD LVCMOS18} [get_ports {qsfp1_link_led[2]}]


set_property -dict {PACKAGE_PIN A30  IOSTANDARD LVCMOS18} [get_ports {qsfp0_link_led[0]}]
set_property -dict {PACKAGE_PIN D30  IOSTANDARD LVCMOS18} [get_ports {qsfp0_link_led[1]}]
set_property -dict {PACKAGE_PIN D31  IOSTANDARD LVCMOS18} [get_ports {qsfp0_link_led[2]}]
set_property -dict {PACKAGE_PIN C29  IOSTANDARD LVCMOS18} [get_ports {qsfp0_act_led[0]}]
set_property -dict {PACKAGE_PIN B29  IOSTANDARD LVCMOS18} [get_ports {qsfp0_act_led[1]}]
set_property -dict {PACKAGE_PIN A28  IOSTANDARD LVCMOS18} [get_ports {qsfp0_act_led[2]}]

set_property -dict {PACKAGE_PIN AU25 IOSTANDARD LVCMOS18} [get_ports {qsfp2_link_led[0]}]
set_property -dict {PACKAGE_PIN AP24 IOSTANDARD LVCMOS18} [get_ports {qsfp2_link_led[1]}]
set_property -dict {PACKAGE_PIN AR24 IOSTANDARD LVCMOS18} [get_ports {qsfp2_link_led[2]}]
set_property -dict {PACKAGE_PIN AR26 IOSTANDARD LVCMOS18} [get_ports {qsfp2_act_led[0]}]
set_property -dict {PACKAGE_PIN AJ23 IOSTANDARD LVCMOS18} [get_ports {qsfp2_act_led[1]}]
set_property -dict {PACKAGE_PIN AN27 IOSTANDARD LVCMOS18} [get_ports {qsfp2_act_led[2]}]

set_property -dict {PACKAGE_PIN AJ26 IOSTANDARD LVCMOS18} [get_ports {qsfp3_act_led[0]}]
set_property -dict {PACKAGE_PIN AJ27 IOSTANDARD LVCMOS18} [get_ports {qsfp3_act_led[1]}]
set_property -dict {PACKAGE_PIN AH24 IOSTANDARD LVCMOS18} [get_ports {qsfp3_act_led[2]}]
set_property -dict {PACKAGE_PIN AG23 IOSTANDARD LVCMOS18} [get_ports {qsfp3_link_led[0]}]
set_property -dict {PACKAGE_PIN AG25 IOSTANDARD LVCMOS18} [get_ports {qsfp3_link_led[1]}]
set_property -dict {PACKAGE_PIN AH26 IOSTANDARD LVCMOS18} [get_ports {qsfp3_link_led[2]}]

set_property -dict {PACKAGE_PIN AF30 IOSTANDARD LVCMOS18} [get_ports {flash_data[4]}]
set_property -dict {PACKAGE_PIN AG30 IOSTANDARD LVCMOS18} [get_ports {flash_data[5]}]
set_property -dict {PACKAGE_PIN AG28 IOSTANDARD LVCMOS18} [get_ports {flash_data[7]}]
set_property -dict {PACKAGE_PIN AF28 IOSTANDARD LVCMOS18} [get_ports {flash_data[6]}]
set_property -dict {PACKAGE_PIN AH31 IOSTANDARD LVCMOS18} [get_ports {flash_data[9]}]
set_property -dict {PACKAGE_PIN AH30 IOSTANDARD LVCMOS18} [get_ports {flash_data[8]}]
set_property -dict {PACKAGE_PIN AH27 IOSTANDARD LVCMOS18} [get_ports {flash_data[11]}]
set_property -dict {PACKAGE_PIN AG27 IOSTANDARD LVCMOS18} [get_ports {flash_data[10]}]
set_property -dict {PACKAGE_PIN AL31 IOSTANDARD LVCMOS18} [get_ports {flash_data[13]}]
set_property -dict {PACKAGE_PIN AK31 IOSTANDARD LVCMOS18} [get_ports {flash_data[12]}]
set_property -dict {PACKAGE_PIN AM29 IOSTANDARD LVCMOS18} [get_ports {flash_data[15]}]
set_property -dict {PACKAGE_PIN AM28 IOSTANDARD LVCMOS18} [get_ports {flash_data[14]}]

set_property -dict {PACKAGE_PIN AK30 IOSTANDARD LVCMOS18} [get_ports {flash_addr[1]}]
set_property -dict {PACKAGE_PIN AK29 IOSTANDARD LVCMOS18} [get_ports {flash_addr[0]}]
set_property -dict {PACKAGE_PIN AL28 IOSTANDARD LVCMOS18} [get_ports {flash_addr[3]}]
set_property -dict {PACKAGE_PIN AK28 IOSTANDARD LVCMOS18} [get_ports {flash_addr[2]}]
set_property -dict {PACKAGE_PIN AM30 IOSTANDARD LVCMOS18} [get_ports {flash_addr[5]}]
set_property -dict {PACKAGE_PIN AL30 IOSTANDARD LVCMOS18} [get_ports {flash_addr[4]}]
set_property -dict {PACKAGE_PIN AM32 IOSTANDARD LVCMOS18} [get_ports {flash_addr[7]}]
set_property -dict {PACKAGE_PIN AL32 IOSTANDARD LVCMOS18} [get_ports {flash_addr[6]}]
set_property -dict {PACKAGE_PIN AP32 IOSTANDARD LVCMOS18} [get_ports {flash_addr[9]}]
set_property -dict {PACKAGE_PIN AP31 IOSTANDARD LVCMOS18} [get_ports {flash_addr[8]}]
set_property -dict {PACKAGE_PIN AN31 IOSTANDARD LVCMOS18} [get_ports {flash_addr[11]}]
set_property -dict {PACKAGE_PIN AN30 IOSTANDARD LVCMOS18} [get_ports {flash_addr[10]}]
set_property -dict {PACKAGE_PIN AP29 IOSTANDARD LVCMOS18} [get_ports {flash_addr[13]}]
set_property -dict {PACKAGE_PIN AN29 IOSTANDARD LVCMOS18} [get_ports {flash_addr[12]}]
set_property -dict {PACKAGE_PIN AN33 IOSTANDARD LVCMOS18} [get_ports {flash_addr[15]}]
set_property -dict {PACKAGE_PIN AN32 IOSTANDARD LVCMOS18} [get_ports {flash_addr[14]}]
set_property -dict {PACKAGE_PIN AR30 IOSTANDARD LVCMOS18} [get_ports {flash_addr[17]}]
set_property -dict {PACKAGE_PIN AR29 IOSTANDARD LVCMOS18} [get_ports {flash_addr[16]}]
set_property -dict {PACKAGE_PIN AR28 IOSTANDARD LVCMOS18} [get_ports {flash_addr[19]}]
set_property -dict {PACKAGE_PIN AP28 IOSTANDARD LVCMOS18} [get_ports {flash_addr[18]}]
set_property -dict {PACKAGE_PIN AT31 IOSTANDARD LVCMOS18} [get_ports {flash_addr[21]}]
set_property -dict {PACKAGE_PIN AR31 IOSTANDARD LVCMOS18} [get_ports {flash_addr[20]}]
set_property -dict {PACKAGE_PIN AW31 IOSTANDARD LVCMOS18} [get_ports {flash_addr[23]}]
set_property -dict {PACKAGE_PIN AV31 IOSTANDARD LVCMOS18} [get_ports {flash_addr[22]}]
set_property -dict {PACKAGE_PIN AU30 IOSTANDARD LVCMOS18} [get_ports {flash_addr[25]}]
set_property -dict {PACKAGE_PIN AT30 IOSTANDARD LVCMOS18} [get_ports {flash_addr[24]}]

set_property -dict {PACKAGE_PIN AV30 IOSTANDARD LVCMOS18} [get_ports flash_we_n]
set_property -dict {PACKAGE_PIN AV29 IOSTANDARD LVCMOS18} [get_ports flash_oe_n]

set_property -dict {PACKAGE_PIN AT23 IOSTANDARD LVCMOS18} [get_ports fan_ctl]

set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property BITSTREAM.CONFIG.USR_ACCESS TIMESTAMP [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 36.4 [current_design]
set_property BITSTREAM.CONFIG.BPI_1ST_READ_CYCLE 4 [current_design]
set_property BITSTREAM.CONFIG.BPI_PAGE_SIZE 8 [current_design]
set_property BITSTREAM.CONFIG.CONFIGFALLBACK ENABLE [current_design]
set_property BITSTREAM.CONFIG.TIMER_CFG 32'h01040280 [current_design]
