// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// sm4_mode_ctl：SM4 工作模式控制器（ECB / CBC / CTR / GCM）
//
// 位置：每个 lane 一份（engine_lane 里例化），用“分组流”接口和外界打交道，自己不碰缓冲：
//   输入 blk_in_*   一个 128 位分组（ECB / CBC 是明文或密文，CTR / GCM 是数据）
//   输出 blk_out_*  一个 128 位分组（结果，长度和输入相同；GCM 的 tag 走 gcm_tag_*）
//   流水线 pipe_*   SM4 加密核（sm4_pipeline）。64 个 lane 共用一个实例（约 1.44 万 LUT，不能每 lane 一份），
//                   由 engine_lanes 轮询仲裁，被选中那一拍 pipe_req_grant 为高。
//                   密钥随分组走（sm4_pipeline 的 in_key / in_decrypt），
//                   所以同一个核可以交替服务不同请求、不同密钥、不同方向，不用排空流水线。
//   GHASH g_*       GF(2^128) 累加器（ghash_unit）。同样 64 个 lane 共用一个实例，
//                   上下文号就是 lane 号（engine_lanes 填），本模块只发分组、等自己那份结果。
// 这样写是为了以后接 DMA 路径：把它挂在主机内存 → 引擎的流上就能直接用，不用改。
//
// 字节序：分组是 GB/T 32907 的大端顺序（[127:120] 是第 0 字节）。引擎缓冲是 32 位字小端，
// 字节交换在 lane 侧做（见 engine_lane.sv），本模块只认大端分组。
//
// 每 lane 同一时刻最多 1 个分组在途。为什么不做多分组交织：
//   流水线固定 33 拍延迟，单 lane 要藏住这段延迟就要约 33/4 ≈ 9 个在途槽位（lane 的 BRAM 是 32 位口，
//   读一个分组本来就要 4 拍），每个槽位还得存 128 位分组和链值 / 计数器。PIO 路径的瓶颈在主机 MMIO，
//   这 9 个槽位换不来端到端收益；而多个 lane 的请求交织本来就能把共享流水线喂满
//   （64 lane 同时做 4KB CBC 加密时流水线占用率见 AGENTS.md 的实测）。
//   CBC 加密有串行依赖，本来也只能 1 个在途。
//   将来走 DMA 要提高单流吞吐，在这里加 DEPTH 参数和输入 FIFO 即可，外部接口不用变。
//
// flush：同步强制回 M_IDLE 并清掉密钥 / 链值 / 计数器 / tag。lane 软复位、出错清缓冲、
//   以及每次新请求配置之前都要拉一下，避免上一个被中止的请求把状态机卡在 M_OUT。
//
// ---------------------------------------------------------------- 时序（2026-12-13，B0028）
// cfg_valid / flush 在本模块入口先寄存一拍（cfg_q / flush_q），本模块所有寄存器的使能 / 清零只看这两个
// 本地寄存器。原来它们是 lane 状态机的组合译码（lstate == L_CHK 等），直接驱动这里约 1460 个触发器的
// R / CE：B0028 的 2 万多条失败路径里约 1800 条是这一类（lstate → gcm_tag / h_q / ek_j0_q / dkey_q ...，
// 逻辑 2 级、布线占 94%）。flush_q 同时吸收 rst，宽寄存器只有一个清零源，可以按 max_fanout 复制。
// 两者都晚一拍、相对顺序不变（lane 总是先 flush 一拍、下一拍给 cfg），对 lane 不可见。
//
// pipe_req_* 在请求被授权之后还要再保持一拍：engine_lanes 的发射选择是两级寄存
// （授权那一拍只锁存 lane 号，下一拍才按 lane 号取数据）。数据分组的输出本来就只依赖
// M_ISSUE / M_WAIT 期间不变的寄存器；密钥扩展 / H / E_K(J0) 三种前导请求用
// “请求态或其等待态”选择（keyexp / gcm_h / gcm_j0 覆盖后面的 *_W 态），授权后一拍仍是同一份请求。
//
// ---------------------------------------------------------------- GCM（S2-G2，2026-12-10 接入）
// 数据格式见 code/pqc/include/device_request.h：头里的 iv 字段**就是 J0**（12 字节 IV 时主机算成
// IV‖00000001，其余长度按 SP 800-38D 由主机算好）。所以本模块不需要再做 IV → J0 的推导。
// 一次 GCM 请求的顺序（和 code/pqc/simulator/cipher_modes.c 的 sm4_gcm_crypt 逐项对应）：
//   1. H = E_K(0^128)                         —— 走一趟 sm4_pipeline，写进 ghash 的 h_mem
//   2. ek_j0 = E_K(J0)                        —— tag 的掩码
//   3. AAD 分组依次入 GHASH（首块 in_init=1）；AAD 的补零字节由 lane 按 aad_len 屏蔽
//   4. 数据分组：计数块从 inc32(J0) 起；加密时 GHASH 吸收密文（本模块的输出），
//      解密时吸收输入（密文）。不足 16 字节的尾块由 lane 补零后再送进来，这里不区分。
//   5. 长度块 = aad_len×8 ‖ 数据字节数×8（两个 64 位大端）入 GHASH
//   6. tag = GHASH 结果 ⊕ ek_j0，电平输出到 gcm_tag（下一次 cfg / flush 清掉）
// 解密时 tag 不做比较，和参考模型一致（引擎只算出 tag 交给调用方比较）。
//
// GHASH 握手：g_req_valid 一直保持到 g_req_grant 为高（被 engine_lanes 仲裁选中、已进发射寄存器），
// 结果按上下文号送回，g_rsp_valid 有效时就是本模块这一块的结果，不假设固定延迟。
// 同一个上下文的两个分组之间必须等前一个结果（ghash_unit 的 acc 串行依赖），本模块
// M_GH → M_GHW → 下一块 的顺序天然满足。
`timescale 1ns / 1ps
`default_nettype none
module sm4_mode_ctl #(
    parameter int BLK_W = 10          // 分组数 / 分组号的位宽（8KB 缓冲 → 10，最大 512 个分组）
) (
    input  wire          clk,
    input  wire          rst,             // 同步、高有效

    // ---- 一次请求的配置（cfg_valid 一拍；cfg_blocks = 0 表示只有头、没有数据）
    input  wire          cfg_valid,
    input  wire  [1:0]   cfg_mode,        // MODE_ECB / MODE_CBC / MODE_CTR / MODE_GCM
    input  wire          cfg_decrypt,
    input  wire  [127:0] cfg_key,         // 原始密钥 MK
    input  wire  [127:0] cfg_iv,          // CBC：IV；CTR：初始计数块；GCM：J0
    input  wire  [BLK_W-1:0] cfg_blocks,  // 本次请求的数据分组数
    input  wire  [15:0]  cfg_bytes,       // 本次请求的数据字节数（GCM 长度块用）
    input  wire  [15:0]  cfg_aad_len,     // GCM：AAD 字节数（长度块用）
    input  wire  [BLK_W-1:0] cfg_aad_blocks, // GCM：补零后的 AAD 分组数
    output logic         cfg_busy,        // 解密密钥扩展中（这期间不收分组）

    // ---- 强制回空闲（软复位 / 出错清缓冲 / 新请求配置前）
    input  wire          flush,

    // ---- 分组输入（明文 / 密文）
    input  wire          blk_in_valid,
    input  wire  [127:0] blk_in_data,
    output logic         blk_in_ready,

    // ---- 分组输出
    output logic         blk_out_valid,
    output logic [127:0] blk_out_data,
    input  wire          blk_out_ready,

    // ---- GCM：AAD 分组流（lane 从 IN_BUF 读、按 aad_len 屏蔽后送进来）
    input  wire          aad_in_valid,
    input  wire  [127:0] aad_in_data,
    output logic         aad_in_ready,

    // ---- 共享 GHASH
    output logic         g_req_valid,     // 送一个分组进 GHASH
    output logic         g_req_init,      // 该上下文第一个分组（acc 视为 0）
    output logic [127:0] g_req_data,
    input  wire          g_req_grant,     // 本拍被选中，已进发射寄存器
    input  wire          g_rsp_valid,     // 本模块这一块的结果
    input  wire  [127:0] g_rsp_data,      // 累加后的 acc
    output logic         g_h_we,          // 写本上下文的 H
    output logic [127:0] g_h_data,
    input  wire          g_h_grant,

    // ---- GCM tag（请求结束时置位，保持到下一次 cfg / flush）
    output logic         gcm_tag_valid,
    output logic [127:0] gcm_tag,

    // ---- 共享 SM4 流水线
    output logic         pipe_req_valid,
    output logic [127:0] pipe_req_key,
    output logic [127:0] pipe_req_block,
    output logic         pipe_req_decrypt,
    input  wire          pipe_req_grant,   // 本拍被仲裁选中，请求已进流水线
    input  wire          pipe_rsp_valid,   // 本 lane 的结果（engine_lanes 按 tag 送回来）
    input  wire  [127:0] pipe_rsp_block,
    input  wire  [127:0] pipe_rsp_key      // 加密那一趟的 K32..K35，作解密密钥
);

    localparam logic [1:0] MODE_ECB = 2'd0;
    localparam logic [1:0] MODE_CBC = 2'd1;
    localparam logic [1:0] MODE_CTR = 2'd2;
    localparam logic [1:0] MODE_GCM = 2'd3;

    typedef enum logic [3:0] {
        M_IDLE,        // 等 cfg
        M_KEYEXP,      // 解密：用原始密钥空跑一趟加密（任意分组），拿 out_key 当解密密钥
        M_KEYEXP_W,    // 等这一趟的结果
        M_READY,       // 等数据分组
        M_ISSUE,       // 送流水线，等仲裁放行
        M_WAIT,        // 等流水线结果
        M_OUT,         // 等下游收走结果
        M_GH,          // 送一个分组进 GHASH，等仲裁放行
        M_GHW,         // 等 GHASH 结果
        M_GCM_H,       // GCM：H = E_K(0^128)
        M_GCM_HW,      // 等 H
        M_GCM_H2,      // 把 H 写进 ghash（等仲裁）
        M_GCM_J0,      // GCM：ek_j0 = E_K(J0)
        M_GCM_J0W,     // 等 ek_j0
        M_GCM_AAD,     // 收 AAD 分组
        M_GCM_LEN      // 送长度块
    } mstate_t;

    // GHASH 这一块送完之后回到哪里
    localparam logic [1:0] GH_AAD = 2'd0, GH_DATA = 2'd1, GH_LEN = 2'd2;

    mstate_t      st;
    logic [1:0]   mode_q;
    logic         dec_q;
    logic [127:0] key_q;          // 原始密钥（加密用）
    logic [127:0] dkey_q;         // 解密密钥 K32..K35
    logic [127:0] chain_q;        // CBC 链值（加密：上一个密文；解密：上一个密文）
    logic [127:0] ctr_q;          // CTR / GCM 计数块
    logic [127:0] blk_q;          // 当前分组的输入（CTR / CBC 解密要在出结果后异或）
    logic [127:0] rsp_q;          // 本分组的最终输出（已经过 CBC / CTR 的处理）
    logic  [BLK_W-1:0] blocks_left; // 本次请求还剩几个数据分组

    // GCM 状态
    logic [127:0] j0_q;           // 头里的 J0
    logic [127:0] ek_j0_q;        // E_K(J0)
    logic [127:0] h_q;            // H = E_K(0^128)
    logic [15:0]  aad_len_q;
    logic [15:0]  bytes_q;        // 数据字节数
    logic  [BLK_W-1:0] aad_left;
    logic         gh_first;       // 下一个 GHASH 分组是该上下文的第一个
    logic [1:0]   gh_ret;
    logic [127:0] gh_data_q;      // 待送 GHASH 的分组

    // 入口寄存（见文件头“时序”）：flush_q 含 rst，复制给各寄存器组的清零端
    (* max_fanout = 128 *) logic flush_q;
    logic                        cfg_q;

    always_ff @(posedge clk) begin
        flush_q <= rst || flush;
        cfg_q   <= cfg_valid && !flush && !rst;     // 同拍 flush 优先（和原来的分支顺序一致）
    end

    wire ctr_like = (mode_q == MODE_CTR) || (mode_q == MODE_GCM);
    wire use_dec  = dec_q && !ctr_like;          // CTR / GCM 两个方向都只用加密
    // 前导请求：请求态和随后的等待态都算（授权后一拍 engine_lanes 才来取数据）
    wire keyexp   = (st == M_KEYEXP)  || (st == M_KEYEXP_W);
    wire gcm_h    = (st == M_GCM_H)   || (st == M_GCM_HW);
    wire gcm_j0   = (st == M_GCM_J0)  || (st == M_GCM_J0W);

    // 送流水线的分组
    wire [127:0] issue_block = ctr_like                       ? ctr_q :
                               (mode_q == MODE_CBC && !dec_q) ? (blk_q ^ chain_q) :
                               blk_q;                     // ECB 加解密、CBC 解密都是输入本身

    // 出结果后的处理（用这一拍的流水线结果算，和 rsp_q 的寄存分开，避免链值更新后被重复使用）
    wire [127:0] out_block = (mode_q == MODE_CBC && dec_q) ? (pipe_rsp_block ^ chain_q) :
                             ctr_like                      ? (pipe_rsp_block ^ blk_q)     :
                             pipe_rsp_block;              // ECB 加解密、CBC 加密

    // 计数块前进：CTR 是整个 128 位按大端加 1（和 OpenSSL 一致）；GCM 是 inc32（只在低 32 位加 1）
    wire [127:0] ctr_next = (mode_q == MODE_GCM) ? {ctr_q[127:32], ctr_q[31:0] + 32'd1}
                                                 : (ctr_q + 128'd1);
    // GCM 的数据从 inc32(J0) 开始（参考模型 counter_increment(ctr, 4) 在加密第一块之前）
    wire [127:0] ctr_start = (cfg_mode == MODE_GCM) ? {cfg_iv[127:32], cfg_iv[31:0] + 32'd1}
                                                    : cfg_iv;
    // 最后一个数据分组的有效字节掩码（大端）：残块补零吸收，参考模型就是这么做的
    function automatic logic [127:0] tail_mask(input int nbytes);
        logic [127:0] m;
        m = '1;
        for (int i = 0; i < 16; i++)
            if (i >= nbytes) m[127 - 8 * i -: 8] = 8'h00;
        return m;
    endfunction

    wire [127:0] data_mask = tail_mask((bytes_q[3:0] == 4'd0) ? 16 : int'(bytes_q[3:0]));

    // 长度块 = AAD 位长 ‖ 密文位长（各 64 位大端）
    wire [127:0] len_block = {{45'b0, aad_len_q, 3'b0}, {45'b0, bytes_q, 3'b0}};

    assign cfg_busy        = (st == M_KEYEXP) || (st == M_KEYEXP_W);
    assign blk_in_ready    = (st == M_READY);
    assign blk_out_valid   = (st == M_OUT);
    assign blk_out_data    = rsp_q;
    assign aad_in_ready    = (st == M_GCM_AAD) && (aad_left != BLK_W'(0));

    assign pipe_req_valid   = (st == M_ISSUE) || (st == M_KEYEXP) || (st == M_GCM_H) || (st == M_GCM_J0);
    assign pipe_req_block   = gcm_h              ? 128'h0 :
                              gcm_j0             ? j0_q :
                              keyexp             ? 128'h0 : issue_block;
    // 密钥扩展 / GCM 前导用原始密钥；数据分组解密时用 K32..K35
    assign pipe_req_key     = (keyexp || gcm_h || gcm_j0) ? key_q : (use_dec ? dkey_q : key_q);
    assign pipe_req_decrypt = (keyexp || gcm_h || gcm_j0) ? 1'b0 : use_dec;

    assign g_req_valid = (st == M_GH);
    assign g_req_data  = gh_data_q;
    assign g_req_init  = gh_first;
    assign g_h_we      = (st == M_GCM_H2);
    assign g_h_data    = h_q;

    always_ff @(posedge clk) begin
        // flush_q（含 rst）：回空闲并清掉全部请求状态。原来 rst / flush 两个分支只差 aad_len_q / bytes_q，
        // 合成一个后宽寄存器只有一个同步清零源（R 端直接接 flush_q 的复制品）。
        if (flush_q) begin
            st            <= M_IDLE;
            mode_q        <= MODE_ECB;
            dec_q         <= 1'b0;
            key_q         <= '0;
            dkey_q        <= '0;
            chain_q       <= '0;
            ctr_q         <= '0;
            blk_q         <= '0;
            rsp_q         <= '0;
            blocks_left   <= '0;
            j0_q          <= '0;
            ek_j0_q       <= '0;
            h_q           <= '0;
            aad_len_q     <= '0;
            bytes_q       <= '0;
            aad_left      <= '0;
            gh_first      <= 1'b1;
            gh_ret        <= GH_AAD;
            gh_data_q     <= '0;
            gcm_tag_valid <= 1'b0;
            gcm_tag       <= '0;
        end
        else begin
            unique case (st)
                M_IDLE: begin
                    if (cfg_q) begin
                        mode_q        <= cfg_mode;
                        dec_q         <= cfg_decrypt;
                        key_q         <= cfg_key;
                        chain_q       <= cfg_iv;          // CBC 链值初值 = IV
                        ctr_q         <= ctr_start;       // CTR：IV；GCM：inc32(J0)
                        j0_q          <= cfg_iv;          // GCM 的 J0（tag 掩码用）
                        aad_len_q     <= cfg_aad_len;
                        bytes_q       <= cfg_bytes;
                        aad_left      <= cfg_aad_blocks;
                        gh_first      <= 1'b1;
                        gcm_tag_valid <= 1'b0;
                        gcm_tag       <= '0;
                        blocks_left   <= cfg_blocks;
                        if (cfg_mode == MODE_GCM)
                            // GCM 先算 H / E_K(J0)，没有数据分组也要算（tag 还要长度块）
                            st <= M_GCM_H;
                        // ECB / CBC 解密要先空跑一趟加密拿解密密钥
                        else if (cfg_decrypt && (cfg_mode == MODE_ECB || cfg_mode == MODE_CBC))
                            st <= M_KEYEXP;
                        // 没有数据分组：什么也不用做（也不做密钥扩展）
                        else if (cfg_blocks == BLK_W'(0))
                            st <= M_IDLE;
                        else
                            st <= M_READY;
                    end
                end

                M_KEYEXP: if (pipe_req_grant) st <= M_KEYEXP_W;

                M_KEYEXP_W: begin
                    if (pipe_rsp_valid) begin
                        dkey_q <= pipe_rsp_key;
                        st     <= M_READY;
                    end
                end

                // ---- GCM 前导：H → ek_j0 → AAD
                M_GCM_H:  if (pipe_req_grant) st <= M_GCM_HW;
                M_GCM_HW: if (pipe_rsp_valid) begin
                    h_q <= pipe_rsp_block;
                    st  <= M_GCM_H2;
                end
                M_GCM_H2: if (g_h_grant) st <= M_GCM_J0;

                M_GCM_J0:  if (pipe_req_grant) st <= M_GCM_J0W;
                M_GCM_J0W: if (pipe_rsp_valid) begin
                    ek_j0_q <= pipe_rsp_block;
                    st      <= (aad_left != BLK_W'(0)) ? M_GCM_AAD :
                               (blocks_left != BLK_W'(0)) ? M_READY : M_GCM_LEN;
                end

                M_GCM_AAD: begin
                    if (aad_in_valid && aad_in_ready) begin
                        gh_data_q <= aad_in_data;
                        gh_ret    <= GH_AAD;
                        st        <= M_GH;
                    end
                end

                // ---- GHASH 一块：等仲裁 → 等结果
                M_GH: if (g_req_grant) begin
                    gh_first <= 1'b0;
                    st       <= M_GHW;
                end

                M_GHW: begin
                    if (g_rsp_valid) begin
                        unique case (gh_ret)
                            GH_AAD: begin
                                aad_left <= aad_left - 1'b1;
                                st <= (aad_left == BLK_W'(1)) ?
                                      ((blocks_left != BLK_W'(0)) ? M_READY : M_GCM_LEN) : M_GCM_AAD;
                            end
                            GH_DATA: st <= M_OUT;
                            default: begin         // GH_LEN：最后一块，出 tag
                                gcm_tag       <= g_rsp_data ^ ek_j0_q;
                                gcm_tag_valid <= 1'b1;
                                // 请求结束：H / E_K(J0) / J0 / 长度都清掉，不留给下一个请求
                                // （tag 本身要保持给 lane 读回，GHASH 的 acc 由 ghash_unit 自己按 in_init 重置）
                                h_q       <= '0;
                                ek_j0_q   <= '0;
                                j0_q      <= '0;
                                aad_len_q <= '0;
                                bytes_q   <= '0;
                                st        <= M_IDLE;
                            end
                        endcase
                    end
                end

                M_READY: begin
                    if (blk_in_valid) begin
                        blk_q <= blk_in_data;
                        st    <= M_ISSUE;
                    end
                end

                M_ISSUE: if (pipe_req_grant) st <= M_WAIT;

                M_WAIT: begin
                    if (pipe_rsp_valid) begin
                        rsp_q <= out_block;
                        // 链值 / 计数块在这一拍前进；CBC 解密的下一块链值 = 本块密文
                        if (mode_q == MODE_CBC) chain_q <= dec_q ? blk_q : pipe_rsp_block;
                        if (ctr_like)           ctr_q   <= ctr_next;
                        if (mode_q == MODE_GCM) begin
                            // GHASH 吸收密文：加密是本模块的输出，解密是输入（还是密文）。
                            // 残块的无效字节要清掉——参考模型是补零吸收，加密时 out_block
                            // 的高字节是没被异或掉的密钥流，不能进 GHASH。
                            gh_data_q <= dec_q    ? blk_q :
                                         (blocks_left == BLK_W'(1)) ? (out_block & data_mask)
                                                                : out_block;
                            gh_ret    <= GH_DATA;
                            st        <= M_GH;
                        end
                        else st <= M_OUT;
                    end
                end

                M_OUT: begin
                    if (blk_out_ready) begin
                        blocks_left <= blocks_left - 1'b1;
                        if (blocks_left == BLK_W'(1)) begin
                            // 请求结束：密钥 / 链值 / 计数值 / 分组寄存器全部清掉，不留给下一个请求
                            key_q   <= '0;
                            dkey_q  <= '0;
                            chain_q <= '0;
                            ctr_q   <= '0;
                            blk_q   <= '0;
                            rsp_q   <= '0;
                            // GCM 还有长度块要进 GHASH（tag 算完之前不能算结束）
                            st <= (mode_q == MODE_GCM) ? M_GCM_LEN : M_IDLE;
                        end
                        else st <= M_READY;
                    end
                end

                M_GCM_LEN: begin
                    gh_data_q <= len_block;
                    gh_ret    <= GH_LEN;
                    st        <= M_GH;
                end

                default: st <= M_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
