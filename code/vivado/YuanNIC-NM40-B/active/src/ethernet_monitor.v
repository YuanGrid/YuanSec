// ------------------------------------------------------------------------------
//   (c) Copyright 2020-2021 Xilinx, Inc. All rights reserved.
// 
//   This file contains confidential and proprietary information
//   of Xilinx, Inc. and is protected under U.S. and
//   international copyright and other intellectual property
//   laws.
// 
//   DISCLAIMER
//   This disclaimer is not a license and does not grant any
//   rights to the materials distributed herewith. Except as
//   otherwise provided in a valid license issued to you by
//   Xilinx, and to the maximum extent permitted by applicable
//   law: (1) THESE MATERIALS ARE MADE AVAILABLE \"AS IS\" AND
//   WITH ALL FAULTS, AND XILINX HEREBY DISCLAIMS ALL WARRANTIES
//   AND CONDITIONS, EXPRESS, IMPLIED, OR STATUTORY, INCLUDING
//   BUT NOT LIMITED TO WARRANTIES OF MERCHANTABILITY, NON-
//   INFRINGEMENT, OR FITNESS FOR ANY PARTICULAR PURPOSE; and
//   (2) Xilinx shall not be liable (whether in contract or tort,
//   including negligence, or under any other theory of
//   liability) for any loss or damage of any kind or nature
//   related to, arising under or in connection with these
//   materials, including for any direct, or any indirect,
//   special, incidental, or consequential loss or damage
//   (including loss of data, profits, goodwill, or any type of
//   loss or damage suffered as a result of any action brought
//   by a third party) even if such damage or loss was
//   reasonably foreseeable or Xilinx had been advised of the
//   possibility of the same.
// 
//   CRITICAL APPLICATIONS
//   Xilinx products are not designed or intended to be fail-
//   safe, or for use in any application requiring fail-safe
//   performance, such as life-support or safety devices or
//   systems, Class III medical devices, nuclear facilities,
//   applications related to the deployment of airbags, or any
//   other applications that could lead to death, personal
//   injury, or severe property or environmental damage
//   (individually and collectively, \"Critical
//   Applications\"). Customer assumes the sole risk and
//   liability of any use of Xilinx products in Critical
//   Applications, subject only to applicable laws and
//   regulations governing limitations on product liability.
// 
//   THIS COPYRIGHT NOTICE AND DISCLAIMER MUST BE RETAINED AS
//   PART OF THIS FILE AT ALL TIMES.
//
// 
//
//       Owner:          
//       Revision:       $Id: $
//                       $Author: $
//                       $DateTime: $
//                       $Change: $
//       Description:
//
// 
////------------------------------------------------------------------------------

`timescale 1fs/1fs
////module lbus_if
module xxv_ethernet_0_pkt_gen_mon
(

  input                      dclk,
  input                      sys_reset,
  
  input  wire [15:0]    gt_drpdo,
  input  wire [0:0]    gt_drprdy,
  output wire [0:0]    gt_drpen,
  output wire [0:0]    gt_drpwe,
  output wire [9:0]    gt_drpaddr,
  output wire [15:0]    gt_drpdi,
  input wire            mode_change,
  output wire           gt_drp_done,
  output wire           ctl_rx_rate_10g_25gn,
  output wire [1:0]     txpllclksel,
  output wire [1:0]     rxpllclksel,
  output wire [1:0]     txsysclksel,
  output wire [1:0]     rxsysclksel,
  output  wire [3:0]    rxdfecfokfcnum,
  output  wire          rxafecfoken

   );




  
xxv_ethernet_0_trans_debug i_xxv_ethernet_0_trans_debug
(
.gt_drpdo(gt_drpdo),
.gt_drprdy(gt_drprdy),
.gt_drpen(gt_drpen),
.gt_drpwe(gt_drpwe),
.gt_drpaddr(gt_drpaddr),
.gt_drpdi(gt_drpdi),
.mode_change (mode_change),
.gt_drp_done(gt_drp_done),
.ctl_rx_rate_10g_25gn (ctl_rx_rate_10g_25gn),
.txpllclksel (txpllclksel),
.rxpllclksel (rxpllclksel),
.txsysclksel (txsysclksel),
.rxsysclksel (rxsysclksel),
.rxdfecfokfcnum (rxdfecfokfcnum),
.rxafecfoken (rxafecfoken),
.reset(sys_reset),
.drp_clk(dclk)
);




endmodule

