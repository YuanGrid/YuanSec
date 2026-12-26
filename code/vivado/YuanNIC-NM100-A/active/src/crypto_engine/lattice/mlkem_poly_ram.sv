// ML-KEM 控制器用的多项式存储：NPOLY 个多项式 × 256 系数 × 12 位
//
// 字组织：每个 64 位字放 4 个系数（低 12 位是系数 4r，依次往上），每个多项式 64 个字，
// 共 NPOLY×64 个字。地址 = {多项式号, 行号[5:0]}，宽度 ADDR_W。
//
// NREAD 个读口各用一份独立的存储副本（每个副本 1 读 1 写，`ram_style=block`）：
//   - 主多项式存储 NPOLY=32、NREAD=3：第 0、1 口给点乘 / 加减 / 编码 / 解码，
//     第 2 口只接 DBG（DBG=0 时 rd_en[2] 恒 0，综合会把这份副本整个裁掉，不占 BRAM）；
//   - 累加器存储 NPOLY=8、NREAD=1。
// 写口同时写所有副本，所以副本之间永远一致。
//
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module mlkem_poly_ram #(
    parameter int NPOLY  = 32,
    parameter int NREAD  = 2,
    parameter int ADDR_W = 11
) (
    input  wire                    clk,
    input  wire [NREAD-1:0]        rd_en,
    input  wire [NREAD-1:0][ADDR_W-1:0] rd_addr,
    output logic [NREAD-1:0][47:0] rd_data,
    input  wire                    wr_en,
    input  wire [ADDR_W-1:0]       wr_addr,
    input  wire [47:0]             wr_data
);

    localparam int DEPTH = NPOLY * 64;

    genvar g;
    generate
        for (g = 0; g < NREAD; g = g + 1) begin : g_copy
            (* ram_style = "block" *) logic [47:0] mem [0:DEPTH-1];
            always_ff @(posedge clk) begin
                if (wr_en) mem[wr_addr] <= wr_data;
                if (rd_en[g]) rd_data[g] <= mem[rd_addr[g]];
            end
        end
    endgenerate

endmodule

`default_nettype wire
