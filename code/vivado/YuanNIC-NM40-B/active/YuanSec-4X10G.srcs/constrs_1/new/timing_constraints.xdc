set_property strategy Performance [get_runs synth_1]
set_property strategy Performance_Explore [get_runs impl_1]

create_clock -period 10.000 -name pcie_refclk_p [get_ports pcie_refclk_p]

create_clock -period 5.000 -name fpga_refclk_200_p [get_ports fpga_refclk_200_p]

# 2026-11-17: 三个参考时钟源物理上互相独立（200M 板载 / 100M PCIe / 156.25M QSFP），
# 跨它们之间的只有三类信号：
#   1) system_config 的软件配置寄存器（写完不变，准静态）
#   2) time_stamp 的 gray 码同步器（本身就是为跨时钟设计的）
#   3) 25G 核的 pause/stat 状态位（软件慢速轮询）
# 原来只用 -include_generated_clocks 建组，它沿 MMCM 生成关系追溯，但
# axis_aclk / clk_out1_qdma_subsystem_clk_div_1 / rxoutclk_out[*] 是经 GT
# 输出的，Vivado 不认为是 generated clock，因此一直没被归入异步组，
# 跨域路径被当同步路径分析，产生约 140 个假失败端点。
# 2026-12-07: 原来按时钟名正则分组，有两个错：
#   - 写的是 clk_out1_qdma_subsystem_clk_div_1，实际名字没有 _1，AXI-Lite 时钟没进组，
#     mac_pause_enable / ctl_tx_pause_req 配置寄存器 -> xxv_ethernet GT 时钟的路径被当同步分析，
#     release WNS=-0.025（0017）；
#   - ^txoutclk_out.* 把 PCIe GT 的 txoutclk_out[0]_4 也拉进以太网组，PCIe IP 内部
#     txoutclk_out[0]_4 <-> axis_aclk/pipe_clk 约 3400 条真实同步路径被忽略。
# 现在按时钟源所在层级分组，不依赖 Vivado 的自动编号。在 0017 布线 checkpoint 上验证过：
# 43 个时钟每个恰好属于一组。新增时钟源（加速引擎等）要检查归组。
set_clock_groups -asynchronous \
  -group [get_clocks -filter {NAME == fpga_refclk_200_p || NAME =~ clk_out*_clk_wiz_0 || NAME =~ clkfbout*_clk_wiz_0}] \
  -group [get_clocks -filter {NAME == pcie_refclk_p || SOURCE_PINS =~ qdma_subsystem_inst/*}] \
  -group [get_clocks -filter {NAME =~ qsfp*_refclk_p || SOURCE_PINS =~ xxv_ethernet_0/*}]


set_false_path -from [get_cells statis_cnt_clear_en*]
set_false_path -from [get_cells debug_mac0_rx_axis_tlast_cnt*]
set_false_path -from [get_cells debug_mac1_rx_axis_tlast_cnt*]
set_false_path -from [get_cells debug_mac2_rx_axis_tlast_cnt*]
set_false_path -from [get_cells debug_mac3_rx_axis_tlast_cnt*]
set_false_path -from [get_cells debug_mac0_tx_axis_tlast_cnt*]
set_false_path -from [get_cells debug_mac1_tx_axis_tlast_cnt*]
set_false_path -from [get_cells debug_mac2_tx_axis_tlast_cnt*]
set_false_path -from [get_cells debug_mac3_tx_axis_tlast_cnt*]


