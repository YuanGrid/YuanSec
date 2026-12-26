// ML-DSA 多项式位打包（FIPS 204 算法 16 BitPack，d = 1..20）
//
// 与 ML-KEM 的 poly_encode 分开：ML-DSA 的 z 系数按 v = γ1 − z 打包成 20 位（γ1 = 2^19），
// 需要 20 位系数，而 ML-KEM 那一路是 12 位（B0031 时序余量只有 +0.019 ns，不动它）。
// 这里只管「256 个 d 位无符号字段 → 32d 字节（4d 个 64 位字）」，w − b / γ1 − z 的偏移由控制器算好送进来。
//
// 每拍 4 个系数（in_data[i] 是系数 4·拍号 + i，共 64 拍），输出 64 位字流，共 4d 个字。
// 结构照抄 poly_encode 的两级流水（字段寄存 → 累加器），d = 20 时每拍字段 80 位。
// 累加器取 160 位（比 poly_encode 的 128 大）：in_ready 留出 80 位余量（ACC_W − 4·20 = 80 ≥ 63），
// 保证 acc 不足 64 位时总能再收字段，不会卡在「不到 64 又不让收」的死锁上。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module dsa_pack #(
    parameter int COEFF_W = 20
) (
    input  wire                    clk,
    input  wire                    rst,
    input  wire                    start,
    input  wire [4:0]              d,             // 字段位宽 1..COEFF_W
    input  wire                    in_valid,
    input  wire [3:0][COEFF_W-1:0] in_data,
    output wire                    in_ready,
    output wire                    out_valid,
    output wire [63:0]             out_data,
    output wire                    out_last,
    input  wire                    out_ready,
    output wire                    busy,
    output wire                    done,
    output wire [15:0]             cycles
);

    localparam int ACC_W = 160;   // 128 不够：d=20 字段 80 位，acc 在 49..63 时放不下 80 位会死锁

    logic [4:0]       d_q;
    logic             busy_q, done_q;
    logic [15:0]      cyc_q;
    logic [ACC_W-1:0] acc_q;
    logic [7:0]       acc_cnt_q;
    logic [7:0]       word_q;

    // 第 1 拍：4 个系数 → 4d 位字段（寄存）
    logic [COEFF_W-1:0]   mask_c;
    logic [4*COEFF_W-1:0] fields_c;
    logic [7:0]           field_bits;

    always_comb begin
        field_bits = {1'b0, d_q, 2'b00};    // 4·d（最大 80）
        mask_c = COEFF_W'((COEFF_W'(1) << d_q) - 1'b1);
        fields_c = '0;
        for (int i = 0; i < 4; i++)
            fields_c = fields_c | ((4*COEFF_W)'(in_data[i] & mask_c) << (32'(d_q) * 32'(i)));
    end

    // 第 2 拍：128 位累加器
    logic                 acc_push, acc_pop;
    logic [ACC_W-1:0]     acc_nxt;
    logic [4*COEFF_W-1:0] fields_q;
    logic [7:0]           bits_q;
    logic                 push_v_q;
    logic [8:0]           occ;

    assign occ = acc_cnt_q + (push_v_q ? 9'(bits_q) : 9'd0);
    assign in_ready = busy_q && !done_q && (occ <= 9'(ACC_W - 4*COEFF_W));
    assign acc_push = in_valid && in_ready;
    assign out_valid = busy_q && (acc_cnt_q >= 8'd64);
    assign out_data  = acc_q[63:0];
    assign out_last  = (word_q == 8'(4 * d_q) - 8'd1);
    assign acc_pop   = out_valid && out_ready;

    always_comb begin
        acc_nxt = acc_q;
        if (push_v_q) acc_nxt = acc_nxt | (ACC_W'(fields_q) << acc_cnt_q);
        if (acc_pop)  acc_nxt = acc_nxt >> 64;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            d_q       <= 5'd0;
            busy_q    <= 1'b0;
            done_q    <= 1'b0;
            cyc_q     <= '0;
            acc_q     <= '0;
            acc_cnt_q <= '0;
            word_q    <= '0;
            fields_q  <= '0;
            bits_q    <= '0;
            push_v_q  <= 1'b0;
        end else if (start) begin
            d_q       <= d;
            busy_q    <= 1'b1;
            done_q    <= 1'b0;
            cyc_q     <= '0;
            acc_q     <= '0;
            acc_cnt_q <= '0;
            word_q    <= '0;
            push_v_q  <= 1'b0;
        end else if (busy_q && !done_q) begin
            cyc_q     <= cyc_q + 16'd1;
            acc_q     <= acc_nxt;
            acc_cnt_q <= acc_cnt_q + (push_v_q ? bits_q : 8'd0) - (acc_pop ? 8'd64 : 8'd0);
            push_v_q  <= acc_push;
            if (acc_push) begin
                fields_q <= fields_c;
                bits_q   <= field_bits;
            end
            if (acc_pop) begin
                word_q <= word_q + 8'd1;
                if (word_q == 8'(4 * d_q) - 8'd1) begin
                    busy_q <= 1'b0;
                    done_q <= 1'b1;
                end
            end
        end else begin
            done_q   <= 1'b0;
            push_v_q <= 1'b0;
        end
    end

    assign busy   = busy_q;
    assign done   = done_q;
    assign cycles = cyc_q;

endmodule

`default_nettype wire
