`resetall
`timescale 1ns / 1ps
`default_nettype none

module flash_subsystem (
    input     wire                axil_aclk,
    input     wire                axil_rstn,
    input     wire                s_axil_update_awvalid,
    input     wire   [31:0]       s_axil_update_awaddr,
    output    wire                s_axil_update_awready,
    input     wire                s_axil_update_wvalid,
    input     wire   [31:0]       s_axil_update_wdata,
    output    wire                s_axil_update_wready,
    output    wire                s_axil_update_bvalid,
    output    wire    [1:0]       s_axil_update_bresp,
    input     wire                s_axil_update_bready,
    input     wire                s_axil_update_arvalid,
    input     wire   [31:0]       s_axil_update_araddr,
    output    wire                s_axil_update_arready,
    output    wire                s_axil_update_rvalid,
    output    wire   [31:0]       s_axil_update_rdata,
    output    wire    [1:0]       s_axil_update_rresp,
    input     wire                s_axil_update_rready,

    input     wire                s_axil_bram_awvalid,
    input     wire   [31:0]       s_axil_bram_awaddr,
    output    wire                s_axil_bram_awready,
    input     wire                s_axil_bram_wvalid,
    input     wire   [31:0]       s_axil_bram_wdata,
    output    wire                s_axil_bram_wready,
    output    wire                s_axil_bram_bvalid,
    output    wire    [1:0]       s_axil_bram_bresp,
    input     wire                s_axil_bram_bready,
    input     wire                s_axil_bram_arvalid,
    input     wire   [31:0]       s_axil_bram_araddr,
    output    wire                s_axil_bram_arready,
    output    wire                s_axil_bram_rvalid,
    output    wire   [31:0]       s_axil_bram_rdata,
    output    wire    [1:0]       s_axil_bram_rresp,
    input     wire                s_axil_bram_rready,

    output    wire  [25:0]        flash_addr,
    inout     wire  [15:4]        flash_data,
    output    wire                flash_oe_n,
    output    wire                flash_we_n
);

    wire                axil_flash_awvalid;
    wire   [31:0]       axil_flash_awaddr;
    wire                axil_flash_awready;
    wire                axil_flash_wvalid;
    wire   [31:0]       axil_flash_wdata;
    wire                axil_flash_wready;
    wire                axil_flash_bvalid;
    wire    [1:0]       axil_flash_bresp;
    wire                axil_flash_bready;
    wire                axil_flash_arvalid;
    wire   [31:0]       axil_flash_araddr;
    wire                axil_flash_arready;
    wire                axil_flash_rvalid;
    wire   [31:0]       axil_flash_rdata;
    wire    [1:0]       axil_flash_rresp;
    wire                axil_flash_rready;

    wire                axil_icap_awvalid;
    wire   [31:0]       axil_icap_awaddr;
    wire                axil_icap_awready;
    wire                axil_icap_wvalid;
    wire   [31:0]       axil_icap_wdata;
    wire                axil_icap_wready;
    wire                axil_icap_bvalid;
    wire    [1:0]       axil_icap_bresp;
    wire                axil_icap_bready;
    wire                axil_icap_arvalid;
    wire   [31:0]       axil_icap_araddr;
    wire                axil_icap_arready;
    wire                axil_icap_rvalid;
    wire   [31:0]       axil_icap_rdata;
    wire    [1:0]       axil_icap_rresp;
    wire                axil_icap_rready;

    wire                axil_macs_awvalid ;
    wire   [31:0]       axil_macs_awaddr  ;
    wire                axil_macs_awready ;
    wire                axil_macs_wvalid  ;
    wire   [31:0]       axil_macs_wdata   ;
    wire                axil_macs_wready  ;
    wire                axil_macs_bvalid  ;
    wire    [1:0]       axil_macs_bresp   ;
    wire                axil_macs_bready  ;
    wire                axil_macs_arvalid ;
    wire   [31:0]       axil_macs_araddr  ;
    wire                axil_macs_arready ;
    wire                axil_macs_rvalid  ;
    wire   [31:0]       axil_macs_rdata   ;
    wire    [1:0]       axil_macs_rresp   ;
    wire                axil_macs_rready  ;
     
    axi_crossbar_update u_crossbar_update (
        .aclk(axil_aclk),                    // input wire aclk
        .aresetn(axil_rstn),              // input wire aresetn
        .s_axi_awaddr (  {axil_macs_awaddr  ,  s_axil_update_awaddr }     ),    // input wire [63 : 0] s_axi_awaddr
        .s_axi_awprot (                                     6'b000000     ),    // input wire [5 : 0] s_axi_awprot
        .s_axi_awvalid(  {axil_macs_awvalid ,  s_axil_update_awvalid}     ),  // input wire [1 : 0] s_axi_awvalid
        .s_axi_awready(  {axil_macs_awready ,  s_axil_update_awready}     ),  // output wire [1 : 0] s_axi_awready
        .s_axi_wdata  (  {axil_macs_wdata   ,  s_axil_update_wdata  }     ),      // input wire [63 : 0] s_axi_wdata
        .s_axi_wstrb  (                                   8'b11111111     ),      // input wire [7 : 0] s_axi_wstrb
        .s_axi_wvalid (  {axil_macs_wvalid  ,  s_axil_update_wvalid }     ),    // input wire [1 : 0] s_axi_wvalid
        .s_axi_wready (  {axil_macs_wready  ,  s_axil_update_wready }     ),    // output wire [1 : 0] s_axi_wready
        .s_axi_bresp  (  {axil_macs_bresp   ,  s_axil_update_bresp  }     ),      // output wire [3 : 0] s_axi_bresp
        .s_axi_bvalid (  {axil_macs_bvalid  ,  s_axil_update_bvalid }     ),    // output wire [1 : 0] s_axi_bvalid
        .s_axi_bready (  {axil_macs_bready  ,  s_axil_update_bready }     ),    // input wire [1 : 0] s_axi_bready
        .s_axi_araddr (  {axil_macs_araddr  ,  s_axil_update_araddr }     ),    // input wire [63 : 0] s_axi_araddr
        .s_axi_arprot (                                     6'b000000     ),    // input wire [5 : 0] s_axi_arprot
        .s_axi_arvalid(  {axil_macs_arvalid ,  s_axil_update_arvalid}     ),  // input wire [1 : 0] s_axi_arvalid
        .s_axi_arready(  {axil_macs_arready ,  s_axil_update_arready}     ),  // output wire [1 : 0] s_axi_arready
        .s_axi_rdata  (  {axil_macs_rdata   ,  s_axil_update_rdata  }     ),      // output wire [63 : 0] s_axi_rdata
        .s_axi_rresp  (  {axil_macs_rresp   ,  s_axil_update_rresp  }     ),      // output wire [3 : 0] s_axi_rresp
        .s_axi_rvalid (  {axil_macs_rvalid  ,  s_axil_update_rvalid }     ),    // output wire [1 : 0] s_axi_rvalid
        .s_axi_rready (  {axil_macs_rready  ,  s_axil_update_rready }     ),    // input wire [1 : 0] s_axi_rready

        .m_axi_awaddr (  {axil_icap_awaddr  ,  axil_flash_awaddr }  ),    // output wire [63 : 0] m_axi_awaddr
        .m_axi_awprot (                                             ),    // output wire [5 : 0] m_axi_awprot
        .m_axi_awvalid(  {axil_icap_awvalid ,  axil_flash_awvalid}  ),  // output wire [1 : 0] m_axi_awvalid
        .m_axi_awready(  {axil_icap_awready ,  axil_flash_awready}  ),  // input wire [1 : 0] m_axi_awready
        .m_axi_wdata  (  {axil_icap_wdata   ,  axil_flash_wdata  }  ),      // output wire [63 : 0] m_axi_wdata
        .m_axi_wstrb  (                                             ),      // output wire [7 : 0] m_axi_wstrb
        .m_axi_wvalid (  {axil_icap_wvalid  ,  axil_flash_wvalid }  ),    // output wire [1 : 0] m_axi_wvalid
        .m_axi_wready (  {axil_icap_wready  ,  axil_flash_wready }  ),    // input wire [1 : 0] m_axi_wready
        .m_axi_bresp  (  {axil_icap_bresp   ,  axil_flash_bresp  }  ),      // input wire [3 : 0] m_axi_bresp
        .m_axi_bvalid (  {axil_icap_bvalid  ,  axil_flash_bvalid }  ),    // input wire [1 : 0] m_axi_bvalid
        .m_axi_bready (  {axil_icap_bready  ,  axil_flash_bready }  ),    // output wire [1 : 0] m_axi_bready
        .m_axi_araddr (  {axil_icap_araddr  ,  axil_flash_araddr }  ),    // output wire [63 : 0] m_axi_araddr
        .m_axi_arprot (                                             ),    // output wire [5 : 0] m_axi_arprot
        .m_axi_arvalid(  {axil_icap_arvalid ,  axil_flash_arvalid}  ),  // output wire [1 : 0] m_axi_arvalid
        .m_axi_arready(  {axil_icap_arready ,  axil_flash_arready}  ),  // input wire [1 : 0] m_axi_arready
        .m_axi_rdata  (  {axil_icap_rdata   ,  axil_flash_rdata  }  ),      // input wire [63 : 0] m_axi_rdata
        .m_axi_rresp  (  {axil_icap_rresp   ,  axil_flash_rresp  }  ),      // input wire [3 : 0] m_axi_rresp
        .m_axi_rvalid (  {axil_icap_rvalid  ,  axil_flash_rvalid }  ),    // input wire [1 : 0] m_axi_rvalid
        .m_axi_rready (  {axil_icap_rready  ,  axil_flash_rready }  )    // output wire [1 : 0] m_axi_rready
    );

    wire startupe3_eos;
    flash_update  u_flash_update (
        .axil_aclk               ( axil_aclk                 ),
        .axil_rstn               ( axil_rstn                 ),
        .s_axil_awvalid          ( axil_flash_awvalid     ),              
        .s_axil_awaddr           ( axil_flash_awaddr   ),  
        .s_axil_awready          ( axil_flash_awready      ),              
        .s_axil_wvalid           ( axil_flash_wvalid       ),              
        .s_axil_wdata            ( axil_flash_wdata    ),              
        .s_axil_wready           ( axil_flash_wready       ),              
        .s_axil_bvalid           ( axil_flash_bvalid       ),              
        .s_axil_bresp            ( axil_flash_bresp      ),              
        .s_axil_bready           ( axil_flash_bready       ),              
        .s_axil_arvalid          ( axil_flash_arvalid      ),              
        .s_axil_araddr           ( axil_flash_araddr   ),   
        .s_axil_arready          ( axil_flash_arready      ),              
        .s_axil_rvalid           ( axil_flash_rvalid       ),              
        .s_axil_rdata            ( axil_flash_rdata    ),              
        .s_axil_rresp            ( axil_flash_rresp      ),              
        .s_axil_rready           ( axil_flash_rready       ),              
        .flash_addr              ( flash_addr                ),
        .flash_oe_n              ( flash_oe_n                ),
        .flash_we_n              ( flash_we_n                ),
        .flash_data              ( flash_data                ),
        .startupe3_eos           ( startupe3_eos            )
);

    wire  [10:0] macs_ram_wr_addr  ;
    wire  [15:0] macs_ram_wr_data  ;
    wire         macs_ram_wr_en    ;
    
    wire manual_read;
    wire rdmacs_mode; 
    
    read_macs_ctl u_read_macs_ctl(
        .axil_aclk          ( axil_aclk ),
        .axil_rstn          ( axil_rstn ),
        .manual_read        ( manual_read       ),
        .mode               ( ~rdmacs_mode       ),
        .m_axil_macs_awvalid( axil_macs_awvalid ),
        .m_axil_macs_awaddr ( axil_macs_awaddr  ),
        .m_axil_macs_awready( axil_macs_awready ),
        .m_axil_macs_wvalid ( axil_macs_wvalid  ),
        .m_axil_macs_wdata  ( axil_macs_wdata   ),
        .m_axil_macs_wready ( axil_macs_wready  ),
        .m_axil_macs_bvalid ( axil_macs_bvalid  ),
        .m_axil_macs_bresp  ( axil_macs_bresp   ),
        .m_axil_macs_bready ( axil_macs_bready  ),
        .m_axil_macs_arvalid( axil_macs_arvalid ),
        .m_axil_macs_araddr ( axil_macs_araddr  ),
        .m_axil_macs_arready( axil_macs_arready ),
        .m_axil_macs_rvalid ( axil_macs_rvalid  ),
        .m_axil_macs_rdata  ( axil_macs_rdata   ),
        .m_axil_macs_rresp  ( axil_macs_rresp   ),
        .m_axil_macs_rready ( axil_macs_rready  ),
        .macs_ram_wr_addr   ( macs_ram_wr_addr  ),
        .macs_ram_wr_data   ( macs_ram_wr_data  ),
        .macs_ram_wr_en     ( macs_ram_wr_en    )
    );

    wire ip2intc_irpt;
    axi_hwicap_0 u_hwicap (
        .icap_clk     (axil_aclk    ),            // input wire icap_clk
        .eos_in       (startupe3_eos),                // input wire eos_in
        .s_axi_aclk   ( axil_aclk   ),        // input wire s_axi_aclk
        .s_axi_aresetn( axil_rstn   ),  // input wire s_axi_aresetn
        .s_axi_awaddr (axil_icap_awaddr  - 10'h200  ),    // input wire [8 : 0] s_axi_awaddr
        .s_axi_awvalid(axil_icap_awvalid   ),  // input wire s_axi_awvalid
        .s_axi_awready(axil_icap_awready   ),  // output wire s_axi_awready
        .s_axi_wdata  (axil_icap_wdata     ),      // input wire [31 : 0] s_axi_wdata
        .s_axi_wstrb  (4'b1111     ),      // input wire [3 : 0] s_axi_wstrb
        .s_axi_wvalid (axil_icap_wvalid    ),    // input wire s_axi_wvalid
        .s_axi_wready (axil_icap_wready    ),    // output wire s_axi_wready
        .s_axi_bresp  (axil_icap_bresp     ),      // output wire [1 : 0] s_axi_bresp
        .s_axi_bvalid (axil_icap_bvalid    ),    // output wire s_axi_bvalid
        .s_axi_bready (axil_icap_bready    ),    // input wire s_axi_bready
        .s_axi_araddr (axil_icap_araddr    - 10'h200 ),    // input wire [8 : 0] s_axi_araddr
        .s_axi_arvalid(axil_icap_arvalid   ),  // input wire s_axi_arvalid
        .s_axi_arready(axil_icap_arready   ),  // output wire s_axi_arready
        .s_axi_rdata  (axil_icap_rdata     ),      // output wire [31 : 0] s_axi_rdata
        .s_axi_rresp  (axil_icap_rresp     ),      // output wire [1 : 0] s_axi_rresp
        .s_axi_rvalid (axil_icap_rvalid    ),    // output wire s_axi_rvalid
        .s_axi_rready (axil_icap_rready    ),    // input wire s_axi_rready
        .ip2intc_irpt (ip2intc_irpt)    // output wire ip2intc_irpt
    );

    read_macs  u_read_macs (
        .axil_aclk(axil_aclk),
        .resetn(axil_rstn),
        
        .s_axil_bram_awvalid      (s_axil_bram_awvalid      ),      
        .s_axil_bram_awaddr       (s_axil_bram_awaddr   ),   
        .s_axil_bram_awready      (s_axil_bram_awready      ),     
        .s_axil_bram_wvalid       (s_axil_bram_wvalid       ),      
        .s_axil_bram_wdata        (s_axil_bram_wdata     ),    
        .s_axil_bram_wready       (s_axil_bram_wready       ),      
        .s_axil_bram_bvalid       (s_axil_bram_bvalid       ),      
        .s_axil_bram_bresp        (s_axil_bram_bresp      ),     
        .s_axil_bram_bready       (s_axil_bram_bready       ),      
        .s_axil_bram_arvalid      (s_axil_bram_arvalid      ),     
        .s_axil_bram_araddr       (s_axil_bram_araddr   ),   
        .s_axil_bram_arready      (s_axil_bram_arready      ),     
        .s_axil_bram_rvalid       (s_axil_bram_rvalid      ),      
        .s_axil_bram_rdata        (s_axil_bram_rdata     ),    
        .s_axil_bram_rresp        (s_axil_bram_rresp      ),     
        .s_axil_bram_rready       (s_axil_bram_rready       ),
        
        .manual_read              (manual_read),
        .rdmacs_mode              (rdmacs_mode),
        
        .bram_wr_addr            ( macs_ram_wr_addr ),
        .bram_wr_data            ( macs_ram_wr_data ),
        .bram_wr_en              ( macs_ram_wr_en   )

    );

endmodule
`resetall