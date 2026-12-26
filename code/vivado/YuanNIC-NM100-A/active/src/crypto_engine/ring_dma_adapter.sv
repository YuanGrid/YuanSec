// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// ring_dma_adapter：ring_controller 的通用主机内存读写握手 ↔ QDMA descriptor bypass（S1-2 / S4）。
//
// 上游（ring_controller / 以后的数据搬运器）只看到两个抽象操作：
//   - 读：rd_vld/rd_rdy/rd_addr/rd_len，数据从 rd_rsp_* 流式回来（512 位一拍，last 结束）；
//   - 写：wr_vld/wr_rdy/wr_addr/wr_len/wr_data，一次最多 32 字节（一个 256 位数据）。
// 下游是 QDMA IP 两组功能完全不同的 bypass 接口（PG302 v5.1 Table 71 / Table 73）：
//
//   H2C（读）：把 {addr, len, qid, func, ...} 送进 h2c_byp_in_st_*（vld/rdy 握手），
//      QDMA 自己去读主机内存，数据从 H2C AXI-Stream 出来；qid[8]=1 的包由
//      qdma_subsystem_h2c 分流到 m_axis_eng_h2c_*（见 qdma_subsystem/AGENTS.md）。
//   C2H（写）：没有长度字段——长度由 C2H 数据流 s_axis_c2h_ctrl_len（本工程由
//      queue_receive 从 s_axis_eng_c2h_tuser_size 生成）给出；地址在 h2c 的
//      c2h_byp_in_st_csh_*（vld/rdy 握手）。描述符和数据流的先后 PG302 明确说
//      「No sequence is required」，这里按「先描述符握手、再送一拍数据」的最保守顺序。
//
// 本模块只做协议翻译 + 单笔串行化（一次只允许一笔读 / 一笔写在途），不解释环语义；
// 越界检查在 ring_controller（ring_fetch）里完成，越界描述符不会走到这里。
// 因为一次只有一笔在途，H2C 数据流不需要按地址/tag 配对，直接透传给上游。
//
// 字段取值（PG302 v5.1）：
//   h2c_byp_in_st_sop/eop  = 1（一个描述符就是一次完整 DMA 传输）
//   h2c_byp_in_st_mrkr_req = 0（不需要 marker 响应）
//   h2c_byp_in_st_no_dma   = 0
//   h2c_byp_in_st_error    = 0
//   h2c_byp_in_st_sdi      = 0（本工程不用 QDMA 的 H2C 状态描述符 / 中断；见 AGENTS.md 待确认项）
//   h2c_byp_in_st_cidx     = 0（同上：不走 QDMA 状态写回；见 AGENTS.md 待确认项）
//   c2h_byp_in_st_csh_error = 0
//   c2h_byp_in_st_csh_pfch_tag = cfg_pfch_tag（简单旁路模式从 MDMA_C2H_PFCH_BYP_TAG 0x140C 取）
//   qid / func / port_id 由 cfg_* 端口给（预留给引擎的 qid 段 qid[8]=1；func 0 = PF0）
//
// 时钟域：所有端口都在同一个 clk 域。接进 shell_top 时它跑在 eng_clk（sys_clk_250），
// 而 QDMA bypass 端口在 QDMA 的 axis_aclk（250MHz，与 sys_clk_250 异步）；顶层需要加
// CDC（请求 / 数据流各一路，读和写要各自保序），或把适配器放到 axis_aclk 域。见 AGENTS.md。
`default_nettype none
module ring_dma_adapter (
  input  wire          clk,
  input  wire          rst,               // 同步、高有效

  // ---------------------------------------------------------------- 上游：主机内存读（64B 描述符）
  input  wire          rd_vld,
  output logic         rd_rdy,
  input  wire  [63:0]  rd_addr,
  input  wire  [15:0]  rd_len,

  output logic         rd_rsp_vld,
  input  wire          rd_rsp_rdy,
  output logic [511:0] rd_rsp_data,
  output logic         rd_rsp_last,

  // ---------------------------------------------------------------- 上游：主机内存写（16B 完成记录）
  input  wire          wr_vld,
  output logic         wr_rdy,
  input  wire  [63:0]  wr_addr,
  input  wire  [15:0]  wr_len,
  input  wire [255:0]  wr_data,

  // ---------------------------------------------------------------- 静态配置（QDMA bypass 字段）
  input  wire  [10:0]  cfg_qid,           // 预留 qid，qid[8]=1（256..511）
  input  wire   [7:0]  cfg_func,          // PCIe function（PF0 = 0）
  input  wire   [2:0]  cfg_port_id,       // QDMA port ID（0）
  input  wire   [6:0]  cfg_pfch_tag,      // C2H 简单旁路的 prefetch tag（BAR0 0x140C）

  // ---------------------------------------------------------------- QDMA H2C descriptor bypass 输入
  output logic         h2c_byp_in_st_vld,
  input  wire          h2c_byp_in_st_rdy,
  output logic  [63:0] h2c_byp_in_st_addr,
  output logic  [15:0] h2c_byp_in_st_len,
  output logic         h2c_byp_in_st_sop,
  output logic         h2c_byp_in_st_eop,
  output logic         h2c_byp_in_st_sdi,
  output logic         h2c_byp_in_st_mrkr_req,
  output logic   [2:0] h2c_byp_in_st_port_id,
  output logic  [10:0] h2c_byp_in_st_qid,
  output logic         h2c_byp_in_st_error,
  output logic   [7:0] h2c_byp_in_st_func,
  output logic  [15:0] h2c_byp_in_st_cidx,
  output logic         h2c_byp_in_st_no_dma,

  // ---------------------------------------------------------------- QDMA H2C 数据流输出（qid[8]=1 分流）
  input  wire          m_axis_eng_h2c_tvalid,
  input  wire  [511:0] m_axis_eng_h2c_tdata,
  input  wire          m_axis_eng_h2c_tlast,
  /* verilator lint_off UNUSEDSIGNAL */   // 长度以 rd_len / tlast 为准，tuser_size 不参与配对
  input  wire   [15:0] m_axis_eng_h2c_tuser_size,
  /* verilator lint_on UNUSEDSIGNAL */
  input  wire  [10:0]  m_axis_eng_h2c_tuser_qid,
  output logic         m_axis_eng_h2c_tready,

  // ---------------------------------------------------------------- QDMA C2H bypass 描述符输入
  output logic         c2h_byp_in_st_csh_vld,
  input  wire          c2h_byp_in_st_csh_rdy,
  output logic  [63:0] c2h_byp_in_st_csh_addr,
  output logic   [2:0] c2h_byp_in_st_csh_port_id,
  output logic  [10:0] c2h_byp_in_st_csh_qid,
  output logic         c2h_byp_in_st_csh_error,
  output logic   [7:0] c2h_byp_in_st_csh_func,
  output logic   [6:0] c2h_byp_in_st_csh_pfch_tag,

  // ---------------------------------------------------------------- QDMA C2H 数据流输入
  output logic         s_axis_eng_c2h_tvalid,
  input  wire          s_axis_eng_c2h_tready,
  output logic [511:0] s_axis_eng_c2h_tdata,
  output logic         s_axis_eng_c2h_tlast,
  output logic  [15:0] s_axis_eng_c2h_tuser_size,
  output logic  [10:0] s_axis_eng_c2h_tuser_qid
);

  // ================================================================ 读通路
  // 一次只允许一笔读在途：rd_vld && rd_rdy 收到请求后，先和 QDMA 握手 bypass 描述符，
  // 再等 m_axis_eng_h2c 的数据拍，tlast 握手后回到空闲。
  typedef enum logic [1:0] {R_IDLE, R_REQ, R_RSP} r_st_t;
  r_st_t r_st;

  logic [63:0] r_addr_q;
  logic [15:0] r_len_q;

  assign rd_rdy = (r_st == R_IDLE);

  // 读响应直接透传 QDMA 的 H2C 数据流：我们的 tready 只看上游 rd_rsp_rdy，
  // 上游没准备好就反压 QDMA（数据由 QDMA 保持），不会丢拍。
  assign rd_rsp_vld            = (r_st == R_RSP) && m_axis_eng_h2c_tvalid;
  assign rd_rsp_data           = (r_st == R_RSP) ? m_axis_eng_h2c_tdata : 512'd0;
  assign rd_rsp_last           = (r_st == R_RSP) && m_axis_eng_h2c_tlast;
  assign m_axis_eng_h2c_tready = (r_st == R_RSP) && rd_rsp_rdy;

  always_ff @(posedge clk) begin
    if (rst) begin
      r_st                     <= R_IDLE;
      r_addr_q                 <= 64'd0;
      r_len_q                  <= 16'd0;
      h2c_byp_in_st_vld        <= 1'b0;
      h2c_byp_in_st_addr       <= 64'd0;
      h2c_byp_in_st_len        <= 16'd0;
      h2c_byp_in_st_sop        <= 1'b0;
      h2c_byp_in_st_eop        <= 1'b0;
      h2c_byp_in_st_sdi        <= 1'b0;
      h2c_byp_in_st_mrkr_req   <= 1'b0;
      h2c_byp_in_st_port_id    <= 3'd0;
      h2c_byp_in_st_qid        <= 11'd0;
      h2c_byp_in_st_error      <= 1'b0;
      h2c_byp_in_st_func       <= 8'd0;
      h2c_byp_in_st_cidx       <= 16'd0;
      h2c_byp_in_st_no_dma     <= 1'b0;
    end else begin
      case (r_st)
        R_IDLE: begin
          if (rd_vld) begin
            r_addr_q              <= rd_addr;
            r_len_q               <= rd_len;
            h2c_byp_in_st_addr    <= rd_addr;
            h2c_byp_in_st_len     <= rd_len;
            h2c_byp_in_st_sop     <= 1'b1;
            h2c_byp_in_st_eop     <= 1'b1;
            h2c_byp_in_st_sdi     <= 1'b0;
            h2c_byp_in_st_mrkr_req<= 1'b0;
            h2c_byp_in_st_port_id <= cfg_port_id;
            h2c_byp_in_st_qid     <= cfg_qid;
            h2c_byp_in_st_error   <= 1'b0;
            h2c_byp_in_st_func    <= cfg_func;
            h2c_byp_in_st_cidx    <= 16'd0;
            h2c_byp_in_st_no_dma  <= 1'b0;
            h2c_byp_in_st_vld     <= 1'b1;
            r_st                  <= R_REQ;
          end
        end

        R_REQ: begin
          if (h2c_byp_in_st_rdy) begin
            h2c_byp_in_st_vld <= 1'b0;
            r_st              <= R_RSP;
          end
        end

        R_RSP: begin
          if (rd_rsp_vld && rd_rsp_rdy && rd_rsp_last)
            r_st <= R_IDLE;
        end

        default: r_st <= R_IDLE;
      endcase
    end
  end

  // ================================================================ 写通路
  // 一次 16B 写 = 1 个 C2H bypass 描述符（只有地址） + 1 拍 512 位数据流（低 128 位有效，
  // tuser_size = 16）。先等描述符握手，再送数据拍，两者都完成才回 wr_rdy 给上游。
  typedef enum logic [1:0] {W_IDLE, W_DESC, W_DATA} w_st_t;
  w_st_t w_st;

  assign wr_rdy = (w_st == W_IDLE);

  always_ff @(posedge clk) begin
    if (rst) begin
      w_st                        <= W_IDLE;
      c2h_byp_in_st_csh_vld       <= 1'b0;
      c2h_byp_in_st_csh_addr      <= 64'd0;
      c2h_byp_in_st_csh_port_id   <= 3'd0;
      c2h_byp_in_st_csh_qid       <= 11'd0;
      c2h_byp_in_st_csh_error     <= 1'b0;
      c2h_byp_in_st_csh_func      <= 8'd0;
      c2h_byp_in_st_csh_pfch_tag  <= 7'd0;
      s_axis_eng_c2h_tvalid       <= 1'b0;
      s_axis_eng_c2h_tdata        <= 512'd0;
      s_axis_eng_c2h_tlast        <= 1'b0;
      s_axis_eng_c2h_tuser_size   <= 16'd0;
      s_axis_eng_c2h_tuser_qid    <= 11'd0;
    end else begin
      case (w_st)
        W_IDLE: begin
          if (wr_vld) begin
            c2h_byp_in_st_csh_addr      <= wr_addr;
            c2h_byp_in_st_csh_port_id   <= cfg_port_id;
            c2h_byp_in_st_csh_qid       <= cfg_qid;
            c2h_byp_in_st_csh_error     <= 1'b0;
            c2h_byp_in_st_csh_func      <= cfg_func;
            c2h_byp_in_st_csh_pfch_tag  <= cfg_pfch_tag;
            c2h_byp_in_st_csh_vld       <= 1'b1;
            // 数据拍先备好（在描述符握手期间保持稳定），握手后再拉 valid
            s_axis_eng_c2h_tdata        <= {256'd0, wr_data};
            s_axis_eng_c2h_tlast        <= 1'b1;
            s_axis_eng_c2h_tuser_size   <= wr_len;
            s_axis_eng_c2h_tuser_qid    <= cfg_qid;
            w_st                        <= W_DESC;
          end
        end

        W_DESC: begin
          if (c2h_byp_in_st_csh_rdy) begin
            c2h_byp_in_st_csh_vld <= 1'b0;
            s_axis_eng_c2h_tvalid <= 1'b1;
            w_st                  <= W_DATA;
          end
        end

        W_DATA: begin
          if (s_axis_eng_c2h_tready) begin
            s_axis_eng_c2h_tvalid <= 1'b0;
            s_axis_eng_c2h_tlast  <= 1'b0;
            w_st                  <= W_IDLE;
          end
        end

        default: w_st <= W_IDLE;
      endcase
    end
  end

  // 调试 / 未用位防 lint：r_addr_q / r_len_q 只用于保持上下文；数据流的 tuser_size / qid
  // 不参与配对（一次只有一笔读在途）。
  /* verilator lint_off UNUSEDSIGNAL */
  wire _unused_ok = &{1'b0, r_addr_q, r_len_q,
                      m_axis_eng_h2c_tuser_size, m_axis_eng_h2c_tuser_qid};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule: ring_dma_adapter

`resetall
