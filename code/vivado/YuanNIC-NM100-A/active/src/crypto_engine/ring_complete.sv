// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// ring_complete：写一条 32 字节完成记录（S1-2 环控制器的一部分）。
//
// 记录布局（struct yring_completion，小端，见 code/pqc/include/ring_interface.h）：
//   +0x00 tag      +0x04 status（bit1 done、bit2 error、[15:8] 错误码）
//   +0x08 out_len  +0x0C cycles
//   +0x10 buf      +0x14 reserved0  +0x18 reserved1
//   +0x1C phase（bit0；设备最后写这个字段）
//
// **相位位最后写**是硬约定：主机（yuan_ring_poll）读到相位等于期望值时就认为整条记录已经是本次的结果。
// 所以这里把 32 字节拆成两次 16 字节写：
//   1) tag / status / out_len / cycles
//   2) buf / reserved0 / reserved1 / phase
// 第二次写完才拉 done。这样主机永远看不到「相位是新的、字段是上一次的」。
// （一次 32 字节写虽然也是原子的 TLP，但拆两次对任何 DMA 通路都成立，也和文档里给主机的顺序一致：
//  「写数据区的输出 → 写 tag / status / out_len / cycles → 最后写 phase」。）
//
// 相位约定：完成环和请求环同深，绕回一次翻转一次，**第一圈是相位 1**（驱动分配的内存是 0，
// 于是没被设备写过的槽位读不出有效完成）。相位由上层（ring_controller）按绕圈维护。
//
// 地址 = cmpl_base + index × 32，cmpl_base = 环基址 + entries × 64（紧跟请求环；数据区在 entries × 96 之后）。
// 全部在环形内存里，不越出驱动登记的那一段。
`default_nettype none
module ring_complete (
  input  wire          clk,
  input  wire          rst,               // 同步、高有效

  input  wire          start,             // 电平：有一条完成记录待写（busy=0 时采样一次）
  input  wire          abort,             // 丢掉正在写的记录（环被 reset 时用）
  output logic         busy,

  input  wire  [63:0]  cmpl_base,         // 完成环基址（已含 entries × 64）
  input  wire  [31:0]  index,             // 完成槽位号（已按 entries 取模）
  input  wire  [31:0]  tag,
  input  wire  [31:0]  status,
  input  wire  [31:0]  out_len,
  input  wire  [31:0]  cycles,
  input  wire  [31:0]  rbuf,             // 描述符里的 buf（SV 关键字，端口名加 r 前缀）
  input  wire          phase,             // 本次的相位位

  // 主机内存写（→ QDMA C2H simple bypass / 普通 C2H 队列）
  output logic         wr_vld,
  input  wire          wr_rdy,
  output logic  [63:0] wr_addr,
  output logic  [15:0] wr_len,
  output logic [255:0] wr_data,

  output logic         done               // 一拍脉冲：整条记录已经写出去
);

  typedef enum logic [1:0] {C_IDLE, C_F0, C_F1, C_DONE} st_t;
  st_t st;

  logic [63:0] addr_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      st      <= C_IDLE;
      busy    <= 1'b0;
      wr_vld  <= 1'b0;
      done    <= 1'b0;
      wr_addr <= 64'd0;
      wr_len  <= 16'd0;
      wr_data <= 256'd0;
      addr_q  <= 64'd0;
    end else begin
      done <= 1'b0;
      case (st)
        C_IDLE: begin
          // 和 abort 同拍就不启动（环正好在这一拍被 reset，记录还没有写出去）
          if (start && !abort) begin
            addr_q  <= cmpl_base + ({32'd0, index} << 5);
            wr_addr <= cmpl_base + ({32'd0, index} << 5);
            wr_len  <= 16'd16;
            wr_data <= {128'd0, cycles, out_len, status, tag};
            wr_vld  <= 1'b1;
            busy    <= 1'b1;
            st      <= C_F0;
          end
        end

        C_F0: begin
          if (abort) begin
            wr_vld <= 1'b0;
            busy   <= 1'b0;
            st     <= C_IDLE;
          end else if (wr_rdy) begin
            wr_addr <= addr_q + 64'd16;
            wr_data <= {128'd0, {31'd0, phase}, 32'd0, 32'd0, rbuf};
            st      <= C_F1;
          end
        end

        C_F1: begin
          if (abort) begin
            wr_vld <= 1'b0;
            busy   <= 1'b0;
            st     <= C_IDLE;
          end else if (wr_rdy) begin
            wr_vld <= 1'b0;
            busy   <= 1'b0;
            done   <= 1'b1;
            st     <= C_DONE;
          end
        end

        C_DONE: st <= C_IDLE;

        default: st <= C_IDLE;
      endcase
    end
  end

endmodule: ring_complete

`resetall
