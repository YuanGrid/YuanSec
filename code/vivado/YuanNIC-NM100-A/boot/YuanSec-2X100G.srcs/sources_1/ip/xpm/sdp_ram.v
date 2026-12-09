module sdp_ram#(
	parameter ADDR_WIDTH  = 9 ,
	parameter DATA_WIDTH  = 32 ,
    parameter DATA_DEEP   = 512, // = 2**ADDR_WIDTH
	parameter READ_LATENCY_B = 2,
    parameter CLOCK_MODE  = "common_clock",  //common_clock independent_clock
    parameter MEMORY_TYPE = "block"  //block distributed auto ultra
)(      
    input        			   clka  ,
    input        			   wea   ,
    input   [ADDR_WIDTH-1:0]   addra ,
    input   [DATA_WIDTH-1:0]   dina  ,
	
    input                      clkb  ,
    input                      rstb  ,	
	input   [ADDR_WIDTH-1:0]   addrb ,
    output  [DATA_WIDTH-1:0]   doutb                      
);	   

xpm_memory_sdpram #(
      .ADDR_WIDTH_A(ADDR_WIDTH),               
      .ADDR_WIDTH_B(ADDR_WIDTH),               
      .AUTO_SLEEP_TIME(0),            
      .BYTE_WRITE_WIDTH_A(DATA_WIDTH),       
      .CLOCKING_MODE(CLOCK_MODE), 
      .ECC_MODE("no_ecc"),            
      .MEMORY_INIT_FILE("none"),      
      .MEMORY_INIT_PARAM("0"),        
      .MEMORY_OPTIMIZATION("true"),   
      .MEMORY_PRIMITIVE(MEMORY_TYPE),      
      .MEMORY_SIZE(DATA_DEEP*DATA_WIDTH),           
      .MESSAGE_CONTROL(0),            
      .READ_DATA_WIDTH_B(DATA_WIDTH),        
      .READ_LATENCY_B(READ_LATENCY_B),             
      .READ_RESET_VALUE_B("0"),       
      .USE_EMBEDDED_CONSTRAINT(0),    
      .USE_MEM_INIT(1),               
      .WAKEUP_TIME("disable_sleep"),  
      .WRITE_DATA_WIDTH_A(DATA_WIDTH),       
      .WRITE_MODE_B("read_first")    
   )
   u_xpm_memory_sdpram  (
      .dbiterrb			(              ),
	  .sbiterrb			(              ),
      .sleep			(1'b0          ),	  
      .injectdbiterra	(1'b0          ), 
      .injectsbiterra	(1'b0          ), 
	         
      .clka				(clka          ),                    
      .ena				(1'b1          ), 
	  .wea				(wea	       ),
      .addra			(addra         ),
      .dina				(dina	       ), 
	  
      .clkb				(clkb          ), 
      .rstb				(rstb          ),	  
      .enb				(1'b1          ),     	
      .regceb			(1'b1          ), 	  
      .addrb			(addrb         ), 
      .doutb			(doutb         )
   ); 

endmodule
