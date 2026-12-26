// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// engine_lane：一个并行运算 lane（engine_lanes 的 generate 里每路一份）。
//
// 拆成子模块的原因（2026-12-10）：原来 64 路的缓冲放在 engine_lanes 里写成
//   logic [31:0] in_mem [0:63][0:1023];     // 2097152 bit
// 单个变量超过 Vivado 1000000 bit 上限（Synth 8-4556），B0024 综合失败。
// 现在每 lane 的缓冲是 engine_lane_ram 的一个实例（每个变量 32K bit），
// 同时把寄存器组和状态机也收进来——lane 内部的信号再大也不会和别的 lane 叠在一个变量上。
//
// 主机访问和 FSM 共用两块缓冲的端口：
//   IN_BUF  写口：busy 时 FSM（清字），空闲时主机；主机写 busy 时直接丢弃。
//   IN_BUF  读口：busy 时 FSM（回环读 / SM4 取分组），空闲时主机；主机读 busy 时上层返回 0。
//   OUT_BUF 写口：只有 FSM（主机写 OUT_BUF 丢弃）；读口只有主机。
// 所以 FSM 永远拿到自己那一份端口，不需要和主机仲裁。
//
// 数据安全（研究文档 §5.5）：运算后用过的 IN 字清零；OUT 残留清零；出错 / 软复位整块清零。
// SM4 请求的 64 字节参数头里有密钥，头读完就逐字清零（见 L_HDR）；密钥 / 链值 / 计数块
// 在 sm4_mode_ctl 里，请求结束或 flush 时清零。
//
// ---------------------------------------------------------------- 算法
//   0x7F 回环      操作 1：IN_BUF → OUT_BUF 原样回传（S1 链路自检，L_RUN）
//   0x31–0x34 SM4  ECB / CBC / CTR / GCM，操作 0x08 加密 / 0x09 解密。
//                 请求格式见 code/pqc/include/device_request.h：
//                   字节 0x00–0x0F 密钥、0x10–0x1F IV、0x20–0x23 aad_len（小端）、0x24–0x3F 保留；
//                   之后是 AAD（只有 GCM，补零到 16 字节整数倍）和数据。
//                 字节序：缓冲是 32 位字小端（字节 i 在字 i/4 的第 i%4 字节），SM4 分组是
//                 GB/T 32907 的大端（[127:120] 是第 0 字节），转换在 swap_bytes() 里做。
//                 GCM（0x34）的输出 = 数据 ‖ 16 字节 tag；解密不做 tag 比较（和参考模型一致）。
//   0x41 SM3        操作 0x0A 摘要（GB/T 32905），输入就是消息本身（没有参数头，长度可以为 0），
//                 输出 32 字节摘要。字节序同上：从 IN_BUF 每 4 个字拼一个 128 位大端块送
//                 sm3_mode_ctl，填充（0x80 / 补零 / 64 位比特长度）由它做，尾块不必补零；
//                 摘要的 32 个大端字节按 swap_bytes() 换回字小端写 OUT_BUF。
//
// 数据通路（SM4：L_HDR → L_CHK → L_CFG → L_BLK → L_TAIL）：
//   L_HDR  逐字读 0..15 号字（密钥 / IV / aad_len），读的同时清零；
//   L_CHK  按 device_simulator.c 的 run_sm4 顺序做检查（操作 → 长度 → aad → 对齐 → 输出容量），
//          最后按 GCM 追加 16 字节输出容量；出错进 L_WIPE（整块清零），否则 L_CFG；
//   L_CFG  把模式 / 密钥 / IV / 分组数送给 sm4_mode_ctl（前一拍已 flush），
//   L_BLK  每个分组：4 拍从 IN_BUF 取（顺手清零）→ 拼成 128 位大端 → 送模式控制器 →
//          等它出结果 → 4 拍写回 OUT_BUF。最后一个分组可能不满 16 字节（只有 CTR 允许），
//          用字节掩码把无效字节清掉。
//   L_AAD  （只有 GCM）AAD 分组流：读一组 → 按 aad_len 屏蔽补零字节 → 送 GHASH；
//   L_TAG  （只有 GCM）等模式控制器算完 tag，按字节对齐写进 OUT_BUF（数据长度不必是 16 的倍数）；
//   L_TAIL 清 OUT_BUF 里上次更长的残留，置 done / OUT_LEN。
//
// 数据通路（SM3：L_SM3_HDR → L_SM3_CFG → L_SM3_BLK → L_SM3_OUT → L_TAIL）：
//   L_SM3_HDR  检查操作（只收 0x0A），算输入字数（清缓冲用）、输出固定 32 字节；这一拍同时
//              flush sm3_mode_ctl（新请求前必须清链值 / 块缓存 / 摘要，并记下在途分组）；
//   L_SM3_CFG  送 cfg_bytes = IN_LEN；
//   L_SM3_BLK  每个 16 字节块：4 拍从 IN_BUF 取（顺手清零）→ 拼 128 位大端 → 等 msg_in_ready
//              握手 → 下一块。块数按 in_len 算，尾块不满 16 字节由模式控制器丢弃多余字节；
//   L_SM3_OUT  等 dgst_out_valid，把 256 位摘要按 32 位字换回小端写 OUT_BUF。
//
// 每 lane 同时只有 1 个分组在途（理由见 sm4_mode_ctl.sv 的文件头，SM3 有链值依赖同理）。
// 所有 lane 共用 engine_lanes 里的一条 sm4_pipeline 和一条 sm3_pipeline，由两套独立的轮询
// 仲裁各选一个 lane 每拍送一个分组进去；同一个 lane 同一拍只可能出现在其中一条上
// （FSM 只能停在一个算法的状态里，另一条的 mode_ctl 此时 pipe_req_valid 为 0）。
//
// ---------------------------------------------------------------- 时序（2026-12-13，B0028 → B0030）
// 时序问题只改 RTL（private/skill/timing_closure.md）。B0028 在本模块里的失败路径和对应改法：
//   1. 主机写 start / 软复位：wr_sel_q / wr_data_q 在 16 个 lane 里 D 端相同，被综合并成一份，
//      软复位又门控整个状态机，于是出现 lane0 的 wr_sel_q → lane1 的 sm4_word CE 这种跨 lane 路径
//      （约 210 条）。现在 start / 软复位在本 lane 的 wr_reg 上直接译码后寄存（start_q / softrst_q）。
//   2. 启动时的算法 / 长度判断（r_in_len > BUF_BYTES 等）提前寄存（k_*），不再现算后去做 CE。
//   3. IN_BUF 读数据先寄存一拍（rd_q）再分给参数头 / 分组拼装寄存器：BRAM 没开输出寄存器，
//      读出后直接扇出到约 20 组寄存器（约 130 条）。所有取数节拍因此顺延一拍：
//      回环多一级 fetch2_*，参数头用 hdr_id，分组取数在 w=2..5 装字、w=5 进 PH_P。
//   4. L_CHK 的检查和派生值分两级提前寄存（ca_* / chk_*_q / c_*），sm4_aad 在 L_HDR 第 8 个字就到了，
//      离 L_CHK 至少 8 拍；末分组判断（sm4_last_q / aad_last_q）也提前寄存。
//   5. 给模式控制器的 valid 是专用触发器（v_blk_q / v_aad_q / v_msg_q），不是 lstate 译码；
//      sm4_word / dgst_q / tag 映像在等待态里每拍装载，valid 只决定什么时候离开等待态，
//      不再做 128 / 256 位寄存器的使能。tag 预先按数据长度的字内偏移排成 5 个输出字（tag_w / tag_s）。
`default_nettype none
module engine_lane #(
  // 默认值 = 出货配置（每块 8KB，2026-12-12 从 4KB 改上来）。BUF_WORDS=1024 即退回 4KB 布局，
  // 下面 WADDR_W / BLK_W / DLEN_W 全都跟着变，不用改本文件的其它地方。
  // IDX_W 必须等于 $clog2(BUF_WORDS)（engine_lanes 用它统一的 IDX_W 传进来）。
  parameter int BUF_WORDS = 2048,
  parameter int IDX_W     = 11
) (
  input  wire               clk,
  input  wire               rst,          // 同步、高有效

  // ---- 主机缓冲访问（上层已按 lane 号门控，只有选中的 lane 收到）
  input  wire               host_wr,      // 主机写 IN_BUF（本 lane）
  input  wire  [IDX_W-1:0]  host_waddr,
  input  wire  [31:0]       host_wdata,
  input  wire  [3:0]        host_wstrb,
  input  wire  [IDX_W-1:0]  host_raddr,   // 主机读地址（IN / OUT 各一个读口，上层自己选）
  output logic [31:0]       in_rdata,     // 比 host_raddr 晚一拍
  output logic [31:0]       out_rdata,

  // ---- 主机寄存器访问（上层已按 lane 号门控）
  input  wire               wr_reg,       // 本 lane 的寄存器写
  input  wire  [3:0]        wr_sel,       // 寄存器字号（字节偏移 [5:2]）
  input  wire  [31:0]       wr_data,
  input  wire  [3:0]        rd_sel,       // 寄存器读字号（组合，无门控）
  output logic [31:0]       reg_rdata,

  // ---- 共享 SM4 流水线（engine_lanes 里一个实例，轮询仲裁；结果按 tag 送回本 lane）
  output logic              pipe_req,
  output logic [127:0]      pipe_key,
  output logic [127:0]      pipe_block,
  output logic              pipe_decrypt,
  input  wire               pipe_gnt,     // 本拍仲裁选中本 lane：上面的请求已进流水线
  input  wire               pipe_rsp_valid,
  input  wire  [127:0]      pipe_rsp_block,
  input  wire  [127:0]      pipe_rsp_key,

  // ---- 共享 SM3 流水线（同 SM4，独立仲裁；结果按 tag 送回本 lane）
  output logic              p3_req,
  output logic [511:0]      p3_block,
  output logic [255:0]      p3_state,
  input  wire               p3_gnt,
  input  wire               p3_rsp_valid,
  input  wire  [255:0]      p3_rsp_state,

  // ---- 共享 GHASH（engine_lanes 里一个实例，上下文号 = lane 号，由 generate 常量给）
  output logic              g_req,
  output logic              g_init,
  output logic [127:0]      g_data,
  input  wire               g_grant,      // 本拍仲裁选中，已进 GHASH 发射寄存器
  input  wire               g_rsp_valid,  // 本上下文这一块的结果
  input  wire  [127:0]      g_rsp_data,
  output logic              g_h_we,
  output logic [127:0]      g_h_data,
  input  wire               g_h_grant,

  // ---- 共享 ML-KEM 控制器（engine_lanes 里一个实例，一次只服务一个 lane）
  // 请求：mlk_req 保持到 mlk_gnt（一拍脉冲）；alg / opcode / in_bytes 在授权前已稳定。
  output logic              mlk_req,
  output logic  [1:0]       mlk_alg,
  output logic  [3:0]       mlk_opcode,
  output logic  [15:0]      mlk_in_bytes,
  output logic              mlk_start,    // 一拍脉冲：输入搬完后启动控制器
  output logic              mlk_in_v,     // 32 位字流：把 IN_BUF 拼成 64 位字送控制器 in_mem
  output logic  [IDX_W-1:0] mlk_in_idx,
  output logic  [31:0]      mlk_in_data,
  output logic  [9:0]       mlk_out_raddr,// 读控制器 out_mem 的 64 位字地址
  output logic              mlk_clr_req,  // 请 engine_lanes 清控制器 in_mem（私钥不留卡）
  output logic              mlk_rel,      // 一拍脉冲：释放控制器所有权
  input  wire               mlk_gnt,
  input  wire               mlk_done_v,   // 一拍脉冲：控制器 done（仅所有者）
  input  wire   [7:0]       mlk_rsp_err,  // 控制器错误码（1/2/3）
  input  wire   [63:0]      mlk_rsp_data, // 控制器 out_mem 读数据（比 mlk_out_raddr 晚 4 拍）
  input  wire               mlk_clr_done, // 一拍脉冲：in_mem 清零完成

  // ---- 状态
  output logic              busy,
  output logic              done
);

  localparam int BUF_BYTES = BUF_WORDS * 4;

  // 位宽一律从 BUF_WORDS 推出（2026-12-12 缓冲 4KB → 8KB 时一并参数化）：
  //   以后改缓冲大小只动 crypto_engine.sv 的一个参数，不用再逐处数位宽。
  //   4KB（BUF_WORDS=1024）时 WADDR_W / BLK_W / DLEN_W = 11 / 9 / 13；8KB（2048）时 = 12 / 10 / 14。
  //   字地址上限 = BUF_WORDS - 1，所以 WADDR_W 一定够；分组数上限 BUF_BYTES/16（512）一定在 BLK_W 位内。
  localparam int WADDR_W = IDX_W + 1;                    // 缓冲字地址（能表示 BUF_WORDS，越界判定用它）
  localparam int BLK_W   = $clog2(BUF_BYTES / 16 + 1);   // 16 字节分组数 / 分组号
  localparam int DLEN_W  = $clog2(BUF_BYTES + 1);        // 数据字节数

  localparam logic [7:0] ALG_LOOPBACK  = 8'h7F;
  localparam logic [7:0] ALG_SM4_ECB   = 8'h31;
  localparam logic [7:0] ALG_SM4_CBC   = 8'h32;
  localparam logic [7:0] ALG_SM4_CTR   = 8'h33;
  localparam logic [7:0] ALG_SM4_GCM   = 8'h34;
  localparam logic [7:0] ALG_SM3       = 8'h41;
  localparam logic [7:0] ALG_MLKEM_512 = 8'h01;
  localparam logic [7:0] ALG_MLKEM_768 = 8'h02;
  localparam logic [7:0] ALG_MLKEM_1024= 8'h03;
  localparam logic [7:0] OP_LOOPBACK   = 8'h01;
  localparam logic [7:0] OP_ENCRYPT    = 8'h08;
  localparam logic [7:0] OP_DECRYPT    = 8'h09;
  localparam logic [7:0] OP_DIGEST     = 8'h0A;
  localparam logic [7:0] OP_KEYGEN     = 8'h01;
  localparam logic [7:0] OP_ENCAPS     = 8'h02;
  localparam logic [7:0] OP_DECAPS     = 8'h03;
  localparam logic [7:0] ERR_OPCODE    = 8'h01;
  localparam logic [7:0] ERR_ALGORITHM = 8'h02;
  localparam logic [7:0] ERR_LENGTH    = 8'h03;

  // 模式号与 sm4_mode_ctl 的编码一致
  localparam logic [1:0] MODE_ECB = 2'd0;
  localparam logic [1:0] MODE_CBC = 2'd1;
  localparam logic [1:0] MODE_GCM = 2'd3;

  localparam int HDR_WORDS = 16;          // SM4 参数头 64 字节

  // ---------------------------------------------------------------- 寄存器
  logic [15:0] r_opcode;
  logic [15:0] r_in_len;
  logic [15:0] r_out_len;
  logic [31:0] r_tag;
  logic [31:0] r_cycles;
  logic [31:0] r_op_cnt;
  logic [31:0] r_err_cnt;
  logic        r_done;
  logic        r_err;
  logic  [7:0] r_code;

  // 启动判断提前寄存（文件头“时序”第 2 条）：r_opcode / r_in_len 只在主机写寄存器时变，
  // start 是之后的另一笔主机写（engine_lanes 两笔访问之间至少隔 4 拍），晚一拍的值在 start 时早已稳定。
  logic        k_len_bad;      // r_in_len 超过缓冲
  logic        k_loop, k_loop_ok, k_sm4, k_sm3, k_dec, k_mlk;
  logic  [1:0] k_mode;
  logic  [1:0] k_mlk_alg;
  logic  [7:0] k_mlk_op;
  logic [IDX_W:0] k_words;     // 回环：输入字数（WADDR_W 位）

  // ---------------------------------------------------------------- 两块缓冲（每块一个 BRAM 模块实例）
  logic [IDX_W-1:0] in_raddr, out_raddr;
  logic [31:0]      in_mem_rdata, out_mem_rdata;

  logic             in_we, out_we;
  logic [IDX_W-1:0] in_waddr, out_waddr;
  logic [31:0]      in_wdata, out_wdata;
  logic      [3:0]  in_wstrb, out_wstrb;

  engine_lane_ram #(.WORDS(BUF_WORDS), .IDX_W(IDX_W)) in_ram (
    .clk(clk), .we(in_we), .wstrb(in_wstrb),
    .waddr(in_waddr), .wdata(in_wdata), .raddr(in_raddr), .rdata(in_mem_rdata));

  engine_lane_ram #(.WORDS(BUF_WORDS), .IDX_W(IDX_W)) out_ram (
    .clk(clk), .we(out_we), .wstrb(out_wstrb),
    .waddr(out_waddr), .wdata(out_wdata), .raddr(out_raddr), .rdata(out_mem_rdata));

  // IN_BUF 读数据给 FSM 之前先寄存一拍（见文件头“时序”第 3 条）。主机读口仍直接用 in_mem_rdata。
  logic [31:0] rd_q;
  always_ff @(posedge clk) rd_q <= in_mem_rdata;

  // ---------------------------------------------------------------- 状态机
  // 21 个状态，5 位（SM4 接入时从 8 个涨上来，SM3 到 14 个，ML-KEM 再加 7 个）
  typedef enum logic [4:0] {
    L_IDLE, L_RUN, L_TAIL, L_WIPE, L_HDR, L_CHK, L_CFG, L_BLK, L_AAD, L_TAG,
    L_SM3_HDR, L_SM3_CFG, L_SM3_BLK, L_SM3_OUT,
    L_MLK_HDR, L_MLK_GNT, L_MLK_IN, L_MLK_START, L_MLK_WAIT, L_MLK_OUT, L_MLK_CLR
  } lstate_t;

  lstate_t        lstate;
  logic           l_busy;
  logic [WADDR_W-1:0] ptr;
  logic [WADDR_W-1:0] n_words;
  logic [WADDR_W-1:0] out_hwm;
  logic  [1:0]     tail_bytes;   // 最后一个字的有效字节数（0=整字）
  logic            wipe_err;     // L_WIPE 结束时要不要报错
  logic            fetch_v;      // 上一拍发出了 IN_BUF 读
  logic [IDX_W-1:0] fetch_idx;
  logic            fetch2_v;     // 再上一拍发出的读：数据这一拍在 rd_q 里（回环写 OUT 用这一级）
  logic [IDX_W-1:0] fetch2_idx;
  logic            fetch2_last;  // fetch2 这一字是最后一个字
  logic [15:0]     res_olen;     // 本次请求的输出字节数（L_TAIL 写进 OUT_LEN）
  logic [WADDR_W-1:0] res_owords;  // 本次请求的输出字数（L_TAIL 置 out_hwm）

  assign busy = l_busy;
  assign done = r_done;

  // 写 / start / 软复位（上层已按 lane 门控）。
  // 2026-12-12（B0027 时序）：这三样和下面的缓冲写口原来从 engine_axil_bridge 一路组合进来，
  // 128 位缓冲的 CE 因此反溯到 xpm_cdc_handshake 的 dest_out 寄存器（一级失败路径：
  // bridge_inst/req_cdc_inst/dest_hsdata_ff_reg[45] → sm3_buf_reg[35]/CE，9 级逻辑、布线 3.46 ns）。
  // 在 lane 口上打一拍就把这条跨模块长路截成两段。start / 软复位也一起延后一拍，
  // 所以“缓冲写”和“启动”的先后关系不变（不会出现写被 busy 吃掉）。
  // 桥是 xpm_cdc_handshake 握手往返，晚一拍对软件不可见。
  logic             wr_reg_q, host_wr_q;
  logic      [3:0]  wr_sel_q, host_wstrb_q;
  logic     [31:0]  wr_data_q, host_wdata_q;
  logic [IDX_W-1:0] host_waddr_q;

  always_ff @(posedge clk) begin
    wr_reg_q     <= wr_reg;
    wr_sel_q     <= wr_sel;
    wr_data_q    <= wr_data;
    host_wr_q    <= host_wr;
    host_waddr_q <= host_waddr;
    host_wdata_q <= host_wdata;
    host_wstrb_q <= host_wstrb;
  end

  // start / 软复位在本 lane 的 wr_reg 上先译码再寄存（2026-12-13）：wr_sel_q / wr_data_q 的 D 端
  // 16 个 lane 都一样，综合会把它们并成一份；原来软复位用它们译码后门控整个状态机，
  // 结果是一个 lane 的 wr_sel_q 去做所有 lane 宽寄存器的 CE（B0028 约 210 条跨 lane 失败路径）。
  // start_q / softrst_q 的 D 端含本 lane 的 wr_reg，不会被合并。时序和原来的 wr_reg_q 完全相同。
  logic start_q, softrst_q;

  always_ff @(posedge clk) begin
    start_q   <= !rst && wr_reg && (wr_sel == 4'h4) && wr_data[0];
    softrst_q <= !rst && wr_reg && (wr_sel == 4'h4) && wr_data[1];
  end

  wire wr_start   = start_q && !l_busy;
  wire wr_softrst = softrst_q;

  always_ff @(posedge clk) begin
    k_len_bad <= (32'(r_in_len) > 32'(BUF_BYTES));
    k_loop    <= (r_opcode[15:8] == ALG_LOOPBACK);
    k_loop_ok <= (r_opcode[7:0]  == OP_LOOPBACK);
    k_sm4     <= (r_opcode[15:8] == ALG_SM4_ECB) || (r_opcode[15:8] == ALG_SM4_CBC) ||
                 (r_opcode[15:8] == ALG_SM4_CTR) || (r_opcode[15:8] == ALG_SM4_GCM);
    k_sm3     <= (r_opcode[15:8] == ALG_SM3);
    k_mode    <= 2'(r_opcode[15:8] - ALG_SM4_ECB);
    k_dec     <= (r_opcode[7:0] == OP_DECRYPT);
    k_words   <= (IDX_W+1)'(r_in_len >> 2) + ((r_in_len[1:0] != 2'b00) ? (IDX_W+1)'(1) : (IDX_W+1)'(0));
    k_mlk     <= (r_opcode[15:8] == ALG_MLKEM_512) || (r_opcode[15:8] == ALG_MLKEM_768) ||
                 (r_opcode[15:8] == ALG_MLKEM_1024);
    k_mlk_alg <= (r_opcode[15:8] == ALG_MLKEM_512) ? 2'd1 :
                 (r_opcode[15:8] == ALG_MLKEM_768) ? 2'd2 : 2'd3;
    k_mlk_op  <= r_opcode[7:0];
  end

  // ---------------------------------------------------------------- ML-KEM 请求状态（S2-P3）
  // 共享的一份 mlkem_controller 在 engine_lanes 里，lane 负责：
  //   L_MLK_HDR   校验操作 / 参数集 / 精确长度（和控制器 len_ok 一致），算输出长度；
  //   L_MLK_GNT   请求控制器所有权，等 mlk_gnt（同一时刻只有一个 lane 在用控制器）；
  //   L_MLK_IN    逐字读 IN_BUF（读哪字清哪字），每拍把 32 位字流给 engine_lanes，
  //               那边拼成 64 位字写控制器 in_mem（64 位字 = 两个 32 位字，低字在前）；
  //   L_MLK_START 等两拍流水的尾字写进 in_mem 后给控制器一拍 start；
  //   L_MLK_WAIT  等 mlk_done_v；err!=0 也先清 in_mem 再进 L_WIPE；
  //   L_MLK_OUT   读控制器 out_mem（64 位字），拆成两个 32 位字写 OUT_BUF；
  //   L_MLK_CLR   让 engine_lanes 把控制器 in_mem 整块写零（私钥不留卡），然后释放所有权。
  // 所有 ML-KEM 参数集的输入 / 输出长度都是 8 的倍数：64/832/1216/1600/2400/3488/4736，
  // 输出 2432/3584/4736/800/1120/1600/32，所以不用处理半个 64 位字。
  logic  [1:0]        mlk_alg_q;
  logic  [3:0]        mlk_op_q;
  logic  [15:0]       mlk_in_bytes_q;
  logic               mlk_req_q, mlk_rel_q;
  logic [WADDR_W-1:0] mlk_c;          // 输入 / 输出搬运阶段的节拍计数
  logic  [1:0]        mlk_st_cnt;     // L_MLK_START 等待拍数
  logic  [31:0]       mlk_hi_q;       // 输出 64 位字的高 32 位
  logic  [7:0]        mlk_err_code;
  logic               mlk_clr_is_err;

  // 操作 / 长度检查（按参数集和操作给出精确期望，和 mlkem_controller 的 len_ok 表一致）
  logic        mlk_op_ok;
  logic [15:0] mlk_exp_in, mlk_exp_out;
  always_comb begin
    mlk_op_ok  = (k_mlk_op == OP_KEYGEN) || (k_mlk_op == OP_ENCAPS) || (k_mlk_op == OP_DECAPS);
    mlk_exp_in = 16'd0;
    mlk_exp_out = 16'd0;
    if (k_mlk_op == OP_KEYGEN) begin
      mlk_exp_in = 16'd64;
      case (k_mlk_alg)
        2'd1:    mlk_exp_out = 16'd2432;
        2'd2:    mlk_exp_out = 16'd3584;
        default: mlk_exp_out = 16'd4736;
      endcase
    end
    else if (k_mlk_op == OP_ENCAPS) begin
      case (k_mlk_alg)
        2'd1:    begin mlk_exp_in = 16'd832;  mlk_exp_out = 16'd800;  end
        2'd2:    begin mlk_exp_in = 16'd1216; mlk_exp_out = 16'd1120; end
        default: begin mlk_exp_in = 16'd1600; mlk_exp_out = 16'd1600; end
      endcase
    end
    else begin
      case (k_mlk_alg)
        2'd1:    mlk_exp_in = 16'd2400;
        2'd2:    mlk_exp_in = 16'd3488;
        default: mlk_exp_in = 16'd4736;
      endcase
      mlk_exp_out = 16'd32;
    end
  end

  assign mlk_req      = mlk_req_q;
  assign mlk_alg      = mlk_alg_q;
  assign mlk_opcode   = mlk_op_q;
  assign mlk_in_bytes = mlk_in_bytes_q;
  assign mlk_start    = (lstate == L_MLK_START) && (mlk_st_cnt == 2'd2);
  assign mlk_in_v     = (lstate == L_MLK_IN) && (mlk_c >= WADDR_W'(2)) &&
                        ((mlk_c - WADDR_W'(2)) < n_words);
  assign mlk_in_idx   = IDX_W'(mlk_c - WADDR_W'(2));
  assign mlk_in_data  = rd_q;
  assign mlk_out_raddr = ((lstate == L_MLK_OUT) && !mlk_c[0] && (mlk_c < res_owords))
                         ? 10'(mlk_c >> 1) : 10'd0;
  assign mlk_clr_req  = (lstate == L_MLK_CLR);
  assign mlk_rel      = mlk_rel_q;

  // ---------------------------------------------------------------- SM4 请求状态
  logic [1:0]   sm4_mode;
  logic         sm4_dec;
  logic [127:0] sm4_key;
  logic [127:0] sm4_iv;
  logic [31:0]  sm4_aad;
  logic [127:0] sm4_mask;       // 最后一个分组的有效字节掩码（大端，高字节在前）
  logic [DLEN_W-1:0] sm4_dlen;  // 数据字节数（不含头 / AAD）
  logic [BLK_W-1:0]  sm4_nblk;  // 数据分组数 0..BUF_BYTES/16
  logic [BLK_W-1:0]  sm4_blidx; // 当前分组号
  logic [1:0]   sm4_ph;         // 分组内阶段：F 取数 / P 进模式控制器 / W 等结果 / S 写回
  logic [2:0]   sm4_w;          // 取数阶段已发出的读字数 0..5
  // 组装中的输入分组（大端）：4 个 32 位字，不再写成 128 位桶形移位。
  // 原来的写法 {sm4_buf[95:0], swap_bytes(rdata)} 每个字都要吃整条检查链做使能
  // （lstate/PH_F → chk_aad → res_owords → sm4_nblk），B0027 的 2000 条最差路径里
  // 559 条是 sm4_buf 的 CE；改成 4 个独立字后每个字的使能只依赖本地的 sm4_w 比较。
  logic [31:0]  sm4_b0, sm4_b1, sm4_b2, sm4_b3;
  wire  [127:0] sm4_buf = {sm4_b0, sm4_b1, sm4_b2, sm4_b3};
  logic [127:0] sm4_word;       // 写回中的输出分组（已按掩码清掉无效字节）
  logic [1:0]   sm4_j;          // 写回字号
  logic [4:0]   hdr_i;          // 头：已发出的读字号 0..16
  logic [4:0]   hdr_id;
  // 给模式控制器的分组 valid：专用触发器（文件头“时序”第 5 条），和原来的组合译码逐拍相等：
  //   v_blk_q == (lstate == L_BLK && sm4_ph == PH_P)，v_aad_q == (L_AAD && PH_P)，v_msg_q == (L_SM3_BLK && PH_P)。
  //   进 PH_P 只有一条路（取数 w=5），出 PH_P 只有握手和软复位，三处都同时改这几个位。
  logic         v_blk_q, v_aad_q, v_msg_q;         // hdr_i 晚一拍：hdr_a != hdr_id 表示 rd_q 里有一个头字到了
  logic [4:0]   hdr_a;          // 头：已回来的字数

  // GCM（S2-G2）
  logic [BLK_W-1:0] sm4_aadnblk; // AAD 分组数（补零后，aadpad/16）
  logic [BLK_W-1:0] sm4_abidx;   // 当前 AAD 分组号
  logic [127:0] sm4_aadmask;    // 最后一个 AAD 分组的有效字节掩码
  logic [31:0]  sm4_ab0, sm4_ab1, sm4_ab2, sm4_ab3;
  wire  [127:0] sm4_aadbuf = {sm4_ab0, sm4_ab1, sm4_ab2, sm4_ab3};  // AAD 分组（大端），同 sm4_buf
  logic [WADDR_W-1:0] sm4_dbase; // 数据起始字地址（16 + aadpad/4）
  logic [2:0]   tag_cnt;        // 0=等 tag，1..5=写 5 个字（tag 可能跨 5 个字），6=收尾
  // tag 写回映像：tag 按数据长度的字内偏移（sm4_dlen[1:0]）排好的 5 个输出字和字节写使能，
  // L_TAG 等 tag 那几拍每拍装（mode_ctl 的 tag 在下一请求前一直有效），写回时只做 5 选 1
  logic [31:0]  tag_w [0:4];
  logic  [3:0]  tag_s [0:4];

  // SM3（S2-G3）
  logic [WADDR_W-1:0] sm3_woff;  // 当前 16 字节块在 IN_BUF 里的起始字号
  logic [15:0]  sm3_off;        // 已送进 sm3_mode_ctl 的消息字节数
  logic [2:0]   sm3_w;          // 取数阶段已发出的读字数 0..4
  logic [1:0]   sm3_ph;         // 块内阶段：F 取数 / P 握手 / W 等摘要
  logic [31:0]  sm3_b0, sm3_b1, sm3_b2, sm3_b3;
  wire  [127:0] sm3_buf = {sm3_b0, sm3_b1, sm3_b2, sm3_b3};  // 128 位消息块（大端），同 sm4_buf
  logic [255:0] dgst_q;         // 捕获的摘要（大端，[255:248] 是第 0 字节）
  logic [2:0]   sm3_j;          // 摘要写回字号 0..7

  wire [15:0]   sm3_rem  = r_in_len - sm3_off;          // 还没送的消息字节数
  wire [WADDR_W-1:0] sm3_iaddr = sm3_woff + WADDR_W'(sm3_w); // 取数字地址（越界的不读不写）
  wire [WADDR_W-1:0] sm3_daddr = WADDR_W'(sm3_j);            // 摘要写回字地址（0..7）

  localparam logic [1:0] PH_F = 2'd0, PH_P = 2'd1, PH_W = 2'd2, PH_S = 2'd3;

  // 缓冲字 ↔ SM4 大端分组：把一个 32 位字里的 4 个字节倒过来
  function automatic logic [31:0] swap_bytes(input logic [31:0] w);
    return {w[7:0], w[15:8], w[23:16], w[31:24]};
  endfunction

  // 最后一个分组里前 nbytes 个字节有效（1..16），其余字节清零
  function automatic logic [127:0] head_mask(input int nbytes);
    logic [127:0] m;
    m = '1;
    for (int i = 0; i < 16; i++)
      if (i >= nbytes) m[127 - 8 * i -: 8] = 8'h00;
    return m;
  endfunction

  // L_CHK 的检查分两级寄存（文件头“时序”第 4 条）。输入 r_in_len / sm4_mode 在整个请求里不变，
  // sm4_aad 在 L_HDR 第 8 个字就装好了，离 L_CHK（第 16 个字之后）至少 8 拍，
  // 所以 L_CHK 那一拍看到的寄存值一定是本请求的。原来这些在 L_CHK 一拍内现算，
  // sm4_aad → 加法 → 比较 → 选错误分支 → res_olen / res_owords 的 CE，B0028 失败 41 条。
  wire [31:0]  sm4_in32   = {16'h0, r_in_len};
  logic [31:0] ca_avail, ca_aadpad;          // 第一级
  logic        ca_aad_nz;

  always_ff @(posedge clk) begin
    ca_avail  <= (sm4_in32 >= 32'(HDR_WORDS * 4)) ? (sm4_in32 - 32'(HDR_WORDS * 4)) : 32'd0;
    ca_aadpad <= (sm4_aad + 32'd15) & 32'hFFFF_FFF0;
    ca_aad_nz <= (sm4_aad != 32'd0);
  end

  wire [31:0]  sm4_dlen32 = (ca_aadpad <= ca_avail) ? (ca_avail - ca_aadpad) : 32'd0;
  wire [31:0]  sm4_need   = sm4_dlen32 + ((sm4_mode == MODE_GCM) ? 32'd16 : 32'd0);

  wire chk_op    = (r_opcode[7:0] != OP_ENCRYPT) && (r_opcode[7:0] != OP_DECRYPT);
  wire chk_len   = (sm4_in32 < 32'(HDR_WORDS * 4));
  wire chk_aad   = ((sm4_mode != MODE_GCM) && ca_aad_nz) || (ca_aadpad > ca_avail);
  wire chk_align = ((sm4_mode == MODE_ECB) || (sm4_mode == MODE_CBC)) && (sm4_dlen32[3:0] != 4'd0);
  wire chk_out   = (sm4_need > 32'(BUF_BYTES));

  // 第二级：检查结果 + L_CHK 要装的派生值
  logic              chk_op_q, chk_len_q, chk_aad_q, chk_align_q, chk_out_q;
  logic [DLEN_W-1:0] c_dlen;
  logic [BLK_W-1:0]  c_nblk, c_aadnblk;
  logic [IDX_W:0]    c_nwords, c_dbase, c_owords;    // WADDR_W 位
  logic [15:0]       c_olen;

  always_ff @(posedge clk) begin
    chk_op_q    <= chk_op;
    chk_len_q   <= chk_len;
    chk_aad_q   <= chk_aad;
    chk_align_q <= chk_align;
    chk_out_q   <= chk_out;
    c_dlen      <= sm4_dlen32[DLEN_W-1:0];
    c_nblk      <= BLK_W'(sm4_dlen32 >> 4) + ((sm4_dlen32[3:0] != 4'd0) ? BLK_W'(1) : BLK_W'(0));
    c_nwords    <= (IDX_W+1)'((sm4_in32 + 32'd3) >> 2);     // 输入总字数（含头 / AAD / 数据）
    c_dbase     <= (IDX_W+1)'(HDR_WORDS) + (IDX_W+1)'(ca_aadpad >> 2);
    c_aadnblk   <= BLK_W'(ca_aadpad >> 4);
    // GCM 的输出是数据 + 16 字节 tag（参考模型的 need = data_len + TAG_BYTES）
    c_olen      <= (sm4_mode == MODE_GCM) ? (sm4_dlen32[15:0] + 16'd16) : sm4_dlen32[15:0];
    c_owords    <= (IDX_W+1)'((sm4_need + 32'd3) >> 2);
  end

  // ---------------------------------------------------------------- FSM 的缓冲端口（组合）
  logic             f_in_we,  f_out_we;
  logic [IDX_W-1:0] f_in_addr, f_in_raddr, f_out_addr;
  logic [31:0]      f_out_wdata;
  logic [3:0]       f_out_wstrb;

  // SM4 取数 / 写回的目标字地址（WADDR_W 位，可能越过 n_words，越界的不读不写）
  wire [WADDR_W-1:0] blk_in_addr  = sm4_dbase + WADDR_W'(sm4_blidx) * WADDR_W'(4) + WADDR_W'(sm4_w);
  wire [WADDR_W-1:0] blk_out_addr = WADDR_W'(sm4_blidx) * WADDR_W'(4) + WADDR_W'(sm4_j);
  // AAD 从头的下一个字开始（AAD 在缓冲里已由主机补零到 16 字节整数倍）
  wire [WADDR_W-1:0] aad_in_addr  = WADDR_W'(HDR_WORDS) + WADDR_W'(sm4_abidx) * WADDR_W'(4) + WADDR_W'(sm4_w);
  // GCM tag 紧跟在数据后面：数据长度不必是 16 的倍数，tag 可能从字中间开始，
  // 所以要按字节写（wstrb），最多跨 5 个字

  wire last_word = (fetch_idx == IDX_W'(n_words - 1'b1));      // 寄存到 fetch2_last 再用
  wire [31:0] copy_mask = (!fetch2_last || tail_bytes == 2'b00) ? 32'hFFFF_FFFF :
                          (tail_bytes == 2'b01) ? 32'h0000_00FF :
                          (tail_bytes == 2'b10) ? 32'h0000_FFFF : 32'h00FF_FFFF;

  // 最后一个分组：输入要按有效字节清零（CTR 的不足 16 字节尾块），输出同理
  // 末分组判断提前寄存一拍（文件头“时序”第 4 条）：sm4_blidx 在 PH_S 末尾 / L_CHK 变，sm4_nblk 在 L_CHK 变，
  // 用到它的 PH_P / PH_W / PH_S 都在取数阶段（6 拍）之后；AAD 同理（abidx 在 PH_P 变，下一次用在 6 拍后）。
  logic sm4_last_q, aad_last_q;
  always_ff @(posedge clk) begin
    sm4_last_q <= (sm4_blidx == (sm4_nblk - BLK_W'(1)));
    aad_last_q <= (sm4_abidx == (sm4_aadnblk - BLK_W'(1)));
  end
  wire sm4_last_blk = sm4_last_q;

  always_comb begin
    f_in_we     = 1'b0;
    f_in_addr   = ptr[IDX_W-1:0];
    f_in_raddr  = ptr[IDX_W-1:0];
    f_out_we    = 1'b0;
    f_out_addr  = ptr[IDX_W-1:0];
    f_out_wdata = 32'h0;
    f_out_wstrb = 4'hF;
    case (lstate)
      L_RUN: begin
        // 读地址是当拍的 ptr（ptr 的递增在下一拍生效）；fetch_v / fetch_idx 记录的是
        // 上一拍发出的那笔读（BRAM 已读出，这一拍清 IN），fetch2_* 是再上一拍的（数据在 rd_q，写 OUT）。
        f_in_we    = fetch_v;
        f_in_addr  = fetch_idx;
        f_in_raddr = ptr[IDX_W-1:0];
        f_out_we   = fetch2_v;
        f_out_addr = fetch2_idx;
        f_out_wdata= rd_q & copy_mask;
      end
      L_TAIL: begin
        f_out_we   = (ptr < out_hwm);       // 清上次更长的输出残留
        f_out_addr = ptr[IDX_W-1:0];
      end
      L_WIPE: begin
        f_in_we    = (ptr < WADDR_W'(BUF_WORDS));
        f_in_addr  = ptr[IDX_W-1:0];
        f_in_raddr = ptr[IDX_W-1:0];
        f_out_we   = f_in_we;
        f_out_addr = ptr[IDX_W-1:0];
      end
      L_HDR: begin
        // 逐字读参数头，读哪字清哪字（密钥不留在缓冲里）
        f_in_we    = (hdr_i < HDR_WORDS[4:0]);
        f_in_addr  = IDX_W'(hdr_i);
        f_in_raddr = IDX_W'(hdr_i);
      end
      L_AAD: begin
        if (sm4_ph == PH_F) begin
          // 和 L_BLK 一样：4 拍发出 4 个读，读的同时清零
          if (sm4_w <= 3) begin
            f_in_we    = (aad_in_addr < n_words);
            f_in_addr  = aad_in_addr[IDX_W-1:0];
            f_in_raddr = aad_in_addr[IDX_W-1:0];
          end
        end
      end
      L_TAG: begin
        // tag 紧跟数据，按大端分组、逐字节对齐写回；tag_cnt = 0 那一拍还在等 tag。
        // 第 i 个输出字的第 j 个字节 = tag 的第 (4i + j − 起始偏移) 个字节，越界的字节不写。
        // 数据长度是 4 的倍数时 tag 只占 4 个字，tag_cnt=5 那一拍 |ws 为 0（地址越界但写使能关着），
        // 所以下面的截断不会写坏缓冲。
        // 字节对齐在等 tag 时已经排进 tag_w / tag_s（见 FSM 的 L_TAG），这里只按 tag_cnt 选一个字。
        if (tag_cnt != 3'd0 && tag_cnt != 3'd6) begin
          f_out_we    = |tag_s[tag_cnt - 3'd1];
          f_out_wstrb = tag_s[tag_cnt - 3'd1];
          f_out_addr  = IDX_W'(WADDR_W'(sm4_dlen >> 2) + WADDR_W'(tag_cnt) - WADDR_W'(1));
          f_out_wdata = tag_w[tag_cnt - 3'd1];
        end
      end
      L_BLK: begin
        if (sm4_ph == PH_F) begin
          // 4 拍发出 4 个读；读的同时清零
          if (sm4_w <= 3) begin
            f_in_we    = (blk_in_addr < n_words);
            f_in_addr  = blk_in_addr[IDX_W-1:0];
            f_in_raddr = blk_in_addr[IDX_W-1:0];
          end
        end
        else if (sm4_ph == PH_S) begin
          f_out_we    = (blk_out_addr < res_owords);
          f_out_addr  = blk_out_addr[IDX_W-1:0];
          f_out_wdata = swap_bytes(sm4_word[127 - 32*sm4_j -: 32]);
        end
      end
      L_SM3_BLK: begin
        if (sm3_ph == PH_F) begin
          // 和 L_BLK 一样：4 拍发出 4 个读，读的同时清零
          if (sm3_w <= 3'd3) begin
            f_in_we    = (sm3_iaddr < n_words);
            f_in_addr  = sm3_iaddr[IDX_W-1:0];
            f_in_raddr = sm3_iaddr[IDX_W-1:0];
          end
        end
      end
      L_SM3_OUT: begin
        // 摘要 32 字节按 4 字节一个字换回小端写 OUT_BUF
        f_out_we    = 1'b1;
        f_out_addr  = sm3_daddr[IDX_W-1:0];
        f_out_wdata = swap_bytes(dgst_q[255 - 32*sm3_j -: 32]);
      end
      L_MLK_IN: begin
        // 逐字读 IN_BUF（读哪字清哪字），数据晚两拍后在 rd_q 里由 mlk_in_data 送给 engine_lanes
        if (mlk_c < n_words) begin
          f_in_we    = 1'b1;
          f_in_addr  = mlk_c[IDX_W-1:0];
          f_in_raddr = mlk_c[IDX_W-1:0];
        end
      end
      L_MLK_OUT: begin
        // mlk_out_raddr 在第 c 拍发出（偶数拍）；数据晚 4 拍回到 mlk_rsp_data。
        // 低 32 位在 c 为偶数且 >=4 时写，同时存高 32 位；高 32 位在下一拍（奇数）写。
        // 两个 32 位字写到 OUT_BUF 的 c-4、c-4 处（低字地址 2k = c-4，高字地址 2k+1 = c-4）。
        if (!mlk_c[0] && (mlk_c >= WADDR_W'(4))) begin
          f_out_we    = 1'b1;
          f_out_addr  = IDX_W'(mlk_c - WADDR_W'(4));
          f_out_wdata = mlk_rsp_data[31:0];
        end
        else if (mlk_c[0] && (mlk_c >= WADDR_W'(5))) begin
          f_out_we    = 1'b1;
          f_out_addr  = IDX_W'(mlk_c - WADDR_W'(4));
          f_out_wdata = mlk_hi_q;
        end
      end
      default: ;
    endcase
  end

  // ---------------------------------------------------------------- 端口复用：busy 归 FSM，空闲归主机
  always_comb begin
    in_we    = 1'b0;
    in_wstrb = 4'hF;
    in_waddr = host_waddr_q;
    in_wdata = 32'h0;
    in_raddr = host_raddr;
    out_we   = 1'b0;
    out_wstrb= 4'hF;
    out_waddr= f_out_addr;
    out_wdata= f_out_wdata;
    out_raddr= host_raddr;

    if (l_busy) begin
      in_we    = f_in_we;
      in_wstrb = 4'hF;
      in_waddr = f_in_addr;
      in_wdata = 32'h0;
      in_raddr = f_in_raddr;
      out_we   = f_out_we;
      out_wstrb= f_out_wstrb;
    end
    else begin
      in_we    = host_wr_q;               // busy 时主机写被丢弃
      in_wstrb = host_wstrb_q;
      in_wdata = host_wdata_q;
    end
  end

  // 主机读：两块缓冲的读口各自常开（上层选 lane 后按 IN / OUT 取用），比 host_raddr 晚一拍。
  assign in_rdata  = in_mem_rdata;
  assign out_rdata = out_mem_rdata;

  // ---------------------------------------------------------------- SM4 模式控制器（每 lane 一份）
  logic        ctl_cfg_valid;
  logic        ctl_flush;
  logic        ctl_blk_in_valid, ctl_blk_in_ready;
  logic        ctl_blk_out_valid, ctl_blk_out_ready;
  logic [127:0] ctl_blk_in_data, ctl_blk_out_data;
  logic        ctl_aad_valid, ctl_aad_ready;
  logic [127:0] ctl_aad_data;
  logic        ctl_tag_valid;
  logic [127:0] ctl_tag;

  sm4_mode_ctl #(
    .BLK_W          (BLK_W)
  ) ctl_inst (
    .clk            (clk),
    .rst            (rst),
    .cfg_valid      (ctl_cfg_valid),
    .cfg_mode       (sm4_mode),
    .cfg_decrypt    (sm4_dec),
    .cfg_key        (sm4_key),
    .cfg_iv         (sm4_iv),
    .cfg_blocks     (sm4_nblk),
    .cfg_bytes      (16'(sm4_dlen)),
    .cfg_aad_len    (sm4_aad[15:0]),
    .cfg_aad_blocks (sm4_aadnblk),
    .cfg_busy       (),
    .flush          (ctl_flush),
    .blk_in_valid   (ctl_blk_in_valid),
    .blk_in_data    (ctl_blk_in_data),
    .blk_in_ready   (ctl_blk_in_ready),
    .blk_out_valid  (ctl_blk_out_valid),
    .blk_out_data   (ctl_blk_out_data),
    .blk_out_ready  (ctl_blk_out_ready),
    .aad_in_valid   (ctl_aad_valid),
    .aad_in_data    (ctl_aad_data),
    .aad_in_ready   (ctl_aad_ready),
    .g_req_valid    (g_req),
    .g_req_init     (g_init),
    .g_req_data     (g_data),
    .g_req_grant    (g_grant),
    .g_rsp_valid    (g_rsp_valid),
    .g_rsp_data     (g_rsp_data),
    .g_h_we         (g_h_we),
    .g_h_data       (g_h_data),
    .g_h_grant      (g_h_grant),
    .gcm_tag_valid  (ctl_tag_valid),
    .gcm_tag        (ctl_tag),
    .pipe_req_valid (pipe_req),
    .pipe_req_key   (pipe_key),
    .pipe_req_block (pipe_block),
    .pipe_req_decrypt(pipe_decrypt),
    .pipe_req_grant (pipe_gnt),
    .pipe_rsp_valid (pipe_rsp_valid),
    .pipe_rsp_block (pipe_rsp_block),
    .pipe_rsp_key   (pipe_rsp_key)
  );

  // 进 L_BLK 之前先 flush 一拍（L_CHK），L_CFG 那一拍给配置
  assign ctl_flush         = (lstate == L_WIPE) || (lstate == L_CHK);
  assign ctl_cfg_valid     = (lstate == L_CFG);
  assign ctl_blk_in_valid  = v_blk_q;           // == (lstate == L_BLK) && (sm4_ph == PH_P)
  assign ctl_blk_in_data   = sm4_last_blk ? (sm4_buf & sm4_mask) : sm4_buf;
  assign ctl_blk_out_ready = (lstate == L_BLK) && (sm4_ph == PH_W);
  // AAD 分组：最后一个按 aad_len 屏蔽补零字节（参考模型只吸收 aad_len 个字节）
  assign ctl_aad_valid     = v_aad_q;           // == (lstate == L_AAD) && (sm4_ph == PH_P)
  assign ctl_aad_data      = aad_last_q ? (sm4_aadbuf & sm4_aadmask) : sm4_aadbuf;

  // ---------------------------------------------------------------- SM3 模式控制器（每 lane 一份）
  logic         ctl3_flush;
  logic         ctl3_cfg_valid;
  logic         ctl3_msg_valid, ctl3_msg_ready;
  logic [127:0] ctl3_msg_data;
  logic         ctl3_dgst_valid;
  logic [255:0] ctl3_dgst;
  logic  [7:0]  ctl3_blk_count;

  sm3_mode_ctl ctl3_inst (
    .clk            (clk),
    .rst            (rst),
    .cfg_valid      (ctl3_cfg_valid),
    .cfg_bytes      (r_in_len),
    .cfg_busy       (),
    .flush          (ctl3_flush),
    .msg_in_valid   (ctl3_msg_valid),
    .msg_in_data    (ctl3_msg_data),
    .msg_in_ready   (ctl3_msg_ready),
    .dgst_out_valid (ctl3_dgst_valid),
    .dgst_out_data  (ctl3_dgst),
    .blk_count      (ctl3_blk_count),
    .pipe_req_valid (p3_req),
    .pipe_req_block (p3_block),
    .pipe_req_state (p3_state),
    .pipe_req_grant (p3_gnt),
    .pipe_rsp_valid (p3_rsp_valid),
    .pipe_rsp_state (p3_rsp_state)
  );

  // 新请求配置前一拍 flush（清链值 / 块缓存 / 摘要，并把在途分组记进 drop_q）；
  // 出错 / 软复位的 L_WIPE 也 flush。SM4 路径不动它。
  assign ctl3_flush     = (lstate == L_WIPE) || (lstate == L_SM3_HDR);
  assign ctl3_cfg_valid = (lstate == L_SM3_CFG);
  assign ctl3_msg_valid = v_msg_q;              // == (lstate == L_SM3_BLK) && (sm3_ph == PH_P)
  assign ctl3_msg_data  = sm3_buf;

  // ---------------------------------------------------------------- 寄存器读（组合）
  always_comb begin
    unique case (rd_sel)
      4'h0: reg_rdata = {16'h0, r_opcode};
      4'h1: reg_rdata = {16'h0, r_in_len};
      4'h2: reg_rdata = {16'h0, r_out_len};
      4'h3: reg_rdata = {16'h0, r_code, 5'h0, r_err, r_done, l_busy};
      4'h4: reg_rdata = 32'h0;                          // CONTROL 只写
      4'h5: reg_rdata = r_cycles;
      4'h6: reg_rdata = r_tag;
      4'h7: reg_rdata = r_op_cnt;
      4'h8: reg_rdata = r_err_cnt;
      4'h9: reg_rdata = 32'(BUF_BYTES);
      4'hA: reg_rdata = 32'(BUF_BYTES);
      default: reg_rdata = 32'h0;
    endcase
  end

  // 出错：进 L_WIPE，整块清零后置 done + error + 错误码
  task automatic start_error(input logic [7:0] code);
    lstate    <= L_WIPE;
    ptr       <= '0;
    wipe_err  <= 1'b1;
    r_code    <= code;
    l_busy    <= 1'b1;
    fetch_v   <= 1'b0;
  endtask

  // ---------------------------------------------------------------- 主状态机
  always_ff @(posedge clk) begin
    if (rst) begin
      lstate     <= L_IDLE;
      l_busy     <= 1'b0;
      r_opcode   <= '0;
      r_in_len   <= '0;
      r_out_len  <= '0;
      r_tag      <= '0;
      r_cycles   <= '0;
      r_op_cnt   <= '0;
      r_err_cnt  <= '0;
      r_done     <= 1'b0;
      r_err      <= 1'b0;
      r_code     <= '0;
      ptr        <= '0;
      n_words    <= '0;
      out_hwm    <= '0;
      tail_bytes <= 2'b00;
      wipe_err   <= 1'b0;
      fetch_v    <= 1'b0;
      fetch_idx  <= '0;
      fetch2_v   <= 1'b0;
      fetch2_idx <= '0;
      fetch2_last<= 1'b0;
      v_blk_q    <= 1'b0;
      v_aad_q    <= 1'b0;
      v_msg_q    <= 1'b0;
      hdr_id     <= '0;
      res_olen   <= '0;
      res_owords <= '0;
      sm4_mode   <= MODE_ECB;
      sm4_dec    <= 1'b0;
      sm4_key    <= '0;
      sm4_iv     <= '0;
      sm4_aad    <= '0;
      sm4_mask   <= '1;
      sm4_dlen   <= '0;
      sm4_nblk   <= '0;
      sm4_blidx  <= '0;
      sm4_ph     <= PH_F;
      sm4_w      <= '0;
      sm4_b0     <= '0;
      sm4_b1     <= '0;
      sm4_b2     <= '0;
      sm4_b3     <= '0;
      sm4_word   <= '0;
      sm4_j      <= '0;
      hdr_i      <= '0;
      hdr_a      <= '0;
      sm4_dbase  <= '0;
      sm4_aadnblk<= '0;
      sm4_aadmask<= '1;
      sm4_ab0    <= '0;
      sm4_ab1    <= '0;
      sm4_ab2    <= '0;
      sm4_ab3    <= '0;
      sm4_abidx  <= '0;
      tag_cnt    <= '0;
      sm3_woff   <= '0;
      sm3_off    <= '0;
      sm3_w      <= '0;
      sm3_ph     <= PH_F;
      sm3_b0     <= '0;
      sm3_b1     <= '0;
      sm3_b2     <= '0;
      sm3_b3     <= '0;
      dgst_q     <= '0;
      sm3_j      <= '0;
      mlk_alg_q       <= '0;
      mlk_op_q        <= '0;
      mlk_in_bytes_q  <= '0;
      mlk_req_q       <= 1'b0;
      mlk_rel_q       <= 1'b0;
      mlk_c           <= '0;
      mlk_st_cnt      <= '0;
      mlk_hi_q        <= '0;
      mlk_err_code    <= '0;
      mlk_clr_is_err  <= 1'b0;
    end
    else begin
      // ---- 回环取数的第二级（无条件跟随第一级）：fetch_v 只在 L_RUN 里会是 1，L_RUN 只在
      //      fetch_v / fetch2_v 都为 0 时退出，软复位 / 出错都把 fetch_v 清 0，所以进 L_RUN 时两级都是 0
      fetch2_v    <= fetch_v;
      fetch2_idx  <= fetch_idx;
      fetch2_last <= last_word;
      // ML-KEM 释放脉冲默认一拍；授权脉冲落到非 L_MLK_GNT 状态（例如软复位那一拍）时也要立刻释放
      mlk_rel_q   <= 1'b0;
      if (mlk_gnt && (lstate != L_MLK_GNT)) mlk_rel_q <= 1'b1;

      // ---- 寄存器写（用打一拍后的副本，见上面 wr_reg_q）
      if (wr_reg_q) begin
        unique case (wr_sel_q)
          4'h0: r_opcode <= wr_data_q[15:0];
          4'h1: if (!l_busy) r_in_len <= wr_data_q[15:0];
          4'h6: r_tag    <= wr_data_q;
          4'h3: begin                       // STATUS W1C
            if (wr_data_q[1]) r_done <= 1'b0;
            if (wr_data_q[2]) begin
              r_err  <= 1'b0;
              r_code <= '0;
            end
          end
          default: ;
        endcase
      end

      // ---- 软复位（优先于状态机）
      if (wr_softrst) begin
        lstate      <= L_WIPE;
        ptr         <= '0;
        wipe_err    <= 1'b0;
        l_busy      <= 1'b1;               // 清缓冲期间保持 busy
        r_done      <= 1'b0;
        r_err       <= 1'b0;
        r_code      <= '0;
        r_out_len   <= '0;
        fetch_v     <= 1'b0;
        v_blk_q     <= 1'b0;
        v_aad_q     <= 1'b0;
        v_msg_q     <= 1'b0;
        // 正在用共享 ML-KEM 控制器（或刚拿到授权）时释放所有权；控制器自己在后台跑完
        mlk_req_q   <= 1'b0;
        mlk_st_cnt  <= '0;
        if ((lstate == L_MLK_IN) || (lstate == L_MLK_START) || (lstate == L_MLK_WAIT) ||
            (lstate == L_MLK_OUT) || (lstate == L_MLK_CLR) ||
            ((lstate == L_MLK_GNT) && mlk_gnt))
          mlk_rel_q <= 1'b1;
      end
      else begin
        if (lstate != L_IDLE) r_cycles <= r_cycles + 1'b1;
        unique case (lstate)
          L_IDLE: begin
            if (wr_start) begin
              if (k_len_bad) begin
                // 缓冲放不下：不管什么算法都按长度错处理（lane 的物理上限）
                start_error(ERR_LENGTH);
              end
              else if (k_loop) begin
                if (!k_loop_ok) begin
                  start_error(ERR_OPCODE);
                end
                else begin
                  lstate    <= L_RUN;
                  l_busy    <= 1'b1;
                  r_done    <= 1'b0;
                  r_err     <= 1'b0;
                  r_code    <= '0;
                  r_out_len <= '0;
                  r_cycles  <= '0;
                  ptr       <= '0;
                  fetch_v   <= 1'b0;
                  n_words   <= k_words;
                  tail_bytes<= r_in_len[1:0];
                  res_olen  <= r_in_len;
                  res_owords<= k_words;
                end
              end
              else if (k_sm4) begin
                // SM4：先清状态、读 64 字节参数头，检查在 L_CHK 做
                lstate    <= L_HDR;
                l_busy    <= 1'b1;
                r_done    <= 1'b0;
                r_err     <= 1'b0;
                r_code    <= '0;
                r_out_len <= '0;
                r_cycles  <= '0;
                ptr       <= '0;
                fetch_v   <= 1'b0;
                sm4_mode  <= k_mode;
                sm4_dec   <= k_dec;
                sm4_key   <= '0;
                sm4_iv    <= '0;
                sm4_aad   <= '0;
                sm4_j     <= '0;
                sm4_w     <= '0;
                sm4_blidx <= '0;
                hdr_i     <= '0;
                hdr_id    <= '0;
                hdr_a     <= '0;
                sm4_abidx <= '0;
                sm4_w     <= '0;
                sm4_ph    <= PH_F;
                tag_cnt   <= '0;
              end
              else if (k_sm3) begin
                // SM3：输入就是消息（没有参数头），操作 / 长度在 L_SM3_HDR 检查
                lstate    <= L_SM3_HDR;
                l_busy    <= 1'b1;
                r_done    <= 1'b0;
                r_err     <= 1'b0;
                r_code    <= '0;
                r_out_len <= '0;
                r_cycles  <= '0;
                ptr       <= '0;
                fetch_v   <= 1'b0;
                sm3_woff  <= '0;
                sm3_off   <= '0;
                sm3_w     <= '0;
                sm3_ph    <= PH_F;
                sm3_j     <= '0;
                n_words   <= '0;
              end
              else if (k_mlk) begin
                // ML-KEM：操作 / 参数集 / 精确长度在 L_MLK_HDR 检查
                lstate    <= L_MLK_HDR;
                l_busy    <= 1'b1;
                r_done    <= 1'b0;
                r_err     <= 1'b0;
                r_code    <= '0;
                r_out_len <= '0;
                r_cycles  <= '0;
                ptr       <= '0;
                fetch_v   <= 1'b0;
                mlk_req_q <= 1'b0;
                mlk_c     <= '0;
                mlk_st_cnt<= '0;
                mlk_clr_is_err <= 1'b0;
              end
              else begin
                start_error(ERR_ALGORITHM);
              end
            end
          end

          L_RUN: begin
            // 回环核：逐字 in→out，读过的 in 清零。
            // IN 读是同步读：这一拍发地址，下一拍数据到（fetch_v / fetch_idx 记录在途的一笔）。
            fetch_v   <= (ptr < n_words);
            fetch_idx <= ptr[IDX_W-1:0];
            if (ptr < n_words) ptr <= ptr + 1'b1;
            else if (!fetch_v && !fetch2_v) begin       // 最后一个字已在上一拍写进 OUT
              lstate <= L_TAIL;
              ptr    <= res_owords;             // 清残留从本次输出长度开始
            end
          end

          // -------------------------------------------------------- SM4：读参数头
          L_HDR: begin
            fetch_v <= 1'b0;
            if (hdr_i < HDR_WORDS[4:0]) hdr_i <= hdr_i + 1'b1;
            hdr_id <= hdr_i;
            if (hdr_a != hdr_id) begin
              // 两拍前发出的读，数据这一拍在 rd_q 里（按到达顺序 0..15）
              case (hdr_a)
                5'd0, 5'd1, 5'd2, 5'd3:
                  sm4_key[127 - 32 * hdr_a[1:0] -: 32] <= swap_bytes(rd_q);
                5'd4, 5'd5, 5'd6, 5'd7:
                  sm4_iv[127 - 32 * hdr_a[1:0] -: 32]  <= swap_bytes(rd_q);
                5'd8: sm4_aad  <= rd_q;             // aad_len 是小端 32 位
                default: ;
              endcase
              hdr_a <= hdr_a + 1'b1;
            end
            if (hdr_a == HDR_WORDS[4:0]) lstate <= L_CHK;
          end

          // -------------------------------------------------------- SM4：检查 + 准备
          L_CHK: begin
            // 检查结果和派生值都是提前两级寄存好的（见“检查分两级寄存”）
            if (chk_op_q)         start_error(ERR_OPCODE);
            else if (chk_len_q)   start_error(ERR_LENGTH);
            else if (chk_aad_q)   start_error(ERR_LENGTH);
            else if (chk_align_q) start_error(ERR_LENGTH);
            else if (chk_out_q)   start_error(ERR_LENGTH);
            else begin
              n_words    <= c_nwords;               // 输入总字数（含头 / AAD / 数据），清写范围用它
              sm4_dlen   <= c_dlen;
              sm4_nblk   <= c_nblk;
              sm4_mask   <= head_mask((c_dlen[3:0] == 4'd0) ? 16 : int'(c_dlen[3:0]));
              // AAD（只有 GCM）：补零后整块在缓冲里，数据从 AAD 之后开始
              sm4_dbase  <= c_dbase;
              sm4_aadnblk<= c_aadnblk;
              sm4_aadmask<= head_mask((sm4_aad[3:0] == 4'd0) ? 16 : int'(sm4_aad[3:0]));
              sm4_abidx  <= '0;
              // GCM 的输出是数据 + 16 字节 tag（c_olen / c_owords 里已加）
              res_olen   <= c_olen;
              res_owords <= c_owords;
              sm4_blidx  <= '0;
              sm4_w      <= '0;
              sm4_ph     <= PH_F;
              lstate     <= L_CFG;
            end
          end

          // -------------------------------------------------------- SM4：配置模式控制器
          L_CFG: begin
            sm4_w   <= '0;
            sm4_ph  <= PH_F;
            if (sm4_mode == MODE_GCM && sm4_aadnblk != BLK_W'(0))
              lstate <= L_AAD;                       // 先喂 AAD，再进数据
            else if (sm4_nblk == BLK_W'(0))
              lstate <= (sm4_mode == MODE_GCM) ? L_TAG : L_TAIL;   // GCM 没有数据也要出 tag
            else
              lstate <= L_BLK;
            if (sm4_nblk == BLK_W'(0) && sm4_mode != MODE_GCM) ptr <= res_owords;
          end

          // -------------------------------------------------------- SM4：分组流水
          L_BLK: begin
            unique case (sm4_ph)
              PH_F: begin
                // w=0..3 每拍发出一个读；读数据晚两拍到 rd_q，w=2..5 把它装进第 0..3 个字
                // （第 0 字是高字，所以得到大端分组）。4 个字各写一次，进 PH_P 时一定都已写好。
                if (sm4_w <= 3'd4) sm4_w <= sm4_w + 1'b1;
                if (sm4_w == 3'd2) sm4_b0 <= swap_bytes(rd_q);
                if (sm4_w == 3'd3) sm4_b1 <= swap_bytes(rd_q);
                if (sm4_w == 3'd4) sm4_b2 <= swap_bytes(rd_q);
                if (sm4_w == 3'd5) sm4_b3 <= swap_bytes(rd_q);
                if (sm4_w == 3'd5) begin
                  sm4_ph  <= PH_P;
                  v_blk_q <= 1'b1;
                end
              end

              PH_P: if (ctl_blk_in_ready) begin
                sm4_ph  <= PH_W;
                v_blk_q <= 1'b0;
              end

              PH_W: begin
                // 每拍都装：模式控制器的 rsp_q 在 M_OUT 期间不变，valid 那一拍装进来的就是结果；
                // valid 只决定什么时候进 PH_S，不再做 128 位寄存器的使能
                sm4_word <= sm4_last_blk ? (ctl_blk_out_data & sm4_mask) : ctl_blk_out_data;
                if (ctl_blk_out_valid) begin
                  sm4_j    <= '0;
                  sm4_ph   <= PH_S;
                end
              end

              PH_S: begin
                if (sm4_j == 2'd3) begin
                  sm4_ph <= PH_F;
                  sm4_w  <= '0;
                  if (sm4_last_blk) begin
                    // GCM 还要等模式控制器算完 tag（数据之后紧跟 16 字节 tag）
                    lstate <= (sm4_mode == MODE_GCM) ? L_TAG : L_TAIL;
                    if (sm4_mode != MODE_GCM) ptr <= res_owords;
                  end
                  else begin
                    sm4_blidx <= sm4_blidx + 1'b1;
                  end
                end
                else begin
                  sm4_j <= sm4_j + 1'b1;
                end
              end

              default: sm4_ph <= PH_F;
            endcase
          end

          // -------------------------------------------------------- GCM：AAD 分组流
          L_AAD: begin
            unique case (sm4_ph)
              PH_F: begin
                // 同 L_BLK：w=0..3 发读，w=2..5 从 rd_q 装字
                if (sm4_w <= 3'd4) sm4_w <= sm4_w + 1'b1;
                if (sm4_w == 3'd2) sm4_ab0 <= swap_bytes(rd_q);
                if (sm4_w == 3'd3) sm4_ab1 <= swap_bytes(rd_q);
                if (sm4_w == 3'd4) sm4_ab2 <= swap_bytes(rd_q);
                if (sm4_w == 3'd5) sm4_ab3 <= swap_bytes(rd_q);
                if (sm4_w == 3'd5) begin
                  sm4_ph  <= PH_P;
                  sm4_w   <= '0;
                  v_aad_q <= 1'b1;
                end
              end

              // 最后一个 AAD 分组的补零字节不参与 GHASH（参考模型按 aad_len 吸收）
              PH_P: if (ctl_aad_ready) begin
                sm4_abidx <= sm4_abidx + 1'b1;
                sm4_ph    <= PH_F;                  // 换下一块（进 L_BLK 也一样，否则会拿旧缓冲）
                sm4_w     <= '0;
                v_aad_q   <= 1'b0;
                if (aad_last_q)
                  lstate <= (sm4_nblk == BLK_W'(0)) ? L_TAG : L_BLK;
              end

              default: sm4_ph <= PH_F;
            endcase
          end

          // -------------------------------------------------------- GCM：等 tag 并写回
          L_TAG: begin
            if (tag_cnt == 3'd0) begin
              // 等模式控制器把 tag 算出来（AAD / 数据的 GHASH 都算完才有）。
              // 每拍都把 ctl_tag 按字内偏移排进 5 个输出字（tag 在下一请求前一直有效，valid 那拍装的就是它）：
              // 第 i 个输出字的第 j 个字节 = tag 的第 (4i + j − 偏移) 个字节，越界的字节不写。
              // 数据长度是 4 的倍数时 tag 只占 4 个字，第 5 个字的写使能全 0（地址越界但不写）。
              for (int i = 0; i < 5; i++) begin
                for (int j = 0; j < 4; j++) begin
                  automatic int idx;
                  idx = 4 * i + j - int'(sm4_dlen[1:0]);
                  if (idx >= 0 && idx < 16) begin
                    tag_w[i][8*j +: 8] <= ctl_tag[127 - 8*idx -: 8];
                    tag_s[i][j]        <= 1'b1;
                  end
                  else begin
                    tag_w[i][8*j +: 8] <= 8'h00;
                    tag_s[i][j]        <= 1'b0;
                  end
                end
              end
              if (ctl_tag_valid) tag_cnt <= 3'd1;
            end
            else if (tag_cnt == 3'd6) begin
              // 残留清零从本次输出长度（含 tag）之后开始，别把刚写的清掉
              lstate  <= L_TAIL;
              ptr     <= res_owords;
              tag_cnt <= '0;
            end
            else tag_cnt <= tag_cnt + 3'd1;
          end

          // -------------------------------------------------------- SM3：检查 + 配置
          L_SM3_HDR: begin
            // 这一拍同时 flush sm3_mode_ctl（链值 / 块缓存 / 摘要清零，在途分组记进 drop_q），
            // 下一拍 L_SM3_CFG 送 cfg_bytes
            if (r_opcode[7:0] != OP_DIGEST) begin
              start_error(ERR_OPCODE);
            end
            else begin
              n_words    <= WADDR_W'((32'(r_in_len) + 32'd3) >> 2);
              res_olen   <= 16'd32;
              res_owords <= WADDR_W'(8);
              sm3_off    <= '0;
              sm3_woff   <= '0;
              sm3_w      <= '0;
              sm3_ph     <= (r_in_len == 16'd0) ? PH_W : PH_F;
              lstate     <= L_SM3_CFG;
            end
          end

          L_SM3_CFG: begin
            // cfg_valid 这一拍：cfg_bytes = IN_LEN（0 也可以，模式控制器直接做填充）
            lstate <= L_SM3_BLK;
          end

          L_SM3_BLK: begin
            unique case (sm3_ph)
              PH_F: begin
                // 4 拍发出 4 个读（读的同时清零）；读数据晚两拍到 rd_q，w=2..5 装字，w=5 拼好 128 位大端块
                if (sm3_w <= 3'd4) sm3_w <= sm3_w + 1'b1;
                if (sm3_w == 3'd2) sm3_b0 <= swap_bytes(rd_q);
                if (sm3_w == 3'd3) sm3_b1 <= swap_bytes(rd_q);
                if (sm3_w == 3'd4) sm3_b2 <= swap_bytes(rd_q);
                if (sm3_w == 3'd5) sm3_b3 <= swap_bytes(rd_q);
                if (sm3_w == 3'd5) begin
                  sm3_ph  <= PH_P;
                  v_msg_q <= 1'b1;
                end
              end

              PH_P: if (ctl3_msg_ready) begin
                v_msg_q <= 1'b0;
                // 这一块已被模式控制器收下：尾块直接等摘要，否则取下一块
                sm3_off <= sm3_off + ((sm3_rem >= 16'd16) ? 16'd16 : sm3_rem);
                sm3_w   <= '0;
                if (sm3_rem <= 16'd16) sm3_ph <= PH_W;
                else begin
                  sm3_woff <= sm3_woff + WADDR_W'(4);
                  sm3_ph   <= PH_F;
                end
              end

              PH_W: begin
                // 等最后一个分组压缩完；dgst_out_valid 是电平，保持到下一次 cfg / flush。
                // 摘要每拍都装（同 sm4_word），valid 只决定什么时候进 L_SM3_OUT
                dgst_q <= ctl3_dgst;
                if (ctl3_dgst_valid) begin
                  sm3_j  <= '0;
                  lstate <= L_SM3_OUT;
                end
              end

              default: sm3_ph <= PH_F;
            endcase
          end

          L_SM3_OUT: begin
            // 32 字节摘要逐字写回（8 拍）
            if (sm3_j == 3'd7) begin
              lstate <= L_TAIL;
              ptr    <= res_owords;
              sm3_j  <= '0;
            end
            else sm3_j <= sm3_j + 1'b1;
          end

          // -------------------------------------------------------- ML-KEM：检查 + 请求控制器
          L_MLK_HDR: begin
            if (!mlk_op_ok) begin
              start_error(ERR_OPCODE);
            end
            else if ((r_in_len != mlk_exp_in) || (32'(mlk_exp_out) > 32'(BUF_BYTES))) begin
              start_error(ERR_LENGTH);
            end
            else begin
              mlk_alg_q      <= k_mlk_alg;
              mlk_op_q       <= k_mlk_op[3:0];
              mlk_in_bytes_q <= r_in_len;
              mlk_req_q      <= 1'b1;
              n_words        <= WADDR_W'(32'(r_in_len) >> 2);
              res_olen       <= mlk_exp_out;
              res_owords     <= WADDR_W'(32'(mlk_exp_out) >> 2);
              mlk_c          <= '0;
              lstate         <= L_MLK_GNT;
            end
          end

          L_MLK_GNT: begin
            if (mlk_gnt) begin
              mlk_req_q <= 1'b0;
              mlk_c     <= '0;
              lstate    <= L_MLK_IN;
            end
          end

          L_MLK_IN: begin
            // mlk_c 从 0 到 n_words+1：前 n_words 拍发读（同时清 IN_BUF），
            // 第 2..n_words+1 拍把 rd_q 里的字流给 engine_lanes（mlk_in_v 组合产生）
            if (mlk_c == (n_words + WADDR_W'(1))) begin
              mlk_st_cnt <= 2'd0;
              lstate     <= L_MLK_START;
            end
            else begin
              mlk_c <= mlk_c + 1'b1;
            end
          end

          L_MLK_START: begin
            // 流水的两级分组 mux 寄存器要两拍 + 控制器写一拍，等 2 拍后（mlk_st_cnt==2）发 start
            if (mlk_st_cnt == 2'd2) begin
              lstate <= L_MLK_WAIT;
            end
            else begin
              mlk_st_cnt <= mlk_st_cnt + 1'b1;
            end
          end

          L_MLK_WAIT: begin
            if (mlk_done_v) begin
              if (mlk_rsp_err != 8'd0) begin
                mlk_err_code   <= mlk_rsp_err;
                mlk_clr_is_err <= 1'b1;
                lstate         <= L_MLK_CLR;
              end
              else begin
                mlk_clr_is_err <= 1'b0;
                mlk_c          <= '0;
                mlk_hi_q       <= '0;
                lstate         <= L_MLK_OUT;
              end
            end
          end

          L_MLK_OUT: begin
            // 偶数拍（>=4）收低 32 位写 OUT_BUF 并存高 32 位；奇数拍（>=5）写高 32 位
            if (!mlk_c[0] && (mlk_c >= WADDR_W'(4))) mlk_hi_q <= mlk_rsp_data[63:32];
            if (mlk_c == (res_owords + WADDR_W'(3))) begin
              lstate <= L_MLK_CLR;
            end
            else begin
              mlk_c <= mlk_c + 1'b1;
            end
          end

          L_MLK_CLR: begin
            if (mlk_clr_done) begin
              mlk_rel_q <= 1'b1;
              if (mlk_clr_is_err) begin
                lstate   <= L_WIPE;
                ptr      <= '0;
                wipe_err <= 1'b1;
                r_code   <= mlk_err_code;
                l_busy   <= 1'b1;
                fetch_v  <= 1'b0;
              end
              else begin
                lstate <= L_TAIL;
                ptr    <= res_owords;
              end
            end
          end

          L_TAIL: begin
            if (ptr < out_hwm) ptr <= ptr + 1'b1;
            else begin
              lstate    <= L_IDLE;
              l_busy    <= 1'b0;
              r_done    <= 1'b1;
              r_out_len <= res_olen;
              out_hwm   <= res_owords;
              r_op_cnt  <= r_op_cnt + 1'b1;
              ptr       <= '0;
            end
          end

          L_WIPE: begin
            // 出错 / 软复位：整块清零两块缓冲。
            // wipe_err=0 是软复位：清完什么都不置（不发 done、不报错），状态归零；
            // wipe_err=1 是错误路径：清完置 done + error + 错误码，计一次错误。
            if (ptr < WADDR_W'(BUF_WORDS)) ptr <= ptr + 1'b1;
            else begin
              lstate    <= L_IDLE;
              l_busy    <= 1'b0;
              r_out_len <= '0;
              out_hwm   <= '0;
              ptr       <= '0;
              if (wipe_err) begin
                r_done    <= 1'b1;
                r_err     <= 1'b1;
                r_err_cnt <= r_err_cnt + 1'b1;
              end
            end
          end

          default: lstate <= L_IDLE;
        endcase
      end
    end
  end

endmodule
`default_nettype wire
