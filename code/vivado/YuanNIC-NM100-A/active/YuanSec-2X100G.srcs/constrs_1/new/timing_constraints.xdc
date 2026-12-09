create_clock -period 10.000 -name pcie_refclk_p [get_ports pcie_refclk_p]
set_clock_groups -asynchronous -group [get_clocks pcie_refclk_p -include_generated_clocks]

create_clock -period 5.000 -name fpga_refclk_200_p [get_ports fpga_refclk_200_p]
set_clock_groups -asynchronous -group [get_clocks fpga_refclk_200_p -include_generated_clocks]

# ---- QDMA 用户时钟 <-> CMAC GT 时钟 false_path（Vivado 2026.2 重写，2026-12-04）
# 板卡手册：QSFP0 = GT Quad 128 (cmac_usplus_0, X0Y16~19, channel_container[4])
#                     QSFP1 = GT Quad 127 (cmac_usplus_1, X0Y12~15, channel_container[3])
# 按层级+引脚名查找 GT 时钟，不写死 channel_container 序号和自动生成的时钟名
set qdma_clk  [get_clocks -of_objects [get_pins qdma_subsystem_inst/qdma_wrapper_inst/clk_div_inst/inst/mmcme4_adv_inst/CLKOUT0]]
set cmac0_tx  [get_clocks -of_objects [get_pins -hier -filter {NAME =~ cmac_subsystem_0_inst/* && REF_PIN_NAME == TXOUTCLK && PARENT_CELL =~ *GTYE4_CHANNEL_PRIM_INST}]]
set cmac0_rx  [get_clocks -of_objects [get_pins -hier -filter {NAME =~ cmac_subsystem_0_inst/* && REF_PIN_NAME == RXOUTCLK && PARENT_CELL =~ *GTYE4_CHANNEL_PRIM_INST}]]
set cmac1_tx  [get_clocks -of_objects [get_pins -hier -filter {NAME =~ cmac_subsystem_1_inst/* && REF_PIN_NAME == TXOUTCLK && PARENT_CELL =~ *GTYE4_CHANNEL_PRIM_INST}]]
set cmac1_rx  [get_clocks -of_objects [get_pins -hier -filter {NAME =~ cmac_subsystem_1_inst/* && REF_PIN_NAME == RXOUTCLK && PARENT_CELL =~ *GTYE4_CHANNEL_PRIM_INST}]]
set_false_path -from $qdma_clk -to $cmac1_tx
set_false_path -from $qdma_clk -to $cmac1_rx
set_false_path -from $qdma_clk -to $cmac0_tx
set_false_path -from $qdma_clk -to $cmac0_rx
set_false_path -from $cmac0_tx -to $qdma_clk
set_false_path -from $cmac0_rx -to $qdma_clk
# CMAC1 -> qdma：寄存器接口读 debug_mac* 统计计数器（准静态），2026-12-04 补充
set_false_path -from $cmac1_tx -to $qdma_clk
set_false_path -from $cmac1_rx -to $qdma_clk

# ---- 统计清零寄存器 -> 调试计数器复位（约束原始寄存器，复制出的 _replica 会自动继承）
set_false_path -from [get_pins system_config_inst/scfg_reg_inst/reg_statis_cnt_clear_en_reg/C] -to [get_pins {debug_mac1_tx_axis_tlast_cnt_reg[*]/R}]
set_false_path -from [get_pins system_config_inst/scfg_reg_inst/reg_statis_cnt_clear_en_reg/C] -to [get_pins {debug_mac0_tx_axis_tlast_cnt_reg[*]/R}]

