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
module rx_pkt_rcv #(
  parameter int CMAC_ID     = 0
) (
  input          s_axil_awvalid,
  input   [31:0] s_axil_awaddr,
  output         s_axil_awready,
  input          s_axil_wvalid,
  input   [31:0] s_axil_wdata,
  output         s_axil_wready,
  output         s_axil_bvalid,
  output   [1:0] s_axil_bresp,
  input          s_axil_bready,
  input          s_axil_arvalid,
  input   [31:0] s_axil_araddr,
  output         s_axil_arready,
  output         s_axil_rvalid,
  output  [31:0] s_axil_rdata,
  output   [1:0] s_axil_rresp,
  input          s_axil_rready,

  input          s_axis_rx_tvalid,
  input  [511:0] s_axis_rx_tdata,
  input   [5:0] s_axis_rx_tkeep,
  input          s_axis_rx_tlast,
  input          s_axis_rx_tuser_err,

  output         m_axis_rx_tvalid,
  output [511:0] m_axis_rx_tdata,
  output  [5:0] m_axis_rx_tkeep,
  output         m_axis_rx_tlast,
  output          m_axis_rx_tuser_err,
  
  input   [63:0] time_stamp, 
  output [10:0]  arp_icmp_qid,
  input          link_up,
  input          mod_rstn,
  output         mod_rst_done,
  input          axis_aclk,
  input          axil_aclk,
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
  wire        ip_checksum_error;

  wire  work_mode;               
  wire  rx_pkt_en;               
  wire  rx_pkt_mix_en;
  wire  rx_pkt_filter_en;
  wire  rx_pkt_filter_mode;
  wire  rx_pkt_filter_relation;
  wire  rx_pkt_filter_type;
  wire [127:0] rx_pkt_filter_addr;
  wire [15:0] rx_pkt_filter_port;
  wire [1:0]  rx_filter_sel;
  wire [63:0] timestamp_delay;
  wire        timestamp_valid;
  wire [10:0] arp_icmp_qid_23;
  wire [1:0]  rcv_status;

  (*mark_debug="true"*) wire test_mode;
  

  assign   arp_icmp_qid = test_mode ? arp_icmp_qid_23 : 0;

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

  packet_adapter_register reg_inst (
    .s_axil_awvalid (s_axil_awvalid),
    .s_axil_awaddr  (s_axil_awaddr),
    .s_axil_awready (s_axil_awready),
    .s_axil_wvalid  (s_axil_wvalid),
    .s_axil_wdata   (s_axil_wdata),
    .s_axil_wready  (s_axil_wready),
    .s_axil_bvalid  (s_axil_bvalid),
    .s_axil_bresp   (s_axil_bresp),
    .s_axil_bready  (s_axil_bready),
    .s_axil_arvalid (s_axil_arvalid),
    .s_axil_araddr  (s_axil_araddr),
    .s_axil_arready (s_axil_arready),
    .s_axil_rvalid  (s_axil_rvalid),
    .s_axil_rdata   (s_axil_rdata),
    .s_axil_rresp   (s_axil_rresp),
    .s_axil_rready  (s_axil_rready),

    .tx_pkt_sent    (tx_pkt_sent),
    .tx_pkt_drop    (tx_pkt_drop),
    .tx_bytes       (tx_bytes),

    .rx_pkt_recv    (rx_pkt_recv),
    .rx_pkt_drop    (rx_pkt_drop),
    .rx_pkt_err     (rx_pkt_err),
    .rx_bytes       (rx_bytes),
    .ip_checksum_error  (ip_checksum_error),
    
    .work_mode            (work_mode), 
    .rx_pkt_en            (rx_pkt_en),
    .rx_pkt_mix_en        (rx_pkt_mix_en),
    .rx_pkt_filter_en     (rx_pkt_filter_en),
    .rx_pkt_filter_mode   (rx_pkt_filter_mode),
    .rx_pkt_filter_relation (rx_pkt_filter_relation),
    .rx_pkt_filter_type  (rx_pkt_filter_type),
    .rx_pkt_filter_addr  (rx_pkt_filter_addr),
    .rx_pkt_filter_port  (rx_pkt_filter_port),
    .rx_filter_sel       (rx_filter_sel),
    .timestamp_valid     (timestamp_valid),
    .timestamp_delay     (timestamp_delay),
    .time_stamp           (time_stamp),
    .rcv_status          (rcv_status),
    .arp_icmp_qid        (arp_icmp_qid_23),
    .test_mode      (test_mode),
    .axil_aclk      (axil_aclk),
    .axis_aclk      (axis_aclk),
    .axil_aresetn   (axil_aresetn)
  );

  rx_pkt_pkg #(
    .CMAC_ID     (CMAC_ID),
    .PKT_CAP     (21.5)
  ) rx_pkt_pkg_inst (
    .s_axis_rx_tvalid     (s_axis_rx_tvalid),
    .s_axis_rx_tdata      (s_axis_rx_tdata),
    .s_axis_rx_tkeep      (s_axis_rx_tkeep),
    .s_axis_rx_tlast      (s_axis_rx_tlast),
    .s_axis_rx_tuser_err  (s_axis_rx_tuser_err),

    .m_axis_rx_tvalid     (m_axis_rx_tvalid),
    .m_axis_rx_tdata      (m_axis_rx_tdata),
    .m_axis_rx_tkeep      (m_axis_rx_tkeep),
    .m_axis_rx_tlast      (m_axis_rx_tlast),
    .m_axis_rx_tuser_err  (m_axis_rx_tuser_err),

    .rx_pkt_recv          (rx_pkt_recv),
    .rx_pkt_drop          (rx_pkt_drop),
    .rx_pkt_err           (rx_pkt_err),
    .rx_bytes             (rx_bytes),
    .ip_checksum_error    (ip_checksum_error),
    
    .work_mode            (work_mode), 
    .link_up              (link_up),
    .rx_pkt_en            (rx_pkt_en),
    .rx_pkt_mix_en        (rx_pkt_mix_en),
    .rx_pkt_filter_en     (rx_pkt_filter_en),
    .rx_pkt_filter_mode   (rx_pkt_filter_mode),
    .rx_pkt_filter_relation (rx_pkt_filter_relation),
    .rx_pkt_filter_type  (rx_pkt_filter_type),
    .rx_pkt_filter_addr  (rx_pkt_filter_addr),
    .rx_pkt_filter_port  (rx_pkt_filter_port),
    .rx_filter_sel       (rx_filter_sel),
    .timestamp_valid     (timestamp_valid),
    .timestamp_delay     (timestamp_delay),
    .rcv_status          (rcv_status),
    .axis_aclk            (axis_aclk),
    .cmac_clk             (cmac_clk),
    .cmac_rstn            (axil_aresetn),
    .axis_rstn            (axil_aresetn),
    .axil_aclk            (axil_aclk)
  );

endmodule
