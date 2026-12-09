`resetall
`default_nettype none
`timescale 1ns / 1ps

`define ASIZE    26
`define DSIZE    16
//`define SIM

module flash_update (
    input     wire                axil_aclk,
    input     wire                axil_rstn,
    input     wire                s_axil_awvalid,
    input     wire   [31:0]       s_axil_awaddr,
    output    wire                s_axil_awready,
    input     wire                s_axil_wvalid,
    input     wire   [31:0]       s_axil_wdata,
    output    wire                s_axil_wready,
    output    wire                s_axil_bvalid,
    output    wire    [1:0]       s_axil_bresp,
    input     wire                s_axil_bready,
    input     wire                s_axil_arvalid,
    input     wire   [31:0]       s_axil_araddr,
    output    wire                s_axil_arready,
    output    wire                s_axil_rvalid,
    output    wire   [31:0]       s_axil_rdata,
    output    wire    [1:0]       s_axil_rresp,
    input     wire                s_axil_rready,

    output    wire   [`ASIZE-1:0] flash_addr,
`ifdef SIM
    inout     wire [`DSIZE-1:0]   flash_data,
    output    wire                flash_ce_n,
    output    wire                flash_rst_n,
`else
    inout     wire  [`DSIZE-1:4]  flash_data,
    output    wire                startupe3_eos,
`endif
    output    wire                flash_oe_n,
    output    wire                flash_we_n
);

    wire [11:0] reg_addr;
    wire [31:0] reg_din;
    reg [31:0] reg_dout;
    wire        reg_en;
    wire        reg_we;

    axi_lite_register #(
        .CLOCKING_MODE ("common_clock"),
        .ADDR_W        (12),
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

        .axil_aclk      (axil_aclk),
        .axil_aresetn   (axil_rstn),
        .reg_clk        (axil_aclk),
        .reg_rstn       (axil_rstn)
  );

    localparam  BPI_STATUS_ADDR           = 12'h100,
                BPI_READ_WORD_CMD_ADDR    = 12'h104,
                BPI_READ_WORD_DATA_ADDR   = 12'h108,
                BPI_WRITE_WORD_CMD_ADDR   = 12'h10C,
                BPI_WRITE_WORD_DATA_ADDR  = 12'h110,
                BPI_SECTOR_ERASE_CMD_ADDR = 12'h114,
                BPI_WRBUF_OFFSET_ADDR     = 12'h118,
                BPI_WRBUF_DATA_ADDR       = 12'h11C,
                BPI_WRBUF_CMD_ADDR        = 12'h120,
                BPI_RDPAGE_CMD_ADDR       = 12'h124,
                BPI_RDPAGE_DATA_ADDR      = 12'h128;

    wire [31:0] flash_status;
    
`ifndef SIM
    wire flash_rst_n;
    wire flash_ce_n;
`endif

    
    reg [2:0] sys_cmd;
    reg       flash_req;
    wire      flash_ack;
    reg [`ASIZE-1:0] sys_rd_addr;
    wire [`DSIZE-1:0] sys_data_o;

    reg [`ASIZE-1:0] sys_wr_addr;
    reg [`DSIZE-1:0] sys_wr_data;


    wire [`DSIZE-1:0] flash_data_i;
    wire [`DSIZE-1:0] flash_data_o;
    wire [`DSIZE-1:0] flash_data_t;

    wire flash_ctl_busy;

    always@(posedge axil_aclk )
    begin
        if(reg_en && reg_we && reg_addr == BPI_READ_WORD_CMD_ADDR) begin
            sys_rd_addr <= reg_din[`ASIZE-1:0];
            sys_cmd <= 3'd0; // read command
        end 
        if(reg_en && reg_we && reg_addr == BPI_WRITE_WORD_CMD_ADDR) begin
            sys_wr_addr <= reg_din[`ASIZE-1:0];
            sys_cmd <= 3'd1; // write command
        end 
        if(reg_en && reg_we && reg_addr == BPI_SECTOR_ERASE_CMD_ADDR) begin
            sys_wr_addr <= reg_din[`ASIZE-1:0];
            sys_cmd <= 3'd2; // erase command
        end
        if(reg_en && reg_we && reg_addr == BPI_WRITE_WORD_DATA_ADDR) begin
            sys_wr_data <= reg_din[`DSIZE-1:0];
        end 
        if(reg_en && reg_we && reg_addr == BPI_WRBUF_CMD_ADDR) begin
            sys_wr_addr <= reg_din[`ASIZE-1 :0];  // BUFFER PROGRAM ADDR must be at 1024bytes boundary
            sys_cmd <= 3'd3; // buffer program command
        end
        if(reg_en && reg_we && reg_addr == BPI_RDPAGE_CMD_ADDR) begin
            sys_rd_addr <= reg_din[`ASIZE-1:0]; // PAGE READ ADDR must be at 32bytes boundary
            sys_cmd <= 3'd4; // page read command
        end
        if(!axil_rstn) begin
            sys_wr_addr <= `ASIZE'd0;
            sys_rd_addr <= `ASIZE'd0;
            sys_wr_data <= `DSIZE'd0;
            sys_cmd <= 3'd0;
        end
    end

    always@(posedge axil_aclk )
    begin
        if(!axil_rstn) 
            flash_req <= 1'b0;
        else if(reg_en && reg_we && (reg_addr == BPI_READ_WORD_CMD_ADDR ||
                                reg_addr == BPI_WRITE_WORD_CMD_ADDR ||
                                reg_addr == BPI_SECTOR_ERASE_CMD_ADDR ||
                                reg_addr == BPI_WRBUF_CMD_ADDR ||
                                reg_addr == BPI_RDPAGE_CMD_ADDR)
                                ) 
            flash_req <= 1'b1;
        else
            flash_req <= 1'b0;   
    end
    
    wire [31:0] rdpage_dout;
    reg  [7:0]  wrbuf_waddr;
    wire [8:0]  bufprog_raddr;
    wire [31:0] wrbuf_dout;
    wire       wrbuf_we = reg_en && reg_we && reg_addr == BPI_WRBUF_DATA_ADDR;
    
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn) 
            reg_dout <= 32'd0;
        else if(~reg_we & reg_en & reg_addr == BPI_READ_WORD_DATA_ADDR)
            reg_dout <= {16'd0,sys_data_o};
        else if(~reg_we & reg_en & reg_addr == BPI_STATUS_ADDR) 
            reg_dout <= flash_status;
        else if(~reg_we & reg_en & reg_addr == BPI_RDPAGE_DATA_ADDR)
            reg_dout <= rdpage_dout;
        else
            reg_dout <= 32'hdeadbeef;
    end
    
    
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn)
            wrbuf_waddr <= 'd0;
        else if(reg_en && reg_we && reg_addr == BPI_WRBUF_OFFSET_ADDR)
            wrbuf_waddr <= reg_din[7:0];
        else if(reg_en && reg_we && reg_addr == BPI_WRBUF_DATA_ADDR)
            wrbuf_waddr <= wrbuf_waddr + 1'b1;
    end
    
    wire [15:0] wrbuf_doutl;
    wire [15:0] wrbuf_douth;
    
    dram_sdp #(.data_width(16),.addr_width (8)) u_wrbuf_l (
        .clk                     ( axil_aclk                       ),
        .wr_addr                 ( wrbuf_waddr ),
        .wr_data                 ( reg_din[15:0] ),
        .wr_en                   ( wrbuf_we ),
        .rd_addr                 ( bufprog_raddr[8:1] ),
        .rd_data                 ( wrbuf_doutl )
    );
    dram_sdp #(.data_width(16),.addr_width (8)) u_wrbuf_h (
        .clk                     ( axil_aclk                 ),
        .wr_addr                 ( wrbuf_waddr               ),
        .wr_data                 ( reg_din[31:16]            ),
        .wr_en                   ( wrbuf_we ),
        .rd_addr                 ( bufprog_raddr[8:1] ),
        .rd_data                 ( wrbuf_douth )
    );
    
    wire [15:0] bufprog_data = bufprog_raddr[0]?wrbuf_douth:wrbuf_doutl;
    
    reg [2:0]   rdpage_raddr;
    wire        rdbuf_we;
    wire [3:0]  rdbuf_waddr;
    wire [15:0] rdbuf_din;
  
    always@(posedge axil_aclk)
    begin
        if(!axil_rstn)
            rdpage_raddr <= 'd0;
        else if(reg_en && reg_we && reg_addr == BPI_RDPAGE_CMD_ADDR)
            rdpage_raddr <= 'd0;
        else if(reg_en && ~reg_we && reg_addr == BPI_RDPAGE_DATA_ADDR)
            rdpage_raddr <= rdpage_raddr + 1'b1;
    end
    dram_sdp #(.data_width(16),.addr_width (3)) u_rdbuf_l (
        .clk                     ( axil_aclk                 ),
        .wr_addr                 ( rdbuf_waddr[3:1]          ),
        .wr_data                 ( sys_data_o           ),
        .wr_en                   ( rdbuf_we & ~rdbuf_waddr[0] ),
        .rd_addr                 ( rdpage_raddr ),
        .rd_data                 ( rdpage_dout[15:0] )
    );
    dram_sdp #(.data_width(16),.addr_width (3)) u_rdbuf_h (
        .clk                     ( axil_aclk                 ),
        .wr_addr                 ( rdbuf_waddr[3:1]              ),
        .wr_data                 ( sys_data_o           ),
        .wr_en                   ( rdbuf_we & rdbuf_waddr[0] ),
        .rd_addr                 ( rdpage_raddr ),
        .rd_data                 ( rdpage_dout[31:16] )
    );

    norflash_ctrl inst_ctrl(
        .sys_clk(axil_aclk),
        .sys_rst_n(axil_rstn),
        .sys_cmd_i(sys_cmd),
        .flash_req_i(flash_req),
        .flash_ack_o(flash_ack),
        .busy_o(flash_ctl_busy),
        //write
        .sys_wr_addr_i(sys_wr_addr),
        .sys_data_i(sys_wr_data),
        //read
        .sys_rd_addr_i(sys_rd_addr),
        .sys_data_o(sys_data_o),
        //buf program 
        .bufprog_raddr(bufprog_raddr),
        .bufprog_data(bufprog_data),
        //page read
        .rdpage_waddr(rdbuf_waddr),
        .rdpage_we(rdbuf_we),
        //flash
        .flash_addr(flash_addr),
        .flash_data_i(flash_data_i),
        .flash_data_o(flash_data_o),
        .flash_data_t(flash_data_t),
        .flash_ce_n(flash_ce_n),
        .flash_oe_n(flash_oe_n),
        .flash_we_n(flash_we_n),
        .flash_rst_n(flash_rst_n)
        );
    assign flash_status = {31'd0,flash_ctl_busy};
 
`ifndef SIM
    
    STARTUPE3 #(
        .PROG_USR("FALSE"),  // Activate program event security feature. Requires encrypted bitstreams.
        .SIM_CCLK_FREQ(0.0)  // Set the Configuration Clock Frequency (ns) for simulation.
    )
    STARTUPE3_inst (
        .CFGCLK(             ),     // 1-bit output: Configuration main clock output.
        .CFGMCLK(            ),     // 1-bit output: Configuration internal oscillator clock output.
        .DI(        flash_data_i[3:0]),     // 4-bit output: Allow receiving on the D input pin.
        .EOS(       startupe3_eos), // 1-bit output: Active-High output signal indicating the End Of Startup.
        .PREQ(               ),     // 1-bit output: PROGRAM request to fabric output.
        .DO(        flash_data_o[3:0]),     // 4-bit input: Allows control of the D pin output.
        .DTS(       flash_data_t[3:0]),     // 4-bit input: Allows tristate of the D pin.
        .FCSBO(     flash_ce_n),     // 1-bit input: Controls the FCS_B pin for flash access.
        .FCSBTS(    1'b0),     // 1-bit input: Tristate the FCS_B pin. ???
        .GSR(       1'b0),          // 1-bit input: Global Set/Reset input (GSR cannot be used for the port).
        .GTS(       1'b0),          // 1-bit input: Global 3-state input (GTS cannot be used for the port name).
        .KEYCLEARB( 1'b1),          // 1-bit input: Clear AES Decrypter Key input from Battery-Backed RAM (BBRAM).
        .PACK(      1'b0),          // 1-bit input: PROGRAM acknowledge input.
        .USRCCLKO(  1'b0),    // 1-bit input: User CCLK input.
        .USRCCLKTS( 1'b0),    // 1-bit input: User CCLK 3-state enable input.
        .USRDONEO(  1'b1),          // 1-bit input: User DONE pin output control.
        .USRDONETS( 1'b1)           // 1-bit input: User DONE 3-state enable output.
    );
    
    genvar i;
    generate
        for (i=4; i<16; i=i+1) begin : BUFFER_ARRAY
            IOBUF u_iobuf(
                .I(flash_data_o[i]),
                .IO(flash_data[i]),
                .O(flash_data_i[i]),
                .T(flash_data_t[i])
            );
        end
    endgenerate    
   
`else
    genvar i;
    generate
        for (i=0; i<16; i=i+1) begin : BUFFER_ARRAY
            IOBUF u_iobuf(
                .I(flash_data_o[i]),
                .IO(flash_data[i]),
                .O(flash_data_i[i]),
                .T(flash_data_t[i])
            );
        end
    endgenerate 
`endif

/*    
`ifndef SIM
    ila_0 ila_0_inst (
	   .clk(axil_aclk), // input wire clk
	   .probe0(sys_cmd), // input wire [2:0]  probe0  
	   .probe1(flash_req), // input wire [0:0]  probe1 
	   .probe2(flash_ack), // input wire [0:0]  probe2 
	   .probe3(sys_wr_addr), // input wire [25:0]  probe3 
	   .probe4(sys_wr_data), // input wire [15:0]  probe4 
	   .probe5(sys_rd_addr), // input wire [25:0]  probe5 
	   .probe6(sys_data_o), // input wire [15:0]  probe6 
	   .probe7(flash_addr), // input wire [25:0]  probe7 
	   .probe8(flash_data_i), // input wire [15:0]  probe8 
	   .probe9(flash_data_o), // input wire [15:0]  probe9 
	   .probe10(flash_data_t), // input wire [15:0]  probe10 
	   .probe11(flash_ce_n), // input wire [0:0]  probe11 
	   .probe12(flash_oe_n), // input wire [0:0]  probe12 
	   .probe13(flash_we_n), // input wire [0:0]  probe13 
	   .probe14(flash_rst_n) // input wire [0:0]  probe14
);
`endif
*/


endmodule

module dram_sdp #( parameter addr_width = 8,parameter data_width = 16)(
    input wire clk,
    input wire [addr_width-1:0] wr_addr,
    input wire [data_width-1:0] wr_data,
    input wire wr_en,
    input wire [addr_width-1:0] rd_addr,
    output wire [data_width-1:0] rd_data
);
    (*ram_style="distributed"*)reg [data_width-1:0] mem [0:2**addr_width-1];
    always@(posedge clk) 
    begin
        if (wr_en) begin
            mem[wr_addr] <= wr_data;
        end
    end
    assign rd_data = mem[rd_addr];
endmodule

`resetall