// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// sm3_mode_ctl：SM3 模式控制器（IV 装载、分组计数、消息填充、结果回写）
//
// 位置：每个 lane 一份（和 sm4_mode_ctl 并列），用“数据流”接口和外界打交道，自己不碰缓冲：
//   输入 msg_*     消息数据，每次一个 128 位块（大端，[127:120] 是这一块的第一个字节）。
//                  lane 从 IN_BUF 每 4 个 32 位字拼一个 128 位块送进来，不足 16 字节的尾块只有前
//                  (cfg_bytes − 已收字节数) 个字节有效，其余字节由本模块丢弃——所以尾块**不必**先补零。
//   输出 dgst_*    32 字节摘要（256 位大端，[255:248] 是摘要第 0 字节），dgst_out_valid 保持到下一次 cfg / flush，
//                  dgst_out_data 保持到 flush 或下一个摘要算完（cfg 只清 valid）。
//   流水线 pipe_*  SM3 压缩核（sm3_pipeline）。所有 lane 共用一个实例（64 级全展开，约 2.8 万个触发器），
//                  由 engine_lanes 轮询仲裁，被选中那一拍 pipe_req_grant 为高。链值随分组走
//                  （pipe_req_state），不同请求可以交替进流水线，不用排空。
//
// ---------------------------------------------------------------- 填充（GB/T 32905 §5.2）
// 消息按 512 位分组处理；最后不足一组时：先补 1 比特 1（字节 0x80），再补若干 0，最后 64 位大端比特长度。
// 本模块按字节做，等价于这位串填充：
//   fill = 当前块里已有的消息字节数（0..63）
//   fill ≤ 55：本块 byte[fill] = 0x80，byte[fill+1..55] = 0，byte[56..63] = 比特长度 → 一个分组
//   fill ≥ 56：本块 byte[fill] = 0x80、byte[fill+1..63] = 0 → 一个分组；
//             下一块 byte[0..55] = 0、byte[56..63] = 比特长度 → 第二个分组
// 所以长度 55/56/63/64 这几个边界上会出 1 个或 2 个分组，用例专门覆盖。
//
// ---------------------------------------------------------------- 分组怎么拼
// 数据总是从分组偏移 0 起按 16 字节顺序到达，所以"写到哪里"只有槽号（fill[6:4]）和槽内偏移
// （fill[3:0]）两个维度。分组按 4 个 128 位槽存，每拍只改一个槽；填充也只在 16 字节内做字节比较。
// 若按"512 位分组里任意字节位置写入"写，就是 64 路 × 512 位交叉开关：单 lane 实测 1.9 万 LUT、
// WNS -0.34ns（16 个 lane 就装不下）；改成槽式后 1.2 千 LUT、WNS +0.58ns。

// ---------------------------------------------------------------- 接口时序
// msg_in_ready 为高的拍可以送一个块；cfg_bytes = 0 时一收到 cfg 就进填充（空消息也有一个分组）。
// 一次请求最多 4096 字节（lane 缓冲上限），分组数 ≤ 65，计数用 8 位足够。
//
// 每 lane 同一时刻最多 1 个分组在途（和 sm4_mode_ctl 一样）：单流哈希本来就有链值依赖，
// 下一组必须用上一组的结果，多分组在途没有意义。吞吐靠多 lane 交织把共享流水线喂满。
//
// flush：同步强制回 M_IDLE 并清链值 / 缓存的块 / 摘要。lane 软复位、出错清缓冲、新请求配置前都要拉。
//
// ---------------------------------------------------------------- flush 与在途分组
// 流水线没有反压、也不能取消：被 flush 掉的请求若已经把分组送进去了，那个结果 65 拍后照样会出来。
// 如果直接丢掉它，重新配置的新请求一旦在 65 拍内又进 M_WAIT，就会把**别人的**结果当成自己的
// （首组数据相同时，两个结果 XOR 后恰好又回到 IV，错误极难看出来——2026-12-11 踩过）。
// 所以本模块记两个计数：
//   issue_q  本请求送进流水线、还没收到结果的分组（正常 0 或 1）
//   drop_q   被 flush / 复位作废、但结果还在路上的分组（0..3，用 2 位，留余量）
// 流水线对同一 lane 的结果是先进先出，所以 pipe_rsp_valid 先属于 drop_q，再属于 issue_q。
// flush 时把 issue_q 里的那个并进 drop_q；新请求可以照常发射，不必等排空。
// 本功能没有验证过和 engine_lanes 里其他 lane 交织时的行为——那是集成时的事，这里只保证单 lane 语义正确。
// rst 不一样：sm3_pipeline 的复位会把在途分组的 valid 一起清掉，结果不会再出来，所以 rst 把 drop_q 清零
// （2026-12-13 之前 rst 和 flush 走同一个分支，rst 也往 drop_q 里加，复位时若有分组在途，之后第一个
// 正常结果会被当成作废结果丢掉，lane 卡在 M_WAIT）。
//
// ---------------------------------------------------------------- 时序（2026-12-13，B0028）
// cfg_valid / flush 在入口寄存一拍（cfg_q / flush_q，flush_q 含 rst），所有宽寄存器的使能 / 清零只看本地寄存器。
// 原来它们是 lane 状态机的组合译码，直接驱动 v_q / blk_q / dgst_out_data 约 1100 个触发器的 CE / R：
// B0028 失败路径里 dgst_out_data 421 条、blk_q / v_q 各 208 条都是这一类。两者都晚一拍、相对顺序不变。
// 分组缓存按 128 位槽分别写（每槽一个使能），不再 512 位共用一个使能网。
// pipe_req_* 授权后至少保持一拍不变（M_WAIT 期间 blk_q / v_q 不动），engine_lanes 的两级发射选择要用。
`timescale 1ns / 1ps
`default_nettype none
module sm3_mode_ctl (
    input  wire          clk,
    input  wire          rst,             // 同步、高有效

    // ---- 一次请求的配置
    input  wire          cfg_valid,       // 一拍；开始一个新摘要
    input  wire  [15:0]  cfg_bytes,       // 消息字节数（0..4096）
    output logic         cfg_busy,        // 从收 cfg 到摘要算完之前

    // ---- 强制回空闲（软复位 / 出错清缓冲 / 新请求配置前）
    input  wire          flush,

    // ---- 消息数据（128 位块，大端；尾块的无效字节由本模块丢弃）
    input  wire          msg_in_valid,
    input  wire  [127:0] msg_in_data,
    output logic         msg_in_ready,

    // ---- 摘要输出
    output logic         dgst_out_valid,
    output logic [255:0] dgst_out_data,
    output logic  [7:0]  blk_count,       // 本次请求压缩了几个分组（诊断 / 吞吐统计）

    // ---- 共享 SM3 流水线
    output logic         pipe_req_valid,
    output logic [511:0] pipe_req_block,
    output logic [255:0] pipe_req_state,
    input  wire          pipe_req_grant,  // 本拍被仲裁选中，请求已进流水线
    input  wire          pipe_rsp_valid,  // 本 lane 的结果（engine_lanes 按 tag 送回来）
    input  wire [255:0]  pipe_rsp_state   // 压缩后的 A‖…‖H（未和 V 异或）
);

    // §4.1 初始值 IV
    localparam logic [255:0] IV =
        256'h7380166f_4914b2b9_172442d7_da8a0600_a96f30bc_163138aa_e38dee4d_b0fb0e4e;

    typedef enum logic [2:0] {
        M_IDLE,       // 等 cfg
        M_DATA,       // 收消息块
        M_PAD,        // 拼填充分组
        M_ISSUE,      // 送流水线，等仲裁放行
        M_WAIT,       // 等流水线结果
        M_DONE        // 摘要已输出，等下一次 cfg / flush
    } mstate_t;

    mstate_t      st;
    logic [255:0] v_q;            // 链值 V(i)
    logic [511:0] blk_q;          // 当前正在拼的分组
    logic  [6:0]  fill;           // 当前分组里已有的消息字节数（0..63）
    logic [15:0]  bytes_q;        // cfg_bytes
    logic [15:0]  rx_q;           // 已收消息字节数
    logic  [7:0]  nblk_q;         // 已压缩分组数
    logic         pad2_q;         // 本次填充要两个分组
    logic         pad_q;          // 在途的这组是填充分组（1）还是消息分组（0）
    logic         pad_step;       // 填充分组序号（0 = 第一个，1 = 第二个）
    logic         issue_q;        // 本请求有一个分组在流水线里，还没收到结果
    logic  [1:0]  drop_q;         // 被作废、但结果还在路上的分组数

    wire [15:0] remain = bytes_q - rx_q;            // 还没收的消息字节数
    wire [63:0] bits   = {45'd0, bytes_q, 3'b0};    // 消息比特长度（cfg_bytes × 8）

    // 入口寄存（见文件头“时序”）
    (* max_fanout = 128 *) logic flush_q;
    logic                        cfg_q;

    always_ff @(posedge clk) begin
        flush_q <= rst || flush;
        cfg_q   <= cfg_valid && !flush && !rst;     // 同拍 flush 优先
    end

    assign cfg_busy     = (st != M_IDLE) && (st != M_DONE);
    // M_DATA 里 remain 一定非零：进 M_DATA 的三条路（cfg_bytes≠0、M_WAIT 里 rx≠bytes、
    // 收了一整块且 rx+16≠bytes）都保证还有消息没收，收到最后一个字节就转 M_PAD。
    // 原来这里还与上 remain≠0（16 位减法 + 比较），去掉后 ready 只是一个状态译码。
    assign msg_in_ready = (st == M_DATA);

    // 这一块里有效字节数：最多 16，不超过剩余消息长度
    wire [4:0] chunk_n = (remain >= 16'd16) ? 5'd16 : remain[4:0];

    // ---------------------------------------------------------------- 分组的拼装方式
    // 数据总是从偏移 0 起按 16 字节顺序到达，所以"写到 64 字节里的哪个位置"其实只有
    // 槽号（fill[6:4]，0..3）+ 槽内偏移（fill[3:0]）两个维度。分组按 4 个 128 位槽存，
    // 每个槽固定对应第 16k..16k+15 字节（大端，槽内 [127:120] 是这一槽的第一个字节）。
    // 这样每拍只改一个槽（4 选 1 的 128 位选择），填充也只在 16 字节内做字节比较——
    // 如果按"512 位分组里任意字节位置写入"来写，就是 64 路 × 512 位的交叉开关，
    // 单 lane 约 1.9 万 LUT、250MHz 也过不去（见 AGENTS.md 的资源表）。
    wire [1:0]  sidx = fill[6:4];           // 当前要写的槽号
    wire [3:0]  soff = fill[3:0];           // 槽内已有字节数

    // 当前分组的第 k 个槽（变量基址的索引部分选择，综合成 4 选 1）
    function automatic logic [127:0] slot_of(input logic [511:0] b, input logic [1:0] k);
        return b[511 - 128 * 32'(k) -: 128];
    endfunction

    // 只保留前 n 个字节（尾块后面的字节清零，后面拼填充时不会带进去）
    function automatic logic [127:0] mask_chunk(input logic [127:0] d, input int n);
        logic [127:0] r;
        for (int i = 0; i < 16; i++)
            r[127 - 8 * i -: 8] = (i < n) ? d[127 - 8 * i -: 8] : 8'h00;
        return r;
    endfunction

    // 填充头：槽内第 o 字节放 0x80，其后清零
    function automatic logic [127:0] pad_slot(input logic [127:0] d, input int o);
        logic [127:0] r;
        for (int i = 0; i < 16; i++)
            r[127 - 8 * i -: 8] = (i < o) ? d[127 - 8 * i -: 8] :
                                  (i == o) ? 8'h80 : 8'h00;
        return r;
    endfunction

    wire [127:0] chunk_m = mask_chunk(msg_in_data, int'(chunk_n));
    wire [127:0] tail    = slot_of(blk_q, sidx);          // 正在填的这个槽
    wire [127:0] tail_pd = pad_slot(tail, int'(soff));    // 填好 0x80 / 补零的版本
    wire [127:0] len_slot = {64'h0, bits};                // 分组最后 16 字节：56 字节 0 + 比特长度
    // s == 3 时长度就在填充槽自己的低 8 字节里
    wire [127:0] tail_pd3 = {tail_pd[127:64], bits};

    wire [127:0] s0 = blk_q[511:384];
    wire [127:0] s1 = blk_q[383:256];
    wire [127:0] s2 = blk_q[255:128];

    // 单个填充分组：s 之前的槽是本块的消息数据，s 槽补 0x80，其后清 0（最后一槽放长度）
    logic [511:0] pad_blk;
    always_comb begin
        unique case (sidx)
            2'd0:    pad_blk = {tail_pd,  128'h0,   128'h0,   len_slot};
            2'd1:    pad_blk = {s0,       tail_pd, 128'h0,   len_slot};
            2'd2:    pad_blk = {s0,       s1,      tail_pd,  len_slot};
            default: pad_blk = {s0,       s1,      s2,       tail_pd3};
        endcase
    end

    // 收一个消息块：只改 sidx 这个槽（在下面 M_DATA 里按槽写）

    wire req_accepted = pipe_req_valid && pipe_req_grant;   // 这一拍请求已进流水线

    assign pipe_req_valid = (st == M_ISSUE);
    assign pipe_req_block = blk_q;
    assign pipe_req_state = v_q;
    assign blk_count      = nblk_q;

    always_ff @(posedge clk) begin
        if (flush_q) begin
            st             <= M_IDLE;
            v_q            <= '0;
            blk_q          <= '0;
            fill           <= '0;
            bytes_q        <= '0;
            rx_q           <= '0;
            nblk_q         <= '0;
            pad_q          <= 1'b0;
            pad2_q         <= 1'b0;
            pad_step       <= 1'b0;
            // 在途分组作废：结果还会出来，记进 drop_q，到了直接丢掉（rst 的情况在块末尾单独清零）
            drop_q         <= drop_q + (req_accepted ? 2'd1 : 2'd0) + (issue_q ? 2'd1 : 2'd0);
            issue_q        <= 1'b0;
            dgst_out_valid <= 1'b0;
            dgst_out_data  <= '0;
        end
        else begin
            // 作废请求的结果可能在任何一个状态里回来，先统一消掉；M_WAIT 里看到的 drop_q 是消掉之前的值
            if (pipe_rsp_valid && (drop_q != 2'd0)) drop_q <= drop_q - 2'd1;

            unique case (st)
                M_IDLE, M_DONE: begin
                    // blk_q 在 M_IDLE / M_DONE 里一定是 0（flush 和最后一组算完都清了），不用再清；
                    // 旧摘要的 dgst_out_data 不清，dgst_out_valid 清掉就不会被当成新结果（摘要不是机密）。
                    if (cfg_q) begin
                        v_q            <= IV;
                        fill           <= '0;
                        bytes_q        <= cfg_bytes;
                        rx_q           <= '0;
                        nblk_q         <= '0;
                        pad_q          <= 1'b0;
                        pad2_q         <= 1'b0;
                        pad_step       <= 1'b0;
                        issue_q        <= 1'b0;
                        dgst_out_valid <= 1'b0;
                        st             <= (cfg_bytes == 16'd0) ? M_PAD : M_DATA;
                    end
                end

                M_DATA: begin
                    if (msg_in_valid) begin
                        // 只写 sidx 这一个槽（每槽单独的使能，见文件头“时序”）
                        unique case (sidx)
                            2'd0:    blk_q[511:384] <= chunk_m;
                            2'd1:    blk_q[383:256] <= chunk_m;
                            2'd2:    blk_q[255:128] <= chunk_m;
                            default: blk_q[127:0]   <= chunk_m;
                        endcase
                        rx_q  <= rx_q + {11'd0, chunk_n};
                        if (fill + 7'(chunk_n) == 7'd64) begin
                            // 收满一组：清空缓存，这一组直接压缩
                            fill <= '0;
                            pad_q <= 1'b0;
                            st    <= M_ISSUE;
                        end
                        else begin
                            // 尾块：先补好填充，和消息一起进压缩，不单独送
                            fill <= fill + 7'(chunk_n);
                            if (rx_q + {11'd0, chunk_n} == bytes_q) st <= M_PAD;
                        end
                    end
                end

                M_PAD: begin
                    if (!pad_step) begin
                        pad2_q <= (fill > 7'd55);
                        // fill ≥ 56 时放不下长度：sidx 一定是 3，本组只补 0x80 和 0（tail_pd 已补好），
                        // **不带长度**，长度放第二组；否则用 pad_blk（最后一槽里直接是长度）
                        blk_q  <= (fill > 7'd55) ? {s0, s1, s2, tail_pd} : pad_blk;
                    end
                    else begin
                        pad2_q <= 1'b0;
                        blk_q  <= {448'h0, 64'(bits)};
                    end
                    pad_q <= 1'b1;
                    st    <= M_ISSUE;
                end

                M_ISSUE: if (pipe_req_grant) begin
                    issue_q <= 1'b1;
                    st      <= M_WAIT;
                end

                M_WAIT: begin
                    if (pipe_rsp_valid && (drop_q == 2'd0) && issue_q) begin
                        issue_q <= 1'b0;
                        v_q    <= v_q ^ pipe_rsp_state;
                        nblk_q <= nblk_q + 8'd1;
                        if (!pad_q) begin
                            // 消息分组：还有消息就继续收，否则进填充
                            if (rx_q != bytes_q) st <= M_DATA;
                            else                 st <= M_PAD;
                        end
                        else if (pad2_q && !pad_step) begin
                            // 填充的第一组补满了还得再补一组长度
                            pad_step <= 1'b1;
                            st       <= M_PAD;
                        end
                        else begin
                            // 最后一个分组已算完：摘要 = V(i+1)，寄存器输出，保持到下次 cfg / flush
                            dgst_out_data  <= v_q ^ pipe_rsp_state;
                            dgst_out_valid <= 1'b1;
                            v_q            <= '0;
                            blk_q          <= '0;
                            bytes_q        <= '0;
                            st             <= M_DONE;
                        end
                    end
                end

                default: st <= M_IDLE;
            endcase
        end
        // 复位时流水线的在途分组随 valid 一起清掉，没有结果要丢（见文件头）
        if (rst) drop_q <= 2'd0;
    end

endmodule

`default_nettype wire
