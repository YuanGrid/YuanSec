// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// S2-P1 的**仿真包装顶层**（只用于 test/fpga_simulation，**不进综合、不要加进 xpr**）：
//   u_kit  — keccak_f1600，默认配置（UNROLLED=0，迭代式），EXPOSE_ROUNDS=1 引出逐轮状态
//   u_kun  — keccak_f1600，UNROLLED=1（24 级全展开），EXPOSE_ROUNDS=1 引出 24 轮中间状态
//   u_sh   — sha3_shake，默认配置（迭代式核），吸收 / 挤出口全部引出
// 顶层探不到实例内部信号（仿真器只暴露顶层端口），所以这里把要观察的都接成顶层端口。
`timescale 1ns / 1ps
`default_nettype none

module keccak_bench (
    input  wire        clk,
    input  wire        rst,

    // 迭代式核
    input  wire        kit_valid,
    input  wire [1599:0] kit_state,
    output wire        kit_ready,
    output wire        kit_out_valid,
    output wire [1599:0] kit_out_state,
    output wire [1599:0] kit_rounds,

    // 全展开核
    input  wire        kun_valid,
    input  wire [1599:0] kun_state,
    output wire        kun_ready,
    output wire        kun_out_valid,
    output wire [1599:0] kun_out_state,
    output wire [(1600 * 24) - 1:0] kun_rounds,

    // SHA3 / SHAKE 海绵
    input  wire        sh_start,
    input  wire        sh_mode,
    input  wire [4:0]  sh_rate,
    input  wire [7:0]  sh_suffix,
    input  wire [15:0] sh_words,
    input  wire [2:0]  sh_bytes,
    input  wire        sh_in_valid,
    input  wire [63:0] sh_in_data,
    input  wire        sh_in_last,
    input  wire [3:0]  sh_in_bytes,
    output wire        sh_in_ready,
    output wire        sh_out_valid,
    output wire [63:0] sh_out_data,
    output wire        sh_out_last,
    input  wire        sh_out_ready,
    output wire        sh_busy
);

    keccak_f1600 #(
        .UNROLLED      (1'b0),
        .EXPOSE_ROUNDS (1'b1)
    ) u_kit (
        .clk       (clk),
        .rst       (rst),
        .in_valid  (kit_valid),
        .in_state  (kit_state),
        .in_ready  (kit_ready),
        .out_valid (kit_out_valid),
        .out_state (kit_out_state),
        .out_rounds(kit_rounds)
    );

    keccak_f1600 #(
        .UNROLLED      (1'b1),
        .EXPOSE_ROUNDS (1'b1)
    ) u_kun (
        .clk       (clk),
        .rst       (rst),
        .in_valid  (kun_valid),
        .in_state  (kun_state),
        .in_ready  (kun_ready),
        .out_valid (kun_out_valid),
        .out_state (kun_out_state),
        .out_rounds(kun_rounds)
    );

    sha3_shake #(
        .RATE_LANES (17),
        .SUFFIX     (8'h06),
        .UNROLLED   (1'b0)
    ) u_sh (
        .clk       (clk),
        .rst       (rst),
        .start     (sh_start),
        .mode      (sh_mode),
        .cfg_rate  (sh_rate),
        .cfg_suffix(sh_suffix),
        .sq_words  (sh_words),
        .sq_bytes  (sh_bytes),
        .in_valid  (sh_in_valid),
        .in_data   (sh_in_data),
        .in_last   (sh_in_last),
        .in_bytes  (sh_in_bytes),
        .in_ready  (sh_in_ready),
        .out_valid (sh_out_valid),
        .out_data  (sh_out_data),
        .out_last  (sh_out_last),
        .out_ready (sh_out_ready),
        .busy      (sh_busy)
    );

endmodule

`default_nettype wire
