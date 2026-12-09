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
module axis_fifo_xpm #(
  parameter     CLOCKING_MODE       = "independent_clock",
  parameter     FIFO_MEMORY_TYPE    = "auto",
  parameter     PACKET_FIFO         = "ture",
  parameter int FIFO_DEPTH          = 2048,
  parameter int TDATA_WIDTH         = 32,
  parameter int TID_WIDTH           = 1,
  parameter int TDEST_WIDTH         = 1,
  parameter int TUSER_WIDTH         = 1,
  parameter int SIM_ASSERT_CHK      = 0,
  parameter int CASCADE_HEIGHT      = 0,
  parameter     ECC_MODE            = "no_ecc",
  parameter int RELATED_CLOCKS      = 0,
  parameter     USE_ADV_FEATURES    = "3002",
  parameter int WR_DATA_COUNT_WIDTH = 1,
  parameter int RD_DATA_COUNT_WIDTH = 1,
  parameter int PROG_FULL_THRESH    = 10,
  parameter int PROG_EMPTY_THRESH   = 10,
  parameter int CDC_SYNC_STAGES     = 2
) (
  input                            s_axis_tvalid,
  output                           s_axis_tready,
  input          [TDATA_WIDTH-1:0] s_axis_tdata,
  input        [TDATA_WIDTH/8-1:0] s_axis_tkeep,
  input                            s_axis_tlast,
  input            [TID_WIDTH-1:0] s_axis_tid,
  input          [TUSER_WIDTH-1:0] s_axis_tuser,
  
  output                           m_axis_tvalid,
  input                            m_axis_tready,
  output         [TDATA_WIDTH-1:0] m_axis_tdata,
  output       [TDATA_WIDTH/8-1:0] m_axis_tkeep,
  output                           m_axis_tlast,
  output           [TID_WIDTH-1:0] m_axis_tid,
  output         [TUSER_WIDTH-1:0] m_axis_tuser,
  
  output                           prog_full_axis,
  input                            s_aresetn,
  input                            s_aclk,
  input                            m_aclk
);

  xpm_fifo_axis #(
    .CLOCKING_MODE       (CLOCKING_MODE),
    .FIFO_MEMORY_TYPE    (FIFO_MEMORY_TYPE),
    .PACKET_FIFO         (PACKET_FIFO),
    .FIFO_DEPTH          (FIFO_DEPTH),
    .TDATA_WIDTH         (TDATA_WIDTH),
    .TID_WIDTH           (TID_WIDTH),
    .TDEST_WIDTH         (TDEST_WIDTH),
    .TUSER_WIDTH         (TUSER_WIDTH),
    .SIM_ASSERT_CHK      (SIM_ASSERT_CHK),
    .CASCADE_HEIGHT      (CASCADE_HEIGHT),
    .ECC_MODE            (ECC_MODE),
    .RELATED_CLOCKS      (RELATED_CLOCKS),
    .USE_ADV_FEATURES    (USE_ADV_FEATURES),
    .WR_DATA_COUNT_WIDTH (WR_DATA_COUNT_WIDTH),
    .RD_DATA_COUNT_WIDTH (RD_DATA_COUNT_WIDTH),
    .PROG_FULL_THRESH    (PROG_FULL_THRESH),
    .PROG_EMPTY_THRESH   (PROG_EMPTY_THRESH),
    .CDC_SYNC_STAGES     (CDC_SYNC_STAGES)
  ) fifo_inst (
    .s_axis_tvalid      (s_axis_tvalid),
    .s_axis_tdata       (s_axis_tdata),
    .s_axis_tdest       (s_axis_tdest),
    .s_axis_tid         (s_axis_tid),
    .s_axis_tkeep       (s_axis_tkeep),
    .s_axis_tstrb       (s_axis_tstrb),
    .s_axis_tlast       (s_axis_tlast),
    .s_axis_tuser       (s_axis_tuser),
    .s_axis_tready      (s_axis_tready),

    .m_axis_tvalid      (m_axis_tvalid),
    .m_axis_tdata       (m_axis_tdata),
    .m_axis_tdest       (axis_tdest),
    .m_axis_tid         (m_axis_tid),
    .m_axis_tkeep       (m_axis_tkeep),
    .m_axis_tstrb       (axis_tstrb),
    .m_axis_tlast       (m_axis_tlast),
    .m_axis_tuser       (m_axis_tuser),
    .m_axis_tready      (m_axis_tready),
    .almost_empty_axis  (almost_empty_axis),
    .prog_empty_axis    (prog_empty_axis),
    .almost_full_axis   (almost_full_axis),
    .prog_full_axis     (prog_full_axis),
    .wr_data_count_axis (wr_data_count_axis),
    .rd_data_count_axis (rd_data_count_axis),

    .injectsbiterr_axis (injectsbiterr_axis),
    .injectdbiterr_axis (injectdbiterr_axis),
    .sbiterr_axis       (sbiterr_axis),
    .dbiterr_axis       (dbiterr_axis),

    .s_aclk             (s_aclk),
    .m_aclk             (m_aclk),
    .s_aresetn          (s_aresetn)
  );

endmodule: axis_fifo_xpm
