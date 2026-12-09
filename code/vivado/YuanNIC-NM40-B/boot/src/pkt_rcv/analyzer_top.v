`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 2025/03/31 16:28:41
// Design Name: 
// Module Name: rx_pkt_rcv_top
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


module rx_pkt_rcv_top(
  input    [3:0]  s_axil_awvalid,
  input   [127:0] s_axil_awaddr,
  output   [3:0]  s_axil_awready,
  input    [3:0]  s_axil_wvalid,
  input   [127:0] s_axil_wdata,
  output   [3:0]  s_axil_wready,
  output   [3:0]  s_axil_bvalid,
  output   [7:0]  s_axil_bresp,
  input    [3:0]  s_axil_bready,
  input    [3:0]  s_axil_arvalid,
  input   [127:0] s_axil_araddr,
  output   [3:0]  s_axil_arready,
  output   [3:0]  s_axil_rvalid,
  output  [127:0] s_axil_rdata,
  output   [7:0]  s_axil_rresp,
  input    [3:0]  s_axil_rready,
  
  input          s_axis_rx0_tvalid,
  input  [511:0] s_axis_rx0_tdata,
  input   [5:0]  s_axis_rx0_tkeep,
  input          s_axis_rx0_tlast,
  input          s_axis_rx0_tuser_err,
  output         m_axis_rx0_tvalid,
  output [511:0] m_axis_rx0_tdata,
  output  [5:0]  m_axis_rx0_tkeep,
  output         m_axis_rx0_tlast,
  output         m_axis_rx0_tuser_err,

  input          s_axis_rx1_tvalid,
  input  [511:0] s_axis_rx1_tdata,
  input   [5:0]  s_axis_rx1_tkeep,
  input          s_axis_rx1_tlast,
  input          s_axis_rx1_tuser_err,
  output         m_axis_rx1_tvalid,
  output [511:0] m_axis_rx1_tdata,
  output  [5:0]  m_axis_rx1_tkeep,
  output         m_axis_rx1_tlast,
  output         m_axis_rx1_tuser_err,  


  
  input          link_up0,
  input          link_up1,

  
   output [10:0]  arp_icmp_qid0, 
   output [10:0]  arp_icmp_qid1, 

            
  input          mod_rstn,
  output         mod_rst_done,
  input   [63:0] time_stamp, 
  input          axis_aclk,
  input          axil_aclk,
  input          cmac0_clk,
  input          cmac1_clk
    );
	
	
    rx_pkt_rcv  #(
      .CMAC_ID     (0)
    ) rx_pkt_rec_0_inst(
      .s_axil_awvalid       (s_axil_awvalid[0]),
      .s_axil_awaddr        (s_axil_awaddr[31:0]), 
      .s_axil_awready       (s_axil_awready[0]),
      .s_axil_wvalid        (s_axil_wvalid[0]),
      .s_axil_wdata         (s_axil_wdata[31:0]),
      .s_axil_wready        (s_axil_wready[0]),
      .s_axil_bvalid        (s_axil_bvalid[0]),
      .s_axil_bresp         (s_axil_bresp[1:0]),
      .s_axil_bready        (s_axil_bready[0]),
      .s_axil_arvalid       (s_axil_arvalid[0]),
      .s_axil_araddr        (s_axil_araddr[31:0]), 
      .s_axil_arready       (s_axil_arready[0]),
      .s_axil_rvalid        (s_axil_rvalid[0]),
      .s_axil_rdata         (s_axil_rdata[31:0]),  
      .s_axil_rresp         (s_axil_rresp[1:0]),  
      .s_axil_rready        (s_axil_rready[0]),   

      .s_axis_rx_tvalid     (s_axis_rx0_tvalid),
      .s_axis_rx_tdata      (s_axis_rx0_tdata),
      .s_axis_rx_tkeep      (s_axis_rx0_tkeep),
      .s_axis_rx_tlast      (s_axis_rx0_tlast),
      .s_axis_rx_tuser_err  (s_axis_rx0_tuser_err),

      .m_axis_rx_tvalid     (m_axis_rx0_tvalid),
      .m_axis_rx_tdata      (m_axis_rx0_tdata),
      .m_axis_rx_tkeep      (m_axis_rx0_tkeep),
      .m_axis_rx_tlast      (m_axis_rx0_tlast),
      .m_axis_rx_tuser_err  (m_axis_rx0_tuser_err),
      
      .time_stamp           (time_stamp),
      .arp_icmp_qid        (arp_icmp_qid0),
      .link_up              (link_up0),
      .cmac_clk             (cmac0_clk),
      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
	  .mod_rstn             (mod_rstn),
      .mod_rst_done         ()
    );

    rx_pkt_rcv  #(
      .CMAC_ID     (1)
    ) rx_pkt_rec_1_inst(
      .s_axil_awvalid       (s_axil_awvalid[1]),   
      .s_axil_awaddr        (s_axil_awaddr[63:32]), 
      .s_axil_awready       (s_axil_awready[1]),   
      .s_axil_wvalid        (s_axil_wvalid[1]),    
      .s_axil_wdata         (s_axil_wdata[63:32]),  
      .s_axil_wready        (s_axil_wready[1]),    
      .s_axil_bvalid        (s_axil_bvalid[1]),    
      .s_axil_bresp         (s_axil_bresp[3:2]),   
      .s_axil_bready        (s_axil_bready[1]),    
      .s_axil_arvalid       (s_axil_arvalid[1]),   
      .s_axil_araddr        (s_axil_araddr[63:32]), 
      .s_axil_arready       (s_axil_arready[1]),   
      .s_axil_rvalid        (s_axil_rvalid[1]),    
      .s_axil_rdata         (s_axil_rdata[63:32]),  
      .s_axil_rresp         (s_axil_rresp[3:2]),   
      .s_axil_rready        (s_axil_rready[1]),   

      .s_axis_rx_tvalid     (s_axis_rx1_tvalid),
      .s_axis_rx_tdata      (s_axis_rx1_tdata),
      .s_axis_rx_tkeep      (s_axis_rx1_tkeep),
      .s_axis_rx_tlast      (s_axis_rx1_tlast),
      .s_axis_rx_tuser_err  (s_axis_rx1_tuser_err),

      .m_axis_rx_tvalid     (m_axis_rx1_tvalid),
      .m_axis_rx_tdata      (m_axis_rx1_tdata),
      .m_axis_rx_tkeep      (m_axis_rx1_tkeep),
      .m_axis_rx_tlast      (m_axis_rx1_tlast),
      .m_axis_rx_tuser_err  (m_axis_rx1_tuser_err),
      
      .time_stamp           (time_stamp),
      .arp_icmp_qid         (arp_icmp_qid1),     
      .link_up              (link_up1),
      .cmac_clk             (cmac1_clk),
      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
	  .mod_rstn             (mod_rstn),
      .mod_rst_done         ()
  );

 
endmodule
