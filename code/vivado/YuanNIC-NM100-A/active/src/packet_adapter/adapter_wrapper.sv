// *************************************************************************
//
// Copyright 2020 Xilinx, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// *************************************************************************
`timescale 1ns/1ps
module packet_rx_adapter #(
  parameter int CMAC_ID     = 0,
  parameter int MIN_PKT_LEN = 64,
  parameter int MAX_PKT_LEN = 1518
) (

  input          s_axis_rx_tvalid,
  input  [511:0] s_axis_rx_tdata,
  input   [63:0] s_axis_rx_tkeep,
  input          s_axis_rx_tlast,
  input          s_axis_rx_tuser_err,

  output         m_axis_rx_tvalid,
  output [511:0] m_axis_rx_tdata,
  output  [63:0] m_axis_rx_tkeep,
  output         m_axis_rx_tlast,
  output  [15:0] m_axis_rx_tuser_size,
  output  [15:0] m_axis_rx_tuser_src,
  output  [15:0] m_axis_rx_tuser_dst,
  input          m_axis_rx_tready,

  // 接收丢包/错误指示（axis_aclk 域的单拍脉冲，来自 level_trigger_cdc 的 dst_valid）
  output         rx_pkt_drop_o,
  output         rx_pkt_err_o,

  input          mod_rstn,
  output         mod_rst_done,

  input          axil_aclk,
  input          axis_aclk,
  input          cmac_clk
);

  wire        axil_aresetn;
  wire        cmac_rstn;

  wire        tx_pkt_sent;
  wire        tx_pkt_drop;
  wire [15:0] tx_bytes;

  wire        rx_pkt_recv;
  wire        rx_pkt_drop;
  wire        rx_pkt_err;
  wire [15:0] rx_bytes;

  // Reset is clocked by the 125MHz AXI-Lite clock
  generic_reset #(
    .NUM_INPUT_CLK  (1),
    .RESET_DURATION (100)
  ) reset_inst (
    .mod_rstn     (mod_rstn),
    .mod_rst_done (mod_rst_done),
    .clk          ({axil_aclk}),
    .rstn         ({axil_aresetn})
  );


  packet_adapter_rx #(
    .CMAC_ID     (CMAC_ID),
    .MAX_PKT_LEN (MAX_PKT_LEN),
    .PKT_CAP     (21.5)
  ) rx_inst (
    .s_axis_rx_tvalid     (s_axis_rx_tvalid),
    .s_axis_rx_tdata      (s_axis_rx_tdata),
    .s_axis_rx_tkeep      (s_axis_rx_tkeep),
    .s_axis_rx_tlast      (s_axis_rx_tlast),
    .s_axis_rx_tuser_err  (s_axis_rx_tuser_err),

    .m_axis_rx_tvalid     (m_axis_rx_tvalid),
    .m_axis_rx_tdata      (m_axis_rx_tdata),
    .m_axis_rx_tkeep      (m_axis_rx_tkeep),
    .m_axis_rx_tlast      (m_axis_rx_tlast),
    .m_axis_rx_tuser_size (m_axis_rx_tuser_size),
    .m_axis_rx_tuser_src  (m_axis_rx_tuser_src),
    .m_axis_rx_tuser_dst  (m_axis_rx_tuser_dst),
    .m_axis_rx_tready     (m_axis_rx_tready),

    .rx_pkt_recv          (rx_pkt_recv),
    .rx_pkt_drop          (rx_pkt_drop),
    .rx_pkt_err           (rx_pkt_err),
    .rx_bytes             (rx_bytes),

    .axis_aclk            (axis_aclk),
    .cmac_clk             (cmac_clk),
    .cmac_rstn            (axil_aresetn)
  );

  assign rx_pkt_drop_o = rx_pkt_drop;
  assign rx_pkt_err_o  = rx_pkt_err;

endmodule: packet_rx_adapter
