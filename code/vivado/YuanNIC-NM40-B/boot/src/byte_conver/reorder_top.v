`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 2025/04/01 10:35:53
// Design Name: 
// Module Name: Byte_high_low_conversion_top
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


module Byte_high_low_conversion_top(
//system signal
	input			clk,
	input			reset,
	
//slave rx bus
	input			s_tx0_axis_tvalid,
	input           s_tx0_axis_tstart,
	input			s_tx0_axis_tlast,
	input           s_tx0_axis_tuser,
	input[511:0]    s_tx0_axis_data,
	input[5:0]      s_tx0_axis_tkeep,
	output			m_tx0_axis_tstart,
	output			m_tx0_axis_tvalid,
	output			m_tx0_axis_tlast,
	output          m_tx0_axis_tuser,
	output[511:0]   m_tx0_axis_data,
	output[63:0]    m_tx0_axis_tkeep,
	
	input			s_tx1_axis_tvalid,
	input           s_tx1_axis_tstart,
	input			s_tx1_axis_tlast,
	input           s_tx1_axis_tuser,
	input[511:0]    s_tx1_axis_data,
	input[5:0]      s_tx1_axis_tkeep,
	output			m_tx1_axis_tstart,
	output			m_tx1_axis_tvalid,
	output			m_tx1_axis_tlast,
	output          m_tx1_axis_tuser,
	output[511:0]   m_tx1_axis_data,
	output[63:0]    m_tx1_axis_tkeep
    );

Byte_high_low_conversion Byte_high_low_conversion_inst0(
	.clk                     (clk),
	.reset                   (reset),
	
//slave rx bus
	.s_tx_axis_tvalid        (s_tx0_axis_tvalid),
	.s_tx_axis_tstart        (),
	.s_tx_axis_tlast         (s_tx0_axis_tlast),
	.s_tx_axis_tuser         (s_tx0_axis_tuser),
	.s_tx_axis_data          (s_tx0_axis_data),
	.s_tx_axis_tkeep         (s_tx0_axis_tkeep),
	
//master tx bus
	.m_tx_axis_tstart        (),
	.m_tx_axis_tvalid        (m_tx0_axis_tvalid),
	.m_tx_axis_tlast         (m_tx0_axis_tlast),
	.m_tx_axis_tuser         (m_tx0_axis_tuser),
	.m_tx_axis_data          (m_tx0_axis_data),
	.m_tx_axis_tkeep         (m_tx0_axis_tkeep)
);		

Byte_high_low_conversion Byte_high_low_conversion_inst1(
	.clk                     (clk),
	.reset                   (reset),
	
//slave rx bus
	.s_tx_axis_tvalid        (s_tx1_axis_tvalid),
	.s_tx_axis_tstart        (),
	.s_tx_axis_tlast         (s_tx1_axis_tlast),
	.s_tx_axis_tuser         (s_tx1_axis_tuser),
	.s_tx_axis_data          (s_tx1_axis_data),
	.s_tx_axis_tkeep         (s_tx1_axis_tkeep),
	
//master tx bus
	.m_tx_axis_tstart        (),
	.m_tx_axis_tvalid        (m_tx1_axis_tvalid),
	.m_tx_axis_tlast         (m_tx1_axis_tlast),
	.m_tx_axis_tuser         (m_tx1_axis_tuser),
	.m_tx_axis_data          (m_tx1_axis_data),
	.m_tx_axis_tkeep         (m_tx1_axis_tkeep)
);






endmodule
