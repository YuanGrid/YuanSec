// ML-DSA 范数检查（FIPS 204 算法 14 的 ‖·‖∞）：流式取 256 个模 q 系数的最大绝对值
//
// 每拍收 4 个系数（64 拍），输出 max|c|（模 q 表示下 c > (q−1)/2 时取 q−c）。
// 控制器在签名里检查 ‖z‖∞ < γ1 − β、‖r0‖∞ < γ2 − β、‖ct0‖∞ < γ2 用。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module dsa_norm #(
    parameter int COEFF_W = 23
) (
    input  wire                    clk,
    input  wire                    rst,
    input  wire                    start,
    input  wire                    in_valid,
    input  wire [3:0][COEFF_W-1:0] in_data,
    output wire                    in_ready,
    output wire [COEFF_W-1:0]      max_abs,
    output wire                    busy,
    output wire                    done,
    output wire [15:0]             cycles
);

    localparam logic [COEFF_W-1:0] Q  = COEFF_W'(8380417);
    localparam logic [COEFF_W-1:0] QH = COEFF_W'(4190208);    // (q−1)/2

    logic               busy_q, done_q;
    logic [15:0]        cyc_q;
    logic [6:0]         cnt_q;
    logic [COEFF_W-1:0] max_q;

    assign in_ready = busy_q && !done_q && (cnt_q < 7'd64);

    function automatic logic [COEFF_W-1:0] abs_q(input logic [COEFF_W-1:0] c);
        abs_q = (c > QH) ? (Q - c) : c;
    endfunction

    logic [COEFF_W-1:0] a0, a1, a2, a3, m01, m23, m_c;
    always_comb begin
        a0  = abs_q(in_data[0]);
        a1  = abs_q(in_data[1]);
        a2  = abs_q(in_data[2]);
        a3  = abs_q(in_data[3]);
        m01 = (a1 > a0) ? a1 : a0;
        m23 = (a3 > a2) ? a3 : a2;
        m_c = (m23 > m01) ? m23 : m01;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            busy_q <= 1'b0; done_q <= 1'b0; cyc_q <= '0; cnt_q <= '0; max_q <= '0;
        end else if (start) begin
            busy_q <= 1'b1; done_q <= 1'b0; cyc_q <= '0; cnt_q <= '0; max_q <= '0;
        end else if (busy_q && !done_q) begin
            cyc_q <= cyc_q + 16'd1;
            if (in_valid && in_ready) begin
                cnt_q <= cnt_q + 7'd1;
                if (m_c > max_q) max_q <= m_c;
                if (cnt_q == 7'd63) begin
                    busy_q <= 1'b0;
                    done_q <= 1'b1;
                end
            end
        end else begin
            done_q <= 1'b0;
        end
    end

    assign max_abs = max_q;
    assign busy    = busy_q;
    assign done    = done_q;
    assign cycles  = cyc_q;

endmodule

`default_nettype wire
