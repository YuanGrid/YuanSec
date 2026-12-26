// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// crypto_engine：PQC / 国密加速引擎顶层，挂在 BAR2 0x100000–0x1FFFFF（system crossbar 的 box0 槽位）。
//
//   BAR2 AXI-Lite（axil_aclk 125MHz）
//     → engine_axil_bridge（单笔访问，xpm_cdc_handshake 跨时钟，引擎时钟不在时超时应答）
//     → engine_core（eng_clk：寄存器、IN_BUF / OUT_BUF、运算控制）
//
// 引擎时钟用板载 200MHz 经 clk_wiz_0 出的 sys_clk_250，和 QDMA / CMAC 时钟都异步（xdc 里已是异步时钟组），
// 这样引擎的时序不会挤占现有 250MHz / 322MHz 路径的余量。
// 引擎复位 = axil 复位 或 clk_wiz 未锁定，异步置位、同步释放到 eng_clk。
//
module crypto_engine #(
  // ---- lane 参数（从 2026-12-12 起在顶层给，改缓冲大小只动这里）
  //   LANE_BUF_WORDS = 2048 → 每块缓冲 8KB（IN / OUT 各 8KB，每 lane 跨度 0x4000，16 lane 占 0x40000–0x7FFFF）
  //   LANE_BUF_WORDS = 1024 → 退回旧的 4KB 布局（跨度 0x2000，16 lane 占 0x40000–0x4FFFF），
  //   软件不用跟着改：驱动按 lane 0 的 IN_SIZE 探测缓冲大小和步长（4KB 镜像同一模块可用），
  //   provider 用 GET_INFO 的 lane_buf_bytes；device_request.h 的三个宏只是编译时默认值。
  parameter int LANE_N_LANES   = 16,
  parameter int LANE_BUF_WORDS = 2048,
  // 环控制器是否进综合，默认 1（时序整改完成）：见 shell_top.sv 里 RING_ENABLE 的说明
  parameter int RING_ENABLE    = 1,
  // ring_dma_adapter 的静态 QDMA bypass 字段（PG302 v5.1 Table 71 / Table 73）：
  //   RING_DMA_QID 必须落在预留段 qid[8]=1（256..511），qdma_subsystem_h2c 才会把 H2C 数据
  //   分到 m_axis_eng_h2c_*；func=0 是 PF0。pfch_tag 按 AGENTS.md 待上板确认项，先给 0。
  parameter [10:0] RING_DMA_QID      = 11'h100,
  parameter  [7:0] RING_DMA_FUNC     = 8'd0,
  parameter  [2:0] RING_DMA_PORT_ID  = 3'd0,
  parameter  [6:0] RING_DMA_PFCH_TAG = 7'd0
) (
  input         s_axil_awvalid,
  input  [31:0] s_axil_awaddr,
  output        s_axil_awready,
  input         s_axil_wvalid,
  input  [31:0] s_axil_wdata,
  input   [3:0] s_axil_wstrb,
  output        s_axil_wready,
  output        s_axil_bvalid,
  output  [1:0] s_axil_bresp,
  input         s_axil_bready,
  input         s_axil_arvalid,
  input  [31:0] s_axil_araddr,
  output        s_axil_arready,
  output        s_axil_rvalid,
  output [31:0] s_axil_rdata,
  output  [1:0] s_axil_rresp,
  input         s_axil_rready,

  input         axil_aclk,
  input         axil_aresetn,

  input         eng_clk,
  input         eng_clk_locked,

  output        irq,                // eng_clk 域：engine_core irq（电平）| lane 完成脉冲，已接 QDMA user 中断（S1-12）

  // ---------------------------------------------------------------- 环 doorbell（eng_clk 域一拍脉冲）
  // 由 shell_top 里的 ring_doorbell 把 BAR2 0x200000 段的 AXI-Lite 写跨时钟后送来。
  input         db_wr,
  input   [5:0] db_ring,
  input   [9:0] db_word,
  input  [31:0] db_data,
  input         db_bad,

  // ---------------------------------------------------------------- 环 DMA 的 QDMA bypass 口（eng_clk 域）
  // 2026-12-25 起 ring_controller 的 rd_*/wr_* 在模块内部接到 ring_dma_adapter，对外直接露出
  // 适配器的 QDMA descriptor bypass 接口（PG302 v5.1 Table 71 / Table 73）和两路引擎数据流：
  //   - shell_top 用 ring_dma_cdc 把这几组信号跨到 axis_aclk（QDMA 域）再接 qdma_subsystem；
  //   - RING_ENABLE=0 时全部输出 tie 0、输入忽略。
  // 数据搬运器（ring_dma_mover）接入时在模块内部和环控制器的读写做两路仲裁即可，外部形状不变。
  output        h2c_byp_in_st_vld,
  input         h2c_byp_in_st_rdy,
  output [63:0] h2c_byp_in_st_addr,
  output [15:0] h2c_byp_in_st_len,
  output        h2c_byp_in_st_sop,
  output        h2c_byp_in_st_eop,
  output        h2c_byp_in_st_sdi,
  output        h2c_byp_in_st_mrkr_req,
  output  [2:0] h2c_byp_in_st_port_id,
  output [10:0] h2c_byp_in_st_qid,
  output        h2c_byp_in_st_error,
  output  [7:0] h2c_byp_in_st_func,
  output [15:0] h2c_byp_in_st_cidx,
  output        h2c_byp_in_st_no_dma,

  input         m_axis_eng_h2c_tvalid,
  input [511:0] m_axis_eng_h2c_tdata,
  input         m_axis_eng_h2c_tlast,
  input  [15:0] m_axis_eng_h2c_tuser_size,
  input  [10:0] m_axis_eng_h2c_tuser_qid,
  output        m_axis_eng_h2c_tready,

  output        c2h_byp_in_st_csh_vld,
  input         c2h_byp_in_st_csh_rdy,
  output [63:0] c2h_byp_in_st_csh_addr,
  output  [2:0] c2h_byp_in_st_csh_port_id,
  output [10:0] c2h_byp_in_st_csh_qid,
  output        c2h_byp_in_st_csh_error,
  output  [7:0] c2h_byp_in_st_csh_func,
  output  [6:0] c2h_byp_in_st_csh_pfch_tag,

  output        s_axis_eng_c2h_tvalid,
  input         s_axis_eng_c2h_tready,
  output [511:0] s_axis_eng_c2h_tdata,
  output        s_axis_eng_c2h_tlast,
  output [15:0] s_axis_eng_c2h_tuser_size,
  output [10:0] s_axis_eng_c2h_tuser_qid
);

  wire        eng_rst;
  wire        eng_req, eng_we, eng_ack;
  wire [19:0] eng_addr;
  wire [31:0] eng_wdata, eng_rdata;
  wire  [3:0] eng_wstrb;

  xpm_cdc_async_rst #(
    .DEST_SYNC_FF    (4),
    .INIT_SYNC_FF    (0),
    .RST_ACTIVE_HIGH (1)
  ) eng_rst_inst (
    .src_arst  (~(axil_aresetn & eng_clk_locked)),
    .dest_clk  (eng_clk),
    .dest_arst (eng_rst)
  );

  engine_axil_bridge #(
    .ADDR_W (20)
  ) bridge_inst (
    .s_axil_awvalid (s_axil_awvalid),
    .s_axil_awaddr  (s_axil_awaddr),
    .s_axil_awready (s_axil_awready),
    .s_axil_wvalid  (s_axil_wvalid),
    .s_axil_wdata   (s_axil_wdata),
    .s_axil_wstrb   (s_axil_wstrb),
    .s_axil_wready  (s_axil_wready),
    .s_axil_bvalid  (s_axil_bvalid),
    .s_axil_bresp   (s_axil_bresp),
    .s_axil_bready  (s_axil_bready),
    .s_axil_arvalid (s_axil_arvalid),
    .s_axil_araddr  (s_axil_araddr),
    .s_axil_arready (s_axil_arready),
    .s_axil_rvalid  (s_axil_rvalid),
    .s_axil_rdata   (s_axil_rdata),
    .s_axil_rresp   (s_axil_rresp),
    .s_axil_rready  (s_axil_rready),
    .aclk           (axil_aclk),
    .aresetn        (axil_aresetn),
    .eng_clk        (eng_clk),
    .eng_req        (eng_req),
    .eng_we         (eng_we),
    .eng_addr       (eng_addr),
    .eng_wdata      (eng_wdata),
    .eng_wstrb      (eng_wstrb),
    .eng_ack        (eng_ack),
    .eng_rdata      (eng_rdata)
  );

  // ---------------------------------------------------------------------------
  // 地址分区（偏移相对 BAR2 0x100000，1MB 窗口）：
  //   0x00000-0x003FF  旧 engine_core：ID / VERSION / CAPABILITY / PIO 8KB 回环（S1-1，兼容旧驱动）
  //   0x10000-0x11FFF  engine_core 的 IN_BUF / OUT_BUF（旧 PIO 路径）
  //   0x30000-0x303FF  engine_lanes 寄存器组：16 lane × 64B（256 lane 时到 0x33FFF）
  //   0x31000-0x3100B  全局计数器（SM4_CYCLES / SM4_ISSUES / SM4_CLEAR）
  //   0x40000-0x7FFFF  engine_lanes 缓冲区：16 lane × 2 × 8KB（stride 0x4000，见 engine_lanes.sv）
  // 其余仍由 engine_core 应答（读 0 / 写丢弃），保持旧行为。
  // ---------------------------------------------------------------------------
  // 桥 → lanes / core 打一拍（2026-12-13，B0028 时序）：eng_* 来自 xpm_cdc_handshake 的目的端寄存器，
  // XPM 的 CDC 寄存器不能被复制，原来它直接扇出到 16 个 lane 的 BRAM 读地址和 engine_core 的整个状态机
  // （B0028：dest_hsdata_ff → core op_count / n_words CE、out_ram ADDRB 等 75 条）。这里先落到普通寄存器，
  // 综合 / 布局可以按扇出复制。握手是四相的（eng_ack 撤掉、源端看到 src_rcv 落下之后才会发下一笔），
  // eng_req 晚一拍、eng_ack 跟着晚一拍撤，都在握手允许的范围内；eng_* 数据在 eng_req 为 1 期间保持，
  // 打拍后的副本在 eng_req_q 为 1 期间同样保持。
  logic        eng_req_q, eng_we_q;
  (* max_fanout = 32 *) logic [19:0] eng_addr_q;
  logic [31:0] eng_wdata_q;
  logic  [3:0] eng_wstrb_q;

  always_ff @(posedge eng_clk) begin
    eng_req_q   <= eng_req && !eng_rst;
    eng_we_q    <= eng_we;
    eng_addr_q  <= eng_addr;
    eng_wdata_q <= eng_wdata;
    eng_wstrb_q <= eng_wstrb;
  end

  wire        lane_sel, ring_sel;
  wire        lane_ack, core_ack, ring_ack;
  wire [31:0] lane_rdata, core_rdata, ring_rdata;
  wire [LANE_N_LANES-1:0] lane_done;

  engine_lanes #(
    .N_LANES   (LANE_N_LANES),
    .BUF_WORDS (LANE_BUF_WORDS),
    .ADDR_W    (20),
    .REG_BASE  (20'h3_0000),
    .BUF_BASE  (20'h4_0000)
  ) lanes_inst (
    .clk       (eng_clk),
    .rst       (eng_rst),
    .req       (eng_req_q && lane_sel),
    .req_we    (eng_we_q),
    .req_addr  (eng_addr_q),
    .req_wdata (eng_wdata_q),
    .req_wstrb (eng_wstrb_q),
    .ack       (lane_ack),
    .rdata     (lane_rdata),
    .lane_done (lane_done),
    .sel       (lane_sel)
  );

  wire core_irq;
  wire [127:0] eng_capability;
  engine_core core_inst (
    .clk       (eng_clk),
    .rst       (eng_rst),
    .req       (eng_req_q && !lane_sel && !ring_sel),
    .req_we    (eng_we_q),
    .req_addr  (eng_addr_q),
    .req_wdata (eng_wdata_q),
    .req_wstrb (eng_wstrb_q),
    .ack       (core_ack),
    .rdata     (core_rdata),
    .irq       (core_irq),
    .capability (eng_capability)
  );

  // 完成中断（S1-12 起）：旧单实例 engine_core 的 irq 是电平（ctrl_ie & st_done）；
  // 16 条 lane 的 done 是各自 STATUS.done 电平（主机写 STATUS W1C 清掉），这里取每 lane 的
  // 上升沿合成一拍脉冲。driver 走 lane 路径、不设 ctrl_ie，lane 完成靠这个脉冲触发中断；
  // 主机清 done 之后再完成会再产生上升沿。同拍多个 lane 完成合并成一个脉冲（都能被唤醒）；
  // 相邻两拍完成也是两拍电平，shell_top 的上升沿检测只抓一次——但此时两个 lane 的 done
  // 都已置位，被唤醒的线程检查自己的 STATUS 都能看到。
  logic [LANE_N_LANES-1:0] lane_done_q;
  always_ff @(posedge eng_clk) begin
    if (eng_rst) lane_done_q <= '0;
    else         lane_done_q <= lane_done;
  end
  wire lanes_irq = |(lane_done & ~lane_done_q);

  // ---------------------------------------------------------------------------
  // 环控制器（S1-2 RTL，2026-12-23 接到顶层）：寄存器窗口 0x32000 / 0x32100 / 0x33000，
  // doorbell 从 shell_top 的 ring_doorbell 跨时钟进来。
  // sel 是组合的，和 engine_lanes 的 lane_sel 一样参与三选一路由（lane / ring / core 兜底）。
  // **地址不重叠**：lanes 用 0x30000-0x303FF（16 lane）+ 0x31000 计数器，ring 用 0x32000-0x3201F、
  // 0x32100-0x322FF（16 环）、0x33000-0x330FF；lane 数增到 256 时 lanes 的寄存器窗口会涨到
  // 0x33FFF 撞上来，那时要把 ring 的三个 base 参数一起往后挪。
  //
  // 载荷搬运器（主机内存 ↔ lane IN/OUT_BUF）还没做：job_rdy 固定 0、rsp_vld 固定 0，
  // 所以描述符取回来后会停在提交这一步，整条环通路是惰性的（寄存器可读写、doorbell 可计数，
  // 不会产生任何对主机内存的写）。搬运器接上时把这里的 tie-off 换成模块例化即可。
  // ---------------------------------------------------------------------------
  generate if (RING_ENABLE) begin: g_ring
  // ring_controller 的通用主机内存读写握手（rd_* / wr_*）→ ring_dma_adapter → QDMA bypass。
  // 环控制器 / 适配器都在 eng_clk 域；跨到 axis_aclk 的 CDC 在 shell_top 的 ring_dma_cdc 里。
  wire        rc_rd_vld, rc_rd_rdy, rc_rd_rsp_vld, rc_rd_rsp_rdy, rc_rd_rsp_last;
  wire [63:0] rc_rd_addr;
  wire [15:0] rc_rd_len;
  wire [511:0] rc_rd_rsp_data;
  wire        rc_wr_vld, rc_wr_rdy;
  wire [63:0] rc_wr_addr;
  wire [15:0] rc_wr_len;
  wire [255:0] rc_wr_data;

  ring_controller #(
    .RING_COUNT (16),
    .ADDR_W     (20)
  ) ring_inst (
    .clk          (eng_clk),
    .rst          (eng_rst),

    .req          (eng_req_q && ring_sel),
    .req_we       (eng_we_q),
    .req_addr     (eng_addr_q),
    .req_wdata    (eng_wdata_q),
    .req_wstrb    (eng_wstrb_q),
    .ack          (ring_ack),
    .rdata        (ring_rdata),
    .sel          (ring_sel),

    .db_wr        (db_wr),
    .db_ring      (db_ring),
    .db_word      (db_word),
    .db_data      (db_data),
    .db_bad       (db_bad),

    .rd_vld       (rc_rd_vld),
    .rd_rdy       (rc_rd_rdy),
    .rd_addr      (rc_rd_addr),
    .rd_len       (rc_rd_len),
    .rd_rsp_vld   (rc_rd_rsp_vld),
    .rd_rsp_rdy   (rc_rd_rsp_rdy),
    .rd_rsp_data  (rc_rd_rsp_data),
    .rd_rsp_last  (rc_rd_rsp_last),

    .wr_vld       (rc_wr_vld),
    .wr_rdy       (rc_wr_rdy),
    .wr_addr      (rc_wr_addr),
    .wr_len       (rc_wr_len),
    .wr_data      (rc_wr_data),

    // ---- 载荷搬运器未接：不收作业、不回结果
    .job_vld      (),
    .job_rdy      (1'b0),
    .job_opcode   (),
    .job_in_len   (),
    .job_out_cap  (),
    .job_tag      (),
    .job_in_addr  (),
    .job_out_addr (),
    .job_buf      (),
    .job_ring     (),

    .rsp_vld      (1'b0),
    .rsp_rdy      (),
    .rsp_ring     (6'd0),
    .rsp_tag      (32'd0),
    .rsp_status   (32'd0),
    .rsp_out_len  (32'd0),
    .rsp_cycles   (32'd0),

    // 算法位图：和 engine_core 的 CAPABILITY 一致（描述符里的算法号用它校验）
    .capability   (eng_capability),
    .ring_busy    ()
  );

  ring_dma_adapter ring_dma_inst (
    .clk                      (eng_clk),
    .rst                      (eng_rst),

    .rd_vld                   (rc_rd_vld),
    .rd_rdy                   (rc_rd_rdy),
    .rd_addr                  (rc_rd_addr),
    .rd_len                   (rc_rd_len),
    .rd_rsp_vld               (rc_rd_rsp_vld),
    .rd_rsp_rdy               (rc_rd_rsp_rdy),
    .rd_rsp_data              (rc_rd_rsp_data),
    .rd_rsp_last              (rc_rd_rsp_last),

    .wr_vld                   (rc_wr_vld),
    .wr_rdy                   (rc_wr_rdy),
    .wr_addr                  (rc_wr_addr),
    .wr_len                   (rc_wr_len),
    .wr_data                  (rc_wr_data),

    .cfg_qid                  (RING_DMA_QID),
    .cfg_func                 (RING_DMA_FUNC),
    .cfg_port_id              (RING_DMA_PORT_ID),
    .cfg_pfch_tag             (RING_DMA_PFCH_TAG),

    .h2c_byp_in_st_vld        (h2c_byp_in_st_vld),
    .h2c_byp_in_st_rdy        (h2c_byp_in_st_rdy),
    .h2c_byp_in_st_addr       (h2c_byp_in_st_addr),
    .h2c_byp_in_st_len        (h2c_byp_in_st_len),
    .h2c_byp_in_st_sop        (h2c_byp_in_st_sop),
    .h2c_byp_in_st_eop        (h2c_byp_in_st_eop),
    .h2c_byp_in_st_sdi        (h2c_byp_in_st_sdi),
    .h2c_byp_in_st_mrkr_req   (h2c_byp_in_st_mrkr_req),
    .h2c_byp_in_st_port_id    (h2c_byp_in_st_port_id),
    .h2c_byp_in_st_qid        (h2c_byp_in_st_qid),
    .h2c_byp_in_st_error      (h2c_byp_in_st_error),
    .h2c_byp_in_st_func       (h2c_byp_in_st_func),
    .h2c_byp_in_st_cidx       (h2c_byp_in_st_cidx),
    .h2c_byp_in_st_no_dma     (h2c_byp_in_st_no_dma),

    .m_axis_eng_h2c_tvalid    (m_axis_eng_h2c_tvalid),
    .m_axis_eng_h2c_tdata     (m_axis_eng_h2c_tdata),
    .m_axis_eng_h2c_tlast     (m_axis_eng_h2c_tlast),
    .m_axis_eng_h2c_tuser_size(m_axis_eng_h2c_tuser_size),
    .m_axis_eng_h2c_tuser_qid (m_axis_eng_h2c_tuser_qid),
    .m_axis_eng_h2c_tready    (m_axis_eng_h2c_tready),

    .c2h_byp_in_st_csh_vld    (c2h_byp_in_st_csh_vld),
    .c2h_byp_in_st_csh_rdy    (c2h_byp_in_st_csh_rdy),
    .c2h_byp_in_st_csh_addr   (c2h_byp_in_st_csh_addr),
    .c2h_byp_in_st_csh_port_id(c2h_byp_in_st_csh_port_id),
    .c2h_byp_in_st_csh_qid    (c2h_byp_in_st_csh_qid),
    .c2h_byp_in_st_csh_error  (c2h_byp_in_st_csh_error),
    .c2h_byp_in_st_csh_func   (c2h_byp_in_st_csh_func),
    .c2h_byp_in_st_csh_pfch_tag(c2h_byp_in_st_csh_pfch_tag),

    .s_axis_eng_c2h_tvalid    (s_axis_eng_c2h_tvalid),
    .s_axis_eng_c2h_tready    (s_axis_eng_c2h_tready),
    .s_axis_eng_c2h_tdata     (s_axis_eng_c2h_tdata),
    .s_axis_eng_c2h_tlast     (s_axis_eng_c2h_tlast),
    .s_axis_eng_c2h_tuser_size(s_axis_eng_c2h_tuser_size),
    .s_axis_eng_c2h_tuser_qid (s_axis_eng_c2h_tuser_qid)
  );
  end else begin: g_ring
    // 不编环时：窗口交回 engine_core（读 0 / 写丢弃），QDMA bypass 口全部静默
    assign ring_sel         = 1'b0;
    assign ring_ack         = 1'b0;
    assign ring_rdata       = 32'd0;
    assign h2c_byp_in_st_vld        = 1'b0;
    assign h2c_byp_in_st_addr       = 64'd0;
    assign h2c_byp_in_st_len        = 16'd0;
    assign h2c_byp_in_st_sop        = 1'b0;
    assign h2c_byp_in_st_eop        = 1'b0;
    assign h2c_byp_in_st_sdi        = 1'b0;
    assign h2c_byp_in_st_mrkr_req   = 1'b0;
    assign h2c_byp_in_st_port_id    = 3'd0;
    assign h2c_byp_in_st_qid        = 11'd0;
    assign h2c_byp_in_st_error      = 1'b0;
    assign h2c_byp_in_st_func       = 8'd0;
    assign h2c_byp_in_st_cidx       = 16'd0;
    assign h2c_byp_in_st_no_dma     = 1'b0;
    assign m_axis_eng_h2c_tready    = 1'b0;
    assign c2h_byp_in_st_csh_vld    = 1'b0;
    assign c2h_byp_in_st_csh_addr   = 64'd0;
    assign c2h_byp_in_st_csh_port_id= 3'd0;
    assign c2h_byp_in_st_csh_qid    = 11'd0;
    assign c2h_byp_in_st_csh_error  = 1'b0;
    assign c2h_byp_in_st_csh_func   = 8'd0;
    assign c2h_byp_in_st_csh_pfch_tag = 7'd0;
    assign s_axis_eng_c2h_tvalid    = 1'b0;
    assign s_axis_eng_c2h_tdata     = 512'd0;
    assign s_axis_eng_c2h_tlast     = 1'b0;
    assign s_axis_eng_c2h_tuser_size= 16'd0;
    assign s_axis_eng_c2h_tuser_qid = 11'd0;
  end
  endgenerate

  assign irq       = core_irq | lanes_irq;
  assign eng_ack   = lane_sel ? lane_ack : (ring_sel ? ring_ack : core_ack);
  assign eng_rdata = lane_sel ? lane_rdata : (ring_sel ? ring_rdata : core_rdata);

endmodule: crypto_engine
