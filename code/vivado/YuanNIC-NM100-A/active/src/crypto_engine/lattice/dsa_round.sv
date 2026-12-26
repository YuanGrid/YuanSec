// ML-DSA 舍入与 hint 运算（FIPS 204 算法 35/36/39/40）：单系数，1 拍延迟
//
// mode:
//   0 Power2Round(r)：r = r1·2^13 + r0，r0 ∈ (−2^12, 2^12]（r0 用模 q 表示输出）
//   1 Decompose(r)：r = r1·2γ2 + r0，r1 = HighBits（γ2 = (q−1)/32 时 4 位，/88 时 6 位），r0 模 q 表示
//   2 MakeHint(w, cs2, ct0)：w′ = w − cs2 + ct0 mod q，hint = HighBits(w) ≠ HighBits(w′)
//   3 UseHint(h, r)：h = a[0]，按 Decompose(r) 的 r0 符号把 r1 拨 ±1（/32 时 mod 16，/88 时 mod 44）
// g88：0 = γ2 = (q−1)/32（ML-DSA-65/87），1 = γ2 = (q−1)/88（ML-DSA-44）
// 输入 a/b/c 都是模 q 的 23 位系数；q = 8380417。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module dsa_round (
    input  wire        clk,
    input  wire        rst,
    input  wire        start,
    input  wire [1:0]  mode,
    input  wire        g88,
    input  wire [22:0] a,
    input  wire [22:0] b,
    input  wire [22:0] c,
    output wire [9:0]  out_r1,          // Power2Round 的 r1 是 10 位，Decompose / UseHint 只用低 6 位
    output wire [22:0] out_r0,
    output wire        out_hint,
    output wire        busy,
    output wire        done,
    output wire [15:0] cycles
);

    localparam logic [22:0] Q    = 23'd8380417;
    localparam logic [22:0] QH   = 23'd4190208;      // (q−1)/2

    function automatic logic [5:0] high_bits(input logic [22:0] r, input logic g88_i);
        logic [39:0] t;
        logic [39:0] u;
        if (!g88_i) begin
            t = 40'(r + 23'd127) >> 7;
            t = (t * 40'd1025 + 40'd2097152) >> 22;
            high_bits = {2'b00, t[3:0]};
        end else begin
            t = 40'(r + 23'd127) >> 7;
            u = (t * 40'd11275 + 40'd8388608) >> 24;
            high_bits = (u == 40'd44) ? 6'd0 : u[5:0];
        end
    endfunction

    // 返回 {r1[5:0], r0 有符号 [23:0]}；r0 范围 (−q/2, q/2]
    function automatic logic [29:0] decompose(input logic [22:0] r, input logic g88_i);
        logic [5:0]  r1;
        logic [23:0] step;
        logic signed [24:0] s0;
        r1   = high_bits(r, g88_i);
        step = g88_i ? 24'd190464 : 24'd523776;         // 2γ2
        s0   = $signed({1'b0, r}) - $signed({1'b0, 24'(r1) * step});
        if (s0 > $signed({2'b00, QH}))
            s0 = s0 - $signed({2'b00, Q});
        decompose = {r1, s0[23:0]};
    endfunction

    function automatic logic [22:0] to_modq(input logic signed [24:0] v);
        to_modq = v[24] ? 23'($signed(v) + $signed({2'b00, Q})) : 23'(v);
    endfunction

    logic [9:0]  r1_c;
    logic [22:0] r0_c;
    logic        hint_c;

    always_comb begin
        logic [29:0] dec;
        logic [5:0]  r1;
        logic signed [24:0] r0;
        logic [22:0] wp;
        logic [5:0]  r1p;
        logic [22:0] t0;
        logic [9:0]  t1;
        logic signed [24:0] tmp;

        r1_c   = 10'd0;
        r0_c   = 23'd0;
        hint_c = 1'b0;
        wp     = 23'd0;
        r1p    = 6'd0;
        t0     = 23'd0;
        t1     = 10'd0;
        tmp    = 25'sd0;
        dec    = (mode == 2'd3) ? decompose(b, g88) : decompose(a, g88);   // UseHint 的系数在 b 上
        r1     = dec[29:24];
        r0     = $signed({{1{dec[23]}}, dec[23:0]});   // dec 低 24 位补码 → 25 位有符号

        unique case (mode)
            2'd0: begin // Power2Round
                t1 = a[22:13];
                t0 = {10'd0, a[12:0]};
                if (t0 > 23'd4096) begin
                    r1_c = t1 + 10'd1;
                    r0_c = (t0 - 23'd8192) + Q;
                end else begin
                    r1_c = t1;
                    r0_c = t0;
                end
            end
            2'd1: begin // Decompose
                r1_c = {4'd0, r1};
                r0_c = to_modq(r0);
            end
            2'd2: begin // MakeHint
                tmp  = $signed({2'b00, a}) - $signed({2'b00, b}) + $signed({2'b00, c});
                if (tmp < 0)            tmp = tmp + $signed({2'b00, Q});
                if (tmp >= $signed({2'b00, Q})) tmp = tmp - $signed({2'b00, Q});
                wp   = tmp[22:0];
                r1p  = high_bits(wp, g88);
                r1_c = {4'd0, high_bits(a, g88)};
                hint_c = (r1_c[5:0] != r1p);
            end
            2'd3: begin // UseHint
                r1_c = {4'd0, r1};
                if (a[0]) begin
                    if (!g88) begin
                        r1_c = (r0 > 0) ? {4'd0, ((r1 + 6'd1) & 6'h0f)} : {4'd0, ((r1 + 6'd15) & 6'h0f)};
                    end else begin
                        if (r0 > 0) r1_c = {4'd0, (r1 == 6'd43) ? 6'd0 : (r1 + 6'd1)};
                        else        r1_c = {4'd0, (r1 == 6'd0)  ? 6'd43 : (r1 - 6'd1)};
                    end
                end
            end
            default: begin end
        endcase
    end

    logic        busy_q, done_q;
    logic [15:0] cyc_q;
    logic [9:0]  r1_q;
    logic [22:0] r0_q;
    logic        hint_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            busy_q <= 1'b0; done_q <= 1'b0; cyc_q <= '0;
            r1_q <= '0; r0_q <= '0; hint_q <= 1'b0;
        end else if (start) begin
            busy_q <= 1'b1; done_q <= 1'b0; cyc_q <= '0;
            r1_q <= r1_c; r0_q <= r0_c; hint_q <= hint_c;
        end else if (busy_q) begin
            cyc_q  <= cyc_q + 16'd1;
            busy_q <= 1'b0;
            done_q <= 1'b1;
        end else begin
            done_q <= 1'b0;
        end
    end

    assign out_r1   = r1_q;
    assign out_r0   = r0_q;
    assign out_hint = hint_q;
    assign busy     = busy_q;
    assign done     = done_q;
    assign cycles   = cyc_q;

endmodule

`default_nettype wire
