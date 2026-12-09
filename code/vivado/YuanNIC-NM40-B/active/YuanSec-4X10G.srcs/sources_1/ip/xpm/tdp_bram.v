module tdp_bram#(
	parameter ADDR_WIDTH  = 9 ,
	parameter DATA_WIDTH  = 32 ,
    parameter DATA_DEEP   = 512, // = 2**ADDR_WIDTH
	parameter READ_LATENCY_B = 2,
    parameter CLOCK_MODE  = "common_clock",  //common_clock independent_clock
    parameter MEMORY_TYPE = "block"  //block distributed auto ultra

)(      
    input        			   clka  ,
	input                      rsta  ,
    input        			   wea   ,
    input   [ADDR_WIDTH-1:0]   addra ,
    input   [DATA_WIDTH-1:0]   dina  ,
	output  [DATA_WIDTH-1:0]   douta ,
	
    input                      clkb  ,
    input                      rstb  ,	
	input                      web   ,
	input   [ADDR_WIDTH-1:0]   addrb ,
	input   [DATA_WIDTH-1:0]   dinb  ,
    output  [DATA_WIDTH-1:0]   doutb                      
);	


xpm_memory_tdpram #(
      .ADDR_WIDTH_A(ADDR_WIDTH),               
      .ADDR_WIDTH_B(ADDR_WIDTH),               
      .AUTO_SLEEP_TIME(0),            
      .BYTE_WRITE_WIDTH_A(DATA_WIDTH),        
      .BYTE_WRITE_WIDTH_B(DATA_WIDTH),        
      .CLOCKING_MODE(CLOCK_MODE), 
      .ECC_MODE("no_ecc"),            
      .MEMORY_INIT_FILE("none"),      
      .MEMORY_INIT_PARAM("0"),        
      .MEMORY_OPTIMIZATION("true"),   
      .MEMORY_PRIMITIVE(MEMORY_TYPE),      
      .MEMORY_SIZE(DATA_WIDTH*DATA_DEEP),             
      .MESSAGE_CONTROL(0),            
      .READ_DATA_WIDTH_A(DATA_WIDTH),         
      .READ_DATA_WIDTH_B(DATA_WIDTH),         
      .READ_LATENCY_A(2),             
      .READ_LATENCY_B(READ_LATENCY_B),             
      .READ_RESET_VALUE_A("0"),       
      .READ_RESET_VALUE_B("0"),       
      .USE_EMBEDDED_CONSTRAINT(0),    
      .USE_MEM_INIT(1),               
      .WAKEUP_TIME("disable_sleep"),  
      .WRITE_DATA_WIDTH_A(DATA_WIDTH),        
      .WRITE_DATA_WIDTH_B(DATA_WIDTH),        
      .WRITE_MODE_A("READ_FIRST"),     
      .WRITE_MODE_B("READ_FIRST")      
   )
   u_xpm_memory_tdpram  (
      .dbiterra			(        ),                                          
      .dbiterrb			(        ),
      .sbiterra			(        ),                                          
      .sbiterrb			(        ),
	  .sleep		    (1'b0    ), 
      .injectdbiterra   (1'b0    ), 
      .injectdbiterrb   (1'b0    ), 
      .injectsbiterra   (1'b0    ),                                       
      .injectsbiterrb   (1'b0    ),
	  	                                     
      .rsta             (rsta    ),                 
      .rstb             (rstb    ), 
 	  .ena              (1'b1    ),                       
      .enb              (1'b1    ),                                                             
      .regcea           (1'b1    ),                
      .regceb           (1'b1    ),    
                              
      .clka             (clka    ),
      .wea              (wea     ),
      .addra            (addra   ),
      .dina             (dina    ),
      .douta            (douta   ),
      .clkb             (clkb    ),
      .web              (web     ),
      .addrb            (addrb   ),
      .dinb             (dinb    ),
      .doutb            (doutb   )        
                                    
   );

endmodule
