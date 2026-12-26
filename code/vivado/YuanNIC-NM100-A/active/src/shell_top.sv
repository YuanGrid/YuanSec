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
`resetall
`include "shell_macros.vh"
`default_nettype none
`timescale 1ns/1ps
module yuansec_shell #(
  parameter [31:0] BUILD_TIMESTAMP = 32'h01010000,
  parameter int    MIN_PKT_LEN     = 60,
  parameter int    MAX_PKT_LEN     = 1518,
  parameter int    USE_PHYS_FUNC   = 1,
  parameter int    NUM_PHYS_FUNC   = 2,
  parameter int    NUM_QUEUE       = 512,
  parameter int    NUM_CMAC_PORT   = 2,
  
  parameter      CLOCKING_MODE   = "independent_clock",
  parameter int  CDC_SYNC_STAGES = 2,
  parameter int  TDATA_W         = 512,
  parameter int  TID_W           = 1,
  parameter int  TDEST_W         = 1,
  parameter int  TUSER_W         = 1,

  // 环控制器 / doorbell 是否进综合。**2026-12-23 起默认 1**：ring_controller 时序整改后
  // 单模块 OOC 在 250MHz 下 WNS ≥ 0（无失败端点，LUT 约 2.5 万）；设 0 可以退回占位从设备
  // （槽位 0 读回 0xD000xxxx），用于隔离环控制器做调试 / 对比编译。
  parameter int  RING_ENABLE     = 1
) (


  input  wire           [15:0] pcie_rxp,
  input  wire           [15:0] pcie_rxn,
  output wire           [15:0] pcie_txp,
  output wire           [15:0] pcie_txn,
  input  wire                  pcie_refclk_p,
  input  wire                  pcie_refclk_n,
  input  wire                  pcie_rstn,

  output wire                    qsfp0_lpmode,
  output wire                    qsfp0_modsell,
  output wire                    qsfp0_restl,
  input  wire                    qsfp0_intl,
  
  output wire                   qsfp1_lpmode,
  output wire                   qsfp1_modsell,
  output wire                   qsfp1_restl,
  input  wire                   qsfp1_intl,

  input  wire              [3:0] qsfp0_rxp,
  input  wire              [3:0] qsfp0_rxn,
  output wire              [3:0] qsfp0_txp,
  output wire              [3:0] qsfp0_txn,
  input  wire                    qsfp0_refclk_p,
  input  wire                    qsfp0_refclk_n,

  input  wire             [3:0] qsfp1_rxp,
  input  wire             [3:0] qsfp1_rxn,
  output wire             [3:0] qsfp1_txp,
  output wire             [3:0] qsfp1_txn,
  input  wire                   qsfp1_refclk_p,
  input  wire                   qsfp1_refclk_n,
  
  output wire			   [2:0] qsfp0_link_led,
  output wire			   [2:0] qsfp0_act_led,
  output wire			   [2:0] qsfp1_link_led,
  output wire			   [2:0] qsfp1_act_led,
  
  inout  wire            [15:4] flash_data,
  output wire            [25:0] flash_addr,
  output wire                   flash_oe_n,
  output wire                   flash_we_n,
  
  input wire                    fpga_refclk_200_p,
  input wire                    fpga_refclk_200_n,

  output wire                   fan_ctl

);



 

(*mark_debug = "true"*)  wire         powerup_rstn;
(*mark_debug = "true"*)  wire         pcie_user_lnk_up;
(*mark_debug = "true"*)  wire         pcie_phy_ready;

  // BAR2-mapped master AXI-Lite feeding into system configuration block
  (*mark_debug="true"*)  wire         axil_pcie_awvalid;
  (*mark_debug="true"*)  wire  [31:0] axil_pcie_awaddr;
  (*mark_debug="true"*)  wire         axil_pcie_awready;
  (*mark_debug="true"*)  wire         axil_pcie_wvalid;
  (*mark_debug="true"*)  wire  [31:0] axil_pcie_wdata;
  (*mark_debug="true"*)  wire         axil_pcie_wready;
  (*mark_debug="true"*)  wire         axil_pcie_bvalid;
  (*mark_debug="true"*)  wire   [1:0] axil_pcie_bresp;
  (*mark_debug="true"*)  wire         axil_pcie_bready;
  (*mark_debug="true"*)  wire         axil_pcie_arvalid;
  (*mark_debug="true"*)  wire  [31:0] axil_pcie_araddr;
  (*mark_debug="true"*)  wire         axil_pcie_arready;
  (*mark_debug="true"*)  wire         axil_pcie_rvalid;
  (*mark_debug="true"*)  wire  [31:0] axil_pcie_rdata;
  (*mark_debug="true"*)  wire   [1:0] axil_pcie_rresp;
  (*mark_debug="true"*)  wire         axil_pcie_rready;
  

  

  wire         qsfp_intl_signal_debug;
  
  assign qsfp0_lpmode  = 1'b0;
  assign qsfp0_modsell = 1'b0;
  assign qsfp0_restl   = 1'b1;
  assign qsfp1_lpmode  = 1'b0;
  assign qsfp1_modsell = 1'b0;
  assign qsfp1_restl   = 1'b1;  
  //assign qsfp_intl_signal_debug = qsfp_intl; 
  
  wire pcie_rstn_int;

  IBUF pcie_rstn_ibuf_inst (.I(pcie_rstn), .O(pcie_rstn_int));




  wire                         axil_qdma_awvalid;
  wire                  [31:0] axil_qdma_awaddr;
  wire                         axil_qdma_awready;
  wire                         axil_qdma_wvalid;
  wire                  [31:0] axil_qdma_wdata;
  wire                         axil_qdma_wready;
  wire                         axil_qdma_bvalid;
  wire                   [1:0] axil_qdma_bresp;
  wire                         axil_qdma_bready;
  wire                         axil_qdma_arvalid;
  wire                  [31:0] axil_qdma_araddr;
  wire                         axil_qdma_arready;
  wire                         axil_qdma_rvalid;
  wire                  [31:0] axil_qdma_rdata;
  wire                   [1:0] axil_qdma_rresp;
  wire                         axil_qdma_rready;

 

  wire     				 [1:0] axil_adap_awvalid;
  wire  				[63:0] axil_adap_awaddr;
  wire     				 [1:0] axil_adap_awready;
  wire     				 [1:0] axil_adap_wvalid;
  wire  				[63:0] axil_adap_wdata;
  wire     				 [1:0] axil_adap_wready;
  wire     				 [1:0] axil_adap_bvalid;
  wire   				 [3:0] axil_adap_bresp;
  wire                   [1:0] axil_adap_bready;
  wire                   [1:0] axil_adap_arvalid;
  wire  				[63:0] axil_adap_araddr;
  wire     				 [1:0] axil_adap_arready;
  wire     				 [1:0] axil_adap_rvalid;
  wire  				[63:0] axil_adap_rdata;
  wire   				 [3:0] axil_adap_rresp;
  wire                	 [1:0] axil_adap_rready;
  
  wire                 [3:0]   axil_rx_pkt_awvalid;
  wire                [255:0]  axil_rx_pkt_awaddr;
  wire                 [3:0]   axil_rx_pkt_awready;
  wire                 [3:0]   axil_rx_pkt_wvalid;
  wire                [255:0]  axil_rx_pkt_wdata;
  wire                 [3:0]   axil_rx_pkt_wready;
  wire                 [3:0]   axil_rx_pkt_bvalid;
  wire                 [7:0]   axil_rx_pkt_bresp;
  wire                 [3:0]   axil_rx_pkt_bready;
  wire                 [3:0]   axil_rx_pkt_arvalid;
  wire                [255:0]  axil_rx_pkt_araddr;
  wire                 [3:0]   axil_rx_pkt_arready;
  wire                 [3:0]   axil_rx_pkt_rvalid;
  wire                [255:0]  axil_rx_pkt_rdata;
  wire                 [7:0]   axil_rx_pkt_rresp;
  wire                 [3:0]   axil_rx_pkt_rready;  

  wire     				 [1:0] axil_cmac_awvalid;
  wire  				[63:0] axil_cmac_awaddr;
  wire     				 [1:0] axil_cmac_awready;
  wire     				 [1:0] axil_cmac_wvalid;
  wire  				[63:0] axil_cmac_wdata;
  wire     				 [1:0] axil_cmac_wready;
  wire     				 [1:0] axil_cmac_bvalid;
  wire   				 [3:0] axil_cmac_bresp;
  wire                   [1:0] axil_cmac_bready;
  wire                   [1:0] axil_cmac_arvalid;
  wire  				[63:0] axil_cmac_araddr;
  wire     				 [1:0] axil_cmac_arready;
  wire     				 [1:0] axil_cmac_rvalid;
  wire  				[63:0] axil_cmac_rdata;
  wire   				 [3:0] axil_cmac_rresp;
  wire                	 [1:0] axil_cmac_rready; 
  
    (* mark_debug = "true" *)wire                         axil_box0_awvalid;
    (* mark_debug = "true" *)wire                  [31:0] axil_box0_awaddr;
    (* mark_debug = "true" *)wire                         axil_box0_awready;
    (* mark_debug = "true" *)wire                         axil_box0_wvalid;
    (* mark_debug = "true" *)wire                  [31:0] axil_box0_wdata;
    (* mark_debug = "true" *)wire                         axil_box0_wready;
    (* mark_debug = "true" *)wire                         axil_box0_bvalid;
    (* mark_debug = "true" *)wire                   [1:0] axil_box0_bresp;
    (* mark_debug = "true" *)wire                         axil_box0_bready;
    (* mark_debug = "true" *)wire                         axil_box0_arvalid;
    (* mark_debug = "true" *)wire                  [31:0] axil_box0_araddr;
    (* mark_debug = "true" *)wire                         axil_box0_arready;
    (* mark_debug = "true" *)wire                         axil_box0_rvalid;
    (* mark_debug = "true" *)wire                  [31:0] axil_box0_rdata;
    (* mark_debug = "true" *)wire                   [1:0] axil_box0_rresp;
    (* mark_debug = "true" *)wire                         axil_box0_rready;
  
  
   
  
  
  



  // QDMA subsystem interfaces to the box running at 250MHz
  (*mark_debug = "true"*)wire                   [1:0] axis_qdma_h2c_tvalid;
  (*mark_debug = "true"*)wire                [1023:0] axis_qdma_h2c_tdata;
  (*mark_debug = "true"*)wire                 [127:0] axis_qdma_h2c_tkeep;
  (*mark_debug = "true"*)wire                   [1:0] axis_qdma_h2c_tlast;
  (*mark_debug = "true"*)wire                  [31:0] axis_qdma_h2c_tuser_size;
  (*mark_debug = "true"*)wire                  [31:0] axis_qdma_h2c_tuser_src;
  (*mark_debug = "true"*)wire                  [31:0] axis_qdma_h2c_tuser_dst;
  (*mark_debug = "true"*)wire                   [1:0] axis_qdma_h2c_tready;

 
  

 (*mark_debug = "true"*)  wire                   [0:0] axis_qdma_h2c_cmac0_in_tvalid;
  wire                 [511:0] axis_qdma_h2c_cmac0_in_tdata;
  wire                  [63:0] axis_qdma_h2c_cmac0_in_tkeep;
 (*mark_debug = "true"*) wire                   [0:0] axis_qdma_h2c_cmac0_in_tlast;
 (*mark_debug = "true"*) wire                  [15:0] axis_qdma_h2c_cmac0_in_tuser_size;
  wire                  [15:0] axis_qdma_h2c_cmac0_in_tuser_src;
  wire                  [15:0] axis_qdma_h2c_cmac0_in_tuser_dst;
 (*mark_debug = "true"*) wire                   [0:0] axis_qdma_h2c_cmac0_in_tready;

  wire                   [0:0] axis_qdma_h2c_cmac1_in_tvalid;
  wire                 [511:0] axis_qdma_h2c_cmac1_in_tdata;
  wire                  [63:0] axis_qdma_h2c_cmac1_in_tkeep;
  wire                   [0:0] axis_qdma_h2c_cmac1_in_tlast;
  wire                  [15:0] axis_qdma_h2c_cmac1_in_tuser_size;
  wire                  [15:0] axis_qdma_h2c_cmac1_in_tuser_src;
  wire                  [15:0] axis_qdma_h2c_cmac1_in_tuser_dst;
  wire                   [0:0] axis_qdma_h2c_cmac1_in_tready;


  
  wire                   [0:0] axis_qdma_c2h0_tvalid;
  wire                 [511:0] axis_qdma_c2h0_tdata;
  wire                  [63:0] axis_qdma_c2h0_tkeep;
  wire                   [0:0] axis_qdma_c2h0_tlast;
  wire                  [15:0] axis_qdma_c2h0_tuser_size;
  wire                  [15:0] axis_qdma_c2h0_tuser_src;
  wire                  [15:0] axis_qdma_c2h0_tuser_dst;
  wire                   [0:0] axis_qdma_c2h0_tready;

  wire                   [0:0] axis_qdma_c2h1_tvalid;
  wire                 [511:0] axis_qdma_c2h1_tdata;
  wire                  [63:0] axis_qdma_c2h1_tkeep;
  wire                   [0:0] axis_qdma_c2h1_tlast;
  wire                  [15:0] axis_qdma_c2h1_tuser_size;
  wire                  [15:0] axis_qdma_c2h1_tuser_src;
  wire                  [15:0] axis_qdma_c2h1_tuser_dst;
  wire                   [0:0] axis_qdma_c2h1_tready;
  

 (*mark_debug = "true"*)  wire                   [1:0] axis_qdma_c2h_tvalid;
  wire                [1023:0] axis_qdma_c2h_tdata;
  wire                 [127:0] axis_qdma_c2h_tkeep;
  wire                   [1:0] axis_qdma_c2h_tlast;
  wire                  [31:0] axis_qdma_c2h_tuser_size;
  wire                  [31:0] axis_qdma_c2h_tuser_src;
  wire                  [31:0] axis_qdma_c2h_tuser_dst;
 (*mark_debug = "true"*)  wire                   [1:0] axis_qdma_c2h_tready;

  // ARP/ICMP 指定队列号原来来自 pkt_rcv 寄存器（已随测试仪删除）；queue_function 里这个输入没有使用，固定为 0
  wire [11*NUM_PHYS_FUNC-1:0] arp_icmp_qid = '0;
  
  assign axis_qdma_c2h0_tready           = axis_qdma_c2h_tready[0];
  assign axis_qdma_c2h1_tready           = axis_qdma_c2h_tready[1];
  assign axis_qdma_c2h_tvalid[0]         = axis_qdma_c2h0_tvalid;
  assign axis_qdma_c2h_tvalid[1]         = axis_qdma_c2h1_tvalid;
  assign axis_qdma_c2h_tdata[511:0]      = axis_qdma_c2h0_tdata; 
  assign axis_qdma_c2h_tdata[1023:512]   = axis_qdma_c2h1_tdata;
  assign axis_qdma_c2h_tkeep[63:0]       = axis_qdma_c2h0_tkeep;
  assign axis_qdma_c2h_tkeep[127:64]     = axis_qdma_c2h1_tkeep;
  assign axis_qdma_c2h_tlast[0]          = axis_qdma_c2h0_tlast;
  assign axis_qdma_c2h_tlast[1]          = axis_qdma_c2h1_tlast;
  assign axis_qdma_c2h_tuser_size[15:0]  = axis_qdma_c2h0_tuser_size;
  assign axis_qdma_c2h_tuser_size[31:16] = axis_qdma_c2h1_tuser_size;  
  assign axis_qdma_c2h_tuser_src[15:0]   = axis_qdma_c2h0_tuser_src;
  assign axis_qdma_c2h_tuser_src[31:16]  = axis_qdma_c2h1_tuser_src;  
  assign axis_qdma_c2h_tuser_dst[15:0]   = axis_qdma_c2h0_tuser_dst;
  assign axis_qdma_c2h_tuser_dst[31:16]  = axis_qdma_c2h1_tuser_dst;    

  
 

  
  // CMAC subsystem interfaces to the box running at 322MHz
 (*mark_debug = "true"*)wire     				 [0:0] axis_cmac0_rx_tvalid;
 (*mark_debug = "true"*)wire 				   [511:0] axis_cmac0_rx_tdata;
 (*mark_debug = "true"*)wire  			    [63:0] axis_cmac0_rx_tkeep;
 (*mark_debug = "true"*)wire     				 [0:0] axis_cmac0_rx_tlast;
 (*mark_debug = "true"*)wire     				 [0:0] axis_cmac0_rx_tuser_err;

 (*mark_debug = "true"*) wire     				 [0:0] axis_cmac1_rx_tvalid;
 (*mark_debug = "true"*) wire 				   [511:0] axis_cmac1_rx_tdata;
 (*mark_debug = "true"*) wire  			    [63:0] axis_cmac1_rx_tkeep;
 (*mark_debug = "true"*) wire     				 [0:0] axis_cmac1_rx_tlast;
 (*mark_debug = "true"*) wire     				 [0:0] axis_cmac1_rx_tuser_err; 
 
  wire          mac_tx_axis_tready[0:1];
  wire          mac_tx_axis_tvalid[0:1];
  wire          mac_tx_axis_tlast[0:1];
  wire          mac_tx_axis_tuser[0:1];
  wire[511:0]   mac_tx_axis_tdata[0:1];
  wire[63:0]    mac_tx_axis_tkeep[0:1];
  
 
 (*mark_debug = "true"*) wire                         mac_tx_axis_tready_0;
 (*mark_debug = "true"*) wire 						  mac_tx_axis_tvalid_0 = mac_tx_axis_tvalid[0];
 (*mark_debug = "true"*) wire 						  mac_tx_axis_tlast_0  = mac_tx_axis_tlast[0];
 (*mark_debug = "true"*) wire 						  mac_tx_axis_tuser_0  = mac_tx_axis_tuser[0];
 (*mark_debug = "true"*) wire				  [511:0] mac_tx_axis_tdata_0  = mac_tx_axis_tdata[0];
 (*mark_debug = "true"*) wire				  [63:0]  mac_tx_axis_tkeep_0  = mac_tx_axis_tkeep[0]; 
 assign 						                      mac_tx_axis_tready[0]= mac_tx_axis_tready_0; 

  
  (*mark_debug = "true"*) wire                        mac_tx_axis_tready_1;
  (*mark_debug = "true"*) wire 						  mac_tx_axis_tvalid_1 = mac_tx_axis_tvalid[1];
  (*mark_debug = "true"*) wire 						  mac_tx_axis_tlast_1  = mac_tx_axis_tlast[1];
  (*mark_debug = "true"*) wire 						  mac_tx_axis_tuser_1  = mac_tx_axis_tuser[1];
  (*mark_debug = "true"*) wire				  [511:0] mac_tx_axis_tdata_1  = mac_tx_axis_tdata[1];
  (*mark_debug = "true"*) wire				  [63:0]  mac_tx_axis_tkeep_1  = mac_tx_axis_tkeep[1];   
  assign  				                              mac_tx_axis_tready[1]= mac_tx_axis_tready_1;
  
 
  
   wire                  [31:0] shell_rstn;
   wire                  [31:0] shell_rst_done;
  (*mark_debug="true"*) wire                         qdma_rstn;
  (*mark_debug="true"*) wire                         qdma_rst_done;
  (*mark_debug="true"*) wire     				 [1:0] adap_rstn;
  (*mark_debug="true"*) wire     				 [1:0] adap_rst_done;
  (*mark_debug="true"*) wire     				 [1:0] cmac_rstn;
  (*mark_debug="true"*) wire     				 [1:0] cmac_rst_done;

  wire                  [31:0] user_rstn;
  wire                  [31:0] user_rst_done;
  wire                  [15:0] user_250mhz_rstn;
  wire                  [15:0] user_250mhz_rst_done;
  wire                   [7:0] user_322mhz_rstn;
  wire                   [7:0] user_322mhz_rst_done;
  (*mark_debug="true"*) wire                         box_250mhz_rstn;
  (*mark_debug="true"*) wire                         box_250mhz_rst_done;
  (*mark_debug="true"*) wire                         box_322mhz_rstn;
  (*mark_debug="true"*) wire                         box_322mhz_rst_done;

  wire                         axil_aclk;
  wire                         axis_aclk;

  wire     				 	   cmac0_clk;
  wire     				 	   cmac1_clk; 
  wire                         clk_300;
  wire                         refclk_100;
  wire                         refclk_100_bufg;
  
  wire                         sys_rst;



  
(*mark_debug = "true"*)  wire                   [0:0] axis_adapter_c2h0_tvalid;
(*mark_debug = "true"*)  wire                 [511:0] axis_adapter_c2h0_tdata;
(*mark_debug = "true"*)  wire                  [63:0] axis_adapter_c2h0_tkeep;
(*mark_debug = "true"*)  wire                   [0:0] axis_adapter_c2h0_tlast;
(*mark_debug = "true"*)  wire                  [15:0] axis_adapter_c2h0_tuser_size;
(*mark_debug = "true"*)  wire                  [15:0] axis_adapter_c2h0_tuser_src;
(*mark_debug = "true"*)  wire                  [15:0] axis_adapter_c2h0_tuser_dst;
(*mark_debug = "true"*)  wire                   [0:0] axis_adapter_c2h0_tready;


(*mark_debug = "true"*)  wire                   [0:0] axis_adapter_c2h1_tvalid;
  wire                 [511:0] axis_adapter_c2h1_tdata;
  wire                  [63:0] axis_adapter_c2h1_tkeep;
(*mark_debug = "true"*)  wire                   [0:0] axis_adapter_c2h1_tlast;
  wire                  [15:0] axis_adapter_c2h1_tuser_size;
  wire                  [15:0] axis_adapter_c2h1_tuser_src;
  wire                  [15:0] axis_adapter_c2h1_tuser_dst;
(*mark_debug = "true"*)  wire                   [0:0] axis_adapter_c2h1_tready;  
  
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
  

  wire link_up0;
  wire link_up1;
  wire camc0_link_status;
  wire camc1_link_status;
  assign link_up0 = camc0_link_status;
  assign link_up1 = camc1_link_status;

  assign qsfp0_link_led[0] = 0;    
  assign qsfp0_link_led[1] = camc1_link_status;
  assign qsfp0_link_led[2] = 0;
  
  assign qsfp1_link_led[0] = 0;    
  assign qsfp1_link_led[1] = camc0_link_status;
  assign qsfp1_link_led[2] = 0;
  
  assign qsfp0_act_led[0] = 0;
  assign qsfp0_act_led[1] = (axis_cmac1_rx_tvalid & axis_cmac1_rx_tlast)|(mac_tx_axis_tvalid_1 & mac_tx_axis_tlast_1);
  assign qsfp0_act_led[2] = 0;
  
  assign qsfp1_act_led[0] = 0;
  assign qsfp1_act_led[1] = (axis_cmac0_rx_tvalid & axis_cmac0_rx_tlast)|(mac_tx_axis_tvalid_0 & mac_tx_axis_tlast_0);
  assign qsfp1_act_led[2] = 0;  
  
  
  wire         statis_cnt_clear_en;


  wire[63:0] debug_h2c_tready_sum_cnt;
  wire[63:0] debug_c2h_tready_sum_cnt;
  wire[63:0] debug_h2c_tready_cnt;
  wire[63:0] debug_c2h_tready_cnt;
  wire[63:0] debug_c2h_drop_sum_cnt;
  wire[63:0] cpl_fifo_wr_en_cnt;
  wire[63:0] cpl_fifo_rd_en_cnt;

  // ===== C2H 逐 PF 诊断计数（2026-12-09）=====
  // dbg_c2h_fn_cnt 是 6 个 64 位计数 × NUM_PHYS_FUNC，顺序见 queue_function.sv：
  //   0 in_axis_pkt  1 buf_out_pkt  2 qid_wr  3 qid_rd  4 qid_empty_stall  5 buf_empty_qid_left
  wire [7*64*NUM_PHYS_FUNC-1:0] dbg_c2h_fn_cnt;
  // 拆成每 PF 的具名信号，避免 system_config 依赖 NUM_PHYS_FUNC
  wire [63:0] dbg_fn0_in_axis_pkt     = dbg_c2h_fn_cnt[0*448 +   0 +: 64];
  wire [63:0] dbg_fn0_buf_out_pkt     = dbg_c2h_fn_cnt[0*448 +  64 +: 64];
  wire [63:0] dbg_fn0_qid_wr_cnt      = dbg_c2h_fn_cnt[0*448 + 128 +: 64];
  wire [63:0] dbg_fn0_qid_rd_cnt      = dbg_c2h_fn_cnt[0*448 + 192 +: 64];
  wire [63:0] dbg_fn0_qid_empty_stall = dbg_c2h_fn_cnt[0*448 + 256 +: 64];
  wire [63:0] dbg_fn0_buf_empty_qid   = dbg_c2h_fn_cnt[0*448 + 320 +: 64];
  wire [63:0] dbg_fn0_qid_fifo_ovf    = dbg_c2h_fn_cnt[0*448 + 384 +: 64];
  wire [63:0] dbg_fn1_in_axis_pkt     = dbg_c2h_fn_cnt[1*448 +   0 +: 64];
  wire [63:0] dbg_fn1_buf_out_pkt     = dbg_c2h_fn_cnt[1*448 +  64 +: 64];
  wire [63:0] dbg_fn1_qid_wr_cnt      = dbg_c2h_fn_cnt[1*448 + 128 +: 64];
  wire [63:0] dbg_fn1_qid_rd_cnt      = dbg_c2h_fn_cnt[1*448 + 192 +: 64];
  wire [63:0] dbg_fn1_qid_empty_stall = dbg_c2h_fn_cnt[1*448 + 256 +: 64];
  wire [63:0] dbg_fn1_buf_empty_qid   = dbg_c2h_fn_cnt[1*448 + 320 +: 64];
  wire [63:0] dbg_fn1_qid_fifo_ovf    = dbg_c2h_fn_cnt[1*448 + 384 +: 64];
  wire [31:0] dbg_c2h_arb_state;
  wire [63:0] dbg_c2h_full_stall;
  wire [63:0] dbg_c2h_grant_cnt0;
  wire [63:0] dbg_c2h_grant_cnt1;
  // adapter 接收丢包/错包
  wire [63:0] dbg_rx_pkt_drop0;
  wire [63:0] dbg_rx_pkt_err0;
  wire [63:0] dbg_rx_pkt_drop1;
  wire [63:0] dbg_rx_pkt_err1;
  

  // First 4-bit for QDMA subsystem
  //
  // 2026-12-08: bit0（QDMA）、bit5/bit9（adapter）必须是**同一个复位域**。
  //   C2H 仲裁器 qdma_subsystem_c2h 的 processing[] 只在整包 tlast 或 QDMA 复位
  //   （axil_aresetn）时清零。原来三者独立：单写 bit0 -> adapter 的读指针 /
  //   size FIFO 与仲裁器的包边界脱节（ad0out 落后 MAC0rx、复位后帧整体错位）；
  //   单写 bit5/9 -> adapter 被复位而 processing[] 卡在 1，仲裁器永远只授予该口，
  //   C2H 两个 PF 一起停摆。实测唯一的恢复组合是 0x00C=0x221（bit0+5+9）。
  //   这里把三者 AND 成一个复位组，任意一位都能把整条 RX 通路复位干净。
  //   组内复位会冲掉 QDMA 队列，必须 rmmod 后执行（见 deploy/yuancli reset）。
  wire rx_group_rstn;
  assign rx_group_rstn = shell_rstn[0] & shell_rstn[5] & shell_rstn[9];

  assign qdma_rstn           = rx_group_rstn;
  assign shell_rst_done[0]   = qdma_rst_done;
  assign shell_rst_done[3:1] = 3'b111;

  assign sys_rst = ~pcie_rstn_int;

  // For each CMAC port, use the subsequent 4-bit: bit 0 for CMAC subsystem and
  // bit 1 for the corresponding adapter.  CMAC 子系统保持独立（改 RS-FEC /
  // 重新建链不影响 RX 缓冲）。adapter 只跟随复位组，见上面的说明。
  generate for (genvar i = 0; i < 2; i++) begin: cmac_rst
    assign adap_rstn[i] = rx_group_rstn;
    assign cmac_rstn[i] = shell_rstn[(i+1)*4];
    assign shell_rst_done[(i+1)*4 +: 4] = {2'b11, adap_rst_done[i], cmac_rst_done[i]};
  end: cmac_rst
  endgenerate

  generate for (genvar i = (2+1)*4; i < 32; i++) begin: unused_rst
    assign shell_rst_done[i] = 1'b1;
  end: unused_rst
  endgenerate

  // The box running at 250MHz takes 16+1 user reset pairs, with the extra one
  // used by the box itself.  Similarly, the box running at 322MHz takes 8+1
  // pairs.  The mapping is as follows.
  //
  // | 31    | 30    | 29 ... 24 | 23 ... 16 | 15 ... 0 |
  // ----------------------------------------------------
  // | b@250 | b@322 | Reserved  | user@322  | user@250 |
  assign user_250mhz_rstn     = user_rstn[15:0];
  assign user_rst_done[15:0]  = user_250mhz_rst_done;
  assign user_322mhz_rstn     = user_rstn[23:16];
  assign user_rst_done[23:16] = user_322mhz_rst_done;

  assign box_250mhz_rstn      = user_rstn[31];
  assign user_rst_done[31]    = box_250mhz_rst_done;
  assign box_322mhz_rstn      = user_rstn[30];
  assign user_rst_done[30]    = box_322mhz_rst_done;

  // Unused pairs must have their rst_done signals tied to 1
  assign user_rst_done[29:24] = {6{1'b1}};

  
  wire sys_clk_250;
  wire sys_clk_125;
  wire sys_clk_locked;

  // 环 doorbell（BAR2 0x200000 槽位 → sys_clk_250 域，给 crypto_engine 里的 ring_controller）
  wire        ring_db_wr;
  wire  [5:0] ring_db_ring;
  wire  [9:0] ring_db_word;
  wire [31:0] ring_db_data;
  wire        ring_db_bad;

  // 环 DMA（S4，2026-12-25）：crypto_engine（eng_clk = sys_clk_250）↔ ring_dma_cdc ↔
  // qdma_subsystem（axis_aclk）。下面 eng_* 一组沿用 crypto_engine 的端口名（eng 域），
  // qdma_* 一组连到 qdma_subsystem 的 bypass / 引擎数据流端口（axis 域），中间的跨域在
  // ring_dma_cdc 里做（四相请求握手 + 异步 FIFO 数据流）。
  wire        h2c_byp_in_st_vld;
  wire        h2c_byp_in_st_rdy;
  wire [63:0] h2c_byp_in_st_addr;
  wire [15:0] h2c_byp_in_st_len;
  wire        h2c_byp_in_st_sop;
  wire        h2c_byp_in_st_eop;
  wire        h2c_byp_in_st_sdi;
  wire        h2c_byp_in_st_mrkr_req;
  wire  [2:0] h2c_byp_in_st_port_id;
  wire [10:0] h2c_byp_in_st_qid;
  wire        h2c_byp_in_st_error;
  wire  [7:0] h2c_byp_in_st_func;
  wire [15:0] h2c_byp_in_st_cidx;
  wire        h2c_byp_in_st_no_dma;

  wire        m_axis_eng_h2c_tvalid;
  wire [511:0] m_axis_eng_h2c_tdata;
  wire        m_axis_eng_h2c_tlast;
  wire [15:0] m_axis_eng_h2c_tuser_size;
  wire [10:0] m_axis_eng_h2c_tuser_qid;
  wire        m_axis_eng_h2c_tready;

  wire        c2h_byp_in_st_csh_vld;
  wire        c2h_byp_in_st_csh_rdy;
  wire [63:0] c2h_byp_in_st_csh_addr;
  wire  [2:0] c2h_byp_in_st_csh_port_id;
  wire [10:0] c2h_byp_in_st_csh_qid;
  wire        c2h_byp_in_st_csh_error;
  wire  [7:0] c2h_byp_in_st_csh_func;
  wire  [6:0] c2h_byp_in_st_csh_pfch_tag;

  wire        s_axis_eng_c2h_tvalid;
  wire        s_axis_eng_c2h_tready;
  wire [511:0] s_axis_eng_c2h_tdata;
  wire        s_axis_eng_c2h_tlast;
  wire [15:0] s_axis_eng_c2h_tuser_size;
  wire [10:0] s_axis_eng_c2h_tuser_qid;

  wire        qdma_h2c_byp_in_st_vld;
  wire        qdma_h2c_byp_in_st_rdy;
  wire [63:0] qdma_h2c_byp_in_st_addr;
  wire [15:0] qdma_h2c_byp_in_st_len;
  wire        qdma_h2c_byp_in_st_sop;
  wire        qdma_h2c_byp_in_st_eop;
  wire        qdma_h2c_byp_in_st_sdi;
  wire        qdma_h2c_byp_in_st_mrkr_req;
  wire  [2:0] qdma_h2c_byp_in_st_port_id;
  wire [10:0] qdma_h2c_byp_in_st_qid;
  wire        qdma_h2c_byp_in_st_error;
  wire  [7:0] qdma_h2c_byp_in_st_func;
  wire [15:0] qdma_h2c_byp_in_st_cidx;
  wire        qdma_h2c_byp_in_st_no_dma;

  wire        qdma_m_axis_eng_h2c_tvalid;
  wire [511:0] qdma_m_axis_eng_h2c_tdata;
  wire        qdma_m_axis_eng_h2c_tlast;
  wire [15:0] qdma_m_axis_eng_h2c_tuser_size;
  wire [10:0] qdma_m_axis_eng_h2c_tuser_qid;
  wire        qdma_m_axis_eng_h2c_tready;

  wire        qdma_c2h_byp_in_st_csh_vld;
  wire        qdma_c2h_byp_in_st_csh_rdy;
  wire [63:0] qdma_c2h_byp_in_st_csh_addr;
  wire  [2:0] qdma_c2h_byp_in_st_csh_port_id;
  wire [10:0] qdma_c2h_byp_in_st_csh_qid;
  wire        qdma_c2h_byp_in_st_csh_error;
  wire  [7:0] qdma_c2h_byp_in_st_csh_func;
  wire  [6:0] qdma_c2h_byp_in_st_csh_pfch_tag;

  wire        qdma_s_axis_eng_c2h_tvalid;
  wire        qdma_s_axis_eng_c2h_tready;
  wire [511:0] qdma_s_axis_eng_c2h_tdata;
  wire        qdma_s_axis_eng_c2h_tlast;
  wire [15:0] qdma_s_axis_eng_c2h_tuser_size;
  wire [10:0] qdma_s_axis_eng_c2h_tuser_qid;

  // 加速引擎完成中断 → QDMA user 中断（S1-12，见文件后部 usr_irq 握手状态机）
  wire        eng_irq;
  wire        usr_irq_in_vld;
  wire [10:0] usr_irq_in_vec;
  wire  [7:0] usr_irq_in_fnc;
  wire        usr_irq_out_ack;
  wire        usr_irq_out_fail;
  wire   cmac_tx_clk[0:3];
  assign cmac_tx_clk[0] = cmac0_clk;
  assign cmac_tx_clk[1] = cmac1_clk;
  // clk_wiz_0：板载 200 MHz 参考 → 250/125 MHz。原来给测试仪和收包统计用；
  // 2026-12-07 起 clk_out1（sys_clk_250）是加速引擎 crypto_engine 的独立时钟，clk_out2 暂无负载。
  clk_wiz_0 clk_wiz_0
   (
    // Clock out ports
    .clk_out1(sys_clk_250),     // output clk_out1
	.clk_out2(sys_clk_125),     // output clk_out1
    // Status and control signals
    .reset(sys_rst), // input reset
    .locked(sys_clk_locked), // output locked：加速引擎复位用
   // Clock in ports
    .clk_in1_p(fpga_refclk_200_p),    // input clk_in1_p
    .clk_in1_n(fpga_refclk_200_n));    // input clk_in1_n  
  
 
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

    .dbg_c2h_fn_cnt                       (dbg_c2h_fn_cnt),
    .dbg_c2h_arb_state                    (dbg_c2h_arb_state),
    .dbg_c2h_full_stall                   (dbg_c2h_full_stall),
    .dbg_c2h_grant_cnt0                   (dbg_c2h_grant_cnt0),
    .dbg_c2h_grant_cnt1                   (dbg_c2h_grant_cnt1),
    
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

    // 加速引擎 DMA 通道（S1-2）：H2C 分流 / C2H 回送
    // 2026-12-25 起经 ring_dma_cdc 接到 crypto_engine 里的 ring_dma_adapter（axis_aclk 域）
    .m_axis_eng_h2c_tvalid                (qdma_m_axis_eng_h2c_tvalid),
    .m_axis_eng_h2c_tdata                 (qdma_m_axis_eng_h2c_tdata),
    .m_axis_eng_h2c_tlast                 (qdma_m_axis_eng_h2c_tlast),
    .m_axis_eng_h2c_tuser_size            (qdma_m_axis_eng_h2c_tuser_size),
    .m_axis_eng_h2c_tuser_qid             (qdma_m_axis_eng_h2c_tuser_qid),
    .m_axis_eng_h2c_tready                (qdma_m_axis_eng_h2c_tready),

    .s_axis_eng_c2h_tvalid                (qdma_s_axis_eng_c2h_tvalid),
    .s_axis_eng_c2h_tdata                 (qdma_s_axis_eng_c2h_tdata),
    .s_axis_eng_c2h_tlast                 (qdma_s_axis_eng_c2h_tlast),
    .s_axis_eng_c2h_tuser_size            (qdma_s_axis_eng_c2h_tuser_size),
    .s_axis_eng_c2h_tuser_qid             (qdma_s_axis_eng_c2h_tuser_qid),
    .s_axis_eng_c2h_tready                (qdma_s_axis_eng_c2h_tready),

    // 加速引擎 QDMA descriptor bypass（S4）：H2C 读请求 / C2H 写描述符
    .h2c_byp_in_st_vld                    (qdma_h2c_byp_in_st_vld),
    .h2c_byp_in_st_addr                   (qdma_h2c_byp_in_st_addr),
    .h2c_byp_in_st_len                    (qdma_h2c_byp_in_st_len),
    .h2c_byp_in_st_sop                    (qdma_h2c_byp_in_st_sop),
    .h2c_byp_in_st_eop                    (qdma_h2c_byp_in_st_eop),
    .h2c_byp_in_st_sdi                    (qdma_h2c_byp_in_st_sdi),
    .h2c_byp_in_st_mrkr_req               (qdma_h2c_byp_in_st_mrkr_req),
    .h2c_byp_in_st_port_id                (qdma_h2c_byp_in_st_port_id),
    .h2c_byp_in_st_qid                    (qdma_h2c_byp_in_st_qid),
    .h2c_byp_in_st_error                  (qdma_h2c_byp_in_st_error),
    .h2c_byp_in_st_func                   (qdma_h2c_byp_in_st_func),
    .h2c_byp_in_st_cidx                   (qdma_h2c_byp_in_st_cidx),
    .h2c_byp_in_st_no_dma                 (qdma_h2c_byp_in_st_no_dma),
    .h2c_byp_in_st_rdy                    (qdma_h2c_byp_in_st_rdy),

    .c2h_byp_in_st_csh_vld                (qdma_c2h_byp_in_st_csh_vld),
    .c2h_byp_in_st_csh_addr               (qdma_c2h_byp_in_st_csh_addr),
    .c2h_byp_in_st_csh_port_id            (qdma_c2h_byp_in_st_csh_port_id),
    .c2h_byp_in_st_csh_qid                (qdma_c2h_byp_in_st_csh_qid),
    .c2h_byp_in_st_csh_error              (qdma_c2h_byp_in_st_csh_error),
    .c2h_byp_in_st_csh_func               (qdma_c2h_byp_in_st_csh_func),
    .c2h_byp_in_st_csh_pfch_tag           (qdma_c2h_byp_in_st_csh_pfch_tag),
    .c2h_byp_in_st_csh_rdy                (qdma_c2h_byp_in_st_csh_rdy),

    // 加速引擎完成中断（S1-12）：QDMA user 中断接口透传
    .usr_irq_in_vld                       (usr_irq_in_vld),
    .usr_irq_in_vec                       (usr_irq_in_vec),
    .usr_irq_in_fnc                       (usr_irq_in_fnc),
    .usr_irq_out_ack                      (usr_irq_out_ack),
    .usr_irq_out_fail                     (usr_irq_out_fail),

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
    .arp_icmp_qid(arp_icmp_qid), 
	
    .axil_aclk                            (axil_aclk),
    .axis_aclk                            (axis_aclk)
  );  


  
  
(*mark_debug = "true"*) reg[63:0] debug_qdma0_tx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_tx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[0] & axis_qdma_h2c_tlast[0] & axis_qdma_h2c_tready[0])
        debug_qdma0_tx_axis_byte_cnt <= debug_qdma0_tx_axis_byte_cnt + axis_qdma_h2c_tuser_size[15:0];
end

(*mark_debug = "true"*) reg[63:0] debug_qdma1_tx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_tx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[1] & axis_qdma_h2c_tlast[1] & axis_qdma_h2c_tready[1])
        debug_qdma1_tx_axis_byte_cnt <= debug_qdma1_tx_axis_byte_cnt + axis_qdma_h2c_tuser_size[31:16];
end
(*mark_debug = "true"*) reg[63:0] debug_qdma0_rx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_rx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[0] & axis_qdma_c2h_tlast[0] & axis_qdma_c2h_tready[0])
        debug_qdma0_rx_axis_byte_cnt <= debug_qdma0_rx_axis_byte_cnt + axis_qdma_c2h_tuser_size[15:0];
end


(*mark_debug = "true"*) reg[63:0] debug_qdma1_rx_axis_byte_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_rx_axis_byte_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[1] & axis_qdma_c2h_tlast[1] & axis_qdma_c2h_tready[1])
        debug_qdma1_rx_axis_byte_cnt <= debug_qdma1_rx_axis_byte_cnt + axis_qdma_c2h_tuser_size[31:16];
end
(*mark_debug = "true"*) reg[63:0] debug_qdma0_tx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_tx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[0] & axis_qdma_h2c_tlast[0] & axis_qdma_h2c_tready[0])
        debug_qdma0_tx_axis_tlast_cnt <= debug_qdma0_tx_axis_tlast_cnt + 1;
end

 (*mark_debug = "true"*) reg[63:0] debug_qdma1_tx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_tx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_h2c_tvalid[1] & axis_qdma_h2c_tlast[1] & axis_qdma_h2c_tready[1])
        debug_qdma1_tx_axis_tlast_cnt <= debug_qdma1_tx_axis_tlast_cnt + 1;
end

 
 (*mark_debug = "true"*) reg[63:0] debug_qdma0_rx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma0_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[0] & axis_qdma_c2h_tlast[0] & axis_qdma_c2h_tready[0])
        debug_qdma0_rx_axis_tlast_cnt <= debug_qdma0_rx_axis_tlast_cnt + 1;
end  

 (*mark_debug = "true"*) reg[63:0] debug_qdma1_rx_axis_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_qdma1_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_qdma_c2h_tvalid[1] & axis_qdma_c2h_tlast[1] & axis_qdma_c2h_tready[1])
        debug_qdma1_rx_axis_tlast_cnt <= debug_qdma1_rx_axis_tlast_cnt + 1;
end 

reg         axis_qdma_h2c_cmac_pre_tsop[1:0];
reg         axis_qdma_h2c_cmac_pre_tsending[1:0];
reg      [1:0]   axis_qdma_h2c_cmac_pre_tvlderr;
wire        axis_qdma_h2c_cmac_pre_tvalid[0:1];
wire        axis_qdma_h2c_cmac_pre_tready[0:1];
wire [511:0] axis_qdma_h2c_cmac_pre_tdata[0:1];
wire [63:0]  axis_qdma_h2c_cmac_pre_tkeep[0:1];
wire        axis_qdma_h2c_cmac_pre_tlast[0:1];  
wire [1:0]  cmac_reset; 

  
    axis_fifo_xpm #(
        .CLOCKING_MODE              ("independent_clock"),
        .FIFO_MEMORY_TYPE           ("auto"             ),
        .PACKET_FIFO                ("true"             ),
        .FIFO_DEPTH                 (512                ),
        .TDATA_WIDTH                (512                ),
        .TID_WIDTH                  (1                  ),
        .TUSER_WIDTH                (1                  ),
        .PROG_FULL_THRESH           (500                ),
        .PROG_EMPTY_THRESH          (10                 )
    )
    axis_data_fifo_0
    (
        .s_axis_tvalid              (axis_qdma_h2c_tvalid[0]),
        .s_axis_tready              (axis_qdma_h2c_tready[0]),
        .s_axis_tdata               (axis_qdma_h2c_tdata[511:0]),
        .s_axis_tkeep               (axis_qdma_h2c_tkeep[63:0]),
        .s_axis_tlast               (axis_qdma_h2c_tlast[0]),
        .s_axis_tid                 (1'b0 ),
        .s_axis_tuser               (1'b0 ),
        .m_axis_tvalid              (axis_qdma_h2c_cmac_pre_tvalid[0]),
        .m_axis_tready              (axis_qdma_h2c_cmac_pre_tready[0]),
        .m_axis_tdata               (axis_qdma_h2c_cmac_pre_tdata[0]),
        .m_axis_tkeep               (axis_qdma_h2c_cmac_pre_tkeep[0]),
        .m_axis_tlast               (axis_qdma_h2c_cmac_pre_tlast[0]),
        .m_axis_tid                 ( ),
        .m_axis_tuser               ( ),
        .prog_full_axis             ( ),
        .s_aresetn                  (qdma_rstn),
        .s_aclk                     (axis_aclk),
        .m_aclk                     (cmac0_clk)
    );

    axis_fifo_xpm #(
        .CLOCKING_MODE              ("independent_clock"),
        .FIFO_MEMORY_TYPE           ("auto"             ),
        .PACKET_FIFO                ("true"             ),
        .FIFO_DEPTH                 (512                ),
        .TDATA_WIDTH                (512                ),
        .TID_WIDTH                  (1                  ),
        .TUSER_WIDTH                (1                  ),
        .PROG_FULL_THRESH           (500                ),
        .PROG_EMPTY_THRESH          (10                 )
    )
    axis_data_fifo_1
    (
        .s_axis_tvalid              (axis_qdma_h2c_tvalid[1]),
        .s_axis_tready              (axis_qdma_h2c_tready[1]),
        .s_axis_tdata               (axis_qdma_h2c_tdata[1023:512]),
        .s_axis_tkeep               (axis_qdma_h2c_tkeep[127:64]),
        .s_axis_tlast               (axis_qdma_h2c_tlast[1]),
        .s_axis_tid                 (1'b0 ),
        .s_axis_tuser               (1'b0 ),
        .m_axis_tvalid              (axis_qdma_h2c_cmac_pre_tvalid[1]),
        .m_axis_tready              (axis_qdma_h2c_cmac_pre_tready[1]),
        .m_axis_tdata               (axis_qdma_h2c_cmac_pre_tdata[1]),
        .m_axis_tkeep               (axis_qdma_h2c_cmac_pre_tkeep[1]),
        .m_axis_tlast               (axis_qdma_h2c_cmac_pre_tlast[1]),
        .m_axis_tid                 ( ),
        .m_axis_tuser               ( ),
        .prog_full_axis             ( ),
        .s_aresetn                  (qdma_rstn),
        .s_aclk                     (axis_aclk),
        .m_aclk                     (cmac1_clk)
    );

generate
  for (genvar i=0 ; i<2 ; i=i+1 ) begin
    always @(posedge cmac_tx_clk[i] ) begin
      if(!cmac_rstn[i])
        axis_qdma_h2c_cmac_pre_tsop[i] <= 1'b1;
      else if(axis_qdma_h2c_cmac_pre_tvalid[i] & axis_qdma_h2c_cmac_pre_tready[i] & (!axis_qdma_h2c_cmac_pre_tlast[i]))
        axis_qdma_h2c_cmac_pre_tsop[i] <= 1'b0;
      else if(axis_qdma_h2c_cmac_pre_tvalid[i] & axis_qdma_h2c_cmac_pre_tready[i] & axis_qdma_h2c_cmac_pre_tlast[i])
        axis_qdma_h2c_cmac_pre_tsop[i] <= 1'b1;
    end

    always @(posedge cmac_tx_clk[i] ) begin
      if(!cmac_rstn[i])
            axis_qdma_h2c_cmac_pre_tsending[i] <= 1'b0;
        else if(axis_qdma_h2c_cmac_pre_tvalid[i] & axis_qdma_h2c_cmac_pre_tready[i] & axis_qdma_h2c_cmac_pre_tsop[i] & (~axis_qdma_h2c_cmac_pre_tlast[i]))
            axis_qdma_h2c_cmac_pre_tsending[i] <= 1'b1;
        else if(axis_qdma_h2c_cmac_pre_tsending[i] & axis_qdma_h2c_cmac_pre_tvalid[i] & axis_qdma_h2c_cmac_pre_tready[i] & axis_qdma_h2c_cmac_pre_tlast[i])
            axis_qdma_h2c_cmac_pre_tsending[i] <= 1'b0;
    end

    always @(posedge cmac_tx_clk[i] ) begin
        if(!cmac_rstn[i])
            axis_qdma_h2c_cmac_pre_tvlderr[i] <= 1'b0;
        else if(axis_qdma_h2c_cmac_pre_tsending[i] & (~axis_qdma_h2c_cmac_pre_tvalid[i]))
            axis_qdma_h2c_cmac_pre_tvlderr[i] <= 1'b1;
    end
  end
endgenerate

    cmac_subsystem #(
      .CMAC_ID     (0),
      .MIN_PKT_LEN (MIN_PKT_LEN),
      .MAX_PKT_LEN (MAX_PKT_LEN)
    ) cmac_subsystem_0_inst (
      .s_axil_awvalid               (axil_cmac_awvalid[1]),
      .s_axil_awaddr                (axil_cmac_awaddr[63:32]),
      .s_axil_awready               (axil_cmac_awready[1]),
      .s_axil_wvalid                (axil_cmac_wvalid[1]),
      .s_axil_wdata                 (axil_cmac_wdata[63:32]),
      .s_axil_wready                (axil_cmac_wready[1]),
      .s_axil_bvalid                (axil_cmac_bvalid[1]),
      .s_axil_bresp                 (axil_cmac_bresp[3:2]),
      .s_axil_bready                (axil_cmac_bready[1]),
      .s_axil_arvalid               (axil_cmac_arvalid[1]),
      .s_axil_araddr                (axil_cmac_araddr[63:32]),
      .s_axil_arready               (axil_cmac_arready[1]),
      .s_axil_rvalid                (axil_cmac_rvalid[1]),
      .s_axil_rdata                 (axil_cmac_rdata[63:32]),
      .s_axil_rresp                 (axil_cmac_rresp[3:2]),
      .s_axil_rready                (axil_cmac_rready[1]),		  

	  
      .s_axis_cmac_tx_tvalid        (mac_tx_axis_tvalid_1   ),
      .s_axis_cmac_tx_tdata         (mac_tx_axis_tdata_1    ),
      .s_axis_cmac_tx_tkeep         (mac_tx_axis_tkeep_1    ),
      .s_axis_cmac_tx_tlast         (mac_tx_axis_tlast_1    ),
      .s_axis_cmac_tx_tuser_err     (0),
      .s_axis_cmac_tx_tready        (mac_tx_axis_tready_1   ),

      .m_axis_cmac_rx_tvalid        (axis_cmac1_rx_tvalid),
      .m_axis_cmac_rx_tdata         (axis_cmac1_rx_tdata),
      .m_axis_cmac_rx_tkeep         (axis_cmac1_rx_tkeep),
      .m_axis_cmac_rx_tlast         (axis_cmac1_rx_tlast),
      .m_axis_cmac_rx_tuser_err     (axis_cmac1_rx_tuser_err),

      .gt_rxp                       (qsfp0_rxp),
      .gt_rxn                       (qsfp0_rxn),
      .gt_txp                       (qsfp0_txp),
      .gt_txn                       (qsfp0_txn),
      .gt_refclk_p                  (qsfp0_refclk_p),
      .gt_refclk_n                  (qsfp0_refclk_n),

      .cmac_clk                     (cmac1_clk),

      .mod_rstn                     (cmac_rstn[1]),
      .mod_rst_done                 (cmac_rst_done[1]),
	  .camc_link_status             (camc1_link_status),
	  .cmac_rst                     (cmac_reset[1]),
      .axil_aclk                    (axil_aclk)
    );


     cmac_subsystem #(
      .CMAC_ID     (1),
      .MIN_PKT_LEN (MIN_PKT_LEN),
      .MAX_PKT_LEN (MAX_PKT_LEN)
    ) cmac_subsystem_1_inst (
      .s_axil_awvalid               (axil_cmac_awvalid[0]),
      .s_axil_awaddr                (axil_cmac_awaddr[31:0]),
      .s_axil_awready               (axil_cmac_awready[0]),
      .s_axil_wvalid                (axil_cmac_wvalid[0]),
      .s_axil_wdata                 (axil_cmac_wdata[31:0]),
      .s_axil_wready                (axil_cmac_wready[0]),
      .s_axil_bvalid                (axil_cmac_bvalid[0]),
      .s_axil_bresp                 (axil_cmac_bresp[1:0]),
      .s_axil_bready                (axil_cmac_bready[0]),
      .s_axil_arvalid               (axil_cmac_arvalid[0]),
      .s_axil_araddr                (axil_cmac_araddr[31:0]),
      .s_axil_arready               (axil_cmac_arready[0]),
      .s_axil_rvalid                (axil_cmac_rvalid[0]),
      .s_axil_rdata                 (axil_cmac_rdata[31:0]),
      .s_axil_rresp                 (axil_cmac_rresp[1:0]),
      .s_axil_rready                (axil_cmac_rready[0]),  

      .s_axis_cmac_tx_tvalid        (mac_tx_axis_tvalid_0   ),
      .s_axis_cmac_tx_tdata         (mac_tx_axis_tdata_0    ),
      .s_axis_cmac_tx_tkeep         (mac_tx_axis_tkeep_0    ),
      .s_axis_cmac_tx_tlast         (mac_tx_axis_tlast_0    ),
      .s_axis_cmac_tx_tuser_err     (0),
      .s_axis_cmac_tx_tready        (mac_tx_axis_tready_0   ),	  

      .m_axis_cmac_rx_tvalid        (axis_cmac0_rx_tvalid),
      .m_axis_cmac_rx_tdata         (axis_cmac0_rx_tdata),
      .m_axis_cmac_rx_tkeep         (axis_cmac0_rx_tkeep),
      .m_axis_cmac_rx_tlast         (axis_cmac0_rx_tlast),
      .m_axis_cmac_rx_tuser_err     (axis_cmac0_rx_tuser_err),

      .gt_rxp                       (qsfp1_rxp),
      .gt_rxn                       (qsfp1_rxn),
      .gt_txp                       (qsfp1_txp),
      .gt_txn                       (qsfp1_txn),
      .gt_refclk_p                  (qsfp1_refclk_p),
      .gt_refclk_n                  (qsfp1_refclk_n),

      .cmac_clk                     (cmac0_clk),

      .mod_rstn                     (cmac_rstn[0]),
      .mod_rst_done                 (cmac_rst_done[0]),
	  .camc_link_status             (camc0_link_status),
	  .cmac_rst                     (cmac_reset[0]),
      .axil_aclk                    (axil_aclk)
    ); 	
  

	

function [6:0] keep2len;
  input [63:0] axis_keep;
  integer  sum;
  begin : myblock
      integer i;
      sum = 0 ;
      for( i=0;i<=63;i=i+1)
          if(axis_keep[i])
              sum = sum + 1;
      keep2len = sum;
  end
endfunction

 (*mark_debug = "true"*) reg[63:0] debug_mac0_tx_axis_tlast_cnt=0;
 (*mark_debug = "true"*) reg[63:0] debug_mac0_tx_axis_byte_cnt=0;
always @ (posedge cmac0_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_0 & mac_tx_axis_tlast_0 & mac_tx_axis_tready_0)
        debug_mac0_tx_axis_tlast_cnt <= debug_mac0_tx_axis_tlast_cnt + 1;
end

// 2026-12-04: 字节计数拆成两级流水以满足 322MHz 时序 (Vivado 2026.2)
// 第一拍: tkeep 计数打拍; 第二拍: 64 位累加。计数值晚 1 拍, 不影响统计结果
reg [6:0] mac0_tx_byte_len_d = 7'd0;
always @ (posedge cmac0_clk)
begin
    if (mac_tx_axis_tvalid_0 & mac_tx_axis_tready_0)
        mac0_tx_byte_len_d <= keep2len(mac_tx_axis_tkeep_0);
    else
        mac0_tx_byte_len_d <= 7'd0;
end

always @ (posedge cmac0_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_tx_axis_byte_cnt <= 64'd0;
    else
        debug_mac0_tx_axis_byte_cnt <= debug_mac0_tx_axis_byte_cnt + mac0_tx_byte_len_d;
end

 (*mark_debug = "true"*) reg[63:0] debug_mac1_tx_axis_tlast_cnt=0;
 (*mark_debug = "true"*) reg[63:0] debug_mac1_tx_axis_byte_cnt=0;
always @ (posedge cmac1_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_1 & mac_tx_axis_tlast_1 & mac_tx_axis_tready_1)
        debug_mac1_tx_axis_tlast_cnt <= debug_mac1_tx_axis_tlast_cnt + 1;
end

// 2026-12-04: 字节计数拆成两级流水以满足 322MHz 时序 (Vivado 2026.2)
// 第一拍: tkeep 计数打拍; 第二拍: 64 位累加。计数值晚 1 拍, 不影响统计结果
reg [6:0] mac1_tx_byte_len_d = 7'd0;
always @ (posedge cmac1_clk)
begin
    if (mac_tx_axis_tvalid_1 & mac_tx_axis_tready_1)
        mac1_tx_byte_len_d <= keep2len(mac_tx_axis_tkeep_1);
    else
        mac1_tx_byte_len_d <= 7'd0;
end

always @ (posedge cmac1_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_tx_axis_byte_cnt <= 64'd0;
    else
        debug_mac1_tx_axis_byte_cnt <= debug_mac1_tx_axis_byte_cnt + mac1_tx_byte_len_d;
end

 (*mark_debug = "true"*) reg[63:0] debug_mac0_rx_axis_tlast_cnt=0;
 (*mark_debug = "true"*) reg[63:0] debug_mac0_rx_axis_byte_cnt=0;
always @ (posedge cmac0_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_cmac0_rx_tvalid & axis_cmac0_rx_tlast)
        debug_mac0_rx_axis_tlast_cnt <= debug_mac0_rx_axis_tlast_cnt + 1;
end

// 2026-12-04: 字节计数拆成两级流水以满足 322MHz 时序 (Vivado 2026.2)
// 第一拍: tkeep 计数打拍; 第二拍: 64 位累加。计数值晚 1 拍, 不影响统计结果
reg [6:0] mac0_rx_byte_len_d = 7'd0;
always @ (posedge cmac0_clk)
begin
    if (axis_cmac0_rx_tvalid)
        mac0_rx_byte_len_d <= keep2len(axis_cmac0_rx_tkeep);
    else
        mac0_rx_byte_len_d <= 7'd0;
end

always @ (posedge cmac0_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_rx_axis_byte_cnt <= 64'd0;
    else
        debug_mac0_rx_axis_byte_cnt <= debug_mac0_rx_axis_byte_cnt + mac0_rx_byte_len_d;
end

 (*mark_debug = "true"*) reg[63:0] debug_mac1_rx_axis_tlast_cnt=0;
 (*mark_debug = "true"*) reg[63:0] debug_mac1_rx_axis_byte_cnt=0;
always @ (posedge cmac1_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_cmac1_rx_tvalid & axis_cmac1_rx_tlast)
        debug_mac1_rx_axis_tlast_cnt <= debug_mac1_rx_axis_tlast_cnt + 1;
end

// 2026-12-04: 字节计数拆成两级流水以满足 322MHz 时序 (Vivado 2026.2)
// 第一拍: tkeep 计数打拍; 第二拍: 64 位累加。计数值晚 1 拍, 不影响统计结果
reg [6:0] mac1_rx_byte_len_d = 7'd0;
always @ (posedge cmac1_clk)
begin
    if (axis_cmac1_rx_tvalid)
        mac1_rx_byte_len_d <= keep2len(axis_cmac1_rx_tkeep);
    else
        mac1_rx_byte_len_d <= 7'd0;
end

always @ (posedge cmac1_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_rx_axis_byte_cnt <= 64'd0;
    else
        debug_mac1_rx_axis_byte_cnt <= debug_mac1_rx_axis_byte_cnt + mac1_rx_byte_len_d;
end

	
(*mark_debug = "true"*) reg[63:0] debug_cmac0_adapter_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_cmac0_adapter_tlast_cnt <= 64'd0;
    else if (axis_adapter_c2h0_tlast & axis_adapter_c2h0_tvalid & axis_adapter_c2h0_tready)
        debug_cmac0_adapter_tlast_cnt <= debug_cmac0_adapter_tlast_cnt + 1;
end	

(*mark_debug = "true"*) reg[63:0] debug_cmac1_adapter_tlast_cnt=0;
always @ (posedge axis_aclk)
begin
    if (statis_cnt_clear_en)
        debug_cmac1_adapter_tlast_cnt <= 64'd0;
    else if (axis_adapter_c2h1_tlast & axis_adapter_c2h1_tvalid & axis_adapter_c2h1_tready)
        debug_cmac1_adapter_tlast_cnt <= debug_cmac1_adapter_tlast_cnt + 1;
end	

		
// CMAC RX 直接进 packet_rx_adapter（与上游 OpenNIC 相同）：s_axis 在 cmacN_clk 域，
// adapter 内部的独立时钟整包缓存跨到 axis_aclk。2026-12-06 前中间还有 cmac_rx_if → pkt_rcv → byte_conver（测试仪收包统计）。
packet_rx_adapter_top  packet_rx_adapter_top_inst(
    .m_axis_rx0_tvalid     (axis_adapter_c2h0_tvalid),
    .m_axis_rx0_tdata      (axis_adapter_c2h0_tdata),
    .m_axis_rx0_tkeep      (axis_adapter_c2h0_tkeep),
    .m_axis_rx0_tlast      (axis_adapter_c2h0_tlast),
    .m_axis_rx0_tuser_size (axis_adapter_c2h0_tuser_size),
    .m_axis_rx0_tuser_src  (axis_adapter_c2h0_tuser_src),
    .m_axis_rx0_tuser_dst  (axis_adapter_c2h0_tuser_dst),
    .m_axis_rx0_tready     (axis_adapter_c2h0_tready),
    .s_axis_rx0_tvalid     (axis_cmac0_rx_tvalid),
    .s_axis_rx0_tdata      (axis_cmac0_rx_tdata),
    .s_axis_rx0_tkeep      (axis_cmac0_rx_tkeep),
    .s_axis_rx0_tlast      (axis_cmac0_rx_tlast),
    .s_axis_rx0_tuser_err  (axis_cmac0_rx_tuser_err),
	
    .m_axis_rx1_tvalid     (axis_adapter_c2h1_tvalid),
    .m_axis_rx1_tdata      (axis_adapter_c2h1_tdata),
    .m_axis_rx1_tkeep      (axis_adapter_c2h1_tkeep),
    .m_axis_rx1_tlast      (axis_adapter_c2h1_tlast),
    .m_axis_rx1_tuser_size (axis_adapter_c2h1_tuser_size),
    .m_axis_rx1_tuser_src  (axis_adapter_c2h1_tuser_src),
    .m_axis_rx1_tuser_dst  (axis_adapter_c2h1_tuser_dst),
    .m_axis_rx1_tready     (axis_adapter_c2h1_tready),
    .s_axis_rx1_tvalid     (axis_cmac1_rx_tvalid),
    .s_axis_rx1_tdata      (axis_cmac1_rx_tdata),
    .s_axis_rx1_tkeep      (axis_cmac1_rx_tkeep),
    .s_axis_rx1_tlast      (axis_cmac1_rx_tlast),
    .s_axis_rx1_tuser_err  (axis_cmac1_rx_tuser_err),

	
    
    .dbg_rx_pkt_drop0     (dbg_rx_pkt_drop0),
    .dbg_rx_pkt_err0      (dbg_rx_pkt_err0),
    .dbg_rx_pkt_drop1     (dbg_rx_pkt_drop1),
    .dbg_rx_pkt_err1      (dbg_rx_pkt_err1),
    .dbg_clr              (statis_cnt_clear_en),

    .mod_rstn             (adap_rstn[0]),
    .mod_rst_done         (adap_rst_done[0]),
    .mod_rst_done1        (adap_rst_done[1]),

    .axil_aclk            (axil_aclk),
    .axis_aclk            (axis_aclk),
    .cmac0_clk            (cmac0_clk),
    .cmac1_clk            (cmac1_clk)
);

    
  // ---------------------------------------------------------------------------
  // H2C → CMAC TX：QDMA H2C 经上面的 axis_fifo_xpm（axis_aclk → cmacN_clk，整包 FIFO）直通 CMAC。
  // 2026-12-06 删除测试仪（pkt_gen、stream_mark、axis_select、RoCEv2 打时间戳）后这里只剩连线。
  // ---------------------------------------------------------------------------
  generate for (genvar i = 0; i < 2; i++) begin: h2c_to_cmac
    assign mac_tx_axis_tvalid[i]            = axis_qdma_h2c_cmac_pre_tvalid[i];
    assign mac_tx_axis_tdata[i]             = axis_qdma_h2c_cmac_pre_tdata[i];
    assign mac_tx_axis_tkeep[i]             = axis_qdma_h2c_cmac_pre_tkeep[i];
    assign mac_tx_axis_tlast[i]             = axis_qdma_h2c_cmac_pre_tlast[i];
    assign mac_tx_axis_tuser[i]             = 1'b0;
    assign axis_qdma_h2c_cmac_pre_tready[i] = mac_tx_axis_tready[i];
  end: h2c_to_cmac
  endgenerate

  // ---------------------------------------------------------------------------
  // BAR2 0x100000–0x1FFFFF（system_decoder 的 box0 槽位，原测试仪发包寄存器）：
  // PQC / 国密加速引擎 crypto_engine（src/crypto_engine/，寄存器表见其 AGENTS.md）。
  // 引擎跑在独立时钟 sys_clk_250（板载 200MHz → clk_wiz_0），和 QDMA / CMAC 时钟异步；
  // 引擎时钟不在时寄存器访问超时应答（读 0xE0E0DEAD），不会挂死 PCIe。
  // box0 这条 AXI-Lite 没有 wstrb（crossbar 侧固定全字节），主机对引擎只能整 32 位字写。
  // ---------------------------------------------------------------------------
  crypto_engine #(
    .RING_ENABLE (RING_ENABLE)
  ) crypto_engine_inst (
    .s_axil_awvalid (axil_box0_awvalid),
    .s_axil_awaddr  (axil_box0_awaddr),
    .s_axil_awready (axil_box0_awready),
    .s_axil_wvalid  (axil_box0_wvalid),
    .s_axil_wdata   (axil_box0_wdata),
    .s_axil_wstrb   (4'hF),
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

    .axil_aclk      (axil_aclk),
    .axil_aresetn   (powerup_rstn),

    .eng_clk        (sys_clk_250),
    .eng_clk_locked (sys_clk_locked),

    .irq            (eng_irq),

    // 环 doorbell（BAR2 0x200000 槽位，已在 sys_clk_250 域）
    .db_wr          (ring_db_wr),
    .db_ring        (ring_db_ring),
    .db_word        (ring_db_word),
    .db_data        (ring_db_data),
    .db_bad         (ring_db_bad),

    // 环 DMA（S4，2026-12-25）：crypto_engine 内部 ring_controller → ring_dma_adapter，
    // 对外是 QDMA descriptor bypass + 两路引擎 AXIS 数据流（eng_clk 域，本文件里同名 wire），
    // 经下面的 ring_dma_cdc 跨到 axis_aclk 接 qdma_subsystem。
    .h2c_byp_in_st_vld     (h2c_byp_in_st_vld),
    .h2c_byp_in_st_rdy     (h2c_byp_in_st_rdy),
    .h2c_byp_in_st_addr    (h2c_byp_in_st_addr),
    .h2c_byp_in_st_len     (h2c_byp_in_st_len),
    .h2c_byp_in_st_sop     (h2c_byp_in_st_sop),
    .h2c_byp_in_st_eop     (h2c_byp_in_st_eop),
    .h2c_byp_in_st_sdi     (h2c_byp_in_st_sdi),
    .h2c_byp_in_st_mrkr_req(h2c_byp_in_st_mrkr_req),
    .h2c_byp_in_st_port_id (h2c_byp_in_st_port_id),
    .h2c_byp_in_st_qid     (h2c_byp_in_st_qid),
    .h2c_byp_in_st_error   (h2c_byp_in_st_error),
    .h2c_byp_in_st_func    (h2c_byp_in_st_func),
    .h2c_byp_in_st_cidx    (h2c_byp_in_st_cidx),
    .h2c_byp_in_st_no_dma  (h2c_byp_in_st_no_dma),

    .m_axis_eng_h2c_tvalid    (m_axis_eng_h2c_tvalid),
    .m_axis_eng_h2c_tdata     (m_axis_eng_h2c_tdata),
    .m_axis_eng_h2c_tlast     (m_axis_eng_h2c_tlast),
    .m_axis_eng_h2c_tuser_size(m_axis_eng_h2c_tuser_size),
    .m_axis_eng_h2c_tuser_qid (m_axis_eng_h2c_tuser_qid),
    .m_axis_eng_h2c_tready    (m_axis_eng_h2c_tready),

    .c2h_byp_in_st_csh_vld     (c2h_byp_in_st_csh_vld),
    .c2h_byp_in_st_csh_rdy     (c2h_byp_in_st_csh_rdy),
    .c2h_byp_in_st_csh_addr    (c2h_byp_in_st_csh_addr),
    .c2h_byp_in_st_csh_port_id (c2h_byp_in_st_csh_port_id),
    .c2h_byp_in_st_csh_qid     (c2h_byp_in_st_csh_qid),
    .c2h_byp_in_st_csh_error   (c2h_byp_in_st_csh_error),
    .c2h_byp_in_st_csh_func    (c2h_byp_in_st_csh_func),
    .c2h_byp_in_st_csh_pfch_tag(c2h_byp_in_st_csh_pfch_tag),

    .s_axis_eng_c2h_tvalid    (s_axis_eng_c2h_tvalid),
    .s_axis_eng_c2h_tready    (s_axis_eng_c2h_tready),
    .s_axis_eng_c2h_tdata     (s_axis_eng_c2h_tdata),
    .s_axis_eng_c2h_tlast     (s_axis_eng_c2h_tlast),
    .s_axis_eng_c2h_tuser_size(s_axis_eng_c2h_tuser_size),
    .s_axis_eng_c2h_tuser_qid (s_axis_eng_c2h_tuser_qid)
  );

  // ---------------------------------------------------------------------------
  // 环 DMA 跨时钟：eng_clk（sys_clk_250）⇄ axis_aclk（QDMA 250MHz，异步）
  // 见 crypto_engine/ring_dma_cdc.sv。复位用 powerup_rstn（内部两域各自两级同步释放）。
  // ---------------------------------------------------------------------------
  ring_dma_cdc ring_dma_cdc_inst (
    .eng_clk                       (sys_clk_250),
    .axis_clk                      (axis_aclk),
    .rst_n                         (powerup_rstn),

    .e_h2c_byp_in_st_vld           (h2c_byp_in_st_vld),
    .e_h2c_byp_in_st_rdy           (h2c_byp_in_st_rdy),
    .e_h2c_byp_in_st_addr          (h2c_byp_in_st_addr),
    .e_h2c_byp_in_st_len           (h2c_byp_in_st_len),
    .e_h2c_byp_in_st_sop           (h2c_byp_in_st_sop),
    .e_h2c_byp_in_st_eop           (h2c_byp_in_st_eop),
    .e_h2c_byp_in_st_sdi           (h2c_byp_in_st_sdi),
    .e_h2c_byp_in_st_mrkr_req      (h2c_byp_in_st_mrkr_req),
    .e_h2c_byp_in_st_port_id       (h2c_byp_in_st_port_id),
    .e_h2c_byp_in_st_qid           (h2c_byp_in_st_qid),
    .e_h2c_byp_in_st_error         (h2c_byp_in_st_error),
    .e_h2c_byp_in_st_func          (h2c_byp_in_st_func),
    .e_h2c_byp_in_st_cidx          (h2c_byp_in_st_cidx),
    .e_h2c_byp_in_st_no_dma        (h2c_byp_in_st_no_dma),

    .e_m_axis_eng_h2c_tready       (m_axis_eng_h2c_tready),
    .e_m_axis_eng_h2c_tvalid       (m_axis_eng_h2c_tvalid),
    .e_m_axis_eng_h2c_tdata        (m_axis_eng_h2c_tdata),
    .e_m_axis_eng_h2c_tlast        (m_axis_eng_h2c_tlast),
    .e_m_axis_eng_h2c_tuser_size   (m_axis_eng_h2c_tuser_size),
    .e_m_axis_eng_h2c_tuser_qid    (m_axis_eng_h2c_tuser_qid),

    .e_c2h_byp_in_st_csh_vld       (c2h_byp_in_st_csh_vld),
    .e_c2h_byp_in_st_csh_rdy       (c2h_byp_in_st_csh_rdy),
    .e_c2h_byp_in_st_csh_addr      (c2h_byp_in_st_csh_addr),
    .e_c2h_byp_in_st_csh_port_id   (c2h_byp_in_st_csh_port_id),
    .e_c2h_byp_in_st_csh_qid       (c2h_byp_in_st_csh_qid),
    .e_c2h_byp_in_st_csh_error     (c2h_byp_in_st_csh_error),
    .e_c2h_byp_in_st_csh_func      (c2h_byp_in_st_csh_func),
    .e_c2h_byp_in_st_csh_pfch_tag  (c2h_byp_in_st_csh_pfch_tag),

    .e_s_axis_eng_c2h_tvalid       (s_axis_eng_c2h_tvalid),
    .e_s_axis_eng_c2h_tready       (s_axis_eng_c2h_tready),
    .e_s_axis_eng_c2h_tdata        (s_axis_eng_c2h_tdata),
    .e_s_axis_eng_c2h_tlast        (s_axis_eng_c2h_tlast),
    .e_s_axis_eng_c2h_tuser_size   (s_axis_eng_c2h_tuser_size),
    .e_s_axis_eng_c2h_tuser_qid    (s_axis_eng_c2h_tuser_qid),

    .q_h2c_byp_in_st_vld           (qdma_h2c_byp_in_st_vld),
    .q_h2c_byp_in_st_rdy           (qdma_h2c_byp_in_st_rdy),
    .q_h2c_byp_in_st_addr          (qdma_h2c_byp_in_st_addr),
    .q_h2c_byp_in_st_len           (qdma_h2c_byp_in_st_len),
    .q_h2c_byp_in_st_sop           (qdma_h2c_byp_in_st_sop),
    .q_h2c_byp_in_st_eop           (qdma_h2c_byp_in_st_eop),
    .q_h2c_byp_in_st_sdi           (qdma_h2c_byp_in_st_sdi),
    .q_h2c_byp_in_st_mrkr_req      (qdma_h2c_byp_in_st_mrkr_req),
    .q_h2c_byp_in_st_port_id       (qdma_h2c_byp_in_st_port_id),
    .q_h2c_byp_in_st_qid           (qdma_h2c_byp_in_st_qid),
    .q_h2c_byp_in_st_error         (qdma_h2c_byp_in_st_error),
    .q_h2c_byp_in_st_func          (qdma_h2c_byp_in_st_func),
    .q_h2c_byp_in_st_cidx          (qdma_h2c_byp_in_st_cidx),
    .q_h2c_byp_in_st_no_dma        (qdma_h2c_byp_in_st_no_dma),

    .q_m_axis_eng_h2c_tready       (qdma_m_axis_eng_h2c_tready),
    .q_m_axis_eng_h2c_tvalid       (qdma_m_axis_eng_h2c_tvalid),
    .q_m_axis_eng_h2c_tdata        (qdma_m_axis_eng_h2c_tdata),
    .q_m_axis_eng_h2c_tlast        (qdma_m_axis_eng_h2c_tlast),
    .q_m_axis_eng_h2c_tuser_size   (qdma_m_axis_eng_h2c_tuser_size),
    .q_m_axis_eng_h2c_tuser_qid    (qdma_m_axis_eng_h2c_tuser_qid),

    .q_c2h_byp_in_st_csh_vld       (qdma_c2h_byp_in_st_csh_vld),
    .q_c2h_byp_in_st_csh_rdy       (qdma_c2h_byp_in_st_csh_rdy),
    .q_c2h_byp_in_st_csh_addr      (qdma_c2h_byp_in_st_csh_addr),
    .q_c2h_byp_in_st_csh_port_id   (qdma_c2h_byp_in_st_csh_port_id),
    .q_c2h_byp_in_st_csh_qid       (qdma_c2h_byp_in_st_csh_qid),
    .q_c2h_byp_in_st_csh_error     (qdma_c2h_byp_in_st_csh_error),
    .q_c2h_byp_in_st_csh_func      (qdma_c2h_byp_in_st_csh_func),
    .q_c2h_byp_in_st_csh_pfch_tag  (qdma_c2h_byp_in_st_csh_pfch_tag),

    .q_s_axis_eng_c2h_tvalid       (qdma_s_axis_eng_c2h_tvalid),
    .q_s_axis_eng_c2h_tready       (qdma_s_axis_eng_c2h_tready),
    .q_s_axis_eng_c2h_tdata        (qdma_s_axis_eng_c2h_tdata),
    .q_s_axis_eng_c2h_tlast        (qdma_s_axis_eng_c2h_tlast),
    .q_s_axis_eng_c2h_tuser_size   (qdma_s_axis_eng_c2h_tuser_size),
    .q_s_axis_eng_c2h_tuser_qid    (qdma_s_axis_eng_c2h_tuser_qid)
  );

  // ---------------------------------------------------------------------------
  // 加速引擎完成中断 → QDMA user 中断（S1-12，PF0 MSI-X 向量 8）
  //
  // 信号链：
  //   crypto_engine.irq（eng_clk = sys_clk_250 域电平：engine_core 的 ctrl_ie & st_done，
  //     主机写 STATUS bit1、下一次 start 或软复位才会清掉）
  //   → 本段 CDC（sys_clk_250 ⇄ axis_aclk，xdc 里两个时钟组异步）+ 四相握手
  //   → qdma_subsystem → QDMA IP 的 usr_irq_in_vld / usr_irq_in_vec=8 / usr_irq_in_fnc=0
  //
  // QDMA 协议（PG302 “User Interrupts” / “MSIX Interrupt Options”）：
  //   usr_irq_in_* 在 axi_aclk（= axis_aclk，250MHz）域；vld 必须保持到 usr_irq_out_ack
  //   （中断已发出）或 usr_irq_out_fail（未发出即中止，例如 MSI-X 没使能）；收到应答后
  //   才能发下一次。这里 ack 和 fail 处理相同：撤销 vld、结束本次握手；fail 的那次事件
  //   直接丢掉（不重发，避免 MSI-X 被屏蔽时反复重试）。
  //   向量号：PF0 MSI-X 表 10 个向量 = 队列 0..7 + user 8 + error 9，但 QDMA 送中断时只认
  //   低 3 位（每 function 8 个向量，见下面 ENG_USR_IRQ_VEC 的说明），所以引擎用队列向量 7，
  //   和 PF0 第 8 条队列共用；usr_irq_in_vec 就是 MSI-X 表下标，fnc = PF0（0）。
  //
  // 源端按 irq 上升沿触发一次（不是电平）：握手期间再来上升沿记入 pending，握手结束补发；
  // 主机没清 STATUS 时 irq 一直为 1 也不会反复触发中断。
  // 目的端等 ack/fail 时带超时（ENG_USR_IRQ_TMO 拍）：QDMA 万一不应答也只丢这一次事件，
  // 不会让握手永久卡死、把后面所有完成中断都堵掉（轮询路径仍然正常，只是中断不可用）。
  // CDC 的两级同步器输出只驱动本段小状态机（不复制、不大扇出，见 timing_closure.md 第 6 条）。
  // ---------------------------------------------------------------------------
  localparam [1:0] ENG_IRQ_ST_IDLE = 2'd0;
  localparam [1:0] ENG_IRQ_ST_REQ  = 2'd1;
  localparam [1:0] ENG_IRQ_ST_WAIT = 2'd2;
  localparam [1:0] USR_IRQ_ST_IDLE = 2'd0;
  localparam [1:0] USR_IRQ_ST_VLD  = 2'd1;
  localparam [1:0] USR_IRQ_ST_WAIT = 2'd2;
  // 向量号必须在 0..7：QDMA 每个 function 只支持 8 个中断向量（PG302 “Maximum eight vectors
  // are allowed per function”），**向量号按 8 取模**后才去查 MSI-X 表——即使 MSI-X 表本身
  // 配了 10 项（本工程 PF0_MSIX_VECTORS=10）也一样。2026-12-23 上板实测证实：把一条 C2H 队列的
  // 完成中断向量改成 8，中断落到了 MSI-X 表项 0（队列向量 0）上，表项 8 一次都没收到；
  // 改成 7 则正确落在表项 7。所以原来的 ENG_USR_IRQ_VEC = 8 永远到不了驱动申请的 user 向量。
  // 现在改用队列向量 7，和 PF0 的第 8 条队列**共用**这条 MSI-X 线（驱动侧用 IRQF_SHARED，
  // 见 engine_irq.c）：引擎完成中断本来就只是“可能好了”的通知，共享带来的多余唤醒无害；
  // 相比把队列减到 7 条（实测 HTTPS PQC 掉 60%）这是代价最小的做法。
  localparam [10:0] ENG_USR_IRQ_VEC = 11'd7;   // PF0 队列向量 7（与队列 7 共用）
  localparam  [7:0] ENG_USR_IRQ_FNC = 8'd0;    // PF0

  // ---- 复位：源端 powerup_rstn & clk_wiz 锁定、目的端 powerup_rstn，各自同步到本域（两级），
  //      本段状态机 / 同步器用同步复位（不用异步复位，避免 powerup_rstn 同时被当同步 / 异步复位）
  reg [1:0] eng_irq_rst_sync;
  always @(posedge sys_clk_250) begin
    if (!powerup_rstn || !sys_clk_locked) eng_irq_rst_sync <= 2'b00;
    else                                  eng_irq_rst_sync <= {eng_irq_rst_sync[0], 1'b1};
  end
  wire eng_irq_rstn = eng_irq_rst_sync[1];

  reg [1:0] usr_irq_rst_sync;
  always @(posedge axis_aclk) begin
    if (!powerup_rstn) usr_irq_rst_sync <= 2'b00;
    else               usr_irq_rst_sync <= {usr_irq_rst_sync[0], 1'b1};
  end
  wire usr_irq_rstn = usr_irq_rst_sync[1];

  // ---- 跨域电平：eng_irq_req（sys_clk_250 → axis_aclk），usr_irq_done（axis_aclk → sys_clk_250）
  reg        eng_irq_d;
  reg        eng_irq_pending;
  reg        eng_irq_req;
  reg  [1:0] eng_irq_st;
  reg        usr_irq_in_vld_r;
  reg        usr_irq_done;
  reg  [1:0] usr_irq_st;
  // 等 ack/fail 的超时计数（axis_aclk 250MHz，1024 拍约 4.1 µs；QDMA 正常几十拍内应答）
  localparam integer ENG_USR_IRQ_TMO = 1024;
  reg [10:0] usr_irq_tmo;

  (* ASYNC_REG = "TRUE" *) reg [1:0] eng_irq_req_sync;
  always @(posedge axis_aclk) begin
    if (!usr_irq_rstn) eng_irq_req_sync <= 2'b00;
    else               eng_irq_req_sync <= {eng_irq_req_sync[0], eng_irq_req};
  end

  (* ASYNC_REG = "TRUE" *) reg [1:0] usr_irq_done_sync;
  always @(posedge sys_clk_250) begin
    if (!eng_irq_rstn) usr_irq_done_sync <= 2'b00;
    else               usr_irq_done_sync <= {usr_irq_done_sync[0], usr_irq_done};
  end

  // ---- 源端（engine_core irq 的时钟域）：irq 上升沿 → req，收到 done 后撤 req
  wire eng_irq_rise = eng_irq & ~eng_irq_d;
  always @(posedge sys_clk_250) begin
    if (!eng_irq_rstn) begin
      eng_irq_st      <= ENG_IRQ_ST_IDLE;
      eng_irq_d       <= 1'b0;
      eng_irq_pending <= 1'b0;
      eng_irq_req     <= 1'b0;
    end else begin
      eng_irq_d <= eng_irq;
      case (eng_irq_st)
        ENG_IRQ_ST_IDLE: begin
          if (eng_irq_rise || eng_irq_pending) begin
            eng_irq_req     <= 1'b1;
            eng_irq_pending <= 1'b0;
            eng_irq_st      <= ENG_IRQ_ST_REQ;
          end
        end
        ENG_IRQ_ST_REQ: begin
          if (eng_irq_rise)
            eng_irq_pending <= 1'b1;
          if (usr_irq_done_sync[1]) begin
            eng_irq_req <= 1'b0;
            eng_irq_st  <= ENG_IRQ_ST_WAIT;
          end
        end
        ENG_IRQ_ST_WAIT: begin
          if (eng_irq_rise)
            eng_irq_pending <= 1'b1;
          if (!usr_irq_done_sync[1])
            eng_irq_st <= ENG_IRQ_ST_IDLE;
        end
        default: begin
          eng_irq_req     <= 1'b0;
          eng_irq_pending <= 1'b0;
          eng_irq_st      <= ENG_IRQ_ST_IDLE;
        end
      endcase
    end
  end

  // ---- 目的端（QDMA axi_aclk 域）：拉 vld 等 ack/fail，撤 vld 后回 done
  always @(posedge axis_aclk) begin
    if (!usr_irq_rstn) begin
      usr_irq_st       <= USR_IRQ_ST_IDLE;
      usr_irq_in_vld_r <= 1'b0;
      usr_irq_done     <= 1'b0;
      usr_irq_tmo      <= 11'd0;
    end else begin
      case (usr_irq_st)
        USR_IRQ_ST_IDLE: begin
          if (eng_irq_req_sync[1]) begin
            usr_irq_in_vld_r <= 1'b1;
            usr_irq_tmo      <= 11'd0;
            usr_irq_st       <= USR_IRQ_ST_VLD;
          end
        end
        USR_IRQ_ST_VLD: begin
          // 正常：等 ack/fail；异常：QDMA 不应答时超时放弃，丢这一次事件但不卡死后面的
          if (usr_irq_out_ack || usr_irq_out_fail ||
              (usr_irq_tmo == ENG_USR_IRQ_TMO[10:0])) begin
            usr_irq_in_vld_r <= 1'b0;
            usr_irq_done     <= 1'b1;
            usr_irq_st       <= USR_IRQ_ST_WAIT;
          end else begin
            usr_irq_tmo <= usr_irq_tmo + 11'd1;
          end
        end
        USR_IRQ_ST_WAIT: begin
          // 源端撤 req、QDMA 应答也回落，才允许下一次中断
          if (!eng_irq_req_sync[1] && !usr_irq_out_ack && !usr_irq_out_fail) begin
            usr_irq_done <= 1'b0;
            usr_irq_st   <= USR_IRQ_ST_IDLE;
          end
        end
        default: begin
          usr_irq_in_vld_r <= 1'b0;
          usr_irq_done     <= 1'b0;
          usr_irq_tmo      <= 11'd0;
          usr_irq_st       <= USR_IRQ_ST_IDLE;
        end
      endcase
    end
  end

  assign usr_irq_in_vld = usr_irq_in_vld_r;
  assign usr_irq_in_vec = ENG_USR_IRQ_VEC;
  assign usr_irq_in_fnc = ENG_USR_IRQ_FNC;

  // BAR2 0x200000–0x2FFFFF（system_decoder 的 rx_pkt0~3 槽位，各 256 KB，原测试仪收包统计寄存器）：
  // 空闲，同样用占位从设备应答，读返回 {16'hD000 + 槽位号, 偏移[15:0]}。
  // 槽位 0（0x200000–0x23FFFF，256KB = 64 页）：环 doorbell（ring_interface.h 规定
  // 主机写 0x200000 + 环号×0x1000 的第 0 个字 = 已提交描述符总数）。
  // 这一页只写不读：读返回 0，写跨时钟（xpm_cdc_handshake）送进 eng_clk 域给 ring_controller。
  generate if (RING_ENABLE) begin: g_doorbell
  ring_doorbell #(
    .AW (18)
  ) ring_doorbell_inst (
    .axil_clk       (axil_aclk),
    .axil_rst       (~powerup_rstn),

    .s_axil_awaddr  (axil_rx_pkt_awaddr[17:0]),
    .s_axil_awvalid (axil_rx_pkt_awvalid[0]),
    .s_axil_awready (axil_rx_pkt_awready[0]),
    .s_axil_wdata   (axil_rx_pkt_wdata[`getvec(32, 0)]),
    .s_axil_wstrb   (4'hF),
    .s_axil_wvalid  (axil_rx_pkt_wvalid[0]),
    .s_axil_wready  (axil_rx_pkt_wready[0]),
    .s_axil_bvalid  (axil_rx_pkt_bvalid[0]),
    .s_axil_bresp   (axil_rx_pkt_bresp[`getvec(2, 0)]),
    .s_axil_bready  (axil_rx_pkt_bready[0]),

    .s_axil_araddr  (axil_rx_pkt_araddr[17:0]),
    .s_axil_arvalid (axil_rx_pkt_arvalid[0]),
    .s_axil_arready (axil_rx_pkt_arready[0]),
    .s_axil_rdata   (axil_rx_pkt_rdata[`getvec(32, 0)]),
    .s_axil_rresp   (axil_rx_pkt_rresp[`getvec(2, 0)]),
    .s_axil_rvalid  (axil_rx_pkt_rvalid[0]),
    .s_axil_rready  (axil_rx_pkt_rready[0]),

    .eng_clk        (sys_clk_250),
    .db_wr          (ring_db_wr),
    .db_ring        (ring_db_ring),
    .db_word        (ring_db_word),
    .db_data        (ring_db_data),
    .db_bad         (ring_db_bad)
  );
  end else begin: g_doorbell
    // 不编环时槽位 0 退回占位从设备（读 0xD000xxxx），doorbell 信号全 0
    axi_lite_slave #(
      .REG_ADDR_W (16),
      .REG_PREFIX (16'hD000)
    ) rsvd_reg_stub_inst (
      .s_axil_awvalid (axil_rx_pkt_awvalid[0]),
      .s_axil_awaddr  (axil_rx_pkt_awaddr[`getvec(32, 0)]),
      .s_axil_awready (axil_rx_pkt_awready[0]),
      .s_axil_wvalid  (axil_rx_pkt_wvalid[0]),
      .s_axil_wdata   (axil_rx_pkt_wdata[`getvec(32, 0)]),
      .s_axil_wready  (axil_rx_pkt_wready[0]),
      .s_axil_bvalid  (axil_rx_pkt_bvalid[0]),
      .s_axil_bresp   (axil_rx_pkt_bresp[`getvec(2, 0)]),
      .s_axil_bready  (axil_rx_pkt_bready[0]),
      .s_axil_arvalid (axil_rx_pkt_arvalid[0]),
      .s_axil_araddr  (axil_rx_pkt_araddr[`getvec(32, 0)]),
      .s_axil_arready (axil_rx_pkt_arready[0]),
      .s_axil_rvalid  (axil_rx_pkt_rvalid[0]),
      .s_axil_rdata   (axil_rx_pkt_rdata[`getvec(32, 0)]),
      .s_axil_rresp   (axil_rx_pkt_rresp[`getvec(2, 0)]),
      .s_axil_rready  (axil_rx_pkt_rready[0]),
      .aclk           (axil_aclk),
      .aresetn        (powerup_rstn)
    );
    assign ring_db_wr   = 1'b0;
    assign ring_db_ring = 6'd0;
    assign ring_db_word = 10'd0;
    assign ring_db_data = 32'd0;
    assign ring_db_bad  = 1'b0;
  end
  endgenerate

  // 槽位 1~3（0x240000–0x2FFFFF）：仍然空闲，占位从设备应答，读返回 {16'hD000 + 槽位号, 偏移[15:0]}
  generate for (genvar i = 1; i < 4; i++) begin: rsvd_slot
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
  system_config #(
    .BUILD_TIMESTAMP (BUILD_TIMESTAMP),
    .BUILD_PF0_PORT_NUMBER(16'd1),
    .BUILD_PF1_PORT_NUMBER(16'd1),
    .BUILD_PF2_PORT_NUMBER(16'd0),
    .BUILD_PF3_PORT_NUMBER(16'd0),
    .BUILD_PORT_SPEED(16'd32),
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
    


    .shell_rstn          (shell_rstn),
    .shell_rst_done      (shell_rst_done),
    .user_rstn           (user_rstn),
    .user_rst_done       (user_rst_done),
	
    .statis_cnt_clear_en (statis_cnt_clear_en),
    .debug_h2c_tready_sum_cnt (debug_h2c_tready_sum_cnt),  
    .debug_c2h_tready_sum_cnt (debug_c2h_tready_sum_cnt),
    .debug_h2c_tready_cnt     (debug_h2c_tready_cnt),
    .debug_c2h_tready_cnt     (debug_c2h_tready_cnt),
    .debug_c2h_drop_sum_cnt   (debug_c2h_drop_sum_cnt),
	.cpl_fifo_wr_en_cnt       (cpl_fifo_wr_en_cnt),
	.cpl_fifo_rd_en_cnt       (cpl_fifo_rd_en_cnt),

    .dbg_fn0_in_axis_pkt      (dbg_fn0_in_axis_pkt),
    .dbg_fn0_buf_out_pkt      (dbg_fn0_buf_out_pkt),
    .dbg_fn0_qid_wr_cnt       (dbg_fn0_qid_wr_cnt),
    .dbg_fn0_qid_rd_cnt       (dbg_fn0_qid_rd_cnt),
    .dbg_fn0_qid_empty_stall  (dbg_fn0_qid_empty_stall),
    .dbg_fn0_buf_empty_qid    (dbg_fn0_buf_empty_qid),
    .dbg_fn0_qid_fifo_ovf     (dbg_fn0_qid_fifo_ovf),
    .dbg_fn1_in_axis_pkt      (dbg_fn1_in_axis_pkt),
    .dbg_fn1_buf_out_pkt      (dbg_fn1_buf_out_pkt),
    .dbg_fn1_qid_wr_cnt       (dbg_fn1_qid_wr_cnt),
    .dbg_fn1_qid_rd_cnt       (dbg_fn1_qid_rd_cnt),
    .dbg_fn1_qid_empty_stall  (dbg_fn1_qid_empty_stall),
    .dbg_fn1_buf_empty_qid    (dbg_fn1_buf_empty_qid),
    .dbg_fn1_qid_fifo_ovf     (dbg_fn1_qid_fifo_ovf),
    .dbg_c2h_arb_state        (dbg_c2h_arb_state),
    .dbg_c2h_full_stall       (dbg_c2h_full_stall),
    .dbg_c2h_grant_cnt0       (dbg_c2h_grant_cnt0),
    .dbg_c2h_grant_cnt1       (dbg_c2h_grant_cnt1),
    .dbg_rx_pkt_drop0         (dbg_rx_pkt_drop0),
    .dbg_rx_pkt_err0          (dbg_rx_pkt_err0),
    .dbg_rx_pkt_drop1         (dbg_rx_pkt_drop1),
    .dbg_rx_pkt_err1          (dbg_rx_pkt_err1),
	.debug_qdma0_tx_axis_tlast_cnt(debug_qdma0_tx_axis_tlast_cnt),
	.debug_qdma1_tx_axis_tlast_cnt(debug_qdma1_tx_axis_tlast_cnt),
	.debug_qdma2_tx_axis_tlast_cnt(64'd0),
	.debug_qdma3_tx_axis_tlast_cnt(64'd0),
    .debug_qdma0_rx_axis_tlast_cnt(debug_qdma0_rx_axis_tlast_cnt),
	.debug_qdma1_rx_axis_tlast_cnt(debug_qdma1_rx_axis_tlast_cnt),
	.debug_qdma2_rx_axis_tlast_cnt(64'd0),
	.debug_qdma3_rx_axis_tlast_cnt(64'd0),
    .debug_mac0_tx_axis_tlast_cnt(debug_mac0_tx_axis_tlast_cnt),
    .debug_mac1_tx_axis_tlast_cnt(debug_mac1_tx_axis_tlast_cnt),
    .debug_mac2_tx_axis_tlast_cnt(debug_mac0_tx_axis_byte_cnt),
    .debug_mac3_tx_axis_tlast_cnt(debug_mac1_tx_axis_byte_cnt),
    .debug_mac0_rx_axis_tlast_cnt(debug_mac0_rx_axis_tlast_cnt),
    .debug_mac1_rx_axis_tlast_cnt(debug_mac1_rx_axis_tlast_cnt),
    .debug_mac2_rx_axis_tlast_cnt(debug_mac0_rx_axis_byte_cnt),
    .debug_mac3_rx_axis_tlast_cnt(debug_mac1_rx_axis_byte_cnt),
    .debug_cmac0_adapter_tlast_cnt(debug_cmac0_adapter_tlast_cnt),  
    .debug_cmac1_adapter_tlast_cnt(debug_cmac1_adapter_tlast_cnt),
    .debug_cmac2_adapter_tlast_cnt(64'b0),
    .debug_cmac3_adapter_tlast_cnt(64'd0),	
    .debug_qdma0_tx_axis_byte_cnt(debug_qdma0_tx_axis_byte_cnt),
    .debug_qdma1_tx_axis_byte_cnt(debug_qdma1_tx_axis_byte_cnt),
    .debug_qdma2_tx_axis_byte_cnt(64'd0),
    .debug_qdma3_tx_axis_byte_cnt(64'd0),
    .debug_qdma0_rx_axis_byte_cnt(debug_qdma0_rx_axis_byte_cnt),
    .debug_qdma1_rx_axis_byte_cnt(debug_qdma1_rx_axis_byte_cnt),
    .debug_qdma2_rx_axis_byte_cnt(64'd0),
    .debug_qdma3_rx_axis_byte_cnt(64'd0),
    .debug_pkt0_rx_cnt(64'd0),   // 原 pkt_rcv 过滤后收包数，测试仪删除后固定 0
    .debug_pkt1_rx_cnt(64'd0),
    .debug_pkt2_rx_cnt(64'd0),
    .debug_pkt3_rx_cnt(64'd0),
    .debug_err_status({30'b0,axis_qdma_h2c_cmac_pre_tvlderr}),
    .link_up0(link_up0),
	.link_up1(link_up1),
	.link_up2(0),
	.link_up3(0),
    .stat_rx_local_fault_0(0),                        
    .stat_rx_local_fault_1(0),                        
    .stat_rx_local_fault_2(0),                        
    .stat_rx_local_fault_3(0),                        
    .stat_rx_block_lock_0(0),                          
    .stat_rx_block_lock_1(0),                          
    .stat_rx_block_lock_2(0),                          
    .stat_rx_block_lock_3(0),                          
    .stat_rx_remote_fault_0(0),                      
    .stat_rx_remote_fault_1(0),                      
    .stat_rx_remote_fault_2(0),                      
    .stat_rx_remote_fault_3(0),                      
	
	.debug_rx_packet_bad_fcs_0(0),
	.debug_rx_packet_bad_fcs_1(0),	
	.debug_rx_packet_bad_fcs_2(0),
	.debug_rx_packet_bad_fcs_3(0),	
	
	.debug_tx_frame_error_0(0),
	.debug_tx_frame_error_1(0),	
	.debug_tx_frame_error_2(0),	
	.debug_tx_frame_error_3(0),
	
	.gtime_value         (),    // 原测试仪时间戳校时 / RoCEv2 打戳使能，测试仪删除后悬空
	.gtime_set           (),
	.rocev2_stamp_en     (),
	
    .aclk                (axil_aclk),
    .aresetn             (powerup_rstn)
  );  

    
    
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
        
        .s_axil_bram_awvalid     ( axil_adap_awvalid[0]      ),              
        .s_axil_bram_awaddr      ( axil_adap_awaddr[31:0]    ),  
        .s_axil_bram_awready     ( axil_adap_awready[0]      ),              
        .s_axil_bram_wvalid      ( axil_adap_wvalid[0]       ),              
        .s_axil_bram_wdata       ( axil_adap_wdata[31:0]     ),              
        .s_axil_bram_wready      ( axil_adap_wready[0]       ),              
        .s_axil_bram_bvalid      ( axil_adap_bvalid[0]       ),              
        .s_axil_bram_bresp       ( axil_adap_bresp[1:0]      ),              
        .s_axil_bram_bready      ( axil_adap_bready[0]       ),              
        .s_axil_bram_arvalid     ( axil_adap_arvalid[0]      ),              
        .s_axil_bram_araddr      ( axil_adap_araddr[31:0]    ),   
        .s_axil_bram_arready     ( axil_adap_arready[0]      ),              
        .s_axil_bram_rvalid      ( axil_adap_rvalid[0]       ),              
        .s_axil_bram_rdata       ( axil_adap_rdata[31:0]     ),              
        .s_axil_bram_rresp       ( axil_adap_rresp[1:0]      ),              
        .s_axil_bram_rready      ( axil_adap_rready[0]       ),        
                      
        .flash_addr              ( flash_addr                ),
        .flash_oe_n              ( flash_oe_n                ),
        .flash_we_n              ( flash_we_n                ),
        .flash_data              ( flash_data                )
);

    assign fan_ctl = 1'b0;

    
	

 // sfp_led sfp_led_inst
// (
  // .clk(cmac0_rx_clk),
  // .reset(cmac0_rx_reset),
  // .mac_rx_vld(mac_rx_vld),
  // .sfp_led(sfp_led)
// );

	
endmodule: yuansec_shell
`resetall
