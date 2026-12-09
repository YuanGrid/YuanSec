`timescale 1ns / 1ps
module pkt_gen #(
  parameter  MIN_PKT_LEN   = 64,
  parameter  MAX_PKT_LEN   = 1518,
  parameter  USE_PHYS_FUNC = 1,
  parameter  NUM_PHYS_FUNC = 1,
  parameter  NUM_CMAC_PORT = 1
) (
  input                          s_axil_awvalid,
  input                   [31:0] s_axil_awaddr,
  output                         s_axil_awready,
  input                          s_axil_wvalid,
  input                   [31:0] s_axil_wdata,
  output                         s_axil_wready,
  output                         s_axil_bvalid,
  output                   [1:0] s_axil_bresp,
  input                          s_axil_bready,
  input                          s_axil_arvalid,
  input                   [31:0] s_axil_araddr,
  output                         s_axil_arready,
  output                         s_axil_rvalid,
  output                  [31:0] s_axil_rdata,
  output                   [1:0] s_axil_rresp,
  input                          s_axil_rready,

  input                   [63:0] time_stamp,


  output     [NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tvalid,
  output [512*NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tdata,
  output  [64*NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tkeep,
  output     [NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tlast,
  output  [16*NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tuser_size,
  output  [16*NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tuser_src,
  output  [16*NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tuser_dst,
  input      [NUM_CMAC_PORT-1:0] m_axis_pkt_tx_tready,
  
  output [10:0]                  m_axis_pkt_tx_tuser_len,
  output                         m_axis_pkt_tx_tuser_sop,
  output [15:0]                  m_axis_pkt_tx_tuser_id,
  output                         m_axis_pkt_tx_tuser_stamp_en,

  input                          box_rstn,
  output                         box_rst_done,

  input                          axil_aclk,
  input                          axis_aclk
);
  localparam BOX0_BASE = 24'h100000;
  localparam LOCALADDR_WIDTH = 24;
  localparam STREAM_SEND_START_ADDR_0           = 24'h100000 - BOX0_BASE,
             STREAM_SEND_STOPC_ADDR_0           = 24'h100004 - BOX0_BASE, // stop condition : 15:0 TIME(in S),31:16 PACKETS
             STREAM_SEND_STAS_ID_ADDR           = 24'h100008 - BOX0_BASE,
             STREAM_SEND_STAS_PKTS_LOW_ADDR     = 24'h10000c - BOX0_BASE,
             STREAM_SEND_STAS_PKTS_HIGH_ADDR    = 24'h100010 - BOX0_BASE,
             STREAM_SEND_STAS_BYTES_LOW_ADDR    = 24'h100014 - BOX0_BASE,
             STREAM_SEND_STAS_BYTES_HIGH_ADDR   = 24'h100018 - BOX0_BASE,
             STREAM_SEND_STAS_BPS_LOW_ADDR      = 24'h10001c - BOX0_BASE,
             STREAM_SEND_STAS_BPS_HIGH_ADDR     = 24'h100020 - BOX0_BASE,
             STREAM_SEND_STAS_PPS_LOW_ADDR      = 24'h100024 - BOX0_BASE,
             STREAM_SEND_STAS_PPS_HIGH_ADDR     = 24'h100028 - BOX0_BASE,
             STREAM_SEND_STAS_START_LOW_ADDR    = 24'h10002c - BOX0_BASE,
             STREAM_SEND_STAS_START_HIGH_ADDR   = 24'h100030 - BOX0_BASE,
             STREAM_SEND_STAS_STOP_LOW_ADDR     = 24'h100034 - BOX0_BASE,
             STREAM_SEND_STAS_STOP_HIGH_ADDR    = 24'h100038 - BOX0_BASE,

             STREAM_SEND_STOP_LEN_L_ADDR        = 24'h100050 - BOX0_BASE,
             STREAM_SEND_STOP_LEN_H_ADDR        = 24'h100054 - BOX0_BASE,
             STREAM_SEND_STOP_TIME_L_ADDR      = 24'h100058 - BOX0_BASE,
             STREAM_SEND_STOP_TIME_H_ADDR      = 24'h10005c - BOX0_BASE,
             
             PKT_SEND_GAP_ADDR                  = 24'h100100 - BOX0_BASE, // deprecd
             PKT_SET_LENGTH_ADDR                = 24'h100104 - BOX0_BASE, // 31..16 : HEADER LEN 15..0: PKT_LEN?
             PKT_SEND_GAPA_ADDR                 = 24'h100108 - BOX0_BASE, // 31..16 : GAPA NUM 15:0 : GAPA
             PKT_SEND_GAPB_ADDR                 = 24'h10010c - BOX0_BASE, // 31..16 : GAPB NUM 15:0 : GAPB

             // Registers for dynamic Five-Tubles generation
             PKT_DYN_SIP_START_ADDR             = 24'h100110 - BOX0_BASE, 
             PKT_DYN_SIP_END_ADDR               = 24'h100114 - BOX0_BASE,
             PKT_DYN_SIP_EN_ADDR                = 24'h100118 - BOX0_BASE,
             PKT_DYN_DIP_START_ADDR             = 24'h10011C - BOX0_BASE, 
             PKT_DYN_DIP_END_ADDR               = 24'h100120 - BOX0_BASE,
             PKT_DYN_DIP_EN_ADDR                = 24'h100124 - BOX0_BASE,
             PKT_DYN_SPORT_START_ADDR           = 24'h100128 - BOX0_BASE,
             PKT_DYN_SPORT_END_ADDR             = 24'h10012C - BOX0_BASE,
             PKT_DYN_SPORT_EN_ADDR              = 24'h100130 - BOX0_BASE,
             PKT_DYN_DPORT_START_ADDR           = 24'h100134 - BOX0_BASE,
             PKT_DYN_DPORT_END_ADDR             = 24'h100138 - BOX0_BASE,
             PKT_DYN_DPORT_EN_ADDR              = 24'h10013C - BOX0_BASE,
             
             
                          
             STREAM_INFO_RAM_BASE0              = 24'h110000 - BOX0_BASE,
             PKT_CTRL_RAM_BASE0                 = 24'h120000 - BOX0_BASE,
             PKT_TEMPLATE_RAM_BASE0             = 24'h140000 - BOX0_BASE,
             
             STREAM_INFO_ITEM0                  = 24'h11002c - BOX0_BASE, 
             STREAM_INFO_WRITE0                 = 24'h110030 - BOX0_BASE,
             STREAM_INFO_WDONE0                 = 24'h110034 - BOX0_BASE,

             PKT_CTRL_ITEM0                     = 24'h110038 - BOX0_BASE, 
             PKT_CTRL_WRITE0                    = 24'h11003c - BOX0_BASE,
             PKT_CTRL_WDONE0                    = 24'h110040 - BOX0_BASE,

             PKT_TEMPLATE_ITEM0                 = 24'h110044 - BOX0_BASE, 
             PKT_TEMPLATE_WRITE0                = 24'h110048 - BOX0_BASE,
             PKT_TEMPLATE_WDONE0                = 24'h11004c - BOX0_BASE;
             

  (*mark_debug = "true"*)wire                      reg_en;
  (*mark_debug = "true"*)wire                      reg_we;
  (*mark_debug = "true"*)wire [LOCALADDR_WIDTH-1:0]reg_addr;
  (*mark_debug = "true"*)wire               [31:0] reg_din;
  (*mark_debug = "true"*)reg                [31:0] reg_dout;
  
  wire [9:0]    stream_info_ram_raddr0;
  wire [9:0]    pkt_ctrl_ram_raddr0;
  wire [10:0]   pkt_template_ram_raddr0;  
  wire [9:0]    pkt_templatelen_ram_raddr0;
  
  wire          internal_box_rstn;
  wire          axil_rstn;
  
  (* mark_debug="true" *)reg  [1:0]    pkt_send_stop_rst; 
  (* mark_debug="true" *)wire          pkt_send_stop_rst_axis_aclk;  // from pkt_send ,sending stopped caused by packets limited
  
  (* mark_debug="true" *) wire s_ena;
  (* mark_debug="true" *) wire us_ena,ms_ena;
  
  wire [31:0]  sending_status;
  
  generic_reset #(
    .NUM_INPUT_CLK  (1),
    .RESET_DURATION (100)
  ) reset_inst (
    .mod_rstn     (box_rstn),
    .mod_rst_done (box_rst_done),
    .clk          (axil_aclk),
    .rstn         (internal_box_rstn)
  );
  
  assign axil_rstn = internal_box_rstn;
  
  always@(posedge axil_aclk)
  begin
    if(!axil_rstn)
        pkt_send_stop_rst <= 2'b00;
    else
        pkt_send_stop_rst <= {pkt_send_stop_rst[0],pkt_send_stop_rst_axis_aclk};
  end
  
  axi_lite_register #(
    .CLOCKING_MODE ("common_clock"),
    .ADDR_W        (24),
    .DATA_W        (32)
  ) axil_reg_inst (
    .s_axil_awvalid (s_axil_awvalid),
    .s_axil_awaddr  (s_axil_awaddr),
    .s_axil_awready (s_axil_awready),
    .s_axil_wvalid  (s_axil_wvalid),
    .s_axil_wdata   (s_axil_wdata),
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

    .reg_en         (reg_en),
    .reg_we         (reg_we),
    .reg_addr       (reg_addr),
    .reg_din        (reg_din),
    .reg_dout       (reg_dout),

    .axil_aclk      (axil_aclk),
    .axil_aresetn   (axil_rstn),
    .reg_clk        (axil_aclk),
    .reg_rstn       (axil_rstn)
  );
  
  
    localparam NUMS_OF_STREAM = 1;
    reg [63:0] tx_send_start_time;
    reg [63:0] tx_send_stop_time;
    (* mark_debug="true" *) reg [63:0] tx_pkt_stream_cnt[1:NUMS_OF_STREAM];
    (* mark_debug="true" *) reg [63:0] tx_bytes_stream_cnt[1:NUMS_OF_STREAM];
    (* mark_debug="true" *) reg [63:0] tx_bps_stream_cnt[1:NUMS_OF_STREAM];
    (* mark_debug="true" *) reg [63:0] tx_pps_stream_cnt[1:NUMS_OF_STREAM];
    (* mark_debug="true" *) reg [63:0] tx_pkt_stream_stas; 
    (* mark_debug="true" *) reg [63:0] tx_bytes_stream_stas;
    (* mark_debug="true" *) reg [63:0] tx_bps_stream_stas; 
    (* mark_debug="true" *) reg [63:0] tx_pps_stream_stas;
    (* mark_debug="true" *) reg        tx_stream_stas_rst;
    
    (* mark_debug="true" *) reg [63:0] tx_bps_stream_reg;
    (* mark_debug="true" *) reg [63:0] tx_pps_stream_reg;
    
    (* mark_debug="true" *)reg [15:0]  num_gap_a;
    (* mark_debug="true" *)reg [15:0]  gap_a;
    (* mark_debug="true" *)reg [15:0]  num_gap_b;
    (* mark_debug="true" *)reg [15:0]  gap_b;

    reg [31:0]   dyn_sip_start;
    reg [31:0]   dyn_sip_end;
    reg [15:0]   dyn_sip_step;
    reg          dyn_sip_en;
    reg [31:0]   dyn_dip_start;
    reg [31:0]   dyn_dip_end;
    reg [15:0]   dyn_dip_step;
    reg          dyn_dip_en;
    reg [15:0]   dyn_sport_start;
    reg [15:0]   dyn_sport_end;
    reg [15:0]   dyn_sport_step;
    reg          dyn_sport_en;
    reg [15:0]   dyn_dport_start;
    reg [15:0]   dyn_dport_end;
    reg [15:0]   dyn_dport_step;
    reg          dyn_dport_en;


    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == PKT_DYN_SIP_START_ADDR)
            dyn_sip_start <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_SIP_END_ADDR)
            dyn_sip_end <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_SIP_EN_ADDR)
            {dyn_sip_step,dyn_sip_en} <= {reg_din[31:16],reg_din[0]};
        if(!axil_rstn) 
        begin
            dyn_sip_start <= 32'd0;
            dyn_sip_end <= 32'd0;
            dyn_sip_step <= 16'd0;
            dyn_sip_en <= 1'b0;
        end
    end

    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == PKT_DYN_DIP_START_ADDR)
            dyn_dip_start <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_DIP_END_ADDR)
            dyn_dip_end <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_DIP_EN_ADDR)
            {dyn_dip_step,dyn_dip_en} <= {reg_din[31:16],reg_din[0]};
        if(!axil_rstn) 
        begin
            dyn_dip_start <= 32'd0;
            dyn_dip_end <= 32'd0;
            dyn_dip_step <= 32'd0;
            dyn_dip_en <= 1'b0;
        end
    end

    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == PKT_DYN_SPORT_START_ADDR)
            dyn_sport_start <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_SPORT_END_ADDR)
            dyn_sport_end <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_SPORT_EN_ADDR)
            {dyn_sport_step,dyn_sport_en} <= {reg_din[31:16],reg_din[0]};
        if(!axil_rstn) 
        begin
            dyn_sport_start <= 32'd0;
            dyn_sport_end <= 32'd0;
            dyn_sport_step <= 16'd0;
            dyn_sport_en <= 1'b0;
        end
    end

    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == PKT_DYN_DPORT_START_ADDR)
            dyn_dport_start <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_DPORT_END_ADDR)
            dyn_dport_end <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_DYN_DPORT_EN_ADDR)
            {dyn_dport_step,dyn_dport_en} <= {reg_din[31:16],reg_din[0]};
        if(!axil_rstn) 
        begin
            dyn_dport_start <= 32'd0;
            dyn_dport_end <= 32'd0;
            dyn_dport_step <= 16'd0;
            dyn_dport_en <= 1'b0;
        end
    end
  
    (* mark_debug="true" *)reg [31:0] stream_start_stop_reg;
    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == STREAM_SEND_START_ADDR_0)
            stream_start_stop_reg <= reg_din;
        if(!axil_rstn) 
            stream_start_stop_reg <= 32'd0;
        if(pkt_send_stop_rst[1]) 
            stream_start_stop_reg <= 32'd0;
    end
    
    reg [31:0] stream_stopc_reg;
    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == STREAM_SEND_STOPC_ADDR_0)
            stream_stopc_reg <= reg_din;
        if(!axil_rstn) 
            stream_stopc_reg <= 32'd0;
    end
    
    reg [63:0] stream_stop_len_reg;
    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == STREAM_SEND_STOP_LEN_L_ADDR)
            stream_stop_len_reg[31:0] <= reg_din;
        if(reg_we & reg_en & reg_addr == STREAM_SEND_STOP_LEN_H_ADDR)
            stream_stop_len_reg[63:32] <= reg_din;
        if(!axil_rstn) 
            stream_stop_len_reg[63:0] <= 64'd0;
    end

    reg [63:0] stream_stop_time_reg;
    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == STREAM_SEND_STOP_TIME_L_ADDR)
            stream_stop_time_reg[31:0] <= reg_din;
        if(reg_we & reg_en & reg_addr == STREAM_SEND_STOP_TIME_H_ADDR)
            stream_stop_time_reg[63:32] <= reg_din;
        if(!axil_rstn) 
            stream_stop_time_reg[63:0] <= 64'd0;
    end
    
     
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) 
            reg_dout <= 32'd0;
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_START_ADDR_0)
           reg_dout <= sending_status; 
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STOPC_ADDR_0) 
           reg_dout <= stream_stopc_reg;
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_PKTS_LOW_ADDR) 
           reg_dout <= tx_pkt_stream_stas[31:0];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_PKTS_HIGH_ADDR) 
           reg_dout <= tx_pkt_stream_stas[63:32];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_BYTES_LOW_ADDR) 
           reg_dout <= tx_bytes_stream_stas[31:0];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_BYTES_HIGH_ADDR) 
           reg_dout <= tx_bytes_stream_stas[63:32];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_BPS_LOW_ADDR) 
           reg_dout <= tx_bps_stream_stas[31:0];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_BPS_HIGH_ADDR) 
           reg_dout <= tx_bps_stream_stas[63:32];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_PPS_LOW_ADDR) 
           reg_dout <= tx_pps_stream_stas[31:0];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_PPS_HIGH_ADDR) 
           reg_dout <= tx_pps_stream_stas[63:32];
        else if(~reg_we & reg_en & reg_addr == PKT_SEND_GAPA_ADDR)  // could be remove
           reg_dout <= {num_gap_a,gap_a};
        else if(~reg_we & reg_en & reg_addr == PKT_SEND_GAPB_ADDR)  // could be remove
           reg_dout <= {num_gap_b,gap_b};
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_SIP_START_ADDR) // could be remove
           reg_dout <= dyn_sip_start;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_SIP_END_ADDR) // could be remove
            reg_dout <= dyn_sip_end;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_SIP_EN_ADDR) // could be remove
            reg_dout <= {dyn_sip_step,15'd0,dyn_sip_en};
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_DIP_START_ADDR) // could be remove
            reg_dout <= dyn_dip_start;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_DIP_END_ADDR) // could be remove
            reg_dout <= dyn_dip_end;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_DIP_EN_ADDR) // could be remove
            reg_dout <= {dyn_dip_step,15'd0,dyn_dip_en};
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_SPORT_START_ADDR) // could be remove
            reg_dout <= dyn_sport_start;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_SPORT_END_ADDR) // could be remove
            reg_dout <= dyn_sport_end;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_SPORT_EN_ADDR) // could be remove
            reg_dout <= {dyn_sport_step,15'd0,dyn_sport_en};
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_DPORT_START_ADDR) // could be remove
            reg_dout <= dyn_dport_start;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_DPORT_END_ADDR) // could be remove
            reg_dout <= dyn_dport_end;
        else if(~reg_we & reg_en & reg_addr == PKT_DYN_DPORT_EN_ADDR) // could be remove
            reg_dout <= {dyn_dport_step,15'd0,dyn_dport_en};
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STOP_TIME_L_ADDR) // could be remove
            reg_dout <= stream_stop_time_reg[31:0];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STOP_TIME_H_ADDR) // could be remove
            reg_dout <= stream_stop_time_reg[63:32];
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_START_LOW_ADDR) // time stampt for start
            reg_dout <= tx_send_start_time[31:0]; 
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_START_HIGH_ADDR)
            reg_dout <= tx_send_start_time[63:32]; 
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_STOP_LOW_ADDR) // time stamp for stop
            reg_dout <= tx_send_stop_time[31:0]; 
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_STOP_HIGH_ADDR)
            reg_dout <= tx_send_stop_time[63:32]; 
        else if(~reg_we & reg_en & reg_addr == STREAM_SEND_STAS_ID_ADDR) 
            reg_dout <= stream_start_stop_reg[31:0];
        else 
            reg_dout <= 32'hdeadbeef;
        
    end
           
    reg [9:0]       stream_info_ram_addr0;
    reg [9:0]       stream_info_ram_count0; // item amount
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) begin
            stream_info_ram_addr0 <= 10'd0;
            stream_info_ram_count0 <= 10'd0;
        end else if(reg_we & reg_en & reg_addr == STREAM_INFO_ITEM0)begin
            stream_info_ram_addr0 <= reg_din[9:0];
            stream_info_ram_count0<= 10'd0;
        end else if(reg_we & reg_en & reg_addr == STREAM_INFO_WRITE0) begin
            stream_info_ram_addr0 <= stream_info_ram_addr0 + 1'b1;
            stream_info_ram_count0<= stream_info_ram_count0+ 1'b1;
        end else if(reg_we & reg_en & reg_addr == STREAM_INFO_WDONE0)
            stream_info_ram_addr0 <= 10'd0;
    end
    
    (* mark_debug="true" *)reg [31:0] interval; // for test only,real gap must set by change-table
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) begin
            interval <= 32'd0;
        end else if(reg_we & reg_en & reg_addr == PKT_SEND_GAP_ADDR)
            interval <= reg_din;
    end
    

    
    always@(posedge axil_aclk)
    begin
        if(reg_we & reg_en & reg_addr == PKT_SEND_GAPA_ADDR)
            {num_gap_a,gap_a} <= reg_din;
        if(reg_we & reg_en & reg_addr == PKT_SEND_GAPB_ADDR)
            {num_gap_b,gap_b} <= reg_din;
        if(!axil_rstn) begin
            {num_gap_a,gap_a} <= 32'd0;
            {num_gap_b,gap_b} <= 32'd0;
        end
    end
    
    
    
    (* mark_debug="true" *)reg  [15:0] pkt_header_len; // channel 0 header len
    (* mark_debug="true" *)reg  [15:0] pkt_length;     // channel 0 pkt len(total?)
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) begin
            {pkt_header_len,pkt_length} <= 32'd0;
        end else if(reg_we & reg_en & reg_addr == PKT_SET_LENGTH_ADDR)
            {pkt_header_len,pkt_length} <= reg_din;
    end
    
    wire [31:0] ramq_si_0;
    wire [31:0] ramq_ctrl_0;
    wire [31:0] ramq_templ_0;
    wire [31:0] ramq_len_0;
    (*mark_debug="true"*)wire stream_info_ram_we = reg_addr == STREAM_INFO_WRITE0 && reg_we && reg_en;
    
    blk_mem_32x1024tdp stream_info_ram0 (
        .clka(axil_aclk),    // input wire clka
        .ena(reg_en),      // input wire ena
        .wea(stream_info_ram_we),      // input wire [0 : 0] wea
        .addra(stream_info_ram_addr0),  // input wire [9 : 0] addra
        .dina(reg_din),    // input wire [31 : 0] dina
        .douta(ramq_si_0),  // output wire [31 : 0] douta
        .clkb(axis_aclk),    // input wire clkb
        .enb(1'b1),      // input wire enb
        .web(1'b0),      // input wire [0 : 0] web
        .addrb(),  // input wire [9 : 0] addrb
        .dinb(stream_info_ram_raddr0),    // input wire [31 : 0] dinb
        .doutb(stream_info_ram_d0)  // output wire [31 : 0] doutb
    );
    
    (*mark_debug="true"*)reg [12:0] pkt_ctrl_ram_addr0;
    reg [13:0] pkt_ctrl_ram_count0; // item amount
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) begin
            pkt_ctrl_ram_addr0 <= 13'd0;
            pkt_ctrl_ram_count0 <= 14'd0;
        end else if(reg_we & reg_en & reg_addr == PKT_CTRL_ITEM0)begin
            pkt_ctrl_ram_addr0 <= reg_din[12:0];
            pkt_ctrl_ram_count0<= 14'd0;
        end else if(reg_we & reg_en & reg_addr == PKT_CTRL_WRITE0) begin
            pkt_ctrl_ram_addr0 <= pkt_ctrl_ram_addr0 + 1'b1;
            pkt_ctrl_ram_count0<= pkt_ctrl_ram_count0+ 1'b1;
        end else if(reg_we & reg_en & reg_addr == PKT_CTRL_WDONE0)
            pkt_ctrl_ram_addr0 <= 13'd0;
    end
    
    (*mark_debug="true"*)wire pkt_ctrl_ram_we = reg_addr == PKT_CTRL_WRITE0 && reg_we && reg_en;
    
    blk_mem_256x1024tdp pkt_ctrl_ram0 (
        .clka(axil_aclk),    // input wire clka
        .ena(reg_en),      // input wire ena
        .wea(pkt_ctrl_ram_we),      // input wire [0 : 0] wea
        .addra(pkt_ctrl_ram_addr0),  // input wire [12 : 0] addra
        .dina(reg_din),    // input wire [31 : 0] dina
        .douta(ramq_ctrl_0),  // output wire [31 : 0] douta
        .clkb(axis_aclk),    // input wire clkb
        .enb(1'b1),      // input wire enb
        .web(1'b0),      // input wire [0 : 0] web
        .addrb(pkt_ctrl_ram_raddr0),  // input wire [9 : 0] addrb
        .dinb(),    // input wire [255 : 0] dinb
        .doutb(pkt_ctrl_ram_d0)  // output wire [255 : 0] doutb
    );
    
    (*mark_debug="true"*)reg [14:0] pkt_template_ram_addr0;
    reg [9:0] pkt_template_item0;
    reg [7:0]  pkt_template_item_len0; // words in item
    (*mark_debug="true"*)reg          stream_cfg_done;
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) begin
            pkt_template_ram_addr0 <= 15'd0;
            pkt_template_item_len0 <= 8'd0;
            pkt_template_item0  <= 10'd0;
            stream_cfg_done <= 1'b0; //TODO : in future
        end else if(reg_we & reg_en & reg_addr == PKT_TEMPLATE_ITEM0)begin
            pkt_template_ram_addr0 <= reg_din[9:0] << 5;
            pkt_template_item_len0<= 8'd0;
            pkt_template_item0<= reg_din[9:0];
        end else if(reg_we & reg_en & reg_addr == PKT_TEMPLATE_WRITE0) begin
            pkt_template_ram_addr0 <= pkt_template_ram_addr0 + 1'b1;
            pkt_template_item_len0<= pkt_template_item_len0+ 1'b1;
        end else if(reg_we & reg_en & reg_addr == PKT_TEMPLATE_WDONE0) begin
            pkt_template_ram_addr0 <= 15'd0;
            stream_cfg_done <= reg_din[0];
        end
    end
    
    (*mark_debug="true"*)wire pkt_template_ram_we = reg_addr == PKT_TEMPLATE_WRITE0 && reg_we && reg_en;
    wire [511:0] pkt_template_ram_q0;
    
    blk_mem_512x2048tdp pkt_template_ram0 (
        .clka(axil_aclk),    // input wire clka
        .ena(reg_en),      // input wire ena
        .wea(pkt_template_ram_we),      // input wire [0 : 0] wea
        .addra(pkt_template_ram_addr0),  // input wire [14 : 0] addra
        .dina(reg_din),    // input wire [31 : 0] dina
        .douta(ramq_templ_0),  // output wire [31 : 0] douta
        .clkb(axis_aclk),    // input wire clkb
        .enb(1'b1),      // input wire enb
        .web(1'b0),      // input wire [0 : 0] web
        .addrb(pkt_template_ram_raddr0),  // input wire [10 : 0] addrb
        .dinb(),    // input wire [511 : 0] dinb
        .doutb(pkt_template_ram_q0)  // output wire [511 : 0] doutb
    );
    
    wire pkt_templatelen_ram_we = reg_addr == PKT_TEMPLATE_WDONE0 && reg_we && reg_en;
    
    blk_mem_32x1024tdp pkt_template_len_ram0 (
        .clka(axil_aclk),    // input wire clka
        .ena(reg_en),      // input wire ena
        .wea(pkt_templatelen_ram_we),      // input wire [0 : 0] wea
        .addra(pkt_template_item0),  // input wire [9 : 0] addra
        .dina(pkt_template_item_len0),    // input wire [31 : 0] dina
        .douta(ramq_len_0),  // output wire [31 : 0] douta
        .clkb(axis_aclk),    // input wire clkb
        .enb(1'b1),      // input wire enb
        .web(1'b0),      // input wire [0 : 0] web
        .addrb(pkt_templatelen_ram_raddr0),  // input wire [9 : 0] addrb
        .dinb(),    // input wire [31 : 0] dinb
        .doutb()  // output wire [31 : 0] doutb
    );
    
    reg [10:0]  pkt_len_a; // pkt length in Bytes;
    reg [10:0]  pkt_len_b; // pkt length in Bytes;
    reg         pkt_ch_sel;
    reg [1:0]   pkt_ch_valid;
    reg [4:0]   pkt_ram_addr;
    
    wire [511:0] pkt_tem_data= pkt_template_ram_q0;
    wire [10:0]  pkt_tem_rdptr;
    
    assign pkt_template_ram_raddr0 =pkt_tem_rdptr[10:0];
    
    wire [255:0] pkt_trans_data;
    wire [10:0]  pkt_trans_rdptr;
    
    wire [511:0] pkt_ram_q;
    (*mark_debug="true"*)wire [6:0]   pkt_ram_rdptr;
    (*mark_debug="true"*)wire [6:0]   pkt_ram_wrptr;
    (*mark_debug="true"*)wire [10:0]  pkt_lena;
    (*mark_debug="true"*)wire [10:0]  pkt_lenb;
    
    
    (*mark_debug="true"*)wire         start_send = stream_start_stop_reg[0];
    
    pkt_gen_ch  u_pkt_gen_ch (
        .clk                     ( axis_aclk                      ), //IN
        .rst_n                   ( axil_rstn                    ), //In
        
        .pkt_tem_data            ( pkt_tem_data     [511:0] ), //In
        .pkt_tem_rdptr           ( pkt_tem_rdptr    [10:0]  ), //Out
        
        .pkt_trans_rdptr         ( pkt_trans_rdptr  [10:0]  ), //Out
        .pkt_trans_data          ( pkt_trans_data   [255:0] ), //In
        
        .pkt_send_rdptr          ( pkt_ram_rdptr   [6:0]   ),  //IN
        .pkt_send_wrptr          ( pkt_ram_wrptr   [6:0]   ),  //Out
        .pkt_send_data           ( pkt_ram_q    [511:0] ),     //Out
        .pkt_lena                ( pkt_lena         [10:0]  ), //Out
        .pkt_lenb                ( pkt_lenb         [10:0]  ), //Out

        .dyn_sip_start          ( dyn_sip_start     ),
        .dyn_sip_end            ( dyn_sip_end       ),
        .dyn_sip_step           ( dyn_sip_step      ),
        .dyn_sip_en             ( dyn_sip_en        ),
        .dyn_dip_start          ( dyn_dip_start     ),
        .dyn_dip_end            ( dyn_dip_end       ),
        .dyn_dip_step           ( dyn_dip_step      ),
        .dyn_dip_en             ( dyn_dip_en        ),
        .dyn_sport_start        ( dyn_sport_start   ),
        .dyn_sport_end          ( dyn_sport_end     ),
        .dyn_sport_step         ( dyn_sport_step    ),
        .dyn_sport_en           ( dyn_sport_en      ),
        .dyn_dport_start        ( dyn_dport_start   ),
        .dyn_dport_end          ( dyn_dport_end     ),
        .dyn_dport_step         ( dyn_dport_step    ),
        .dyn_dport_en           ( dyn_dport_en      ),
        
        .pkt_length              ( pkt_length),
        .pkt_header_length        ( pkt_header_len),
    
        .stream_cfg_done         ( stream_cfg_done          ), //In
        .start_send              (                )  //In
    );
    
    (* mark_debug="true" *) wire [511:0] axis_ch_tdata;
    (* mark_debug="true" *) wire [63:0]  axis_ch_tkeep;
    (* mark_debug="true" *) wire [10:0]  axis_ch_tuser;
    (* mark_debug="true" *) wire         axis_ch_tvalid;
    (* mark_debug="true" *) wire         axis_ch_tlast;
    (* mark_debug="true" *) wire         axis_ch_tready;
    (* mark_debug="true" *) wire [10:0]  axis_ch_tuser_len;
    (* mark_debug="true" *) wire [15:0]  axis_ch_tuser_id;
    (* mark_debug="true" *) wire         axis_ch_tuser_sop;
    (* mark_debug="true" *) wire         axis_ch_tuser_stamp_en;
    
    
    wire [63:0]  max_packet_count = stream_stop_len_reg;
    wire [63:0]  max_send_time    = stream_stop_time_reg;
  
    
    pkt_send_ch_dbuf  u_pkt_send_ch_dbuf (
        .axis_clk                ( axis_aclk               ),
        .rst_n                   ( axil_rstn                  ),
        .m_axis_tready           ( axis_ch_tready         ),
        .pkt_ram_wrptr           ( pkt_ram_wrptr  [6:0]   ),
        .pkt_ram_q               ( pkt_ram_q      [511:0] ),
        .pkt_lena                 ( pkt_lena      [10:0]  ),
        .pkt_lenb                 ( pkt_lenb      [10:0]  ),
        .start_send              ( start_send             ),
        
        .interval_a              ( interval),
        .interval_b              ( interval),
        
        .num_gap_a               ( num_gap_a            ),
        .gap_a                   ( gap_a                ),
        .num_gap_b               ( num_gap_b            ),
        .gap_b                   ( gap_b                ),
        
        .max_packet_count        ( max_packet_count       ),
        .max_send_time           ( max_send_time      ),
        .pkt_send_stop_rst       ( pkt_send_stop_rst_axis_aclk ),
        .sending_status          ( sending_status         ),

        .m_axis_tdata            ( axis_ch_tdata   [511:0] ),
        .m_axis_tkeep            ( axis_ch_tkeep   [63:0]  ),
        .m_axis_tuser            ( axis_ch_tuser   [10:0]  ),
        .m_axis_tvalid           ( axis_ch_tvalid          ),
        .m_axis_tlast            ( axis_ch_tlast           ),
        .pkt_ram_rdptr           ( pkt_ram_rdptr  [6:0]   ),
        .m_axis_tuser_len        ( axis_ch_tuser_len ),
        .m_axis_tuser_sop        ( axis_ch_tuser_sop ),
        .m_axis_tuser_id         ( axis_ch_tuser_id ),
        .m_axis_tuser_stamp_en   ( axis_ch_tuser_stamp_en)
    );
    
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) begin
            tx_pkt_stream_stas   <= 64'd0;
            tx_bytes_stream_stas <= 64'd0;
            tx_bps_stream_stas   <= 64'd0;
            tx_pps_stream_stas   <= 64'd0;   
        end else if(reg_we & reg_en & reg_addr == STREAM_SEND_STAS_ID_ADDR) begin
            if(reg_din[16] == 1'b1 && (reg_din[15:0] == 16'd1 ||  reg_din[15:0] == 16'd0)) begin
                tx_pkt_stream_stas <= 64'd0;
                tx_bytes_stream_stas <= 64'd0;
                tx_bps_stream_stas   <= 64'd0;
                tx_pps_stream_stas   <= 64'd0;  
            end else if(reg_din[10:0] == 11'd1) begin
                tx_pkt_stream_stas   <= tx_pkt_stream_cnt[1];
                tx_bytes_stream_stas <= tx_bytes_stream_cnt[1];
                tx_bps_stream_stas   <= tx_bps_stream_reg;
                tx_pps_stream_stas   <= tx_pps_stream_reg;  
            end 
        end
    end

    //  clear Current Stream Stats
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) 
            tx_stream_stas_rst <= 1'b0;
        else begin
            tx_stream_stas_rst <= 1'b0;
            if( reg_we & reg_en & (reg_addr == STREAM_SEND_STAS_ID_ADDR) & reg_din[16] & (reg_din[15:0] == 16'd1 || reg_din[15:0] == 16'd0))
                tx_stream_stas_rst <= 1'b1;
        end
    end

    function automatic [6:0] keep2len;
        input [63:0] axis_keep;
        
        begin : myblock
            integer i;
            integer  sum = 0;
            for( i=0;i<=63;i=i+1)
                if(axis_keep[i])
                    sum = sum + 1;
            keep2len = sum;
        end
    endfunction

    // 2026-12-05: 每拍字节数先打一拍再累加, 满足 250MHz 时序 (Vivado 2026.2)。最大 64+24=88, 7 位够用
    reg [6:0] tx_beat_len_d = 7'd0;
    always@(posedge axis_aclk)
    begin
        if(!axil_rstn)
            tx_beat_len_d <= 7'd0;
        else if(axis_ch_tvalid & axis_ch_tready)
            tx_beat_len_d <= keep2len(axis_ch_tkeep) + (axis_ch_tlast ? 7'd24 : 7'd0);
        else
            tx_beat_len_d <= 7'd0;
    end

    always@(posedge axis_aclk)
    begin
        if(axis_ch_tvalid & axis_ch_tlast & axis_ch_tready)
            tx_pkt_stream_cnt[1] <= tx_pkt_stream_cnt[1] + 1;
    
        tx_bytes_stream_cnt[1] <= tx_bytes_stream_cnt[1] + tx_beat_len_d;
        if(tx_stream_stas_rst) begin
            tx_pkt_stream_cnt[1]   <= 64'd0;
            tx_bytes_stream_cnt[1] <= 'd0;
        end
    
        if(!axil_rstn)begin
            tx_pkt_stream_cnt[1]   <= 64'd0;
            tx_bytes_stream_cnt[1] <= 'd0;
        end
    
    end
    
    always@(posedge axis_aclk)
    begin
        if(axis_ch_tvalid & axis_ch_tlast & axis_ch_tready)
            tx_pps_stream_cnt[1] <= tx_pps_stream_cnt[1] + 1;
    
        tx_bps_stream_cnt[1] <= tx_bps_stream_cnt[1] + tx_beat_len_d;
        if(s_ena) begin
            tx_pps_stream_cnt[1] <= 64'd0;
            tx_bps_stream_cnt[1] <= 64'd0;
            tx_pps_stream_reg    <= tx_pps_stream_cnt[1];
            tx_bps_stream_reg    <= tx_bps_stream_cnt[1] <<3;
        end
    
        if(!axil_rstn)begin
            tx_pps_stream_cnt[1] <= 64'd0;
            tx_bps_stream_cnt[1] <= 64'd0;
            tx_pps_stream_reg    <= 64'd0;
            tx_bps_stream_reg    <= 64'd0;
        end
    
    end


    reg sending_d1,sending_d2;
    always@(posedge axis_aclk)
    begin
        sending_d1 <= sending_status[0];
        sending_d2 <= sending_d1;
        if(!axil_rstn) begin
            sending_d1 <= 1'b0;
            sending_d2 <= 1'b0;
        end
    end
    always@(posedge axis_aclk)
    begin
        if(!axil_rstn) begin
            tx_send_start_time <= 64'd0;
            tx_send_stop_time <= 64'd0;
        end else if(~sending_d2 & sending_d1) begin
            tx_send_start_time <= time_stamp;
        end else if(sending_d2 & ~sending_d1) begin
            tx_send_stop_time <= time_stamp;
        end
    end


    assign m_axis_pkt_tx_tvalid[0:0] = axis_ch_tvalid;
    assign m_axis_pkt_tx_tdata[511:0]= axis_ch_tdata;
    assign m_axis_pkt_tx_tkeep[63:0] = axis_ch_tkeep;
    assign m_axis_pkt_tx_tlast[0:0]  = axis_ch_tlast;
    assign m_axis_pkt_tx_tuser_size[15:0] = 16'd0;
    assign m_axis_pkt_tx_tuser_src[15:0]  = 16'd0;
    assign m_axis_pkt_tx_tuser_dst[15:0]  = 16'd0;
    assign m_axis_pkt_tx_tuser_len[10:0]  = axis_ch_tuser_len;
    assign m_axis_pkt_tx_tuser_id[15:0]   = axis_ch_tuser_id;
    assign m_axis_pkt_tx_tuser_sop        = axis_ch_tuser_sop;
    assign m_axis_pkt_tx_tuser_stamp_en   = axis_ch_tuser_stamp_en;
    
    
    assign axis_ch_tready = m_axis_pkt_tx_tready[0:0]; 
    
    
    clkena_gen clkena_gen_inst(
        .clk(axis_aclk),
        .rst_n(axil_rstn),
        .us_ena(us_ena),
        .ms_ena(ms_ena),
        .s_ena(s_ena)
    );
    

endmodule: pkt_gen
