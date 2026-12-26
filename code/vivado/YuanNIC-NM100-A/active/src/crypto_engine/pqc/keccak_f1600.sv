// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// Keccak-f[1600] 置换核（FIPS 202 §3）—— ML-KEM / ML-DSA 共用的哈希底座。
//
// 两种实现由 UNROLLED 选择，延迟都是 **24 个周期**（in_valid 之后第 24 拍出 out_valid）：
//   - UNROLLED = 0（默认，迭代式）：1 个轮函数 + 1600 位状态 + 活动标志。
//     一块占 24 拍，期间 in_ready = 0；OOC 实测 3,299 LUT / 1,630 寄存器，WNS +0.814ns@250MHz。
//     PQC 是握手时才做哈希，这个吞吐够用（250MHz、24 拍一块：SHAKE128 约 1.75 GB/s、SHA3-256 约 1.42 GB/s）。
//   - UNROLLED = 1（全展开）：24 级流水线，每级 1 个轮函数 + 1600 位状态，每拍进一块。
//     面积是迭代式的 16 倍（2026-12-10 同环境 OOC 综合 53,760 LUT、38,424 个 FDRE，占器件 13.6% LUT /
//     4.9% 寄存器），但 place_design 在 Phase 1.2 跑了一个半小时都没出结果（每级 25 个 lane 全交叉走线，
//     拥塞极重），**不能进器件**，只留作仿真里和迭代式交叉验证、以及以后布线资源宽裕时的加速选项。
//     平时 xpr 里只放迭代式。
//
// 结构：第 s 级做第 r 轮（s = 1 时从 in_state 取数、r = 0；否则取上一级的结果、r = 上一级 r + 1），
// 常数移位（rho）和走线换位（pi）都用 generate 里的 localparam 常数算，是纯走线，没有桶形移位器；
// RC / rho 表是 localparam 数组，按 lane 编号 n = x + 5y 排。
//
// 轮函数（FIPS 202 §3.2）：
//   theta：C[x] = A[x,0]⊕…⊕A[x,4]，D[x] = C[x−1] ⊕ rot(C[x+1], 1)，A' = A ⊕ D
//   rho+pi：源 lane n_s = x+5y 搬到目标 lane n_d = y + 5·((2x+3y) mod 5)，同时循环左移 r[x][y] 位
//   chi：A''[x,y] = B[x,y] ⊕ (¬B[x+1,y] & B[x+2,y])
//   iota：A''[0,0] ^= RC[轮号]
//
// 状态排布：lane n = x + 5y 占 in_state / out_state 的 [64n +: 64]（lane 0 是最低 64 位），
// 和 FIPS 202 的 lane 编号、小端字节序一一对应，和 SHA3 海绵内部的排布相同。
//
// 复位：同步、高有效。只复位 valid 延迟链和活动标志，状态寄存器由使能门控、不复位（省布线）。
// 参考实现 / 仿真：test/fpga_simulation/testbench/pqc_keccak_tests.py（纯 Python 的 Keccak-f 对照）。
`timescale 1ns / 1ps
`default_nettype none

module keccak_f1600 #(
    parameter bit UNROLLED      = 1'b0,         // 1 = 24 级全展开流水线；0 = 单轮迭代
    parameter bit EXPOSE_ROUNDS = 1'b0           // 1 = 引出各级状态寄存器（调试 / 逐轮比对）
) (
    input  wire                                     clk,
    input  wire                                     rst,
    input  wire                                     in_valid,
    input  wire [1599:0]                            in_state,
    output wire                                     in_ready,     // 迭代式在 24 拍运算期间为 0
    output wire                                     out_valid,
    output wire [1599:0]                            out_state,
    // 各级状态寄存器：第 i 级（迭代式只有 1 级）在 [1600*(i-1) +: 1600]
    output wire [(1600 * (UNROLLED ? 24 : 1)) - 1:0] out_rounds
);

    // ---------------------------------------------------------------- 常量表
    // 轮常数 RC[r]（FIPS 202 §3.2.5，24 轮）
    localparam logic [63:0] RC [24] = '{
        64'h0000000000000001, 64'h0000000000008082, 64'h800000000000808a, 64'h8000000080008000,
        64'h000000000000808b, 64'h0000000080000001, 64'h8000000080008081, 64'h8000000000008009,
        64'h000000000000008a, 64'h0000000000000088, 64'h0000000080008009, 64'h000000008000000a,
        64'h000000008000808b, 64'h800000000000008b, 64'h8000000000008089, 64'h8000000000008003,
        64'h8000000000008002, 64'h8000000000000080, 64'h000000000000800a, 64'h800000008000000a,
        64'h8000000080008081, 64'h8000000000008080, 64'h0000000080000001, 64'h8000000080008008
    };

    // rho 移位量表，按 lane 编号 n = x + 5y 排（即 r[x][y]）
    localparam logic [5:0] RHO [25] = '{
        6'd0,  6'd1,  6'd62, 6'd28, 6'd27,
        6'd36, 6'd44, 6'd6,  6'd55, 6'd20,
        6'd3,  6'd10, 6'd43, 6'd25, 6'd39,
        6'd41, 6'd45, 6'd15, 6'd21, 6'd8,
        6'd18, 6'd2,  6'd61, 6'd56, 6'd14
    };

    localparam int NS = UNROLLED ? 24 : 1;      // 流水线级数 = 同时在算的轮数

    // ---------------------------------------------------------------- 寄存器
    logic [1599:0] st_q [1:NS];                 // 第 i 级本轮算完的状态
    logic [4:0]    ri_q [1:NS];                 // 迭代式：第 i 级刚算完的轮号
    logic [23:0]   v_q;                         // 收块的 24 拍延迟链，v_q[23] 即 out_valid
    logic          act_q;                       // 迭代式：一块还在算
    logic          fb_sel;                      // 迭代式：第 1 级的输入取本级反馈
    wire           done_q;                      // 迭代式：第 23 轮已经算完（本拍出结果）

    assign out_valid = v_q[23];                 // 收块那一拍之后第 24 拍出结果
    assign out_state = st_q[NS];
    assign done_q    = ~UNROLLED & act_q & (ri_q[NS] == 5'd23);
    // 迭代式在最后一轮算完的那一拍就放开 in_ready：下一块在同一拍从第 0 轮开始，背靠背无空隙
    assign in_ready  = UNROLLED ? 1'b1 : (~act_q | done_q);

    wire in_acc = in_valid & in_ready;          // 本拍确实收下一个新块
    // 第 1 级的输入：只有既在算、又没来新块时才取反馈
    assign fb_sel = ~UNROLLED & act_q & ~in_acc;

    // 流水线使能：全展开每拍都推进；迭代式只在有块时推进，最后一轮算完就停（不空转）
    wire pipe_act = UNROLLED ? 1'b1 : (in_acc | (act_q & ~done_q));

    // ---------------------------------------------------------------- 各级输入 / 轮号
    for (genvar s = 1; s <= NS; s++) begin : g_stage
        logic [1599:0] s_in;
        logic [4:0]    r_in;
        logic [63:0]   rc;
        logic [63:0]   c [0:4];                 // theta 的列奇偶
        logic [63:0]   d [0:4];                 // theta 的列混入
        logic [63:0]   b [0:24];                // rho+pi 之后、按目标 lane 排
        logic [1599:0] s_out;

        if (UNROLLED) begin : g_fix
            // 全展开：每级固定一轮，轮号是常数，没有反馈
            if (s == 1) begin : g_u_first
                assign s_in = in_state;
            end else begin : g_u_next
                assign s_in = st_q[s - 1];
            end
            assign r_in = 5'(s - 1);
        end else begin : g_itr
            // 迭代：只有第 1 级，输入在有块时取本级反馈（第 24 轮算完就停）
            assign s_in = fb_sel ? st_q[NS] : in_state;
            assign r_in = fb_sel ? ((ri_q[NS] == 5'd23) ? 5'd0 : (ri_q[NS] + 5'd1)) : 5'd0;
        end

        // 全展开时 r_in 是常数，这里折成常数而不是 24 选 1
        assign rc = RC[r_in];

        // theta：列奇偶 C[x] = A[x,0] ⊕ A[x,1] ⊕ … ⊕ A[x,4]
        for (genvar x = 0; x < 5; x++) begin : g_theta_c
            assign c[x] = s_in[64 * x        +: 64] ^ s_in[64 * (x + 5)  +: 64]
                        ^ s_in[64 * (x + 10) +: 64] ^ s_in[64 * (x + 15) +: 64]
                        ^ s_in[64 * (x + 20) +: 64];
        end
        // D[x] = C[x−1] ⊕ rot(C[x+1], 1)
        for (genvar x = 0; x < 5; x++) begin : g_theta_d
            localparam int XP = (x + 4) % 5;
            localparam int XN = (x + 1) % 5;
            assign d[x] = c[XP] ^ {c[XN][62:0], c[XN][63]};
        end
        // rho + pi：源 lane n_s = x+5y 搬到目标 lane n_d = y + 5·((2x+3y) mod 5)，同时循环左移 r[x][y] 位
        for (genvar x = 0; x < 5; x++) begin : g_rho_src
            for (genvar y = 0; y < 5; y++) begin : g_rho_pi
                localparam int RR  = 32'(RHO[x + 5 * y]);
                localparam int NXD = y;
                localparam int NYD = (2 * x + 3 * y) % 5;
                logic [63:0] v;
                assign v = s_in[64 * (x + 5 * y) +: 64] ^ d[x];
                if (RR == 0) begin : g_norot
                    assign b[NXD + 5 * NYD] = v;                              // 不移位：纯走线
                end else begin : g_rot
                    assign b[NXD + 5 * NYD] = {v[63 - RR:0], v[63:63 - RR + 1]};
                end
            end
        end

        // chi + iota：A''[x,y] = B[x,y] ⊕ (¬B[x+1,y] & B[x+2,y])，lane 0 上叠轮常数
        always_comb begin
            s_out[63:0] = b[0] ^ (~b[1] & b[2]) ^ rc;
            for (int n = 1; n < 25; n++)
                s_out[64 * n +: 64] = b[n] ^ (~b[(n % 5 + 1) % 5 + 5 * (n / 5)] & b[(n % 5 + 2) % 5 + 5 * (n / 5)]);
        end

        if (UNROLLED) begin : g_ff_u
            always_ff @(posedge clk) begin
                st_q[s] <= s_out;                                        // 全展开：每拍推进
                ri_q[s] <= 5'd0;                                         // 轮号是常数，综合时被优化掉
            end
        end else begin : g_ff_i
            always_ff @(posedge clk) begin
                if (pipe_act) begin
                    st_q[s] <= s_out;
                    ri_q[s] <= r_in;
                end
            end
        end
    end

    // ---------------------------------------------------------------- valid 延迟链 / 活动标志
    always_ff @(posedge clk) begin
        if (rst) begin
            v_q   <= 24'b0;
            act_q <= 1'b0;
        end else begin
            for (int i = 0; i < 23; i++) v_q[i + 1] <= v_q[i];
            v_q[0] <= in_acc;                            // 只记握手成功的块（in_ready=0 时送进来的不算）
            if (UNROLLED)      act_q <= 1'b0;
            else if (in_valid) act_q <= 1'b1;
            else if (done_q)   act_q <= 1'b0;            // 第 24 轮算完
        end
    end

    // ---------------------------------------------------------------- 各级状态（可选）
    generate
        if (EXPOSE_ROUNDS) begin : g_trace
            for (genvar s = 1; s <= NS; s++) begin : g_trace_stage
                assign out_rounds[1600 * (s - 1) +: 1600] = st_q[s];
            end
        end else begin : g_no_trace
            for (genvar s = 1; s <= NS; s++) begin : g_zero
                assign out_rounds[1600 * (s - 1) +: 1600] = 1600'b0;
            end
        end
    endgenerate

endmodule

`default_nettype wire
