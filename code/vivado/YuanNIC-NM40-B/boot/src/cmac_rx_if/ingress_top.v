`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 2025/03/31 16:11:12
// Design Name: 
// Module Name: cmac_rx_interface_top
// Project Name: 
// Target Devices: 
// Tool Versions: 
// Description: 
// 
// Dependencies: 
// 
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
// 
//////////////////////////////////////////////////////////////////////////////////


module cmac_rx_interface_top(

//system signal
	input			cmac_rx0_clk,
	input			cmac_rx1_clk,
	input			reset0,
	input			reset1,


	input            time_cfg_en,
	input[31:0]      cpu_cfg_s,
	input[31:0]      cpu_cfg_min,
	input[31:0]      cpu_cfg_hour,

	input			s_rx0_axis_tvalid,
	input			s_rx0_axis_tlast,
	input           s_rx0_axis_tuser,
	input[511:0]    s_rx0_axis_data,
	input[63:0]     s_rx0_axis_tkeep,
	output			m_rx0_axis_tstart,
	output			m_rx0_axis_tvalid,
	output			m_rx0_axis_tlast,
	output          m_rx0_axis_tuser,
	output[511:0]   m_rx0_axis_data,
	output[5:0]     m_rx0_axis_tkeep,

	input			s_rx1_axis_tvalid,
	input			s_rx1_axis_tlast,
	input           s_rx1_axis_tuser,
	input[511:0]    s_rx1_axis_data,
	input[63:0]     s_rx1_axis_tkeep,
	output			m_rx1_axis_tstart,
	output			m_rx1_axis_tvalid,
	output			m_rx1_axis_tlast,
	output          m_rx1_axis_tuser,
	output[511:0]   m_rx1_axis_data,
	output[5:0]     m_rx1_axis_tkeep	


	
    );

cmac_rx_interface  cmac_rx_interface_inst0(
//system signal
	.cmac_rx_clk                   (cmac_rx0_clk),
	.reset                         (reset0),


	.time_cfg_en                   (),
	.cpu_cfg_s                     (),
	.cpu_cfg_min                   (),
	.cpu_cfg_hour                  (),
//slave rx bus
	.s_rx_axis_tvalid              (s_rx0_axis_tvalid),
	.s_rx_axis_tlast               (s_rx0_axis_tlast),
	.s_rx_axis_tuser               (s_rx0_axis_tuser),
	.s_rx_axis_data                (s_rx0_axis_data),
	.s_rx_axis_tkeep               (s_rx0_axis_tkeep),
	
//master tx bus
	.m_rx_axis_tstart              (),
	.m_rx_axis_tvalid              (m_rx0_axis_tvalid),
	.m_rx_axis_tlast               (m_rx0_axis_tlast),
	.m_rx_axis_tuser               (m_rx0_axis_tuser),
	.m_rx_axis_data                (m_rx0_axis_data),
	.m_rx_axis_tkeep               (m_rx0_axis_tkeep)
    );

cmac_rx_interface  cmac_rx_interface_inst1(
//system signal
	.cmac_rx_clk                   (cmac_rx1_clk),
	.reset                         (reset1),


	.time_cfg_en                   (),
	.cpu_cfg_s                     (),
	.cpu_cfg_min                   (),
	.cpu_cfg_hour                  (),
//slave rx bus
	.s_rx_axis_tvalid              (s_rx1_axis_tvalid),
	.s_rx_axis_tlast               (s_rx1_axis_tlast),
	.s_rx_axis_tuser               (s_rx1_axis_tuser),
	.s_rx_axis_data                (s_rx1_axis_data),
	.s_rx_axis_tkeep               (s_rx1_axis_tkeep),
	
//master tx bus
	.m_rx_axis_tstart              (),
	.m_rx_axis_tvalid              (m_rx1_axis_tvalid),
	.m_rx_axis_tlast               (m_rx1_axis_tlast),
	.m_rx_axis_tuser               (m_rx1_axis_tuser),
	.m_rx_axis_data                (m_rx1_axis_data),
	.m_rx_axis_tkeep               (m_rx1_axis_tkeep)
    );		




	
endmodule
