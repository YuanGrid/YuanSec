// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// SHA-3 / SHAKE 海绵（FIPS 202 §4、§6）—— ML-KEM（SHA3-256/512、SHAKE128/256）和
// ML-DSA（SHAKE128/256）的哈希 / XOF 引擎。
//
// 一个报文一次走完「吸收 → 挤出」：
//   start=1 一拍：锁存 mode / 速率 / 后缀 / 挤出字数，清吸收计数；
//   mode=0：只吸收（吸收完就回空闲，用于只要内部状态的场合）；
//   mode=1：吸收完自动进挤出，按 out_valid/out_ready 一拍一个 64 位字，共 sq_words 个，最后一个字打 out_last。
// 吸收口是 64 位字流（in_valid/in_data/in_last/in_bytes），**字节序按 FIPS 202**：
//   第一个字节在 in_data 的 [7:0]，第 9 个字节在下一个字的 [7:0]…… 也就是 lane 内小端。
//   海绵内部 lane n（= x+5y）占 state[64n +: 64]，所以一个字正好是一个 lane，吸收就是整字异或，不用交换字节。
//
// 速率 RATE_LANES 是 64 位 lane 数：SHA3-256 / SHAKE256 = 17（1088 位）、SHAKE128 = 21（1344 位）、
// SHA3-512 = 9（576 位）。参数给默认值；start 时 cfg_rate / cfg_suffix 非 0 则以端口为准——
// 这样一份 Keccak 核可以按请求切换四种算法（引擎里省两份 1600 位状态和轮函数），
// 固定算法的实例把 cfg_* 接 0 就行。
//
// 补齐（pad10*1 + 域分隔后缀）全在模块内部做，调用方只送消息字节：
//   后缀字节放在最后一个数据字节之后；块的最后一个字节（lane rate−1 的最高字节）再叠 0x80；
//   两者落在同一字节时合成后缀|0x80；最后一个字正好 8 字节时后缀顺延到下一个 lane；
//   消息长度正好填满一个块时，补齐整个新块（后缀在 lane 0，0x80 在 lane rate−1）。
//
// 吸收流水（2026-12-22 时序整改）：
//   输入字先在握手拍把「要异或进哪几条 lane、异或什么」算好并寄存（ab_*），下一拍再写进
//   1600 位状态 st_q。原来 in_valid/in_data → 25 lane 比较 + 掩码 + 异或 → st_q 全在一拍里，
//   且 start 直接同步清零 st_q（1600 个触发器的扇出），250 MHz 下在控制器里余量 −1.4 ns。
//   现在 start 不再清 st_q：每条报文第一拍吸收用「基址 0」（first_q）代替 st_q，效果等价。
//   代价：每次置换晚启动 1 拍（报文周期数 +1 / 每次置换）；吸收仍是一拍一个字。
//
// 反压：吸收口没有 ready 之外的反压（in_ready=0 时不能送字，否则丢字）；每次置换要 24 拍，
// 这段时间 in_ready=0。挤出侧用 out_valid / out_ready 握手。
// 参考值：Python 标准库 hashlib（仿真 test/fpga_simulation/testbench/pqc_keccak_tests.py）。
`timescale 1ns / 1ps
`default_nettype none

module sha3_shake #(
    parameter int          RATE_LANES  = 17,        // 默认速率（lane 数）
    parameter logic [7:0]  SUFFIX      = 8'h06,     // 默认域分隔后缀：SHA3 = 0x06、SHAKE = 0x1F
    parameter bit          UNROLLED    = 1'b0       // 透传给 keccak_f1600（0 = 迭代式、1 = 全展开）
) (
    input  wire        clk,
    input  wire        rst,             // 同步复位，高有效
    // 报文控制
    input  wire        start,           // 一拍脉冲，开始一个报文（忙时忽略）
    input  wire        mode,            // 0 = 只吸收，1 = 吸收后挤出
    input  wire [4:0]  cfg_rate,        // start 时锁存：速率 lane 数（9/17/21），0 = 用参数 RATE_LANES
    input  wire [7:0]  cfg_suffix,      // start 时锁存：域分隔后缀（0x06/0x1F），0 = 用参数 SUFFIX
    input  wire [15:0] sq_words,        // mode = 1 时挤出的 64 位字数（0 当 1 处理）
    input  wire [2:0]  sq_bytes,        // 最后一个挤出字的有效字节数 − 1
    // 吸收（64 位字流，字内小端）
    input  wire        in_valid,
    input  wire [63:0] in_data,
    input  wire        in_last,         // 消息的最后一个字
    input  wire [3:0]  in_bytes,        // 最后一个字的有效字节数（0..8；0 = 空消息，仍要送一拍 in_valid/in_last）
    output wire        in_ready,
    // 挤出（64 位字流）
    output wire        out_valid,
    output wire [63:0] out_data,
    output wire        out_last,        // 本报文最后一个挤出字（高字节已按 sq_bytes 清零）
    input  wire        out_ready,
    output wire        busy
);

    localparam logic [4:0] RATE_DEF = 5'(RATE_LANES);
    localparam logic [7:0] SFX_DEF  = SUFFIX;

    typedef enum logic [2:0] {
        PH_IDLE = 3'd0,                 // 空闲
        PH_ABS  = 3'd1,                 // 吸收：一拍一个 64 位字
        PH_TAIL = 3'd2,                 // 补后缀（最后一个字正好 8 字节、后缀落到下一个 lane 时用）
        PH_PERM = 3'd3,                 // 等 Keccak-f 置换
        PH_SQZ  = 3'd4                  // 挤出
    } phase_t;

    // ---------------------------------------------------------------- 寄存器
    phase_t        phase_q;
    logic [1599:0] st_q;                // 海绵状态（lane n 在 [64n +: 64]）
    logic [4:0]    rate_q;              // 本次报文的速率
    logic [7:0]    sfx_q;               // 本次报文的后缀
    logic          mode_q;              // 本次报文是否挤出
    logic [15:0]   sqw_q;               // 要挤出的字数
    logic [2:0]    sqb_q;               // 最后一个挤出字的有效字节数 − 1
    logic [4:0]    wd_q;                // 吸收：当前字在块内的 lane 下标
    logic [4:0]    sxi_q;               // 挤出：当前字在块内的 lane 下标
    logic [15:0]   sqc_q;               // 已挤出字数
    logic [4:0]    tl_lane_q;           // 补后缀：后缀所在 lane
    logic [2:0]    tl_byte_q;           // 补后缀：后缀在 lane 内的字节位置
    phase_t        ret_q;               // 置换完成后回到哪个阶段
    logic          kstb_q;              // 启动一次置换（等 Keccak 核的 in_ready）
    logic          kstb_pend_q;         // 吸收写状态那一拍之后再置 kstb_q（等 ab_* 写入 st_q）
    logic          first_q;             // 下一个吸收字是本次报文的第一拍（基址按 0 算）

    // 吸收流水寄存器：握手拍算好，下一拍异或进 st_q
    logic        ab_v_q;
    logic        ab_first_q;
    logic        ab_xd_en, ab_xt_en, ab_xe_en;
    logic [4:0]  ab_xd_lane, ab_xt_lane, ab_xe_lane;
    logic [63:0] ab_xd_word, ab_xt_word, ab_xe_word;

    // ---------------------------------------------------------------- Keccak-f 核
    wire          k_valid;
    wire          k_ready;
    wire          k_out_valid;
    wire [1599:0] k_out_state;

    /* verilator lint_off UNUSEDSIGNAL */
    wire [(1600 * (UNROLLED ? 24 : 1)) - 1:0] k_rounds;   // 调试输出，控制器不接
    /* verilator lint_on UNUSEDSIGNAL */

    keccak_f1600 #(
        .UNROLLED      (UNROLLED),
        .EXPOSE_ROUNDS (1'b0)
    ) u_keccak (
        .clk       (clk),
        .rst       (rst),
        .in_valid  (k_valid),
        .in_state  (st_q),
        .in_ready  (k_ready),
        .out_valid (k_out_valid),
        .out_state (k_out_state),
        .out_rounds(k_rounds)
    );

    assign k_valid = kstb_q & k_ready;

    // ---------------------------------------------------------------- 字节工具
    // 低 n 个字节为 1 的掩码（n = 0..8，8 表示全宽）
    function automatic logic [63:0] byte_mask(input logic [3:0] n);
        if (n == 4'd0)      return 64'b0;
        else if (n >= 4'd8) return {64{1'b1}};
        else                return (64'd1 << (8 * n)) - 64'd1;
    endfunction

    // ---------------------------------------------------------------- 本拍要异或进状态的内容（组合，计算后进 ab_*）
    logic [4:0]  xd_lane;
    logic [63:0] xd_word;
    logic        xd_en;
    logic [4:0]  xt_lane;
    logic [63:0] xt_word;
    logic        xt_en;
    logic [63:0] xe_word;
    logic        xe_en;
    logic [4:0]  tail_lane;

    wire in_abs_hs = in_valid & (phase_q == PH_ABS);

    always_comb begin
        xd_en   = 1'b0;
        xd_lane = wd_q;
        xd_word = 64'b0;
        xt_en   = 1'b0;
        xt_lane = 5'd0;
        xt_word = 64'b0;
        xe_en   = 1'b0;
        xe_word = {8'h80, 56'b0};
        tail_lane = wd_q + 5'd1;        // 只在最后一个字满 8 字节、且没填满块时被用到
        unique case (phase_q)
            PH_ABS: begin
                if (in_valid) begin
                    xd_en   = 1'b1;
                    xd_word = in_last ? (in_data & byte_mask(in_bytes)) : in_data;
                    if (in_last) begin
                        if (in_bytes != 4'd8) begin
                            xt_en   = 1'b1;
                            xt_lane = wd_q;
                            xt_word = {56'b0, sfx_q} << (8 * in_bytes);
                            if ((wd_q == (rate_q - 5'd1)) && (in_bytes == 4'd7)) begin
                                xt_word = {56'b0, 8'h80 | sfx_q} << (8 * in_bytes);
                            end else begin
                                xe_en = 1'b1;
                            end
                        end else if ((wd_q + 5'd1) != rate_q) begin
                            tail_lane = wd_q + 5'd1;
                        end
                    end
                end
            end
            PH_TAIL: begin
                xt_en   = 1'b1;
                xt_lane = tl_lane_q;
                xt_word = {56'b0, sfx_q} << (8 * tl_byte_q);
                if ((tl_lane_q == (rate_q - 5'd1)) && (tl_byte_q == 3'd7))
                    xt_word = {56'b0, 8'h80 | sfx_q} << (8 * tl_byte_q);
                else
                    xe_en = 1'b1;
            end
            default: ;
        endcase
    end

    // ---------------------------------------------------------------- 异或后的状态（用 ab_* 寄存器，一拍内只做比较 + 异或）
    logic [1599:0] ab_mask;
    logic [1599:0] ab_st_nxt;

    always_comb begin
        for (int n = 0; n < 25; n++) begin
            logic [63:0] w;
            logic [4:0]  nl;
            nl = 5'(n);
            w  = 64'b0;
            if (ab_xd_en && (nl == ab_xd_lane))  w = w ^ ab_xd_word;
            if (ab_xt_en && (nl == ab_xt_lane))  w = w ^ ab_xt_word;
            if (ab_xe_en && (nl == ab_xe_lane))  w = w ^ ab_xe_word;
            ab_mask[64 * n +: 64] = w;
        end
        ab_st_nxt = (ab_first_q ? 1600'd0 : st_q) ^ ab_mask;
    end

    // ---------------------------------------------------------------- 输出
    wire [63:0] sqz_word = st_q[64 * sxi_q +: 64];

    assign in_ready  = (phase_q == PH_ABS);
    assign out_valid = (phase_q == PH_SQZ);
    assign out_last  = (phase_q == PH_SQZ) && ((sqc_q + 16'd1) == sqw_q);
    assign out_data  = out_last ? (sqz_word & byte_mask({1'b0, sqb_q} + 4'd1)) : sqz_word;
    assign busy      = (phase_q != PH_IDLE);

    // ---------------------------------------------------------------- 主状态机
    always_ff @(posedge clk) begin
        if (rst) begin
            phase_q <= PH_IDLE;
            kstb_q  <= 1'b0;
            kstb_pend_q <= 1'b0;
            first_q <= 1'b1;
            // st_q 不复位：reset 后 first_q = 1，第一拍吸收按 0 基址写入，旧内容不影响结果
            wd_q    <= 5'd0;
            sxi_q   <= 5'd0;
            sqc_q   <= 16'd0;
            ret_q   <= PH_IDLE;
            ab_v_q  <= 1'b0;
            ab_first_q <= 1'b0;
            ab_xd_en <= 1'b0; ab_xt_en <= 1'b0; ab_xe_en <= 1'b0;
            ab_xd_lane <= '0; ab_xt_lane <= '0; ab_xe_lane <= '0;
            ab_xd_word <= '0; ab_xt_word <= '0; ab_xe_word <= '0;
        end else begin
            ab_v_q <= 1'b0;
            if (kstb_q && k_ready) kstb_q <= 1'b0;
            if (kstb_pend_q) begin
                kstb_q      <= 1'b1;
                kstb_pend_q <= 1'b0;
            end

            // 状态寄存器：吸收流水写入 优先；其次置换结果写回
            if (ab_v_q) begin
                st_q <= ab_st_nxt;
            end else if ((phase_q == PH_PERM) && k_out_valid) begin
                st_q <= k_out_state;
            end

            unique case (phase_q)
                PH_IDLE: begin
                    if (start) begin
                        // 不再清 st_q：first_q 让第一拍吸收按 0 基址异或
                        mode_q  <= mode;
                        rate_q  <= (cfg_rate == 5'd0) ? RATE_DEF : cfg_rate;
                        sfx_q   <= (cfg_suffix == 8'd0) ? SFX_DEF : cfg_suffix;
                        sqw_q   <= (sq_words == 16'd0) ? 16'd1 : sq_words;
                        sqb_q   <= sq_bytes;
                        wd_q    <= 5'd0;
                        sxi_q   <= 5'd0;
                        sqc_q   <= 16'd0;
                        first_q <= 1'b1;
                        phase_q <= PH_ABS;
                    end
                end
                PH_ABS: begin
                    if (in_abs_hs) begin
                        // 把本拍要异或的内容寄存，下一拍写进 st_q
                        ab_v_q     <= 1'b1;
                        ab_first_q <= first_q;
                        first_q    <= 1'b0;
                        ab_xd_en   <= xd_en;
                        ab_xd_lane <= xd_lane;
                        ab_xd_word <= xd_word;
                        ab_xt_en   <= xt_en;
                        ab_xt_lane <= xt_lane;
                        ab_xt_word <= xt_word;
                        ab_xe_en   <= xe_en;
                        ab_xe_lane <= rate_q - 5'd1;
                        ab_xe_word <= xe_word;

                        if (!in_last) begin
                            if ((wd_q + 5'd1) == rate_q) begin
                                wd_q    <= 5'd0;
                                ret_q   <= PH_ABS;
                                kstb_pend_q <= 1'b1;
                                phase_q <= PH_PERM;
                            end else begin
                                wd_q <= wd_q + 5'd1;
                            end
                        end else if (in_bytes != 4'd8) begin
                            wd_q    <= 5'd0;
                            ret_q   <= mode_q ? PH_SQZ : PH_IDLE;
                            kstb_pend_q <= 1'b1;
                            phase_q <= PH_PERM;
                        end else if ((wd_q + 5'd1) == rate_q) begin
                            wd_q      <= 5'd0;
                            tl_lane_q <= 5'd0;
                            tl_byte_q <= 3'd0;
                            ret_q     <= PH_TAIL;
                            kstb_pend_q <= 1'b1;
                            phase_q   <= PH_PERM;
                        end else begin
                            wd_q      <= tail_lane;
                            tl_lane_q <= tail_lane;
                            tl_byte_q <= 3'd0;
                            phase_q   <= PH_TAIL;
                        end
                    end
                end
                PH_TAIL: begin
                    ab_v_q     <= 1'b1;
                    ab_first_q <= 1'b0;
                    ab_xd_en   <= xd_en;
                    ab_xd_lane <= xd_lane;
                    ab_xd_word <= xd_word;
                    ab_xt_en   <= xt_en;
                    ab_xt_lane <= xt_lane;
                    ab_xt_word <= xt_word;
                    ab_xe_en   <= xe_en;
                    ab_xe_lane <= rate_q - 5'd1;
                    ab_xe_word <= xe_word;
                    ret_q   <= mode_q ? PH_SQZ : PH_IDLE;
                    kstb_pend_q <= 1'b1;
                    phase_q <= PH_PERM;
                end
                PH_PERM: begin
                    if (k_out_valid) begin
                        sxi_q   <= 5'd0;
                        phase_q <= ret_q;
                    end
                end
                PH_SQZ: begin
                    if (out_valid && out_ready) begin
                        sqc_q <= sqc_q + 16'd1;
                        if ((sqc_q + 16'd1) == sqw_q) begin
                            sxi_q   <= sxi_q + 5'd1;
                            phase_q <= PH_IDLE;
                        end else if ((sxi_q + 5'd1) == rate_q) begin
                            sxi_q   <= 5'd0;
                            ret_q   <= PH_SQZ;
                            kstb_q  <= 1'b1;
                            phase_q <= PH_PERM;
                        end else begin
                            sxi_q <= sxi_q + 5'd1;
                        end
                    end
                end
                default: phase_q <= PH_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
