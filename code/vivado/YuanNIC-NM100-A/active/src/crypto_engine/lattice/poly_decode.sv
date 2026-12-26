// 多项式解包：32d 字节 → 256 个系数（FIPS 203 算法 6 ByteDecode_d，后面可选接 Decompress_d）
//
// 输入 64 位字流，每拍最多收一个（in_valid / in_ready 握手），共 4d 个字；输出每拍 4 个系数，共 64 拍
// （out_data[i] 是系数 4·out_offset + i）。攒够 4d 位就出一组，出系数和收字可以同拍。
//
// 输出流水（2026-12-22 时序整改）：原来「128 位桶形移位 → 掩码 → DSP 乘 Q → 移位 → 条件减 q」
// 全在 out_data 的组合路径上（在 mlkem_controller 里 4.38 ns，−0.40 ns）。现在拆成 4 级寄存器：
//   第 1 级：变量右移 + d 位掩码 → 寄存 4 个 d 位字段 y；
//   第 2 级：解压缩 Q·y + 2^(d−1) → 寄存 25 位和；
//   第 3 级：右移 d 位、dec 选择 → 寄存结果和 d==12 标志；
//   第 4 级：d = 12 条件减 q → 寄存 out_data / out_offset / out_valid。
// 延迟多 4 拍（done 跟着推后 4 拍），握手和输出节拍不变。
//
// 吞吐：一组 4d 位、一拍出一组，即每拍最多吃掉 4d 位；而输入每拍最多进 64 位。
// d > 16 时输入比输出快，靠 in_ready 反压（d ≤ 12 时 4d ≤ 48 < 64，同样可能撞上 128 位缓冲满）。
// 控制器必须看 in_ready 再送字，不能用「每拍必送」的写法，否则字会被丢掉。
//
// d = 12（ML-KEM 的 NTT 系数）：解出来的 12 位值可能 ≥ q，按标准 mod q（最大值 4095 < 2q，一次条件减就够）。
// 解压缩（in_decompress = 1，ML-KEM）：x = floor((q·y + 2^(d−1)) / 2^d)。d = 1（消息位）和 d = 12 是原值，
// 控制器不要对这两个 d 打开 decompress。
// DSA 的 BitUnpack 传 decompress = 0，+ (q−1)/2 的偏移由控制器做（FIPS 204 算法 7）。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module poly_decode #(
    parameter int Q       = 3329,       // 只用于 d = 12 的 mod q
    parameter int COEFF_W = 12
) (
    input  wire                    clk,
    input  wire                    rst,
    input  wire                    start,
    input  wire [3:0]              d,             // 1..COEFF_W
    input  wire                    decompress,
    // 字节侧：每拍一个 64 位字
    input  wire                    in_valid,
    input  wire [63:0]             in_data,
    output wire                    in_ready,
    // 系数侧：每拍 4 个系数
    output logic                   out_valid,
    output logic [3:0][COEFF_W-1:0] out_data,
    output logic [5:0]             out_offset,
    output wire                    busy,
    output wire                    done,
    output wire [15:0]             cycles
);

    localparam int ACC_W = 128;

    logic [3:0]       d_q;
    logic             dec_q;
    logic             busy_q, done_q;
    logic [15:0]      cyc_q;
    logic [ACC_W-1:0] acc_q;
    logic [8:0]       acc_cnt_q;
    logic [7:0]       grp_q;          // 已送出几组（每组 4 个系数）

    wire [8:0] group_bits = {3'b000, d_q, 2'b00};   // 4·d（d ≤ 12，最大 48）

    // ---------------------------------------------------------------- 第 0 级（输入侧）
    wire out_valid0  = busy_q && !done_q && (acc_cnt_q >= group_bits);
    wire [5:0] out_offset0 = grp_q[5:0];
    wire last0 = out_valid0 && (grp_q == 8'd63);

    // 缓冲里扣掉本拍要出的那组之后还放得下 64 位，才收新字
    assign in_ready  = busy_q && !done_q && ((acc_cnt_q - (out_valid0 ? group_bits : 9'd0)) <= 9'd64);

    // ---------------------------------------------------------------- 第 1 级：取 4 个 d 位字段
    logic [COEFF_W-1:0] f1_y [0:3];
    logic [3:0]         f1_d_q;
    logic               f1_dec_q;
    logic               f1_valid;
    logic [5:0]         f1_offset;
    logic               f1_last;

    logic [COEFF_W-1:0] fld [0:3];
    logic [COEFF_W-1:0] mask;

    always_comb begin
        mask = COEFF_W'(((COEFF_W+1)'(1) << d_q) - 1'b1);   // d 位全 1（d 位宽的 (1<<d)−1）
        fld[0] = COEFF_W'(acc_q);
        fld[1] = COEFF_W'(acc_q >> (32'(d_q)));
        fld[2] = COEFF_W'(acc_q >> (32'(d_q) * 32'd2));
        fld[3] = COEFF_W'(acc_q >> (32'(d_q) * 32'd3));
    end

    // ---------------------------------------------------------------- 第 2 级：Q·y + 2^(d−1)
    logic [COEFF_W-1:0] f2_y [0:3];
    logic [COEFF_W+12:0] f2_qm [0:3];
    logic [3:0]         f2_d_q;
    logic               f2_dec_q;
    logic               f2_valid;
    logic [5:0]         f2_offset;
    logic               f2_last;

    // ---------------------------------------------------------------- 第 3 级：>> d、dec 选择
    logic [COEFF_W-1:0] f3_v [0:3];
    logic               f3_d12;
    logic               f3_valid;
    logic [5:0]         f3_offset;
    logic               f3_last;

    wire write_en = in_valid && in_ready;
    wire [8:0] acc_wr_pos = (acc_cnt_q - (out_valid0 ? group_bits : 9'd0));

    always_ff @(posedge clk) begin
        if (rst) begin
            d_q       <= 4'd0;
            dec_q     <= 1'b0;
            busy_q    <= 1'b0;
            done_q    <= 1'b0;
            cyc_q     <= '0;
            acc_q     <= '0;
            acc_cnt_q <= '0;
            grp_q     <= '0;
            f1_d_q <= 4'd0; f1_dec_q <= 1'b0; f1_valid <= 1'b0; f1_offset <= '0; f1_last <= 1'b0;
            f2_d_q <= 4'd0; f2_dec_q <= 1'b0; f2_valid <= 1'b0; f2_offset <= '0; f2_last <= 1'b0;
            f3_d12 <= 1'b0; f3_valid <= 1'b0; f3_offset <= '0; f3_last <= 1'b0;
            out_valid <= 1'b0; out_offset <= '0; out_data <= '0;
            for (int i = 0; i < 4; i++) begin
                f1_y[i] <= '0; f2_y[i] <= '0; f2_qm[i] <= '0; f3_v[i] <= '0;
            end
        end else if (start) begin
            d_q       <= d;
            dec_q     <= decompress;
            busy_q    <= 1'b1;
            done_q    <= 1'b0;
            cyc_q     <= '0;
            acc_q     <= '0;
            acc_cnt_q <= '0;
            grp_q     <= '0;
            f1_valid <= 1'b0; f1_last <= 1'b0;
            f2_valid <= 1'b0; f2_last <= 1'b0;
            f3_valid <= 1'b0; f3_last <= 1'b0;
            out_valid <= 1'b0;
        end else begin
            done_q <= 1'b0;
            // ---- 第 0 级：吸收 / 出队计数
            if (busy_q && !done_q) begin
                cyc_q <= cyc_q + 16'd1;
                acc_q     <= (out_valid0 ? (acc_q >> group_bits) : acc_q)
                           | (write_en ? (ACC_W'(in_data) << acc_wr_pos) : '0);
                acc_cnt_q <= acc_cnt_q + (write_en ? 9'd64 : 9'd0) - (out_valid0 ? group_bits : 9'd0);
                if (out_valid0) begin
                    grp_q <= grp_q + 8'd1;
                    if (last0) busy_q <= 1'b0;
                end
            end
            // ---- 第 1 级
            f1_valid  <= out_valid0;
            f1_offset <= out_offset0;
            f1_last   <= last0;
            f1_d_q    <= d_q;
            f1_dec_q  <= dec_q;
            for (int i = 0; i < 4; i++) f1_y[i] <= fld[i] & mask;
            // ---- 第 2 级
            f2_valid  <= f1_valid;
            f2_offset <= f1_offset;
            f2_last   <= f1_last;
            f2_d_q    <= f1_d_q;
            f2_dec_q  <= f1_dec_q;
            for (int i = 0; i < 4; i++) begin
                f2_y[i]  <= f1_y[i];
                f2_qm[i] <= (COEFF_W+13)'(Q) * (COEFF_W+13)'(f1_y[i])
                          + ((COEFF_W+13)'(1) << (f1_d_q - 1'b1));
            end
            // ---- 第 3 级
            f3_valid  <= f2_valid;
            f3_offset <= f2_offset;
            f3_last   <= f2_last;
            f3_d12    <= (f2_d_q == 4'd12);
            for (int i = 0; i < 4; i++)
                f3_v[i] <= f2_dec_q ? COEFF_W'(f2_qm[i] >> f2_d_q) : f2_y[i];
            // ---- 第 4 级：d = 12 一律 mod q（和解压无关），0 < v < 2q，一次条件减就够
            out_valid  <= f3_valid;
            out_offset <= f3_offset;
            done_q     <= f3_valid && f3_last;
            for (int i = 0; i < 4; i++)
                out_data[i] <= (f3_d12 && (f3_v[i] >= COEFF_W'(Q))) ? (f3_v[i] - COEFF_W'(Q)) : f3_v[i];
        end
    end

    assign busy   = busy_q;
    assign done   = done_q;
    assign cycles = cyc_q;

endmodule

`default_nettype wire
