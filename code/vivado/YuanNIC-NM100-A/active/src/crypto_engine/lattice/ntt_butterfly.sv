// 双模数 NTT 蝶形单元（FIPS 203 第 4.3 节 / FIPS 204 算法 41）
//
// 每拍进 2 对操作数、出 2 对结果（2 个蝶形/拍），固定 7 拍延迟，无反压。一个蝶形算 (a ± b·w) mod Q 的三种形式：
//   正向 MODE_FORWARD： (a + b·w, a − b·w) mod Q     —— 正向变换的每一层
//   逆向 MODE_INVERSE： (a + b, w·(b − a)) mod Q     —— 逆向变换的每一层（twiddle 表与正向共用）
//   缩放 MODE_SCALE  ： (w·a, 0)                     —— 逆变换末尾乘 n⁻¹，每拍 2 个系数
// 正逆共用一张 twiddle 表：FIPS 203 / 204 的逆向变换用的就是正向那套 zeta，只是取用顺序相反。
//
// 模数由参数选一个（综合时另一个不存在）：
//   Q = 3329（ML-KEM，12 位）：Barrett 一次约减。t = w·b < 2²⁴，
//      e = (t·5039) >> 24（5039 = floor(2²⁴/3329)，对全部 t < 2²⁴ 验证过），t − e·q 落在 [0, 2q)，再条件减一次。
//      5039 走 DSP，e·3329 用 3329 = 2¹¹+2¹⁰+2⁸+1 的移位加。
//   Q = 8380417（ML-DSA，23 位）：q = 2²³ − 2¹³ + 1，即 2²³ ≡ 8191（mod q），8191 = 2¹³ − 1 也是移位加。
//      46 位乘积折叠 3 次（46→37→28→24 位，3 次后最大 8445686 < 2q = 16760834），再条件减一次。
//
// DSP48E2（2 蝶形/拍的实测，OOC 综合，2026-12-10）：KEM 共 4 个——每个蝶形 2 个（12×12 乘积、24×13 Barrett 估值）；
// DSA 共 10 个——每个蝶形 2 个做 23×23 乘积（拆两个 27×18）+ 3 个做折叠乘法（8191 × 高位，Vivado 也推了 DSP，
// 虽然写成移位加也能做）。KEM 的 e·3329 和折叠前的低位部分都是纯 LUT 的移位加。
// 系数约定：输入输出都是 [0, q) 的规范值（KEM 参考模型的约定）。DSA 的控制器在出入两端做 MOD± 变换。
// 参考模型：code/pqc/simulator/polynomial_ring.c（KEM）、FIPS 204 算法 41 和附录（DSA）。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module ntt_butterfly #(
    parameter int Q       = 3329,       // 3329（ML-KEM）或 8380417（ML-DSA）
    parameter int COEFF_W = 12          // 系数位宽：12（KEM）/ 23（DSA）
) (
    input  wire                    clk,
    input  wire                    rst,          // 同步复位，只清 valid
    input  wire                    in_valid,
    input  wire [1:0]              in_mode,      // 0 正向、1 逆向、2 缩放
    input  wire [1:0][COEFF_W-1:0] in_a,         // 两对操作数：in_a[g] / in_b[g] / in_w[g]
    input  wire [1:0][COEFF_W-1:0] in_b,
    input  wire [1:0][COEFF_W-1:0] in_w,
    output wire                    out_valid,
    output logic [1:0][COEFF_W-1:0] out_a,       // 正向 = a + b·w；逆向 = a + b；缩放 = w·a
    output logic [1:0][COEFF_W-1:0] out_b        // 正向 = a − b·w；逆向 = w·(b − a)；缩放 = 0
);

    localparam logic [1:0] MODE_FORWARD = 2'd0;
    localparam logic [1:0] MODE_INVERSE = 2'd1;
    localparam logic [1:0] MODE_SCALE   = 2'd2;

    localparam int  PROD_W    = 2 * COEFF_W;
    localparam bit  IS_KEM    = (Q == 3329);
    localparam int  BARRETT_M = 5039;              // floor(2^24 / 3329)
    localparam int  FOLD_M    = 8191;              // 2^23 mod 8380417
    localparam logic [COEFF_W:0] Q_FULL = Q[COEFF_W:0];

    logic [1:0] vb;

    for (genvar g = 0; g < 2; g++) begin : g_bf

        // ---------------------------------------------------------------- k0：输入寄存器
        logic               v0;
        logic [1:0]         mode0;
        logic [COEFF_W-1:0] a0, b0, w0, mul0;
        logic [COEFF_W:0]   sub_ba;

        always_comb begin
            sub_ba = {1'b0, in_b[g]} + Q_FULL - {1'b0, in_a[g]};
            if (sub_ba >= Q_FULL) sub_ba = sub_ba - Q_FULL;
        end

        always_ff @(posedge clk) begin
            if (rst) v0 <= 1'b0;
            else     v0 <= in_valid;
            mode0 <= in_mode;
            a0    <= in_a[g];
            b0    <= in_b[g];
            w0    <= in_w[g];
            mul0  <= (in_mode == MODE_INVERSE) ? sub_ba[COEFF_W-1:0]
                   : (in_mode == MODE_SCALE)   ? in_a[g] : in_b[g];
        end

        // ---------------------------------------------------------------- k1：w·mul
        logic [PROD_W-1:0]  prod1;
        logic               v1;
        logic [1:0]         mode1;
        logic [COEFF_W-1:0] a1, b1;

        (* use_dsp = "yes" *) always_ff @(posedge clk) prod1 <= w0 * mul0;

        always_ff @(posedge clk) begin
            if (rst) v1 <= 1'b0;
            else     v1 <= v0;
            mode1 <= mode0;
            a1    <= a0;
            b1    <= b0;
        end

        // ---------------------------------------------------------------- k2..k4：约减到 t = w·mul mod Q
        // 两级（KEM）或三级（DSA）流水，末尾一次条件减；各模数的中间量只在自己的 generate 分支里存在。
        logic [COEFF_W-1:0] t4;
        logic               v2, v3, v4;
        logic [1:0]         mode2, mode3, mode4;
        logic [COEFF_W-1:0] a2, a3, a4, b2, b3, b4;

        if (IS_KEM) begin : g_kem
            logic [23:0]        est2;              // Barrett 估商 floor(t / q)
            logic [PROD_W-1:0]  prod_d;            // 乘积延迟一拍，和 est2 对齐
            logic [PROD_W-1:0]  red3;              // t − e·q ∈ [0, 2q)
            logic [23:0]        eq;                // e·3329 < 2^24（e ≤ 5039）

            always_comb eq = (24'(est2) << 11) + (24'(est2) << 10) + (24'(est2) << 8) + 24'(est2);

            // 乘积宽度必须显式给足：prod1 < 2^24、5039 < 2^13，乘积 37 位，写 32 位会溢出
            (* use_dsp = "yes" *) always_ff @(posedge clk) est2 <= 24'((48'(prod1) * 48'(BARRETT_M)) >> 24);
            always_ff @(posedge clk) prod_d <= prod1;
            always_ff @(posedge clk) red3 <= prod_d - PROD_W'(eq);

            always_ff @(posedge clk) begin
                if (rst) v2 <= 1'b0;
                else     v2 <= v1;
                mode2 <= mode1;
                a2    <= a1;
                b2    <= b1;
            end

            always_ff @(posedge clk) begin
                if (rst) v3 <= 1'b0;
                else     v3 <= v2;
                mode3 <= mode2;
                a3    <= a2;
                b3    <= b2;
            end

            always_ff @(posedge clk) begin
                if (rst) v4 <= 1'b0;
                else     v4 <= v3;
                mode4 <= mode3;
                a4    <= a3;
                b4    <= b3;
                t4    <= (red3 >= PROD_W'(Q)) ? red3[COEFF_W-1:0] - Q[COEFF_W-1:0] : red3[COEFF_W-1:0];
            end
        end else begin : g_dsa
            logic [36:0]        red2;              // 第 1 次折叠
            logic [27:0]        red3;              // 第 2 次折叠（< 2^28）
            logic [23:0]        f3;                // 第 3 次折叠

            always_comb f3 = red3[22:0] + 24'((48'(FOLD_M) * 48'(red3[27:23])));

            // 8191 × 2^23 是 36 位，乘法必须显式扩到 48 位（Vivado 会拆成移位加，不用 DSP）
            always_ff @(posedge clk) red2 <= {14'd0, prod1[22:0]} + 37'((48'(FOLD_M) * 48'(prod1[PROD_W-1:23])));
            always_ff @(posedge clk) red3 <= {5'd0, red2[22:0]} + 28'((48'(FOLD_M) * 48'(red2[36:23])));

            always_ff @(posedge clk) begin
                if (rst) v2 <= 1'b0;
                else     v2 <= v1;
                mode2 <= mode1;
                a2    <= a1;
                b2    <= b1;
            end

            always_ff @(posedge clk) begin
                if (rst) v3 <= 1'b0;
                else     v3 <= v2;
                mode3 <= mode2;
                a3    <= a2;
                b3    <= b2;
            end

            always_ff @(posedge clk) begin
                if (rst) v4 <= 1'b0;
                else     v4 <= v3;
                mode4 <= mode3;
                a4    <= a3;
                b4    <= b3;
                t4    <= (f3 >= 24'(Q)) ? f3[COEFF_W-1:0] - Q[COEFF_W-1:0] : f3[COEFF_W-1:0];
            end
        end

        // ---------------------------------------------------------------- k5：输出寄存器
        // 三种模式的和 / 差：a + t、a − t（正向），a + b（逆向）
        logic [COEFF_W:0] sum_at, dif_at, sum_ab;
        logic             v5;

        always_comb begin
            sum_at = {1'b0, a4} + {1'b0, t4};
            if (sum_at >= Q_FULL) sum_at = sum_at - Q_FULL;
            dif_at = {1'b0, a4} + Q_FULL - {1'b0, t4};
            if (dif_at >= Q_FULL) dif_at = dif_at - Q_FULL;
            sum_ab = {1'b0, a4} + {1'b0, b4};
            if (sum_ab >= Q_FULL) sum_ab = sum_ab - Q_FULL;
        end

        always_ff @(posedge clk) begin
            if (rst) v5 <= 1'b0;
            else     v5 <= v4;
            unique case (mode4)
                MODE_FORWARD: begin out_a[g] <= sum_at[COEFF_W-1:0]; out_b[g] <= dif_at[COEFF_W-1:0]; end
                MODE_INVERSE: begin out_a[g] <= sum_ab[COEFF_W-1:0]; out_b[g] <= t4;                  end
                default:      begin out_a[g] <= t4;                  out_b[g] <= '0;                  end
            endcase
        end

        assign vb[g] = v5;
    end

    assign out_valid = vb[0] & vb[1];

endmodule

`default_nettype wire
