`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 2025/03/31 16:02:15
// Design Name: 
// Module Name: axis_dwidth_converter_64_512_top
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


module axis_dwidth_converter_64_512_top(
  input 			aclk0,
  input 			aresetn0,
  input 			s_axis0_tvalid,
  output 			s_axis0_tready,
  input [63:0]		s_axis0_tdata,
  input [7:0]		s_axis0_tkeep,
  input 			s_axis0_tlast,
  input [0:0]		s_axis0_tid,
  output 			m_axis0_tvalid,
  input 			m_axis0_tready,
  output [511:0]	m_axis0_tdata,
  output [63:0]		m_axis0_tkeep,
  output 			m_axis0_tlast,
  output [0:0]		m_axis0_tid,
  
  input 			aclk1,
  input 			aresetn1,
  input 			s_axis1_tvalid,
  output 			s_axis1_tready,
  input [63:0]		s_axis1_tdata,
  input [7:0]		s_axis1_tkeep,
  input 			s_axis1_tlast,
  input [0:0]		s_axis1_tid,
  output 			m_axis1_tvalid,
  input 			m_axis1_tready,
  output [511:0]	m_axis1_tdata,
  output [63:0]		m_axis1_tkeep,
  output 			m_axis1_tlast,
  output [0:0]		m_axis1_tid,

  input 			aclk2,
  input 			aresetn2,
  input 			s_axis2_tvalid,
  output 			s_axis2_tready,
  input [63:0]		s_axis2_tdata,
  input [7:0]		s_axis2_tkeep,
  input 			s_axis2_tlast,
  input [0:0]		s_axis2_tid,
  output 			m_axis2_tvalid,
  input 			m_axis2_tready,
  output [511:0]	m_axis2_tdata,
  output [63:0]		m_axis2_tkeep,
  output 			m_axis2_tlast,
  output [0:0]		m_axis2_tid,  

  input 			aclk3,
  input 			aresetn3,
  input 			s_axis3_tvalid,
  output 			s_axis3_tready,
  input [63:0]		s_axis3_tdata,
  input [7:0]		s_axis3_tkeep,
  input 			s_axis3_tlast,
  input [0:0]		s_axis3_tid,
  output 			m_axis3_tvalid,
  input 			m_axis3_tready,
  output [511:0]	m_axis3_tdata,
  output [63:0]		m_axis3_tkeep,
  output 			m_axis3_tlast,
  output [0:0]		m_axis3_tid  
    );
	
axis_dwidth_converter_64_512 axis_dwidth_converter_64_512 (
  .aclk                                           (aclk0),                    // input wire aclk
  .aresetn                                        (aresetn0),              // input wire aresetn
  .s_axis_tvalid                                  (s_axis0_tvalid),  // input wire s_axis_tvalid
  .s_axis_tid                                     (s_axis0_tid),
  .s_axis_tready                                  (),  // output wire s_axis_tready
  .s_axis_tdata                                   (s_axis0_tdata),    // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                                   (s_axis0_tkeep),    // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                                   (s_axis0_tlast),    // input wire s_axis_tlast
  .m_axis_tvalid                                  (m_axis0_tvalid),  // output wire m_axis_tvalid
  .m_axis_tid                                     (m_axis0_tid),
  .m_axis_tready                                  (1'b1),  // input wire m_axis_tready
  .m_axis_tdata                                   (m_axis0_tdata),    // output wire [511 : 0] m_axis_tdata
  .m_axis_tkeep                                   (m_axis0_tkeep),    // output wire [63 : 0] m_axis_tkeep
  .m_axis_tlast                                   (m_axis0_tlast)    // output wire m_axis_tlast
);

axis_dwidth_converter_64_512 axis_dwidth_converter_64_512_inst1 (
  .aclk                                           (aclk1),                    // input wire aclk
  .aresetn                                        (aresetn1),              // input wire aresetn
  .s_axis_tvalid                                  (s_axis1_tvalid),  // input wire s_axis_tvalid
  .s_axis_tid                                     (s_axis1_tid),
  .s_axis_tready                                  (),  // output wire s_axis_tready
  .s_axis_tdata                                   (s_axis1_tdata),    // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                                   (s_axis1_tkeep),    // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                                   (s_axis1_tlast),    // input wire s_axis_tlast
  .m_axis_tvalid                                  (m_axis1_tvalid),  // output wire m_axis_tvalid
  .m_axis_tid                                     (m_axis1_tid),
  .m_axis_tready                                  (1'b1),  // input wire m_axis_tready
  .m_axis_tdata                                   (m_axis1_tdata),    // output wire [511 : 0] m_axis_tdata
  .m_axis_tkeep                                   (m_axis1_tkeep),    // output wire [63 : 0] m_axis_tkeep
  .m_axis_tlast                                   (m_axis1_tlast)    // output wire m_axis_tlast
);

axis_dwidth_converter_64_512 axis_dwidth_converter_64_512_inst2 (
  .aclk                                           (aclk2),                    // input wire aclk
  .aresetn                                        (aresetn2),              // input wire aresetn
  .s_axis_tvalid                                  (s_axis2_tvalid),  // input wire s_axis_tvalid
  .s_axis_tid                                     (s_axis2_tid),
  .s_axis_tready                                  (),  // output wire s_axis_tready
  .s_axis_tdata                                   (s_axis2_tdata),    // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                                   (s_axis2_tkeep),    // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                                   (s_axis2_tlast),    // input wire s_axis_tlast
  .m_axis_tvalid                                  (m_axis2_tvalid),  // output wire m_axis_tvalid
  .m_axis_tid                                     (m_axis2_tid),
  .m_axis_tready                                  (1'b1),  // input wire m_axis_tready
  .m_axis_tdata                                   (m_axis2_tdata),    // output wire [511 : 0] m_axis_tdata
  .m_axis_tkeep                                   (m_axis2_tkeep),    // output wire [63 : 0] m_axis_tkeep
  .m_axis_tlast                                   (m_axis2_tlast)    // output wire m_axis_tlast
);

axis_dwidth_converter_64_512 axis_dwidth_converter_64_512_inst3 (
  .aclk                                           (aclk3),                    // input wire aclk
  .aresetn                                        (aresetn3),              // input wire aresetn
  .s_axis_tvalid                                  (s_axis3_tvalid),  // input wire s_axis_tvalid
  .s_axis_tid                                     (s_axis3_tid),
  .s_axis_tready                                  (),  // output wire s_axis_tready
  .s_axis_tdata                                   (s_axis3_tdata),    // input wire [63 : 0] s_axis_tdata
  .s_axis_tkeep                                   (s_axis3_tkeep),    // input wire [7 : 0] s_axis_tkeep
  .s_axis_tlast                                   (s_axis3_tlast),    // input wire s_axis_tlast
  .m_axis_tvalid                                  (m_axis3_tvalid),  // output wire m_axis_tvalid
  .m_axis_tid                                     (m_axis3_tid),
  .m_axis_tready                                  (1'b1),  // input wire m_axis_tready
  .m_axis_tdata                                   (m_axis3_tdata),    // output wire [511 : 0] m_axis_tdata
  .m_axis_tkeep                                   (m_axis3_tkeep),    // output wire [63 : 0] m_axis_tkeep
  .m_axis_tlast                                   (m_axis3_tlast)    // output wire m_axis_tlast
);
	
endmodule
