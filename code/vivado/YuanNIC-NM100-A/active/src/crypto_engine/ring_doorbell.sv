// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// ring_doorbell：环 doorbell 页的 AXI-Lite 从机 + 到引擎时钟域的跨时钟（S1-2 环控制器的一部分）。
//
// 为什么单独一个模块：doorbell 在 BAR2（axil_aclk 125MHz）上，环控制器在引擎时钟域（eng_clk 250MHz）。
// 每环一页 4KB（code/pqc/include/ring_interface.h：YPQC_RING_DOORBELL_BASE + ring_id × 0x1000），
// 页面偏移 0x000 是 uint32 自由递增的 producer，其余保留。这里只做「把一次写搬过去」，
// 不解释内容，语义（哪些字有用、环号范围）由 ring_controller 判断。
//
// 时序 / 实现：
//   - AXI-Lite 侧一次只接一笔（主机 PIO 本来就很慢），AW / W 可以不同拍到；两笔都到齐后启动
//     xpm_cdc_handshake（DEST_EXT_HSK=0：dest_req 在目的域是 1 拍脉冲）。
//   - 目的域输出 {bad, ring, word, data} 与 db_wr 脉冲同拍有效，直接给 ring_controller。
//   - 写只发一次不带 dest_ack 的握手，必须等 src_rcv 回来才能发下一笔；bvalid 在握手完成那一拍给出。
//   - 这一页没有可读寄存器（producer 是只写的），读一律返回 0；驱动不读这里。
//   - bad 覆盖：环号超过 64（地址 [19:18] 非 0）。环号 ≥ 本镜像 RING_COUNT 时由 ring_controller 丢弃并计数。
//
// 集成（见 crypto_engine/AGENTS.md「环控制器」一节）：system_config 要把 BAR2 0x200000–0x23FFFF
// （原 rx_pkt 占位槽位）译码到这里，地址用段内偏移。
`default_nettype none
module ring_doorbell #(
  parameter int AW = 20                       // 段内偏移宽度：1MB = 256 页
) (
  // ---------------------------------------------------------------- AXI-Lite（axil_clk 域）
  input  wire          axil_clk,
  input  wire          axil_rst,              // 同步、高有效

  input  wire [AW-1:0] s_axil_awaddr,
  input  wire          s_axil_awvalid,
  output logic         s_axil_awready,
  input  wire  [31:0]  s_axil_wdata,
  /* verilator lint_off UNUSEDSIGNAL */   // doorbell 是整字写，不看字节使能
  input  wire   [3:0]  s_axil_wstrb,
  /* verilator lint_on UNUSEDSIGNAL */
  input  wire          s_axil_wvalid,
  output logic         s_axil_wready,
  output logic         s_axil_bvalid,
  output logic   [1:0] s_axil_bresp,
  input  wire          s_axil_bready,

  /* verilator lint_off UNUSEDSIGNAL */   // 这一页没有可读寄存器，读地址不参与译码
  input  wire [AW-1:0] s_axil_araddr,
  /* verilator lint_on UNUSEDSIGNAL */
  input  wire          s_axil_arvalid,
  output logic         s_axil_arready,
  output logic  [31:0] s_axil_rdata,
  output logic   [1:0] s_axil_rresp,
  output logic         s_axil_rvalid,
  input  wire          s_axil_rready,

  // ---------------------------------------------------------------- 引擎时钟域（一拍脉冲）
  // 目的侧没有复位：xpm_cdc_handshake 本身不带复位（和 engine_axil_bridge 一样），
  // 引擎复位期间来的 doorbell 由 ring_controller 的 rst 丢掉。
  input  wire          eng_clk,
  output logic         db_wr,
  output logic  [5:0]  db_ring,
  output logic  [9:0]  db_word,
  output logic  [31:0] db_data,
  output logic         db_bad
);

  // ================================================================ AXI-Lite 写：收地址 / 收数据
  typedef enum logic [1:0] {D_IDLE, D_SEND, D_DRAIN} st_t;
  st_t         st;
  logic        aw_have, w_have;
  logic [AW-1:0] awaddr_r;
  logic [31:0] wdata_r;
  logic        bvalid_r;

  wire aw_hit = s_axil_awvalid && s_axil_awready;
  wire w_hit  = s_axil_wvalid  && s_axil_wready;
  wire b_hit  = bvalid_r && s_axil_bready;

  // 没有握手中且没有被挂起的响应时才收新的写
  assign s_axil_awready = (st == D_IDLE) && !aw_have;
  assign s_axil_wready  = (st == D_IDLE) && !w_have;
  assign s_axil_bvalid  = bvalid_r;
  assign s_axil_bresp   = 2'b00;

  // ---------------------------------------------------------------- CDC
  localparam int HS_W = 1 + 6 + 10 + 32;
  logic  [HS_W-1:0] hs_data;
  logic             send;
  wire              src_rcv;
  wire   [HS_W-1:0] dest_out;

  wire started = (st == D_IDLE) && aw_have && w_have;
  wire done    = (st == D_SEND) && src_rcv;

  always_ff @(posedge axil_clk) begin
    if (axil_rst) begin
      st       <= D_IDLE;
      aw_have  <= 1'b0;
      w_have   <= 1'b0;
      awaddr_r <= {AW{1'b0}};
      wdata_r  <= 32'd0;
      bvalid_r <= 1'b0;
    end else begin
      if (aw_hit) begin
        awaddr_r <= s_axil_awaddr;
        aw_have  <= 1'b1;
      end
      if (w_hit) begin
        wdata_r <= s_axil_wdata;
        w_have  <= 1'b1;
      end

      if (started) begin
        aw_have <= 1'b0;
        w_have  <= 1'b0;
        st      <= D_SEND;
      end

      // 握手完成：出 AXI 写响应
      if (done) begin
        bvalid_r <= 1'b1;
        st       <= D_DRAIN;
      end
      if (b_hit)
        bvalid_r <= 1'b0;

      // src_rcv 已回落才能发下一笔
      if ((st == D_DRAIN) && !src_rcv && !bvalid_r)
        st <= D_IDLE;
    end
  end

  // 地址字段：段内偏移 → {环号, 页内字号}；[19:18] 非 0 是环号 ≥ 64，[1:0] 非 0 是没按 4 字节对齐
  wire [AW-1:0] cur_addr = aw_have ? awaddr_r : s_axil_awaddr;
  wire [31:0]   cur_data = wdata_r;
  // 用移位取高位：顶层 AW=18 时没有 [AW-1:18] 这一段，直接切片会变成反向的 [17:18]，Vivado 报错
  wire          cur_bad  = (|(cur_addr >> 18)) || (|cur_addr[1:0]);
  assign hs_data = { cur_bad, cur_addr[17:12], cur_addr[11:2], cur_data };

  assign send = (st == D_IDLE) && aw_have && w_have;

  xpm_cdc_handshake #(
    .DEST_EXT_HSK   (0),
    .DEST_SYNC_FF   (2),
    .INIT_SYNC_FF   (0),
    .SIM_ASSERT_CHK (0),
    .SRC_SYNC_FF    (2),
    .WIDTH          (HS_W)
  ) db_cdc_inst (
    .src_clk  (axil_clk),
    .src_in   (hs_data),
    .src_send (send),
    .src_rcv  (src_rcv),
    .dest_clk (eng_clk),
    .dest_req (db_wr),
    .dest_ack (1'b0),            // DEST_EXT_HSK=0：目的侧自动应答
    .dest_out (dest_out)
  );

  assign {db_bad, db_ring, db_word, db_data} = dest_out;

  // ================================================================ AXI-Lite 读：这一页没有可读寄存器
  logic        rvalid_r;
  wire         ar_hit = s_axil_arvalid && s_axil_arready;
  wire         r_hit  = rvalid_r && s_axil_rready;

  assign s_axil_arready = !rvalid_r;
  assign s_axil_rvalid  = rvalid_r;
  assign s_axil_rdata   = 32'd0;
  assign s_axil_rresp   = 2'b00;

  always_ff @(posedge axil_clk) begin
    if (axil_rst)
      rvalid_r <= 1'b0;
    else begin
      if (ar_hit)
        rvalid_r <= 1'b1;
      if (r_hit)
        rvalid_r <= 1'b0;
    end
  end

endmodule: ring_doorbell

`resetall
