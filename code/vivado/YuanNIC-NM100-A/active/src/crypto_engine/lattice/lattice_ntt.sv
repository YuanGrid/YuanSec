// 256 点 NTT / 逆 NTT 单元（FIPS 203 第 4.3 节、FIPS 204 算法 41）
//
// 结构：4 体 BRAM（polynomial_memory）+ 2 蝶形/拍的 ntt_butterfly + twiddle ROM + 控制器。
// 一层 64 拍（每拍 2 个蝶形 = 4 个系数），ML-KEM 7 层、ML-DSA 8 层；逆变换末尾再走 128 拍缩放（每拍 2 个系数乘 n⁻¹）。
// 读地址经 7 拍（BRAM 读 1 拍 + 蝶形 6 拍）后随结果一起回来写回；层与层之间留 7 拍空档，
// 等上一层的最后一次写回落进 BRAM 再开始下一层的读。
//
// 层号与跨度（p 是蝶形跨度指数，L = 2^p）：
//   正向第 i 层 p = 7 − i；逆向第 i 层 p = i + 1（ML-KEM，i = 0..6）/ p = i（ML-DSA，i = 0..7）。
//   p ≥ 1：每层 2^(7−p) 个块，每块 L/2 拍，每拍两个蝶形对 (a, a+L) 和 (a+1, a+L+1)；
//   p = 0（只有 ML-DSA 有）：块长 2，每拍 4 个连续系数 base..base+3，两对 (base,base+1)(base+2,base+3)。
//   twiddle 序号：正向 I0 + 块号，逆向 2·I0 − 1 − 块号，I0 = 2^(7−p)，和标准 zeta 表下标一致；正逆共用一张表。
//
// 数据接口（都是 [0, q) 的规范值）：
//   装载：load_valid 一拍送 4 个系数，load_offset = 第一个系数的下标 / 4。
//   卸载：out_valid / out_offset / out_data 同格式，64 拍送完 256 个。
//          center_out = 1 时卸载值取 MOD±（(−q/2, q/2] 的补码），ML-DSA 送给控制器的是这个形式。
// 时序：装载 64 拍 → start → busy 期间变换 → done（一拍脉冲）→ 卸载 64 拍。busy 期间 start 被忽略。
//   实测周期数（cycles 端口，从 start 到 done）：KEM 正向 561、KEM 逆向 696、DSA 正向 632、DSA 逆向 767。
// 参考模型：code/pqc/simulator/polynomial_ring.c（KEM）；DSA 用仿真里的 Python 参考实现（FIPS 204 算法 41）。
// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
`timescale 1ns / 1ps
`default_nettype none

module lattice_ntt #(
    parameter int Q       = 3329,       // 3329（ML-KEM）或 8380417（ML-DSA）
    parameter int COEFF_W = 12          // 12（KEM）/ 23（DSA）
) (
    input  wire                    clk,
    input  wire                    rst,            // 同步复位，高有效
    // 装载（系数下标 = 4·load_offset + [0..3]）
    input  wire                    load_valid,
    input  wire [5:0]              load_offset,
    input  wire [3:0][COEFF_W-1:0] load_data,
    // 控制
    input  wire                    start,          // 一拍脉冲
    input  wire                    inverse,        // 0 正向、1 逆向（start 时锁存）
    input  wire [3:0]              layers,         // 蝶形层数：ML-KEM 7、ML-DSA 8（start 时锁存）
    input  wire                    do_scale,       // 逆变换末尾乘 n⁻¹（start 时锁存）
    input  wire                    center_out,     // 卸载值取 MOD±（start 时锁存）
    // 卸载
    output wire                    out_valid,
    output wire [5:0]              out_offset,
    output logic [3:0][COEFF_W-1:0] out_data,
    // 状态
    output wire                    busy,
    output wire                    done,           // 一拍脉冲
    output wire [15:0]             cycles          // 本次从 start 到 done 的拍数
);

    localparam int  TW_W   = (Q == 3329) ? 7 : 8;
    localparam int  N_INV  = (Q == 3329) ? 3303 : 8347681;
    localparam bit  IS_KEM = (Q == 3329);
    localparam int  AD_DLY = 7;                    // 读地址 → 写回的有效地址延迟（蝶形 6 拍 + BRAM 读 1 拍）
    localparam int  GAP    = 7;                    // 层间空档：等上一层的写回全部落进 BRAM

    localparam logic [1:0] MODE_FORWARD = 2'd0;
    localparam logic [1:0] MODE_INVERSE = 2'd1;
    localparam logic [1:0] MODE_SCALE   = 2'd2;

    typedef enum logic [2:0] {
        S_IDLE   = 3'd0,
        S_RUN    = 3'd1,          // 一层 64 拍
        S_GAP    = 3'd2,          // 层间空档 7 拍
        S_SCALE  = 3'd3,          // 128 拍
        S_UNLOAD = 3'd4,          // 64 拍
        S_DONE   = 3'd5
    } state_t;

    state_t      state_q;
    logic [3:0]  layer_q;         // 当前层号
    logic [3:0]  p_q;             // 当前层的跨度指数
    logic [6:0]  s_q;             // 层内拍号 0..63
    logic [6:0]  sc_q;            // 缩放拍号 0..127
    logic [5:0]  ul_q;            // 卸载拍号 0..63
    logic [3:0]  gap_q;
    logic [3:0]  layers_q;
    logic        inv_q, scale_req_q, scale_done_q, center_q;
    logic [15:0] cyc_q;

    // ---------------------------------------------------------------- 层内地址与 twiddle
    logic [7:0]      blk_w, j_w, base_w, l_w;
    logic [7:0]      i0_w;
    logic [TW_W-1:0] tw_a_w, tw_b_w;
    logic [3:0][7:0] run_addr;

    always_comb begin
        // L = 2^p、I0 = 2^(7−p)
        blk_w = '0;
        j_w   = '0;
        l_w  = 8'd1 << p_q;
        i0_w = 8'd128 >> p_q;
        if (p_q == 4'd0) begin
            base_w   = '0;
            run_addr = {8'(s_q) * 8'd4 + 8'd3, 8'(s_q) * 8'd4 + 8'd2,
                        8'(s_q) * 8'd4 + 8'd1, 8'(s_q) * 8'd4};
            tw_a_w   = inv_q ? (TW_W'(8'd255) - (TW_W'(s_q) << 1))
                             : (TW_W'(8'd128) + (TW_W'(s_q) << 1));
            tw_b_w   = inv_q ? (tw_a_w - 1'b1) : (tw_a_w + 1'b1);
        end else begin
            // 块号 = s / (L/2)，块内拍号 = s % (L/2)，j = 2 × 块内拍号
            blk_w    = 8'(8'(s_q) >> (p_q - 4'd1));
            j_w      = 8'((8'(s_q) & ((8'd1 << (p_q - 4'd1)) - 8'd1)) << 1);
            base_w   = 8'(blk_w << (p_q + 4'd1));
            run_addr = {base_w + j_w + l_w + 8'd1, base_w + j_w + 8'd1,
                        base_w + j_w + l_w,         base_w + j_w};
            tw_a_w   = inv_q ? ((TW_W'(i0_w << 1) - 1'b1) - TW_W'(blk_w))
                             : (TW_W'(i0_w) + TW_W'(blk_w));
            tw_b_w   = tw_a_w;
        end
    end

    logic [7:0] sc_addr_0, sc_addr_1;
    always_comb begin
        sc_addr_0 = {1'b0, sc_q} << 1;
        sc_addr_1 = sc_addr_0 + 8'd1;
    end

    // 本拍往存储发的读地址、读使能、twiddle 序号、蝶形模式
    logic [3:0]      rd_en;
    logic [3:0][7:0] rd_idx;
    logic [TW_W-1:0] tw_issue;
    logic            issue;
    logic [1:0]      issue_mode;

    always_comb begin
        rd_en      = 4'b0000;
        rd_idx     = '0;
        tw_issue   = '0;
        issue      = 1'b0;
        issue_mode = MODE_FORWARD;
        unique case (state_q)
            S_RUN: begin
                rd_en      = 4'b1111;
                rd_idx     = run_addr;
                tw_issue   = tw_a_w;
                issue      = 1'b1;
                issue_mode = inv_q ? MODE_INVERSE : MODE_FORWARD;
            end
            S_SCALE: begin
                rd_en      = 4'b0101;
                rd_idx     = {8'd0, sc_addr_1, 8'd0, sc_addr_0};   // 端口 2 是第二路的 a
                issue      = 1'b1;
                issue_mode = MODE_SCALE;
            end
            S_UNLOAD: begin
                rd_en  = 4'b1111;
                rd_idx = {8'(ul_q) * 8'd4 + 8'd3, 8'(ul_q) * 8'd4 + 8'd2,
                          8'(ul_q) * 8'd4 + 8'd1, 8'(ul_q) * 8'd4};
            end
            default: begin
            end
        endcase
    end

    // ---------------------------------------------------------------- twiddle ROM
    // 双读口：p = 0 的层两个蝶形对用相邻序号，其余层两对相同。地址打一拍，数据和 BRAM 读数据同拍到达蝶形。
    logic [TW_W-1:0] tw_idx_a_q, tw_idx_b_q;
    logic [COEFF_W-1:0] tw_val_a, tw_val_b;

    always_ff @(posedge clk) begin
        tw_idx_a_q <= tw_issue[TW_W-1:0];
        tw_idx_b_q <= (p_q == 4'd0 && state_q == S_RUN) ? tw_b_w[TW_W-1:0] : tw_issue[TW_W-1:0];
    end

    twiddle_rom #(.Q(Q)) u_twiddle (
        .index_a(tw_idx_a_q), .index_b(tw_idx_b_q),
        .value_a(tw_val_a), .value_b(tw_val_b));

    // ---------------------------------------------------------------- 存储
    logic [3:0]              mem_rd_en, mem_wr_en;
    logic [3:0][7:0]         mem_rd_idx, mem_wr_idx;
    logic [3:0][COEFF_W-1:0] mem_rd_data, mem_wr_data;

    always_comb begin
        mem_rd_en  = rd_en;
        mem_rd_idx = rd_idx;
    end

    polynomial_memory #(.COEFF_W(COEFF_W)) u_mem (
        .clk(clk),
        .rd_en(mem_rd_en), .rd_index(mem_rd_idx), .rd_data(mem_rd_data),
        .wr_en(mem_wr_en), .wr_index(mem_wr_idx), .wr_data(mem_wr_data));

    // ---------------------------------------------------------------- 蝶形
    logic                    bf_in_valid;
    logic [1:0]              bf_mode_q;
    logic [1:0][COEFF_W-1:0] bf_a, bf_b, bf_w;
    logic                    bf_out_valid;
    logic [1:0][COEFF_W-1:0] bf_out_a, bf_out_b;

    always_ff @(posedge clk) begin
        if (rst) bf_in_valid <= 1'b0;
        else     bf_in_valid <= issue;
        bf_mode_q <= issue_mode;
    end

    // 两对的操作数：端口 0/1 是第一对，端口 2/3 是第二对
    always_comb begin
        bf_a = {mem_rd_data[2], mem_rd_data[0]};
        bf_b = {mem_rd_data[3], mem_rd_data[1]};
        bf_w = (bf_mode_q == MODE_SCALE) ? {2{COEFF_W'(N_INV)}}
                                         : {tw_val_b, tw_val_a};
    end

    ntt_butterfly #(.Q(Q), .COEFF_W(COEFF_W)) u_bf (
        .clk(clk), .rst(rst),
        .in_valid(bf_in_valid), .in_mode(bf_mode_q),
        .in_a(bf_a), .in_b(bf_b), .in_w(bf_w),
        .out_valid(bf_out_valid), .out_a(bf_out_a), .out_b(bf_out_b));

    // ---------------------------------------------------------------- 写回：地址 / 掩码 / 有效各延迟 7 拍，和蝶形结果对齐
    logic [AD_DLY-1:0][3:0][7:0] ad_dly;
    logic [AD_DLY-1:0][3:0]      ad_mask;
    logic [AD_DLY-1:0]           ad_vld;

    always_ff @(posedge clk) begin
        ad_dly[0]  <= rd_idx;
        ad_mask[0] <= (state_q == S_SCALE) ? 4'b0101 : 4'b1111;
        ad_vld[0]  <= issue;
        for (int i = 1; i < AD_DLY; i++) begin
            ad_dly[i]  <= ad_dly[i-1];
            ad_mask[i] <= ad_mask[i-1];
            ad_vld[i]  <= ad_vld[i-1];
        end
    end

    always_comb begin
        if (load_valid) begin
            mem_wr_en   = 4'b1111;
            mem_wr_idx  = {8'(load_offset) * 8'd4 + 8'd3, 8'(load_offset) * 8'd4 + 8'd2,
                           8'(load_offset) * 8'd4 + 8'd1, 8'(load_offset) * 8'd4};
            mem_wr_data = load_data;
        end else if (!(ad_vld[AD_DLY-1] & bf_out_valid)) begin
            mem_wr_en   = 4'b0000;                       // 蝶形没出结果（装载 / 空档 / 卸载）就不写
            mem_wr_idx  = '0;
            mem_wr_data = '0;
        end else if (ad_mask[AD_DLY-1] == 4'b0101) begin
            mem_wr_en   = ad_mask[AD_DLY-1];
            mem_wr_idx  = ad_dly[AD_DLY-1];
            mem_wr_data = {COEFF_W'(0), bf_out_a[1], COEFF_W'(0), bf_out_a[0]};
        end else begin
            mem_wr_en   = ad_mask[AD_DLY-1];
            mem_wr_idx  = ad_dly[AD_DLY-1];
            mem_wr_data = {bf_out_b[1], bf_out_a[1], bf_out_b[0], bf_out_a[0]};
        end
    end

    // ---------------------------------------------------------------- 卸载
    logic       out_valid_q;
    logic [5:0] out_off_q;

    always_ff @(posedge clk) begin
        out_valid_q <= (state_q == S_UNLOAD);
        out_off_q   <= ul_q;
    end

    // MOD±：(q−1)/2 < v < q 时输出 v − q 的补码
    function automatic logic [COEFF_W-1:0] center(input logic [COEFF_W-1:0] v);
        logic [COEFF_W-1:0] c;
        c = v;
        if (v > COEFF_W'((Q - 1) / 2)) c = v - COEFF_W'(Q);
        return c;
    endfunction

    always_comb begin
        for (int i = 0; i < 4; i++)
            out_data[i] = center_q ? center(mem_rd_data[i]) : mem_rd_data[i];
    end

    assign out_valid  = out_valid_q;
    assign out_offset = out_off_q;

    // ---------------------------------------------------------------- 主状态机
    always_ff @(posedge clk) begin
        if (rst) begin
            state_q      <= S_IDLE;
            layer_q      <= '0;
            p_q          <= '0;
            s_q          <= '0;
            sc_q         <= '0;
            ul_q         <= '0;
            gap_q        <= '0;
            layers_q     <= '0;
            inv_q        <= 1'b0;
            scale_req_q  <= 1'b0;
            scale_done_q <= 1'b0;
            center_q     <= 1'b0;
            cyc_q        <= '0;
        end else begin
            unique case (state_q)
                S_IDLE: begin
                    if (start) begin
                        state_q      <= S_RUN;
                        layer_q      <= '0;
                        s_q          <= '0;
                        sc_q         <= '0;
                        ul_q         <= '0;
                        inv_q        <= inverse;
                        layers_q     <= layers;
                        scale_req_q  <= do_scale;
                        scale_done_q <= 1'b0;
                        center_q     <= center_out;
                        p_q          <= inverse ? (IS_KEM ? 4'd1 : 4'd0) : 4'd7;
                        cyc_q        <= '0;
                    end
                end
                S_RUN: begin
                    cyc_q <= cyc_q + 16'd1;
                    if (s_q == 7'd63) begin
                        state_q <= S_GAP;
                        gap_q   <= 4'(GAP);
                        s_q     <= '0;
                    end else begin
                        s_q <= s_q + 7'd1;
                    end
                end
                S_GAP: begin
                    cyc_q <= cyc_q + 16'd1;
                    if (gap_q == 4'd1) begin
                        if (layer_q != layers_q - 4'd1) begin
                            layer_q <= layer_q + 4'd1;
                            p_q     <= inv_q ? (IS_KEM ? (layer_q + 4'd2) : (layer_q + 4'd1))
                                             : (4'd7 - (layer_q + 4'd1));
                            state_q <= S_RUN;
                            s_q     <= '0;
                        end else if (scale_req_q && !scale_done_q) begin
                            scale_done_q <= 1'b1;
                            state_q      <= S_SCALE;
                            sc_q         <= '0;
                        end else begin
                            state_q <= S_UNLOAD;
                            ul_q    <= '0;
                        end
                        gap_q <= '0;
                    end else begin
                        gap_q <= gap_q - 4'd1;
                    end
                end
                S_SCALE: begin
                    cyc_q <= cyc_q + 16'd1;
                    if (sc_q == 7'd127) begin
                        state_q <= S_GAP;
                        gap_q   <= 4'(GAP);
                        sc_q    <= '0;
                    end else begin
                        sc_q <= sc_q + 7'd1;
                    end
                end
                S_UNLOAD: begin
                    cyc_q <= cyc_q + 16'd1;
                    if (ul_q == 6'd63) state_q <= S_DONE;
                    else               ul_q    <= ul_q + 6'd1;
                end
                S_DONE: state_q <= S_IDLE;
                default: state_q <= S_IDLE;
            endcase
        end
    end

    assign busy   = (state_q != S_IDLE);
    assign done   = (state_q == S_DONE);
    assign cycles = cyc_q;

endmodule

`default_nettype wire
