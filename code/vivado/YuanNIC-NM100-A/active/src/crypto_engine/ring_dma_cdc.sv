// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// ring_dma_cdc：ring_dma_adapter 的 QDMA 侧（eng_clk = sys_clk_250 域）与 QDMA 子系统
// （axis_aclk 250MHz 域，两个时钟异步）之间的跨时钟桥（S4，2026-12-25）。
//
// 跨域的 6 组信号：
//   1. H2C bypass 读请求（vld + 字段，eng → axis）：适配器在 vld 拉高期间保持字段不变直到收到
//      rdy；这里把 vld 两级同步到 axis 域，axis 侧状态机再拉 vld 给 QDMA，等 QDMA rdy 后回 ack
//      （两级同步回 eng 域作为适配器的 rdy）。字段是四相握手期间的准静态总线，直接跨域。
//   2. C2H bypass 写描述符请求（同上，eng → axis）。
//   3. H2C 读数据流（512b AXIS，axis → eng）：xpm_fifo_async（FWFT），QDMA 侧 tready = !full。
//   4. C2H 写数据流（512b AXIS，eng → axis）：xpm_fifo_async（FWFT），适配器侧 tready = !full。
//
// 一次只有一笔读 / 一笔写在途（ring_dma_adapter 保证），FIFO 深度 16 足够隐藏跨域延迟；
// 以后接入载荷搬运器（多拍 8KB）也不用改接口。
// 复位用上电异步复位 rst_n，在两个域各自两级同步后释放；FIFO 用 ~rst_n（XPM 内部同步释放）。
`default_nettype none
module ring_dma_cdc (
  input  wire          eng_clk,
  input  wire          axis_clk,
  input  wire          rst_n,             // 上电复位，异步、低有效（= powerup_rstn）

  // ---------------------------------------------------------------- eng 域（→ ring_dma_adapter）
  input  wire          e_h2c_byp_in_st_vld,
  output logic         e_h2c_byp_in_st_rdy,
  input  wire  [63:0]  e_h2c_byp_in_st_addr,
  input  wire  [15:0]  e_h2c_byp_in_st_len,
  input  wire          e_h2c_byp_in_st_sop,
  input  wire          e_h2c_byp_in_st_eop,
  input  wire          e_h2c_byp_in_st_sdi,
  input  wire          e_h2c_byp_in_st_mrkr_req,
  input  wire   [2:0]  e_h2c_byp_in_st_port_id,
  input  wire  [10:0]  e_h2c_byp_in_st_qid,
  input  wire          e_h2c_byp_in_st_error,
  input  wire   [7:0]  e_h2c_byp_in_st_func,
  input  wire  [15:0]  e_h2c_byp_in_st_cidx,
  input  wire          e_h2c_byp_in_st_no_dma,

  input  wire          e_m_axis_eng_h2c_tready,
  output logic         e_m_axis_eng_h2c_tvalid,
  output logic [511:0] e_m_axis_eng_h2c_tdata,
  output logic         e_m_axis_eng_h2c_tlast,
  output logic  [15:0] e_m_axis_eng_h2c_tuser_size,
  output logic  [10:0] e_m_axis_eng_h2c_tuser_qid,

  input  wire          e_c2h_byp_in_st_csh_vld,
  output logic         e_c2h_byp_in_st_csh_rdy,
  input  wire  [63:0]  e_c2h_byp_in_st_csh_addr,
  input  wire   [2:0]  e_c2h_byp_in_st_csh_port_id,
  input  wire  [10:0]  e_c2h_byp_in_st_csh_qid,
  input  wire          e_c2h_byp_in_st_csh_error,
  input  wire   [7:0]  e_c2h_byp_in_st_csh_func,
  input  wire   [6:0]  e_c2h_byp_in_st_csh_pfch_tag,

  input  wire          e_s_axis_eng_c2h_tvalid,
  output logic         e_s_axis_eng_c2h_tready,
  input  wire  [511:0] e_s_axis_eng_c2h_tdata,
  input  wire          e_s_axis_eng_c2h_tlast,
  input  wire  [15:0]  e_s_axis_eng_c2h_tuser_size,
  input  wire  [10:0]  e_s_axis_eng_c2h_tuser_qid,

  // ---------------------------------------------------------------- axis 域（→ qdma_subsystem / QDMA IP）
  output logic         q_h2c_byp_in_st_vld,
  input  wire          q_h2c_byp_in_st_rdy,
  output logic  [63:0] q_h2c_byp_in_st_addr,
  output logic  [15:0] q_h2c_byp_in_st_len,
  output logic         q_h2c_byp_in_st_sop,
  output logic         q_h2c_byp_in_st_eop,
  output logic         q_h2c_byp_in_st_sdi,
  output logic         q_h2c_byp_in_st_mrkr_req,
  output logic   [2:0] q_h2c_byp_in_st_port_id,
  output logic  [10:0] q_h2c_byp_in_st_qid,
  output logic         q_h2c_byp_in_st_error,
  output logic   [7:0] q_h2c_byp_in_st_func,
  output logic  [15:0] q_h2c_byp_in_st_cidx,
  output logic         q_h2c_byp_in_st_no_dma,

  output logic         q_m_axis_eng_h2c_tready,
  input  wire          q_m_axis_eng_h2c_tvalid,
  input  wire  [511:0] q_m_axis_eng_h2c_tdata,
  input  wire          q_m_axis_eng_h2c_tlast,
  input  wire   [15:0] q_m_axis_eng_h2c_tuser_size,
  input  wire   [10:0] q_m_axis_eng_h2c_tuser_qid,

  output logic         q_c2h_byp_in_st_csh_vld,
  input  wire          q_c2h_byp_in_st_csh_rdy,
  output logic  [63:0] q_c2h_byp_in_st_csh_addr,
  output logic   [2:0] q_c2h_byp_in_st_csh_port_id,
  output logic  [10:0] q_c2h_byp_in_st_csh_qid,
  output logic         q_c2h_byp_in_st_csh_error,
  output logic   [7:0] q_c2h_byp_in_st_csh_func,
  output logic   [6:0] q_c2h_byp_in_st_csh_pfch_tag,

  output logic         q_s_axis_eng_c2h_tvalid,
  input  wire          q_s_axis_eng_c2h_tready,
  output logic [511:0] q_s_axis_eng_c2h_tdata,
  output logic         q_s_axis_eng_c2h_tlast,
  output logic  [15:0] q_s_axis_eng_c2h_tuser_size,
  output logic  [10:0] q_s_axis_eng_c2h_tuser_qid
);

  // ================================================================ 复位同步
  reg [1:0] eng_rst_ff = 2'b00;
  reg [1:0] ax_rst_ff  = 2'b00;
  always @(posedge eng_clk or negedge rst_n) begin
    if (!rst_n) eng_rst_ff <= 2'b00;
    else        eng_rst_ff <= {eng_rst_ff[0], 1'b1};
  end
  always @(posedge axis_clk or negedge rst_n) begin
    if (!rst_n) ax_rst_ff <= 2'b00;
    else        ax_rst_ff <= {ax_rst_ff[0], 1'b1};
  end
  wire eng_rst = ~eng_rst_ff[1];
  wire ax_rst  = ~ax_rst_ff[1];

  // ================================================================ 请求握手 CDC（eng → axis）
  // 四相：eng 拉 vld → axis 同步后拉 q_vld → QDMA 给 rdy → axis 撤 q_vld、回 ack →
  // eng 同步 ack 后作为适配器的 rdy（适配器撤 vld、进下一状态）→ axis 看到 vld 落下后撤 ack。
  // 四相期间 eng 侧字段保持稳定（适配器保证），axis 侧组合直通。

  // ---- H2C bypass 读请求
  (* ASYNC_REG = "TRUE" *) reg [1:0] h2c_vld_sync;
  always @(posedge axis_clk) begin
    if (ax_rst) h2c_vld_sync <= 2'b00;
    else        h2c_vld_sync <= {h2c_vld_sync[0], e_h2c_byp_in_st_vld};
  end
  wire h2c_vld_s = h2c_vld_sync[1];

  localparam logic [1:0] ST_IDLE = 2'd0;
  localparam logic [1:0] ST_REQ  = 2'd1;
  localparam logic [1:0] ST_WAIT = 2'd2;
  logic [1:0] h2c_st;
  logic       q_h2c_vld_r, h2c_ack_ax;

  always @(posedge axis_clk) begin
    if (ax_rst) begin
      h2c_st       <= ST_IDLE;
      q_h2c_vld_r  <= 1'b0;
      h2c_ack_ax   <= 1'b0;
    end else begin
      case (h2c_st)
        ST_IDLE: if (h2c_vld_s) begin
          q_h2c_vld_r <= 1'b1;
          h2c_st      <= ST_REQ;
        end
        ST_REQ: if (q_h2c_byp_in_st_rdy) begin
          q_h2c_vld_r <= 1'b0;
          h2c_ack_ax  <= 1'b1;
          h2c_st      <= ST_WAIT;
        end
        ST_WAIT: if (!h2c_vld_s) begin
          h2c_ack_ax  <= 1'b0;
          h2c_st      <= ST_IDLE;
        end
        default: begin
          q_h2c_vld_r <= 1'b0;
          h2c_ack_ax  <= 1'b0;
          h2c_st      <= ST_IDLE;
        end
      endcase
    end
  end

  (* ASYNC_REG = "TRUE" *) reg [1:0] h2c_ack_sync;
  always @(posedge eng_clk) begin
    if (eng_rst) h2c_ack_sync <= 2'b00;
    else         h2c_ack_sync <= {h2c_ack_sync[0], h2c_ack_ax};
  end
  assign e_h2c_byp_in_st_rdy = h2c_ack_sync[1];

  assign q_h2c_byp_in_st_vld      = q_h2c_vld_r;
  assign q_h2c_byp_in_st_addr     = e_h2c_byp_in_st_addr;
  assign q_h2c_byp_in_st_len      = e_h2c_byp_in_st_len;
  assign q_h2c_byp_in_st_sop      = e_h2c_byp_in_st_sop;
  assign q_h2c_byp_in_st_eop      = e_h2c_byp_in_st_eop;
  assign q_h2c_byp_in_st_sdi      = e_h2c_byp_in_st_sdi;
  assign q_h2c_byp_in_st_mrkr_req = e_h2c_byp_in_st_mrkr_req;
  assign q_h2c_byp_in_st_port_id  = e_h2c_byp_in_st_port_id;
  assign q_h2c_byp_in_st_qid      = e_h2c_byp_in_st_qid;
  assign q_h2c_byp_in_st_error    = e_h2c_byp_in_st_error;
  assign q_h2c_byp_in_st_func     = e_h2c_byp_in_st_func;
  assign q_h2c_byp_in_st_cidx     = e_h2c_byp_in_st_cidx;
  assign q_h2c_byp_in_st_no_dma   = e_h2c_byp_in_st_no_dma;

  // ---- C2H bypass 写描述符
  (* ASYNC_REG = "TRUE" *) reg [1:0] c2h_vld_sync;
  always @(posedge axis_clk) begin
    if (ax_rst) c2h_vld_sync <= 2'b00;
    else        c2h_vld_sync <= {c2h_vld_sync[0], e_c2h_byp_in_st_csh_vld};
  end
  wire c2h_vld_s = c2h_vld_sync[1];

  logic [1:0] c2h_st;
  logic       q_c2h_vld_r, c2h_ack_ax;
  always @(posedge axis_clk) begin
    if (ax_rst) begin
      c2h_st      <= ST_IDLE;
      q_c2h_vld_r <= 1'b0;
      c2h_ack_ax  <= 1'b0;
    end else begin
      case (c2h_st)
        ST_IDLE: if (c2h_vld_s) begin
          q_c2h_vld_r <= 1'b1;
          c2h_st      <= ST_REQ;
        end
        ST_REQ: if (q_c2h_byp_in_st_csh_rdy) begin
          q_c2h_vld_r <= 1'b0;
          c2h_ack_ax  <= 1'b1;
          c2h_st      <= ST_WAIT;
        end
        ST_WAIT: if (!c2h_vld_s) begin
          c2h_ack_ax  <= 1'b0;
          c2h_st      <= ST_IDLE;
        end
        default: begin
          q_c2h_vld_r <= 1'b0;
          c2h_ack_ax  <= 1'b0;
          c2h_st      <= ST_IDLE;
        end
      endcase
    end
  end

  (* ASYNC_REG = "TRUE" *) reg [1:0] c2h_ack_sync;
  always @(posedge eng_clk) begin
    if (eng_rst) c2h_ack_sync <= 2'b00;
    else         c2h_ack_sync <= {c2h_ack_sync[0], c2h_ack_ax};
  end
  assign e_c2h_byp_in_st_csh_rdy = c2h_ack_sync[1];

  assign q_c2h_byp_in_st_csh_vld      = q_c2h_vld_r;
  assign q_c2h_byp_in_st_csh_addr     = e_c2h_byp_in_st_csh_addr;
  assign q_c2h_byp_in_st_csh_port_id  = e_c2h_byp_in_st_csh_port_id;
  assign q_c2h_byp_in_st_csh_qid      = e_c2h_byp_in_st_csh_qid;
  assign q_c2h_byp_in_st_csh_error    = e_c2h_byp_in_st_csh_error;
  assign q_c2h_byp_in_st_csh_func     = e_c2h_byp_in_st_csh_func;
  assign q_c2h_byp_in_st_csh_pfch_tag = e_c2h_byp_in_st_csh_pfch_tag;

  // ================================================================ 数据流 CDC（异步 FIFO，FWFT）
  // 打包宽度 540：{qid[10:0], tuser_size[15:0], tlast, tdata[511:0]}
  localparam int DW = 512 + 1 + 16 + 11;

  // ---- H2C 读数据：axis（QDMA）→ eng（适配器）
  wire         rd_fifo_empty, rd_fifo_full;
  wire [DW-1:0] rd_fifo_dout;
  wire         rd_fifo_wr_en = q_m_axis_eng_h2c_tvalid && q_m_axis_eng_h2c_tready;
  assign q_m_axis_eng_h2c_tready = !rd_fifo_full;
  assign e_m_axis_eng_h2c_tvalid = !rd_fifo_empty;
  wire         rd_fifo_rd_en = e_m_axis_eng_h2c_tvalid && e_m_axis_eng_h2c_tready;
  assign {e_m_axis_eng_h2c_tuser_qid, e_m_axis_eng_h2c_tuser_size,
          e_m_axis_eng_h2c_tlast, e_m_axis_eng_h2c_tdata} = rd_fifo_dout;

  xpm_fifo_async #(
    .FIFO_MEMORY_TYPE   ("auto"),
    .ECC_MODE           ("no_ecc"),
    .RELATED_CLOCKS     (0),
    .SIM_ASSERT_CHK     (0),
    .CASCADE_HEIGHT     (0),
    .FIFO_WRITE_DEPTH   (16),
    .WRITE_DATA_WIDTH   (DW),
    .WR_DATA_COUNT_WIDTH(1),
    .PROG_FULL_THRESH   (10),
    .FULL_RESET_VALUE   (0),
    .USE_ADV_FEATURES   ("0707"),
    .READ_MODE          ("fwft"),
    .FIFO_READ_LATENCY  (1),
    .READ_DATA_WIDTH    (DW),
    .RD_DATA_COUNT_WIDTH(1),
    .PROG_EMPTY_THRESH  (10),
    .DOUT_RESET_VALUE   ("0"),
    .CDC_SYNC_STAGES    (2),
    .WAKEUP_TIME        (0)
  ) h2c_rd_fifo_inst (
    .sleep          (1'b0),
    .rst            (~rst_n),
    .wr_clk         (axis_clk),
    .wr_en          (rd_fifo_wr_en),
    .din            ({q_m_axis_eng_h2c_tuser_qid, q_m_axis_eng_h2c_tuser_size,
                      q_m_axis_eng_h2c_tlast, q_m_axis_eng_h2c_tdata}),
    .full           (rd_fifo_full),
    .prog_full      (),
    .wr_data_count  (),
    .overflow       (),
    .wr_rst_busy    (),
    .almost_full    (),
    .wr_ack         (),
    .rd_clk         (eng_clk),
    .rd_en          (rd_fifo_rd_en),
    .dout           (rd_fifo_dout),
    .empty          (rd_fifo_empty),
    .prog_empty     (),
    .rd_data_count  (),
    .underflow      (),
    .rd_rst_busy    (),
    .almost_empty   (),
    .data_valid     (),
    .injectsbiterr  (1'b0),
    .injectdbiterr  (1'b0),
    .sbiterr        (),
    .dbiterr        ()
  );

  // ---- C2H 写数据：eng（适配器）→ axis（QDMA）
  wire         wr_fifo_empty, wr_fifo_full;
  wire [DW-1:0] wr_fifo_dout;
  assign e_s_axis_eng_c2h_tready = !wr_fifo_full;
  wire         wr_fifo_wr_en = e_s_axis_eng_c2h_tvalid && e_s_axis_eng_c2h_tready;
  assign q_s_axis_eng_c2h_tvalid = !wr_fifo_empty;
  wire         wr_fifo_rd_en = q_s_axis_eng_c2h_tvalid && q_s_axis_eng_c2h_tready;
  assign {q_s_axis_eng_c2h_tuser_qid, q_s_axis_eng_c2h_tuser_size,
          q_s_axis_eng_c2h_tlast, q_s_axis_eng_c2h_tdata} = wr_fifo_dout;

  xpm_fifo_async #(
    .FIFO_MEMORY_TYPE   ("auto"),
    .ECC_MODE           ("no_ecc"),
    .RELATED_CLOCKS     (0),
    .SIM_ASSERT_CHK     (0),
    .CASCADE_HEIGHT     (0),
    .FIFO_WRITE_DEPTH   (16),
    .WRITE_DATA_WIDTH   (DW),
    .WR_DATA_COUNT_WIDTH(1),
    .PROG_FULL_THRESH   (10),
    .FULL_RESET_VALUE   (0),
    .USE_ADV_FEATURES   ("0707"),
    .READ_MODE          ("fwft"),
    .FIFO_READ_LATENCY  (1),
    .READ_DATA_WIDTH    (DW),
    .RD_DATA_COUNT_WIDTH(1),
    .PROG_EMPTY_THRESH  (10),
    .DOUT_RESET_VALUE   ("0"),
    .CDC_SYNC_STAGES    (2),
    .WAKEUP_TIME        (0)
  ) c2h_wr_fifo_inst (
    .sleep          (1'b0),
    .rst            (~rst_n),
    .wr_clk         (eng_clk),
    .wr_en          (wr_fifo_wr_en),
    .din            ({e_s_axis_eng_c2h_tuser_qid, e_s_axis_eng_c2h_tuser_size,
                      e_s_axis_eng_c2h_tlast, e_s_axis_eng_c2h_tdata}),
    .full           (wr_fifo_full),
    .prog_full      (),
    .wr_data_count  (),
    .overflow       (),
    .wr_rst_busy    (),
    .almost_full    (),
    .wr_ack         (),
    .rd_clk         (axis_clk),
    .rd_en          (wr_fifo_rd_en),
    .dout           (wr_fifo_dout),
    .empty          (wr_fifo_empty),
    .prog_empty     (),
    .rd_data_count  (),
    .underflow      (),
    .rd_rst_busy    (),
    .almost_empty   (),
    .data_valid     (),
    .injectsbiterr  (1'b0),
    .injectdbiterr  (1'b0),
    .sbiterr        (),
    .dbiterr        ()
  );

endmodule: ring_dma_cdc

`resetall
