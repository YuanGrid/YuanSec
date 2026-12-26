`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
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

  // ===== 接收丢弃/错误计数（2026-12-09 加；RX 无反压时 adapter 整包丢，
  //        原来这两个信号没接到寄存器，软件完全看不到丢包）=====
  output reg [63:0] dbg_rx_pkt_drop0,
  output reg [63:0] dbg_rx_pkt_err0,
  output reg [63:0] dbg_rx_pkt_drop1,
  output reg [63:0] dbg_rx_pkt_err1,
  input          dbg_clr,

  input          mod_rstn,
  output         mod_rst_done,
  output         mod_rst_done1,

  input          axil_aclk,
  input          axis_aclk,
  input          cmac0_clk,
  input          cmac1_clk
    );
	
    wire            mod_rst_done_1;
    assign          mod_rst_done1 = mod_rst_done_1;

    wire            rx_pkt_drop_0, rx_pkt_err_0;
    wire            rx_pkt_drop_1, rx_pkt_err_1;

    packet_rx_adapter #(
      .CMAC_ID     (0),
      .MIN_PKT_LEN (60),
      .MAX_PKT_LEN (9600) // >9000 bytes,may be same as 16383?
    ) packet_rx_adapter_0_inst (
      .m_axis_rx_tvalid     (m_axis_rx0_tvalid),
      .m_axis_rx_tdata      (m_axis_rx0_tdata),
      .m_axis_rx_tkeep      (m_axis_rx0_tkeep),
      .m_axis_rx_tlast      (m_axis_rx0_tlast),
      .m_axis_rx_tuser_size (m_axis_rx0_tuser_size),
      .m_axis_rx_tuser_src  (m_axis_rx0_tuser_src),
      .m_axis_rx_tuser_dst  (m_axis_rx0_tuser_dst),
      .m_axis_rx_tready     (m_axis_rx0_tready),

      .rx_pkt_drop_o        (rx_pkt_drop_0),
      .rx_pkt_err_o         (rx_pkt_err_0),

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
      .MAX_PKT_LEN (9600)
    ) packet_rx_adapter_1_inst (
      .m_axis_rx_tvalid     (m_axis_rx1_tvalid),
      .m_axis_rx_tdata      (m_axis_rx1_tdata),
      .m_axis_rx_tkeep      (m_axis_rx1_tkeep),
      .m_axis_rx_tlast      (m_axis_rx1_tlast),
      .m_axis_rx_tuser_size (m_axis_rx1_tuser_size),
      .m_axis_rx_tuser_src  (m_axis_rx1_tuser_src),
      .m_axis_rx_tuser_dst  (m_axis_rx1_tuser_dst),
      .m_axis_rx_tready     (m_axis_rx1_tready),

      .rx_pkt_drop_o        (rx_pkt_drop_1),
      .rx_pkt_err_o         (rx_pkt_err_1),

      .s_axis_rx_tvalid     (s_axis_rx1_tvalid),
      .s_axis_rx_tdata      (s_axis_rx1_tdata),
      .s_axis_rx_tkeep      (s_axis_rx1_tkeep),
      .s_axis_rx_tlast      (s_axis_rx1_tlast),
      .s_axis_rx_tuser_err  (s_axis_rx1_tuser_err),

	  	  
      .mod_rstn             (mod_rstn),
      .mod_rst_done         (mod_rst_done_1),

      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
      .cmac_clk             (cmac1_clk)
    );	
	
 
	
    // 丢弃 / 错误计数（rx_pkt_drop/rx_pkt_err 是 level_trigger_cdc 送到 axis_aclk 域的单拍脉冲）
    always @(posedge axis_aclk) begin
      if (~mod_rstn || dbg_clr) begin
        dbg_rx_pkt_drop0 <= 64'd0;
        dbg_rx_pkt_err0  <= 64'd0;
        dbg_rx_pkt_drop1 <= 64'd0;
        dbg_rx_pkt_err1  <= 64'd0;
      end
      else begin
        if (rx_pkt_drop_0) dbg_rx_pkt_drop0 <= dbg_rx_pkt_drop0 + 64'd1;
        if (rx_pkt_err_0)  dbg_rx_pkt_err0  <= dbg_rx_pkt_err0  + 64'd1;
        if (rx_pkt_drop_1) dbg_rx_pkt_drop1 <= dbg_rx_pkt_drop1 + 64'd1;
        if (rx_pkt_err_1)  dbg_rx_pkt_err1  <= dbg_rx_pkt_err1  + 64'd1;
      end
    end

endmodule
