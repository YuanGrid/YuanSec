`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 2025/03/31 15:34:58
// Design Name: 
// Module Name: qdma_to_userlogic_fifo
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


module qdma_to_userlogic_fifo(
  input  			axis_aclk,
  input  			s_axis0_tvalid,
  output 			s_axis0_tready,
  input [511:0]		s_axis0_tdata,
  input [63:0]		s_axis0_tkeep,
  input 			s_axis0_tlast,
  input 			m_axis0_aclk,
  output 			m_axis0_tvalid,
  input 			m_axis0_tready,
  output [511:0]	m_axis0_tdata,
  output [63:0]		m_axis0_tkeep,
  output 			m_axis0_tlast,
  
  input  			s_axis1_tvalid,
  output 			s_axis1_tready,
  input [511:0]		s_axis1_tdata,
  input [63:0]		s_axis1_tkeep,
  input 			s_axis1_tlast,
  input 			m_axis1_aclk,
  output 			m_axis1_tvalid,
  input 			m_axis1_tready,
  output [511:0]	m_axis1_tdata,
  output [63:0]		m_axis1_tkeep,
  output 			m_axis1_tlast,

  input  			s_axis2_tvalid,
  output 			s_axis2_tready,
  input [511:0]		s_axis2_tdata,
  input [63:0]		s_axis2_tkeep,
  input 			s_axis2_tlast,
  input 			m_axis2_aclk,
  output 			m_axis2_tvalid,
  input 			m_axis2_tready,
  output [511:0]	m_axis2_tdata,
  output [63:0]		m_axis2_tkeep,
  output 			m_axis2_tlast,  

  input  			s_axis3_tvalid,
  output 			s_axis3_tready,
  input [511:0]		s_axis3_tdata,
  input [63:0]		s_axis3_tkeep,
  input 			s_axis3_tlast,
  input 			m_axis3_aclk,
  output 			m_axis3_tvalid,
  input 			m_axis3_tready,
  output [511:0]	m_axis3_tdata,
  output [63:0]		m_axis3_tkeep,
  output 			m_axis3_tlast
  
    );

axis_data_fifo_0 axis_data_fifo_0 (
  .s_axis_aresetn                        (1'b1),  // input wire s_axis_aresetn
  .s_axis_aclk                           (axis_aclk),        // input wire s_axis_aclk
  .s_axis_tvalid                         (s_axis0_tvalid),    // input wire s_axis_tvalid
  .s_axis_tready                         (s_axis0_tready),    // output wire s_axis_tready
  .s_axis_tdata                          (s_axis0_tdata),      // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                          (s_axis0_tkeep),      // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                          (s_axis0_tlast),      // input wire s_axis_tlast
  .m_axis_aclk                           (m_axis0_aclk),        // input wire m_axis_aclk
  .m_axis_tvalid                         (m_axis0_tvalid),    // output wire m_axis_tvalid
  .m_axis_tready                         (m_axis0_tready),    // input wire m_axis_tready
  .m_axis_tdata                          (m_axis0_tdata),      // output wire [63 : 0] m_axis_tdata
  .m_axis_tkeep                          (m_axis0_tkeep),      // output wire [7 : 0] m_axis_tkeep
  .m_axis_tlast                          (m_axis0_tlast)      // output wire m_axis_tlast
);


axis_data_fifo_0 axis_data_fifo_1 (
  .s_axis_aresetn                        (1'b1),  // input wire s_axis_aresetn
  .s_axis_aclk                           (axis_aclk),        // input wire s_axis_aclk
  .s_axis_tvalid                         (s_axis1_tvalid),    // input wire s_axis_tvalid
  .s_axis_tready                         (s_axis1_tready),    // output wire s_axis_tready
  .s_axis_tdata                          (s_axis1_tdata),      // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                          (s_axis1_tkeep),      // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                          (s_axis1_tlast),      // input wire s_axis_tlast
  .m_axis_aclk                           (m_axis1_aclk),        // input wire m_axis_aclk
  .m_axis_tvalid                         (m_axis1_tvalid),    // output wire m_axis_tvalid
  .m_axis_tready                         (m_axis1_tready),    // input wire m_axis_tready
  .m_axis_tdata                          (m_axis1_tdata),      // output wire [63 : 0] m_axis_tdata
  .m_axis_tkeep                          (m_axis1_tkeep),      // output wire [7 : 0] m_axis_tkeep
  .m_axis_tlast                          (m_axis1_tlast)      // output wire m_axis_tlast
);

axis_data_fifo_0 axis_data_fifo_2 (
  .s_axis_aresetn                        (1'b1),  // input wire s_axis_aresetn
  .s_axis_aclk                           (axis_aclk),        // input wire s_axis_aclk
  .s_axis_tvalid                         (s_axis2_tvalid),    // input wire s_axis_tvalid
  .s_axis_tready                         (s_axis2_tready),    // output wire s_axis_tready
  .s_axis_tdata                          (s_axis2_tdata),      // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                          (s_axis2_tkeep),      // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                          (s_axis2_tlast),      // input wire s_axis_tlast
  .m_axis_aclk                           (m_axis2_aclk),        // input wire m_axis_aclk
  .m_axis_tvalid                         (m_axis2_tvalid),    // output wire m_axis_tvalid
  .m_axis_tready                         (m_axis2_tready),    // input wire m_axis_tready
  .m_axis_tdata                          (m_axis2_tdata),      // output wire [63 : 0] m_axis_tdata
  .m_axis_tkeep                          (m_axis2_tkeep),      // output wire [7 : 0] m_axis_tkeep
  .m_axis_tlast                          (m_axis2_tlast)      // output wire m_axis_tlast
);


axis_data_fifo_0 axis_data_fifo_3 (
  .s_axis_aresetn                        (1'b1),  // input wire s_axis_aresetn
  .s_axis_aclk                           (axis_aclk),        // input wire s_axis_aclk
  .s_axis_tvalid                         (s_axis3_tvalid),    // input wire s_axis_tvalid
  .s_axis_tready                         (s_axis3_tready),    // output wire s_axis_tready
  .s_axis_tdata                          (s_axis3_tdata),      // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                          (s_axis3_tkeep),      // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                          (s_axis3_tlast),      // input wire s_axis_tlast
  .m_axis_aclk                           (m_axis3_aclk),        // input wire m_axis_aclk
  .m_axis_tvalid                         (m_axis3_tvalid),    // output wire m_axis_tvalid
  .m_axis_tready                         (m_axis3_tready),    // input wire m_axis_tready
  .m_axis_tdata                          (m_axis3_tdata),      // output wire [63 : 0] m_axis_tdata
  .m_axis_tkeep                          (m_axis3_tkeep),      // output wire [7 : 0] m_axis_tkeep
  .m_axis_tlast                          (m_axis3_tlast)      // output wire m_axis_tlast
);	
	
endmodule
