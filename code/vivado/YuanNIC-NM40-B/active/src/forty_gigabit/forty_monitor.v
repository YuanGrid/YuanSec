// ------------------------------------------------------------------------------
//   (c) Copyright 2020-2021 Xilinx, Inc. All rights reserved.
// 
//   This file contains confidential and proprietary information
//   of Xilinx, Inc. and is protected under U.S. and
//   international copyright and other intellectual property
//   laws.
// 
//   DISCLAIMER
//   This disclaimer is not a license and does not grant any
//   rights to the materials distributed herewith. Except as
//   otherwise provided in a valid license issued to you by
//   Xilinx, and to the maximum extent permitted by applicable
//   law: (1) THESE MATERIALS ARE MADE AVAILABLE \"AS IS\" AND
//   WITH ALL FAULTS, AND XILINX HEREBY DISCLAIMS ALL WARRANTIES
//   AND CONDITIONS, EXPRESS, IMPLIED, OR STATUTORY, INCLUDING
//   BUT NOT LIMITED TO WARRANTIES OF MERCHANTABILITY, NON-
//   INFRINGEMENT, OR FITNESS FOR ANY PARTICULAR PURPOSE; and
//   (2) Xilinx shall not be liable (whether in contract or tort,
//   including negligence, or under any other theory of
//   liability) for any loss or damage of any kind or nature
//   related to, arising under or in connection with these
//   materials, including for any direct, or any indirect,
//   special, incidental, or consequential loss or damage
//   (including loss of data, profits, goodwill, or any type of
//   loss or damage suffered as a result of any action brought
//   by a third party) even if such damage or loss was
//   reasonably foreseeable or Xilinx had been advised of the
//   possibility of the same.
// 
//   CRITICAL APPLICATIONS
//   Xilinx products are not designed or intended to be fail-
//   safe, or for use in any application requiring fail-safe
//   performance, such as life-support or safety devices or
//   systems, Class III medical devices, nuclear facilities,
//   applications related to the deployment of airbags, or any
//   other applications that could lead to death, personal
//   injury, or severe property or environmental damage
//   (individually and collectively, \"Critical
//   Applications\"). Customer assumes the sole risk and
//   liability of any use of Xilinx products in Critical
//   Applications, subject only to applicable laws and
//   regulations governing limitations on product liability.
// 
//   THIS COPYRIGHT NOTICE AND DISCLAIMER MUST BE RETAINED AS
//   PART OF THIS FILE AT ALL TIMES.
//
// 
//
//       Owner:          
//       Revision:       $Id: $
//                       $Author: $
//                       $DateTime: $
//                       $Change: $
//       Description:
//
// 
////------------------------------------------------------------------------------

`timescale 1fs/1fs
////LL MAC TRAFFIC GENERATOR
module l_ethernet_0_pkt_gen_mon(
    input                      gen_clk,
    input                      mon_clk,
    input                      dclk,
    input                      usr_fsm_clk,
    input                      sys_reset,
    input                      restart_tx_rx,
 
//// RX Signals
output wire         rx_reset,
input  wire         user_rx_reset,


//// RX Stats Signals
input  wire [3:0] stat_rx_block_lock,
input  wire [3:0] stat_rx_synced,
input  wire stat_rx_aligned,
input  wire stat_rx_status,
//// TX Signals
output wire         tx_reset,
input  wire         user_tx_reset,
output wire         mac_fsm_reset,
output wire         Dynamic_reset
  
   );



  wire pktgen_enable;

wire [3:0] synced_stat_rx_block_lock;
wire [3:0] synced_stat_rx_synced;
wire synced_stat_rx_aligned;
wire synced_stat_rx_status;
  wire ok_to_start;
  assign ok_to_start = 1'b1;
 

l_ethernet_0_pkt_gen_mon_syncer_level
#(
  .WIDTH       ( 4 )
 ) i_l_ethernet_0_stat_rx_block_lock_syncer (
  .clk           (  usr_fsm_clk  ),
  .reset         (  sys_reset  ),
  .datain        (  stat_rx_block_lock  ),
  .dataout       (  synced_stat_rx_block_lock  )
);

l_ethernet_0_pkt_gen_mon_syncer_level
#(
  .WIDTH       ( 4 )
 ) i_l_ethernet_0_stat_rx_synced_syncer (
  .clk           (  usr_fsm_clk  ),
  .reset         (  sys_reset  ),
  .datain        (  stat_rx_synced  ),
  .dataout       (  synced_stat_rx_synced  )
);

l_ethernet_0_pkt_gen_mon_syncer_level i_l_ethernet_0_stat_rx_aligned_dclk_syncer (
  .clk           (  usr_fsm_clk  ),
  .reset         (  sys_reset  ),
  .datain        (  stat_rx_aligned  ),
  .dataout       (  synced_stat_rx_aligned  )
);



  reg stat_rx_status_int;
  always @(posedge mon_clk)
  begin
      stat_rx_status_int   <= stat_rx_status ;
  end

l_ethernet_0_pkt_gen_mon_syncer_level i_l_ethernet_0_stat_rx_status_syncer (
  .clk           (  usr_fsm_clk  ),
  .reset         (  sys_reset  ),
  .datain        (  stat_rx_status_int  ),
  .dataout       (  synced_stat_rx_status  )
);




l_ethernet_0_mac_support_example_fsm  #(
 .STARTUP_TIME (32'd50_000)
  ) i_l_ethernet_0_EXAMPLE_FSM  (
  .dclk                        (  usr_fsm_clk  ),
  .fsm_reset                   (  sys_reset    ),
  .stat_rx_block_lock          (  synced_stat_rx_block_lock  ),
  .stat_rx_synced              (  synced_stat_rx_synced  ),
  .stat_rx_aligned             (  synced_stat_rx_aligned  ),
  .stat_rx_status              (  synced_stat_rx_status  ),
  .ok_to_start                 (  ok_to_start  ),
  .Dynamic_reset               (  Dynamic_reset ),
  .sys_reset                   (  mac_fsm_reset )
);


  assign tx_reset = mac_fsm_reset;
  assign rx_reset = mac_fsm_reset;





endmodule







module l_ethernet_0_mac_support_example_fsm  #(
  parameter [31:0] STARTUP_TIME = 32'd20_000,
                   VL_LANES_PER_GENERATOR = 4,
                   GENERATOR_COUNT = 1                  // Number of traffic generators being monitored
  )  (
input wire dclk,
input wire fsm_reset,
input wire [VL_LANES_PER_GENERATOR*GENERATOR_COUNT-1:0] stat_rx_block_lock,
input wire [VL_LANES_PER_GENERATOR*GENERATOR_COUNT-1:0] stat_rx_synced,
input wire stat_rx_aligned,
input wire stat_rx_status,
input wire ok_to_start,
output reg Dynamic_reset,
output reg sys_reset

);


localparam [4:0]   NO_START = {5{1'b1}},
                   TEST_START = 5'd0,
                   SUCCESSFUL_COMPLETION = 5'd1,
                   NO_BLOCK_LOCK = 5'd2,
                   PARTIAL_BLOCK_LOCK = 5'd3,
                   INCONSISTENT_BLOCK_LOCK = 5'd4,
                   NO_LANE_SYNC = 5'd5,
                   PARTIAL_LANE_SYNC = 5'd6,
                   INCONSISTENT_LANE_SYNC = 5'd7,
                   NO_ALIGN_OR_STATUS = 5'd8,
                   LOSS_OF_STATUS = 5'd9,
                   TX_TIMED_OUT = 5'd10,
                   NO_DATA_SENT = 5'd11,
                   SENT_COUNT_MISMATCH = 5'd12,
                   BYTE_COUNT_MISMATCH = 5'd13,
                   LBUS_PROTOCOL = 5'd14,
                   BIT_ERRORS_IN_DATA = 5'd15;

/* Parameter definitions of STATE variables for 5 bit state machine */
localparam [4:0]  S0 = 5'b00000,     // S0 = 0
                  S1 = 5'b00001,     // S1 = 1
                  S2 = 5'b00011,     // S2 = 3
                  S3 = 5'b00010,     // S3 = 2
                  S4 = 5'b00110,     // S4 = 6
                  S5 = 5'b00111,     // S5 = 7
                  S6 = 5'b00101,     // S6 = 5
                  S7 = 5'b00100,     // S7 = 4
                  S8 = 5'b01100,     // S8 = 12
                  S9 = 5'b01101,     // S9 = 13
                  S10 = 5'b01111,     // S10 = 15
                  S11 = 5'b01110,     // S11 = 14
                  S12 = 5'b01010,     // S12 = 10
                  S13 = 5'b01011,     // S13 = 11
                  S14 = 5'b01001,     // S14 = 9
                  S15 = 5'b01000,     // S15 = 8
                  S16 = 5'b11000,     // S16 = 24
                  S17 = 5'b11001;     // S17 = 25

localparam [2:0]  SS0 = 3'b000,
				  SS1 = 3'b001,
				  SS2 = 3'b010,
				  SS3 = 3'b011,
				  SS4 = 3'b100,
				  SS5 = 3'b101,
				  SS6 = 3'b110;
  				  

reg [4:0] state ;
reg [31:0] common_timer;

reg [2:0] state2 ;
reg [31:0] common_timer2;



reg [4:0] completion_status;

always @( posedge dclk )
    begin
      if ( fsm_reset == 1'b1 ) begin
        common_timer <= 0;
        state <= S0;
        sys_reset <= 1'b0 ;
        completion_status <= NO_START ;
      end
      else begin :check_loop
        integer i;
        common_timer <= |common_timer ? common_timer - 1 : common_timer;
        case ( state )
          S0: state <= ok_to_start ? S1 : S0;
          S1: begin
                common_timer <= cvt_us ( 32'd10_000 );               // Wait for 10ms...do nothing; settling time for MMCs, oscilators, QPLLs etc.
                completion_status <= TEST_START;
                state <= S2;
              end
          S2: state <= (|common_timer) ? S2 : S3;
          S3: begin
                common_timer <= 3;
                sys_reset <= 1'b1;
                state <= S4;
              end
          S4: state <= (|common_timer) ? S4 : S5;
          S5: begin
                common_timer <= cvt_us( 5 );                    // Allow about 5 us for the reset to propagate into the downstream hardware
                sys_reset <= 1'b0;     // Clear the reset
                state <= S16;
              end
         S16: state <= (|common_timer) ? S16 : S17;
         S17: begin
                common_timer <= cvt_us( STARTUP_TIME );            // Set 20ms wait period
                state <= S6;
              end
          S6: if(|common_timer) state <= |stat_rx_block_lock ? S7 : S6 ;
              else begin
                state <= S15;
                completion_status <= NO_BLOCK_LOCK;
              end
          S7: if(|common_timer) state <= &stat_rx_block_lock ? S8 : S7 ;
              else begin
                state <= S15;
                completion_status <= PARTIAL_BLOCK_LOCK;
              end
          S8: if(|common_timer) begin
                if( ~&stat_rx_block_lock ) begin
                  state <= S15;
                  completion_status <= INCONSISTENT_BLOCK_LOCK;
                end
                else state <= |stat_rx_synced ? S9 : S8 ;
              end
              else begin
                state <= S15;
                completion_status <= NO_LANE_SYNC;
              end
          S9: if(|common_timer) begin
                if( ~&stat_rx_block_lock ) begin
                  state <= S15;
                  completion_status <= INCONSISTENT_BLOCK_LOCK;
                end
                else state <= &stat_rx_synced ? S10 : S9 ;
              end
              else begin
                state <= S15;
                completion_status <= PARTIAL_LANE_SYNC;
              end
          S10: if(|common_timer) begin
                if( ~&stat_rx_block_lock ) begin
                  state <= S15;
                  completion_status <= INCONSISTENT_BLOCK_LOCK;
                end
                else if( ~&stat_rx_synced ) begin
                  state <= S15;
                  completion_status <= INCONSISTENT_LANE_SYNC;
                end
                else begin
                  state <= (stat_rx_aligned && stat_rx_status ) ? S11 : S10 ;
                end
              end
              else begin
                state <= S15;
                completion_status <= NO_ALIGN_OR_STATUS;
              end
          S11: begin
                 state <= S12;
                 common_timer <= cvt_us( 32'd1_000 );            // Set 1ms wait period while aligned
               end
          S12: if(|common_timer) begin
                 if( ~&stat_rx_block_lock || ~&stat_rx_synced || ~stat_rx_aligned || ~stat_rx_status ) begin
                   state <= S15;
                   completion_status <= LOSS_OF_STATUS;
                 end
               end
               else begin
                state <= S13;
                common_timer <= cvt_us( 32'd10_000 );
              end
          S13: if(|common_timer) begin
                 if( ~&stat_rx_block_lock || ~&stat_rx_synced || ~stat_rx_aligned || ~stat_rx_status ) begin
                   state <= S15;
                   completion_status <= LOSS_OF_STATUS;
                 end
               end
               else state <= S14;
          S14: begin
                 state <= S15;
                 completion_status <= SUCCESSFUL_COMPLETION;
               end
          S15: state <= S15;            // Finish and wait forever
        endcase
      end
    end

reg d1_stat_rx_status;
always @( posedge dclk )
begin
	d1_stat_rx_status <= stat_rx_status;
end		
	
always @( posedge dclk )
    begin
      if ( fsm_reset == 1'b1 ) begin
        common_timer2 <= 0;	
	  	state2 <= SS0;
		Dynamic_reset <= 0;
	  end
	  else begin
		common_timer2 <= |common_timer2 ? common_timer2 - 1 : common_timer2;
        case ( state2 )
          SS0 : state2 <= (completion_status == SUCCESSFUL_COMPLETION) ?  SS1 : SS0;
		  SS1 : state2 <= (~stat_rx_status) ? SS2 : SS1;
		  SS2 : begin
					common_timer2  <= 3;
					Dynamic_reset <= 1'b1;
					state2        <= SS3;
				end
		  SS3:  state2 <= (|common_timer2) ? SS3 : SS4;
		  SS4:  begin
					Dynamic_reset <= 1'b0;
					state2        <= SS5;
				end
		  SS5:  begin 
					common_timer2 <= cvt_us (32'd10_000);
				    state2        <= SS6; 
				end
		  SS6:  state2 <= (|common_timer2) ? SS6 : SS0;
		endcase
	  end
	end
					
		  
function [31:0] cvt_us( input [31:0] d );
cvt_us = ( ( d * 300 ) + 3 ) / 4 ;
endfunction

endmodule





module l_ethernet_0_pkt_gen_mon_syncer_level
#(
  parameter WIDTH       = 1,
  parameter RESET_VALUE = 1'b0
 )
(
  input  wire clk,
  input  wire reset,

  input  wire [WIDTH-1:0] datain,
  output wire [WIDTH-1:0] dataout
);

  (* ASYNC_REG = "TRUE" *) reg  [WIDTH-1:0] dataout_reg;
  reg  [WIDTH-1:0] meta_nxt;
  wire [WIDTH-1:0] dataout_nxt;

`ifdef SARANCE_RTL_DEBUG
// pragma translate_off

  integer i;
  integer seed;
  (* ASYNC_REG = "TRUE" *) reg  [WIDTH-1:0] meta;
  (* ASYNC_REG = "TRUE" *) reg  [WIDTH-1:0] meta2;
  reg  [WIDTH-1:0] meta_state;
  reg  [WIDTH-1:0] meta_state_nxt;
  reg  [WIDTH-1:0] last_datain;

  initial seed       = `SEED;
  initial meta_state = {WIDTH{RESET_VALUE}};

  always @*
    begin
      for (i=0; i < WIDTH; i = i + 1)
        begin
          if ( meta_state[i] !== 1'b1 &&
               last_datain[i] !== datain[i] &&
               $dist_uniform(seed,0,9999) < 5000 &&
               meta[i] !== datain[i] )
            begin
              meta_nxt[i]       = meta[i];
              meta_state_nxt[i] = 1'b1;
            end
          else
            begin
              meta_nxt[i]       = datain[i];
              meta_state_nxt[i] = 1'b0;
            end
        end // for

      last_datain = datain;
    end

  always @( posedge clk )
    begin
      meta_state <= meta_state_nxt;
    end


// pragma translate_on
`else
  (* ASYNC_REG = "TRUE" *) reg  [WIDTH-1:0] meta;
  (* ASYNC_REG = "TRUE" *) reg  [WIDTH-1:0] meta2;
  always @*
    begin
      meta_nxt = datain;
    end

`endif

  always @( posedge clk )
    begin
      if ( reset == 1'b1 )
        begin
          meta  <= {WIDTH{RESET_VALUE}};
          meta2 <= {WIDTH{RESET_VALUE}};
        end
      else
        begin
          meta  <= meta_nxt;
          meta2 <= meta;
        end
    end

  assign dataout_nxt = meta2;

  always @( posedge clk )
    begin
      if ( reset == 1'b1 )
        begin
          dataout_reg <= {WIDTH{RESET_VALUE}};
        end
      else
        begin
          dataout_reg <= dataout_nxt;
        end
    end

  assign dataout = dataout_reg;



endmodule // syncer_level

















