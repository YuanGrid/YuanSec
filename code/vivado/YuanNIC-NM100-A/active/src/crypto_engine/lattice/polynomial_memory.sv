// 多项式存储：256 个系数分 4 体，每拍 4 读 + 4 写（2 个蝶形对读、2 个蝶形结果写），读延迟 1 拍
//
// 为什么要分体：NTT 的每一层都要同时访问 (a, a±L) 这种隔得很远的地址，普通单口存储每拍只能一次访问，
// 一层就得 512 拍以上。分成 4 体以后每拍 4 个地址正好落在 4 个不同体里（下面证明），一层 64 拍读完。
//
// 地址映射（k = 0..255）：
//     bank(k) = k[1:0] ^ (k[7:2] 的奇偶 ? 2'b11 : 2'b00)
//     off(k)  = k[7:2]                      // 每体 64 深
// 对固定的 k[7:2]，k[1:0] 的 4 个取值异或同一个常数后仍是 4 个不同体，所以映射是双射（256 = 4×64）。
// 用 Python 对两个模数、正向 / 逆向、全部层逐拍验证过：每拍 4 个地址（2 个蝶形对）落在 4 个不同体，
// 写入的 4 个地址同样落在 4 个不同体，所以每个体每拍正好 1 读 + 1 写，正好是 BRAM 简单双口。
//
// 端口约定：rd_index / wr_index 是系数下标 k（不是体地址），体地址由本模块译码；
// rd_en / wr_en 逐路独立，装载 / 卸载只用前 2 路。
// 4 个体：COEFF_W = 12 时 4×（64×12）共 3072 bit，COEFF_W = 23 时 5888 bit，各占一块 RAMB18。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module polynomial_memory #(
    parameter int COEFF_W = 12,
    parameter int N_BANKS = 4,
    parameter int DEPTH   = 64
) (
    input  wire                    clk,
    // 读：4 路，地址是系数下标
    input  wire [3:0]              rd_en,
    input  wire [3:0][7:0]         rd_index,
    output logic [3:0][COEFF_W-1:0] rd_data,
    // 写：4 路
    input  wire [3:0]              wr_en,
    input  wire [3:0][7:0]         wr_index,
    input  wire [3:0][COEFF_W-1:0] wr_data
);

    // 系数下标 → 体 + 体内偏移
    function automatic logic [1:0] bank_of(input logic [7:0] k);
        return k[1:0] ^ (^k[7:2] ? 2'b11 : 2'b00);
    endfunction

    function automatic logic [5:0] off_of(input logic [7:2] k);
        return k;
    endfunction

    logic [COEFF_W-1:0] bank_data [0:3];
    logic [3:0][1:0]    lane_bank_q;          // 上一拍各读路落在哪个体

    for (genvar b = 0; b < N_BANKS; b++) begin : g_bank
        logic               re, we;
        logic [5:0]         ra, wa;
        logic [COEFF_W-1:0] wd;

        always_comb begin
            re = 1'b0;
            ra = 6'd0;
            we = 1'b0;
            wa = 6'd0;
            wd = '0;
            for (int l = 0; l < 4; l++) begin
                if (rd_en[l] && (bank_of(rd_index[l]) == 2'(b))) begin
                    re = 1'b1;
                    ra = off_of(rd_index[l][7:2]);
                end
                if (wr_en[l] && (bank_of(wr_index[l]) == 2'(b))) begin
                    we = 1'b1;
                    wa = off_of(wr_index[l][7:2]);
                    wd = wr_data[l];
                end
            end
        end

        polynomial_bank #(.COEFF_W(COEFF_W), .DEPTH(DEPTH)) u_bank (
            .clk(clk), .rd_en(re), .rd_addr(ra), .rd_data(bank_data[b]),
            .wr_en(we), .wr_addr(wa), .wr_data(wd));
    end

    // 读数据回来时按“发地址那一拍记下的体号”把数据送回原来的读路
    always_ff @(posedge clk) begin
        for (int l = 0; l < 4; l++)
            lane_bank_q[l] <= bank_of(rd_index[l]);
    end

    always_comb begin
        for (int l = 0; l < 4; l++)
            rd_data[l] = bank_data[lane_bank_q[l]];
    end

endmodule

`default_nettype wire
