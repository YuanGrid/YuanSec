module fifo_async#(
    parameter  DATA_WIDTH       = 32,
	parameter  WRITE_DEPTH      = 512,
    parameter  WRITE_DEPTH_WIDTH= 9,
    parameter  PROG_FULL_THRESH = 500,
    parameter  FIFO_MEMORY_TYPE = "block"  //block distributed auto
)(      
    input        			    rst       ,
    input        			    wr_clk    ,
    input   [DATA_WIDTH-1:0]    din       ,
    input                       wr_en     ,
	input                       rd_clk    ,
    input                       rd_en     ,
    output  [DATA_WIDTH-1:0]    dout      ,
	output                      prog_full ,
    output                      full      ,
    output                      empty     ,
    output  [WRITE_DEPTH_WIDTH-1:0] wr_data_count,
    output  [WRITE_DEPTH_WIDTH-1:0] rd_data_count
);	   

xpm_fifo_async #(
      .CDC_SYNC_STAGES(2),       
      .DOUT_RESET_VALUE("0"),    
      .ECC_MODE("no_ecc"),       
      .FIFO_MEMORY_TYPE(FIFO_MEMORY_TYPE),
      .FIFO_READ_LATENCY(0), 
      .PROG_FULL_THRESH(PROG_FULL_THRESH),		  
      .FIFO_WRITE_DEPTH(WRITE_DEPTH),   
      .FULL_RESET_VALUE(0),            
      .READ_DATA_WIDTH(DATA_WIDTH),      
      .READ_MODE("fwft"),        
      .RELATED_CLOCKS(0),        
      .USE_ADV_FEATURES("0606"), 
      .WAKEUP_TIME(0),           
      .WR_DATA_COUNT_WIDTH(WRITE_DEPTH_WIDTH),
      .RD_DATA_COUNT_WIDTH(WRITE_DEPTH_WIDTH),
      .WRITE_DATA_WIDTH(DATA_WIDTH)      
   )
   u_xpm_fifo_async (
      .rst          (rst      ),
	  .wr_clk       (wr_clk   ), 
      .rd_clk       (rd_clk   ),
	  .wr_en        (wr_en    ), 
      .din          (din      ), 
	  .rd_en        (rd_en    ),
      .dout         (dout     ),                                             
      .empty        (empty    ),
      .prog_full    (prog_full),	  
      .full         (full     ),
      .wr_data_count(wr_data_count),
      .rd_data_count(rd_data_count)
   );

endmodule
