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
// Address range: 0x0000 - 0x0FFF
// Address width: 12-bit
//
// Register description
// -----------------------------------------------------------------------------
//  Address | Mode |          Description
// -----------------------------------------------------------------------------
//   0x000  |  RO  | Build timestamp register
// -----------------------------------------------------------------------------
//   0x004  |  WO  | System reset register
// -----------------------------------------------------------------------------
//   0x008  |  RO  | System status register
// -----------------------------------------------------------------------------
//   0x00C  |  WO  | Shell reset register
// -----------------------------------------------------------------------------
//   0x010  |  RO  | Shell status register
// -----------------------------------------------------------------------------
//   0x014  |  WO  | User reset register
// -----------------------------------------------------------------------------
//   0x018  |  RO  | User status register
// -----------------------------------------------------------------------------

//speed_unknow  = 0x0
//speed_10m     = 0x1
//speed_100m    = 0x2
//speed_1g      = 0x4
//speed_10g     = 0x8
//speed_40g     = 0x10
//speed_100g    = 0x20
//speed_50g     = 0x40
//speed_25g     = 0x80
//speed_200g    = 0x100
//speed_400g    = 0x200

`timescale 1ns/1ps
module system_config_register #(
  parameter [31:0] BUILD_TIMESTAMP = 32'h01010000,
  parameter [15:0] BUILD_PF0_PORT_NUMBER = 16'd1,
  parameter [15:0] BUILD_PF1_PORT_NUMBER = 16'd1,
  parameter [15:0] BUILD_PF2_PORT_NUMBER = 16'd1,
  parameter [15:0] BUILD_PF3_PORT_NUMBER = 16'd1,
  parameter        NUM_CMAC_PORT    = 2
  
  
) (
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

  output [31:0] shell_rstn,
  input  [31:0] shell_rst_done,
  output [31:0] user_rstn,
  input  [31:0] user_rst_done,
  
  input  [15:0] port_speed_mod,
  output        statis_cnt_clear_en,
  output        mac_speed_select,

  input  [63:0] debug_h2c_tready_sum_cnt,  
  input  [63:0] debug_c2h_tready_sum_cnt,
  input  [31:0] debug_h2c_tready_cnt,
  input  [31:0] debug_c2h_tready_cnt,  
  input  [63:0] debug_c2h_drop_sum_cnt,  
  input  [63:0]  debug_qdma0_tx_axis_tlast_cnt, 
  input  [63:0]  debug_qdma1_tx_axis_tlast_cnt, 
  input  [63:0]  debug_qdma2_tx_axis_tlast_cnt, 
  input  [63:0]  debug_qdma3_tx_axis_tlast_cnt, 
  input  [63:0]  debug_qdma0_rx_axis_tlast_cnt, 
  input  [63:0]  debug_qdma1_rx_axis_tlast_cnt, 
  input  [63:0]  debug_qdma2_rx_axis_tlast_cnt, 
  input  [63:0]  debug_qdma3_rx_axis_tlast_cnt,
  input  [63:0]  debug_qdma0_tx_axis_byte_cnt, 
  input  [63:0]  debug_qdma1_tx_axis_byte_cnt, 
  input  [63:0]  debug_qdma2_tx_axis_byte_cnt, 
  input  [63:0]  debug_qdma3_tx_axis_byte_cnt, 
  input  [63:0]  debug_qdma0_rx_axis_byte_cnt, 
  input  [63:0]  debug_qdma1_rx_axis_byte_cnt, 
  input  [63:0]  debug_qdma2_rx_axis_byte_cnt, 
  input  [63:0]  debug_qdma3_rx_axis_byte_cnt, 
  input  [63:0]  debug_mac0_tx_axis_tlast_cnt, 
  input  [63:0]  debug_mac1_tx_axis_tlast_cnt, 
  input  [63:0]  debug_mac2_tx_axis_tlast_cnt, 
  input  [63:0]  debug_mac3_tx_axis_tlast_cnt, 
  input  [63:0]  debug_mac0_rx_axis_tlast_cnt, 
  input  [63:0]  debug_mac1_rx_axis_tlast_cnt, 
  input  [63:0]  debug_mac2_rx_axis_tlast_cnt,  
  input  [63:0]  debug_mac3_rx_axis_tlast_cnt, 
  input  [63:0]  debug_cmac0_adapter_tlast_cnt,
  input  [63:0]  debug_cmac1_adapter_tlast_cnt,
  input  [63:0]  debug_cmac2_adapter_tlast_cnt,
  input  [63:0]  debug_cmac3_adapter_tlast_cnt,

  input  [63:0]  debug_pkt0_rx_cnt,
  input  [63:0]  debug_pkt1_rx_cnt,
  input  [63:0]  debug_pkt2_rx_cnt,
  input  [63:0]  debug_pkt3_rx_cnt,
  output reg [NUM_CMAC_PORT*9-1:0]    ctl_tx_pause_req    ,
  output reg [NUM_CMAC_PORT-1:0]      ctl_tx_resend_pause ,
  input      [NUM_CMAC_PORT*9-1:0]    stat_rx_pause_req   ,
  output reg [NUM_CMAC_PORT*9-1:0]    mac_pause_enable    ,

  input  [63:0]  cpl_fifo_wr_en_cnt,
  input  [63:0]  cpl_fifo_rd_en_cnt,
  
  input  [9:0]   fpga_temp,
  
  
  input          link_up0,
  input          link_up1,
  input          link_up2,
  input          link_up3, 
  input          stat_rx_local_fault_0,                        
  input          stat_rx_local_fault_1,                        
  input          stat_rx_local_fault_2,                        
  input          stat_rx_local_fault_3,                        
  input          stat_rx_block_lock_0,                          
  input          stat_rx_block_lock_1,                          
  input          stat_rx_block_lock_2,                          
  input          stat_rx_block_lock_3,                          
  input          stat_rx_remote_fault_0,                      
  input          stat_rx_remote_fault_1,                      
  input          stat_rx_remote_fault_2,                      
  input          stat_rx_remote_fault_3,                      
	
  input  [63:0]  debug_rx_packet_bad_fcs_0,
  input  [63:0]  debug_rx_packet_bad_fcs_1,	
  input  [63:0]  debug_rx_packet_bad_fcs_2,
  input  [63:0]  debug_rx_packet_bad_fcs_3,	
  input  [63:0]  debug_tx_frame_error_0,
  input  [63:0]  debug_tx_frame_error_1,	
  input  [63:0]  debug_tx_frame_error_2,	
  input  [63:0]  debug_tx_frame_error_3,  
  
  output [63:0]  gtime_value,
  output         gtime_set,
  output  [3:0]  rocev2_stamp_en,
  
  input         aclk,
  input         aresetn
);

  localparam C_ADDR_W = 12;

  // Register address
  localparam REG_DATE            = 12'h000;
  localparam REG_SYSTEM_RST      = 12'h004;
  localparam REG_SYSTEM_STATUS   = 12'h008;
  localparam REG_SHELL_RST       = 12'h00C;
  localparam REG_SHELL_STATUS    = 12'h010;
  localparam REG_USER_RST        = 12'h014;
  localparam REG_USER_STATUS     = 12'h018;

  localparam REG_TIMESTAMP_S     = 12'h01C;
  localparam REG_TIMESTAMP_M     = 12'h020;
  localparam REG_TIMESTAMP_H     = 12'h024;
  localparam REG_TIMESTAMP_En    = 12'h028;  
  localparam REG_VERSION         = 12'h02C;
  localparam REG_TIME            = 12'h034;
  
  localparam REG_FPGA_TEMPER     = 12'h038;
  
  localparam REG_PF0_PORT_NUMBER = 12'h040;  
  localparam REG_PF1_PORT_NUMBER = 12'h044;    
  localparam REG_PF2_PORT_NUMBER = 12'h048;
  localparam REG_PF3_PORT_NUMBER = 12'h04C;  
  localparam REG_PORT_SPEED      = 12'h050;
  localparam PORT_SPEED_SELECT   = 12'h054;
  
  localparam REG_ROCEV2_EN_0     = 12'h060;
  localparam REG_ROCEV2_EN_1     = 12'h064;
  localparam REG_ROCEV2_EN_2     = 12'h068;
  localparam REG_ROCEV2_EN_3     = 12'h06C;
  
  localparam REG_TX_PFC0         = 12'h070; 
  localparam REG_TX_PFC1         = 12'h074; 
  localparam REG_TX_PFC2         = 12'h078; 
  localparam REG_TX_PFC3         = 12'h07C; 

  localparam MAC_PAUSE_ENABLE_AD0= 12'h080;
  localparam MAC_PAUSE_ENABLE_AD1= 12'h084;
  localparam MAC_PAUSE_ENABLE_AD2= 12'h088;
  localparam MAC_PAUSE_ENABLE_AD3= 12'h08C;
  
  //localparam FPGA_BUILD_DATE        = 32'h2025_0120;
  //localparam FPGA_VERSION           = 32'h0004_010C;
  // Regsiters
  wire [31:0] fpga_build_date;
  wire [31:0] fpga_build_time;
  
  wire [3:0] speed_bits  = 4'd0;; // 0: 10G, 1:25G 3:100G,others reversed
  wire [3:0] ports_bits   = 4'd4;  //  num of ports
  wire [1:0] iftype_bits  = 2'd0; //  0:  FIRBE , 1:COPPER 2: WIFI
  wire [1:0] brdtype_bits = 2'd0;  // 0:"27L" 1:"47L"
  wire [3:0] hw_ver_bits  = 4'd1;   //  0:"A",1:"B"....
  
  wire [31:0] fpgabrd_version = {16'd0,speed_bits,ports_bits,iftype_bits,brdtype_bits,hw_ver_bits}; 

  
  reg          [31:0] reg_build_timestamp;
  reg                 reg_system_rst;
  reg                 reg_system_status;
  reg          [31:0] reg_shell_rst;
  reg          [31:0] reg_shell_status;
  reg          [31:0] reg_user_rst;
  reg          [31:0] reg_user_status;

  reg          [31:0] shell_rst_last;
  reg          [31:0] user_rst_last;
  reg                 system_rst_last;
  wire                system_rst;
  wire                system_rst_done;
  
  wire                reg_en;
  wire                reg_we;
  wire [C_ADDR_W-1:0] reg_addr;
  wire         [31:0] reg_din;
  reg          [31:0] reg_dout;

  reg          [31:0] reg_build_timestamp_s;
  reg          [31:0] reg_build_timestamp_min;
  reg          [31:0] reg_build_timestamp_hour;
  reg          [2:0]  reg_build_timestamp_en;  
  
  reg                 reg_statis_cnt_clear_en;
  
  reg          [15:0] reg_pf0_port_number = BUILD_PF0_PORT_NUMBER;
  reg          [15:0] reg_pf1_port_number = BUILD_PF1_PORT_NUMBER;  
  reg          [15:0] reg_pf2_port_number = BUILD_PF2_PORT_NUMBER;  
  reg          [15:0] reg_pf3_port_number = BUILD_PF3_PORT_NUMBER;
  reg          [15:0] reg_port_speed;  
  reg          reg_port_speed_select; //0:25G 1:10G
  
  assign statis_cnt_clear_en = reg_statis_cnt_clear_en;
  
  build_datetime #(0) build_stamp(fpga_build_date,fpga_build_time);  
  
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

    .axil_aclk      (aclk),
    .axil_aresetn   (aresetn),
    .reg_clk        (aclk),
    .reg_rstn       (aresetn)
  );
  
  reg [3:0] reg_rdma_stamp_en;
  always@(posedge aclk) begin
    if(~aresetn)
        reg_rdma_stamp_en <= 4'b0000;
    else if(reg_en && reg_we && reg_addr == REG_ROCEV2_EN_0)
        reg_rdma_stamp_en[0] <= reg_din[0];
    else if(reg_en && reg_we && reg_addr == REG_ROCEV2_EN_1)
        reg_rdma_stamp_en[1] <= reg_din[0];
    else if(reg_en && reg_we && reg_addr == REG_ROCEV2_EN_2)
        reg_rdma_stamp_en[2] <= reg_din[0];
    else if(reg_en && reg_we && reg_addr == REG_ROCEV2_EN_3)
        reg_rdma_stamp_en[3] <= reg_din[0];
  end
  assign rocev2_stamp_en = reg_rdma_stamp_en;

  generate
    for (genvar i=0 ; i<NUM_CMAC_PORT ; i=i+1) begin
      always @(posedge aclk ) begin
        if(!aresetn)
          ctl_tx_pause_req[i*9+:9] <= 9'h000;
        else if(reg_en && reg_we && reg_addr == REG_TX_PFC0+i*4)
          ctl_tx_pause_req[i*9+:9] <= reg_din[8] ? 9'h100 : {1'b0,reg_din[7:0]};
      end

      always @(posedge aclk ) begin
        if(reg_en && reg_we && reg_addr == REG_TX_PFC0+i*4 && reg_din[12]==1'b1)
          ctl_tx_resend_pause[i] <= 1'b1;
        else 
          ctl_tx_resend_pause[i] <= 1'b0;
      end

      always @(posedge aclk ) begin
        if(~aresetn)
          mac_pause_enable[i*9+:9] <= 9'h000;
        else if(reg_en && reg_we && reg_addr == MAC_PAUSE_ENABLE_AD0+i*4)
          mac_pause_enable[i*9+:9] <= reg_din[8:0];
        end
    end
  endgenerate

  always @(posedge aclk) begin
    if (~aresetn) begin
      reg_dout <= 0;
    end
    else if (reg_en && ~reg_we) begin
      case (reg_addr)
        REG_DATE: begin
          reg_dout <= fpga_build_date;
        end
        REG_SYSTEM_STATUS: begin
          reg_dout <= {31'b0, reg_system_status};
        end
        REG_SHELL_STATUS: begin
          reg_dout <= reg_shell_status;
        end
        REG_USER_STATUS: begin
          reg_dout <= reg_user_status;
        end
		REG_TIMESTAMP_S: begin
		  reg_dout <= reg_build_timestamp_s;
		end
		REG_TIMESTAMP_M: begin
		  reg_dout <= reg_build_timestamp_min;
		end		
		REG_TIMESTAMP_H: begin
		  reg_dout <= reg_build_timestamp_hour;
		end		
		REG_TIMESTAMP_En: begin
		  reg_dout <= reg_build_timestamp_en;
		end
        
        REG_VERSION: begin
          reg_dout <= fpgabrd_version;
        end
        
        REG_TIME: begin
          reg_dout <= fpga_build_time;
        end
		
		REG_FPGA_TEMPER : begin
          reg_dout <= {21'd0,fpga_temp};
        end			

		REG_PF0_PORT_NUMBER: begin
		  reg_dout <= reg_pf0_port_number;
		end		
		REG_PF1_PORT_NUMBER: begin
		  reg_dout <= reg_pf1_port_number;
		end		
		REG_PF2_PORT_NUMBER: begin
		  reg_dout <= reg_pf2_port_number;
		end				
		REG_PF3_PORT_NUMBER: begin
		  reg_dout <= reg_pf3_port_number;
		end				
		REG_PORT_SPEED: begin
		  reg_dout <= port_speed_mod;
		end	
		
		PORT_SPEED_SELECT: begin
		  reg_dout <= reg_port_speed_select;
		end	
		REG_ROCEV2_EN_0:begin
		  reg_dout <= {31'd0,reg_rdma_stamp_en[0]};
		end
		REG_ROCEV2_EN_1:begin
		  reg_dout <= {31'd0,reg_rdma_stamp_en[1]};
		end
		REG_ROCEV2_EN_2:begin
		  reg_dout <= {31'd0,reg_rdma_stamp_en[2]};
		end
		REG_ROCEV2_EN_3:begin
		  reg_dout <= {31'd0,reg_rdma_stamp_en[3]};
		end	
    REG_TX_PFC0:begin 
		  reg_dout <= {7'd0,stat_rx_pause_req[0*9+:9],3'b0,ctl_tx_resend_pause[0],3'b0,ctl_tx_pause_req[0*9+:9]};
		end

    REG_TX_PFC1:begin
		  reg_dout <= {7'd0,stat_rx_pause_req[1*9+:9],3'b0,ctl_tx_resend_pause[1],3'b0,ctl_tx_pause_req[1*9+:9]};
		end
    REG_TX_PFC2:begin 
		  reg_dout <= {7'd0,stat_rx_pause_req[2*9+:9],3'b0,ctl_tx_resend_pause[2],3'b0,ctl_tx_pause_req[2*9+:9]};
		end

    REG_TX_PFC3:begin
		  reg_dout <= {7'd0,stat_rx_pause_req[3*9+:9],3'b0,ctl_tx_resend_pause[3],3'b0,ctl_tx_pause_req[3*9+:9]};
		end

    MAC_PAUSE_ENABLE_AD0:begin
		  reg_dout <= {31'd0,mac_pause_enable[0*9+:9]};
		end

    MAC_PAUSE_ENABLE_AD1:begin
		  reg_dout <= {31'd0,mac_pause_enable[1*9+:9]};
		end
    MAC_PAUSE_ENABLE_AD2:begin
		  reg_dout <= {31'd0,mac_pause_enable[2*9+:9]};
		end

    MAC_PAUSE_ENABLE_AD3:begin
		  reg_dout <= {31'd0,mac_pause_enable[3*9+:9]};
		end

		12'h030: begin
		  reg_dout <= {30'd0,reg_statis_cnt_clear_en};
		end	
		
		12'h0F8: begin
		  reg_dout <= {debug_c2h_drop_sum_cnt[31:0]};
		end  
		
		12'h0FC: begin
		  reg_dout <= {debug_c2h_drop_sum_cnt[63:32]};
		end  
		
        12'h100: begin
		  reg_dout <= {debug_h2c_tready_sum_cnt[31:0]};
		end
		
        12'h104: begin
		  reg_dout <= {debug_h2c_tready_sum_cnt[63:32]};
		end		
		
        12'h108: begin
		  reg_dout <= {debug_c2h_tready_sum_cnt[31:0]};
		end
		
        12'h10c: begin
		  reg_dout <= {debug_c2h_tready_sum_cnt[63:32]};
		end			

        12'h110: begin
		  reg_dout <= {debug_h2c_tready_cnt[31:0]};
		end
		
        12'h114: begin
		  reg_dout <= {debug_c2h_tready_cnt[31:0]};
		end	

        12'h118: begin
		  reg_dout <= {debug_qdma0_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h11c: begin
		  reg_dout <= {debug_qdma0_tx_axis_tlast_cnt[63:32]};
		end		

        12'h120: begin
		  reg_dout <= {debug_qdma1_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h124: begin
		  reg_dout <= {debug_qdma1_tx_axis_tlast_cnt[63:32]};
		end	

        12'h128: begin
		  reg_dout <= {debug_qdma2_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h12c: begin
		  reg_dout <= {debug_qdma2_tx_axis_tlast_cnt[63:32]};
		end	

        12'h130: begin
		  reg_dout <= {debug_qdma3_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h134: begin
		  reg_dout <= {debug_qdma3_tx_axis_tlast_cnt[63:32]};
		end	

	    12'h138: begin
		  reg_dout <= {debug_qdma0_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h13c: begin
		  reg_dout <= {debug_qdma0_rx_axis_tlast_cnt[63:32]};
		end		

        12'h140: begin
		  reg_dout <= {debug_qdma1_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h144: begin
		  reg_dout <= {debug_qdma1_rx_axis_tlast_cnt[63:32]};
		end	

        12'h148: begin
		  reg_dout <= {debug_qdma2_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h14c: begin
		  reg_dout <= {debug_qdma2_rx_axis_tlast_cnt[63:32]};
		end	

        12'h150: begin
		  reg_dout <= {debug_qdma3_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h154: begin
		  reg_dout <= {debug_qdma3_rx_axis_tlast_cnt[63:32]};
		end	
	
	    12'h158: begin
		  reg_dout <= {debug_mac0_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h15c: begin
		  reg_dout <= {debug_mac0_tx_axis_tlast_cnt[63:32]};
		end		

        12'h160: begin
		  reg_dout <= {debug_mac1_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h164: begin
		  reg_dout <= {debug_mac1_tx_axis_tlast_cnt[63:32]};
		end	

        12'h168: begin
		  reg_dout <= {debug_mac2_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h16c: begin
		  reg_dout <= {debug_mac2_tx_axis_tlast_cnt[63:32]};
		end	

        12'h170: begin
		  reg_dout <= {debug_mac3_tx_axis_tlast_cnt[31:0]};
		end
		
        12'h174: begin
		  reg_dout <= {debug_mac3_tx_axis_tlast_cnt[63:32]};
		end	

	    12'h178: begin
		  reg_dout <= {debug_mac0_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h17c: begin
		  reg_dout <= {debug_mac0_rx_axis_tlast_cnt[63:32]};
		end		

        12'h180: begin
		  reg_dout <= {debug_mac1_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h184: begin
		  reg_dout <= {debug_mac1_rx_axis_tlast_cnt[63:32]};
		end	

        12'h188: begin
		  reg_dout <= {debug_mac2_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h18c: begin
		  reg_dout <= {debug_mac2_rx_axis_tlast_cnt[63:32]};
		end	

        12'h190: begin
		  reg_dout <= {debug_mac3_rx_axis_tlast_cnt[31:0]};
		end
		
        12'h194: begin
		  reg_dout <= {debug_mac3_rx_axis_tlast_cnt[63:32]};
		end	
	 
        12'h198: begin
		  reg_dout <= {debug_cmac0_adapter_tlast_cnt[31:0]};
		end
		
        12'h19c: begin
		  reg_dout <= {debug_cmac0_adapter_tlast_cnt[63:32]};
		end		

        12'h1a0: begin
		  reg_dout <= {debug_cmac1_adapter_tlast_cnt[31:0]};
		end
		
        12'h1a4: begin
		  reg_dout <= {debug_cmac1_adapter_tlast_cnt[63:32]};
		end	

        12'h1a8: begin
		  reg_dout <= {debug_cmac2_adapter_tlast_cnt[31:0]};
		end
		
        12'h1ac: begin
		  reg_dout <= {debug_cmac2_adapter_tlast_cnt[63:32]};
		end	

        12'h1b0: begin
		  reg_dout <= {debug_cmac3_adapter_tlast_cnt[31:0]};
		end
		
        12'h1b4: begin
		  reg_dout <= {debug_cmac3_adapter_tlast_cnt[63:32]};
		end	
		
		12'h1b8: begin
		  reg_dout <= {24'd0,stat_rx_remote_fault_3,stat_rx_remote_fault_2,stat_rx_remote_fault_1,stat_rx_remote_fault_0,stat_rx_local_fault_3,stat_rx_local_fault_2,stat_rx_local_fault_1,stat_rx_local_fault_0};
		end

		12'h1bc: begin
		  reg_dout <= {28'd0,link_up3,link_up2,link_up1,link_up0};
		end		

		12'h1c0: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_0[31:0]};
		end			
		
		12'h1c4: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_0[63:32]};
		end	

		12'h1c8: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_1[31:0]};
		end			
		
		12'h1cc: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_1[63:32]};
		end			
		
		12'h1d0: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_2[31:0]};
		end			
		
		12'h1d4: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_2[63:32]};
		end	
		
		12'h1d8: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_3[31:0]};
		end			
		
		12'h1dc: begin
		  reg_dout <= {debug_rx_packet_bad_fcs_3[63:32]};
		end	

		12'h1e0: begin
		  reg_dout <= {debug_tx_frame_error_0[31:0]};
		end			
		
		12'h1e4: begin
		  reg_dout <= {debug_tx_frame_error_0[63:32]};
		end	
		
		12'h1e8: begin
		  reg_dout <= {debug_tx_frame_error_1[31:0]};
		end			
		
		12'h1ec: begin
		  reg_dout <= {debug_tx_frame_error_1[63:32]};
		end			

		12'h1f0: begin
		  reg_dout <= {debug_tx_frame_error_2[31:0]};
		end			
		
		12'h1f4: begin
		  reg_dout <= {debug_tx_frame_error_2[63:32]};
		end		

		12'h1f8: begin
		  reg_dout <= {debug_tx_frame_error_3[31:0]};
		end			
		
		12'h1fc: begin
		  reg_dout <= {debug_tx_frame_error_3[63:32]};
		end		

		12'h200: begin
		  reg_dout <= {cpl_fifo_wr_en_cnt[31:0]};
		end
		
		12'h204: begin
		  reg_dout <= {cpl_fifo_wr_en_cnt[63:32]};
		end		

		12'h208: begin
		  reg_dout <= {cpl_fifo_rd_en_cnt[31:0]};
		end
		
		12'h20c: begin
		  reg_dout <= {cpl_fifo_rd_en_cnt[63:32]};
		end			
	 
        12'h218: begin
		  reg_dout <= {debug_qdma0_tx_axis_byte_cnt[31:0]};
		end
		
        12'h21c: begin
		  reg_dout <= {debug_qdma0_tx_axis_byte_cnt[63:32]};
		end		

        12'h220: begin
		  reg_dout <= {debug_qdma1_tx_axis_byte_cnt[31:0]};
		end
		
        12'h224: begin
		  reg_dout <= {debug_qdma1_tx_axis_byte_cnt[63:32]};
		end	

        12'h228: begin
		  reg_dout <= {debug_qdma2_tx_axis_byte_cnt[31:0]};
		end
		
        12'h22c: begin
		  reg_dout <= {debug_qdma2_tx_axis_byte_cnt[63:32]};
		end	

        12'h230: begin
		  reg_dout <= {debug_qdma3_tx_axis_byte_cnt[31:0]};
		end
		
        12'h234: begin
		  reg_dout <= {debug_qdma3_tx_axis_byte_cnt[63:32]};
		end	

        12'h238: begin
		  reg_dout <= {debug_qdma0_rx_axis_byte_cnt[31:0]};
		end
		
        12'h23c: begin
		  reg_dout <= {debug_qdma0_rx_axis_byte_cnt[63:32]};
		end		

        12'h240: begin
		  reg_dout <= {debug_qdma1_rx_axis_byte_cnt[31:0]};
		end
		
        12'h244: begin
		  reg_dout <= {debug_qdma1_rx_axis_byte_cnt[63:32]};
		end	

        12'h248: begin
		  reg_dout <= {debug_qdma2_rx_axis_byte_cnt[31:0]};
		end
		
        12'h24c: begin
		  reg_dout <= {debug_qdma2_rx_axis_byte_cnt[63:32]};
		end	

        12'h250: begin
		  reg_dout <= {debug_qdma3_rx_axis_byte_cnt[31:0]};
		end
		
        12'h254: begin
		  reg_dout <= {debug_qdma3_rx_axis_byte_cnt[63:32]};
		end	

        12'h258: begin
		  reg_dout <= {debug_pkt0_rx_cnt[31:0]};
		end

        12'h25C: begin
		  reg_dout <= {debug_pkt0_rx_cnt[63:32]};
		end

        12'h260: begin
		  reg_dout <= {debug_pkt1_rx_cnt[31:0]};
		end

        12'h264: begin
		  reg_dout <= {debug_pkt1_rx_cnt[63:32]};
		end

        12'h268: begin
		  reg_dout <= {debug_pkt2_rx_cnt[31:0]};
		end

        12'h26C: begin
		  reg_dout <= {debug_pkt2_rx_cnt[63:32]};
		end

        12'h270: begin
		  reg_dout <= {debug_pkt3_rx_cnt[31:0]};
		end

        12'h274: begin
		  reg_dout <= {debug_pkt3_rx_cnt[63:32]};
		end

        default: begin
          reg_dout <= 32'hDEADBEEF;
        end
      endcase
    end
  end

  always @(posedge aclk) begin
    if (~aresetn) begin
      shell_rst_last  <= 0;
      user_rst_last   <= 0;
      system_rst_last <= 1'b0;
    end
    else begin
      shell_rst_last  <= reg_shell_rst;
      user_rst_last   <= reg_user_rst;
      system_rst_last <= reg_system_rst;
    end
  end

  // Submodule resets are triggered either by writing to the reset registers, or
  // through power-up reset.  These reset signals are active-low and valid for a
  // single cycle.
  generate for (genvar ii = 0; ii < 32; ii = ii + 1) begin
    assign shell_rstn[ii] = ~(system_rst || (~shell_rst_last[ii] && reg_shell_rst[ii]));
    assign user_rstn[ii]  = ~(system_rst || (~user_rst_last[ii] && reg_user_rst[ii]));
  end
  endgenerate

  assign system_rst      = ~system_rst_last && reg_system_rst;
  assign system_rst_done = (&shell_rst_done) && (&user_rst_done);

  // System reset register (write-only)
  //
  // Writing to this register initiates a system-level reset, which lasts until
  // all the submodules are out of reset.  A system-level reset is also done on
  // power up.
  always @(posedge aclk) begin
    if (~aresetn) begin
      reg_system_rst <= 1'b1;
    end
    else if (reg_en && reg_we && reg_addr == REG_SYSTEM_RST) begin
      reg_system_rst <= 1'b1;
    end
    else if (system_rst_done) begin
      reg_system_rst <= 0;
    end
  end
  
  assign gtime_value = {reg_build_timestamp_min,reg_build_timestamp_s};
  assign gtime_set   = |reg_build_timestamp_en;

  always @(posedge aclk) 
  begin
	if (~aresetn) 
		reg_build_timestamp_en <= 3'd0;
	else if (reg_en && reg_we && reg_addr == REG_TIMESTAMP_En)
		reg_build_timestamp_en[0] <= reg_din[0];
	else
	   reg_build_timestamp_en <= {reg_build_timestamp_en[1:0],1'b0};
  end 
  
    always @(posedge aclk) 
  begin
	if (~aresetn) 
		reg_build_timestamp_s <= 32'd0;
	else if (reg_en && reg_we && reg_addr == REG_TIMESTAMP_S)
		reg_build_timestamp_s <= reg_din[31:0];
  end
  
    always @(posedge aclk) 
  begin
	if (~aresetn) 
		reg_build_timestamp_min <= 8'd0;
	else if (reg_en && reg_we && reg_addr == REG_TIMESTAMP_M)
		reg_build_timestamp_min <= reg_din[31:0];
  end  
  
  always @(posedge aclk) 
  begin
	if (~aresetn) 
		reg_build_timestamp_hour <= 8'd0;
	else if (reg_en && reg_we && reg_addr == REG_TIMESTAMP_H)
		reg_build_timestamp_hour <= reg_din[31:0];
  end   

  always @(posedge aclk) 
  begin
	if (~aresetn) 
		reg_statis_cnt_clear_en <= "0";
	else if (reg_en && reg_we && reg_addr == 12'h030)
		reg_statis_cnt_clear_en <= reg_din[0];
  end  

  always @(posedge aclk) 
  begin
	if (~aresetn) 
		reg_port_speed_select <= "1";
	else if (reg_en && reg_we && reg_addr == PORT_SPEED_SELECT)
		reg_port_speed_select <= reg_din[0];
  end  

  
  
  // Shell reset register (write-only)
  //
  // 31:3  - reserved
  // 2     - reset for the CMAC subsystem CMAC1
  // 1     - reset for the CMAC subsystem CMAC0
  // 0     - reset for the QDMA subsystem
  // 
  // Writing 1 to a bit of this register initiates a submodule-level reset in
  // the shell logic, which lasts until the corresponding submodule is out of
  // reset.  Mapping between bits and submodules are as follows.
  generate for (genvar ii = 0; ii < 32; ii = ii + 1) begin
    always @(posedge aclk) begin
      if (~aresetn) begin
        reg_shell_rst[ii] <= 1'b0;
      end
      else if (reg_en && reg_we && reg_addr == REG_SHELL_RST && reg_din[ii]) begin
        reg_shell_rst[ii] <= 1'b1;
      end
      else if (shell_rst_done[ii]) begin
        reg_shell_rst[ii] <= 0;
      end
    end
  end
  endgenerate

  // User reset register (write-only)
  //
  // Writing 1 to a bit of this register initiates a submodule-level reset in
  // the user logic, which lasts until the corresponding submodule is out of
  // reset.  Mapping between bits and submodules are determined by how the user
  // logic is connected in the top level.
  generate for (genvar ii = 0; ii < 32; ii = ii + 1) begin
    always @(posedge aclk) begin
      if (~aresetn) begin
        reg_user_rst[ii] <= 1'b0;
      end
      else if (reg_en && reg_we && reg_addr == REG_USER_RST && reg_din[ii]) begin
        reg_user_rst[ii] <= 1'b1;
      end
      else if (user_rst_done[ii]) begin
        reg_user_rst[ii] <= 0;
      end
    end
  end
  endgenerate

  // System status register (read-only)
  // 
  // 31:1  - reserved
  // 0     - system reset done
  // 
  // The register shows the system reset status.
  always @(posedge aclk) begin
    if (~aresetn) begin
      reg_system_status <= 1'b0;
    end
    else if (system_rst) begin
      reg_system_status <= 1'b0;
    end
    else if (system_rst_done) begin
      reg_system_status <= 1'b1;
    end
  end

  // Shell status register (read-only)
  //
  // 31:3  - reserved
  // 2     - CMAC subsystem CMAC1 reset done
  // 1     - CMAC subsystem CMAC0 reset done
  // 0     - QDMA subsystem reset done
  //
  // This register shows the reset status of shell submodules.
  generate for (genvar ii = 0; ii < 32; ii = ii + 1) begin
    always @(posedge aclk) begin
      if (~aresetn) begin
        reg_shell_status[ii] <= 1'b0;
      end
      else if (~shell_rstn[ii]) begin
        reg_shell_status[ii] <= 1'b0;
      end
      else if (shell_rst_done[ii]) begin
        reg_shell_status[ii] <= 1'b1;
      end
    end
  end
  endgenerate

  // User status register (read-only)
  //
  // This register shows the reset status of user submodules.  Mapping between
  // bits and submodules are determined by how the user logic is connected in
  // the top level.
  generate for (genvar ii = 0; ii < 32; ii = ii + 1) begin
    always @(posedge aclk) begin
      if (~aresetn) begin
        reg_user_status[ii] <= 1'b0;
      end
      else if (~user_rstn[ii]) begin
        reg_user_status[ii] <= 1'b0;
      end
      else if (user_rst_done[ii]) begin
        reg_user_status[ii] <= 1'b1;
      end
    end
  end
  endgenerate

endmodule: system_config_register
