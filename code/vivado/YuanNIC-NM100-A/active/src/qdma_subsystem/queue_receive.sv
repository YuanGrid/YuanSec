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
`timescale 1ns/1ps
module qdma_subsystem_c2h #(
  parameter int NUM_PHYS_FUNC = 1
) (
  input     [NUM_PHYS_FUNC-1:0] s_axis_c2h_tvalid,
  input [512*NUM_PHYS_FUNC-1:0] s_axis_c2h_tdata,
  input     [NUM_PHYS_FUNC-1:0] s_axis_c2h_tlast,
  input  [16*NUM_PHYS_FUNC-1:0] s_axis_c2h_tuser_size,
  input  [11*NUM_PHYS_FUNC-1:0] s_axis_c2h_tuser_qid,
  output    [NUM_PHYS_FUNC-1:0] s_axis_c2h_tready,

  // 引擎 C2H 输入端口：引擎主动 DMA 结果从这里送入 QDMA C2H 仲裁
  input                         s_axis_eng_c2h_tvalid,
  input                 [511:0] s_axis_eng_c2h_tdata,
  input                         s_axis_eng_c2h_tlast,
  input                  [15:0] s_axis_eng_c2h_tuser_size,
  input                  [10:0] s_axis_eng_c2h_tuser_qid,
  output                        s_axis_eng_c2h_tready,

  output                        m_axis_qdma_c2h_tvalid,
  output                [511:0] m_axis_qdma_c2h_tdata,
  output                 [31:0] m_axis_qdma_c2h_tcrc,
  output                        m_axis_qdma_c2h_tlast,
  output                        m_axis_qdma_c2h_ctrl_marker,
  output                  [2:0] m_axis_qdma_c2h_ctrl_port_id,
  output                  [6:0] m_axis_qdma_c2h_ctrl_ecc,
  output                 [15:0] m_axis_qdma_c2h_ctrl_len,
  output                 [10:0] m_axis_qdma_c2h_ctrl_qid,
  output                        m_axis_qdma_c2h_ctrl_has_cmpt,
  output reg              [5:0] m_axis_qdma_c2h_mty,
  input                         m_axis_qdma_c2h_tready,

  output                        m_axis_qdma_cpl_tvalid,
  output                [511:0] m_axis_qdma_cpl_tdata,
  output                  [1:0] m_axis_qdma_cpl_size,
  output                 [15:0] m_axis_qdma_cpl_dpar,
  output                 [10:0] m_axis_qdma_cpl_ctrl_qid,
  output                  [1:0] m_axis_qdma_cpl_ctrl_cmpt_type,
  output                 [15:0] m_axis_qdma_cpl_ctrl_wait_pld_pkt_id,
  output                  [2:0] m_axis_qdma_cpl_ctrl_port_id,
  output                        m_axis_qdma_cpl_ctrl_marker,
  output                        m_axis_qdma_cpl_ctrl_user_trig,
  output                  [2:0] m_axis_qdma_cpl_ctrl_col_idx,
  output                  [2:0] m_axis_qdma_cpl_ctrl_err_idx,
  output                        m_axis_qdma_cpl_ctrl_no_wrb_marker,
  input                         m_axis_qdma_cpl_tready,

  output                        c2h_status_valid,
  output                 [15:0] c2h_status_bytes,
  output reg              [1:0] c2h_status_func_id,
  
  output   reg              [63:0] cpl_fifo_wr_en_cnt,
  output   reg              [63:0] cpl_fifo_rd_en_cnt,  

  // ===== C2H 仲裁器诊断（2026-12-09 加，排查 C2H 停摆）=====
  // arb_state 是每周期刷新的实时快照（位定义见下面的 ARB_ST_W 拼接和
  // `yuancli decode 0x328`）：仲裁器的 processing/req/grant/ready、
  // cpl_fifo 空满、QDMA 两侧 tvalid/tready。
  output        [31:0] dbg_arb_state,
  output reg    [63:0] dbg_arb_full_stall,
  output reg    [63:0] dbg_arb_grant_cnt0,
  output reg    [63:0] dbg_arb_grant_cnt1,

  input                         axis_aclk,
  input                         axil_aresetn,
  input                         dbg_clr
);

  localparam int NUM_ARB = NUM_PHYS_FUNC + 1;  // PF 端口 + 引擎端口

  reg  [NUM_ARB-1:0] processing;
  wire [NUM_ARB-1:0] arb_req;
  wire [NUM_ARB-1:0] arb_fin;
  wire [NUM_ARB-1:0] arb_grant;
  wire               arb_ready;

  reg                      axis_c2h_tvalid;
  reg              [511:0] axis_c2h_tdata;
  reg                      axis_c2h_tlast;
  reg               [15:0] axis_c2h_tuser_size;
  reg               [10:0] axis_c2h_tuser_qid;
  wire                     axis_c2h_tready;

  wire                     crc32_en;
  wire             [511:0] crc32_data;
  wire              [31:0] crc32_out;

  wire              [56:0] c2h_ecc_data;
  wire               [6:0] c2h_ecc;

  reg               [15:0] pkt_pld_id;

  // 43b FIFO data: 11b qid + 16b pkt_id + 16b size
  wire                     cpl_fifo_wr_en;
  wire              [42:0] cpl_fifo_din;
  wire                     cpl_fifo_rd_en;
  wire              [42:0] cpl_fifo_dout;
  wire                     cpl_fifo_empty;
  wire                     cpl_fifo_full;

  generate for (genvar i = 0; i < NUM_PHYS_FUNC; i += 1) begin
    always @(posedge axis_aclk) begin
      if (~axil_aresetn) begin
        processing[i] <= 1'b0;
      end
      else if (~processing[i] && s_axis_c2h_tvalid[i]) begin
        processing[i] <= ~(s_axis_c2h_tlast[i] && s_axis_c2h_tready[i]);
      end
      else if (processing[i] && s_axis_c2h_tvalid[i] && s_axis_c2h_tlast[i] && s_axis_c2h_tready[i]) begin
        processing[i] <= 1'b0;
      end
    end

    assign arb_req[i]           = s_axis_c2h_tvalid[i] || processing[i];
    assign arb_fin[i]           = s_axis_c2h_tvalid[i] && s_axis_c2h_tlast[i] && s_axis_c2h_tready[i];
    assign s_axis_c2h_tready[i] = arb_grant[i];
  end
  endgenerate

  // 引擎端口（下标 NUM_PHYS_FUNC）接入仲裁器
  localparam int ENG_IDX = NUM_PHYS_FUNC;

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      processing[ENG_IDX] <= 1'b0;
    end
    else if (~processing[ENG_IDX] && s_axis_eng_c2h_tvalid) begin
      processing[ENG_IDX] <= ~(s_axis_eng_c2h_tlast && s_axis_eng_c2h_tready);
    end
    else if (processing[ENG_IDX] && s_axis_eng_c2h_tvalid && s_axis_eng_c2h_tlast && s_axis_eng_c2h_tready) begin
      processing[ENG_IDX] <= 1'b0;
    end
  end

  assign arb_req[ENG_IDX]       = s_axis_eng_c2h_tvalid || processing[ENG_IDX];
  assign arb_fin[ENG_IDX]       = s_axis_eng_c2h_tvalid && s_axis_eng_c2h_tlast && s_axis_eng_c2h_tready;
  assign s_axis_eng_c2h_tready  = arb_grant[ENG_IDX];

  assign arb_ready = axis_c2h_tready && ~cpl_fifo_full;

  rr_arbiter #(
    .N (NUM_ARB)
  ) arb_inst (
    .req   (arb_req),
    .fin   (arb_fin),
    .grant (arb_grant),
    .ready (arb_ready),
    .clk   (axis_aclk),
    .rstn  (axil_aresetn)
  );

  always @(*) begin
    axis_c2h_tvalid     = 1'b0;
    axis_c2h_tdata      = 0;
    axis_c2h_tlast      = 1'b0;
    axis_c2h_tuser_size = 0;
    axis_c2h_tuser_qid  = 0;

    // 先检查引擎端口（ENG_IDX），再检查 PF 端口
    if (arb_grant[ENG_IDX]) begin
      axis_c2h_tvalid     = s_axis_eng_c2h_tvalid;
      axis_c2h_tdata      = s_axis_eng_c2h_tdata;
      axis_c2h_tlast      = s_axis_eng_c2h_tlast;
      axis_c2h_tuser_size = s_axis_eng_c2h_tuser_size;
      axis_c2h_tuser_qid  = s_axis_eng_c2h_tuser_qid;
    end
    else begin
      for (int i = 0; i < NUM_PHYS_FUNC; i += 1) begin
        if (arb_grant[i]) begin
          axis_c2h_tvalid     = s_axis_c2h_tvalid[i];
          axis_c2h_tdata      = s_axis_c2h_tdata[`getvec(512, i)];
          axis_c2h_tlast      = s_axis_c2h_tlast[i];
          axis_c2h_tuser_size = s_axis_c2h_tuser_size[`getvec(16, i)];
          axis_c2h_tuser_qid  = s_axis_c2h_tuser_qid[`getvec(11, i)];
          break;
        end
      end
    end
  end

  axi_stream_register_slice #(
    .TDATA_W (512),
    .TUSER_W (16 + 11),
    .MODE    ("forward")
  ) slice_inst (
    .s_axis_tvalid (axis_c2h_tvalid),
    .s_axis_tdata  (axis_c2h_tdata),
    .s_axis_tkeep  ({64{1'b1}}),
    .s_axis_tlast  (axis_c2h_tlast),
    .s_axis_tid    (0),
    .s_axis_tdest  (0),
    .s_axis_tuser  ({axis_c2h_tuser_size, axis_c2h_tuser_qid}),
    .s_axis_tready (axis_c2h_tready),

    .m_axis_tvalid (m_axis_qdma_c2h_tvalid),
    .m_axis_tdata  (m_axis_qdma_c2h_tdata),
    .m_axis_tkeep  (),
    .m_axis_tlast  (m_axis_qdma_c2h_tlast),
    .m_axis_tid    (),
    .m_axis_tdest  (),
    .m_axis_tuser  ({m_axis_qdma_c2h_ctrl_len, m_axis_qdma_c2h_ctrl_qid}),
    .m_axis_tready (m_axis_qdma_c2h_tready),

    .aclk          (axis_aclk),
    .aresetn       (axil_aresetn)
  );

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      m_axis_qdma_c2h_mty <= 0;
    end
    else if (axis_c2h_tvalid && axis_c2h_tready) begin
       m_axis_qdma_c2h_mty <= (axis_c2h_tlast) ? (axis_c2h_tuser_size[5:0] == 0) ? 0 : (64 - axis_c2h_tuser_size[5:0]) : 0;
    end
  end

  assign m_axis_qdma_c2h_tcrc          = crc32_out;
  assign m_axis_qdma_c2h_ctrl_marker   = 1'b0;
  assign m_axis_qdma_c2h_ctrl_port_id  = 0;
  assign m_axis_qdma_c2h_ctrl_has_cmpt = 1'b1;
  assign m_axis_qdma_c2h_ctrl_ecc      = c2h_ecc;

  assign crc32_en   = axis_c2h_tvalid && axis_c2h_tready;
  assign crc32_data = axis_c2h_tdata;

  crc32 crc32_inst (
    .crc_en  (crc32_en),
    .data_in (crc32_data),
    .crc_out (crc32_out),
    .clk     (axis_aclk),
    .rst     (~axil_aresetn)
  );

  assign c2h_ecc_data[56:33] = 24'h0; // reserved
  assign c2h_ecc_data[32]    = 1'b1;  // c2h_ctrl_has_cmpt
  assign c2h_ecc_data[31]    = 1'b0;  // c2h_ctrl_marker
  assign c2h_ecc_data[30:28] = 3'h0;  // c2h_ctrl_port_id
  assign c2h_ecc_data[27]    = 1'b0;  // reserved
  assign c2h_ecc_data[26:16] = axis_c2h_tuser_qid;
  assign c2h_ecc_data[15:0]  = axis_c2h_tuser_size;

  qdma_subsystem_c2h_ecc ecc_inst (
    .ecc_data_in     (c2h_ecc_data),
    .ecc_data_out    (),
    .ecc_chkbits_out (c2h_ecc),

    .ecc_clk         (axis_aclk),
    .ecc_clken       (1'b1),
    .ecc_reset       (~axil_aresetn)
  );

  // Note that packet ID is only incremented when the packet has actually been
  // received by QDMA.  Thus it samples the "m_axis_*" signals.
  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      pkt_pld_id <= 0;
    end
    else if (m_axis_qdma_c2h_tvalid && m_axis_qdma_c2h_tlast && m_axis_qdma_c2h_tready) begin
      pkt_pld_id <= pkt_pld_id + 1;
    end
  end

  // This FIFO stores completion information, including packet length, packet ID
  // and queue ID.  When the FIFO becomes nearly full, the arbitration is paused.
  xpm_fifo_sync #(
    .DOUT_RESET_VALUE    ("0"),
    .ECC_MODE            ("no_ecc"),
    .FIFO_MEMORY_TYPE    ("auto"),
    .FIFO_READ_LATENCY   (1),
    .FIFO_WRITE_DEPTH    (1024),
    .READ_DATA_WIDTH     (43), // {qid, pkt_id, size}
    .READ_MODE           ("fwft"),
    .WRITE_DATA_WIDTH    (43),
    .PROG_FULL_THRESH    (1024-5) // Note that there is a one cycle delay along the datapath due to the 
		                 // AXI register slice instantiated above.  The prog_full here is 
		                 // used instead to provide necessary early reaction time in case this
		                 // fifo nears full.  DEPTH-5 is specied for the prog_full threshold 
		                 // based on the values that are allowed when using FWFT mode of xpm_fifo_sync.
  ) cpl_fifo_inst (
    .wr_en         (cpl_fifo_wr_en),
    .din           (cpl_fifo_din),
    .wr_ack        (),
    .rd_en         (cpl_fifo_rd_en),
    .data_valid    (),
    .dout          (cpl_fifo_dout),

    .wr_data_count (),
    .rd_data_count (),

    .empty         (cpl_fifo_empty),
    .full          (), // Moved to prog_full (see note above)
    .almost_empty  (),
    .almost_full   (),
    .overflow      (),
    .underflow     (),
    .prog_empty    (),
    .prog_full     (cpl_fifo_full),
    .sleep         (1'b0),

    .sbiterr       (),
    .dbiterr       (),
    .injectsbiterr (1'b0),
    .injectdbiterr (1'b0),

    .wr_clk        (axis_aclk),
    .rst           (~axil_aresetn),
    .rd_rst_busy   (),
    .wr_rst_busy   ()
  );

  assign cpl_fifo_wr_en = m_axis_qdma_c2h_tvalid && m_axis_qdma_c2h_tlast && m_axis_qdma_c2h_tready;
  assign cpl_fifo_din   = {m_axis_qdma_c2h_ctrl_qid, 16'(pkt_pld_id + 1), m_axis_qdma_c2h_ctrl_len};
  assign cpl_fifo_rd_en = m_axis_qdma_cpl_tvalid && m_axis_qdma_cpl_tready;
  
    always @(posedge axis_aclk) begin
    if (~axil_aresetn)
      cpl_fifo_wr_en_cnt <= 0;
	else if (cpl_fifo_wr_en)
	  cpl_fifo_wr_en_cnt <= cpl_fifo_wr_en_cnt + 1;
	end
	
	
	always @(posedge axis_aclk) begin
    if (~axil_aresetn)
      cpl_fifo_rd_en_cnt <= 0;
	else if (cpl_fifo_rd_en)
	  cpl_fifo_rd_en_cnt<= cpl_fifo_rd_en_cnt + 1;
	end
  

  assign m_axis_qdma_cpl_tvalid               = ~cpl_fifo_empty;
  assign m_axis_qdma_cpl_tdata[511:256]       = 0;
  assign m_axis_qdma_cpl_tdata[255:128]       = 0;
  assign m_axis_qdma_cpl_tdata[127:64]        = 0;
  assign m_axis_qdma_cpl_tdata[63:32]         = cpl_fifo_dout[31:0];
  assign m_axis_qdma_cpl_tdata[31:27]         = 0;
  assign m_axis_qdma_cpl_tdata[26:16]         = cpl_fifo_dout[42:32];
  assign m_axis_qdma_cpl_tdata[15:0]          = 0;

  assign m_axis_qdma_cpl_ctrl_no_wrb_marker   = 1'b0;
  assign m_axis_qdma_cpl_ctrl_col_idx         = 0;
  assign m_axis_qdma_cpl_ctrl_err_idx         = 0;
  assign m_axis_qdma_cpl_ctrl_qid             = cpl_fifo_dout[42:32];
  assign m_axis_qdma_cpl_ctrl_marker          = 1'b0;
  assign m_axis_qdma_cpl_ctrl_cmpt_type       = 2'b11;  //regular mode
  assign m_axis_qdma_cpl_ctrl_user_trig       = 1'b0;
  assign m_axis_qdma_cpl_ctrl_port_id         = 0;
  assign m_axis_qdma_cpl_size                 = 2'b00; // 8B completion packet
  assign m_axis_qdma_cpl_ctrl_wait_pld_pkt_id = cpl_fifo_dout[31:16];
  generate for (genvar i = 0; i < 16; i = i + 1) begin
    assign m_axis_qdma_cpl_dpar[i] = ~(^m_axis_qdma_cpl_tdata[(i*32) +: 32]);
  end
  endgenerate

  // C2H status update
  assign c2h_status_valid = axis_c2h_tvalid && axis_c2h_tlast && axis_c2h_tready;
  assign c2h_status_bytes = axis_c2h_tuser_size;
  always @(*) begin
    c2h_status_func_id = 2'd0;
    if (arb_grant[ENG_IDX]) begin
      c2h_status_func_id = 2'd0;   // 引擎包计入 PF0（引擎没有独立 PF，沿用 PF0 计数）
    end
    else begin
      for (int i = 0; i < NUM_PHYS_FUNC; i += 1) begin
        if (arb_grant[i]) begin
          c2h_status_func_id = i;
          break;
        end
      end
    end
  end

  // ===== C2H 仲裁器诊断计数器（2026-12-09）=====
  // dbg_arb_state 是实时快照（不做跨时钟处理）：软件读 BAR2 时看到的就是当前值。
  //   高 → 低  ：{cpl_fifo_full, cpl_fifo_empty,
  //              m_axis_qdma_c2h_tready, m_axis_qdma_c2h_tvalid,
  //              m_axis_qdma_cpl_tready, m_axis_qdma_cpl_tvalid, arb_ready,
  //              arb_grant[NUM_ARB], arb_req[NUM_ARB], processing[NUM_ARB],
  //              axis_c2h_tvalid, s_axis_c2h_tvalid[NUM_PHYS_FUNC]}
  // cpl_fifo_full 来自 PROG_FULL(1024-5)：一旦常 1，arb_ready 恒 0、所有 grant 冻结，
  // 正是「包停在 cpl_fifo 之前、QDMA 再也收不到」的形态。
  localparam int ARB_ST_W = 7 + 3*NUM_ARB + 1 + NUM_PHYS_FUNC;  // 单比特 7 + 三组 NUM_ARB + axis_c2h_tvalid + s_axis_c2h_tvalid[NUM_PHYS_FUNC]

  assign dbg_arb_state = {{(32-ARB_ST_W){1'b0}},
                          cpl_fifo_full,
                          cpl_fifo_empty,
                          m_axis_qdma_c2h_tready,
                          m_axis_qdma_c2h_tvalid,
                          m_axis_qdma_cpl_tready,
                          m_axis_qdma_cpl_tvalid,
                          arb_ready,
                          arb_grant,
                          arb_req,
                          processing,
                          axis_c2h_tvalid,
                          s_axis_c2h_tvalid};

  // 全停：有请求但 ready 一直为低（cpl_fifo 满或 QDMA 不收），按周期累加
  always @(posedge axis_aclk) begin
    if (~axil_aresetn || dbg_clr)
      dbg_arb_full_stall <= 64'd0;
    else if (|arb_req && ~arb_ready)
      dbg_arb_full_stall <= dbg_arb_full_stall + 64'd1;
  end

  // 每个 PF 端口真正握手（tvalid & grant）的拍数。NUM_PHYS_FUNC 可能为 1，
  // 所以 PF1 的计数在 generate 里按参数裁剪，避免越界选位。
  always @(posedge axis_aclk) begin
    if (~axil_aresetn || dbg_clr)
      dbg_arb_grant_cnt0 <= 64'd0;
    else if (s_axis_c2h_tvalid[0] && s_axis_c2h_tready[0])
      dbg_arb_grant_cnt0 <= dbg_arb_grant_cnt0 + 64'd1;
  end

  generate if (NUM_PHYS_FUNC > 1) begin
    always @(posedge axis_aclk) begin
      if (~axil_aresetn || dbg_clr)
        dbg_arb_grant_cnt1 <= 64'd0;
      else if (s_axis_c2h_tvalid[1] && s_axis_c2h_tready[1])
        dbg_arb_grant_cnt1 <= dbg_arb_grant_cnt1 + 64'd1;
    end
  end
  else begin
    always @(*) dbg_arb_grant_cnt1 = 64'd0;
  end
  endgenerate

endmodule: qdma_subsystem_c2h
