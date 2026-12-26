// GHASH：GF(2^128) 流水乘法 + 多上下文累加器（SM4-GCM 用）
//
// 每个上下文维护自己的累加器 acc[ctx] 和子密钥 H[ctx] = E_K(0^128)：
//
//     acc[ctx] <= ((in_init ? 0 : acc[ctx]) ^ in_data) · H[ctx]
//
// 乘法用 NIST SP 800-38D 算法 1 的比特序：分组的第 0 位（[127]）是 x^0 的系数，
// 模 x^128 + x^7 + x^2 + x + 1。把两个操作数整体位反转，就变成"低位是 x^0"的普通多项式乘法，
// 乘完再反转回来——位反转是纯配线，不花逻辑。参考模型：code/pqc/simulator/cipher_modes.c 的
// ghash_multiply。
//
// 乘法器用 Karatsuba：128 位拆成 64 位（3 个乘），每层再拆一半，最后落到 81 个 8×8 无进位乘法
// （全加乘要 256 个）。流水切分（LATENCY = 2，250MHz 下 OOC WNS +1.23ns）：
//   A 级：读 LUTRAM 的 H / acc，异或分组，位反转，128 → 64 → 32 → 16 → 8 一次拆到底，
//         81 个 8×8 乘法，每三个 8×8 合成一个 32 位部分积
//   B 级：32 → 64 → 128 → 256 位合并成乘积，同拍两轮折叠回 128 位（x^128 = x^7 + x^2 + x + 1），
//         位反转后送出
//
// 存储小结：h_mem / acc_mem 里存的是位反转后的形式（乘法器内部的"低位是 x^0"表示），
// 所以读出来直接进乘法树，输出回环上也不用再反转；对外（端口）始终是 SP 800-38D 位序。
//
// 吞吐：不同上下文可以每拍一个请求（1 分组/拍 = 32 Gbit/s@250MHz）；同一个上下文受 acc 串行
// 依赖限制，靠输出回环旁路做到 2 拍一个分组（16 Gbit/s@250MHz，10G 线速 9.68 Gbit/s 够用）。
// 单流要 1 分组/拍得靠 H 幂次聚合（两个乘法器 + H²），代价见 AGENTS.md。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module ghash_unit #(
    parameter int N_CTX = 64,                                   // 上下文（GCM 流）个数
    parameter int CTX_W = (N_CTX > 1) ? $clog2(N_CTX) : 1       // 上下文号位宽
) (
    input  wire              clk,
    input  wire              rst,                               // 同步复位，只清 valid
    input  wire              h_we,                              // 写某上下文的 H
    input  wire [CTX_W-1:0]  h_ctx,
    input  wire [127:0]      h_data,
    input  wire              in_valid,                          // 累加一个分组
    input  wire [CTX_W-1:0]  in_ctx,
    input  wire              in_init,                           // 1 = 该上下文第一个分组（acc 视为 0）
    input  wire [127:0]      in_data,
    output wire              out_valid,
    output wire [CTX_W-1:0]  out_ctx,
    output wire [127:0]      out_data                           // 更新后的 acc[ctx]
);

    // 固定延迟：in_valid 之后第 LATENCY 拍出 out_valid / out_data
    localparam int LATENCY = 2;

    // ---------------------------------------------------------------- 位反转（纯配线）
    function automatic logic [127:0] bit_rev128(input logic [127:0] d);
        for (int i = 0; i < 128; i++)
            bit_rev128[i] = d[127 - i];
        return bit_rev128;
    endfunction

    // 8 × 8 无进位乘法：系数按 x^(i+j) 累加，综合成与门阵列 + 异或树
    function automatic logic [15:0] gf8x8(input logic [7:0] a, input logic [7:0] b);
        logic [15:0] p;
        p = '0;
        for (int i = 0; i < 8; i++)
            for (int j = 0; j < 8; j++)
                p[i + j] = p[i + j] ^ (a[i] & b[j]);
        return p;
    endfunction

    // ---------------------------------------------------------------- 上下文存储（分布式 RAM）
    // 64 × 128 位 × 2 个数组 = 16 Kbit，综合成 LUTRAM，不占 BRAM。
    // 两个数组都按位反转后的形式存（即乘法器内部的“低位是 x^0”表示），这样读出来的
    // H / acc 直接进乘法树，输出回环上也不用再做 128 位反转（那是纯配线但占布线资源，
    // 放在回环里会拖慢关键路径）。对外仍然是 SP 800-38D 的位序。
    (* ram_style = "distributed" *) logic [127:0] h_mem   [0:N_CTX-1];
    (* ram_style = "distributed" *) logic [127:0] acc_mem [0:N_CTX-1];

    // ---------------------------------------------------------------- valid / ctx 流水
    logic [LATENCY-1:0] vld_q;
    logic [CTX_W-1:0]   ctx_q [0:LATENCY-1];

    assign out_valid = vld_q[LATENCY-1];
    assign out_ctx   = ctx_q[LATENCY-1];

    always_ff @(posedge clk) begin
        if (rst) vld_q <= '0;
        else     vld_q <= {vld_q[LATENCY-2:0], in_valid};
        ctx_q[0] <= in_ctx;
        for (int k = 1; k < LATENCY; k++)
            ctx_q[k] <= ctx_q[k-1];
    end

    // ---------------------------------------------------------------- A 级输入
    // 乘积折叠后的结果（反转域），同时也是写回 acc_mem 的值；这里先声明，赋值在输出级
    wire [127:0] z;

    wire [127:0] hr = h_mem[in_ctx];                    // 存的就是反转后的形式

    // 输出回环旁路：调用方在 out_valid 那一拍就给同一上下文送下一个分组时，acc 的写还没落地
    // （分布式 RAM 同拍读写拿到旧值），直接用这一拍的结果代替。这样单流可以连着每 2 拍一个分组。
    wire         same_ctx = out_valid && (out_ctx == in_ctx);
    wire [127:0] acc_rd   = same_ctx ? z : acc_mem[in_ctx];

    wire [127:0] xr = bit_rev128(in_data) ^ (in_init ? 128'b0 : acc_rd);

    // ---------------------------------------------------------------- A 级：128 → 64 → 32 拆
    // 每个元素拆成 (低半, 低半 ⊕ 高半, 高半)；合并时 m0 ⊕ (m0 ⊕ m1 ⊕ m2) << n ⊕ m2 << 2n。
    // 两级拆分直接组合展开（不插寄存器），只有 2 层异或树的延迟。
    logic [31:0] ay_q [0:8];
    logic [31:0] by_q [0:8];

    // 128 → 64 拆出的三个 64 位块是 (低半, 低半⊕高半, 高半)，每个块再按 32 位做同样的三路拆，
    // 两级合起来就是 9 个 32 位块。中间的 ⊕ 两层叠起来只有两个异或的延迟。
    wire [63:0] xs0 = xr[63:0];
    wire [63:0] xs1 = xr[63:0] ^ xr[127:64];
    wire [63:0] xs2 = xr[127:64];
    wire [63:0] hs0 = hr[63:0];
    wire [63:0] hs1 = hr[63:0] ^ hr[127:64];
    wire [63:0] hs2 = hr[127:64];

    always_ff @(posedge clk) begin
        ay_q[0] <= xs0[31:0];
        ay_q[1] <= xs0[31:0] ^ xs0[63:32];
        ay_q[2] <= xs0[63:32];
        ay_q[3] <= xs1[31:0];
        ay_q[4] <= xs1[31:0] ^ xs1[63:32];
        ay_q[5] <= xs1[63:32];
        ay_q[6] <= xs2[31:0];
        ay_q[7] <= xs2[31:0] ^ xs2[63:32];
        ay_q[8] <= xs2[63:32];
        by_q[0] <= hs0[31:0];
        by_q[1] <= hs0[31:0] ^ hs0[63:32];
        by_q[2] <= hs0[63:32];
        by_q[3] <= hs1[31:0];
        by_q[4] <= hs1[31:0] ^ hs1[63:32];
        by_q[5] <= hs1[63:32];
        by_q[6] <= hs2[31:0];
        by_q[7] <= hs2[31:0] ^ hs2[63:32];
        by_q[8] <= hs2[63:32];
    end

    // ---------------------------------------------------------------- B 级：32 → 16 → 8 拆
    wire [15:0] az [0:26];
    wire [15:0] bz [0:26];
    wire [7:0]  aw [0:80];
    wire [7:0]  bw [0:80];

    for (genvar i = 0; i < 9; i++) begin : g_lv2
        assign az[3*i+0] = ay_q[i][15:0];
        assign az[3*i+1] = ay_q[i][15:0] ^ ay_q[i][31:16];
        assign az[3*i+2] = ay_q[i][31:16];
        assign bz[3*i+0] = by_q[i][15:0];
        assign bz[3*i+1] = by_q[i][15:0] ^ by_q[i][31:16];
        assign bz[3*i+2] = by_q[i][31:16];
    end

    for (genvar i = 0; i < 27; i++) begin : g_lv3
        assign aw[3*i+0] = az[i][7:0];
        assign aw[3*i+1] = az[i][7:0] ^ az[i][15:8];
        assign aw[3*i+2] = az[i][15:8];
        assign bw[3*i+0] = bz[i][7:0];
        assign bw[3*i+1] = bz[i][7:0] ^ bz[i][15:8];
        assign bw[3*i+2] = bz[i][15:8];
    end

    wire [15:0] m8 [0:80];
    for (genvar i = 0; i < 81; i++) begin : g_mul8
        assign m8[i] = gf8x8(aw[i], bw[i]);
    end

    // 三个 8×8 结果合成 16 位：m0 ⊕ (m0⊕m1⊕m2) << 8 ⊕ m2 << 16，和乘法一起寄在一级
    logic [31:0] r32_q [0:26];

    always_ff @(posedge clk) begin
        for (int k = 0; k < 27; k++) begin
            r32_q[k] <= {16'b0, m8[3*k]} ^
                        ({16'b0, m8[3*k] ^ m8[3*k+1] ^ m8[3*k+2]} << 8) ^
                        ({16'b0, m8[3*k+2]} << 16);
        end
    end

    // ---------------------------------------------------------------- C 级：32 → 64 → 128 → 256
    wire [63:0] p1 [0:8];
    wire [127:0] p0 [0:2];

    for (genvar i = 0; i < 9; i++) begin : g_lv5
        assign p1[i] = {32'b0, r32_q[3*i]} ^
                       ({32'b0, r32_q[3*i] ^ r32_q[3*i+1] ^ r32_q[3*i+2]} << 16) ^
                       ({32'b0, r32_q[3*i+2]} << 32);
    end

    for (genvar i = 0; i < 3; i++) begin : g_lv6
        assign p0[i] = {64'b0, p1[3*i]} ^
                       ({64'b0, p1[3*i] ^ p1[3*i+1] ^ p1[3*i+2]} << 32) ^
                       ({64'b0, p1[3*i+2]} << 64);
    end

    // 两个 128 次以下多项式相乘，次数 ≤ 254，所以只需要 255 位
    wire [254:0] w = {127'b0, p0[0]} ^
                     ({127'b0, p0[0] ^ p0[1] ^ p0[2]} << 64) ^
                     ({127'b0, p0[2]} << 128);


    // ---------------------------------------------------------------- 输出级：两轮折叠
    // 位 k（k ≥ 128）折到 k−128、k−127、k−126、k−121。
    // 第一轮只取 w_q[127:0] 作低位，否则 128..133 位会被算两遍。
    wire [133:0] hi1   = {7'b0, w[254:128]};
    wire [133:0] fold1 = {6'b0, w[127:0]} ^ hi1 ^ (hi1 << 1) ^ (hi1 << 2) ^ (hi1 << 7);

    wire [127:0] hi2   = {122'b0, fold1[133:128]};

    assign z = fold1[127:0] ^ hi2 ^ (hi2 << 1) ^ (hi2 << 2) ^ (hi2 << 7);

    assign out_data = bit_rev128(z);

    // ---------------------------------------------------------------- 上下文存储读写
    always_ff @(posedge clk) begin
        if (h_we)
            h_mem[h_ctx] <= bit_rev128(h_data);
        if (out_valid)
            acc_mem[out_ctx] <= z;                      // z 已在反转域，省掉回环上的反转
    end

endmodule

`default_nettype wire
