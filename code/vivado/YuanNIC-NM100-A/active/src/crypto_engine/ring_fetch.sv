// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// ring_fetch：取一个 64 字节描述符并做偏移 / 长度 / 算法检查（S1-2 环控制器的一部分）。
//
// 接法（为什么是「主机内存读」而不是 QDMA 内部模式）：环是一段驱动分配的 dma_alloc_coherent 内存，
// 请求环在环基址 + 0。描述符地址 = 环基址 + (序号 & (entries-1)) × 64，正好一个 512 位拍。
// QDMA 的 descriptor bypass（h2c_byp_in_st_*，PG302 v5.1 Table 71）允许用户逻辑直接送
// {addr, len, qid, func} 让 QDMA 去读主机内存、数据从 H2C AXI-Stream 出来——本模块的 rd_* 口就是
// 那个「一次 64 字节主机读」的抽象，具体的 QDMA 侧适配见 ring_dma_adapter.sv 和
// crypto_engine/AGENTS.md 的「环控制器」一节。
//
// 检查（错误码取自 code/pqc/include/device_request.h，优先级和 engine_lane 一致：操作 → 算法 → 长度）：
//   1  ERR_OPCODE    opcode[7:0] == 0（环库在提交时就拒绝 0，这里兜住绕过环库的写）
//   2  ERR_ALGORITHM opcode[15:8] 不在 capability 位图里（位 n = 支持算法号 n）
//   3  ERR_LENGTH    数据区越界：in_off / out_off 必须 ≥ data_off，且 off + len ≤ data_end
// 越界检查是进程隔离的唯一手段（本卡没有 PASID，所有进程共用一个设备地址空间，
// private/docs/FPGA加速研发计划.md §2.1 第 2 条）：检查不过就**不产生任何数据 DMA**，
// 上层直接写一条带错误码的完成记录。
//
// 时序：一笔取描述符 = 1 拍发起 + DMA 往返 + 3 拍校验（F_CHECK 算 33 位和、F_CMP 比较、
// F_ERR 出错误码）+ 等上层接收。2026-12-23 时序整改：原来校验在一拍内完成（两个 64 位加法 +
// 两个 64 位比较 + 128:1 的 capability 选路），250MHz 下不够；拆成流水后每拍只剩一层加法或比较。
// 地址 / 边界在 start 那拍锁存到本模块（rd_addr 等），上层不需要在 busy 期间一直保持配置。
//
// abort（环被 reset）：从任何状态都作废这一笔。请求还没被 DMA 通路接收就直接撤销；已经接收的
// 仍要把响应收完（否则共享读通路会被堵住），但结果丢掉、不产生描述符。abort 是寄存器写的一拍脉冲，
// 所以进状态机后锁存到 drop，不依赖它和响应同拍。
`default_nettype none
module ring_fetch #(
  // device_request.h 的错误码（不 include 头文件，RTL 侧各模块自己写常量，改动要同步）
  parameter logic [31:0] ERR_OPCODE    = 32'h01,
  parameter logic [31:0] ERR_ALGORITHM = 32'h02,
  parameter logic [31:0] ERR_LENGTH    = 32'h03
) (
  input  wire          clk,
  input  wire          rst,               // 同步、高有效

  input  wire          start,             // 电平：有新描述符要取（busy=0 时采样一次）
  input  wire          abort,             // 丢掉这一笔（环被 reset 时用）
  output logic         busy,

  // 环配置（start 为高的那一拍必须稳定，之后由上层保持到 busy 落下）
  input  wire  [63:0]  base,              // 环基址（IOVA）
  input  wire  [31:0]  index,             // 槽位号（已按 entries 取模）
  input  wire  [31:0]  data_off,          // 数据区相对环基址的偏移
  input  wire  [32:0]  data_end,          // 数据区末尾 = data_off + data_bytes（上层预先算好，已保证不溢出）
  input  wire [127:0]  capability,        // 算法位图（和 engine_core 的 CAPABILITY 同一份）

  // 主机内存读（→ QDMA H2C descriptor bypass）
  output logic         rd_vld,
  input  wire          rd_rdy,
  output logic  [63:0] rd_addr,
  output logic  [15:0] rd_len,
  input  wire          rd_rsp_vld,
  output logic         rd_rsp_rdy,
  input  wire  [511:0] rd_rsp_data,
  input  wire          rd_rsp_last,

  // 解析结果（dsc_vld 保持到 dsc_rdy；字段到那时都稳定）
  output logic         dsc_vld,
  input  wire          dsc_rdy,
  output logic  [31:0] dsc_opcode,
  output logic  [31:0] dsc_in_len,
  output logic  [31:0] dsc_out_cap,
  output logic  [31:0] dsc_tag,
  output logic  [31:0] dsc_in_off,
  output logic  [31:0] dsc_out_off,
  output logic  [31:0] dsc_buf,
  output logic  [31:0] dsc_err              // 0 = 通过，否则是上面的错误码
);

  // 描述符字节布局（struct yring_descriptor，小端，64 字节 = 1 个 512 位拍）：
  //   +0x00 opcode  +0x04 in_len  +0x08 out_cap  +0x0C tag
  //   +0x10 in_off  +0x14 out_off +0x18 buf      +0x1C flags
  //   +0x20 seq     +0x24..0x3F reserved
  // 校验只看前 192 位（到 out_off 为止）；tag 由 F_DATA 单独取；剩下的保留字段不解释。

  typedef enum logic [2:0] {F_IDLE, F_REQ, F_DATA, F_DRAIN, F_CHECK, F_CMP, F_ERR, F_OUT} st_t;
  st_t st;

  logic drop;                              // 这一笔已作废（abort 锁存）

  // 校验用的配置锁存（start 那拍取，和 rd_addr 同拍）
  logic [31:0] chk_doff;
  logic [32:0] chk_dend;

  // 流水寄存器：F_CHECK 算和，F_CMP 比较，F_ERR 出错误码
  logic [32:0] in_sum_q, out_sum_q;
  logic        in_ok_q, out_ok_q, alg_ok_q, op_zero_q;

  // ---------------------------------------------------------------- 状态机
  always_ff @(posedge clk) begin
    if (rst) begin
      st         <= F_IDLE;
      busy       <= 1'b0;
      drop       <= 1'b0;
      rd_vld     <= 1'b0;
      rd_rsp_rdy <= 1'b0;
      dsc_vld    <= 1'b0;
      rd_addr    <= 64'd0;
      rd_len     <= 16'd0;
      dsc_opcode <= 32'd0;
      dsc_in_len <= 32'd0;
      dsc_out_cap<= 32'd0;
      dsc_tag    <= 32'd0;
      dsc_in_off <= 32'd0;
      dsc_out_off<= 32'd0;
      dsc_buf    <= 32'd0;
      dsc_err    <= 32'd0;
      chk_doff   <= 32'd0;
      chk_dend   <= 33'd0;
      in_sum_q   <= 33'd0;
      out_sum_q  <= 33'd0;
      in_ok_q    <= 1'b0;
      out_ok_q   <= 1'b0;
      alg_ok_q   <= 1'b0;
      op_zero_q  <= 1'b0;
    end else begin
      if (st == F_IDLE)
        drop <= 1'b0;
      else if (abort)
        drop <= 1'b1;

      case (st)
        F_IDLE: begin
          // 和 abort 同拍就不启动（环正好在这一拍被 reset，事务还没发出去，可以直接不产生）
          if (start && !abort) begin
            rd_addr  <= base + ({32'd0, index} << 6);
            rd_len   <= 16'd64;
            chk_doff <= data_off;
            chk_dend <= data_end;
            rd_vld   <= 1'b1;
            busy     <= 1'b1;
            st       <= F_REQ;
          end
        end

        F_REQ: begin
          if (rd_rdy) begin
            rd_vld     <= 1'b0;
            rd_rsp_rdy <= 1'b1;
            st         <= F_DATA;
          end else if (abort) begin
            // 读请求还没被接收：直接撤销，不产生任何 DMA
            rd_vld <= 1'b0;
            busy   <= 1'b0;
            drop   <= 1'b0;
            st     <= F_IDLE;
          end
        end

        // 64 字节 = 一个 512 位拍；还是分状态处理多拍（QDMA 的 len 和 AXI 拍不一定一一对应）
        F_DATA: begin
          if (rd_rsp_vld) begin
            if (!drop && !abort) begin
              dsc_opcode <= rd_rsp_data[31:0];
              dsc_in_len <= rd_rsp_data[63:32];
              dsc_out_cap<= rd_rsp_data[95:64];
              dsc_tag    <= rd_rsp_data[127:96];
              dsc_in_off <= rd_rsp_data[159:128];
              dsc_out_off<= rd_rsp_data[191:160];
              dsc_buf    <= rd_rsp_data[223:192];
            end
            if (rd_rsp_last) begin
              rd_rsp_rdy <= 1'b0;
              st         <= F_CHECK;
            end else begin
              st         <= F_DRAIN;
            end
          end
        end

        // 多出来的拍丢掉（只有第一拍是描述符）
        F_DRAIN: begin
          if (rd_rsp_vld && rd_rsp_last) begin
            rd_rsp_rdy <= 1'b0;
            st         <= F_CHECK;
          end
        end

        // 第一级：算偏移 + 长度的 33 位和（溢出自然落在 bit 32，后面比较会判越界）
        F_CHECK: begin
          if (drop || abort) begin
            st <= F_OUT;
          end else begin
            in_sum_q  <= {1'b0, dsc_in_off} + {1'b0, dsc_in_len};
            out_sum_q <= {1'b0, dsc_out_off} + {1'b0, dsc_out_cap};
            st        <= F_CMP;
          end
        end

        // 第二级：比较 + 算法位图查表
        F_CMP: begin
          if (drop || abort) begin
            st <= F_OUT;
          end else begin
            in_ok_q   <= (dsc_in_off >= chk_doff) && (in_sum_q <= chk_dend);
            out_ok_q  <= (dsc_out_off >= chk_doff) && (out_sum_q <= chk_dend);
            op_zero_q <= (dsc_opcode[7:0] == 8'd0);
            // 算法号是 opcode[15:8]，capability 只有 128 位：≥ 0x80 的算法号一律不支持
            alg_ok_q  <= !dsc_opcode[15] && capability[dsc_opcode[14:8]];
            st        <= F_ERR;
          end
        end

        // 第三级：按优先级出错误码
        F_ERR: begin
          if (!drop && !abort) begin
            if (op_zero_q)              dsc_err <= ERR_OPCODE;
            else if (!alg_ok_q)         dsc_err <= ERR_ALGORITHM;
            else if (!(in_ok_q && out_ok_q)) dsc_err <= ERR_LENGTH;
            else                        dsc_err <= 32'd0;
            dsc_vld <= 1'b1;
          end
          st <= F_OUT;
        end

        F_OUT: begin
          if (drop) begin
            dsc_vld <= 1'b0;
            busy    <= 1'b0;
            st      <= F_IDLE;
          end else if (dsc_rdy) begin
            dsc_vld <= 1'b0;
            busy    <= 1'b0;
            st      <= F_IDLE;
          end
        end

        default: st <= F_IDLE;
      endcase
    end
  end

endmodule: ring_fetch

`resetall
