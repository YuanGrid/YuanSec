// ML-DSA 多项式位解包（FIPS 204 算法 17 BitUnpack，d = 1..20）
//
// 与 ML-KEM 的 poly_decode 分开（理由见 dsa_pack.sv）：20 位字段，无解压缩、无 mod q，
// 只把 4d 个 64 位字切成 256 个 d 位无符号字段，每拍出 4 个（共 64 拍）。
// 偏移（q−1)/2 + r0 或 γ1 − z、η − s 的还原由控制器做。
//
// 输入每拍最多收一个 64 位字（看 in_ready），攒够 4d 位就出一组；d > 16 时输入快于输出，靠 in_ready 反压。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module dsa_unpack #(
    parameter int COEFF_W = 20
) (
    input  wire                    clk,
    input  wire                    rst,
    input  wire                    start,
    input  wire [4:0]              d,             // 1..COEFF_W
    input  wire                    in_valid,
    input  wire [63:0]             in_data,
    output wire                    in_ready,
    output logic                   out_valid,
    output logic [3:0][COEFF_W-1:0] out_data,
    output logic [5:0]             out_offset,
    output wire                    busy,
    output wire                    done,
    output wire [15:0]             cycles
);

    localparam int ACC_W = 128;

    logic [4:0]       d_q;
    logic             busy_q, done_q;
    logic [15:0]      cyc_q;
    logic [ACC_W-1:0] acc_q;
    logic [8:0]       acc_cnt_q;
    logic [7:0]       grp_q;

    wire [8:0] group_bits = {2'b00, d_q, 2'b00};    // 4·d（最大 80）

    wire out_valid0 = busy_q && !done_q && (acc_cnt_q >= group_bits);
    wire [5:0] out_offset0 = grp_q[5:0];
    wire last0 = out_valid0 && (grp_q == 8'd63);

    assign in_ready = busy_q && !done_q && ((acc_cnt_q - (out_valid0 ? group_bits : 9'd0)) <= 9'd64);

    // 取 4 个 d 位字段（寄存一拍）
    logic [COEFF_W-1:0] fld [0:3];
    logic [COEFF_W-1:0] mask;

    always_comb begin
        mask = COEFF_W'(((COEFF_W+1)'(1) << d_q) - 1'b1);
        fld[0] = COEFF_W'(acc_q);
        fld[1] = COEFF_W'(acc_q >> (32'(d_q)));
        fld[2] = COEFF_W'(acc_q >> (32'(d_q) * 32'd2));
        fld[3] = COEFF_W'(acc_q >> (32'(d_q) * 32'd3));
    end

    wire write_en = in_valid && in_ready;
    wire [8:0] acc_wr_pos = (acc_cnt_q - (out_valid0 ? group_bits : 9'd0));

    always_ff @(posedge clk) begin
        if (rst) begin
            d_q       <= 5'd0;
            busy_q    <= 1'b0;
            done_q    <= 1'b0;
            cyc_q     <= '0;
            acc_q     <= '0;
            acc_cnt_q <= '0;
            grp_q     <= '0;
            out_valid <= 1'b0;
            out_offset <= '0;
            out_data  <= '0;
        end else if (start) begin
            d_q       <= d;
            busy_q    <= 1'b1;
            done_q    <= 1'b0;
            cyc_q     <= '0;
            acc_q     <= '0;
            acc_cnt_q <= '0;
            grp_q     <= '0;
            out_valid <= 1'b0;
        end else begin
            done_q <= 1'b0;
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
            out_valid  <= out_valid0;
            out_offset <= out_offset0;
            done_q     <= out_valid0 && last0;
            for (int i = 0; i < 4; i++) out_data[i] <= fld[i] & mask;
        end
    end

    assign busy   = busy_q;
    assign done   = done_q;
    assign cycles = cyc_q;

endmodule

`default_nettype wire
