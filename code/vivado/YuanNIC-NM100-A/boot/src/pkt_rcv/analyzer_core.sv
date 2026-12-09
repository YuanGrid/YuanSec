// *************************************************************************
//
// Copyright 2020 Xilinx, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// *************************************************************************
`timescale 1ns/1ps
module rx_pkt_pkg #(
  parameter int  CMAC_ID     = 0,
  parameter int  MIN_PKT_LEN = 64,
  parameter int  MAX_PKT_LEN = 1518,
  parameter real PKT_CAP     = 10.5
) (
  input          s_axis_rx_tvalid,
  input  [511:0] s_axis_rx_tdata,
  input   [5:0] s_axis_rx_tkeep,
  input          s_axis_rx_tlast,
  input          s_axis_rx_tuser_err,

  output         m_axis_rx_tvalid,
  output [511:0] m_axis_rx_tdata,
  output  [5:0] m_axis_rx_tkeep,
  output         m_axis_rx_tlast,
  output         m_axis_rx_tuser_err,

  // Synchronized to axis_aclk (250MHz)
  output  reg       rx_pkt_recv,
  output  reg       rx_pkt_drop,
  output  reg       rx_pkt_err,
  output  [15:0]    rx_bytes,
  output            ip_checksum_error,
  
  input        work_mode,
  input        link_up,
  input        rx_pkt_en,
  input        rx_pkt_mix_en,
  input        rx_pkt_filter_en,
  input        rx_pkt_filter_mode,
  input        rx_pkt_filter_relation,
  input        rx_pkt_filter_type,
  input    [127:0]   rx_pkt_filter_addr,
  input    [15:0]    rx_pkt_filter_port,
  input    [1:0]     rx_filter_sel,
  output   [63:0]    timestamp_delay,
  output             timestamp_valid,
  output   [1:0]     rcv_status,
  input          axis_aclk,
  input          cmac_clk,
  input          cmac_rstn,
  input          axis_rstn,
  input          axil_aclk
);

  // FIFO is large enough to fit in at least 1.5 largest packets
  localparam C_FIFO_ADDR_W = $clog2(int'($ceil(real'(MAX_PKT_LEN * 8) / 512 * PKT_CAP)));
  localparam C_FIFO_DEPTH  = 1 << C_FIFO_ADDR_W;

  // Synchronized to the CMAC clock `s_aclk`
  wire         pkt_recv;
  wire         pkt_drop;
  wire         pkt_err;

  wire         drop;
  wire         drop_busy;

  wire         axis_buf_tvalid;
  wire [511:0] axis_buf_tdata;
  wire  [5:0] axis_buf_tkeep;
  wire         axis_buf_tlast;
  wire         axis_buf_tuser_err;
  wire         axis_buf_tready;
  wire         drop_flag;

  wire [5:0]   filter_tkeep;    
  wire         filter_tuser_err;
  wire         filter_tvalid;   
  wire         filter_tlast;    
  wire [511:0] filter_tdata;  

  wire [2:0]  filter_state;
  wire        dstip_ok;
  wire        dstport_ok;
  wire        rx_en;
  
  reg link_up_d1;
  reg link_up_d2;
 
  reg [1:0] rcv_status_reg;


  assign rcv_status = rcv_status_reg;
  
              
 always @(posedge axis_aclk) begin
    if (~axis_rstn) begin
      rcv_status_reg <= 2'b00;
    end
    else if(rx_pkt_en)begin
      if(!rcv_status_reg[0] && filter_tvalid) 
        rcv_status_reg <= 2'b01;
      else if(rcv_status_reg[0] && filter_tvalid && filter_tlast)
        rcv_status_reg <= 2'b11;
      else
        rcv_status_reg <= 2'b01;
    end
    else begin
      rcv_status_reg <= 2'b00;
    end
  end   
 
    always @(posedge axis_aclk) begin
    if (~axis_rstn) begin
      link_up_d1  <= 0;
      link_up_d2  <= 0;
    end
    else begin
      link_up_d1  <= link_up;
      link_up_d2  <= link_up_d1;
    end
  end
  
/*  axi_stream_register_slice #(
    .TDATA_W (512),
    .TUSER_W (1),
    .MODE    ("forward")
  ) input_slice_inst (
    .s_axis_tvalid    (s_axis_rx_tvalid),
    .s_axis_tdata     (s_axis_rx_tdata),
    .s_axis_tkeep     (s_axis_rx_tkeep),
    .s_axis_tlast     (s_axis_rx_tlast),
    .s_axis_tid       (0),
    .s_axis_tdest     (0),
    .s_axis_tuser     (s_axis_rx_tuser_err),
    .s_axis_tready    (),
    
    .m_axis_tvalid    (axis_buf_tvalid),
    .m_axis_tdata     (axis_buf_tdata),
    .m_axis_tkeep     (axis_buf_tkeep),
    .m_axis_tlast     (axis_buf_tlast),
    .m_axis_tid       (),
    .m_axis_tdest     (),
    .m_axis_tuser     (axis_buf_tuser_err),
    .m_axis_tready    (1'b1),

    .aclk             (cmac_clk),
    .aresetn          (cmac_rstn)
  );
*/ 
assign m_axis_rx_tvalid     = filter_tvalid && ~drop_flag;
assign m_axis_rx_tdata      = filter_tdata;
assign m_axis_rx_tkeep      = filter_tkeep;
assign m_axis_rx_tlast      = filter_tlast;
assign m_axis_rx_tuser_err  = filter_tuser_err;

assign rx_en = work_mode ? rx_pkt_en&link_up_d2 : link_up_d2;


axi_stream_fifo_w512_d256  u_axi_stream_fifo_w512_d256(
  .s_aresetn(cmac_rstn),  
  .s_aclk(cmac_clk),       
  .s_axis_tvalid(s_axis_rx_tvalid),   
  .s_axis_tready(),   
  .s_axis_tdata(s_axis_rx_tdata),     
  .s_axis_tlast(s_axis_rx_tlast),     
  .s_axis_tid(s_axis_rx_tkeep),         
  .s_axis_tuser(s_axis_rx_tuser_err),     
  .m_aclk(axis_aclk),       
  .m_axis_tvalid(axis_buf_tvalid),   
  .m_axis_tready(1'b1),   
  .m_axis_tdata(axis_buf_tdata),     
  .m_axis_tlast(axis_buf_tlast),     
  .m_axis_tid(axis_buf_tkeep),         
  .m_axis_tuser(axis_buf_tuser_err)      
);

pkt_rx_filter u_pkt_rx_filter(
.rx_pkt_en               (rx_en),
.rx_pkt_mix_en           (rx_pkt_mix_en),
.rx_pkt_filter_en        (rx_pkt_filter_en),
.rx_pkt_filter_mode      (rx_pkt_filter_mode),
.rx_pkt_filter_relation (rx_pkt_filter_relation),
.rx_pkt_filter_type     (rx_pkt_filter_type),
.rx_pkt_filter_addr     (rx_pkt_filter_addr),
.rx_pkt_filter_port     (rx_pkt_filter_port),
.rx_filter_sel          (rx_filter_sel),
.p_axis_tvalid          (axis_buf_tvalid),
.p_axis_tdata           (axis_buf_tdata),
.p_axis_tlast           (axis_buf_tlast),
.p_axis_tkeep           (axis_buf_tkeep),
.p_axis_tuser           (axis_buf_tuser_err),
.drop_flag              (drop_flag), 
.aclk                   (axis_aclk),
.aresetn                (axis_rstn),
.clk                    (axil_aclk),
.d_axis_tvalid          (filter_tvalid),
.d_axis_tdata           (filter_tdata),
.d_axis_tlast           (filter_tlast),
.d_axis_tuser           (filter_tuser_err),
.d_axis_tkeep           (filter_tkeep),
.timestamp_valid        (timestamp_valid),
.timestamp_delay        (timestamp_delay),
.filter_state           (filter_state),
.dstip_ok               (dstip_ok    ),
.dstport_ok             (dstport_ok  )
);



  axi_stream_size_counter_rx #(
    .TDATA_W (512)
  ) size_cnt_inst (
    .p_axis_tvalid    (filter_tvalid),
    .p_axis_tkeep     (filter_tkeep),
    .p_axis_tlast     (filter_tlast),
    .p_axis_tuser_mty (0),
    .p_axis_tready    (1'b1),

    .size_valid       (),
    .size             (rx_bytes),

    .aclk             (axis_aclk),
    .aresetn          (axis_rstn)
  );


  // Total number of packets from CMAC =
  //   number of received packets (i.e., pkt_recv) +
  //   number of dropped packets (i.e., pkt_drop)
  assign pkt_recv = rx_pkt_en ? filter_tvalid && filter_tlast && ~drop: 0;
  assign pkt_drop = rx_pkt_en ? filter_tvalid && filter_tlast && drop : 0;
  assign pkt_err  = rx_pkt_en ? filter_tvalid && filter_tlast && filter_tuser_err : 0;


  // Packets should be dropped when
  // - error bit is asserted (i.e., tuser_err = 1 at the last beat), or
  // - packet buffer does not have space
  assign drop = (filter_tvalid && filter_tlast && (pkt_err || drop_flag));

  always @(posedge axis_aclk) begin
    if (~axis_rstn) begin
      rx_pkt_recv  <= 0;
      rx_pkt_drop  <= 0;
      rx_pkt_err   <= 0;
    end
    else begin
      rx_pkt_recv  <= pkt_recv;
      rx_pkt_drop  <= pkt_drop;
      rx_pkt_err   <= pkt_err ; 
    end
  end

ip_checksum ip_checksum_inst(
.p_axis_tvalid          (filter_tvalid),
.p_axis_tdata           (filter_tdata),
.p_axis_tlast           (filter_tlast),
.ip_checksum_error      (ip_checksum_error),
.aclk                   (axis_aclk),
.aresetn                (axis_rstn)
);


/*  level_trigger_cdc #(
    .DATA_W     (16),
    .FIFO_DEPTH (64)
  ) pkt_recv_cdc_inst (
    .src_valid (pkt_valid),
    .src_data  (pkt_size),
    .src_miss  (),
    .dst_valid (rx_pkt_recv),
    .dst_data  (rx_bytes),

    .src_clk   (cmac_clk),
    .src_rstn  (cmac_rstn),
    .dst_clk   (axis_aclk)
  );

  level_trigger_cdc #(
    .FIFO_DEPTH (64)
  ) pkt_drop_cdc_inst (
    .src_valid (pkt_drop),
    .src_data  (0),
    .src_miss  (),
    .dst_valid (rx_pkt_drop),
    .dst_data  (),

    .src_clk   (cmac_clk),
    .src_rstn  (cmac_rstn),
    .dst_clk   (axis_aclk)
  );

  level_trigger_cdc #(
    .FIFO_DEPTH (64)
  ) pkt_err_cdc_inst (
    .src_valid (pkt_err),
    .src_data  (0),
    .src_miss  (),
    .dst_valid (rx_pkt_err),
    .dst_data  (),

    .src_clk   (cmac_clk),
    .src_rstn  (cmac_rstn),
    .dst_clk   (axis_aclk)
  );
*/
  
  
//generate if (CMAC_ID == 2) begin
//ila_packet_rx u_ila_packet_rx(
//.clk(axis_aclk), 
//.probe0(
//{rx_en,
// work_mode,
// rx_pkt_en,            
// rx_pkt_mix_en,
// rx_pkt_filter_en,
// rx_pkt_filter_mode,
// rx_pkt_filter_relation,
// rx_pkt_filter_type,
// rx_pkt_filter_addr,
// rx_pkt_filter_port,
// rx_filter_sel,
// drop_flag,
// filter_tvalid,
// filter_tlast,
// filter_tkeep,
// filter_tuser_err,
// drop,
// rx_pkt_recv,
// rx_pkt_drop,
// rx_pkt_err,
// ip_checksum_error,
// filter_state,
// dstip_ok,    
// dstport_ok,
// timestamp_valid,
// timestamp_delay  
//}) 
//);
//end 
//endgenerate
  
endmodule
