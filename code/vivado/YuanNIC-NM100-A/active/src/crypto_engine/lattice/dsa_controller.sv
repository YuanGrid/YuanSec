// ML-DSA（FIPS 204）微码控制器：KeyGen / Sign / Verify 三个操作的完整数据通路
//
// 结构（微码指令表、周期数、接口见 lattice/AGENTS.md）：
//   - 多项式存储 dsa_poly_ram：64 个槽（每个 256 系数 × 23 位），2 读 1 写（DBG=1 时第三份副本给调试口）；
//   - 计算单元：lattice_ntt（DSA 参数，8 层）、poly_pointwise（DSA 参数，逐系数点乘）、
//     dsa_pack / dsa_unpack（20 位字段打包解包 + SECRET / T0 / Z 偏移变换）、
//     4 路并行 dsa_round（Power2Round / Decompose / MakeHint / UseHint）、dsa_norm（范数检查）、
//     rejection_sample（RejNTT / RejBounded η=2/4）、SampleInBall 与 hint 编解码（本文件内）；
//   - 哈希单元：一份 sha3_shake，按请求切换 SHAKE128 / SHAKE256；
//   - 8 位程序计数器 + 组合译码的微码 ROM，三个操作各一段程序。
//
// 输入 / 输出缓冲各 1024 × 64 位（8 KB），地址语义同 device_request.h。
//   keygen：IN = ξ(32)                         OUT = pk ‖ sk
//   sign  ：IN = sk ‖ μ(64) ‖ rnd(32)          OUT = σ
//   verify：IN = pk ‖ μ(64) ‖ σ                OUT = 1 字节（1 通过 / 0 不通过）
//
// 参考模型：code/pqc/simulator/{lattice_signature,lattice_arithmetic,device_simulator}.c
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module dsa_controller #(
    parameter bit DBG = 1'b0
) (
    input  wire         clk,
    input  wire         rst,
    // 请求（语义同 device_request.h：opcode 1 keygen / 4 sign / 5 verify，alg 0x11 / 0x12 / 0x13）
    input  wire         start,
    input  wire [7:0]   alg,
    input  wire [3:0]   opcode,
    input  wire [15:0]  in_bytes,
    input  wire [15:0]  out_bytes,
    // 输入缓冲（主机写，控制器读）
    input  wire         in_we,
    input  wire [9:0]   in_waddr,
    input  wire [63:0]  in_wdata,
    // 输出缓冲（控制器写，主机读）
    output logic        out_we,
    output logic [9:0]  out_waddr,
    output logic [63:0] out_wdata,
    input  wire [9:0]   out_raddr,
    output logic [63:0] out_rdata,
    // 状态
    output wire         busy,
    output wire         done,
    output wire [7:0]   err,          // device_request.h 错误码：1 操作 / 2 算法 / 3 长度 / 4 内部 / 5 输入
    output wire [31:0]  cycles,
    // 调试读口（DBG=1 时有效）
    input  wire         dbg_en,
    input  wire [5:0]   dbg_poly,
    input  wire [5:0]   dbg_row,
    output logic [91:0] dbg_data
);

    localparam logic [22:0] Q  = 23'd8380417;
    localparam logic [22:0] QH = 23'd4190208;      // (q−1)/2

    // ---------------------------------------------------------------- 多项式槽（64 个）
    localparam logic [5:0] SL_S1   = 6'd0;    // 0..6   sign/keygen: s1（NTT 域）/ s1 普通域
    localparam logic [5:0] SL_S2   = 6'd8;    // 8..15  s2（NTT 域）/ s2 普通域
    localparam logic [5:0] SL_T0   = 6'd16;   // 16..23 sign: t0（NTT 域）/ keygen: t
    localparam logic [5:0] SL_Y    = 6'd24;   // 24..30 sign: y → z / keygen: t0 临时 / verify: z
    localparam logic [5:0] SL_YH   = 6'd32;   // 32..38 NTT(y) / NTT(z)（w 算完后复用为临时）
    localparam logic [5:0] SL_W    = 6'd40;   // 40..47 sign: w / verify: az / keygen: t1 临时
    localparam logic [5:0] SL_CS2  = 6'd48;   // 48..55 sign: cs2 / verify: t1
    localparam logic [5:0] SL_HINT = 6'd56;   // 56..63 hint 多项式（0/1 系数）
    localparam logic [5:0] SL_C    = 6'd7;    // c（sign/verify）；sign 的 w 循环里当乘积临时
    localparam logic [5:0] SL_A    = 6'd31;   // A[i][j] 生成槽 / 临时
    localparam logic [5:0] SL_ACC  = 6'd39;   // 累加器

    // ---------------------------------------------------------------- 微码指令
    localparam logic [5:0] CMD_END        = 6'd0;
    localparam logic [5:0] CMD_CLR_I      = 6'd1;
    localparam logic [5:0] CMD_CLR_J      = 6'd2;
    localparam logic [5:0] CMD_CLR_ATT    = 6'd3;
    localparam logic [5:0] CMD_SET_I      = 6'd4;
    localparam logic [5:0] CMD_SET_J      = 6'd5;
    localparam logic [5:0] CMD_SET_ATT    = 6'd6;
    localparam logic [5:0] CMD_BR         = 6'd7;
    localparam logic [5:0] CMD_BR_FAIL    = 6'd8;
    localparam logic [5:0] CMD_CLR_FAIL   = 6'd9;
    localparam logic [5:0] CMD_SET_ERR    = 6'd10;
    localparam logic [5:0] CMD_SET_B      = 6'd11;
    localparam logic [5:0] CMD_SET_A      = 6'd12;
    localparam logic [5:0] CMD_SET_BO     = 6'd13;
    localparam logic [5:0] CMD_SET_DST    = 6'd14;
    localparam logic [5:0] CMD_SET_L      = 6'd15;
    localparam logic [5:0] CMD_SET_RA     = 6'd16;
    localparam logic [5:0] CMD_SET_RB     = 6'd17;
    localparam logic [5:0] CMD_SET_RC     = 6'd18;
    localparam logic [5:0] CMD_SET_RD     = 6'd19;
    localparam logic [5:0] CMD_NTT_F      = 6'd20;
    localparam logic [5:0] CMD_NTT_I      = 6'd21;
    localparam logic [5:0] CMD_MUL        = 6'd22;
    localparam logic [5:0] CMD_P_ADD      = 6'd23;
    localparam logic [5:0] CMD_P_SUB      = 6'd24;
    localparam logic [5:0] CMD_P_COPY     = 6'd25;
    localparam logic [5:0] CMD_P_ZERO     = 6'd26;
    localparam logic [5:0] CMD_P_SCALE    = 6'd27;
    localparam logic [5:0] CMD_PACK       = 6'd28;
    localparam logic [5:0] CMD_UNPACK     = 6'd29;
    localparam logic [5:0] CMD_ROUND      = 6'd30;
    localparam logic [5:0] CMD_NORM       = 6'd31;
    localparam logic [5:0] CMD_CHK_ONES   = 6'd32;
    localparam logic [5:0] CMD_CLR_ONES   = 6'd33;
    localparam logic [5:0] CMD_SAMPLE     = 6'd34;
    localparam logic [5:0] CMD_H_G        = 6'd35;
    localparam logic [5:0] CMD_H_TR       = 6'd36;
    localparam logic [5:0] CMD_H_RHO2     = 6'd37;
    localparam logic [5:0] CMD_H_CTILDE   = 6'd38;
    localparam logic [5:0] CMD_H_SIB      = 6'd39;
    localparam logic [5:0] CMD_H_EMASK    = 6'd40;
    localparam logic [5:0] CMD_CP_IS      = 6'd41;
    localparam logic [5:0] CMD_CP_SO      = 6'd42;
    localparam logic [5:0] CMD_CP_SS      = 6'd43;
    localparam logic [5:0] CMD_CP_IO      = 6'd44;
    localparam logic [5:0] CMD_CP_DIFF    = 6'd45;
    localparam logic [5:0] CMD_ZERO_OUT   = 6'd46;
    localparam logic [5:0] CMD_OUT_RESULT = 6'd47;
    localparam logic [5:0] CMD_HINT_PACK  = 6'd48;
    localparam logic [5:0] CMD_HINT_UNPACK = 6'd49;
    localparam logic [5:0] CMD_CLR_DIFF   = 6'd50;

    localparam logic [4:0] D_RT_SEC = 5'h1F;   // PACK/UNPACK 运行时 d 选择
    localparam logic [4:0] D_RT_Z   = 5'h1E;
    localparam logic [4:0] D_RT_W1  = 5'h1D;

    localparam logic [1:0] XF_RAW = 2'd0, XF_SECRET = 2'd1, XF_T0 = 2'd2, XF_Z = 2'd3;

    // 微码字段（pa 按 cmd 重载，含义见 AGENTS.md 的「微码字段映射」）
    typedef struct packed {
        logic [5:0]  cmd;
        logic [7:0]  pa;
        logic [6:0]  pb;
        logic [6:0]  pc;
        logic [15:0] imm;
        logic [7:0]  jtgt;
    } uop_t;

    logic [2:0] op_q;      // 1 keygen / 4 sign / 5 verify

    // ---------------------------------------------------------------- 参数 / 配置寄存器
    logic [3:0]  k_q, l_q;
    logic [2:0]  eta_q;
    logic [6:0]  tau_q;
    logic [7:0]  omega_q;
    logic        g88_q;
    logic [22:0] gamma1_q;
    logic [6:0]  ctl_q;       // c_tilde 字节数（32 / 48 / 64）
    logic [4:0]  dsec_q;      // 秘密系数位宽（3 / 4）
    logic [4:0]  dz_q;        // z 位宽（18 / 20）
    logic [4:0]  dw1_q;       // w1 位宽（4 / 6）
    logic [15:0] enc_q;       // 秘密多项式编码字节数（96 / 128）
    logic [15:0] zlen_q;      // z 多项式编码字节数（576 / 640）
    logic [8:0]  w1poly_q;    // w1 多项式编码字节数（128 / 192）
    logic [15:0] w1len_q;     // w1 向量编码字节数（768 / 1024）
    logic [15:0] pk_q, sk_q, sig_q;
    logic [7:0]  hint_len_q;
    logic [22:0] th_z_q, th_r0_q, th_ct0_q;

    // ---------------------------------------------------------------- 缓冲 / 暂存
    // 输入缓冲 1 写 1 读 → 一块 BRAM（显式 block，避免被推断成寄存器堆）。
    // 输出缓冲 1 写 2 读（控制器内部读 + 主机读），拆成两份 1 写 1 读副本同步写：
    // 2026-12-24 之前和字节写口写在同一个 always_ff 里，Vivado 推断 BRAM 失败、
    // 整块 out_mem 被实现成 65,536 个 FF + 巨型读 mux（dsa_controller 158K LUT 的主因）。
    (* ram_style = "block" *) logic [63:0] in_mem    [0:1023];
    (* ram_style = "block" *) logic [63:0] out_mem_a [0:1023];
    (* ram_style = "block" *) logic [63:0] out_mem_b [0:1023];

    logic        in_rd_en;
    logic [9:0]  in_rd_addr;
    logic [63:0] in_rd_data;

    logic        out_rd_i_en;
    logic [9:0]  out_rd_i_addr;
    logic [63:0] out_rd_i_data;

    logic        out_bwe;
    logic [12:0] out_baddr;
    logic [7:0]  out_bdata;

    // 整字写和字节写合并成一个带 8 位字节使能的写口（两者在状态机里互斥；字节写优先）
    logic        out_wr_en;
    logic [9:0]  out_wr_addr;
    logic [63:0] out_wr_data;
    logic [7:0]  out_wr_be;
    always_comb begin
        if (out_bwe) begin
            out_wr_en   = 1'b1;
            out_wr_addr = out_baddr[12:3];
            out_wr_data = {8{out_bdata}};
            out_wr_be   = 8'b1 << out_baddr[2:0];
        end else begin
            out_wr_en   = out_we;
            out_wr_addr = out_waddr;
            out_wr_data = out_wdata;
            out_wr_be   = 8'hFF;
        end
    end

    always_ff @(posedge clk) begin
        if (in_we)       in_mem[in_waddr] <= in_wdata;
        if (in_rd_en)    in_rd_data       <= in_mem[in_rd_addr];
        if (out_wr_en) begin
            for (int b = 0; b < 8; b = b + 1) begin
                if (out_wr_be[b]) begin
                    out_mem_a[out_wr_addr][8*b +: 8] <= out_wr_data[8*b +: 8];
                    out_mem_b[out_wr_addr][8*b +: 8] <= out_wr_data[8*b +: 8];
                end
            end
        end
        if (out_rd_i_en) out_rd_i_data <= out_mem_b[out_rd_i_addr];
        out_rdata <= out_mem_a[out_raddr];
    end

    // 暂存区 32 × 64 位 = 256 字节
    //   0..32    rho（G 输出 / IN 拷入）
    //   32..96   rho'（keygen）/ rho''（sign）
    //   96..128  keygen: K；同时是种子扩展区（96..130：rho 副本 + j,i 或 ctr）
    //   168..216 c_tilde（sign 输出 / verify 哈希结果）
    //   216..218 keygen G 的 k,l 尾巴
    logic [63:0] scratch [0:31];
    logic        sc_we;
    logic [4:0]  sc_waddr;
    logic [63:0] sc_wdata;

    always_ff @(posedge clk) begin
        if (sc_we) scratch[sc_waddr] <= sc_wdata;
    end

    // 哈希挤出流 / 引擎间握手（前向声明，解包、哈希、SIB 引擎共用）
    logic        hq_v_q, hq_last_q;
    logic [63:0] hq_data_q;
    logic        h_to_scr_q, h_to_out_q, h_to_rej_q, h_to_sib_q, h_to_unp_q;
    logic        sib_in_ready;
    logic        sb_done_q;

    // ---------------------------------------------------------------- 多项式存储
    logic [2:0]        pr_rd_en;
    logic [2:0][11:0]  pr_rd_addr;
    logic [2:0][91:0]  pr_rd_data;
    logic              pr_wr_en;
    logic [11:0]       pr_wr_addr;
    logic [91:0]       pr_wr_data;

    dsa_poly_ram #(.NPOLY(64), .NREAD(3), .ADDR_W(12)) u_pram (
        .clk(clk),
        .rd_en(pr_rd_en), .rd_addr(pr_rd_addr), .rd_data(pr_rd_data),
        .wr_en(pr_wr_en), .wr_addr(pr_wr_addr), .wr_data(pr_wr_data));

    assign dbg_data = DBG ? pr_rd_data[2] : 92'd0;

    // ---------------------------------------------------------------- 模运算小工具
    function automatic logic [22:0] addq(input logic [22:0] a, input logic [22:0] b);
        logic [23:0] s;
        s = {1'b0, a} + {1'b0, b};
        return (s >= 24'(Q)) ? 23'(s - 24'(Q)) : s[22:0];
    endfunction

    function automatic logic [22:0] subq(input logic [22:0] a, input logic [22:0] b);
        logic [23:0] t;
        t = 24'(a) + 24'(Q) - 24'(b);
        return (a >= b) ? 23'(a - b) : t[22:0];
    endfunction

    // (c << 13) mod q：46 位乘积折叠 3 次（2^23 ≡ 8191）+ 条件减（和 poly_pointwise DSA 同一套）
    function automatic logic [22:0] scale2_13(input logic [22:0] c);
        logic [45:0] p;
        logic [36:0] r2;
        logic [27:0] r3;
        logic [23:0] f3;
        p  = 46'(c) * 46'd8192;
        r2 = {14'd0, p[22:0]} + 37'(8191 * p[45:23]);
        r3 = {5'd0, r2[22:0]} + 28'(8191 * r2[36:23]);
        f3 = {1'b0, r3[22:0]} + 24'(8191 * r3[27:23]);
        return (f3 >= 24'(Q)) ? 23'(f3 - 24'(Q)) : f3[22:0];
    endfunction

    // 打包前的偏移变换：v = offset − signed(c)（offset 按 mode：η / 2^12 / γ1）
    function automatic logic [19:0] xform_pack(input logic [22:0] c, input logic [1:0] mode,
                                               input logic [2:0] eta, input logic [22:0] g1);
        logic [23:0] base, v;
        if (mode == XF_RAW) begin
            v = {1'b0, c};
        end else begin
            base = (mode == XF_SECRET) ? {21'd0, eta} :
                   (mode == XF_T0)     ? 24'd4096 : 24'(g1);
            if (c > QH) v = base + 24'(Q) - 24'(c);
            else        v = base - 24'(c);
        end
        return v[19:0];
    endfunction

    // 解包后的逆变换：c = offset − v mod q
    function automatic logic [22:0] xform_unpack(input logic [19:0] v, input logic [1:0] mode,
                                                 input logic [2:0] eta, input logic [22:0] g1);
        logic [23:0] base;
        if (mode == XF_RAW) begin
            return {3'b0, v};
        end else begin
            base = (mode == XF_SECRET) ? {21'd0, eta} :
                   (mode == XF_T0)     ? 24'd4096 : 24'(g1);
            if (24'(v) <= base) return 23'(base - 24'(v));
            else                return 23'(base + 24'(Q) - 24'(v));
        end
    endfunction

    // ================================================================ 微码 ROM
    logic [7:0]  pc_q;
    logic [10:0] upc;
    uop_t        u;

    assign upc = {op_q, pc_q};

    always_comb begin
        u = '0;
        u.cmd = CMD_END;
        unique case (upc)
            // ============================== KEYGEN（78 条）
            {3'd1, 8'd0}: begin u.cmd = 6'd11; u.pa = 8'd216; u.pb = 7'd3; end // SET_B
            {3'd1, 8'd1}: begin u.cmd = 6'd11; u.pa = 8'd217; u.pb = 7'd4; end // SET_B
            {3'd1, 8'd2}: begin u.cmd = 6'd35; end // H_G
            {3'd1, 8'd3}: begin u.cmd = 6'd13; u.pa = 8'd1; u.imm = 16'd32; end // SET_BO
            {3'd1, 8'd4}: begin u.cmd = 6'd15; u.pa = 8'd1; end // SET_L
            {3'd1, 8'd5}: begin u.cmd = 6'd42; u.pa = 8'd12; end // CP_SO
            {3'd1, 8'd6}: begin u.cmd = 6'd13; end // SET_BO
            {3'd1, 8'd7}: begin u.cmd = 6'd42; end // CP_SO
            {3'd1, 8'd8}: begin u.cmd = 6'd13; u.pa = 8'd1; end // SET_BO
            {3'd1, 8'd9}: begin u.cmd = 6'd42; end // CP_SO
            {3'd1, 8'd10}: begin u.cmd = 6'd1; end // CLR_I
            {3'd1, 8'd11}: begin u.cmd = 6'd11; u.pa = 8'd96; u.pb = 7'd1; end // SET_B
            {3'd1, 8'd12}: begin u.cmd = 6'd11; u.pa = 8'd97; end // SET_B
            {3'd1, 8'd13}: begin u.cmd = 6'd16; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd14}: begin u.cmd = 6'd34; u.imm = 16'd1; end // SAMPLE
            {3'd1, 8'd15}: begin u.cmd = 6'd7; u.imm = 16'd8; u.jtgt = 8'd11; end // BR
            {3'd1, 8'd16}: begin u.cmd = 6'd1; end // CLR_I
            {3'd1, 8'd17}: begin u.cmd = 6'd11; u.pa = 8'd96; u.pb = 7'd7; end // SET_B
            {3'd1, 8'd18}: begin u.cmd = 6'd11; u.pa = 8'd97; end // SET_B
            {3'd1, 8'd19}: begin u.cmd = 6'd16; u.pa = 8'd8; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd20}: begin u.cmd = 6'd34; u.imm = 16'd1; end // SAMPLE
            {3'd1, 8'd21}: begin u.cmd = 6'd7; u.jtgt = 8'd17; end // BR
            {3'd1, 8'd22}: begin u.cmd = 6'd1; end // CLR_I
            {3'd1, 8'd23}: begin u.cmd = 6'd14; u.pa = 8'd1; end // SET_DST
            {3'd1, 8'd24}: begin u.cmd = 6'd16; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd25}: begin u.cmd = 6'd28; u.imm = 16'd63; end // PACK
            {3'd1, 8'd26}: begin u.cmd = 6'd7; u.imm = 16'd8; u.jtgt = 8'd23; end // BR
            {3'd1, 8'd27}: begin u.cmd = 6'd1; end // CLR_I
            {3'd1, 8'd28}: begin u.cmd = 6'd14; u.pa = 8'd2; end // SET_DST
            {3'd1, 8'd29}: begin u.cmd = 6'd16; u.pa = 8'd8; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd30}: begin u.cmd = 6'd28; u.imm = 16'd63; end // PACK
            {3'd1, 8'd31}: begin u.cmd = 6'd7; u.jtgt = 8'd28; end // BR
            {3'd1, 8'd32}: begin u.cmd = 6'd1; end // CLR_I
            {3'd1, 8'd33}: begin u.cmd = 6'd16; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd34}: begin u.cmd = 6'd20; end // NTT_F
            {3'd1, 8'd35}: begin u.cmd = 6'd7; u.imm = 16'd8; u.jtgt = 8'd33; end // BR
            {3'd1, 8'd36}: begin u.cmd = 6'd43; u.pb = 7'd12; u.imm = 16'd4; end // CP_SS
            {3'd1, 8'd37}: begin u.cmd = 6'd1; end // CLR_I
            {3'd1, 8'd38}: begin u.cmd = 6'd18; u.pa = 8'd39; end // SET_RC
            {3'd1, 8'd39}: begin u.cmd = 6'd26; end // P_ZERO
            {3'd1, 8'd40}: begin u.cmd = 6'd2; end // CLR_J
            {3'd1, 8'd41}: begin u.cmd = 6'd11; u.pa = 8'd128; u.pb = 7'd2; end // SET_B
            {3'd1, 8'd42}: begin u.cmd = 6'd11; u.pa = 8'd129; u.pb = 7'd1; end // SET_B
            {3'd1, 8'd43}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd1, 8'd44}: begin u.cmd = 6'd34; end // SAMPLE
            {3'd1, 8'd45}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd1, 8'd46}: begin u.cmd = 6'd17; u.imm = 16'd2; end // SET_RB
            {3'd1, 8'd47}: begin u.cmd = 6'd18; u.pa = 8'd7; end // SET_RC
            {3'd1, 8'd48}: begin u.cmd = 6'd22; end // MUL
            {3'd1, 8'd49}: begin u.cmd = 6'd16; u.pa = 8'd39; end // SET_RA
            {3'd1, 8'd50}: begin u.cmd = 6'd17; u.pa = 8'd7; end // SET_RB
            {3'd1, 8'd51}: begin u.cmd = 6'd18; u.pa = 8'd39; end // SET_RC
            {3'd1, 8'd52}: begin u.cmd = 6'd23; end // P_ADD
            {3'd1, 8'd53}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd41; end // BR
            {3'd1, 8'd54}: begin u.cmd = 6'd16; u.pa = 8'd39; end // SET_RA
            {3'd1, 8'd55}: begin u.cmd = 6'd18; u.pa = 8'd16; u.imm = 16'd1; end // SET_RC
            {3'd1, 8'd56}: begin u.cmd = 6'd25; end // P_COPY
            {3'd1, 8'd57}: begin u.cmd = 6'd16; u.pa = 8'd16; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd58}: begin u.cmd = 6'd21; end // NTT_I
            {3'd1, 8'd59}: begin u.cmd = 6'd16; u.pa = 8'd16; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd60}: begin u.cmd = 6'd17; u.pa = 8'd8; u.imm = 16'd1; end // SET_RB
            {3'd1, 8'd61}: begin u.cmd = 6'd18; u.pa = 8'd16; u.imm = 16'd1; end // SET_RC
            {3'd1, 8'd62}: begin u.cmd = 6'd23; end // P_ADD
            {3'd1, 8'd63}: begin u.cmd = 6'd7; u.jtgt = 8'd38; end // BR
            {3'd1, 8'd64}: begin u.cmd = 6'd1; end // CLR_I
            {3'd1, 8'd65}: begin u.cmd = 6'd16; u.pa = 8'd16; u.imm = 16'd1; end // SET_RA
            {3'd1, 8'd66}: begin u.cmd = 6'd18; u.pa = 8'd40; end // SET_RC
            {3'd1, 8'd67}: begin u.cmd = 6'd19; u.pa = 8'd24; end // SET_RD
            {3'd1, 8'd68}: begin u.cmd = 6'd30; end // ROUND
            {3'd1, 8'd69}: begin u.cmd = 6'd14; u.pa = 8'd4; end // SET_DST
            {3'd1, 8'd70}: begin u.cmd = 6'd16; u.pa = 8'd40; end // SET_RA
            {3'd1, 8'd71}: begin u.cmd = 6'd28; u.imm = 16'd10; end // PACK
            {3'd1, 8'd72}: begin u.cmd = 6'd14; u.pa = 8'd3; end // SET_DST
            {3'd1, 8'd73}: begin u.cmd = 6'd16; u.pa = 8'd24; end // SET_RA
            {3'd1, 8'd74}: begin u.cmd = 6'd28; u.imm = 16'd77; end // PACK
            {3'd1, 8'd75}: begin u.cmd = 6'd7; u.jtgt = 8'd65; end // BR
            {3'd1, 8'd76}: begin u.cmd = 6'd36; end // H_TR
            {3'd1, 8'd77}: begin u.cmd = 6'd0; end // END
            // ============================== SIGN（159 条）
            {3'd4, 8'd0}: begin u.cmd = 6'd9; end // CLR_FAIL
            {3'd4, 8'd1}: begin u.cmd = 6'd50; end // CLR_DIFF
            {3'd4, 8'd2}: begin u.cmd = 6'd3; end // CLR_ATT
            {3'd4, 8'd3}: begin u.cmd = 6'd12; end // SET_A
            {3'd4, 8'd4}: begin u.cmd = 6'd15; u.pa = 8'd1; end // SET_L
            {3'd4, 8'd5}: begin u.cmd = 6'd41; end // CP_IS
            {3'd4, 8'd6}: begin u.cmd = 6'd41; u.pa = 8'd12; end // CP_IS
            {3'd4, 8'd7}: begin u.cmd = 6'd1; end // CLR_I
            {3'd4, 8'd8}: begin u.cmd = 6'd12; u.pa = 8'd8; end // SET_A
            {3'd4, 8'd9}: begin u.cmd = 6'd16; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd10}: begin u.cmd = 6'd29; u.imm = 16'd63; end // UNPACK
            {3'd4, 8'd11}: begin u.cmd = 6'd16; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd12}: begin u.cmd = 6'd20; end // NTT_F
            {3'd4, 8'd13}: begin u.cmd = 6'd7; u.imm = 16'd8; u.jtgt = 8'd8; end // BR
            {3'd4, 8'd14}: begin u.cmd = 6'd8; u.jtgt = 8'd157; end // BR_FAIL
            {3'd4, 8'd15}: begin u.cmd = 6'd1; end // CLR_I
            {3'd4, 8'd16}: begin u.cmd = 6'd12; u.pa = 8'd9; end // SET_A
            {3'd4, 8'd17}: begin u.cmd = 6'd16; u.pa = 8'd8; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd18}: begin u.cmd = 6'd29; u.imm = 16'd63; end // UNPACK
            {3'd4, 8'd19}: begin u.cmd = 6'd16; u.pa = 8'd8; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd20}: begin u.cmd = 6'd20; end // NTT_F
            {3'd4, 8'd21}: begin u.cmd = 6'd7; u.jtgt = 8'd16; end // BR
            {3'd4, 8'd22}: begin u.cmd = 6'd8; u.jtgt = 8'd157; end // BR_FAIL
            {3'd4, 8'd23}: begin u.cmd = 6'd1; end // CLR_I
            {3'd4, 8'd24}: begin u.cmd = 6'd12; u.pa = 8'd10; end // SET_A
            {3'd4, 8'd25}: begin u.cmd = 6'd16; u.pa = 8'd16; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd26}: begin u.cmd = 6'd29; u.imm = 16'd77; end // UNPACK
            {3'd4, 8'd27}: begin u.cmd = 6'd16; u.pa = 8'd16; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd28}: begin u.cmd = 6'd20; end // NTT_F
            {3'd4, 8'd29}: begin u.cmd = 6'd7; u.jtgt = 8'd24; end // BR
            {3'd4, 8'd30}: begin u.cmd = 6'd37; end // H_RHO2
            {3'd4, 8'd31}: begin u.cmd = 6'd9; end // CLR_FAIL
            {3'd4, 8'd32}: begin u.cmd = 6'd2; end // CLR_J
            {3'd4, 8'd33}: begin u.cmd = 6'd11; u.pa = 8'd96; u.pb = 7'd5; end // SET_B
            {3'd4, 8'd34}: begin u.cmd = 6'd11; u.pa = 8'd97; u.pb = 7'd6; end // SET_B
            {3'd4, 8'd35}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd4, 8'd36}: begin u.cmd = 6'd40; end // H_EMASK
            {3'd4, 8'd37}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd33; end // BR
            {3'd4, 8'd38}: begin u.cmd = 6'd43; u.pb = 7'd12; u.imm = 16'd4; end // CP_SS
            {3'd4, 8'd39}: begin u.cmd = 6'd2; end // CLR_J
            {3'd4, 8'd40}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd4, 8'd41}: begin u.cmd = 6'd18; u.pa = 8'd32; u.imm = 16'd2; end // SET_RC
            {3'd4, 8'd42}: begin u.cmd = 6'd25; end // P_COPY
            {3'd4, 8'd43}: begin u.cmd = 6'd16; u.pa = 8'd32; u.imm = 16'd2; end // SET_RA
            {3'd4, 8'd44}: begin u.cmd = 6'd20; end // NTT_F
            {3'd4, 8'd45}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd40; end // BR
            {3'd4, 8'd46}: begin u.cmd = 6'd1; end // CLR_I
            {3'd4, 8'd47}: begin u.cmd = 6'd18; u.pa = 8'd39; end // SET_RC
            {3'd4, 8'd48}: begin u.cmd = 6'd26; end // P_ZERO
            {3'd4, 8'd49}: begin u.cmd = 6'd2; end // CLR_J
            {3'd4, 8'd50}: begin u.cmd = 6'd11; u.pa = 8'd128; u.pb = 7'd2; end // SET_B
            {3'd4, 8'd51}: begin u.cmd = 6'd11; u.pa = 8'd129; u.pb = 7'd1; end // SET_B
            {3'd4, 8'd52}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd53}: begin u.cmd = 6'd34; end // SAMPLE
            {3'd4, 8'd54}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd55}: begin u.cmd = 6'd17; u.pa = 8'd32; u.imm = 16'd2; end // SET_RB
            {3'd4, 8'd56}: begin u.cmd = 6'd18; u.pa = 8'd7; end // SET_RC
            {3'd4, 8'd57}: begin u.cmd = 6'd22; end // MUL
            {3'd4, 8'd58}: begin u.cmd = 6'd16; u.pa = 8'd39; end // SET_RA
            {3'd4, 8'd59}: begin u.cmd = 6'd17; u.pa = 8'd7; end // SET_RB
            {3'd4, 8'd60}: begin u.cmd = 6'd18; u.pa = 8'd39; end // SET_RC
            {3'd4, 8'd61}: begin u.cmd = 6'd23; end // P_ADD
            {3'd4, 8'd62}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd50; end // BR
            {3'd4, 8'd63}: begin u.cmd = 6'd16; u.pa = 8'd39; end // SET_RA
            {3'd4, 8'd64}: begin u.cmd = 6'd18; u.pa = 8'd40; u.imm = 16'd1; end // SET_RC
            {3'd4, 8'd65}: begin u.cmd = 6'd25; end // P_COPY
            {3'd4, 8'd66}: begin u.cmd = 6'd16; u.pa = 8'd40; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd67}: begin u.cmd = 6'd21; end // NTT_I
            {3'd4, 8'd68}: begin u.cmd = 6'd7; u.jtgt = 8'd47; end // BR
            {3'd4, 8'd69}: begin u.cmd = 6'd1; end // CLR_I
            {3'd4, 8'd70}: begin u.cmd = 6'd16; u.pa = 8'd40; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd71}: begin u.cmd = 6'd18; u.pa = 8'd31; end // SET_RC
            {3'd4, 8'd72}: begin u.cmd = 6'd19; u.pa = 8'd39; end // SET_RD
            {3'd4, 8'd73}: begin u.cmd = 6'd30; u.imm = 16'd1; end // ROUND
            {3'd4, 8'd74}: begin u.cmd = 6'd14; u.pa = 8'd6; end // SET_DST
            {3'd4, 8'd75}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd76}: begin u.cmd = 6'd28; u.imm = 16'd29; end // PACK
            {3'd4, 8'd77}: begin u.cmd = 6'd7; u.jtgt = 8'd70; end // BR
            {3'd4, 8'd78}: begin u.cmd = 6'd38; end // H_CTILDE
            {3'd4, 8'd79}: begin u.cmd = 6'd18; u.pa = 8'd7; end // SET_RC
            {3'd4, 8'd80}: begin u.cmd = 6'd26; end // P_ZERO
            {3'd4, 8'd81}: begin u.cmd = 6'd39; end // H_SIB
            {3'd4, 8'd82}: begin u.cmd = 6'd16; u.pa = 8'd7; end // SET_RA
            {3'd4, 8'd83}: begin u.cmd = 6'd20; end // NTT_F
            {3'd4, 8'd84}: begin u.cmd = 6'd2; end // CLR_J
            {3'd4, 8'd85}: begin u.cmd = 6'd16; u.pa = 8'd7; end // SET_RA
            {3'd4, 8'd86}: begin u.cmd = 6'd17; u.imm = 16'd2; end // SET_RB
            {3'd4, 8'd87}: begin u.cmd = 6'd18; u.pa = 8'd31; end // SET_RC
            {3'd4, 8'd88}: begin u.cmd = 6'd22; end // MUL
            {3'd4, 8'd89}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd90}: begin u.cmd = 6'd21; end // NTT_I
            {3'd4, 8'd91}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd4, 8'd92}: begin u.cmd = 6'd17; u.pa = 8'd31; end // SET_RB
            {3'd4, 8'd93}: begin u.cmd = 6'd18; u.pa = 8'd24; u.imm = 16'd2; end // SET_RC
            {3'd4, 8'd94}: begin u.cmd = 6'd23; end // P_ADD
            {3'd4, 8'd95}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd85; end // BR
            {3'd4, 8'd96}: begin u.cmd = 6'd2; end // CLR_J
            {3'd4, 8'd97}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd4, 8'd98}: begin u.cmd = 6'd31; end // NORM
            {3'd4, 8'd99}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd97; end // BR
            {3'd4, 8'd100}: begin u.cmd = 6'd1; end // CLR_I
            {3'd4, 8'd101}: begin u.cmd = 6'd16; u.pa = 8'd7; end // SET_RA
            {3'd4, 8'd102}: begin u.cmd = 6'd17; u.pa = 8'd8; u.imm = 16'd1; end // SET_RB
            {3'd4, 8'd103}: begin u.cmd = 6'd18; u.pa = 8'd31; end // SET_RC
            {3'd4, 8'd104}: begin u.cmd = 6'd22; end // MUL
            {3'd4, 8'd105}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd106}: begin u.cmd = 6'd21; end // NTT_I
            {3'd4, 8'd107}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd108}: begin u.cmd = 6'd18; u.pa = 8'd48; u.imm = 16'd1; end // SET_RC
            {3'd4, 8'd109}: begin u.cmd = 6'd25; end // P_COPY
            {3'd4, 8'd110}: begin u.cmd = 6'd16; u.pa = 8'd40; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd111}: begin u.cmd = 6'd17; u.pa = 8'd48; u.imm = 16'd1; end // SET_RB
            {3'd4, 8'd112}: begin u.cmd = 6'd18; u.pa = 8'd31; end // SET_RC
            {3'd4, 8'd113}: begin u.cmd = 6'd24; end // P_SUB
            {3'd4, 8'd114}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd115}: begin u.cmd = 6'd18; u.pa = 8'd39; end // SET_RC
            {3'd4, 8'd116}: begin u.cmd = 6'd19; u.pa = 8'd32; end // SET_RD
            {3'd4, 8'd117}: begin u.cmd = 6'd30; u.imm = 16'd1; end // ROUND
            {3'd4, 8'd118}: begin u.cmd = 6'd16; u.pa = 8'd32; end // SET_RA
            {3'd4, 8'd119}: begin u.cmd = 6'd31; u.imm = 16'd1; end // NORM
            {3'd4, 8'd120}: begin u.cmd = 6'd7; u.jtgt = 8'd101; end // BR
            {3'd4, 8'd121}: begin u.cmd = 6'd8; u.jtgt = 8'd154; end // BR_FAIL
            {3'd4, 8'd122}: begin u.cmd = 6'd33; end // CLR_ONES
            {3'd4, 8'd123}: begin u.cmd = 6'd1; end // CLR_I
            {3'd4, 8'd124}: begin u.cmd = 6'd16; u.pa = 8'd7; end // SET_RA
            {3'd4, 8'd125}: begin u.cmd = 6'd17; u.pa = 8'd16; u.imm = 16'd1; end // SET_RB
            {3'd4, 8'd126}: begin u.cmd = 6'd18; u.pa = 8'd31; end // SET_RC
            {3'd4, 8'd127}: begin u.cmd = 6'd22; end // MUL
            {3'd4, 8'd128}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd129}: begin u.cmd = 6'd21; end // NTT_I
            {3'd4, 8'd130}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd4, 8'd131}: begin u.cmd = 6'd31; u.imm = 16'd2; end // NORM
            {3'd4, 8'd132}: begin u.cmd = 6'd16; u.pa = 8'd48; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd133}: begin u.cmd = 6'd17; u.pa = 8'd31; end // SET_RB
            {3'd4, 8'd134}: begin u.cmd = 6'd18; u.pa = 8'd32; end // SET_RC
            {3'd4, 8'd135}: begin u.cmd = 6'd24; end // P_SUB
            {3'd4, 8'd136}: begin u.cmd = 6'd16; u.pa = 8'd40; u.imm = 16'd1; end // SET_RA
            {3'd4, 8'd137}: begin u.cmd = 6'd17; u.pa = 8'd32; end // SET_RB
            {3'd4, 8'd138}: begin u.cmd = 6'd18; u.pa = 8'd56; u.imm = 16'd1; end // SET_RC
            {3'd4, 8'd139}: begin u.cmd = 6'd19; u.pa = 8'd39; end // SET_RD
            {3'd4, 8'd140}: begin u.cmd = 6'd30; u.imm = 16'd2; end // ROUND
            {3'd4, 8'd141}: begin u.cmd = 6'd7; u.jtgt = 8'd124; end // BR
            {3'd4, 8'd142}: begin u.cmd = 6'd32; end // CHK_ONES
            {3'd4, 8'd143}: begin u.cmd = 6'd8; u.jtgt = 8'd154; end // BR_FAIL
            {3'd4, 8'd144}: begin u.cmd = 6'd13; end // SET_BO
            {3'd4, 8'd145}: begin u.cmd = 6'd15; u.pa = 8'd3; end // SET_L
            {3'd4, 8'd146}: begin u.cmd = 6'd42; u.pa = 8'd21; end // CP_SO
            {3'd4, 8'd147}: begin u.cmd = 6'd2; end // CLR_J
            {3'd4, 8'd148}: begin u.cmd = 6'd14; u.pa = 8'd5; end // SET_DST
            {3'd4, 8'd149}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd4, 8'd150}: begin u.cmd = 6'd28; u.imm = 16'd126; end // PACK
            {3'd4, 8'd151}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd148; end // BR
            {3'd4, 8'd152}: begin u.cmd = 6'd48; end // HINT_PACK
            {3'd4, 8'd153}: begin u.cmd = 6'd0; end // END
            {3'd4, 8'd154}: begin u.cmd = 6'd7; u.imm = 16'd18; u.jtgt = 8'd31; end // BR
            {3'd4, 8'd155}: begin u.cmd = 6'd10; u.imm = 16'd4; end // SET_ERR
            {3'd4, 8'd156}: begin u.cmd = 6'd0; end // END
            {3'd4, 8'd157}: begin u.cmd = 6'd10; u.imm = 16'd5; end // SET_ERR
            {3'd4, 8'd158}: begin u.cmd = 6'd0; end // END
            // ============================== VERIFY（87 条）
            {3'd5, 8'd0}: begin u.cmd = 6'd9; end // CLR_FAIL
            {3'd5, 8'd1}: begin u.cmd = 6'd50; end // CLR_DIFF
            {3'd5, 8'd2}: begin u.cmd = 6'd12; end // SET_A
            {3'd5, 8'd3}: begin u.cmd = 6'd15; u.pa = 8'd1; end // SET_L
            {3'd5, 8'd4}: begin u.cmd = 6'd41; end // CP_IS
            {3'd5, 8'd5}: begin u.cmd = 6'd41; u.pa = 8'd12; end // CP_IS
            {3'd5, 8'd6}: begin u.cmd = 6'd2; end // CLR_J
            {3'd5, 8'd7}: begin u.cmd = 6'd12; u.pa = 8'd7; end // SET_A
            {3'd5, 8'd8}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd5, 8'd9}: begin u.cmd = 6'd29; u.imm = 16'd126; end // UNPACK
            {3'd5, 8'd10}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd5, 8'd11}: begin u.cmd = 6'd31; end // NORM
            {3'd5, 8'd12}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd7; end // BR
            {3'd5, 8'd13}: begin u.cmd = 6'd12; u.pa = 8'd5; end // SET_A
            {3'd5, 8'd14}: begin u.cmd = 6'd49; end // HINT_UNPACK
            {3'd5, 8'd15}: begin u.cmd = 6'd2; end // CLR_J
            {3'd5, 8'd16}: begin u.cmd = 6'd16; u.pa = 8'd24; u.imm = 16'd2; end // SET_RA
            {3'd5, 8'd17}: begin u.cmd = 6'd18; u.pa = 8'd32; u.imm = 16'd2; end // SET_RC
            {3'd5, 8'd18}: begin u.cmd = 6'd25; end // P_COPY
            {3'd5, 8'd19}: begin u.cmd = 6'd16; u.pa = 8'd32; u.imm = 16'd2; end // SET_RA
            {3'd5, 8'd20}: begin u.cmd = 6'd20; end // NTT_F
            {3'd5, 8'd21}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd16; end // BR
            {3'd5, 8'd22}: begin u.cmd = 6'd1; end // CLR_I
            {3'd5, 8'd23}: begin u.cmd = 6'd12; u.pa = 8'd6; end // SET_A
            {3'd5, 8'd24}: begin u.cmd = 6'd16; u.pa = 8'd48; u.imm = 16'd1; end // SET_RA
            {3'd5, 8'd25}: begin u.cmd = 6'd29; u.imm = 16'd10; end // UNPACK
            {3'd5, 8'd26}: begin u.cmd = 6'd16; u.pa = 8'd48; u.imm = 16'd1; end // SET_RA
            {3'd5, 8'd27}: begin u.cmd = 6'd18; u.pa = 8'd48; u.imm = 16'd1; end // SET_RC
            {3'd5, 8'd28}: begin u.cmd = 6'd27; end // P_SCALE
            {3'd5, 8'd29}: begin u.cmd = 6'd16; u.pa = 8'd48; u.imm = 16'd1; end // SET_RA
            {3'd5, 8'd30}: begin u.cmd = 6'd20; end // NTT_F
            {3'd5, 8'd31}: begin u.cmd = 6'd7; u.jtgt = 8'd23; end // BR
            {3'd5, 8'd32}: begin u.cmd = 6'd18; u.pa = 8'd7; end // SET_RC
            {3'd5, 8'd33}: begin u.cmd = 6'd26; end // P_ZERO
            {3'd5, 8'd34}: begin u.cmd = 6'd39; u.imm = 16'd1; end // H_SIB
            {3'd5, 8'd35}: begin u.cmd = 6'd16; u.pa = 8'd7; end // SET_RA
            {3'd5, 8'd36}: begin u.cmd = 6'd20; end // NTT_F
            {3'd5, 8'd37}: begin u.cmd = 6'd1; end // CLR_I
            {3'd5, 8'd38}: begin u.cmd = 6'd18; end // SET_RC
            {3'd5, 8'd39}: begin u.cmd = 6'd26; end // P_ZERO
            {3'd5, 8'd40}: begin u.cmd = 6'd2; end // CLR_J
            {3'd5, 8'd41}: begin u.cmd = 6'd11; u.pa = 8'd128; u.pb = 7'd2; end // SET_B
            {3'd5, 8'd42}: begin u.cmd = 6'd11; u.pa = 8'd129; u.pb = 7'd1; end // SET_B
            {3'd5, 8'd43}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd5, 8'd44}: begin u.cmd = 6'd34; end // SAMPLE
            {3'd5, 8'd45}: begin u.cmd = 6'd16; u.pa = 8'd31; end // SET_RA
            {3'd5, 8'd46}: begin u.cmd = 6'd17; u.pa = 8'd32; u.imm = 16'd2; end // SET_RB
            {3'd5, 8'd47}: begin u.cmd = 6'd18; u.pa = 8'd16; end // SET_RC
            {3'd5, 8'd48}: begin u.cmd = 6'd22; end // MUL
            {3'd5, 8'd49}: begin u.cmd = 6'd16; end // SET_RA
            {3'd5, 8'd50}: begin u.cmd = 6'd17; u.pa = 8'd16; end // SET_RB
            {3'd5, 8'd51}: begin u.cmd = 6'd18; end // SET_RC
            {3'd5, 8'd52}: begin u.cmd = 6'd23; end // P_ADD
            {3'd5, 8'd53}: begin u.cmd = 6'd7; u.imm = 16'd9; u.jtgt = 8'd41; end // BR
            {3'd5, 8'd54}: begin u.cmd = 6'd16; end // SET_RA
            {3'd5, 8'd55}: begin u.cmd = 6'd18; u.pa = 8'd40; u.imm = 16'd1; end // SET_RC
            {3'd5, 8'd56}: begin u.cmd = 6'd25; end // P_COPY
            {3'd5, 8'd57}: begin u.cmd = 6'd16; u.pa = 8'd40; u.imm = 16'd1; end // SET_RA
            {3'd5, 8'd58}: begin u.cmd = 6'd21; end // NTT_I
            {3'd5, 8'd59}: begin u.cmd = 6'd7; u.jtgt = 8'd38; end // BR
            {3'd5, 8'd60}: begin u.cmd = 6'd1; end // CLR_I
            {3'd5, 8'd61}: begin u.cmd = 6'd16; u.pa = 8'd7; end // SET_RA
            {3'd5, 8'd62}: begin u.cmd = 6'd17; u.pa = 8'd48; u.imm = 16'd1; end // SET_RB
            {3'd5, 8'd63}: begin u.cmd = 6'd18; u.pa = 8'd16; end // SET_RC
            {3'd5, 8'd64}: begin u.cmd = 6'd22; end // MUL
            {3'd5, 8'd65}: begin u.cmd = 6'd16; u.pa = 8'd16; end // SET_RA
            {3'd5, 8'd66}: begin u.cmd = 6'd21; end // NTT_I
            {3'd5, 8'd67}: begin u.cmd = 6'd16; u.pa = 8'd40; u.imm = 16'd1; end // SET_RA
            {3'd5, 8'd68}: begin u.cmd = 6'd17; u.pa = 8'd16; end // SET_RB
            {3'd5, 8'd69}: begin u.cmd = 6'd18; u.pa = 8'd8; end // SET_RC
            {3'd5, 8'd70}: begin u.cmd = 6'd24; end // P_SUB
            {3'd5, 8'd71}: begin u.cmd = 6'd16; u.pa = 8'd56; u.imm = 16'd1; end // SET_RA
            {3'd5, 8'd72}: begin u.cmd = 6'd17; u.pa = 8'd8; end // SET_RB
            {3'd5, 8'd73}: begin u.cmd = 6'd18; end // SET_RC
            {3'd5, 8'd74}: begin u.cmd = 6'd19; u.pa = 8'd16; end // SET_RD
            {3'd5, 8'd75}: begin u.cmd = 6'd30; u.imm = 16'd3; end // ROUND
            {3'd5, 8'd76}: begin u.cmd = 6'd14; u.pa = 8'd6; end // SET_DST
            {3'd5, 8'd77}: begin u.cmd = 6'd16; end // SET_RA
            {3'd5, 8'd78}: begin u.cmd = 6'd28; u.imm = 16'd29; end // PACK
            {3'd5, 8'd79}: begin u.cmd = 6'd7; u.jtgt = 8'd61; end // BR
            {3'd5, 8'd80}: begin u.cmd = 6'd38; u.imm = 16'd1; end // H_CTILDE
            {3'd5, 8'd81}: begin u.cmd = 6'd12; u.pa = 8'd3; end // SET_A
            {3'd5, 8'd82}: begin u.cmd = 6'd15; u.pa = 8'd3; end // SET_L
            {3'd5, 8'd83}: begin u.cmd = 6'd45; u.pa = 8'd21; end // CP_DIFF
            {3'd5, 8'd84}: begin u.cmd = 6'd13; end // SET_BO
            {3'd5, 8'd85}: begin u.cmd = 6'd47; end // OUT_RESULT
            {3'd5, 8'd86}: begin u.cmd = 6'd0; end // END
            default: u.cmd = CMD_END;
        endcase
    end

    // 运行时 d（PACK / UNPACK 的 imm[4:0] 是 1D/1E/1F 时按参数集取）
    logic [4:0] imm_d5;
    always_comb begin
        if (u.imm[4:0] == D_RT_SEC)      imm_d5 = dsec_q;
        else if (u.imm[4:0] == D_RT_Z)   imm_d5 = dz_q;
        else if (u.imm[4:0] == D_RT_W1)  imm_d5 = dw1_q;
        else                             imm_d5 = u.imm[4:0];
    end

    // ================================================================ 定序器状态
    typedef enum logic [2:0] { SQ_IDLE = 3'd0, SQ_EXEC = 3'd1, SQ_WAIT = 3'd2, SQ_DONE = 3'd3 } sq_t;
    sq_t         seq_q;
    logic [2:0]  i_q, j_q;
    logic [9:0]  att_q;
    logic [31:0] cyc_q;
    logic        busy_q;
    logic [7:0]  err_q;
    logic        fail_q;
    logic [63:0] diff_q;
    logic [11:0] ones_q;

    logic [15:0] off_a_q, off_b_q, len_q, dst_q;
    logic [5:0]  ra_q, rb_q, rc_q, rd_q;

    wire ex = (seq_q == SQ_EXEC);

    // SET_B 的字节值
    logic [7:0] v_b;
    always_comb begin
        logic [15:0] t;
        t = 16'(att_q) * 16'(l_q) + 16'(j_q);
        unique case (u.pb[3:0])
            4'd0: v_b = u.imm[7:0];
            4'd1: v_b = 8'(u.imm[7:0] + 8'(i_q));
            4'd2: v_b = 8'(u.imm[7:0] + 8'(j_q));
            4'd3: v_b = 8'(k_q);
            4'd4: v_b = 8'(l_q);
            4'd5: v_b = t[7:0];
            4'd6: v_b = t[15:8];
            4'd7: v_b = 8'(16'(l_q) + 16'(i_q));
            default: v_b = u.imm[7:0];
        endcase
    end

    // SET_A / SET_BO / SET_DST / SET_L 的偏移
    logic [15:0] v_a, v_bo, v_dst, v_len;
    always_comb begin
        logic [15:0] imm;
        imm = u.imm;
        unique case (u.pa[3:0])
            4'd0:  v_a = imm;
            4'd1:  v_a = sk_q + imm;
            4'd2:  v_a = pk_q + imm;
            4'd3:  v_a = pk_q + 16'd64 + imm;
            4'd4:  v_a = pk_q + 16'd64 + {9'd0, ctl_q} + imm;
            4'd5:  v_a = pk_q + 16'd64 + {9'd0, ctl_q} + 16'(l_q) * zlen_q + imm;
            4'd6:  v_a = 16'd32 + 16'(i_q) * 16'd320 + imm;
            4'd7:  v_a = pk_q + 16'd64 + {9'd0, ctl_q} + 16'(j_q) * zlen_q + imm;
            4'd8:  v_a = 16'd128 + 16'(i_q) * enc_q + imm;
            4'd9:  v_a = 16'd128 + 16'(l_q) * enc_q + 16'(i_q) * enc_q + imm;
            4'd10: v_a = 16'd128 + (16'(l_q) + 16'(k_q)) * enc_q + 16'(i_q) * 16'd416 + imm;
            default: v_a = imm;
        endcase
    end
    always_comb begin
        logic [15:0] imm;
        imm = u.imm;
        unique case (u.pa[3:0])
            4'd0: v_bo = imm;
            4'd1: v_bo = pk_q + imm;
            4'd2: v_bo = 16'd5120 + imm;
            4'd3: v_bo = {9'd0, ctl_q} + 16'(l_q) * zlen_q + imm;
            default: v_bo = imm;
        endcase
    end
    always_comb begin
        logic [15:0] imm;
        imm = u.imm;
        unique case (u.pa[3:0])
            4'd0: v_dst = imm;
            4'd1: v_dst = pk_q + 16'd128 + 16'(i_q) * enc_q + imm;
            4'd2: v_dst = pk_q + 16'd128 + 16'(l_q) * enc_q + 16'(i_q) * enc_q + imm;
            4'd3: v_dst = pk_q + sk_q - 16'(k_q) * 16'd416 + 16'(i_q) * 16'd416 + imm;
            4'd4: v_dst = 16'd32 + 16'(i_q) * 16'd320 + imm;
            4'd5: v_dst = {9'd0, ctl_q} + 16'(j_q) * zlen_q + imm;
            4'd6: v_dst = 16'd5120 + 16'(i_q) * {7'd0, w1poly_q} + imm;
            4'd7: v_dst = {9'd0, ctl_q} + 16'(l_q) * zlen_q + imm;
            default: v_dst = imm;
        endcase
    end
    always_comb begin
        unique case (u.pa[3:0])
            4'd0:  v_len = u.imm;
            4'd1:  v_len = 16'd32;
            4'd2:  v_len = 16'd64;
            4'd3:  v_len = {9'd0, ctl_q};
            4'd4:  v_len = pk_q;
            4'd5:  v_len = enc_q;
            4'd6:  v_len = w1len_q;
            4'd7:  v_len = {8'd0, omega_q} + 16'(k_q);
            4'd8:  v_len = 16'd8;
            4'd9:  v_len = sk_q;
            4'd10: v_len = zlen_q;
            default: v_len = u.imm;
        endcase
    end

    // ================================================================ NTT 引擎
    logic ntt_done;
    typedef enum logic [2:0] { NT_IDLE=3'd0, NT_LD=3'd1, NT_ST=3'd2, NT_WAIT=3'd3,
                               NT_DONE=3'd4 } nt_t;
    nt_t        nt_st;
    logic [6:0] nt_c;
    logic [5:0] nt_slot_q;
    logic       nt_inv_q;
    logic       nt_done_q;

    wire nt_ld_rd  = (nt_st == NT_LD) && (nt_c < 7'd64);
    wire nt_ld_use = (nt_st == NT_LD) && (nt_c != 7'd0) && (nt_c <= 7'd64);

    always_ff @(posedge clk) begin
        if (rst) begin
            nt_st <= NT_IDLE; nt_c <= '0; nt_slot_q <= '0; nt_inv_q <= 1'b0; nt_done_q <= 1'b0;
        end else begin
            unique case (nt_st)
                NT_IDLE: begin
                    if (ex && ((u.cmd == CMD_NTT_F) || (u.cmd == CMD_NTT_I))) begin
                        nt_st     <= NT_LD;
                        nt_c      <= '0;
                        nt_slot_q <= ra_q;
                        nt_inv_q  <= (u.cmd == CMD_NTT_I);
                        nt_done_q <= 1'b0;
                    end
                end
                NT_LD: begin
                    nt_c <= nt_c + 7'd1;
                    if (nt_c == 7'd65) nt_st <= NT_ST;
                end
                NT_ST:   nt_st <= NT_WAIT;
                NT_WAIT: if (ntt_done) nt_st <= NT_DONE;
                NT_DONE: begin nt_done_q <= 1'b1; nt_st <= NT_IDLE; end
                default: nt_st <= NT_IDLE;
            endcase
        end
    end

    logic              ntt_load_valid;
    logic [5:0]        ntt_load_offset;
    logic [3:0][22:0]  ntt_load_data;
    logic              ntt_start, ntt_inverse, ntt_do_scale, ntt_center;
    logic              ntt_out_valid;
    logic [5:0]        ntt_out_offset;
    logic [3:0][22:0]  ntt_out_data;

    assign ntt_load_valid  = nt_ld_use;
    assign ntt_load_offset = 6'(nt_c - 7'd1);
    assign ntt_load_data   = pr_rd_data[0];
    assign ntt_start       = (nt_st == NT_ST);
    assign ntt_inverse     = nt_inv_q;
    assign ntt_do_scale    = nt_inv_q;
    assign ntt_center      = 1'b0;

    /* verilator lint_off PINCONNECTEMPTY */
    lattice_ntt #(.Q(8380417), .COEFF_W(23)) u_ntt (
        .clk(clk), .rst(rst),
        .load_valid(ntt_load_valid), .load_offset(ntt_load_offset), .load_data(ntt_load_data),
        .start(ntt_start), .inverse(ntt_inverse), .layers(4'd8),
        .do_scale(ntt_do_scale), .center_out(ntt_center),
        .out_valid(ntt_out_valid), .out_offset(ntt_out_offset), .out_data(ntt_out_data),
        .busy(), .done(ntt_done), .cycles());

    // ================================================================ 点乘引擎（poly_pointwise DSA）
    typedef enum logic [2:0] { ML_IDLE=3'd0, ML_LD=3'd1, ML_ST=3'd2, ML_WAIT=3'd3,
                               ML_DRAIN=3'd4, ML_DONE=3'd5 } ml_t;
    ml_t        mul_st;
    logic [6:0] mul_cnt;
    logic [5:0] mul_a_q, mul_b_q, mul_dst_q;
    logic       mul_done_q;
    logic       mul_ow_v;
    logic [5:0] mul_ow_off;
    logic [91:0] mul_ow_data;

    wire mul_ld_rd = (mul_st == ML_LD) && (mul_cnt < 7'd64);
    wire mul_ld_v  = (mul_st == ML_LD) && (mul_cnt != 7'd0) && (mul_cnt <= 7'd64);
    wire mul_start = (mul_st == ML_ST);
    logic              pw_out_valid, pw_done;
    logic [5:0]        pw_out_offset;
    logic [3:0][22:0]  pw_out_data;

    /* verilator lint_off PINCONNECTEMPTY */
    poly_pointwise #(.Q(8380417), .COEFF_W(23)) u_pw (
        .clk(clk), .rst(rst),
        .a_valid(mul_ld_v), .a_offset(6'(mul_cnt - 7'd1)), .a_data(pr_rd_data[0]),
        .b_valid(mul_ld_v), .b_offset(6'(mul_cnt - 7'd1)), .b_data(pr_rd_data[1]),
        .start(mul_start), .center_out(1'b0), .gamma_ext(1'b0), .gamma_in('0),
        .out_valid(pw_out_valid), .out_offset(pw_out_offset), .out_data(pw_out_data),
        .busy(), .done(pw_done), .cycles());

    always_ff @(posedge clk) begin
        if (rst) begin
            mul_st <= ML_IDLE; mul_cnt <= '0; mul_a_q <= '0; mul_b_q <= '0; mul_dst_q <= '0;
            mul_done_q <= 1'b0; mul_ow_v <= 1'b0; mul_ow_off <= '0; mul_ow_data <= '0;
        end else begin
            mul_ow_v <= 1'b0;
            unique case (mul_st)
                ML_IDLE: begin
                    if (ex && (u.cmd == CMD_MUL)) begin
                        mul_st     <= ML_LD;
                        mul_cnt    <= '0;
                        mul_a_q    <= ra_q;
                        mul_b_q    <= rb_q;
                        mul_dst_q  <= rc_q;
                        mul_done_q <= 1'b0;
                    end
                end
                ML_LD: begin
                    mul_cnt <= mul_cnt + 7'd1;
                    if (mul_cnt == 7'd64) mul_st <= ML_ST;
                end
                ML_ST: mul_st <= ML_WAIT;
                ML_WAIT: begin
                    if (pw_out_valid) begin
                        mul_ow_v    <= 1'b1;
                        mul_ow_off  <= pw_out_offset;
                        mul_ow_data <= pw_out_data;
                    end
                    if (pw_done) mul_st <= ML_DRAIN;
                end
                ML_DRAIN: begin
                    // done 和最后一个 out_valid 同一拍：再等一拍把最后一笔写回
                    if (pw_out_valid) begin
                        mul_ow_v    <= 1'b1;
                        mul_ow_off  <= pw_out_offset;
                        mul_ow_data <= pw_out_data;
                    end else if (!mul_ow_v) begin
                        mul_st <= ML_DONE;
                    end
                end
                ML_DONE: begin mul_done_q <= 1'b1; mul_st <= ML_IDLE; end
                default: mul_st <= ML_IDLE;
            endcase
        end
    end

    // ================================================================ 多项式算术引擎
    typedef enum logic [2:0] { AR_IDLE=3'd0, AR_RUN=3'd1, AR_DRAIN=3'd2, AR_DONE=3'd3 } ar_t;
    ar_t        ar_st;
    logic [6:0] ar_c;
    logic [5:0] ar_a_q, ar_b_q, ar_d_q;
    logic [2:0] ar_op_q;
    logic       ar_done_q;

    localparam logic [2:0] ARO_COPY=3'd0, ARO_ADD=3'd1, ARO_SUB=3'd2, ARO_ZERO=3'd3, ARO_SCALE=3'd4;

    wire ar_issue = (ar_st == AR_RUN) && (ar_c < 7'd64);
    wire ar_rd0 = ar_issue && (ar_op_q != ARO_ZERO);
    wire ar_rd1 = ar_issue && ((ar_op_q == ARO_ADD) || (ar_op_q == ARO_SUB));

    logic        ar_rd_d;
    logic [5:0]  ar_row_d;
    logic [2:0]  ar_op_d;
    logic        ar_rv;
    logic [5:0]  ar_rrow;
    logic [2:0]  ar_rop;
    logic [91:0] ar_ra, ar_rb;
    logic        ar_ow_v;
    logic [5:0]  ar_ow_row;
    logic [91:0] ar_ow_data;

    logic [91:0] ar_out;
    always_comb begin
        ar_out = 92'd0;
        unique case (ar_rop)
            ARO_ADD:   for (int i = 0; i < 4; i++) ar_out[23*i +: 23] = addq(ar_ra[23*i +: 23], ar_rb[23*i +: 23]);
            ARO_SUB:   for (int i = 0; i < 4; i++) ar_out[23*i +: 23] = subq(ar_ra[23*i +: 23], ar_rb[23*i +: 23]);
            ARO_COPY:  ar_out = ar_ra;
            ARO_SCALE: for (int i = 0; i < 4; i++) ar_out[23*i +: 23] = scale2_13(ar_ra[23*i +: 23]);
            default:   ar_out = 92'd0;
        endcase
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            ar_st <= AR_IDLE; ar_c <= '0; ar_a_q <= '0; ar_b_q <= '0; ar_d_q <= '0;
            ar_op_q <= ARO_COPY; ar_done_q <= 1'b0;
            ar_rd_d <= 1'b0; ar_row_d <= '0; ar_op_d <= '0;
            ar_rv <= 1'b0; ar_rrow <= '0; ar_rop <= '0; ar_ra <= '0; ar_rb <= '0;
            ar_ow_v <= 1'b0; ar_ow_row <= '0; ar_ow_data <= '0;
        end else begin
            ar_rd_d   <= ar_issue;
            ar_row_d  <= ar_c[5:0];
            ar_op_d   <= ar_op_q;
            ar_rv     <= ar_rd_d;
            ar_rrow   <= ar_row_d;
            ar_rop    <= ar_op_d;
            ar_ra     <= pr_rd_data[0];
            ar_rb     <= pr_rd_data[1];
            ar_ow_v   <= ar_rv;
            ar_ow_row <= ar_rrow;
            ar_ow_data <= ar_out;

            unique case (ar_st)
                AR_IDLE: begin
                    ar_c <= '0;
                    if (ex && ((u.cmd == CMD_P_ADD) || (u.cmd == CMD_P_SUB) || (u.cmd == CMD_P_COPY) ||
                               (u.cmd == CMD_P_ZERO) || (u.cmd == CMD_P_SCALE))) begin
                        ar_st     <= AR_RUN;
                        ar_a_q    <= ra_q;
                        ar_b_q    <= rb_q;
                        ar_d_q    <= rc_q;
                        ar_done_q <= 1'b0;
                        unique case (u.cmd)
                            CMD_P_ADD:   ar_op_q <= ARO_ADD;
                            CMD_P_SUB:   ar_op_q <= ARO_SUB;
                            CMD_P_COPY:  ar_op_q <= ARO_COPY;
                            CMD_P_SCALE: ar_op_q <= ARO_SCALE;
                            default:     ar_op_q <= ARO_ZERO;
                        endcase
                    end
                end
                AR_RUN: begin
                    if (ar_c == 7'd63) ar_st <= AR_DRAIN;
                    else               ar_c  <= ar_c + 7'd1;
                end
                AR_DRAIN: if (ar_ow_v && (ar_ow_row == 6'd63)) ar_st <= AR_DONE;
                AR_DONE: begin ar_done_q <= 1'b1; ar_st <= AR_IDLE; end
                default: ar_st <= AR_IDLE;
            endcase
        end
    end

    // ================================================================ 打包引擎（dsa_pack）
    typedef enum logic [2:0] { PK_IDLE=3'd0, PK_RUN=3'd1 } pk_t;
    pk_t         pk_st;
    logic [4:0]  pk_d_q;
    logic [1:0]  pk_xf_q;
    logic [5:0]  pk_slot_q;
    logic [9:0]  pk_dst_q;
    logic [6:0]  pk_row_q;
    logic [9:0]  pk_widx_q;
    logic        pk_pv_v;
    logic [3:0][19:0] pk_pv_data;
    logic        pk_rd_d;
    logic        pk_done_q;
    logic        pack_start_q;
    logic [4:0]  pk_d_port;

    wire pk_issue = (pk_st == PK_RUN) && (pk_row_q < 7'd64) && !pk_pv_v && !pk_rd_d;
    logic        pack_in_ready, pack_out_valid, pack_done_unused;
    logic [63:0] pack_out_data;

    /* verilator lint_off PINCONNECTEMPTY */
    dsa_pack #(.COEFF_W(20)) u_pack (
        .clk(clk), .rst(rst),
        .start(pack_start_q), .d(pk_d_port),
        .in_valid(pk_pv_v), .in_data(pk_pv_data), .in_ready(pack_in_ready),
        .out_valid(pack_out_valid), .out_data(pack_out_data), .out_last(),
        .out_ready(1'b1), .busy(), .done(pack_done_unused), .cycles());

    assign pk_d_port = pk_d_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            pk_st <= PK_IDLE; pk_d_q <= '0; pk_xf_q <= '0; pk_slot_q <= '0; pk_dst_q <= '0;
            pk_row_q <= '0; pk_widx_q <= '0; pk_pv_v <= 1'b0; pk_pv_data <= '0;
            pk_rd_d <= 1'b0; pk_done_q <= 1'b0; pack_start_q <= 1'b0;
        end else begin
            pack_start_q <= 1'b0;
            if (pk_issue) begin
                pk_rd_d <= 1'b1;
                pk_row_q <= pk_row_q + 7'd1;
            end else begin
                pk_rd_d <= 1'b0;
            end
            if (pk_rd_d) begin
                for (int i = 0; i < 4; i++)
                    pk_pv_data[i] <= xform_pack(pr_rd_data[0][23*i +: 23], pk_xf_q, eta_q, gamma1_q);
                pk_pv_v <= 1'b1;
            end else if (pk_pv_v && pack_in_ready) begin
                pk_pv_v <= 1'b0;
            end
            unique case (pk_st)
                PK_IDLE: begin
                    if (ex && (u.cmd == CMD_PACK)) begin
                        pk_st       <= PK_RUN;
                        pk_d_q      <= imm_d5;
                        pk_xf_q     <= u.imm[6:5];
                        pk_slot_q   <= ra_q;
                        pk_dst_q    <= dst_q[12:3];
                        pk_row_q    <= '0;
                        pk_widx_q   <= '0;
                        pk_pv_v     <= 1'b0;
                        pk_rd_d     <= 1'b0;
                        pk_done_q   <= 1'b0;
                        pack_start_q <= 1'b1;
                    end
                end
                PK_RUN: begin
                    if (pack_out_valid) pk_widx_q <= pk_widx_q + 10'd1;
                    if (pack_done_unused) begin
                        pk_done_q <= 1'b1;
                        pk_st     <= PK_IDLE;
                    end
                end
                default: pk_st <= PK_IDLE;
            endcase
        end
    end

    // ================================================================ 解包引擎（dsa_unpack）
    typedef enum logic [1:0] { UP_IDLE=2'd0, UP_RUN=2'd1 } up_t;
    up_t         unp_st;
    logic [4:0]  unp_d_q;
    logic [1:0]  unp_xf_q;
    logic        unp_sha_q;
    logic [5:0]  unp_slot_q;
    logic [7:0]  unp_wc_q, unp_nw_q;
    logic [1:0]  unp_ph_q;
    logic [63:0] unp_word_q;
    logic [6:0]  unp_rows_q;
    logic        unp_ow_v;
    logic [5:0]  unp_ow_off;
    logic [91:0] unp_ow_data;
    logic        unp_done_q;
    logic        unp_start_q;
    logic        fail_set_unp;

    logic              dec_in_ready;
    logic              dec_out_valid;
    logic [3:0][19:0]  dec_out_data;
    logic [5:0]        dec_out_offset;
    logic              dec_done_unused;

    /* verilator lint_off PINCONNECTEMPTY */
    dsa_unpack #(.COEFF_W(20)) u_unpack (
        .clk(clk), .rst(rst),
        .start(unp_start_q), .d(unp_d_q),
        .in_valid((unp_st == UP_RUN) && (unp_sha_q ? (hq_v_q && h_to_unp_q)
                                                    : (unp_ph_q == 2'd2))),
        .in_data(unp_sha_q ? hq_data_q : unp_word_q), .in_ready(dec_in_ready),
        .out_valid(dec_out_valid), .out_data(dec_out_data), .out_offset(dec_out_offset),
        .busy(), .done(dec_done_unused), .cycles());

    logic [3:0] unp_bad;
    always_comb begin
        for (int i = 0; i < 4; i++) begin
            unp_bad[i] = (unp_xf_q == XF_SECRET) &&
                         (24'(dec_out_data[i]) > {20'd0, eta_q, 1'b0});
        end
    end
    assign fail_set_unp = (unp_st == UP_RUN) && dec_out_valid && (|unp_bad);

    always_ff @(posedge clk) begin
        if (rst) begin
            unp_st <= UP_IDLE; unp_d_q <= '0; unp_xf_q <= '0; unp_sha_q <= 1'b0; unp_slot_q <= '0;
            unp_wc_q <= '0; unp_nw_q <= '0; unp_ph_q <= '0; unp_word_q <= '0; unp_rows_q <= '0;
            unp_ow_v <= 1'b0; unp_ow_off <= '0; unp_ow_data <= '0; unp_done_q <= 1'b0; unp_start_q <= 1'b0;
        end else begin
            unp_start_q <= 1'b0;
            unp_ow_v    <= 1'b0;
            if (unp_st == UP_RUN) begin
                if (!unp_sha_q) begin
                    unique case (unp_ph_q)
                        2'd0: if (unp_wc_q < unp_nw_q) unp_ph_q <= 2'd1;
                        2'd1: begin unp_word_q <= in_rd_data; unp_ph_q <= 2'd2; end
                        default: if (dec_in_ready) begin
                            unp_wc_q <= unp_wc_q + 8'd1;
                            unp_ph_q <= 2'd0;
                        end
                    endcase
                end
                if (dec_out_valid) begin
                    for (int i = 0; i < 4; i++)
                        unp_ow_data[23*i +: 23] <= xform_unpack(dec_out_data[i], unp_xf_q, eta_q, gamma1_q);
                    unp_ow_off <= dec_out_offset;
                    unp_ow_v   <= 1'b1;
                    unp_rows_q <= unp_rows_q + 7'd1;
                end else if (unp_rows_q == 7'd64) begin
                    unp_done_q <= 1'b1;
                    unp_st     <= UP_IDLE;
                end
            end
            if (ex && ((u.cmd == CMD_UNPACK) || (u.cmd == CMD_H_EMASK))) begin
                unp_st     <= UP_RUN;
                unp_d_q    <= (u.cmd == CMD_H_EMASK) ? dz_q : imm_d5;
                unp_xf_q   <= (u.cmd == CMD_H_EMASK) ? XF_Z : u.imm[6:5];
                unp_sha_q  <= (u.cmd == CMD_H_EMASK);
                unp_slot_q <= ra_q;
                unp_nw_q   <= (u.cmd == CMD_H_EMASK) ? 8'(4 * dz_q) : 8'(4 * imm_d5);
                unp_wc_q   <= '0;
                unp_ph_q   <= 2'd0;
                unp_rows_q <= '0;
                unp_done_q <= 1'b0;
                unp_start_q <= 1'b1;
            end
        end
    end

    // ================================================================ 舍入 / hint 引擎（4 路 dsa_round）
    typedef enum logic [2:0] { RN_IDLE=3'd0, RN_RD=3'd1, RN_ST=3'd2, RN_CAP=3'd3,
                               RN_W2=3'd4, RN_DONE=3'd5 } rn_t;
    rn_t         rnd_st;
    logic [1:0]  rnd_mode_q;
    logic [5:0]  rnd_a_q, rnd_b_q, rnd_c_q, rnd_d_q;
    logic [5:0]  rnd_row_q;
    logic [91:0] rnd_r0_q;
    logic        rnd_done_q;

    wire rnd_start = (rnd_st == RN_ST);
    logic [3:0][9:0]  rnd_r1;
    logic [3:0][22:0] rnd_r0;
    logic [3:0]       rnd_hint;

    genvar rg;
    generate
        for (rg = 0; rg < 4; rg = rg + 1) begin : g_rnd
            dsa_round u_rnd (
                .clk(clk), .rst(rst), .start(rnd_start), .mode(rnd_mode_q), .g88(g88_q),
                .a(pr_rd_data[0][23*rg +: 23]), .b(pr_rd_data[1][23*rg +: 23]), .c(23'd0),
                .out_r1(rnd_r1[rg]), .out_r0(rnd_r0[rg]), .out_hint(rnd_hint[rg]),
                .busy(), .done(), .cycles());
        end
    endgenerate

    logic [91:0] rnd_r1_word;
    always_comb begin
        rnd_r1_word = 92'd0;
        for (int i = 0; i < 4; i++)
            rnd_r1_word[23*i +: 23] = (rnd_mode_q == 2'd2) ? {22'd0, rnd_hint[i]}
                                                           : {13'd0, rnd_r1[i]};
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            rnd_st <= RN_IDLE; rnd_mode_q <= '0; rnd_a_q <= '0; rnd_b_q <= '0; rnd_c_q <= '0;
            rnd_d_q <= '0; rnd_row_q <= '0; rnd_r0_q <= '0; rnd_done_q <= 1'b0; ones_q <= '0;
        end else begin
            if (ex && (u.cmd == CMD_CLR_ONES)) ones_q <= '0;
            else if ((rnd_st == RN_CAP) && (rnd_mode_q == 2'd2))
                ones_q <= ones_q + 12'(rnd_hint[0]) + 12'(rnd_hint[1]) + 12'(rnd_hint[2]) + 12'(rnd_hint[3]);
            unique case (rnd_st)
                RN_IDLE: begin
                    if (ex && (u.cmd == CMD_ROUND)) begin
                        rnd_st     <= RN_RD;
                        rnd_mode_q <= u.imm[1:0];
                        rnd_a_q    <= ra_q;
                        rnd_b_q    <= rb_q;
                        rnd_c_q    <= rc_q;
                        rnd_d_q    <= rd_q;
                        rnd_row_q  <= '0;
                        rnd_done_q <= 1'b0;
                    end
                end
                RN_RD: rnd_st <= RN_ST;
                RN_ST: rnd_st <= RN_CAP;
                RN_CAP: begin
                    rnd_r0_q <= {rnd_r0[3], rnd_r0[2], rnd_r0[1], rnd_r0[0]};
                    rnd_st   <= RN_W2;
                end
                RN_W2: begin
                    if (rnd_row_q == 6'd63) rnd_st <= RN_DONE;
                    else begin rnd_row_q <= rnd_row_q + 6'd1; rnd_st <= RN_RD; end
                end
                RN_DONE: begin rnd_done_q <= 1'b1; rnd_st <= RN_IDLE; end
                default: rnd_st <= RN_IDLE;
            endcase
        end
    end

    // ================================================================ 范数引擎（dsa_norm）
    typedef enum logic [2:0] { NM_IDLE=3'd0, NM_RUN=3'd1, NM_WAIT=3'd2 } nm_t;
    nm_t         nrm_st;
    logic [5:0]  nrm_slot_q;
    logic [1:0]  nrm_th_q;
    logic [6:0]  nrm_rd_row_q;
    logic [6:0]  nrm_feed_q;
    logic        nrm_rd_d;
    logic        nrm_start_q;
    logic        nrm_done_q;

    logic        norm_in_ready, norm_done_unused;
    logic [22:0] norm_max_abs;

    /* verilator lint_off PINCONNECTEMPTY */
    dsa_norm #(.COEFF_W(23)) u_norm (
        .clk(clk), .rst(rst), .start(nrm_start_q),
        .in_valid(nrm_rd_d), .in_data(pr_rd_data[0]), .in_ready(norm_in_ready),
        .max_abs(norm_max_abs), .busy(), .done(norm_done_unused), .cycles());

    logic [22:0] nrm_th_val;
    always_comb begin
        unique case (nrm_th_q)
            2'd0: nrm_th_val = th_z_q;
            2'd1: nrm_th_val = th_r0_q;
            default: nrm_th_val = th_ct0_q;
        endcase
    end
    wire fail_set_norm = (nrm_st == NM_WAIT) && norm_done_unused && (norm_max_abs >= nrm_th_val);

    always_ff @(posedge clk) begin
        if (rst) begin
            nrm_st <= NM_IDLE; nrm_slot_q <= '0; nrm_th_q <= '0; nrm_rd_row_q <= '0;
            nrm_feed_q <= '0; nrm_rd_d <= 1'b0; nrm_start_q <= 1'b0; nrm_done_q <= 1'b0;
        end else begin
            nrm_start_q <= 1'b0;
            nrm_rd_d    <= 1'b0;
            unique case (nrm_st)
                NM_IDLE: begin
                    if (ex && (u.cmd == CMD_NORM)) begin
                        nrm_st       <= NM_RUN;
                        nrm_slot_q   <= ra_q;
                        nrm_th_q     <= u.imm[1:0];
                        nrm_rd_row_q <= '0;
                        nrm_feed_q   <= '0;
                        nrm_start_q  <= 1'b1;
                        nrm_done_q   <= 1'b0;
                    end
                end
                NM_RUN: begin
                    if (nrm_rd_row_q < 7'd64) begin
                        nrm_rd_d     <= 1'b1;
                        nrm_rd_row_q <= nrm_rd_row_q + 7'd1;
                    end
                    if (nrm_rd_d && norm_in_ready) begin
                        nrm_feed_q <= nrm_feed_q + 7'd1;
                        if (nrm_feed_q == 7'd63) nrm_st <= NM_WAIT;
                    end
                end
                NM_WAIT: begin
                    if (norm_done_unused) begin
                        nrm_done_q <= 1'b1;
                        nrm_st     <= NM_IDLE;
                    end
                end
                default: nrm_st <= NM_IDLE;
            endcase
        end
    end

    // ================================================================ 哈希 / 采样 / 流接口
    logic        spg_start, spg_abort;
    logic [4:0]  spg_rate;
    logic [7:0]  spg_suffix;
    logic [15:0] spg_sqwords;
    logic [2:0]  spg_sqbytes;
    logic        spg_in_valid;
    logic [63:0] spg_in_data;
    logic        spg_in_last;
    logic [3:0]  spg_in_bytes;
    logic        spg_in_ready;
    logic        spg_out_valid;
    logic [63:0] spg_out_data;
    logic        spg_out_last;
    logic        spg_out_ready;

    /* verilator lint_off PINCONNECTEMPTY */
    sha3_shake #(.RATE_LANES(17), .SUFFIX(8'h06)) u_spg (
        .clk(clk), .rst(rst | spg_abort),
        .start(spg_start), .mode(1'b1), .cfg_rate(spg_rate), .cfg_suffix(spg_suffix),
        .sq_words(spg_sqwords), .sq_bytes(spg_sqbytes),
        .in_valid(spg_in_valid), .in_data(spg_in_data), .in_last(spg_in_last),
        .in_bytes(spg_in_bytes), .in_ready(spg_in_ready),
        .out_valid(spg_out_valid), .out_data(spg_out_data), .out_last(spg_out_last),
        .out_ready(spg_out_ready), .busy());

    // 采样单元（rejection_sample DSA）
    typedef enum logic [2:0] { H_IDLE=3'd0, H_ST=3'd1, H_AB=3'd2, H_SQ=3'd3 } h_t;
    h_t          h_st;
    logic        rej_start_q;
    logic [3:0]  rej_mode_q;
    logic        rej_in_ready, rej_out_valid, rej_done;
    logic [22:0] rej_out_data;
    logic [7:0]  rej_out_index;

    /* verilator lint_off PINCONNECTEMPTY */
    rejection_sample #(.Q(8380417), .COEFF_W(23)) u_rej (
        .clk(clk), .rst(rst),
        .in_valid(hq_v_q && h_to_rej_q && (h_st == H_SQ)), .in_data(hq_data_q), .in_ready(rej_in_ready),
        .start(rej_start_q), .mode(rej_mode_q),
        .out_valid(rej_out_valid), .out_data(rej_out_data), .out_index(rej_out_index),
        .busy(), .done(rej_done), .cycles());

    // 采样结果拼字写 pram
    typedef enum logic { SM_IDLE=1'b0, SM_RUN=1'b1 } sm_t;
    sm_t         sm_st;
    logic [5:0]  sm_slot_q;
    logic [22:0] sm_w0, sm_w1, sm_w2;
    logic        sm_ow_v;
    logic [5:0]  sm_ow_slot;
    logic [5:0]  sm_ow_row;
    logic [91:0] sm_ow_data;
    logic        sm_done_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            sm_st <= SM_IDLE; sm_slot_q <= '0; sm_w0 <= '0; sm_w1 <= '0; sm_w2 <= '0;
            sm_ow_v <= 1'b0; sm_ow_slot <= '0; sm_ow_row <= '0; sm_ow_data <= '0;
            sm_done_q <= 1'b0; rej_start_q <= 1'b0; rej_mode_q <= 4'd0;
        end else begin
            sm_ow_v    <= 1'b0;
            rej_start_q <= 1'b0;
            if (ex && (u.cmd == CMD_SAMPLE)) begin
                sm_st      <= SM_RUN;
                sm_slot_q  <= ra_q;
                sm_done_q  <= 1'b0;
                rej_start_q <= 1'b1;
                rej_mode_q <= u.imm[0] ? ((eta_q == 3'd4) ? 4'd2 : 4'd1) : 4'd0;
            end else if (sm_st == SM_RUN) begin
                if (rej_out_valid) begin
                    unique case (rej_out_index[1:0])
                        2'd0: sm_w0 <= rej_out_data;
                        2'd1: sm_w1 <= rej_out_data;
                        2'd2: sm_w2 <= rej_out_data;
                        default: begin
                            sm_ow_v    <= 1'b1;
                            sm_ow_slot <= sm_slot_q;
                            sm_ow_row  <= rej_out_index[7:2];
                            sm_ow_data <= {rej_out_data, sm_w2, sm_w1, sm_w0};
                        end
                    endcase
                end
                if (rej_done) begin
                    sm_st     <= SM_IDLE;
                    sm_done_q <= 1'b1;
                end
            end
        end
    end

    // ================================================================ 哈希引擎
    logic        h_done_q;
    logic [4:0]  h_rate_q;
    logic [7:0]  h_sfx_q;
    logic [15:0] h_sqw_q;
    logic [2:0]  h_sqb_q;
    logic [1:0]  hs_src_q [0:3];
    logic [15:0] hs_off_q [0:3];
    logic [15:0] hs_len_q [0:3];
    logic [1:0]  h_nseg_q;
    logic [1:0]  h_seg_q;
    logic [15:0] h_off_q, h_rem_q;
    localparam logic [1:0] HPH_RD = 2'd0, HPH_CAP = 2'd1, HPH_VAL = 2'd2;
    logic [1:0]  h_ph_q;
    logic [63:0] h_buf_q;
    logic [9:0]  h_dst_q;
    logic [9:0]  h_widx_q;

    // 命令描述（组合）
    logic [1:0]  hc_src [0:3];
    logic [15:0] hc_off [0:3];
    logic [15:0] hc_len [0:3];
    logic [4:0]  hc_rate;
    logic [7:0]  hc_sfx;
    logic [15:0] hc_sqw;
    logic [2:0]  hc_sqb;
    logic [9:0]  hc_dst;
    logic        hc_to_scr, hc_to_out, hc_to_rej, hc_to_sib, hc_to_unp;
    logic        hc_is_cmd;

    always_comb begin
        for (int i = 0; i < 4; i++) begin
            hc_src[i] = 2'd0; hc_off[i] = 16'd0; hc_len[i] = 16'd0;
        end
        hc_rate = 5'd17; hc_sfx = 8'h1F; hc_sqw = 16'd0; hc_sqb = 3'd7; hc_dst = 10'd0;
        hc_to_scr = 1'b0; hc_to_out = 1'b0; hc_to_rej = 1'b0; hc_to_sib = 1'b0; hc_to_unp = 1'b0;
        hc_is_cmd = 1'b0;
        unique case (u.cmd)
            CMD_H_G: begin
                hc_is_cmd = 1'b1; hc_rate = 5'd17; hc_sfx = 8'h1F; hc_sqw = 16'd16;
                hc_to_scr = 1'b1; hc_dst = 10'd0;
                hc_src[0] = 2'd0; hc_off[0] = 16'd0;   hc_len[0] = 16'd32;
                hc_src[1] = 2'd1; hc_off[1] = 16'd216; hc_len[1] = 16'd2;
            end
            CMD_H_TR: begin
                hc_is_cmd = 1'b1; hc_rate = 5'd17; hc_sfx = 8'h1F; hc_sqw = 16'd8;
                hc_to_out = 1'b1; hc_dst = 10'((pk_q + 16'd64) >> 3);
                hc_src[0] = 2'd2; hc_off[0] = 16'd0; hc_len[0] = pk_q;
            end
            CMD_H_RHO2: begin
                hc_is_cmd = 1'b1; hc_rate = 5'd17; hc_sfx = 8'h1F; hc_sqw = 16'd8;
                hc_to_scr = 1'b1; hc_dst = 10'd4;
                hc_src[0] = 2'd0; hc_off[0] = 16'd32; hc_len[0] = 16'd32;
                hc_src[1] = 2'd0; hc_off[1] = sk_q + 16'd64; hc_len[1] = 16'd32;
                hc_src[2] = 2'd0; hc_off[2] = sk_q; hc_len[2] = 16'd64;
            end
            CMD_H_CTILDE: begin
                hc_is_cmd = 1'b1; hc_rate = 5'd17; hc_sfx = 8'h1F;
                hc_sqw = 16'(ctl_q >> 3);
                hc_to_scr = 1'b1; hc_dst = 10'd21;
                hc_src[0] = 2'd0; hc_off[0] = u.imm[0] ? pk_q : sk_q; hc_len[0] = 16'd64;
                hc_src[1] = 2'd2; hc_off[1] = 16'd5120; hc_len[1] = w1len_q;
            end
            CMD_H_SIB: begin
                hc_is_cmd = 1'b1; hc_rate = 5'd17; hc_sfx = 8'h1F; hc_sqw = 16'd1024;
                hc_to_sib = 1'b1;
                hc_src[0] = u.imm[0] ? 2'd0 : 2'd1;
                hc_off[0] = u.imm[0] ? (pk_q + 16'd64) : 16'd168;
                hc_len[0] = {9'd0, ctl_q};
            end
            CMD_H_EMASK: begin
                hc_is_cmd = 1'b1; hc_rate = 5'd17; hc_sfx = 8'h1F; hc_sqw = 16'(4 * dz_q);
                hc_to_unp = 1'b1;
                hc_src[0] = 2'd1; hc_off[0] = 16'd32; hc_len[0] = 16'd66;
            end
            CMD_SAMPLE: begin
                hc_is_cmd = 1'b1; hc_rate = u.imm[0] ? 5'd17 : 5'd21; hc_sfx = 8'h1F; hc_sqw = 16'd1024;
                hc_to_rej = 1'b1;
                hc_src[0] = 2'd1;
                hc_off[0] = u.imm[0] ? 16'd32 : 16'd96;
                hc_len[0] = u.imm[0] ? 16'd66 : 16'd34;
            end
            default: ;
        endcase
    end

    wire [1:0] h_cur_src = hs_src_q[h_seg_q];
    wire [15:0] h_cur_off = hs_off_q[h_seg_q];
    wire [15:0] h_cur_len = hs_len_q[h_seg_q];

    // hq 消费握手
    wire h_take_scr = (h_st == H_SQ) && hq_v_q && h_to_scr_q;
    wire h_take_out = (h_st == H_SQ) && hq_v_q && h_to_out_q;
    wire h_take_rej = (h_st == H_SQ) && hq_v_q && h_to_rej_q && rej_in_ready;
    wire h_take_sib = (h_st == H_SQ) && hq_v_q && h_to_sib_q && sib_in_ready;
    wire h_take_unp = (h_st == H_SQ) && hq_v_q && h_to_unp_q && dec_in_ready;
    wire hq_take    = h_take_scr || h_take_out || h_take_rej || h_take_sib || h_take_unp;
    wire hq_can_load = !hq_v_q || hq_take;

    assign spg_start     = (h_st == H_ST);
    assign spg_rate      = h_rate_q;
    assign spg_suffix    = h_sfx_q;
    assign spg_sqwords   = h_sqw_q;
    assign spg_sqbytes   = h_sqb_q;
    assign spg_out_ready = (h_st == H_SQ) && hq_can_load;
    assign spg_in_valid  = (h_st == H_AB) && (h_ph_q == HPH_VAL);
    assign spg_in_data   = h_buf_q;
    assign spg_in_bytes  = (h_rem_q >= 16'd8) ? 4'd8 : h_rem_q[3:0];
    assign spg_in_last   = ({1'b0, h_seg_q} == (h_nseg_q - 2'd1)) && (h_rem_q <= 16'd8);

    always_ff @(posedge clk) begin
        if (rst) begin
            h_st <= H_IDLE; h_done_q <= 1'b0; h_rate_q <= 5'd17; h_sfx_q <= 8'h1F;
            h_sqw_q <= 16'd0; h_sqb_q <= 3'd7; h_nseg_q <= 2'd1; h_seg_q <= 2'd0;
            h_off_q <= '0; h_rem_q <= '0; h_ph_q <= HPH_RD; h_buf_q <= '0;
            h_dst_q <= '0; h_widx_q <= '0;
            h_to_scr_q <= 1'b0; h_to_out_q <= 1'b0; h_to_rej_q <= 1'b0; h_to_sib_q <= 1'b0; h_to_unp_q <= 1'b0;
            for (int i = 0; i < 4; i++) begin
                hs_src_q[i] <= 2'd0; hs_off_q[i] <= 16'd0; hs_len_q[i] <= 16'd0;
            end
            spg_abort <= 1'b0;
        end else begin
            spg_abort <= 1'b0;
            unique case (h_st)
                H_IDLE: begin
                    if (ex && hc_is_cmd) begin
                        h_st      <= H_ST;
                        h_done_q  <= 1'b0;
                        h_rate_q  <= hc_rate;
                        h_sfx_q   <= hc_sfx;
                        h_sqw_q   <= hc_sqw;
                        h_sqb_q   <= hc_sqb;
                        h_dst_q   <= hc_dst;
                        h_widx_q  <= '0;
                        h_to_scr_q <= hc_to_scr;
                        h_to_out_q <= hc_to_out;
                        h_to_rej_q <= hc_to_rej;
                        h_to_sib_q <= hc_to_sib;
                        h_to_unp_q <= hc_to_unp;
                        for (int i = 0; i < 4; i++) begin
                            hs_src_q[i] <= hc_src[i];
                            hs_off_q[i] <= hc_off[i];
                            hs_len_q[i] <= hc_len[i];
                        end
                        h_nseg_q  <= (hc_len[2] != 16'd0) ? 2'd3 :
                                     (hc_len[1] != 16'd0) ? 2'd2 : 2'd1;
                        h_seg_q   <= 2'd0;
                        h_off_q   <= hc_off[0];
                        h_rem_q   <= hc_len[0];
                        h_ph_q    <= HPH_RD;
                    end
                end
                H_ST: h_st <= H_AB;
                H_AB: begin
                    unique case (h_ph_q)
                        HPH_RD: begin
                            if (h_cur_src == 2'd1) begin
                                h_buf_q <= scratch[h_off_q[7:3]];
                                h_ph_q  <= HPH_VAL;
                            end else begin
                                h_ph_q  <= HPH_CAP;
                            end
                        end
                        HPH_CAP: begin
                            h_buf_q <= (h_cur_src == 2'd2) ? out_rd_i_data : in_rd_data;
                            h_ph_q  <= HPH_VAL;
                        end
                        default: begin
                            if (spg_in_ready) begin
                                h_ph_q <= HPH_RD;
                                if (h_rem_q <= 16'd8) begin
                                    if ({1'b0, h_seg_q} + 3'd1 < {1'b0, h_nseg_q}) begin
                                        h_seg_q <= h_seg_q + 2'd1;
                                        h_off_q <= hs_off_q[h_seg_q + 2'd1];
                                        h_rem_q <= hs_len_q[h_seg_q + 2'd1];
                                    end else begin
                                        h_st <= H_SQ;
                                    end
                                end else begin
                                    h_off_q <= h_off_q + 16'd8;
                                    h_rem_q <= h_rem_q - 16'd8;
                                end
                            end
                        end
                    endcase
                end
                H_SQ: begin
                    if (h_take_scr) begin
                        h_widx_q <= h_widx_q + 10'd1;
                        if (hq_last_q) begin h_done_q <= 1'b1; h_st <= H_IDLE; end
                    end else if (h_take_out) begin
                        h_widx_q <= h_widx_q + 10'd1;
                        if (hq_last_q) begin h_done_q <= 1'b1; h_st <= H_IDLE; end
                    end else if (h_take_unp) begin
                        if (hq_last_q) begin h_done_q <= 1'b1; h_st <= H_IDLE; end
                    end else if (h_to_rej_q) begin
                        if (rej_done) begin
                            spg_abort <= 1'b1; h_done_q <= 1'b1; h_st <= H_IDLE;
                        end
                    end else if (h_to_sib_q) begin
                        if (sb_done_q) begin
                            spg_abort <= 1'b1; h_done_q <= 1'b1; h_st <= H_IDLE;
                        end
                    end
                end
                default: h_st <= H_IDLE;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            hq_v_q <= 1'b0; hq_last_q <= 1'b0; hq_data_q <= '0;
        end else begin
            if ((h_st == H_SQ) && spg_out_valid && spg_out_ready) begin
                hq_v_q    <= 1'b1;
                hq_data_q <= spg_out_data;
                hq_last_q <= spg_out_last;
            end else if (hq_take || (h_st != H_SQ)) begin
                hq_v_q    <= 1'b0;
            end
        end
    end

    // ================================================================ 拷贝 / 差分 / 结果引擎
    typedef enum logic [2:0] { CP_IDLE=3'd0, CP_RD=3'd1, CP_WR=3'd2, CP_RES=3'd3, CP_DONE=3'd4 } cp_t;
    cp_t         cp_st;
    logic [2:0]  cp_kind_q;
    logic [7:0]  cp_c_q, cp_n_q;
    logic [4:0]  cp_src_q, cp_dst_q;   // 暂存区字偏移
    logic [9:0]  cp_rin_q, cp_rout_q;
    logic        cp_done_q;

    localparam logic [2:0] CPK_IS=3'd0, CPK_SO=3'd1, CPK_SS=3'd2, CPK_IO=3'd3,
                           CPK_DIFF=3'd4, CPK_ZERO=3'd5, CPK_RES=3'd6;

    always_ff @(posedge clk) begin
        if (rst) begin
            cp_st <= CP_IDLE; cp_kind_q <= 3'd0; cp_c_q <= '0; cp_n_q <= '0;
            cp_src_q <= '0; cp_dst_q <= '0; cp_rin_q <= '0; cp_rout_q <= '0; cp_done_q <= 1'b0;
            diff_q <= '0;
        end else begin
            if ((seq_q == SQ_IDLE) && start) diff_q <= '0;
            else if (ex && (u.cmd == CMD_CLR_DIFF)) diff_q <= '0;
            else if ((cp_st == CP_WR) && (cp_kind_q == CPK_DIFF))
                diff_q <= diff_q | (scratch[cp_src_q + cp_c_q[4:0]] ^ in_rd_data);
            unique case (cp_st)
                CP_IDLE: begin
                    if (ex && ((u.cmd == CMD_CP_IS) || (u.cmd == CMD_CP_SO) || (u.cmd == CMD_CP_SS) ||
                               (u.cmd == CMD_CP_IO) || (u.cmd == CMD_CP_DIFF) ||
                               (u.cmd == CMD_ZERO_OUT) || (u.cmd == CMD_OUT_RESULT))) begin
                        cp_c_q    <= '0;
                        cp_src_q  <= u.pa[4:0];
                        cp_dst_q  <= u.pb[4:0];
                        cp_rin_q  <= 10'(off_a_q[12:3]);
                        cp_rout_q <= 10'(off_b_q[12:3]);
                        cp_done_q <= 1'b0;
                        unique case (u.cmd)
                            CMD_CP_IS:    cp_kind_q <= CPK_IS;
                            CMD_CP_SO:    cp_kind_q <= CPK_SO;
                            CMD_CP_SS:    cp_kind_q <= CPK_SS;
                            CMD_CP_IO:    cp_kind_q <= CPK_IO;
                            CMD_CP_DIFF:  cp_kind_q <= CPK_DIFF;
                            CMD_ZERO_OUT: cp_kind_q <= CPK_ZERO;
                            default:      cp_kind_q <= CPK_RES;
                        endcase
                        if (u.cmd == CMD_OUT_RESULT) begin
                            cp_st <= CP_RES;
                        end else if (u.cmd == CMD_CP_SS) begin
                            cp_n_q <= u.imm[7:0];
                            cp_st  <= (u.imm[7:0] == 8'd0) ? CP_DONE : CP_RD;
                        end else begin
                            cp_n_q <= (u.cmd == CMD_ZERO_OUT)
                                      ? 8'((len_q + 16'd7) >> 3) : 8'(len_q[10:3]);
                            cp_st  <= (len_q == 16'd0) ? CP_DONE : CP_RD;
                        end
                    end
                end
                CP_RD: cp_st <= CP_WR;
                CP_WR: begin
                    cp_c_q   <= cp_c_q + 8'd1;
                    cp_rin_q <= cp_rin_q + 10'd1;
                    if (cp_c_q + 8'd1 == cp_n_q) cp_st <= CP_DONE;
                    else                         cp_st <= CP_RD;
                end
                CP_RES: cp_st <= CP_DONE;
                CP_DONE: begin cp_done_q <= 1'b1; cp_st <= CP_IDLE; end
                default: cp_st <= CP_IDLE;
            endcase
        end
    end

    // ================================================================ SampleInBall 引擎
    typedef enum logic [3:0] { SB_IDLE=4'd0, SB_NEED=4'd1, SB_TRY=4'd2, SB_R1=4'd3, SB_R1CAP=4'd4,
                               SB_R2=4'd5, SB_R2CAP=4'd6, SB_WR1=4'd7, SB_WR2=4'd8,
                               SB_NEXT=4'd9 } sb_t;
    sb_t         sb_st;
    logic [63:0] sb_signs_q, sb_word_q;
    logic [3:0]  sb_bi_q;
    logic [7:0]  sb_end_q, sb_idx_q;
    logic [91:0] sb_row1_q, sb_row2_q;
    logic        sb_first_q;

    assign sib_in_ready = (sb_st == SB_NEED);
    wire [7:0] sb_byte = 8'((sb_word_q >> (8 * sb_bi_q)) & 64'hFF);

    always_ff @(posedge clk) begin
        if (rst) begin
            sb_st <= SB_IDLE; sb_signs_q <= '0; sb_word_q <= '0; sb_bi_q <= 4'd8;
            sb_end_q <= '0; sb_idx_q <= '0; sb_row1_q <= '0; sb_row2_q <= '0;
            sb_first_q <= 1'b0; sb_done_q <= 1'b0;
        end else begin
            unique case (sb_st)
                SB_IDLE: begin
                    if (ex && (u.cmd == CMD_H_SIB)) begin
                        sb_st      <= SB_NEED;
                        sb_done_q  <= 1'b0;
                        sb_bi_q    <= 4'd8;
                        sb_first_q <= 1'b1;
                        sb_end_q   <= 8'd0 - 8'(tau_q);
                    end
                end
                SB_NEED: begin
                    if (hq_v_q && h_to_sib_q) begin
                        if (sb_first_q) begin
                            sb_signs_q <= hq_data_q;
                            sb_first_q <= 1'b0;
                            sb_st      <= SB_NEED;
                        end else begin
                            sb_word_q <= hq_data_q;
                            sb_bi_q   <= 4'd0;
                            sb_st     <= SB_TRY;
                        end
                    end
                end
                SB_TRY: begin
                    if (sb_bi_q == 4'd8) begin
                        sb_st <= SB_NEED;
                    end else begin
                        sb_bi_q <= sb_bi_q + 4'd1;
                        if (sb_byte <= sb_end_q) begin
                            sb_idx_q <= sb_byte;
                            sb_st    <= SB_R1;
                        end
                    end
                end
                SB_R1:    sb_st <= SB_R1CAP;
                SB_R1CAP: begin sb_row1_q <= pr_rd_data[0]; sb_st <= SB_R2; end
                SB_R2: begin
                    if (sb_end_q[7:2] == sb_idx_q[7:2]) sb_st <= SB_NEXT;
                    else                                sb_st <= SB_R2CAP;
                end
                SB_R2CAP: begin sb_row2_q <= pr_rd_data[0]; sb_st <= SB_WR1; end
                SB_WR1:   sb_st <= SB_WR2;
                SB_WR2:   sb_st <= SB_NEXT;
                SB_NEXT: begin
                    sb_signs_q <= {1'b0, sb_signs_q[63:1]};
                    if (sb_end_q == 8'd255) begin
                        sb_done_q <= 1'b1;
                        sb_st     <= SB_IDLE;
                    end else begin
                        sb_end_q <= sb_end_q + 8'd1;
                        sb_st    <= SB_TRY;
                    end
                end
                default: sb_st <= SB_IDLE;
            endcase
        end
    end

    // SIB 的 pram 写口（读、改、写同一份存储）
    logic        sb_we;
    logic [11:0] sb_waddr;
    logic [91:0] sb_wdata;
    always_comb begin
        logic [22:0] signval;
        signval = sb_signs_q[0] ? 23'(Q - 23'd1) : 23'd1;
        sb_we = 1'b0; sb_waddr = 12'd0; sb_wdata = 92'd0;
        if ((sb_st == SB_R2) && (sb_end_q[7:2] == sb_idx_q[7:2])) begin
            sb_we    = 1'b1;
            sb_waddr = {SL_C, sb_end_q[7:2]};
            sb_wdata = sb_row1_q;
            sb_wdata[23*sb_end_q[1:0] +: 23] = sb_row1_q[23*sb_idx_q[1:0] +: 23];
            sb_wdata[23*sb_idx_q[1:0] +: 23] = signval;
        end else if (sb_st == SB_WR1) begin
            sb_we    = 1'b1;
            sb_waddr = {SL_C, sb_end_q[7:2]};
            sb_wdata = sb_row2_q;
            sb_wdata[23*sb_end_q[1:0] +: 23] = sb_row1_q[23*sb_idx_q[1:0] +: 23];
        end else if (sb_st == SB_WR2) begin
            sb_we    = 1'b1;
            sb_waddr = {SL_C, sb_idx_q[7:2]};
            sb_wdata = sb_row1_q;
            sb_wdata[23*sb_idx_q[1:0] +: 23] = signval;
        end
    end

    // ================================================================ hint 打包引擎
    typedef enum logic [2:0] { HP_IDLE=3'd0, HP_ZERO=3'd1, HP_ROW=3'd2, HP_CAP=3'd3,
                               HP_WR=3'd4, HP_LIM=3'd5, HP_DONE=3'd6 } hp_t;
    hp_t         hp_st;
    logic [12:0] hp_off_q;
    logic [7:0]  hp_len_q, hp_n_q;
    logic [3:0]  hp_nw_q, hp_zc_q;
    logic [3:0]  hp_i_q;
    logic [5:0]  hp_r_q;
    logic [1:0]  hp_q_q;
    logic [91:0] hp_word_q;
    logic        hp_done_q;
    wire  [22:0] hp_coeff = hp_word_q[23*hp_q_q +: 23];

    always_ff @(posedge clk) begin
        if (rst) begin
            hp_st <= HP_IDLE; hp_off_q <= '0; hp_len_q <= '0; hp_n_q <= '0; hp_nw_q <= '0;
            hp_zc_q <= '0; hp_i_q <= '0; hp_r_q <= '0; hp_q_q <= '0; hp_word_q <= '0; hp_done_q <= 1'b0;
        end else begin
            unique case (hp_st)
                HP_IDLE: begin
                    if (ex && (u.cmd == CMD_HINT_PACK)) begin
                        hp_off_q  <= 13'({9'd0, ctl_q} + 16'(l_q) * zlen_q);
                        hp_len_q  <= omega_q + 8'(k_q);
                        hp_nw_q   <= 4'((omega_q + 8'(k_q) + 8'd7) >> 3);
                        hp_zc_q   <= '0;
                        hp_n_q    <= '0;
                        hp_i_q    <= '0;
                        hp_r_q    <= '0;
                        hp_q_q    <= '0;
                        hp_done_q <= 1'b0;
                        hp_st     <= HP_ZERO;
                    end
                end
                HP_ZERO: begin
                    if (hp_zc_q + 4'd1 == hp_nw_q) hp_st <= HP_ROW;
                    else hp_zc_q <= hp_zc_q + 4'd1;
                end
                HP_ROW: hp_st <= HP_CAP;
                HP_CAP: begin hp_word_q <= pr_rd_data[0]; hp_q_q <= 2'd0; hp_st <= HP_WR; end
                HP_WR: begin
                    if ((hp_coeff != 23'd0) && (hp_n_q < omega_q)) hp_n_q <= hp_n_q + 8'd1;
                    if (hp_q_q == 2'd3) begin
                        hp_q_q <= 2'd0;
                        if (hp_r_q == 6'd63) hp_st <= HP_LIM;
                        else begin hp_r_q <= hp_r_q + 6'd1; hp_st <= HP_ROW; end
                    end else begin
                        hp_q_q <= hp_q_q + 2'd1;
                    end
                end
                HP_LIM: begin
                    if (4'(hp_i_q) + 4'd1 == k_q) hp_st <= HP_DONE;
                    else begin
                        hp_i_q <= hp_i_q + 4'd1;
                        hp_r_q <= '0;
                        hp_st  <= HP_ROW;
                    end
                end
                HP_DONE: begin hp_done_q <= 1'b1; hp_st <= HP_IDLE; end
                default: hp_st <= HP_IDLE;
            endcase
        end
    end

    // ================================================================ hint 解包引擎
    typedef enum logic [3:0] { HU_IDLE=4'd0, HU_FETCH=4'd1, HU_FCAP=4'd2, HU_LIM=4'd3,
                               HU_NEXTIDX=4'd4, HU_IDX=4'd5, HU_MASK=4'd6, HU_TAIL=4'd7,
                               HU_DONE=4'd8 } hu_t;
    hu_t         hu_st;
    logic [12:0] hu_base_q, hu_byteidx_q;
    logic [7:0]  hu_lim_q [0:7];
    logic [3:0]  hu_lim_i_q, hu_i_q;
    logic [7:0]  hu_n_q, hu_byte_q;
    logic [8:0]  hu_last_q;
    logic [255:0] hu_hmask_q;
    logic [5:0]  hu_row_q;
    logic [3:0]  hu_ret_q;
    logic        hu_cache_v;
    logic [9:0]  hu_cache_widx;
    logic [63:0] hu_cache_word;
    logic        hu_done_q;
    logic        fail_set_hu;

    wire [12:0] hu_byte_off = hu_base_q + hu_byteidx_q;
    wire [9:0]  hu_widx = hu_byte_off[12:3];
    wire [2:0]  hu_bpos = hu_byte_off[2:0];
    wire        hu_cache_hit = hu_cache_v && (hu_cache_widx == hu_widx);
    wire [7:0]  hu_cache_byte = 8'((hu_cache_word >> (8 * hu_bpos)) & 64'hFF);
    logic [7:0] hu_lim_prev;
    always_comb begin
        if (hu_lim_i_q == 4'd0) hu_lim_prev = 8'd0;
        else                    hu_lim_prev = hu_lim_q[hu_lim_i_q[2:0] - 3'd1];
    end

    wire hu_lim_bad  = (hu_st == HU_LIM) &&
                       (((hu_lim_i_q != 4'd0) && (hu_byte_q < hu_lim_prev)) ||
                        (hu_byte_q > omega_q));
    wire hu_idx_bad  = (hu_st == HU_IDX) && hu_last_q[8] && (hu_byte_q <= hu_last_q[7:0]);
    wire hu_tail_bad = (hu_st == HU_TAIL) && (hu_byte_q != 8'd0);
    assign fail_set_hu = hu_lim_bad || hu_idx_bad || hu_tail_bad;

    always_ff @(posedge clk) begin
        if (rst) begin
            hu_st <= HU_IDLE; hu_base_q <= '0; hu_byteidx_q <= '0; hu_lim_i_q <= '0; hu_i_q <= '0;
            hu_n_q <= '0; hu_byte_q <= '0; hu_last_q <= '0; hu_hmask_q <= '0; hu_row_q <= '0;
            hu_ret_q <= '0; hu_cache_v <= 1'b0; hu_cache_widx <= '0; hu_cache_word <= '0;
            hu_done_q <= 1'b0;
            for (int i = 0; i < 8; i++) hu_lim_q[i] <= 8'd0;
        end else begin
            unique case (hu_st)
                HU_IDLE: begin
                    if (ex && (u.cmd == CMD_HINT_UNPACK)) begin
                        hu_base_q    <= off_a_q[12:0];
                        hu_lim_i_q   <= '0;
                        hu_i_q       <= '0;
                        hu_n_q       <= '0;
                        hu_byteidx_q <= {5'd0, omega_q};
                        hu_ret_q     <= 4'(HU_LIM);
                        hu_cache_v   <= 1'b0;
                        hu_done_q    <= 1'b0;
                        hu_st        <= HU_FETCH;
                    end
                end
                HU_FETCH: begin
                    if (hu_cache_hit) begin
                        hu_byte_q <= hu_cache_byte;
                        hu_st     <= hu_t'(hu_ret_q);
                    end else begin
                        hu_st <= HU_FCAP;
                    end
                end
                HU_FCAP: begin
                    hu_cache_word <= in_rd_data;
                    hu_cache_widx <= hu_widx;
                    hu_cache_v    <= 1'b1;
                    hu_st         <= HU_FETCH;
                end
                HU_LIM: begin
                    hu_lim_q[hu_lim_i_q[2:0]] <= hu_byte_q;
                    if (hu_lim_bad) begin
                        hu_st <= HU_DONE;
                    end else if (hu_lim_i_q + 4'd1 == k_q) begin
                        hu_i_q       <= '0;
                        hu_n_q       <= '0;
                        hu_last_q    <= '0;
                        hu_hmask_q   <= '0;
                        hu_byteidx_q <= 13'd0;
                        hu_st        <= HU_NEXTIDX;
                    end else begin
                        hu_lim_i_q   <= hu_lim_i_q + 4'd1;
                        hu_byteidx_q <= {5'd0, omega_q} + 13'(hu_lim_i_q) + 13'd1;
                        hu_ret_q     <= 4'(HU_LIM);
                        hu_st        <= HU_FETCH;
                    end
                end
                HU_NEXTIDX: begin
                    if (hu_n_q < hu_lim_q[hu_i_q[2:0]]) begin
                        hu_byteidx_q <= 13'(hu_n_q);
                        hu_ret_q     <= 4'(HU_IDX);
                        hu_st        <= HU_FETCH;
                    end else begin
                        hu_row_q <= '0;
                        hu_st    <= HU_MASK;
                    end
                end
                HU_IDX: begin
                    if (hu_idx_bad) begin
                        hu_st <= HU_DONE;
                    end else begin
                        hu_n_q    <= hu_n_q + 8'd1;
                        hu_last_q <= {1'b1, hu_byte_q};
                        hu_hmask_q[hu_byte_q] <= 1'b1;
                        hu_st     <= HU_NEXTIDX;
                    end
                end
                HU_MASK: begin
                    if (hu_row_q == 6'd63) begin
                        hu_hmask_q <= '0;
                        hu_last_q  <= '0;
                        if (hu_i_q + 4'd1 == k_q) begin
                            hu_byteidx_q <= 13'(hu_n_q);
                            if (hu_n_q < omega_q) begin
                                hu_ret_q <= 4'(HU_TAIL);
                                hu_st    <= HU_FETCH;
                            end else begin
                                hu_st <= HU_DONE;
                            end
                        end else begin
                            hu_i_q <= hu_i_q + 4'd1;
                            hu_st  <= HU_NEXTIDX;
                        end
                    end else begin
                        hu_row_q <= hu_row_q + 6'd1;
                    end
                end
                HU_TAIL: begin
                    if (hu_tail_bad) begin
                        hu_st <= HU_DONE;
                    end else if (hu_n_q + 8'd1 < omega_q) begin
                        hu_n_q       <= hu_n_q + 8'd1;
                        hu_byteidx_q <= 13'(hu_n_q) + 13'd1;
                        hu_ret_q     <= 4'(HU_TAIL);
                        hu_st        <= HU_FETCH;
                    end else begin
                        hu_st <= HU_DONE;
                    end
                end
                HU_DONE: begin hu_done_q <= 1'b1; hu_st <= HU_IDLE; end
                default: hu_st <= HU_IDLE;
            endcase
        end
    end

    // ================================================================ fail / 错误汇总
    wire fail_set_ones = ex && (u.cmd == CMD_CHK_ONES) && (ones_q > {4'd0, omega_q});
    always_ff @(posedge clk) begin
        if (rst) fail_q <= 1'b0;
        else if ((seq_q == SQ_IDLE) && start) fail_q <= 1'b0;
        else if (ex && (u.cmd == CMD_CLR_FAIL)) fail_q <= 1'b0;
        else if (fail_set_norm || fail_set_unp || fail_set_hu || fail_set_ones) fail_q <= 1'b1;
    end

    // ================================================================ 总线互连：多项式读口
    logic        nrm_rd_req, pk_rd_req, sb_rd_req, hp_rd_req;
    logic [11:0] sb_rd_addr, hp_rd_addr;
    always_comb begin
        pr_rd_en   = 3'b000;
        pr_rd_addr = '0;
        if (nt_ld_rd) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {nt_slot_q, nt_c[5:0]};
        end else if (mul_ld_rd) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {mul_a_q, mul_cnt[5:0]};
        end else if (ar_rd0) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {ar_a_q, ar_c[5:0]};
        end else if (pk_issue) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {pk_slot_q, pk_row_q[5:0]};
        end else if (rnd_st == RN_RD) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {rnd_a_q, rnd_row_q};
        end else if ((nrm_st == NM_RUN) && (nrm_rd_row_q < 7'd64)) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {nrm_slot_q, nrm_rd_row_q[5:0]};
        end else if ((sb_st == SB_R1) || ((sb_st == SB_R2) && (sb_end_q[7:2] != sb_idx_q[7:2]))) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {SL_C, (sb_st == SB_R1) ? sb_idx_q[7:2] : sb_end_q[7:2]};
        end else if (hp_st == HP_ROW) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {SL_HINT + {2'b0, hp_i_q}, hp_r_q};
        end

        if (mul_ld_rd) begin
            pr_rd_en[1]   = 1'b1;
            pr_rd_addr[1] = {mul_b_q, mul_cnt[5:0]};
        end else if (ar_rd1) begin
            pr_rd_en[1]   = 1'b1;
            pr_rd_addr[1] = {ar_b_q, ar_c[5:0]};
        end else if (rnd_st == RN_RD) begin
            pr_rd_en[1]   = 1'b1;
            pr_rd_addr[1] = {rnd_b_q, rnd_row_q};
        end

        if (DBG && dbg_en) begin
            pr_rd_en[2]   = 1'b1;
            pr_rd_addr[2] = {dbg_poly, dbg_row};
        end
    end

    // 多项式写口
    logic [91:0] hu_wdata;
    always_comb begin
        hu_wdata = 92'd0;
        for (int q = 0; q < 4; q++)
            hu_wdata[23*q +: 23] = hu_hmask_q[4*hu_row_q + q] ? 23'd1 : 23'd0;
    end

    always_comb begin
        pr_wr_en   = 1'b0;
        pr_wr_addr = 12'd0;
        pr_wr_data = 92'd0;
        if (ntt_out_valid) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {nt_slot_q, ntt_out_offset};
            pr_wr_data = ntt_out_data;
        end else if (mul_ow_v) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {mul_dst_q, mul_ow_off};
            pr_wr_data = mul_ow_data;
        end else if (ar_ow_v) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {ar_d_q, ar_ow_row};
            pr_wr_data = ar_ow_data;
        end else if (unp_ow_v) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {unp_slot_q, unp_ow_off};
            pr_wr_data = unp_ow_data;
        end else if (rnd_st == RN_CAP) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {rnd_c_q, rnd_row_q};
            pr_wr_data = rnd_r1_word;
        end else if (rnd_st == RN_W2) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {rnd_d_q, rnd_row_q};
            pr_wr_data = rnd_r0_q;
        end else if (sb_we) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = sb_waddr;
            pr_wr_data = sb_wdata;
        end else if (sm_ow_v) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {sm_ow_slot, sm_ow_row};
            pr_wr_data = sm_ow_data;
        end else if (hu_st == HU_MASK) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {SL_HINT + {2'b0, hu_i_q}, hu_row_q};
            pr_wr_data = hu_wdata;
        end
    end

    // ================================================================ 总线互连：输入缓冲读口
    always_comb begin
        in_rd_en   = 1'b0;
        in_rd_addr = 10'd0;
        if ((h_st == H_AB) && (h_ph_q == HPH_RD) && (h_cur_src == 2'd0)) begin
            in_rd_en   = 1'b1;
            in_rd_addr = 10'(h_off_q[12:3]);
        end else if ((unp_st == UP_RUN) && !unp_sha_q && (unp_ph_q == 2'd0) && (unp_wc_q < unp_nw_q)) begin
            in_rd_en   = 1'b1;
            in_rd_addr = 10'(off_a_q[12:3]) + 10'(unp_wc_q);
        end else if ((cp_st == CP_RD) &&
                     ((cp_kind_q == CPK_IS) || (cp_kind_q == CPK_IO) || (cp_kind_q == CPK_DIFF))) begin
            in_rd_en   = 1'b1;
            in_rd_addr = cp_rin_q;
        end else if ((hu_st == HU_FETCH) && !hu_cache_hit) begin
            in_rd_en   = 1'b1;
            in_rd_addr = hu_widx;
        end
    end

    // 输出缓冲内部读口
    always_comb begin
        out_rd_i_en   = 1'b0;
        out_rd_i_addr = 10'd0;
        if ((h_st == H_AB) && (h_ph_q == HPH_RD) && (h_cur_src == 2'd2)) begin
            out_rd_i_en   = 1'b1;
            out_rd_i_addr = 10'(h_off_q[12:3]);
        end
    end

    // 输出缓冲写口（64 位字）
    always_comb begin
        out_we    = 1'b0;
        out_waddr = 10'd0;
        out_wdata = 64'd0;
        if ((pk_st == PK_RUN) && pack_out_valid) begin
            out_we    = 1'b1;
            out_waddr = pk_dst_q + pk_widx_q;
            out_wdata = pack_out_data;
        end else if (h_take_out) begin
            out_we    = 1'b1;
            out_waddr = h_dst_q + h_widx_q;
            out_wdata = hq_data_q;
        end else if ((cp_st == CP_WR) && (cp_kind_q == CPK_SO)) begin
            out_we    = 1'b1;
            out_waddr = cp_rout_q + 10'(cp_c_q);
            out_wdata = scratch[cp_src_q + cp_c_q[4:0]];
        end else if ((cp_st == CP_WR) && (cp_kind_q == CPK_IO)) begin
            out_we    = 1'b1;
            out_waddr = cp_rout_q + 10'(cp_c_q);
            out_wdata = in_rd_data;
        end else if ((cp_st == CP_WR) && (cp_kind_q == CPK_ZERO)) begin
            out_we    = 1'b1;
            out_waddr = cp_rout_q + 10'(cp_c_q);
            out_wdata = 64'd0;
        end else if (hp_st == HP_ZERO) begin
            out_we    = 1'b1;
            out_waddr = 10'(hp_off_q[12:3]) + 10'(hp_zc_q);
            out_wdata = 64'd0;
        end
    end

    // 输出缓冲字节写口
    always_comb begin
        out_bwe   = 1'b0;
        out_baddr = 13'd0;
        out_bdata = 8'd0;
        if ((hp_st == HP_WR) && (hp_coeff != 23'd0) && (hp_n_q < omega_q)) begin
            out_bwe   = 1'b1;
            out_baddr = hp_off_q + 13'(hp_n_q);
            out_bdata = {2'b0, hp_r_q, hp_q_q};
        end else if (hp_st == HP_LIM) begin
            out_bwe   = 1'b1;
            out_baddr = hp_off_q + 13'(omega_q) + 13'(hp_i_q);
            out_bdata = hp_n_q;
        end else if (cp_st == CP_RES) begin
            out_bwe   = 1'b1;
            out_baddr = off_b_q[12:0];
            out_bdata = (!fail_q && (diff_q == 64'd0)) ? 8'd1 : 8'd0;
        end
    end

    // 暂存区写口
    always_comb begin
        sc_we    = 1'b0;
        sc_waddr = 5'd0;
        sc_wdata = 64'd0;
        if (ex && (u.cmd == CMD_SET_B)) begin
            sc_we    = 1'b1;
            sc_waddr = 5'(u.pa[7:3]);
            sc_wdata = (scratch[5'(u.pa[7:3])] & ~(64'hFF << {u.pa[2:0], 3'b000}))
                     | (64'(v_b) << {u.pa[2:0], 3'b000});
        end else if (h_take_scr) begin
            sc_we    = 1'b1;
            sc_waddr = 5'(h_dst_q + h_widx_q);
            sc_wdata = hq_data_q;
        end else if ((cp_st == CP_WR) && (cp_kind_q == CPK_IS)) begin
            sc_we    = 1'b1;
            sc_waddr = cp_src_q + cp_c_q[4:0];
            sc_wdata = in_rd_data;
        end else if ((cp_st == CP_WR) && (cp_kind_q == CPK_SS)) begin
            sc_we    = 1'b1;
            sc_waddr = cp_dst_q + cp_c_q[4:0];
            sc_wdata = scratch[cp_src_q + cp_c_q[4:0]];
        end
    end

    // ================================================================ 长度 / 参数检查
    logic len_ok;
    always_comb begin
        len_ok = 1'b0;
        unique case (alg)
            8'h11: unique case (opcode)
                4'd1: len_ok = (in_bytes == 16'd32)   && (out_bytes >= 16'd3872);
                4'd4: len_ok = (in_bytes == 16'd2656) && (out_bytes >= 16'd2420);
                4'd5: len_ok = (in_bytes == 16'd3796) && (out_bytes >= 16'd1);
                default: ;
            endcase
            8'h12: unique case (opcode)
                4'd1: len_ok = (in_bytes == 16'd32)   && (out_bytes >= 16'd5984);
                4'd4: len_ok = (in_bytes == 16'd4128) && (out_bytes >= 16'd3309);
                4'd5: len_ok = (in_bytes == 16'd5325) && (out_bytes >= 16'd1);
                default: ;
            endcase
            8'h13: unique case (opcode)
                4'd1: len_ok = (in_bytes == 16'd32)   && (out_bytes >= 16'd7488);
                4'd4: len_ok = (in_bytes == 16'd4992) && (out_bytes >= 16'd4627);
                4'd5: len_ok = (in_bytes == 16'd7283) && (out_bytes >= 16'd1);
                default: ;
            endcase
            default: ;
        endcase
    end

    // BR 的循环变量 / 上限
    logic [9:0] br_var, br_lim;
    always_comb begin
        unique case (u.imm[2:0])
            3'd0: br_var = {7'd0, i_q};
            3'd1: br_var = {7'd0, j_q};
            default: br_var = att_q;
        endcase
        unique case (u.imm[5:3])
            3'd0: br_lim = {6'd0, k_q};
            3'd1: br_lim = {6'd0, l_q};
            default: br_lim = 10'd1000;
        endcase
    end

    // ================================================================ 各引擎完成信号
    wire hash_cmd = (u.cmd == CMD_H_G) || (u.cmd == CMD_H_TR) || (u.cmd == CMD_H_RHO2) ||
                    (u.cmd == CMD_H_CTILDE) || (u.cmd == CMD_H_SIB) || (u.cmd == CMD_H_EMASK) ||
                    (u.cmd == CMD_SAMPLE);
    logic eng_done;
    always_comb begin
        eng_done = 1'b1;
        unique case (u.cmd)
            CMD_NTT_F, CMD_NTT_I: eng_done = nt_done_q;
            CMD_MUL:              eng_done = mul_done_q;
            CMD_P_ADD, CMD_P_SUB, CMD_P_COPY, CMD_P_ZERO, CMD_P_SCALE: eng_done = ar_done_q;
            CMD_PACK:             eng_done = pk_done_q;
            CMD_UNPACK:           eng_done = unp_done_q;
            CMD_ROUND:            eng_done = rnd_done_q;
            CMD_NORM:             eng_done = nrm_done_q;
            CMD_SAMPLE:           eng_done = sm_done_q;
            CMD_H_G, CMD_H_TR, CMD_H_RHO2, CMD_H_CTILDE, CMD_H_SIB: eng_done = h_done_q;
            CMD_H_EMASK:          eng_done = h_done_q && unp_done_q;
            CMD_CP_IS, CMD_CP_SO, CMD_CP_SS, CMD_CP_IO, CMD_CP_DIFF, CMD_ZERO_OUT,
            CMD_OUT_RESULT:       eng_done = cp_done_q;
            CMD_HINT_PACK:        eng_done = hp_done_q;
            CMD_HINT_UNPACK:      eng_done = hu_done_q;
            default:              eng_done = 1'b1;
        endcase
    end

    // SET_RA/RB/RC/RD 的目标槽号
    function automatic logic [5:0] slot_sel(input logic [5:0] base, input logic [15:0] imm,
                                            input logic [2:0] iv, input logic [2:0] jv);
        logic [5:0] r;
        r = base + (imm[0] ? {3'd0, iv} : 6'd0) + (imm[1] ? {3'd0, jv} : 6'd0);
        return r;
    endfunction
    wire [5:0] ra_q_next = slot_sel(u.pa[5:0], u.imm, i_q, j_q);
    wire [5:0] rb_q_next = slot_sel(u.pa[5:0], u.imm, i_q, j_q);
    wire [5:0] rc_q_next = slot_sel(u.pa[5:0], u.imm, i_q, j_q);
    wire [5:0] rd_q_next = slot_sel(u.pa[5:0], u.imm, i_q, j_q);

    // ================================================================ 复位 / 定序
    always_ff @(posedge clk) begin
        if (rst) begin
            seq_q <= SQ_IDLE; pc_q <= '0; i_q <= '0; j_q <= '0; att_q <= '0; op_q <= '0;
            cyc_q <= '0; busy_q <= 1'b0; err_q <= '0;
            k_q <= '0; l_q <= '0; eta_q <= '0; tau_q <= '0; omega_q <= '0; g88_q <= 1'b0;
            gamma1_q <= '0; ctl_q <= '0; dsec_q <= '0; dz_q <= '0; dw1_q <= '0;
            enc_q <= '0; zlen_q <= '0; w1poly_q <= '0; w1len_q <= '0;
            pk_q <= '0; sk_q <= '0; sig_q <= '0; hint_len_q <= '0;
            th_z_q <= '0; th_r0_q <= '0; th_ct0_q <= '0;
            off_a_q <= '0; off_b_q <= '0; len_q <= '0; dst_q <= '0;
            ra_q <= '0; rb_q <= '0; rc_q <= '0; rd_q <= '0;
        end else begin
            unique case (seq_q)
                SQ_IDLE: begin
                    if (start) begin
                        pc_q   <= '0;
                        i_q    <= '0;
                        j_q    <= '0;
                        att_q  <= '0;
                        op_q   <= opcode[2:0];
                        busy_q <= 1'b1;
                        cyc_q  <= '0;
                        err_q  <= '0;
                        off_a_q <= '0; off_b_q <= '0; len_q <= '0; dst_q <= '0;
                        ra_q <= '0; rb_q <= '0; rc_q <= '0; rd_q <= '0;
                        if ((opcode != 4'd1) && (opcode != 4'd4) && (opcode != 4'd5)) begin
                            err_q <= 8'd1;
                            seq_q <= SQ_DONE;
                        end else if ((alg != 8'h11) && (alg != 8'h12) && (alg != 8'h13)) begin
                            err_q <= 8'd2;
                            seq_q <= SQ_DONE;
                        end else begin
                            unique case (alg)
                                8'h11: begin
                                    k_q <= 4'd4; l_q <= 4'd4; eta_q <= 3'd2; tau_q <= 7'd39; omega_q <= 8'd80;
                                    g88_q <= 1'b1; gamma1_q <= 23'd131072; ctl_q <= 7'd32;
                                    dsec_q <= 5'd3; dz_q <= 5'd18; dw1_q <= 5'd6;
                                    enc_q <= 16'd96; zlen_q <= 16'd576; w1poly_q <= 9'd192; w1len_q <= 16'd768;
                                    pk_q <= 16'd1312; sk_q <= 16'd2560; sig_q <= 16'd2420; hint_len_q <= 8'd84;
                                    th_z_q <= 23'd130994; th_r0_q <= 23'd95154; th_ct0_q <= 23'd95232;
                                end
                                8'h12: begin
                                    k_q <= 4'd6; l_q <= 4'd5; eta_q <= 3'd4; tau_q <= 7'd49; omega_q <= 8'd55;
                                    g88_q <= 1'b0; gamma1_q <= 23'd524288; ctl_q <= 7'd48;
                                    dsec_q <= 5'd4; dz_q <= 5'd20; dw1_q <= 5'd4;
                                    enc_q <= 16'd128; zlen_q <= 16'd640; w1poly_q <= 9'd128; w1len_q <= 16'd768;
                                    pk_q <= 16'd1952; sk_q <= 16'd4032; sig_q <= 16'd3309; hint_len_q <= 8'd61;
                                    th_z_q <= 23'd524092; th_r0_q <= 23'd261692; th_ct0_q <= 23'd261888;
                                end
                                default: begin
                                    k_q <= 4'd8; l_q <= 4'd7; eta_q <= 3'd2; tau_q <= 7'd60; omega_q <= 8'd75;
                                    g88_q <= 1'b0; gamma1_q <= 23'd524288; ctl_q <= 7'd64;
                                    dsec_q <= 5'd3; dz_q <= 5'd20; dw1_q <= 5'd4;
                                    enc_q <= 16'd96; zlen_q <= 16'd640; w1poly_q <= 9'd128; w1len_q <= 16'd1024;
                                    pk_q <= 16'd2592; sk_q <= 16'd4896; sig_q <= 16'd4627; hint_len_q <= 8'd83;
                                    th_z_q <= 23'd524168; th_r0_q <= 23'd261768; th_ct0_q <= 23'd261888;
                                end
                            endcase
                            if (!len_ok) begin
                                err_q <= 8'd3;
                                seq_q <= SQ_DONE;
                            end else begin
                                seq_q <= SQ_EXEC;
                            end
                        end
                    end
                end
                SQ_EXEC: begin
                    cyc_q <= cyc_q + 32'd1;
                    unique case (u.cmd)
                        CMD_CLR_I:   i_q <= '0;
                        CMD_CLR_J:   j_q <= '0;
                        CMD_CLR_ATT: att_q <= '0;
                        CMD_SET_I:   i_q <= u.imm[2:0];
                        CMD_SET_J:   j_q <= u.imm[2:0];
                        CMD_SET_ATT: att_q <= u.imm[9:0];
                        CMD_SET_A:   off_a_q <= v_a;
                        CMD_SET_BO:  off_b_q <= v_bo;
                        CMD_SET_DST: dst_q   <= v_dst;
                        CMD_SET_L:   len_q   <= v_len;
                        CMD_SET_RA:  ra_q <= ra_q_next;
                        CMD_SET_RB:  rb_q <= rb_q_next;
                        CMD_SET_RC:  rc_q <= rc_q_next;
                        CMD_SET_RD:  rd_q <= rd_q_next;
                        CMD_SET_ERR: err_q <= u.imm[7:0];
                        default: ;
                    endcase
                    if (u.cmd == CMD_END) seq_q <= SQ_DONE;
                    else                  seq_q <= SQ_WAIT;
                end
                SQ_WAIT: begin
                    cyc_q <= cyc_q + 32'd1;
                    if (eng_done) begin
                        if (u.cmd == CMD_BR) begin
                            if (br_var + 10'd1 < br_lim) begin
                                unique case (u.imm[2:0])
                                    3'd0: i_q <= i_q + 3'd1;
                                    3'd1: j_q <= j_q + 3'd1;
                                    default: att_q <= att_q + 10'd1;
                                endcase
                                pc_q <= u.jtgt;
                            end else begin
                                pc_q <= pc_q + 8'd1;
                            end
                        end else if (u.cmd == CMD_BR_FAIL) begin
                            pc_q <= fail_q ? u.jtgt : (pc_q + 8'd1);
                        end else begin
                            pc_q <= pc_q + 8'd1;
                        end
                        seq_q <= SQ_EXEC;
                    end
                end
                SQ_DONE: begin
                    busy_q <= 1'b0;
                    seq_q  <= SQ_IDLE;
                end
                default: seq_q <= SQ_IDLE;
            endcase
        end
    end

    assign busy   = busy_q;
    assign done   = (seq_q == SQ_DONE);
    assign err    = err_q;
    assign cycles = cyc_q;

endmodule

`default_nettype wire
