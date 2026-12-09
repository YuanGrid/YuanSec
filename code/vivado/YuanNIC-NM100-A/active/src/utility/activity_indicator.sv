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
module sfp_led
(
  input clk,
  input reset,
  input mac_rx_vld,
  output sfp_led
);
 
localparam IDLE    = 2'd0;  
localparam CALCUL  = 2'd1;
localparam DUTY_0  = 2'd2;
localparam DUTY_1  = 2'd3;


localparam  DURATION_0 = 31'hEE_6B28;
localparam  DURATION_1 = 31'h1DC_D650;
localparam  DURATION_2 = 31'h3B9_ACA0;

reg [1:0] state;
reg sfp_flag;
reg [31:0] mac_rx_cnt;


assign sfp_led = sfp_flag;

 always @(posedge clk) begin
   if(reset)begin
    sfp_flag <= 1'b0;
    mac_rx_cnt <= 'b0;
    state<= IDLE;
   end
   else begin	
     case (state)
       IDLE: begin
         if (mac_rx_vld) begin
           sfp_flag <= 1'b1;
           state<= CALCUL;
         end
       end

       CALCUL: begin
         mac_rx_cnt <= mac_rx_cnt + 1'b1;
         if (mac_rx_cnt >= DURATION_0) begin
           if(mac_rx_vld)begin		 
             sfp_flag <= 1'b0;
             state<= DUTY_0;
           end
           else begin
             state<= DUTY_1;
           end  
         end
       end
       
       DUTY_0: begin
         mac_rx_cnt <= mac_rx_cnt + 1'b1;
         if (mac_rx_cnt >= DURATION_1) begin
             mac_rx_cnt <= 'b0;
             sfp_flag <= 1'b0;
             state<= IDLE;
         end
       end
       
       DUTY_1: begin
         mac_rx_cnt <= mac_rx_cnt + 1'b1;
         if (mac_rx_cnt == DURATION_1) begin
             sfp_flag <= 1'b0;
         end    
	     else if (mac_rx_cnt >= DURATION_2) begin 
             mac_rx_cnt <= 'b0;
             state<= IDLE;
         end    
       end

       default: begin
         state<= IDLE;
       end	 
     endcase
   end
 end  



endmodule
