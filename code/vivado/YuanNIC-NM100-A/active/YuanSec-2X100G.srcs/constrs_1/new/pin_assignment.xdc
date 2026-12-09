#For rev-B boards
set_property PACKAGE_PIN AA6 [get_ports pcie_refclk_n]
set_property PACKAGE_PIN AA7 [get_ports pcie_refclk_p]

set_property PACKAGE_PIN AM25 [get_ports fpga_refclk_200_n]
set_property PACKAGE_PIN AL25 [get_ports fpga_refclk_200_p]

set_property IOSTANDARD LVDS [get_ports fpga_refclk_200_p]
set_property IOSTANDARD LVDS [get_ports fpga_refclk_200_n]

set_property PACKAGE_PIN AJ31 [get_ports pcie_rstn]
set_property IOSTANDARD LVCMOS18 [get_ports pcie_rstn]
set_property PULLUP true [get_ports pcie_rstn]

#set num_ports [llength [get_ports qsfp_refclk_p]]
#if {$num_ports >= 1} {
set_property PACKAGE_PIN N34 [get_ports qsfp0_refclk_n]
set_property PACKAGE_PIN N33 [get_ports qsfp0_refclk_p]
#}
#if {$num_ports >= 2} {
#    set_property PACKAGE_PIN D33 [get_ports qsfp_refclk_n[1]]
#    set_property PACKAGE_PIN D32 [get_ports qsfp_refclk_p[1]]
#}


set_property PACKAGE_PIN B29 [get_ports qsfp0_restl]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp0_restl]
set_property PACKAGE_PIN D30 [get_ports qsfp0_lpmode]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp0_lpmode]
set_property PACKAGE_PIN F29 [get_ports qsfp0_modsell]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp0_modsell]
set_property PACKAGE_PIN C29 [get_ports qsfp0_intl]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp0_intl]

set_property PACKAGE_PIN B31 [get_ports qsfp1_restl]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp1_restl]
set_property PACKAGE_PIN D31 [get_ports qsfp1_lpmode]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp1_lpmode]
set_property PACKAGE_PIN F33 [get_ports qsfp1_modsell]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp1_modsell]
set_property PACKAGE_PIN C31 [get_ports qsfp1_intl]
set_property IOSTANDARD LVCMOS18 [get_ports qsfp1_intl]


#set_property PACKAGE_PIN G16 [get_ports refclk_100_p]
#set_property PACKAGE_PIN G15 [get_ports refclk_100_n]


set_property PACKAGE_PIN U34 [get_ports qsfp1_refclk_n]
set_property PACKAGE_PIN U33 [get_ports qsfp1_refclk_p]


set_property PACKAGE_PIN G39 [get_ports {qsfp0_rxn[0]}]
set_property PACKAGE_PIN E39 [get_ports {qsfp0_rxn[1]}]
set_property PACKAGE_PIN C39 [get_ports {qsfp0_rxn[2]}]
set_property PACKAGE_PIN B37 [get_ports {qsfp0_rxn[3]}]


set_property PACKAGE_PIN R39 [get_ports {qsfp1_rxn[0]}]
set_property PACKAGE_PIN N39 [get_ports {qsfp1_rxn[1]}]
set_property PACKAGE_PIN L39 [get_ports {qsfp1_rxn[2]}]
set_property PACKAGE_PIN J39 [get_ports {qsfp1_rxn[3]}]

set_property PACKAGE_PIN N27 [get_ports {qsfp0_link_led[0]}]
set_property PACKAGE_PIN M27 [get_ports {qsfp0_link_led[1]}]
set_property PACKAGE_PIN N28 [get_ports {qsfp0_link_led[2]}]
set_property PACKAGE_PIN N29 [get_ports {qsfp0_act_led[0]}]
set_property PACKAGE_PIN H28 [get_ports {qsfp0_act_led[1]}]
set_property PACKAGE_PIN H29 [get_ports {qsfp0_act_led[2]}]

set_property PACKAGE_PIN J28 [get_ports {qsfp1_link_led[0]}]
set_property PACKAGE_PIN J29 [get_ports {qsfp1_link_led[1]}]
set_property PACKAGE_PIN H32 [get_ports {qsfp1_link_led[2]}]
set_property PACKAGE_PIN H33 [get_ports {qsfp1_act_led[0]}]
set_property PACKAGE_PIN L27 [get_ports {qsfp1_act_led[1]}]
set_property PACKAGE_PIN K28 [get_ports {qsfp1_act_led[2]}]


set_property IOSTANDARD LVCMOS18 [get_ports {qsfp0_link_led[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp0_link_led[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp0_link_led[2]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp0_act_led[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp0_act_led[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp0_act_led[2]}]

set_property IOSTANDARD LVCMOS18 [get_ports {qsfp1_link_led[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp1_link_led[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp1_link_led[2]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp1_act_led[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp1_act_led[1]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp1_act_led[2]}]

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
set_property BITSTREAM.CONFIG.CONFIGRATE 21.3 [current_design]
set_property BITSTREAM.CONFIG.BPI_1ST_READ_CYCLE 4 [current_design]
set_property BITSTREAM.CONFIG.BPI_PAGE_SIZE 8 [current_design]
set_property BITSTREAM.CONFIG.CONFIGFALLBACK ENABLE [current_design]
set_property BITSTREAM.CONFIG.TIMER_CFG 32'h01040280 [current_design]




