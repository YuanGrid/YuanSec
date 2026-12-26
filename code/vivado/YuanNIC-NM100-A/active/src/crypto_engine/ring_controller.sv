// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// ring_controller：用户态直通 DMA 环的控制器（S1-2 RTL，纯 RTL + 仿真，不依赖板卡）。
//
// 接口（寄存器 / doorbell / 内存布局）以 code/pqc/include/ring_interface.h 为准，
// 软件语义以 code/pqc/ring/ring_library.c 和 code/kernel/yuan_nic/ring_device.c 为准。
//
// 做什么（每个环）：
//   1. doorbell：主机写 BAR2 0x200000 + 环号×0x1000 的第 0 个字 = 「已提交描述符总数」，
//      这里锁存成 producer 影子；
//   2. 取描述符：producer 比已提交的多时，从主机内存读 64 字节描述符（ring_fetch）；
//   3. 检查：偏移 / 长度必须落在驱动登记的数据区里，算法必须在 capability 位图里（越界不产生任何 DMA）；
//   4. 提交：把 {opcode, 长度, 已换算成 IOVA 的输入 / 输出地址, tag, buf, 环号} 交给 lane 引擎；
//   5. 完成：引擎回来（可以乱序、可以跨环交错）按 tag 配对后按提交顺序写 32 字节完成记录
//      （ring_reorder + ring_complete，相位位最后写）；
//   6. 多环仲裁：取描述符、写完成记录各一个引擎，各自轮询仲裁，不会有环饿死。
//
// 为什么把「取描述符 / 写完成记录」做成单一引擎而不是每环一套：
//   环的吞吐瓶颈在 PCIe 往返（一次 64B 读 / 两次 16B 写），不在片内逻辑。16 个环共用一条
//   取描述符通路，极限约 2M 描述符/s，而每笔 ML-KEM 运算是几十 µs 级——远够用。
//   要更高并发时把这个模块参数化复制（或把 rd/wr 口做成多通道）即可，接口不用改。
//
// 时序结构（2026-12-23 整改，250MHz 收敛；原来最差路径 -1.602 ns / 24 级逻辑）：
//   - 配置派生值在写寄存器时算好存下来：entries-1 掩码、完成环基址（base + entries×64）、
//     数据区末尾（data_off + data_bytes，33 位防溢出）；配置合法性 cfg_ok 每拍从配置寄存器算、
//     寄存一拍（`cfg_ok_bit`），不再在取描述符的同一拍里串进乘法 / 64 位加法。
//   - 每环的「还有多少没取 / 还有多少在途」用寄存的 pending_q / inflight_q 计数，
//     取描述符条件不再每拍做 32 位减法再比较。
//   - 取描述符 / 写完成记录都拆成「请求寄存 → 轮询仲裁寄存 one-hot → 按 one-hot 选配置并装载上下文」，
//     原来「配置比较 → 仲裁 → 16:1 选路 → 算索引」全在一拍里的链被切开。
//   - doorbell 和引擎回程输入先寄存一拍再分发（db_*_q / rsp_*_q），切断输入扇出。
//   代价：每笔取描述符 / 写完成记录多 2~3 拍延迟（DMA 往返是几十拍，忽略不计）。
//
// 寄存器表（偏移相对 BAR2 0x100000，32 位小端）：
//   0x32000  RING_ID     RO  0x59524E47（"YRNG"）
//   0x32004  RING_COUNT  RO  本镜像的环数（= RING_COUNT，≤ 64）
//   0x32008  RING_CTRL   RW  bit0 全局停止取描述符（调试用，在途请求照常完成）
//   0x32010  DBG_RD          RO  描述符读次数
//   0x32014  DBG_WR          RO  完成记录写次数（16 字节为单位，一条记录算 2）
//   0x32018  DBG_STRAY       RO  配对不上的引擎响应数（环被 reset 后在途结果）
//   0x3201C  DBG_BADDB       RO  非法 doorbell 写（环号越界 / 非第 0 个字）
//   0x32100 + ring×0x20 + 0x00  BASE_LO    RW
//                       + 0x04  BASE_HI    RW
//                       + 0x08  ENTRIES    RW（2 的幂，2..1024）
//                       + 0x0C  DATA_OFF   RW（≥ entries×96，64 字节对齐）
//                       + 0x10  DATA_BYTES RW（数据区字节数，buf_bytes × buf_count）
//                       + 0x14  QID        RW（预留 qid，本模块只用它做记录；DMA 侧见 adapter）
//                       + 0x18  CONTROL    WO（bit0 start、bit1 stop、bit2 reset）
//                       + 0x1C  STATUS     RO（bit0 busy、bit1 error、bit2 ready）
//   0x33000 + ring×0x10 + 0x00  FETCHED   RO  已提交的描述符总数
//                       + 0x04  CMPL      RO  已写出的完成记录总数
//                       + 0x08  PRODUCER  RO  最近一次 doorbell 的值
//                       + 0x0C  ERR_DESC  RO  被校验拒绝的描述符数
//   （0x32010–0x3201C 和 0x33000 段是 ring_interface.h 之外的调试寄存器，驱动不用。）
//
// STATUS 语义：
//   busy  = 已启动 且（还有描述符没取 或 还有完成记录没写）。停止后在下一次记录写完后落下。
//   error = 粘滞的致命错误，只有 CONTROL.reset 能清：
//           - CONTROL.start 时配置不合法（entries 不是 2 的幂 / base 没 4KB 对齐 / 数据区越界等）；
//           - doorbell 的 producer 越过了环深（producer - 已取 > entries）：主机违反环深，
//             引擎无法判断该从哪个槽继续，只能停下等 reset。**单个描述符校验失败不算 error**，
//             它只写一条带错误码的完成记录并计入 ERR_DESC —— 那是正常的协议错误，不是环坏了。
//   ready = 配置合法。
//
// 安全：in_off / out_off 是相对环基址的偏移，本模块加上 BASE 换成 IOVA 并检查越界。
// 描述符里没有 IOVA，用户态因此不能让卡访问环以外的内存（本卡无 PASID，这是唯一的隔离手段，
// 见 private/docs/FPGA加速研发计划.md §2.1 第 2 条）。
`default_nettype none
module ring_controller #(
  parameter int RING_COUNT  = 16,          // 支持的环数（≤ 64，由 0x32004 报给驱动）
  parameter int NW          = 8,           // 每环在途窗口 / 乱序容忍深度（2 的幂）
  parameter int ADDR_W      = 20,          // BAR2 引擎窗口内的偏移宽度
  parameter int REG_BASE    = 32'h0003_2000,  // 全局寄存器
  parameter int TABLE_BASE  = 32'h0003_2100,  // 每环寄存器表（×0x20）
  parameter int DBG_BASE    = 32'h0003_3000,  // 每环调试副本（×0x10）
  parameter int MAX_ENTRIES = 1024,        // 请求环 / 完成环最大槽数（ring_interface.h）
  parameter int MAX_TOTAL   = 4 * 1024 * 1024   // 单环内存上限（ring_interface.h）
) (
  input  wire                clk,
  input  wire                rst,          // 同步、高有效（引擎时钟域）

  // ---------------------------------------------------------------- 主机单笔访问
  // 和 engine_lanes 同一套协议：engine_axil_bridge / crypto_engine 的路由器送来，req 是电平
  input  wire                req,
  input  wire                req_we,
  input  wire  [ADDR_W-1:0]  req_addr,
  input  wire  [31:0]        req_wdata,
  /* verilator lint_off UNUSEDSIGNAL */   // 32 位寄存器整字写，不做字节使能（和 engine_lanes 一致）
  input  wire  [3:0]         req_wstrb,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic               ack,
  output logic  [31:0]       rdata,
  output logic               sel,          // 这一笔落在环控制器窗口（组合，给上层仲裁）

  // ---------------------------------------------------------------- doorbell 写（已在 clk 域的一拍脉冲）
  // 由 ring_doorbell 把 BAR2 0x200000 段的 AXI-Lite 写跨时钟后送来
  input  wire                db_wr,
  input  wire  [5:0]         db_ring,
  input  wire  [9:0]         db_word,
  input  wire  [31:0]        db_data,
  input  wire                db_bad,       // 环号越过 64 / 页内偏移不是 32 位字（上层直接计数，不解释）

  // ---------------------------------------------------------------- 主机内存读（取描述符；→ QDMA H2C bypass）
  output logic               rd_vld,
  input  wire                rd_rdy,
  output logic  [63:0]       rd_addr,
  output logic  [15:0]       rd_len,
  input  wire                rd_rsp_vld,
  output logic               rd_rsp_rdy,
  input  wire  [511:0]       rd_rsp_data,
  input  wire                rd_rsp_last,

  // ---------------------------------------------------------------- 主机内存写（完成记录；→ QDMA C2H）
  output logic               wr_vld,
  input  wire                wr_rdy,
  output logic  [63:0]       wr_addr,
  output logic  [15:0]       wr_len,
  output logic [255:0]       wr_data,

  // ---------------------------------------------------------------- 提交给 lane 引擎
  // （S2 起接真正的算法引擎；现在是一组握手，测试台里用模型驱动）
  output logic               job_vld,
  input  wire                job_rdy,
  output logic  [31:0]       job_opcode,
  output logic  [31:0]       job_in_len,
  output logic  [31:0]       job_out_cap,
  output logic  [31:0]       job_tag,
  output logic  [63:0]       job_in_addr,  // 已加过环基址的 IOVA
  output logic  [63:0]       job_out_addr,
  output logic  [31:0]       job_buf,
  output logic  [5:0]        job_ring,

  // 引擎结果（乱序、跨环交错；按 rsp_ring 分发到各环的重排窗口）
  input  wire                rsp_vld,
  output logic               rsp_rdy,
  input  wire  [5:0]         rsp_ring,
  input  wire  [31:0]        rsp_tag,
  input  wire  [31:0]        rsp_status,
  input  wire  [31:0]        rsp_out_len,
  input  wire  [31:0]        rsp_cycles,

  input  wire [127:0]        capability,   // 算法位图（位 n = 支持算法号 n，和 engine_core 一致）
  output logic [RING_COUNT-1:0] ring_busy // 各环 busy（诊断 / 顶层聚合）
);

  localparam logic [31:0] RING_ID_VALUE = 32'h5952_4E47;   // "YRNG"
  localparam int          RING_W        = (RING_COUNT > 1) ? $clog2(RING_COUNT) : 1;
  localparam logic [31:0] ST_DONE       = 32'h0000_0002;   // device_request.h: STATUS.done
  localparam logic [31:0] ST_ERROR      = 32'h0000_0004;   // device_request.h: STATUS.error
  localparam int          ERR_SHIFT     = 8;               // 错误码在 STATUS[15:8]

  // ================================================================ 每环状态
  logic [31:0] cfg_base_lo [0:RING_COUNT-1];
  logic [31:0] cfg_base_hi [0:RING_COUNT-1];
  logic [31:0] cfg_entries [0:RING_COUNT-1];
  logic [31:0] cfg_data_off[0:RING_COUNT-1];
  logic [31:0] cfg_data_byt[0:RING_COUNT-1];
  logic [31:0] cfg_qid     [0:RING_COUNT-1];
  // 配置派生值（写配置寄存器时同步算好，取描述符 / 写完成记录直接用）
  logic [31:0] cfg_ent_mask [0:RING_COUNT-1];   // entries - 1
  logic [63:0] cfg_cmpl_base[0:RING_COUNT-1];   // base + entries × 64（完成环基址）
  logic [32:0] cfg_data_end [0:RING_COUNT-1];   // data_off + data_bytes（33 位）
  logic [RING_COUNT-1:0] cfg_ok_bit;            // 寄存的配置合法性

  logic        started     [0:RING_COUNT-1];
  logic        fatal       [0:RING_COUNT-1];
  logic [31:0] prod_q      [0:RING_COUNT-1];   // doorbell 影子（寄存器读回用）
  logic [31:0] fetched     [0:RING_COUNT-1];   // 已提交给引擎（含校验失败的）描述符总数
  logic [31:0] cmpl_q      [0:RING_COUNT-1];   // 已写出的完成记录总数
  logic        cmpl_phase  [0:RING_COUNT-1];   // 完成环当前圈的相位位（第一圈 1）
  logic [31:0] err_cnt     [0:RING_COUNT-1];   // 被校验拒绝的描述符数
  // 计数影子：pending_q = prod_q - fetched（还没取的），inflight_q = fetched - cmpl_q（在途窗口占用）
  logic [31:0] pending_q   [0:RING_COUNT-1];
  logic [7:0]  inflight_q  [0:RING_COUNT-1];

  logic        gstop;                          // 0x32008 bit0

  // ================================================================ 输入寄存（切断外部扇出 / 时序）
  logic        db_wr_q, db_bad_q;
  logic [5:0]  db_ring_q;
  logic [9:0]  db_word_q;
  logic [31:0] db_data_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      db_wr_q   <= 1'b0;
      db_bad_q  <= 1'b0;
      db_ring_q <= 6'd0;
      db_word_q <= 10'd0;
      db_data_q <= 32'd0;
    end else begin
      db_wr_q <= db_wr;
      if (db_wr) begin
        db_bad_q  <= db_bad;
        db_ring_q <= db_ring;
        db_word_q <= db_word;
        db_data_q <= db_data;
      end
    end
  end

  // 引擎回程：先寄存一拍再分发到 16 个环的重排窗口
  logic        rsp_vld_q, rsp_vld_q2;   // q2 只给 dbg_stray 对齐 ring_reorder 内部的匹配流水
  logic [5:0]  rsp_ring_q, rsp_ring_q2;
  logic [31:0] rsp_tag_q, rsp_status_q, rsp_out_len_q, rsp_cycles_q;

  always_ff @(posedge clk) begin
    if (rst) begin
      rsp_vld_q    <= 1'b0;
      rsp_ring_q   <= 6'd0;
      rsp_tag_q    <= 32'd0;
      rsp_status_q <= 32'd0;
      rsp_out_len_q<= 32'd0;
      rsp_cycles_q <= 32'd0;
      rsp_vld_q2   <= 1'b0;
      rsp_ring_q2  <= 6'd0;
    end else begin
      rsp_vld_q <= rsp_vld;
      rsp_vld_q2 <= rsp_vld_q;
      if (rsp_vld) begin
        rsp_ring_q   <= rsp_ring;
        rsp_tag_q    <= rsp_tag;
        rsp_status_q <= rsp_status;
        rsp_out_len_q<= rsp_out_len;
        rsp_cycles_q <= rsp_cycles;
      end
      if (rsp_vld_q)
        rsp_ring_q2 <= rsp_ring_q;
    end
  end

  // ================================================================ 寄存器访问（两拍，同 engine_lanes）
  logic         ph2, ack_r;
  logic         w_we, w_glob, w_tbl, w_dbg;
  logic [5:0]   w_ring;
  logic [3:0]   w_reg;
  logic [31:0]  w_wdata;

  assign ack = ack_r;

  wire [ADDR_W-1:0] dec_rel_tbl = req_addr - ADDR_W'(TABLE_BASE);
  wire [ADDR_W-1:0] dec_rel_dbg = req_addr - ADDR_W'(DBG_BASE);

  // 这三段用**组合**的当前地址判断。曾经把它们写成同一个 always_ff 里先赋 w_* 再用 w_* 判断，
  // 非阻塞赋值拿到的是上一笔的旧值 —— 跨段（例如写完 0x321xx 紧接着读 0x33xxx）会译码到错误的
  // 环号 / 寄存器号，读回值看起来「错了一笔」。
  wire cur_glob = (req_addr >= ADDR_W'(REG_BASE))   &&
                  (req_addr <  ADDR_W'(REG_BASE + 32));
  wire cur_tbl  = (req_addr >= ADDR_W'(TABLE_BASE)) &&
                  (req_addr <  ADDR_W'(TABLE_BASE + RING_COUNT * 32));
  wire cur_dbg  = (req_addr >= ADDR_W'(DBG_BASE))   &&
                  (req_addr <  ADDR_W'(DBG_BASE + RING_COUNT * 16));

  always_ff @(posedge clk) begin
    if (rst) begin
      ph2   <= 1'b0;
      ack_r <= 1'b0;
      w_we  <= 1'b0;
      w_glob<= 1'b0;
      w_tbl <= 1'b0;
      w_dbg <= 1'b0;
      w_ring<= 6'd0;
      w_reg <= 4'd0;
      w_wdata <= 32'd0;
    end else if (!req) begin
      ph2   <= 1'b0;
      ack_r <= 1'b0;
    end else if (!ph2 && !ack_r) begin
      ph2   <= 1'b1;
      w_we  <= req_we;
      w_wdata <= req_wdata;
      w_glob<= cur_glob;
      w_tbl <= cur_tbl;
      w_dbg <= cur_dbg;
      if (cur_tbl) begin
        w_ring <= 6'(dec_rel_tbl >> 5);
        w_reg  <= {1'b0, dec_rel_tbl[4:2]};
      end else if (cur_dbg) begin
        w_ring <= 6'(dec_rel_dbg >> 4);
        w_reg  <= {2'b00, dec_rel_dbg[3:2]};
      end else begin
        w_ring <= 6'd0;
        w_reg  <= {1'b0, req_addr[4:2]};
      end
    end else if (ph2) begin
      ack_r <= 1'b1;
    end
  end

  wire commit = ph2 && req && !ack_r;
  wire reg_wr = commit && w_we;

  always_comb begin
    sel = cur_glob || cur_tbl || cur_dbg;
  end

  // ================================================================ 配置合法性
  // base 只查低 12 位（4KB 对齐）；高 52 位是 IOVA，不在这里限制范围。
  // 全部用 32 位以内的比较（entries ≤ 1024，doff / dbyt 上限 4MB），避免 64 位进位链。
  function automatic logic cfg_ok (
    input logic [11:0] base_lo,
    input logic [31:0] ent,
    input logic [31:0] doff,
    input logic [31:0] dbyt
  );
    automatic logic        ent_ok;
    automatic logic [16:0] ent96;
    automatic logic [32:0] end_off;

    ent_ok  = (ent[31:11] == 21'd0) && (ent[10:0] >= 11'd2) &&
              (ent[10:0] <= 11'(MAX_ENTRIES)) &&
              ((ent[10:0] & (ent[10:0] - 11'd1)) == 11'd0);
    ent96   = {ent[10:0], 6'd0} + {1'b0, ent[10:0], 5'd0};   // ent × 96（ent ≤ 1024 时 ≤ 98304）
    end_off = {1'b0, doff} + {1'b0, dbyt};

    cfg_ok = (base_lo == 12'd0) && ent_ok &&
             (doff[31:17] == 15'd0) && (doff[16:0] >= ent96) &&
             (doff[5:0] == 6'd0) &&
             (dbyt >= 32'd64) &&
             (end_off <= 33'(MAX_TOTAL));
  endfunction

  // cfg_ok 和数据区末尾每拍从配置寄存器算、寄存一拍（配置写完后 1 拍生效，早于下一次 start 访问）。
  // data_end 不挂在寄存器写通路上算，避免 w_wdata（扇出到 16 环）进 33 位加法器。
  always_ff @(posedge clk) begin
    if (rst) begin
      cfg_ok_bit <= {(RING_COUNT){1'b0}};
      for (int i = 0; i < RING_COUNT; i++)
        cfg_data_end[i] <= 33'd0;
    end else begin
      for (int i = 0; i < RING_COUNT; i++) begin
        cfg_ok_bit[i]   <= cfg_ok(cfg_base_lo[i][11:0], cfg_entries[i],
                                  cfg_data_off[i], cfg_data_byt[i]);
        cfg_data_end[i] <= {1'b0, cfg_data_off[i]} + {1'b0, cfg_data_byt[i]};
      end
    end
  end

  logic [RING_COUNT-1:0] fetch_req;
  logic [RING_COUNT-1:0] cmpl_req;
  logic [RING_COUNT-1:0] fetch_req_q;       // 寄存的取描述符请求
  logic [RING_COUNT-1:0] cmpl_req_q;        // 寄存的写完成记录请求
  logic [RING_COUNT-1:0] ring_reset;        // 这一拍对这个环写 CONTROL.reset
  logic [RING_COUNT-1:0] db_ok, accept_v, done_v;
  logic [RING_COUNT-1:0] owner_f, owner_c;
  logic [31:0]           db_diff [0:RING_COUNT-1];   // db_data - fetched（doorbell 同拍判环深）

  // ================================================================ 取描述符引擎
  logic        fetch_busy, fetch_start, fetch_abort;
  logic        fr_go;
  logic [5:0]  fr_ring;
  logic [63:0] fr_base;
  logic [31:0] fr_index;
  logic [31:0] fr_doff;
  logic [32:0] fr_dend;
  logic [5:0]  fr_ptr;

  logic        f_gnt_vld;                   // 仲裁结果（stage 1）
  logic [RING_COUNT-1:0] f_gnt_oh;
  wire  [5:0]  f_gnt_ring;

  logic        dsc_vld, dsc_rdy;
  logic [31:0] dsc_opcode, dsc_in_len, dsc_out_cap, dsc_tag, dsc_in_off, dsc_out_off, dsc_buf, dsc_err;
  wire         dsc_accept = dsc_vld && dsc_rdy;
  wire         dsc_bad    = (dsc_err != 32'd0);

  // ================================================================ 完成记录引擎
  logic        cmpl_busy, cmpl_start, cmpl_abort, cmpl_done;
  logic        cr_go;
  logic [5:0]  cr_ring;
  logic [63:0] cr_base;
  logic [31:0] cr_index, cr_tag, cr_status, cr_out_len, cr_cycles, cr_buf;
  logic        cr_phase;
  logic [5:0]  cr_ptr;

  logic        c_gnt_vld;                   // 仲裁结果（stage 1）
  logic [RING_COUNT-1:0] c_gnt_oh;
  wire  [5:0]  c_gnt_ring;

  // ================================================================ 每环：重排窗口
  logic [RING_COUNT-1:0]       rdr_pop, rdr_ready, rdr_match;
  logic [31:0]                 rdr_push_tag, rdr_push_buf, rdr_push_status;
  logic                        rdr_push_done;
  logic [RING_COUNT-1:0][31:0] hd_tag, hd_status, hd_out_len, hd_cycles, hd_buf;

  assign rsp_rdy = 1'b1;

  genvar gi;
  generate
    for (gi = 0; gi < RING_COUNT; gi++) begin : g_ring
      wire        r_push  = dsc_accept && (fr_ring == 6'(gi));
      wire        r_rsp   = rsp_vld_q && (rsp_ring_q == 6'(gi));

      ring_reorder #(.NW(NW)) rdr_inst (        .clk         (clk),
        .rst         (rst),
        .clr         (ring_reset[gi]),
        .push        (r_push),
        .push_seq    (fetched[gi]),
        .push_tag    (rdr_push_tag),
        .push_buf    (rdr_push_buf),
        .push_done   (rdr_push_done),
        .push_status (rdr_push_status),
        .rsp         (r_rsp),
        .rsp_tag     (rsp_tag_q),
        .rsp_status  (rsp_status_q),
        .rsp_out_len (rsp_out_len_q),
        .rsp_cycles  (rsp_cycles_q),
        .rsp_match   (rdr_match[gi]),
        .head_seq    (cmpl_q[gi]),
        .head_ready  (rdr_ready[gi]),
        .head_tag    (hd_tag[gi]),
        .head_status (hd_status[gi]),
        .head_out_len(hd_out_len[gi]),
        .head_cycles (hd_cycles[gi]),
        .head_buf    (hd_buf[gi]),
        .head_pop    (rdr_pop[gi]),
        // pending 只是诊断输出，这里不接；不接的输出 Verilator 会报 PINCONNECTEMPTY
        /* verilator lint_off PINCONNECTEMPTY */
        .pending     ()
        /* verilator lint_on PINCONNECTEMPTY */
      );

      // busy 反映「还有活没干完」：已启动还有描述符没取，或者还有完成记录没写出去。
      // 致命错误（fatal）时不把「取不完的描述符」算进来，否则 stop 之后 busy 永远落不下去
      // （驱动 stop 是「置 stop → 等 busy 落 → 清寄存器 → 清零内存」）。
      assign ring_busy[gi] = ((started[gi] && !fatal[gi]) && (pending_q[gi] != 32'd0)) ||
                             (inflight_q[gi] != 8'd0);
    end
  endgenerate

  // ================================================================ 每环状态更新
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < RING_COUNT; i++) begin
        cfg_base_lo[i] <= 32'd0;
        cfg_base_hi[i] <= 32'd0;
        cfg_entries[i] <= 32'd0;
        cfg_data_off[i]<= 32'd0;
        cfg_data_byt[i]<= 32'd0;
        cfg_qid[i]     <= 32'hFFFF_FFFF;
        cfg_ent_mask[i]<= 32'd0;
        cfg_cmpl_base[i] <= 64'd0;
        started[i]     <= 1'b0;
        fatal[i]       <= 1'b0;
        prod_q[i]      <= 32'd0;
        fetched[i]     <= 32'd0;
        cmpl_q[i]      <= 32'd0;
        cmpl_phase[i]  <= 1'b1;
        err_cnt[i]     <= 32'd0;
        pending_q[i]   <= 32'd0;
        inflight_q[i]  <= 8'd0;
      end
      gstop <= 1'b0;
    end else begin
      if (reg_wr && w_glob && (w_reg == 4'h2))
        gstop <= w_wdata[0];

      for (int i = 0; i < RING_COUNT; i++) begin
        // ---- 寄存器写
        if (reg_wr && w_tbl && (w_ring == 6'(i))) begin
          case (w_reg)
            4'h0: begin
              cfg_base_lo[i] <= w_wdata;
              cfg_cmpl_base[i] <= {cfg_base_hi[i], w_wdata} +
                                  {47'd0, cfg_entries[i][10:0], 6'd0};
            end
            4'h1: begin
              cfg_base_hi[i] <= w_wdata;
              cfg_cmpl_base[i] <= {w_wdata, cfg_base_lo[i]} +
                                  {47'd0, cfg_entries[i][10:0], 6'd0};
            end
            4'h2: begin
              cfg_entries[i]  <= w_wdata;
              cfg_ent_mask[i] <= w_wdata - 32'd1;
              cfg_cmpl_base[i] <= {cfg_base_hi[i], cfg_base_lo[i]} +
                                  {47'd0, w_wdata[10:0], 6'd0};
            end
            4'h3: cfg_data_off[i] <= w_wdata;
            4'h4: cfg_data_byt[i] <= w_wdata;
            4'h5: cfg_qid[i] <= w_wdata;
            4'h6: begin
              if (w_wdata[2]) begin               // reset：全部清零，回未启动
                started[i]    <= 1'b0;
                fatal[i]      <= 1'b0;
                prod_q[i]     <= 32'd0;
                fetched[i]    <= 32'd0;
                cmpl_q[i]     <= 32'd0;
                cmpl_phase[i] <= 1'b1;
                err_cnt[i]    <= 32'd0;
                pending_q[i]  <= 32'd0;
                inflight_q[i] <= 8'd0;
              end else begin
                if (w_wdata[1])                   // stop：只停取描述符，在途照常完成
                  started[i] <= 1'b0;
                if (w_wdata[0]) begin             // start：配置不合法就置 error，不启动
                  if (cfg_ok_bit[i]) begin
                    started[i] <= 1'b1;
                    fatal[i]   <= 1'b0;
                  end else begin
                    fatal[i]   <= 1'b1;
                  end
                end
              end
            end
            default: ;
          endcase
        end

        // ---- doorbell：producer 影子 + pending 计数（只认本环页的第 0 个字；坏写只计数）
        if (db_ok[i]) begin
          prod_q[i]    <= db_data_q;
          pending_q[i] <= db_data_q - (fetched[i] + (accept_v[i] ? 32'd1 : 32'd0));
        end else if (accept_v[i]) begin
          pending_q[i] <= pending_q[i] - 32'd1;
        end

        // ---- 环深被突破：致命错误，停止取描述符等 reset（reset 那一拍不判，避免刚清零又置起来）
        // doorbell 同拍用「新 producer - 已取」判，否则用 pending 影子判
        if (!ring_reset[i] && cfg_ok_bit[i] &&
            (db_ok[i] ? (db_diff[i] > cfg_entries[i])
                      : (pending_q[i] > cfg_entries[i])))
          fatal[i] <= 1'b1;

        // ---- 一个新描述符交给引擎（含校验失败的）；环 reset 那一拍不记
        if (accept_v[i]) begin
          fetched[i] <= fetched[i] + 32'd1;
          if (dsc_bad)
            err_cnt[i] <= err_cnt[i] + 32'd1;
        end

        // ---- 一条完成记录写出去：序号自增，绕圈时相位翻转；环 reset 那一拍不记
        if (done_v[i]) begin
          cmpl_q[i] <= cmpl_q[i] + 32'd1;
          if ((cmpl_q[i] & cfg_ent_mask[i]) == cfg_ent_mask[i])
            cmpl_phase[i] <= ~cmpl_phase[i];
        end

        // ---- 在途窗口占用（fetched - cmpl_q），上限由取描述符门控保证 ≤ NW
        case ({accept_v[i], done_v[i]})
          2'b10:   inflight_q[i] <= inflight_q[i] + 8'd1;
          2'b01:   inflight_q[i] <= inflight_q[i] - 8'd1;
          default: ;
        endcase
      end
    end
  end

  // ================================================================ 各环请求（组合）
  always_comb begin
    fetch_req  = {(RING_COUNT){1'b0}};
    cmpl_req   = {(RING_COUNT){1'b0}};
    ring_reset = {(RING_COUNT){1'b0}};
    db_ok      = {(RING_COUNT){1'b0}};
    accept_v   = {(RING_COUNT){1'b0}};
    done_v     = {(RING_COUNT){1'b0}};
    owner_f    = {(RING_COUNT){1'b0}};
    owner_c    = {(RING_COUNT){1'b0}};
    for (int i = 0; i < RING_COUNT; i++) begin
      ring_reset[i] = reg_wr && w_tbl && (w_reg == 4'h6) && w_wdata[2] && (w_ring == 6'(i));
      db_ok[i]      = db_wr_q && !db_bad_q && (db_ring_q == 6'(i)) && (db_word_q == 10'd0);
      accept_v[i]   = dsc_accept && (fr_ring == 6'(i)) && !ring_reset[i];
      done_v[i]     = cmpl_done && (cr_ring == 6'(i)) && !ring_reset[i];
      db_diff[i]    = db_data_q - fetched[i];
      // 取描述符：已启动、没致命错、全局没停、配置合法、还有没取的、环深没被突破、窗口没满
      fetch_req[i]  = started[i] && !fatal[i] && !gstop && cfg_ok_bit[i] &&
                      (pending_q[i] != 32'd0) &&
                      (pending_q[i] <= cfg_entries[i]) &&
                      (inflight_q[i] < 8'(NW));
      // 写完成记录：队首结果到齐
      cmpl_req[i]   = rdr_ready[i];
      // 该环正在取描述符 / 写完成记录的流水或引擎里，屏蔽重复选中
      owner_f[i]    = f_gnt_vld ? f_gnt_oh[i]
                                : ((fr_go || fetch_busy) && (fr_ring == 6'(i)));
      owner_c[i]    = c_gnt_vld ? c_gnt_oh[i]
                                : ((cr_go || cmpl_busy || cmpl_done) && (cr_ring == 6'(i)));
    end
  end

  // 请求向量寄存一拍（打断「每环条件 → 仲裁」的串行组合链）
  always_ff @(posedge clk) begin
    if (rst) begin
      fetch_req_q <= {(RING_COUNT){1'b0}};
      cmpl_req_q  <= {(RING_COUNT){1'b0}};
    end else begin
      for (int i = 0; i < RING_COUNT; i++) begin
        fetch_req_q[i] <= !ring_reset[i] && !accept_v[i] && !owner_f[i] && fetch_req[i];
        cmpl_req_q[i]  <= !ring_reset[i] && !done_v[i] && !owner_c[i] && cmpl_req[i];
      end
    end
  end

  // ================================================================ 轮询仲裁
  function automatic logic [RING_COUNT-1:0] rr_pick (
    input logic [RING_COUNT-1:0] rq,
    input logic [5:0]            ptr
  );
    automatic logic [RING_COUNT-1:0] below, cand;
    below  = ({{(RING_COUNT-1){1'b0}}, 1'b1} << ptr) - 1'b1;
    cand   = rq & ~below;
    if (cand == {(RING_COUNT){1'b0}})
      cand = rq;
    rr_pick = cand & (~cand + 1'b1);   // 最低置位那一位
  endfunction

  function automatic logic [5:0] oh_to_bin (input logic [RING_COUNT-1:0] oh);
    automatic logic [5:0] r = 6'd0;
    for (int i = 0; i < RING_COUNT; i++)
      if (oh[i]) r = 6'(i);
    oh_to_bin = r;
  endfunction

  wire f_busy_any = f_gnt_vld || fr_go || fetch_busy;
  wire c_busy_any = c_gnt_vld || cr_go || cmpl_busy || cmpl_done;

  wire [RING_COUNT-1:0] fetch_gnt = (!f_busy_any) ? rr_pick(fetch_req_q & ~ring_reset, fr_ptr)
                                                  : {(RING_COUNT){1'b0}};
  wire [RING_COUNT-1:0] cmpl_gnt  = (!c_busy_any) ? rr_pick(cmpl_req_q & ~ring_reset, cr_ptr)
                                                  : {(RING_COUNT){1'b0}};

  assign f_gnt_ring = oh_to_bin(f_gnt_oh);
  assign c_gnt_ring = oh_to_bin(c_gnt_oh);

  // 仲裁结果寄存一拍（one-hot；下一拍按 one-hot 选配置、装载上下文）
  always_ff @(posedge clk) begin
    if (rst) begin
      f_gnt_vld <= 1'b0;
      f_gnt_oh  <= {(RING_COUNT){1'b0}};
      c_gnt_vld <= 1'b0;
      c_gnt_oh  <= {(RING_COUNT){1'b0}};
    end else begin
      f_gnt_vld <= |fetch_gnt;
      f_gnt_oh  <= fetch_gnt;
      c_gnt_vld <= |cmpl_gnt;
      c_gnt_oh  <= cmpl_gnt;
    end
  end

  // 选中环的配置（组合，按寄存的 one-hot 选路；取描述符和写完成记录两套分开）
  logic [63:0] sel_f_base;
  logic [31:0] sel_f_index, sel_f_doff;
  logic [32:0] sel_f_dend;
  logic [63:0] sel_c_base;
  logic [31:0] sel_c_index, sel_c_tag, sel_c_status, sel_c_olen, sel_c_cyc, sel_c_buf;
  logic        sel_c_phase;

  always_comb begin
    sel_f_base  = 64'd0;
    sel_f_index = 32'd0;
    sel_f_doff  = 32'd0;
    sel_f_dend  = 33'd0;
    sel_c_base  = 64'd0;
    sel_c_index = 32'd0;
    sel_c_phase = 1'b1;
    sel_c_tag   = 32'd0;
    sel_c_status= 32'd0;
    sel_c_olen  = 32'd0;
    sel_c_cyc   = 32'd0;
    sel_c_buf   = 32'd0;
    for (int i = 0; i < RING_COUNT; i++) begin
      if (f_gnt_oh[i]) begin
        sel_f_base  = {cfg_base_hi[i], cfg_base_lo[i]};
        sel_f_index = fetched[i] & cfg_ent_mask[i];
        sel_f_doff  = cfg_data_off[i];
        sel_f_dend  = cfg_data_end[i];
      end
      if (c_gnt_oh[i]) begin
        // 完成槽位 = 完成计数 & (entries-1)：计数是自由递增的，写地址必须回绕，
        // 否则写过一圈就会写进数据区（越界写，绝对不能发生）。
        sel_c_index = cmpl_q[i] & cfg_ent_mask[i];
        sel_c_phase = cmpl_phase[i];
        sel_c_base  = cfg_cmpl_base[i];
        sel_c_tag   = hd_tag[i];
        sel_c_status= hd_status[i];
        sel_c_olen  = hd_out_len[i];
        sel_c_cyc   = hd_cycles[i];
        sel_c_buf   = hd_buf[i];
      end
    end
  end

  // ---------------------------------------------------------------- 上下文寄存器
  always_ff @(posedge clk) begin
    if (rst) begin
      fr_go    <= 1'b0;
      fr_ring  <= 6'd0;
      fr_base  <= 64'd0;
      fr_index <= 32'd0;
      fr_doff  <= 32'd0;
      fr_dend  <= 33'd0;
      fr_ptr   <= 6'd0;
      cr_go    <= 1'b0;
      cr_ring  <= 6'd0;
      cr_base  <= 64'd0;
      cr_index <= 32'd0;
      cr_tag   <= 32'd0;
      cr_status<= 32'd0;
      cr_out_len <= 32'd0;
      cr_cycles  <= 32'd0;
      cr_buf     <= 32'd0;
      cr_phase   <= 1'b1;
      cr_ptr     <= 6'd0;
    end else begin
      fr_go <= 1'b0;
      cr_go <= 1'b0;

      // 这一拍恰好对这个环写 reset：不要把刚清零的环再发起一笔（否则会抢在 abort 之前启动事务）
      if (f_gnt_vld && !ring_reset[f_gnt_ring[RING_W-1:0]]) begin
        fr_go    <= 1'b1;
        fr_ring  <= f_gnt_ring;
        fr_base  <= sel_f_base;
        fr_index <= sel_f_index;
        fr_doff  <= sel_f_doff;
        fr_dend  <= sel_f_dend;
        fr_ptr   <= (f_gnt_ring == 6'(RING_COUNT-1)) ? 6'd0 : (f_gnt_ring + 6'd1);
      end

      if (c_gnt_vld && !ring_reset[c_gnt_ring[RING_W-1:0]]) begin
        cr_go     <= 1'b1;
        cr_ring   <= c_gnt_ring;
        cr_base   <= sel_c_base;
        cr_index  <= sel_c_index;
        cr_tag    <= sel_c_tag;
        cr_status <= sel_c_status;
        cr_out_len<= sel_c_olen;
        cr_cycles <= sel_c_cyc;
        cr_buf    <= sel_c_buf;
        cr_phase  <= sel_c_phase;
        cr_ptr    <= (c_gnt_ring == 6'(RING_COUNT-1)) ? 6'd0 : (c_gnt_ring + 6'd1);
      end
    end
  end

  // ---------------------------------------------------------------- 两个引擎实例
  ring_fetch fetch_inst (
    .clk        (clk),
    .rst        (rst),
    .start      (fetch_start),
    .abort      (fetch_abort),
    .busy       (fetch_busy),
    .base       (fr_base),
    .index      (fr_index),
    .data_off   (fr_doff),
    .data_end   (fr_dend),
    .capability (capability),
    .rd_vld     (rd_vld),
    .rd_rdy     (rd_rdy),
    .rd_addr    (rd_addr),
    .rd_len     (rd_len),
    .rd_rsp_vld (rd_rsp_vld),
    .rd_rsp_rdy (rd_rsp_rdy),
    .rd_rsp_data(rd_rsp_data),
    .rd_rsp_last(rd_rsp_last),
    .dsc_vld    (dsc_vld),
    .dsc_rdy    (dsc_rdy),
    .dsc_opcode (dsc_opcode),
    .dsc_in_len (dsc_in_len),
    .dsc_out_cap(dsc_out_cap),
    .dsc_tag    (dsc_tag),
    .dsc_in_off (dsc_in_off),
    .dsc_out_off(dsc_out_off),
    .dsc_buf    (dsc_buf),
    .dsc_err    (dsc_err)
  );

  assign fetch_start = fr_go;
  assign fetch_abort = reg_wr && w_tbl && (w_reg == 4'h6) && w_wdata[2] && (w_ring == fr_ring);

  ring_complete cmpl_inst (
    .clk       (clk),
    .rst       (rst),
    .start     (cmpl_start),
    .abort     (cmpl_abort),
    .busy      (cmpl_busy),
    .cmpl_base (cr_base),
    .index     (cr_index),
    .tag       (cr_tag),
    .status    (cr_status),
    .out_len   (cr_out_len),
    .cycles    (cr_cycles),
    .rbuf      (cr_buf),
    .phase     (cr_phase),
    .wr_vld    (wr_vld),
    .wr_rdy    (wr_rdy),
    .wr_addr   (wr_addr),
    .wr_len    (wr_len),
    .wr_data   (wr_data),
    .done      (cmpl_done)
  );

  assign cmpl_start = cr_go;
  assign cmpl_abort = reg_wr && w_tbl && (w_reg == 4'h6) && w_wdata[2] && (w_ring == cr_ring);

  // ---------------------------------------------------------------- 提交 / 完成 / 重排的接线
  // 校验失败的描述符不进引擎，直接终结；通过的等引擎接收（job_rdy）
  assign job_vld      = dsc_vld && !dsc_bad;
  assign dsc_rdy      = dsc_bad ? 1'b1 : job_rdy;

  assign job_opcode   = dsc_opcode;
  assign job_in_len   = dsc_in_len;
  assign job_out_cap  = dsc_out_cap;
  assign job_tag      = dsc_tag;
  assign job_buf      = dsc_buf;
  assign job_ring     = fr_ring;
  assign job_in_addr  = fr_base + {32'd0, dsc_in_off};
  assign job_out_addr = fr_base + {32'd0, dsc_out_off};

  assign rdr_push_tag    = dsc_tag;
  assign rdr_push_buf    = dsc_buf;
  assign rdr_push_done   = dsc_bad;
  assign rdr_push_status = dsc_bad ? (ST_DONE | ST_ERROR | (dsc_err << ERR_SHIFT)) : 32'd0;

  // 完成记录写出去的那一拍作废队首（与 cmpl_q 自增同拍，head_seq 还是旧值，槽位对得上）
  always_comb begin
    for (int i = 0; i < RING_COUNT; i++)
      rdr_pop[i] = cmpl_done && (cr_ring == 6'(i));
  end

  // ================================================================ 调试计数器
  logic [31:0] dbg_rd_cnt, dbg_wr_cnt, dbg_stray, dbg_baddb;
  wire         rd_fire = rd_vld && rd_rdy;
  wire         wr_fire = wr_vld && wr_rdy;

  logic        rsp_matched;
  always_comb begin
    rsp_matched = 1'b0;
    for (int i = 0; i < RING_COUNT; i++)
      if (rsp_vld_q2 && (rsp_ring_q2 == 6'(i)) && rdr_match[i])
        rsp_matched = 1'b1;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      dbg_rd_cnt <= 32'd0;
      dbg_wr_cnt <= 32'd0;
      dbg_stray  <= 32'd0;
      dbg_baddb  <= 32'd0;
    end else begin
      if (rd_fire) dbg_rd_cnt <= dbg_rd_cnt + 32'd1;
      if (wr_fire) dbg_wr_cnt <= dbg_wr_cnt + 32'd1;
      if (rsp_vld_q2 && !rsp_matched) dbg_stray <= dbg_stray + 32'd1;
      if (db_wr_q && (db_bad_q || (db_ring_q >= 6'(RING_COUNT)) || (db_word_q != 10'd0)))
        dbg_baddb <= dbg_baddb + 32'd1;
    end
  end

  // ================================================================ 读数据
  function automatic logic [31:0] tbl_rd (input logic [5:0] idx, input logic [3:0] rg);
    tbl_rd = 32'd0;
    if (idx < 6'(RING_COUNT)) begin
      case (rg)
        4'h0: tbl_rd = cfg_base_lo[RING_W'(idx)];
        4'h1: tbl_rd = cfg_base_hi[RING_W'(idx)];
        4'h2: tbl_rd = cfg_entries[RING_W'(idx)];
        4'h3: tbl_rd = cfg_data_off[RING_W'(idx)];
        4'h4: tbl_rd = cfg_data_byt[RING_W'(idx)];
        4'h5: tbl_rd = cfg_qid[RING_W'(idx)];
        4'h6: tbl_rd = 32'd0;                                        // CONTROL 只写
        4'h7: tbl_rd = {29'd0, cfg_ok_bit[RING_W'(idx)], fatal[RING_W'(idx)], ring_busy[RING_W'(idx)]};
        default: tbl_rd = 32'd0;
      endcase
    end
  endfunction

  function automatic logic [31:0] dbg_tbl_rd (input logic [5:0] idx, input logic [3:0] rg);
    dbg_tbl_rd = 32'd0;
    if (idx < 6'(RING_COUNT)) begin
      case (rg)
        4'h0: dbg_tbl_rd = fetched[RING_W'(idx)];
        4'h1: dbg_tbl_rd = cmpl_q[RING_W'(idx)];
        4'h2: dbg_tbl_rd = prod_q[RING_W'(idx)];
        4'h3: dbg_tbl_rd = err_cnt[RING_W'(idx)];
        default: dbg_tbl_rd = 32'd0;
      endcase
    end
  endfunction

  always_ff @(posedge clk) begin
    if (commit && !w_we) begin
      if (w_glob) begin
        case (w_reg)
          4'h0: rdata <= RING_ID_VALUE;
          4'h1: rdata <= 32'(RING_COUNT);
          4'h2: rdata <= {31'd0, gstop};
          4'h4: rdata <= dbg_rd_cnt;
          4'h5: rdata <= dbg_wr_cnt;
          4'h6: rdata <= dbg_stray;
          4'h7: rdata <= dbg_baddb;
          default: rdata <= 32'd0;
        endcase
      end else if (w_tbl) begin
        rdata <= tbl_rd(w_ring, w_reg);
      end else if (w_dbg) begin
        rdata <= dbg_tbl_rd(w_ring, w_reg);
      end else begin
        rdata <= 32'd0;
      end
    end
  end

endmodule: ring_controller

`resetall
