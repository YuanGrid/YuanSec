// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// engine_axil_bridge：BAR2 AXI-Lite（axil_aclk 125MHz）→ 引擎时钟域的单笔访问桥。
//
// - 一次只处理一笔访问（主机 PIO 本来就是串行的，每次约 1us，桥多出的几十 ns 可忽略）。
// - 请求 {we, addr, wdata, wstrb} 经 xpm_cdc_handshake 送到引擎域，引擎域用 DEST_EXT_HSK 握手：
//   执行完访问、把读数据放到 eng_rdata 并保持稳定之后才拉 eng_ack。
// - eng_rdata 不经同步器直接在本域采样：采样时刻是 src_rcv 上升沿，它由 eng_ack 经两级同步器得来，
//   而引擎在拉 eng_ack 之前已经把 eng_rdata 写好、直到下一笔访问才会改，所以采样时数据早已稳定
//   （准静态跨时钟域，同 XPM handshake 本身的数据路径；两侧时钟在 xdc 里已是异步时钟组）。
// - 超时保护：引擎时钟没起来（clk_wiz 未锁定 / 引擎复位中）时，TIMEOUT 个 aclk 周期后照样给 AXI 应答
//   （读返回 TIMEOUT_DATA，写丢弃，resp 都是 OKAY），保证主机访问不会挂死 PCIe（完成超时）。
//   超时的那笔握手在后台继续走完，结果丢弃；之后的访问等它走完才开始。
//
module engine_axil_bridge #(
  parameter int          ADDR_W       = 20,
  parameter int          TIMEOUT      = 2048,          // aclk 周期，125MHz 下约 16us
  parameter logic [31:0] TIMEOUT_DATA = 32'hE0E0DEAD
) (
  input                 s_axil_awvalid,
  input          [31:0] s_axil_awaddr,
  output                s_axil_awready,
  input                 s_axil_wvalid,
  input          [31:0] s_axil_wdata,
  input           [3:0] s_axil_wstrb,
  output                s_axil_wready,
  output                s_axil_bvalid,
  output          [1:0] s_axil_bresp,
  input                 s_axil_bready,
  input                 s_axil_arvalid,
  input          [31:0] s_axil_araddr,
  output                s_axil_arready,
  output                s_axil_rvalid,
  output         [31:0] s_axil_rdata,
  output          [1:0] s_axil_rresp,
  input                 s_axil_rready,

  input                 aclk,
  input                 aresetn,

  // 引擎时钟域
  input                 eng_clk,
  output                eng_req,      // 电平：有一笔访问待处理，下面四组信号在 eng_req 为 1 期间保持稳定
  output                eng_we,
  output   [ADDR_W-1:0] eng_addr,
  output         [31:0] eng_wdata,
  output          [3:0] eng_wstrb,
  input                 eng_ack,      // 引擎处理完，eng_rdata 已稳定；eng_req 撤销后引擎撤销 eng_ack
  input          [31:0] eng_rdata
);

  localparam int HS_W = 1 + ADDR_W + 32 + 4;

  // ---------------------------------------------------------------- AXI 侧：接收一笔访问
  logic              p_valid;     // 有一笔访问在处理（从接收到 AXI 应答握手完成）
  logic              p_started;   // 已经发出握手
  logic              p_done;      // 已经出 AXI 应答（握手完成或超时）
  logic              p_we;
  logic [ADDR_W-1:0] p_addr;
  logic       [31:0] p_wdata;
  logic        [3:0] p_wstrb;
  logic              last_was_read;
  logic       [15:0] timer;

  logic              rvalid_r, bvalid_r;
  logic       [31:0] rdata_r;

  wire do_write = !p_valid && s_axil_awvalid && s_axil_wvalid && (!s_axil_arvalid || last_was_read);
  wire do_read  = !p_valid && s_axil_arvalid && !do_write;

  assign s_axil_awready = do_write;
  assign s_axil_wready  = do_write;
  assign s_axil_arready = do_read;
  assign s_axil_bvalid  = bvalid_r;
  assign s_axil_bresp   = 2'b00;
  assign s_axil_rvalid  = rvalid_r;
  assign s_axil_rdata   = rdata_r;
  assign s_axil_rresp   = 2'b00;

  // ---------------------------------------------------------------- 握手
  typedef enum logic [1:0] {HS_IDLE, HS_SEND, HS_DRAIN} hs_state_t;
  hs_state_t         hs_state;
  logic              hs_live;     // 当前握手属于 p_* 这笔访问（超时后清零，结果丢弃）
  logic   [HS_W-1:0] hs_data;
  wire               src_rcv;
  wire    [HS_W-1:0] dest_out;

  wire hs_complete = (hs_state == HS_SEND) && src_rcv;
  wire timed_out   = p_valid && !p_done && (timer == TIMEOUT - 1);

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      p_valid       <= 1'b0;
      p_started     <= 1'b0;
      p_done        <= 1'b0;
      last_was_read <= 1'b0;
      timer         <= '0;
      rvalid_r      <= 1'b0;
      bvalid_r      <= 1'b0;
      rdata_r       <= '0;
      hs_state      <= HS_IDLE;
      hs_live       <= 1'b0;
    end
    else begin
      // 接收
      if (do_write) begin
        p_valid       <= 1'b1;
        p_we          <= 1'b1;
        p_addr        <= s_axil_awaddr[ADDR_W-1:0];
        p_wdata       <= s_axil_wdata;
        p_wstrb       <= s_axil_wstrb;
        last_was_read <= 1'b0;
        timer         <= '0;
      end
      else if (do_read) begin
        p_valid       <= 1'b1;
        p_we          <= 1'b0;
        p_addr        <= s_axil_araddr[ADDR_W-1:0];
        p_wdata       <= '0;
        p_wstrb       <= '0;
        last_was_read <= 1'b1;
        timer         <= '0;
      end
      else if (p_valid && !p_done) begin
        timer <= timer + 1'b1;
      end

      // 握手状态机
      case (hs_state)
        HS_IDLE: begin
          // src_rcv 必须已回落：xpm_cdc_handshake 没有复位，aresetn 复位时如果上一次握手停在半途
          // （例如引擎时钟丢了），src_rcv 可能残留为 1，不等它回落会把下一笔误判成已完成。
          if (p_valid && !p_started && !p_done && !src_rcv) begin
            hs_data   <= {p_we, p_addr, p_wdata, p_wstrb};
            hs_state  <= HS_SEND;
            hs_live   <= 1'b1;
            p_started <= 1'b1;
          end
        end
        HS_SEND:  if (src_rcv)  hs_state <= HS_DRAIN;
        HS_DRAIN: if (!src_rcv) hs_state <= HS_IDLE;
        default:  hs_state <= HS_IDLE;
      endcase

      // 出 AXI 应答：握手完成或超时，二者取先到的
      if (hs_complete && hs_live && !p_done) begin
        p_done <= 1'b1;
        if (p_we) bvalid_r <= 1'b1;
        else begin
          rvalid_r <= 1'b1;
          rdata_r  <= eng_rdata;      // 准静态采样，见文件头说明
        end
      end
      else if (timed_out) begin
        p_done  <= 1'b1;
        hs_live <= 1'b0;              // 如果握手已经发出，结果作废
        if (p_we) bvalid_r <= 1'b1;
        else begin
          rvalid_r <= 1'b1;
          rdata_r  <= TIMEOUT_DATA;
        end
      end

      // AXI 应答握手完成，可以接下一笔
      if ((bvalid_r && s_axil_bready) || (rvalid_r && s_axil_rready)) begin
        bvalid_r  <= 1'b0;
        rvalid_r  <= 1'b0;
        p_valid   <= 1'b0;
        p_started <= 1'b0;
        p_done    <= 1'b0;
      end
    end
  end

  xpm_cdc_handshake #(
    .DEST_EXT_HSK   (1),
    .DEST_SYNC_FF   (2),
    .INIT_SYNC_FF   (0),
    .SIM_ASSERT_CHK (0),
    .SRC_SYNC_FF    (2),
    .WIDTH          (HS_W)
  ) req_cdc_inst (
    .src_clk  (aclk),
    .src_in   (hs_data),
    .src_send (hs_state == HS_SEND),
    .src_rcv  (src_rcv),
    .dest_clk (eng_clk),
    .dest_req (eng_req),
    .dest_ack (eng_ack),
    .dest_out (dest_out)
  );

  assign {eng_we, eng_addr, eng_wdata, eng_wstrb} = dest_out;

endmodule: engine_axil_bridge
