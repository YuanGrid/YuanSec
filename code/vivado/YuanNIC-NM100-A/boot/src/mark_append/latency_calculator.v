//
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
module timestamp_calc  
(
input         start,
input         stop,
input [511:0] p_axis_tdata,
input [511:0] p_axis_tdata_pre,
input [5:0]   p_axis_tkeep,
output        timestamp_valid,
output [63:0] timestamp_delay,
input         aclk,
input         aresetn,
input         clk
);




reg  [63:0]  timestamp_value;
reg  [63:0]  rx_timestamp;
reg  [63:0]  loc_cnt;
reg          timestamp_vld;

reg  update_flag;
reg  update_prog;
reg  update_prog_d1;
reg  update_prog_d2;
reg  update_prog_d3;
 (*mark_debug = "true"*)reg  [4:0] time_stamp_pop;
 (*mark_debug = "true"*)reg  [1:0] loc_cnt_pop;
wire  [63:0] rx_time_stamp_conv;
wire  [63:0] loc_cnt_conv;


assign timestamp_delay = timestamp_value;
assign timestamp_valid = timestamp_vld;
  
  always @(posedge aclk) begin
    if (!aresetn) begin
      update_prog <= 1'b0;
    end 
    else begin
      if(start)
        update_prog <= 1'b1;
      else if(stop)
        update_prog <= 1'b0;
    end  
  end

  always @(posedge clk or negedge aresetn) begin
    if (!aresetn) begin
      update_prog_d1 <= 1'b0;
      update_prog_d2 <= 1'b0;
      update_prog_d3 <= 1'b0;
    end 
    else begin
      update_prog_d1 <= update_prog;
      update_prog_d2 <= update_prog_d1;
      update_prog_d3 <= update_prog_d2;
    end  
  end 

  always @(posedge aclk) begin
    if (!aresetn) begin
      rx_timestamp <= 64'b0;
    end 
    else begin
      if(start)begin
	  case(p_axis_tkeep)
	    6'h00:  rx_timestamp <= p_axis_tdata[0*8 +: 64];	 
	    6'h01:  rx_timestamp <= p_axis_tdata[1*8 +: 64];	 
	    6'h02:  rx_timestamp <= p_axis_tdata[2*8 +: 64];	 
	    6'h03:  rx_timestamp <= p_axis_tdata[3*8 +: 64];	 
	    6'h04:  rx_timestamp <= p_axis_tdata[4*8 +: 64];	 
	    6'h05:  rx_timestamp <= p_axis_tdata[5*8 +: 64];	 
	    6'h06:  rx_timestamp <= p_axis_tdata[6*8 +: 64];	 
	    6'h07:  rx_timestamp <= p_axis_tdata[7*8 +: 64];	 
	    6'h08:  rx_timestamp <= p_axis_tdata[8*8 +: 64];	 
	    6'h09:  rx_timestamp <= p_axis_tdata[9*8 +: 64];	 
	    6'h0a:  rx_timestamp <= p_axis_tdata[10*8 +: 64];	 
	    6'h0b:  rx_timestamp <= p_axis_tdata[11*8 +: 64];	 
	    6'h0c:  rx_timestamp <= p_axis_tdata[12*8 +: 64];	 
	    6'h0d:  rx_timestamp <= p_axis_tdata[13*8 +: 64];	 
	    6'h0e:  rx_timestamp <= p_axis_tdata[14*8 +: 64];	 
	    6'h0f:  rx_timestamp <= p_axis_tdata[15*8 +: 64];	 
	    6'h10:  rx_timestamp <= p_axis_tdata[16*8 +: 64];	 
	    6'h11:  rx_timestamp <= p_axis_tdata[17*8 +: 64];	 
	    6'h12:  rx_timestamp <= p_axis_tdata[18*8 +: 64];	 
	    6'h13:  rx_timestamp <= p_axis_tdata[19*8 +: 64];	 
	    6'h14:  rx_timestamp <= p_axis_tdata[20*8 +: 64];	 
	    6'h15:  rx_timestamp <= p_axis_tdata[21*8 +: 64];	 
	    6'h16:  rx_timestamp <= p_axis_tdata[22*8 +: 64];	 
	    6'h17:  rx_timestamp <= p_axis_tdata[23*8 +: 64];	 
	    6'h18:  rx_timestamp <= p_axis_tdata[24*8 +: 64];	 
	    6'h19:  rx_timestamp <= p_axis_tdata[25*8 +: 64];	 
	    6'h1a:  rx_timestamp <= p_axis_tdata[26*8 +: 64];	 
	    6'h1b:  rx_timestamp <= p_axis_tdata[27*8 +: 64];	 
	    6'h1c:  rx_timestamp <= p_axis_tdata[28*8 +: 64];	 
	    6'h1d:  rx_timestamp <= p_axis_tdata[29*8 +: 64];	 
	    6'h1e:  rx_timestamp <= p_axis_tdata[30*8 +: 64];	 
	    6'h1f:  rx_timestamp <= p_axis_tdata[31*8 +: 64];	 
	    6'h20:  rx_timestamp <= p_axis_tdata[32*8 +: 64];	 
	    6'h21:  rx_timestamp <= p_axis_tdata[33*8 +: 64];	 
	    6'h22:  rx_timestamp <= p_axis_tdata[34*8 +: 64];	 
	    6'h23:  rx_timestamp <= p_axis_tdata[35*8 +: 64];	 
	    6'h24:  rx_timestamp <= p_axis_tdata[36*8 +: 64];	 
	    6'h25:  rx_timestamp <= p_axis_tdata[37*8 +: 64];	 
	    6'h26:  rx_timestamp <= p_axis_tdata[38*8 +: 64];	 
	    6'h27:  rx_timestamp <= p_axis_tdata[39*8 +: 64];	 
	    6'h28:  rx_timestamp <= p_axis_tdata[40*8 +: 64];	 
	    6'h29:  rx_timestamp <= p_axis_tdata[41*8 +: 64];	 
	    6'h2a:  rx_timestamp <= p_axis_tdata[42*8 +: 64];	 
	    6'h2b:  rx_timestamp <= p_axis_tdata[43*8 +: 64];	 
	    6'h2c:  rx_timestamp <= p_axis_tdata[44*8 +: 64];	 
	    6'h2d:  rx_timestamp <= p_axis_tdata[45*8 +: 64];	 
	    6'h2e:  rx_timestamp <= p_axis_tdata[46*8 +: 64];	 
	    6'h2f:  rx_timestamp <= p_axis_tdata[47*8 +: 64];	 
	    6'h30:  rx_timestamp <= p_axis_tdata[48*8 +: 64];	 
	    6'h31:  rx_timestamp <= p_axis_tdata[49*8 +: 64];	 
	    6'h32:  rx_timestamp <= p_axis_tdata[50*8 +: 64];	 
	    6'h33:  rx_timestamp <= p_axis_tdata[51*8 +: 64];	 
	    6'h34:  rx_timestamp <= p_axis_tdata[52*8 +: 64];	 
	    6'h35:  rx_timestamp <= p_axis_tdata[53*8 +: 64];	 
	    6'h36:  rx_timestamp <= p_axis_tdata[54*8 +: 64];	 
	    6'h37:  rx_timestamp <= p_axis_tdata[55*8 +: 64];	 
	    6'h38:  rx_timestamp <= p_axis_tdata[56*8 +: 64];
	    6'h39:  rx_timestamp <= {p_axis_tdata_pre[0*8 +: 8],p_axis_tdata[57*8 +: 56]};
	    6'h3a:  rx_timestamp <= {p_axis_tdata_pre[0*8 +: 16],p_axis_tdata[58*8 +: 48]};
	    6'h3b:  rx_timestamp <= {p_axis_tdata_pre[0*8 +: 24],p_axis_tdata[59*8 +: 40]};
	    6'h3c:  rx_timestamp <= {p_axis_tdata_pre[0*8 +: 32],p_axis_tdata[60*8 +: 32]};
	    6'h3d:  rx_timestamp <= {p_axis_tdata_pre[0*8 +: 40],p_axis_tdata[61*8 +: 24]};
	    6'h3e:  rx_timestamp <= {p_axis_tdata_pre[0*8 +: 48],p_axis_tdata[62*8 +: 16]};
	    6'h3f:  rx_timestamp <= {p_axis_tdata_pre[0*8 +: 56],p_axis_tdata[63*8 +: 8]};
        default:   rx_timestamp <= rx_timestamp;
      endcase
      end
    end
  end     


    sync_gray #(
        .N(64)
    ) sync_gray_0 (
        .clk_a(aclk),
        .count_a(rx_timestamp),
        .clk_b(clk),
        .count_b(rx_time_stamp_conv)
    );

    sync_gray #(
        .N(64)
    ) sync_gray_1 (
        .clk_a(clk),
        .count_a(loc_cnt),
        .clk_b(aclk),
        .count_b(loc_cnt_conv)
    );
 
  
  always @(posedge clk or negedge aresetn) begin
    if (!aresetn) begin
      update_flag <= 1'b0;
    end 
    else begin
      if(update_prog_d2 & !update_prog_d3)  
        update_flag <= 1'b1;
      else
        update_flag <= 1'b0;
    end  
  end

 always @(posedge clk or negedge aresetn) begin
    if (!aresetn) begin
      loc_cnt_pop <= 2'b0;
    end 
    else begin
      loc_cnt_pop <= {loc_cnt_pop[0],update_flag};
    end
  end


  always @(posedge clk or negedge aresetn)
  begin
    if(!aresetn)
      loc_cnt <= 64'd0;
    else if(loc_cnt_pop[1])
      loc_cnt <= rx_time_stamp_conv;
    else     
      loc_cnt <= loc_cnt + 64'd8;
  end
 
  always @(posedge aclk) begin
    if (!aresetn) begin
      time_stamp_pop <= 5'b0;
    end 
    else begin
      time_stamp_pop <= {time_stamp_pop[3:0],start&update_prog};
    end
  end
      


   always @(posedge aclk) begin
    if (!aresetn) begin
      timestamp_value <= 64'b0;
      timestamp_vld <=  1'b0;
    end 
    else begin
      if(time_stamp_pop[4]) begin
        timestamp_vld <= 1'b1;
        if(loc_cnt_conv > rx_timestamp)
          timestamp_value <= loc_cnt_conv - rx_timestamp;
        else
          timestamp_value <= rx_timestamp - loc_cnt_conv;
      end
      else begin
        timestamp_vld <= 1'b0;
      end	
    end
  end       	      
 
endmodule	      
