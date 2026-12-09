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
`define XILINX_MODE 
module pfc_statistics#(
    parameter                               PORT_NUM    = 2
)
(
    input                                   clk                 ,
    input                                   rst_n               ,
    input   wire    [PORT_NUM-1:0]          pfc_pkt_vld         ,
    input   wire    [PORT_NUM*16-1:0]       pfc_opcode          ,
    input   wire    [PORT_NUM*08-1:0]       pfc_en              ,
    input   wire    [PORT_NUM*16-1:0]       pause_time          ,
    input   wire    [PORT_NUM*128-1:0]      pfc_8_time          ,

    `ifdef  ALTERA_MODE
    output  reg     [31:0]                  pause_start_cnt     ,
    output  reg     [8*32-1:0]              pfc_8_start_cnt     ,
    output  reg     [31:0]                  pause_stop_cnt      ,
    output  reg     [8*32-1:0]              pfc_8_stop_cnt      
    `else 
    output  reg     [PORT_NUM*32-1:0]       pause_start_cnt     ,
    output  reg     [PORT_NUM*8*32-1:0]     pfc_8_start_cnt     ,
    output  reg     [PORT_NUM*32-1:0]       pause_stop_cnt      ,
    output  reg     [PORT_NUM*8*32-1:0]     pfc_8_stop_cnt      
    `endif 
);

    reg             [32-1:0]                pause_n_start_cnt[PORT_NUM-1:0] ;
    reg             [8*32-1:0]              pfc_8_n_start_cnt[PORT_NUM-1:0] ;
    reg             [32-1:0]                pause_n_stop_cnt [PORT_NUM-1:0] ;
    reg             [8*32-1:0]              pfc_8_n_stop_cnt [PORT_NUM-1:0] ;

    generate
        for (genvar i=0 ; i<PORT_NUM ; i=i+1 ) begin
            always @(posedge clk ) begin
                if(!rst_n)
                    pause_n_start_cnt[i] <= 32'b0;
                else if(pfc_pkt_vld[i] & pfc_opcode[i*16+:16]==16'h0001)// & pause_time[i*16+:16]!=16'd0)
                    pause_n_start_cnt[i] <= pause_n_start_cnt[i] + 1'b1;
            end

            always @(posedge clk ) begin
                if(!rst_n)
                    pause_n_stop_cnt[i] <= 32'b0;
            //    else if(pfc_pkt_vld[i] & pfc_opcode[i*16+:16]==16'h0001 & pause_time[i*16+:16]==16'd0)
            //       pause_n_stop_cnt[i] <= pause_n_stop_cnt[i] + 1'b1;
            end

            for (genvar j=0 ; j<8 ; j=j+1 ) begin
                always @(posedge clk ) begin
                    if(!rst_n)
                        pfc_8_n_start_cnt[i][j*32+:32] <= 32'b0;
                    else if(pfc_pkt_vld[i] & pfc_en[i*8+j] & pfc_opcode[i*16+:16]==16'h0101)// & pfc_8_time[(i*128+j*16)+:16]!=16'd0)
                        pfc_8_n_start_cnt[i][j*32+:32] <= pfc_8_n_start_cnt[i][j*32+:32] + 1'b1;
                end

                always @(posedge clk ) begin
                    if(!rst_n)
                        pfc_8_n_stop_cnt[i][j*32+:32] <= 32'b0;
                //    else if(pfc_pkt_vld[i] & pfc_en[i*8+j] & pfc_opcode[i*16+:16]==16'h0101 & pfc_8_time[(i*128+j*16)+:16]==16'd0)
                //        pfc_8_n_stop_cnt[i][j*32+:32] <= pfc_8_n_stop_cnt[i][j*32+:32] + 1'b1;
                end
            end
        end
    endgenerate

`ifdef  ALTERA_MODE
    generate
        if(PORT_NUM==2)begin 
            always @(posedge clk ) begin
                pause_start_cnt <= pause_n_start_cnt[0] + pause_n_start_cnt[1];
                pause_stop_cnt  <= pause_n_stop_cnt [0] + pause_n_stop_cnt [1];
                pfc_8_start_cnt <= pfc_8_n_start_cnt[0] + pfc_8_n_start_cnt[1];
                pfc_8_stop_cnt  <= pfc_8_n_stop_cnt [0] + pfc_8_n_stop_cnt [1];
            end
        end else begin  
            always @(posedge clk ) begin
                pause_start_cnt <= pause_n_start_cnt[0] ;
                pause_stop_cnt  <= pause_n_stop_cnt [0] ;
                pfc_8_start_cnt <= pfc_8_n_start_cnt[0] ;
                pfc_8_stop_cnt  <= pfc_8_n_stop_cnt [0] ;
            end
        end 
    endgenerate
`else 
    generate
        for (genvar i=0 ; i<PORT_NUM ; i=i+1) begin
            always @(posedge clk ) begin
                pause_start_cnt[i*32+:32]   <= pause_n_start_cnt[i];
                pause_stop_cnt [i*32+:32]   <= pause_n_stop_cnt [i];
                pfc_8_start_cnt[i*256+:256] <= pfc_8_n_start_cnt[i];
                pfc_8_stop_cnt [i*256+:256] <= pfc_8_n_stop_cnt [i];
            end
        end
    endgenerate
`endif 

endmodule
