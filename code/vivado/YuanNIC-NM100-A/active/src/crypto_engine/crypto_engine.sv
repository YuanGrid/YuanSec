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
module crypto_engine (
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

  output        irq                 // eng_clk 域电平，S1-1 未接到 QDMA 中断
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

  engine_core core_inst (
    .clk       (eng_clk),
    .rst       (eng_rst),
    .req       (eng_req),
    .req_we    (eng_we),
    .req_addr  (eng_addr),
    .req_wdata (eng_wdata),
    .req_wstrb (eng_wstrb),
    .ack       (eng_ack),
    .rdata     (eng_rdata),
    .irq       (irq)
  );

endmodule: crypto_engine
