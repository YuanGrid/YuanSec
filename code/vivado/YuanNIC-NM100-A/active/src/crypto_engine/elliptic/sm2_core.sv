// SM2 运算控制器（S3-G2）：keygen / sign / verify / scalar_mul 的完整数据通路
//
// 对应 code/pqc/include/device_request.h 的 SM2 操作：
//   keygen      IN = d(32)                      OUT = P = [d]G（x‖y，64）
//   sign        IN = d‖dinv‖e‖k（128）          OUT = r‖s（64）
//   verify      IN = P‖e‖r‖s（160）             OUT = 1 字节（1 通过 / 0 不通过）
//   scalar_mul  IN = k‖P（96）                  OUT = [k]P（64）
// 所有 32 字节标量 / 坐标都是**大端**字节序；in_mem / out_mem 的字是 64 位小端字
// （字节 8j..8j+7 放在第 j 个字的 [7:0]..[63:56]，和 engine_lane 的缓冲一致）。
//
// 结构：
//   - 一份 scalar_multiplier（常数时间 Montgomery ladder，标量乘 kG / kP，内部自带模 p 模乘 / 求逆）
//   - 一份模 n 的 modular_multiplier + modular_adder（r、s 的模 n 运算）
//   - 一份模 p 的 modular_multiplier + modular_adder（验签的曲线检查、仿射点加、求逆）
//   - 32 × 256 位寄存器堆 v[0..23]（运算中间量）+ 4 位窗口求逆的 T[1..15] / acc
//   - 状态机分两层：调用态设置操作数 / 目的寄存器 / 返回态，通用运算态（S_MULN / S_MULP /
//     S_ADDN / S_ADDP / S_SM_* / S_INV_*）完成后写回并跳回返回态。
//
// 验签的 R = [s]G + [t]P：两次 scalar_multiplier（G 一次、P 一次），再做一次仿射点加
// （Renes 公式在仿射域直接算，模 p 运算用本模块的模 p 模乘 / 模加减，求逆用 p−2 的
// 4 位窗口）。SM2 曲线余因子 1、n 为素数，所以合法点 P 的阶是 n，t ∈ [1, n−1] 时 [t]P
// 不会是无穷远点；万一 scalar_multiplier 报 err = 5（结果 Z = 0），按无穷远点处理 R = [s]G。
//
// 常数时间：标量乘的拍数由 scalar_multiplier 保证；求逆的窗口序列只依赖公开常数 p−2；
// 验签里的分支只依赖公开的签名 / 公钥数据。签名的拒绝条件（r = 0、r + k = n、s = 0）
// 返回 YPQC_ERR_RETRY = 6，和参考模型一致。
//
// 参考模型：code/pqc/simulator/elliptic_curve.c 的 sm2_keygen / sm2_sign / sm2_verify /
// sm2_scalar_mul。周期数没有逐拍优化（一次 sign 约 3.2 万拍、verify 约 7 万拍，主要是两次标量乘）。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module sm2_core (
    input  wire         clk,
    input  wire         rst,          // 同步复位，高有效
    // 请求（语义同 device_request.h）
    input  wire         start,        // 一拍脉冲；busy 时忽略
    input  wire [7:0]   alg,          // 0x21 = SM2
    input  wire [3:0]   opcode,       // 1 keygen / 4 sign / 5 verify / 6 scalar_mul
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
    output wire [7:0]   err,          // device_request.h 错误码：1/2/3/5/6
    output wire [31:0]  cycles
);

    // ---------------------------------------------------------------- 常数
    localparam logic [255:0] P = 256'hFFFF_FFFE_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000_0000_FFFF_FFFF_FFFF_FFFF;
    localparam logic [255:0] N = 256'hFFFF_FFFE_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_7203_DF6B_21C6_052B_53BB_F409_39D5_4123;
    localparam logic [63:0]  M0_INV_P = 64'h0000_0000_0000_0001;
    localparam logic [63:0]  M0_INV_N = 64'h327F_9E88_7235_0975;
    localparam logic [255:0] CURVE_B = 256'h28E9_FA9E_9D9F_5E34_4D5A_9E4B_CF65_09A7_F397_89F5_15AB_8F92_DDBC_BD41_4D94_0E93;

    // 与 scalar_multiplier 相同的展开时计算：v·2^256 mod m
    function automatic logic [255:0] mul_by_two_pow256(input logic [255:0] v, input logic [255:0] m);
        logic [256:0] r;
        r = {1'b0, v};
        for (int i = 0; i < 256; i++) begin
            r = r << 1;
            if (r >= {1'b0, m})
                r = r - {1'b0, m};
        end
        return r[255:0];
    endfunction

    localparam logic [255:0] MONT_ONE_P = mul_by_two_pow256(256'd1, P);          // R mod p
    localparam logic [255:0] MONT_R2_P  = mul_by_two_pow256(MONT_ONE_P, P);      // R² mod p
    localparam logic [255:0] MONT_3_P   = mul_by_two_pow256(256'd3, P);          // 3·R mod p
    localparam logic [255:0] MONT_B_P   = mul_by_two_pow256(CURVE_B, P);         // b·R mod p
    localparam logic [255:0] MONT_ONE_N = mul_by_two_pow256(256'd1, N);
    localparam logic [255:0] MONT_R2_N  = mul_by_two_pow256(MONT_ONE_N, N);      // R² mod n
    localparam logic [255:0] FERMAT_E   = P - 256'd2;                            // p − 2
    localparam logic [3:0]   FERMAT_TOP = FERMAT_E[255 -: 4];

    localparam logic [7:0] E_OPCODE  = 8'd1;
    localparam logic [7:0] E_ALG     = 8'd2;
    localparam logic [7:0] E_LENGTH  = 8'd3;
    localparam logic [7:0] E_INPUT   = 8'd5;
    localparam logic [7:0] E_RETRY   = 8'd6;

    // ---------------------------------------------------------------- 状态机
    localparam logic [7:0]
        S_IDLE       = 8'd0,
        S_CHK        = 8'd1,
        S_DONE       = 8'd2,
        S_LD_ISSUE   = 8'd3,
        S_LD_CAP     = 8'd4,
        S_LOAD_V     = 8'd5,
        // keygen / scalar_mul
        S_KEY_CHK    = 8'd10,
        S_KEY_OUT    = 8'd11,
        S_SMUL_CHK   = 8'd12,
        S_SMUL_OUT   = 8'd13,
        // sign
        S_SIGN_CHK   = 8'd20,
        S_SIGN_T1    = 8'd21,
        S_SIGN_CHK2  = 8'd22,
        S_SIGN_CHK3  = 8'd23,
        S_SIGN_SM    = 8'd24,
        S_SIGN_R     = 8'd25,
        S_SIGN_R2    = 8'd26,
        S_SIGN_RCHK  = 8'd27,
        S_SIGN_TCHK  = 8'd28,
        S_SIGN_DIFF  = 8'd29,
        S_SIGN_S     = 8'd30,
        S_SIGN_SCHK  = 8'd31,
        // verify
        S_VER_CHK    = 8'd40,
        S_VER_C1     = 8'd41,
        S_VER_C2     = 8'd42,
        S_VER_C3     = 8'd43,
        S_VER_C4     = 8'd44,
        S_VER_C5     = 8'd45,
        S_VER_C6     = 8'd46,
        S_VER_C7     = 8'd47,
        S_VER_C8     = 8'd48,
        S_VER_C9     = 8'd49,
        S_VER_RANGE  = 8'd50,
        S_VER_TCHK   = 8'd51,
        S_VER_SM2    = 8'd53,
        S_VER_ADD0   = 8'd54,
        S_VER_D1     = 8'd55,
        S_VER_D2     = 8'd56,
        S_VER_D3     = 8'd57,
        S_VER_D4     = 8'd58,
        S_VER_D5     = 8'd59,
        S_VER_D6     = 8'd60,
        S_VER_D7     = 8'd61,
        S_VER_A1     = 8'd62,
        S_VER_A2     = 8'd63,
        S_VER_A3     = 8'd64,
        S_VER_A4     = 8'd65,
        S_VER_A5     = 8'd66,
        S_VER_A6     = 8'd67,
        S_VER_A7     = 8'd68,
        S_VER_F1     = 8'd69,
        S_VER_F2     = 8'd70,
        S_VER_F3     = 8'd71,
        S_VER_F4     = 8'd72,
        S_VER_FINAL  = 8'd73,
        S_VER_ADDR   = 8'd74,
        S_VER_CMP    = 8'd75,
        S_VER_V0     = 8'd76,
        S_VER_V1     = 8'd77,
        // output
        S_PREP       = 8'd80,
        S_WRITE      = 8'd81,
        // 通用运算引擎
        S_MULN       = 8'd90,
        S_MULN_W     = 8'd91,
        S_MULP       = 8'd92,
        S_MULP_W     = 8'd93,
        S_ADDN       = 8'd94,
        S_ADDN_W     = 8'd95,
        S_ADDP       = 8'd96,
        S_ADDP_W     = 8'd97,
        S_SM_ISSUE   = 8'd98,
        S_SM_WAIT    = 8'd99,
        // 模 p 求逆（4 位窗口）
        S_INV_START  = 8'd100,
        S_INV_TBL_N  = 8'd101,
        S_INV_TBL_S  = 8'd102,
        S_INV_SQ_C   = 8'd103,
        S_INV_SQ_S   = 8'd104,
        S_INV_WM_C   = 8'd105,
        S_INV_WM_S   = 8'd106,
        S_INV_NEXT   = 8'd107;

    logic [7:0] st;
    logic [7:0] err_r;
    logic [31:0] cyc_q;

    assign busy   = (st != S_IDLE) && (st != S_DONE);
    assign done   = (st == S_DONE);
    assign err    = err_r;
    assign cycles = cyc_q;

    // ---------------------------------------------------------------- 请求锁存
    logic [3:0]  op_q;
    logic [7:0]  alg_q;
    logic [15:0] in_bytes_q, out_bytes_q;
    logic [5:0]  nwords_q;
    logic [5:0]  ld_cnt;

    // ---------------------------------------------------------------- 缓冲
    logic [63:0] in_mem  [0:1023];
    logic [63:0] out_mem [0:1023];
    logic [63:0] inw_q   [0:19];      // 启动时预读的输入字（最多 160 字节 = 20 字）
    logic [63:0] outw_q  [0:7];

    logic        in_rd_en;
    logic [9:0]  in_rd_addr;
    logic [63:0] in_rd_data;

    always_ff @(posedge clk) begin
        if (in_we)       in_mem[in_waddr]   <= in_wdata;
        if (in_rd_en)    in_rd_data         <= in_mem[in_rd_addr];
        if (out_we)      out_mem[out_waddr] <= out_wdata;
        out_rdata <= out_mem[out_raddr];
    end

    // ---------------------------------------------------------------- 寄存器堆
    logic [255:0] v [0:23];
    // v[0..4]   输入标量 / 坐标
    // v[5..6]   scalar_multiplier 输出（x, y）；verify 里是 [s]G
    // v[7..15]  中间量
    // v[16..23] 中间量 / 求逆临时

    function automatic logic [63:0] bswap64(input logic [63:0] x);
        for (int i = 0; i < 8; i++)
            bswap64[8*i +: 8] = x[8*(7-i) +: 8];
    endfunction

    function automatic logic [255:0] in_vec(input logic [4:0] base);
        in_vec = {bswap64(inw_q[base]), bswap64(inw_q[base+1]),
                  bswap64(inw_q[base+2]), bswap64(inw_q[base+3])};
    endfunction

    // ---------------------------------------------------------------- 模乘 / 模加减单元
    logic         mn_sv;
    logic [255:0] mn_a_q, mn_b_q, mn_res;
    logic         mn_mv;
    logic [4:0]   mn_dst_q;
    logic [7:0]   mn_ret_q;

    modular_multiplier #(.MODULUS(N), .M0_INV(M0_INV_N)) u_muln (
        .clk(clk), .rst(rst), .s_valid(mn_sv), .a(mn_a_q), .b(mn_b_q),
        .m_valid(mn_mv), .result(mn_res)
    );

    logic         mp_sv;
    logic [255:0] mp_a_q, mp_b_q, mp_res;
    logic         mp_mv;
    logic [4:0]   mp_dst_q;
    logic [7:0]   mp_ret_q;

    // 模 p 的模乘不再单独实例化：S3-G3（2026-12-23）起借 u_sm → u_point 里的那一份。
    // 本模块的 S_MULP 和标量乘（S_SM_*）在状态机上互斥，借用期间 u_sm 一定是 busy = 0。
    // 省下一份 modular_multiplier（p 类 224 DSP，见 elliptic/AGENTS.md）。

    logic         ad_a_op;
    logic [255:0] ad_a_q, ad_b_q;
    logic [4:0]   ad_dst_q;
    logic [7:0]   ad_ret_q;

    logic         adn_sv, adn_mv;
    logic [255:0] adn_res;
    modular_adder #(.MODULUS(N)) u_addn (
        .clk(clk), .rst(rst), .s_valid(adn_sv), .op(ad_a_op),
        .a(ad_a_q), .b(ad_b_q), .m_valid(adn_mv), .result(adn_res)
    );

    logic         adp_sv, adp_mv;
    logic [255:0] adp_res;
    modular_adder #(.MODULUS(P)) u_addp (
        .clk(clk), .rst(rst), .s_valid(adp_sv), .op(ad_a_op),
        .a(ad_a_q), .b(ad_b_q), .m_valid(adp_mv), .result(adp_res)
    );

    assign mn_sv  = (st == S_MULN);
    assign mp_sv  = (st == S_MULP);
    assign adn_sv = (st == S_ADDN);
    assign adp_sv = (st == S_ADDP);

    // ---------------------------------------------------------------- 标量乘单元
    logic         sm_start;
    logic [255:0] sm_scalar_q, sm_px_q, sm_py_q;
    logic         sm_use_base_q;
    logic [4:0]   sm_xdst_q, sm_ydst_q;
    logic [7:0]   sm_ret_q;
    logic [7:0]   sm_err_q;
    logic         sm_busy, sm_done;
    logic [7:0]   sm_err;
    logic [255:0] sm_out_x, sm_out_y;

    assign sm_start = (st == S_SM_ISSUE);
    wire _unused_sm_busy = &{1'b0, sm_busy};

    scalar_multiplier #(.MUL_LAT(31)) u_sm (
        .clk(clk), .rst(rst), .start(sm_start),
        .scalar(sm_scalar_q), .use_base(sm_use_base_q),
        .point_x(sm_px_q), .point_y(sm_py_q),
        .busy(sm_busy), .done(sm_done), .err(sm_err),
        .out_x(sm_out_x), .out_y(sm_out_y),
        .ext_mul_sv(mp_sv), .ext_mul_a(mp_a_q), .ext_mul_b(mp_b_q),
        .ext_mul_mv(mp_mv), .ext_mul_r(mp_res)
    );

    // ---------------------------------------------------------------- 求逆子状态机（模 p，4 位窗口）
    logic [255:0] inv_src_q;
    logic [4:0]   inv_dst_q;
    logic [7:0]   inv_ret_q;
    logic [255:0] inv_tbl [1:15];
    logic [255:0] inv_acc;
    logic [4:0]   inv_cnt;
    logic [1:0]   sqc;
    logic [5:0]   wi;

    wire [3:0] inv_digit = FERMAT_E[wi * 4 +: 4];

    // ---------------------------------------------------------------- 输出选择
    logic [4:0] out_src0_q, out_src1_q;
    logic [3:0] out_nwords_q;
    logic [3:0] out_cnt;

    always_comb begin
        out_we    = 1'b0;
        out_waddr = 10'd0;
        out_wdata = 64'd0;
        if (st == S_WRITE) begin
            out_we    = 1'b1;
            out_waddr = 10'(out_cnt);
            out_wdata = outw_q[out_cnt[2:0]];
        end
    end

    always_comb begin
        in_rd_en   = (st == S_LD_ISSUE);
        in_rd_addr = 10'(ld_cnt);
    end

    // ---------------------------------------------------------------- 主状态机
    always_ff @(posedge clk) begin
        if (rst) begin
            st        <= S_IDLE;
            err_r     <= 8'd0;
            cyc_q     <= 32'd0;
            op_q      <= 4'd0;
            alg_q     <= 8'd0;
            in_bytes_q <= 16'd0;
            out_bytes_q <= 16'd0;
            nwords_q  <= 6'd0;
            ld_cnt    <= 6'd0;
            sm_err_q  <= 8'd0;
            out_cnt   <= 4'd0;
            inv_cnt   <= 5'd0;
            sqc       <= 2'd0;
            wi        <= 6'd0;
            mn_dst_q  <= 5'd0; mn_ret_q <= 8'd0;
            mp_dst_q  <= 5'd0; mp_ret_q <= 8'd0;
            ad_dst_q  <= 5'd0; ad_ret_q <= 8'd0;
            ad_a_op   <= 1'b0;
            sm_xdst_q <= 5'd0; sm_ydst_q <= 5'd0; sm_ret_q <= 8'd0;
            inv_dst_q <= 5'd0; inv_ret_q <= 8'd0;
            out_src0_q <= 5'd0; out_src1_q <= 5'd0; out_nwords_q <= 4'd0;
        end else begin
            if (st != S_IDLE && st != S_DONE)
                cyc_q <= cyc_q + 32'd1;

            case (st)
                // ---------------------------------------------------- 启动与检查
                S_IDLE: begin
                    if (start) begin
                        op_q        <= opcode;
                        alg_q       <= alg;
                        in_bytes_q  <= in_bytes;
                        out_bytes_q <= out_bytes;
                        err_r       <= 8'd0;
                        cyc_q       <= 32'd0;
                        st          <= S_CHK;
                    end
                end

                S_CHK: begin
                    logic ok;
                    ok = 1'b1;
                    if (alg_q != 8'h21) begin
                        err_r <= E_ALG;
                        st    <= S_DONE;
                    end else if (!(op_q == 4'd1 || op_q == 4'd4 || op_q == 4'd5 || op_q == 4'd6)) begin
                        err_r <= E_OPCODE;
                        st    <= S_DONE;
                    end else begin
                        case (op_q)
                            4'd1: ok = (in_bytes_q == 16'd32)  && (out_bytes_q >= 16'd64);
                            4'd4: ok = (in_bytes_q == 16'd128) && (out_bytes_q >= 16'd64);
                            4'd5: ok = (in_bytes_q == 16'd160) && (out_bytes_q >= 16'd1);
                            default: ok = (in_bytes_q == 16'd96) && (out_bytes_q >= 16'd64);
                        endcase
                        if (!ok) begin
                            err_r <= E_LENGTH;
                            st    <= S_DONE;
                        end else begin
                            nwords_q <= 6'(in_bytes_q >> 3);
                            ld_cnt   <= 6'd0;
                            st       <= S_LD_ISSUE;
                        end
                    end
                end

                // ---------------------------------------------------- 预读输入字
                S_LD_ISSUE: st <= S_LD_CAP;

                S_LD_CAP: begin
                    inw_q[ld_cnt[4:0]] <= in_rd_data;
                    if (ld_cnt == nwords_q - 6'd1) begin
                        st <= S_LOAD_V;
                    end else begin
                        ld_cnt <= ld_cnt + 6'd1;
                        st     <= S_LD_ISSUE;
                    end
                end

                S_LOAD_V: begin
                    case (op_q)
                        4'd1: begin
                            v[0] <= in_vec(5'd0);
                            st   <= S_KEY_CHK;
                        end
                        4'd4: begin
                            v[0] <= in_vec(5'd0);
                            v[1] <= in_vec(5'd4);
                            v[2] <= in_vec(5'd8);
                            v[3] <= in_vec(5'd12);
                            st   <= S_SIGN_CHK;
                        end
                        4'd5: begin
                            v[0] <= in_vec(5'd0);
                            v[1] <= in_vec(5'd4);
                            v[2] <= in_vec(5'd8);
                            v[3] <= in_vec(5'd12);
                            v[4] <= in_vec(5'd16);
                            st   <= S_VER_CHK;
                        end
                        default: begin
                            v[0] <= in_vec(5'd0);
                            v[1] <= in_vec(5'd4);
                            v[2] <= in_vec(5'd8);
                            st   <= S_SMUL_CHK;
                        end
                    endcase
                end

                // ---------------------------------------------------- keygen
                S_KEY_CHK: begin
                    if (v[0] == 256'd0 || v[0] >= N) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        sm_scalar_q   <= v[0];
                        sm_use_base_q <= 1'b1;
                        sm_px_q       <= 256'd0;
                        sm_py_q       <= 256'd0;
                        sm_xdst_q     <= 5'd5;
                        sm_ydst_q     <= 5'd6;
                        sm_ret_q      <= S_KEY_OUT;
                        st            <= S_SM_ISSUE;
                    end
                end

                S_KEY_OUT: begin
                    if (sm_err_q != 8'd0) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        out_src0_q  <= 5'd5;
                        out_src1_q  <= 5'd6;
                        out_nwords_q <= 4'd8;
                        out_cnt     <= 4'd0;
                        st          <= S_PREP;
                    end
                end

                // ---------------------------------------------------- scalar_mul
                S_SMUL_CHK: begin
                    sm_scalar_q   <= v[0];
                    sm_use_base_q <= 1'b0;
                    sm_px_q       <= v[1];
                    sm_py_q       <= v[2];
                    sm_xdst_q     <= 5'd5;
                    sm_ydst_q     <= 5'd6;
                    sm_ret_q      <= S_SMUL_OUT;
                    st            <= S_SM_ISSUE;
                end

                S_SMUL_OUT: begin
                    if (sm_err_q != 8'd0) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        out_src0_q  <= 5'd5;
                        out_src1_q  <= 5'd6;
                        out_nwords_q <= 4'd8;
                        out_cnt     <= 4'd0;
                        st          <= S_PREP;
                    end
                end

                // ---------------------------------------------------- sign
                S_SIGN_CHK: begin
                    if (v[0] == 256'd0 || v[0] >= N ||
                        v[1] == 256'd0 || v[1] >= N ||
                        v[3] == 256'd0 || v[3] >= N) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        // v[7] = dinv · R mod n
                        mn_a_q <= v[1]; mn_b_q <= MONT_R2_N; mn_dst_q <= 5'd7; mn_ret_q <= S_SIGN_T1;
                        st <= S_MULN;
                    end
                end

                S_SIGN_T1: begin
                    // v[9] = (d + 1) mod n
                    ad_a_q <= v[0]; ad_b_q <= 256'd1; ad_a_op <= 1'b0; ad_dst_q <= 5'd9; ad_ret_q <= S_SIGN_CHK2;
                    st <= S_ADDN;
                end

                S_SIGN_CHK2: begin
                    // v[10] = (1 + d)·dinv mod n
                    mn_a_q <= v[9]; mn_b_q <= v[7]; mn_dst_q <= 5'd10; mn_ret_q <= S_SIGN_CHK3;
                    st <= S_MULN;
                end

                S_SIGN_CHK3: begin
                    if (v[10] != 256'd1) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        // v[8] = d · R mod n
                        mn_a_q <= v[0]; mn_b_q <= MONT_R2_N; mn_dst_q <= 5'd8; mn_ret_q <= S_SIGN_SM;
                        st <= S_MULN;
                    end
                end

                S_SIGN_SM: begin
                    sm_scalar_q   <= v[3];
                    sm_use_base_q <= 1'b1;
                    sm_px_q       <= 256'd0;
                    sm_py_q       <= 256'd0;
                    sm_xdst_q     <= 5'd5;      // x1
                    sm_ydst_q     <= 5'd6;
                    sm_ret_q      <= S_SIGN_R;
                    st            <= S_SM_ISSUE;
                end

                S_SIGN_R: begin
                    if (sm_err_q != 8'd0) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        // e < 2^256 < 2n、x1 < p < 2n，各减一次 n 就归约到 [0, n)
                        v[12] <= (v[2] >= N) ? (v[2] - N) : v[2];
                        v[13] <= (v[5] >= N) ? (v[5] - N) : v[5];
                        st    <= S_SIGN_R2;
                    end
                end

                S_SIGN_R2: begin
                    // v[14] = r = (e + x1) mod n
                    ad_a_q <= v[12]; ad_b_q <= v[13]; ad_a_op <= 1'b0; ad_dst_q <= 5'd14; ad_ret_q <= S_SIGN_RCHK;
                    st <= S_ADDN;
                end

                S_SIGN_RCHK: begin
                    if (v[14] == 256'd0) begin
                        err_r <= E_RETRY;
                        st    <= S_DONE;
                    end else begin
                        // v[9] = (r + k) mod n
                        ad_a_q <= v[14]; ad_b_q <= v[3]; ad_a_op <= 1'b0; ad_dst_q <= 5'd9; ad_ret_q <= S_SIGN_TCHK;
                        st <= S_ADDN;
                    end
                end

                S_SIGN_TCHK: begin
                    if (v[9] == 256'd0) begin
                        err_r <= E_RETRY;
                        st    <= S_DONE;
                    end else begin
                        // v[10] = r·d mod n
                        mn_a_q <= v[14]; mn_b_q <= v[8]; mn_dst_q <= 5'd10; mn_ret_q <= S_SIGN_DIFF;
                        st <= S_MULN;
                    end
                end

                S_SIGN_DIFF: begin
                    // v[11] = (k − r·d) mod n
                    ad_a_q <= v[3]; ad_b_q <= v[10]; ad_a_op <= 1'b1; ad_dst_q <= 5'd11; ad_ret_q <= S_SIGN_S;
                    st <= S_ADDN;
                end

                S_SIGN_S: begin
                    // v[15] = s = dinv·(k − r·d) mod n
                    mn_a_q <= v[11]; mn_b_q <= v[7]; mn_dst_q <= 5'd15; mn_ret_q <= S_SIGN_SCHK;
                    st <= S_MULN;
                end

                S_SIGN_SCHK: begin
                    if (v[15] == 256'd0) begin
                        err_r <= E_RETRY;
                        st    <= S_DONE;
                    end else begin
                        out_src0_q  <= 5'd14;
                        out_src1_q  <= 5'd15;
                        out_nwords_q <= 4'd8;
                        out_cnt     <= 4'd0;
                        st          <= S_PREP;
                    end
                end

                // ---------------------------------------------------- verify
                S_VER_CHK: begin
                    if (v[0] >= P || v[1] >= P) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        // 公钥在曲线上检查：v[7]=xm、v[8]=ym、v[9]=y²、v[10]=x²、v[11]=x³
                        mp_a_q <= v[0]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd7; mp_ret_q <= S_VER_C1;
                        st <= S_MULP;
                    end
                end

                S_VER_C1: begin
                    mp_a_q <= v[1]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd8; mp_ret_q <= S_VER_C2;
                    st <= S_MULP;
                end

                S_VER_C2: begin
                    mp_a_q <= v[8]; mp_b_q <= v[8]; mp_dst_q <= 5'd9; mp_ret_q <= S_VER_C3;
                    st <= S_MULP;
                end

                S_VER_C3: begin
                    mp_a_q <= v[7]; mp_b_q <= v[7]; mp_dst_q <= 5'd10; mp_ret_q <= S_VER_C4;
                    st <= S_MULP;
                end

                S_VER_C4: begin
                    mp_a_q <= v[10]; mp_b_q <= v[7]; mp_dst_q <= 5'd11; mp_ret_q <= S_VER_C5;
                    st <= S_MULP;
                end

                S_VER_C5: begin
                    ad_a_q <= v[7]; ad_b_q <= v[7]; ad_a_op <= 1'b0; ad_dst_q <= 5'd12; ad_ret_q <= S_VER_C6;
                    st <= S_ADDP;
                end

                S_VER_C6: begin
                    ad_a_q <= v[12]; ad_b_q <= v[7]; ad_a_op <= 1'b0; ad_dst_q <= 5'd12; ad_ret_q <= S_VER_C7;
                    st <= S_ADDP;
                end

                S_VER_C7: begin
                    ad_a_q <= v[11]; ad_b_q <= v[12]; ad_a_op <= 1'b1; ad_dst_q <= 5'd13; ad_ret_q <= S_VER_C8;
                    st <= S_ADDP;
                end

                S_VER_C8: begin
                    ad_a_q <= v[13]; ad_b_q <= MONT_B_P; ad_a_op <= 1'b0; ad_dst_q <= 5'd13; ad_ret_q <= S_VER_C9;
                    st <= S_ADDP;
                end

                S_VER_C9: begin
                    if (v[9] != v[13]) begin
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        st <= S_VER_RANGE;
                    end
                end

                S_VER_RANGE: begin
                    if (v[3] == 256'd0 || v[3] >= N || v[4] == 256'd0 || v[4] >= N) begin
                        st <= S_VER_V0;
                    end else begin
                        // v[9] = t = (r + s) mod n
                        ad_a_q <= v[3]; ad_b_q <= v[4]; ad_a_op <= 1'b0; ad_dst_q <= 5'd9; ad_ret_q <= S_VER_TCHK;
                        st <= S_ADDN;
                    end
                end

                S_VER_TCHK: begin
                    if (v[9] == 256'd0) begin
                        st <= S_VER_V0;
                    end else begin
                        // [s]G → v[5], v[6]
                        sm_scalar_q   <= v[4];
                        sm_use_base_q <= 1'b1;
                        sm_px_q       <= 256'd0;
                        sm_py_q       <= 256'd0;
                        sm_xdst_q     <= 5'd5;
                        sm_ydst_q     <= 5'd6;
                        sm_ret_q      <= S_VER_SM2;
                        st            <= S_SM_ISSUE;
                    end
                end

                S_VER_SM2: begin
                    if (sm_err_q != 8'd0) begin
                        // [s]G 合法输入下不会失败
                        err_r <= E_INPUT;
                        st    <= S_DONE;
                    end else begin
                        // [t]P → v[10], v[11]
                        sm_scalar_q   <= v[9];
                        sm_use_base_q <= 1'b0;
                        sm_px_q       <= v[0];
                        sm_py_q       <= v[1];
                        sm_xdst_q     <= 5'd10;
                        sm_ydst_q     <= 5'd11;
                        sm_ret_q      <= S_VER_ADD0;
                        st            <= S_SM_ISSUE;
                    end
                end

                S_VER_ADD0: begin
                    if (sm_err_q != 8'd0) begin
                        // 输入已校验过，只可能是结果 Z = 0（无穷远点）：R = [s]G
                        v[20] <= v[5];
                        st    <= S_VER_FINAL;
                    end else if (v[5] == v[10]) begin
                        if (v[6] != v[11]) begin
                            st <= S_VER_V0;          // 互为相反数 → R = O
                        end else begin
                            // 倍点：v[12] = x1m
                            mp_a_q <= v[5]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd12; mp_ret_q <= S_VER_D1;
                            st <= S_MULP;
                        end
                    end else begin
                        // 一般点加：v[12] = x1m
                        mp_a_q <= v[5]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd12; mp_ret_q <= S_VER_A1;
                        st <= S_MULP;
                    end
                end

                // ---- 倍点分支（P1 == P2）
                S_VER_D1: begin
                    mp_a_q <= v[6]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd13; mp_ret_q <= S_VER_D2;
                    st <= S_MULP;
                end

                S_VER_D2: begin
                    mp_a_q <= v[12]; mp_b_q <= v[12]; mp_dst_q <= 5'd16; mp_ret_q <= S_VER_D3;
                    st <= S_MULP;
                end

                S_VER_D3: begin
                    ad_a_q <= v[16]; ad_b_q <= MONT_ONE_P; ad_a_op <= 1'b1; ad_dst_q <= 5'd16; ad_ret_q <= S_VER_D4;
                    st <= S_ADDP;
                end

                S_VER_D4: begin
                    mp_a_q <= v[16]; mp_b_q <= MONT_3_P; mp_dst_q <= 5'd16; mp_ret_q <= S_VER_D5;
                    st <= S_MULP;
                end

                S_VER_D5: begin
                    v[14] <= v[12];   // 倍点时 x2m = x1m，供后面统一算 x3
                    ad_a_q <= v[13]; ad_b_q <= v[13]; ad_a_op <= 1'b0; ad_dst_q <= 5'd17; ad_ret_q <= S_VER_D6;
                    st <= S_ADDP;
                end

                S_VER_D6: begin
                    inv_src_q <= v[17]; inv_dst_q <= 5'd18; inv_ret_q <= S_VER_D7;
                    st <= S_INV_START;
                end

                S_VER_D7: begin
                    mp_a_q <= v[16]; mp_b_q <= v[18]; mp_dst_q <= 5'd19; mp_ret_q <= S_VER_F1;
                    st <= S_MULP;
                end

                // ---- 一般点加分支
                S_VER_A1: begin
                    mp_a_q <= v[6]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd13; mp_ret_q <= S_VER_A2;
                    st <= S_MULP;
                end

                S_VER_A2: begin
                    mp_a_q <= v[10]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd14; mp_ret_q <= S_VER_A3;
                    st <= S_MULP;
                end

                S_VER_A3: begin
                    mp_a_q <= v[11]; mp_b_q <= MONT_R2_P; mp_dst_q <= 5'd15; mp_ret_q <= S_VER_A4;
                    st <= S_MULP;
                end

                S_VER_A4: begin
                    ad_a_q <= v[15]; ad_b_q <= v[13]; ad_a_op <= 1'b1; ad_dst_q <= 5'd16; ad_ret_q <= S_VER_A5;
                    st <= S_ADDP;
                end

                S_VER_A5: begin
                    ad_a_q <= v[14]; ad_b_q <= v[12]; ad_a_op <= 1'b1; ad_dst_q <= 5'd17; ad_ret_q <= S_VER_A6;
                    st <= S_ADDP;
                end

                S_VER_A6: begin
                    inv_src_q <= v[17]; inv_dst_q <= 5'd18; inv_ret_q <= S_VER_A7;
                    st <= S_INV_START;
                end

                S_VER_A7: begin
                    mp_a_q <= v[16]; mp_b_q <= v[18]; mp_dst_q <= 5'd19; mp_ret_q <= S_VER_F1;
                    st <= S_MULP;
                end

                // ---- 两条分支共用：lambda 在 v[19]
                S_VER_F1: begin
                    mp_a_q <= v[19]; mp_b_q <= v[19]; mp_dst_q <= 5'd20; mp_ret_q <= S_VER_F2;
                    st <= S_MULP;
                end

                S_VER_F2: begin
                    ad_a_q <= v[20]; ad_b_q <= v[12]; ad_a_op <= 1'b1; ad_dst_q <= 5'd20; ad_ret_q <= S_VER_F3;
                    st <= S_ADDP;
                end

                S_VER_F3: begin
                    ad_a_q <= v[20]; ad_b_q <= v[14]; ad_a_op <= 1'b1; ad_dst_q <= 5'd20; ad_ret_q <= S_VER_F4;
                    st <= S_ADDP;
                end

                S_VER_F4: begin
                    // 出 Montgomery 形式：x3 = x3m · 1 · R⁻¹
                    mp_a_q <= v[20]; mp_b_q <= 256'd1; mp_dst_q <= 5'd20; mp_ret_q <= S_VER_FINAL;
                    st <= S_MULP;
                end

                S_VER_FINAL: begin
                    v[21] <= (v[2] >= N) ? (v[2] - N) : v[2];      // e mod n
                    v[22] <= (v[20] >= N) ? (v[20] - N) : v[20];   // x3 mod n
                    st    <= S_VER_ADDR;
                end

                S_VER_ADDR: begin
                    ad_a_q <= v[21]; ad_b_q <= v[22]; ad_a_op <= 1'b0; ad_dst_q <= 5'd23; ad_ret_q <= S_VER_CMP;
                    st <= S_ADDN;
                end

                S_VER_CMP: begin
                    if (v[23] == v[3]) st <= S_VER_V1;
                    else               st <= S_VER_V0;
                end

                S_VER_V0: begin
                    v[0] <= 256'd0;
                    out_src0_q   <= 5'd0;
                    out_src1_q   <= 5'd0;
                    out_nwords_q <= 4'd1;
                    out_cnt      <= 4'd0;
                    st           <= S_PREP;
                end

                S_VER_V1: begin
                    v[0] <= 256'd1;
                    out_src0_q   <= 5'd0;
                    out_src1_q   <= 5'd0;
                    out_nwords_q <= 4'd1;
                    out_cnt      <= 4'd0;
                    st           <= S_PREP;
                end

                // ---------------------------------------------------- 输出
                S_PREP: begin
                    for (int i = 0; i < 4; i++) begin
                        outw_q[i]   <= bswap64(64'(v[out_src0_q] >> (64 * (3 - i))));
                        outw_q[4+i] <= bswap64(64'(v[out_src1_q] >> (64 * (3 - i))));
                    end
                    if (out_nwords_q == 4'd1)
                        outw_q[0] <= {56'd0, v[out_src0_q][7:0]};
                    st <= S_WRITE;
                end

                S_WRITE: begin
                    if (out_cnt == out_nwords_q - 4'd1) begin
                        st <= S_DONE;
                    end else begin
                        out_cnt <= out_cnt + 4'd1;
                    end
                end

                // ---------------------------------------------------- 通用运算引擎
                S_MULN: st <= S_MULN_W;
                S_MULN_W: if (mn_mv) begin
                    v[mn_dst_q] <= mn_res;
                    st <= mn_ret_q;
                end

                S_MULP: st <= S_MULP_W;
                S_MULP_W: if (mp_mv) begin
                    v[mp_dst_q] <= mp_res;
                    st <= mp_ret_q;
                end

                S_ADDN: st <= S_ADDN_W;
                S_ADDN_W: if (adn_mv) begin
                    v[ad_dst_q] <= adn_res;
                    st <= ad_ret_q;
                end

                S_ADDP: st <= S_ADDP_W;
                S_ADDP_W: if (adp_mv) begin
                    v[ad_dst_q] <= adp_res;
                    st <= ad_ret_q;
                end

                S_SM_ISSUE: st <= S_SM_WAIT;
                S_SM_WAIT: if (sm_done) begin
                    v[sm_xdst_q] <= sm_out_x;
                    v[sm_ydst_q] <= sm_out_y;
                    sm_err_q     <= sm_err;
                    st           <= sm_ret_q;
                end

                // ---------------------------------------------------- 模 p 求逆（4 位窗口）
                S_INV_START: begin
                    inv_tbl[1] <= inv_src_q;
                    inv_cnt    <= 5'd1;
                    st         <= S_INV_TBL_N;
                end

                S_INV_TBL_N: begin
                    if (inv_cnt == 5'd15) begin
                        inv_acc <= (FERMAT_TOP == 4'd0) ? MONT_ONE_P : inv_tbl[FERMAT_TOP];
                        wi      <= 6'd62;
                        sqc     <= 2'd0;
                        st      <= S_INV_SQ_C;
                    end else begin
                        mp_a_q <= inv_tbl[inv_cnt]; mp_b_q <= inv_src_q;
                        mp_dst_q <= 5'd23; mp_ret_q <= S_INV_TBL_S;
                        st <= S_MULP;
                    end
                end

                S_INV_TBL_S: begin
                    inv_tbl[inv_cnt + 5'd1] <= v[23];
                    inv_cnt <= inv_cnt + 5'd1;
                    st      <= S_INV_TBL_N;
                end

                S_INV_SQ_C: begin
                    mp_a_q <= inv_acc; mp_b_q <= inv_acc;
                    mp_dst_q <= 5'd23; mp_ret_q <= S_INV_SQ_S;
                    st <= S_MULP;
                end

                S_INV_SQ_S: begin
                    inv_acc <= v[23];
                    if (sqc == 2'd3) begin
                        st <= S_INV_WM_C;
                    end else begin
                        sqc <= sqc + 2'd1;
                        st  <= S_INV_SQ_C;
                    end
                end

                S_INV_WM_C: begin
                    if (inv_digit == 4'd0) begin
                        st <= S_INV_NEXT;
                    end else begin
                        mp_a_q <= inv_acc; mp_b_q <= inv_tbl[inv_digit];
                        mp_dst_q <= 5'd23; mp_ret_q <= S_INV_WM_S;
                        st <= S_MULP;
                    end
                end

                S_INV_WM_S: begin
                    inv_acc <= v[23];
                    st      <= S_INV_NEXT;
                end

                S_INV_NEXT: begin
                    if (wi == 6'd0) begin
                        v[inv_dst_q] <= inv_acc;
                        st <= inv_ret_q;
                    end else begin
                        wi  <= wi - 6'd1;
                        sqc <= 2'd0;
                        st  <= S_INV_SQ_C;
                    end
                end

                // ---------------------------------------------------- 结束
                S_DONE: st <= S_IDLE;

                default: st <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
