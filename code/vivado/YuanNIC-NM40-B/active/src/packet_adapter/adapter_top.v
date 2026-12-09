`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 2025/04/01 10:49:59
// Design Name: 
// Module Name: packet_rx_adapter_top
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
module packet_rx_adapter_top (
  input          s_axis_rx0_tvalid,
  input  [511:0] s_axis_rx0_tdata,
  input   [63:0] s_axis_rx0_tkeep,
  input          s_axis_rx0_tlast,
  input          s_axis_rx0_tuser_err,
  output         m_axis_rx0_tvalid,
  output [511:0] m_axis_rx0_tdata,
  output  [63:0] m_axis_rx0_tkeep,
  output         m_axis_rx0_tlast,
  output  [15:0] m_axis_rx0_tuser_size,
  output  [15:0] m_axis_rx0_tuser_src,
  output  [15:0] m_axis_rx0_tuser_dst,
  input          m_axis_rx0_tready,

  input          s_axis_rx1_tvalid,
  input  [511:0] s_axis_rx1_tdata,
  input   [63:0] s_axis_rx1_tkeep,
  input          s_axis_rx1_tlast,
  input          s_axis_rx1_tuser_err,
  output         m_axis_rx1_tvalid,
  output [511:0] m_axis_rx1_tdata,
  output  [63:0] m_axis_rx1_tkeep,
  output         m_axis_rx1_tlast,
  output  [15:0] m_axis_rx1_tuser_size,
  output  [15:0] m_axis_rx1_tuser_src,
  output  [15:0] m_axis_rx1_tuser_dst,
  input          m_axis_rx1_tready,  

  input          s_axis_rx2_tvalid,
  input  [511:0] s_axis_rx2_tdata,
  input   [63:0] s_axis_rx2_tkeep,
  input          s_axis_rx2_tlast,
  input          s_axis_rx2_tuser_err,
  output         m_axis_rx2_tvalid,
  output [511:0] m_axis_rx2_tdata,
  output  [63:0] m_axis_rx2_tkeep,
  output         m_axis_rx2_tlast,
  output  [15:0] m_axis_rx2_tuser_size,
  output  [15:0] m_axis_rx2_tuser_src,
  output  [15:0] m_axis_rx2_tuser_dst,
  input          m_axis_rx2_tready,  

  input          s_axis_rx3_tvalid,
  input  [511:0] s_axis_rx3_tdata,
  input   [63:0] s_axis_rx3_tkeep,
  input          s_axis_rx3_tlast,
  input          s_axis_rx3_tuser_err,
  output         m_axis_rx3_tvalid,
  output [511:0] m_axis_rx3_tdata,
  output  [63:0] m_axis_rx3_tkeep,
  output         m_axis_rx3_tlast,
  output  [15:0] m_axis_rx3_tuser_size,
  output  [15:0] m_axis_rx3_tuser_src,
  output  [15:0] m_axis_rx3_tuser_dst,
  input          m_axis_rx3_tready,  

  input          mod_rstn,
  output         mod_rst_done,

  input          axil_aclk,
  input          axis_aclk,
  input          cmac0_clk,
  input          cmac1_clk,  
  input          cmac2_clk,  
  input          cmac3_clk  
    );
	
    packet_rx_adapter #(
      .CMAC_ID     (0),
      .MIN_PKT_LEN (60),
      .MAX_PKT_LEN (16384)
    ) packet_rx_adapter_0_inst (
      .m_axis_rx_tvalid     (m_axis_rx0_tvalid),
      .m_axis_rx_tdata      (m_axis_rx0_tdata),
      .m_axis_rx_tkeep      (m_axis_rx0_tkeep),
      .m_axis_rx_tlast      (m_axis_rx0_tlast),
      .m_axis_rx_tuser_size (m_axis_rx0_tuser_size),
      .m_axis_rx_tuser_src  (m_axis_rx0_tuser_src),
      .m_axis_rx_tuser_dst  (m_axis_rx0_tuser_dst),
      .m_axis_rx_tready     (m_axis_rx0_tready),

      .s_axis_rx_tvalid     (s_axis_rx0_tvalid),
      .s_axis_rx_tdata      (s_axis_rx0_tdata),
      .s_axis_rx_tkeep      (s_axis_rx0_tkeep),
      .s_axis_rx_tlast      (s_axis_rx0_tlast),
      .s_axis_rx_tuser_err  (s_axis_rx0_tuser_err),

	  	  
      .mod_rstn             (mod_rstn),
      .mod_rst_done         (mod_rst_done),

      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
      .cmac_clk             (cmac0_clk)
    );

    packet_rx_adapter #(
      .CMAC_ID     (1),
      .MIN_PKT_LEN (60),
      .MAX_PKT_LEN (16384)
    ) packet_rx_adapter_1_inst (
      .m_axis_rx_tvalid     (m_axis_rx1_tvalid),
      .m_axis_rx_tdata      (m_axis_rx1_tdata),
      .m_axis_rx_tkeep      (m_axis_rx1_tkeep),
      .m_axis_rx_tlast      (m_axis_rx1_tlast),
      .m_axis_rx_tuser_size (m_axis_rx1_tuser_size),
      .m_axis_rx_tuser_src  (m_axis_rx1_tuser_src),
      .m_axis_rx_tuser_dst  (m_axis_rx1_tuser_dst),
      .m_axis_rx_tready     (m_axis_rx1_tready),

      .s_axis_rx_tvalid     (s_axis_rx1_tvalid),
      .s_axis_rx_tdata      (s_axis_rx1_tdata),
      .s_axis_rx_tkeep      (s_axis_rx1_tkeep),
      .s_axis_rx_tlast      (s_axis_rx1_tlast),
      .s_axis_rx_tuser_err  (s_axis_rx1_tuser_err),

	  	  
      .mod_rstn             (mod_rstn),
      .mod_rst_done         (),

      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
      .cmac_clk             (cmac1_clk)
    );	
	
    packet_rx_adapter #(
      .CMAC_ID     (2),
      .MIN_PKT_LEN (60),
      .MAX_PKT_LEN (16384)
    ) packet_rx_adapter_2_inst (
      .m_axis_rx_tvalid     (m_axis_rx2_tvalid),
      .m_axis_rx_tdata      (m_axis_rx2_tdata),
      .m_axis_rx_tkeep      (m_axis_rx2_tkeep),
      .m_axis_rx_tlast      (m_axis_rx2_tlast),
      .m_axis_rx_tuser_size (m_axis_rx2_tuser_size),
      .m_axis_rx_tuser_src  (m_axis_rx2_tuser_src),
      .m_axis_rx_tuser_dst  (m_axis_rx2_tuser_dst),
      .m_axis_rx_tready     (m_axis_rx2_tready),

      .s_axis_rx_tvalid     (s_axis_rx2_tvalid),
      .s_axis_rx_tdata      (s_axis_rx2_tdata),
      .s_axis_rx_tkeep      (s_axis_rx2_tkeep),
      .s_axis_rx_tlast      (s_axis_rx2_tlast),
      .s_axis_rx_tuser_err  (s_axis_rx2_tuser_err),

	  	  
      .mod_rstn             (mod_rstn),
      .mod_rst_done         (),

      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
      .cmac_clk             (cmac2_clk)
    );	

    packet_rx_adapter #(
      .CMAC_ID     (3),
      .MIN_PKT_LEN (60),
      .MAX_PKT_LEN (16384)
    ) packet_rx_adapter_3_inst (
      .m_axis_rx_tvalid     (m_axis_rx3_tvalid),
      .m_axis_rx_tdata      (m_axis_rx3_tdata),
      .m_axis_rx_tkeep      (m_axis_rx3_tkeep),
      .m_axis_rx_tlast      (m_axis_rx3_tlast),
      .m_axis_rx_tuser_size (m_axis_rx3_tuser_size),
      .m_axis_rx_tuser_src  (m_axis_rx3_tuser_src),
      .m_axis_rx_tuser_dst  (m_axis_rx3_tuser_dst),
      .m_axis_rx_tready     (m_axis_rx3_tready),

      .s_axis_rx_tvalid     (s_axis_rx3_tvalid),
      .s_axis_rx_tdata      (s_axis_rx3_tdata),
      .s_axis_rx_tkeep      (s_axis_rx3_tkeep),
      .s_axis_rx_tlast      (s_axis_rx3_tlast),
      .s_axis_rx_tuser_err  (s_axis_rx3_tuser_err),

	  	  
      .mod_rstn             (mod_rstn),
      .mod_rst_done         (),

      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
      .cmac_clk             (cmac3_clk)
    );		
	
endmodule
