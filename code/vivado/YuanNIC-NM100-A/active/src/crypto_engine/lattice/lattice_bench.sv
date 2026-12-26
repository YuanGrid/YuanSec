// 只给仿真用的包装顶层：把格密码的几个单元（两个模数的 NTT、两个模数的采样、打包、解包）各例化一份，
// 端口全部平铺引出，供 test/fpga_simulation 的 ntt 测试台驱动。**不要加进 xpr**（和 pqc/keccak_bench.sv 一样）。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module lattice_bench (
    input  wire        clk,
    input  wire        rst,
    // ---------------- ML-KEM NTT（q = 3329）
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
    // ---------------- ML-KEM 采样（CBD η=2/3、均匀）
    input  wire        ks_start,
    input  wire [3:0]  ks_mode,
    input  wire        ks_in_valid,
    input  wire [63:0] ks_in_data,
    output wire        ks_in_ready,
    output wire        ks_out_valid,
    output wire [11:0] ks_out_data,
    output wire [7:0]  ks_out_index,
    output wire        ks_busy,
    output wire        ks_done,
    // ---------------- ML-DSA 采样（RejNTT、RejBounded η=2/4）
    input  wire        ds_start,
    input  wire [3:0]  ds_mode,
    input  wire        ds_in_valid,
    input  wire [63:0] ds_in_data,
    output wire        ds_in_ready,
    output wire        ds_out_valid,
    output wire [22:0] ds_out_data,
    output wire [7:0]  ds_out_index,
    output wire        ds_busy,
    output wire        ds_done,
    // ---------------- 蝶形单元（两个模数各一份，2 对/拍）
    input  wire        bfk_in_valid,
    input  wire [1:0]  bfk_in_mode,
    input  wire [23:0] bfk_in_a,
    input  wire [23:0] bfk_in_b,
    input  wire [23:0] bfk_in_w,
    output wire        bfk_out_valid,
    output wire [23:0] bfk_out_a,
    output wire [23:0] bfk_out_b,
    input  wire        bfd_in_valid,
    input  wire [1:0]  bfd_in_mode,
    input  wire [45:0] bfd_in_a,
    input  wire [45:0] bfd_in_b,
    input  wire [45:0] bfd_in_w,
    output wire        bfd_out_valid,
    output wire [45:0] bfd_out_a,
    output wire [45:0] bfd_out_b,
    // ---------------- 打包（ByteEncode_d，可选 Compress_d）
    input  wire        e_start,
    input  wire [3:0]  e_d,
    input  wire        e_compress,
    input  wire        e_in_valid,
    input  wire [47:0] e_in_data,
    output wire        e_in_ready,
    output wire        e_out_valid,
    output wire [63:0] e_out_data,
    output wire        e_out_last,
    input  wire        e_out_ready,
    output wire        e_busy,
    output wire        e_done,
    // ---------------- 调试：采样单元的输入缓冲（只给仿真排查用）
    output wire [8:0]  ks_buf_cnt,
    output wire [3:0]  ks_q_cnt,
    // ---------------- 打包 / 解包各自的周期数（调试用，测试台不判读时忽略）
    output wire [15:0] ks_cycles,
    output wire [15:0] ds_cycles,
    output wire [15:0] e_cycles,
    // ---------------- 解包（ByteDecode_d，可选 Decompress_d）
    input  wire        dc_start,
    input  wire [3:0]  dc_d,
    input  wire        dc_decompress,
    input  wire        dc_in_valid,
    input  wire [63:0] dc_in_data,
    output wire        dc_in_ready,
    output wire        dc_out_valid,
    output wire [47:0] dc_out_data,
    output wire [5:0]  dc_out_offset,
    output wire        dc_busy,
    output wire        dc_done,
    output wire [15:0] dc_cycles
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

    rejection_sample #(.Q(3329), .COEFF_W(12)) u_sample_kem (
        .clk(clk), .rst(rst),
        .in_valid(ks_in_valid), .in_data(ks_in_data), .in_ready(ks_in_ready),
        .start(ks_start), .mode(ks_mode),
        .out_valid(ks_out_valid), .out_data(ks_out_data), .out_index(ks_out_index),
        .busy(ks_busy), .done(ks_done), .cycles(ks_cycles));

    assign ks_buf_cnt = u_sample_kem.cnt_q;
    assign ks_q_cnt   = u_sample_kem.q_cnt;

    rejection_sample #(.Q(8380417), .COEFF_W(23)) u_sample_dsa (
        .clk(clk), .rst(rst),
        .in_valid(ds_in_valid), .in_data(ds_in_data), .in_ready(ds_in_ready),
        .start(ds_start), .mode(ds_mode),
        .out_valid(ds_out_valid), .out_data(ds_out_data), .out_index(ds_out_index),
        .busy(ds_busy), .done(ds_done), .cycles(ds_cycles));

    ntt_butterfly #(.Q(3329), .COEFF_W(12)) u_bf_kem (
        .clk(clk), .rst(rst),
        .in_valid(bfk_in_valid), .in_mode(bfk_in_mode),
        .in_a(bfk_in_a), .in_b(bfk_in_b), .in_w(bfk_in_w),
        .out_valid(bfk_out_valid), .out_a(bfk_out_a), .out_b(bfk_out_b));

    ntt_butterfly #(.Q(8380417), .COEFF_W(23)) u_bf_dsa (
        .clk(clk), .rst(rst),
        .in_valid(bfd_in_valid), .in_mode(bfd_in_mode),
        .in_a(bfd_in_a), .in_b(bfd_in_b), .in_w(bfd_in_w),
        .out_valid(bfd_out_valid), .out_a(bfd_out_a), .out_b(bfd_out_b));

    poly_encode #(.COEFF_W(12)) u_encode (
        .clk(clk), .rst(rst),
        .start(e_start), .d(e_d), .compress(e_compress),
        .in_valid(e_in_valid), .in_data(e_in_data), .in_ready(e_in_ready),
        .out_valid(e_out_valid), .out_data(e_out_data), .out_last(e_out_last), .out_ready(e_out_ready),
        .busy(e_busy), .done(e_done), .cycles(e_cycles));

    poly_decode #(.Q(3329), .COEFF_W(12)) u_decode (
        .clk(clk), .rst(rst),
        .start(dc_start), .d(dc_d), .decompress(dc_decompress),
        .in_valid(dc_in_valid), .in_data(dc_in_data), .in_ready(dc_in_ready),
        .out_valid(dc_out_valid), .out_data(dc_out_data), .out_offset(dc_out_offset),
        .busy(dc_busy), .done(dc_done), .cycles(dc_cycles));

endmodule

`default_nettype wire
