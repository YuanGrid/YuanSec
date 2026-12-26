// ML-KEM（FIPS 203）微码控制器：KeyGen / Encaps / Decaps 三个操作的完整数据通路
//
// 结构（微码指令表、周期数、接口见 lattice/AGENTS.md）：
//   - 多项式存储 mlkem_poly_ram：32 个槽（每个 256 系数 × 12 位），2 读 1 写；累加器存储 8 个槽，1 读 1 写；
//   - 计算单元：lattice_ntt（正向 / 逆向 NTT）、BaseCaseMultiply（γ 表，本文件内）、rejection_sample
//     （CBD / SampleNTT）、poly_encode（Compress + ByteEncode）、poly_decode（ByteDecode + Decompress）；
//   - 哈希单元：一份 sha3_shake，按请求切换 SHA3-512 / SHA3-256 / SHAKE128 / SHAKE256；
//   - 8 位程序计数器 + 组合译码的微码 ROM，三个操作各一段程序。
//
// 输入 / 输出缓冲各 1024 × 64 位（8 KB）。接进 engine_lane 时换成 lane 的 IN_BUF / OUT_BUF，
// 地址语义（字节偏移）不变。
//
// 缓冲布局（和 code/pqc/include/device_request.h 一致）：
//   keygen：IN = d(32) ‖ z(32)                      OUT = ek ‖ dk
//   encaps：IN = ek ‖ m(32)                         OUT = c ‖ K(32)
//   decaps：IN = dk ‖ c                             OUT = K(32)
//   ek = t̂(384k) ‖ ρ(32)；dk = dk_pke(384k) ‖ ek ‖ H(ek)(32) ‖ z(32)
//
// 常数时间：程序里没有任何依赖私钥 / 密文数据的跳转；Decaps 的隐式拒绝和正常路径执行完全相同的指令序列，
// 只在 SEL_KEY 里按 diff 选 K' 或 K̄。SampleNTT 的拒绝循环只依赖公开的 ρ。
//
// 参考模型：code/pqc/simulator/{polynomial_ring,lattice_encapsulation,sponge_function}.c
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module mlkem_controller #(
    parameter bit DBG = 1'b0
) (
    input  wire         clk,
    input  wire         rst,          // 同步复位，高有效
    // 请求（语义同 device_request.h：opcode 1/2/3，alg 1/2/3）
    input  wire         start,        // 一拍脉冲；busy 时忽略
    input  wire [1:0]   alg,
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
    output wire         done,         // 一拍脉冲
    output wire [7:0]   err,          // device_request.h 错误码：1 操作 / 2 算法 / 3 长度
    output wire [31:0]  cycles,
    // 调试读口（DBG=1 时有效）
    input  wire         dbg_en,
    input  wire [4:0]   dbg_poly,
    input  wire [5:0]   dbg_row,
    output logic [47:0] dbg_data
);

    localparam int Q = 3329;

    // ---------------------------------------------------------------- 多项式槽
    localparam logic [4:0] SL_A  = 5'd0;    // 0..3   A 的一行
    localparam logic [4:0] SL_TH = 5'd4;    // 4..7   t̂ / ê
    localparam logic [4:0] SL_S  = 5'd8;    // 8..11  ŝ / ŷ
    localparam logic [4:0] SL_X  = 5'd12;   // 12..15 t̂ / u
    localparam logic [4:0] SL_E1 = 5'd16;   // 16..19 e1
    localparam logic [4:0] SL_E2 = 5'd20;
    localparam logic [4:0] SL_V  = 5'd21;
    localparam logic [4:0] SL_MU = 5'd22;

    // ---------------------------------------------------------------- 暂存区字布局（32 × 64 位 = 256 字节）
    //   0..3    (0..31)     G 第一段输入 / G 输出前 32 字节（d、m、m' → ρ 或 K）
    //   4..7    (32..63)    G 第二段输入 / G 输出后 32 字节（k 字节、H(ek)、h → σ 或 r）
    //   8..11   (64..95)    CBD 种子（σ / r'）
    //   12      (96..103)   CBD nonce 字节（b0）
    //   14..17  (112..143)  K̄（J 输出）
    //   18..21  (144..175)  SampleNTT 种子（ρ 的副本）
    //   22      (176..183)  SampleNTT 尾巴（b0 = j / i，b1 = i / j）
    //   23..26  (184..215)  m'（Decaps 保存的解密结果）
    localparam logic [4:0] SC_G1   = 5'd0;
    localparam logic [4:0] SC_G2   = 5'd4;
    localparam logic [4:0] SC_SEED = 5'd8;
    localparam logic [4:0] SC_KR   = 5'd14;
    localparam logic [4:0] SC_RHO  = 5'd18;
    localparam logic [4:0] SC_MP   = 5'd23;

    // ---------------------------------------------------------------- 微码指令
    localparam logic [5:0] CMD_END        = 6'd0;
    localparam logic [5:0] CMD_CLR_I      = 6'd1;
    localparam logic [5:0] CMD_CLR_J      = 6'd2;
    localparam logic [5:0] CMD_SET_I      = 6'd3;
    localparam logic [5:0] CMD_SET_J      = 6'd4;
    localparam logic [5:0] CMD_SET_B      = 6'd5;   // pa=字节号(0..255), pb[2:0]=加数模式, imm[7:0]
    localparam logic [5:0] CMD_SET_A      = 6'd6;   // 输入偏移 = 模式表(pa[2:0]) + imm
    localparam logic [5:0] CMD_SET_BO     = 6'd7;   // 输出偏移，模式表同 SET_A
    localparam logic [5:0] CMD_SET_L      = 6'd8;   // pa[1:0]：0 imm、1 ek、2 ct、3 dk
    localparam logic [5:0] CMD_SET_DST    = 6'd9;
    localparam logic [5:0] CMD_SET_STR    = 6'd10;
    localparam logic [5:0] CMD_SET_STRD   = 6'd11;  // stride = 32·d（imm[3:0]）
    localparam logic [5:0] CMD_NTT_F      = 6'd12;
    localparam logic [5:0] CMD_NTT_I      = 6'd13;
    localparam logic [5:0] CMD_PWMUL      = 6'd14;
    localparam logic [5:0] CMD_ACC_ZERO   = 6'd15;
    localparam logic [5:0] CMD_ACC_ADD    = 6'd16;
    localparam logic [5:0] CMD_ACC_TO_P   = 6'd17;
    localparam logic [5:0] CMD_P_ADD      = 6'd18;
    localparam logic [5:0] CMD_P_SUB      = 6'd19;
    localparam logic [5:0] CMD_P_COPY     = 6'd20;
    localparam logic [5:0] CMD_P_ZERO     = 6'd21;
    localparam logic [5:0] CMD_CBD        = 6'd22;
    localparam logic [5:0] CMD_SNTT       = 6'd23;
    localparam logic [5:0] CMD_ENC        = 6'd24;
    localparam logic [5:0] CMD_DEC        = 6'd25;
    localparam logic [5:0] CMD_CMP1       = 6'd26;
    localparam logic [5:0] CMD_H_GK       = 6'd27;
    localparam logic [5:0] CMD_H_GM       = 6'd28;
    localparam logic [5:0] CMD_H_EK       = 6'd29;
    localparam logic [5:0] CMD_H_J        = 6'd30;
    localparam logic [5:0] CMD_CP_SS      = 6'd31;
    localparam logic [5:0] CMD_ST_SCR_O   = 6'd32;
    localparam logic [5:0] CMD_CP_IO      = 6'd33;
    localparam logic [5:0] CMD_CP_OO      = 6'd34;
    localparam logic [5:0] CMD_CP_I_SCR   = 6'd35;
    localparam logic [5:0] CMD_SEL_KEY    = 6'd36;
    localparam logic [5:0] CMD_BR         = 6'd37;
    localparam logic [5:0] CMD_SET_DEC    = 6'd38;
    localparam logic [5:0] CMD_SET_DECS   = 6'd39;
    localparam logic [5:0] CMD_SET_DECS32 = 6'd40;
    localparam logic [5:0] CMD_CLR_DIFF   = 6'd44;
    localparam logic [5:0] CMD_CP_DIFF    = 6'd45;

    localparam logic [2:0] BR_I = 3'd0;
    localparam logic [2:0] BR_J = 3'd1;

    localparam logic [1:0] ENC_OUT = 2'd0;   // → OUT[dst + 8·widx]
    localparam logic [1:0] ENC_SCR = 2'd1;   // → scratch[pc + widx]

    localparam logic [3:0] D_RUNTIME_U = 4'hF;   // d = du_q
    localparam logic [3:0] D_RUNTIME_V = 4'hE;   // d = dv_q

    // 微码字段。**pa 是重载的**，含义由 cmd 决定（详见 lattice/AGENTS.md 的「微码字段映射」）：
    //   CMD_SET_B            pa[7:0] = 暂存区字节地址 0..255（只有 32 个 64 位字 = 256 字节，
    //                        word = pa[7:3]、字节 = pa[2:0]）；这一条需要完整 8 位，7 位放不下 176/177/184
    //   CMD_H_GM（imm[0]=1） pa[7:0] = 暂存区字节偏移（第一段）
    //   CMD_SET_A/SET_BO/    pa[2:0] = 偏移模式号（见 v_a / v_bo / v_dst / v_dec 的表）
    //   SET_DST/SET_DEC
    //   CMD_SET_L            pa[1:0] = 0 imm / 1 ek / 2 ct / 3 dk
    //   其余（NTT / PWMUL / ACC_* / P_* / CBD / SNTT / ENC / DEC / CMP1 / CP_* / CP_SS）
    //                        pa[4:0] = 多项式槽号基址，是否加 i_q 由 imm 的标志位决定
    // pb / pc 同理按 cmd 解释，都只需要 7 位（最大用到 64）。
    typedef struct packed {
        logic [5:0]  cmd;
        logic [7:0]  pa;
        logic [6:0]  pb;
        logic [6:0]  pc;
        logic [15:0] imm;
        logic [7:0]  jtgt;
    } uop_t;

    // 定序器的 op / pc 必须在使用它们的微码 ROM（upc）之前声明。op_q 只需要 opcode[1:0]（1..3）。
    logic [1:0]  op_q;

    // ---------------------------------------------------------------- 配置寄存器
    logic [3:0]  k_q;
    logic [1:0]  eta1_q, eta2_q;
    logic [3:0]  du_q, dv_q;
    logic [15:0] ek_q, dk_q, ct_q;
    logic [15:0] k384_q, k768_32_q, k768_64_q;   // 由 k_q 组合算出（只读）

    // ---------------------------------------------------------------- 缓冲
    logic [63:0] in_mem  [0:1023];
    logic [63:0] out_mem [0:1023];

    logic        in_rd_en;
    logic [9:0]  in_rd_addr;
    logic [63:0] in_rd_data;

    logic        out_rd_i_en;
    logic [9:0]  out_rd_i_addr;
    logic [63:0] out_rd_i_data;

    always_ff @(posedge clk) begin
        if (in_we)       in_mem[in_waddr]   <= in_wdata;
        if (in_rd_en)    in_rd_data         <= in_mem[in_rd_addr];
        // 输出缓冲必须是真存储：keygen 要把刚编码好的 ek 从 OUT 拷进 dk、H_EK 要哈希 OUT 里的 ek、
        // Decaps 的 CP_DIFF 要读 OUT 里的 c'。原来这里只有读没有写，这些读回全是未初始化数据。
        if (out_we)      out_mem[out_waddr] <= out_wdata;
        if (out_rd_i_en) out_rd_i_data      <= out_mem[out_rd_i_addr];
        out_rdata <= out_mem[out_raddr];
    end

    // ---------------------------------------------------------------- 多项式 / 累加器存储
    logic [2:0]       pr_rd_en;
    logic [2:0][10:0] pr_rd_addr;
    logic [2:0][47:0] pr_rd_data;
    logic             pr_wr_en;
    logic [10:0]      pr_wr_addr;
    logic [47:0]      pr_wr_data;

    mlkem_poly_ram #(.NPOLY(32), .NREAD(3), .ADDR_W(11)) u_pram (
        .clk(clk),
        .rd_en(pr_rd_en), .rd_addr(pr_rd_addr), .rd_data(pr_rd_data),
        .wr_en(pr_wr_en), .wr_addr(pr_wr_addr), .wr_data(pr_wr_data));

    logic             ac_rd_en;
    logic [8:0]       ac_rd_addr;
    logic [47:0]      ac_rd_data;
    logic             ac_wr_en;
    logic [8:0]       ac_wr_addr;
    logic [47:0]      ac_wr_data;

    mlkem_poly_ram #(.NPOLY(8), .NREAD(1), .ADDR_W(9)) u_aram (
        .clk(clk),
        .rd_en(ac_rd_en), .rd_addr(ac_rd_addr), .rd_data(ac_rd_data),
        .wr_en(ac_wr_en), .wr_addr(ac_wr_addr), .wr_data(ac_wr_data));


    // 调试读口：DBG=1 时第三条读口的副本，仿真里读中间多项式（DBG=0 时整份被综合裁掉）
    assign dbg_data = DBG ? pr_rd_data[2] : 48'd0;

    // ---------------------------------------------------------------- 暂存区：32 × 64 位 = 256 字节
    logic [63:0] scratch [0:31];
    logic        sc_we;
    logic [4:0]  sc_waddr;
    logic [63:0] sc_wdata;

    always_ff @(posedge clk) begin
        if (sc_we) scratch[sc_waddr] <= sc_wdata;
    end

    // ---------------------------------------------------------------- 模运算
    function automatic logic [11:0] mulq(input logic [11:0] a, input logic [11:0] b);
        logic [23:0] p;
        p = 24'(a) * 24'(b);
        return 12'(p % 24'(Q));
    endfunction

    function automatic logic [11:0] addq(input logic [11:0] a, input logic [11:0] b);
        logic [12:0] s;
        s = 13'(a) + 13'(b);
        return (s >= 13'(Q)) ? 12'(s - 13'(Q)) : 12'(s);
    endfunction

    function automatic logic [11:0] subq(input logic [11:0] a, input logic [11:0] b);
        return (a >= b) ? 12'(a - b) : 12'(13'(a) + 13'(Q) - 13'(b));
    endfunction

    // 点乘流水用的常数约减（和 poly_pointwise KEM 同一套）：e = (t·5039)>>24、t − e·q ∈ [0, 2q)
    function automatic logic [23:0] pw_eq(input logic [12:0] e);
        return 24'((24'(e) << 11) + (24'(e) << 10) + (24'(e) << 8) + 24'(e));
    endfunction
    function automatic logic [11:0] pw_fold(input logic [23:0] t);
        return (t >= 24'(Q)) ? 12'(t[11:0] - 12'(Q)) : t[11:0];
    endfunction

    // Compress_1：round(2x/q) mod 2 = 1 当且仅当 833 ≤ x ≤ 2496（和 ring_compress 全量核对过）
    function automatic logic [11:0] cmp1f(input logic [11:0] x);
        return ((x >= 12'd833) && (x <= 12'd2496)) ? 12'd1 : 12'd0;
    endfunction

    // γ_i = ζ^(2·BitRev7(i)+1) mod q（FIPS 203 附录 A；和 polynomial_ring.c 的 gamma_table 逐项一致）
    function automatic logic [11:0] gam(input logic [6:0] i);
        unique case (i)
            7'd0:   gam = 12'd17;    7'd1:   gam = 12'd3312;  7'd2:   gam = 12'd2761;
            7'd3:   gam = 12'd568;   7'd4:   gam = 12'd583;   7'd5:   gam = 12'd2746;
            7'd6:   gam = 12'd2649;  7'd7:   gam = 12'd680;   7'd8:   gam = 12'd1637;
            7'd9:   gam = 12'd1692;  7'd10:  gam = 12'd723;   7'd11:  gam = 12'd2606;
            7'd12:  gam = 12'd2288;  7'd13:  gam = 12'd1041;  7'd14:  gam = 12'd1100;
            7'd15:  gam = 12'd2229;  7'd16:  gam = 12'd1409;  7'd17:  gam = 12'd1920;
            7'd18:  gam = 12'd2662;  7'd19:  gam = 12'd667;   7'd20:  gam = 12'd3281;
            7'd21:  gam = 12'd48;    7'd22:  gam = 12'd233;   7'd23:  gam = 12'd3096;
            7'd24:  gam = 12'd756;   7'd25:  gam = 12'd2573;  7'd26:  gam = 12'd2156;
            7'd27:  gam = 12'd1173;  7'd28:  gam = 12'd3015;  7'd29:  gam = 12'd314;
            7'd30:  gam = 12'd3050;  7'd31:  gam = 12'd279;   7'd32:  gam = 12'd1703;
            7'd33:  gam = 12'd1626;  7'd34:  gam = 12'd1651;  7'd35:  gam = 12'd1678;
            7'd36:  gam = 12'd2789;  7'd37:  gam = 12'd540;   7'd38:  gam = 12'd1789;
            7'd39:  gam = 12'd1540;  7'd40:  gam = 12'd1847;  7'd41:  gam = 12'd1482;
            7'd42:  gam = 12'd952;   7'd43:  gam = 12'd2377;  7'd44:  gam = 12'd1461;
            7'd45:  gam = 12'd1868;  7'd46:  gam = 12'd2687;  7'd47:  gam = 12'd642;
            7'd48:  gam = 12'd939;   7'd49:  gam = 12'd2390;  7'd50:  gam = 12'd2308;
            7'd51:  gam = 12'd1021;  7'd52:  gam = 12'd2437;  7'd53:  gam = 12'd892;
            7'd54:  gam = 12'd2388;  7'd55:  gam = 12'd941;   7'd56:  gam = 12'd733;
            7'd57:  gam = 12'd2596;  7'd58:  gam = 12'd2337;  7'd59:  gam = 12'd992;
            7'd60:  gam = 12'd268;   7'd61:  gam = 12'd3061;  7'd62:  gam = 12'd641;
            7'd63:  gam = 12'd2688;  7'd64:  gam = 12'd1584;  7'd65:  gam = 12'd1745;
            7'd66:  gam = 12'd2298;  7'd67:  gam = 12'd1031;  7'd68:  gam = 12'd2037;
            7'd69:  gam = 12'd1292;  7'd70:  gam = 12'd3220;  7'd71:  gam = 12'd109;
            7'd72:  gam = 12'd375;   7'd73:  gam = 12'd2954;  7'd74:  gam = 12'd2549;
            7'd75:  gam = 12'd780;   7'd76:  gam = 12'd2090;  7'd77:  gam = 12'd1239;
            7'd78:  gam = 12'd1645;  7'd79:  gam = 12'd1684;  7'd80:  gam = 12'd1063;
            7'd81:  gam = 12'd2266;  7'd82:  gam = 12'd319;   7'd83:  gam = 12'd3010;
            7'd84:  gam = 12'd2773;  7'd85:  gam = 12'd556;   7'd86:  gam = 12'd757;
            7'd87:  gam = 12'd2572;  7'd88:  gam = 12'd2099;  7'd89:  gam = 12'd1230;
            7'd90:  gam = 12'd561;   7'd91:  gam = 12'd2768;  7'd92:  gam = 12'd2466;
            7'd93:  gam = 12'd863;   7'd94:  gam = 12'd2594;  7'd95:  gam = 12'd735;
            7'd96:  gam = 12'd2804;  7'd97:  gam = 12'd525;   7'd98:  gam = 12'd1092;
            7'd99:  gam = 12'd2237;  7'd100: gam = 12'd403;   7'd101: gam = 12'd2926;
            7'd102: gam = 12'd1026;  7'd103: gam = 12'd2303;  7'd104: gam = 12'd1143;
            7'd105: gam = 12'd2186;  7'd106: gam = 12'd2150;  7'd107: gam = 12'd1179;
            7'd108: gam = 12'd2775;  7'd109: gam = 12'd554;   7'd110: gam = 12'd886;
            7'd111: gam = 12'd2443;  7'd112: gam = 12'd1722;  7'd113: gam = 12'd1607;
            7'd114: gam = 12'd1212;  7'd115: gam = 12'd2117;  7'd116: gam = 12'd1874;
            7'd117: gam = 12'd1455;  7'd118: gam = 12'd1029;  7'd119: gam = 12'd2300;
            7'd120: gam = 12'd2110;  7'd121: gam = 12'd1219;  7'd122: gam = 12'd2935;
            7'd123: gam = 12'd394;   7'd124: gam = 12'd885;   7'd125: gam = 12'd2444;
            7'd126: gam = 12'd2154;  default: gam = 12'd1175;
        endcase
    endfunction

    // ---------------------------------------------------------------- NTT
    logic             ntt_load_valid;
    logic [5:0]       ntt_load_offset;
    logic [3:0][11:0] ntt_load_data;
    logic             ntt_start, ntt_inverse, ntt_do_scale, ntt_center;
    logic [3:0]       ntt_layers;
    logic             ntt_out_valid;
    logic [5:0]       ntt_out_offset;
    logic [3:0][11:0] ntt_out_data;
    logic             ntt_done;

    // 各单元只用到 done / 输出握手，busy / cycles 由单元内部统计、控制器不看；空连接是故意的。
    /* verilator lint_off PINCONNECTEMPTY */
    lattice_ntt #(.Q(Q), .COEFF_W(12)) u_ntt (
        .clk(clk), .rst(rst),
        .load_valid(ntt_load_valid), .load_offset(ntt_load_offset), .load_data(ntt_load_data),
        .start(ntt_start), .inverse(ntt_inverse), .layers(ntt_layers),
        .do_scale(ntt_do_scale), .center_out(ntt_center),
        .out_valid(ntt_out_valid), .out_offset(ntt_out_offset), .out_data(ntt_out_data),
        .busy(), .done(ntt_done), .cycles());

    // ---------------------------------------------------------------- 采样 / 编码 / 解码 / 哈希
    logic        rej_start, rej_in_valid, rej_in_ready, rej_out_valid, rej_done;
    logic [3:0]  rej_mode;
    logic [63:0] rej_in_data;
    logic [11:0] rej_out_data;
    logic [7:0]  rej_out_index;

    rejection_sample #(.Q(Q), .COEFF_W(12)) u_rej (
        .clk(clk), .rst(rst),
        .in_valid(rej_in_valid), .in_data(rej_in_data), .in_ready(rej_in_ready),
        .start(rej_start), .mode(rej_mode),
        .out_valid(rej_out_valid), .out_data(rej_out_data), .out_index(rej_out_index),
        .busy(), .done(rej_done), .cycles());

    logic             enc_start;
    logic [3:0]       enc_d;
    logic             enc_comp;
    logic             enc_in_valid;
    logic [3:0][11:0] enc_in_data;
    logic             enc_in_ready;
    logic             enc_out_valid;
    logic [63:0]      enc_out_data;
    logic             enc_out_ready;
    logic             enc_done;

    poly_encode #(.COEFF_W(12)) u_enc (
        .clk(clk), .rst(rst),
        .start(enc_start), .d(enc_d), .compress(enc_comp),
        .in_valid(enc_in_valid), .in_data(enc_in_data), .in_ready(enc_in_ready),
        .out_valid(enc_out_valid), .out_data(enc_out_data), .out_last(),
        .out_ready(enc_out_ready), .busy(), .done(enc_done), .cycles());

    logic             dec_start;
    logic [3:0]       dec_d;
    logic             dec_decomp;
    logic             dec_in_valid;
    logic [63:0]      dec_in_data;
    logic             dec_in_ready;
    logic             dec_out_valid;
    logic [3:0][11:0] dec_out_data;
    logic [5:0]       dec_out_offset;
    logic             dec_done;

    poly_decode #(.Q(Q), .COEFF_W(12)) u_dec (
        .clk(clk), .rst(rst),
        .start(dec_start), .d(dec_d), .decompress(dec_decomp),
        .in_valid(dec_in_valid), .in_data(dec_in_data), .in_ready(dec_in_ready),
        .out_valid(dec_out_valid), .out_data(dec_out_data), .out_offset(dec_out_offset),
        .busy(), .done(dec_done), .cycles());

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

    sha3_shake #(.RATE_LANES(17), .SUFFIX(8'h06)) u_spg (
        .clk(clk), .rst(rst | spg_abort),
        .start(spg_start), .mode(1'b1), .cfg_rate(spg_rate), .cfg_suffix(spg_suffix),
        .sq_words(spg_sqwords), .sq_bytes(spg_sqbytes),
        .in_valid(spg_in_valid), .in_data(spg_in_data), .in_last(spg_in_last),
        .in_bytes(spg_in_bytes), .in_ready(spg_in_ready),
        .out_valid(spg_out_valid), .out_data(spg_out_data), .out_last(spg_out_last),
        .out_ready(spg_out_ready), .busy());
    /* verilator lint_on PINCONNECTEMPTY */

    // ================================================================ 微码 ROM
    logic [7:0] pc_q;
    logic [10:0] upc;                  // {1'b0, op[1:0], pc[7:0]}，和 case 标签 {3'd<op>, 8'd<pc>} 同宽
    uop_t        u;

    assign upc = {1'b0, op_q, pc_q};   // 微码 ROM 的 case 标签写成 {3'd<op>, 8'd<pc>}

    always_comb begin
        u = '0;
        u.cmd = CMD_END;
        unique case (upc)
            // ============================== KEYGEN（54 条）
            // G(d‖k) 的 ρ 留在暂存区 0..3、σ 拷到 8..11；SampleNTT 的种子固定从 SC_RHO（字 18）读，
            // 所以 ρ 也要拷一份过去（封装 / 解封装走的是同一条 SNTT，种子位置统一）。
            {3'd1, 8'd0}:  u.cmd = CMD_CLR_I;
            {3'd1, 8'd1}:  begin u.cmd = CMD_SET_L;   u.pa = 8'd0;  u.imm = 16'd32; end
            {3'd1, 8'd2}:  begin u.cmd = CMD_SET_A;   u.pa = 8'd0;  u.imm = 16'd0; end
            {3'd1, 8'd3}:  begin u.cmd = CMD_CP_I_SCR; u.pb = 7'd0; end
            {3'd1, 8'd4}:  begin u.cmd = CMD_SET_B;   u.pa = 8'd32; u.pb = 7'd3; end
            {3'd1, 8'd5}:  u.cmd = CMD_H_GK;
            {3'd1, 8'd6}:  begin u.cmd = CMD_CP_SS;   u.pa = 8'd4;  u.pb = 7'(SC_SEED); u.imm = 16'd4; end
            {3'd1, 8'd7}:  begin u.cmd = CMD_CP_SS;   u.pa = 8'd0;  u.pb = 7'(SC_RHO);  u.imm = 16'd4; end
            {3'd1, 8'd8}:  u.cmd = CMD_CLR_I;
            {3'd1, 8'd9}:  begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd1; end
            {3'd1, 8'd10}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_S); u.imm = 16'h0100 | 16'(eta1_q); end
            {3'd1, 8'd11}: begin u.cmd = CMD_NTT_F;   u.pa = 8'(SL_S); u.imm = 16'h8000; end
            {3'd1, 8'd12}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd9; end
            {3'd1, 8'd13}: u.cmd = CMD_CLR_I;
            {3'd1, 8'd14}: begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd4; end
            {3'd1, 8'd15}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_TH); u.imm = 16'h0100 | 16'(eta1_q); end
            {3'd1, 8'd16}: begin u.cmd = CMD_NTT_F;   u.pa = 8'(SL_TH); u.imm = 16'h8000; end
            {3'd1, 8'd17}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd14; end
            {3'd1, 8'd18}: u.cmd = CMD_CLR_I;
            {3'd1, 8'd19}: begin u.cmd = CMD_ACC_ZERO; u.pc = 7'd0; end
            {3'd1, 8'd20}: u.cmd = CMD_CLR_J;
            {3'd1, 8'd21}: begin u.cmd = CMD_SET_B;   u.pa = 8'd176; u.pb = 7'd2; end
            {3'd1, 8'd22}: begin u.cmd = CMD_SET_B;   u.pa = 8'd177; u.pb = 7'd1; end
            {3'd1, 8'd23}: begin u.cmd = CMD_SNTT;    u.pa = 8'(SL_A); end
            {3'd1, 8'd24}: begin u.cmd = CMD_PWMUL;   u.pa = 8'(SL_A); u.pb = 7'(SL_S); u.pc = 7'd0; end
            {3'd1, 8'd25}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_J); u.jtgt = 8'd21; end
            {3'd1, 8'd26}: begin u.cmd = CMD_ACC_ADD; u.pa = 8'(SL_TH); u.pc = 7'd0; u.imm = 16'h8000; end
            {3'd1, 8'd27}: begin u.cmd = CMD_ACC_TO_P; u.pa = 8'(SL_X); u.pc = 7'd0; u.imm = 16'h8000; end
            {3'd1, 8'd28}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd19; end
            {3'd1, 8'd29}: u.cmd = CMD_CLR_I;
            {3'd1, 8'd30}: begin u.cmd = CMD_SET_STR; u.imm = 16'd384; end
            {3'd1, 8'd31}: begin u.cmd = CMD_SET_DST; u.pa = 8'd1; u.imm = 16'd0; end
            {3'd1, 8'd32}: begin u.cmd = CMD_ENC;     u.pa = 8'(SL_X); u.pb = 7'(ENC_OUT); u.imm = 16'h010C; end
            {3'd1, 8'd33}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd31; end
            {3'd1, 8'd34}: u.cmd = CMD_CLR_I;
            {3'd1, 8'd35}: begin u.cmd = CMD_SET_DST; u.pa = 8'd3; u.imm = 16'd0; end
            {3'd1, 8'd36}: begin u.cmd = CMD_ENC;     u.pa = 8'(SL_S); u.pb = 7'(ENC_OUT); u.imm = 16'h010C; end
            {3'd1, 8'd37}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd35; end
            {3'd1, 8'd38}: begin u.cmd = CMD_SET_BO;  u.pa = 8'd1; u.imm = 16'd0; end
            {3'd1, 8'd39}: begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd1, 8'd40}: begin u.cmd = CMD_ST_SCR_O; u.pa = 8'(SC_G1); end
            {3'd1, 8'd41}: begin u.cmd = CMD_SET_A;   u.pa = 8'd0; u.imm = 16'd0; end
            {3'd1, 8'd42}: begin u.cmd = CMD_SET_BO;  u.pa = 8'd2; u.imm = 16'd0; end
            {3'd1, 8'd43}: begin u.cmd = CMD_SET_L;   u.pa = 8'd1; end
            {3'd1, 8'd44}: u.cmd = CMD_CP_OO;
            {3'd1, 8'd45}: begin u.cmd = CMD_H_EK;    u.pb = 7'd1; end
            {3'd1, 8'd46}: begin u.cmd = CMD_SET_BO;  u.pa = 8'd4; u.imm = 16'd0; end
            {3'd1, 8'd47}: begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd1, 8'd48}: begin u.cmd = CMD_ST_SCR_O; u.pa = 8'(SC_G2); end
            {3'd1, 8'd49}: begin u.cmd = CMD_SET_A;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd1, 8'd50}: begin u.cmd = CMD_SET_BO;  u.pa = 8'd5; u.imm = 16'd0; end
            {3'd1, 8'd51}: begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd1, 8'd52}: u.cmd = CMD_CP_IO;
            {3'd1, 8'd53}: u.cmd = CMD_END;

            // ============================== ENCAPS（57 条）
            {3'd2, 8'd0}:  begin u.cmd = CMD_H_EK;    u.pb = 7'd0; end
            {3'd2, 8'd1}:  begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd2, 8'd2}:  begin u.cmd = CMD_SET_A;   u.pa = 8'd2; u.imm = 16'd0; end
            {3'd2, 8'd3}:  begin u.cmd = CMD_CP_I_SCR; u.pb = 7'(SC_G1); end
            {3'd2, 8'd4}:  u.cmd = CMD_H_GM;
            {3'd2, 8'd5}:  begin u.cmd = CMD_CP_SS;   u.pa = 8'd4; u.pb = 7'd8; u.imm = 16'd4; end
            {3'd2, 8'd6}:  begin u.cmd = CMD_SET_A;   u.pa = 8'd1; u.imm = 16'd0; end
            {3'd2, 8'd7}:  begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd2, 8'd8}:  begin u.cmd = CMD_CP_I_SCR; u.pb = 7'(SC_RHO); end
            {3'd2, 8'd9}:  u.cmd = CMD_CLR_I;
            {3'd2, 8'd10}: begin u.cmd = CMD_SET_DECS32; u.imm = 16'd12; end
            {3'd2, 8'd11}: begin u.cmd = CMD_SET_DEC; u.pa = 8'd1; u.imm = 16'd0; end
            {3'd2, 8'd12}: begin u.cmd = CMD_DEC;     u.pa = 8'(SL_TH); u.imm = 16'h810C; end
            {3'd2, 8'd13}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd11; end
            {3'd2, 8'd14}: u.cmd = CMD_CLR_I;
            {3'd2, 8'd15}: begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd1; end
            {3'd2, 8'd16}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_S); u.imm = 16'h0100 | 16'(eta1_q); end
            {3'd2, 8'd17}: begin u.cmd = CMD_NTT_F;   u.pa = 8'(SL_S); u.imm = 16'h8000; end
            {3'd2, 8'd18}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd15; end
            {3'd2, 8'd19}: u.cmd = CMD_CLR_I;
            {3'd2, 8'd20}: begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd4; end
            {3'd2, 8'd21}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_E1); u.imm = 16'h0100 | 16'(eta2_q); end
            {3'd2, 8'd22}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd20; end
            {3'd2, 8'd23}: begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd5; end
            {3'd2, 8'd24}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_E2); u.imm = 16'(eta2_q); end
            {3'd2, 8'd25}: u.cmd = CMD_CLR_I;
            {3'd2, 8'd26}: begin u.cmd = CMD_ACC_ZERO; u.pc = 7'd0; end
            {3'd2, 8'd27}: u.cmd = CMD_CLR_J;
            {3'd2, 8'd28}: begin u.cmd = CMD_SET_B;   u.pa = 8'd176; u.pb = 7'd1; end
            {3'd2, 8'd29}: begin u.cmd = CMD_SET_B;   u.pa = 8'd177; u.pb = 7'd2; end
            {3'd2, 8'd30}: begin u.cmd = CMD_SNTT;    u.pa = 8'(SL_A); end
            {3'd2, 8'd31}: begin u.cmd = CMD_PWMUL;   u.pa = 8'(SL_A); u.pb = 7'(SL_S); u.pc = 7'd0; end
            {3'd2, 8'd32}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_J); u.jtgt = 8'd28; end
            {3'd2, 8'd33}: begin u.cmd = CMD_ACC_TO_P; u.pa = 8'(SL_X); u.pc = 7'd0; u.imm = 16'h8000; end
            {3'd2, 8'd34}: begin u.cmd = CMD_NTT_I;   u.pa = 8'(SL_X); u.imm = 16'h8000; end
            {3'd2, 8'd35}: begin u.cmd = CMD_P_ADD;   u.pa = 8'(SL_X); u.pb = 7'(SL_E1); u.pc = 7'(SL_X); u.imm = 16'h8000; end
            {3'd2, 8'd36}: begin u.cmd = CMD_SET_STRD; u.imm = 16'h000F; end
            {3'd2, 8'd37}: begin u.cmd = CMD_SET_DST; u.pa = 8'd1; u.imm = 16'd0; end
            {3'd2, 8'd38}: begin u.cmd = CMD_ENC;     u.pa = 8'(SL_X); u.pb = 7'(ENC_OUT); u.imm = 16'h011F; end
            {3'd2, 8'd39}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd26; end
            {3'd2, 8'd40}: begin u.cmd = CMD_ACC_ZERO; u.pc = 7'd4; end
            {3'd2, 8'd41}: u.cmd = CMD_CLR_J;
            {3'd2, 8'd42}: begin u.cmd = CMD_PWMUL;   u.pa = 8'(SL_TH); u.pb = 7'(SL_S); u.pc = 7'd4; end
            {3'd2, 8'd43}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_J); u.jtgt = 8'd42; end
            {3'd2, 8'd44}: begin u.cmd = CMD_ACC_TO_P; u.pa = 8'(SL_V); u.pc = 7'd4; end
            {3'd2, 8'd45}: begin u.cmd = CMD_NTT_I;   u.pa = 8'(SL_V); end
            {3'd2, 8'd46}: begin u.cmd = CMD_SET_DEC; u.pa = 8'd6; u.imm = 16'd0; end
            {3'd2, 8'd47}: begin u.cmd = CMD_DEC;     u.pa = 8'(SL_MU); u.imm = 16'h0011; end
            {3'd2, 8'd48}: begin u.cmd = CMD_P_ADD;   u.pa = 8'(SL_V); u.pb = 7'(SL_E2); u.pc = 7'(SL_V); end
            {3'd2, 8'd49}: begin u.cmd = CMD_P_ADD;   u.pa = 8'(SL_V); u.pb = 7'(SL_MU); u.pc = 7'(SL_V); end
            {3'd2, 8'd50}: begin u.cmd = CMD_SET_STRD; u.imm = 16'h000E; end
            {3'd2, 8'd51}: begin u.cmd = CMD_SET_DST; u.pa = 8'd4; u.imm = 16'd0; end
            {3'd2, 8'd52}: begin u.cmd = CMD_ENC;     u.pa = 8'(SL_V); u.pb = 7'(ENC_OUT); u.imm = 16'h001E; end
            {3'd2, 8'd53}: begin u.cmd = CMD_SET_BO;  u.pa = 8'd7; u.imm = 16'd0; end
            {3'd2, 8'd54}: begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd2, 8'd55}: begin u.cmd = CMD_ST_SCR_O; u.pa = 8'(SC_G1); end
            {3'd2, 8'd56}: u.cmd = CMD_END;

            // ============================== DECAPS（81 条）
            {3'd3, 8'd0}:  u.cmd = CMD_CLR_I;
            {3'd3, 8'd1}:  begin u.cmd = CMD_SET_DECS32; u.imm = 16'h000F; end
            {3'd3, 8'd2}:  begin u.cmd = CMD_SET_DEC; u.pa = 8'd3; u.imm = 16'd0; end
            {3'd3, 8'd3}:  begin u.cmd = CMD_DEC;     u.pa = 8'(SL_X); u.imm = 16'h811F; end
            {3'd3, 8'd4}:  begin u.cmd = CMD_NTT_F;   u.pa = 8'(SL_X); u.imm = 16'h8000; end
            {3'd3, 8'd5}:  begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd2; end
            {3'd3, 8'd6}:  begin u.cmd = CMD_SET_DEC; u.pa = 8'd4; u.imm = 16'd0; end
            {3'd3, 8'd7}:  begin u.cmd = CMD_DEC;     u.pa = 8'(SL_V); u.imm = 16'h001E; end
            {3'd3, 8'd8}:  u.cmd = CMD_CLR_I;
            {3'd3, 8'd9}:  begin u.cmd = CMD_SET_DECS32; u.imm = 16'd12; end
            {3'd3, 8'd10}: begin u.cmd = CMD_SET_DEC; u.pa = 8'd1; u.imm = 16'd0; end
            {3'd3, 8'd11}: begin u.cmd = CMD_DEC;     u.pa = 8'(SL_S); u.imm = 16'h810C; end
            {3'd3, 8'd12}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd10; end
            {3'd3, 8'd13}: begin u.cmd = CMD_ACC_ZERO; u.pc = 7'd0; end
            {3'd3, 8'd14}: u.cmd = CMD_CLR_J;
            {3'd3, 8'd15}: begin u.cmd = CMD_PWMUL;   u.pa = 8'(SL_S); u.pb = 7'(SL_X); u.pc = 7'd0; end
            {3'd3, 8'd16}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_J); u.jtgt = 8'd15; end
            {3'd3, 8'd17}: begin u.cmd = CMD_ACC_TO_P; u.pa = 8'(SL_MU); u.pc = 7'd0; end
            {3'd3, 8'd18}: begin u.cmd = CMD_NTT_I;   u.pa = 8'(SL_MU); end
            {3'd3, 8'd19}: begin u.cmd = CMD_P_SUB;   u.pa = 8'(SL_V); u.pb = 7'(SL_MU); u.pc = 7'(SL_MU); end
            {3'd3, 8'd20}: begin u.cmd = CMD_CMP1;    u.pa = 8'(SL_MU); u.pc = 7'(SL_MU); end
            {3'd3, 8'd21}: begin u.cmd = CMD_ENC;     u.pa = 8'(SL_MU); u.pb = 7'(ENC_SCR); u.pc = 7'(SC_MP); u.imm = 16'h0001; end
            {3'd3, 8'd22}: begin u.cmd = CMD_SET_A;   u.pa = 8'd4; u.imm = 16'd0; end
            {3'd3, 8'd23}: begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd3, 8'd24}: begin u.cmd = CMD_CP_I_SCR; u.pb = 7'(SC_G2); end
            {3'd3, 8'd25}: begin u.cmd = CMD_H_GM;    u.pa = 8'(SC_MP * 8); u.pb = 7'(SC_G2 * 8); u.imm = 16'h0001; end
            {3'd3, 8'd26}: begin u.cmd = CMD_CP_SS;   u.pa = 8'd4; u.pb = 7'd8; u.imm = 16'd4; end
            {3'd3, 8'd27}: begin u.cmd = CMD_SET_A;   u.pa = 8'd8; u.imm = 16'd0; end
            {3'd3, 8'd28}: begin u.cmd = CMD_SET_L;   u.pa = 8'd0; u.imm = 16'd32; end
            {3'd3, 8'd29}: begin u.cmd = CMD_CP_I_SCR; u.pb = 7'(SC_RHO); end
            {3'd3, 8'd30}: u.cmd = CMD_CLR_I;
            {3'd3, 8'd31}: begin u.cmd = CMD_SET_DECS32; u.imm = 16'd12; end
            {3'd3, 8'd32}: begin u.cmd = CMD_SET_DEC; u.pa = 8'd5; u.imm = 16'd0; end
            {3'd3, 8'd33}: begin u.cmd = CMD_DEC;     u.pa = 8'(SL_TH); u.imm = 16'h810C; end
            {3'd3, 8'd34}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd32; end
            {3'd3, 8'd35}: u.cmd = CMD_CLR_I;
            {3'd3, 8'd36}: begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd1; end
            {3'd3, 8'd37}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_S); u.imm = 16'h0100 | 16'(eta1_q); end
            {3'd3, 8'd38}: begin u.cmd = CMD_NTT_F;   u.pa = 8'(SL_S); u.imm = 16'h8000; end
            {3'd3, 8'd39}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd36; end
            {3'd3, 8'd40}: u.cmd = CMD_CLR_I;
            {3'd3, 8'd41}: begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd4; end
            {3'd3, 8'd42}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_E1); u.imm = 16'h0100 | 16'(eta2_q); end
            {3'd3, 8'd43}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd41; end
            {3'd3, 8'd44}: begin u.cmd = CMD_SET_B;   u.pa = 8'd96; u.pb = 7'd5; end
            {3'd3, 8'd45}: begin u.cmd = CMD_CBD;     u.pa = 8'(SL_E2); u.imm = 16'(eta2_q); end
            {3'd3, 8'd46}: begin u.cmd = CMD_DEC;     u.pa = 8'(SL_MU); u.pb = 7'd1; u.pc = 7'(SC_MP); u.imm = 16'h0011; end
            {3'd3, 8'd47}: u.cmd = CMD_CLR_I;
            {3'd3, 8'd48}: begin u.cmd = CMD_ACC_ZERO; u.pc = 7'd0; end
            {3'd3, 8'd49}: u.cmd = CMD_CLR_J;
            {3'd3, 8'd50}: begin u.cmd = CMD_SET_B;   u.pa = 8'd176; u.pb = 7'd1; end
            {3'd3, 8'd51}: begin u.cmd = CMD_SET_B;   u.pa = 8'd177; u.pb = 7'd2; end
            {3'd3, 8'd52}: begin u.cmd = CMD_SNTT;    u.pa = 8'(SL_A); end
            {3'd3, 8'd53}: begin u.cmd = CMD_PWMUL;   u.pa = 8'(SL_A); u.pb = 7'(SL_S); u.pc = 7'd0; end
            {3'd3, 8'd54}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_J); u.jtgt = 8'd50; end
            {3'd3, 8'd55}: begin u.cmd = CMD_ACC_TO_P; u.pa = 8'(SL_X); u.pc = 7'd0; u.imm = 16'h8000; end
            {3'd3, 8'd56}: begin u.cmd = CMD_NTT_I;   u.pa = 8'(SL_X); u.imm = 16'h8000; end
            {3'd3, 8'd57}: begin u.cmd = CMD_P_ADD;   u.pa = 8'(SL_X); u.pb = 7'(SL_E1); u.pc = 7'(SL_X); u.imm = 16'h8000; end
            {3'd3, 8'd58}: begin u.cmd = CMD_SET_STRD; u.imm = 16'h000F; end
            {3'd3, 8'd59}: begin u.cmd = CMD_SET_DST; u.pa = 8'd1; u.imm = 16'd0; end
            {3'd3, 8'd60}: begin u.cmd = CMD_ENC;     u.pa = 8'(SL_X); u.pb = 7'(ENC_OUT); u.imm = 16'h011F; end
            {3'd3, 8'd61}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_I); u.jtgt = 8'd48; end
            {3'd3, 8'd62}: begin u.cmd = CMD_ACC_ZERO; u.pc = 7'd4; end
            {3'd3, 8'd63}: u.cmd = CMD_CLR_J;
            {3'd3, 8'd64}: begin u.cmd = CMD_PWMUL;   u.pa = 8'(SL_TH); u.pb = 7'(SL_S); u.pc = 7'd4; end
            {3'd3, 8'd65}: begin u.cmd = CMD_BR;      u.imm = 16'(BR_J); u.jtgt = 8'd64; end
            {3'd3, 8'd66}: begin u.cmd = CMD_ACC_TO_P; u.pa = 8'(SL_V); u.pc = 7'd4; end
            {3'd3, 8'd67}: begin u.cmd = CMD_NTT_I;   u.pa = 8'(SL_V); end
            {3'd3, 8'd68}: begin u.cmd = CMD_P_ADD;   u.pa = 8'(SL_V); u.pb = 7'(SL_E2); u.pc = 7'(SL_V); end
            {3'd3, 8'd69}: begin u.cmd = CMD_P_ADD;   u.pa = 8'(SL_V); u.pb = 7'(SL_MU); u.pc = 7'(SL_V); end
            {3'd3, 8'd70}: begin u.cmd = CMD_SET_STRD; u.imm = 16'h000E; end
            {3'd3, 8'd71}: begin u.cmd = CMD_SET_DST; u.pa = 8'd4; u.imm = 16'd0; end
            {3'd3, 8'd72}: begin u.cmd = CMD_ENC;     u.pa = 8'(SL_V); u.pb = 7'(ENC_OUT); u.imm = 16'h001E; end
            {3'd3, 8'd73}: u.cmd = CMD_H_J;
            {3'd3, 8'd74}: u.cmd = CMD_CLR_DIFF;
            {3'd3, 8'd75}: begin u.cmd = CMD_SET_A;   u.pa = 8'd0; u.imm = 16'd0; end
            {3'd3, 8'd76}: begin u.cmd = CMD_SET_BO;  u.pa = 8'd6; u.imm = 16'd0; end
            {3'd3, 8'd77}: begin u.cmd = CMD_SET_L;   u.pa = 8'd2; end
            {3'd3, 8'd78}: u.cmd = CMD_CP_DIFF;
            {3'd3, 8'd79}: u.cmd = CMD_SEL_KEY;
            {3'd3, 8'd80}: u.cmd = CMD_END;

            default: u.cmd = CMD_END;
        endcase
    end

    // ---------------------------------------------------------------- 立即数里的运行时 d
    logic [3:0] imm_d;
    always_comb begin
        if (u.imm[3:0] == D_RUNTIME_U)      imm_d = du_q;
        else if (u.imm[3:0] == D_RUNTIME_V) imm_d = dv_q;
        else                                imm_d = u.imm[3:0];
    end

    // ================================================================ 定序器
    typedef enum logic [2:0] { SQ_IDLE = 3'd0, SQ_EXEC = 3'd1, SQ_WAIT = 3'd2, SQ_DONE = 3'd3 } sq_t;
    sq_t        seq_q;
    logic [2:0] i_q, j_q;
    logic [31:0] cyc_q;
    logic        busy_q;
    logic [7:0]  err_q;

    logic [15:0] off_a_q, off_b_q, len_q;
    logic [15:0] dst_q, stride_q;
    logic [15:0] dec_off_q, dec_str_q;
    logic [63:0] diff_q;

    // 各 SET 源值
    logic [15:0] v_a, v_bo, v_dst, v_dec, v_len;
    logic [7:0]  v_b;

    // 输入字节偏移模式（SET_A；DEC 的 SET_DEC 另有一套，见 v_dec）
    //   0 imm · 1 k384 · 2 ek · 3 ek+k384 · 4 k768+32 · 5 k768+64 · 6 dk(长度=IN 里 c 的起点) · 7 ct
    //   8 2·k384（decaps 时 dk 里 ek 的 ρ：dk = dk_pke‖ek‖H(ek)‖z，ek 从 384k 起，ρ 在 768k）
    // 都是「IN 缓冲里的绝对字节偏移」：keygen 的 IN = d‖z、encaps 的 IN = ek‖m、decaps 的 IN = dk‖c。
    // 模式号取 pa[3:0]（8 要用到第 4 位）；现有微码的模式号都 ≤ 7，不受影响。
    always_comb begin
        unique case (u.pa[3:0])
            4'd1:    v_a = 16'(u.imm + k384_q);
            4'd2:    v_a = 16'(u.imm + ek_q);
            4'd3:    v_a = 16'(u.imm + ek_q + k384_q);
            4'd4:    v_a = 16'(u.imm + k768_32_q);
            4'd5:    v_a = 16'(u.imm + k768_64_q);
            4'd6:    v_a = 16'(u.imm + dk_q);
            4'd7:    v_a = 16'(u.imm + ct_q);
            4'd8:    v_a = 16'(u.imm + k384_q + k384_q);
            default: v_a = u.imm;
        endcase
    end

    // 输出字节偏移模式（SET_BO）：OUT 是另一个缓冲，偏移基址和 SET_A 不同，必须分开算。
    // keygen 的 OUT = ek‖dk、encaps 的 OUT = c‖K、decaps 的 OUT = K(32)。
    //   0 imm · 1 k384（ek 里的 ρ） · 2 ek+k384（dk 里拷进去的 ek） ·
    //   3 ek · 4 ek+k768+32（dk 里的 H(ek)） · 5 ek+k768+64（dk 里的 z） · 6 dk · 7 ct（encaps 的 K）
    always_comb begin
        unique case (u.pa[2:0])
            3'd1:    v_bo = 16'(u.imm + k384_q);
            3'd2:    v_bo = 16'(u.imm + ek_q + k384_q);
            3'd3:    v_bo = 16'(u.imm + ek_q);
            3'd4:    v_bo = 16'(u.imm + ek_q + k768_32_q);
            3'd5:    v_bo = 16'(u.imm + ek_q + k768_64_q);
            3'd6:    v_bo = 16'(u.imm + dk_q);
            3'd7:    v_bo = 16'(u.imm + ct_q);
            default: v_bo = u.imm;
        endcase
    end

    // 输出目标偏移（ENC）
    //   0 i·stride（keygen 的 t̂、encaps 的 c1）· 1 k·stride ·
    //   2 ek+i·stride（keygen 的 dk_pke）· 3 ek+k·stride ·
    //   4 ct−stride（encaps 的 c2：密文尾部一个多项式，stride 已设成 32·dv）
    always_comb begin
        unique case (u.pa[2:0])
            3'd0:    v_dst = u.imm;
            3'd1:    v_dst = 16'(u.imm + 16'(i_q) * stride_q);
            3'd2:    v_dst = 16'(u.imm + 16'(k_q) * stride_q);
            3'd3:    v_dst = 16'(ek_q + 16'(i_q) * stride_q);
            3'd4:    v_dst = 16'(ct_q - stride_q);
            default: v_dst = u.imm;
        endcase
    end

    // 解码源偏移（DEC）。stride 是 dec_str_q，索引要么是 i（一个多项式向量）要么是 k（尾部单个多项式）。
    //   0 imm · 1 i·stride（dk_pke 的 ŝ、encaps 的 t̂）· 2 k·stride ·
    //   3 dk+i·stride（decaps 的 c1）· 4 dk+k·stride（decaps 的 c2）·
    //   5 k384+i·stride（decaps 的 t̂，在 dk 里的 ek 段）· 6 ek+imm（encaps 的 m，紧跟 ek）·
    //   7 ek+k·stride
    // 注意 6 不能带 i：encaps 到这里时 i 已经停在 k−1（矩阵循环结束不归零），
    // 再乘 stride 会指到 ek 的最后一个 12 位多项式，不是 m。
    always_comb begin
        unique case (u.pa[2:0])
            3'd1:    v_dec = 16'(u.imm + 16'(i_q) * dec_str_q);
            3'd2:    v_dec = 16'(u.imm + 16'(k_q) * dec_str_q);
            3'd3:    v_dec = 16'(dk_q + 16'(i_q) * dec_str_q);
            3'd4:    v_dec = 16'(dk_q + 16'(k_q) * dec_str_q);
            3'd5:    v_dec = 16'(k384_q + 16'(i_q) * dec_str_q);
            3'd6:    v_dec = 16'(ek_q + u.imm);
            3'd7:    v_dec = 16'(ek_q + 16'(k_q) * dec_str_q);
            default: v_dec = u.imm;
        endcase
    end

    always_comb begin
        unique case (u.pa[1:0])
            2'd1:    v_len = ek_q;
            2'd2:    v_len = ct_q;
            2'd3:    v_len = dk_q;
            default: v_len = u.imm;
        endcase
    end

    // 暂存区单字节写的数据（SET_B）
    always_comb begin
        unique case (u.pb[2:0])
            3'd1:    v_b = 8'(u.imm[7:0] + 8'(i_q));
            3'd2:    v_b = 8'(u.imm[7:0] + 8'(j_q));
            3'd3:    v_b = 8'(k_q);
            3'd4:    v_b = 8'(k_q) + 8'(i_q);
            3'd5:    v_b = 8'(k_q) << 1;
            default: v_b = u.imm[7:0];
        endcase
    end

    // ================================================================ NTT 引擎
    typedef enum logic [2:0] { NT_IDLE=3'd0, NT_LD=3'd1, NT_ST=3'd2, NT_WAIT=3'd3,
                               NT_DONE=3'd4 } nt_t;
    nt_t        nt_st;
    logic [6:0] nt_c;
    logic [4:0] nt_slot_q;
    logic       nt_inv_q;
    logic       nt_done_q;

    wire nt_ld_rd  = (nt_st == NT_LD) && (nt_c < 7'd64);
    wire nt_ld_use = (nt_st == NT_LD) && (nt_c != 7'd0) && (nt_c <= 7'd64);

    always_ff @(posedge clk) begin
        if (rst) begin
            nt_st <= NT_IDLE; nt_c <= '0; nt_slot_q <= '0; nt_inv_q <= 1'b0; nt_done_q <= 1'b0;
        end else begin
            nt_done_q <= (nt_st == NT_DONE);
            unique case (nt_st)
                NT_IDLE: if ((seq_q == SQ_EXEC) && ((u.cmd == CMD_NTT_F) || (u.cmd == CMD_NTT_I))) begin
                    nt_st     <= NT_LD;
                    nt_c      <= '0;
                    nt_slot_q <= 5'(u.pa[4:0] + (u.imm[15] ? {2'b0, i_q} : 5'd0));
                    nt_inv_q  <= (u.cmd == CMD_NTT_I);
                end
                NT_LD:   nt_c <= nt_c + 7'd1;
                NT_ST:   nt_st <= NT_WAIT;
                // lattice_ntt 的 done 和最后一个卸载拍（out_offset = 63）同一拍：卸载数据由
                // ntt_out_valid 直接驱动写口，NT_WAIT 期间 64 拍全部写完，done 后即可收尾。
                NT_WAIT: if (ntt_done) nt_st <= NT_DONE;
                NT_DONE: nt_st <= NT_IDLE;
                default: nt_st <= NT_IDLE;
            endcase
            // 装载 65 拍：c = 0 发起行 0 的读，c = 1..64 用上一拍的数据
            if (nt_st == NT_LD && nt_c == 7'd65) nt_st <= NT_ST;
        end
    end

    assign ntt_load_valid  = nt_ld_use;
    assign ntt_load_offset = 6'(nt_c - 7'd1);
    assign ntt_load_data   = pr_rd_data[0];
    assign ntt_start       = (nt_st == NT_ST);
    assign ntt_inverse     = nt_inv_q;
    assign ntt_layers      = 4'd7;
    assign ntt_do_scale    = nt_inv_q;
    assign ntt_center      = 1'b0;

    // ================================================================ 点乘 / 累加引擎（流水化，2026-12-22）
    // 原来一行在同一拍里做完「读 pram/aram → 8 个 mulq（含 24 位取模）→ 累加 → 写 aram」，
    // mlkem_controller OOC 时序 −10.7 ns。现在拆成固定延迟的 11 级流水，每拍仍处理一行（64 拍发完）：
    //   S1 收 BRAM 数据 → S2 乘积 + γ → S3 Barrett 估值 → S4 减 e·q → S5 折叠 → S6 γ 乘
    //   → S7 Barrett 估值 → S8 减 ge·q + c1 → S9 折叠 → S10 c0 → S11 加 acc 输出。
    // 流水末级寄存器直接驱动 aram / pram 写口（写口优先级不变）。PWO_ADD / PWO_TO_P / PWO_ZERO
    // 也走同一条流水（中间乘法结果不用），指令周期 = 64 拍发射 + 流水排空（约 13 拍）。
    typedef enum logic [2:0] { PW_IDLE=3'd0, PW_RUN=3'd1, PW_DRAIN=3'd2, PW_DONE=3'd3 } pw_t;
    pw_t        pw_st;
    logic [6:0] pw_c;
    logic [4:0] pw_a_q, pw_b_q;
    logic [2:0] pw_d_q;
    logic [4:0] pw_pslot_q;
    logic [2:0] pw_op_q;
    logic       pw_done_q;

    localparam logic [2:0] PWO_MUL = 3'd0, PWO_ZERO = 3'd1, PWO_ADD = 3'd2, PWO_TO_P = 3'd3;

    logic        pw_ow_v;
    logic [5:0]  pw_ow_row;
    logic [2:0]  pw_ow_op;
    logic [47:0] pw_ow_data;

    wire pw_issue = (pw_st == PW_RUN) && (pw_c < 7'd64);
    wire pw_rd_a  = pw_issue && ((pw_op_q == PWO_MUL) || (pw_op_q == PWO_ADD));
    wire pw_rd_b  = pw_issue && (pw_op_q == PWO_MUL);
    wire pw_rd_c  = pw_issue && ((pw_op_q == PWO_MUL) || (pw_op_q == PWO_ADD) || (pw_op_q == PWO_TO_P));
    wire pw_wr_p  = pw_ow_v && (pw_ow_op == PWO_TO_P);
    wire pw_wr_a  = pw_ow_v && (pw_ow_op != PWO_TO_P);

    // 发射延迟一拍：列 c 的读地址在 pw_c=c 拍给出，数据下一拍到
    logic       pw_rd_d;
    logic [5:0] pw_row_d;
    logic [2:0] pw_op_d;

    // ---- S1：收 BRAM 数据
    logic        v1;
    logic [5:0]  row1;
    logic [2:0]  op1;
    logic [3:0][11:0] a1, b1;
    logic [47:0] res1;

    // ---- S2：乘积 / γ / ADD 求和
    logic        v2;
    logic [5:0]  row2;
    logic [2:0]  op2;
    logic [1:0][23:0] p00_2, p11_2, p01_2, p10_2;
    logic [1:0][11:0] g2;
    logic [47:0] res2;

    // ---- S3：Barrett 估值
    logic        v3;
    logic [5:0]  row3;
    logic [2:0]  op3;
    logic [1:0][23:0] p00_3, p11_3, p01_3, p10_3;
    logic [1:0][12:0] e00_3, e11_3, e01_3, e10_3;
    logic [1:0][11:0] g3;
    logic [47:0] res3;

    // ---- S4：减 e·q
    logic        v4;
    logic [5:0]  row4;
    logic [2:0]  op4;
    logic [1:0][23:0] r00_4, r11_4, r01_4, r10_4;
    logic [1:0][11:0] g4;
    logic [47:0] res4;

    // ---- S5：折叠回 [0, q)
    logic        v5;
    logic [5:0]  row5;
    logic [2:0]  op5;
    logic [1:0][11:0] c00_5, c11_5, c01_5, c10_5, g5;
    logic [47:0] res5;

    // ---- S6：a1b1·γ
    logic        v6;
    logic [5:0]  row6;
    logic [2:0]  op6;
    logic [1:0][23:0] gp_6;
    logic [1:0][11:0] c00_6, c01_6, c10_6;
    logic [47:0] res6;

    // ---- S7：第二遍 Barrett 估值
    logic        v7;
    logic [5:0]  row7;
    logic [2:0]  op7;
    logic [1:0][23:0] gp_7;
    logic [1:0][12:0] ge_7;
    logic [1:0][11:0] c00_7, c01_7, c10_7;
    logic [47:0] res7;

    // ---- S8：减 ge·q，c1 相加
    logic        v8;
    logic [5:0]  row8;
    logic [2:0]  op8;
    logic [1:0][23:0] gs_8;
    logic [1:0][11:0] c1_8, c00_8;
    logic [47:0] res8;

    // ---- S9：折叠 γ 乘积
    logic        v9;
    logic [5:0]  row9;
    logic [2:0]  op9;
    logic [1:0][11:0] gv_9, c1_9, c00_9;
    logic [47:0] res9;

    // ---- S10：c0 = c00 + gv
    logic        v10;
    logic [5:0]  row10;
    logic [2:0]  op10;
    logic [1:0][11:0] c0_10, c1_10;
    logic [47:0] res10;

    logic [47:0] pw_final;
    always_comb begin
        // 系数布局：[11:0]=coeff0、[23:12]=coeff1、[35:24]=coeff2、[47:36]=coeff3
        // 两对分别是 (coeff0, coeff1) 和 (coeff2, coeff3)：c0 在偶数位、c1 在奇数位
        if (op10 == PWO_MUL)
            pw_final = {addq(res10[47:36], c1_10[1]), addq(res10[35:24], c0_10[1]),
                        addq(res10[23:12], c1_10[0]), addq(res10[11:0],  c0_10[0])};
        else
            pw_final = res10;              // ADD 的和 / TO_P 的累加器值 / ZERO 的 0
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            pw_st <= PW_IDLE; pw_c <= '0; pw_a_q <= '0; pw_b_q <= '0; pw_d_q <= '0;
            pw_pslot_q <= '0; pw_op_q <= PWO_MUL; pw_done_q <= 1'b0;
            pw_rd_d <= 1'b0; pw_row_d <= '0; pw_op_d <= '0;
            pw_ow_v <= 1'b0; pw_ow_row <= '0; pw_ow_op <= '0; pw_ow_data <= '0;
            v1<=1'b0; v2<=1'b0; v3<=1'b0; v4<=1'b0; v5<=1'b0;
            v6<=1'b0; v7<=1'b0; v8<=1'b0; v9<=1'b0; v10<=1'b0;
            row1<='0; row2<='0; row3<='0; row4<='0; row5<='0;
            row6<='0; row7<='0; row8<='0; row9<='0; row10<='0;
            op1<=PWO_MUL; op2<=PWO_MUL; op3<=PWO_MUL; op4<=PWO_MUL; op5<=PWO_MUL;
            op6<=PWO_MUL; op7<=PWO_MUL; op8<=PWO_MUL; op9<=PWO_MUL; op10<=PWO_MUL;
            a1<='0; b1<='0; res1<='0; res2<='0; res3<='0; res4<='0; res5<='0;
            res6<='0; res7<='0; res8<='0; res9<='0; res10<='0;
        end else begin
            pw_done_q <= 1'b0;

            // 发射延迟一拍 + 流水 valid 链
            pw_rd_d  <= pw_issue;
            pw_row_d <= pw_c[5:0];
            pw_op_d  <= pw_op_q;
            v1 <= pw_rd_d; v2 <= v1; v3 <= v2; v4 <= v3; v5 <= v4;
            v6 <= v5; v7 <= v6; v8 <= v7; v9 <= v8; v10 <= v9;

            // ---- S1
            a1   <= pr_rd_data[0];
            b1   <= pr_rd_data[1];
            res1 <= ac_rd_data;
            row1 <= pw_row_d; op1 <= pw_op_d;

            // ---- S2
            for (int pr = 0; pr < 2; pr++) begin
                p00_2[pr] <= 24'(a1[2*pr])   * 24'(b1[2*pr]);
                p11_2[pr] <= 24'(a1[2*pr+1]) * 24'(b1[2*pr+1]);
                p01_2[pr] <= 24'(a1[2*pr])   * 24'(b1[2*pr+1]);
                p10_2[pr] <= 24'(a1[2*pr+1]) * 24'(b1[2*pr]);
            end
            g2[0] <= gam({row1, 1'b0});
            g2[1] <= gam({row1, 1'b1});
            row2 <= row1; op2 <= op1;
            unique case (op1)
                PWO_MUL, PWO_TO_P: res2 <= res1;   // 累加器值跟着流水走
                PWO_ADD: res2 <= {addq(res1[47:36], a1[3]),
                                  addq(res1[35:24], a1[2]),
                                  addq(res1[23:12], a1[1]),
                                  addq(res1[11:0],  a1[0])};
                default: res2 <= 48'd0;            // PWO_ZERO
            endcase

            // ---- S3：Barrett 估值 e = (p·5039)>>24
            for (int pr = 0; pr < 2; pr++) begin
                e00_3[pr] <= 13'((48'(p00_2[pr]) * 48'(5039)) >> 24);
                e11_3[pr] <= 13'((48'(p11_2[pr]) * 48'(5039)) >> 24);
                e01_3[pr] <= 13'((48'(p01_2[pr]) * 48'(5039)) >> 24);
                e10_3[pr] <= 13'((48'(p10_2[pr]) * 48'(5039)) >> 24);
            end
            p00_3 <= p00_2; p11_3 <= p11_2; p01_3 <= p01_2; p10_3 <= p10_2;
            g3 <= g2; res3 <= res2; row3 <= row2; op3 <= op2;

            // ---- S4：r = p − e·q
            for (int pr = 0; pr < 2; pr++) begin
                r00_4[pr] <= p00_3[pr] - pw_eq(e00_3[pr]);
                r11_4[pr] <= p11_3[pr] - pw_eq(e11_3[pr]);
                r01_4[pr] <= p01_3[pr] - pw_eq(e01_3[pr]);
                r10_4[pr] <= p10_3[pr] - pw_eq(e10_3[pr]);
            end
            g4 <= g3; res4 <= res3; row4 <= row3; op4 <= op3;

            // ---- S5：折叠回 [0, q)
            for (int pr = 0; pr < 2; pr++) begin
                c00_5[pr] <= pw_fold(r00_4[pr]);
                c11_5[pr] <= pw_fold(r11_4[pr]);
                c01_5[pr] <= pw_fold(r01_4[pr]);
                c10_5[pr] <= pw_fold(r10_4[pr]);
            end
            g5 <= g4; res5 <= res4; row5 <= row4; op5 <= op4;

            // ---- S6：a1b1 约减值 × γ
            for (int pr = 0; pr < 2; pr++)
                gp_6[pr] <= 24'(c11_5[pr]) * 24'(g5[pr]);
            c00_6 <= c00_5; c01_6 <= c01_5; c10_6 <= c10_5;
            res6 <= res5; row6 <= row5; op6 <= op5;

            // ---- S7：第二遍 Barrett 估值
            for (int pr = 0; pr < 2; pr++)
                ge_7[pr] <= 13'((48'(gp_6[pr]) * 48'(5039)) >> 24);
            gp_7 <= gp_6; c00_7 <= c00_6; c01_7 <= c01_6; c10_7 <= c10_6;
            res7 <= res6; row7 <= row6; op7 <= op6;

            // ---- S8：减 ge·q；c1 = a0b1 + a1b0
            for (int pr = 0; pr < 2; pr++) begin
                gs_8[pr] <= gp_7[pr] - pw_eq(ge_7[pr]);
                c1_8[pr] <= addq(c01_7[pr], c10_7[pr]);
            end
            c00_8 <= c00_7; res8 <= res7; row8 <= row7; op8 <= op7;

            // ---- S9：折叠 γ 乘积
            for (int pr = 0; pr < 2; pr++)
                gv_9[pr] <= pw_fold(gs_8[pr]);
            c1_9 <= c1_8; c00_9 <= c00_8; res9 <= res8; row9 <= row8; op9 <= op8;

            // ---- S10：c0 = a0b0 + a1b1·γ
            for (int pr = 0; pr < 2; pr++)
                c0_10[pr] <= addq(c00_9[pr], gv_9[pr]);
            c1_10 <= c1_9; res10 <= res9; row10 <= row9; op10 <= op9;

            // ---- S11：输出寄存器，下一拍写回
            pw_ow_v    <= v10;
            pw_ow_row  <= row10;
            pw_ow_op   <= op10;
            pw_ow_data <= pw_final;

            unique case (pw_st)
                PW_IDLE: begin
                    pw_c <= '0;
                    if ((seq_q == SQ_EXEC) &&
                        ((u.cmd == CMD_PWMUL) || (u.cmd == CMD_ACC_ZERO) ||
                         (u.cmd == CMD_ACC_ADD) || (u.cmd == CMD_ACC_TO_P))) begin
                        pw_st      <= PW_RUN;
                        pw_a_q     <= 5'(u.pa[4:0] + ((u.cmd == CMD_PWMUL) ? {2'b0, j_q} : {2'b0, i_q}));
                        pw_b_q     <= 5'(u.pb[4:0] + {2'b0, j_q});
                        pw_d_q     <= 3'(u.pc[2:0]);
                        pw_pslot_q <= 5'(u.pa[4:0] + (u.imm[15] ? {2'b0, i_q} : 5'd0));
                        unique case (u.cmd)
                            CMD_PWMUL:    pw_op_q <= PWO_MUL;
                            CMD_ACC_ZERO: pw_op_q <= PWO_ZERO;
                            CMD_ACC_ADD:  pw_op_q <= PWO_ADD;
                            default:      pw_op_q <= PWO_TO_P;
                        endcase
                    end
                end
                PW_RUN: begin
                    if (pw_c == 7'd63) pw_st <= PW_DRAIN;
                    else               pw_c  <= pw_c + 7'd1;
                end
                PW_DRAIN: begin
                    if (pw_ow_v && (pw_ow_row == 6'd63)) pw_st <= PW_DONE;
                end
                PW_DONE: begin
                    pw_done_q <= 1'b1;
                    pw_st     <= PW_IDLE;
                end
                default: pw_st <= PW_IDLE;
            endcase
        end
    end

    // ================================================================ 多项式算术引擎（流水化，2026-12-22）
    // 原来看 pram 读数据 → comb 加减/比较 → 写 pram 同拍完成，BRAM → BRAM 路径长。
    // 现在：发读地址（64 拍）→ 读数据寄存一拍 → 组合运算 → 结果寄存一拍 → 写回；排空等待最后一行写回。
    typedef enum logic [2:0] { AR_IDLE=3'd0, AR_RUN=3'd1, AR_DRAIN=3'd2, AR_DONE=3'd3 } ar_t;
    ar_t        ar_st;
    logic [6:0] ar_c;
    logic [4:0] ar_a_q, ar_b_q, ar_d_q;
    logic [2:0] ar_op_q;
    logic       ar_done_q;

    localparam logic [2:0] ARO_COPY=3'd0, ARO_ADD=3'd1, ARO_SUB=3'd2, ARO_ZERO=3'd3, ARO_CMP1=3'd4;

    wire ar_issue = (ar_st == AR_RUN) && (ar_c < 7'd64);
    wire ar_rd0 = ar_issue && (ar_op_q != ARO_ZERO);
    wire ar_rd1 = ar_issue && ((ar_op_q == ARO_ADD) || (ar_op_q == ARO_SUB));

    logic        ar_rd_d;
    logic [5:0]  ar_row_d;
    logic [2:0]  ar_op_d;
    logic        ar_rv;
    logic [5:0]  ar_rrow;
    logic [2:0]  ar_rop;
    logic [47:0] ar_ra, ar_rb;
    logic        ar_ow_v;
    logic [5:0]  ar_ow_row;
    logic [47:0] ar_ow_data;

    logic [47:0] ar_out;
    always_comb begin
        unique case (ar_rop)
            ARO_ADD:  ar_out = {addq(ar_ra[47:36], ar_rb[47:36]),
                                addq(ar_ra[35:24], ar_rb[35:24]),
                                addq(ar_ra[23:12], ar_rb[23:12]),
                                addq(ar_ra[11:0],  ar_rb[11:0])};
            ARO_SUB:  ar_out = {subq(ar_ra[47:36], ar_rb[47:36]),
                                subq(ar_ra[35:24], ar_rb[35:24]),
                                subq(ar_ra[23:12], ar_rb[23:12]),
                                subq(ar_ra[11:0],  ar_rb[11:0])};
            ARO_COPY: ar_out = ar_ra;
            ARO_CMP1: ar_out = {cmp1f(ar_ra[47:36]), cmp1f(ar_ra[35:24]),
                                cmp1f(ar_ra[23:12]), cmp1f(ar_ra[11:0])};
            default:  ar_out = 48'd0;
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
            ar_done_q <= 1'b0;
            // 读地址 → 读数据 → 运算 → 写回 的四级流水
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
                    if ((seq_q == SQ_EXEC) && ((u.cmd == CMD_P_ADD) || (u.cmd == CMD_P_SUB) ||
                                               (u.cmd == CMD_P_COPY) || (u.cmd == CMD_P_ZERO) ||
                                               (u.cmd == CMD_CMP1))) begin
                        ar_st  <= AR_RUN;
                        ar_a_q <= 5'(u.pa[4:0] + (u.imm[15] ? {2'b0, i_q} : 5'd0));
                        ar_b_q <= 5'(u.pb[4:0] + (u.imm[15] ? {2'b0, i_q} : 5'd0));
                        ar_d_q <= 5'(u.pc[4:0] + (u.imm[15] ? {2'b0, i_q} : 5'd0));
                        unique case (u.cmd)
                            CMD_P_ADD:  ar_op_q <= ARO_ADD;
                            CMD_P_SUB:  ar_op_q <= ARO_SUB;
                            CMD_P_COPY: ar_op_q <= ARO_COPY;
                            CMD_P_ZERO: ar_op_q <= ARO_ZERO;
                            default:    ar_op_q <= ARO_CMP1;
                        endcase
                    end
                end
                AR_RUN: begin
                    if (ar_c == 7'd63) ar_st <= AR_DRAIN;
                    else               ar_c  <= ar_c + 7'd1;
                end
                AR_DRAIN: begin
                    if (ar_ow_v && (ar_ow_row == 6'd63)) ar_st <= AR_DONE;
                end
                AR_DONE: begin
                    ar_done_q <= 1'b1;
                    ar_st     <= AR_IDLE;
                end
                default: ar_st <= AR_IDLE;
            endcase
        end
    end

    // ================================================================ 采样引擎
    // 每 4 个系数在 rej_out_index[1:0]==3 那拍拼成一个 48 位字并寄存，下一拍写 pram（2026-12-22 时序整改：
    // 原来 rej_out_data 一条组合路径直接进 pram 写口）。
    typedef enum logic [1:0] { SM_IDLE=2'd0, SM_RUN=2'd1 } sm_t;
    sm_t         sm_st;
    logic [4:0]  sm_slot_q;
    logic        sm_done_q;
    logic [11:0] sm_w0, sm_w1, sm_w2;
    logic        sm_wr;
    logic        sm_ow_v;
    logic [4:0]  sm_ow_slot;
    logic [5:0]  sm_ow_row;
    logic [47:0] sm_ow_data;

    always_ff @(posedge clk) begin
        if (rst) begin
            sm_st <= SM_IDLE; sm_slot_q <= '0; sm_done_q <= 1'b0; sm_w0 <= '0; sm_w1 <= '0; sm_w2 <= '0;
            sm_ow_v <= 1'b0; sm_ow_slot <= '0; sm_ow_row <= '0; sm_ow_data <= '0;
        end else begin
            sm_done_q <= 1'b0;
            sm_ow_v   <= 1'b0;
            unique case (sm_st)
                SM_IDLE: begin
                    if ((seq_q == SQ_EXEC) && ((u.cmd == CMD_CBD) || (u.cmd == CMD_SNTT))) begin
                        sm_st     <= SM_RUN;
                        // CBD 在 i 循环里（imm[8]=1 时加 i）；e2 在循环外、i 停在 k−1，不能加，
                    // 否则写到 SL_E2+i（encaps 时正好是 SL_V 的槽）。SampleNTT 一律按 j 索引。
                    sm_slot_q <= 5'(u.pa[4:0] + ((u.cmd == CMD_CBD)
                                                 ? (u.imm[8] ? {2'b0, i_q} : 5'd0)
                                                 : {2'b0, j_q}));
                    end
                end
                SM_RUN: begin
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
            endcase
        end
    end

    // rej_start / rej_mode 寄存一拍：原来由微码 ROM 组合驱动 rejection_sample，pc_q → u_rej 路径长
    logic       rej_start_q;
    logic [3:0] rej_mode_q;
    always_ff @(posedge clk) begin
        if (rst) begin
            rej_start_q <= 1'b0; rej_mode_q <= 4'd0;
        end else begin
            rej_start_q <= (seq_q == SQ_EXEC) && ((u.cmd == CMD_CBD) || (u.cmd == CMD_SNTT));
            if ((seq_q == SQ_EXEC) && (u.cmd == CMD_CBD))
                rej_mode_q <= (u.imm[1:0] == 2'd3) ? 4'd1 : 4'd0;
            else if ((seq_q == SQ_EXEC) && (u.cmd == CMD_SNTT))
                rej_mode_q <= 4'd2;
        end
    end
    assign rej_start = rej_start_q;
    assign rej_mode  = rej_mode_q;
    assign sm_wr = sm_ow_v;

    // ================================================================ 编码引擎（输入寄存，2026-12-22 时序整改）
    // 原来 pram 读数据组合进 poly_encode 的压缩乘法 / 位拼接，再进 128 位累加器，控制器里 -4.36 ns。
    // 现在每次只放一笔读在途：发读 → 下一拍把 pram 读数据寄存到 enc_in_d_q → 再下一拍送 poly_encode，
    // 等 enc_in_ready 收下后才发下一行。64 行约 130 拍（原来约 66 拍），握手阶段开销可忽略。
    typedef enum logic [1:0] { EN_IDLE=2'd0, EN_INIT=2'd1, EN_RUN=2'd2 } en_t;
    en_t         en_st;
    logic [6:0]  en_row_q;
    logic [4:0]  en_slot_q;
    logic [1:0]  en_mode_q;
    logic [4:0]  en_sbase_q;
    logic [15:0] en_widx_q;
    logic        en_done_q;
    logic        en_rd_d_q;
    logic        en_v_q;
    logic [3:0][11:0] enc_in_d_q;
    logic        enc_start_q;
    logic [3:0]  enc_d_q;
    logic        enc_comp_q;

    wire en_issue = (en_st == EN_RUN) && (en_row_q < 7'd64) && !en_rd_d_q && !en_v_q;
    wire en_in_hs = enc_in_valid && enc_in_ready;

    always_ff @(posedge clk) begin
        if (rst) begin
            en_st <= EN_IDLE; en_row_q <= '0; en_slot_q <= '0; en_mode_q <= 2'd0;
            en_sbase_q <= '0; en_widx_q <= '0; en_done_q <= 1'b0;
            en_rd_d_q <= 1'b0; en_v_q <= 1'b0; enc_in_d_q <= '0;
            enc_start_q <= 1'b0; enc_d_q <= 4'd0; enc_comp_q <= 1'b0;
        end else begin
            en_done_q <= 1'b0;
            enc_start_q <= (seq_q == SQ_EXEC) && (u.cmd == CMD_ENC);
            if ((seq_q == SQ_EXEC) && (u.cmd == CMD_ENC)) begin
                enc_d_q    <= imm_d;
                enc_comp_q <= u.imm[4];
            end

            // 读数据流水：发读一拍后数据到，寄存进 enc_in_d_q
            en_rd_d_q <= (en_st == EN_INIT) || en_issue;
            if (en_rd_d_q) begin
                enc_in_d_q <= pr_rd_data[0];
                en_v_q     <= 1'b1;
            end else if (en_in_hs) begin
                en_v_q     <= 1'b0;
            end

            unique case (en_st)
                EN_IDLE: begin
                    if ((seq_q == SQ_EXEC) && (u.cmd == CMD_ENC)) begin
                        en_st     <= EN_INIT;
                        en_row_q  <= '0;
                        en_slot_q <= 5'(u.pa[4:0] + (u.imm[8] ? {2'b0, i_q} : 5'd0));
                        en_mode_q <= u.pb[1:0];
                        en_sbase_q <= u.pc[4:0];
                        en_widx_q <= '0;
                    end
                end
                EN_INIT: begin
                    en_st    <= EN_RUN;
                    en_row_q <= 7'd1;
                end
                EN_RUN: begin
                    if (en_issue) en_row_q <= en_row_q + 7'd1;
                    if (enc_out_valid && enc_out_ready) en_widx_q <= en_widx_q + 16'd1;
                    if (enc_done) begin
                        en_st     <= EN_IDLE;
                        en_done_q <= 1'b1;
                    end
                end
                default: en_st <= EN_IDLE;
            endcase
        end
    end

    assign enc_start     = enc_start_q;
    assign enc_d         = enc_d_q;
    assign enc_comp      = enc_comp_q;
    assign enc_in_valid  = en_v_q;
    assign enc_in_data   = enc_in_d_q;
    assign enc_out_ready = 1'b1;

    // ================================================================ 解码引擎（输入 / 输出寄存，2026-12-22 时序整改）
    // 原来 in_rd_data / scratch 组合直进 poly_decode，poly_decode 的组合输出（桶形移位 + 解压缩乘法）
    // 直接写 pram（-4.85 ns）。现在：DE_RD 发读 → DE_CAP 把源数据寄存进 de_in_q → DE_SEND 送
    // poly_decode（看 dec_in_ready）→ 输出另寄存一拍 de_ow_* 再写 pram；DE_FLUSH 等最后一拍写完。
    typedef enum logic [2:0] { DE_IDLE=3'd0, DE_RD=3'd1, DE_CAP=3'd2, DE_SEND=3'd3,
                               DE_DRAIN=3'd4, DE_FLUSH=3'd5, DE_DONE=3'd6 } de_t;
    de_t         de_st;
    logic [7:0]  de_wc_q, de_nw_q;
    logic [4:0]  de_slot_q;
    logic        de_src_q;
    logic [4:0]  de_sbase_q;
    logic [9:0]  de_raddr_q;
    logic        de_done_q;
    logic [63:0] de_in_q;
    logic        de_ow_v;
    logic [3:0][11:0] de_ow_data;
    logic [5:0]  de_ow_off;
    logic        dec_start_q;
    logic [3:0]  dec_d_q;
    logic        dec_decomp_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            de_st <= DE_IDLE; de_wc_q <= '0; de_nw_q <= '0; de_slot_q <= '0;
            de_src_q <= 1'b0; de_sbase_q <= '0; de_raddr_q <= '0; de_done_q <= 1'b0;
            de_in_q <= '0; de_ow_v <= 1'b0; de_ow_data <= '0; de_ow_off <= '0;
            dec_start_q <= 1'b0; dec_d_q <= 4'd0; dec_decomp_q <= 1'b0;
        end else begin
            de_done_q <= 1'b0;
            dec_start_q <= (seq_q == SQ_EXEC) && (u.cmd == CMD_DEC);
            if ((seq_q == SQ_EXEC) && (u.cmd == CMD_DEC)) begin
                dec_d_q      <= imm_d;
                dec_decomp_q <= u.imm[4];
            end
            // 输出寄存：poly_decode 每拍最多吐一组，寄存后下一拍写 pram
            de_ow_v    <= dec_out_valid;
            de_ow_data <= dec_out_data;
            de_ow_off  <= dec_out_offset;

            unique case (de_st)
                DE_IDLE: begin
                    if ((seq_q == SQ_EXEC) && (u.cmd == CMD_DEC)) begin
                        de_st      <= DE_RD;
                        de_wc_q    <= '0;
                        de_nw_q    <= 8'(imm_d * 4'd4);
                        de_slot_q  <= 5'(u.pa[4:0] + (u.imm[8] ? {2'b0, i_q} : 5'd0));
                        de_src_q   <= u.pb[0];
                        de_sbase_q <= u.pc[4:0];
                        de_raddr_q <= u.pb[0] ? 10'd0 : 10'(dec_off_q >> 3);
                    end
                end
                DE_RD: de_st <= DE_CAP;
                DE_CAP: begin
                    de_in_q <= de_src_q ? scratch[de_sbase_q + de_wc_q[3:0]] : in_rd_data;
                    de_st   <= DE_SEND;
                end
                DE_SEND: begin
                    if (dec_in_valid && dec_in_ready) begin
                        // 最后一个字送完还不能算完成：解码器每拍只吐一组 4 个系数，
                        // d < 16 时输入比输出快，最后一个字收下时还剩若干组没吐（d = 1 时 24 组）。
                        // 这些组要等 DE_DRAIN / DE_FLUSH 排空——否则序列器先跑到下一条，
                        // 残留下来的 dec_out_valid 会按写口优先级把下一条（如 P_ADD）的写回盖掉。
                        if (de_wc_q + 8'd1 == de_nw_q) begin
                            de_st <= dec_done ? DE_FLUSH : DE_DRAIN;
                        end else begin
                            de_wc_q    <= de_wc_q + 8'd1;
                            de_raddr_q <= de_raddr_q + 10'd1;
                            de_st      <= DE_RD;
                        end
                    end
                end
                DE_DRAIN: if (dec_done) de_st <= DE_FLUSH;
                DE_FLUSH: if (!de_ow_v) de_st <= DE_DONE;
                DE_DONE: begin
                    de_done_q <= 1'b1;      // 原来漏了置位，CMD_DEC 的 eng_done 永远等不到
                    de_st     <= DE_IDLE;
                end
                default: de_st <= DE_IDLE;
            endcase
        end
    end

    assign dec_start    = dec_start_q;
    assign dec_d        = dec_d_q;
    assign dec_decomp   = dec_decomp_q;
    assign dec_in_valid = (de_st == DE_SEND);
    assign dec_in_data  = de_in_q;

    // ================================================================ 哈希引擎（配置锁存 + 输出字缓冲，2026-12-22 时序整改）
    // 原来 spg_rate/suffix/sqwords、源选择、spg_out_data 都直接由微码 / 海绵组合驱动，
    // spg_out_data（1600 位状态 32 选 1 + 尾字节掩码）一条组合路径直接写 scratch / 进 rejection_sample。
    // 现在：H_IDLE 锁存本条的配置；挤出字先进一拍缓冲 hq_* 再写 scratch / 送采样单元。
    typedef enum logic [2:0] { H_IDLE=3'd0, H_ST=3'd1, H_AB=3'd2, H_SQ=3'd3, H_DONE=3'd4 } h_t;
    h_t          h_st;
    logic        h_done_q;
    logic        h_seg_q;
    logic [15:0] h_rem_q, h_off_q;
    logic        h_ph_q;
    logic [4:0]  h_widx_q, h_sqbase_q;
    logic        h_to_scr_q;
    logic [4:0]  h_rate_q;
    logic [7:0]  h_sfx_q;
    logic [15:0] h_sqw_q;
    logic [15:0] h_off1_q, h_len1_q;
    logic [1:0]  h_src0_q, h_src1_q;
    logic        h_two_q;
    logic        hq_v_q, hq_last_q;
    logic [63:0] hq_data_q;

    logic [4:0]  h_rate;
    logic [7:0]  h_sfx;
    logic [15:0] h_sqw;
    logic [15:0] h_len0, h_len1;
    logic [15:0] h_off0, h_off1;
    logic [1:0]  h_src0, h_src1;
    logic [4:0]  h_base;
    logic        h_two;
    logic        h_sample;

    wire [15:0] z_off = 16'(k768_64_q);

    always_comb begin
        h_rate  = 5'd17;
        h_sfx   = 8'h06;
        h_sqw   = 16'd4;
        h_len0  = 16'd0;
        h_len1  = 16'd0;
        h_off0  = 16'd0;
        h_off1  = 16'd0;
        h_src0  = 2'd0;   // 0 = IN, 1 = scratch, 2 = OUT
        h_src1  = 2'd0;
        h_base  = 5'd0;
        h_two   = 1'b0;
        h_sample = 1'b0;
        unique case (u.cmd)
            CMD_H_GK: begin
                h_rate = 5'd9; h_sfx = 8'h06; h_sqw = 16'd8; h_base = SC_G1;
                h_src0 = 2'd1; h_off0 = 16'd0;  h_len0 = 16'd32;
                h_src1 = 2'd1; h_off1 = 16'd32; h_len1 = 16'd1;
                h_two  = 1'b1;
            end
            CMD_H_GM: begin
                h_rate = 5'd9; h_sfx = 8'h06; h_sqw = 16'd8; h_base = SC_G1;
                if (u.imm[0]) begin
                    h_src0 = 2'd1; h_off0 = 16'(u.pa); h_len0 = 16'd32;
                    h_src1 = 2'd1; h_off1 = 16'(u.pb); h_len1 = 16'd32;
                    h_two  = 1'b1;
                end else begin
                    h_src0 = 2'd1; h_off0 = 16'd0; h_len0 = 16'd64;
                end
            end
            CMD_H_EK: begin
                h_rate = 5'd17; h_sfx = 8'h06; h_sqw = 16'd4; h_base = SC_G2;
                h_src0 = u.pb[0] ? 2'd2 : 2'd0; h_off0 = 16'd0; h_len0 = ek_q;
            end
            CMD_H_J: begin
                h_rate = 5'd17; h_sfx = 8'h1F; h_sqw = 16'd4; h_base = SC_KR;
                h_src0 = 2'd0; h_off0 = z_off; h_len0 = 16'd32;
                h_src1 = 2'd0; h_off1 = dk_q;  h_len1 = ct_q;
                h_two  = 1'b1;
            end
            CMD_CBD: begin
                h_rate = 5'd17; h_sfx = 8'h1F; h_sqw = 16'(8 * u.imm[1:0]);
                h_src0 = 2'd1; h_off0 = 16'(SC_SEED * 8); h_len0 = 16'd33;
                h_sample = 1'b1;
            end
            CMD_SNTT: begin
                h_rate = 5'd21; h_sfx = 8'h1F; h_sqw = 16'h8000;
                h_src0 = 2'd1; h_off0 = 16'(SC_RHO * 8); h_len0 = 16'd34;
                h_sample = 1'b1;
            end
            default: ;
        endcase
    end

    wire h_start_now = (seq_q == SQ_EXEC) &&
                       ((u.cmd == CMD_H_GK) || (u.cmd == CMD_H_GM) || (u.cmd == CMD_H_EK) ||
                        (u.cmd == CMD_H_J) || (u.cmd == CMD_CBD) || (u.cmd == CMD_SNTT));

    wire [1:0]  h_cur_src = h_seg_q ? h_src1_q : h_src0_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            h_st <= H_IDLE; h_done_q <= 1'b0; h_seg_q <= 1'b0; h_rem_q <= '0; h_off_q <= '0;
            h_ph_q <= 1'b0; h_widx_q <= '0; h_sqbase_q <= '0; h_to_scr_q <= 1'b1;
            spg_abort <= 1'b0;
            h_rate_q <= 5'd17; h_sfx_q <= 8'h06; h_sqw_q <= 16'd4;
            h_off1_q <= '0; h_len1_q <= '0; h_src0_q <= 2'd0; h_src1_q <= 2'd0; h_two_q <= 1'b0;
        end else begin
            h_done_q <= 1'b0;
            spg_abort <= 1'b0;
            unique case (h_st)
                H_IDLE: if (h_start_now) begin
                    h_st       <= H_ST;
                    h_seg_q    <= 1'b0;
                    h_off_q    <= h_off0;
                    h_rem_q    <= h_len0;
                    h_ph_q     <= 1'b0;
                    h_widx_q   <= '0;
                    h_sqbase_q <= h_base;
                    h_to_scr_q <= ~h_sample;
                    h_rate_q   <= h_rate;
                    h_sfx_q    <= h_sfx;
                    h_sqw_q    <= h_sqw;
                    h_off1_q   <= h_off1;
                    h_len1_q   <= h_len1;
                    h_src0_q   <= h_src0;
                    h_src1_q   <= h_src1;
                    h_two_q    <= h_two;
                end
                H_ST: h_st <= H_AB;
                H_AB: begin
                    if (h_ph_q == 1'b0) h_ph_q <= 1'b1;
                    else if (spg_in_ready) begin
                        h_ph_q <= 1'b0;
                        if (h_rem_q <= 16'd8) begin
                            if ((h_seg_q == 1'b0) && h_two_q) begin
                                h_seg_q <= 1'b1;
                                h_off_q <= h_off1_q;
                                h_rem_q <= h_len1_q;
                            end else begin
                                h_st <= H_SQ;
                            end
                        end else begin
                            h_off_q <= h_off_q + 16'd8;
                            h_rem_q <= h_rem_q - 16'd8;
                        end
                    end
                end
                H_SQ: begin
                    if (!h_to_scr_q) begin
                        if (rej_done) begin
                            spg_abort <= 1'b1;
                            h_st      <= H_DONE;
                        end
                    end else begin
                        if (hq_v_q) begin
                            h_widx_q <= h_widx_q + 5'd1;
                            if (hq_last_q) h_st <= H_DONE;
                        end
                    end
                end
                H_DONE: begin
                    h_done_q <= 1'b1;
                    h_st     <= H_IDLE;
                end
                default: h_st <= H_IDLE;
            endcase
        end
    end

    // 挤出字缓冲：海绵 → hq_* 寄存器 → scratch / rejection_sample
    wire hq_take_scr = (h_st == H_SQ) && h_to_scr_q && hq_v_q;
    wire hq_take_rej = (h_st == H_SQ) && !h_to_scr_q && hq_v_q && rej_in_ready;
    wire hq_can_load = !hq_v_q || hq_take_scr || hq_take_rej;

    always_ff @(posedge clk) begin
        if (rst) begin
            hq_v_q <= 1'b0; hq_last_q <= 1'b0; hq_data_q <= '0;
        end else begin
            if ((h_st == H_SQ) && spg_out_valid && spg_out_ready) begin
                hq_v_q    <= 1'b1;
                hq_data_q <= spg_out_data;
                hq_last_q <= spg_out_last;
            end else if (hq_take_scr || hq_take_rej || (h_st != H_SQ)) begin
                hq_v_q    <= 1'b0;
            end
        end
    end

    assign spg_start     = (h_st == H_ST);
    assign spg_rate      = h_rate_q;
    assign spg_suffix    = h_sfx_q;
    assign spg_sqwords   = h_sqw_q;
    assign spg_sqbytes   = 3'd7;
    assign spg_out_ready = (h_st == H_SQ) && hq_can_load;

    wire h_rd_ram = (h_st == H_AB) && (h_ph_q == 1'b0) && (h_cur_src != 2'd1);

    always_comb begin
        spg_in_valid = (h_st == H_AB) && (h_ph_q == 1'b1);
        spg_in_data  = (h_cur_src == 2'd1) ? scratch[5'(h_off_q >> 3)] :
                       (h_cur_src == 2'd2) ? out_rd_i_data : in_rd_data;
        spg_in_bytes = 4'(h_rem_q[3:0]);
        spg_in_last  = ((h_seg_q == 1'b0) ? ~h_two_q : 1'b1) && (h_rem_q <= 16'd8);
    end

    assign rej_in_valid = (h_st == H_SQ) && (!h_to_scr_q) && hq_v_q;
    assign rej_in_data  = hq_data_q;

    // ================================================================ 拷贝 / 暂存 / 差分引擎（地址寄存，2026-12-22 时序整改）
    // in_mem / out_mem 的读地址改成在 CP_IDLE 里算好、CP_WR 拍自增的寄存器（原来 base + cp_c_q
    // 每拍组合加，再和哈希 / 解码地址做多路选择进 BRAM 地址口，-0.99 ns）。
    typedef enum logic [2:0] { CP_IDLE=3'd0, CP_RD=3'd1, CP_WR=3'd2, CP_DONE=3'd3 } cp_t;
    cp_t         cp_st;
    logic [15:0] cp_c_q, cp_n_q;
    logic [2:0]  cp_kind_q;
    logic        cp_done_q;
    logic [4:0]  cp_sbase_q, cp_dbase_q;
    logic [9:0]  cp_rin_q, cp_rout_q, cp_wa_q;

    localparam logic [2:0] CPK_IO=3'd0, CPK_OO=3'd1, CPK_ISCR=3'd2, CPK_SCRO=3'd3,
                           CPK_SS=3'd4, CPK_DIFF=3'd5;

    // 本拍有效的源数据（只在 CP_WR 拍用）：暂存区是组合读，IN / OUT 是同步读口上一拍地址的结果
    // ST_SCR_O 是「暂存区 → 输出缓冲」，源是 scratch[pa + 字序号]；
    // CP_DIFF 的两个操作数是「OUT[off_a] 对 IN[off_b]」：cp_rin_q 用 off_b，cp_rout_q 用 off_a。
    wire [63:0] cp_rdata = ((cp_kind_q == CPK_SS) || (cp_kind_q == CPK_SCRO))
                           ? scratch[cp_sbase_q + cp_c_q[3:0]] :
                           ((cp_kind_q == CPK_OO) || (cp_kind_q == CPK_DIFF)) ? out_rd_i_data :
                           in_rd_data;

    // SET_B 字节写：微码拍锁存，下一拍做读改写（原来微码 ROM + v_b 组合直写 scratch，-1.4 ns）
    logic       setb_v_q;
    logic [4:0] setb_addr_q;
    logic [2:0] setb_sh_q;
    logic [7:0] setb_byte_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            setb_v_q <= 1'b0; setb_addr_q <= '0; setb_sh_q <= '0; setb_byte_q <= '0;
        end else begin
            setb_v_q <= (seq_q == SQ_EXEC) && (u.cmd == CMD_SET_B);
            if ((seq_q == SQ_EXEC) && (u.cmd == CMD_SET_B)) begin
                setb_addr_q <= 5'(u.pa[7:3]);
                setb_sh_q   <= u.pa[2:0];
                setb_byte_q <= v_b;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            cp_st <= CP_IDLE; cp_c_q <= '0; cp_n_q <= '0; cp_kind_q <= 3'd0; cp_done_q <= 1'b0;
            cp_sbase_q <= '0; cp_dbase_q <= '0; cp_rin_q <= '0; cp_rout_q <= '0; cp_wa_q <= '0;
        end else begin
            cp_done_q <= (cp_st == CP_DONE);
            unique case (cp_st)
                CP_IDLE: begin
                    cp_c_q <= '0;
                    if ((seq_q == SQ_EXEC) && ((u.cmd == CMD_CP_IO) || (u.cmd == CMD_CP_OO) ||
                                               (u.cmd == CMD_CP_I_SCR) || (u.cmd == CMD_ST_SCR_O) ||
                                               (u.cmd == CMD_CP_DIFF))) begin
                        cp_n_q    <= 16'(len_q >> 3);
                        cp_sbase_q <= 5'(u.pa[4:0]);
                        cp_dbase_q <= 5'(u.pb[4:0]);
                        cp_rin_q  <= (u.cmd == CMD_CP_DIFF) ? 10'(off_b_q >> 3) : 10'(off_a_q >> 3);
                        cp_rout_q <= 10'(off_a_q >> 3);
                        cp_wa_q   <= 10'(off_b_q >> 3);
                        unique case (u.cmd)
                            CMD_CP_IO:    cp_kind_q <= CPK_IO;
                            CMD_CP_OO:    cp_kind_q <= CPK_OO;
                            CMD_CP_I_SCR: cp_kind_q <= CPK_ISCR;
                            CMD_ST_SCR_O: cp_kind_q <= CPK_SCRO;
                            default:      cp_kind_q <= CPK_DIFF;
                        endcase
                        // 长度要用锁存的 len_q（SET_L 给的），不能用本拍指令的 v_len：
                        // CP_* 指令自己的 pa/imm 不表示长度，v_len 在它们身上恒为 0，会把每一趟拷贝都跳过。
                        if ((len_q >> 3) == 16'd0) cp_st <= CP_DONE;
                        else                       cp_st <= CP_RD;
                    end else if ((seq_q == SQ_EXEC) && (u.cmd == CMD_CP_SS)) begin
                        cp_c_q    <= '0;
                        cp_n_q    <= u.imm;
                        cp_sbase_q <= 5'(u.pa[4:0]);
                        cp_dbase_q <= 5'(u.pb[4:0]);
                        cp_kind_q <= CPK_SS;
                        cp_st     <= CP_RD;
                    end
                end
                // 读地址在 CP_RD 拍发出，同步读的数据在 CP_WR 拍才有效，所以写 / 比较都在 CP_WR 拍
                // 直接用 cp_rdata。原来在 CP_RD 拍把 in_rd_data / out_rd_i_data 采进 cp_data_q，
                // 拿到的是**上一个字**的数据，整趟拷贝错开一个 64 位字（首字是上一条指令的残留）。
                CP_RD: cp_st <= CP_WR;
                CP_WR: begin
                    cp_c_q    <= cp_c_q + 16'd1;
                    cp_rin_q  <= cp_rin_q + 10'd1;
                    cp_rout_q <= cp_rout_q + 10'd1;
                    cp_wa_q   <= cp_wa_q + 10'd1;
                    if (cp_c_q + 16'd1 == cp_n_q) cp_st <= CP_DONE;
                    else                          cp_st <= CP_RD;
                end
                CP_DONE: cp_st <= CP_IDLE;
                default: cp_st <= CP_IDLE;
            endcase
        end
    end

    // ================================================================ SEL_KEY
    logic [1:0] sel_c_q;
    logic       sel_act_q, sel_done_q;

    always_ff @(posedge clk) begin
        if (rst) begin
            sel_c_q <= '0; sel_act_q <= 1'b0; sel_done_q <= 1'b0;
        end else begin
            sel_done_q <= 1'b0;
            if ((seq_q == SQ_EXEC) && (u.cmd == CMD_SEL_KEY)) begin
                sel_c_q   <= 2'd3;
                sel_act_q <= 1'b1;
            end else if (sel_act_q) begin
                if (sel_c_q == 2'd0) begin
                    sel_act_q  <= 1'b0;
                    sel_done_q <= 1'b1;
                end else begin
                    sel_c_q <= sel_c_q - 2'd1;
                end
            end
        end
    end

    wire sel_wr = sel_act_q;
    // 输出字序号：0 → 3、1 → 2、2 → 1、3 → 0（K 的 4 个 64 位字按顺序写）
    wire [4:0] sel_idx = 5'd3 - {3'd0, sel_c_q};

    // ================================================================ 完成信号
    logic eng_done;
    always_comb begin
        eng_done = 1'b0;
        unique case (u.cmd)
            CMD_CLR_I, CMD_CLR_J, CMD_SET_I, CMD_SET_J, CMD_SET_B, CMD_SET_A, CMD_SET_BO,
            CMD_SET_L, CMD_SET_DST, CMD_SET_STR, CMD_SET_STRD, CMD_SET_DEC, CMD_SET_DECS,
            CMD_SET_DECS32, CMD_CLR_DIFF, CMD_BR, CMD_END: eng_done = 1'b1;
            CMD_NTT_F, CMD_NTT_I:       eng_done = nt_done_q;
            CMD_PWMUL, CMD_ACC_ZERO, CMD_ACC_ADD, CMD_ACC_TO_P: eng_done = pw_done_q;
            CMD_P_ADD, CMD_P_SUB, CMD_P_COPY, CMD_P_ZERO, CMD_CMP1: eng_done = ar_done_q;
            CMD_CBD, CMD_SNTT:          eng_done = sm_done_q;
            CMD_ENC:                    eng_done = en_done_q;
            CMD_DEC:                    eng_done = de_done_q;
            CMD_H_GK, CMD_H_GM, CMD_H_EK, CMD_H_J: eng_done = h_done_q;
            CMD_CP_IO, CMD_CP_OO, CMD_CP_I_SCR, CMD_ST_SCR_O, CMD_CP_SS,
            CMD_CP_DIFF:                eng_done = cp_done_q;
            CMD_SEL_KEY:                eng_done = sel_done_q;
            default:                    eng_done = 1'b0;
        endcase
    end

    // ================================================================ 长度 / 参数检查
    logic len_ok;
    always_comb begin
        len_ok = 1'b1;
        unique case (alg)
            2'd1: begin
                if (opcode == 4'd1) begin
                    if (in_bytes != 16'd64 || out_bytes < 16'd2432) len_ok = 1'b0;
                end else if (opcode == 4'd2) begin
                    if (in_bytes != 16'd832 || out_bytes < 16'd800) len_ok = 1'b0;
                end else begin
                    if (in_bytes != 16'd2400 || out_bytes < 16'd32) len_ok = 1'b0;
                end
            end
            2'd2: begin
                if (opcode == 4'd1) begin
                    if (in_bytes != 16'd64 || out_bytes < 16'd3584) len_ok = 1'b0;
                end else if (opcode == 4'd2) begin
                    if (in_bytes != 16'd1216 || out_bytes < 16'd1120) len_ok = 1'b0;
                end else begin
                    if (in_bytes != 16'd3488 || out_bytes < 16'd32) len_ok = 1'b0;
                end
            end
            default: begin
                if (opcode == 4'd1) begin
                    if (in_bytes != 16'd64 || out_bytes < 16'd4736) len_ok = 1'b0;
                end else if (opcode == 4'd2) begin
                    if (in_bytes != 16'd1600 || out_bytes < 16'd1600) len_ok = 1'b0;
                end else begin
                    if (in_bytes != 16'd4736 || out_bytes < 16'd32) len_ok = 1'b0;
                end
            end
        endcase
    end

    // ================================================================ 复位 / 定序
    always_ff @(posedge clk) begin
        if (rst) begin
            seq_q <= SQ_IDLE; pc_q <= '0; i_q <= '0; j_q <= '0; op_q <= '0;
            cyc_q <= '0; busy_q <= 1'b0; err_q <= '0;
            k_q <= '0; eta1_q <= '0; eta2_q <= '0; du_q <= '0; dv_q <= '0;
            ek_q <= '0; dk_q <= '0; ct_q <= '0;
            off_a_q <= '0; off_b_q <= '0; len_q <= '0; dst_q <= '0; stride_q <= '0;
            dec_off_q <= '0; dec_str_q <= '0;
        end else begin
            unique case (seq_q)
                SQ_IDLE: begin
                    if (start) begin
                        pc_q    <= '0;
                        i_q     <= '0;
                        j_q     <= '0;
                        op_q    <= opcode[1:0];
                        busy_q  <= 1'b1;
                        cyc_q   <= '0;
                        err_q   <= '0;
                        off_a_q <= '0; off_b_q <= '0; len_q <= '0; dst_q <= '0; stride_q <= '0;
                        dec_off_q <= '0; dec_str_q <= '0;
                        if ((opcode < 4'd1) || (opcode > 4'd3)) begin
                            err_q <= 8'd1;
                            seq_q <= SQ_DONE;
                        end else if (alg == 2'd0) begin
                            err_q <= 8'd2;
                            seq_q <= SQ_DONE;
                        end else begin
                            unique case (alg)
                                2'd1: begin
                                    k_q <= 4'd2; eta1_q <= 2'd3; eta2_q <= 2'd2;
                                    du_q <= 4'd10; dv_q <= 4'd4;
                                    ek_q <= 16'd800; dk_q <= 16'd1632; ct_q <= 16'd768;
                                end
                                2'd2: begin
                                    k_q <= 4'd3; eta1_q <= 2'd2; eta2_q <= 2'd2;
                                    du_q <= 4'd10; dv_q <= 4'd4;
                                    ek_q <= 16'd1184; dk_q <= 16'd2400; ct_q <= 16'd1088;
                                end
                                default: begin
                                    k_q <= 4'd4; eta1_q <= 2'd2; eta2_q <= 2'd2;
                                    du_q <= 4'd11; dv_q <= 4'd5;
                                    ek_q <= 16'd1568; dk_q <= 16'd3168; ct_q <= 16'd1568;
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
                        CMD_CLR_I:  i_q <= '0;
                        CMD_CLR_J:  j_q <= '0;
                        CMD_SET_I:  i_q <= u.imm[2:0];
                        CMD_SET_J:  j_q <= u.imm[2:0];
                        CMD_SET_A:  off_a_q <= v_a;
                        CMD_SET_BO: off_b_q <= v_bo;
                        CMD_SET_L:  len_q   <= v_len;
                        CMD_SET_DST: dst_q  <= v_dst;
                        CMD_SET_STR: stride_q <= u.imm;
                        CMD_SET_STRD: stride_q <= {7'd0, imm_d, 5'b0};   // 32·d，16 位
                        CMD_SET_DEC: dec_off_q <= v_dec;
                        CMD_SET_DECS: dec_str_q <= u.imm;
                        CMD_SET_DECS32: dec_str_q <= {7'd0, imm_d, 5'b0};
                        default: ;
                    endcase
                    if (u.cmd == CMD_END) seq_q <= SQ_DONE;
                    else                  seq_q <= SQ_WAIT;
                end
                SQ_WAIT: begin
                    cyc_q <= cyc_q + 32'd1;
                    if (eng_done) begin
                        if ((u.cmd == CMD_BR) && (u.imm[2:0] == BR_I) && (i_q < 3'(k_q - 4'd1))) begin
                            i_q  <= i_q + 3'd1;
                            pc_q <= u.jtgt;
                        end else if ((u.cmd == CMD_BR) && (u.imm[2:0] == BR_J) && (j_q < 3'(k_q - 4'd1))) begin
                            j_q  <= j_q + 3'd1;
                            pc_q <= u.jtgt;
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

    // ================================================================ dk / 哈希辅助偏移（配置锁存后组合算出）
    always_comb begin
        k384_q     = 16'(16'(k_q) * 16'd384);
        k768_32_q  = 16'(16'(k_q) * 16'd768 + 16'd32);
        k768_64_q  = 16'(16'(k_q) * 16'd768 + 16'd64);
    end

    // ================================================================ 总线互连
    // 多项式读口
    always_comb begin
        pr_rd_en   = 3'b000;
        pr_rd_addr = '0;
        if (nt_ld_rd) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {nt_slot_q, nt_c[5:0]};
        end else if (pw_rd_a) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {pw_a_q, pw_c[5:0]};
        end else if (en_st == EN_INIT) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {en_slot_q, 6'd0};
        end else if (en_issue) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {en_slot_q, en_row_q[5:0]};
        end else if (ar_rd0) begin
            pr_rd_en[0]   = 1'b1;
            pr_rd_addr[0] = {ar_a_q, ar_c[5:0]};
        end

        if (pw_rd_b) begin
            pr_rd_en[1]   = 1'b1;
            pr_rd_addr[1] = {pw_b_q, pw_c[5:0]};
        end else if (ar_rd1) begin
            pr_rd_en[1]   = 1'b1;
            pr_rd_addr[1] = {ar_b_q, ar_c[5:0]};
        end

        if (DBG && dbg_en) begin
            pr_rd_en[2]   = 1'b1;
            pr_rd_addr[2] = {dbg_poly, dbg_row};
        end
    end

    // 多项式写口
    always_comb begin
        pr_wr_en   = 1'b0;
        pr_wr_addr = 11'd0;
        pr_wr_data = 48'd0;
        if (ntt_out_valid) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {nt_slot_q, ntt_out_offset};
            pr_wr_data = ntt_out_data;
        end else if (sm_wr) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {sm_ow_slot, sm_ow_row};
            pr_wr_data = sm_ow_data;
        end else if (de_ow_v) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {de_slot_q, de_ow_off};
            pr_wr_data = de_ow_data;
        end else if (pw_wr_p) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {pw_pslot_q, pw_ow_row};
            pr_wr_data = pw_ow_data;
        end else if (ar_ow_v) begin
            pr_wr_en   = 1'b1;
            pr_wr_addr = {ar_d_q, ar_ow_row};
            pr_wr_data = ar_ow_data;
        end
    end

    // 累加器
    always_comb begin
        ac_rd_en   = 1'b0;
        ac_rd_addr = 9'd0;
        ac_wr_en   = 1'b0;
        ac_wr_addr = 9'd0;
        ac_wr_data = 48'd0;
        if (pw_rd_c) begin
            ac_rd_en   = 1'b1;
            ac_rd_addr = {pw_d_q, pw_c[5:0]};
        end
        if (pw_wr_a) begin
            ac_wr_en   = 1'b1;
            ac_wr_addr = {pw_d_q, pw_ow_row};
            ac_wr_data = pw_ow_data;
        end
    end

    // 输入缓冲读口
    always_comb begin
        in_rd_en   = 1'b0;
        in_rd_addr = 10'd0;
        if (h_rd_ram && (h_cur_src == 2'd0)) begin
            in_rd_en   = 1'b1;
            in_rd_addr = 10'(h_off_q >> 3);
        end else if ((de_st == DE_RD) && !de_src_q) begin
            in_rd_en   = 1'b1;
            in_rd_addr = de_raddr_q;
        end else if ((cp_st == CP_RD) &&
                     ((cp_kind_q == CPK_IO) || (cp_kind_q == CPK_ISCR) || (cp_kind_q == CPK_DIFF))) begin
            in_rd_en   = 1'b1;
            in_rd_addr = cp_rin_q;
        end
    end

    // 输出缓冲内部读口
    always_comb begin
        out_rd_i_en   = 1'b0;
        out_rd_i_addr = 10'd0;
        if (h_rd_ram && (h_cur_src == 2'd2)) begin
            out_rd_i_en   = 1'b1;
            out_rd_i_addr = 10'(h_off_q >> 3);
        end else if (cp_st == CP_RD) begin
            out_rd_i_en   = 1'b1;
            out_rd_i_addr = cp_rout_q;
        end
    end

    // 输出缓冲写口（唯一驱动）
    always_comb begin
        out_we    = 1'b0;
        out_waddr = 10'd0;
        out_wdata = 64'd0;
        if ((en_st == EN_RUN) && enc_out_valid && enc_out_ready) begin
            if (en_mode_q == ENC_OUT) begin
                out_we    = 1'b1;
                out_waddr = 10'((dst_q >> 3) + en_widx_q[9:0]);
                out_wdata = enc_out_data;
            end
        end else if ((cp_st == CP_WR) &&
                     ((cp_kind_q == CPK_IO) || (cp_kind_q == CPK_OO) || (cp_kind_q == CPK_SCRO))) begin
            out_we    = 1'b1;
            out_waddr = cp_wa_q;
            out_wdata = cp_rdata;
        end else if (sel_wr) begin
            out_we    = 1'b1;
            out_waddr = 10'(sel_idx);
            out_wdata = (diff_q == 64'd0)
                        ? scratch[SC_G1 + sel_idx]
                        : scratch[SC_KR + sel_idx];
        end
    end

    // 暂存区写口
    always_comb begin
        sc_we    = 1'b0;
        sc_waddr = 5'd0;
        sc_wdata = 64'd0;
        if (setb_v_q) begin
            sc_we    = 1'b1;
            // pa 是暂存区的字节地址（0..255）：word = pa[7:3]、字节 = pa[2:0]。
            sc_waddr = setb_addr_q;
            sc_wdata = (scratch[setb_addr_q] & ~(64'hFF << {setb_sh_q, 3'b0}))
                     | (64'(setb_byte_q) << {setb_sh_q, 3'b0});
        end else if ((h_st == H_SQ) && h_to_scr_q && hq_v_q) begin
            sc_we    = 1'b1;
            sc_waddr = 5'(h_sqbase_q + h_widx_q);
            sc_wdata = hq_data_q;
        end else if ((en_st == EN_RUN) && enc_out_valid && enc_out_ready && (en_mode_q == ENC_SCR)) begin
            sc_we    = 1'b1;
            sc_waddr = 5'(en_sbase_q + en_widx_q[4:0]);
            sc_wdata = enc_out_data;
        end else if ((cp_st == CP_WR) && ((cp_kind_q == CPK_ISCR) || (cp_kind_q == CPK_SS))) begin
            sc_we    = 1'b1;
            sc_waddr = 5'(cp_dbase_q + cp_c_q[3:0]);
            sc_wdata = cp_rdata;
        end
    end

    // 差分累加（Decaps 的常数时间比较）
    // 唯一驱动：复位 / 新请求 / CLR_DIFF / CP_DIFF 都只在这里写。以前复位、start、CLR_DIFF 在定序器
    // always_ff 里也写了一份，导致 64 位 diff_q 多驱动（Vivado Synth 8-6859 ×64，第二个驱动被丢），
    // 2026-12-22 合并到这一个块。
    always_ff @(posedge clk) begin
        if (rst) begin
            diff_q <= '0;
        end else if ((seq_q == SQ_IDLE) && start) begin
            diff_q <= '0;
        end else if ((seq_q == SQ_EXEC) && (u.cmd == CMD_CLR_DIFF)) begin
            diff_q <= '0;
        end else if ((cp_st == CP_WR) && (cp_kind_q == CPK_DIFF)) begin
            diff_q <= diff_q | (out_rd_i_data ^ in_rd_data);
        end
    end

    assign busy   = busy_q;
    assign done   = (seq_q == SQ_DONE);
    assign err    = err_q;
    assign cycles = cyc_q;

endmodule

`default_nettype wire
