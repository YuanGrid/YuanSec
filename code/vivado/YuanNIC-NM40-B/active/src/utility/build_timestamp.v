module build_datetime #(parameter XKU5P_BASE = 0) (
    output [31:0] fpga_build_date,
    output [31:0] fpga_build_time);
    
    wire cfg_clk;
    wire [31:0] cfg_data;
    wire cfg_valid;
    
    USR_ACCESSE2 USR_ACCESSE2_inst (
      .CFGCLK(cfg_clk),      
      .DATA(cfg_data),       
      .DATAVALID(cfg_valid)  
    );
				
    wire [5:0] year     = cfg_data[22:17];
    wire [3:0] month = cfg_data[26:23];
    wire [4:0] day      = cfg_data[31:27];
    wire [4:0] hour    = cfg_data[16:12];
    wire [5:0] minute = cfg_data[11:6];
    wire [5:0] second = cfg_data[5:0];
    
    generate 
        if(XKU5P_BASE) 
            assign fpga_build_date[31:24] = 8'hBA;
        else
            assign fpga_build_date[31:24] = 8'h20;
    endgenerate
    
    bin2bcd year_bcd(year,fpga_build_date[23:16]);
    bin2bcd mon_bcd(month,fpga_build_date[15:8]);
    bin2bcd day_bcd(day,fpga_build_date[7:0]);
    
    assign fpga_build_time[31:24] = 8'h00;
    bin2bcd hour_bcd(hour,fpga_build_time[23:16]);
    bin2bcd minute_bcd(minute,fpga_build_time[15:8]);
    bin2bcd second_bcd(second,fpga_build_time[7:0]);
        
endmodule
    

module bin2bcd(
   input [5:0] bin,
   output reg [7:0] bcd
   );
   
integer i;
always @(bin) begin
    bcd=0;		 	
    for (i=0;i<6;i=i+1) begin					
       if (bcd[3:0] >= 5) bcd[3:0] = bcd[3:0] + 3;
	   if (bcd[7:4] >= 5) bcd[7:4] = bcd[7:4] + 3;
	   bcd = {bcd[7:0],bin[5-i]};			 
    end
end
endmodule


