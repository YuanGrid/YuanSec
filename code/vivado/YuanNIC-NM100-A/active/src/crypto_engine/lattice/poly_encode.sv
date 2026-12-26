// 多项式打包：256 个系数 → 32d 字节（FIPS 203 算法 5 ByteEncode_d，前面可选接 Compress_d）
//
// 每拍 4 个系数（按顺序送 64 拍：in_data[i] 是系数 4·拍号 + i），
// 输出 64 位字流，每拍 8 字节，共 4d 个字（256 个 d 位字段正好拼成 4d 个 64 位字）。
// 256×d 位总是 64 位的整数倍，所以最后一个字也是满的，out_last 标出来给控制器收尾。
//
// 压缩（in_compress = 1，只对 ML-KEM 有意义）：y = floor((x·m + c) / 2^S) 再截 d 位，等价于
// round(2^d·x/q) mod 2^d（FIPS 203 第 4.2.1 节）。常数逐 d 列出（对 x < q 全量验证过）：
//   d=4  : S=16, m=315,    c=2^15
//   d=5  : S=15, m=315,    c=2^14
//   d=10 : S=19, m=161271, c=262129
//   d=11 : S=18, m=161271, c=131036
// d=1 / 12 不做压缩（消息位和 NTT 系数都是原值）。其他 d 值按不压缩处理，控制器不要送。
// DSA 的 BitPack 直接传 in_compress = 0、in_offset = w − b（FIPS 204 算法 6 的 w − b 偏移在控制器里减）。
//
// 反压：out_ready 为 0 时输出保持、in_ready 为 0，控制器看着 in_ready 送数即可。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module poly_encode #(
    parameter int COEFF_W = 12
) (
    input  wire                    clk,
    input  wire                    rst,
    // 控制（start 时锁存）
    input  wire                    start,
    input  wire [3:0]              d,             // 字段位宽 1..COEFF_W
    input  wire                    compress,      // 1 = 先做 Compress_d
    // 系数侧
    input  wire                    in_valid,      // 顺序送 64 拍（in_data[i] 是第 4 拍的系数 4·拍号+i）
    input  wire [3:0][COEFF_W-1:0] in_data,
    output wire                    in_ready,
    // 字节侧：每拍 8 字节
    output wire                    out_valid,
    output wire [63:0]             out_data,
    output wire                    out_last,
    input  wire                    out_ready,
    // 状态
    output wire                    busy,
    output wire                    done,          // 最后一拍送出那一拍
    output wire [15:0]             cycles
);

    localparam int ACC_W = 128;

    logic [3:0]   d_q;
    logic         comp_q;
    logic         busy_q, done_q;
    logic [15:0]  cyc_q;
    logic [ACC_W-1:0] acc_q;
    logic [7:0]   acc_cnt_q;          // 攒了多少位
    logic [7:0]   word_q;             // 已送出第几个 64 位字

    // ---------------------------------------------------------------- 压缩常数
    logic [17:0] mul_m;
    logic [31:0] add_c;
    logic [5:0]  shift_s;
    always_comb begin
        mul_m   = 18'd0;
        add_c   = 32'd0;
        shift_s = 6'd0;
        if (comp_q) begin
            unique case (d_q)
                4'd4:  begin mul_m = 18'd315;    add_c = 32'd32768;  shift_s = 6'd16; end
                4'd5:  begin mul_m = 18'd315;    add_c = 32'd16384;  shift_s = 6'd15; end
                4'd10: begin mul_m = 18'd161271; add_c = 32'd262129; shift_s = 6'd19; end
                4'd11: begin mul_m = 18'd161271; add_c = 32'd131036; shift_s = 6'd18; end
                default: begin end
            endcase
        end
    end

    // ---------------------------------------------------------------- 第 1 拍：4 个系数 → 4d 位字段（寄存）
    // 时序整改（2026-12-22）：原来「压缩乘法 + 掩码 + 变长拼接 + 128 位累加器移位」全在一拍内，
    // 在 mlkem_controller 里 d_q → acc_q 路径 −0.131 ns。现在压缩 / 拼接结果先寄存到 fields_q，
    // 下一拍再做 128 位累加器移位（见下面 push_v_q / acc 更新）。
    logic [COEFF_W-1:0] yv [0:3];
    logic [COEFF_W-1:0] mask_c;
    logic [4*COEFF_W-1:0] fields_c;
    logic [7:0]  field_bits;

    always_comb begin
        field_bits = {2'b00, d_q, 2'b00};   // 4·d
        mask_c = COEFF_W'((COEFF_W'(1) << d_q) - 1'b1);
        for (int i = 0; i < 4; i++) begin
            logic [COEFF_W-1:0] x;
            x = in_data[i];
            yv[i] = comp_q ? COEFF_W'((32'(x) * 32'(mul_m) + add_c) >> shift_s) : x;
        end
        fields_c = '0;
        for (int i = 0; i < 4; i++)
            fields_c = fields_c | ((4*COEFF_W)'(yv[i] & mask_c) << (32'(d_q) * 32'(i)));
    end

    // ---------------------------------------------------------------- 拼装（第 2 拍：128 位累加器）
    logic                 acc_push, acc_pop;
    logic [ACC_W-1:0]     acc_nxt;
    logic [4*COEFF_W-1:0] fields_q;
    logic [7:0]           bits_q;
    logic                 push_v_q;
    logic [8:0]           occ;

    assign occ = acc_cnt_q + (push_v_q ? 9'(bits_q) : 9'd0);
    // 新收的字段一拍后才进累加器：按「已进 + 在途」的总占用留出余量（比原来保守，吞吐略低）
    assign in_ready = busy_q && !done_q && (occ <= 9'(ACC_W - 48));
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
            d_q       <= 4'd0;
            comp_q    <= 1'b0;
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
            comp_q    <= compress;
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
