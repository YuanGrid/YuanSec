// 64 × 64 → 128 位无符号乘法，拆成“DSP 部分积寄存级” + “组合加法级”，专供 Montgomery 模乘
//
// 为什么不直接写 `a * b`：Vivado 对 64×64 会推断出 4 个 DSP48E2 并串成一条
// ALU 级联链（C→PCIN→PCOUT→PCIN→…），实测单这一条链就要 3.9 ns，250MHz（4 ns）下
// 光乘法就吃满一个周期。这里手工拆成 4 个 32×32（各自独立、不级联），
// 再用两级 LUT 加法合并。
//
// 2026-12-23 时序整改（S3）：
//   1. 操作数必须是 32 位变量再乘：原来 `{32'd0, a[31:0]} * {32'd0, b[31:0]}` 是 64 位操作数，
//      Vivado 推断成 64×64 截断乘法（每个 wide_multiply 16 个 DSP，整份模乘 444 DSP）；
//      改成 32×32 后每个 wide_multiply 约 10 个 DSP。
//   2. 拆成两级：
//        wide_multiply_dsp  —— 4 个 32×32 乘，结果寄存（DSP 的 P 寄存器，1 拍）
//        wide_multiply_sum  —— 部分积加法树（组合，约 2 ns）
//      原来乘法 + 加法树挤在一拍，OOC 实测 −1.0 ~ −4.5 ns。
//   3. 加法树改成进位选择：t_hi 的 +1 与低 32 位进位并行算好，再选择；
//      hi = z3 + t_hi + cL 只剩一条 65 位进位链。
//
// 算法：a = a1·2³² + a0，b = b1·2³² + b0
//   z0 = a0·b0, z1 = a0·b1, z2 = a1·b0, z3 = a1·b1
//   乘积 = z3·2⁶⁴ + (z1 + z2)·2³² + z0
//   t = z1 + z2（65 位）；mid = z0[63:32] + t[31:0]（33 位，进位 cL 进第 64 位）
//   hi = z3 + (t >> 32) + cL（65 位）；p = { hi[63:0], mid[31:0], z0[31:0] }
//
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

// 组合版：a·b → p（保留给独立测试 / 其它模块；模乘流水线不用它）
module wide_multiply (
    input  wire [63:0]  a,
    input  wire [63:0]  b,
    output logic [127:0] p
);
    logic [63:0] z0, z1, z2, z3;
    always_comb begin
        z0 = a[31:0]  * b[31:0];
        z1 = a[31:0]  * b[63:32];
        z2 = a[63:32] * b[31:0];
        z3 = a[63:32] * b[63:32];
    end
    wide_multiply_sum u_sum (.z0(z0), .z1(z1), .z2(z2), .z3(z3), .p(p));
endmodule

// 第一级：4 个 32×32 乘，结果在 DSP 的 P 寄存器里（1 拍）
(* use_dsp = "yes" *)
module wide_multiply_dsp (
    input  wire         clk,
    input  wire [63:0]  a,
    input  wire [63:0]  b,
    output logic [63:0] z0, z1, z2, z3
);
    logic [31:0] a0, a1, b0, b1;
    always_comb begin
        a0 = a[31:0];  a1 = a[63:32];
        b0 = b[31:0];  b1 = b[63:32];
    end
    always_ff @(posedge clk) begin
        z0 <= a0 * b0;
        z1 <= a0 * b1;
        z2 <= a1 * b0;
        z3 <= a1 * b1;
    end
endmodule

// 第二级：部分积加法树（组合）
module wide_multiply_sum (
    input  wire [63:0]  z0, z1, z2, z3,
    output logic [127:0] p
);
    logic [31:0] t_lo;
    logic        c32, cL;
    logic [32:0] u0, u1, t_hi;
    logic [32:0] mid;
    logic [64:0] hi;
    always_comb begin
        {c32, t_lo} = {1'b0, z1[31:0]} + {1'b0, z2[31:0]};
        u0    = {1'b0, z1[63:32]} + {1'b0, z2[63:32]};
        u1    = u0 + 33'd1;
        t_hi  = c32 ? u1 : u0;                       // (z1 + z2) >> 32，33 位
        mid   = {1'b0, z0[63:32]} + {1'b0, t_lo};    // 低 64 位的高半 + 进位
        cL    = mid[32];
        hi    = {1'b0, z3} + {32'd0, t_hi} + {64'd0, cL};
        p     = {hi[63:0], mid[31:0], z0[31:0]};
    end
endmodule

// 常数乘：a × K → 128 位积，固定 2 拍（与 wide_multiply_dsp + wide_multiply_sum 等延迟）
//
// 2026-12-23 S3-G3：Montgomery 模乘 B 级算的是 q·m_j，**m 是编译期常数**。
// 原来这里和 A 级共用 wide_multiply_dsp，而它带 (* use_dsp = "yes" *)，
// 强制进 DSP，常数乘的化简机会被堵死——整份模乘一半的 DSP 花在“乘一个已知常数”上。
//
// 这里按 NAF（非相邻型，最小权重的带符号数字表示）把 K 拆成 ±2^i 之和：
//   SM2 的 p：四个 limb 分别是 2^64−1、2^64−2^32、2^64−1、2^64−2^32−1，各 2~3 项 → 全是移位相减，0 DSP；
//   SM2 的 n：低两个 limb 是“随机”常数（NAF 20~21 项），移位加树反而又大又慢 → 退回 DSP 路径；
//   P-256 的 p：2/2/0/3 项，也全部免 DSP。
// 判据是 NT ≤ NT_MAX，综合时自动选路，调用方不用关心模数长什么样。
module const_multiply_2s #(parameter logic [63:0] K = 64'd1) (
    input  wire          clk,
    input  wire [63:0]   a,
    output logic [127:0] p
);
    // K 的 NAF 展开：K = Σ CPOS[i]·2^i − Σ CNEG[i]·2^i（K < 2^64 ⇒ 最高位下标 64）
    function automatic logic [66:0] naf_mask(input logic [63:0] k_in, input bit want_pos);
        logic signed [68:0] k;
        logic [66:0]        m;
        int                 i;
        begin
            k = $signed({5'b0, k_in});
            m = '0;
            i = 0;
            while (k != 0 && i < 67) begin
                if (k[0]) begin
                    if (k[1] == 1'b0) begin           // k mod 4 == 1 → 数字 +1
                        if (want_pos) m[i] = 1'b1;
                        k = k - 69'sd1;
                    end else begin                    // k mod 4 == 3 → 数字 −1
                        if (!want_pos) m[i] = 1'b1;
                        k = k + 69'sd1;
                    end
                end
                k = k >>> 1;
                i = i + 1;
            end
            naf_mask = m;
        end
    endfunction

    localparam logic [66:0] CPOS   = naf_mask(K, 1'b1);
    localparam logic [66:0] CNEG   = naf_mask(K, 1'b0);
    localparam int          NT     = $countones(CPOS) + $countones(CNEG);
    localparam int          NT_MAX = 6;        // 超过就不值得用移位加树

    if (NT <= NT_MAX) begin : g_csd
        // 移位加减树：按下标分成高低两组，各自一级，第二级合并——
        // 每组 ≤ 3 项，一拍里最多一条 128 位进位链。
        logic [127:0] w_lo, w_hi;
        logic [127:0] s_lo, s_hi;
        always_comb begin
            w_lo = 128'd0;
            w_hi = 128'd0;
            for (int i = 0; i < 67; i++) begin
                if (CPOS[i]) begin
                    if (i < 32) w_lo = w_lo + ({64'd0, a} << i);
                    else        w_hi = w_hi + ({64'd0, a} << i);
                end
                if (CNEG[i]) begin
                    if (i < 32) w_lo = w_lo - ({64'd0, a} << i);
                    else        w_hi = w_hi - ({64'd0, a} << i);
                end
            end
        end
        always_ff @(posedge clk) begin
            s_lo <= w_lo;
            s_hi <= w_hi;
            p    <= s_lo + s_hi;               // 非阻塞赋值 ⇒ 用的是上一拍的 s_lo/s_hi
        end
    end else begin : g_dsp
        logic [63:0]  z0, z1, z2, z3;
        logic [127:0] pw;
        wide_multiply_dsp u_dsp (
            .clk(clk), .a(a), .b(K), .z0(z0), .z1(z1), .z2(z2), .z3(z3)
        );
        wide_multiply_sum u_sum (.z0(z0), .z1(z1), .z2(z2), .z3(z3), .p(pw));
        always_ff @(posedge clk)
            p <= pw;
    end
endmodule

`default_nettype wire
