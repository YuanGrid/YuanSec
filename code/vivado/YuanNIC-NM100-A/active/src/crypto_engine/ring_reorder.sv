// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// ring_reorder：一个环的在途请求窗口 + 乱序完成重排（S1-2 环控制器的一部分）。
//
// 为什么需要它（code/pqc/include/ring_interface.h 的完成环语义）：
//   完成环是一个 FIFO：主机（code/pqc/ring/ring_library.c 的 yuan_ring_poll）只按自己的消费
//   计数 cons 依次读槽位，槽位号 = cons & (entries-1)，相位位对得上就当这一条有效，再用 tag 配对。
//   所以**第 n 条写进完成环的记录必须对应第 n 个提交的描述符**，哪怕引擎按别的顺序算完。
//   本模块按「提交序号」存结果：提交时占一个窗口槽，结果回来时按 tag 找槽，队首到齐才放行给
//   完成记录写入器，于是完成环的顺序就是提交顺序，主机用 tag 配对看到的字段一定属于本次。
//
// 窗口深度 NW（默认 8）：一个环最多 NW 条在途（提交了但完成记录还没写出去）。窗口满了上层就不再
// 取新描述符（ring_controller 的门控），表现为该环的内部反压，不会丢请求。
//   NW 是「容忍多少条乱序结果」和触发器用量之间的取舍：
//   每条占 tag/buf/status/out_len/cycles 五个 32 位字 + valid/done 两位 = 162 bit，
//   16 环 × 8 条约 2.1 万触发器（VU3P 的 4.8%）。单线程一个环（提供者每个线程一个环）用 2~4 就够，
//   批量场景（S4）再调大。
//
// 配对规则（和上层一致）：
//   - 回程只带 tag（主机给的），不带提交序号。所以按 tag 在**当前窗口内**找「还没完成」的最老一条；
//     同一窗口里 tag 重复时匹配最老的，字段可能互换——但 tag 相同的两条记录主机本来就分不出来，
//     所以不算错，只是 tag 应该唯一（驱动 / 环库保证 tag 由调用方给，通常唯一）。
//   - 找不到的响应是 stray（环被 reset 后在途请求回来的结果），上层丢弃并计数。
//
// 时序（2026-12-23 整改，250MHz 收敛）：
//   原实现是「for k：s = head_seq + k；再按 s 取 tag 比较」的串行链，深度 12+ 级且 tag 比较在
//   8:1 选路之后。现在改成：NW 个槽**并行**做 tag 比较，再把 match 向量按队首槽位旋转、
//   取最低置位（离队首最近的一条）、旋转回来得到 one-hot m_oh，各槽直接用 m_oh[k] 做写使能。
//   不再经过「二进制槽号 → 解码」的往返，也没有串行依赖链。
//   组合读、同步写；head_* 是组合输出（当前 cmpl 计数对应的槽），head_pop 一拍把槽作废。
`default_nettype none
module ring_reorder #(
  parameter int NW = 8                    // 窗口深度（2 的幂）
) (
  input  wire        clk,
  input  wire        rst,                 // 同步、高有效
  input  wire        clr,                 // 清空（环 reset）：丢掉窗口里所有条目

  // 提交侧：一个描述符已经交给引擎（push 与下面几个字段同一拍有效）
  input  wire        push,
  /* verilator lint_off UNUSEDSIGNAL */   // 只有低 IDX_W 位用来选窗口槽位；高位是完整提交序号，方便波形对账
  input  wire [31:0] push_seq,            // 提交序号（= 该环已经提交的描述符总数，未自增前）
  /* verilator lint_on UNUSEDSIGNAL */
  input  wire [31:0] push_tag,
  input  wire [31:0] push_buf,
  input  wire        push_done,           // 1 = 这一条当场终结（校验失败，不会进引擎）
  input  wire [31:0] push_status,         // push_done=1 时写进记录的状态

  // 回程侧：引擎结果（可以乱序、可以跨环交替，由上层按环号分发）
  input  wire        rsp,
  input  wire [31:0] rsp_tag,
  input  wire [31:0] rsp_status,          // device_request.h 的 STATUS 原值
  input  wire [31:0] rsp_out_len,
  input  wire [31:0] rsp_cycles,
  output logic       rsp_match,           // 这一拍 rsp 在窗口里找到了配对

  // 出口：队首（head_seq = 该环已经写出的完成记录总数）
  input  wire [31:0] head_seq,
  output logic       head_ready,          // 队首的结果到齐了，可以写完成记录
  output logic [31:0] head_tag,
  output logic [31:0] head_status,
  output logic [31:0] head_out_len,
  output logic [31:0] head_cycles,
  output logic [31:0] head_buf,
  input  wire        head_pop,            // 完成记录已经写出去，槽位作废
  output logic [7:0] pending              // 窗口里有效的条数（诊断）
);
  localparam int IDX_W = (NW > 1) ? $clog2(NW) : 1;

  logic [31:0] tag_q  [0:NW-1];
  logic [31:0] buf_q  [0:NW-1];
  logic [31:0] stat_q [0:NW-1];
  logic [31:0] olen_q [0:NW-1];
  logic [31:0] cyc_q  [0:NW-1];
  logic        vld_q  [0:NW-1];
  logic        done_q [0:NW-1];

  // ---------------------------------------------------------------- 回程配对（组合）
  // 队首槽位就是 head_seq 的低 IDX_W 位（窗口槽位 = 序号 & (NW-1)）。
  logic [IDX_W-1:0] h_idx;
  assign h_idx = head_seq[IDX_W-1:0];

  // 1) 所有槽并行做 tag 比较（只比还没完成的条目）
  logic [NW-1:0] match;
  always_comb begin
    for (int k = 0; k < NW; k++)
      match[k] = vld_q[k] && !done_q[k] && (tag_q[k] == rsp_tag);
  end

  // 2) 先把 tag 比较结果寄存一拍（rsp 流水第 1 级）：比较与下面的旋转 / 优先级链切开，
  //    250MHz 下才能收敛（原来 rsp_tag_q → 32 位比较 → 旋转 → 优先级 → 写使能全在一拍）。
  logic          rsp_d;
  logic [31:0]   rsp_status_d, rsp_out_len_d, rsp_cycles_d;
  logic [NW-1:0] match_q;

  always_ff @(posedge clk) begin
    if (rst || clr) begin
      rsp_d         <= 1'b0;
      rsp_status_d  <= 32'd0;
      rsp_out_len_d <= 32'd0;
      rsp_cycles_d  <= 32'd0;
      match_q       <= {(NW){1'b0}};
    end else begin
      rsp_d   <= rsp;
      match_q <= match;
      if (rsp) begin
        rsp_status_d  <= rsp_status;
        rsp_out_len_d <= rsp_out_len;
        rsp_cycles_d  <= rsp_cycles;
      end
    end
  end

  // 3) 按队首旋转：rot[j] = match_q[(h_idx + j) mod NW]，最低置位就是离队首最近的那条
  logic [2*NW-1:0] match2;
  logic [NW-1:0]   rot, rot_oh;
  logic [2*NW-1:0] rot2;
  logic [NW-1:0]   m_oh;

  assign match2 = {match_q, match_q};
  always_comb begin
    rot    = NW'(match2 >> h_idx);            // 低 NW 位 = match_q[h_idx +: NW]
    rot_oh = rot & (~rot + NW'(1));           // 最低置位 one-hot（离队首最近）
    rot2   = {rot_oh, rot_oh};
    // 旋转回来：m_oh[k] = rot_oh[(k - h_idx) mod NW]
    m_oh   = NW'(rot2 >> (NW - h_idx));
  end

  // rsp_match 与 rsp_d 同拍有效（上层把调试判定的 valid / ring 也延一拍对齐）
  assign rsp_match = |match_q;

  // ---------------------------------------------------------------- 队首（组合）
  assign head_ready  = vld_q[h_idx] && done_q[h_idx];
  assign head_tag    = tag_q[h_idx];
  assign head_status = stat_q[h_idx];
  assign head_out_len= olen_q[h_idx];
  assign head_cycles = cyc_q[h_idx];
  assign head_buf    = buf_q[h_idx];

  always_comb begin
    automatic logic [7:0] n = 8'd0;
    for (int k = 0; k < NW; k++)
      n = n + {7'd0, vld_q[k]};
    pending = n;
  end

  // ---------------------------------------------------------------- 状态
  always_ff @(posedge clk) begin
    if (rst || clr) begin
      for (int k = 0; k < NW; k++) begin
        tag_q[k]  <= 32'd0;
        buf_q[k]  <= 32'd0;
        stat_q[k] <= 32'd0;
        olen_q[k] <= 32'd0;
        cyc_q[k]  <= 32'd0;
        vld_q[k]  <= 1'b0;
        done_q[k] <= 1'b0;
      end
    end else begin
      for (int k = 0; k < NW; k++) begin
        if (push && (push_seq[IDX_W-1:0] == IDX_W'(k))) begin
          tag_q [k] <= push_tag;
          buf_q [k] <= push_buf;
          stat_q[k] <= push_done ? push_status : 32'd0;
          olen_q[k] <= 32'd0;
          cyc_q [k] <= 32'd0;
          vld_q [k] <= 1'b1;
          done_q[k] <= push_done;
        end
        if (rsp_d && m_oh[k]) begin
          done_q[k] <= 1'b1;
          stat_q[k] <= rsp_status_d;
          olen_q[k] <= rsp_out_len_d;
          cyc_q [k] <= rsp_cycles_d;
        end
        if (head_pop && (h_idx == IDX_W'(k)))
          vld_q[k] <= 1'b0;
      end
    end
  end

endmodule: ring_reorder

`resetall
