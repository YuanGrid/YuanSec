// SM4 32 轮全展开流水线（GB/T 32907-2016）
//
// 每拍进一个 128 位分组，固定 33 拍后出结果（in_valid 那一拍之后第 33 拍 out_valid），没有反压（下游按信用收）。
// 密钥随分组一起在流水线里走：每个分组可以用不同的密钥和方向，多个请求 / lane 交织时不用排空流水线。
//
//   加密：in_key = 原始密钥 MK。每级寄存器存 S_j = (K[j+1], K[j+2], K[j+3], K[j+4])，本轮 rk_j = S_j[3]；
//         下一级 S_(j+1) = (S[1], S[2], S[3], S[0] ⊕ T'(S[1] ⊕ S[2] ⊕ S[3] ⊕ CK[j+1]))。
//         密钥路径超前一级，每级数据路径和密钥路径各只有一级 S 盒。
//         输出 out_key = K32‖K33‖K34‖K35，就是解密要用的 in_key（主机或控制器先走一趟加密拿到它）。
//   解密：in_key = 加密那一趟的 out_key。每级存 D_j = (K[35−j], K[34−j], K[33−j], K[32−j])，rk = D_j[0] = rk_(31−j)；
//         下一级 D_(j+1) = (D[1], D[2], D[3], D[0] ⊕ T'(D[1] ⊕ D[2] ⊕ D[3] ⊕ CK[31−j]))，即密钥扩展反向运行，
//         和加密是同一个移位结构，只有 CK 下标和取 rk 的字不同。解密时 out_key 无意义。
//
// 字节序：分组和密钥都是 GB/T 32907 的大端顺序，[127:120] 是第 0 字节；引擎缓冲（32 位字小端）的字节交换在外面做。
// 参考模型：code/pqc/simulator/block_cipher.c；仿真：test/fpga_simulation 的 sm4 测试台。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module sm4_pipeline #(
    parameter int TAG_W = 8                 // 随分组走的旁路信息（请求号、lane 号、最后一块标志……）
) (
    input  wire              clk,
    input  wire              rst,           // 同步复位，只清 valid
    input  wire              in_valid,
    input  wire              in_decrypt,
    input  wire [127:0]      in_key,
    input  wire [127:0]      in_block,
    input  wire [TAG_W-1:0]  in_tag,
    output wire              out_valid,
    output wire              out_decrypt,
    output wire [127:0]      out_block,
    output wire [127:0]      out_key,
    output wire [TAG_W-1:0]  out_tag
);

    // §6.2 S 盒
    localparam logic [7:0] SBOX [256] = '{
        8'hD6, 8'h90, 8'hE9, 8'hFE, 8'hCC, 8'hE1, 8'h3D, 8'hB7, 8'h16, 8'hB6, 8'h14, 8'hC2,
        8'h28, 8'hFB, 8'h2C, 8'h05, 8'h2B, 8'h67, 8'h9A, 8'h76, 8'h2A, 8'hBE, 8'h04, 8'hC3,
        8'hAA, 8'h44, 8'h13, 8'h26, 8'h49, 8'h86, 8'h06, 8'h99, 8'h9C, 8'h42, 8'h50, 8'hF4,
        8'h91, 8'hEF, 8'h98, 8'h7A, 8'h33, 8'h54, 8'h0B, 8'h43, 8'hED, 8'hCF, 8'hAC, 8'h62,
        8'hE4, 8'hB3, 8'h1C, 8'hA9, 8'hC9, 8'h08, 8'hE8, 8'h95, 8'h80, 8'hDF, 8'h94, 8'hFA,
        8'h75, 8'h8F, 8'h3F, 8'hA6, 8'h47, 8'h07, 8'hA7, 8'hFC, 8'hF3, 8'h73, 8'h17, 8'hBA,
        8'h83, 8'h59, 8'h3C, 8'h19, 8'hE6, 8'h85, 8'h4F, 8'hA8, 8'h68, 8'h6B, 8'h81, 8'hB2,
        8'h71, 8'h64, 8'hDA, 8'h8B, 8'hF8, 8'hEB, 8'h0F, 8'h4B, 8'h70, 8'h56, 8'h9D, 8'h35,
        8'h1E, 8'h24, 8'h0E, 8'h5E, 8'h63, 8'h58, 8'hD1, 8'hA2, 8'h25, 8'h22, 8'h7C, 8'h3B,
        8'h01, 8'h21, 8'h78, 8'h87, 8'hD4, 8'h00, 8'h46, 8'h57, 8'h9F, 8'hD3, 8'h27, 8'h52,
        8'h4C, 8'h36, 8'h02, 8'hE7, 8'hA0, 8'hC4, 8'hC8, 8'h9E, 8'hEA, 8'hBF, 8'h8A, 8'hD2,
        8'h40, 8'hC7, 8'h38, 8'hB5, 8'hA3, 8'hF7, 8'hF2, 8'hCE, 8'hF9, 8'h61, 8'h15, 8'hA1,
        8'hE0, 8'hAE, 8'h5D, 8'hA4, 8'h9B, 8'h34, 8'h1A, 8'h55, 8'hAD, 8'h93, 8'h32, 8'h30,
        8'hF5, 8'h8C, 8'hB1, 8'hE3, 8'h1D, 8'hF6, 8'hE2, 8'h2E, 8'h82, 8'h66, 8'hCA, 8'h60,
        8'hC0, 8'h29, 8'h23, 8'hAB, 8'h0D, 8'h53, 8'h4E, 8'h6F, 8'hD5, 8'hDB, 8'h37, 8'h45,
        8'hDE, 8'hFD, 8'h8E, 8'h2F, 8'h03, 8'hFF, 8'h6A, 8'h72, 8'h6D, 8'h6C, 8'h5B, 8'h51,
        8'h8D, 8'h1B, 8'hAF, 8'h92, 8'hBB, 8'hDD, 8'hBC, 8'h7F, 8'h11, 8'hD9, 8'h5C, 8'h41,
        8'h1F, 8'h10, 8'h5A, 8'hD8, 8'h0A, 8'hC1, 8'h31, 8'h88, 8'hA5, 8'hCD, 8'h7B, 8'hBD,
        8'h2D, 8'h74, 8'hD0, 8'h12, 8'hB8, 8'hE5, 8'hB4, 8'hB0, 8'h89, 8'h69, 8'h97, 8'h4A,
        8'h0C, 8'h96, 8'h77, 8'h7E, 8'h65, 8'hB9, 8'hF1, 8'h09, 8'hC5, 8'h6E, 8'hC6, 8'h84,
        8'h18, 8'hF0, 8'h7D, 8'hEC, 8'h3A, 8'hDC, 8'h4D, 8'h20, 8'h79, 8'hEE, 8'h5F, 8'h3E,
        8'hD7, 8'hCB, 8'h39, 8'h48
    };

    // §7.3 系统参数
    localparam logic [127:0] FK = 128'ha3b1bac6_56aa3350_677d9197_b27022dc;

    // 固定参数 CK_i 的第 j 字节 = (4i + j) × 7 mod 256
    function automatic logic [31:0] ck(input int i);
        for (int j = 0; j < 4; j++)
            ck[31 - 8 * j -: 8] = 8'(((4 * i + j) * 7) % 256);
    endfunction

    function automatic logic [31:0] tau(input logic [31:0] a);
        return {SBOX[a[31:24]], SBOX[a[23:16]], SBOX[a[15:8]], SBOX[a[7:0]]};
    endfunction

    function automatic logic [31:0] rotl(input logic [31:0] a, input int n);
        return (a << n) | (a >> (32 - n));
    endfunction

    // 轮函数的 T = L(τ(.))
    function automatic logic [31:0] round_t(input logic [31:0] a);
        logic [31:0] b;
        b = tau(a);
        return b ^ rotl(b, 2) ^ rotl(b, 10) ^ rotl(b, 18) ^ rotl(b, 24);
    endfunction

    // 密钥扩展的 T' = L'(τ(.))
    function automatic logic [31:0] key_t(input logic [31:0] a);
        logic [31:0] b;
        b = tau(a);
        return b ^ rotl(b, 13) ^ rotl(b, 23);
    endfunction

    // 字 w 在 128 位里的位置：w = 0 是最高 32 位
    `define W(v, w) v[127 - 32 * (w) -: 32]

    logic             v_q   [0:32];
    logic             dec_q [0:32];
    logic [127:0]     x_q   [0:32];
    logic [127:0]     k_q   [0:32];
    logic [TAG_W-1:0] tag_q [0:32];

    // ---------------------------------------------------------------- 第 0 级：装入分组，算出 S_0 / D_0
    logic [127:0] k_in, s0, d0;
    assign k_in = in_key ^ FK;
    assign s0   = {k_in[95:0], `W(k_in, 0) ^ key_t(`W(k_in, 1) ^ `W(k_in, 2) ^ `W(k_in, 3) ^ ck(0))};
    assign d0   = {in_key[31:0], in_key[63:32], in_key[95:64], in_key[127:96]};

    always_ff @(posedge clk) begin
        if (rst) v_q[0] <= 1'b0;
        else     v_q[0] <= in_valid;
        dec_q[0] <= in_decrypt;
        x_q[0]   <= in_block;
        k_q[0]   <= in_decrypt ? d0 : s0;
        tag_q[0] <= in_tag;
    end

    // ---------------------------------------------------------------- 32 轮
    for (genvar j = 0; j < 32; j++) begin : g_round
        logic [31:0]  rk;
        logic [127:0] k_next;

        // 本轮轮密钥：加密 S_j[3]，解密 D_j[0]
        assign rk = dec_q[j] ? `W(k_q[j], 0) : `W(k_q[j], 3);

        // 下一级的密钥状态；最后一级不再推进，加密时把 S_31 = K32..K35 原样送出
        if (j < 31) begin : g_key
            logic [31:0] t_in, new_word;
            assign t_in     = `W(k_q[j], 1) ^ `W(k_q[j], 2) ^ `W(k_q[j], 3) ^ (dec_q[j] ? ck(31 - j) : ck(j + 1));
            assign new_word = `W(k_q[j], 0) ^ key_t(t_in);
            assign k_next   = {k_q[j][95:0], new_word};
        end else begin : g_key_last
            assign k_next   = k_q[j];
        end

        always_ff @(posedge clk) begin
            if (rst) v_q[j + 1] <= 1'b0;
            else     v_q[j + 1] <= v_q[j];
            dec_q[j + 1] <= dec_q[j];
            // X(i+4) = X(i) ⊕ T(X(i+1) ⊕ X(i+2) ⊕ X(i+3) ⊕ rk)
            x_q[j + 1]   <= {x_q[j][95:0],
                             `W(x_q[j], 0) ^ round_t(`W(x_q[j], 1) ^ `W(x_q[j], 2) ^ `W(x_q[j], 3) ^ rk)};
            k_q[j + 1]   <= k_next;
            tag_q[j + 1] <= tag_q[j];
        end
    end

    `undef W

    // ---------------------------------------------------------------- 输出：反序变换 R(X32..X35) = (X35, X34, X33, X32)
    assign out_valid   = v_q[32];
    assign out_decrypt = dec_q[32];
    assign out_block   = {x_q[32][31:0], x_q[32][63:32], x_q[32][95:64], x_q[32][127:96]};
    assign out_key     = k_q[32];
    assign out_tag     = tag_q[32];

endmodule

`default_nettype wire
