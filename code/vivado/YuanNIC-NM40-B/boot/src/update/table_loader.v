`resetall
`timescale 1ns / 1ps
`default_nettype none

module read_macs_ctl #(
    parameter DATA_WIDTH = 32, parameter ADDR_WIDTH = 32)
    (
    input     wire               axil_aclk,
    input     wire               axil_rstn,
    input     wire               manual_read,
    input     wire               mode,
    output    wire               m_axil_macs_awvalid,
    output    wire        [31:0] m_axil_macs_awaddr,
    input     wire               m_axil_macs_awready,
    output    wire               m_axil_macs_wvalid,
    output    wire        [31:0] m_axil_macs_wdata,
    input     wire               m_axil_macs_wready,
    input     wire               m_axil_macs_bvalid,
    input     wire         [1:0] m_axil_macs_bresp,
    output    wire               m_axil_macs_bready,
    output    wire               m_axil_macs_arvalid,
    output    wire        [31:0] m_axil_macs_araddr,
    input     wire               m_axil_macs_arready,
    input     wire               m_axil_macs_rvalid,
    input     wire        [31:0] m_axil_macs_rdata,
    input     wire         [1:0] m_axil_macs_rresp,
    output    wire               m_axil_macs_rready,

    output    wire        [10:0] macs_ram_wr_addr,
    output    wire        [15:0] macs_ram_wr_data,
    output    wire               macs_ram_wr_en

);

    reg                     rdmac_start;
    reg                     rdmac_rw;     
    reg [ADDR_WIDTH-1:0]    rdmac_rwaddr;  
    reg [DATA_WIDTH-1:0]    rdmac_wdata;   
    wire [DATA_WIDTH-1:0]   rdmac_rdata;   
    wire                    rdmac_done;    
    wire [1:0]              rdmac_error;   

    reg [23:0]              wait_counter;
    reg                     read_start;
    always@(posedge axil_aclk)
    begin
        read_start <= 1'b0; 
        if (wait_counter < 24'hffffff)  
            wait_counter <= wait_counter + 1'b1;
        
        if (wait_counter == 24'hfffffe) // wait 0.134s after fpga boot
            read_start <= 1'b1;           
            
        if (!axil_rstn) begin
            wait_counter <= 24'h0;
            read_start <= 1'b0;
        end
    end    
    
    axil_master_simple #(.DATA_WIDTH (32),.ADDR_WIDTH (32))
                    u_axil_master_simple (
        .ACLK                    ( axil_aclk                                ),
        .ARESETn                 ( axil_rstn                             ),
        .M_AXI_AWREADY           ( m_axil_macs_awready                       ),
        .M_AXI_WREADY            ( m_axil_macs_wready                        ),
        .M_AXI_BRESP             ( m_axil_macs_bresp    [1:0]                ),
        .M_AXI_BVALID            ( m_axil_macs_bvalid                        ),
        .M_AXI_ARREADY           ( m_axil_macs_arready                       ),
        .M_AXI_RDATA             ( m_axil_macs_rdata    [DATA_WIDTH-1:0]     ),
        .M_AXI_RRESP             ( m_axil_macs_rresp    [1:0]                ),
        .M_AXI_RVALID            ( m_axil_macs_rvalid                        ),
        .M_AXI_AWADDR            ( m_axil_macs_awaddr   [ADDR_WIDTH-1:0]     ),
        .M_AXI_AWVALID           ( m_axil_macs_awvalid                       ),
        .M_AXI_WDATA             ( m_axil_macs_wdata    [DATA_WIDTH-1:0]     ),
        .M_AXI_WSTRB             (  ),
        .M_AXI_WVALID            ( m_axil_macs_wvalid                        ),
        .M_AXI_BREADY            ( m_axil_macs_bready                        ),
        .M_AXI_ARADDR            ( m_axil_macs_araddr   [ADDR_WIDTH-1:0]     ),
        .M_AXI_ARVALID           ( m_axil_macs_arvalid                       ),
        .M_AXI_RREADY            ( m_axil_macs_rready                        ),
        
        .start                   ( rdmac_start                               ),
        .rw                      ( rdmac_rw                                  ),
        .addr                    ( rdmac_rwaddr           [ADDR_WIDTH-1:0]     ),
        .wdata                   ( rdmac_wdata          [DATA_WIDTH-1:0]     ),
        .rdata                   ( rdmac_rdata          [DATA_WIDTH-1:0]     ),
        .done                    ( rdmac_done                                ),
        .error                   ( rdmac_error          [1:0]                )
        
    );
    
    reg [2:0] sm_cur,sm_next;
    localparam SM_IDLE = 3'd0,
               SM_RD_CMD = 3'd1,
               SM_WAIT_0 = 3'd2,
               SM_POLL_CMD = 3'd3,
               SM_WAIT_1 = 3'd4,
               SM_RD_DATA = 3'd5,
               SM_WAIT_2 = 3'd6,
               SM_RD_ALL = 3'd7;
               
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) 
            sm_cur <= SM_IDLE;
        else
            sm_cur <= sm_next;
    end
    
    reg [12:0] word_cnt;
    always@(*)
    begin
        sm_next <= sm_cur;
        case(sm_cur)
            SM_IDLE     : if(read_start&mode|manual_read)
                            sm_next <= SM_RD_CMD;
            SM_RD_CMD   : sm_next <= SM_WAIT_0;
            SM_WAIT_0   : if(rdmac_done) 
                            sm_next <= SM_POLL_CMD;
            SM_POLL_CMD : sm_next <= SM_WAIT_1;
            SM_WAIT_1   : if(rdmac_done == 1'b1 && rdmac_rdata == 32'h00000000)
                            sm_next <= SM_RD_DATA;
                          else if(rdmac_done == 1'b1)
                            sm_next <= SM_POLL_CMD;
            SM_RD_DATA  : sm_next <= SM_WAIT_2;
            SM_WAIT_2   : if(rdmac_done == 1'b1) sm_next <= SM_RD_ALL;
            SM_RD_ALL   : if(word_cnt < 12'd2048) sm_next <= SM_RD_CMD;
                          else if(mode == 1'b0) sm_next <= SM_IDLE;
        endcase
    end
    
    always@(posedge axil_aclk)
    begin
        if(sm_next == SM_RD_CMD) begin
            rdmac_start <= 1'b1;
            rdmac_rw    <= 1'b0;
            rdmac_rwaddr<= 32'h104;
            rdmac_wdata <= word_cnt + 26'h03ff0000;
        end else if(sm_next == SM_POLL_CMD) begin
            rdmac_start <= 1'b1;
            rdmac_rw    <= 1'b1;
            rdmac_rwaddr<= 32'h100;
        end else if(sm_next == SM_RD_DATA) begin
            rdmac_start <= 1'b1;
            rdmac_rw    <= 1'b1;
            rdmac_rwaddr<= 32'h108;
        end else begin
            rdmac_start <= 1'b0;
            rdmac_rw    <= 1'b1;
        end
        
        if(!axil_rstn) begin
            rdmac_start <= 1'b0;
            rdmac_rw    <= 1'b0;
            rdmac_rwaddr<= 32'h0;
            rdmac_wdata <= 32'h0;
        end
    end     
    
    always@(posedge axil_aclk)
    begin
        if(sm_next == SM_RD_ALL && word_cnt < 12'd2048)
            word_cnt <= word_cnt + 1'b1;
        if(sm_next == SM_IDLE)
            word_cnt <= 12'd0;
        if(!axil_rstn)
            word_cnt <= 12'd0;
    end
    
    assign macs_ram_wr_addr = word_cnt;
    assign macs_ram_wr_data = rdmac_rdata[15:0];
    assign macs_ram_wr_en   = sm_cur == SM_WAIT_2 && rdmac_done == 1'b1;     
    
endmodule
`resetall