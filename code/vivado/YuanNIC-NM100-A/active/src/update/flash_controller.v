`timescale 1 ns / 100 ps
//`define SIM
`define ASIZE    26
`define DSIZE    16
`define MT28EW01GABAA1L
`define SYS_CLK    125000000

module norflash_ctrl(//common
    sys_clk,
    sys_rst_n,
    sys_cmd_i,
    flash_req_i,
    flash_ack_o,
    busy_o,
    //read
    sys_rd_addr_i,
    sys_data_o,
    //write
    sys_wr_addr_i,
    sys_data_i,
    //buf program 
    bufprog_raddr,
    bufprog_data,
    //page read
    rdpage_waddr,
    rdpage_we,
    //rdpage_data,
    //flash
    flash_addr,
    flash_data_i,
    flash_data_o,
    flash_data_t,
    flash_ce_n,
    flash_oe_n,
    flash_we_n,
    flash_rst_n
    );
`ifdef MT28EW01GABAA1L
    `define CLAP_WIDTH    4    
    `define CLAP    15                
    `define SECT_TIME    137500000    
    `define BYTE_WR_TIME    6250  
    `define PAGE_RD_LEN   16 
    `define CLAP_PR 5     
    `define BUF_WR_TIME  250000
`endif

`ifdef SIM
    parameter ST_WIDTH = 72;
    parameter IDLE         = "IDLE.....",
              BYTE_RD      = "BYTE_RD..",
              BYTE_WR1     = "BYTE_WR1.",
              BYTE_WR2     = "BYTE_WR2.",
              BYTE_WR3     = "BYTE_WR3.",
              BYTE_WR4     = "BYTE_WR4.",
              SECT_ERA1    = "SECT_ERA1",
              SECT_ERA2    = "SECT_ERA2",
              SECT_ERA3    = "SECT_ERA3",
              SECT_ERA4    = "SECT_ERA4",
              SECT_ERA5    = "SECT_ERA5",
              SECT_ERA6    = "SECT_ERA6",
              SECT_WAIT    = "SECT_WAIT",
              BYTE_WR_WAIT = "BYTE_WR_W",
              PAGE_RD1     = "PAGE_RD1" ,
              PAGE_RD2     = "PAGE_RD2",
              BUF_WR1      = "BUF_WR1." , //555 aa
              BUF_WR2      = "BUF_WR2." , //2aa 55
              BUF_WR3      = "BUF_WR3." , //BAd 25
              BUF_WR4      = "BUF_WR4." , //BAd N
              BUF_WR5      = "BUF_WR5." , //PA PD
              BUF_WR6      = "BUF_WR6." , //BAd 29
	      BUF_WR6_DLY  = "BUF_WR6D" ,
              BUF_WR7      = "BUF_WR7." ,
              BUF_WR8      = "BUF_WR8." ;
`else
    parameter ST_WIDTH = 25;
    `define FSM    25
    parameter IDLE          = `FSM'b0_0000_0000_0000_0000_0000_0001,
              BYTE_RD       = `FSM'b0_0000_0000_0000_0000_0000_0010,
              BYTE_WR1      = `FSM'b0_0000_0000_0000_0000_0000_0100,
              BYTE_WR2      = `FSM'b0_0000_0000_0000_0000_0000_1000,
              BYTE_WR3      = `FSM'b0_0000_0000_0000_0000_0001_0000,
              BYTE_WR4      = `FSM'b0_0000_0000_0000_0000_0010_0000,
              SECT_ERA1     = `FSM'b0_0000_0000_0000_0000_0100_0000,
              SECT_ERA2     = `FSM'b0_0000_0000_0000_0000_1000_0000,
              SECT_ERA3     = `FSM'b0_0000_0000_0000_0001_0000_0000,
              SECT_ERA4     = `FSM'b0_0000_0000_0000_0010_0000_0000,
              SECT_ERA5     = `FSM'b0_0000_0000_0000_0100_0000_0000,
              SECT_ERA6     = `FSM'b0_0000_0000_0000_1000_0000_0000,
              SECT_WAIT     = `FSM'b0_0000_0000_0001_0000_0000_0000,
              BYTE_WR_WAIT  = `FSM'b0_0000_0000_0010_0000_0000_0000,
              PAGE_RD1      = `FSM'b0_0000_0000_0100_0000_0000_0000,
              PAGE_RD2      = `FSM'b0_0000_0000_1000_0000_0000_0000,
              BUF_WR1       = `FSM'b0_0000_0001_0000_0000_0000_0000,
              BUF_WR2       = `FSM'b0_0000_0010_0000_0000_0000_0000,
              BUF_WR3       = `FSM'b0_0000_0100_0000_0000_0000_0000,
              BUF_WR4       = `FSM'b0_0000_1000_0000_0000_0000_0000,
              BUF_WR5       = `FSM'b0_0001_0000_0000_0000_0000_0000,
              BUF_WR6       = `FSM'b0_0010_0000_0000_0000_0000_0000,
              BUF_WR6_DLY   = `FSM'b0_0100_0000_0000_0000_0000_0000,
              BUF_WR7       = `FSM'b0_1000_0000_0000_0000_0000_0000,
	      BUF_WR8       = `FSM'b1_0000_0000_0000_0000_0000_0000; 
`endif
//common
input sys_clk;
input sys_rst_n;
input [2:0] sys_cmd_i;      
input flash_req_i;          
output flash_ack_o;
output reg busy_o;
//read
input [`ASIZE-1:0] sys_rd_addr_i;
output [`DSIZE-1:0] sys_data_o;
//write
input [`DSIZE-1:0] sys_data_i;
input [`ASIZE-1:0] sys_wr_addr_i;
//buf program 
output [8:0]        bufprog_raddr;
input  [`DSIZE-1:0] bufprog_data;
//page read
output reg [3:0]    rdpage_waddr;
output reg          rdpage_we;
//output [`DSIZE-1:0] rdpage_data,
//flash
(*mark_debug="true"*)output [`ASIZE-1:0] flash_addr;
(*mark_debug="true"*)input [`DSIZE-1:0]  flash_data_i;    
(*mark_debug="true"*)output [`DSIZE-1:0] flash_data_o;
output [`DSIZE-1:0] flash_data_t;
(*mark_debug="true"*)output flash_we_n;
(*mark_debug="true"*)output flash_ce_n;
(*mark_debug="true"*)output flash_oe_n;
(*mark_debug="true"*)output flash_rst_n;

//capture the posedge of flash_req_i;
reg flash_req_r = 0;
always @ (posedge sys_clk) 
begin
    if(sys_rst_n == 1'b0) 
        flash_req_r <= 0;
    else 
        flash_req_r <= flash_req_i;
end

(*mark_debug="true"*)wire rqst_edge = flash_req_i & ~flash_req_r;

(*mark_debug="true"*)reg do_byte_rd = 0;    
(*mark_debug="true"*)reg do_sect_era = 0;   
(*mark_debug="true"*)reg do_byte_wr = 0;    
(*mark_debug="true"*)reg do_buf_wr = 0;    
(*mark_debug="true"*)reg do_page_rd = 0;
always @ (posedge sys_clk) 
begin
    if(sys_rst_n == 1'b0) begin
        do_byte_rd <= 0;
        do_sect_era <= 0;
        do_byte_wr <= 0;
        do_buf_wr <= 0;
        do_page_rd <= 0;
    end else if(flash_ack_o) begin
        do_byte_rd <= 0;
        do_sect_era <= 0;
        do_byte_wr <= 0;
        do_buf_wr <= 0;
        do_page_rd <= 0;
    end else if(rqst_edge) begin
        case(sys_cmd_i)
            3'd0:   begin
                        do_byte_rd <= 1;     
                        do_sect_era <= 0;
                        do_byte_wr <= 0;
                        do_buf_wr <= 0;
                        do_page_rd <= 0;
                    end
            3'd1:   begin                    
                        do_byte_wr <= 1;
                        do_byte_rd <= 0;
                        do_sect_era <= 0;
                        do_buf_wr <= 0;
                        do_page_rd <= 0;
                    end
            3'd2:   begin                    
                        do_sect_era <= 1;
                        do_byte_wr <= 0;
                        do_byte_rd <= 0;
                        do_buf_wr <= 0;
                        do_page_rd <= 0;
                    end
            3'd3:   begin                    
                        do_buf_wr <= 1;
                        do_byte_rd <= 0;
                        do_sect_era <= 0;
                        do_byte_wr <= 0;
                        do_page_rd <= 0;
                    end
            3'd4:   begin                    
                        do_page_rd <= 1;
                        do_buf_wr <= 0;
                        do_byte_rd <= 0;
                        do_sect_era <= 0;
                        do_byte_wr <= 0;
                    end
            default:begin
                        do_byte_rd <= 0;
                        do_sect_era <= 0;
                        do_byte_wr <= 0;
                        do_page_rd <= 0;
                        do_buf_wr <= 0;
                    end
        endcase
    end else begin
        do_byte_rd <= do_byte_rd;
        do_sect_era <= do_sect_era;
        do_byte_wr <= do_byte_wr;
        do_buf_wr <= do_buf_wr;
        do_page_rd <= do_page_rd;
    end
end

//combine all does
wire do_process = do_byte_rd|do_sect_era|do_byte_wr |do_buf_wr|do_page_rd;
(*mark_debug="true"*)reg flash_req_r1 = 0;
//GENERATE CLOCK CLAP
(*mark_debug="true"*)reg [`CLAP_WIDTH-1:0] clk_clap = `CLAP_WIDTH'd0;

//fsm
(*mark_debug="true"*)reg [ST_WIDTH-1:0] c_st = IDLE;
(*mark_debug="true"*)reg [ST_WIDTH-1:0] n_st = IDLE;
(*mark_debug="true"*)reg [39:0] sect_time_cnt = 0;    

always @ (posedge sys_clk) 
begin
    if(sys_rst_n == 1'b0) 
        sect_time_cnt <= 0;
    else if((c_st == SECT_WAIT)&&(sect_time_cnt < `SECT_TIME-1))    
        sect_time_cnt <= sect_time_cnt + 1'd1;
    else if(sect_time_cnt == `SECT_TIME-1) 
        sect_time_cnt <= 0;
    else 
        sect_time_cnt <= sect_time_cnt;
end

//GENERATE BYTE_WR_TIME_CNT
(*mark_debug="true"*)reg [14:0] byte_wr_time_cnt = 0;
always @ (posedge sys_clk) 
begin
    if(sys_rst_n == 1'b0)      
        byte_wr_time_cnt <= 0;
    else if((c_st == BYTE_WR_WAIT)&&(byte_wr_time_cnt < `BYTE_WR_TIME-1))    
        byte_wr_time_cnt <= byte_wr_time_cnt + 1'd1;
    else if(byte_wr_time_cnt == `BYTE_WR_TIME-1) 
        byte_wr_time_cnt <= 0;
    else 
        byte_wr_time_cnt <= byte_wr_time_cnt;
end

//GENERATE BUF_WR_TIME_CNT
(*mark_debug="true"*)reg [18:0] buf_wr_time_cnt = 0;
always @ (posedge sys_clk) 
begin
    if(sys_rst_n == 1'b0)      
        buf_wr_time_cnt <= 0;
    else if((c_st == BUF_WR8  )&&(buf_wr_time_cnt < (`BUF_WR_TIME - 1)  ))    
        buf_wr_time_cnt <= buf_wr_time_cnt + 1'd1;
    else if(buf_wr_time_cnt == `BUF_WR_TIME-1) 
        buf_wr_time_cnt <= 0;
    else 
        buf_wr_time_cnt <= buf_wr_time_cnt;
end

(* mark_debug="true" *)reg [3:0] polling_cnt;
always@(posedge sys_clk)
begin
    if(!sys_rst_n)
        polling_cnt <= 'd0;
    else if(c_st == BUF_WR8)
        polling_cnt <= polling_cnt + 1'b1;
end

(* mark_debug="true" *)reg [7:0] buf_wr6_dlycnt;
always@(posedge sys_clk)
begin
    if(!sys_rst_n)
        buf_wr6_dlycnt <= 'd0;
    else if(c_st == BUF_WR6_DLY)
        buf_wr6_dlycnt <= buf_wr6_dlycnt + 1'b1;
end


always @ (posedge sys_clk) 
begin
    if(sys_rst_n == 1'b0)    
        clk_clap <= `CLAP_WIDTH'd0;
    else if(flash_ack_o) 
        clk_clap <= `CLAP_WIDTH'd0;
    else if(clk_clap >= `CLAP_WIDTH'd`CLAP_PR && c_st == PAGE_RD2 )
        clk_clap <= `CLAP_WIDTH'd1;
    else if(clk_clap == `CLAP_WIDTH'd`CLAP)
        clk_clap <= `CLAP_WIDTH'd1;
    else if(do_process) 
        clk_clap <= clk_clap + 1'd1;
    else 
        clk_clap <= clk_clap;
end

//FSM1-1
always @ (posedge sys_clk) 
begin
    if(sys_rst_n == 1'b0) 
        c_st <= IDLE;
    else 
        c_st <= n_st;
end


wire [4:0] do_type = {do_page_rd,do_buf_wr,do_sect_era,do_byte_rd,do_byte_wr};        
//FSM1-2
always @ (*) begin
    case(c_st)
        IDLE:   begin
                    case(do_type)
                        5'b00001:n_st = BYTE_WR1;
                        5'b00010:n_st = BYTE_RD;
                        5'b00100:n_st = SECT_ERA1;
                        5'b01000:n_st = BUF_WR1;
                        5'b10000:n_st = PAGE_RD1;
                        default:n_st = IDLE;
                    endcase
                end
        BYTE_RD:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?IDLE:BYTE_RD;
                end
        BYTE_WR1:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BYTE_WR2:BYTE_WR1;
                end
        BYTE_WR2:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BYTE_WR3:BYTE_WR2;
                end
        BYTE_WR3:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BYTE_WR4:BYTE_WR3;
                end
        BYTE_WR4:begin
                n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BYTE_WR_WAIT:BYTE_WR4;
            end
        BYTE_WR_WAIT:begin
                n_st = ((byte_wr_time_cnt >=`BYTE_WR_TIME-1))?IDLE:BYTE_WR_WAIT;
            end
        SECT_ERA1:begin
                n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?SECT_ERA2:SECT_ERA1;
            end
        SECT_ERA2:begin
                n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?SECT_ERA3:SECT_ERA2;
            end
        SECT_ERA3:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?SECT_ERA4:SECT_ERA3;
                end
        SECT_ERA4:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?SECT_ERA5:SECT_ERA4;
                end
        SECT_ERA5:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?SECT_ERA6:SECT_ERA5;
                end
        SECT_ERA6:begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?SECT_WAIT:SECT_ERA6;
                end
        SECT_WAIT:begin
                    n_st = ((sect_time_cnt == `SECT_TIME-1))?IDLE:SECT_WAIT;
                end
        PAGE_RD1 :begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?PAGE_RD2:PAGE_RD1;
                end
        PAGE_RD2 :begin
                    n_st = (clk_clap >= `CLAP_WIDTH'd`CLAP_PR && flash_addr[3:0] == 4'b1111)? IDLE:PAGE_RD2;
                end
        BUF_WR1 : begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BUF_WR2:BUF_WR1;
                end 
        BUF_WR2 : begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BUF_WR3:BUF_WR2;
                end 
        BUF_WR3 : begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BUF_WR4:BUF_WR3;
                end 
        BUF_WR4 : begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BUF_WR5:BUF_WR4;
                end 
        BUF_WR5 : begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP && flash_addr[8:0] == 9'd511)?BUF_WR6:BUF_WR5;
                end 
        BUF_WR6 : begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BUF_WR6_DLY:BUF_WR6;
                end
        BUF_WR6_DLY : begin
	            n_st = (buf_wr6_dlycnt > 150)?BUF_WR7:BUF_WR6_DLY;
		end
	BUF_WR7 : begin
                    n_st = (clk_clap == `CLAP_WIDTH'd`CLAP)?BUF_WR8:BUF_WR7;
                end 
        BUF_WR8 : begin
                    n_st = (buf_wr_time_cnt >= (`BUF_WR_TIME -1))?IDLE:BUF_WR8;
                end 
        default:begin
                n_st = IDLE;
            end
    endcase
end

//FSM1-3
(*mark_debug="true"*)reg [3:0] cmd_r = 0;
(*mark_debug="true"*)reg [`DSIZE-1:0] sys_data_o = 0;
(*mark_debug="true"*)reg [`ASIZE-1:0] flash_addr = 0;
(*mark_debug="true"*)reg [`DSIZE-1:0] data_buf = 0;
(*mark_debug="true"*)reg link = 0;
always @ (posedge sys_clk) begin
    if(1'b0 == sys_rst_n) begin
        cmd_r <= 4'b0011;
        flash_addr <= 0;
        data_buf <= 0;
        sys_data_o <= 0;
        rdpage_waddr <= 0;
        rdpage_we <= 1'b0;
        link <= 0;
        busy_o <= 1'b0;
    end else begin
        busy_o <= 1'b1;
        rdpage_waddr <= 0;
        rdpage_we <= 1'b0;
        
        case(n_st)
            IDLE:begin
                    cmd_r <= 4'b0011;
                    flash_addr <= flash_addr;
                    data_buf <= data_buf;
                    sys_data_o <= sys_data_o;
                    link <= 0;
                    busy_o <= 1'b0;
                end
            BYTE_RD:begin
                    cmd_r <= 4'b0011;
                    flash_addr <= sys_rd_addr_i;
                    data_buf <= data_buf;      
                    sys_data_o <= (clk_clap == `CLAP_WIDTH'd14)?flash_data_i:sys_data_o;
                    link <= 0;
                end
            SECT_ERA1:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h000555;
                    data_buf <= `DSIZE'haa;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            SECT_ERA2:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h0002aa;
                    data_buf <= `DSIZE'h55;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            SECT_ERA3:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h000555;
                    data_buf <= `DSIZE'h80;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            SECT_ERA4:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h000555;
                    data_buf <= `DSIZE'haa;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            SECT_ERA5:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h0002aa;
                    data_buf <= `DSIZE'h55;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            SECT_ERA6:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= sys_wr_addr_i;        //sector address
                    data_buf <= `DSIZE'h30;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            SECT_WAIT:begin                     //wait for Physical sector erase time
                    cmd_r <= 4'b1111;
                    flash_addr <= flash_addr;
                    data_buf <= data_buf;
                    sys_data_o <= sys_data_o;
                    link <= 0;
                end
            BYTE_WR1:begin
                    cmd_r <= ( clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h000555;
                    data_buf <= `DSIZE'haa;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BYTE_WR2:begin
                    cmd_r <= ( clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h0002aa;
                    data_buf <= `DSIZE'h55;
                    link <= 1;
                end
            BYTE_WR3:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h000555;
                    data_buf <= `DSIZE'ha0;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BYTE_WR4:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= sys_wr_addr_i;
                    data_buf <= sys_data_i;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BYTE_WR_WAIT:begin                  //wait for Physical PROGRAM time
                    if(clk_clap <= `CLAP_WIDTH'd4)
                        cmd_r <= 4'b0111;
                    else
                        cmd_r <= 4'b0011;
                    flash_addr <= flash_addr;
                    data_buf <= data_buf;
                    sys_data_o <= sys_data_o;
                    link <= 0;
                end
            PAGE_RD1:begin
                    cmd_r <= 4'b0011;
                    flash_addr <= sys_rd_addr_i;
                    data_buf <= data_buf;      
                    sys_data_o <= (clk_clap == `CLAP_WIDTH'd14)?flash_data_i:sys_data_o;
                    rdpage_we  <= (clk_clap == `CLAP_WIDTH'd14)?1'b1:1'b0;
                    rdpage_waddr <= (clk_clap == `CLAP_WIDTH'd14)?flash_addr[3:0]:rdpage_waddr;
                    link <= 0;
                end
            PAGE_RD2:begin
                    cmd_r <= 4'b0011;
                    if(clk_clap == `CLAP_WIDTH'd`CLAP || clk_clap == `CLAP_WIDTH'd`CLAP_PR)
                        flash_addr <= flash_addr + 1'b1;
                    data_buf <= data_buf;      
                    sys_data_o   <= (clk_clap == `CLAP_WIDTH'd`CLAP_PR - 1)?flash_data_i:sys_data_o;
                    rdpage_we    <= (clk_clap == `CLAP_WIDTH'd`CLAP_PR - 1)?1'b1:1'b0;
                    rdpage_waddr <= (clk_clap == `CLAP_WIDTH'd`CLAP_PR - 1)?flash_addr[3:0]:rdpage_waddr;
                    link <= 0;
                end
            BUF_WR1:begin
                    cmd_r <= ( clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h000555;
                    data_buf <= `DSIZE'haa;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BUF_WR2:begin
                    cmd_r <= ( clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= `ASIZE'h0002aa;
                    data_buf <= `DSIZE'h55;
                    link <= 1;
                end
            BUF_WR3:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= sys_wr_addr_i;
                    data_buf <= `DSIZE'h25;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BUF_WR4:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= sys_wr_addr_i;
                    data_buf <= 9'b111111111;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BUF_WR5:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    if(clk_clap == `CLAP_WIDTH'd8)
                        flash_addr <= flash_addr + 1'b1;
                    else
                        flash_addr <= flash_addr;
                    data_buf <= bufprog_data;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BUF_WR6:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= flash_addr;
                    data_buf <= data_buf;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
	    BUF_WR6_DLY : begin
	            cmd_r <= cmd_r;
		    flash_addr <= flash_addr;
		    data_buf <= data_buf;
		    sys_data_o <= sys_data_o;
		    link <= 1;
	        end
            BUF_WR7:begin
                    cmd_r <= (clk_clap <= `CLAP_WIDTH'd6 && clk_clap >= `CLAP_WIDTH'd1)?4'b0101:4'b0111;
                    flash_addr <= sys_wr_addr_i;
                    data_buf <= `DSIZE'h29;
                    sys_data_o <= sys_data_o;
                    link <= 1;
                end
            BUF_WR8:begin                  //wait for Physical PROGRAM time
                    //cmd_r <= 4'b0011;
                    flash_addr <= sys_wr_addr_i+9'd511;
                    data_buf <= data_buf;
                    sys_data_o <= sys_data_o;
                    link <= 0;
                    if(polling_cnt < 3)
                        cmd_r <= 4'b0111;
                    else 
                        cmd_r <= 4'b0011;
                    //cmd_r <= 4'b0011;
                    
                end
                            
            default:begin
                    cmd_r <= 4'b0011;
                    flash_addr <= flash_addr;
                    data_buf <= data_buf;
                    link <= link;
                    sys_data_o <= sys_data_o;
                end
        endcase
    end
end

//assign
assign flash_data_o = data_buf; 
assign flash_data_t = link?16'h0000:16'hffff;
(*mark_debug="true"*)wire flash_buf_wr_ack  = ((c_st == BUF_WR8)&&(buf_wr_time_cnt == (`BUF_WR_TIME -1)))?1'b1:1'b0;
(*mark_debug="true"*)wire flash_page_rd_ack = ((c_st == PAGE_RD2)&&(clk_clap == `CLAP_WIDTH'd`CLAP_PR) && (flash_addr[3:0] == 4'b1111))?1'b1:1'b0;
(*mark_debug="true"*)wire flash_byte_rd_ack = ((c_st == BYTE_RD)&&(clk_clap == `CLAP_WIDTH'd`CLAP))?1'b1:1'b0;
(*mark_debug="true"*)wire flash_byte_wr_ack = ((c_st == BYTE_WR_WAIT)&&(byte_wr_time_cnt == `BYTE_WR_TIME-1))?1'b1:1'b0;
(*mark_debug="true"*)wire flash_sect_era_ack = ((c_st == SECT_WAIT)&&(sect_time_cnt == `SECT_TIME-1))?1'b1:1'b0;
assign flash_ack_o = flash_byte_rd_ack | flash_byte_wr_ack | flash_sect_era_ack | flash_page_rd_ack|flash_buf_wr_ack;

assign {flash_ce_n,flash_oe_n,flash_we_n,flash_rst_n} = cmd_r;
assign bufprog_raddr = flash_addr[8:0];

endmodule