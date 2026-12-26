// 256 位模加 / 模减（SM2、P-256 这类素数域曲线用），固定延迟 2 拍
//
// op = 0：r = a + b mod m（和 ≥ m 时减 m）
// op = 1：r = a − b mod m（有借位时加 m）
// 要求 a、b < m。条件处理用进位 / 借位位直接选择结果，没有分支，周期数固定。
//
// 2026-12-23 S3 时序整改：原来 raw 与 dif 两条 257 位加减串行（dif 依赖 raw），
// 再加 256 位选择，OOC 实测 5.676 ns（−1.695 ns slack，point_adder 250 MHz）。
// 现在 raw 与 dif 用 3:2 进位保留（CSA）从 a、b 并行算：
//   x = op ? ~b : b，y = op ? m : ~m
//   raw = a + x + op            （op=0: a+b；op=1: a+~b+1 = a−b）
//   dif = a + x + y + 1         （op=0: a+b−m；op=1: a−b+m）
//   op=0：dif[256]=1（a+b<m）取 raw，否则取 dif
//   op=1：raw[256]=1（借位）取 dif，否则取 raw
// 两条 257 位进位链并行，只剩一条链 + 选择。
// 2026-12-23 再加一级输入寄存（延迟 1 → 2 拍）：OOC 剩 −0.107 ns 全部在
// “寄存器堆 32:1 读 mux → 模加进位链”这条路上（route 占 3.0 ns / 4.09 ns）。
// 输入寄存后读 mux 与进位链各占一拍，point_adder 的写回流水线同步改成 2 级，
// microcode_gen.py 的 lat('add') 也改成 2（ROM 重生成）。
//
// 字序：256 位向量按 64 位 limb 小端排列。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module modular_adder #(
    parameter logic [255:0] MODULUS = 256'hFFFF_FFFE_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000_0000_FFFF_FFFF_FFFF_FFFF
) (
    input  wire          clk,
    input  wire          rst,
    input  wire          s_valid,
    input  wire          op,            // 0 = 加，1 = 减
    input  wire [255:0]  a,
    input  wire [255:0]  b,
    output wire          m_valid,       // s_valid 之后第 2 拍有效
    output wire [255:0]  result
);

    logic [256:0] A, B, M, xop, yop;
    logic [256:0] cs, cmaj, cc;
    logic [257:0] raw_w, dif_w;
    logic [256:0] raw, dif;
    logic [255:0] res_q;
    logic [1:0]   vld_q;
    logic [255:0] a_q, b_q;
    logic         op_q;

    assign m_valid = vld_q[1];
    assign result  = res_q;

    // 第 1 拍：输入寄存（把寄存器堆读 mux 和进位链隔开）
    always_ff @(posedge clk) begin
        if (rst)
            vld_q <= 2'b00;
        else
            vld_q <= {vld_q[0], s_valid};
        a_q  <= a;
        b_q  <= b;
        op_q <= op;
    end

    always_comb begin
        A   = {1'b0, a_q};
        B   = {1'b0, b_q};
        M   = {1'b0, MODULUS};
        xop = op_q ? ~B : B;
        yop = op_q ? M : ~M;
        // raw：op=0 是 a+b；op=1 是 a+~b+1（即 a−b，257 位补码）
        raw_w = {1'b0, A} + {1'b0, xop} + {257'd0, op_q};
        raw   = raw_w[256:0];
        // dif = a + x + y + 1：3:2 压缩后只走一条进位链
        cs   = A ^ xop ^ yop;
        cmaj = (A & xop) | (A & yop) | (xop & yop);
        cc   = {cmaj[255:0], 1'b0};
        dif_w = {1'b0, cs} + {1'b0, cc} + 258'd1;
        dif   = dif_w[256:0];
    end

    // 第 2 拍：选择并输出寄存
    always_ff @(posedge clk) begin
        res_q <= op_q ? (raw[256] ? dif[255:0] : raw[255:0])
                      : (dif[256] ? raw[255:0] : dif[255:0]);
    end

endmodule

`default_nettype wire
