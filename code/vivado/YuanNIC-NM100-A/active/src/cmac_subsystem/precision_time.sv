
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
module ptp_1588v2_top#(parameter DATA_WIDTH = 512,
                   parameter KEEP_WIDTH = 64 ) 
(
input  cmac_clk,
input  rxusrclk2,
input  cmac_rstn,
input  s_tx_axis_tvalid,
input [DATA_WIDTH-1:0]  s_tx_axis_tdata ,
input [KEEP_WIDTH-1:0]  s_tx_axis_tkeep ,
input  s_tx_axis_tlast ,
input  s_tx_axis_tuser ,
output  s_tx_axis_tready,
output  m_tx_axis_tvalid,
output [DATA_WIDTH-1:0] m_tx_axis_tdata ,
output [KEEP_WIDTH-1:0] m_tx_axis_tkeep ,
output  m_tx_axis_tlast ,
output  m_tx_axis_tuser ,
input  m_tx_axis_tready,
input  rx_axis_tvalid  ,
input [DATA_WIDTH-1:0] rx_axis_tdata   ,
input  rx_axis_tlast   ,
input [79:0] loc_time_stamp  ,
output  tx_ptp_upd_chksum_in,
output [15:0] tx_ptp_chksum_offset_in,
output [15:0] tx_ptp_tstamp_offset_in,
output [15:0] ctl_tx_systemtimerin,
input  tx_ptp_tstamp_valid_out,
input [4:0]   tx_ptp_pcslane_out     ,
input [15:0]  tx_ptp_tstamp_tag_out  ,
input [79:0]  tx_ptp_tstamp_out  ,
output reg [1:0]  tx_ptp_1588op_in   ,
output reg [15:0] tx_ptp_tag_field_in,
output [79:0] ctl_rx_systemtimerin,
input  [79:0] rx_ptp_tstamp_out,
output reg  [79:0] ptp_tstamp_t1,
output reg  [79:0] ptp_tstamp_t2,
output reg  [79:0] ptp_tstamp_t3,
output reg  [79:0] ptp_tstamp_t4
);

localparam ETH_TYPE_IP4          = 16'h0008;
localparam ETH_TYPE_1588         = 16'hF788; 
localparam ETH_UDP_PORT0         = 32'h3F01_3F01; 
localparam ETH_UDP_PORT1         = 32'h4001_4001; 
localparam ETH_1588_MSG_SYNC     = 8'h00; 
localparam ETH_1588_MSG_FOLLOW   = 8'h08; 
localparam ETH_1588_MSG_DELAY_REQ  = 8'h01; 
localparam ETH_1588_MSG_DELAY_RES  = 8'h09; 



    reg                  stream_tx_sop    = 1'b1;
    reg                  stream_rx_sop    = 1'b1;
    reg                  d0_stream_sop = 1'b0;

    reg [DATA_WIDTH-1:0] d0_tdata  = 0 ;
    reg [KEEP_WIDTH-1:0] d0_tkeep  = 0 ;
    reg                  d0_tvalid = 0 ;
    reg                  d0_tlast = 0 ;
    reg                  d0_tuser = 0 ;
    wire                 ptp_1588_tx_frame_flag;
    wire                 ptp_1588_rx_frame_flag;
    
    assign tx_ptp_upd_chksum_in = 0;
    assign tx_ptp_chksum_offset_in = 0;
    assign tx_ptp_tstamp_offset_in = 0;
    

    wire [15:0] eth_type = s_tx_axis_tdata[111:96];
    wire [15:0] udp_port_v4 = s_tx_axis_tdata[303:272];
    wire [7:0]  ptp_1588_msg_type = s_tx_axis_tdata[343:336];
    
    
    wire [15:0] eth_type_r = rx_axis_tdata[111:96];
    wire [15:0] udp_port_v4_r = rx_axis_tdata[303:272];
    wire [7:0]  ptp_1588_msg_type_r = rx_axis_tdata[343:336];

    assign ptp_1588_tx_frame_flag = ((eth_type == ETH_TYPE_IP4) && (udp_port_v4 == ETH_UDP_PORT0 || udp_port_v4 == ETH_UDP_PORT1)) ? 1 : 0;
    assign ptp_1588_rx_frame_flag = ((eth_type_r == ETH_TYPE_IP4) && (udp_port_v4_r == ETH_UDP_PORT0 || udp_port_v4_r == ETH_UDP_PORT1)) ? 1 : 0;

/*-----------------------------TX----------------------------*/
   always@(posedge cmac_clk ) begin
     if (s_tx_axis_tvalid & s_tx_axis_tlast & s_tx_axis_tready) begin
         stream_tx_sop <= 1'b1;
     end else if (s_tx_axis_tvalid && s_tx_axis_tready) begin
         stream_tx_sop <= 1'b0;
     end
   end

    always@(posedge cmac_clk)
    begin
        if(m_tx_axis_tready) begin
            d0_tdata <= s_tx_axis_tdata;
        end
    end

    always@(posedge cmac_clk)
    begin
        if(m_tx_axis_tready) begin
            d0_tkeep <= s_tx_axis_tkeep;
        end
    end

    always@(posedge cmac_clk)
    begin
        if(m_tx_axis_tready) begin
            d0_tvalid <= s_tx_axis_tvalid;
        end
    end

    always@(posedge cmac_clk)
    begin
        if(m_tx_axis_tready) begin
            d0_tlast <= s_tx_axis_tlast;
        end
    end

    always@(posedge cmac_clk)
    begin
        if(m_tx_axis_tready) begin
            d0_tuser <= s_tx_axis_tuser;
        end
    end

  always@(posedge cmac_clk or negedge cmac_rstn)
    begin
      if(!cmac_rstn) begin
        tx_ptp_1588op_in    <= 2'd0;
        tx_ptp_tag_field_in <= 16'd0;
      end
      else begin
        if(m_tx_axis_tready && s_tx_axis_tvalid) begin
          if(stream_tx_sop == 1'b1 && ptp_1588_tx_frame_flag) begin
            case(ptp_1588_msg_type)   
              ETH_1588_MSG_SYNC : begin
                tx_ptp_1588op_in <= 2'b10;  
                tx_ptp_tag_field_in <= 16'h1111; 
              end
              ETH_1588_MSG_DELAY_REQ : begin            
                tx_ptp_1588op_in <= 2'b10;  
                tx_ptp_tag_field_in <= 16'h2222; 
              end 
              default: begin
                tx_ptp_1588op_in    <= 2'd0;
                tx_ptp_tag_field_in <= 16'd0;  
              end  
            endcase
          end
          else begin
            tx_ptp_1588op_in    <= 2'd0;
            tx_ptp_tag_field_in <= 16'd0;
          end
        end
        else begin
          tx_ptp_1588op_in    <= 2'd0;
          tx_ptp_tag_field_in <= 16'd0;
        end 
      end
  end

  

  always@(posedge cmac_clk or negedge cmac_rstn)
    begin
      if(!cmac_rstn) begin
          ptp_tstamp_t1 <= 0;
          ptp_tstamp_t3 <= 0;
      end
      else begin
        if(tx_ptp_tstamp_valid_out)begin
          if(tx_ptp_tstamp_tag_out == 16'h1111)
            ptp_tstamp_t1 <= tx_ptp_tstamp_out;
          else if(tx_ptp_tstamp_tag_out == 16'h2222)
            ptp_tstamp_t3 <= tx_ptp_tstamp_out;
        end
      end    
   end

/*----------------------------------RX-----------------------------------------------*/

   always@(posedge cmac_clk ) begin
     if (rx_axis_tvalid & rx_axis_tlast) begin
         stream_rx_sop <= 1'b1;
     end else if (rx_axis_tvalid) begin
         stream_rx_sop <= 1'b0;
     end
   end

  always@(posedge cmac_clk or negedge cmac_rstn)
    begin
      if(!cmac_rstn) begin
          ptp_tstamp_t2 <= 0;
          ptp_tstamp_t4 <= 0;
      end
      else begin
        if (rx_axis_tvalid & stream_rx_sop & ptp_1588_rx_frame_flag) begin
          case(ptp_1588_msg_type_r)   
            ETH_1588_MSG_SYNC : ptp_tstamp_t2 <= rx_ptp_tstamp_out;  
            ETH_1588_MSG_DELAY_REQ : ptp_tstamp_t4 <= rx_ptp_tstamp_out;  
            default: begin
              ptp_tstamp_t2 <= 0;
              ptp_tstamp_t4 <= 0;
            end  
          endcase
        end
      end    
   end

  assign s_tx_axis_tready = m_tx_axis_tready;
  assign m_tx_axis_tvalid = d0_tvalid;
  assign m_tx_axis_tkeep  = d0_tkeep;
  assign m_tx_axis_tlast  = d0_tlast;
  assign m_tx_axis_tuser  = d0_tuser;


  endmodule






