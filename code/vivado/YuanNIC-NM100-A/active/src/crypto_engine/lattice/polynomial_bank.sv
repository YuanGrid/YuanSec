// 多项式存储的一个分体：64 深 × COEFF_W 位的简单双口 RAM（1 读 1 写，同步读，读延迟 1 拍）
//
// 4 个分体各一个实例，合起来放 256 个系数（见 polynomial_memory.sv 的地址映射）。
// 每拍每个分体正好服务 1 次读 + 1 次写，落在 BRAM 的简单双口模式上：64×24 用一块 RAMB18。
// 同一拍读写不会撞同一地址（NTT 的调度保证：第 i 拍写的 4 个系数，和第 i+7 拍读的不相交），
// 所以读优先 / 写优先的语义都不影响结果。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module polynomial_bank #(
    parameter int COEFF_W = 12,
    parameter int DEPTH   = 64
) (
    input  wire                  clk,
    input  wire                  rd_en,
    input  wire [5:0]            rd_addr,
    output logic [COEFF_W-1:0]   rd_data,
    input  wire                  wr_en,
    input  wire [5:0]            wr_addr,
    input  wire [COEFF_W-1:0]    wr_data
);

    (* ram_style = "block" *) logic [COEFF_W-1:0] mem [0:DEPTH-1];

    always_ff @(posedge clk) begin
        if (wr_en) mem[wr_addr[5:0]] <= wr_data;
        rd_data <= rd_en ? mem[rd_addr[5:0]] : '0;
    end

endmodule

`default_nettype wire
