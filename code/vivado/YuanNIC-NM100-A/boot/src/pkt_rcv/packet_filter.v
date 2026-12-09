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
module pkt_rx_filter  
(
input         rx_pkt_en,
input         rx_pkt_mix_en,
input         rx_pkt_filter_en,
input         rx_pkt_filter_mode,
input         rx_pkt_filter_relation,
input         rx_pkt_filter_type,
input [127:0] rx_pkt_filter_addr,
input [15:0]  rx_pkt_filter_port,
input [1:0]   rx_filter_sel,
input         p_axis_tvalid,
input [511:0] p_axis_tdata,
input         p_axis_tlast,
input [5:0]   p_axis_tkeep,
input         p_axis_tuser,
output        drop_flag,
output reg        d_axis_tvalid,
output reg [511:0]d_axis_tdata,
output reg        d_axis_tlast,
output reg [5:0]  d_axis_tkeep,
output reg        d_axis_tuser,
output            timestamp_valid,
output [63:0]     timestamp_delay,
input         aclk,
input         aresetn,
input         clk,
output [2:0]  filter_state,
output        dstip_ok,
output        dstport_ok
);

localparam IDLE                    = 3'd0;
localparam HOLD                    = 3'd1; 
localparam RX_MIX_PKT              = 3'd2; 
localparam RX_FILTER_PKT           = 3'd3; 
localparam RX_FILTER_PKT_FOLLOW    = 3'd4; 


localparam IPV4_ADDR_OFFSET = 30; 
localparam IPV4_ADDR_LEN    = 4; 
localparam IPV6_ADDR_OFFSET = 10; 
localparam IPV6_ADDR_LEN    = 16; 
localparam IPV4_PORT_OFFSET = 26; 
localparam IPV4_PORT_LEN    = 2; 
localparam IPV6_PORT_OFFSET = 6; 
localparam IPV6_PORT_LEN    = 2; 



reg [2:0] c_state;
reg [2:0] n_state;
reg  ip_addr_ok;
reg  port_ok;
reg  calculate_rel;
reg  rx_pkt_drop;  
reg  mix_flag;
reg [1:0] filter_sel;
reg drop_ok;
reg start;
reg stop;

reg [5:0]   p_axis_tkeep_d1;    
reg         p_axis_tuser_d1;
reg         p_axis_tvalid_d1;   
reg         p_axis_tlast_d1;    
reg [511:0] p_axis_tdata_d1;  

//assign   pass_flag   = calculate_rel ?  (ip_addr_ok && port_ok) : (ip_addr_ok || port_ok);
//assign   drop_flag   = rx_pkt_drop ? (ip_addr_ok && port_ok) : mix_flag ? 0 : (!pass_flag);
assign   drop_flag   = drop_ok;
assign   filter_state = c_state;
assign   dstip_ok = ip_addr_ok;
assign   dstport_ok = port_ok;

always @(*) begin
    n_state  = c_state;
    case (c_state)
      IDLE: begin
	    if (rx_pkt_en)  begin
           n_state    = HOLD;
        end 
      end 

      HOLD: begin
        if (!rx_pkt_mix_en && rx_pkt_filter_en) 
          n_state  = RX_FILTER_PKT;
	    else  
          n_state  = RX_MIX_PKT;
       end

      RX_MIX_PKT: begin
        if(p_axis_tvalid) begin    
	      if(!p_axis_tlast)begin
            n_state  = RX_FILTER_PKT_FOLLOW;
          end  
	    end     
        if(!rx_pkt_en)begin
	      n_state = IDLE;
        end 
      end
      
      RX_FILTER_PKT: begin
	   if(p_axis_tvalid) begin    
	      if(!p_axis_tlast)begin
            n_state  = RX_FILTER_PKT_FOLLOW;
          end  
	    end     
         if(!rx_pkt_en)begin
	       n_state = IDLE;
         end  
      end
      
      RX_FILTER_PKT_FOLLOW: begin
	    if(p_axis_tvalid && p_axis_tlast)begin
	      if(rx_pkt_mix_en)
             n_state  = RX_MIX_PKT;
	      else if(rx_pkt_filter_en)
             n_state  = RX_FILTER_PKT;
	      else
             n_state  = RX_MIX_PKT;
	    end    
      end

      default: begin    
         n_state = IDLE;
      end
    endcase
  end

  always @(posedge aclk) begin
    if (~aresetn) begin
      c_state  <= IDLE;
    end
    else begin
      c_state  <= n_state;
    end
  end


  always @(posedge aclk) begin
    if (~aresetn) begin
	filter_sel <= 2'b00;
    end
    else begin
      if(c_state == HOLD) begin
	  filter_sel <= rx_filter_sel;
      end 
    end
  end    


  always @(posedge aclk) begin
    if (~aresetn) begin
	ip_addr_ok <= 1'b0;
    end
    else begin
      if(c_state == RX_FILTER_PKT) begin
        if(filter_sel[0] == 1)begin
	      if(p_axis_tvalid )begin
            if(rx_pkt_filter_type == 0)begin	  
	          if(p_axis_tdata[(IPV4_ADDR_OFFSET*8) +: (IPV4_ADDR_LEN*8)] == rx_pkt_filter_addr[127:96])
	 	        ip_addr_ok <= 1'b1;
	          else
	 	        ip_addr_ok <= 1'b0;
            end
	        else begin
              if(p_axis_tdata[(IPV6_ADDR_OFFSET*8) +: (IPV6_ADDR_LEN*8)] == rx_pkt_filter_addr)
	 	        ip_addr_ok <= 1'b1;
	          else
	 	        ip_addr_ok <= 1'b0;
	        end 
          end
        end  
	    else begin  
	      ip_addr_ok <= 1'b0;
        end 
      end	 
    end
  end


  always @(posedge aclk) begin
    if (~aresetn) begin
       port_ok <= 1'b0;
    end
    else begin
      if(c_state == RX_FILTER_PKT) begin
        if(filter_sel[1] == 1)begin
	      if(p_axis_tvalid )begin
            if(rx_pkt_filter_type == 0)begin		  
              if(p_axis_tdata[(IPV4_PORT_OFFSET*8) +: (IPV4_PORT_LEN*8)] == rx_pkt_filter_port)
	 	        port_ok <= 1'b1;
	          else
	 	        port_ok <= 1'b0;
             end
	         else begin
               if(p_axis_tdata[(IPV6_PORT_OFFSET*8) +: (IPV6_PORT_LEN*8)] == rx_pkt_filter_port)
	 	         port_ok <= 1'b1;
	           else
	 	         port_ok <= 1'b0;
             end
           end
         end 
	     else begin  
           port_ok <= 1'b0;
         end  
       end	 
     end
   end


  always @(posedge aclk) begin
    if (~aresetn) begin 
	 calculate_rel <= 1'b0 ;
         rx_pkt_drop   <= 1'b0 ;
    end
    else begin
      if(c_state == RX_FILTER_PKT) begin
	  calculate_rel <= rx_pkt_filter_relation;
          rx_pkt_drop   <= rx_pkt_filter_mode;
       end
      else if (c_state == RX_MIX_PKT) begin
          rx_pkt_drop   <= 1'b0;
      end	  
    end
  end  


  always @(posedge aclk) begin
    if (~aresetn) begin 
	 mix_flag <= 1'b0 ;
    end
    else begin
      if (c_state == RX_MIX_PKT) 
	    mix_flag <= 1'b1 ;
      else if(c_state == IDLE)
	    mix_flag <= 1'b0 ;
    end
  end  

  always @(posedge aclk) begin
    if (~aresetn) begin 
	 drop_ok <= 1'b0 ;
    end
    else begin
      if(c_state == IDLE) begin
	    drop_ok <= 1'b1 ;
      end
      else begin
        if(rx_pkt_drop) begin
          if(calculate_rel) 
            drop_ok <= ip_addr_ok & port_ok;
          else  
            drop_ok <= ip_addr_ok | port_ok;
        end	
        else begin
          if(mix_flag) begin
            drop_ok <= 'b0 ;
          end
          else if(calculate_rel) begin
            drop_ok <= !(ip_addr_ok & port_ok);
          end   
          else begin
            drop_ok <= !(ip_addr_ok | port_ok);
          end
        end 	
      end	
    end
  end  


  always @(posedge aclk) begin
    if (~aresetn) begin
	start <= 1'b0;
    end
    else begin
      if(c_state == RX_MIX_PKT || c_state == RX_FILTER_PKT ||  c_state == RX_FILTER_PKT_FOLLOW) begin
      	 if(p_axis_tvalid && p_axis_tlast)
      	   start <= 1'b1;
      	 else
      	   start <= 1'b0;
      end   
      else begin
        start <= 1'b0;
      end
    end
  end    
   
   always @(posedge aclk) begin
    if (~aresetn) begin
	stop <= 1'b0;
    end
    else begin
      if(c_state == HOLD) 
        stop <= 1'b1;
      else 
        stop <= 1'b0;
    end
  end 

  always @(posedge aclk) begin
    if (~aresetn) begin 
      d_axis_tvalid    <= 1'b0; 
      d_axis_tdata     <= 512'b0;
      d_axis_tlast     <= 1'b0;
      d_axis_tkeep     <= 6'b0;
      d_axis_tuser     <= 1'b0;
      p_axis_tvalid_d1 <= 1'b0; 
      p_axis_tdata_d1  <= 512'b0;
      p_axis_tlast_d1  <= 1'b0;
      p_axis_tkeep_d1  <= 6'b0;
      p_axis_tuser_d1  <= 1'b0;
    end
    else begin
      if(c_state == RX_MIX_PKT || c_state == RX_FILTER_PKT ||  c_state == RX_FILTER_PKT_FOLLOW) begin
        p_axis_tvalid_d1 <= p_axis_tvalid; 
        p_axis_tdata_d1  <= p_axis_tdata;
        p_axis_tlast_d1  <= p_axis_tlast;
        p_axis_tkeep_d1  <= p_axis_tkeep;
        p_axis_tuser_d1  <= p_axis_tuser;    
        d_axis_tvalid <= p_axis_tvalid_d1; 
        d_axis_tdata  <= p_axis_tdata_d1;
        d_axis_tlast  <= p_axis_tlast_d1;
        d_axis_tkeep  <= p_axis_tkeep_d1;
        d_axis_tuser  <= p_axis_tuser_d1; 
      end
      else begin     
        p_axis_tvalid_d1 <= 1'b0; 
        p_axis_tdata_d1  <= 512'b0;
        p_axis_tlast_d1  <= 1'b0;
        p_axis_tkeep_d1  <= 6'b0;
        p_axis_tuser_d1  <= 1'b0;
        d_axis_tvalid <= p_axis_tvalid_d1; 
        d_axis_tdata  <= p_axis_tdata_d1;
        d_axis_tlast  <= p_axis_tlast_d1;
        d_axis_tkeep  <= p_axis_tkeep_d1;
        d_axis_tuser  <= p_axis_tuser_d1;       
      end
    end
  end

timestamp_calc timestamp_calc_inst(
.start                  (start),
.stop                   (stop),
.p_axis_tdata           (p_axis_tdata_d1),
.p_axis_tdata_pre       (p_axis_tdata_tdata),
.p_axis_tkeep           (p_axis_tkeep_d1), 
.timestamp_valid        (timestamp_valid),
.timestamp_delay        (timestamp_delay),
.aclk                   (aclk),
.aresetn                (aresetn),
.clk                    (clk)
);	
  
endmodule
