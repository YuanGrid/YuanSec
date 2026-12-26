// NTT 域点乘单元（ML-KEM FIPS 203 算法 12 / ML-DSA FIPS 204 算法 11）
//
// ML-KEM（q = 3329，12 位）：每一对基（2j, 2j+1）是一个复数样的乘法
//     c[2j]   = a[2j]·b[2j] + a[2j+1]·b[2j+1]·γ_j   (mod q)
//     c[2j+1] = a[2j]·b[2j+1] + a[2j+1]·b[2j]       (mod q)
//   γ_j = ζ^(2·BitRev7(j)+1) mod q，ζ = 17（FIPS 203 附录 A）。γ 表 128 项写成模块内 localparam ROM，
//   和 code/pqc/simulator/polynomial_ring.c 的 gamma_table[] 逐项相同（2026-12-12 用 Python 逐项核对）。
//   γ 也可以从 gamma_in 端口逐拍喂（gamma_ext = 1，换表 / 调试用）；DSA 没有 γ，该端口忽略。
// ML-DSA（q = 8380417，23 位）：c[i] = a[i]·b[i]（mod q），逐系数，没有 γ、没有交叉项。
//
// 结构（节拍和接口格式与 lattice_ntt 一致：一拍 4 个系数、无反压）：
//   装载 A / B 各 64 拍（两块 polynomial_memory 完全独立，可以同拍装载）
//     → start → 计算 64 拍（每拍 4 个系数：KEM 2 对、DSA 4 个独立乘积）
//     → 排空（等在途的最后几笔写回）→ 卸载 64 拍（从 A 的存储读，可选 MOD±）→ done
//   结果写回 A 的存储（点乘逐下标运算，读写地址天然错开一个流水线延迟），比再开一块存储省 4 个 RAMB18。
//
// 约减和 ntt_butterfly 是同一套算法、同一组常数：
//   KEM：一次 Barrett，e = (t·5039) >> 24（5039 = floor(2²⁴/3329)，对全部 t < 2²⁴ 成立），
//        t − e·q ∈ [0, 2q)，再条件减一次。γ 乘法的两个操作数都已经是 [0, q) 的规范值，乘积同样 < 2²⁴。
//   DSA：q = 2²³ − 2¹³ + 1 → 2²³ ≡ 8191（mod q），46 位乘积折叠 3 次（46→37→28→24 位，
//        3 次后最大 8445686 < 2q = 16760834），再条件减一次。
//
// 延迟（发布读地址 → 写回存储）：KEM 10 拍、DSA 7 拍；start 到 done（含 64 拍卸载）实测 KEM 138、DSA 135 拍，
// 见 lattice/AGENTS.md。整块点乘 64 拍算完，和 NTT 的一层同速。
//
// 和 lattice_ntt 的差别：装载用 load_ok 挡住（只在 IDLE / DONE 接受），busy 期间拉 a_valid / b_valid
// 不会破坏存储（lattice_ntt 的 load_valid 没有这层保护，见其 AGENTS.md 的说明）。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module poly_pointwise #(
    parameter int Q       = 3329,       // 3329（ML-KEM）或 8380417（ML-DSA）
    parameter int COEFF_W = 12          // 系数位宽：12（KEM）/ 23（DSA）
) (
    input  wire                    clk,
    input  wire                    rst,           // 同步复位，高有效
    // A 操作数装载（一拍 4 个系数，下标 = 4·a_offset .. 4·a_offset+3）；结果也写回这块存储
    input  wire                    a_valid,
    input  wire [5:0]              a_offset,
    input  wire [3:0][COEFF_W-1:0] a_data,
    // B 操作数装载（同格式）
    input  wire                    b_valid,
    input  wire [5:0]              b_offset,
    input  wire [3:0][COEFF_W-1:0] b_data,
    // 控制（start 那一拍锁存）
    input  wire                    start,
    input  wire                    center_out,    // 卸载取 MOD±：(−q/2, q/2]
    input  wire                    gamma_ext,     // γ 取外部输入（KEM；DSA 忽略）
    input  wire [1:0][COEFF_W-1:0] gamma_in,      // 外部 γ：start 后第 s 拍对应 γ[2s] / γ[2s+1]
    // 卸载
    output wire                    out_valid,
    output wire [5:0]              out_offset,
    output logic [3:0][COEFF_W-1:0] out_data,
    // 状态
    output wire                    busy,
    output wire                    done,          // 一拍脉冲
    output wire [15:0]             cycles         // 本次从 start 到 done 的拍数
);

    localparam int  PROD_W = 2 * COEFF_W;
    localparam bit  IS_KEM = (Q == 3329);
    localparam logic [COEFF_W:0] Q_FULL = Q[COEFF_W:0];

    typedef enum logic [2:0] {
        S_IDLE   = 3'd0,
        S_RUN    = 3'd1,          // 发布 64 拍读地址
        S_DRAIN  = 3'd2,          // 等流水线排空
        S_UNLOAD = 3'd3,          // 64 拍
        S_DONE   = 3'd4
    } state_t;

    state_t      state_q;
    logic [5:0]  run_q;           // 计算拍号 0..63
    logic [5:0]  ul_q;            // 卸载拍号 0..63
    logic [6:0]  pending_q;       // 已发布读、还没写回结果的拍数
    logic        center_q, gammax_q;
    logic [15:0] cyc_q;

    // 点乘结果（数据通路末尾的输出寄存器）
    logic                    ow_valid;
    logic [5:0]              ow_idx;
    logic [3:0][COEFF_W-1:0] ow_data;

    // ---------------------------------------------------------------- 约减用的小工具
    // 两个 [0, q) 的值相加再条件减一次（和不超过 2q−2）
    function automatic logic [COEFF_W-1:0] add_mod(input logic [COEFF_W-1:0] x, input logic [COEFF_W-1:0] y);
        logic [COEFF_W:0] s;
        s = {1'b0, x} + {1'b0, y};
        if (s >= Q_FULL) s = s - Q_FULL;
        return s[COEFF_W-1:0];
    endfunction

    // ---------------------------------------------------------------- 存储
    logic [3:0]              rd_en_a, rd_en_b, wr_en_a, wr_en_b;
    logic [3:0][7:0]         rd_idx, wr_idx_a, wr_idx_b;
    logic [3:0][COEFF_W-1:0] rd_data_a, rd_data_b, wr_data_a, wr_data_b;

    logic        issue;
    logic [5:0]  sel_q;

    assign issue = (state_q == S_RUN);

    // 读地址在存储里打一拍，数据出来时 run_q 已经加过 1；下标单独存一份“发地址那一拍”的拍号。
    // 同理，k1 那一拍拿到的数据是「上一拍发地址」的那一组，数据有效位要用 issue_d（比状态机晚一拍），
    // 否则最后一组（下标 252..255）的有效位在流水线里已经是 0，写不回去。
    logic [5:0] ix0;
    logic       issue_d;
    always_ff @(posedge clk) begin
        ix0     <= run_q;
        issue_d <= issue;
    end

    always_comb begin
        sel_q = (state_q == S_UNLOAD) ? ul_q : run_q;
        for (int i = 0; i < 4; i++)
            rd_idx[i] = {sel_q, 2'(i)};
        rd_en_a = ((state_q == S_RUN) || (state_q == S_UNLOAD)) ? 4'b1111 : 4'b0000;
        rd_en_b = (state_q == S_RUN) ? 4'b1111 : 4'b0000;
    end

    // 装载只在 IDLE / DONE（busy 期间拉到 a_valid / b_valid 不会破坏存储）
    logic load_ok;
    assign load_ok = (state_q == S_IDLE) || (state_q == S_DONE);

    always_comb begin
        wr_en_a   = 4'b0000;
        wr_idx_a  = '0;
        wr_data_a = '0;
        wr_en_b   = 4'b0000;
        wr_idx_b  = '0;
        wr_data_b = '0;
        if (load_ok && b_valid) begin
            wr_en_b   = 4'b1111;
            for (int i = 0; i < 4; i++) wr_idx_b[i] = {b_offset, 2'(i)};
            wr_data_b = b_data;
        end
        if (load_ok && a_valid) begin
            wr_en_a   = 4'b1111;
            for (int i = 0; i < 4; i++) wr_idx_a[i] = {a_offset, 2'(i)};
            wr_data_a = a_data;
        end else if (ow_valid) begin
            wr_en_a   = 4'b1111;
            for (int i = 0; i < 4; i++) wr_idx_a[i] = {ow_idx, 2'(i)};
            wr_data_a = ow_data;
        end
    end

    polynomial_memory #(.COEFF_W(COEFF_W)) u_mem_a (
        .clk(clk),
        .rd_en(rd_en_a), .rd_index(rd_idx), .rd_data(rd_data_a),
        .wr_en(wr_en_a), .wr_index(wr_idx_a), .wr_data(wr_data_a));

    polynomial_memory #(.COEFF_W(COEFF_W)) u_mem_b (
        .clk(clk),
        .rd_en(rd_en_b), .rd_index(rd_idx), .rd_data(rd_data_b),
        .wr_en(wr_en_b), .wr_index(wr_idx_b), .wr_data(wr_data_b));

    // ---------------------------------------------------------------- 数据通路
    if (IS_KEM) begin : g_kem
        localparam int E_W       = 13;
        localparam int BARRETT_M = 5039;

        // γ_j = 17^(2·BitRev7(j)+1) mod 3329（FIPS 203 附录 A / polynomial_ring.c 的 gamma_table）
        localparam logic [11:0] GAMMA [0:127] = '{
            12'd17, 12'd3312, 12'd2761, 12'd568, 12'd583, 12'd2746, 12'd2649, 12'd680,
            12'd1637, 12'd1692, 12'd723, 12'd2606, 12'd2288, 12'd1041, 12'd1100, 12'd2229,
            12'd1409, 12'd1920, 12'd2662, 12'd667, 12'd3281, 12'd48, 12'd233, 12'd3096,
            12'd756, 12'd2573, 12'd2156, 12'd1173, 12'd3015, 12'd314, 12'd3050, 12'd279,
            12'd1703, 12'd1626, 12'd1651, 12'd1678, 12'd2789, 12'd540, 12'd1789, 12'd1540,
            12'd1847, 12'd1482, 12'd952, 12'd2377, 12'd1461, 12'd1868, 12'd2687, 12'd642,
            12'd939, 12'd2390, 12'd2308, 12'd1021, 12'd2437, 12'd892, 12'd2388, 12'd941,
            12'd733, 12'd2596, 12'd2337, 12'd992, 12'd268, 12'd3061, 12'd641, 12'd2688,
            12'd1584, 12'd1745, 12'd2298, 12'd1031, 12'd2037, 12'd1292, 12'd3220, 12'd109,
            12'd375, 12'd2954, 12'd2549, 12'd780, 12'd2090, 12'd1239, 12'd1645, 12'd1684,
            12'd1063, 12'd2266, 12'd319, 12'd3010, 12'd2773, 12'd556, 12'd757, 12'd2572,
            12'd2099, 12'd1230, 12'd561, 12'd2768, 12'd2466, 12'd863, 12'd2594, 12'd735,
            12'd2804, 12'd525, 12'd1092, 12'd2237, 12'd403, 12'd2926, 12'd1026, 12'd2303,
            12'd1143, 12'd2186, 12'd2150, 12'd1179, 12'd2775, 12'd554, 12'd886, 12'd2443,
            12'd1722, 12'd1607, 12'd1212, 12'd2117, 12'd1874, 12'd1455, 12'd1029, 12'd2300,
            12'd2110, 12'd1219, 12'd2935, 12'd394, 12'd885, 12'd2444, 12'd2154, 12'd1175
        };

        // e·3329 = e·(2¹¹+2¹⁰+2⁸+1)，纯移位加
        function automatic logic [PROD_W-1:0] times_q(input logic [E_W-1:0] e);
            return PROD_W'((24'(e) << 11) + (24'(e) << 10) + (24'(e) << 8) + 24'(e));
        endfunction

        // t ∈ [0, 2q) 条件减回 [0, q)
        function automatic logic [11:0] fold_q(input logic [PROD_W-1:0] t);
            return (t >= PROD_W'(Q)) ? (t[11:0] - 12'(Q)) : t[11:0];
        endfunction

        // ---- 数据拍：两个 γ（第 0 对 = γ[2s]、第 1 对 = γ[2s+1]）
        logic [1:0][11:0] gext_q;
        logic [6:0]       gi_a, gi_b;
        logic [11:0]      gv_a, gv_b;
        logic [1:0][11:0] gd;

        always_ff @(posedge clk) begin
            gext_q <= gamma_in;
            gi_a   <= {run_q, 1'b0};
            gi_b   <= {run_q, 1'b0} + 7'd1;
        end

        assign gv_a = GAMMA[gi_a];
        assign gv_b = GAMMA[gi_b];
        assign gd   = gammax_q ? gext_q : {gv_b, gv_a};

        // ---- k1：四个乘积（a0b0、a1b1、a0b1、a1b0），两对各一份
        logic              v1;
        logic [5:0]        ix1;
        logic [1:0][11:0]  g1;
        logic [1:0][PROD_W-1:0] p00_1, p11_1, p01_1, p10_1;

        (* use_dsp = "yes" *) always_ff @(posedge clk) begin
            if (rst) v1 <= 1'b0;
            else     v1 <= issue_d;
            ix1 <= ix0;
            g1  <= gd;
            for (int pr = 0; pr < 2; pr++) begin
                p00_1[pr] <= rd_data_a[2 * pr]     * rd_data_b[2 * pr];
                p11_1[pr] <= rd_data_a[2 * pr + 1] * rd_data_b[2 * pr + 1];
                p01_1[pr] <= rd_data_a[2 * pr]     * rd_data_b[2 * pr + 1];
                p10_1[pr] <= rd_data_a[2 * pr + 1] * rd_data_b[2 * pr];
            end
        end

        // ---- k2：Barrett 估值 e = (t·5039) >> 24，同时把乘积延迟一拍
        logic                   v2;
        logic [5:0]             ix2;
        logic [1:0][11:0]       g2;
        logic [1:0][PROD_W-1:0] q00_2, q11_2, q01_2, q10_2;
        logic [1:0][E_W-1:0]    e00_2, e11_2, e01_2, e10_2;

        (* use_dsp = "yes" *) always_ff @(posedge clk) begin
            for (int pr = 0; pr < 2; pr++) begin
                e00_2[pr] <= E_W'((48'(p00_1[pr]) * 48'(BARRETT_M)) >> 24);
                e11_2[pr] <= E_W'((48'(p11_1[pr]) * 48'(BARRETT_M)) >> 24);
                e01_2[pr] <= E_W'((48'(p01_1[pr]) * 48'(BARRETT_M)) >> 24);
                e10_2[pr] <= E_W'((48'(p10_1[pr]) * 48'(BARRETT_M)) >> 24);
            end
        end

        always_ff @(posedge clk) begin
            if (rst) v2 <= 1'b0;
            else     v2 <= v1;
            ix2    <= ix1;
            g2     <= g1;
            q00_2  <= p00_1;
            q11_2  <= p11_1;
            q01_2  <= p01_1;
            q10_2  <= p10_1;
        end

        // ---- k3：t − e·q ∈ [0, 2q)
        logic                   v3;
        logic [5:0]             ix3;
        logic [1:0][11:0]       g3;
        logic [1:0][PROD_W-1:0] r00_3, r11_3, r01_3, r10_3;

        always_ff @(posedge clk) begin
            if (rst) v3 <= 1'b0;
            else     v3 <= v2;
            ix3 <= ix2;
            g3  <= g2;
            for (int pr = 0; pr < 2; pr++) begin
                r00_3[pr] <= q00_2[pr] - times_q(e00_2[pr]);
                r11_3[pr] <= q11_2[pr] - times_q(e11_2[pr]);
                r01_3[pr] <= q01_2[pr] - times_q(e01_2[pr]);
                r10_3[pr] <= q10_2[pr] - times_q(e10_2[pr]);
            end
        end

        // ---- k4：条件减回 [0, q)；a1b1 的约减值直接乘 γ（两个操作数都是 [0, q)）
        logic                   v4;
        logic [5:0]             ix4;
        logic [1:0][11:0]       c00_4, c01_4, c10_4;
        logic [1:0][PROD_W-1:0] gp_4;

        (* use_dsp = "yes" *) always_ff @(posedge clk) begin
            for (int pr = 0; pr < 2; pr++)
                gp_4[pr] <= fold_q(r11_3[pr]) * g3[pr];
        end

        always_ff @(posedge clk) begin
            if (rst) v4 <= 1'b0;
            else     v4 <= v3;
            ix4 <= ix3;
            for (int pr = 0; pr < 2; pr++) begin
                c00_4[pr] <= fold_q(r00_3[pr]);
                c01_4[pr] <= fold_q(r01_3[pr]);
                c10_4[pr] <= fold_q(r10_3[pr]);
            end
        end

        // ---- k5：c1 = a0b1 + a1b0 到此算完；γ 乘积走第二遍 Barrett
        logic                   v5;
        logic [5:0]             ix5;
        logic [1:0][11:0]       c1_5, c00_5;
        logic [1:0][PROD_W-1:0] gq_5;
        logic [1:0][E_W-1:0]    ge_5;

        (* use_dsp = "yes" *) always_ff @(posedge clk) begin
            for (int pr = 0; pr < 2; pr++)
                ge_5[pr] <= E_W'((48'(gp_4[pr]) * 48'(BARRETT_M)) >> 24);
        end

        always_ff @(posedge clk) begin
            if (rst) v5 <= 1'b0;
            else     v5 <= v4;
            ix5 <= ix4;
            for (int pr = 0; pr < 2; pr++) begin
                c1_5[pr]  <= add_mod(c01_4[pr], c10_4[pr]);
                c00_5[pr] <= c00_4[pr];
                gq_5[pr]  <= gp_4[pr];
            end
        end

        // ---- k6：γ 乘积的条件减
        logic              v6;
        logic [5:0]        ix6;
        logic [1:0][11:0]  gv_6, c1_6, c00_6;

        always_ff @(posedge clk) begin
            if (rst) v6 <= 1'b0;
            else     v6 <= v5;
            ix6 <= ix5;
            for (int pr = 0; pr < 2; pr++) begin
                gv_6[pr]  <= fold_q(gq_5[pr] - times_q(ge_5[pr]));
                c1_6[pr]  <= c1_5[pr];
                c00_6[pr] <= c00_5[pr];
            end
        end

        // ---- k7：c0 = a0b0 + a1b1·γ
        logic              v7;
        logic [5:0]        ix7;
        logic [1:0][11:0]  c0_7, c1_7;

        always_ff @(posedge clk) begin
            if (rst) v7 <= 1'b0;
            else     v7 <= v6;
            ix7 <= ix6;
            for (int pr = 0; pr < 2; pr++) begin
                c0_7[pr] <= add_mod(c00_6[pr], gv_6[pr]);
                c1_7[pr] <= c1_6[pr];
            end
        end

        // ---- k8：输出寄存器，下一拍写回存储
        logic [5:0] k_idx;
        logic       k_vld;

        always_ff @(posedge clk) begin
            if (rst) k_vld <= 1'b0;
            else     k_vld <= v7;
            k_idx   <= ix7;
            ow_data <= {c1_7[1], c0_7[1], c1_7[0], c0_7[0]};
        end

        assign ow_valid = k_vld;
        assign ow_idx   = k_idx;
    end else begin : g_dsa
        localparam int FOLD_M = 8191;              // 2²³ mod 8380417

        // ---- k1a：BRAM 读口先寄存一拍（2026-12-22 时序整改）
        // 原来 BRAM 读数据经体选 mux 直接进 23×23 乘法（两个 DSP 级联），DSA OOC WNS 只有 +0.117 ns。
        // 读数据先打一拍再乘，切断了 BRAM → DSP 的长路径；为了保持流水线延迟仍是 7 拍、
        // 周期数不变（135），把原来的 k4（折叠 3 + 条件减）和 k5（输出寄存器）合并成一级：输出数据
        // 直接写进 ow_data，有效位 / 下标 / 乘积都对齐到同一拍。
        logic [3:0][COEFF_W-1:0] rd_qa, rd_qb;
        logic                    v1a;
        logic [5:0]              ix1a;

        always_ff @(posedge clk) begin
            if (rst) v1a <= 1'b0;
            else     v1a <= issue_d;
            ix1a <= ix0;
            for (int i = 0; i < 4; i++) begin
                rd_qa[i] <= rd_data_a[i];
                rd_qb[i] <= rd_data_b[i];
            end
        end

        // ---- k1：逐系数乘积
        logic                   v1;
        logic [5:0]             ix1;
        logic [3:0][PROD_W-1:0] p_1;

        (* use_dsp = "yes" *) always_ff @(posedge clk) begin
            if (rst) v1 <= 1'b0;
            else     v1 <= v1a;
            ix1 <= ix1a;
            for (int i = 0; i < 4; i++)
                p_1[i] <= rd_qa[i] * rd_qb[i];
        end

        // ---- k2：折叠 1（46 → 37 位）
        logic                    v2;
        logic [5:0]              ix2;
        logic [3:0][36:0]        r2_2;

        always_ff @(posedge clk) begin
            if (rst) v2 <= 1'b0;
            else     v2 <= v1;
            ix2 <= ix1;
            for (int i = 0; i < 4; i++)
                r2_2[i] <= {14'd0, p_1[i][22:0]} + 37'((48'(FOLD_M) * 48'(p_1[i][PROD_W-1:23])));
        end

        // ---- k3：折叠 2（37 → 28 位）
        logic                    v3;
        logic [5:0]              ix3;
        logic [3:0][27:0]        r3_3;

        always_ff @(posedge clk) begin
            if (rst) v3 <= 1'b0;
            else     v3 <= v2;
            ix3 <= ix2;
            for (int i = 0; i < 4; i++)
                r3_3[i] <= {5'd0, r2_2[i][22:0]} + 28'((48'(FOLD_M) * 48'(r2_2[i][36:23])));
        end

        // ---- k4：折叠 3（28 → 24 位，最大 8445686 < 2q）+ 条件减 + 输出寄存器
        // （原 k4 的 r4_4 和 k5 的 ow_data 合并，抵消上面新增的读数据寄存器那一拍）
        logic [3:0][23:0]        f3_w;
        logic [3:0][COEFF_W-1:0] f4_w;
        logic                    k_vld;

        always_comb begin
            for (int i = 0; i < 4; i++) begin
                f3_w[i] = r3_3[i][22:0] + 24'((48'(FOLD_M) * 48'(r3_3[i][27:23])));
                f4_w[i] = (f3_w[i] >= 24'(Q)) ? (f3_w[i][COEFF_W-1:0] - COEFF_W'(Q))
                                              : f3_w[i][COEFF_W-1:0];
            end
        end

        always_ff @(posedge clk) begin
            if (rst) k_vld <= 1'b0;
            else     k_vld <= v3;
            ow_idx  <= ix3;
            ow_data <= f4_w;
        end

        assign ow_valid = k_vld;

        // DSA 没有 γ：把 KEM 专用输入 / 锁存显式接掉，避免 lint 的未用信号告警
        logic unused_dsa;
        assign unused_dsa = &{1'b0, gamma_ext, gamma_in, gammax_q};
    end

    // ---------------------------------------------------------------- 卸载（MOD± 可选）
    logic       out_valid_q;
    logic [5:0] out_off_q;

    always_ff @(posedge clk) begin
        out_valid_q <= (state_q == S_UNLOAD);
        out_off_q   <= ul_q;
    end

    function automatic logic [COEFF_W-1:0] center(input logic [COEFF_W-1:0] v);
        logic [COEFF_W-1:0] c;
        c = v;
        if (v > COEFF_W'((Q - 1) / 2)) c = v - COEFF_W'(Q);
        return c;
    endfunction

    always_comb begin
        for (int i = 0; i < 4; i++)
            out_data[i] = center_q ? center(rd_data_a[i]) : rd_data_a[i];
    end

    assign out_valid  = out_valid_q;
    assign out_offset = out_off_q;

    // ---------------------------------------------------------------- 在途计数（排空判定）
    always_ff @(posedge clk) begin
        if (rst) pending_q <= '0;
        else begin
            case ({issue && !ow_valid, !issue && ow_valid})
                2'b10:   pending_q <= pending_q + 7'd1;
                2'b01:   pending_q <= pending_q - 7'd1;
                default: pending_q <= pending_q;
            endcase
        end
    end

    // ---------------------------------------------------------------- 主状态机
    always_ff @(posedge clk) begin
        if (rst) begin
            state_q  <= S_IDLE;
            run_q    <= '0;
            ul_q     <= '0;
            center_q <= 1'b0;
            gammax_q <= 1'b0;
            cyc_q    <= '0;
        end else begin
            unique case (state_q)
                S_IDLE: begin
                    if (start) begin
                        state_q  <= S_RUN;
                        run_q    <= '0;
                        ul_q     <= '0;
                        center_q <= center_out;
                        gammax_q <= gamma_ext;
                        cyc_q    <= '0;
                    end
                end
                S_RUN: begin
                    cyc_q <= cyc_q + 16'd1;
                    if (run_q == 6'd63) state_q <= S_DRAIN;
                    else                run_q   <= run_q + 6'd1;
                end
                S_DRAIN: begin
                    cyc_q <= cyc_q + 16'd1;
                    if (pending_q == 7'd0) begin
                        state_q <= S_UNLOAD;
                        ul_q    <= '0;
                    end
                end
                S_UNLOAD: begin
                    cyc_q <= cyc_q + 16'd1;
                    if (ul_q == 6'd63) state_q <= S_DONE;
                    else               ul_q    <= ul_q + 6'd1;
                end
                S_DONE: state_q <= S_IDLE;
                default: state_q <= S_IDLE;
            endcase
        end
    end

    assign busy   = (state_q != S_IDLE);
    assign done   = (state_q == S_DONE);
    assign cycles = cyc_q;

endmodule

`default_nettype wire
