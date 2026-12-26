// SM3 压缩函数流水线（GB/T 32905-2016 §5.3）
//
// 接口照 sm4_pipeline：每拍进一个 512 位（64 字节）分组，固定 65 拍后出结果，没有反压（下游按信用收）。
// 链值 V 随分组一起进：in_state 是本组压缩前的 V，out_state 是压缩后的 A‖B‖C‖D‖E‖F‖G‖H，
// **不在这里和 V 异或**（那样要多带 256 位走过 64 级），由调用方（sm3_mode_ctl）做 V(i+1) = V(i) ⊕ out_state。
// tag 原样带到输出，多个 lane / 请求交织时按 tag 配对。
//
// ---------------------------------------------------------------- 结构
// 64 级流水，每级做**一轮**，同时算一个消息扩展字，窗口右移一格：
//   第 j 级持有状态 A..H（64 轮里第 j 轮前的值）和窗口 W[j..j+15]；
//   本轮：ss1 = ROTL(ROTL(A,12) + E + ROTL(Tj, j), 7)、ss2 = ss1 ⊕ ROTL(A,12)、
//         TT1 = FF(A,B,C) + D + ss2 + (W[j] ⊕ W[j+4])、TT2 = GG(E,F,G) + H + ss1 + W[j]；
//         (A..H) ← (TT1, A, ROTL(B,9), C, P0(TT2), E, ROTL(F,19), G)。
//   消息扩展：W[j+16] = P1(W[j] ⊕ W[j+7] ⊕ ROTL(W[j+13],15)) ⊕ ROTL(W[j+3],7) ⊕ W[j+10],
//         右端 5 个字都在窗口里，所以每级只用**一级** P1，不用在输入处组合出全部 68 个字
//         （那样是 52 级串联的 P1，不可能收敛）。第 51 级以后算出来的字已经超出 W[67]，抛掉即可。
// ROTL(Tj, j)：Tj 只有两个取值（j<16 是 0x79cc4519，否则 0x7a879d8a），j 是级号常数，
// 所以每级的这个旋转量是编译期常数，不占逻辑。
//
// 为什么是每拍 1 轮（而不是两轮一拍）：两级之间只有一轮的运算，250MHz 下一条路径是一个 3 输入加
// 到 SS1、再一个 4 输入加到 TT1/TT2、再 P0（三组异或 + 两个旋转配线）。两轮一拍会让 TT1/TT2 串两级，
// 关键路径接近翻倍，这版先按 1 轮/拍做；OOC 综合如果 LUT 或时序不合适再改（见 symmetric/AGENTS.md）。
//
// 吞吐：单条流水线 1 分组/拍 = 16 Gbit/s @250MHz。单个哈希流不能背靠背（下一组要用上一组的 V），
// 所以单流是 1 分组/65 拍，靠多个 lane 交织才能喂满。SM4 那边每个分组可以用不同密钥，
// 这里每个分组可以带不同的 in_state，是一样的道理。
//
// 填充不在本模块：0x80 / 补零 / 64 位长度由 sm3_mode_ctl 在送进来之前拼好（每个分组都是满 64 字节）。
//
// 字节序：分组按 GB/T 32905 的大端顺序，[511:480] 是第 0 字节，也是 W[0]；引擎缓冲（32 位字小端）的
// 字节交换在 lane 侧做。参考模型：code/pqc/simulator/message_digest.c（sm3_compress）。
// 仿真：test/fpga_simulation 的 sm3 测试台。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module sm3_pipeline #(
    parameter int TAG_W = 8                 // 随分组走的旁路信息（请求号、lane 号……）
) (
    input  wire              clk,
    input  wire              rst,           // 同步复位，只清 valid
    input  wire              in_valid,
    input  wire [511:0]      in_block,      // 64 字节分组，大端（[511:480] = W[0] = 第 0 字节）
    input  wire [255:0]      in_state,      // 压缩前的链值 V = A‖B‖C‖D‖E‖F‖G‖H
    input  wire [TAG_W-1:0]  in_tag,
    output wire              out_valid,
    output wire [255:0]      out_state,     // 64 轮后的 A‖…‖H（未和 V 异或）
    output wire [TAG_W-1:0]  out_tag
);

    localparam int LATENCY = 65;            // in_valid 之后第 LATENCY 拍 out_valid（1 级装入 + 64 轮）

    // §4.2 常量 Tj
    localparam logic [31:0] T0 = 32'h79cc4519;   // 0 ≤ j ≤ 15
    localparam logic [31:0] T1 = 32'h7a879d8a;   // 16 ≤ j ≤ 63

    function automatic logic [31:0] rotl(input logic [31:0] a, input int n);
        int m;
        m = n % 32;
        return (m == 0) ? a : ((a << m) | (a >> (32 - m)));
    endfunction

    // §4.4 置换函数
    function automatic logic [31:0] p0(input logic [31:0] x);
        return x ^ rotl(x, 9) ^ rotl(x, 17);
    endfunction

    function automatic logic [31:0] p1(input logic [31:0] x);
        return x ^ rotl(x, 15) ^ rotl(x, 23);
    endfunction

    // 第 j 轮的 ROTL(Tj, j)，编译期常数
    function automatic logic [31:0] tj(input int j);
        return rotl((j < 16) ? T0 : T1, j);
    endfunction

    // 分组内第 w 个字（w = 0 是最高 32 位）
    `define W(v, w) v[511 - 32 * (w) -: 32]
    // 状态里的第 n 个字（n = 0 是 A）
    `define S(v, n) v[255 - 32 * (n) -: 32]

    logic               v_q   [0:64];
    logic [TAG_W-1:0]   tag_q [0:64];
    logic [255:0]       st_q  [0:64];        // A‖B‖C‖D‖E‖F‖G‖H
    logic [511:0]       w_q   [0:64];        // W[j..j+15]，[511:480] = W[j]

    // ---------------------------------------------------------------- 第 0 级：装入分组和链值
    always_ff @(posedge clk) begin
        if (rst) v_q[0] <= 1'b0;
        else     v_q[0] <= in_valid;
        st_q[0]  <= in_state;               // 数据寄存器不复位（省布线，和 sm4_pipeline 一致）
        w_q[0]   <= in_block;
        tag_q[0] <= in_tag;
    end

    // ---------------------------------------------------------------- 64 轮
    for (genvar j = 0; j < 64; j++) begin : g_round
        logic [31:0] a, b, c, d, e, f, g, h;
        logic [31:0] a12, ss1, ss2, ff, gg, tt1, tt2;
        logic [31:0] w0, w3, w4, w7, w10, w13;
        logic [31:0] w_new;
        logic [255:0] st_next;

        assign a = `S(st_q[j], 0);
        assign b = `S(st_q[j], 1);
        assign c = `S(st_q[j], 2);
        assign d = `S(st_q[j], 3);
        assign e = `S(st_q[j], 4);
        assign f = `S(st_q[j], 5);
        assign g = `S(st_q[j], 6);
        assign h = `S(st_q[j], 7);

        assign w0  = `W(w_q[j], 0);
        assign w3  = `W(w_q[j], 3);
        assign w4  = `W(w_q[j], 4);
        assign w7  = `W(w_q[j], 7);
        assign w10 = `W(w_q[j], 10);
        assign w13 = `W(w_q[j], 13);

        // 本轮（§5.3 的迭代过程）
        assign a12 = rotl(a, 12);
        assign ss1 = rotl(a12 + e + tj(j), 7);
        assign ss2 = ss1 ^ a12;
        assign ff  = (j < 16) ? (a ^ b ^ c) : ((a & b) | (a & c) | (b & c));
        assign gg  = (j < 16) ? (e ^ f ^ g) : ((e & f) | (~e & g));
        assign tt1 = ff + d + ss2 + (w0 ^ w4);
        assign tt2 = gg + h + ss1 + w0;

        assign st_next = {tt1, a, rotl(b, 9), c, p0(tt2), e, rotl(f, 19), g};

        // 消息扩展：本级算出 W[j+16]，窗口右移一格
        // W[j+16] = P1(W[j] ⊕ W[j+7] ⊕ ROTL(W[j+13],15)) ⊕ ROTL(W[j+3],7) ⊕ W[j+10]
        // 窗口里 W[j] = 0 号、W[j+7] = 7 号、W[j+13] = 13 号、W[j+3] = 3 号、W[j+10] = 10 号
        assign w_new = p1(w0 ^ w7 ^ rotl(w13, 15)) ^ rotl(w3, 7) ^ w10;

        always_ff @(posedge clk) begin
            if (rst) v_q[j + 1] <= 1'b0;
            else     v_q[j + 1] <= v_q[j];
            st_q[j + 1]  <= st_next;
            w_q[j + 1]   <= {w_q[j][479:0], w_new};
            tag_q[j + 1] <= tag_q[j];
        end
    end

    `undef W
    `undef S

    assign out_valid = v_q[64];
    assign out_state = st_q[64];
    assign out_tag   = tag_q[64];

endmodule

`default_nettype wire
