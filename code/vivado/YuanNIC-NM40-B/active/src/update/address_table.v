`resetall
`default_nettype none
`timescale 1ns / 1ps

module read_macs(
    input   wire              axil_aclk,
    input   wire              resetn,

    input   wire              s_axil_bram_awvalid,
    input   wire       [31:0] s_axil_bram_awaddr,
    output  wire              s_axil_bram_awready,
    input   wire              s_axil_bram_wvalid,
    input   wire       [31:0] s_axil_bram_wdata,
    output  wire              s_axil_bram_wready,
    output  wire              s_axil_bram_bvalid,
    output  wire        [1:0] s_axil_bram_bresp,
    input   wire              s_axil_bram_bready,
    input   wire              s_axil_bram_arvalid,
    input   wire       [31:0] s_axil_bram_araddr,
    output  wire              s_axil_bram_arready,
    output  wire              s_axil_bram_rvalid,
    output  wire       [31:0] s_axil_bram_rdata,
    output  wire        [1:0] s_axil_bram_rresp,
    input   wire              s_axil_bram_rready,
    
    output    reg  manual_read,
    output    reg  rdmacs_mode,
    
    input wire [10:0]  bram_wr_addr,
    input wire [15:0]  bram_wr_data,
    input wire         bram_wr_en
    
    );    

  wire                reg_en;
  wire                reg_we;
  wire         [23:0] reg_addr;
  wire         [31:0] reg_din;
  wire          [31:0] reg_dout;	
	
  axi_lite_register #(
    .CLOCKING_MODE ("common_clock"),
    .ADDR_W        (24),
    .DATA_W        (32)
  ) axil_reg_inst (
    .s_axil_awvalid (s_axil_bram_awvalid),
    .s_axil_awaddr  (s_axil_bram_awaddr),
    .s_axil_awready (s_axil_bram_awready),
    .s_axil_wvalid  (s_axil_bram_wvalid),
    .s_axil_wdata   (s_axil_bram_wdata),
    .s_axil_wready  (s_axil_bram_wready),
    .s_axil_bvalid  (s_axil_bram_bvalid),
    .s_axil_bresp   (s_axil_bram_bresp),
    .s_axil_bready  (s_axil_bram_bready),
    .s_axil_arvalid (s_axil_bram_arvalid),
    .s_axil_araddr  (s_axil_bram_araddr),
    .s_axil_arready (s_axil_bram_arready),
    .s_axil_rvalid  (s_axil_bram_rvalid),
    .s_axil_rdata   (s_axil_bram_rdata),
    .s_axil_rresp   (s_axil_bram_rresp),
    .s_axil_rready  (s_axil_bram_rready),
    

    .reg_en         (reg_en),
    .reg_we         (reg_we),
    .reg_addr       (reg_addr),
    .reg_din        (reg_din),
    .reg_dout       (reg_dout),

    .axil_aclk      (axil_aclk),
    .axil_aresetn   (resetn),
    .reg_clk        (axil_aclk),
    .reg_rstn       (resetn)
  ); 
  
  always@(posedge axil_aclk)
  begin
    if(reg_en && reg_we && reg_addr == 24'h000000)
        rdmacs_mode <= reg_din[0];
    if(reg_en && reg_we && reg_addr == 24'h000004)
        manual_read <= reg_din[0];
    else
        manual_read <= 1'b0;
    
    if(!resetn)begin
        manual_read <= 1'b0;
        rdmacs_mode <= 1'b0;
    end
  end
  
    bram_sdp #(.data_width(16),.addr_width (10)) u_rdbuf_l (
        .clk                     ( axil_aclk                 ),
        .wr_addr                 ( bram_wr_addr[10:1]    ),
        .wr_data                 ( bram_wr_data           ),
        .wr_en                   ( bram_wr_en & ~bram_wr_addr[0] ),
        .rd_addr                 ( reg_addr[11:2]),
        .rd_data                 ( reg_dout[15:0] )
    );
    
    bram_sdp #(.data_width(16),.addr_width (10)) u_rdbuf_h (
        .clk                     ( axil_aclk                 ),
        .wr_addr                 ( bram_wr_addr[10:1]    ),
        .wr_data                 (  bram_wr_data           ),       
        .wr_en                   (  bram_wr_en & bram_wr_addr[0] ),
        .rd_addr                 ( reg_addr[11:2]),
        .rd_data                 ( reg_dout[31:16] )
    );
    
endmodule

module bram_sdp #( parameter addr_width = 8,parameter data_width = 16)(
    input wire clk,
    input wire [addr_width-1:0] wr_addr,
    input wire [data_width-1:0] wr_data,
    input wire wr_en,
    input wire [addr_width-1:0] rd_addr,
    output wire [data_width-1:0] rd_data
);
    (*ram_style="block"*)reg [data_width-1:0] mem [0:2**addr_width-1];
    reg [addr_width-1:0] rd_addr_reg;
    always@(posedge clk) 
    begin
        if (wr_en) begin
            mem[wr_addr] <= wr_data;
        end
    end
    
    always@(posedge clk) 
    begin
        rd_addr_reg <= rd_addr;
    end
    assign rd_data = mem[rd_addr_reg];
endmodule
`resetall
