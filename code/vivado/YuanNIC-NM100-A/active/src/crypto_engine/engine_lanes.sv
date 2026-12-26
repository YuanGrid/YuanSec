// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// engine_lanes：N 路并行运算 lane（多会话卸载的核心结构，S1-2）。
//
// 为什么是 N 个独立 lane（private/docs/FPGA加速研发计划.md §2.1）：
//   TLS 握手运算是互相独立的短任务。一张卡要同时服务几千个会话，靠的是
//   多实例并行，不是单实例更快。每个 lane 有自己的缓冲、状态和运算核，
//   N 个 lane 同时在算，互不影响、互不排队。
//
// 主机访问零拷贝：lane 的寄存器和缓冲全部映射在 BAR2 窗口里，
// 用户态（provider）经 /dev/yuannic mmap BAR2 后直接 MMIO 读写——
// 提交一个运算 = 写 OPCODE/IN_LEN + 写 IN_BUF + 写 CONTROL.start（全是用户态 MMIO），
// 等结果 = 轮询本 lane 的 STATUS（仍是 MMIO）。**没有系统调用，没有内核拷贝**。
// 不同线程用不同 lane，天然无锁。
//
// BAR2 窗口内布局（偏移相对窗口基址，经 crypto_engine 的路由器接入，见 crypto_engine.sv）：
//   REG_BASE + L*0x40 + 0x00  OPCODE    RW  [7:0] 操作、[15:8] 算法（device_request.h）
//   REG_BASE + L*0x40 + 0x04  IN_LEN    RW  输入字节数（busy 时写无效）
//   REG_BASE + L*0x40 + 0x08  OUT_LEN   RO  输出字节数
//   REG_BASE + L*0x40 + 0x0C  STATUS    RO/W1C bit0 busy、bit1 done、bit2 err、[15:8] 错误码
//   REG_BASE + L*0x40 + 0x10  CONTROL   WO  bit0 start（busy 时无效）、bit1 软复位
//   REG_BASE + L*0x40 + 0x14  CYCLES    RO  本次运算周期数
//   REG_BASE + L*0x40 + 0x18  TAG       RW  主机标识（提交时写，读回配对）
//   REG_BASE + L*0x40 + 0x1C  OP_COUNT  RO
//   REG_BASE + L*0x40 + 0x20  ERR_COUNT RO
//   REG_BASE + L*0x40 + 0x24  IN_SIZE   RO
//   REG_BASE + L*0x40 + 0x28  OUT_SIZE  RO
//   BUF_BASE + L*BUF_STRIDE + 0x0000..BUF_BYTES-1        IN_BUF   （8KB：0x0000..0x1FFF）
//   BUF_BASE + L*BUF_STRIDE + BUF_BYTES..2*BUF_BYTES-1   OUT_BUF  （8KB：0x2000..0x3FFF）
//   BUF_STRIDE = 2 * BUF_BYTES（8KB 时 0x4000），译码全由 IDX_W 推出，改 BUF_WORDS 不用动代码。
//   GBL_BASE + 0x00  SM4_CYCLES  RO  自清零以来的时钟数（S2-G1 吞吐测量）
//   GBL_BASE + 0x04  SM4_ISSUES  RO  进共享 SM4 流水线的分组数
//   GBL_BASE + 0x08  SM4_CLEAR   WO  写 bit0 清零上面两个计数
//
// 参数默认值 = 出货配置（16 lane × 8KB，2026-12-12 从 4KB 改上来，见 crypto_engine/AGENTS.md）：
//   regs 0x30000..0x303FF、全局计数 0x31000..，bufs 0x40000..0x7FFFF，全在 1MB 窗口内。
// 真正生效的值由 crypto_engine.sv 的 LANE_N_LANES / LANE_BUF_WORDS 传入；本文件的默认值只给单测 /
// 仿真台直接例化时对齐出货配置用。
// BUF_WORDS=1024 时退回旧的 4KB 布局（跨度 0x2000，16 lane 占 0x40000..0x4FFFF）。
// N_LANES 改成 128/256 时把 BUF_WORDS 相应减小（128 lane 用 512（2KB）、256 lane 用 256（1KB）），
// 缓冲总量不变、地址范围不变。要更大缓冲或更多 lane 走 S4 的 DMA 环。
//
// 结构（2026-12-10 改）：每 lane 的逻辑和缓冲下沉到 engine_lane 子模块，
// 缓冲再下沉到 engine_lane_ram（一个 BRAM 模块）。这样每个综合变量都只有 32K bit，
// 不会再撞 Vivado "size of variable is too large"（Synth 8-4556，B0024 失败原因）。
//
// 共享 SM4 流水线（S2-G1）：一条 sm4_pipeline（32 轮全展开，约 1.44 万 LUT）放在本模块里，
// 所有 lane 共用；每 lane 一份 sm4_mode_ctl 保存请求状态（密钥 / 链值 / 计数块）。
//   仲裁：每拍在所有 pipe_req 里按轮询指针挑一个 lane，锁存它的密钥 / 分组 / 方向后送进流水线
//         （流水线 1 分组/拍、无反压，所以选中即接受）。轮询指针每次指向被选中的下一个，
//         64 个 lane 的请求严格轮转，不会有 lane 饿死。
//   回程：流水线带 6 位 tag（= lane 号），出结果时按 tag 送回对应 lane 的 mode_ctl，
//         不需要额外的记账；同一 lane 同时只有一个分组在途，所以 tag 不会歧义。
//   GBL_BASE 的两个计数器给仿真 / 板上测流水线占用率用（总周期数 / 送入分组数）。
//
// 共享 SM3 流水线（S2-G3）：一条 sm3_pipeline（64 轮全展开，约 2.3 万 LUT / 2.8 万 FF）
// 和 SM4 完全并列——所有 lane 共用，每 lane 一份 sm3_mode_ctl。仲裁 / 回程照 SM4 那一套，
// 用**独立的轮询指针**（rr3_ptr），两条核各自选各自的 lane。同一个 lane 同一拍不会同时被
// 两条核选中：lane 的 FSM 只能停在一个算法的状态里，另一条核的模式控制器此时请求为 0。
// SM3 的 tag 同样是 lane 号；每 lane 同时只有 1 个分组在途（单流有链值依赖）。
//
// 本版运算核：回环 0x7F（原样回传）+ SM4 ECB/CBC/CTR/GCM + SM3 摘要。
// SM2 / ML-KEM / ML-DSA 核接进来时同样放共享流水线 + 每 lane 控制器。
`default_nettype none
module engine_lanes #(
  parameter int N_LANES   = 16,           // 并行 lane 数（出货配置）
  parameter int BUF_WORDS = 2048,         // 每 lane 每块缓冲 32 位字数（2048 = 8KB；1024 = 旧 4KB 布局）
  parameter int ADDR_W    = 20,
  parameter int REG_BASE  = 20'h3_0000,   // 0x100000 + 0x30000
  parameter int BUF_BASE  = 20'h4_0000,   // 0x100000 + 0x40000
  parameter int GBL_BASE  = 20'h3_1000    // 0x100000 + 0x31000（全局计数器 16 字节）
) (
  input  wire                clk,
  input  wire                rst,         // 同步、高有效

  // 主机单笔访问（engine_axil_bridge / 路由器送来，req 为电平）
  input  wire                req,
  input  wire                req_we,
  input  wire  [ADDR_W-1:0]  req_addr,
  input  wire  [31:0]        req_wdata,
  input  wire  [3:0]         req_wstrb,
  output logic               ack,
  output logic [31:0]        rdata,

  output logic [N_LANES-1:0] lane_done,   // 各 lane done 电平（诊断 / 聚合用）
  output logic               sel           // 这一笔落在 lane 窗口（组合，给上层仲裁）
);

  localparam int IDX_W      = $clog2(BUF_WORDS);
  localparam int LANE_W     = (N_LANES > 1) ? $clog2(N_LANES) : 1;
  localparam int REG_BYTES  = 1 << 6;                        // 每 lane 寄存器 64B
  localparam int BUF_BYTES  = BUF_WORDS * 4;
  localparam int BUF_STRIDE = BUF_BYTES * 2;                 // 每 lane 缓冲 2×BUF_BYTES

  // ---------------------------------------------------------------- 地址译码（组合）
  logic              dec_here;
  logic              dec_is_reg, dec_is_in, dec_is_out, dec_is_gbl;
  logic [LANE_W-1:0] dec_lane;
  logic [3:0]        dec_reg;      // 寄存器字号（字节偏移 [5:2]）
  logic [IDX_W-1:0]  dec_bidx;

  always_comb begin
    dec_here   = 1'b0;
    dec_is_reg = 1'b0; dec_is_in = 1'b0; dec_is_out = 1'b0; dec_is_gbl = 1'b0;
    dec_lane   = '0; dec_reg = '0; dec_bidx = '0;
    if (req_addr >= ADDR_W'(REG_BASE) &&
        req_addr <  ADDR_W'(REG_BASE + N_LANES * REG_BYTES)) begin
      automatic logic [ADDR_W-1:0] off;
      off        = req_addr - ADDR_W'(REG_BASE);
      dec_lane   = LANE_W'(off >> 6);   // 每 lane 64 字节
      dec_reg    = off[5:2];
      dec_is_reg = 1'b1;
      dec_here   = 1'b1;
    end
    else if (req_addr >= ADDR_W'(GBL_BASE) &&
             req_addr <  ADDR_W'(GBL_BASE + 16)) begin
      dec_reg    = req_addr[5:2];
      dec_is_gbl = 1'b1;
      dec_here   = 1'b1;
    end
    else if (req_addr >= ADDR_W'(BUF_BASE) &&
             req_addr <  ADDR_W'(BUF_BASE + N_LANES * BUF_STRIDE)) begin
      automatic logic [ADDR_W-1:0] off;
      off        = req_addr - ADDR_W'(BUF_BASE);
      // 位段：off[2+:IDX_W]=lane 内字地址、off[2+IDX_W]=IN/OUT、再往上是 lane 号。
      dec_bidx   = IDX_W'(off >> 2);
      dec_is_in  = ~off[2+IDX_W];
      dec_is_out =  off[2+IDX_W];
      dec_lane   = LANE_W'(off >> (3 + IDX_W));
      dec_here   = 1'b1;
    end
  end

  assign sel = dec_here;

  // ---------------------------------------------------------------- 两拍访问流水
  // 拍 1：锁存译码；同时把缓冲读地址送进本 lane 的 BRAM（BRAM 内部在这一拍末尾寄存）。
  // 拍 2：提交写、取 BRAM 这一拍出的数据、拉 ack。
  // 之所以是两拍：每 lane 的缓冲是同步读 BRAM（不是上一版的行为级异步读），
  // 数据比地址晚一拍，正好和本流水对齐。
  // 拍 1（!ph2 && !ack）：锁存译码，并把读地址送进 BRAM（BRAM 在本拍上升沿寄存数据）。
  // 拍 2（ph2）：提交写、取 BRAM 数据、拉 ack。
  //
  // 关键点：拍 2 拿到的是**拍 1 那次地址**对应的数据。所以拍 1 送的是 dec_*（当拍地址），
  // 但不能用 dec_* 在拍 2 选数据——那时 req_addr 可能已经变了。做法是 BRAM 读地址在拍 1
  // 用 combinational 的 dec_bidx 直接进 RAM（见下面 lane_inst 的 host_raddr），
  // 而 lane 选择用锁存的 w_lane，数据按拍 1 的 lane 号寄存到 rdata。
  logic              ph2;
  logic              w_we;
  logic [LANE_W-1:0] w_lane;
  logic [3:0]        w_reg;
  logic              w_is_in, w_is_out, w_is_reg, w_is_gbl;
  logic [IDX_W-1:0]  w_bidx;
  logic [31:0]       w_wdata;
  logic [3:0]        w_wstrb;
  logic              w_blk;        // 拍 1 时本 lane 正忙：缓冲读返回 0

  logic [31:0]       lane_in_rdata  [0:N_LANES-1];
  logic [31:0]       lane_out_rdata [0:N_LANES-1];
  logic [31:0]       lane_reg_rdata [0:N_LANES-1];
  logic [N_LANES-1:0] lane_busy;

  wire commit = ph2 && req && !ack;

  always_ff @(posedge clk) begin
    if (rst) begin
      ph2 <= 1'b0;
      ack <= 1'b0;
    end
    else if (!req) begin
      ph2 <= 1'b0;
      ack <= 1'b0;
    end
    else if (!ph2 && !ack) begin
      ph2      <= 1'b1;
      w_we     <= req_we;
      w_lane   <= dec_lane;
      w_reg    <= dec_reg;
      w_is_in  <= dec_is_in;
      w_is_out <= dec_is_out;
      w_is_reg <= dec_is_reg;
      w_is_gbl <= dec_is_gbl;
      w_bidx   <= dec_bidx;
      w_wdata  <= req_wdata;
      w_wstrb  <= req_wstrb;
      w_blk    <= lane_busy[dec_lane];
    end
    else if (ph2) begin
      ack <= 1'b1;
    end
  end

  // ---------------------------------------------------------------- 全局计数器（SM4 吞吐测量）
  logic [31:0] gbl_cycles, gbl_issues;
  wire         gbl_clear = commit && w_we && w_is_gbl && (w_reg == 4'h2) && w_wdata[0];

  // 拍 2 的读数据：BRAM 在拍 1 上升沿已把 dec_bidx 的数据寄到该 lane 的输出上，
  // 这里按锁存的 w_lane 选一个。写访问的读数据无意义，直接送 0。
  always_ff @(posedge clk) begin
    if (commit) begin
      if (w_we)          rdata <= 32'h0;
      else if (w_is_gbl) rdata <= (w_reg == 4'h0) ? gbl_cycles : gbl_issues;
      else if (w_is_reg) rdata <= lane_reg_rdata[w_lane];
      else if (w_blk)    rdata <= 32'h0;      // busy 时缓冲读返回 0
      else if (w_is_in)  rdata <= lane_in_rdata[w_lane];
      else if (w_is_out) rdata <= lane_out_rdata[w_lane];
      else               rdata <= 32'h0;
    end
  end

  // ---------------------------------------------------------------- 共享 SM4 流水线（一条，所有 lane 共用）
  logic [N_LANES-1:0] pipe_req;
  logic [N_LANES-1:0] pipe_dec;
  logic [127:0]       pipe_key  [0:N_LANES-1];
  logic [127:0]       pipe_blk  [0:N_LANES-1];

  logic [N_LANES-1:0] pipe_gnt;          // 一拍最多一位（one-hot）
  logic [LANE_W-1:0]  pipe_sel;          // 被选中的 lane 号
  logic [LANE_W-1:0]  rr_ptr;            // 轮询指针

  // 轮询仲裁：从 rr_ptr 开始找第一个请求，找不到再绕回低位
  always_comb begin
    automatic logic [N_LANES-1:0] below, cand;
    below = ({{(N_LANES-1){1'b0}}, 1'b1} << rr_ptr) - 1'b1;   // rr_ptr 以下的位
    cand  = pipe_req & ~below;
    if (cand == '0) cand = pipe_req;
    pipe_gnt = cand & (~cand + 1'b1);                        // 最低置位那一位
  end

  always_comb begin
    pipe_sel = '0;
    for (int i = 0; i < N_LANES; i++)
      if (pipe_gnt[i]) pipe_sel = LANE_W'(i);
  end

  // 发射选择（2026-12-13 改，B0028 时序）：授权那一拍只锁存 lane 号，下两拍分两级 4:1 取数据
  // （engine_issue_mux，见本文件末尾）。原来是“轮询仲裁 → 16:1 选路 → 发射寄存器”同一拍做完，
  // SM3 那一路 768 位要 9 级逻辑、布线 3.3 ns（B0028 最差路径 rr3_ptr → issue3_state，-0.496 ns）。
  // 授权仍是组合的（lane 同一拍看到授权就撤请求，不能晚），lane 的请求数据在授权后至少保持一拍不变
  // （见 sm4_mode_ctl / sm3_mode_ctl 文件头），所以晚一拍取是同一份请求。
  // 流水线本来就是 1 分组/拍、无反压，多两拍延迟只让每个分组的往返多 2 拍，吞吐不变。
  localparam int W4 = 257;                          // {decrypt, key[127:0], block[127:0]}
  logic [N_LANES*W4-1:0] pipe4_flat;
  logic [W4-1:0]         issue4_word;

  logic             issue_valid;
  logic [127:0]     issue_key, issue_blk;
  logic             issue_dec;
  logic [LANE_W-1:0] issue_tag;

  engine_issue_mux #(
    .N  (N_LANES),
    .W  (W4),
    .SW (LANE_W)
  ) sm4_issue_inst (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (|pipe_gnt),
    .in_sel    (pipe_sel),
    .in_data   (pipe4_flat),
    .out_valid (issue_valid),
    .out_sel   (issue_tag),
    .out_data  (issue4_word)
  );
  assign {issue_dec, issue_key, issue_blk} = issue4_word;

  always_ff @(posedge clk) begin
    if (rst)            rr_ptr <= '0;
    else if (|pipe_gnt) rr_ptr <= (pipe_sel == LANE_W'(N_LANES - 1)) ? '0 : pipe_sel + 1'b1;
  end

  logic             sm4_out_valid;
  logic [127:0]     sm4_out_block, sm4_out_key;
  logic [LANE_W-1:0] sm4_out_tag;

  sm4_pipeline #(
    .TAG_W (LANE_W)
  ) sm4_inst (
    .clk         (clk),
    .rst         (rst),
    .in_valid    (issue_valid),
    .in_decrypt  (issue_dec),
    .in_key      (issue_key),
    .in_block    (issue_blk),
    .in_tag      (issue_tag),
    .out_valid   (sm4_out_valid),
    .out_decrypt (),
    .out_block   (sm4_out_block),
    .out_key     (sm4_out_key),
    .out_tag     (sm4_out_tag)
  );

  // ---------------------------------------------------------------- 共享 SM3 流水线（一条，所有 lane 共用）
  // 结构和上面 SM4 一套完全并列：独立轮询指针、独立发射寄存器、tag = lane 号。
  logic [N_LANES-1:0]  pipe3_req;
  logic [511:0]        pipe3_blk   [0:N_LANES-1];
  logic [255:0]        pipe3_state [0:N_LANES-1];

  logic [N_LANES-1:0]  pipe3_gnt;
  logic [LANE_W-1:0]   pipe3_sel;
  logic [LANE_W-1:0]   rr3_ptr;

  always_comb begin
    automatic logic [N_LANES-1:0] below, cand;
    below = ({{(N_LANES-1){1'b0}}, 1'b1} << rr3_ptr) - 1'b1;
    cand  = pipe3_req & ~below;
    if (cand == '0) cand = pipe3_req;
    pipe3_gnt = cand & (~cand + 1'b1);
  end

  always_comb begin
    pipe3_sel = '0;
    for (int i = 0; i < N_LANES; i++)
      if (pipe3_gnt[i]) pipe3_sel = LANE_W'(i);
  end

  // 发射选择同 SM4（两级 4:1，授权后两拍到发射寄存器）
  localparam int W3 = 768;                          // {block[511:0], state[255:0]}
  logic [N_LANES*W3-1:0] pipe3_flat;
  logic [W3-1:0]         issue3_word;

  logic              issue3_valid;
  logic [511:0]      issue3_blk;
  logic [255:0]      issue3_state;
  logic [LANE_W-1:0] issue3_tag;

  engine_issue_mux #(
    .N  (N_LANES),
    .W  (W3),
    .SW (LANE_W)
  ) sm3_issue_inst (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (|pipe3_gnt),
    .in_sel    (pipe3_sel),
    .in_data   (pipe3_flat),
    .out_valid (issue3_valid),
    .out_sel   (issue3_tag),
    .out_data  (issue3_word)
  );
  assign {issue3_blk, issue3_state} = issue3_word;

  always_ff @(posedge clk) begin
    if (rst)             rr3_ptr <= '0;
    else if (|pipe3_gnt) rr3_ptr <= (pipe3_sel == LANE_W'(N_LANES - 1)) ? '0 : pipe3_sel + 1'b1;
  end

  logic              sm3_out_valid;
  logic [255:0]      sm3_out_state;
  logic [LANE_W-1:0] sm3_out_tag;

  sm3_pipeline #(
    .TAG_W (LANE_W)
  ) sm3_inst (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (issue3_valid),
    .in_block  (issue3_blk),
    .in_state  (issue3_state),
    .in_tag    (issue3_tag),
    .out_valid (sm3_out_valid),
    .out_state (sm3_out_state),
    .out_tag   (sm3_out_tag)
  );

  // ---------------------------------------------------------------- 全局计数器（SM4 吞吐测量）
  always_ff @(posedge clk) begin
    if (rst) begin
      gbl_cycles <= '0;
      gbl_issues <= '0;
    end
    else if (gbl_clear) begin
      gbl_cycles <= '0;
      gbl_issues <= '0;
    end
    else begin
      gbl_cycles <= gbl_cycles + 1'b1;
      if (issue_valid) gbl_issues <= gbl_issues + 1'b1;
    end
  end

  // ---------------------------------------------------------------- 共享 GHASH（一条，上下文号 = lane 号）
  // GCM 的 GF(2^128) 累加器：约 4.6 千 LUT + 1.4 千 FF，64 份放不下（29 万 LUT），所以所有 lane 共用一条，
  // 靠 in_ctx 区分上下文（每个上下文有自己的 H 和 acc）。不同 lane 每拍可以各送一个分组；
  // 同一个 lane 的两块之间有 acc 串行依赖，由 sm4_mode_ctl 自己等结果（至少隔 2 拍），本模块不管。
  logic [N_LANES-1:0] gh_req, gh_init, gh_hwe;
  logic [N_LANES-1:0] gh_gnt, gh_hgnt;              // 回给各 lane 的握手
  logic [N_LANES*128-1:0] gh_req_flat;              // lane i 的待送分组在 [i*128 +: 128]
  logic [N_LANES*128-1:0] gh_h_flat;                // lane i 的 H 在 [i*128 +: 128]

  // 选一个请求 / 一个 H 写（同一拍最多各一份；数据在授权后两拍到发射寄存器，见下）
  logic [N_LANES-1:0] gh_pick, gh_hpick;
  logic [LANE_W-1:0]  gh_sel, gh_hsel;

  always_comb begin
    gh_pick = gh_req & (~gh_req + 1'b1);            // 最低置位那一位
    if (gh_pick == '0) gh_pick = gh_req;
    gh_hpick = gh_hwe & (~gh_hwe + 1'b1);
    if (gh_hpick == '0) gh_hpick = gh_hwe;
    gh_sel = '0; gh_hsel = '0;
    for (int i = 0; i < N_LANES; i++) begin
      if (gh_pick[i])  gh_sel  = LANE_W'(i);
      if (gh_hpick[i]) gh_hsel = LANE_W'(i);
    end
  end

  // 授权组合回给 lane：模块无反压，选中即接受，所以 lane 在**同一拍**看到 g_grant 就撤请求。
  // 不能寄存一拍（那样 lane 会多保持一拍 gh_req，同一个分组被送进 GHASH 两次——2026-12-10 实测 14 次 vs 8 次）。
  assign gh_gnt  = gh_pick;
  assign gh_hgnt = gh_hpick;

  // 发射：和 SM4 / SM3 一样两级 4:1（2026-12-13，B0028 的 FSM_onehot_st → gh_hdata_issue 失败 58 条）。
  // lane 的 gh_data_q 在 M_GHW、h_q 在 M_GCM_H2 之后都不变，授权后一拍取到的是同一份。
  // in_init 例外：lane 的 gh_first 在授权那一拍就清了，所以 init 位在授权拍单独锁存、陪数据走两拍。
  // H 写和分组走同样的级数，同一上下文“先写 H、再送分组”的先后不变（中间还隔着 E_K(J0) 一整趟）。
  logic              gh_issued;
  logic [LANE_W-1:0] gh_ctx_issue;
  logic              gh_init_issue;
  logic [127:0]      gh_data_issue;
  logic              gh_hw_issued;
  logic [LANE_W-1:0] gh_ctx_hw;
  logic [127:0]      gh_hdata_issue;
  logic              gh_init_d1, gh_init_d2;

  logic              gh_out_valid;
  logic [LANE_W-1:0] gh_out_ctx;
  logic [127:0]      gh_out_data;

  engine_issue_mux #(
    .N  (N_LANES),
    .W  (128),
    .SW (LANE_W)
  ) gh_issue_inst (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (|gh_pick),
    .in_sel    (gh_sel),
    .in_data   (gh_req_flat),
    .out_valid (gh_issued),
    .out_sel   (gh_ctx_issue),
    .out_data  (gh_data_issue)
  );

  engine_issue_mux #(
    .N  (N_LANES),
    .W  (128),
    .SW (LANE_W)
  ) gh_hw_inst (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (|gh_hpick),
    .in_sel    (gh_hsel),
    .in_data   (gh_h_flat),
    .out_valid (gh_hw_issued),
    .out_sel   (gh_ctx_hw),
    .out_data  (gh_hdata_issue)
  );

  always_ff @(posedge clk) begin
    gh_init_d1    <= |(gh_pick & gh_init);
    gh_init_d2    <= gh_init_d1;
    gh_init_issue <= gh_init_d2;
  end

  ghash_unit #(
    .N_CTX (N_LANES)
  ) ghash_inst (
    .clk       (clk),
    .rst       (rst),
    .h_we      (gh_hw_issued),
    .h_ctx     (gh_ctx_hw),
    .h_data    (gh_hdata_issue),
    .in_valid  (gh_issued),
    .in_ctx    (gh_ctx_issue),
    .in_init   (gh_init_issue),
    .in_data   (gh_data_issue),
    .out_valid (gh_out_valid),
    .out_ctx   (gh_out_ctx),
    .out_data  (gh_out_data)
  );

  // ---------------------------------------------------------------- 结果回程寄存（2026-12-13，B0028 时序）
  // 三条共享核的结果原来直接从核的输出寄存器广播到 16 个 lane，tag 比较的结果在 lane 里当
  // h_q / ek_j0_q / v_q / dgst_out_data 的使能（B0028：sm4_inst → h_q / ek_j0_q 约 270 条、
  // sm3_inst tag → dgst_out_data 50 条、ghash vld_q → h_q CE 约 60 条）。现在在这里先寄存一拍：
  //   - 每 lane 一个 valid 位（tag 比较在这里做完，lane 拿到的是触发器输出）；
  //   - 结果数据每 4 个 lane 一份副本（广播分两段走），dont_touch 防止综合把相同 D 端的副本并成一个。
  // 每 lane 同时最多 1 个分组在途、结果按 tag / 上下文号配对，晚一拍不影响配对（sm3_mode_ctl 的
  // drop_q 只依赖同一 lane 结果的先后顺序，也不变）。
  localparam int GRP_N = (N_LANES + 3) / 4;

  logic [N_LANES-1:0] rsp4_v, rsp3_v, ghr_v;
  (* dont_touch = "true" *) logic [127:0] rsp4_blk [0:GRP_N-1];
  (* dont_touch = "true" *) logic [127:0] rsp4_key [0:GRP_N-1];
  (* dont_touch = "true" *) logic [255:0] rsp3_st  [0:GRP_N-1];
  (* dont_touch = "true" *) logic [127:0] ghr_data [0:GRP_N-1];

  always_ff @(posedge clk) begin
    for (int i = 0; i < N_LANES; i++) begin
      rsp4_v[i] <= !rst && sm4_out_valid && (sm4_out_tag == LANE_W'(i));
      rsp3_v[i] <= !rst && sm3_out_valid && (sm3_out_tag == LANE_W'(i));
      // GHASH 结果按上下文号送回；同一 lane 同时只有一块在途，所以不会歧义
      ghr_v[i]  <= !rst && gh_out_valid  && (gh_out_ctx  == LANE_W'(i));
    end
    for (int k = 0; k < GRP_N; k++) begin
      rsp4_blk[k] <= sm4_out_block;
      rsp4_key[k] <= sm4_out_key;
      rsp3_st[k]  <= sm3_out_state;
      ghr_data[k] <= gh_out_data;
    end
  end

  // ---------------------------------------------------------------- 共享 ML-KEM 控制器（S2-P3）
  // 一份 mlkem_controller（微码 + NTT + 点乘 + 采样 + 编解码 + sha3_shake，自带 8KB in/out 缓冲）
  // 放在本模块里，所有 lane 共用；同一时刻只服务一个 lane（所有权 mlk_owner_valid + 锁存的 lane 号）：
  //   1. lane 校验完操作 / 参数集 / 长度后拉 mlk_req，轮询仲裁选中后锁存 owner，回一拍 mlk_gnt；
  //      其它等待的 lane 保持 busy，直到轮到自己（控制器一次要几千到两万拍，串行化是设计决定）。
  //   2. 请求字段（alg / opcode / in_bytes）经 engine_issue_mux 两级 4:1 取到共享寄存器（晚 3 拍，
  //      授权到 start 至少 20 拍，够用）。
  //   3. 输入流：lane 每拍给一个 32 位字（v / idx / data），这里先经两级分组寄存器选路（按锁存
  //      的 owner，每级 4:1，避免 16:1 宽 mux 跨芯片），偶数下标存低字，奇数下标拼成 64 位字写
  //      控制器 in_mem；start 脉冲也在本侧再寄存一拍。
  //   4. 输出读地址：同样两级分组寄存器（10 位），控制器 out_rdata 再复制 GRP_N 份（每份 4 个
  //      lane，dont_touch 防合并），回到 lane 后拆成两个 32 位字写 OUT_BUF。
  //   5. 清 in_mem：lane 做完运算后拉 mlk_clr_req，本模块用 1024 拍把控制器 in_mem 写零
  //      （私钥不留卡），完成后拉一拍 mlk_clr_done；随后 lane 拉 mlk_rel 释放所有权。
  //      控制器没有 out_mem 外部写口，out_mem 的清零只能在控制器接口开放后补，见 AGENTS.md 遗留项。
  localparam int MLK_WS = 1 + IDX_W + 32;            // {v, idx, data[31:0]}
  localparam int MLK_RW = 2 + 4 + 16;                // {alg, opcode, in_bytes[15:0]}
  localparam int MLK_NP = 4 * GRP_N;

  logic [N_LANES-1:0] mlk_req, mlk_start, mlk_in_v, mlk_clr_req, mlk_rel;
  logic [1:0]         mlk_alg      [0:N_LANES-1];
  logic [3:0]         mlk_opcode   [0:N_LANES-1];
  logic [15:0]        mlk_in_bytes [0:N_LANES-1];
  logic [IDX_W-1:0]   mlk_in_idx   [0:N_LANES-1];
  logic [31:0]        mlk_in_data  [0:N_LANES-1];
  logic [9:0]         mlk_out_raddr[0:N_LANES-1];

  // 所有权 / 轮询仲裁 / 清零请求的边沿检测
  logic [N_LANES-1:0] mlk_gnt_q;
  logic               mlk_owner_valid;
  logic [LANE_W-1:0]  mlk_owner;
  logic [N_LANES-1:0] mlk_owner_oh;
  logic [LANE_W-1:0]  mlk_rr;
  logic [N_LANES-1:0] mlk_pick;
  logic [LANE_W-1:0]  mlk_pick_sel;
  logic               mlk_grant_now;
  logic               mlk_clr_active, mlk_clr_done_q, mlk_clr_req_d;
  logic [9:0]         mlk_clr_i;
  wire                mlk_clr_req_owner = |(mlk_clr_req & mlk_owner_oh);
  wire                mlk_rel_any       = |(mlk_rel & mlk_owner_oh);

  always_comb begin
    automatic logic [N_LANES-1:0] below, cand;
    below = ({{(N_LANES-1){1'b0}}, 1'b1} << mlk_rr) - 1'b1;
    cand  = mlk_req & ~below;
    if (cand == '0) cand = mlk_req;
    mlk_pick = cand & (~cand + 1'b1);
    mlk_pick_sel = '0;
    for (int i = 0; i < N_LANES; i++)
      if (mlk_pick[i]) mlk_pick_sel = LANE_W'(i);
  end

  wire mlk_ctl_busy, mlk_ctl_done;
  wire [7:0]   mlk_ctl_err;
  wire [31:0]  mlk_ctl_cycles;
  wire [63:0]  mlk_ctl_out_rdata;

  assign mlk_grant_now = (|mlk_pick) && !mlk_owner_valid && !mlk_ctl_busy &&
                         !mlk_clr_active && !mlk_clr_done_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      mlk_owner_valid <= 1'b0;
      mlk_owner       <= '0;
      mlk_owner_oh    <= '0;
      mlk_gnt_q       <= '0;
      mlk_rr          <= '0;
    end
    else begin
      mlk_gnt_q <= '0;
      if (mlk_grant_now) begin
        mlk_owner_valid <= 1'b1;
        mlk_owner       <= mlk_pick_sel;
        mlk_owner_oh    <= mlk_pick;
        mlk_gnt_q       <= mlk_pick;
        mlk_rr          <= (mlk_pick_sel == LANE_W'(N_LANES - 1)) ? '0 : mlk_pick_sel + 1'b1;
      end
      else if (mlk_rel_any) begin
        mlk_owner_valid <= 1'b0;
        mlk_owner_oh    <= '0;
      end
    end
  end

  // in_mem 清零：owner 拉 mlk_clr_req（上升沿触发），1024 拍写零后回一拍 mlk_clr_done
  always_ff @(posedge clk) begin
    if (rst) begin
      mlk_clr_active <= 1'b0;
      mlk_clr_i      <= 10'd0;
      mlk_clr_done_q <= 1'b0;
      mlk_clr_req_d  <= 1'b0;
    end
    else begin
      mlk_clr_done_q <= 1'b0;
      mlk_clr_req_d  <= mlk_clr_req_owner;
      if (!mlk_clr_active) begin
        if (mlk_clr_req_owner && !mlk_clr_req_d && mlk_owner_valid) begin
          mlk_clr_active <= 1'b1;
          mlk_clr_i      <= 10'd0;
        end
      end
      else begin
        if (mlk_clr_i == 10'd1023) begin
          mlk_clr_active <= 1'b0;
          mlk_clr_done_q <= 1'b1;
        end
        else begin
          mlk_clr_i <= mlk_clr_i + 1'b1;
        end
      end
    end
  end

  // 请求字段：两级 4:1（engine_issue_mux），owner 锁存后 3 拍出最终值
  logic [N_LANES*MLK_RW-1:0] mlk_req_flat;
  logic              mlk_rq_v;
  logic [LANE_W-1:0] mlk_rq_sel;
  logic [MLK_RW-1:0] mlk_rq_word;
  logic [1:0]        mlk_ctl_alg;
  logic [3:0]        mlk_ctl_opcode;
  logic [15:0]       mlk_ctl_in_bytes;

  engine_issue_mux #(.N(N_LANES), .W(MLK_RW), .SW(LANE_W)) mlk_rq_mux (
    .clk       (clk),
    .rst       (rst),
    .in_valid  (1'b1),
    .in_sel    (mlk_owner),
    .in_data   (mlk_req_flat),
    .out_valid (mlk_rq_v),
    .out_sel   (mlk_rq_sel),
    .out_data  (mlk_rq_word)
  );
  assign {mlk_ctl_alg, mlk_ctl_opcode, mlk_ctl_in_bytes} = mlk_rq_word;

  // 输入字流 / 输出读地址：两级分组寄存器（每级 4:1），只按锁存的 owner 取
  logic [MLK_WS-1:0] mlk_str_pad [0:MLK_NP-1];
  logic [9:0]        mlk_rad_pad [0:MLK_NP-1];
  logic [MLK_WS-1:0] mlk_str_sel [0:GRP_N-1];
  logic [9:0]        mlk_rad_sel [0:GRP_N-1];
  logic [MLK_WS-1:0] mlk_s1      [0:GRP_N-1];
  logic [MLK_WS-1:0] mlk_s2;
  logic [9:0]        mlk_r1      [0:GRP_N-1];
  logic [9:0]        mlk_r2;

  generate
    for (genvar i = 0; i < MLK_NP; i++) begin : g_mlk_pad
      if (i < N_LANES) begin : g_in
        assign mlk_str_pad[i] = {mlk_in_v[i], mlk_in_idx[i], mlk_in_data[i]};
        assign mlk_rad_pad[i] = mlk_out_raddr[i];
      end
      else begin : g_pad
        assign mlk_str_pad[i] = '0;
        assign mlk_rad_pad[i] = '0;
      end
    end
  endgenerate

  always_comb begin
    for (int k = 0; k < GRP_N; k++) begin
      mlk_str_sel[k] = mlk_str_pad[4*k + (int'(mlk_owner) % 4)];
      mlk_rad_sel[k] = mlk_rad_pad[4*k + (int'(mlk_owner) % 4)];
    end
  end

  always_ff @(posedge clk) begin
    for (int k = 0; k < GRP_N; k++) begin
      mlk_s1[k] <= mlk_str_sel[k];
      mlk_r1[k] <= mlk_rad_sel[k];
    end
    mlk_s2 <= mlk_s1[(int'(mlk_owner) / 4) % GRP_N];
    mlk_r2 <= mlk_r1[(int'(mlk_owner) / 4) % GRP_N];
  end

  // 两个 32 位字拼一个 64 位字（低字下标偶、高字下标奇）
  wire              mlk_p_v    = mlk_s2[MLK_WS-1];
  wire [IDX_W-1:0]  mlk_p_idx  = mlk_s2[32 +: IDX_W];
  wire [31:0]       mlk_p_data = mlk_s2[31:0];
  logic [31:0]      mlk_lo_q;
  always_ff @(posedge clk) begin
    if (mlk_p_v && !mlk_p_idx[0]) mlk_lo_q <= mlk_p_data;
  end

  wire        mlk_ctl_in_we    = mlk_clr_active ? 1'b1 : (mlk_p_v && mlk_p_idx[0]);
  wire [9:0]  mlk_ctl_in_waddr = mlk_clr_active ? mlk_clr_i : 10'(mlk_p_idx >> 1);
  wire [63:0] mlk_ctl_in_wdata = mlk_clr_active ? 64'd0 : {mlk_p_data, mlk_lo_q};
  // 控制器 start 在共享侧再寄存一拍：lane 的 L_MLK_START 末拍发脉冲，下一拍控制器采样，
  // 输入流水早已写完，多这一拍不影响正确性，但把 16 lane 的脉冲汇聚从控制器 start 输入上隔开。
  logic mlk_ctl_start_q;
  always_ff @(posedge clk) begin
    mlk_ctl_start_q <= !rst && (|(mlk_start & mlk_owner_oh));
  end
  wire        mlk_ctl_start    = mlk_ctl_start_q;

  // 结果回程寄存：每 lane 一个 done valid 位，err 一拍寄存，out_rdata 每 4 lane 一份副本
  logic [N_LANES-1:0] mlk_done_v_q;
  logic [7:0]         mlk_rsp_err_q;
  (* dont_touch = "true" *) logic [63:0] mlk_out_q [0:GRP_N-1];
  always_ff @(posedge clk) begin
    for (int i = 0; i < N_LANES; i++)
      mlk_done_v_q[i] <= !rst && mlk_owner_valid &&
                         (mlk_owner == LANE_W'(i)) && mlk_ctl_done;
    if (mlk_ctl_done) mlk_rsp_err_q <= mlk_ctl_err;
    for (int k = 0; k < GRP_N; k++)
      mlk_out_q[k] <= mlk_ctl_out_rdata;
  end

  // 共享 ML-KEM 控制器（DBG=0：调试读口整份被裁掉）
  mlkem_controller #(.DBG(1'b0)) mlkem_inst (
    .clk        (clk),
    .rst        (rst),
    .start      (mlk_ctl_start),
    .alg        (mlk_ctl_alg),
    .opcode     (mlk_ctl_opcode),
    .in_bytes   (mlk_ctl_in_bytes),
    .out_bytes  (16'(BUF_BYTES)),
    .in_we      (mlk_ctl_in_we),
    .in_waddr   (mlk_ctl_in_waddr),
    .in_wdata   (mlk_ctl_in_wdata),
    .out_we     (),
    .out_waddr  (),
    .out_wdata  (),
    .out_raddr  (mlk_r2),
    .out_rdata  (mlk_ctl_out_rdata),
    .busy       (mlk_ctl_busy),
    .done       (mlk_ctl_done),
    .err        (mlk_ctl_err),
    .cycles     (mlk_ctl_cycles),
    .dbg_en     (1'b0),
    .dbg_poly   (5'd0),
    .dbg_row    (6'd0),
    .dbg_data   ()
  );

  // ---------------------------------------------------------------- 每 lane 一份实例
  generate
    for (genvar g = 0; g < N_LANES; g++) begin : g_lane
      // 常量一律先落到 localparam：Vivado 不接受 generate 里直接写 LANE_W'(g)（Synth 8-196）
      localparam logic [LANE_W-1:0] LANE_ID = g;
      localparam int                GI      = g / 4;     // 本 lane 用第几份结果副本
      wire sel_lane = (w_lane == LANE_ID);

      // 发射选择的输入：各 lane 的请求数据拼成扁平向量（engine_issue_mux 的端口）
      assign pipe4_flat[g*W4 +: W4] = {pipe_dec[g], pipe_key[g], pipe_blk[g]};
      assign pipe3_flat[g*W3 +: W3] = {pipe3_blk[g], pipe3_state[g]};
      assign mlk_req_flat[g*MLK_RW +: MLK_RW] = {mlk_alg[g], mlk_opcode[g], mlk_in_bytes[g]};

      engine_lane #(
        .BUF_WORDS (BUF_WORDS),
        .IDX_W     (IDX_W)
      ) lane_inst (
        .clk         (clk),
        .rst         (rst),
        // 主机缓冲写：拍 2、写 IN_BUF、本 lane
        .host_wr     (commit && w_we && w_is_in && sel_lane),
        .host_waddr  (w_bidx),
        .host_wdata  (w_wdata),
        .host_wstrb  (w_wstrb),
        // 主机缓冲读地址：拍 1 的组合地址（BRAM 在这一拍末尾寄存数据）
        .host_raddr  (dec_bidx),
        .in_rdata    (lane_in_rdata[g]),
        .out_rdata   (lane_out_rdata[g]),
        // 主机寄存器写 / 读
        .wr_reg      (commit && w_we && w_is_reg && sel_lane),
        .wr_sel      (w_reg),
        .wr_data     (w_wdata),
        .rd_sel      (w_reg),
        .reg_rdata   (lane_reg_rdata[g]),
        // 共享 SM4 流水线
        .pipe_req    (pipe_req[g]),
        .pipe_key    (pipe_key[g]),
        .pipe_block  (pipe_blk[g]),
        .pipe_decrypt(pipe_dec[g]),
        .pipe_gnt    (pipe_gnt[g]),
        .pipe_rsp_valid (rsp4_v[g]),
        .pipe_rsp_block (rsp4_blk[GI]),
        .pipe_rsp_key   (rsp4_key[GI]),
        // 共享 SM3 流水线
        .p3_req       (pipe3_req[g]),
        .p3_block     (pipe3_blk[g]),
        .p3_state     (pipe3_state[g]),
        .p3_gnt       (pipe3_gnt[g]),
        .p3_rsp_valid (rsp3_v[g]),
        .p3_rsp_state (rsp3_st[GI]),
        // 共享 GHASH
        .g_req          (gh_req[g]),
        .g_init         (gh_init[g]),
        .g_data         (gh_req_flat[g*128 +: 128]),
        .g_grant        (gh_gnt[g]),
        .g_rsp_valid    (ghr_v[g]),
        .g_rsp_data     (ghr_data[GI]),
        .g_h_we         (gh_hwe[g]),
        .g_h_data       (gh_h_flat[g*128 +: 128]),
        .g_h_grant      (gh_hgnt[g]),
        // 共享 ML-KEM 控制器
        .mlk_req        (mlk_req[g]),
        .mlk_alg        (mlk_alg[g]),
        .mlk_opcode     (mlk_opcode[g]),
        .mlk_in_bytes   (mlk_in_bytes[g]),
        .mlk_start      (mlk_start[g]),
        .mlk_in_v       (mlk_in_v[g]),
        .mlk_in_idx     (mlk_in_idx[g]),
        .mlk_in_data    (mlk_in_data[g]),
        .mlk_out_raddr  (mlk_out_raddr[g]),
        .mlk_clr_req    (mlk_clr_req[g]),
        .mlk_rel        (mlk_rel[g]),
        .mlk_gnt        (mlk_gnt_q[g]),
        .mlk_done_v     (mlk_done_v_q[g]),
        .mlk_rsp_err    (mlk_rsp_err_q),
        .mlk_rsp_data   (mlk_out_q[GI]),
        .mlk_clr_done   (mlk_clr_done_q),
        .busy        (lane_busy[g]),
        .done        (lane_done[g])
      );
    end
  endgenerate

endmodule
// ============================================================================
// engine_issue_mux：共享核的两级发射选择（2026-12-13，B0028 时序）
//
// 授权那一拍（in_valid）只锁存 lane 号；下一拍每 4 个 lane 一组做 4:1，锁进组寄存器；
// 再下一拍按组号做 4:1，锁进发射寄存器（out_*）。每级都是“寄存器 → 一个 LUT6 → 寄存器”，
// 组寄存器落在 lane 和共享核之间，跨芯片的长线被分成两段。
// 原来的写法是授权（组合轮询仲裁）+ N:1 选路 + 发射寄存器同一拍：16 lane × 768 位的 SM3 那一路
// 要 9 级逻辑、布线 3.3 ns，B0028 的最差路径就是它。
//
// 要求：被授权 lane 的 in_data 在授权后**下一拍**仍保持（模式控制器在等待态里不改请求寄存器）。
// 延迟：in_valid 之后第 3 拍 out_valid（原来是第 1 拍）。无反压，每拍可以授权一个。
// ============================================================================
module engine_issue_mux #(
  parameter int N  = 16,          // lane 数
  parameter int W  = 128,         // 每 lane 数据位宽
  parameter int SW = 4            // lane 号位宽
) (
  input  wire              clk,
  input  wire              rst,
  input  wire              in_valid,
  input  wire  [SW-1:0]    in_sel,
  input  wire  [N*W-1:0]   in_data,       // lane i 的数据在 [i*W +: W]
  output logic             out_valid,
  output logic [SW-1:0]    out_sel,
  output logic [W-1:0]     out_data
);

  localparam int G  = (N + 3) / 4;        // 组数
  localparam int NP = 4 * G;              // 补齐到 4 的倍数

  // 补零到 NP 个 lane，组内下标永远不越界
  logic [NP*W-1:0] din;
  generate
    if (NP == N) begin : g_full
      assign din = in_data;
    end
    else begin : g_pad
      assign din = {{((NP - N) * W){1'b0}}, in_data};
    end
  endgenerate

  logic          v1, v2;
  (* max_fanout = 64 *) logic [SW-1:0] sel1;
  (* max_fanout = 64 *) logic [SW-1:0] sel2;
  logic [W-1:0]  grp [0:G-1];

  always_ff @(posedge clk) begin
    if (rst) begin
      v1        <= 1'b0;
      v2        <= 1'b0;
      out_valid <= 1'b0;
    end
    else begin
      v1        <= in_valid;
      v2        <= v1;
      out_valid <= v2;
    end
  end

  // 数据级不复位（只看 valid）
  always_ff @(posedge clk) begin
    sel1    <= in_sel;
    sel2    <= sel1;
    out_sel <= sel2;
    for (int k = 0; k < G; k++)
      grp[k] <= din[(4 * k + (int'(sel1) % 4)) * W +: W];
    out_data <= grp[int'(sel2) / 4];
  end

endmodule

`default_nettype wire
