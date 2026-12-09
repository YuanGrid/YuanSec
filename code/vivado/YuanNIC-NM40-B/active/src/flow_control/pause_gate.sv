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
module pfc_function #(
    parameter                               DATA_W      = 1024,
    parameter                               KEEP_W      = DATA_W/8
)(    
    input                                   clk,
    input                                   rst_n,
    input           [8:0]                   rx_pfc,
    input                                   s_axis_rx_tvalid    ,
    input           [DATA_W-1:0]            s_axis_rx_tdata     ,
    input           [KEEP_W-1:0]            s_axis_rx_tkeep     ,
    input                                   s_axis_rx_tlast     ,
    output                                  s_axis_rx_ready     ,

    output  reg                             m_axis_rx_tvalid    ,
    output  reg     [DATA_W-1:0]            m_axis_rx_tdata     ,
    output  reg     [KEEP_W-1:0]            m_axis_rx_tkeep     ,
    output  reg                             m_axis_rx_tlast     ,
    input                                   m_axis_rx_tready    
);

    reg                                     s_axis_rx_sop       ;
    reg             [8:0]                   rx_pfc_reg          ;     
    reg                                     rx_pfc_vld          ;     

    assign s_axis_rx_ready = m_axis_rx_tready & (!rx_pfc_vld);

    always @(posedge clk ) begin
        if(!rst_n)
            s_axis_rx_sop <= 1'b1;
        else if(s_axis_rx_ready & s_axis_rx_tvalid & s_axis_rx_tlast)
            s_axis_rx_sop <= 1'b1;
        else if(s_axis_rx_ready & s_axis_rx_tvalid)
            s_axis_rx_sop <= 1'b0;
    end

    always @(posedge clk ) begin
        rx_pfc_reg <= rx_pfc;

        if(!rst_n)
            rx_pfc_vld <= 1'b0;
        else if(m_axis_rx_tvalid & m_axis_rx_tready & m_axis_rx_tlast)
            rx_pfc_vld <= |rx_pfc_reg;
        else if(~m_axis_rx_tvalid)
            rx_pfc_vld <= |rx_pfc_reg;
    end

    always @(posedge clk ) begin
        if(!rst_n)
            m_axis_rx_tvalid <= 1'b0;
        else if(m_axis_rx_tvalid & m_axis_rx_tready & m_axis_rx_tlast & rx_pfc_reg!=0)
            m_axis_rx_tvalid <= 1'b0;
        else if(s_axis_rx_tvalid & rx_pfc_reg==0)
            m_axis_rx_tvalid <= 1'b1;
        else if(m_axis_rx_tvalid & m_axis_rx_tready & m_axis_rx_tlast)
            m_axis_rx_tvalid <= 1'b0;
    end

    always @(posedge clk ) begin
        if(s_axis_rx_ready)begin 
            m_axis_rx_tdata <= s_axis_rx_tdata;
            m_axis_rx_tkeep <= s_axis_rx_tkeep;
            m_axis_rx_tlast <= s_axis_rx_tlast;
        end
    end
    

    

endmodule
