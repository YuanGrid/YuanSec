// 采样单元：从 SHAKE 的 64 位字流里取出 256 个系数（FIPS 203 算法 7 / 8、FIPS 204 算法 30 / 31）
//
// 输入是 SHAKE 挤出的 64 位字流（字内小端：字节流第 k 个字节 = 字流第 k 个字节，即位 [8k+7:8k]）。
// 输出一拍一个系数、无反压（out_valid 那拍控制器必须收）。模式按模数分：
//   Q = 3329（ML-KEM）
//     0 SamplePolyCBD_η=2：每 4 位算 x(2 位) − y(2 位)，共 64 字节
//     1 SamplePolyCBD_η=3：每 6 位算 x(3 位) − y(3 位)，共 192 字节
//     2 SampleNTT：每 3 字节两个 12 位候选 d1 = b0 | (b1 & 0x0F) << 8、d2 = (b1 >> 4) | b2 << 4，
//       各 < q 才接受（FIPS 203 算法 7）
//   Q = 8380417（ML-DSA）
//     0 RejNTTPoly：每 3 字节一个 23 位候选 b0 | b1 << 8 | (b2 & 0x7F) << 16，< q 才接受（算法 30）
//     1 RejBoundedPoly η=2：每半字节一个候选，n < 15 接受，值 = 2 − (n mod 5)（算法 31 / 15）
//     2 RejBoundedPoly η=4：每半字节一个候选，n < 9 接受，值 = 4 − n
// 输出一律是 [0, q) 的规范值（CBD / Bounded 的负值加 q），控制器不用再处理符号。
//
// 结构：192 位输入缓冲（攒够一个候选就取数，同时还能再收一个字）+ 8 项系数队列 + 一拍一个出队。
// 队列只用来吸收均匀采样的突发（两个候选都被拒时白耗一拍）。
// 一次采样约 260~300 拍（1 µs 量级），握手阶段几十次，占比可以忽略。
// 参考模型：code/pqc/simulator/polynomial_ring.c 的 ring_sample_cbd / ring_sample_ntt；DSA 用仿真里的 Python 参考。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module rejection_sample #(
    parameter int Q       = 3329,
    parameter int COEFF_W = 12
) (
    input  wire                    clk,
    input  wire                    rst,
    // SHAKE 字流
    input  wire                    in_valid,
    input  wire [63:0]             in_data,
    output wire                    in_ready,
    // 控制
    input  wire                    start,       // 一拍脉冲；busy 时忽略
    input  wire [3:0]              mode,        // 见文件头（start 时锁存）
    // 输出：一拍一个系数
    output wire                    out_valid,
    output wire [COEFF_W-1:0]      out_data,
    output wire [7:0]              out_index,   // 已送出的系数个数（0..255）
    output wire                    busy,
    output wire                    done,        // 第 256 个系数送出那一拍
    output wire [15:0]             cycles
);

    localparam bit IS_KEM = (Q == 3329);

    logic [3:0]   mode_q;
    logic         busy_q, done_q;
    logic [7:0]   n_out_q;
    logic [15:0]  cyc_q;

    // 每个候选要多少位
    logic [7:0] need;
    always_comb begin
        if (IS_KEM) begin
            unique case (mode_q)
                4'd0:    need = 8'd4;               // CBD η=2
                4'd1:    need = 8'd6;               // CBD η=3
                default: need = 8'd24;              // SampleNTT
            endcase
        end else begin
            need = (mode_q == 4'd0) ? 8'd24 : 8'd4; // RejNTT / RejBounded
        end
    end

    // ---------------------------------------------------------------- 输入缓冲
    logic [191:0] buf_q;
    logic [8:0]   cnt_q;

    // ---------------------------------------------------------------- 取数（组合）
    logic [1:0]         n_cand;        // 本拍产生几个候选（1 或 2）
    logic [COEFF_W-1:0] cand0, cand1;
    logic [1:0]         cand_ok;
    logic [7:0]         take;

    // 有符号小整数转 [0, q)：v ∈ [−8, 8]
    function automatic logic [COEFF_W-1:0] to_mod(input logic signed [7:0] v);
        if (v < 0) return COEFF_W'(Q + v);
        return COEFF_W'(v);
    endfunction

    // n mod 5（n < 15）：n − 5·floor(n/5)，floor(n/5) 用查表，n 只有 4 位
    function automatic logic [3:0] mod5(input logic [3:0] n);
        unique case (n)
            4'd0, 4'd5, 4'd10: return 4'd0;
            4'd1, 4'd6, 4'd11: return 4'd1;
            4'd2, 4'd7, 4'd12: return 4'd2;
            4'd3, 4'd8, 4'd13: return 4'd3;
            default:           return 4'd4;
        endcase
    endfunction

    always_comb begin
        n_cand  = 2'd1;
        cand0   = '0;
        cand1   = '0;
        cand_ok = 2'b00;
        take    = need;

        if (IS_KEM) begin
            unique case (mode_q)
                4'd0: begin                                  // CBD η = 2：x = b0+b1、y = b2+b3（不是字段值）
                    logic [1:0] sx, sy;
                    sx = {1'b0, buf_q[0]} + {1'b0, buf_q[1]};
                    sy = {1'b0, buf_q[2]} + {1'b0, buf_q[3]};
                    cand0   = to_mod({6'b0, sx} - {6'b0, sy});
                    cand_ok = 2'b01;
                end
                4'd1: begin                                  // CBD η = 3：x = b0+b1+b2、y = b3+b4+b5
                    logic [1:0] sx, sy;
                    sx = {1'b0, buf_q[0]} + {1'b0, buf_q[1]} + {1'b0, buf_q[2]};
                    sy = {1'b0, buf_q[3]} + {1'b0, buf_q[4]} + {1'b0, buf_q[5]};
                    cand0   = to_mod({6'b0, sx} - {6'b0, sy});
                    cand_ok = 2'b01;
                end
                default: begin                               // SampleNTT
                    n_cand  = 2'd2;
                    cand0   = COEFF_W'(buf_q[11:0]);
                    cand1   = COEFF_W'(buf_q[23:12]);
                    cand_ok = {cand1 < COEFF_W'(Q), cand0 < COEFF_W'(Q)};
                end
            endcase
        end else begin
            unique case (mode_q)
                4'd0: begin                                  // RejNTTPoly
                    cand0   = COEFF_W'(buf_q[22:0]);
                    cand_ok = {1'b0, cand0 < COEFF_W'(Q)};
                end
                4'd1: begin                                  // RejBounded η = 2
                    if (buf_q[3:0] < 4'd15) begin
                        cand0   = to_mod(8'd2 - 8'(mod5(buf_q[3:0])));
                        cand_ok = 2'b01;
                    end
                end
                default: begin                               // RejBounded η = 4
                    if (buf_q[3:0] < 4'd9) begin
                        cand0   = to_mod(8'd4 - 8'(buf_q[3:0]));
                        cand_ok = 2'b01;
                    end
                end
            endcase
        end
    end

    // ---------------------------------------------------------------- 队列
    logic [COEFF_W-1:0] q_mem [0:7];
    logic [3:0]         q_head, q_tail, q_cnt;

    logic               push_en;
    logic [1:0]         push_n;
    logic [COEFF_W-1:0] push_v0, push_v1;

    wire room  = (q_cnt <= 4'd6);
    wire fetch = busy_q && !done_q && (cnt_q >= {1'b0, need}) && room;
    wire pop   = busy_q && !done_q && (q_cnt != 4'd0);

    // 把接受的候选紧凑排放
    always_comb begin
        push_en = 1'b0;
        push_n  = 2'd0;
        push_v0 = '0;
        push_v1 = '0;
        if (fetch) begin
            if (n_cand == 2'd1) begin
                push_en = cand_ok[0];
                push_n  = {1'b0, cand_ok[0]};
                push_v0 = cand0;
            end else begin
                unique case (cand_ok)
                    2'b01:   begin push_en = 1'b1; push_n = 2'd1; push_v0 = cand0; end
                    2'b10:   begin push_en = 1'b1; push_n = 2'd1; push_v0 = cand1; end
                    2'b11:   begin push_en = 1'b1; push_n = 2'd2; push_v0 = cand0; push_v1 = cand1; end
                    default: begin end
                endcase
            end
        end
    end

    assign out_valid = pop;
    assign out_data  = q_mem[q_head[2:0]];
    assign out_index = n_out_q;

    wire acc = in_ready && in_valid;
    assign in_ready = busy_q && !done_q && (cnt_q <= 9'd128);

    logic [8:0] cnt_shift;
    always_comb cnt_shift = fetch ? (cnt_q - {1'b0, take}) : cnt_q;

    always_ff @(posedge clk) begin
        if (rst || start) begin
            buf_q <= '0;
            cnt_q <= '0;
        end else if (fetch || acc) begin
            buf_q <= (fetch ? (buf_q >> take) : buf_q)
                   | (acc ? (192'(in_data) << cnt_shift) : 192'd0);
            cnt_q <= cnt_shift + (acc ? 9'd64 : 9'd0);
        end
    end

    // ---------------------------------------------------------------- 队列指针
    always_ff @(posedge clk) begin
        if (rst || start) begin
            q_head <= '0;
            q_tail <= '0;
            q_cnt  <= '0;
        end else begin
            if (push_en) begin
                q_mem[q_tail[2:0]] <= push_v0;
                if (push_n == 2'd2) q_mem[q_tail[2:0] + 3'd1] <= push_v1;
                q_tail <= 4'(q_tail + {2'b00, push_n});
            end
            if (pop) q_head <= 4'(q_head + 4'd1);
            q_cnt <= q_cnt + {2'b00, push_en ? push_n : 2'd0} - (pop ? 4'd1 : 4'd0);
        end
    end

    // ---------------------------------------------------------------- 主状态
    always_ff @(posedge clk) begin
        if (rst) begin
            busy_q  <= 1'b0;
            done_q  <= 1'b0;
            n_out_q <= '0;
            cyc_q   <= '0;
            mode_q  <= '0;
        end else if (start) begin
            busy_q  <= 1'b1;
            done_q  <= 1'b0;
            n_out_q <= '0;
            cyc_q   <= '0;
            mode_q  <= mode;
        end else if (busy_q) begin
            cyc_q <= cyc_q + 16'd1;
            if (pop) begin
                if (n_out_q == 8'd255) begin
                    busy_q <= 1'b0;
                    done_q <= 1'b1;
                end else begin
                    n_out_q <= n_out_q + 8'd1;
                end
            end
        end else begin
            done_q <= 1'b0;
        end
    end

    assign busy   = busy_q;
    assign done   = done_q;
    assign cycles = cyc_q;

endmodule

`default_nettype wire
