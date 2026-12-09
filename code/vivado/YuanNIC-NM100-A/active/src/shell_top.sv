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
  parameter int  TUSER_W         = 1  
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
    // S2 DMA 核实现前暂时 tie-off：H2C 包直接丢弃，C2H 无数据送入
    .m_axis_eng_h2c_tvalid                (),
    .m_axis_eng_h2c_tdata                 (),
    .m_axis_eng_h2c_tlast                 (),
    .m_axis_eng_h2c_tuser_size            (),
    .m_axis_eng_h2c_tuser_qid             (),
    .m_axis_eng_h2c_tready                (1'b0),

    .s_axis_eng_c2h_tvalid                (1'b0),
    .s_axis_eng_c2h_tdata                 (512'b0),
    .s_axis_eng_c2h_tlast                 (1'b0),
    .s_axis_eng_c2h_tuser_size            (16'b0),
    .s_axis_eng_c2h_tuser_qid             (11'b0),
    .s_axis_eng_c2h_tready                (),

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
  crypto_engine crypto_engine_inst (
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

    .irq            ()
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
