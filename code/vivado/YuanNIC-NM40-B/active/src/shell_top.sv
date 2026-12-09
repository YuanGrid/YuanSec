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
// YuanNIC-NM40-B release（active）顶层：VU3P + 4 个 10G BASE-R 口 + QDMA。
// 2026-12-06 删除测试仪（pkt_gen 发包、pkt_rcv 收包过滤统计、mark_append 打时间戳、
// rdma RoCEv2 打时间戳、cmac_rx_if / byte_conver 字节序整形），只保留内核和 DPDK 数据通路。
`resetall
`default_nettype none
`include "shell_macros.vh"
`timescale 1ns/1ps
module yuansec_shell_4x10g #(
  parameter [31:0] BUILD_TIMESTAMP = 32'h01010000,
  parameter int    MIN_PKT_LEN     = 60,
  parameter int    MAX_PKT_LEN     = 16384,
  parameter int    USE_PHYS_FUNC   = 1,
  parameter int    NUM_PHYS_FUNC   = 4,
  parameter int    NUM_QUEUE       = 512,
  parameter int    NUM_CMAC_PORT   = 4,
  
  parameter      CLOCKING_MODE   = "independent_clock",
  parameter int  CDC_SYNC_STAGES = 2,
  parameter int  TDATA_W         = 512,
  parameter int  TID_W           = 1,
  parameter int  TDEST_W         = 1,
  parameter int  TUSER_W         = 1  
) (


  input   wire            [15:0] pcie_rxp,
  input   wire            [15:0] pcie_rxn,
  output  wire            [15:0] pcie_txp,
  output  wire            [15:0] pcie_txn,
  input   wire                   pcie_refclk_p,
  input   wire                   pcie_refclk_n,
  input   wire                   pcie_rstn,

  input   wire             		 qsfp0_rxp,
  input   wire             		 qsfp0_rxn,
  output  wire             		 qsfp0_txp,
  output  wire             		 qsfp0_txn,
  input   wire                   qsfp0_refclk_p,
  input   wire                   qsfp0_refclk_n,

  input   wire            		 qsfp1_rxp,
  input   wire            		 qsfp1_rxn,
  output  wire            		 qsfp1_txp,
  output  wire            		 qsfp1_txn,

  input   wire            		 qsfp2_rxp,
  input   wire            		 qsfp2_rxn,
  output  wire            		 qsfp2_txp,
  output  wire            		 qsfp2_txn,

  input   wire            		 qsfp3_rxp,
  input   wire            		 qsfp3_rxn,
  output  wire            		 qsfp3_txp,
  output  wire            		 qsfp3_txn,

  output  wire		      [2:0] qsfp0_link_led,
  output  wire		      [2:0] qsfp0_act_led,
  output  wire		      [2:0] qsfp1_link_led,
  output  wire		      [2:0] qsfp1_act_led,
  output  wire		      [2:0] qsfp2_link_led,
  output  wire		      [2:0] qsfp2_act_led,
  output  wire		      [2:0] qsfp3_link_led,
  output  wire		      [2:0] qsfp3_act_led,
  
  output wire [3:0]					 sfp_tx_dis,
  input wire [3:0] 					 sfp_rx_los,
  input wire [3:0] 					 sfp_mod_abs,  

  
  inout   wire           [15:4] flash_data,
  output  wire           [25:0] flash_addr,
  output  wire                  flash_oe_n,
  output wire                   flash_we_n,
  
  input wire                    fpga_refclk_200_p,
  input wire                    fpga_refclk_200_n,

  output wire                   fan_ctl

);
  wire pcie_rstn_int;
  IBUF pcie_rstn_ibuf_inst (.I(pcie_rstn), .O(pcie_rstn_int));
  wire                  [31:0] shell_rstn;
  wire                  [31:0] shell_rst_done;
  wire   [1:0] adap_rstn;
  wire   [1:0] adap_rst_done;

  wire                  [31:0] user_rstn;
  wire                  [31:0] user_rst_done;

  wire sys_rst;
  wire qdma_rstn;
  wire qdma_rst_done;
  // First 4-bit for QDMA subsystem
  assign qdma_rstn           = shell_rstn[0];
  assign shell_rst_done[0]   = qdma_rst_done;

  assign sys_rst = ~pcie_rstn_int;

  // 通道 0 的 adapter 复位（bit 4）由 packet_rx_adapter_top 给出；
  // 其余 shell_rst_done 位固定为 1（本工程只有 QDMA + 一个 4 口 adapter）。
  assign adap_rstn[0]         = shell_rstn[4];
  assign shell_rst_done[5:4]  = {1'b1, adap_rst_done[0]};
  assign shell_rst_done[3:1]  = 3'b111;
  generate for (genvar i = 6; i < 32; i++) begin: unused_rst
    assign shell_rst_done[i] = 1'b1;
  end: unused_rst
  endgenerate

  assign sfp_tx_dis = 4'h0;

  // 用户复位输出（OpenNIC 兼容的 32 组），本工程未实例化 user box，全部回报 done
  assign user_rst_done = {32{1'b1}};
  wire   unused_user_rstn = ^user_rstn;

  wire sys_clk_250;
  wire sys_clk_125;

  clk_wiz_0 clk_wiz_0
   (
    // Clock out ports
    .clk_out1(sys_clk_250),     // output clk_out1
    .clk_out2(sys_clk_125),     // output clk_out1
    // Status and control signals
    .reset(sys_rst), // input reset
    .locked(),       // output locked
   // Clock in ports
    .clk_in1_p(fpga_refclk_200_p),    // input clk_in1_p
    .clk_in1_n(fpga_refclk_200_n));    // input clk_in1_n
//////////////////////////////////////////////////MAC//////////////////////////////////////////////////////////
wire cmac0_rx_clk;
wire cmac1_rx_clk;
wire cmac2_rx_clk;
wire cmac3_rx_clk;  
wire cmac0_tx_clk;
wire cmac1_tx_clk; 
wire cmac2_tx_clk;
wire cmac3_tx_clk; 

wire axil_aclk;
wire axis_aclk;
 
wire [15 : 0] gt_drpdo_0;
wire [15 : 0] gt_drpdo_1;
wire [15 : 0] gt_drpdo_2;
wire [15 : 0] gt_drpdo_3;
wire gt_drprdy_0;
wire gt_drprdy_1;
wire gt_drprdy_2;
wire gt_drprdy_3;
wire gt_drpen_0;
wire gt_drpen_1;
wire gt_drpen_2;
wire gt_drpen_3;
wire gt_drpwe_0;
wire gt_drpwe_1;
wire gt_drpwe_2;
wire gt_drpwe_3;
wire [9:0] gt_drpaddr_0;
wire [9:0] gt_drpaddr_1;
wire [9:0] gt_drpaddr_2;
wire [9:0] gt_drpaddr_3;
wire [15:0] gt_drpdi_0;
wire [15:0] gt_drpdi_1;
wire [15:0] gt_drpdi_2;
wire [15:0] gt_drpdi_3;
 wire gt_drp_done_0;
 wire gt_drp_done_1;
 wire gt_drp_done_2;
 wire gt_drp_done_3;
 wire ctl_rx_rate_10g_25gn_0;
 wire ctl_rx_rate_10g_25gn_1;
 wire ctl_rx_rate_10g_25gn_2;
 wire ctl_rx_rate_10g_25gn_3;
wire [1:0] txpllclksel_in_0; 
wire [1:0] rxpllclksel_in_0; 
wire [1:0] txsysclksel_in_0; 
wire [1:0] rxsysclksel_in_0; 
wire [1:0] txpllclksel_in_1; 
wire [1:0] rxpllclksel_in_1; 
wire [1:0] txsysclksel_in_1; 
wire [1:0] rxsysclksel_in_1;
wire [1:0] txpllclksel_in_2; 
wire [1:0] rxpllclksel_in_2; 
wire [1:0] txsysclksel_in_2; 
wire [1:0] rxsysclksel_in_2;
wire [1:0] txpllclksel_in_3; 
wire [1:0] rxpllclksel_in_3; 
wire [1:0] txsysclksel_in_3; 
wire [1:0] rxsysclksel_in_3;
wire rxafecfoken_in_0;
wire rxafecfoken_in_1;
wire rxafecfoken_in_2;
wire rxafecfoken_in_3;
wire [3 : 0] rxdfecfokfcnum_in_0;
wire [3 : 0] rxdfecfokfcnum_in_1;
wire [3 : 0] rxdfecfokfcnum_in_2;
wire [3 : 0] rxdfecfokfcnum_in_3; 

wire gtpowergood_out_0;
wire gtpowergood_out_1;
wire gtpowergood_out_2;
wire gtpowergood_out_3;

wire cmac0_rx_reset;
wire cmac1_rx_reset;
wire cmac2_rx_reset;
wire cmac3_rx_reset;
wire cmac0_tx_reset;
wire cmac1_tx_reset;
wire cmac2_tx_reset;
wire cmac3_tx_reset;
wire [63:0] time_stamp_axis;
wire [63:0] time_stamp_sys_250;
wire [63:0] time_stamp_sys_250_r;
wire [63:0]  time_stamp_rx0;
wire [63:0]  time_stamp_rx1;
wire [63:0]  time_stamp_rx2;
wire [63:0]  time_stamp_rx3;
wire [63:0]  gtime_value;
wire         gtime_set;

wire mac_rx_axis_tvalid_0;
wire mac_rx_axis_tlast_0;
wire mac_rx_axis_tuser_0;
wire[63:0] mac_rx_axis_tdata_0;
wire[7:0] mac_rx_axis_tkeep_0;

wire mac_rx_axis_tvalid_1;
wire mac_rx_axis_tlast_1;
wire mac_rx_axis_tuser_1;
wire[63:0] mac_rx_axis_tdata_1;
wire[7:0] mac_rx_axis_tkeep_1;

wire mac_rx_axis_tvalid_2;
wire mac_rx_axis_tlast_2;
wire mac_rx_axis_tuser_2;
wire[63:0] mac_rx_axis_tdata_2;
wire[7:0] mac_rx_axis_tkeep_2;  

wire mac_rx_axis_tvalid_3;
wire mac_rx_axis_tlast_3;
wire mac_rx_axis_tuser_3;
wire[63:0] mac_rx_axis_tdata_3;
wire[7:0] mac_rx_axis_tkeep_3;

wire stat_rx_framing_err_0;
wire stat_rx_framing_err_valid_0;
wire stat_rx_local_fault_0;
wire stat_rx_block_lock_0;
wire stat_rx_valid_ctrl_code_0;
wire stat_rx_status_0;
wire stat_rx_remote_fault_0;
wire[1:0] stat_rx_bad_fcs_0;
wire[1:0] stat_rx_stomped_fcs_0;
wire stat_rx_truncated_0;
wire stat_rx_hi_ber_0;
wire stat_rx_got_signal_os_0;
wire[3:0] stat_rx_total_bytes_0;
wire[1:0] stat_rx_total_packets_0;
wire[13:0] stat_rx_total_good_bytes_0; 
wire stat_rx_total_good_packets_0;
wire stat_rx_packet_bad_fcs_0;
wire stat_rx_packet_64_bytes_0;
wire stat_rx_packet_65_127_bytes_0;
wire stat_rx_packet_128_255_bytes_0;
wire stat_rx_packet_256_511_bytes_0;
wire stat_rx_packet_512_1023_bytes_0;
wire stat_rx_packet_1024_1518_bytes_0;
wire stat_rx_packet_1519_1522_bytes_0;
wire stat_rx_packet_1523_1548_bytes_0;
wire stat_rx_packet_1549_2047_bytes_0;
wire stat_rx_packet_2048_4095_bytes_0;
wire stat_rx_packet_4096_8191_bytes_0;
wire stat_rx_packet_8192_9215_bytes_0;
wire stat_rx_packet_small_0;
wire stat_rx_packet_large_0;
wire stat_rx_oversize_0;
wire stat_rx_toolong_0;
wire stat_rx_undersize_0;
wire stat_rx_fragment_0;
wire stat_rx_jabber_0;
wire stat_rx_bad_code_0;
wire stat_rx_bad_sfd_0;
wire stat_rx_bad_preamble_0;

wire stat_rx_framing_err_1;
wire stat_rx_framing_err_valid_1;
wire stat_rx_local_fault_1;
wire stat_rx_block_lock_1;
wire stat_rx_valid_ctrl_code_1;
wire stat_rx_status_1;
wire stat_rx_remote_fault_1;
wire[1:0] stat_rx_bad_fcs_1;
wire[1:0] stat_rx_stomped_fcs_1;
wire stat_rx_truncated_1;
wire stat_rx_hi_ber_1;
wire stat_rx_got_signal_os_1;
wire[3:0] stat_rx_total_bytes_1;
wire[1:0] stat_rx_total_packets_1;
wire[13:0] stat_rx_total_good_bytes_1; 
wire stat_rx_total_good_packets_1;
wire stat_rx_packet_bad_fcs_1;
wire stat_rx_packet_64_bytes_1;
wire stat_rx_packet_65_127_bytes_1;
wire stat_rx_packet_128_255_bytes_1;
wire stat_rx_packet_256_511_bytes_1;
wire stat_rx_packet_512_1023_bytes_1;
wire stat_rx_packet_1024_1518_bytes_1;
wire stat_rx_packet_1519_1522_bytes_1;
wire stat_rx_packet_1523_1548_bytes_1;
wire stat_rx_packet_1549_2047_bytes_1;
wire stat_rx_packet_2048_4095_bytes_1;
wire stat_rx_packet_4096_8191_bytes_1;
wire stat_rx_packet_8192_9215_bytes_1;
wire stat_rx_packet_small_1;
wire stat_rx_packet_large_1;
wire stat_rx_oversize_1;
wire stat_rx_toolong_1;
wire stat_rx_undersize_1;
wire stat_rx_fragment_1;
wire stat_rx_jabber_1;
wire stat_rx_bad_code_1;
wire stat_rx_bad_sfd_1;
wire stat_rx_bad_preamble_1;  

wire stat_rx_framing_err_2;
wire stat_rx_framing_err_valid_2;
wire stat_rx_local_fault_2;
wire stat_rx_block_lock_2;
wire stat_rx_valid_ctrl_code_2;
wire stat_rx_status_2;
wire stat_rx_remote_fault_2;
wire[1:0] stat_rx_bad_fcs_2;
wire[1:0] stat_rx_stomped_fcs_2;
wire stat_rx_truncated_2;
wire stat_rx_hi_ber_2;
wire stat_rx_got_signal_os_2;
wire[3:0] stat_rx_total_bytes_2;
wire[1:0] stat_rx_total_packets_2;
wire[13:0] stat_rx_total_good_bytes_2; 
wire stat_rx_total_good_packets_2;
wire stat_rx_packet_bad_fcs_2;
wire stat_rx_packet_64_bytes_2;
wire stat_rx_packet_65_127_bytes_2;
wire stat_rx_packet_128_255_bytes_2;
wire stat_rx_packet_256_511_bytes_2;
wire stat_rx_packet_512_1023_bytes_2;
wire stat_rx_packet_1024_1518_bytes_2;
wire stat_rx_packet_1519_1522_bytes_2;
wire stat_rx_packet_1523_1548_bytes_2;
wire stat_rx_packet_1549_2047_bytes_2;
wire stat_rx_packet_2048_4095_bytes_2;
wire stat_rx_packet_4096_8191_bytes_2;
wire stat_rx_packet_8192_9215_bytes_2;
wire stat_rx_packet_small_2;
wire stat_rx_packet_large_2;
wire stat_rx_oversize_2;
wire stat_rx_toolong_2;
wire stat_rx_undersize_2;
wire stat_rx_fragment_2;
wire stat_rx_jabber_2;
wire stat_rx_bad_code_2;
wire stat_rx_bad_sfd_2;
wire stat_rx_bad_preamble_2;  

wire stat_rx_framing_err_3;
wire stat_rx_framing_err_valid_3;
wire stat_rx_local_fault_3;
wire stat_rx_block_lock_3;
wire stat_rx_valid_ctrl_code_3;
wire stat_rx_status_3;
wire stat_rx_remote_fault_3;
wire[1:0] stat_rx_bad_fcs_3;
wire[1:0] stat_rx_stomped_fcs_3;
wire stat_rx_truncated_3;
wire stat_rx_hi_ber_3;
wire stat_rx_got_signal_os_3;
wire[3:0] stat_rx_total_bytes_3;
wire[1:0] stat_rx_total_packets_3;
wire[13:0] stat_rx_total_good_bytes_3; 
wire stat_rx_total_good_packets_3;
wire stat_rx_packet_bad_fcs_3;
wire stat_rx_packet_64_bytes_3;
wire stat_rx_packet_65_127_bytes_3;
wire stat_rx_packet_128_255_bytes_3;
wire stat_rx_packet_256_511_bytes_3;
wire stat_rx_packet_512_1023_bytes_3;
wire stat_rx_packet_1024_1518_bytes_3;
wire stat_rx_packet_1519_1522_bytes_3;
wire stat_rx_packet_1523_1548_bytes_3;
wire stat_rx_packet_1549_2047_bytes_3;
wire stat_rx_packet_2048_4095_bytes_3;
wire stat_rx_packet_4096_8191_bytes_3;
wire stat_rx_packet_8192_9215_bytes_3;
wire stat_rx_packet_small_3;
wire stat_rx_packet_large_3;
wire stat_rx_oversize_3;
wire stat_rx_toolong_3;
wire stat_rx_undersize_3;
wire stat_rx_fragment_3;
wire stat_rx_jabber_3;
wire stat_rx_bad_code_3;
wire stat_rx_bad_sfd_3;
wire stat_rx_bad_preamble_3;   

wire          pfcpa_to_func_tready[0:3];
wire          pfcpa_to_func_tvalid[0:3];
wire          pfcpa_to_func_tlast [0:3];
wire[2:0]     pfcpa_to_func_tpri  [0:3];
wire[63:0]    pfcpa_to_func_tdata [0:3];
wire[7:0]     pfcpa_to_func_tkeep [0:3];

wire mac_tx_axis_tready[0:3];
wire mac_tx_axis_tvalid[0:3];
wire mac_tx_axis_tlast[0:3];
wire mac_tx_axis_tuser[0:3];
wire[63:0] mac_tx_axis_tdata[0:3];
wire[7:0] mac_tx_axis_tkeep[0:3];

wire mac_tx_axis_tready_0; 
wire mac_tx_axis_tvalid_0         = mac_tx_axis_tvalid[0];
wire mac_tx_axis_tlast_0          = mac_tx_axis_tlast[0];
wire mac_tx_axis_tuser_0          = mac_tx_axis_tuser[0];
wire[63:0] mac_tx_axis_tdata_0    = mac_tx_axis_tdata[0];
wire[7:0] mac_tx_axis_tkeep_0     = mac_tx_axis_tkeep[0];
assign mac_tx_axis_tready[0] = mac_tx_axis_tready_0;

wire mac_tx_axis_tready_1;
wire mac_tx_axis_tvalid_1      = mac_tx_axis_tvalid[1];
wire mac_tx_axis_tlast_1       = mac_tx_axis_tlast[1];
wire mac_tx_axis_tuser_1       = mac_tx_axis_tuser[1];
wire[63:0] mac_tx_axis_tdata_1 = mac_tx_axis_tdata[1];
wire[7:0] mac_tx_axis_tkeep_1  = mac_tx_axis_tkeep[1]; 
assign    mac_tx_axis_tready[1]= mac_tx_axis_tready_1;

wire mac_tx_axis_tready_2;
wire mac_tx_axis_tvalid_2 = mac_tx_axis_tvalid[2];
wire mac_tx_axis_tlast_2  = mac_tx_axis_tlast[2];
wire mac_tx_axis_tuser_2  = mac_tx_axis_tuser[2];
wire[63:0] mac_tx_axis_tdata_2 = mac_tx_axis_tdata[2];
wire[7:0] mac_tx_axis_tkeep_2  = mac_tx_axis_tkeep[2]; 
assign    mac_tx_axis_tready[2]= mac_tx_axis_tready_2;  

wire mac_tx_axis_tready_3;
wire mac_tx_axis_tvalid_3      = mac_tx_axis_tvalid[3];
wire mac_tx_axis_tlast_3       = mac_tx_axis_tlast[3];
wire mac_tx_axis_tuser_3       = mac_tx_axis_tuser[3];
wire[63:0] mac_tx_axis_tdata_3 = mac_tx_axis_tdata[3];
wire[7:0] mac_tx_axis_tkeep_3  = mac_tx_axis_tkeep[3];  
assign    mac_tx_axis_tready[3]= mac_tx_axis_tready_3;

wire stat_tx_local_fault_0;              
wire[3:0] stat_tx_total_bytes_0;         
wire stat_tx_total_packets_0;            
wire[13:0] stat_tx_total_good_bytes_0;   
wire stat_tx_total_good_packets_0;       
wire stat_tx_bad_fcs_0;                  
wire stat_tx_packet_64_bytes_0;          
wire stat_tx_packet_65_127_bytes_0;      
wire stat_tx_packet_128_255_bytes_0;     
wire stat_tx_packet_256_511_bytes_0;     
wire stat_tx_packet_512_1023_bytes_0;    
wire stat_tx_packet_1024_1518_bytes_0;   
wire stat_tx_packet_1519_1522_bytes_0;   
wire stat_tx_packet_1523_1548_bytes_0;   
wire stat_tx_packet_1549_2047_bytes_0;   
wire stat_tx_packet_2048_4095_bytes_0;   
wire stat_tx_packet_4096_8191_bytes_0;   
wire stat_tx_packet_8192_9215_bytes_0;   
wire stat_tx_packet_small_0;             
wire stat_tx_packet_large_0;             
wire stat_tx_frame_error_0;      

wire stat_tx_local_fault_1;              
wire[3:0] stat_tx_total_bytes_1;         
wire stat_tx_total_packets_1;            
wire[13:0] stat_tx_total_good_bytes_1;   
wire stat_tx_total_good_packets_1;       
wire stat_tx_bad_fcs_1;                  
wire stat_tx_packet_64_bytes_1;          
wire stat_tx_packet_65_127_bytes_1;      
wire stat_tx_packet_128_255_bytes_1;     
wire stat_tx_packet_256_511_bytes_1;     
wire stat_tx_packet_512_1023_bytes_1;    
wire stat_tx_packet_1024_1518_bytes_1;   
wire stat_tx_packet_1519_1522_bytes_1;   
wire stat_tx_packet_1523_1548_bytes_1;   
wire stat_tx_packet_1549_2047_bytes_1;   
wire stat_tx_packet_2048_4095_bytes_1;   
wire stat_tx_packet_4096_8191_bytes_1;   
wire stat_tx_packet_8192_9215_bytes_1;   
wire stat_tx_packet_small_1;             
wire stat_tx_packet_large_1;             
wire stat_tx_frame_error_1;

wire stat_tx_local_fault_2;              
wire[3:0] stat_tx_total_bytes_2;         
wire stat_tx_total_packets_2;            
wire[13:0] stat_tx_total_good_bytes_2;   
wire stat_tx_total_good_packets_2;       
wire stat_tx_bad_fcs_2;                  
wire stat_tx_packet_64_bytes_2;          
wire stat_tx_packet_65_127_bytes_2;      
wire stat_tx_packet_128_255_bytes_2;     
wire stat_tx_packet_256_511_bytes_2;     
wire stat_tx_packet_512_1023_bytes_2;    
wire stat_tx_packet_1024_1518_bytes_2;   
wire stat_tx_packet_1519_1522_bytes_2;   
wire stat_tx_packet_1523_1548_bytes_2;   
wire stat_tx_packet_1549_2047_bytes_2;   
wire stat_tx_packet_2048_4095_bytes_2;   
wire stat_tx_packet_4096_8191_bytes_2;   
wire stat_tx_packet_8192_9215_bytes_2;   
wire stat_tx_packet_small_2;             
wire stat_tx_packet_large_2;             
wire stat_tx_frame_error_2;  

wire stat_tx_local_fault_3;              
wire[3:0] stat_tx_total_bytes_3;         
wire stat_tx_total_packets_3;            
wire[13:0] stat_tx_total_good_bytes_3;   
wire stat_tx_total_good_packets_3;       
wire stat_tx_bad_fcs_3;                  
wire stat_tx_packet_64_bytes_3;          
wire stat_tx_packet_65_127_bytes_3;      
wire stat_tx_packet_128_255_bytes_3;     
wire stat_tx_packet_256_511_bytes_3;     
wire stat_tx_packet_512_1023_bytes_3;    
wire stat_tx_packet_1024_1518_bytes_3;   
wire stat_tx_packet_1519_1522_bytes_3;   
wire stat_tx_packet_1523_1548_bytes_3;   
wire stat_tx_packet_1549_2047_bytes_3;   
wire stat_tx_packet_2048_4095_bytes_3;   
wire stat_tx_packet_4096_8191_bytes_3;   
wire stat_tx_packet_8192_9215_bytes_3;   
wire stat_tx_packet_small_3;             
wire stat_tx_packet_large_3;             
wire stat_tx_frame_error_3;   
wire link_up0;
wire link_up1;
wire link_up2;
wire link_up3;  
wire qsfp0_act_led_rx;
wire qsfp1_act_led_rx;
wire qsfp2_act_led_rx;
wire qsfp3_act_led_rx;  
wire ctl_tx_send_rfi_0;
wire ctl_tx_send_rfi_1;
wire ctl_tx_send_rfi_2;
wire ctl_tx_send_rfi_3;

assign ctl_tx_send_rfi_0 = ~stat_rx_block_lock_0;
assign ctl_tx_send_rfi_1 = ~stat_rx_block_lock_1;
assign ctl_tx_send_rfi_2 = ~stat_rx_block_lock_2;
assign ctl_tx_send_rfi_3 = ~stat_rx_block_lock_3;

wire sys_rst_n;

wire [4*9-1:0] ctl_tx_pause_req   ;
wire [4*1-1:0] ctl_tx_resend_pause;
wire [4*9-1:0] stat_rx_pause_req  ; 
wire [4*9-1:0] mac_pause_enable   ;
    wire    [4*01-1:0]   stat_rx_pause          ;
    wire    [4*01-1:0]   stat_rx_user_pause     ;
    wire    [4*16-1:0]   stat_rx_pause_quanta0  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta1  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta2  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta3  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta4  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta5  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta6  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta7  ;
    wire    [4*16-1:0]   stat_rx_pause_quanta8  ;
    wire    [4*09-1:0]   stat_rx_pause_valid    ;
  generic_reset #(
    .NUM_INPUT_CLK  (1),
    .RESET_DURATION (100)
  ) reset_inst (
    .mod_rstn     (pcie_rstn_int),
    .mod_rst_done (),
    .clk          (axil_aclk),
    .rstn         (sys_rst_n)
  );

xxv_ethernet_0 xxv_ethernet_0 (
  .gt_rxp_in_0(qsfp0_rxp),                                            // input wire gt_rxp_in_0
  .gt_rxp_in_1(qsfp1_rxp),                                            // input wire gt_rxp_in_1
  .gt_rxp_in_2(qsfp2_rxp),                                            // input wire gt_rxp_in_2
  .gt_rxp_in_3(qsfp3_rxp),                                            // input wire gt_rxp_in_3
  .gt_rxn_in_0(qsfp0_rxn),                                            // input wire gt_rxn_in_0
  .gt_rxn_in_1(qsfp1_rxn),                                            // input wire gt_rxn_in_1
  .gt_rxn_in_2(qsfp2_rxn),                                            // input wire gt_rxn_in_2
  .gt_rxn_in_3(qsfp3_rxn),                                            // input wire gt_rxn_in_3
  .gt_txp_out_0(qsfp0_txp),                                          // output wire gt_txp_out_0
  .gt_txp_out_1(qsfp1_txp),                                          // output wire gt_txp_out_1
  .gt_txp_out_2(qsfp2_txp),                                          // output wire gt_txp_out_2
  .gt_txp_out_3(qsfp3_txp),                                          // output wire gt_txp_out_3
  .gt_txn_out_0(qsfp0_txn),                                          // output wire gt_txn_out_0
  .gt_txn_out_1(qsfp1_txn),                                          // output wire gt_txn_out_1
  .gt_txn_out_2(qsfp2_txn),                                          // output wire gt_txn_out_2
  .gt_txn_out_3(qsfp3_txn),                                          // output wire gt_txn_out_3
  .rx_core_clk_0(cmac3_rx_clk),                                        // input wire rx_core_clk_0
  .rx_core_clk_1(cmac2_rx_clk),                                        // input wire rx_core_clk_1
  .rx_core_clk_2(cmac1_rx_clk),                                        // input wire rx_core_clk_2
  .rx_core_clk_3(cmac0_rx_clk),                                        // input wire rx_core_clk_3
  .txoutclksel_in_0(3'b101),                                  // input wire [2 : 0] txoutclksel_in_0
  .rxoutclksel_in_0(3'b101),                                  // input wire [2 : 0] rxoutclksel_in_0
  .txoutclksel_in_1(3'b101),                                  // input wire [2 : 0] txoutclksel_in_1
  .rxoutclksel_in_1(3'b101),                                  // input wire [2 : 0] rxoutclksel_in_1
  .txoutclksel_in_2(3'b101),                                  // input wire [2 : 0] txoutclksel_in_2
  .rxoutclksel_in_2(3'b101),                                  // input wire [2 : 0] rxoutclksel_in_2
  .txoutclksel_in_3(3'b101),                                  // input wire [2 : 0] txoutclksel_in_3
  .rxoutclksel_in_3(3'b101),                                  // input wire [2 : 0] rxoutclksel_in_3
  .gtwiz_reset_tx_datapath_0(1'b0),                // input wire gtwiz_reset_tx_datapath_0
  .gtwiz_reset_tx_datapath_1(1'b0),                // input wire gtwiz_reset_tx_datapath_1
  .gtwiz_reset_tx_datapath_2(1'b0),                // input wire gtwiz_reset_tx_datapath_2
  .gtwiz_reset_tx_datapath_3(1'b0),                // input wire gtwiz_reset_tx_datapath_3
  .gtwiz_reset_rx_datapath_0(1'b0),                // input wire gtwiz_reset_rx_datapath_0
  .gtwiz_reset_rx_datapath_1(1'b0),                // input wire gtwiz_reset_rx_datapath_1
  .gtwiz_reset_rx_datapath_2(1'b0),                // input wire gtwiz_reset_rx_datapath_2
  .gtwiz_reset_rx_datapath_3(1'b0),                // input wire gtwiz_reset_rx_datapath_3
  .rxrecclkout_0(),                                        // output wire rxrecclkout_0
  .rxrecclkout_1(),                                        // output wire rxrecclkout_1
  .rxrecclkout_2(),                                        // output wire rxrecclkout_2
  .rxrecclkout_3(),                                        // output wire rxrecclkout_3
  .sys_reset(~sys_rst_n),                                                  // input wire sys_reset
  .dclk(axil_aclk),                                                          // input wire dclk
  .tx_clk_out_0(cmac3_tx_clk),                                          // output wire tx_clk_out_0
  .tx_clk_out_1(cmac2_tx_clk),                                          // output wire tx_clk_out_1
  .tx_clk_out_2(cmac1_tx_clk),                                          // output wire tx_clk_out_2
  .tx_clk_out_3(cmac0_tx_clk),                                          // output wire tx_clk_out_3
  .rx_clk_out_0(cmac3_rx_clk),                                          // output wire rx_clk_out_0
  .rx_clk_out_1(cmac2_rx_clk),                                          // output wire rx_clk_out_1
  .rx_clk_out_2(cmac1_rx_clk),                                          // output wire rx_clk_out_2
  .rx_clk_out_3(cmac0_rx_clk),                                          // output wire rx_clk_out_3
  .gt_refclk_p(qsfp0_refclk_p),                                            // input wire gt_refclk_p
  .gt_refclk_n(qsfp0_refclk_n),                                            // input wire gt_refclk_n
  .gt_refclk_out(),                                        // output wire gt_refclk_out
  .gtpowergood_out_0(gtpowergood_out_3),                                // output wire gtpowergood_out_0
  .gtpowergood_out_1(gtpowergood_out_2),                                // output wire gtpowergood_out_1
  .gtpowergood_out_2(gtpowergood_out_1),                                // output wire gtpowergood_out_2
  .gtpowergood_out_3(gtpowergood_out_0),                                // output wire gtpowergood_out_3
  .rx_reset_0(1'b0),                                              // input wire rx_reset_0
  .rx_reset_1(1'b0),                                              // input wire rx_reset_1
  .rx_reset_2(1'b0),                                              // input wire rx_reset_2
  .rx_reset_3(1'b0),                                              // input wire rx_reset_3
  .user_rx_reset_0(cmac3_rx_reset),                                    // output wire user_rx_reset_0
  .user_rx_reset_1(cmac2_rx_reset),                                    // output wire user_rx_reset_1
  .user_rx_reset_2(cmac1_rx_reset),                                    // output wire user_rx_reset_2
  .user_rx_reset_3(cmac0_rx_reset),                                    // output wire user_rx_reset_3
  .rx_axis_tvalid_0(mac_rx_axis_tvalid_3),                                  // output wire rx_axis_tvalid_0
  .rx_axis_tvalid_1(mac_rx_axis_tvalid_2),                                  // output wire rx_axis_tvalid_1
  .rx_axis_tvalid_2(mac_rx_axis_tvalid_1),                                  // output wire rx_axis_tvalid_2
  .rx_axis_tvalid_3(mac_rx_axis_tvalid_0),                                  // output wire rx_axis_tvalid_3
  .rx_axis_tdata_0(mac_rx_axis_tdata_3),                                    // output wire [63 : 0] rx_axis_tdata_0
  .rx_axis_tdata_1(mac_rx_axis_tdata_2),                                    // output wire [63 : 0] rx_axis_tdata_1
  .rx_axis_tdata_2(mac_rx_axis_tdata_1),                                    // output wire [63 : 0] rx_axis_tdata_2
  .rx_axis_tdata_3(mac_rx_axis_tdata_0),                                    // output wire [63 : 0] rx_axis_tdata_3
  .rx_axis_tlast_0(mac_rx_axis_tlast_3),                                    // output wire rx_axis_tlast_0
  .rx_axis_tlast_1(mac_rx_axis_tlast_2),                                    // output wire rx_axis_tlast_1
  .rx_axis_tlast_2(mac_rx_axis_tlast_1),                                    // output wire rx_axis_tlast_2
  .rx_axis_tlast_3(mac_rx_axis_tlast_0),                                    // output wire rx_axis_tlast_3
  .rx_axis_tkeep_0(mac_rx_axis_tkeep_3),                                    // output wire [7 : 0] rx_axis_tkeep_0
  .rx_axis_tkeep_1(mac_rx_axis_tkeep_2),                                    // output wire [7 : 0] rx_axis_tkeep_1
  .rx_axis_tkeep_2(mac_rx_axis_tkeep_1),                                    // output wire [7 : 0] rx_axis_tkeep_2
  .rx_axis_tkeep_3(mac_rx_axis_tkeep_0),                                    // output wire [7 : 0] rx_axis_tkeep_3
  .rx_axis_tuser_0(mac_rx_axis_tuser_3),                                    // output wire rx_axis_tuser_0
  .rx_axis_tuser_1(mac_rx_axis_tuser_2),                                    // output wire rx_axis_tuser_1
  .rx_axis_tuser_2(mac_rx_axis_tuser_1),                                    // output wire rx_axis_tuser_2
  .rx_axis_tuser_3(mac_rx_axis_tuser_0),                                    // output wire rx_axis_tuser_3
  .ctl_rx_enable_0(1'b1),                                    // input wire ctl_rx_enable_0
  .ctl_rx_enable_1(1'b1),                                    // input wire ctl_rx_enable_1
  .ctl_rx_enable_2(1'b1),                                    // input wire ctl_rx_enable_2
  .ctl_rx_enable_3(1'b1),                                    // input wire ctl_rx_enable_3
  .ctl_rx_check_preamble_0(1'b1),                    // input wire ctl_rx_check_preamble_0
  .ctl_rx_check_preamble_1(1'b1),                    // input wire ctl_rx_check_preamble_1
  .ctl_rx_check_preamble_2(1'b1),                    // input wire ctl_rx_check_preamble_2
  .ctl_rx_check_preamble_3(1'b1),                    // input wire ctl_rx_check_preamble_3
  .ctl_rx_check_sfd_0(1'b1),                              // input wire ctl_rx_check_sfd_0
  .ctl_rx_check_sfd_1(1'b1),                              // input wire ctl_rx_check_sfd_1
  .ctl_rx_check_sfd_2(1'b1),                              // input wire ctl_rx_check_sfd_2
  .ctl_rx_check_sfd_3(1'b1),                              // input wire ctl_rx_check_sfd_3
  .ctl_rx_force_resync_0(1'b0),                        // input wire ctl_rx_force_resync_0
  .ctl_rx_force_resync_1(1'b0),                        // input wire ctl_rx_force_resync_1
  .ctl_rx_force_resync_2(1'b0),                        // input wire ctl_rx_force_resync_2
  .ctl_rx_force_resync_3(1'b0),                        // input wire ctl_rx_force_resync_3
  .ctl_rx_delete_fcs_0(1'b1),                            // input wire ctl_rx_delete_fcs_0
  .ctl_rx_delete_fcs_1(1'b1),                            // input wire ctl_rx_delete_fcs_1
  .ctl_rx_delete_fcs_2(1'b1),                            // input wire ctl_rx_delete_fcs_2
  .ctl_rx_delete_fcs_3(1'b1),                            // input wire ctl_rx_delete_fcs_3
  .ctl_rx_ignore_fcs_0(1'b0),                            // input wire ctl_rx_ignore_fcs_0
  .ctl_rx_ignore_fcs_1(1'b0),                            // input wire ctl_rx_ignore_fcs_1
  .ctl_rx_ignore_fcs_2(1'b0),                            // input wire ctl_rx_ignore_fcs_2
  .ctl_rx_ignore_fcs_3(1'b0),                            // input wire ctl_rx_ignore_fcs_3
  .ctl_rx_max_packet_len_0(15'd16384),                    // input wire [14 : 0] ctl_rx_max_packet_len_0
  .ctl_rx_max_packet_len_1(15'd16384),                    // input wire [14 : 0] ctl_rx_max_packet_len_1
  .ctl_rx_max_packet_len_2(15'd16384),                    // input wire [14 : 0] ctl_rx_max_packet_len_2
  .ctl_rx_max_packet_len_3(15'd16384),                    // input wire [14 : 0] ctl_rx_max_packet_len_3
	  .ctl_rx_min_packet_len_0(8'd64),                    // input wire [7 : 0] ctl_rx_min_packet_len_0
	  .ctl_rx_min_packet_len_1(8'd64),                    // input wire [7 : 0] ctl_rx_min_packet_len_1
	  .ctl_rx_min_packet_len_2(8'd64),                    // input wire [7 : 0] ctl_rx_min_packet_len_2
	  .ctl_rx_min_packet_len_3(8'd64),                    // input wire [7 : 0] ctl_rx_min_packet_len_3
	  .ctl_rx_custom_preamble_enable_0(1'b0),          // input wire ctl_rx_custom_preamble_enable_0
	  .ctl_rx_custom_preamble_enable_1(1'b0),          // input wire ctl_rx_custom_preamble_enable_1
	  .ctl_rx_custom_preamble_enable_2(1'b0),          // input wire ctl_rx_custom_preamble_enable_2
	  .ctl_rx_custom_preamble_enable_3(1'b0),          // input wire ctl_rx_custom_preamble_enable_3
	  .ctl_rx_process_lfi_0(1'b0),                          // input wire ctl_rx_process_lfi_0
  .ctl_rx_process_lfi_1(1'b0),                          // input wire ctl_rx_process_lfi_1
  .ctl_rx_process_lfi_2(1'b0),                          // input wire ctl_rx_process_lfi_2
  .ctl_rx_process_lfi_3(1'b0),                          // input wire ctl_rx_process_lfi_3
  .ctl_rx_test_pattern_0(1'b0),                        // input wire ctl_rx_test_pattern_0
  .ctl_rx_test_pattern_1(1'b0),                        // input wire ctl_rx_test_pattern_1
  .ctl_rx_test_pattern_2(1'b0),                        // input wire ctl_rx_test_pattern_2
  .ctl_rx_test_pattern_3(1'b0),                        // input wire ctl_rx_test_pattern_3
  .ctl_rx_data_pattern_select_0(1'b0),          // input wire ctl_rx_data_pattern_select_0
  .ctl_rx_data_pattern_select_1(1'b0),          // input wire ctl_rx_data_pattern_select_1
  .ctl_rx_data_pattern_select_2(1'b0),          // input wire ctl_rx_data_pattern_select_2
  .ctl_rx_data_pattern_select_3(1'b0),          // input wire ctl_rx_data_pattern_select_3
  .ctl_rx_test_pattern_enable_0(1'b0),          // input wire ctl_rx_test_pattern_enable_0
  .ctl_rx_test_pattern_enable_1(1'b0),          // input wire ctl_rx_test_pattern_enable_1
  .ctl_rx_test_pattern_enable_2(1'b0),          // input wire ctl_rx_test_pattern_enable_2
  .ctl_rx_test_pattern_enable_3(1'b0),          // input wire ctl_rx_test_pattern_enable_3
  .stat_rx_framing_err_0(stat_rx_framing_err_3),                        // output wire stat_rx_framing_err_0
  .stat_rx_framing_err_1(stat_rx_framing_err_2),                        // output wire stat_rx_framing_err_1
  .stat_rx_framing_err_2(stat_rx_framing_err_1),                        // output wire stat_rx_framing_err_2
  .stat_rx_framing_err_3(stat_rx_framing_err_0),                        // output wire stat_rx_framing_err_3
  .stat_rx_framing_err_valid_0(stat_rx_framing_err_valid_3),            // output wire stat_rx_framing_err_valid_0
  .stat_rx_framing_err_valid_1(stat_rx_framing_err_valid_2),            // output wire stat_rx_framing_err_valid_1
  .stat_rx_framing_err_valid_2(stat_rx_framing_err_valid_1),            // output wire stat_rx_framing_err_valid_2
  .stat_rx_framing_err_valid_3(stat_rx_framing_err_valid_0),            // output wire stat_rx_framing_err_valid_3
  .stat_rx_local_fault_0(stat_rx_local_fault_3),                        // output wire stat_rx_local_fault_0
  .stat_rx_local_fault_1(stat_rx_local_fault_2),                        // output wire stat_rx_local_fault_1
  .stat_rx_local_fault_2(stat_rx_local_fault_1),                        // output wire stat_rx_local_fault_2
  .stat_rx_local_fault_3(stat_rx_local_fault_0),                        // output wire stat_rx_local_fault_3
  .stat_rx_block_lock_0(stat_rx_block_lock_3),                          // output wire stat_rx_block_lock_0
  .stat_rx_block_lock_1(stat_rx_block_lock_2),                          // output wire stat_rx_block_lock_1
  .stat_rx_block_lock_2(stat_rx_block_lock_1),                          // output wire stat_rx_block_lock_2
  .stat_rx_block_lock_3(stat_rx_block_lock_0),                          // output wire stat_rx_block_lock_3
  .stat_rx_valid_ctrl_code_0(stat_rx_valid_ctrl_code_3),                // output wire stat_rx_valid_ctrl_code_0
  .stat_rx_valid_ctrl_code_1(stat_rx_valid_ctrl_code_2),                // output wire stat_rx_valid_ctrl_code_1
  .stat_rx_valid_ctrl_code_2(stat_rx_valid_ctrl_code_1),                // output wire stat_rx_valid_ctrl_code_2
  .stat_rx_valid_ctrl_code_3(stat_rx_valid_ctrl_code_0),                // output wire stat_rx_valid_ctrl_code_3
  .stat_rx_status_0(stat_rx_status_3),                                  // output wire stat_rx_status_0
  .stat_rx_status_1(stat_rx_status_2),                                  // output wire stat_rx_status_1
  .stat_rx_status_2(stat_rx_status_1),                                  // output wire stat_rx_status_2
  .stat_rx_status_3(stat_rx_status_0),                                  // output wire stat_rx_status_3
  .stat_rx_remote_fault_0(stat_rx_remote_fault_3),                      // output wire stat_rx_remote_fault_0
  .stat_rx_remote_fault_1(stat_rx_remote_fault_2),                      // output wire stat_rx_remote_fault_1
  .stat_rx_remote_fault_2(stat_rx_remote_fault_1),                      // output wire stat_rx_remote_fault_2
  .stat_rx_remote_fault_3(stat_rx_remote_fault_0),                      // output wire stat_rx_remote_fault_3
  .stat_rx_bad_fcs_0(stat_rx_bad_fcs_3),                                // output wire [1 : 0] stat_rx_bad_fcs_0
  .stat_rx_bad_fcs_1(stat_rx_bad_fcs_2),                                // output wire [1 : 0] stat_rx_bad_fcs_1
  .stat_rx_bad_fcs_2(stat_rx_bad_fcs_1),                                // output wire [1 : 0] stat_rx_bad_fcs_2
  .stat_rx_bad_fcs_3(stat_rx_bad_fcs_0),                                // output wire [1 : 0] stat_rx_bad_fcs_3
  .stat_rx_stomped_fcs_0(stat_rx_stomped_fcs_3),                        // output wire [1 : 0] stat_rx_stomped_fcs_0
  .stat_rx_stomped_fcs_1(stat_rx_stomped_fcs_2),                        // output wire [1 : 0] stat_rx_stomped_fcs_1
  .stat_rx_stomped_fcs_2(stat_rx_stomped_fcs_1),                        // output wire [1 : 0] stat_rx_stomped_fcs_2
  .stat_rx_stomped_fcs_3(stat_rx_stomped_fcs_0),                        // output wire [1 : 0] stat_rx_stomped_fcs_3
  .stat_rx_truncated_0(stat_rx_truncated_3),                            // output wire stat_rx_truncated_0
  .stat_rx_truncated_1(stat_rx_truncated_2),                            // output wire stat_rx_truncated_1
  .stat_rx_truncated_2(stat_rx_truncated_1),                            // output wire stat_rx_truncated_2
  .stat_rx_truncated_3(stat_rx_truncated_0),                            // output wire stat_rx_truncated_3
  .stat_rx_internal_local_fault_0(),      // output wire stat_rx_internal_local_fault_0
  .stat_rx_internal_local_fault_1(),      // output wire stat_rx_internal_local_fault_1
  .stat_rx_internal_local_fault_2(),      // output wire stat_rx_internal_local_fault_2
  .stat_rx_internal_local_fault_3(),      // output wire stat_rx_internal_local_fault_3
  .stat_rx_received_local_fault_0(),      // output wire stat_rx_received_local_fault_0
  .stat_rx_received_local_fault_1(),      // output wire stat_rx_received_local_fault_1
  .stat_rx_received_local_fault_2(),      // output wire stat_rx_received_local_fault_2
  .stat_rx_received_local_fault_3(),      // output wire stat_rx_received_local_fault_3
  .stat_rx_hi_ber_0(stat_rx_hi_ber_3),                                  // output wire stat_rx_hi_ber_0
  .stat_rx_hi_ber_1(stat_rx_hi_ber_2),                                  // output wire stat_rx_hi_ber_1
  .stat_rx_hi_ber_2(stat_rx_hi_ber_1),                                  // output wire stat_rx_hi_ber_2
  .stat_rx_hi_ber_3(stat_rx_hi_ber_0),                                  // output wire stat_rx_hi_ber_3
  .stat_rx_got_signal_os_0(stat_rx_got_signal_os_3),                    // output wire stat_rx_got_signal_os_0
  .stat_rx_got_signal_os_1(stat_rx_got_signal_os_2),                    // output wire stat_rx_got_signal_os_1
  .stat_rx_got_signal_os_2(stat_rx_got_signal_os_1),                    // output wire stat_rx_got_signal_os_2
  .stat_rx_got_signal_os_3(stat_rx_got_signal_os_0),                    // output wire stat_rx_got_signal_os_3
  .stat_rx_test_pattern_mismatch_0(),    // output wire stat_rx_test_pattern_mismatch_0
  .stat_rx_test_pattern_mismatch_1(),    // output wire stat_rx_test_pattern_mismatch_1
  .stat_rx_test_pattern_mismatch_2(),    // output wire stat_rx_test_pattern_mismatch_2
  .stat_rx_test_pattern_mismatch_3(),    // output wire stat_rx_test_pattern_mismatch_3
  .stat_rx_total_bytes_0(stat_rx_total_bytes_3),                        // output wire [3 : 0] stat_rx_total_bytes_0
  .stat_rx_total_bytes_1(stat_rx_total_bytes_2),                        // output wire [3 : 0] stat_rx_total_bytes_1
  .stat_rx_total_bytes_2(stat_rx_total_bytes_1),                        // output wire [3 : 0] stat_rx_total_bytes_2
  .stat_rx_total_bytes_3(stat_rx_total_bytes_0),                        // output wire [3 : 0] stat_rx_total_bytes_3
  .stat_rx_total_packets_0(stat_rx_total_packets_3),                    // output wire [1 : 0] stat_rx_total_packets_0
  .stat_rx_total_packets_1(stat_rx_total_packets_2),                    // output wire [1 : 0] stat_rx_total_packets_1
  .stat_rx_total_packets_2(stat_rx_total_packets_1),                    // output wire [1 : 0] stat_rx_total_packets_2
  .stat_rx_total_packets_3(stat_rx_total_packets_0),                    // output wire [1 : 0] stat_rx_total_packets_3
  .stat_rx_total_good_bytes_0(stat_rx_total_good_bytes_3),              // output wire [13 : 0] stat_rx_total_good_bytes_0
  .stat_rx_total_good_bytes_1(stat_rx_total_good_bytes_2),              // output wire [13 : 0] stat_rx_total_good_bytes_1
  .stat_rx_total_good_bytes_2(stat_rx_total_good_bytes_1),              // output wire [13 : 0] stat_rx_total_good_bytes_2
  .stat_rx_total_good_bytes_3(stat_rx_total_good_bytes_0),              // output wire [13 : 0] stat_rx_total_good_bytes_3
  .stat_rx_total_good_packets_0(stat_rx_total_good_packets_3),          // output wire stat_rx_total_good_packets_0
  .stat_rx_total_good_packets_1(stat_rx_total_good_packets_2),          // output wire stat_rx_total_good_packets_1
  .stat_rx_total_good_packets_2(stat_rx_total_good_packets_1),          // output wire stat_rx_total_good_packets_2
  .stat_rx_total_good_packets_3(stat_rx_total_good_packets_0),          // output wire stat_rx_total_good_packets_3
  .stat_rx_packet_bad_fcs_0(stat_rx_packet_bad_fcs_3),                  // output wire stat_rx_packet_bad_fcs_0
  .stat_rx_packet_bad_fcs_1(stat_rx_packet_bad_fcs_2),                  // output wire stat_rx_packet_bad_fcs_1
  .stat_rx_packet_bad_fcs_2(stat_rx_packet_bad_fcs_1),                  // output wire stat_rx_packet_bad_fcs_2
  .stat_rx_packet_bad_fcs_3(stat_rx_packet_bad_fcs_0),                  // output wire stat_rx_packet_bad_fcs_3

  .ctl_rx_forward_control_0         (1'b0  ),
  .ctl_rx_forward_control_1         (1'b0  ),
  .ctl_rx_forward_control_2         (1'b0  ),
  .ctl_rx_forward_control_3         (1'b0  ),
  .ctl_rx_pause_ack_0               (9'b0  ),
  .ctl_rx_pause_ack_1               (9'b0  ),
  .ctl_rx_pause_ack_2               (9'b0  ),
  .ctl_rx_pause_ack_3               (9'b0  ),
  .ctl_rx_check_ack_0               (1'b0  ),
  .ctl_rx_check_ack_1               (1'b0  ),
  .ctl_rx_check_ack_2               (1'b0  ),
  .ctl_rx_check_ack_3               (1'b0  ),
  .ctl_rx_pause_enable_0            (mac_pause_enable[3*9+:9] ),
  .ctl_rx_pause_enable_1            (mac_pause_enable[2*9+:9] ),
  .ctl_rx_pause_enable_2            (mac_pause_enable[1*9+:9] ),
  .ctl_rx_pause_enable_3            (mac_pause_enable[0*9+:9] ),
	  .ctl_rx_enable_gcp_0              (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_enable_gcp_1              (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_enable_gcp_2              (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_enable_gcp_3              (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_check_mcast_gcp_0         (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_check_mcast_gcp_1         (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_check_mcast_gcp_2         (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_check_mcast_gcp_3         (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_check_ucast_gcp_0         (1'b0                       ),
	  .ctl_rx_check_ucast_gcp_1         (1'b0                       ),
	  .ctl_rx_check_ucast_gcp_2         (1'b0                       ),
	  .ctl_rx_check_ucast_gcp_3         (1'b0                       ),
	  .ctl_rx_pause_da_ucast_0          (48'h0180c2000001           ),
	  .ctl_rx_pause_da_ucast_1          (48'h0180c2000001           ),
	  .ctl_rx_pause_da_ucast_2          (48'h0180c2000001           ),
	  .ctl_rx_pause_da_ucast_3          (48'h0180c2000001           ),
	  .ctl_rx_check_sa_gcp_0            (1'b0                       ),
	  .ctl_rx_check_sa_gcp_1            (1'b0                       ),
	  .ctl_rx_check_sa_gcp_2            (1'b0                       ),
	  .ctl_rx_check_sa_gcp_3            (1'b0                       ),
	  .ctl_rx_pause_sa_0                (48'd0                      ),
	  .ctl_rx_pause_sa_1                (48'd0                      ),
	  .ctl_rx_pause_sa_2                (48'd0                      ),
	  .ctl_rx_pause_sa_3                (48'd0                      ),
	  .ctl_rx_check_etype_gcp_0         (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_check_etype_gcp_1         (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_check_etype_gcp_2         (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_check_etype_gcp_3         (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_etype_gcp_0               (16'h8808                   ),
	  .ctl_rx_etype_gcp_1               (16'h8808                   ),
	  .ctl_rx_etype_gcp_2               (16'h8808                   ),
	  .ctl_rx_etype_gcp_3               (16'h8808                   ),
	  .ctl_rx_check_opcode_gcp_0        (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_check_opcode_gcp_1        (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_check_opcode_gcp_2        (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_check_opcode_gcp_3        (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_opcode_min_gcp_0          (16'h0001                   ),
	  .ctl_rx_opcode_min_gcp_1          (16'h0001                   ),
	  .ctl_rx_opcode_min_gcp_2          (16'h0001                   ),
	  .ctl_rx_opcode_min_gcp_3          (16'h0001                   ),
	  .ctl_rx_opcode_max_gcp_0          (16'h0001                   ),
	  .ctl_rx_opcode_max_gcp_1          (16'h0001                   ),
	  .ctl_rx_opcode_max_gcp_2          (16'h0001                   ),
	  .ctl_rx_opcode_max_gcp_3          (16'h0001                   ),
	  .ctl_rx_enable_pcp_0              (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_enable_pcp_1              (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_enable_pcp_2              (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_enable_pcp_3              (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_check_mcast_pcp_0         (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_check_mcast_pcp_1         (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_check_mcast_pcp_2         (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_check_mcast_pcp_3         (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_check_ucast_pcp_0         (1'b0                       ),
	  .ctl_rx_check_ucast_pcp_1         (1'b0                       ),
	  .ctl_rx_check_ucast_pcp_2         (1'b0                       ),
	  .ctl_rx_check_ucast_pcp_3         (1'b0                       ),
	  .ctl_rx_pause_da_mcast_0          (48'h0180c2000001           ),
	  .ctl_rx_pause_da_mcast_1          (48'h0180c2000001           ),
	  .ctl_rx_pause_da_mcast_2          (48'h0180c2000001           ),
	  .ctl_rx_pause_da_mcast_3          (48'h0180c2000001           ),
	  .ctl_rx_check_sa_pcp_0            (1'b0                       ),
	  .ctl_rx_check_sa_pcp_1            (1'b0                       ),
	  .ctl_rx_check_sa_pcp_2            (1'b0                       ),
	  .ctl_rx_check_sa_pcp_3            (1'b0                       ),
	  .ctl_rx_check_etype_pcp_0         (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_check_etype_pcp_1         (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_check_etype_pcp_2         (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_check_etype_pcp_3         (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_etype_pcp_0               (16'h8808                   ),
	  .ctl_rx_etype_pcp_1               (16'h8808                   ),
	  .ctl_rx_etype_pcp_2               (16'h8808                   ),
	  .ctl_rx_etype_pcp_3               (16'h8808                   ),
	  .ctl_rx_check_opcode_pcp_0        (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_check_opcode_pcp_1        (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_check_opcode_pcp_2        (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_check_opcode_pcp_3        (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_opcode_min_pcp_0          (16'h0101                   ),
	  .ctl_rx_opcode_min_pcp_1          (16'h0101                   ),
	  .ctl_rx_opcode_min_pcp_2          (16'h0101                   ),
	  .ctl_rx_opcode_min_pcp_3          (16'h0101                   ),
	  .ctl_rx_opcode_max_pcp_0          (16'h0101                   ),
	  .ctl_rx_opcode_max_pcp_1          (16'h0101                   ),
	  .ctl_rx_opcode_max_pcp_2          (16'h0101                   ),
	  .ctl_rx_opcode_max_pcp_3          (16'h0101                   ),
	  .ctl_rx_enable_gpp_0              (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_enable_gpp_1              (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_enable_gpp_2              (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_enable_gpp_3              (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_check_mcast_gpp_0         (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_check_mcast_gpp_1         (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_check_mcast_gpp_2         (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_check_mcast_gpp_3         (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_check_ucast_gpp_0         (1'b0                       ),
	  .ctl_rx_check_ucast_gpp_1         (1'b0                       ),
	  .ctl_rx_check_ucast_gpp_2         (1'b0                       ),
	  .ctl_rx_check_ucast_gpp_3         (1'b0                       ),
	  .ctl_rx_check_sa_gpp_0            (1'b0                       ),
	  .ctl_rx_check_sa_gpp_1            (1'b0                       ),
	  .ctl_rx_check_sa_gpp_2            (1'b0                       ),
	  .ctl_rx_check_sa_gpp_3            (1'b0                       ),
	  .ctl_rx_check_etype_gpp_0         (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_check_etype_gpp_1         (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_check_etype_gpp_2         (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_check_etype_gpp_3         (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_etype_gpp_0               (16'h8808                   ),
	  .ctl_rx_etype_gpp_1               (16'h8808                   ),
	  .ctl_rx_etype_gpp_2               (16'h8808                   ),
	  .ctl_rx_etype_gpp_3               (16'h8808                   ),
	  .ctl_rx_check_opcode_gpp_0        (mac_pause_enable[3*9+8]    ),
	  .ctl_rx_check_opcode_gpp_1        (mac_pause_enable[2*9+8]    ),
	  .ctl_rx_check_opcode_gpp_2        (mac_pause_enable[1*9+8]    ),
	  .ctl_rx_check_opcode_gpp_3        (mac_pause_enable[0*9+8]    ),
	  .ctl_rx_opcode_gpp_0              (16'h0001                   ),
	  .ctl_rx_opcode_gpp_1              (16'h0001                   ),
	  .ctl_rx_opcode_gpp_2              (16'h0001                   ),
	  .ctl_rx_opcode_gpp_3              (16'h0001                   ),
	  .ctl_rx_enable_ppp_0              (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_enable_ppp_1              (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_enable_ppp_2              (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_enable_ppp_3              (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_check_mcast_ppp_0         (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_check_mcast_ppp_1         (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_check_mcast_ppp_2         (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_check_mcast_ppp_3         (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_check_ucast_ppp_0         (1'b0                       ),
	  .ctl_rx_check_ucast_ppp_1         (1'b0                       ),
	  .ctl_rx_check_ucast_ppp_2         (1'b0                       ),
	  .ctl_rx_check_ucast_ppp_3         (1'b0                       ),
	  .ctl_rx_check_sa_ppp_0            (1'b0                       ),
	  .ctl_rx_check_sa_ppp_1            (1'b0                       ),
	  .ctl_rx_check_sa_ppp_2            (1'b0                       ),
	  .ctl_rx_check_sa_ppp_3            (1'b0                       ),
	  .ctl_rx_check_etype_ppp_0         (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_check_etype_ppp_1         (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_check_etype_ppp_2         (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_check_etype_ppp_3         (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_etype_ppp_0               (16'h8808                   ),
	  .ctl_rx_etype_ppp_1               (16'h8808                   ),
	  .ctl_rx_etype_ppp_2               (16'h8808                   ),
	  .ctl_rx_etype_ppp_3               (16'h8808                   ),
	  .ctl_rx_check_opcode_ppp_0        (|mac_pause_enable[3*9+:8]  ),
	  .ctl_rx_check_opcode_ppp_1        (|mac_pause_enable[2*9+:8]  ),
	  .ctl_rx_check_opcode_ppp_2        (|mac_pause_enable[1*9+:8]  ),
	  .ctl_rx_check_opcode_ppp_3        (|mac_pause_enable[0*9+:8]  ),
	  .ctl_rx_opcode_ppp_0              (16'h0101                   ),
	  .ctl_rx_opcode_ppp_1              (16'h0101                   ),
	  .ctl_rx_opcode_ppp_2              (16'h0101                   ),
	  .ctl_rx_opcode_ppp_3              (16'h0101                   ),
	  .stat_rx_pause_0                  (stat_rx_pause[3]           ),                          
	  .stat_rx_pause_1                  (stat_rx_pause[2]           ),                          
	  .stat_rx_pause_2                  (stat_rx_pause[1]           ),                          
	  .stat_rx_pause_3                  (stat_rx_pause[0]           ),                          
	  .stat_rx_user_pause_0             (stat_rx_user_pause[3]      ),                          
	  .stat_rx_user_pause_1             (stat_rx_user_pause[2]      ),                          
	  .stat_rx_user_pause_2             (stat_rx_user_pause[1]      ),                          
	  .stat_rx_user_pause_3             (stat_rx_user_pause[0]      ),                          
	  .stat_rx_pause_valid_0            (stat_rx_pause_valid[3*9+:9]),                          
	  .stat_rx_pause_valid_1            (stat_rx_pause_valid[2*9+:9]),                          
	  .stat_rx_pause_valid_2            (stat_rx_pause_valid[1*9+:9]),                          
	  .stat_rx_pause_valid_3            (stat_rx_pause_valid[0*9+:9]),                          
	  .stat_rx_pause_quanta0_0          (stat_rx_pause_quanta0[3*16+:16]),                          
	  .stat_rx_pause_quanta0_1          (stat_rx_pause_quanta0[2*16+:16]),                          
	  .stat_rx_pause_quanta0_2          (stat_rx_pause_quanta0[1*16+:16]),                          
	  .stat_rx_pause_quanta0_3          (stat_rx_pause_quanta0[0*16+:16]),                          
	  .stat_rx_pause_quanta1_0          (stat_rx_pause_quanta1[3*16+:16]),                          
	  .stat_rx_pause_quanta1_1          (stat_rx_pause_quanta1[2*16+:16]),                          
	  .stat_rx_pause_quanta1_2          (stat_rx_pause_quanta1[1*16+:16]),                          
	  .stat_rx_pause_quanta1_3          (stat_rx_pause_quanta1[0*16+:16]),                          
	  .stat_rx_pause_quanta2_0          (stat_rx_pause_quanta2[3*16+:16]),                          
	  .stat_rx_pause_quanta2_1          (stat_rx_pause_quanta2[2*16+:16]),                          
	  .stat_rx_pause_quanta2_2          (stat_rx_pause_quanta2[1*16+:16]),                          
	  .stat_rx_pause_quanta2_3          (stat_rx_pause_quanta2[0*16+:16]),                          
	  .stat_rx_pause_quanta3_0          (stat_rx_pause_quanta3[3*16+:16]),                          
	  .stat_rx_pause_quanta3_1          (stat_rx_pause_quanta3[2*16+:16]),                          
	  .stat_rx_pause_quanta3_2          (stat_rx_pause_quanta3[1*16+:16]),                          
	  .stat_rx_pause_quanta3_3          (stat_rx_pause_quanta3[0*16+:16]),                          
	  .stat_rx_pause_quanta4_0          (stat_rx_pause_quanta4[3*16+:16]),                          
	  .stat_rx_pause_quanta4_1          (stat_rx_pause_quanta4[2*16+:16]),                          
	  .stat_rx_pause_quanta4_2          (stat_rx_pause_quanta4[1*16+:16]),                          
	  .stat_rx_pause_quanta4_3          (stat_rx_pause_quanta4[0*16+:16]),                          
	  .stat_rx_pause_quanta5_0          (stat_rx_pause_quanta5[3*16+:16]),                          
	  .stat_rx_pause_quanta5_1          (stat_rx_pause_quanta5[2*16+:16]),                          
	  .stat_rx_pause_quanta5_2          (stat_rx_pause_quanta5[1*16+:16]),                          
	  .stat_rx_pause_quanta5_3          (stat_rx_pause_quanta5[0*16+:16]),                          
	  .stat_rx_pause_quanta6_0          (stat_rx_pause_quanta6[3*16+:16]),                          
	  .stat_rx_pause_quanta6_1          (stat_rx_pause_quanta6[2*16+:16]),                          
	  .stat_rx_pause_quanta6_2          (stat_rx_pause_quanta6[1*16+:16]),                          
	  .stat_rx_pause_quanta6_3          (stat_rx_pause_quanta6[0*16+:16]),                          
	  .stat_rx_pause_quanta7_0          (stat_rx_pause_quanta7[3*16+:16]),                          
	  .stat_rx_pause_quanta7_1          (stat_rx_pause_quanta7[2*16+:16]),                          
	  .stat_rx_pause_quanta7_2          (stat_rx_pause_quanta7[1*16+:16]),                          
	  .stat_rx_pause_quanta7_3          (stat_rx_pause_quanta7[0*16+:16]),                          
	  .stat_rx_pause_quanta8_0          (stat_rx_pause_quanta8[3*16+:16]),                          
	  .stat_rx_pause_quanta8_1          (stat_rx_pause_quanta8[2*16+:16]),                          
	  .stat_rx_pause_quanta8_2          (stat_rx_pause_quanta8[1*16+:16]),                          
	  .stat_rx_pause_quanta8_3          (stat_rx_pause_quanta8[0*16+:16]),                          
  .stat_rx_pause_req_0              (stat_rx_pause_req[3*9+:9]),
  .stat_rx_pause_req_1              (stat_rx_pause_req[2*9+:9]),
  .stat_rx_pause_req_2              (stat_rx_pause_req[1*9+:9]),
  .stat_rx_pause_req_3              (stat_rx_pause_req[0*9+:9]),

	  .ctl_tx_pause_enable_0            (mac_pause_enable[3*9+:9] ),
	  .ctl_tx_pause_enable_1            (mac_pause_enable[2*9+:9] ),
	  .ctl_tx_pause_enable_2            (mac_pause_enable[1*9+:9] ),
	  .ctl_tx_pause_enable_3            (mac_pause_enable[0*9+:9] ),
	  .ctl_tx_pause_req_0               (ctl_tx_pause_req[3*9+:9] ),
	  .ctl_tx_pause_req_1               (ctl_tx_pause_req[2*9+:9] ),
	  .ctl_tx_pause_req_2               (ctl_tx_pause_req[1*9+:9] ),
	  .ctl_tx_pause_req_3               (ctl_tx_pause_req[0*9+:9] ),
	  .ctl_tx_resend_pause_0            (1'b0                     ),
	  .ctl_tx_resend_pause_1            (1'b0                     ),
	  .ctl_tx_resend_pause_2            (1'b0                     ),
	  .ctl_tx_resend_pause_3            (1'b0                     ),

  .ctl_tx_pause_quanta0_0           (16'hffff),
  .ctl_tx_pause_quanta1_0           (16'hffff),
  .ctl_tx_pause_quanta2_0           (16'hffff),
  .ctl_tx_pause_quanta3_0           (16'hffff),
  .ctl_tx_pause_quanta4_0           (16'hffff),
  .ctl_tx_pause_quanta5_0           (16'hffff),
  .ctl_tx_pause_quanta6_0           (16'hffff),
  .ctl_tx_pause_quanta7_0           (16'hffff),
  .ctl_tx_pause_quanta8_0           (16'hffff),
  .ctl_tx_pause_quanta0_1           (16'hffff),
  .ctl_tx_pause_quanta1_1           (16'hffff),
  .ctl_tx_pause_quanta2_1           (16'hffff),
  .ctl_tx_pause_quanta3_1           (16'hffff),
  .ctl_tx_pause_quanta4_1           (16'hffff),
  .ctl_tx_pause_quanta5_1           (16'hffff),
  .ctl_tx_pause_quanta6_1           (16'hffff),
  .ctl_tx_pause_quanta7_1           (16'hffff),
  .ctl_tx_pause_quanta8_1           (16'hffff),
  .ctl_tx_pause_quanta0_2           (16'hffff),
  .ctl_tx_pause_quanta1_2           (16'hffff),
  .ctl_tx_pause_quanta2_2           (16'hffff),
  .ctl_tx_pause_quanta3_2           (16'hffff),
  .ctl_tx_pause_quanta4_2           (16'hffff),
  .ctl_tx_pause_quanta5_2           (16'hffff),
  .ctl_tx_pause_quanta6_2           (16'hffff),
  .ctl_tx_pause_quanta7_2           (16'hffff),
  .ctl_tx_pause_quanta8_2           (16'hffff),
  .ctl_tx_pause_quanta0_3           (16'hffff),
  .ctl_tx_pause_quanta1_3           (16'hffff),
  .ctl_tx_pause_quanta2_3           (16'hffff),
  .ctl_tx_pause_quanta3_3           (16'hffff),
  .ctl_tx_pause_quanta4_3           (16'hffff),
  .ctl_tx_pause_quanta5_3           (16'hffff),
  .ctl_tx_pause_quanta6_3           (16'hffff),
  .ctl_tx_pause_quanta7_3           (16'hffff),
  .ctl_tx_pause_quanta8_3           (16'hffff),
  .ctl_tx_pause_refresh_timer0_0    (16'hffff),
  .ctl_tx_pause_refresh_timer1_0    (16'hffff),
  .ctl_tx_pause_refresh_timer2_0    (16'hffff),
  .ctl_tx_pause_refresh_timer3_0    (16'hffff),
  .ctl_tx_pause_refresh_timer4_0    (16'hffff),
  .ctl_tx_pause_refresh_timer5_0    (16'hffff),
  .ctl_tx_pause_refresh_timer6_0    (16'hffff),
  .ctl_tx_pause_refresh_timer7_0    (16'hffff),
  .ctl_tx_pause_refresh_timer8_0    (16'hffff),
  .ctl_tx_pause_refresh_timer0_1    (16'hffff),
  .ctl_tx_pause_refresh_timer1_1    (16'hffff),
  .ctl_tx_pause_refresh_timer2_1    (16'hffff),
  .ctl_tx_pause_refresh_timer3_1    (16'hffff),
  .ctl_tx_pause_refresh_timer4_1    (16'hffff),
  .ctl_tx_pause_refresh_timer5_1    (16'hffff),
  .ctl_tx_pause_refresh_timer6_1    (16'hffff),
  .ctl_tx_pause_refresh_timer7_1    (16'hffff),
  .ctl_tx_pause_refresh_timer8_1    (16'hffff),
  .ctl_tx_pause_refresh_timer0_2    (16'hffff),
  .ctl_tx_pause_refresh_timer1_2    (16'hffff),
  .ctl_tx_pause_refresh_timer2_2    (16'hffff),
  .ctl_tx_pause_refresh_timer3_2    (16'hffff),
  .ctl_tx_pause_refresh_timer4_2    (16'hffff),
  .ctl_tx_pause_refresh_timer5_2    (16'hffff),
  .ctl_tx_pause_refresh_timer6_2    (16'hffff),
  .ctl_tx_pause_refresh_timer7_2    (16'hffff),
  .ctl_tx_pause_refresh_timer8_2    (16'hffff),
  .ctl_tx_pause_refresh_timer0_3    (16'hffff),
  .ctl_tx_pause_refresh_timer1_3    (16'hffff),
  .ctl_tx_pause_refresh_timer2_3    (16'hffff),
  .ctl_tx_pause_refresh_timer3_3    (16'hffff),
  .ctl_tx_pause_refresh_timer4_3    (16'hffff),
  .ctl_tx_pause_refresh_timer5_3    (16'hffff),
  .ctl_tx_pause_refresh_timer6_3    (16'hffff),
  .ctl_tx_pause_refresh_timer7_3    (16'hffff),
  .ctl_tx_pause_refresh_timer8_3    (16'hffff),

  .stat_rx_packet_64_bytes_0(stat_rx_packet_64_bytes_3),                // output wire stat_rx_packet_64_bytes_0
  .stat_rx_packet_64_bytes_1(stat_rx_packet_64_bytes_2),                // output wire stat_rx_packet_64_bytes_1
  .stat_rx_packet_64_bytes_2(stat_rx_packet_64_bytes_1),                // output wire stat_rx_packet_64_bytes_2
  .stat_rx_packet_64_bytes_3(stat_rx_packet_64_bytes_0),                // output wire stat_rx_packet_64_bytes_3
  .stat_rx_packet_65_127_bytes_0(stat_rx_packet_65_127_bytes_3),        // output wire stat_rx_packet_65_127_bytes_0
  .stat_rx_packet_65_127_bytes_1(stat_rx_packet_65_127_bytes_2),        // output wire stat_rx_packet_65_127_bytes_1
  .stat_rx_packet_65_127_bytes_2(stat_rx_packet_65_127_bytes_1),        // output wire stat_rx_packet_65_127_bytes_2
  .stat_rx_packet_65_127_bytes_3(stat_rx_packet_65_127_bytes_0),        // output wire stat_rx_packet_65_127_bytes_3
  .stat_rx_packet_128_255_bytes_0(stat_rx_packet_128_255_bytes_3),      // output wire stat_rx_packet_128_255_bytes_0
  .stat_rx_packet_128_255_bytes_1(stat_rx_packet_128_255_bytes_2),      // output wire stat_rx_packet_128_255_bytes_1
  .stat_rx_packet_128_255_bytes_2(stat_rx_packet_128_255_bytes_1),      // output wire stat_rx_packet_128_255_bytes_2
  .stat_rx_packet_128_255_bytes_3(stat_rx_packet_128_255_bytes_0),      // output wire stat_rx_packet_128_255_bytes_3
  .stat_rx_packet_256_511_bytes_0(stat_rx_packet_256_511_bytes_3),      // output wire stat_rx_packet_256_511_bytes_0
  .stat_rx_packet_256_511_bytes_1(stat_rx_packet_256_511_bytes_2),      // output wire stat_rx_packet_256_511_bytes_1
  .stat_rx_packet_256_511_bytes_2(stat_rx_packet_256_511_bytes_1),      // output wire stat_rx_packet_256_511_bytes_2
  .stat_rx_packet_256_511_bytes_3(stat_rx_packet_256_511_bytes_0),      // output wire stat_rx_packet_256_511_bytes_3
  .stat_rx_packet_512_1023_bytes_0(stat_rx_packet_512_1023_bytes_3),    // output wire stat_rx_packet_512_1023_bytes_0
  .stat_rx_packet_512_1023_bytes_1(stat_rx_packet_512_1023_bytes_2),    // output wire stat_rx_packet_512_1023_bytes_1
  .stat_rx_packet_512_1023_bytes_2(stat_rx_packet_512_1023_bytes_1),    // output wire stat_rx_packet_512_1023_bytes_2
  .stat_rx_packet_512_1023_bytes_3(stat_rx_packet_512_1023_bytes_0),    // output wire stat_rx_packet_512_1023_bytes_3
  .stat_rx_packet_1024_1518_bytes_0(stat_rx_packet_1024_1518_bytes_3),  // output wire stat_rx_packet_1024_1518_bytes_0
  .stat_rx_packet_1024_1518_bytes_1(stat_rx_packet_1024_1518_bytes_2),  // output wire stat_rx_packet_1024_1518_bytes_1
  .stat_rx_packet_1024_1518_bytes_2(stat_rx_packet_1024_1518_bytes_1),  // output wire stat_rx_packet_1024_1518_bytes_2
  .stat_rx_packet_1024_1518_bytes_3(stat_rx_packet_1024_1518_bytes_0),  // output wire stat_rx_packet_1024_1518_bytes_3
  .stat_rx_packet_1519_1522_bytes_0(stat_rx_packet_1519_1522_bytes_3),  // output wire stat_rx_packet_1519_1522_bytes_0
  .stat_rx_packet_1519_1522_bytes_1(stat_rx_packet_1519_1522_bytes_2),  // output wire stat_rx_packet_1519_1522_bytes_1
  .stat_rx_packet_1519_1522_bytes_2(stat_rx_packet_1519_1522_bytes_1),  // output wire stat_rx_packet_1519_1522_bytes_2
  .stat_rx_packet_1519_1522_bytes_3(stat_rx_packet_1519_1522_bytes_0),  // output wire stat_rx_packet_1519_1522_bytes_3
  .stat_rx_packet_1523_1548_bytes_0(stat_rx_packet_1523_1548_bytes_3),  // output wire stat_rx_packet_1523_1548_bytes_0
  .stat_rx_packet_1523_1548_bytes_1(stat_rx_packet_1523_1548_bytes_2),  // output wire stat_rx_packet_1523_1548_bytes_1
  .stat_rx_packet_1523_1548_bytes_2(stat_rx_packet_1523_1548_bytes_1),  // output wire stat_rx_packet_1523_1548_bytes_2
  .stat_rx_packet_1523_1548_bytes_3(stat_rx_packet_1523_1548_bytes_0),  // output wire stat_rx_packet_1523_1548_bytes_3
  .stat_rx_packet_1549_2047_bytes_0(stat_rx_packet_1549_2047_bytes_3),  // output wire stat_rx_packet_1549_2047_bytes_0
  .stat_rx_packet_1549_2047_bytes_1(stat_rx_packet_1549_2047_bytes_2),  // output wire stat_rx_packet_1549_2047_bytes_1
  .stat_rx_packet_1549_2047_bytes_2(stat_rx_packet_1549_2047_bytes_1),  // output wire stat_rx_packet_1549_2047_bytes_2
  .stat_rx_packet_1549_2047_bytes_3(stat_rx_packet_1549_2047_bytes_0),  // output wire stat_rx_packet_1549_2047_bytes_3
  .stat_rx_packet_2048_4095_bytes_0(stat_rx_packet_2048_4095_bytes_3),  // output wire stat_rx_packet_2048_4095_bytes_0
  .stat_rx_packet_2048_4095_bytes_1(stat_rx_packet_2048_4095_bytes_2),  // output wire stat_rx_packet_2048_4095_bytes_1
  .stat_rx_packet_2048_4095_bytes_2(stat_rx_packet_2048_4095_bytes_1),  // output wire stat_rx_packet_2048_4095_bytes_2
  .stat_rx_packet_2048_4095_bytes_3(stat_rx_packet_2048_4095_bytes_0),  // output wire stat_rx_packet_2048_4095_bytes_3
  .stat_rx_packet_4096_8191_bytes_0(stat_rx_packet_4096_8191_bytes_3),  // output wire stat_rx_packet_4096_8191_bytes_0
  .stat_rx_packet_4096_8191_bytes_1(stat_rx_packet_4096_8191_bytes_2),  // output wire stat_rx_packet_4096_8191_bytes_1
  .stat_rx_packet_4096_8191_bytes_2(stat_rx_packet_4096_8191_bytes_1),  // output wire stat_rx_packet_4096_8191_bytes_2
  .stat_rx_packet_4096_8191_bytes_3(stat_rx_packet_4096_8191_bytes_0),  // output wire stat_rx_packet_4096_8191_bytes_3
  .stat_rx_packet_8192_9215_bytes_0(stat_rx_packet_8192_9215_bytes_3),  // output wire stat_rx_packet_8192_9215_bytes_0
  .stat_rx_packet_8192_9215_bytes_1(stat_rx_packet_8192_9215_bytes_2),  // output wire stat_rx_packet_8192_9215_bytes_1
  .stat_rx_packet_8192_9215_bytes_2(stat_rx_packet_8192_9215_bytes_1),  // output wire stat_rx_packet_8192_9215_bytes_2
  .stat_rx_packet_8192_9215_bytes_3(stat_rx_packet_8192_9215_bytes_0),  // output wire stat_rx_packet_8192_9215_bytes_3
  .stat_rx_packet_small_0(stat_rx_packet_small_3),                      // output wire stat_rx_packet_small_0
  .stat_rx_packet_small_1(stat_rx_packet_small_2),                      // output wire stat_rx_packet_small_1
  .stat_rx_packet_small_2(stat_rx_packet_small_1),                      // output wire stat_rx_packet_small_2
  .stat_rx_packet_small_3(stat_rx_packet_small_0),                      // output wire stat_rx_packet_small_3
  .stat_rx_packet_large_0(stat_rx_packet_large_3),                      // output wire stat_rx_packet_large_0
  .stat_rx_packet_large_1(stat_rx_packet_large_2),                      // output wire stat_rx_packet_large_1
  .stat_rx_packet_large_2(stat_rx_packet_large_1),                      // output wire stat_rx_packet_large_2
  .stat_rx_packet_large_3(stat_rx_packet_large_0),                      // output wire stat_rx_packet_large_3
  .stat_rx_unicast_0(),                                // output wire stat_rx_unicast_0
  .stat_rx_unicast_1(),                                // output wire stat_rx_unicast_1
  .stat_rx_unicast_2(),                                // output wire stat_rx_unicast_2
  .stat_rx_unicast_3(),                                // output wire stat_rx_unicast_3
  .stat_rx_multicast_0(),                            // output wire stat_rx_multicast_0
  .stat_rx_multicast_1(),                            // output wire stat_rx_multicast_1
  .stat_rx_multicast_2(),                            // output wire stat_rx_multicast_2
  .stat_rx_multicast_3(),                            // output wire stat_rx_multicast_3
  .stat_rx_broadcast_0(),                            // output wire stat_rx_broadcast_0
  .stat_rx_broadcast_1(),                            // output wire stat_rx_broadcast_1
  .stat_rx_broadcast_2(),                            // output wire stat_rx_broadcast_2
  .stat_rx_broadcast_3(),                            // output wire stat_rx_broadcast_3
  .stat_rx_oversize_0(stat_rx_oversize_3),                              // output wire stat_rx_oversize_0
  .stat_rx_oversize_1(stat_rx_oversize_2),                              // output wire stat_rx_oversize_1
  .stat_rx_oversize_2(stat_rx_oversize_1),                              // output wire stat_rx_oversize_2
  .stat_rx_oversize_3(stat_rx_oversize_0),                              // output wire stat_rx_oversize_3
  .stat_rx_toolong_0(stat_rx_toolong_3),                                // output wire stat_rx_toolong_0
  .stat_rx_toolong_1(stat_rx_toolong_2),                                // output wire stat_rx_toolong_1
  .stat_rx_toolong_2(stat_rx_toolong_1),                                // output wire stat_rx_toolong_2
  .stat_rx_toolong_3(stat_rx_toolong_0),                                // output wire stat_rx_toolong_3
  .stat_rx_undersize_0(stat_rx_undersize_3),                            // output wire stat_rx_undersize_0
  .stat_rx_undersize_1(stat_rx_undersize_2),                            // output wire stat_rx_undersize_1
  .stat_rx_undersize_2(stat_rx_undersize_1),                            // output wire stat_rx_undersize_2
  .stat_rx_undersize_3(stat_rx_undersize_0),                            // output wire stat_rx_undersize_3
  .stat_rx_fragment_0(stat_rx_fragment_3),                              // output wire stat_rx_fragment_0
  .stat_rx_fragment_1(stat_rx_fragment_2),                              // output wire stat_rx_fragment_1
  .stat_rx_fragment_2(stat_rx_fragment_1),                              // output wire stat_rx_fragment_2
  .stat_rx_fragment_3(stat_rx_fragment_0),                              // output wire stat_rx_fragment_3
  .stat_rx_vlan_0(),                                      // output wire stat_rx_vlan_0
  .stat_rx_vlan_1(),                                      // output wire stat_rx_vlan_1
  .stat_rx_vlan_2(),                                      // output wire stat_rx_vlan_2
  .stat_rx_vlan_3(),                                      // output wire stat_rx_vlan_3
  .stat_rx_inrangeerr_0(),                          // output wire stat_rx_inrangeerr_0
  .stat_rx_inrangeerr_1(),                          // output wire stat_rx_inrangeerr_1
  .stat_rx_inrangeerr_2(),                          // output wire stat_rx_inrangeerr_2
  .stat_rx_inrangeerr_3(),                          // output wire stat_rx_inrangeerr_3
  .stat_rx_jabber_0(stat_rx_jabber_3),                                  // output wire stat_rx_jabber_0
  .stat_rx_jabber_1(stat_rx_jabber_2),                                  // output wire stat_rx_jabber_1
  .stat_rx_jabber_2(stat_rx_jabber_1),                                  // output wire stat_rx_jabber_2
  .stat_rx_jabber_3(stat_rx_jabber_0),                                  // output wire stat_rx_jabber_3
  .stat_rx_bad_code_0(stat_rx_bad_code_3),                              // output wire stat_rx_bad_code_0
  .stat_rx_bad_code_1(stat_rx_bad_code_2),                              // output wire stat_rx_bad_code_1
  .stat_rx_bad_code_2(stat_rx_bad_code_1),                              // output wire stat_rx_bad_code_2
  .stat_rx_bad_code_3(stat_rx_bad_code_0),                              // output wire stat_rx_bad_code_3
  .stat_rx_bad_sfd_0(stat_rx_bad_sfd_3),                                // output wire stat_rx_bad_sfd_0
  .stat_rx_bad_sfd_1(stat_rx_bad_sfd_2),                                // output wire stat_rx_bad_sfd_1
  .stat_rx_bad_sfd_2(stat_rx_bad_sfd_1),                                // output wire stat_rx_bad_sfd_2
  .stat_rx_bad_sfd_3(stat_rx_bad_sfd_0),                                // output wire stat_rx_bad_sfd_3
  .stat_rx_bad_preamble_0(stat_rx_bad_preamble_3),                      // output wire stat_rx_bad_preamble_0
  .stat_rx_bad_preamble_1(stat_rx_bad_preamble_2),                      // output wire stat_rx_bad_preamble_1
  .stat_rx_bad_preamble_2(stat_rx_bad_preamble_1),                      // output wire stat_rx_bad_preamble_2
  .stat_rx_bad_preamble_3(stat_rx_bad_preamble_0),                      // output wire stat_rx_bad_preamble_3
  .tx_reset_0(1'b0),                                              // input wire tx_reset_0
  .tx_reset_1(1'b0),                                              // input wire tx_reset_1
  .tx_reset_2(1'b0),                                              // input wire tx_reset_2
  .tx_reset_3(1'b0),                                              // input wire tx_reset_3
  .user_tx_reset_0(cmac3_tx_reset),                                    // output wire user_tx_reset_0
  .user_tx_reset_1(cmac2_tx_reset),                                    // output wire user_tx_reset_1
  .user_tx_reset_2(cmac1_tx_reset),                                    // output wire user_tx_reset_2
  .user_tx_reset_3(cmac0_tx_reset),                                    // output wire user_tx_reset_3
  .tx_axis_tready_0(mac_tx_axis_tready_3),                                  // output wire tx_axis_tready_0
  .tx_axis_tready_1(mac_tx_axis_tready_2),                                  // output wire tx_axis_tready_1
  .tx_axis_tready_2(mac_tx_axis_tready_1),                                  // output wire tx_axis_tready_2
  .tx_axis_tready_3(mac_tx_axis_tready_0),                                  // output wire tx_axis_tready_3
  .tx_axis_tvalid_0(mac_tx_axis_tvalid_3),                                  // input wire tx_axis_tvalid_0
  .tx_axis_tvalid_1(mac_tx_axis_tvalid_2),                                  // input wire tx_axis_tvalid_1
  .tx_axis_tvalid_2(mac_tx_axis_tvalid_1),                                  // input wire tx_axis_tvalid_2
  .tx_axis_tvalid_3(mac_tx_axis_tvalid_0),                                  // input wire tx_axis_tvalid_3
  .tx_axis_tdata_0(mac_tx_axis_tdata_3),                                    // input wire [63 : 0] tx_axis_tdata_0
  .tx_axis_tdata_1(mac_tx_axis_tdata_2),                                    // input wire [63 : 0] tx_axis_tdata_1
  .tx_axis_tdata_2(mac_tx_axis_tdata_1),                                    // input wire [63 : 0] tx_axis_tdata_2
  .tx_axis_tdata_3(mac_tx_axis_tdata_0),                                    // input wire [63 : 0] tx_axis_tdata_3
  .tx_axis_tlast_0(mac_tx_axis_tlast_3),                                    // input wire tx_axis_tlast_0
  .tx_axis_tlast_1(mac_tx_axis_tlast_2),                                    // input wire tx_axis_tlast_1
  .tx_axis_tlast_2(mac_tx_axis_tlast_1),                                    // input wire tx_axis_tlast_2
  .tx_axis_tlast_3(mac_tx_axis_tlast_0),                                    // input wire tx_axis_tlast_3
  .tx_axis_tkeep_0(mac_tx_axis_tkeep_3),                                    // input wire [7 : 0] tx_axis_tkeep_0
  .tx_axis_tkeep_1(mac_tx_axis_tkeep_2),                                    // input wire [7 : 0] tx_axis_tkeep_1
  .tx_axis_tkeep_2(mac_tx_axis_tkeep_1),                                    // input wire [7 : 0] tx_axis_tkeep_2
  .tx_axis_tkeep_3(mac_tx_axis_tkeep_0),                                    // input wire [7 : 0] tx_axis_tkeep_3
  .tx_axis_tuser_0(1'b0),                                    // input wire tx_axis_tuser_0
  .tx_axis_tuser_1(1'b0),                                    // input wire tx_axis_tuser_1
  .tx_axis_tuser_2(1'b0),                                    // input wire tx_axis_tuser_2
  .tx_axis_tuser_3(1'b0),                                    // input wire tx_axis_tuser_3
  .tx_unfout_0(),                                            // output wire tx_unfout_0
  .tx_unfout_1(),                                            // output wire tx_unfout_1
  .tx_unfout_2(),                                            // output wire tx_unfout_2
  .tx_unfout_3(),                                            // output wire tx_unfout_3
	  .tx_preamblein_0(56'd0),                                    // input wire [55 : 0] tx_preamblein_0
	  .rx_preambleout_0(),                                        // output wire [55 : 0] rx_preambleout_0
	  .tx_preamblein_1(56'd0),                                    // input wire [55 : 0] tx_preamblein_1
	  .rx_preambleout_1(),                                        // output wire [55 : 0] rx_preambleout_1
	  .tx_preamblein_2(56'd0),                                    // input wire [55 : 0] tx_preamblein_2
	  .rx_preambleout_2(),                                        // output wire [55 : 0] rx_preambleout_2
	  .tx_preamblein_3(56'd0),                                    // input wire [55 : 0] tx_preamblein_3
	  .rx_preambleout_3(),                                        // output wire [55 : 0] rx_preambleout_3
	  .stat_tx_local_fault_0(stat_tx_local_fault_3),                        // output wire stat_tx_local_fault_0
  .stat_tx_local_fault_1(stat_tx_local_fault_2),                        // output wire stat_tx_local_fault_1
  .stat_tx_local_fault_2(stat_tx_local_fault_1),                        // output wire stat_tx_local_fault_2
  .stat_tx_local_fault_3(stat_tx_local_fault_0),                        // output wire stat_tx_local_fault_3
  .stat_tx_total_bytes_0(stat_tx_total_bytes_3),                        // output wire [3 : 0] stat_tx_total_bytes_0
  .stat_tx_total_bytes_1(stat_tx_total_bytes_2),                        // output wire [3 : 0] stat_tx_total_bytes_1
  .stat_tx_total_bytes_2(stat_tx_total_bytes_1),                        // output wire [3 : 0] stat_tx_total_bytes_2
  .stat_tx_total_bytes_3(stat_tx_total_bytes_0),                        // output wire [3 : 0] stat_tx_total_bytes_3
  .stat_tx_total_packets_0(stat_tx_total_packets_3),                    // output wire stat_tx_total_packets_0
  .stat_tx_total_packets_1(stat_tx_total_packets_2),                    // output wire stat_tx_total_packets_1
  .stat_tx_total_packets_2(stat_tx_total_packets_1),                    // output wire stat_tx_total_packets_2
  .stat_tx_total_packets_3(stat_tx_total_packets_0),                    // output wire stat_tx_total_packets_3
  .stat_tx_total_good_bytes_0(stat_tx_total_good_bytes_3),              // output wire [13 : 0] stat_tx_total_good_bytes_0
  .stat_tx_total_good_bytes_1(stat_tx_total_good_bytes_2),              // output wire [13 : 0] stat_tx_total_good_bytes_1
  .stat_tx_total_good_bytes_2(stat_tx_total_good_bytes_1),              // output wire [13 : 0] stat_tx_total_good_bytes_2
  .stat_tx_total_good_bytes_3(stat_tx_total_good_bytes_0),              // output wire [13 : 0] stat_tx_total_good_bytes_3
  .stat_tx_total_good_packets_0(stat_tx_total_good_packets_3),          // output wire stat_tx_total_good_packets_0
  .stat_tx_total_good_packets_1(stat_tx_total_good_packets_2),          // output wire stat_tx_total_good_packets_1
  .stat_tx_total_good_packets_2(stat_tx_total_good_packets_1),          // output wire stat_tx_total_good_packets_2
  .stat_tx_total_good_packets_3(stat_tx_total_good_packets_0),          // output wire stat_tx_total_good_packets_3
  .stat_tx_bad_fcs_0(stat_tx_bad_fcs_3),                                // output wire stat_tx_bad_fcs_0
  .stat_tx_bad_fcs_1(stat_tx_bad_fcs_2),                                // output wire stat_tx_bad_fcs_1
  .stat_tx_bad_fcs_2(stat_tx_bad_fcs_1),                                // output wire stat_tx_bad_fcs_2
  .stat_tx_bad_fcs_3(stat_tx_bad_fcs_0),                                // output wire stat_tx_bad_fcs_3
  .stat_tx_packet_64_bytes_0(stat_tx_packet_64_bytes_3),                // output wire stat_tx_packet_64_bytes_0
  .stat_tx_packet_64_bytes_1(stat_tx_packet_64_bytes_2),                // output wire stat_tx_packet_64_bytes_1
  .stat_tx_packet_64_bytes_2(stat_tx_packet_64_bytes_1),                // output wire stat_tx_packet_64_bytes_2
  .stat_tx_packet_64_bytes_3(stat_tx_packet_64_bytes_0),                // output wire stat_tx_packet_64_bytes_3
  .stat_tx_packet_65_127_bytes_0(stat_tx_packet_65_127_bytes_3),        // output wire stat_tx_packet_65_127_bytes_0
  .stat_tx_packet_65_127_bytes_1(stat_tx_packet_65_127_bytes_2),        // output wire stat_tx_packet_65_127_bytes_1
  .stat_tx_packet_65_127_bytes_2(stat_tx_packet_65_127_bytes_1),        // output wire stat_tx_packet_65_127_bytes_2
  .stat_tx_packet_65_127_bytes_3(stat_tx_packet_65_127_bytes_0),        // output wire stat_tx_packet_65_127_bytes_3
  .stat_tx_packet_128_255_bytes_0(stat_tx_packet_128_255_bytes_3),      // output wire stat_tx_packet_128_255_bytes_0
  .stat_tx_packet_128_255_bytes_1(stat_tx_packet_128_255_bytes_2),      // output wire stat_tx_packet_128_255_bytes_1
  .stat_tx_packet_128_255_bytes_2(stat_tx_packet_128_255_bytes_1),      // output wire stat_tx_packet_128_255_bytes_2
  .stat_tx_packet_128_255_bytes_3(stat_tx_packet_128_255_bytes_0),      // output wire stat_tx_packet_128_255_bytes_3
  .stat_tx_packet_256_511_bytes_0(stat_tx_packet_256_511_bytes_3),      // output wire stat_tx_packet_256_511_bytes_0
  .stat_tx_packet_256_511_bytes_1(stat_tx_packet_256_511_bytes_2),      // output wire stat_tx_packet_256_511_bytes_1
  .stat_tx_packet_256_511_bytes_2(stat_tx_packet_256_511_bytes_1),      // output wire stat_tx_packet_256_511_bytes_2
  .stat_tx_packet_256_511_bytes_3(stat_tx_packet_256_511_bytes_0),      // output wire stat_tx_packet_256_511_bytes_3
  .stat_tx_packet_512_1023_bytes_0(stat_tx_packet_512_1023_bytes_3),    // output wire stat_tx_packet_512_1023_bytes_0
  .stat_tx_packet_512_1023_bytes_1(stat_tx_packet_512_1023_bytes_2),    // output wire stat_tx_packet_512_1023_bytes_1
  .stat_tx_packet_512_1023_bytes_2(stat_tx_packet_512_1023_bytes_1),    // output wire stat_tx_packet_512_1023_bytes_2
  .stat_tx_packet_512_1023_bytes_3(stat_tx_packet_512_1023_bytes_0),    // output wire stat_tx_packet_512_1023_bytes_3
  .stat_tx_packet_1024_1518_bytes_0(stat_tx_packet_1024_1518_bytes_3),  // output wire stat_tx_packet_1024_1518_bytes_0
  .stat_tx_packet_1024_1518_bytes_1(stat_tx_packet_1024_1518_bytes_2),  // output wire stat_tx_packet_1024_1518_bytes_1
  .stat_tx_packet_1024_1518_bytes_2(stat_tx_packet_1024_1518_bytes_1),  // output wire stat_tx_packet_1024_1518_bytes_2
  .stat_tx_packet_1024_1518_bytes_3(stat_tx_packet_1024_1518_bytes_0),  // output wire stat_tx_packet_1024_1518_bytes_3
  .stat_tx_packet_1519_1522_bytes_0(stat_tx_packet_1519_1522_bytes_3),  // output wire stat_tx_packet_1519_1522_bytes_0
  .stat_tx_packet_1519_1522_bytes_1(stat_tx_packet_1519_1522_bytes_2),  // output wire stat_tx_packet_1519_1522_bytes_1
  .stat_tx_packet_1519_1522_bytes_2(stat_tx_packet_1519_1522_bytes_1),  // output wire stat_tx_packet_1519_1522_bytes_2
  .stat_tx_packet_1519_1522_bytes_3(stat_tx_packet_1519_1522_bytes_0),  // output wire stat_tx_packet_1519_1522_bytes_3
  .stat_tx_packet_1523_1548_bytes_0(stat_tx_packet_1523_1548_bytes_3),  // output wire stat_tx_packet_1523_1548_bytes_0
  .stat_tx_packet_1523_1548_bytes_1(stat_tx_packet_1523_1548_bytes_2),  // output wire stat_tx_packet_1523_1548_bytes_1
  .stat_tx_packet_1523_1548_bytes_2(stat_tx_packet_1523_1548_bytes_1),  // output wire stat_tx_packet_1523_1548_bytes_2
  .stat_tx_packet_1523_1548_bytes_3(stat_tx_packet_1523_1548_bytes_0),  // output wire stat_tx_packet_1523_1548_bytes_3
  .stat_tx_packet_1549_2047_bytes_0(stat_tx_packet_1549_2047_bytes_3),  // output wire stat_tx_packet_1549_2047_bytes_0
  .stat_tx_packet_1549_2047_bytes_1(stat_tx_packet_1549_2047_bytes_2),  // output wire stat_tx_packet_1549_2047_bytes_1
  .stat_tx_packet_1549_2047_bytes_2(stat_tx_packet_1549_2047_bytes_1),  // output wire stat_tx_packet_1549_2047_bytes_2
  .stat_tx_packet_1549_2047_bytes_3(stat_tx_packet_1549_2047_bytes_0),  // output wire stat_tx_packet_1549_2047_bytes_3
  .stat_tx_packet_2048_4095_bytes_0(stat_tx_packet_2048_4095_bytes_3),  // output wire stat_tx_packet_2048_4095_bytes_0
  .stat_tx_packet_2048_4095_bytes_1(stat_tx_packet_2048_4095_bytes_2),  // output wire stat_tx_packet_2048_4095_bytes_1
  .stat_tx_packet_2048_4095_bytes_2(stat_tx_packet_2048_4095_bytes_1),  // output wire stat_tx_packet_2048_4095_bytes_2
  .stat_tx_packet_2048_4095_bytes_3(stat_tx_packet_2048_4095_bytes_0),  // output wire stat_tx_packet_2048_4095_bytes_3
  .stat_tx_packet_4096_8191_bytes_0(stat_tx_packet_4096_8191_bytes_3),  // output wire stat_tx_packet_4096_8191_bytes_0
  .stat_tx_packet_4096_8191_bytes_1(stat_tx_packet_4096_8191_bytes_2),  // output wire stat_tx_packet_4096_8191_bytes_1
  .stat_tx_packet_4096_8191_bytes_2(stat_tx_packet_4096_8191_bytes_1),  // output wire stat_tx_packet_4096_8191_bytes_2
  .stat_tx_packet_4096_8191_bytes_3(stat_tx_packet_4096_8191_bytes_0),  // output wire stat_tx_packet_4096_8191_bytes_3
  .stat_tx_packet_8192_9215_bytes_0(stat_tx_packet_8192_9215_bytes_3),  // output wire stat_tx_packet_8192_9215_bytes_0
  .stat_tx_packet_8192_9215_bytes_1(stat_tx_packet_8192_9215_bytes_2),  // output wire stat_tx_packet_8192_9215_bytes_1
  .stat_tx_packet_8192_9215_bytes_2(stat_tx_packet_8192_9215_bytes_1),  // output wire stat_tx_packet_8192_9215_bytes_2
  .stat_tx_packet_8192_9215_bytes_3(stat_tx_packet_8192_9215_bytes_0),  // output wire stat_tx_packet_8192_9215_bytes_3
  .stat_tx_packet_small_0(stat_tx_packet_small_3),                      // output wire stat_tx_packet_small_0
  .stat_tx_packet_small_1(stat_tx_packet_small_2),                      // output wire stat_tx_packet_small_1
  .stat_tx_packet_small_2(stat_tx_packet_small_1),                      // output wire stat_tx_packet_small_2
  .stat_tx_packet_small_3(stat_tx_packet_small_0),                      // output wire stat_tx_packet_small_3
  .stat_tx_packet_large_0(stat_tx_packet_large_3),                      // output wire stat_tx_packet_large_0
  .stat_tx_packet_large_1(stat_tx_packet_large_2),                      // output wire stat_tx_packet_large_1
  .stat_tx_packet_large_2(stat_tx_packet_large_1),                      // output wire stat_tx_packet_large_2
  .stat_tx_packet_large_3(stat_tx_packet_large_0),                      // output wire stat_tx_packet_large_3
  .stat_tx_unicast_0(),                                // output wire stat_tx_unicast_0
  .stat_tx_unicast_1(),                                // output wire stat_tx_unicast_1
  .stat_tx_unicast_2(),                                // output wire stat_tx_unicast_2
  .stat_tx_unicast_3(),                                // output wire stat_tx_unicast_3
  .stat_tx_multicast_0(),                            // output wire stat_tx_multicast_0
  .stat_tx_multicast_1(),                            // output wire stat_tx_multicast_1
  .stat_tx_multicast_2(),                            // output wire stat_tx_multicast_2
  .stat_tx_multicast_3(),                            // output wire stat_tx_multicast_3
  .stat_tx_broadcast_0(),                            // output wire stat_tx_broadcast_0
  .stat_tx_broadcast_1(),                            // output wire stat_tx_broadcast_1
  .stat_tx_broadcast_2(),                            // output wire stat_tx_broadcast_2
  .stat_tx_broadcast_3(),                            // output wire stat_tx_broadcast_3
	  .stat_tx_vlan_0(),                                      // output wire stat_tx_vlan_0
	  .stat_tx_vlan_1(),                                      // output wire stat_tx_vlan_1
	  .stat_tx_vlan_2(),                                      // output wire stat_tx_vlan_2
	  .stat_tx_vlan_3(),                                      // output wire stat_tx_vlan_3
	  .stat_tx_frame_error_0(stat_tx_frame_error_3),                        // output wire stat_tx_frame_error_0
	  .stat_tx_frame_error_1(stat_tx_frame_error_2),                        // output wire stat_tx_frame_error_1
	  .stat_tx_frame_error_2(stat_tx_frame_error_1),                        // output wire stat_tx_frame_error_2
	  .stat_tx_frame_error_3(stat_tx_frame_error_0),                        // output wire stat_tx_frame_error_3
	  .stat_tx_pause_0(),                                    // output wire stat_tx_pause_0
	  .stat_tx_pause_1(),                                    // output wire stat_tx_pause_1
	  .stat_tx_pause_2(),                                    // output wire stat_tx_pause_2
	  .stat_tx_pause_3(),                                    // output wire stat_tx_pause_3
	  .stat_tx_user_pause_0(),                          // output wire stat_tx_user_pause_0
	  .stat_tx_user_pause_1(),                          // output wire stat_tx_user_pause_1
	  .stat_tx_user_pause_2(),                          // output wire stat_tx_user_pause_2
	  .stat_tx_user_pause_3(),                          // output wire stat_tx_user_pause_3
		  .stat_tx_pause_valid_0(),                        // output wire [8 : 0] stat_tx_pause_valid_0
		  .stat_tx_pause_valid_1(),                        // output wire [8 : 0] stat_tx_pause_valid_1
		  .stat_tx_pause_valid_2(),                        // output wire [8 : 0] stat_tx_pause_valid_2
		  .stat_tx_pause_valid_3(),                        // output wire [8 : 0] stat_tx_pause_valid_3
		  .ctl_tx_da_gpp_0(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_gpp_0
		  .ctl_tx_da_gpp_1(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_gpp_1
		  .ctl_tx_da_gpp_2(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_gpp_2
		  .ctl_tx_da_gpp_3(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_gpp_3
		  .ctl_tx_sa_gpp_0(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_gpp_0
		  .ctl_tx_sa_gpp_1(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_gpp_1
		  .ctl_tx_sa_gpp_2(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_gpp_2
		  .ctl_tx_sa_gpp_3(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_gpp_3
		  .ctl_tx_ethertype_gpp_0(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_gpp_0
		  .ctl_tx_ethertype_gpp_1(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_gpp_1
		  .ctl_tx_ethertype_gpp_2(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_gpp_2
		  .ctl_tx_ethertype_gpp_3(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_gpp_3
		  .ctl_tx_opcode_gpp_0(16'h0001),                            // input wire [15 : 0] ctl_tx_opcode_gpp_0
		  .ctl_tx_opcode_gpp_1(16'h0001),                            // input wire [15 : 0] ctl_tx_opcode_gpp_1
		  .ctl_tx_opcode_gpp_2(16'h0001),                            // input wire [15 : 0] ctl_tx_opcode_gpp_2
		  .ctl_tx_opcode_gpp_3(16'h0001),                            // input wire [15 : 0] ctl_tx_opcode_gpp_3
		  .ctl_tx_da_ppp_0(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_ppp_0
		  .ctl_tx_da_ppp_1(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_ppp_1
		  .ctl_tx_da_ppp_2(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_ppp_2
		  .ctl_tx_da_ppp_3(48'h0180c2000001),                                    // input wire [47 : 0] ctl_tx_da_ppp_3
		  .ctl_tx_sa_ppp_0(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_ppp_0
		  .ctl_tx_sa_ppp_1(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_ppp_1
		  .ctl_tx_sa_ppp_2(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_ppp_2
		  .ctl_tx_sa_ppp_3(48'd0),                                    // input wire [47 : 0] ctl_tx_sa_ppp_3
		  .ctl_tx_ethertype_ppp_0(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_ppp_0
		  .ctl_tx_ethertype_ppp_1(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_ppp_1
		  .ctl_tx_ethertype_ppp_2(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_ppp_2
		  .ctl_tx_ethertype_ppp_3(16'h8808),                      // input wire [15 : 0] ctl_tx_ethertype_ppp_3
		  .ctl_tx_opcode_ppp_0(16'h0101),                            // input wire [15 : 0] ctl_tx_opcode_ppp_0
		  .ctl_tx_opcode_ppp_1(16'h0101),                            // input wire [15 : 0] ctl_tx_opcode_ppp_1
		  .ctl_tx_opcode_ppp_2(16'h0101),                            // input wire [15 : 0] ctl_tx_opcode_ppp_2
		  .ctl_tx_opcode_ppp_3(16'h0101),                            // input wire [15 : 0] ctl_tx_opcode_ppp_3
		  .ctl_tx_enable_0(1'b1),                                    // input wire ctl_tx_enable_0
  .ctl_tx_enable_1(1'b1),                                    // input wire ctl_tx_enable_1
  .ctl_tx_enable_2(1'b1),                                    // input wire ctl_tx_enable_2
  .ctl_tx_enable_3(1'b1),                                    // input wire ctl_tx_enable_3
  .ctl_tx_send_rfi_0(ctl_tx_send_rfi_3),                                // input wire ctl_tx_send_rfi_0
  .ctl_tx_send_rfi_1(ctl_tx_send_rfi_2),                                // input wire ctl_tx_send_rfi_1
  .ctl_tx_send_rfi_2(ctl_tx_send_rfi_1),                                // input wire ctl_tx_send_rfi_2
  .ctl_tx_send_rfi_3(ctl_tx_send_rfi_0),                                // input wire ctl_tx_send_rfi_3
  .ctl_tx_send_lfi_0(1'b0),                                // input wire ctl_tx_send_lfi_0
  .ctl_tx_send_lfi_1(1'b0),                                // input wire ctl_tx_send_lfi_1
  .ctl_tx_send_lfi_2(1'b0),                                // input wire ctl_tx_send_lfi_2
  .ctl_tx_send_lfi_3(1'b0),                                // input wire ctl_tx_send_lfi_3
  .ctl_tx_send_idle_0(1'b0),                              // input wire ctl_tx_send_idle_0
  .ctl_tx_send_idle_1(1'b0),                              // input wire ctl_tx_send_idle_1
  .ctl_tx_send_idle_2(1'b0),                              // input wire ctl_tx_send_idle_2
  .ctl_tx_send_idle_3(1'b0),                              // input wire ctl_tx_send_idle_3
  .ctl_tx_fcs_ins_enable_0(1'b1),                    // input wire ctl_tx_fcs_ins_enable_0
  .ctl_tx_fcs_ins_enable_1(1'b1),                    // input wire ctl_tx_fcs_ins_enable_1
  .ctl_tx_fcs_ins_enable_2(1'b1),                    // input wire ctl_tx_fcs_ins_enable_2
  .ctl_tx_fcs_ins_enable_3(1'b1),                    // input wire ctl_tx_fcs_ins_enable_3
  .ctl_tx_ignore_fcs_0(1'b0),                            // input wire ctl_tx_ignore_fcs_0
  .ctl_tx_ignore_fcs_1(1'b0),                            // input wire ctl_tx_ignore_fcs_1
  .ctl_tx_ignore_fcs_2(1'b0),                            // input wire ctl_tx_ignore_fcs_2
  .ctl_tx_ignore_fcs_3(1'b0),                            // input wire ctl_tx_ignore_fcs_3
  .ctl_tx_test_pattern_0(1'b0),                        // input wire ctl_tx_test_pattern_0
  .ctl_tx_test_pattern_1(1'b0),                        // input wire ctl_tx_test_pattern_1
  .ctl_tx_test_pattern_2(1'b0),                        // input wire ctl_tx_test_pattern_2
  .ctl_tx_test_pattern_3(1'b0),                        // input wire ctl_tx_test_pattern_3
  .ctl_tx_test_pattern_enable_0(1'b0),          // input wire ctl_tx_test_pattern_enable_0
  .ctl_tx_test_pattern_enable_1(1'b0),          // input wire ctl_tx_test_pattern_enable_1
  .ctl_tx_test_pattern_enable_2(1'b0),          // input wire ctl_tx_test_pattern_enable_2
  .ctl_tx_test_pattern_enable_3(1'b0),          // input wire ctl_tx_test_pattern_enable_3
  .ctl_tx_test_pattern_select_0(1'b0),          // input wire ctl_tx_test_pattern_select_0
  .ctl_tx_test_pattern_select_1(1'b0),          // input wire ctl_tx_test_pattern_select_1
  .ctl_tx_test_pattern_select_2(1'b0),          // input wire ctl_tx_test_pattern_select_2
  .ctl_tx_test_pattern_select_3(1'b0),          // input wire ctl_tx_test_pattern_select_3
  .ctl_tx_data_pattern_select_0(1'b0),          // input wire ctl_tx_data_pattern_select_0
  .ctl_tx_data_pattern_select_1(1'b0),          // input wire ctl_tx_data_pattern_select_1
  .ctl_tx_data_pattern_select_2(1'b0),          // input wire ctl_tx_data_pattern_select_2
  .ctl_tx_data_pattern_select_3(1'b0),          // input wire ctl_tx_data_pattern_select_3
  .ctl_tx_test_pattern_seed_a_0(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_a_0
  .ctl_tx_test_pattern_seed_a_1(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_a_1
  .ctl_tx_test_pattern_seed_a_2(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_a_2
  .ctl_tx_test_pattern_seed_a_3(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_a_3
	  .ctl_tx_test_pattern_seed_b_0(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_b_0
	  .ctl_tx_test_pattern_seed_b_1(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_b_1
	  .ctl_tx_test_pattern_seed_b_2(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_b_2
	  .ctl_tx_test_pattern_seed_b_3(58'd0),          // input wire [57 : 0] ctl_tx_test_pattern_seed_b_3
	  .ctl_tx_ipg_value_0(4'd12),                              // input wire [3 : 0] ctl_tx_ipg_value_0
	  .ctl_tx_ipg_value_1(4'd12),                              // input wire [3 : 0] ctl_tx_ipg_value_1
	  .ctl_tx_ipg_value_2(4'd12),                              // input wire [3 : 0] ctl_tx_ipg_value_2
	  .ctl_tx_ipg_value_3(4'd12),                              // input wire [3 : 0] ctl_tx_ipg_value_3
	  .ctl_tx_custom_preamble_enable_0(1'b0),    // input wire ctl_tx_custom_preamble_enable_0
	  .ctl_tx_custom_preamble_enable_1(1'b0),    // input wire ctl_tx_custom_preamble_enable_1
	  .ctl_tx_custom_preamble_enable_2(1'b0),    // input wire ctl_tx_custom_preamble_enable_2
	  .ctl_tx_custom_preamble_enable_3(1'b0),    // input wire ctl_tx_custom_preamble_enable_3
	  .gt_loopback_in_0(3'b000),                                  // input wire [2 : 0] gt_loopback_in_0
  .gt_loopback_in_1(3'b000),                                  // input wire [2 : 0] gt_loopback_in_1
  .gt_loopback_in_2(3'b000),                                  // input wire [2 : 0] gt_loopback_in_2
  .gt_loopback_in_3(3'b000),                                  // input wire [2 : 0] gt_loopback_in_3
  .qpllreset_in_0(1'b0)                                      // input wire qpllreset_in_0
);  
  
wire mac_speed_change;
xxv_ethernet_0_pkt_gen_mon i_xxv_ethernet_0_pkt_gen_mon_0
(
  .dclk                 (axil_aclk),
  .sys_reset            (~sys_rst_n),

//// GT DRP prots
  .gt_drpdo             (gt_drpdo_0),
  .gt_drprdy            (gt_drprdy_0),
  .gt_drpen             (gt_drpen_0),
  .gt_drpwe             (gt_drpwe_0),
  .gt_drpaddr           (gt_drpaddr_0),
  .gt_drpdi             (gt_drpdi_0),
  .txpllclksel          (txpllclksel_in_0),
  .rxpllclksel          (rxpllclksel_in_0),
  .txsysclksel          (txsysclksel_in_0),
  .rxsysclksel          (rxsysclksel_in_0),
  .rxdfecfokfcnum       (rxdfecfokfcnum_in_0),
  .rxafecfoken          (rxafecfoken_in_0),
  .mode_change          (mac_speed_change),
  .gt_drp_done          (gt_drp_done_0),
  .ctl_rx_rate_10g_25gn (ctl_rx_rate_10g_25gn_0)
);

xxv_ethernet_0_pkt_gen_mon i_xxv_ethernet_0_pkt_gen_mon_1
(
  .dclk                 (axil_aclk),
  .sys_reset            (~sys_rst_n),

//// GT DRP prots
  .gt_drpdo             (gt_drpdo_1),
  .gt_drprdy            (gt_drprdy_1),
  .gt_drpen             (gt_drpen_1),
  .gt_drpwe             (gt_drpwe_1),
  .gt_drpaddr           (gt_drpaddr_1),
  .gt_drpdi             (gt_drpdi_1),
  .txpllclksel          (txpllclksel_in_1),
  .rxpllclksel          (rxpllclksel_in_1),
  .txsysclksel          (txsysclksel_in_1),
  .rxsysclksel          (rxsysclksel_in_1),
  .rxdfecfokfcnum       (rxdfecfokfcnum_in_1),
  .rxafecfoken          (rxafecfoken_in_1),
  .mode_change          (mac_speed_change),
  .gt_drp_done          (gt_drp_done_1),
  .ctl_rx_rate_10g_25gn (ctl_rx_rate_10g_25gn_1)
);

xxv_ethernet_0_pkt_gen_mon i_xxv_ethernet_0_pkt_gen_mon_2
(
  .dclk                 (axil_aclk),
  .sys_reset            (~sys_rst_n),

//// GT DRP prots
  .gt_drpdo             (gt_drpdo_2),
  .gt_drprdy            (gt_drprdy_2),
  .gt_drpen             (gt_drpen_2),
  .gt_drpwe             (gt_drpwe_2),
  .gt_drpaddr           (gt_drpaddr_2),
  .gt_drpdi             (gt_drpdi_2),
  .txpllclksel          (txpllclksel_in_2),
  .rxpllclksel          (rxpllclksel_in_2),
  .txsysclksel          (txsysclksel_in_2),
  .rxsysclksel          (rxsysclksel_in_2),
  .rxdfecfokfcnum       (rxdfecfokfcnum_in_2),
  .rxafecfoken          (rxafecfoken_in_2),
  .mode_change          (mac_speed_change),
  .gt_drp_done          (gt_drp_done_2),
  .ctl_rx_rate_10g_25gn (ctl_rx_rate_10g_25gn_2)
);

xxv_ethernet_0_pkt_gen_mon i_xxv_ethernet_0_pkt_gen_mon_3
(
  .dclk                 (axil_aclk),
  .sys_reset            (~sys_rst_n),

//// GT DRP prots
  .gt_drpdo             (gt_drpdo_3),
  .gt_drprdy            (gt_drprdy_3),
  .gt_drpen             (gt_drpen_3),
  .gt_drpwe             (gt_drpwe_3),
  .gt_drpaddr           (gt_drpaddr_3),
  .gt_drpdi             (gt_drpdi_3),
  .txpllclksel          (txpllclksel_in_3),
  .rxpllclksel          (rxpllclksel_in_3),
  .txsysclksel          (txsysclksel_in_3),
  .rxsysclksel          (rxsysclksel_in_3),
  .rxdfecfokfcnum       (rxdfecfokfcnum_in_3),
  .rxafecfoken          (rxafecfoken_in_3),
  .mode_change          (mac_speed_change),
  .gt_drp_done          (gt_drp_done_3),
  .ctl_rx_rate_10g_25gn (ctl_rx_rate_10g_25gn_3)
);



//////////////////////////////////led/////////////////////////////

assign link_up0 = stat_rx_status_0;
assign link_up1 = stat_rx_status_1;
assign link_up2 = stat_rx_status_2;
assign link_up3 = stat_rx_status_3;  

assign qsfp0_link_led[0] = 0;    
assign qsfp0_link_led[1] = stat_rx_status_3;
assign qsfp0_link_led[2] = 0;

assign qsfp1_link_led[0] = 0;    
assign qsfp1_link_led[1] = stat_rx_status_2;
assign qsfp1_link_led[2] = 0;

assign qsfp2_link_led[0] = 0;    
assign qsfp2_link_led[1] = stat_rx_status_1;
assign qsfp2_link_led[2] = 0;  

assign qsfp3_link_led[0] = 0;    
assign qsfp3_link_led[1] = stat_rx_status_0;
assign qsfp3_link_led[2] = 0;    

assign qsfp0_act_led[0] = 0;
assign qsfp0_act_led[1] = qsfp3_act_led_rx;
assign qsfp0_act_led[2] = 0;

assign qsfp1_act_led[0] = 0;
assign qsfp1_act_led[1] = qsfp2_act_led_rx;
assign qsfp1_act_led[2] = 0;  

assign qsfp2_act_led[0] = 0;
assign qsfp2_act_led[1] = qsfp1_act_led_rx;
assign qsfp2_act_led[2] = 0;    

assign qsfp3_act_led[0] = 0;
assign qsfp3_act_led[1] = qsfp0_act_led_rx;
assign qsfp3_act_led[2] = 0; 

 sfp_led sfp_led_inst0
(
  .clk(cmac0_rx_clk),
  .reset(1'b0),
  .mac_rx_vld(mac_rx_axis_tvalid_0|mac_tx_axis_tvalid_0),
  .sfp_led(qsfp0_act_led_rx)
);

 sfp_led sfp_led_inst1
(
  .clk(cmac1_rx_clk),
  .reset(1'b0),
  .mac_rx_vld(mac_rx_axis_tvalid_1|mac_tx_axis_tvalid_1),
  .sfp_led(qsfp1_act_led_rx)
);

 sfp_led sfp_led_inst2
(
  .clk(cmac2_rx_clk),
  .reset(1'b0),
  .mac_rx_vld(mac_rx_axis_tvalid_2|mac_tx_axis_tvalid_2),
  .sfp_led(qsfp2_act_led_rx)
);

 sfp_led sfp_led_inst3
(
  .clk(cmac3_rx_clk),
  .reset(1'b0),
  .mac_rx_vld(mac_rx_axis_tvalid_3|mac_tx_axis_tvalid_3),
  .sfp_led(qsfp3_act_led_rx)
);  

 
//////////////////////////////////RX：MAC 64b → 512b → packet_rx_adapter////////////////////////////////////
// 测试仪（cmac_rx_if 字节反序 + pkt_rcv 规则过滤/统计 + byte_conver 反序回来）已删除。
// 两次反序互相抵消，所以去掉后包格式不变；直连 adapter 与 NM100-A（2X100G）一致。
wire[511:0] cmac0_rx_tdata;
wire[63:0]  cmac0_rx_tkeep;
wire        cmac0_rx_tvalid;
wire        cmac0_rx_tuser;
wire        cmac0_rx_tlast;

wire[511:0] cmac1_rx_tdata;
wire[63:0]  cmac1_rx_tkeep;
wire        cmac1_rx_tvalid;
wire        cmac1_rx_tuser;
wire        cmac1_rx_tlast;

wire[511:0] cmac2_rx_tdata;
wire[63:0]  cmac2_rx_tkeep;
wire        cmac2_rx_tvalid;
wire        cmac2_rx_tuser;
wire        cmac2_rx_tlast;

wire[511:0] cmac3_rx_tdata;
wire[63:0]  cmac3_rx_tkeep;
wire        cmac3_rx_tvalid;
wire        cmac3_rx_tuser;
wire        cmac3_rx_tlast;

axis_dwidth_converter_64_512_top axis_dwidth_converter_64_512_top_inst0(
  .aclk0                                           (cmac0_rx_clk),
  .aclk1                                           (cmac1_rx_clk),
  .aclk2                                           (cmac2_rx_clk),
  .aclk3                                           (cmac3_rx_clk),
  .aresetn0                                        (~cmac0_rx_reset),
  .aresetn1                                        (~cmac1_rx_reset),
  .aresetn2                                        (~cmac2_rx_reset),
  .aresetn3                                        (~cmac3_rx_reset),

  .s_axis0_tvalid                                  (mac_rx_axis_tvalid_0),
  .s_axis0_tid                                     (mac_rx_axis_tuser_0),
  .s_axis0_tready                                  (),
  .s_axis0_tdata                                   (mac_rx_axis_tdata_0),
  .s_axis0_tkeep                                   (mac_rx_axis_tkeep_0),
  .s_axis0_tlast                                   (mac_rx_axis_tlast_0),
  .m_axis0_tvalid                                  (cmac0_rx_tvalid),
  .m_axis0_tid                                     (cmac0_rx_tuser),
  .m_axis0_tready                                  (1'b1),
  .m_axis0_tdata                                   (cmac0_rx_tdata),
  .m_axis0_tkeep                                   (cmac0_rx_tkeep),
  .m_axis0_tlast                                   (cmac0_rx_tlast),

  .s_axis1_tvalid                                  (mac_rx_axis_tvalid_1),
  .s_axis1_tid                                     (mac_rx_axis_tuser_1),
  .s_axis1_tready                                  (),
  .s_axis1_tdata                                   (mac_rx_axis_tdata_1),
  .s_axis1_tkeep                                   (mac_rx_axis_tkeep_1),
  .s_axis1_tlast                                   (mac_rx_axis_tlast_1),
  .m_axis1_tvalid                                  (cmac1_rx_tvalid),
  .m_axis1_tid                                     (cmac1_rx_tuser),
  .m_axis1_tready                                  (1'b1),
  .m_axis1_tdata                                   (cmac1_rx_tdata),
  .m_axis1_tkeep                                   (cmac1_rx_tkeep),
  .m_axis1_tlast                                   (cmac1_rx_tlast),

  .s_axis2_tvalid                                  (mac_rx_axis_tvalid_2),
  .s_axis2_tid                                     (mac_rx_axis_tuser_2),
  .s_axis2_tready                                  (),
  .s_axis2_tdata                                   (mac_rx_axis_tdata_2),
  .s_axis2_tkeep                                   (mac_rx_axis_tkeep_2),
  .s_axis2_tlast                                   (mac_rx_axis_tlast_2),
  .m_axis2_tvalid                                  (cmac2_rx_tvalid),
  .m_axis2_tid                                     (cmac2_rx_tuser),
  .m_axis2_tready                                  (1'b1),
  .m_axis2_tdata                                   (cmac2_rx_tdata),
  .m_axis2_tkeep                                   (cmac2_rx_tkeep),
  .m_axis2_tlast                                   (cmac2_rx_tlast),

  .s_axis3_tvalid                                  (mac_rx_axis_tvalid_3),
  .s_axis3_tid                                     (mac_rx_axis_tuser_3),
  .s_axis3_tready                                  (),
  .s_axis3_tdata                                   (mac_rx_axis_tdata_3),
  .s_axis3_tkeep                                   (mac_rx_axis_tkeep_3),
  .s_axis3_tlast                                   (mac_rx_axis_tlast_3),
  .m_axis3_tvalid                                  (cmac3_rx_tvalid),
  .m_axis3_tid                                     (cmac3_rx_tuser),
  .m_axis3_tready                                  (1'b1),
  .m_axis3_tdata                                   (cmac3_rx_tdata),
  .m_axis3_tkeep                                   (cmac3_rx_tkeep),
  .m_axis3_tlast                                   (cmac3_rx_tlast)
);

wire          [0:0] axis_adapter_c2h0_tvalid;
wire        [511:0] axis_adapter_c2h0_tdata;
wire         [63:0] axis_adapter_c2h0_tkeep;
wire          [0:0] axis_adapter_c2h0_tlast;
wire         [15:0] axis_adapter_c2h0_tuser_size;
wire         [15:0] axis_adapter_c2h0_tuser_src;
wire         [15:0] axis_adapter_c2h0_tuser_dst;
wire          [0:0] axis_adapter_c2h0_tready;

wire          [0:0] axis_adapter_c2h1_tvalid;
wire        [511:0] axis_adapter_c2h1_tdata;
wire         [63:0] axis_adapter_c2h1_tkeep;
wire          [0:0] axis_adapter_c2h1_tlast;
wire         [15:0] axis_adapter_c2h1_tuser_size;
wire         [15:0] axis_adapter_c2h1_tuser_src;
wire         [15:0] axis_adapter_c2h1_tuser_dst;
wire          [0:0] axis_adapter_c2h1_tready;

wire          [0:0] axis_adapter_c2h2_tvalid;
wire        [511:0] axis_adapter_c2h2_tdata;
wire         [63:0] axis_adapter_c2h2_tkeep;
wire          [0:0] axis_adapter_c2h2_tlast;
wire         [15:0] axis_adapter_c2h2_tuser_size;
wire         [15:0] axis_adapter_c2h2_tuser_src;
wire         [15:0] axis_adapter_c2h2_tuser_dst;
wire          [0:0] axis_adapter_c2h2_tready;

wire          [0:0] axis_adapter_c2h3_tvalid;
wire        [511:0] axis_adapter_c2h3_tdata;
wire         [63:0] axis_adapter_c2h3_tkeep;
wire          [0:0] axis_adapter_c2h3_tlast;
wire         [15:0] axis_adapter_c2h3_tuser_size;
wire         [15:0] axis_adapter_c2h3_tuser_src;
wire         [15:0] axis_adapter_c2h3_tuser_dst;
wire          [0:0] axis_adapter_c2h3_tready;

packet_rx_adapter_top  packet_rx_adapter_top_inst(
    .m_axis_rx0_tvalid     (axis_adapter_c2h0_tvalid),
    .m_axis_rx0_tdata      (axis_adapter_c2h0_tdata),
    .m_axis_rx0_tkeep      (axis_adapter_c2h0_tkeep),
    .m_axis_rx0_tlast      (axis_adapter_c2h0_tlast),
    .m_axis_rx0_tuser_size (axis_adapter_c2h0_tuser_size),
    .m_axis_rx0_tuser_src  (axis_adapter_c2h0_tuser_src),
    .m_axis_rx0_tuser_dst  (axis_adapter_c2h0_tuser_dst),
    .m_axis_rx0_tready     (axis_adapter_c2h0_tready),
    .s_axis_rx0_tvalid     (cmac0_rx_tvalid),
    .s_axis_rx0_tdata      (cmac0_rx_tdata),
    .s_axis_rx0_tkeep      (cmac0_rx_tkeep),
    .s_axis_rx0_tlast      (cmac0_rx_tlast),
    .s_axis_rx0_tuser_err  (cmac0_rx_tuser),

    .m_axis_rx1_tvalid     (axis_adapter_c2h1_tvalid),
    .m_axis_rx1_tdata      (axis_adapter_c2h1_tdata),
    .m_axis_rx1_tkeep      (axis_adapter_c2h1_tkeep),
    .m_axis_rx1_tlast      (axis_adapter_c2h1_tlast),
    .m_axis_rx1_tuser_size (axis_adapter_c2h1_tuser_size),
    .m_axis_rx1_tuser_src  (axis_adapter_c2h1_tuser_src),
    .m_axis_rx1_tuser_dst  (axis_adapter_c2h1_tuser_dst),
    .m_axis_rx1_tready     (axis_adapter_c2h1_tready),
    .s_axis_rx1_tvalid     (cmac1_rx_tvalid),
    .s_axis_rx1_tdata      (cmac1_rx_tdata),
    .s_axis_rx1_tkeep      (cmac1_rx_tkeep),
    .s_axis_rx1_tlast      (cmac1_rx_tlast),
    .s_axis_rx1_tuser_err  (cmac1_rx_tuser),

    .m_axis_rx2_tvalid     (axis_adapter_c2h2_tvalid),
    .m_axis_rx2_tdata      (axis_adapter_c2h2_tdata),
    .m_axis_rx2_tkeep      (axis_adapter_c2h2_tkeep),
    .m_axis_rx2_tlast      (axis_adapter_c2h2_tlast),
    .m_axis_rx2_tuser_size (axis_adapter_c2h2_tuser_size),
    .m_axis_rx2_tuser_src  (axis_adapter_c2h2_tuser_src),
    .m_axis_rx2_tuser_dst  (axis_adapter_c2h2_tuser_dst),
    .m_axis_rx2_tready     (axis_adapter_c2h2_tready),
    .s_axis_rx2_tvalid     (cmac2_rx_tvalid),
    .s_axis_rx2_tdata      (cmac2_rx_tdata),
    .s_axis_rx2_tkeep      (cmac2_rx_tkeep),
    .s_axis_rx2_tlast      (cmac2_rx_tlast),
    .s_axis_rx2_tuser_err  (cmac2_rx_tuser),

    .m_axis_rx3_tvalid     (axis_adapter_c2h3_tvalid),
    .m_axis_rx3_tdata      (axis_adapter_c2h3_tdata),
    .m_axis_rx3_tkeep      (axis_adapter_c2h3_tkeep),
    .m_axis_rx3_tlast      (axis_adapter_c2h3_tlast),
    .m_axis_rx3_tuser_size (axis_adapter_c2h3_tuser_size),
    .m_axis_rx3_tuser_src  (axis_adapter_c2h3_tuser_src),
    .m_axis_rx3_tuser_dst  (axis_adapter_c2h3_tuser_dst),
    .m_axis_rx3_tready     (axis_adapter_c2h3_tready),
    .s_axis_rx3_tvalid     (cmac3_rx_tvalid),
    .s_axis_rx3_tdata      (cmac3_rx_tdata),
    .s_axis_rx3_tkeep      (cmac3_rx_tkeep),
    .s_axis_rx3_tlast      (cmac3_rx_tlast),
    .s_axis_rx3_tuser_err  (cmac3_rx_tuser),

    .mod_rstn             (qdma_rstn),
    .mod_rst_done         (adap_rst_done[0]),

    .axil_aclk            (axil_aclk),
    .axis_aclk            (axis_aclk),
    .cmac0_clk            (sys_clk_250),
    .cmac1_clk            (sys_clk_250),
    .cmac2_clk            (sys_clk_250),
    .cmac3_clk            (sys_clk_250)
);
//////////////////////////////////qdma////////////////////////////////////
wire       axil_qdma_awvalid;
wire[31:0] axil_qdma_awaddr;
wire       axil_qdma_awready;
wire       axil_qdma_wvalid;
wire[31:0] axil_qdma_wdata;
wire       axil_qdma_wready;
wire       axil_qdma_bvalid;
wire [1:0] axil_qdma_bresp;
wire       axil_qdma_bready;
wire       axil_qdma_arvalid;
wire[31:0] axil_qdma_araddr;
wire       axil_qdma_arready;
wire       axil_qdma_rvalid;
wire[31:0] axil_qdma_rdata;
wire [1:0] axil_qdma_rresp;
wire       axil_qdma_rready;

wire       axil_pcie_awvalid;
wire[31:0] axil_pcie_awaddr;
wire       axil_pcie_awready;
wire       axil_pcie_wvalid;
wire[31:0] axil_pcie_wdata;
wire       axil_pcie_wready;
wire       axil_pcie_bvalid;
wire [1:0] axil_pcie_bresp;
wire       axil_pcie_bready;
wire       axil_pcie_arvalid;
wire[31:0] axil_pcie_araddr;
wire       axil_pcie_arready;
wire       axil_pcie_rvalid;
wire[31:0] axil_pcie_rdata;
wire [1:0] axil_pcie_rresp;
wire       axil_pcie_rready;

wire       statis_cnt_clear_en;
wire[63:0] debug_h2c_tready_sum_cnt;
wire[63:0] debug_c2h_tready_sum_cnt;
wire[63:0] debug_h2c_tready_cnt;
wire[63:0] debug_c2h_tready_cnt;
wire[63:0] debug_c2h_drop_sum_cnt;
wire[63:0] cpl_fifo_wr_en_cnt;
wire[63:0] cpl_fifo_rd_en_cnt;


wire   [3:0] axis_qdma_h2c_tvalid;
wire[2047:0] axis_qdma_h2c_tdata;
wire [255:0] axis_qdma_h2c_tkeep;
wire   [3:0] axis_qdma_h2c_tlast;
wire  [63:0] axis_qdma_h2c_tuser_size;
wire  [63:0] axis_qdma_h2c_tuser_src;
wire  [63:0] axis_qdma_h2c_tuser_dst;
wire   [3:0] axis_qdma_h2c_tready;


wire   [3:0] axis_qdma_c2h_tvalid;
wire[2047:0] axis_qdma_c2h_tdata;
wire [255:0] axis_qdma_c2h_tkeep;
wire   [3:0] axis_qdma_c2h_tlast;
wire  [63:0] axis_qdma_c2h_tuser_size;
wire  [63:0] axis_qdma_c2h_tuser_src;
wire  [63:0] axis_qdma_c2h_tuser_dst;
wire   [3:0] axis_qdma_c2h_tready; 

wire         powerup_rstn;
wire         pcie_user_lnk_up;
wire         pcie_phy_ready;




wire  [0:0] axis_qdma_c2h0_tvalid;
wire[511:0] axis_qdma_c2h0_tdata;
wire [63:0] axis_qdma_c2h0_tkeep;
wire  [0:0] axis_qdma_c2h0_tlast;
wire [15:0] axis_qdma_c2h0_tuser_size;
wire [15:0] axis_qdma_c2h0_tuser_src;
wire [15:0] axis_qdma_c2h0_tuser_dst;
wire  [0:0] axis_qdma_c2h0_tready;

wire  [0:0] axis_qdma_c2h1_tvalid;
wire[511:0] axis_qdma_c2h1_tdata;
wire [63:0] axis_qdma_c2h1_tkeep;
wire  [0:0] axis_qdma_c2h1_tlast;
wire [15:0] axis_qdma_c2h1_tuser_size;
wire [15:0] axis_qdma_c2h1_tuser_src;
wire [15:0] axis_qdma_c2h1_tuser_dst;
wire  [0:0] axis_qdma_c2h1_tready;

wire  [0:0] axis_qdma_c2h2_tvalid;
wire[511:0] axis_qdma_c2h2_tdata;
wire [63:0] axis_qdma_c2h2_tkeep;
wire  [0:0] axis_qdma_c2h2_tlast;
wire [15:0] axis_qdma_c2h2_tuser_size;
wire [15:0] axis_qdma_c2h2_tuser_src;
wire [15:0] axis_qdma_c2h2_tuser_dst;
wire  [0:0] axis_qdma_c2h2_tready;

wire  [0:0] axis_qdma_c2h3_tvalid;
wire[511:0] axis_qdma_c2h3_tdata;
wire [63:0] axis_qdma_c2h3_tkeep;
wire  [0:0] axis_qdma_c2h3_tlast;
wire [15:0] axis_qdma_c2h3_tuser_size;
wire [15:0] axis_qdma_c2h3_tuser_src;
wire [15:0] axis_qdma_c2h3_tuser_dst;
wire  [0:0] axis_qdma_c2h3_tready;  

assign axis_qdma_c2h0_tvalid     = axis_adapter_c2h0_tvalid;
assign axis_qdma_c2h0_tdata      = axis_adapter_c2h0_tdata;
assign axis_qdma_c2h0_tkeep      = axis_adapter_c2h0_tkeep;
assign axis_qdma_c2h0_tlast      = axis_adapter_c2h0_tlast;
assign axis_qdma_c2h0_tuser_size = axis_adapter_c2h0_tuser_size;
assign axis_qdma_c2h0_tuser_src  = axis_adapter_c2h0_tuser_src;
assign axis_qdma_c2h0_tuser_dst  = axis_adapter_c2h0_tuser_dst;
assign axis_adapter_c2h0_tready  = axis_qdma_c2h0_tready;

assign axis_qdma_c2h1_tvalid     = axis_adapter_c2h1_tvalid;
assign axis_qdma_c2h1_tdata      = axis_adapter_c2h1_tdata;
assign axis_qdma_c2h1_tkeep      = axis_adapter_c2h1_tkeep;
assign axis_qdma_c2h1_tlast      = axis_adapter_c2h1_tlast;
assign axis_qdma_c2h1_tuser_size = axis_adapter_c2h1_tuser_size;
assign axis_qdma_c2h1_tuser_src  = axis_adapter_c2h1_tuser_src;
assign axis_qdma_c2h1_tuser_dst  = axis_adapter_c2h1_tuser_dst;
assign axis_adapter_c2h1_tready  = axis_qdma_c2h1_tready;

assign axis_qdma_c2h2_tvalid     = axis_adapter_c2h2_tvalid;
assign axis_qdma_c2h2_tdata      = axis_adapter_c2h2_tdata;
assign axis_qdma_c2h2_tkeep      = axis_adapter_c2h2_tkeep;
assign axis_qdma_c2h2_tlast      = axis_adapter_c2h2_tlast;
assign axis_qdma_c2h2_tuser_size = axis_adapter_c2h2_tuser_size;
assign axis_qdma_c2h2_tuser_src  = axis_adapter_c2h2_tuser_src;
assign axis_qdma_c2h2_tuser_dst  = axis_adapter_c2h2_tuser_dst;
assign axis_adapter_c2h2_tready  = axis_qdma_c2h2_tready;  

assign axis_qdma_c2h3_tvalid     = axis_adapter_c2h3_tvalid;
assign axis_qdma_c2h3_tdata      = axis_adapter_c2h3_tdata;
assign axis_qdma_c2h3_tkeep      = axis_adapter_c2h3_tkeep;
assign axis_qdma_c2h3_tlast      = axis_adapter_c2h3_tlast;
assign axis_qdma_c2h3_tuser_size = axis_adapter_c2h3_tuser_size;
assign axis_qdma_c2h3_tuser_src  = axis_adapter_c2h3_tuser_src;
assign axis_qdma_c2h3_tuser_dst  = axis_adapter_c2h3_tuser_dst;
assign axis_adapter_c2h3_tready  = axis_qdma_c2h3_tready;

assign axis_qdma_c2h0_tready           = axis_qdma_c2h_tready[0];
assign axis_qdma_c2h1_tready           = axis_qdma_c2h_tready[1];
assign axis_qdma_c2h2_tready           = axis_qdma_c2h_tready[2];
assign axis_qdma_c2h3_tready           = axis_qdma_c2h_tready[3];  
assign axis_qdma_c2h_tvalid[0]         = axis_qdma_c2h0_tvalid;
assign axis_qdma_c2h_tvalid[1]         = axis_qdma_c2h1_tvalid;
assign axis_qdma_c2h_tvalid[2]         = axis_qdma_c2h2_tvalid;
assign axis_qdma_c2h_tvalid[3]         = axis_qdma_c2h3_tvalid;  
assign axis_qdma_c2h_tdata[511:0]      = axis_qdma_c2h0_tdata; 
assign axis_qdma_c2h_tdata[1023:512]   = axis_qdma_c2h1_tdata;
assign axis_qdma_c2h_tdata[1535:1024]  = axis_qdma_c2h2_tdata; 
assign axis_qdma_c2h_tdata[2047:1536]  = axis_qdma_c2h3_tdata;  
assign axis_qdma_c2h_tkeep[63:0]       = axis_qdma_c2h0_tkeep;
assign axis_qdma_c2h_tkeep[127:64]     = axis_qdma_c2h1_tkeep;
assign axis_qdma_c2h_tkeep[191:128]    = axis_qdma_c2h2_tkeep;
assign axis_qdma_c2h_tkeep[255:192]    = axis_qdma_c2h3_tkeep;  
assign axis_qdma_c2h_tlast[0]          = axis_qdma_c2h0_tlast;
assign axis_qdma_c2h_tlast[1]          = axis_qdma_c2h1_tlast;
assign axis_qdma_c2h_tlast[2]          = axis_qdma_c2h2_tlast;
assign axis_qdma_c2h_tlast[3]          = axis_qdma_c2h3_tlast;  
assign axis_qdma_c2h_tuser_size[15:0]  = axis_qdma_c2h0_tuser_size;
assign axis_qdma_c2h_tuser_size[31:16] = axis_qdma_c2h1_tuser_size;
assign axis_qdma_c2h_tuser_size[47:32] = axis_qdma_c2h2_tuser_size;
assign axis_qdma_c2h_tuser_size[63:48] = axis_qdma_c2h3_tuser_size;  
assign axis_qdma_c2h_tuser_src[15:0]   = axis_qdma_c2h0_tuser_src;
assign axis_qdma_c2h_tuser_src[31:16]  = axis_qdma_c2h1_tuser_src; 
assign axis_qdma_c2h_tuser_src[47:32]  = axis_qdma_c2h2_tuser_src;
assign axis_qdma_c2h_tuser_src[63:48]  = axis_qdma_c2h3_tuser_src; 
assign axis_qdma_c2h_tuser_dst[15:0]   = axis_qdma_c2h0_tuser_dst;
assign axis_qdma_c2h_tuser_dst[31:16]  = axis_qdma_c2h1_tuser_dst;  
assign axis_qdma_c2h_tuser_dst[47:32]  = axis_qdma_c2h2_tuser_dst;
assign axis_qdma_c2h_tuser_dst[63:48]  = axis_qdma_c2h3_tuser_dst; 

// arp_icmp_qid 原来由测试仪收包模块 pkt_rcv 的寄存器给出（ARP/ICMP 定向队列号），
// 删除测试仪后固定为 0；qdma_subsystem 的 queue_function 本来就没有使用这个输入。
wire [43:0]  arp_icmp_qid = 44'd0;

  qdma_subsystem #(
    .MIN_PKT_LEN   (MIN_PKT_LEN),
    .MAX_PKT_LEN   (MAX_PKT_LEN),
    .USE_PHYS_FUNC (USE_PHYS_FUNC),
    .NUM_PHYS_FUNC (NUM_PHYS_FUNC),
    .NUM_QUEUE     (NUM_QUEUE)
  ) qdma_subsystem_inst (
    .s_axil_awvalid                       (axil_qdma_awvalid),
    .s_axil_awaddr                        (axil_qdma_awaddr),
    .s_axil_awready                       (axil_qdma_awready),
    .s_axil_wvalid                        (axil_qdma_wvalid),
    .s_axil_wdata                         (axil_qdma_wdata),
    .s_axil_wready                        (axil_qdma_wready),
    .s_axil_bvalid                        (axil_qdma_bvalid),
    .s_axil_bresp                         (axil_qdma_bresp),
    .s_axil_bready                        (axil_qdma_bready),
    .s_axil_arvalid                       (axil_qdma_arvalid),
    .s_axil_araddr                        (axil_qdma_araddr),
    .s_axil_arready                       (axil_qdma_arready),
    .s_axil_rvalid                        (axil_qdma_rvalid),
    .s_axil_rdata                         (axil_qdma_rdata),
    .s_axil_rresp                         (axil_qdma_rresp),
    .s_axil_rready                        (axil_qdma_rready),
	
    .debug_h2c_tready_sum_cnt             (debug_h2c_tready_sum_cnt),  
    .debug_c2h_tready_sum_cnt             (debug_c2h_tready_sum_cnt),
    .debug_h2c_tready_cnt                 (debug_h2c_tready_cnt),
    .debug_c2h_tready_cnt                 (debug_c2h_tready_cnt),	
    .debug_c2h_drop_sum_cnt               (debug_c2h_drop_sum_cnt),
	.cpl_fifo_wr_en_cnt                   (cpl_fifo_wr_en_cnt),
	.cpl_fifo_rd_en_cnt                   (cpl_fifo_rd_en_cnt),
    
    .m_axis_h2c_tvalid                    (axis_qdma_h2c_tvalid),
    .m_axis_h2c_tdata                     (axis_qdma_h2c_tdata),
    .m_axis_h2c_tkeep                     (axis_qdma_h2c_tkeep),
    .m_axis_h2c_tlast                     (axis_qdma_h2c_tlast),
    .m_axis_h2c_tuser_size                (axis_qdma_h2c_tuser_size),
    .m_axis_h2c_tuser_src                 (axis_qdma_h2c_tuser_src),
    .m_axis_h2c_tuser_dst                 (axis_qdma_h2c_tuser_dst),
    .m_axis_h2c_tready                    (axis_qdma_h2c_tready),

    .s_axis_c2h_tvalid                    (axis_qdma_c2h_tvalid),
    .s_axis_c2h_tdata                     (axis_qdma_c2h_tdata),
    .s_axis_c2h_tkeep                     (axis_qdma_c2h_tkeep),
    .s_axis_c2h_tlast                     (axis_qdma_c2h_tlast),
    .s_axis_c2h_tuser_size                (axis_qdma_c2h_tuser_size),
    .s_axis_c2h_tuser_src                 (axis_qdma_c2h_tuser_src),
    .s_axis_c2h_tuser_dst                 (axis_qdma_c2h_tuser_dst),
    .s_axis_c2h_tready                    (axis_qdma_c2h_tready),

    .pcie_rxp                             (pcie_rxp),
    .pcie_rxn                             (pcie_rxn),
    .pcie_txp                             (pcie_txp),
    .pcie_txn                             (pcie_txn),

    .m_axil_pcie_awvalid                  (axil_pcie_awvalid),
    .m_axil_pcie_awaddr                   (axil_pcie_awaddr),
    .m_axil_pcie_awready                  (axil_pcie_awready),
    .m_axil_pcie_wvalid                   (axil_pcie_wvalid),
    .m_axil_pcie_wdata                    (axil_pcie_wdata),
    .m_axil_pcie_wready                   (axil_pcie_wready),
    .m_axil_pcie_bvalid                   (axil_pcie_bvalid),
    .m_axil_pcie_bresp                    (axil_pcie_bresp),
    .m_axil_pcie_bready                   (axil_pcie_bready),
    .m_axil_pcie_arvalid                  (axil_pcie_arvalid),
    .m_axil_pcie_araddr                   (axil_pcie_araddr),
    .m_axil_pcie_arready                  (axil_pcie_arready),
    .m_axil_pcie_rvalid                   (axil_pcie_rvalid),
    .m_axil_pcie_rdata                    (axil_pcie_rdata),
    .m_axil_pcie_rresp                    (axil_pcie_rresp),
    .m_axil_pcie_rready                   (axil_pcie_rready),

    .pcie_refclk_p                        (pcie_refclk_p),
    .pcie_refclk_n                        (pcie_refclk_n),
    .pcie_rstn                            (pcie_rstn_int),
    .user_lnk_up                          (pcie_user_lnk_up),
    .phy_ready                            (pcie_phy_ready),
    .powerup_rstn                         (powerup_rstn),
    .mod_rstn                             (qdma_rstn),
    .mod_rst_done                         (qdma_rst_done),
    .statis_cnt_clear_en                  (statis_cnt_clear_en),
    .arp_icmp_qid                         (arp_icmp_qid), 
	
    .axil_aclk                            (axil_aclk),
    .axis_aclk                            (axis_aclk)
  );  
//////////////////////////////////TX：QDMA → 512→64 → pfc → MAC////////////////////////////////////
// 测试仪（H2C RoCEv2 打时间戳 rdma_timestamp_mark、pkt_gen 发包、stream_mark、
// axis_select 二选一、512_64_q 位宽转换）已删除，只剩 QDMA 一条数据通路。
wire[0:0]   axis_qdma_h2c_cmac_in_tvalid[0:3];
wire[511:0] axis_qdma_h2c_cmac_in_tdata[0:3];
wire[63:0]  axis_qdma_h2c_cmac_in_tkeep[0:3];
wire [0:0]  axis_qdma_h2c_cmac_in_tlast[0:3];
wire[15:0]  axis_qdma_h2c_cmac_in_tuser_size[0:3];
wire[15:0]  axis_qdma_h2c_cmac_in_tuser_src[0:3];
wire[15:0]  axis_qdma_h2c_cmac_in_tuser_dst[0:3];
wire [0:0]  axis_qdma_h2c_cmac_in_tready[0:3];

qdma_to_userlogic_fifo qdma_to_userlogic_fifo_inst (
  .axis_aclk                              (axis_aclk),
  .s_axis0_tvalid                         (axis_qdma_h2c_tvalid[0]),
  .s_axis0_tready                         (axis_qdma_h2c_tready[0]),
  .s_axis0_tdata                          (axis_qdma_h2c_tdata[511:0]),
  .s_axis0_tkeep                          (axis_qdma_h2c_tkeep[63:0]),
  .s_axis0_tlast                          (axis_qdma_h2c_tlast[0]),
  .m_axis0_aclk                           (cmac0_tx_clk),
  .m_axis0_tvalid                         (axis_qdma_h2c_cmac_in_tvalid[0]),
  .m_axis0_tready                         (axis_qdma_h2c_cmac_in_tready[0]),
  .m_axis0_tdata                          (axis_qdma_h2c_cmac_in_tdata[0]),
  .m_axis0_tkeep                          (axis_qdma_h2c_cmac_in_tkeep[0]),
  .m_axis0_tlast                          (axis_qdma_h2c_cmac_in_tlast[0]),

  .s_axis1_tvalid                         (axis_qdma_h2c_tvalid[1]),
  .s_axis1_tready                         (axis_qdma_h2c_tready[1]),
  .s_axis1_tdata                          (axis_qdma_h2c_tdata[1023:512]),
  .s_axis1_tkeep                          (axis_qdma_h2c_tkeep[127:64]),
  .s_axis1_tlast                          (axis_qdma_h2c_tlast[1]),
  .m_axis1_aclk                           (cmac1_tx_clk),
  .m_axis1_tvalid                         (axis_qdma_h2c_cmac_in_tvalid[1]),
  .m_axis1_tready                         (axis_qdma_h2c_cmac_in_tready[1]),
  .m_axis1_tdata                          (axis_qdma_h2c_cmac_in_tdata[1]),
  .m_axis1_tkeep                          (axis_qdma_h2c_cmac_in_tkeep[1]),
  .m_axis1_tlast                          (axis_qdma_h2c_cmac_in_tlast[1]),

  .s_axis2_tvalid                         (axis_qdma_h2c_tvalid[2]),
  .s_axis2_tready                         (axis_qdma_h2c_tready[2]),
  .s_axis2_tdata                          (axis_qdma_h2c_tdata[1535:1024]),
  .s_axis2_tkeep                          (axis_qdma_h2c_tkeep[191:128]),
  .s_axis2_tlast                          (axis_qdma_h2c_tlast[2]),
  .m_axis2_aclk                           (cmac2_tx_clk),
  .m_axis2_tvalid                         (axis_qdma_h2c_cmac_in_tvalid[2]),
  .m_axis2_tready                         (axis_qdma_h2c_cmac_in_tready[2]),
  .m_axis2_tdata                          (axis_qdma_h2c_cmac_in_tdata[2]),
  .m_axis2_tkeep                          (axis_qdma_h2c_cmac_in_tkeep[2]),
  .m_axis2_tlast                          (axis_qdma_h2c_cmac_in_tlast[2]),

  .s_axis3_tvalid                         (axis_qdma_h2c_tvalid[3]),
  .s_axis3_tready                         (axis_qdma_h2c_tready[3]),
  .s_axis3_tdata                          (axis_qdma_h2c_tdata[2047:1536]),
  .s_axis3_tkeep                          (axis_qdma_h2c_tkeep[255:192]),
  .s_axis3_tlast                          (axis_qdma_h2c_tlast[3]),
  .m_axis3_aclk                           (cmac3_tx_clk),
  .m_axis3_tvalid                         (axis_qdma_h2c_cmac_in_tvalid[3]),
  .m_axis3_tready                         (axis_qdma_h2c_cmac_in_tready[3]),
  .m_axis3_tdata                          (axis_qdma_h2c_cmac_in_tdata[3]),
  .m_axis3_tkeep                          (axis_qdma_h2c_cmac_in_tkeep[3]),
  .m_axis3_tlast                          (axis_qdma_h2c_cmac_in_tlast[3])
);

wire        axis_qdma_h2c_cmac_pre_tvalid[0:3];
wire        axis_qdma_h2c_cmac_pre_tready[0:3];
wire [63:0] axis_qdma_h2c_cmac_pre_tdata[0:3];
wire [7:0]  axis_qdma_h2c_cmac_pre_tkeep[0:3];
wire        axis_qdma_h2c_cmac_pre_tlast[0:3];

axis_dwidth_converter_512_64_top  axis_dwidth_converter_512_64_top_inst(
  .aclk0                                   (cmac0_tx_clk),
  .aclk1                                   (cmac1_tx_clk),
  .aclk2                                   (cmac2_tx_clk),
  .aclk3                                   (cmac3_tx_clk),
  .aresetn                                 (1'b1),
  .s_axis0_tvalid                          (axis_qdma_h2c_cmac_in_tvalid[0]),
  .s_axis0_tready                          (axis_qdma_h2c_cmac_in_tready[0]),
  .s_axis0_tdata                           (axis_qdma_h2c_cmac_in_tdata[0]),
  .s_axis0_tkeep                           (axis_qdma_h2c_cmac_in_tkeep[0]),
  .s_axis0_tlast                           (axis_qdma_h2c_cmac_in_tlast[0]),
  .m_axis0_tvalid                          (axis_qdma_h2c_cmac_pre_tvalid[0]),
  .m_axis0_tready                          (axis_qdma_h2c_cmac_pre_tready[0]),
  .m_axis0_tdata                           (axis_qdma_h2c_cmac_pre_tdata[0]),
  .m_axis0_tkeep                           (axis_qdma_h2c_cmac_pre_tkeep[0]),
  .m_axis0_tlast                           (axis_qdma_h2c_cmac_pre_tlast[0]),

  .s_axis1_tvalid                          (axis_qdma_h2c_cmac_in_tvalid[1]),
  .s_axis1_tready                          (axis_qdma_h2c_cmac_in_tready[1]),
  .s_axis1_tdata                           (axis_qdma_h2c_cmac_in_tdata[1]),
  .s_axis1_tkeep                           (axis_qdma_h2c_cmac_in_tkeep[1]),
  .s_axis1_tlast                           (axis_qdma_h2c_cmac_in_tlast[1]),
  .m_axis1_tvalid                          (axis_qdma_h2c_cmac_pre_tvalid[1]),
  .m_axis1_tready                          (axis_qdma_h2c_cmac_pre_tready[1]),
  .m_axis1_tdata                           (axis_qdma_h2c_cmac_pre_tdata[1]),
  .m_axis1_tkeep                           (axis_qdma_h2c_cmac_pre_tkeep[1]),
  .m_axis1_tlast                           (axis_qdma_h2c_cmac_pre_tlast[1]),

  .s_axis2_tvalid                          (axis_qdma_h2c_cmac_in_tvalid[2]),
  .s_axis2_tready                          (axis_qdma_h2c_cmac_in_tready[2]),
  .s_axis2_tdata                           (axis_qdma_h2c_cmac_in_tdata[2]),
  .s_axis2_tkeep                           (axis_qdma_h2c_cmac_in_tkeep[2]),
  .s_axis2_tlast                           (axis_qdma_h2c_cmac_in_tlast[2]),
  .m_axis2_tvalid                          (axis_qdma_h2c_cmac_pre_tvalid[2]),
  .m_axis2_tready                          (axis_qdma_h2c_cmac_pre_tready[2]),
  .m_axis2_tdata                           (axis_qdma_h2c_cmac_pre_tdata[2]),
  .m_axis2_tkeep                           (axis_qdma_h2c_cmac_pre_tkeep[2]),
  .m_axis2_tlast                           (axis_qdma_h2c_cmac_pre_tlast[2]),

  .s_axis3_tvalid                          (axis_qdma_h2c_cmac_in_tvalid[3]),
  .s_axis3_tready                          (axis_qdma_h2c_cmac_in_tready[3]),
  .s_axis3_tdata                           (axis_qdma_h2c_cmac_in_tdata[3]),
  .s_axis3_tkeep                           (axis_qdma_h2c_cmac_in_tkeep[3]),
  .s_axis3_tlast                           (axis_qdma_h2c_cmac_in_tlast[3]),
  .m_axis3_tvalid                          (axis_qdma_h2c_cmac_pre_tvalid[3]),
  .m_axis3_tready                          (axis_qdma_h2c_cmac_pre_tready[3]),
  .m_axis3_tdata                           (axis_qdma_h2c_cmac_pre_tdata[3]),
  .m_axis3_tkeep                           (axis_qdma_h2c_cmac_pre_tkeep[3]),
  .m_axis3_tlast                           (axis_qdma_h2c_cmac_pre_tlast[3])
);

wire        pfcpa_to_func_tvalid[0:3];
wire        pfcpa_to_func_tready[0:3];
wire [63:0] pfcpa_to_func_tdata[0:3];
wire [7:0]  pfcpa_to_func_tkeep[0:3];
wire        pfcpa_to_func_tlast[0:3];

// 每个口的 TX 时钟 / 复位（原来声明在被删掉的 pkt_gen 段里）
wire        cmac_tx_clk[0:3];
wire        cmac_tx_reset[0:3];
assign cmac_tx_clk[0]   = cmac0_tx_clk;
assign cmac_tx_clk[1]   = cmac1_tx_clk;
assign cmac_tx_clk[2]   = cmac2_tx_clk;
assign cmac_tx_clk[3]   = cmac3_tx_clk;
assign cmac_tx_reset[0] = cmac0_tx_reset;
assign cmac_tx_reset[1] = cmac1_tx_reset;
assign cmac_tx_reset[2] = cmac2_tx_reset;
assign cmac_tx_reset[3] = cmac3_tx_reset;

generate
  for (genvar i = 0; i < NUM_CMAC_PORT; i = i + 1) begin: tx_pfc
    // 保留 PFC 反压：收到对端 pause 帧时暂停本口 H2C 发包
    pfc_function #(
      .DATA_W (64)
    ) u_pfc_func (
      .clk                    (cmac_tx_clk[i]            ),
      .rst_n                  (~cmac_tx_reset[i]         ),
      .rx_pfc                 (stat_rx_pause_req[i*9+:9] ),
      .s_axis_rx_tvalid       (axis_qdma_h2c_cmac_pre_tvalid[i]),
      .s_axis_rx_tdata        (axis_qdma_h2c_cmac_pre_tdata [i]),
      .s_axis_rx_tkeep        (axis_qdma_h2c_cmac_pre_tkeep [i]),
      .s_axis_rx_tlast        (axis_qdma_h2c_cmac_pre_tlast [i]),
      .s_axis_rx_ready        (axis_qdma_h2c_cmac_pre_tready[i]),
      .m_axis_rx_tvalid       (mac_tx_axis_tvalid[i]     ),
      .m_axis_rx_tdata        (mac_tx_axis_tdata [i]     ),
      .m_axis_rx_tkeep        (mac_tx_axis_tkeep [i]     ),
      .m_axis_rx_tlast        (mac_tx_axis_tlast [i]     ),
      .m_axis_rx_tready       (mac_tx_axis_tready[i]     )
    );
  end: tx_pfc
endgenerate
//////////////////////////////////BAR2 占位从设备////////////////////////////////////
// box0 槽位（BAR2 0x100000–0x1FFFFF）AXI-Lite 从口
wire        axil_box0_awvalid;
wire[31:0]  axil_box0_awaddr;
wire        axil_box0_awready;
wire        axil_box0_wvalid;
wire[31:0]  axil_box0_wdata;
wire        axil_box0_wready;
wire        axil_box0_bvalid;
wire[1:0]   axil_box0_bresp;
wire        axil_box0_bready;
wire        axil_box0_arvalid;
wire[31:0]  axil_box0_araddr;
wire        axil_box0_arready;
wire        axil_box0_rvalid;
wire[31:0]  axil_box0_rdata;
wire[1:0]   axil_box0_rresp;
wire        axil_box0_rready;

// rx_pkt0~3 槽位（BAR2 0x200000–0x2FFFFF，各 256 KB）AXI-Lite 从口
wire [3:0]   axil_rx_pkt_awvalid;
wire[255:0]  axil_rx_pkt_awaddr;
wire [3:0]   axil_rx_pkt_awready;
wire [3:0]   axil_rx_pkt_wvalid;
wire[255:0]  axil_rx_pkt_wdata;
wire [3:0]   axil_rx_pkt_wready;
wire [3:0]   axil_rx_pkt_bvalid;
wire [7:0]   axil_rx_pkt_bresp;
wire [3:0]   axil_rx_pkt_bready;
wire [3:0]   axil_rx_pkt_arvalid;
wire[255:0]  axil_rx_pkt_araddr;
wire [3:0]   axil_rx_pkt_arready;
wire [3:0]   axil_rx_pkt_rvalid;
wire[255:0]  axil_rx_pkt_rdata;
wire [7:0]   axil_rx_pkt_rresp;
wire [3:0]   axil_rx_pkt_rready;

// cmac0/1 槽位（BAR2 0x008000 / 0x00C000）AXI-Lite 从口。
// 4x10G 卡用的是 xxv_ethernet IP，没有 CMAC 那套统计寄存器；2x100G 卡接的是
// cmac_subsystem。本卡这两个槽位留空会让 PCIe 读挂死，所以统一接占位从设备。
wire [NUM_CMAC_PORT-1:0]   axil_cmac_awvalid;
wire [32*NUM_CMAC_PORT-1:0]  axil_cmac_awaddr;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_awready;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_wvalid;
wire [32*NUM_CMAC_PORT-1:0]  axil_cmac_wdata;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_wready;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_bvalid;
wire [2*NUM_CMAC_PORT-1:0]   axil_cmac_bresp;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_bready;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_arvalid;
wire [32*NUM_CMAC_PORT-1:0]  axil_cmac_araddr;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_arready;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_rvalid;
wire [32*NUM_CMAC_PORT-1:0]  axil_cmac_rdata;
wire [2*NUM_CMAC_PORT-1:0]   axil_cmac_rresp;
wire [NUM_CMAC_PORT-1:0]   axil_cmac_rready;

// BAR2 0x100000–0x1FFFFF（system_decoder 的 box0 槽位，原测试仪发包寄存器）：
// 预留给 PQC / 国密加速引擎的寄存器窗口。引擎接入前用 axi_lite_slave 占位，
// 写忽略，读返回 {16'hE000, 偏移[15:0]}，保证主机访问有应答、不会挂死 PCIe。
axi_lite_slave #(
  .REG_ADDR_W (16),
  .REG_PREFIX (16'hE000)
) engine_reg_stub_inst (
  .s_axil_awvalid (axil_box0_awvalid),
  .s_axil_awaddr  (axil_box0_awaddr),
  .s_axil_awready (axil_box0_awready),
  .s_axil_wvalid  (axil_box0_wvalid),
  .s_axil_wdata   (axil_box0_wdata),
  .s_axil_wready  (axil_box0_wready),
  .s_axil_bvalid  (axil_box0_bvalid),
  .s_axil_bresp   (axil_box0_bresp),
  .s_axil_bready  (axil_box0_bready),
  .s_axil_arvalid (axil_box0_arvalid),
  .s_axil_araddr  (axil_box0_araddr),
  .s_axil_arready (axil_box0_arready),
  .s_axil_rvalid  (axil_box0_rvalid),
  .s_axil_rdata   (axil_box0_rdata),
  .s_axil_rresp   (axil_box0_rresp),
  .s_axil_rready  (axil_box0_rready),

  .aclk           (axil_aclk),
  .aresetn        (powerup_rstn)
);

// BAR2 0x200000–0x2FFFFF（system_decoder 的 rx_pkt0~3 槽位，各 256 KB，原测试仪收包统计寄存器）：
// 空闲，同样用占位从设备应答，读返回 {16'hD000 + 槽位号, 偏移[15:0]}。
generate for (genvar i = 0; i < 4; i++) begin: rsvd_slot
  axi_lite_slave #(
    .REG_ADDR_W (16),
    .REG_PREFIX (16'hD000 + i)
  ) rsvd_reg_stub_inst (
    .s_axil_awvalid (axil_rx_pkt_awvalid[i]),
    .s_axil_awaddr  (axil_rx_pkt_awaddr[`getvec(32, i)]),
    .s_axil_awready (axil_rx_pkt_awready[i]),
    .s_axil_wvalid  (axil_rx_pkt_wvalid[i]),
    .s_axil_wdata   (axil_rx_pkt_wdata[`getvec(32, i)]),
    .s_axil_wready  (axil_rx_pkt_wready[i]),
    .s_axil_bvalid  (axil_rx_pkt_bvalid[i]),
    .s_axil_bresp   (axil_rx_pkt_bresp[`getvec(2, i)]),
    .s_axil_bready  (axil_rx_pkt_bready[i]),
    .s_axil_arvalid (axil_rx_pkt_arvalid[i]),
    .s_axil_araddr  (axil_rx_pkt_araddr[`getvec(32, i)]),
    .s_axil_arready (axil_rx_pkt_arready[i]),
    .s_axil_rvalid  (axil_rx_pkt_rvalid[i]),
    .s_axil_rdata   (axil_rx_pkt_rdata[`getvec(32, i)]),
    .s_axil_rresp   (axil_rx_pkt_rresp[`getvec(2, i)]),
    .s_axil_rready  (axil_rx_pkt_rready[i]),

    .aclk           (axil_aclk),
    .aresetn        (powerup_rstn)
  );
end: rsvd_slot
endgenerate

// BAR2 0x008000（cmac0）/ 0x00C000（cmac1）：system_decoder 仍保留这两个槽位，
// 但 4x10G 卡没有对应的 CMAC 寄存器实现（链路状态走 ONIC_LINK_REG 0x01BC）。
// 用占位从设备应答，读返回 {16'h8000 | (槽位号 << 14), 偏移[15:0]}。
generate for (genvar i = 0; i < NUM_CMAC_PORT; i++) begin: mac_slot
  axi_lite_slave #(
    .REG_ADDR_W (16),
    .REG_PREFIX (16'h8000 | (i << 14))
  ) mac_reg_stub_inst (
    .s_axil_awvalid (axil_cmac_awvalid[i]),
    .s_axil_awaddr  (axil_cmac_awaddr[`getvec(32, i)]),
    .s_axil_awready (axil_cmac_awready[i]),
    .s_axil_wvalid  (axil_cmac_wvalid[i]),
    .s_axil_wdata   (axil_cmac_wdata[`getvec(32, i)]),
    .s_axil_wready  (axil_cmac_wready[i]),
    .s_axil_bvalid  (axil_cmac_bvalid[i]),
    .s_axil_bresp   (axil_cmac_bresp[`getvec(2, i)]),
    .s_axil_bready  (axil_cmac_bready[i]),
    .s_axil_arvalid (axil_cmac_arvalid[i]),
    .s_axil_araddr  (axil_cmac_araddr[`getvec(32, i)]),
    .s_axil_arready (axil_cmac_arready[i]),
    .s_axil_rvalid  (axil_cmac_rvalid[i]),
    .s_axil_rdata   (axil_cmac_rdata[`getvec(32, i)]),
    .s_axil_rresp   (axil_cmac_rresp[`getvec(2, i)]),
    .s_axil_rready  (axil_cmac_rready[i]),

    .aclk           (axil_aclk),
    .aresetn        (powerup_rstn)
  );
end: mac_slot
endgenerate

///////////////////////////////////////////////debug cnt//////////////////////////////////////////////////

///////////////////////////////////////////////debug mac rx//////////////////////////////////////////////
 reg[63:0] debug_mac0_rx_axis_tlast_cnt=0;
always @ (posedge cmac0_rx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_rx_axis_tlast_cnt <= 64'd0;
    else if (mac_rx_axis_tvalid_0 & mac_rx_axis_tlast_0)
        debug_mac0_rx_axis_tlast_cnt <= debug_mac0_rx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_mac1_rx_axis_tlast_cnt=0;
always @ (posedge cmac0_rx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_rx_axis_tlast_cnt <= 64'd0;
    else if (mac_rx_axis_tvalid_1 & mac_rx_axis_tlast_1)
        debug_mac1_rx_axis_tlast_cnt <= debug_mac1_rx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_mac2_rx_axis_tlast_cnt=0;
always @ (posedge cmac0_rx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac2_rx_axis_tlast_cnt <= 64'd0;
    else if (mac_rx_axis_tvalid_2 & mac_rx_axis_tlast_2)
        debug_mac2_rx_axis_tlast_cnt <= debug_mac2_rx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_mac3_rx_axis_tlast_cnt=0;
always @ (posedge cmac0_rx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac3_rx_axis_tlast_cnt <= 64'd0;
    else if (mac_rx_axis_tvalid_3 & mac_rx_axis_tlast_3)
        debug_mac3_rx_axis_tlast_cnt <= debug_mac3_rx_axis_tlast_cnt + 1;
end	

///////////////////////////////////////////////debug mac tx//////////////////////////////////////////////
 reg[63:0] debug_mac0_tx_axis_tlast_cnt=0;
always @ (posedge cmac0_tx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_0 & mac_tx_axis_tlast_0 & mac_tx_axis_tready_0)
        debug_mac0_tx_axis_tlast_cnt <= debug_mac0_tx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_mac1_tx_axis_tlast_cnt=0;
always @ (posedge cmac0_tx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_1 & mac_tx_axis_tlast_1 & mac_tx_axis_tready_1)
        debug_mac1_tx_axis_tlast_cnt <= debug_mac1_tx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_mac2_tx_axis_tlast_cnt=0;
always @ (posedge cmac0_tx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac2_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_2 & mac_tx_axis_tlast_2 & mac_tx_axis_tready_2)
        debug_mac2_tx_axis_tlast_cnt <= debug_mac2_tx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_mac3_tx_axis_tlast_cnt=0;
always @ (posedge cmac0_tx_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac3_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_3 & mac_tx_axis_tlast_3 & mac_tx_axis_tready_3)
        debug_mac3_tx_axis_tlast_cnt <= debug_mac3_tx_axis_tlast_cnt + 1;
end	
	

	
///////////////////////////////////////////////pkt adapt output cnt//////////////////////////////////////////////	
reg[63:0] debug_cmac0_adapter_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_cmac0_adapter_tlast_cnt <= 64'd0;
    else if (axis_adapter_c2h0_tlast & axis_adapter_c2h0_tvalid & axis_adapter_c2h0_tready)
        debug_cmac0_adapter_tlast_cnt <= debug_cmac0_adapter_tlast_cnt + 1;
end	

reg[63:0] debug_cmac1_adapter_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_cmac1_adapter_tlast_cnt <= 64'd0;
    else if (axis_adapter_c2h1_tlast & axis_adapter_c2h1_tvalid & axis_adapter_c2h1_tready)
        debug_cmac1_adapter_tlast_cnt <= debug_cmac1_adapter_tlast_cnt + 1;
end	

reg[63:0] debug_cmac2_adapter_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_cmac2_adapter_tlast_cnt <= 64'd0;
    else if (axis_adapter_c2h2_tlast & axis_adapter_c2h2_tvalid & axis_adapter_c2h2_tready)
        debug_cmac2_adapter_tlast_cnt <= debug_cmac2_adapter_tlast_cnt + 1;
end		

reg[63:0] debug_cmac3_adapter_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_cmac3_adapter_tlast_cnt <= 64'd0;
    else if (axis_adapter_c2h3_tlast & axis_adapter_c2h3_tvalid & axis_adapter_c2h3_tready)
        debug_cmac3_adapter_tlast_cnt <= debug_cmac3_adapter_tlast_cnt + 1;
end	


///////////////////////////////////////////////qdma input output cnt//////////////////////////////////////////////
reg[63:0] debug_qdma0_tx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_tx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[0] & axis_qdma_h2c_tlast[0] & axis_qdma_h2c_tready[0])
        debug_qdma0_tx_axis_byte_cnt <= debug_qdma0_tx_axis_byte_cnt + axis_qdma_h2c_tuser_size[15:0];
end

reg[63:0] debug_qdma1_tx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_tx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[1] & axis_qdma_h2c_tlast[1] & axis_qdma_h2c_tready[1])
        debug_qdma1_tx_axis_byte_cnt <= debug_qdma1_tx_axis_byte_cnt + axis_qdma_h2c_tuser_size[31:16];
end

reg[63:0] debug_qdma2_tx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma2_tx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[2] & axis_qdma_h2c_tlast[2] & axis_qdma_h2c_tready[2])
        debug_qdma2_tx_axis_byte_cnt <= debug_qdma2_tx_axis_byte_cnt + axis_qdma_h2c_tuser_size[47:32];
end

reg[63:0] debug_qdma3_tx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma3_tx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[3] & axis_qdma_h2c_tlast[3] & axis_qdma_h2c_tready[3])
        debug_qdma3_tx_axis_byte_cnt <= debug_qdma3_tx_axis_byte_cnt + axis_qdma_h2c_tuser_size[63:48];
end

reg[63:0] debug_qdma0_rx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_rx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[0] & axis_qdma_c2h_tlast[0] & axis_qdma_c2h_tready[0])
        debug_qdma0_rx_axis_byte_cnt <= debug_qdma0_rx_axis_byte_cnt + axis_qdma_c2h_tuser_size[15:0];
end


reg[63:0] debug_qdma1_rx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_rx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[1] & axis_qdma_c2h_tlast[1] & axis_qdma_c2h_tready[1])
        debug_qdma1_rx_axis_byte_cnt <= debug_qdma1_rx_axis_byte_cnt + axis_qdma_c2h_tuser_size[31:16];
end


reg[63:0] debug_qdma2_rx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma2_rx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[2] & axis_qdma_c2h_tlast[2] & axis_qdma_c2h_tready[2])
        debug_qdma2_rx_axis_byte_cnt <= debug_qdma2_rx_axis_byte_cnt + axis_qdma_c2h_tuser_size[47:32];
end


reg[63:0] debug_qdma3_rx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma3_rx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[3] & axis_qdma_c2h_tlast[3] & axis_qdma_c2h_tready[3])
        debug_qdma3_rx_axis_byte_cnt <= debug_qdma3_rx_axis_byte_cnt + axis_qdma_c2h_tuser_size[63:48];
end

reg[63:0] debug_qdma0_tx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_tx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[0] & axis_qdma_h2c_tlast[0] & axis_qdma_h2c_tready[0])
        debug_qdma0_tx_axis_tlast_cnt <= debug_qdma0_tx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_qdma1_tx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_tx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[1] & axis_qdma_h2c_tlast[1] & axis_qdma_h2c_tready[1])
        debug_qdma1_tx_axis_tlast_cnt <= debug_qdma1_tx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_qdma2_tx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma2_tx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[2] & axis_qdma_h2c_tlast[2] & axis_qdma_h2c_tready[2])
        debug_qdma2_tx_axis_tlast_cnt <= debug_qdma2_tx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_qdma3_tx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma3_tx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[3] & axis_qdma_h2c_tlast[3] & axis_qdma_h2c_tready[3])
        debug_qdma3_tx_axis_tlast_cnt <= debug_qdma3_tx_axis_tlast_cnt + 1;
end

 reg[63:0] debug_qdma0_rx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[0] & axis_qdma_c2h_tlast[0] & axis_qdma_c2h_tready[0])
        debug_qdma0_rx_axis_tlast_cnt <= debug_qdma0_rx_axis_tlast_cnt + 1;
end  

 reg[63:0] debug_qdma1_rx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[1] & axis_qdma_c2h_tlast[1] & axis_qdma_c2h_tready[1])
        debug_qdma1_rx_axis_tlast_cnt <= debug_qdma1_rx_axis_tlast_cnt + 1;
end 

 reg[63:0] debug_qdma2_rx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma2_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[2] & axis_qdma_c2h_tlast[2] & axis_qdma_c2h_tready[2])
        debug_qdma2_rx_axis_tlast_cnt <= debug_qdma2_rx_axis_tlast_cnt + 1;
end 

 reg[63:0] debug_qdma3_rx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma3_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[3] & axis_qdma_c2h_tlast[3] & axis_qdma_c2h_tready[3])
        debug_qdma3_rx_axis_tlast_cnt <= debug_qdma3_rx_axis_tlast_cnt + 1;
end 



 

  



  
  
///////////////////////////////////////////////flash//////////////////////////////////////////////  	
wire[1:0]  axil_adap_awvalid;
wire[63:0] axil_adap_awaddr;
wire[1:0]  axil_adap_awready;
wire[1:0]  axil_adap_wvalid;
wire[63:0] axil_adap_wdata;
wire[1:0]  axil_adap_wready;
wire[1:0]  axil_adap_bvalid;
wire[3:0]  axil_adap_bresp;
wire[1:0]  axil_adap_bready;
wire[1:0]  axil_adap_arvalid;
wire[63:0] axil_adap_araddr;
wire[1:0]  axil_adap_arready;
wire[1:0]  axil_adap_rvalid;
wire[63:0] axil_adap_rdata;
wire[3:0]  axil_adap_rresp;
wire[1:0]  axil_adap_rready;
    flash_subsystem  u_flash_subsystem (
        .axil_aclk               ( axil_aclk                 ),
        .axil_rstn               ( qdma_rstn                 ),
        .s_axil_update_awvalid   ( axil_adap_awvalid[1]      ),              
        .s_axil_update_awaddr    ( axil_adap_awaddr[63:32]   ),  
        .s_axil_update_awready   ( axil_adap_awready[1]      ),              
        .s_axil_update_wvalid    ( axil_adap_wvalid[1]       ),              
        .s_axil_update_wdata     ( axil_adap_wdata[63:32]    ),              
        .s_axil_update_wready    ( axil_adap_wready[1]       ),              
        .s_axil_update_bvalid    ( axil_adap_bvalid[1]       ),              
        .s_axil_update_bresp     ( axil_adap_bresp[3:2]      ),              
        .s_axil_update_bready    ( axil_adap_bready[1]       ),              
        .s_axil_update_arvalid   ( axil_adap_arvalid[1]      ),              
        .s_axil_update_araddr    ( axil_adap_araddr[63:32]   ),   
        .s_axil_update_arready   ( axil_adap_arready[1]      ),              
        .s_axil_update_rvalid    ( axil_adap_rvalid[1]       ),              
        .s_axil_update_rdata     ( axil_adap_rdata[63:32]    ),              
        .s_axil_update_rresp     ( axil_adap_rresp[3:2]      ),              
        .s_axil_update_rready    ( axil_adap_rready[1]       ),
        
        .s_axil_bram_awvalid      (axil_adap_awvalid[0]      ),      
        .s_axil_bram_awaddr       (axil_adap_awaddr[31:0]   ),   
        .s_axil_bram_awready      (axil_adap_awready[0]      ),     
        .s_axil_bram_wvalid       (axil_adap_wvalid[0]       ),      
        .s_axil_bram_wdata        (axil_adap_wdata[31:0]     ),    
        .s_axil_bram_wready       (axil_adap_wready[0]       ),      
        .s_axil_bram_bvalid       (axil_adap_bvalid[0]       ),      
        .s_axil_bram_bresp        (axil_adap_bresp[1:0]      ),     
        .s_axil_bram_bready       (axil_adap_bready[0]       ),      
        .s_axil_bram_arvalid      (axil_adap_arvalid[0]      ),     
        .s_axil_bram_araddr       (axil_adap_araddr[31:0]   ),   
        .s_axil_bram_arready      (axil_adap_arready[0]      ),     
        .s_axil_bram_rvalid       (axil_adap_rvalid[0]       ),      
        .s_axil_bram_rdata        (axil_adap_rdata[31:0]     ),    
        .s_axil_bram_rresp        (axil_adap_rresp[1:0]      ),     
        .s_axil_bram_rready       (axil_adap_rready[0]       ),
              
        .flash_addr              ( flash_addr                ),
        .flash_oe_n              ( flash_oe_n                ),
        .flash_we_n              ( flash_we_n                ),
        .flash_data              ( flash_data                )
);	





///////////////////////////////////////////////sys configuration//////////////////////////////////////////////  	
//speed_unknow  = 0x0
//speed_10m     = 0x1
//speed_100m    = 0x2
//speed_1g      = 0x4
//speed_10g     = 0x8
//speed_40g     = 0x10
//speed_100g    = 0x20
//speed_50g     = 0x40
//speed_25g     = 0x80
//speed_200g    = 0x100
//speed_400g    = 0x200

wire[15:0] port_speed_mod;
assign port_speed_mod = 16'h08;

  system_config #(
    .BUILD_TIMESTAMP (BUILD_TIMESTAMP),
    .BUILD_PF0_PORT_NUMBER(16'd1),
    .BUILD_PF1_PORT_NUMBER(16'd1),
    .BUILD_PF2_PORT_NUMBER(16'd1),
    .BUILD_PF3_PORT_NUMBER(16'd1),
    .NUM_CMAC_PORT   (NUM_CMAC_PORT)
  ) system_config_inst (

    .s_axil_awvalid      (axil_pcie_awvalid),
    .s_axil_awaddr       (axil_pcie_awaddr),
    .s_axil_awready      (axil_pcie_awready),
    .s_axil_wvalid       (axil_pcie_wvalid),
    .s_axil_wdata        (axil_pcie_wdata),
    .s_axil_wready       (axil_pcie_wready),
    .s_axil_bvalid       (axil_pcie_bvalid),
    .s_axil_bresp        (axil_pcie_bresp),
    .s_axil_bready       (axil_pcie_bready),
    .s_axil_arvalid      (axil_pcie_arvalid),
    .s_axil_araddr       (axil_pcie_araddr),
    .s_axil_arready      (axil_pcie_arready),
    .s_axil_rvalid       (axil_pcie_rvalid),
    .s_axil_rdata        (axil_pcie_rdata),
    .s_axil_rresp        (axil_pcie_rresp),
    .s_axil_rready       (axil_pcie_rready),

    .m_axil_qdma_awvalid (axil_qdma_awvalid),
    .m_axil_qdma_awaddr  (axil_qdma_awaddr),
    .m_axil_qdma_awready (axil_qdma_awready),
    .m_axil_qdma_wvalid  (axil_qdma_wvalid),
    .m_axil_qdma_wdata   (axil_qdma_wdata),
    .m_axil_qdma_wready  (axil_qdma_wready),
    .m_axil_qdma_bvalid  (axil_qdma_bvalid),
    .m_axil_qdma_bresp   (axil_qdma_bresp),
    .m_axil_qdma_bready  (axil_qdma_bready),
    .m_axil_qdma_arvalid (axil_qdma_arvalid),
    .m_axil_qdma_araddr  (axil_qdma_araddr),
    .m_axil_qdma_arready (axil_qdma_arready),
    .m_axil_qdma_rvalid  (axil_qdma_rvalid),
    .m_axil_qdma_rdata   (axil_qdma_rdata),
    .m_axil_qdma_rresp   (axil_qdma_rresp),
    .m_axil_qdma_rready  (axil_qdma_rready),
    
    .m_axil_adap_awvalid (axil_adap_awvalid),
    .m_axil_adap_awaddr  (axil_adap_awaddr),
    .m_axil_adap_awready (axil_adap_awready),
    .m_axil_adap_wvalid  (axil_adap_wvalid),
    .m_axil_adap_wdata   (axil_adap_wdata),
    .m_axil_adap_wready  (axil_adap_wready),
    .m_axil_adap_bvalid  (axil_adap_bvalid),
    .m_axil_adap_bresp   (axil_adap_bresp),
    .m_axil_adap_bready  (axil_adap_bready),
    .m_axil_adap_arvalid (axil_adap_arvalid),
    .m_axil_adap_araddr  (axil_adap_araddr),
    .m_axil_adap_arready (axil_adap_arready),
    .m_axil_adap_rvalid  (axil_adap_rvalid),
    .m_axil_adap_rdata   (axil_adap_rdata),
    .m_axil_adap_rresp   (axil_adap_rresp),
    .m_axil_adap_rready  (axil_adap_rready),
    
    .m_axil_box0_awvalid (axil_box0_awvalid),
    .m_axil_box0_awaddr  (axil_box0_awaddr),
    .m_axil_box0_awready (axil_box0_awready),
    .m_axil_box0_wvalid  (axil_box0_wvalid),
    .m_axil_box0_wdata   (axil_box0_wdata),
    .m_axil_box0_wready  (axil_box0_wready),
    .m_axil_box0_bvalid  (axil_box0_bvalid),
    .m_axil_box0_bresp   (axil_box0_bresp),
    .m_axil_box0_bready  (axil_box0_bready),
    .m_axil_box0_arvalid (axil_box0_arvalid),
    .m_axil_box0_araddr  (axil_box0_araddr),
    .m_axil_box0_arready (axil_box0_arready),
    .m_axil_box0_rvalid  (axil_box0_rvalid),
    .m_axil_box0_rdata   (axil_box0_rdata),
    .m_axil_box0_rresp   (axil_box0_rresp),
    .m_axil_box0_rready  (axil_box0_rready),
    
    .m_axil_rx_pkt_awvalid (axil_rx_pkt_awvalid),
    .m_axil_rx_pkt_awaddr  (axil_rx_pkt_awaddr),
    .m_axil_rx_pkt_awready (axil_rx_pkt_awready),
    .m_axil_rx_pkt_wvalid  (axil_rx_pkt_wvalid),
    .m_axil_rx_pkt_wdata   (axil_rx_pkt_wdata),
    .m_axil_rx_pkt_wready  (axil_rx_pkt_wready),
    .m_axil_rx_pkt_bvalid  (axil_rx_pkt_bvalid),
    .m_axil_rx_pkt_bresp   (axil_rx_pkt_bresp),
    .m_axil_rx_pkt_bready  (axil_rx_pkt_bready),
    .m_axil_rx_pkt_arvalid (axil_rx_pkt_arvalid),
    .m_axil_rx_pkt_araddr  (axil_rx_pkt_araddr),
    .m_axil_rx_pkt_arready (axil_rx_pkt_arready),
    .m_axil_rx_pkt_rvalid  (axil_rx_pkt_rvalid),
    .m_axil_rx_pkt_rdata   (axil_rx_pkt_rdata),
    .m_axil_rx_pkt_rresp   (axil_rx_pkt_rresp),
    .m_axil_rx_pkt_rready  (axil_rx_pkt_rready),

    .m_axil_cmac_awvalid (axil_cmac_awvalid),
    .m_axil_cmac_awaddr  (axil_cmac_awaddr),
    .m_axil_cmac_awready (axil_cmac_awready),
    .m_axil_cmac_wvalid  (axil_cmac_wvalid),
    .m_axil_cmac_wdata   (axil_cmac_wdata),
    .m_axil_cmac_wready  (axil_cmac_wready),
    .m_axil_cmac_bvalid  (axil_cmac_bvalid),
    .m_axil_cmac_bresp   (axil_cmac_bresp),
    .m_axil_cmac_bready  (axil_cmac_bready),
    .m_axil_cmac_arvalid (axil_cmac_arvalid),
    .m_axil_cmac_araddr  (axil_cmac_araddr),
    .m_axil_cmac_arready (axil_cmac_arready),
    .m_axil_cmac_rvalid  (axil_cmac_rvalid),
    .m_axil_cmac_rdata   (axil_cmac_rdata),
    .m_axil_cmac_rresp   (axil_cmac_rresp),
    .m_axil_cmac_rready  (axil_cmac_rready),



    .shell_rstn          (shell_rstn),
    .shell_rst_done      (shell_rst_done),
    .user_rstn           (user_rstn),
    .user_rst_done       (user_rst_done),
	
	.port_speed_mod      (port_speed_mod),
    .statis_cnt_clear_en (statis_cnt_clear_en),
	.mac_speed_select    (),
    .debug_h2c_tready_sum_cnt (debug_h2c_tready_sum_cnt),  
    .debug_c2h_tready_sum_cnt (debug_c2h_tready_sum_cnt),
    .debug_h2c_tready_cnt     (debug_h2c_tready_cnt),
    .debug_c2h_tready_cnt     (debug_c2h_tready_cnt),
    .debug_c2h_drop_sum_cnt   (debug_c2h_drop_sum_cnt),
	.cpl_fifo_wr_en_cnt       (cpl_fifo_wr_en_cnt),
	.cpl_fifo_rd_en_cnt       (cpl_fifo_rd_en_cnt),
	.debug_qdma0_tx_axis_tlast_cnt(debug_qdma0_tx_axis_tlast_cnt),
	.debug_qdma1_tx_axis_tlast_cnt(debug_qdma1_tx_axis_tlast_cnt),
	.debug_qdma2_tx_axis_tlast_cnt(debug_qdma2_tx_axis_tlast_cnt),
	.debug_qdma3_tx_axis_tlast_cnt(debug_qdma3_tx_axis_tlast_cnt),
    .debug_qdma0_rx_axis_tlast_cnt(debug_qdma0_rx_axis_tlast_cnt),
	.debug_qdma1_rx_axis_tlast_cnt(debug_qdma1_rx_axis_tlast_cnt),
	.debug_qdma2_rx_axis_tlast_cnt(debug_qdma2_rx_axis_tlast_cnt),
	.debug_qdma3_rx_axis_tlast_cnt(debug_qdma3_rx_axis_tlast_cnt),
    .debug_mac0_tx_axis_tlast_cnt(debug_mac0_tx_axis_tlast_cnt),
    .debug_mac1_tx_axis_tlast_cnt(debug_mac1_tx_axis_tlast_cnt),
    .debug_mac2_tx_axis_tlast_cnt(debug_mac2_tx_axis_tlast_cnt),
    .debug_mac3_tx_axis_tlast_cnt(debug_mac3_tx_axis_tlast_cnt),
    .debug_mac0_rx_axis_tlast_cnt(debug_mac0_rx_axis_tlast_cnt),
    .debug_mac1_rx_axis_tlast_cnt(debug_mac1_rx_axis_tlast_cnt),
    .debug_mac2_rx_axis_tlast_cnt(debug_mac2_rx_axis_tlast_cnt),
    .debug_mac3_rx_axis_tlast_cnt(debug_mac3_rx_axis_tlast_cnt),
    .debug_cmac0_adapter_tlast_cnt(debug_cmac0_adapter_tlast_cnt),
    .debug_cmac1_adapter_tlast_cnt(debug_cmac1_adapter_tlast_cnt),
    .debug_cmac2_adapter_tlast_cnt(debug_cmac2_adapter_tlast_cnt),
    .debug_cmac3_adapter_tlast_cnt(debug_cmac3_adapter_tlast_cnt),	
    .debug_qdma0_tx_axis_byte_cnt(debug_qdma0_tx_axis_byte_cnt),
    .debug_qdma1_tx_axis_byte_cnt(debug_qdma1_tx_axis_byte_cnt),
    .debug_qdma2_tx_axis_byte_cnt(debug_qdma2_tx_axis_byte_cnt),
    .debug_qdma3_tx_axis_byte_cnt(debug_qdma3_tx_axis_byte_cnt),
    .debug_qdma0_rx_axis_byte_cnt(debug_qdma0_rx_axis_byte_cnt),
    .debug_qdma1_rx_axis_byte_cnt(debug_qdma1_rx_axis_byte_cnt),
    .debug_qdma2_rx_axis_byte_cnt(debug_qdma2_rx_axis_byte_cnt),
    .debug_qdma3_rx_axis_byte_cnt(debug_qdma3_rx_axis_byte_cnt),
    .debug_pkt0_rx_cnt(64'd0),
    .debug_pkt1_rx_cnt(64'd0),
    .debug_pkt2_rx_cnt(64'd0),
    .debug_pkt3_rx_cnt(64'd0),
    .ctl_tx_pause_req    (ctl_tx_pause_req   ),
    .ctl_tx_resend_pause (ctl_tx_resend_pause),
    .stat_rx_pause_req   (stat_rx_pause_req  ),
    .mac_pause_enable    (mac_pause_enable   ),
    .link_up0(link_up0),
	.link_up1(link_up1),
	.link_up2(link_up2),
	.link_up3(link_up3),
    .stat_rx_local_fault_0(stat_rx_local_fault_0),                        
    .stat_rx_local_fault_1(stat_rx_local_fault_1),                        
    .stat_rx_local_fault_2(stat_rx_local_fault_2),                        
    .stat_rx_local_fault_3(stat_rx_local_fault_3),                        
    .stat_rx_block_lock_0(stat_rx_block_lock_0),                          
    .stat_rx_block_lock_1(stat_rx_block_lock_1),                          
    .stat_rx_block_lock_2(stat_rx_block_lock_2),                          
    .stat_rx_block_lock_3(stat_rx_block_lock_3),                          
    .stat_rx_remote_fault_0(stat_rx_remote_fault_0),                      
    .stat_rx_remote_fault_1(stat_rx_remote_fault_1),                      
    .stat_rx_remote_fault_2(stat_rx_remote_fault_2),                      
    .stat_rx_remote_fault_3(stat_rx_remote_fault_3),                      
	
	.debug_rx_packet_bad_fcs_0(0),
	.debug_rx_packet_bad_fcs_1(0),	
	.debug_rx_packet_bad_fcs_2(0),
	.debug_rx_packet_bad_fcs_3(0),	
	
	.debug_tx_frame_error_0(0),
	.debug_tx_frame_error_1(0),	
	.debug_tx_frame_error_2(0),	
	.debug_tx_frame_error_3(0),
	
	.gtime_value         (),
	.gtime_set           (),
    .rocev2_stamp_en     (),
    .aclk                (axil_aclk),
    .aresetn             (powerup_rstn)
  ); 
    
    

    assign fan_ctl = 1'b0;

    



	
endmodule: yuansec_shell_4x10g
`resetall
