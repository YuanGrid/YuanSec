// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// engine_lane_ram：一个 lane 的一块缓冲（单时钟，简单双口：一个写口 + 一个读口）。
//
// 为什么单独一个模块（2026-12-10）：
//   原来 64 lane 的缓冲在 engine_lanes 里写成
//     logic [31:0] in_mem [0:63][0:1023];   // 2097152 bit
//   单个变量超过 Vivado 1000000 bit 的上限（Synth 8-4556），B0024 综合直接失败。
//   拆成每 lane 一个模块实例后，每个变量只有 WORDS*32 bit（默认 32K），合法；
//   而且缓冲的读写在工程里只此一处模板，将来换 URAM / XPM 也只改本文件。
//
// 综合要求（不要改坏，否则 512KB 会落到分布式 RAM，器件根本放不下）：
//   - 读口必须在时钟沿寄存输出（rdata <= mem[raddr]），不能组合读；
//   - ram_style=block 显式声明用 BRAM；
//   - 写口同一拍不要在 raddr == waddr 的地址上被 FSM 依赖（本工程读写地址始终不同）。
//
// 端口：we/wstrb/waddr/wdata 在 clk 上升沿写入；rdata 比 raddr 晚一拍。
`default_nettype none
module engine_lane_ram #(
  parameter int WORDS = 1024,     // 32 位字数
  parameter int IDX_W = 10        // $clog2(WORDS)
) (
  input  wire               clk,
  input  wire               we,
  input  wire  [3:0]        wstrb,     // 字节写使能（主机只能整字写，FSM 写全字）
  input  wire  [IDX_W-1:0]  waddr,
  input  wire  [31:0]       wdata,
  input  wire  [IDX_W-1:0]  raddr,
  output logic [31:0]       rdata
);

  (* ram_style = "block" *) logic [31:0] mem [0:WORDS-1];

  always_ff @(posedge clk) begin
    if (we)
      for (int b = 0; b < 4; b++)
        if (wstrb[b]) mem[waddr][8*b +: 8] <= wdata[8*b +: 8];
    rdata <= mem[raddr];
  end

endmodule
`default_nettype wire
