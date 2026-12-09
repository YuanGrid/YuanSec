`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// 
// Create Date: 2025/03/05 11:36:21
// Design Name: 
// Module Name: qdma_subsystem_hash_m
// Project Name: 
// Target Devices: 
// Tool Versions: 
// Description: 
// 
// Dependencies: 
// 
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
// 
//////////////////////////////////////////////////////////////////////////////////


module  qdma_subsystem_hash(

  input         p_axis_tvalid,
  input [255:0] p_axis_tdata,
  input         p_axis_tlast,
  input         p_axis_tready,

 (*mark_debug = "true"*)   input [319:0] hash_key,
  (*mark_debug = "true"*)  output        hash_result_valid,
  (*mark_debug = "true"*)  output [31:0] hash_result,
  output reg   arp_icmp_flag,
  input         aclk,
  input         aresetn
);


function [255:0] byte_reverse;
    input [255:0] data_in;
    begin
     byte_reverse = {
        data_in[7:0],   data_in[15:8],  data_in[23:16], data_in[31:24],
        data_in[39:32], data_in[47:40], data_in[55:48], data_in[63:56],
        data_in[71:64], data_in[79:72], data_in[87:80], data_in[95:88],
        data_in[103:96], data_in[111:104], data_in[119:112], data_in[127:120],
        data_in[135:128], data_in[143:136], data_in[151:144], data_in[159:152],
        data_in[167:160], data_in[175:168], data_in[183:176], data_in[191:184],
        data_in[199:192], data_in[207:200], data_in[215:208], data_in[223:216],
        data_in[231:224], data_in[239:232], data_in[247:240], data_in[255:248]
    };
    end
endfunction




localparam ETH_TYPE_ICMP         = 8'h01;
localparam ETH_TYPE_ARP          = 16'h0608;
localparam ETH_TYPE_IP4          = 16'h0008;
localparam ETH_TYPE_IP6          = 16'hDD86;



localparam IDLE                    = 2'd0;
localparam WORK                    = 2'd1; 
localparam TAIL                    = 2'd2; 

reg [1:0] c_state;
reg [1:0] n_state;
 
reg [287:0] input_288bit;
reg [31:0] ret;
reg  rss_start;
reg  rss_result_vld_d1;
reg  rss_result_vld_d2;
reg  rss_result_vld_d3;
reg [31:0] hash_result_d1;
reg [31:0] hash_result_d2;
reg [31:0] hash_result_d3;

wire [15:0] eth_type;
reg  [15:0] eth_type1;
reg  [3:0]  input_len;
wire [255:0] byte_data;
wire [7:0] icmp_type;

assign icmp_type = p_axis_tdata[191:184];
assign eth_type = p_axis_tdata[111:96];
assign byte_data = byte_reverse(p_axis_tdata);

integer i;
integer j;

always @(*) begin
    n_state  = c_state;
    case (c_state)
      IDLE: begin
        if(p_axis_tvalid & p_axis_tready) begin    
             n_state  = WORK; 
        end 
      end	
   
      WORK: begin
        if(p_axis_tvalid & p_axis_tready) begin    
	      if(p_axis_tlast)
             n_state  = IDLE;
           else
             n_state  = TAIL;
        end 
      end	
 
      TAIL: begin
        if(p_axis_tvalid & p_axis_tready & p_axis_tlast) begin    
             n_state  = IDLE;
        end 
      end	
 
      default: begin    
         n_state = IDLE;
      end
    endcase
  end
  

  always @(posedge aclk or negedge aresetn) begin
    if (~aresetn) begin
      c_state  <= IDLE;
    end
    else begin
      c_state  <= n_state;
    end
  end    


    
 always @(posedge aclk or negedge aresetn) begin
    if (~aresetn) begin
      input_288bit <= 288'b0;	
    end
    else begin 
      if(c_state == IDLE)begin
        if(p_axis_tvalid & p_axis_tready) begin 
          if(eth_type == ETH_TYPE_IP4)begin
            input_288bit[31:0]  <= byte_data[2*8 +: 32];
            input_288bit[63:48] <= byte_data[0*8 +: 16];
          end  
          else if(eth_type == ETH_TYPE_IP6)begin
            input_288bit[31:0]  <= byte_data[6*8 +: 32];
            input_288bit[63:32] <= byte_data[2*8 +: 32];
            input_288bit[95:80] <= byte_data[0*8 +: 16];
          end
         end
      end  
      else if(c_state == WORK)begin  
        if(p_axis_tvalid & p_axis_tready) begin 
          if(eth_type1 == ETH_TYPE_IP4)begin
            input_288bit[47:32] <= byte_data[30*8 +: 16];
            input_288bit[95:64] <= byte_data[26*8 +: 32];
          end
          else if(eth_type1 == ETH_TYPE_IP6)begin
            input_288bit[79:64]   <= byte_data[30*8 +: 16];
            input_288bit[127:96]  <= byte_data[26*8 +: 32];
            input_288bit[159:128] <= byte_data[22*8 +: 32];
            input_288bit[191:160] <= byte_data[18*8 +: 32];
            input_288bit[223:192] <= byte_data[14*8 +: 32];
            input_288bit[255:224] <= byte_data[10*8 +: 32];
            input_288bit[271:256] <= byte_data[6*8 +: 16];
            input_288bit[287:272] <= byte_data[8*8 +: 16];
          end  
        end
      end
    end  
  end  

    always @(posedge aclk or negedge aresetn) begin
    if (~aresetn) begin
      rss_start  <= 1'b0;
    end
    else if(c_state == WORK)begin  
       if(p_axis_tvalid & p_axis_tready) begin 
         rss_start  <= 1'b1;
       end
       else begin
         rss_start  <= 1'b0;
       end
     end
     else begin
        rss_start  <= 1'b0;  
     end      
  end 

  always @(posedge aclk or negedge aresetn) begin
    if (~aresetn) begin
      input_len <= 4'd0;
      eth_type1  <= 16'd0;
    end
    else if(c_state == IDLE)begin 
      if(p_axis_tvalid & p_axis_tready) begin 
        eth_type1 <= p_axis_tdata[111:96];
        if(eth_type == ETH_TYPE_ARP)
          input_len <= 4'd0;
        else if(eth_type == ETH_TYPE_IP4)
          input_len <= 4'd3;
        else if(eth_type == ETH_TYPE_IP6)
          input_len <= 4'd9;
      end
    end
  end     
      

 always @(posedge aclk or negedge aresetn) begin
    if (~aresetn) begin
       arp_icmp_flag <= 1'b0;
    end  
    else if(c_state == IDLE)begin 
      if(p_axis_tvalid & p_axis_tready) begin  
         if(eth_type == ETH_TYPE_ARP || icmp_type == ETH_TYPE_ICMP)
            arp_icmp_flag <= 1'b1;
          else
            arp_icmp_flag <= 1'b0;
        end       
      end 
    end   
      
      
      
    always @(*) begin
      if(rss_start)  begin
        ret = 32'b0;
        for (j = 0 ; j < input_len; j = j + 1) begin
          for (i = 0; i < 32; i = i + 1) begin
            if (input_288bit[j*32+i]) begin
              ret = ret ^ ((hash_key[j*32 +: 32]<<(31-i)) | (hash_key[j*32+32 +: 32]>>(i+1)));
            end
          end  
        end
       end
    end 

  always @(posedge aclk or negedge aresetn) begin
    if (~aresetn) begin
      rss_result_vld_d1  <= 1'b0;
      rss_result_vld_d2  <= 1'b0;
      rss_result_vld_d3  <= 1'b0;
      hash_result_d1 <= 32'd0;
      hash_result_d2 <= 32'd0;
      hash_result_d3 <= 32'd0;
    end
    else begin
      rss_result_vld_d1  <= rss_start;
      rss_result_vld_d2  <= rss_result_vld_d1;
      rss_result_vld_d3  <= rss_result_vld_d2;
      hash_result_d1 <= ret;
      hash_result_d2 <= hash_result_d1;
      hash_result_d3 <= hash_result_d2;
    end
   end   
    
  assign  hash_result_valid =  rss_result_vld_d3;
  assign  hash_result = hash_result_d3; 
endmodule
