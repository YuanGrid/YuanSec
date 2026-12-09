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
`include "shell_macros.vh"
`include "firmware_version.v"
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


  input                   [15:0] pcie_rxp,
  input                   [15:0] pcie_rxn,
  output                  [15:0] pcie_txp,
  output                  [15:0] pcie_txn,
  input                          pcie_refclk_p,
  input                          pcie_refclk_n,
  input                          pcie_rstn,

  output                         qsfp0_lpmode,
  output                         qsfp0_modsell,
  output                         qsfp0_restl,
  input                          qsfp0_intl,
  
  output                         qsfp1_lpmode,
  output                         qsfp1_modsell,
  output                         qsfp1_restl,
  input                          qsfp1_intl,

  input                    [3:0] qsfp0_rxp,
  input                    [3:0] qsfp0_rxn,
  output                   [3:0] qsfp0_txp,
  output                   [3:0] qsfp0_txn,
  input                          qsfp0_refclk_p,
  input                          qsfp0_refclk_n,

  input                    [3:0] qsfp1_rxp,
  input                    [3:0] qsfp1_rxn,
  output                   [3:0] qsfp1_txp,
  output                   [3:0] qsfp1_txn,
  input                          qsfp1_refclk_p,
  input                          qsfp1_refclk_n,
  
  output				   [2:0] qsfp0_link_led,
  output				   [2:0] qsfp0_act_led,
  output				   [2:0] qsfp1_link_led,
  output				   [2:0] qsfp1_act_led,
  
  inout                   [15:4] flash_data,
  output                  [25:0] flash_addr,
  output                         flash_oe_n,
  output                         flash_we_n,

  output                    fan_ctl
  
);

 

(*mark_debug = "true"*)  wire         powerup_rstn;
(*mark_debug = "true"*)  wire         pcie_user_lnk_up;
(*mark_debug = "true"*)  wire         pcie_phy_ready;

  // BAR2-mapped master AXI-Lite feeding into system configuration block
  wire         axil_pcie_awvalid;
  wire  [31:0] axil_pcie_awaddr;
  wire         axil_pcie_awready;
  wire         axil_pcie_wvalid;
  wire  [31:0] axil_pcie_wdata;
  wire         axil_pcie_wready;
  wire         axil_pcie_bvalid;
  wire   [1:0] axil_pcie_bresp;
  wire         axil_pcie_bready;
  wire         axil_pcie_arvalid;
  wire  [31:0] axil_pcie_araddr;
  wire         axil_pcie_arready;
  wire         axil_pcie_rvalid;
  wire  [31:0] axil_pcie_rdata;
  wire   [1:0] axil_pcie_rresp;
  wire         axil_pcie_rready;

  wire         qsfp_intl_signal_debug;
  
  assign qsfp0_lpmode  = 1'b0;
  assign qsfp0_modsell = 1'b0;
  assign qsfp0_restl   = 1'b1;
  assign qsfp1_lpmode  = 1'b0;
  assign qsfp1_modsell = 1'b0;
  assign qsfp1_restl   = 1'b1;  
  //assign qsfp_intl_signal_debug = qsfp_intl; 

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

  wire [43:0]  arp_icmp_qid;
  wire [10:0]  arp_icmp_qid0;
  wire [10:0]  arp_icmp_qid1; 
  wire [10:0]  arp_icmp_qid2; 
  wire [10:0]  arp_icmp_qid3;   
  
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

  assign arp_icmp_qid[10:0]  = arp_icmp_qid0;
  assign arp_icmp_qid[21:11] = arp_icmp_qid1;  
  assign arp_icmp_qid[32:22] = arp_icmp_qid2;
  assign arp_icmp_qid[43:33] = arp_icmp_qid3; 
  
 

  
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
  
 (*mark_debug = "true"*) wire 						  mac_tx_axis_tready_0;
 (*mark_debug = "true"*) wire 						  mac_tx_axis_tvalid_0;
 (*mark_debug = "true"*) wire 						  mac_tx_axis_tlast_0;
 (*mark_debug = "true"*) wire 						  mac_tx_axis_tuser_0;
 (*mark_debug = "true"*) wire				  [511:0] mac_tx_axis_tdata_0;
 (*mark_debug = "true"*) wire				  [63:0]  mac_tx_axis_tkeep_0;  

  wire 						  mac_tx_axis_tready_1;
  wire 						  mac_tx_axis_tvalid_1;
  wire 						  mac_tx_axis_tlast_1;
  wire 						  mac_tx_axis_tuser_1;
  wire				  [511:0] mac_tx_axis_tdata_1;
  wire				  [63:0]  mac_tx_axis_tkeep_1;   
  
 
  
  wire                  [31:0] shell_rstn;
  wire                  [31:0] shell_rst_done;
  wire                         qdma_rstn;
  wire                         qdma_rst_done;
  wire     				 [1:0] adap_rstn;
  wire     				 [1:0] adap_rst_done;
  wire     				 [1:0] cmac_rstn;
  wire     				 [1:0] cmac_rst_done;

  wire                  [31:0] user_rstn;
  wire                  [31:0] user_rst_done;
  wire                  [15:0] user_250mhz_rstn;
  wire                  [15:0] user_250mhz_rst_done;
  wire                   [7:0] user_322mhz_rstn;
  wire                   [7:0] user_322mhz_rst_done;
  wire                         box_250mhz_rstn;
  wire                         box_250mhz_rst_done;
  wire                         box_322mhz_rstn;
  wire                         box_322mhz_rst_done;

  wire                         axil_aclk;
  wire                         axis_aclk;

  wire     				 	   cmac0_clk;
  wire     				 	   cmac1_clk; 
  wire                         clk_300;
  wire                         refclk_100;
  wire                         refclk_100_bufg;
  
  wire                         sys_rst;



(*mark_debug = "true"*)  wire                         cmac0_to_dma_tstart;
(*mark_debug = "true"*)  wire                         cmac0_to_dma_tvalid;
(*mark_debug = "true"*)  wire                         cmac0_to_dma_tlast;
  wire                         cmac0_to_dma_tuser;
(*mark_debug = "true"*)  wire                         cmac0_to_dma_tready;
  wire                         [511:0] cmac0_to_dma_data;
  wire                         [63:0]  cmac0_to_dma_tkeep; 

(*mark_debug = "true"*)  wire                         cmac1_to_dma_tstart;
(*mark_debug = "true"*)  wire                         cmac1_to_dma_tvalid;
(*mark_debug = "true"*)  wire                         cmac1_to_dma_tlast;
  wire                         cmac1_to_dma_tuser;
(*mark_debug = "true"*)  wire                         cmac1_to_dma_tready;
  wire                         [511:0] cmac1_to_dma_data;
  wire                         [63:0]  cmac1_to_dma_tkeep;   

  wire         rx_pkt0_to_byte_tvalid;
  wire [511:0] rx_pkt0_to_byte_data;
  wire [5:0]   rx_pkt0_to_byte_tkeep;
  wire         rx_pkt0_to_byte_tlast;
  wire         rx_pkt0_to_byte_tuser;

(*mark_debug = "true"*)  wire         rx_pkt1_to_byte_tvalid;
  wire [511:0] rx_pkt1_to_byte_data;
  wire [5:0]   rx_pkt1_to_byte_tkeep;
(*mark_debug = "true"*)  wire         rx_pkt1_to_byte_tlast;
  wire         rx_pkt1_to_byte_tuser;  
  
 wire                          cmac0_to_pkt_tstart;
(*mark_debug = "true"*)  wire  cmac0_to_pkt_tvalid;
(*mark_debug = "true"*)  wire  cmac0_to_pkt_tlast;
(*mark_debug = "true"*)  wire  cmac0_to_pkt_tready;
(*mark_debug = "true"*)  wire  cmac0_to_pkt_tuser_err;
  wire                 [511:0] cmac0_to_pkt_data;
  wire                 [63:0]  cmac0_to_pkt_tkeep; 

  wire                         cmac1_to_pkt_tstart;
(*mark_debug = "true"*)  wire                         cmac1_to_pkt_tvalid;
(*mark_debug = "true"*)  wire                         cmac1_to_pkt_tlast;
(*mark_debug = "true"*)  wire                         cmac1_to_pkt_tready;
  wire                         cmac1_to_pkt_tuser_err;
  wire                 [511:0] cmac1_to_pkt_data;
  wire                 [63:0]  cmac1_to_pkt_tkeep;    
  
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
  assign link_up0 = camc1_link_status;
  assign link_up1 = camc0_link_status;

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
  assign qdma_rstn           = shell_rstn[0];
  assign shell_rst_done[0]   = qdma_rst_done;
  assign shell_rst_done[3:1] = 3'b111;

  assign sys_rst = ~pcie_rstn_int;

  // For each CMAC port, use the subsequent 4-bit: bit 0 for CMAC subsystem and
  // bit 1 for the corresponding adapter
  generate for (genvar i = 0; i < 2; i++) begin: cmac_rst
    assign {adap_rstn[i], cmac_rstn[i]} = {shell_rstn[(i+1)*4+1], shell_rstn[(i+1)*4]};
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
    .arp_icmp_qid(arp_icmp_qid), 
	
    .axil_aclk                            (axil_aclk),
    .axis_aclk                            (axis_aclk)
  );  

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

  
  
  
 axis_data_fifo_0 axis_data_fifo_0(
  .s_axis_aresetn (qdma_rstn),
  .s_axis_aclk    (axis_aclk),
  .s_axis_tvalid  (axis_qdma_h2c_tvalid[0]),
  .s_axis_tready  (axis_qdma_h2c_tready[0]),
  .s_axis_tdata   (axis_qdma_h2c_tdata[511:0]),
  .s_axis_tkeep   (axis_qdma_h2c_tkeep[63:0]),
  .s_axis_tlast   (axis_qdma_h2c_tlast[0]),
  .m_axis_aclk    (cmac0_clk),
  .m_axis_tvalid  (axis_qdma_h2c_cmac0_in_tvalid),
  .m_axis_tready  (axis_qdma_h2c_cmac0_in_tready),
  .m_axis_tdata   (axis_qdma_h2c_cmac0_in_tdata),
  .m_axis_tkeep   (axis_qdma_h2c_cmac0_in_tkeep),
  .m_axis_tlast   (axis_qdma_h2c_cmac0_in_tlast)
);  
  
 axis_data_fifo_0 axis_data_fifo_1(
  .s_axis_aresetn (qdma_rstn),
  .s_axis_aclk    (axis_aclk),
  .s_axis_tvalid  (axis_qdma_h2c_tvalid[1]),
  .s_axis_tready  (axis_qdma_h2c_tready[1]),
  .s_axis_tdata   (axis_qdma_h2c_tdata[1023:512]),
  .s_axis_tkeep   (axis_qdma_h2c_tkeep[127:64]),
  .s_axis_tlast   (axis_qdma_h2c_tlast[1]),
  .m_axis_aclk    (cmac1_clk),
  .m_axis_tvalid  (axis_qdma_h2c_cmac1_in_tvalid),
  .m_axis_tready  (axis_qdma_h2c_cmac1_in_tready),
  .m_axis_tdata   (axis_qdma_h2c_cmac1_in_tdata),
  .m_axis_tkeep   (axis_qdma_h2c_cmac1_in_tkeep),
  .m_axis_tlast   (axis_qdma_h2c_cmac1_in_tlast)
);    

 
    cmac_subsystem #(
      .CMAC_ID     (0),
      .MIN_PKT_LEN (MIN_PKT_LEN),
      .MAX_PKT_LEN (MAX_PKT_LEN)
    ) cmac_subsystem_0_inst (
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

      .mod_rstn                     (cmac_rstn[0]),
      .mod_rst_done                 (cmac_rst_done[0]),
	  .camc_link_status             (camc0_link_status),
      .axil_aclk                    (axil_aclk)
    );


     cmac_subsystem #(
      .CMAC_ID     (1),
      .MIN_PKT_LEN (MIN_PKT_LEN),
      .MAX_PKT_LEN (MAX_PKT_LEN)
    ) cmac_subsystem_1_inst (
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

      .mod_rstn                     (cmac_rstn[1]),
      .mod_rst_done                 (cmac_rst_done[1]),
	  .camc_link_status             (camc1_link_status),
      .axil_aclk                    (axil_aclk)
    ); 	
  

	
cmac_rx_interface_top cmac_rx_interface_top_inst(
	.cmac_rx0_clk                   (cmac0_clk),
	.cmac_rx1_clk                   (cmac1_clk),	
	.reset0                         (sys_rst),
	.reset1                         (sys_rst),
	
	.time_cfg_en                    (),
	.cpu_cfg_s                      (),
	.cpu_cfg_min                    (),
	.cpu_cfg_hour                   (),
	
	.s_rx0_axis_tvalid              (axis_cmac0_rx_tvalid),
	.s_rx0_axis_tlast               (axis_cmac0_rx_tlast),
	.s_rx0_axis_tuser               (axis_cmac0_rx_tuser_err),
	.s_rx0_axis_data                (axis_cmac0_rx_tdata),
	.s_rx0_axis_tkeep               (axis_cmac0_rx_tkeep),
	.m_rx0_axis_tstart              (),
	.m_rx0_axis_tvalid              (cmac0_to_dma_tvalid),
	.m_rx0_axis_tlast               (cmac0_to_dma_tlast),
	.m_rx0_axis_tuser               (cmac0_to_dma_tuser),
	.m_rx0_axis_data                (cmac0_to_dma_data),
	.m_rx0_axis_tkeep               (cmac0_to_dma_tkeep),
	

	.s_rx1_axis_tvalid              (axis_cmac1_rx_tvalid),
	.s_rx1_axis_tlast               (axis_cmac1_rx_tlast),
	.s_rx1_axis_tuser               (axis_cmac1_rx_tuser_err),
	.s_rx1_axis_data                (axis_cmac1_rx_tdata),
	.s_rx1_axis_tkeep               (axis_cmac1_rx_tkeep),
	.m_rx1_axis_tstart              (),
	.m_rx1_axis_tvalid              (cmac1_to_dma_tvalid),
	.m_rx1_axis_tlast               (cmac1_to_dma_tlast),
	.m_rx1_axis_tuser               (cmac1_to_dma_tuser),
	.m_rx1_axis_data                (cmac1_to_dma_data),
	.m_rx1_axis_tkeep               (cmac1_to_dma_tkeep)	
);		

 (*mark_debug = "true"*) reg[63:0] debug_mac0_tx_axis_tlast_cnt=0;
always @ (posedge cmac0_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_0 & mac_tx_axis_tlast_0 & mac_tx_axis_tready_0)
        debug_mac0_tx_axis_tlast_cnt <= debug_mac0_tx_axis_tlast_cnt + 1;
end

 (*mark_debug = "true"*) reg[63:0] debug_mac1_tx_axis_tlast_cnt=0;
always @ (posedge cmac1_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_tx_axis_tlast_cnt <= 64'd0;
    else if (mac_tx_axis_tvalid_1 & mac_tx_axis_tlast_1 & mac_tx_axis_tready_1)
        debug_mac1_tx_axis_tlast_cnt <= debug_mac1_tx_axis_tlast_cnt + 1;
end



 (*mark_debug = "true"*) reg[63:0] debug_mac0_rx_axis_tlast_cnt=0;
always @ (posedge cmac0_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac0_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_cmac0_rx_tvalid & axis_cmac0_rx_tlast)
        debug_mac0_rx_axis_tlast_cnt <= debug_mac0_rx_axis_tlast_cnt + 1;
end

 (*mark_debug = "true"*) reg[63:0] debug_mac1_rx_axis_tlast_cnt=0;
always @ (posedge cmac1_clk)
begin
    if (statis_cnt_clear_en)
        debug_mac1_rx_axis_tlast_cnt <= 64'd0;
    else if (axis_cmac1_rx_tvalid & axis_cmac1_rx_tlast)
        debug_mac1_rx_axis_tlast_cnt <= debug_mac1_rx_axis_tlast_cnt + 1;
end


	
rx_pkt_rcv_top rx_pkt_rcv_top_inst(  
      .cmac0_clk             (cmac0_clk),
	  .cmac1_clk             (cmac1_clk),
      .axil_aclk             (axil_aclk),
      .axis_aclk             (axis_aclk),

      .s_axil_awvalid        (axil_rx_pkt_awvalid),
      .s_axil_awaddr         (axil_rx_pkt_awaddr), 
      .s_axil_awready        (axil_rx_pkt_awready),
      .s_axil_wvalid         (axil_rx_pkt_wvalid),
      .s_axil_wdata          (axil_rx_pkt_wdata),
      .s_axil_wready         (axil_rx_pkt_wready),
      .s_axil_bvalid         (axil_rx_pkt_bvalid),
      .s_axil_bresp          (axil_rx_pkt_bresp),
      .s_axil_bready         (axil_rx_pkt_bready),
      .s_axil_arvalid        (axil_rx_pkt_arvalid),
      .s_axil_araddr         (axil_rx_pkt_araddr), 
      .s_axil_arready        (axil_rx_pkt_arready),
      .s_axil_rvalid         (axil_rx_pkt_rvalid),
      .s_axil_rdata          (axil_rx_pkt_rdata),  
      .s_axil_rresp          (axil_rx_pkt_rresp),  
      .s_axil_rready         (axil_rx_pkt_rready),  

      .s_axis_rx0_tvalid     (cmac0_to_dma_tvalid),
      .s_axis_rx0_tdata      (cmac0_to_dma_data),
      .s_axis_rx0_tkeep      (cmac0_to_dma_tkeep),
      .s_axis_rx0_tlast      (cmac0_to_dma_tlast),
      .s_axis_rx0_tuser_err  (cmac0_to_dma_tuser),
      .m_axis_rx0_tvalid     (rx_pkt0_to_byte_tvalid),
      .m_axis_rx0_tdata      (rx_pkt0_to_byte_data),
      .m_axis_rx0_tkeep      (rx_pkt0_to_byte_tkeep),
      .m_axis_rx0_tlast      (rx_pkt0_to_byte_tlast),
      .m_axis_rx0_tuser_err  (rx_pkt0_to_byte_tuser),
      
      .s_axis_rx1_tvalid     (cmac1_to_dma_tvalid),
      .s_axis_rx1_tdata      (cmac1_to_dma_data),
      .s_axis_rx1_tkeep      (cmac1_to_dma_tkeep),
      .s_axis_rx1_tlast      (cmac1_to_dma_tlast),
      .s_axis_rx1_tuser_err  (cmac1_to_dma_tuser),
      .m_axis_rx1_tvalid     (rx_pkt1_to_byte_tvalid),
      .m_axis_rx1_tdata      (rx_pkt1_to_byte_data),
      .m_axis_rx1_tkeep      (rx_pkt1_to_byte_tkeep),
      .m_axis_rx1_tlast      (rx_pkt1_to_byte_tlast),
      .m_axis_rx1_tuser_err  (rx_pkt1_to_byte_tuser),


      .arp_icmp_qid0         (arp_icmp_qid0), 
      .arp_icmp_qid1         (arp_icmp_qid1), 	
	  
      .link_up0              (link_up0),
      .link_up1              (link_up1),

      .time_stamp            (time_stamp_axis),
	  .mod_rstn              (qdma_rstn),
      .mod_rst_done          ()		  
);	  	

	
Byte_high_low_conversion_top  Byte_high_low_conversion_top_inst(
	.clk                      (axis_aclk),
	.reset                    (sys_rst),
	
	.s_tx0_axis_tvalid        (rx_pkt0_to_byte_tvalid),
	.s_tx0_axis_tstart        (),
	.s_tx0_axis_tlast         (rx_pkt0_to_byte_tlast),
	.s_tx0_axis_tuser         (rx_pkt0_to_byte_tuser),
	.s_tx0_axis_data          (rx_pkt0_to_byte_data),
	.s_tx0_axis_tkeep         (rx_pkt0_to_byte_tkeep),
	.m_tx0_axis_tstart        (),
	.m_tx0_axis_tvalid        (cmac0_to_pkt_tvalid),
	.m_tx0_axis_tlast         (cmac0_to_pkt_tlast),
	.m_tx0_axis_tuser         (cmac0_to_pkt_tuser_err),
	.m_tx0_axis_data          (cmac0_to_pkt_data),
	.m_tx0_axis_tkeep         (cmac0_to_pkt_tkeep),
	
	.s_tx1_axis_tvalid        (rx_pkt1_to_byte_tvalid),
	.s_tx1_axis_tstart        (),
	.s_tx1_axis_tlast         (rx_pkt1_to_byte_tlast),
	.s_tx1_axis_tuser         (rx_pkt1_to_byte_tuser),
	.s_tx1_axis_data          (rx_pkt1_to_byte_data),
	.s_tx1_axis_tkeep         (rx_pkt1_to_byte_tkeep),
	.m_tx1_axis_tstart        (),
	.m_tx1_axis_tvalid        (cmac1_to_pkt_tvalid),
	.m_tx1_axis_tlast         (cmac1_to_pkt_tlast),
	.m_tx1_axis_tuser         (cmac1_to_pkt_tuser_err),
	.m_tx1_axis_data          (cmac1_to_pkt_data),
	.m_tx1_axis_tkeep         (cmac1_to_pkt_tkeep)
);	
	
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

		
packet_rx_adapter_top  packet_rx_adapter_top_inst(
    .m_axis_rx0_tvalid     (axis_adapter_c2h0_tvalid),
    .m_axis_rx0_tdata      (axis_adapter_c2h0_tdata),
    .m_axis_rx0_tkeep      (axis_adapter_c2h0_tkeep),
    .m_axis_rx0_tlast      (axis_adapter_c2h0_tlast),
    .m_axis_rx0_tuser_size (axis_adapter_c2h0_tuser_size),
    .m_axis_rx0_tuser_src  (axis_adapter_c2h0_tuser_src),
    .m_axis_rx0_tuser_dst  (axis_adapter_c2h0_tuser_dst),
    .m_axis_rx0_tready     (axis_adapter_c2h0_tready),
    .s_axis_rx0_tvalid     (cmac0_to_pkt_tvalid),
    .s_axis_rx0_tdata      (cmac0_to_pkt_data),
    .s_axis_rx0_tkeep      (cmac0_to_pkt_tkeep),
    .s_axis_rx0_tlast      (cmac0_to_pkt_tlast),
    .s_axis_rx0_tuser_err  (cmac0_to_pkt_tuser_err),
	
    .m_axis_rx1_tvalid     (axis_adapter_c2h1_tvalid),
    .m_axis_rx1_tdata      (axis_adapter_c2h1_tdata),
    .m_axis_rx1_tkeep      (axis_adapter_c2h1_tkeep),
    .m_axis_rx1_tlast      (axis_adapter_c2h1_tlast),
    .m_axis_rx1_tuser_size (axis_adapter_c2h1_tuser_size),
    .m_axis_rx1_tuser_src  (axis_adapter_c2h1_tuser_src),
    .m_axis_rx1_tuser_dst  (axis_adapter_c2h1_tuser_dst),
    .m_axis_rx1_tready     (axis_adapter_c2h1_tready),
    .s_axis_rx1_tvalid     (cmac1_to_pkt_tvalid),
    .s_axis_rx1_tdata      (cmac1_to_pkt_data),
    .s_axis_rx1_tkeep      (cmac1_to_pkt_tkeep),
    .s_axis_rx1_tlast      (cmac1_to_pkt_tlast),
    .s_axis_rx1_tuser_err  (cmac1_to_pkt_tuser_err),	

	
    
    .mod_rstn             (qdma_rstn),
    .mod_rst_done         (adap_rst_done[0]),	
	
    .axil_aclk            (axil_aclk),
    .axis_aclk            (axis_aclk),
    .cmac0_clk            (axis_aclk),
    .cmac1_clk            (axis_aclk)
);

   
 
  // PKTs generate by pkt_gen
  (*mark_debug="true"*)wire         axis_pkt_tx_tvalid;
  (*mark_debug="true"*)wire [511:0] axis_pkt_tx_tdata ;
  (*mark_debug="true"*)wire [63:0]  axis_pkt_tx_tkeep ;
  (*mark_debug="true"*)wire         axis_pkt_tx_tlast ;
  (*mark_debug="true"*)wire         axis_pkt_tx_tuser_size;
  (*mark_debug="true"*)wire         axis_pkt_tx_tuser_src ;
  (*mark_debug="true"*)wire         axis_pkt_tx_tuser_dst ;
  (*mark_debug="true"*)wire         axis_pkt_tx_tready    ; 
  (*mark_debug="true"*)wire [10:0]  axis_pkt_tx_tuser_len;
  (*mark_debug="true"*)wire         axis_pkt_tx_tuser_sop;
  (*mark_debug="true"*)wire [15:0]  axis_pkt_tx_tuser_id;
  (*mark_debug="true"*)wire         axis_pkt_tx_tuser_stamp_en;
  wire [28:0]  axis_pkt_tx_tuser = {axis_pkt_tx_tuser_len,
                                    axis_pkt_tx_tuser_sop,
                                    axis_pkt_tx_tuser_id,
                                    axis_pkt_tx_tuser_stamp_en};
  wire [63:0]  time_stamp_axis;
  wire [63:0]  time_stamp_cmac0;

  pkt_gen  tx_pkt_gen(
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
   
    .box_rstn       (qdma_rstn),
    .box_rst_done   (),
    
    .axil_aclk      (axil_aclk),
    .axis_aclk      (axis_aclk),

    .time_stamp     (time_stamp_axis),
    
    .m_axis_pkt_tx_tvalid(  axis_pkt_tx_tvalid),
    .m_axis_pkt_tx_tdata(   axis_pkt_tx_tdata),
    .m_axis_pkt_tx_tkeep(   axis_pkt_tx_tkeep),
    .m_axis_pkt_tx_tlast(   axis_pkt_tx_tlast),
    .m_axis_pkt_tx_tuser_size(),
    .m_axis_pkt_tx_tuser_src(),
    .m_axis_pkt_tx_tuser_dst(),
    .m_axis_pkt_tx_tready(  axis_pkt_tx_tready),
    .m_axis_pkt_tx_tuser_len       ( axis_pkt_tx_tuser_len     ),
    .m_axis_pkt_tx_tuser_id  ( axis_pkt_tx_tuser_id  ),
    .m_axis_pkt_tx_tuser_sop   ( axis_pkt_tx_tuser_sop ),
    .m_axis_pkt_tx_tuser_stamp_en   ( axis_pkt_tx_tuser_stamp_en  )
    
);

  wire         axis_pkt_tx_cmac_tvalid;
  wire [511:0] axis_pkt_tx_cmac_tdata ;
  wire [63:0]  axis_pkt_tx_cmac_tkeep ;
  wire         axis_pkt_tx_cmac_tlast ;
  wire         axis_pkt_tx_cmac_tready    ; 
  wire [28:0]  axis_pkt_tx_cmac_tuser ;
  
  wire [10:0]  axis_pkt_tx_cmac_tuser_len = axis_pkt_tx_cmac_tuser[28:18];
  wire         axis_pkt_tx_cmac_tuser_sop = axis_pkt_tx_cmac_tuser[17];
  wire [15:0]  axis_pkt_tx_cmac_tuser_id  = axis_pkt_tx_cmac_tuser[16:1];
  wire         axis_pkt_tx_cmac_tuser_stamp_en = axis_pkt_tx_cmac_tuser[0];  

axis_data_fifo_512x1024a pkt_send_afifo_0 (
   .s_axis_aresetn(    qdma_rstn           ),  // input wire s_axis_aresetn
   .s_axis_aclk(       axis_aclk           ),        // input wire s_axis_aclk
   .s_axis_tvalid(     axis_pkt_tx_tvalid  ),    // input wire s_axis_tvalid
   .s_axis_tready(     axis_pkt_tx_tready  ),    // output wire s_axis_tready
   .s_axis_tdata(      axis_pkt_tx_tdata   ),      // input wire [511 : 0] s_axis_tdata
   .s_axis_tkeep(      axis_pkt_tx_tkeep   ),      // input wire [63 : 0] s_axis_tkeep
   .s_axis_tlast(      axis_pkt_tx_tlast   ),      // input wire s_axis_tlast
   .s_axis_tuser(      axis_pkt_tx_tuser   ),      // input wire [28 : 0] s_axis_tuser
   .m_axis_aclk(       cmac0_clk    ),        // input wire m_axis_aclk
   .m_axis_tvalid(     axis_pkt_tx_cmac_tvalid   ),    // output wire m_axis_tvalid
   .m_axis_tready(     axis_pkt_tx_cmac_tready   ),    // input wire m_axis_tready
   .m_axis_tdata(      axis_pkt_tx_cmac_tdata    ),      // output wire [511 : 0] m_axis_tdata
   .m_axis_tkeep(      axis_pkt_tx_cmac_tkeep    ),      // output wire [63 : 0] m_axis_tkeep
   .m_axis_tlast(      axis_pkt_tx_cmac_tlast    ),      // output wire m_axis_tlast
   .m_axis_tuser(      axis_pkt_tx_cmac_tuser    )      // output wire [28 : 0] m_axis_tuser
); 
	
  wire         axis_pkt_tx_marked_tvalid;
  wire         axis_pkt_tx_marked_tready;
  wire [512:0] axis_pkt_tx_marked_tdata ;
  wire [63:0]  axis_pkt_tx_marked_tkeep ;
  wire         axis_pkt_tx_marked_tlast ;  
  
  
time_stamp #(.FREQ(125000000))
   time_stamp_dut(
   .clk_r(axil_aclk),
   .clk1(cmac0_tx_clk),
   .time_stamp_clk1(time_stamp_cmac0),
   .rst_n(qdma_rstn),
   .clk2(axis_aclk),
   .time_stamp_clk2(time_stamp_axis) );  
stream_mark  u_stream_mark (
   .axis_aclk               ( cmac0_tx_clk                   ),
   .rst_n                   ( qdma_rstn                      ),
   .time_stamp              ( time_stamp_cmac0                     ),
   .s_axis_tvalid           ( axis_pkt_tx_cmac_tvalid        ),
   .s_axis_tdata            ( axis_pkt_tx_cmac_tdata         ),
   .s_axis_tlast            ( axis_pkt_tx_cmac_tlast         ),
   .s_axis_tkeep            ( axis_pkt_tx_cmac_tkeep         ),
   .s_axis_tuser_sop        ( axis_pkt_tx_cmac_tuser_sop     ),
   .s_axis_tuser_len        ( axis_pkt_tx_cmac_tuser_len     ),
   .s_axis_tuser_id         ( axis_pkt_tx_cmac_tuser_id      ),
   .s_axis_tuser_stamp_en   ( axis_pkt_tx_cmac_tuser_stamp_en),
   .s_axis_tready           ( axis_pkt_tx_cmac_tready        ),
   .m_axis_tvalid           ( axis_pkt_tx_marked_tvalid      ),
   .m_axis_tdata            ( axis_pkt_tx_marked_tdata       ),
   .m_axis_tlast            ( axis_pkt_tx_marked_tlast       ),
   .m_axis_tkeep            ( axis_pkt_tx_marked_tkeep       ),
   .m_axis_tready           ( axis_pkt_tx_marked_tready      )
    
);	


  
axis_select   #(.DATA_WIDTH(512),.KEEP_WIDTH(64))
    u_axis_select(
        .axis_aclk               ( cmac0_clk                     ),
        .rst_n                   ( 1'b1                        ),
        .s0_axis_tdata           ( axis_pkt_tx_marked_tdata          ),
        .s0_axis_tkeep           ( axis_pkt_tx_marked_tkeep          ),
        .s0_axis_tlast           ( axis_pkt_tx_marked_tlast          ),
        .s0_axis_tvalid          ( axis_pkt_tx_marked_tvalid         ),
        .s0_axis_tready          ( axis_pkt_tx_marked_tready         ),
        .s1_axis_tdata           ( axis_qdma_h2c_cmac0_in_tdata  ),
        .s1_axis_tkeep           ( axis_qdma_h2c_cmac0_in_tkeep  ),
        .s1_axis_tlast           ( axis_qdma_h2c_cmac0_in_tlast  ),
        .s1_axis_tvalid          ( axis_qdma_h2c_cmac0_in_tvalid ),
        .s1_axis_tready          ( axis_qdma_h2c_cmac0_in_tready ),
        
        .m0_axis_tdata           ( mac_tx_axis_tdata_0   ),
        .m0_axis_tkeep           ( mac_tx_axis_tkeep_0   ),
        .m0_axis_tlast           ( mac_tx_axis_tlast_0   ),
        .m0_axis_tvalid          ( mac_tx_axis_tvalid_0  ),
        .m0_axis_tready          ( mac_tx_axis_tready_0  )
    );
	

	
axis_select   #(.DATA_WIDTH(512),.KEEP_WIDTH(64))
    u_axis_select2(
        .axis_aclk               ( cmac1_clk                     ),
        .rst_n                   ( 1'b1                        ),
        .s0_axis_tdata           ( 0         ),
        .s0_axis_tkeep           ( 0         ),
        .s0_axis_tlast           ( 0         ),
        .s0_axis_tvalid          ( 0         ),
        .s0_axis_tready          (          ),
        .s1_axis_tdata           ( axis_qdma_h2c_cmac1_in_tdata  ),
        .s1_axis_tkeep           ( axis_qdma_h2c_cmac1_in_tkeep  ),
        .s1_axis_tlast           ( axis_qdma_h2c_cmac1_in_tlast  ),
        .s1_axis_tvalid          ( axis_qdma_h2c_cmac1_in_tvalid ),
        .s1_axis_tready          ( axis_qdma_h2c_cmac1_in_tready ),
        
        .m0_axis_tdata           ( mac_tx_axis_tdata_1   ),
        .m0_axis_tkeep           ( mac_tx_axis_tkeep_1   ),
        .m0_axis_tlast           ( mac_tx_axis_tlast_1   ),
        .m0_axis_tvalid          ( mac_tx_axis_tvalid_1  ),
        .m0_axis_tready          ( mac_tx_axis_tready_1  )
    );

	
	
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
    .debug_mac2_tx_axis_tlast_cnt(64'd0),
    .debug_mac3_tx_axis_tlast_cnt(64'd0),
    .debug_mac0_rx_axis_tlast_cnt(debug_mac0_rx_axis_tlast_cnt),
    .debug_mac1_rx_axis_tlast_cnt(debug_mac1_rx_axis_tlast_cnt),
    .debug_mac2_rx_axis_tlast_cnt(64'd0),
    .debug_mac3_rx_axis_tlast_cnt(64'd0),
    .debug_cmac0_adapter_tlast_cnt(debug_cmac0_adapter_tlast_cnt),
    .debug_cmac1_adapter_tlast_cnt(debug_cmac1_adapter_tlast_cnt),
    .debug_cmac2_adapter_tlast_cnt(64'd0),
    .debug_cmac3_adapter_tlast_cnt(64'd0),	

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
