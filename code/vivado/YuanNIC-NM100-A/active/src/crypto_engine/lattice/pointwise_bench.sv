// 只给仿真用的包装顶层：两个模数的 NTT（链式用例要用）+ 两个模数的 NTT 域点乘。
// 端口全部平铺引出，供 test/fpga_simulation 的 pointwise 测试台驱动。**不要加进 xpr**
// （和 lattice_bench.sv / pqc/keccak_bench.sv 一样）。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module pointwise_bench (
    input  wire        clk,
    input  wire        rst,
    // ---------------- ML-KEM NTT（q = 3329），链式用例用
    input  wire        k_load_valid,
    input  wire [5:0]  k_load_offset,
    input  wire [47:0] k_load_data,
    input  wire        k_start,
    input  wire        k_inverse,
    input  wire [3:0]  k_layers,
    input  wire        k_do_scale,
    input  wire        k_center,
    output wire        k_out_valid,
    output wire [5:0]  k_out_offset,
    output wire [47:0] k_out_data,
    output wire        k_busy,
    output wire        k_done,
    output wire [15:0] k_cycles,
    // ---------------- ML-DSA NTT（q = 8380417）
    input  wire        d_load_valid,
    input  wire [5:0]  d_load_offset,
    input  wire [91:0] d_load_data,
    input  wire        d_start,
    input  wire        d_inverse,
    input  wire [3:0]  d_layers,
    input  wire        d_do_scale,
    input  wire        d_center,
    output wire        d_out_valid,
    output wire [5:0]  d_out_offset,
    output wire [91:0] d_out_data,
    output wire        d_busy,
    output wire        d_done,
    output wire [15:0] d_cycles,
    // ---------------- ML-KEM 点乘（q = 3329，每拍 2 对 = 4 个系数）
    input  wire        kp_a_valid,
    input  wire [5:0]  kp_a_offset,
    input  wire [47:0] kp_a_data,
    input  wire        kp_b_valid,
    input  wire [5:0]  kp_b_offset,
    input  wire [47:0] kp_b_data,
    input  wire        kp_start,
    input  wire        kp_center,
    input  wire        kp_gamma_ext,
    input  wire [23:0] kp_gamma_in,
    output wire        kp_out_valid,
    output wire [5:0]  kp_out_offset,
    output wire [47:0] kp_out_data,
    output wire        kp_busy,
    output wire        kp_done,
    output wire [15:0] kp_cycles,
    // ---------------- ML-DSA 点乘（q = 8380417，每拍 4 个独立乘积）
    input  wire        dp_a_valid,
    input  wire [5:0]  dp_a_offset,
    input  wire [91:0] dp_a_data,
    input  wire        dp_b_valid,
    input  wire [5:0]  dp_b_offset,
    input  wire [91:0] dp_b_data,
    input  wire        dp_start,
    input  wire        dp_center,
    input  wire        dp_gamma_ext,
    input  wire [45:0] dp_gamma_in,
    output wire        dp_out_valid,
    output wire [5:0]  dp_out_offset,
    output wire [91:0] dp_out_data,
    output wire        dp_busy,
    output wire        dp_done,
    output wire [15:0] dp_cycles
);

    lattice_ntt #(.Q(3329), .COEFF_W(12)) u_ntt_kem (
        .clk(clk), .rst(rst),
        .load_valid(k_load_valid), .load_offset(k_load_offset), .load_data(k_load_data),
        .start(k_start), .inverse(k_inverse), .layers(k_layers), .do_scale(k_do_scale),
        .center_out(k_center),
        .out_valid(k_out_valid), .out_offset(k_out_offset), .out_data(k_out_data),
        .busy(k_busy), .done(k_done), .cycles(k_cycles));

    lattice_ntt #(.Q(8380417), .COEFF_W(23)) u_ntt_dsa (
        .clk(clk), .rst(rst),
        .load_valid(d_load_valid), .load_offset(d_load_offset), .load_data(d_load_data),
        .start(d_start), .inverse(d_inverse), .layers(d_layers), .do_scale(d_do_scale),
        .center_out(d_center),
        .out_valid(d_out_valid), .out_offset(d_out_offset), .out_data(d_out_data),
        .busy(d_busy), .done(d_done), .cycles(d_cycles));

    poly_pointwise #(.Q(3329), .COEFF_W(12)) u_pw_kem (
        .clk(clk), .rst(rst),
        .a_valid(kp_a_valid), .a_offset(kp_a_offset), .a_data(kp_a_data),
        .b_valid(kp_b_valid), .b_offset(kp_b_offset), .b_data(kp_b_data),
        .start(kp_start), .center_out(kp_center),
        .gamma_ext(kp_gamma_ext), .gamma_in(kp_gamma_in),
        .out_valid(kp_out_valid), .out_offset(kp_out_offset), .out_data(kp_out_data),
        .busy(kp_busy), .done(kp_done), .cycles(kp_cycles));

    poly_pointwise #(.Q(8380417), .COEFF_W(23)) u_pw_dsa (
        .clk(clk), .rst(rst),
        .a_valid(dp_a_valid), .a_offset(dp_a_offset), .a_data(dp_a_data),
        .b_valid(dp_b_valid), .b_offset(dp_b_offset), .b_data(dp_b_data),
        .start(dp_start), .center_out(dp_center),
        .gamma_ext(dp_gamma_ext), .gamma_in(dp_gamma_in),
        .out_valid(dp_out_valid), .out_offset(dp_out_offset), .out_data(dp_out_data),
        .busy(dp_busy), .done(dp_done), .cycles(dp_cycles));

endmodule

`default_nettype wire
