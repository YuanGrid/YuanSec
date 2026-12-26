// Copyright (c) 2026 苏州垣易科技有限公司（YuanGrid）
//
// engine_core：加速引擎的寄存器、PIO 缓冲和运算控制（引擎时钟域，sys_clk_250）。
// S1-1 版本只有回环算法 0x7F（原样回传），用来打通 provider → 驱动 → BAR2 → 引擎 → 主机整条链路。
// 寄存器表见同目录 AGENTS.md（偏移相对 BAR2 0x100000）。
//
// 主机访问（engine_axil_bridge 送来，一次一笔，req 为电平）：
//   周期 0：写寄存器 / 写 IN_BUF，或给缓冲读口地址；周期 1：取读数据，拉 ack；req 撤销后撤 ack。
// 运算期间（STATUS.busy=1）引擎独占两块缓冲：主机读缓冲返回 0，写缓冲丢弃；寄存器照常可读写。
//
// 数据安全（研究文档 §5.5）：
//   - 运算完成后 IN_BUF 里本次用到的字清零（私钥不留在卡上）；
//   - OUT_BUF 里比本次输出长的上次残留清零（只清残留部分，不每次清 8KB）；
//   - 出错时两块缓冲整块清零，OUT_LEN = 0（不留下任何输出）；软复位同样整块清零。
//
module engine_core #(
  parameter int BUF_WORDS = 2048        // 每块缓冲的 32 位字数（8KB）
) (
  input               clk,
  input               rst,              // 同步、高有效

  input               req,
  input               req_we,
  input        [19:0] req_addr,
  input        [31:0] req_wdata,
  input         [3:0] req_wstrb,
  output logic        ack,
  output logic [31:0] rdata,

  output              irq,              // 电平：中断使能且 done

  // 能力位图（常量）：引出来给 ring_controller 校验描述符里的算法号，避免两处各写一份
  output logic [127:0] capability
);

  localparam int          IDX_W     = $clog2(BUF_WORDS);
  localparam int          BUF_BYTES = BUF_WORDS * 4;
  localparam logic [31:0] ENGINE_ID = 32'h59505143;   // "YPQC"
  localparam logic [31:0] VERSION   = 32'h0001_0000;  // 1.0：S1-1 寄存器窗口 + PIO 回环

  // 算法号 / 操作 / 错误码（与 code/pqc/include/device_request.h 一致）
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
  localparam logic [7:0] ERR_OPCODE    = 8'h01;
  localparam logic [7:0] ERR_ALGORITHM = 8'h02;
  localparam logic [7:0] ERR_LENGTH    = 8'h03;

  // 能力位图（128 位，第 n 位 = 支持算法号 n）。本寄存器组是 S1-1 的单实例 PIO 通路，
  // 自己只做回环；但位图描述的是**整张卡的能力**，所以 lane 通路（engine_lanes）支持的
  // SM4 ECB / CBC / CTR / GCM、SM3 摘要和 ML-KEM-512/768/1024 也算进来，用户态用它决定能不能走引擎：
  //   0x7F 回环、0x01/0x02/0x03 ML-KEM-512/768/1024、0x31 SM4-ECB、0x32 SM4-CBC、
  //   0x33 SM4-CTR、0x34 SM4-GCM、0x41 SM3
  localparam logic [127:0] CAPABILITY = (128'h1 << ALG_LOOPBACK)   |
                                        (128'h1 << ALG_MLKEM_512)  |
                                        (128'h1 << ALG_MLKEM_768)  |
                                        (128'h1 << ALG_MLKEM_1024) |
                                        (128'h1 << ALG_SM4_ECB)    |
                                        (128'h1 << ALG_SM4_CBC)    |
                                        (128'h1 << ALG_SM4_CTR)    |
                                        (128'h1 << ALG_SM4_GCM)    |
                                        (128'h1 << ALG_SM3);

  assign capability = CAPABILITY;

  // ---------------------------------------------------------------- 寄存器
  logic        ctrl_ie;
  logic [15:0] opcode;
  logic [31:0] in_len;
  logic [31:0] out_len;
  logic [31:0] cycles;
  logic        st_busy, st_done, st_err;
  logic  [7:0] st_code;
  logic [31:0] op_count, err_count, scratch;

  assign irq = ctrl_ie & st_done;

  // ---------------------------------------------------------------- 缓冲（简单双口 RAM，单时钟）
  logic [31:0] in_mem  [0:BUF_WORDS-1];
  logic [31:0] out_mem [0:BUF_WORDS-1];

  logic             in_we;
  logic       [3:0] in_be;
  logic [IDX_W-1:0] in_waddr, in_raddr;
  logic      [31:0] in_wdata, in_rdata;
  logic             out_we;
  logic [IDX_W-1:0] out_waddr, out_raddr;
  logic      [31:0] out_wdata, out_rdata;

  always_ff @(posedge clk) begin
    if (in_we)
      for (int b = 0; b < 4; b++)
        if (in_be[b]) in_mem[in_waddr][8*b +: 8] <= in_wdata[8*b +: 8];
    in_rdata <= in_mem[in_raddr];
  end

  always_ff @(posedge clk) begin
    if (out_we) out_mem[out_waddr] <= out_wdata;
    out_rdata <= out_mem[out_raddr];
  end

  // ---------------------------------------------------------------- 主机访问译码
  logic             acc_ph;
  wire              acc_issue = req && !ack && !acc_ph;   // 每笔访问只有这一拍生效
  logic             acc_buf_blocked;                      // 发起时引擎忙：缓冲读返回 0

  wire  [3:0]       region     = req_addr[19:16];          // 0 寄存器，1 IN_BUF，2 OUT_BUF
  wire              is_reg     = (region == 4'h0) && (req_addr[15:12] == 4'h0);
  wire              buf_in_rng = (req_addr[15:2] < BUF_WORDS);
  wire              is_in_buf  = (region == 4'h1) && buf_in_rng;
  wire              is_out_buf = (region == 4'h2) && buf_in_rng;
  wire [IDX_W-1:0]  host_idx   = req_addr[IDX_W+1:2];
  wire [11:0]       reg_off    = {req_addr[11:2], 2'b00};

  // 寄存器写（在 acc_issue 这一拍）
  wire wr_ctrl    = acc_issue && req_we && is_reg && (reg_off == 12'h010);
  wire wr_status  = acc_issue && req_we && is_reg && (reg_off == 12'h014);
  wire wr_opcode  = acc_issue && req_we && is_reg && (reg_off == 12'h018);
  wire wr_in_len  = acc_issue && req_we && is_reg && (reg_off == 12'h01C);
  wire wr_scratch = acc_issue && req_we && is_reg && (reg_off == 12'h030);

  wire soft_reset = wr_ctrl && req_wdata[1];
  wire start      = wr_ctrl && req_wdata[0] && !req_wdata[1] && !st_busy;

  // ---------------------------------------------------------------- 运算状态机
  typedef enum logic [1:0] {E_IDLE, E_COPY, E_TAIL, E_WIPE} eng_state_t;
  eng_state_t     state;
  logic    [12:0] ptr;          // 字指针，最大 BUF_WORDS
  logic    [12:0] n_words;      // 本次输入字数
  logic    [12:0] out_hwm;      // OUT_BUF 里可能非零的字数（上次输出的长度）
  logic    [31:0] len_l;        // 本次输入字节数（开始时锁存）
  logic     [7:0] err_pending;  // E_WIPE 结束后报的错误码，0 = 软复位
  logic           copy_v;       // 流水：上一拍发了 IN_BUF 读
  logic [IDX_W-1:0] copy_idx;

  // 开始时的检查
  wire  [7:0] start_err = (opcode[15:8] != ALG_LOOPBACK) ? ERR_ALGORITHM :
                          (opcode[7:0]  != OP_LOOPBACK)  ? ERR_OPCODE    :
                          (in_len > BUF_BYTES)           ? ERR_LENGTH    : 8'h00;
  wire [12:0] start_words = 13'((in_len + 32'd3) >> 2);

  // 回环最后一个字里超出长度的字节清零
  wire        last_word = (13'(copy_idx) == n_words - 13'd1);
  wire [31:0] copy_mask = (!last_word || len_l[1:0] == 2'd0) ? 32'hFFFF_FFFF :
                          (len_l[1:0] == 2'd1) ? 32'h0000_00FF :
                          (len_l[1:0] == 2'd2) ? 32'h0000_FFFF : 32'h00FF_FFFF;

  always_ff @(posedge clk) begin
    if (rst) begin
      state       <= E_IDLE;
      ptr         <= '0;
      n_words     <= '0;
      out_hwm     <= 13'(BUF_WORDS);   // 复位后不知道 OUT_BUF 里有什么，第一次运算全清残留
      len_l       <= '0;
      err_pending <= '0;
      copy_v      <= 1'b0;
      copy_idx    <= '0;
      ctrl_ie     <= 1'b0;
      opcode      <= '0;
      in_len      <= '0;
      out_len     <= '0;
      cycles      <= '0;
      st_busy     <= 1'b0;
      st_done     <= 1'b0;
      st_err      <= 1'b0;
      st_code     <= '0;
      op_count    <= '0;
      err_count   <= '0;
      scratch     <= '0;
    end
    else begin
      // ---- 主机寄存器写
      if (wr_ctrl)    ctrl_ie <= req_wdata[2];
      if (wr_status && req_wdata[1]) begin      // 写 1 清 done（连同 error 和错误码）
        st_done <= 1'b0;
        st_err  <= 1'b0;
        st_code <= '0;
      end
      if (wr_opcode && !st_busy) opcode  <= req_wdata[15:0];
      if (wr_in_len && !st_busy) in_len  <= req_wdata;
      if (wr_scratch)            scratch <= req_wdata;

      if (st_busy) cycles <= cycles + 1'b1;

      // ---- 状态机
      if (soft_reset) begin
        state       <= E_WIPE;
        ptr         <= '0;
        err_pending <= '0;
        copy_v      <= 1'b0;
        st_busy     <= 1'b1;
        st_done     <= 1'b0;
        st_err      <= 1'b0;
        st_code     <= '0;
        opcode      <= '0;
        in_len      <= '0;
        out_len     <= '0;
        cycles      <= '0;
      end
      else if (start) begin
        st_busy <= 1'b1;
        st_done <= 1'b0;
        st_err  <= 1'b0;
        st_code <= '0;
        out_len <= '0;
        cycles  <= '0;
        ptr     <= '0;
        copy_v  <= 1'b0;
        len_l   <= in_len;
        if (start_err != 8'h00) begin
          state       <= E_WIPE;
          err_pending <= start_err;
        end
        else begin
          state   <= E_COPY;
          n_words <= start_words;
        end
      end
      else begin
        case (state)
          E_COPY: begin
            copy_v   <= (ptr < n_words);
            copy_idx <= ptr[IDX_W-1:0];
            if (ptr < n_words) ptr <= ptr + 1'b1;
            else if (!copy_v)  state <= E_TAIL;    // 最后一个字已在上一拍写完
          end
          E_TAIL: begin
            if (ptr < out_hwm) ptr <= ptr + 1'b1;
            else begin
              state    <= E_IDLE;
              out_hwm  <= n_words;
              out_len  <= len_l;
              st_busy  <= 1'b0;
              st_done  <= 1'b1;
              op_count <= op_count + 1'b1;
            end
          end
          E_WIPE: begin
            if (ptr < 13'(BUF_WORDS)) ptr <= ptr + 1'b1;
            else begin
              state   <= E_IDLE;
              out_hwm <= '0;
              out_len <= '0;
              st_busy <= 1'b0;
              if (err_pending != 8'h00) begin
                st_done   <= 1'b1;
                st_err    <= 1'b1;
                st_code   <= err_pending;
                err_count <= err_count + 1'b1;
              end
            end
          end
          default: ;
        endcase
      end
    end
  end

  // ---------------------------------------------------------------- 缓冲端口复用
  always_comb begin
    // IN_BUF 写口：引擎忙时用来清零，空闲时给主机
    in_we    = 1'b0;
    in_be    = 4'hF;
    in_waddr = host_idx;
    in_wdata = '0;
    // IN_BUF 读口：COPY 时引擎读，其余给主机
    in_raddr = host_idx;
    // OUT_BUF 写口只有引擎用（主机写 OUT_BUF 丢弃）；读口只有主机用
    out_we    = 1'b0;
    out_waddr = copy_idx;
    out_wdata = '0;
    out_raddr = host_idx;

    case (state)
      E_IDLE: begin
        in_we    = acc_issue && req_we && is_in_buf;
        in_be    = req_wstrb;
        in_wdata = req_wdata;
      end
      E_COPY: begin
        in_raddr  = ptr[IDX_W-1:0];
        in_we     = copy_v;                  // 读过的字清零
        in_waddr  = copy_idx;
        out_we    = copy_v;
        out_waddr = copy_idx;
        out_wdata = in_rdata & copy_mask;
      end
      E_TAIL: begin
        out_we    = (ptr < out_hwm);
        out_waddr = ptr[IDX_W-1:0];
      end
      E_WIPE: begin
        in_we     = (ptr < 13'(BUF_WORDS));
        in_waddr  = ptr[IDX_W-1:0];
        out_we    = (ptr < 13'(BUF_WORDS));
        out_waddr = ptr[IDX_W-1:0];
      end
      default: ;
    endcase
  end

  // ---------------------------------------------------------------- 主机读数据和 ack
  logic [31:0] reg_rdata;
  always_comb begin : reg_read
    logic [31:0] v;
    v = 32'h0;
    case (reg_off)
      12'h000: v = ENGINE_ID;
      12'h004: v = VERSION;
      12'h008: v = CAPABILITY[31:0];
      12'h010: v = {29'h0, ctrl_ie, 2'b00};
      12'h014: v = {16'h0, st_code, 5'h0, st_err, st_done, st_busy};
      12'h018: v = {16'h0, opcode};
      12'h01C: v = in_len;
      12'h020: v = out_len;
      12'h024: v = cycles;
      12'h028: v = op_count;
      12'h02C: v = err_count;
      12'h030: v = scratch;
      12'h034: v = 32'(BUF_BYTES);
      12'h038: v = 32'(BUF_BYTES);
      12'h040: v = CAPABILITY[31:0];
      12'h044: v = CAPABILITY[63:32];
      12'h048: v = CAPABILITY[95:64];
      12'h04C: v = CAPABILITY[127:96];
      default: v = 32'h0;
    endcase
    reg_rdata = v;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      ack             <= 1'b0;
      acc_ph          <= 1'b0;
      acc_buf_blocked <= 1'b0;
      rdata           <= '0;
    end
    else if (!req) begin
      ack    <= 1'b0;
      acc_ph <= 1'b0;
    end
    else if (!ack) begin
      if (!acc_ph) begin
        acc_ph          <= 1'b1;
        acc_buf_blocked <= st_busy;
      end
      else begin
        ack <= 1'b1;
        if (req_we)                              rdata <= '0;
        else if (is_reg)                         rdata <= reg_rdata;
        else if (is_in_buf  && !acc_buf_blocked) rdata <= in_rdata;
        else if (is_out_buf && !acc_buf_blocked) rdata <= out_rdata;
        else                                     rdata <= '0;
      end
    end
  end

endmodule: engine_core
