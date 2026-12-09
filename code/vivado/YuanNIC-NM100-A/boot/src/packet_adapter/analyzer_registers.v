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

`include "shell_macros.vh"
`timescale 1ns/1ps
module packet_adapter_register (
  input         s_axil_awvalid,
  input  [31:0] s_axil_awaddr,
  output        s_axil_awready,
  input         s_axil_wvalid,
  input  [31:0] s_axil_wdata,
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

  // Synchronized to axis_aclk
  input         tx_pkt_sent,
  input         tx_pkt_drop,
  input  [15:0] tx_bytes,

  // Synchronized to axis_aclk
  input         rx_pkt_recv,
  input         rx_pkt_drop,
  input         rx_pkt_err,
  input  [15:0] rx_bytes,
  input         ip_checksum_error,
  
  output  reg      work_mode,
  output  reg      rx_pkt_en,
  output  reg      rx_pkt_mix_en,
  output  reg      rx_pkt_filter_en,
  output  reg      rx_pkt_filter_mode,
  output  reg      rx_pkt_filter_relation,
  output  reg      rx_pkt_filter_type,
  output  reg  [127:0]   rx_pkt_filter_addr,
  output  reg  [15:0]    rx_pkt_filter_port,
  output  reg  [1:0]     rx_filter_sel,
  output  reg  [10:0]    arp_icmp_qid,
  input   [1:0]          rcv_status,
  input   [63:0]         time_stamp, 
  output  reg            test_mode,
  input                  timestamp_valid,
  input   [63:0]         timestamp_delay,
  input         axil_aclk,
  input         axis_aclk,
  input         axil_aresetn
);

  localparam C_ADDR_W = 12;

  // Register address
  localparam REG_RX_PKTS_ENABLE         = 12'h000;
  localparam REG_RX_PKTS_MIXED_ENABLE   = 12'h004;
  localparam REG_RX_PKTS_CLEAR          = 12'h008;
  localparam REG_RX_PKTS_FILTER_ENABLE  = 12'h00C;
  localparam REG_RX_PKTS_FILTER_MODE    = 12'h010;
  localparam REG_RX_PKTS_FILTER_REL     = 12'h014;
  localparam REG_RX_PKTS_FILTER_TYPE    = 12'h018;
  localparam REG_RX_PKTS_FILTER_ADDR_H1 = 12'h01C;
  localparam REG_RX_PKTS_FILTER_ADDR_H2 = 12'h020;
  localparam REG_RX_PKTS_FILTER_ADDR_L1 = 12'h024;
  localparam REG_RX_PKTS_FILTER_ADDR_L2 = 12'h028;
  localparam REG_RX_PKTS_FILTER_PORT    = 12'h02C;
  localparam REG_RX_PKTS_WORK_MODE      = 12'h204;

  localparam REG_RX_PKTS_RECV_LOWER  = 12'h030;
  localparam REG_RX_PKTS_RECV_UPPER  = 12'h034;
  localparam REG_RX_BYTES_RECV_LOWER = 12'h038;
  localparam REG_RX_BYTES_RECV_UPPER = 12'h03C;

  localparam REG_RX_PKTS_DROP_LOWER  = 12'h040;
  localparam REG_RX_PKTS_DROP_UPPER  = 12'h044;
  localparam REG_RX_BYTES_DROP_LOWER = 12'h048;
  localparam REG_RX_BYTES_DROP_UPPER = 12'h04C;

  localparam REG_RX_PKTS_ERR_LOWER   = 12'h050;
  localparam REG_RX_PKTS_ERR_UPPER   = 12'h054;
  localparam REG_RX_BYTES_ERR_LOWER  = 12'h058;
  localparam REG_RX_BYTES_ERR_UPPER  = 12'h05C;

  localparam REG_RX_IP_CKSUM_ERR_LOWER  = 12'h060;
  localparam REG_RX_IP_CKSUM_ERR_UPPER  = 12'h064;
  
  localparam REG_RX_ARP_QID    = 12'h090;
  localparam REG_RX_TEST_MODE  = 12'h094;
  localparam REG_RX_BPS_LOWER  = 12'h0A0;
  localparam REG_RX_BPS_UPPER  = 12'h0A4;
  localparam REG_RX_PPS_LOWER  = 12'h0A8;
  localparam REG_RX_PPS_UPPER  = 12'h0AC;
  localparam REG_RX_STATIME_LOWER  = 12'h0B0;
  localparam REG_RX_STATIME_UPPER  = 12'h0B4;
  localparam REG_RX_STPTIME_LOWER  = 12'h0B8;
  localparam REG_RX_STPTIME_UPPER  = 12'h0BC;





  localparam REG_RX_SUM_TIMESTAMP_LOWER  = 12'h100;
  localparam REG_RX_SUM_TIMESTAMP_UPPER  = 12'h104;
  localparam REG_RX_MAX_TIMESTAMP_LOWER  = 12'h108;
  localparam REG_RX_MAX_TIMESTAMP_UPPER  = 12'h10C;
  localparam REG_RX_MIN_TIMESTAMP_LOWER  = 12'h110;
  localparam REG_RX_MIN_TIMESTAMP_UPPER  = 12'h114;
  localparam REG_RX_SUM_JITTER_LOWER     = 12'h118;
  localparam REG_RX_SUM_JITTER_UPPER     = 12'h11C;
  localparam REG_RX_MAX_JITTER_LOWER     = 12'h120;
  localparam REG_RX_MAX_JITTER_UPPER     = 12'h124;
  localparam REG_RX_MIN_JITTER_LOWER     = 12'h128;
  localparam REG_RX_MIN_JITTER_UPPER     = 12'h12C;

  
  reg          [63:0] reg_rx_pkts_recv;
  reg          [63:0] reg_rx_bytes_recv;
  reg          [63:0] reg_rx_pkts_drop;
  reg          [63:0] reg_rx_bytes_drop;
  reg          [63:0] reg_rx_pkts_err;
  reg          [63:0] reg_rx_bytes_err;
  reg          [63:0] reg_rx_pkts_ip_checksum_err;
  reg          [63:0] reg_rx_pkt_sum_delay;
  reg          [63:0] reg_rx_pkt_max_delay;
  reg          [63:0] reg_rx_pkt_min_delay;
  reg          [63:0] reg_rx_pkt_max_jitter;
  reg          [63:0] reg_rx_pkt_min_jitter;
  reg          [63:0] reg_rx_pkt_sum_jitter;
  reg          [63:0] reg_rx_pkt_start_time;
  reg          [63:0] reg_rx_pkt_stop_time;


  wire                reg_en;
  wire                reg_we;
  wire [C_ADDR_W-1:0] reg_addr;
  wire         [31:0] reg_din;
  reg          [31:0] reg_dout;
  reg                 reg_statis_cnt_clear_en;   

  wire time_1s_sat;
  wire time_1s_end;
  reg [31:0] time_1s_cnt;
  reg [63:0] rx_pkt_pps;
  reg [63:0] rx_pkt_bps;
  reg [63:0] reg_rx_pkt_pps;
  reg [63:0] reg_rx_pkt_bps;
  reg [63:0] rx_pkt_sum_delay;
  reg [63:0] rx_pkt_max_delay;
  reg [63:0] rx_pkt_min_delay;
  reg rx_pkt_timestamp_prog;
  reg [63:0] timestamp_delay_pre;
  reg [63:0] rx_pkt_max_jitter;
  reg [63:0] rx_pkt_min_jitter;
  reg [63:0] rx_pkt_sum_jitter;


  function [63:0] abs_subtract;
    input [63:0] a; 
    input [63:0] b; 
    reg [63:0] result; 
    begin
      if (a >= b) begin 
        result = a - b;
      end  
      else begin
        result = b - a; 
      end  
    abs_subtract = result;
    end
  endfunction



  axi_lite_register #(
    .CLOCKING_MODE ("common_clock"),
    .ADDR_W        (C_ADDR_W),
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
    .axil_aresetn   (axil_aresetn),
    .reg_clk        (axil_aclk),
    .reg_rstn       (axil_aresetn)
  );
 
  always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	reg_statis_cnt_clear_en <= "0";
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_CLEAR)
	reg_statis_cnt_clear_en <= reg_din[0];
     else
     	reg_statis_cnt_clear_en <= "0";
  end   

 always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	rx_pkt_en <= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_ENABLE)
	rx_pkt_en <= reg_din[0];
  end   

 always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	rx_pkt_mix_en <= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_MIXED_ENABLE)
	rx_pkt_mix_en <= reg_din[0];
  end 
 
  always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	rx_pkt_filter_en <= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_FILTER_ENABLE)
	rx_pkt_filter_en <= reg_din[0];
  end 

 always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	rx_pkt_filter_mode<= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_FILTER_MODE)
	rx_pkt_filter_mode <= reg_din[0];
  end   

 always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	rx_pkt_filter_relation <= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_FILTER_REL)
	rx_pkt_filter_relation <= reg_din[0];
  end 
 
  always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	rx_pkt_filter_type <= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_FILTER_TYPE)
	rx_pkt_filter_type <= reg_din[0];
  end 


  always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	work_mode <= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_WORK_MODE)
	work_mode <= reg_din[0];
  end

  always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) 
     	arp_icmp_qid <= 0;
     else if (reg_en && reg_we && reg_addr == REG_RX_ARP_QID)
	    arp_icmp_qid <= reg_din[10:0];
  end

  always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn)     
        test_mode <= 0 ;
     else if (reg_en && reg_we && reg_addr == REG_RX_TEST_MODE)
	    test_mode <= reg_din[0];
   end
           
  always @(posedge axil_aclk) 
  begin
	if (~axil_aresetn)begin 
     	  rx_pkt_filter_addr <=128'd0;
          rx_filter_sel[0] <= 1'b0;
  	end  
	else if (reg_en && reg_we)begin
      case (reg_addr)
   	    REG_RX_PKTS_FILTER_ADDR_H1: begin
	      rx_pkt_filter_addr[127:96] <= reg_din;
          rx_filter_sel[0] <= 1'b1;
        end
   	    REG_RX_PKTS_FILTER_ADDR_H2: begin
	      rx_pkt_filter_addr[95:64] <= reg_din;
        end
   	    REG_RX_PKTS_FILTER_ADDR_L1: begin
	      rx_pkt_filter_addr[63:32] <= reg_din;
        end
   	    REG_RX_PKTS_FILTER_ADDR_L2: begin
	      rx_pkt_filter_addr[31:0] <= reg_din;
        end  
        REG_RX_PKTS_ENABLE: begin
          if(~reg_din[0]) begin
            rx_filter_sel[0] <= 1'b0;
          end
        end
	    default: begin
	      rx_pkt_filter_addr <= rx_pkt_filter_addr;
        end 
      endcase 
    end
  end 

  always @(posedge axil_aclk) 
  begin
     if (~axil_aresetn) begin 
     	rx_pkt_filter_port <= 'b0;
        rx_filter_sel[1] <= 1'b0;
     end
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_FILTER_PORT) begin
	rx_pkt_filter_port <= reg_din[15:0];
        rx_filter_sel[1] <= 1'b1;
     end
     else if (reg_en && reg_we && reg_addr == REG_RX_PKTS_ENABLE)begin
       if(~reg_din[0]) begin
         rx_filter_sel[1] <= 1'b0;
       end  
     end    
  end 

  always @(posedge axil_aclk) begin
    if (~axil_aresetn) begin
      reg_dout <= 0;
    end
    else if (reg_en && ~reg_we) begin
      case (reg_addr)
        REG_RX_PKTS_ENABLE        : begin
            reg_dout <= {31'd0,rx_pkt_en};
        end
        REG_RX_PKTS_MIXED_ENABLE  : begin
            reg_dout <= {31'd0,rx_pkt_mix_en};
        end    
        REG_RX_PKTS_CLEAR         : begin
            reg_dout <= {31'd0,reg_statis_cnt_clear_en};
        end
	REG_RX_PKTS_FILTER_ENABLE : begin
            reg_dout <= {31'd0,rx_pkt_filter_en};
    	end
	REG_RX_PKTS_FILTER_MODE   : begin
            reg_dout <= {31'd0,rx_pkt_filter_mode};
    	end
	REG_RX_PKTS_FILTER_REL    : begin
            reg_dout <= {31'd0,rx_pkt_filter_relation};
        end
        REG_RX_PKTS_FILTER_TYPE   : begin
            reg_dout <= {31'd0,rx_pkt_filter_type};
        end
        REG_RX_PKTS_FILTER_ADDR_H1: begin
            reg_dout <= rx_pkt_filter_addr[127:96];
        end
        REG_RX_PKTS_FILTER_ADDR_H2: begin
            reg_dout <= rx_pkt_filter_addr[95:64];
        end
        REG_RX_PKTS_FILTER_ADDR_L1: begin
            reg_dout <= rx_pkt_filter_addr[63:32];
        end
        REG_RX_PKTS_FILTER_ADDR_L2: begin
            reg_dout <= rx_pkt_filter_addr[31:0];
        end
        REG_RX_PKTS_FILTER_PORT   : begin
            reg_dout <= {16'd0,rx_pkt_filter_port[15:0]};
        end
	REG_RX_PKTS_RECV_LOWER: begin
          reg_dout <= reg_rx_pkts_recv[31:0];
        end
        REG_RX_PKTS_RECV_UPPER: begin
          reg_dout <= reg_rx_pkts_recv[63:32];
        end
        REG_RX_BYTES_RECV_LOWER: begin
          reg_dout <= reg_rx_bytes_recv[31:0];
        end
        REG_RX_BYTES_RECV_UPPER: begin
          reg_dout <= reg_rx_bytes_recv[63:32];
        end
        REG_RX_PKTS_DROP_LOWER: begin
          reg_dout <= reg_rx_pkts_drop[31:0];
        end
        REG_RX_PKTS_DROP_UPPER: begin
          reg_dout <= reg_rx_pkts_drop[63:32];
        end
        REG_RX_BYTES_DROP_LOWER: begin
          reg_dout <= reg_rx_bytes_drop[31:0];
        end
        REG_RX_BYTES_DROP_UPPER: begin
          reg_dout <= reg_rx_bytes_drop[63:32];
        end
        REG_RX_PKTS_ERR_LOWER: begin
          reg_dout <= reg_rx_pkts_err[31:0];
        end
        REG_RX_PKTS_ERR_UPPER: begin
          reg_dout <= reg_rx_pkts_err[63:32];
        end
        REG_RX_BYTES_ERR_LOWER: begin
          reg_dout <= reg_rx_bytes_err[31:0];
        end
        REG_RX_BYTES_ERR_UPPER: begin
          reg_dout <= reg_rx_bytes_err[63:32];
        end
        REG_RX_IP_CKSUM_ERR_LOWER: begin
          reg_dout <= reg_rx_pkts_ip_checksum_err[31:0];
        end
        REG_RX_IP_CKSUM_ERR_UPPER: begin
          reg_dout <= reg_rx_pkts_ip_checksum_err[63:32];
        end
        REG_RX_SUM_TIMESTAMP_LOWER: begin
	      reg_dout <= reg_rx_pkt_sum_delay[31:0];
        end  
        REG_RX_SUM_TIMESTAMP_UPPER: begin
	      reg_dout <= reg_rx_pkt_sum_delay[63:32];
        end  
        REG_RX_MAX_TIMESTAMP_LOWER: begin
	      reg_dout <= reg_rx_pkt_max_delay[31:0];
        end  
        REG_RX_MAX_TIMESTAMP_UPPER: begin
	      reg_dout <= reg_rx_pkt_max_delay[63:32];
        end 
        REG_RX_MIN_TIMESTAMP_LOWER: begin
	      reg_dout <= reg_rx_pkt_min_delay[31:0];
        end  
        REG_RX_MIN_TIMESTAMP_UPPER: begin
	      reg_dout <= reg_rx_pkt_min_delay[63:32];
        end 
        REG_RX_SUM_JITTER_LOWER: begin
	      reg_dout <= reg_rx_pkt_sum_jitter[31:0];
        end  
        REG_RX_SUM_JITTER_UPPER: begin
	      reg_dout <= reg_rx_pkt_sum_jitter[63:32];
        end 
        REG_RX_MAX_JITTER_LOWER: begin
	      reg_dout <= reg_rx_pkt_max_jitter[31:0];
        end  
        REG_RX_MAX_JITTER_UPPER: begin
	      reg_dout <= reg_rx_pkt_max_jitter[63:32];
        end 
        REG_RX_MIN_JITTER_LOWER: begin
	      reg_dout <= reg_rx_pkt_min_jitter[31:0];
        end  
        REG_RX_MIN_JITTER_UPPER: begin
	      reg_dout <= reg_rx_pkt_min_jitter[63:32];
        end 
        REG_RX_PKTS_WORK_MODE: begin
          reg_dout <= {31'd0,work_mode};
        end  
        REG_RX_BPS_LOWER: begin
          reg_dout <= reg_rx_pkt_bps[31:0];
        end
        REG_RX_BPS_UPPER: begin
          reg_dout <= reg_rx_pkt_bps[63:32];
        end
        REG_RX_PPS_LOWER: begin
          reg_dout <= reg_rx_pkt_pps[31:0];
        end
        REG_RX_PPS_UPPER: begin
          reg_dout <= reg_rx_pkt_pps[63:32];
        end
        REG_RX_STATIME_LOWER : begin
          reg_dout <= reg_rx_pkt_start_time[31:0];
        end
        REG_RX_STATIME_UPPER: begin
          reg_dout <= reg_rx_pkt_start_time[63:32];
        end
        REG_RX_STPTIME_LOWER : begin
          reg_dout <= reg_rx_pkt_stop_time[31:0];
        end
        REG_RX_STPTIME_UPPER: begin
          reg_dout <= reg_rx_pkt_stop_time[63:32];
        end
        REG_RX_ARP_QID: begin
          reg_dout <= {21'd0,arp_icmp_qid};
        end
        REG_RX_TEST_MODE: begin
          test_mode <= {31'd0,test_mode};
        end  
	    
	    default: begin
          reg_dout <= 32'hDEADBEEF;
        end
      endcase
    end
  end


  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      reg_rx_pkts_recv  <= 0;
      reg_rx_bytes_recv <= 0;
    end
    else if (reg_statis_cnt_clear_en)begin
      reg_rx_pkts_recv  <= 0;
      reg_rx_bytes_recv <= 0;
    end
    else if (rx_pkt_recv) begin
      reg_rx_pkts_recv  <= reg_rx_pkts_recv + 1;
      reg_rx_bytes_recv <= reg_rx_bytes_recv + rx_bytes + 64'd24;
    end
  end

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      reg_rx_pkts_drop  <= 0;
      reg_rx_bytes_drop <= 0;
    end
    else if (reg_statis_cnt_clear_en)begin  
      reg_rx_pkts_drop  <= 0;
      reg_rx_bytes_drop <= 0;
    end
    else if (rx_pkt_drop) begin
      reg_rx_pkts_drop  <= reg_rx_pkts_drop + 1;
      reg_rx_bytes_drop <= reg_rx_bytes_drop + rx_bytes + 64'd24;
    end
  end

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      reg_rx_pkts_err  <= 0;
      reg_rx_bytes_err <= 0;
    end
    else if (reg_statis_cnt_clear_en)begin   
      reg_rx_pkts_err  <= 0;
      reg_rx_bytes_err <= 0;
    end
    else if (rx_pkt_err) begin
      reg_rx_pkts_err  <= reg_rx_pkts_err + 1;
      reg_rx_bytes_err <= reg_rx_bytes_err + rx_bytes + 64'd24;
    end
  end

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      reg_rx_pkts_ip_checksum_err  <= 0;
    end
    else if (reg_statis_cnt_clear_en)begin
      reg_rx_pkts_ip_checksum_err  <= 0;
    end
    else if (rx_pkt_recv) begin
      reg_rx_pkts_ip_checksum_err  <= reg_rx_pkts_ip_checksum_err + ip_checksum_error;
    end
  end
 
assign time_1s_sat = (time_1s_cnt == 32'h1) ? 1'b1: 1'b0;
assign time_1s_end = (time_1s_cnt == 32'hEE6_B280) ? 1'b1: 1'b0;

always @ (posedge axis_aclk)
begin
    if (~axil_aresetn)begin
      time_1s_cnt <= 32'd0;
    end    
    else if(rx_pkt_en)begin    
      if(time_1s_cnt == 32'hEE6_B280)
        time_1s_cnt <= 32'd0;
      else
        time_1s_cnt <= time_1s_cnt + 32'd1;
    end
    else begin
      time_1s_cnt <= 32'd0;  
    end         
end

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_pps <= 64'd0;
    end  
    else if(time_1s_sat)  begin    
      rx_pkt_pps <= 64'd0;
    end  
    else begin
      if(rx_pkt_filter_mode)      
        rx_pkt_pps <= rx_pkt_pps + rx_pkt_drop;
      else
        rx_pkt_pps <= rx_pkt_pps + rx_pkt_recv; 
    end    
  end
     
  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_bps <= 64'd0;
    end  
    else if(time_1s_sat) begin   
      rx_pkt_bps <= 64'd0;
    end  
    else begin     
      if(rx_pkt_filter_mode)begin
        if(rx_pkt_drop)begin          
          rx_pkt_bps <= rx_pkt_bps + rx_bytes + 64'd24;
        end
      end  
      else begin
        if(rx_pkt_recv)begin          
          rx_pkt_bps <= rx_pkt_bps + rx_bytes + 64'd24;
        end  
      end 
    end     
  end
 
  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_pps <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_pps <= 64'd0;
    else if(time_1s_end)
      reg_rx_pkt_pps <= rx_pkt_pps;
  end  

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_bps <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_bps <= 64'd0;
    else if(time_1s_end)
      reg_rx_pkt_bps <= rx_pkt_bps << 3;
  end  

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_max_delay <= 64'd0;
    end  
    else if(rx_pkt_en)begin    
      if(timestamp_valid) begin
        if(timestamp_delay > rx_pkt_max_delay)begin
          rx_pkt_max_delay <= timestamp_delay;
        end
      end
    end
    else begin
      rx_pkt_max_delay <= 64'd0;
    end  
  end

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_min_delay <= 64'hFFFF_FFFF_FFFF_FFFF;
    end  
    else if(rx_pkt_en)begin    
      if(timestamp_valid) begin
        if(timestamp_delay < rx_pkt_min_delay)begin
          rx_pkt_min_delay <= timestamp_delay;
        end
      end
    end  
    else begin
      rx_pkt_min_delay <= 64'hFFFF_FFFF_FFFF_FFFF;
    end
  end

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_max_delay <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_max_delay <= 64'd0;
    else if(rx_pkt_en)
      reg_rx_pkt_max_delay <= rx_pkt_max_delay;
  end 

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_min_delay <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_min_delay <= 64'd0;
    else if(rx_pkt_en)
      reg_rx_pkt_min_delay <= rx_pkt_min_delay;
  end 

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_sum_delay <= 64'd0;
    end  
    else if(rx_pkt_en)begin    
      if(timestamp_valid) begin
        rx_pkt_sum_delay <= rx_pkt_sum_delay + timestamp_delay; 
      end
    end
    else begin
      rx_pkt_sum_delay <= 64'd0;
    end  
  end  

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_sum_delay <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_sum_delay <= 64'd0;
    else if(rx_pkt_en)
      reg_rx_pkt_sum_delay <= rx_pkt_sum_delay;
  end 

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      rx_pkt_timestamp_prog <= 1'b0;
    else if(!rx_pkt_timestamp_prog && rx_pkt_en)
      rx_pkt_timestamp_prog <= timestamp_valid;
    else if(!rx_pkt_en)
      rx_pkt_timestamp_prog <= 1'b0;
  end  


  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_max_jitter     <= 64'd0;
      timestamp_delay_pre   <= 64'd0;
    end  
    else if(rx_pkt_en)begin    
      if(timestamp_valid) begin
        if(rx_pkt_timestamp_prog) begin   
          if(abs_subtract(timestamp_delay_pre,timestamp_delay) > rx_pkt_max_jitter) begin
            rx_pkt_max_jitter <= abs_subtract(timestamp_delay_pre,timestamp_delay);
          end  
        end  
        else begin  
          rx_pkt_max_jitter   <= 64'd0;
        end
        timestamp_delay_pre     <= timestamp_delay;
      end
    end
    else begin
      rx_pkt_max_jitter     <= 64'd0;
    end  
  end


  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_min_jitter     <= 64'd0;
    end  
    else if(rx_pkt_en)begin    
      if(timestamp_valid) begin
        if(rx_pkt_timestamp_prog) begin   
          if(abs_subtract(timestamp_delay_pre,timestamp_delay) < rx_pkt_min_jitter) begin
            rx_pkt_min_jitter <= abs_subtract(timestamp_delay_pre,timestamp_delay);
          end
        end  
        else begin  
          rx_pkt_min_jitter   <= 64'hFFFF_FFFF_FFFF_FFFF;
        end
      end
    end
    else begin
      rx_pkt_min_jitter   <= 64'hFFFF_FFFF_FFFF_FFFF;
    end  
  end

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) begin
      rx_pkt_sum_jitter   <= 64'd0;
    end  
    else if(rx_pkt_en)begin    
      if(timestamp_valid) begin
        if(rx_pkt_timestamp_prog) begin  
          rx_pkt_sum_jitter <= rx_pkt_sum_jitter + abs_subtract(timestamp_delay_pre,timestamp_delay);
        end   
      end
    end
    else begin   
      rx_pkt_sum_jitter   <= 64'd0;
    end
  end  
      
  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_max_jitter <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_max_jitter <= 64'd0;
    else if(rx_pkt_en)
      reg_rx_pkt_max_jitter <= rx_pkt_max_jitter;
  end 

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_min_jitter <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_min_jitter <= 64'd0;
    else if(rx_pkt_en)
      reg_rx_pkt_min_jitter <= rx_pkt_min_jitter;
  end 

  always @(posedge axis_aclk) begin
    if (~axil_aresetn) 
      reg_rx_pkt_sum_jitter <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_sum_jitter <= 64'd0;
    else if(rx_pkt_en)
      reg_rx_pkt_sum_jitter <= rx_pkt_sum_jitter;
  end 

  reg  rcv_d1;
  reg  rcv_d2;

  always@(posedge axis_aclk)
  begin
    if (~axil_aresetn) begin
      rcv_d1 <= 'b0;
      rcv_d2 <= 'b0;
    end
    else begin
      rcv_d1 <= rcv_status[0];
      rcv_d2 <= rcv_d1;
    end
  end

  always@(posedge axis_aclk)
  begin
    if (~axil_aresetn) 
      reg_rx_pkt_start_time <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_start_time <= 64'd0;
    else if(rcv_d1 & !rcv_d2)
      reg_rx_pkt_start_time <= time_stamp;
  end

  always@(posedge axis_aclk)
  begin
    if (~axil_aresetn) 
      reg_rx_pkt_stop_time <= 64'd0;
    else if (reg_statis_cnt_clear_en)
      reg_rx_pkt_stop_time <= 64'd0;
    else if(rcv_status[1])
      reg_rx_pkt_stop_time <= time_stamp;
  end


endmodule: packet_adapter_register

