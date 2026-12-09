`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// 
// Create Date: 2023/05/04 16:33:39
// Module Name: cmac_rx_interface
// Project Name: 
// Target Devices: 
// Tool Versions: 
// Description: 
// 
// Dependencies: 
// 
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
// 
//////////////////////////////////////////////////////////////////////////////////

`timescale 1ns/1ps
module cmac_rx_interface(
//system signal
	input			cmac_rx_clk,
	input			reset,


	input           time_cfg_en,
	input[31:0]     cpu_cfg_s,
	input[31:0]      cpu_cfg_min,
	input[31:0]      cpu_cfg_hour,
//slave rx bus
	input			s_rx_axis_tvalid,
	input			s_rx_axis_tlast,
	input           s_rx_axis_tuser,
	input[511:0]    s_rx_axis_data,
	input[63:0]     s_rx_axis_tkeep,
	
//master tx bus
	output			m_rx_axis_tstart,
	output			m_rx_axis_tvalid,
	output			m_rx_axis_tlast,
	output          m_rx_axis_tuser,
	output[511:0]   m_rx_axis_data,
	output[5:0]     m_rx_axis_tkeep

    );
	
reg			d1_s_rx_axis_tvalid;
reg			d1_s_rx_axis_tlast;
reg         d1_s_rx_axis_tuser;
reg[511:0]  d1_s_rx_axis_data;
reg[63:0]   d1_s_rx_axis_tkeep;
reg			d2_s_rx_axis_tvalid;
reg			d2_s_rx_axis_tlast;
reg         d2_s_rx_axis_tuser;
reg[511:0]  d2_s_rx_axis_data;
reg[63:0]   d2_s_rx_axis_tkeep;

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		begin
			d1_s_rx_axis_tvalid <= 1'b0;
			d1_s_rx_axis_tlast  <= 1'b0;
			d1_s_rx_axis_tuser  <= 1'b0;
			d1_s_rx_axis_data   <= 512'd0;
			d1_s_rx_axis_tkeep  <= 64'd0;
			d2_s_rx_axis_tvalid <= 1'b0;
			d2_s_rx_axis_tlast  <= 1'b0;
			d2_s_rx_axis_tuser  <= 1'b0;
			d2_s_rx_axis_data   <= 512'd0;
		end
	else
		begin
			d1_s_rx_axis_tvalid <= s_rx_axis_tvalid;
			d1_s_rx_axis_tlast  <= s_rx_axis_tlast;
			d1_s_rx_axis_tuser  <= s_rx_axis_tuser;
			d1_s_rx_axis_data   <= s_rx_axis_data;
			d1_s_rx_axis_tkeep  <= s_rx_axis_tkeep;
			d2_s_rx_axis_tvalid <= d1_s_rx_axis_tvalid;
			d2_s_rx_axis_tlast  <= d1_s_rx_axis_tlast;
			d2_s_rx_axis_tuser  <= d1_s_rx_axis_tuser;
			d2_s_rx_axis_data   <= d1_s_rx_axis_data;		
		end		
end

reg[31:0] d1_build_timestamp_l; 
reg[31:0] d2_build_timestamp_l;
reg[31:0] d1_build_timestamp_h;
reg[31:0] d2_build_timestamp_h;

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		begin
			d1_build_timestamp_l    <= 32'd0;
			d2_build_timestamp_l    <= 32'd0;
			d1_build_timestamp_h    <= 32'd0;
			d2_build_timestamp_h    <= 32'd0;
		end
	else
		begin
			d1_build_timestamp_l    <= cpu_cfg_s;
			d2_build_timestamp_l    <= d1_build_timestamp_l;
			d1_build_timestamp_h    <= cpu_cfg_min;
			d2_build_timestamp_h    <= d1_build_timestamp_h;
		end		
end

reg d1_time_cfg_en;
reg d2_time_cfg_en;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		begin
			d1_time_cfg_en <= 1'b0;
			d2_time_cfg_en <= 1'b0;
		end
	else
		begin
			d1_time_cfg_en <= time_cfg_en;
			d2_time_cfg_en <= d1_time_cfg_en;
		end
end

////////////////////////////////////////////////////////////////////////////
// Generate timestamp (8byte)
// guint32 ts_sec;         /* timestamp seconds */
// guint32 ts_usec;        /* timestamp microseconds */
// 322mhz = 3.100ns
// 1us = 1000ns
// 1us = 322 cmac_rx_clk 
// 1s = 1000000 us 
///////////////////////////////////////////////////////////////////////////
(*mark_debug = "true"*) reg[8:0] us_cnt;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		us_cnt <= 9'd0;
	else if (us_cnt == 9'd323)
		us_cnt <= 9'd1;
	else
		us_cnt <= us_cnt + 1;
end

(*mark_debug = "true"*) reg us_trig;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		us_trig <= 1'b0;
	else if (us_cnt == 9'd323)
		us_trig <= 1'b1;
	else
		us_trig <= 1'b0;
end

(*mark_debug = "true"*)reg[63:0] pkt_timestamp;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		pkt_timestamp <= 64'd0;
	else if (d2_time_cfg_en)
		begin
			pkt_timestamp[63:32] <= d2_build_timestamp_h;
			pkt_timestamp[31:0]  <= d2_build_timestamp_l;
		end
	else if	(us_trig)
		begin
			pkt_timestamp <= pkt_timestamp + 1;
		end
end
////////////////////////////////////////////////////////////////////////////
// axis data bus high and low byte position adjustment
///////////////////////////////////////////////////////////////////////////
reg[7:0] pkt_len_cnt;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		pkt_len_cnt <= 8'd0;
	else if (d2_s_rx_axis_tvalid & d2_s_rx_axis_tlast)
		pkt_len_cnt <= 8'd0;
	else if (d2_s_rx_axis_tvalid)
		pkt_len_cnt <= pkt_len_cnt + 8'd1;
end


reg			new_s_rx_axis_tvalid;
reg			new_s_rx_axis_tlast;
reg         new_s_rx_axis_tuser;
reg[511:0]  new_s_rx_axis_data;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		begin
			new_s_rx_axis_tvalid <= 1'b0;
			new_s_rx_axis_tlast  <= 1'b0;
			new_s_rx_axis_tuser  <= 1'b0;
		end 
	else
		begin
			new_s_rx_axis_tvalid <= d2_s_rx_axis_tvalid;
			new_s_rx_axis_tlast  <= d2_s_rx_axis_tlast;
			new_s_rx_axis_tuser  <= d2_s_rx_axis_tuser;
		end 		
end

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		new_s_rx_axis_data <= 512'd0; 
	else if (d2_s_rx_axis_tvalid)
		if (pkt_len_cnt == 8'd0)
			begin
				new_s_rx_axis_data [511:504] <= d2_s_rx_axis_data[7:0];
				new_s_rx_axis_data [503:496] <= d2_s_rx_axis_data[15:8];
				new_s_rx_axis_data [495:488] <= d2_s_rx_axis_data[23:16];
				new_s_rx_axis_data [487:480] <= d2_s_rx_axis_data[31:24];
				new_s_rx_axis_data [479:472] <= d2_s_rx_axis_data[39:32];
				new_s_rx_axis_data [471:464] <= d2_s_rx_axis_data[47:40];
				new_s_rx_axis_data [463:456] <= d2_s_rx_axis_data[55:48];
				new_s_rx_axis_data [455:448] <= d2_s_rx_axis_data[63:56];
				new_s_rx_axis_data [447:440] <= d2_s_rx_axis_data[71:64];
				new_s_rx_axis_data [439:432] <= d2_s_rx_axis_data[79:72];
				new_s_rx_axis_data [431:424] <= d2_s_rx_axis_data[87:80];
				new_s_rx_axis_data [423:416] <= d2_s_rx_axis_data[95:88];				
				new_s_rx_axis_data [415:408] <= d2_s_rx_axis_data[103:96];
				new_s_rx_axis_data [407:400] <= d2_s_rx_axis_data[111:104];
				new_s_rx_axis_data [399:392] <= d2_s_rx_axis_data[119:112];
				new_s_rx_axis_data [391:384] <= d2_s_rx_axis_data[127:120];
				new_s_rx_axis_data [383:376] <= d2_s_rx_axis_data[135:128];
				new_s_rx_axis_data [375:368] <= d2_s_rx_axis_data[143:136];
				new_s_rx_axis_data [367:360] <= d2_s_rx_axis_data[151:144];
				new_s_rx_axis_data [359:352] <= d2_s_rx_axis_data[159:152];
				new_s_rx_axis_data [351:344] <= d2_s_rx_axis_data[167:160];
				new_s_rx_axis_data [343:336] <= d2_s_rx_axis_data[175:168];
				new_s_rx_axis_data [335:328] <= d2_s_rx_axis_data[183:176];
				new_s_rx_axis_data [327:320] <= d2_s_rx_axis_data[191:184];
				new_s_rx_axis_data [319:312] <= d2_s_rx_axis_data[199:192];
				new_s_rx_axis_data [311:304] <= d2_s_rx_axis_data[207:200];
				new_s_rx_axis_data [303:296] <= d2_s_rx_axis_data[215:208];
				new_s_rx_axis_data [295:288] <= d2_s_rx_axis_data[223:216];
				new_s_rx_axis_data [287:280] <= d2_s_rx_axis_data[231:224];
				new_s_rx_axis_data [279:272] <= d2_s_rx_axis_data[239:232];
				new_s_rx_axis_data [271:264] <= d2_s_rx_axis_data[247:240];
				new_s_rx_axis_data [263:256] <= d2_s_rx_axis_data[255:248];
				new_s_rx_axis_data [255:248] <= d2_s_rx_axis_data[263:256];
				new_s_rx_axis_data [247:240] <= d2_s_rx_axis_data[271:264];
				new_s_rx_axis_data [239:232] <= d2_s_rx_axis_data[279:272];
				new_s_rx_axis_data [231:224] <= d2_s_rx_axis_data[287:280];
				new_s_rx_axis_data [223:216] <= d2_s_rx_axis_data[295:288];
				new_s_rx_axis_data [215:208] <= d2_s_rx_axis_data[303:296];
				new_s_rx_axis_data [207:200] <= d2_s_rx_axis_data[311:304];
				new_s_rx_axis_data [199:192] <= d2_s_rx_axis_data[319:312];
				new_s_rx_axis_data [191:184] <= d2_s_rx_axis_data[327:320];
				new_s_rx_axis_data [183:176] <= d2_s_rx_axis_data[335:328];
				new_s_rx_axis_data [175:168] <= d2_s_rx_axis_data[343:336];
				new_s_rx_axis_data [167:160] <= d2_s_rx_axis_data[351:344];
				new_s_rx_axis_data [159:152] <= d2_s_rx_axis_data[359:352];
				new_s_rx_axis_data [151:144] <= d2_s_rx_axis_data[367:360];
				new_s_rx_axis_data [143:136] <= d2_s_rx_axis_data[375:368];
				new_s_rx_axis_data [135:128] <= d2_s_rx_axis_data[383:376];
				new_s_rx_axis_data [127:120] <= d2_s_rx_axis_data[391:384];
				new_s_rx_axis_data [119:112] <= d2_s_rx_axis_data[399:392];
				new_s_rx_axis_data [111:104] <= d2_s_rx_axis_data[407:400];
				new_s_rx_axis_data [103:96]  <= d2_s_rx_axis_data[415:408];
				new_s_rx_axis_data [95:88]   <= d2_s_rx_axis_data[423:416];
				new_s_rx_axis_data [87:80]   <= d2_s_rx_axis_data[431:424];
				new_s_rx_axis_data [79:72]   <= d2_s_rx_axis_data[439:432];
				new_s_rx_axis_data [71:64]   <= d2_s_rx_axis_data[447:440];
				new_s_rx_axis_data [63:56]   <= d2_s_rx_axis_data[455:448];
				new_s_rx_axis_data [55:48]   <= d2_s_rx_axis_data[463:456];
				new_s_rx_axis_data [47:40]   <= d2_s_rx_axis_data[471:464];
				new_s_rx_axis_data [39:32]   <= d2_s_rx_axis_data[479:472];
				new_s_rx_axis_data [31:24]   <= d2_s_rx_axis_data[487:480];
				new_s_rx_axis_data [23:16]   <= d2_s_rx_axis_data[495:488];
				new_s_rx_axis_data [15:8]    <= d2_s_rx_axis_data[503:496];
				new_s_rx_axis_data [7:0]     <= d2_s_rx_axis_data[511:504];
			end 
		else
			begin
				new_s_rx_axis_data [511:504] <= d2_s_rx_axis_data[7:0];
				new_s_rx_axis_data [503:496] <= d2_s_rx_axis_data[15:8];
				new_s_rx_axis_data [495:488] <= d2_s_rx_axis_data[23:16];
				new_s_rx_axis_data [487:480] <= d2_s_rx_axis_data[31:24];
				new_s_rx_axis_data [479:472] <= d2_s_rx_axis_data[39:32];
				new_s_rx_axis_data [471:464] <= d2_s_rx_axis_data[47:40];
				new_s_rx_axis_data [463:456] <= d2_s_rx_axis_data[55:48];
				new_s_rx_axis_data [455:448] <= d2_s_rx_axis_data[63:56];
				new_s_rx_axis_data [447:440] <= d2_s_rx_axis_data[71:64];
				new_s_rx_axis_data [439:432] <= d2_s_rx_axis_data[79:72];
				new_s_rx_axis_data [431:424] <= d2_s_rx_axis_data[87:80];
				new_s_rx_axis_data [423:416] <= d2_s_rx_axis_data[95:88];		
				new_s_rx_axis_data [415:408] <= d2_s_rx_axis_data[103:96];
				new_s_rx_axis_data [407:400] <= d2_s_rx_axis_data[111:104];
				new_s_rx_axis_data [399:392] <= d2_s_rx_axis_data[119:112];
				new_s_rx_axis_data [391:384] <= d2_s_rx_axis_data[127:120];
				new_s_rx_axis_data [383:376] <= d2_s_rx_axis_data[135:128];
				new_s_rx_axis_data [375:368] <= d2_s_rx_axis_data[143:136];
				new_s_rx_axis_data [367:360] <= d2_s_rx_axis_data[151:144];
				new_s_rx_axis_data [359:352] <= d2_s_rx_axis_data[159:152];
				new_s_rx_axis_data [351:344] <= d2_s_rx_axis_data[167:160];
				new_s_rx_axis_data [343:336] <= d2_s_rx_axis_data[175:168];
				new_s_rx_axis_data [335:328] <= d2_s_rx_axis_data[183:176];
				new_s_rx_axis_data [327:320] <= d2_s_rx_axis_data[191:184];
				new_s_rx_axis_data [319:312] <= d2_s_rx_axis_data[199:192];
				new_s_rx_axis_data [311:304] <= d2_s_rx_axis_data[207:200];
				new_s_rx_axis_data [303:296] <= d2_s_rx_axis_data[215:208];
				new_s_rx_axis_data [295:288] <= d2_s_rx_axis_data[223:216];
				new_s_rx_axis_data [287:280] <= d2_s_rx_axis_data[231:224];
				new_s_rx_axis_data [279:272] <= d2_s_rx_axis_data[239:232];
				new_s_rx_axis_data [271:264] <= d2_s_rx_axis_data[247:240];
				new_s_rx_axis_data [263:256] <= d2_s_rx_axis_data[255:248];
				new_s_rx_axis_data [255:248] <= d2_s_rx_axis_data[263:256];
				new_s_rx_axis_data [247:240] <= d2_s_rx_axis_data[271:264];
				new_s_rx_axis_data [239:232] <= d2_s_rx_axis_data[279:272];
				new_s_rx_axis_data [231:224] <= d2_s_rx_axis_data[287:280];
				new_s_rx_axis_data [223:216] <= d2_s_rx_axis_data[295:288];
				new_s_rx_axis_data [215:208] <= d2_s_rx_axis_data[303:296];
				new_s_rx_axis_data [207:200] <= d2_s_rx_axis_data[311:304];
				new_s_rx_axis_data [199:192] <= d2_s_rx_axis_data[319:312];
				new_s_rx_axis_data [191:184] <= d2_s_rx_axis_data[327:320];
				new_s_rx_axis_data [183:176] <= d2_s_rx_axis_data[335:328];
				new_s_rx_axis_data [175:168] <= d2_s_rx_axis_data[343:336];
				new_s_rx_axis_data [167:160] <= d2_s_rx_axis_data[351:344];
				new_s_rx_axis_data [159:152] <= d2_s_rx_axis_data[359:352];
				new_s_rx_axis_data [151:144] <= d2_s_rx_axis_data[367:360];
				new_s_rx_axis_data [143:136] <= d2_s_rx_axis_data[375:368];
				new_s_rx_axis_data [135:128] <= d2_s_rx_axis_data[383:376];
				new_s_rx_axis_data [127:120] <= d2_s_rx_axis_data[391:384];
				new_s_rx_axis_data [119:112] <= d2_s_rx_axis_data[399:392];
				new_s_rx_axis_data [111:104] <= d2_s_rx_axis_data[407:400];
				new_s_rx_axis_data [103:96]  <= d2_s_rx_axis_data[415:408];
				new_s_rx_axis_data [95:88]   <= d2_s_rx_axis_data[423:416];
				new_s_rx_axis_data [87:80]   <= d2_s_rx_axis_data[431:424];
				new_s_rx_axis_data [79:72]   <= d2_s_rx_axis_data[439:432];
				new_s_rx_axis_data [71:64]   <= d2_s_rx_axis_data[447:440];
				new_s_rx_axis_data [63:56]   <= d2_s_rx_axis_data[455:448];
				new_s_rx_axis_data [55:48]   <= d2_s_rx_axis_data[463:456];
				new_s_rx_axis_data [47:40]   <= d2_s_rx_axis_data[471:464];
				new_s_rx_axis_data [39:32]   <= d2_s_rx_axis_data[479:472];
				new_s_rx_axis_data [31:24]   <= d2_s_rx_axis_data[487:480];
				new_s_rx_axis_data [23:16]   <= d2_s_rx_axis_data[495:488];
				new_s_rx_axis_data [15:8]    <= d2_s_rx_axis_data[503:496];
				new_s_rx_axis_data [7:0]     <= d2_s_rx_axis_data[511:504];
			end
end

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		d2_s_rx_axis_tkeep <= 64'd0; 
	else
        d2_s_rx_axis_tkeep <= d1_s_rx_axis_tkeep;
end


reg[5:0]    new_s_rx_axis_tkeep;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		new_s_rx_axis_tkeep <= 6'd0;
	else if (d2_s_rx_axis_tvalid)
		case(d2_s_rx_axis_tkeep)
			64'h0000_0000_0000_0001	: new_s_rx_axis_tkeep <= 6'd63;
			64'h0000_0000_0000_0003	: new_s_rx_axis_tkeep <= 6'd62;
			64'h0000_0000_0000_0007	: new_s_rx_axis_tkeep <= 6'd61;
			64'h0000_0000_0000_000f	: new_s_rx_axis_tkeep <= 6'd60;
			64'h0000_0000_0000_001f	: new_s_rx_axis_tkeep <= 6'd59;
			64'h0000_0000_0000_003f	: new_s_rx_axis_tkeep <= 6'd58;
			64'h0000_0000_0000_007f	: new_s_rx_axis_tkeep <= 6'd57;
			64'h0000_0000_0000_00ff	: new_s_rx_axis_tkeep <= 6'd56;
			64'h0000_0000_0000_01ff	: new_s_rx_axis_tkeep <= 6'd55;
			64'h0000_0000_0000_03ff	: new_s_rx_axis_tkeep <= 6'd54;
			64'h0000_0000_0000_07ff	: new_s_rx_axis_tkeep <= 6'd53;
			64'h0000_0000_0000_0fff	: new_s_rx_axis_tkeep <= 6'd52;
			64'h0000_0000_0000_1fff	: new_s_rx_axis_tkeep <= 6'd51;
			64'h0000_0000_0000_3fff	: new_s_rx_axis_tkeep <= 6'd50;
			64'h0000_0000_0000_7fff	: new_s_rx_axis_tkeep <= 6'd49;
			64'h0000_0000_0000_ffff	: new_s_rx_axis_tkeep <= 6'd48;
			64'h0000_0000_0001_ffff	: new_s_rx_axis_tkeep <= 6'd47;
			64'h0000_0000_0003_ffff	: new_s_rx_axis_tkeep <= 6'd46;
			64'h0000_0000_0007_ffff	: new_s_rx_axis_tkeep <= 6'd45;
			64'h0000_0000_000f_ffff	: new_s_rx_axis_tkeep <= 6'd44;
			64'h0000_0000_001f_ffff	: new_s_rx_axis_tkeep <= 6'd43;
			64'h0000_0000_003f_ffff	: new_s_rx_axis_tkeep <= 6'd42;
			64'h0000_0000_007f_ffff	: new_s_rx_axis_tkeep <= 6'd41;
			64'h0000_0000_00ff_ffff	: new_s_rx_axis_tkeep <= 6'd40;
			64'h0000_0000_01ff_ffff	: new_s_rx_axis_tkeep <= 6'd39;
			64'h0000_0000_03ff_ffff	: new_s_rx_axis_tkeep <= 6'd38;
			64'h0000_0000_07ff_ffff	: new_s_rx_axis_tkeep <= 6'd37;
			64'h0000_0000_0fff_ffff	: new_s_rx_axis_tkeep <= 6'd36;
			64'h0000_0000_1fff_ffff	: new_s_rx_axis_tkeep <= 6'd35;
			64'h0000_0000_3fff_ffff	: new_s_rx_axis_tkeep <= 6'd34;
			64'h0000_0000_7fff_ffff	: new_s_rx_axis_tkeep <= 6'd33;
			64'h0000_0000_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd32;
			64'h0000_0001_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd31;
			64'h0000_0003_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd30;
			64'h0000_0007_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd29;
			64'h0000_000f_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd28;
			64'h0000_001f_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd27;
			64'h0000_003f_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd26;
			64'h0000_007f_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd25;
			64'h0000_00ff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd24;
			64'h0000_01ff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd23;
			64'h0000_03ff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd22;
			64'h0000_07ff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd21;
			64'h0000_0fff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd20;
			64'h0000_1fff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd19;
			64'h0000_3fff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd18;
			64'h0000_7fff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd17;
			64'h0000_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd16;
			64'h0001_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd15;
			64'h0003_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd14;
			64'h0007_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd13;
			64'h000f_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd12;
			64'h001f_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd11;
			64'h003f_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd10;
			64'h007f_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd09;
			64'h00ff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd08;
			64'h01ff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd07;
			64'h03ff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd06;
			64'h07ff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd05;
			64'h0fff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd04;
			64'h1fff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd03;
			64'h3fff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd02;
			64'h7fff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd01;
			64'hffff_ffff_ffff_ffff	: new_s_rx_axis_tkeep <= 6'd0;
		endcase
	else
		new_s_rx_axis_tkeep <= 6'd0;
end

////////////////////////////////////////////////////////////////////
//write fifo 
////////////////////////////////////////////////////////////////////
reg[520:0] data_fifo_din ;
(*mark_debug = "true"*)wire[520:0] data_fifo_dout ;
reg data_fifo_wr;
wire data_fifo_empty;
wire data_fifo_prog_full;
(*mark_debug = "true"*)reg data_fifo_rd;
(*mark_debug = "true"*)wire data_fifo_rdack;

reg data_fifo_wr_enable;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		data_fifo_wr_enable <= 1'b0;
	else if (data_fifo_wr_enable)
		begin
			if (data_fifo_prog_full & d2_s_rx_axis_tlast)
				data_fifo_wr_enable <= 1'b0;
		end
	else
		begin
			if (pkt_len_cnt == 8'd0 && data_fifo_prog_full == 1'b0)
				data_fifo_wr_enable <= 1'b1;
		end
end

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		data_fifo_wr <= 1'b0;
	else if (data_fifo_wr_enable & new_s_rx_axis_tvalid)
		data_fifo_wr <= 1'b1;
	else
		data_fifo_wr <= 1'b0;
end


always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		data_fifo_din <= 521'd0;
	else if (data_fifo_wr_enable & new_s_rx_axis_tvalid)
		data_fifo_din <= {new_s_rx_axis_tuser,
		                  new_s_rx_axis_tlast,
						  new_s_rx_axis_tvalid,
						  new_s_rx_axis_tkeep,
						  new_s_rx_axis_data};
	else
		data_fifo_din <= 521'd0;
end

sync_fw_fifo_521_256  u_data_fifo(
  .clk           (cmac_rx_clk),              // input wire clk
  .srst          (reset),                    // input wire srst
  .din           (data_fifo_din),            // input wire [520 : 0] din
  .wr_en         (data_fifo_wr),             // input wire wr_en
  .rd_en         (data_fifo_rd),             // input wire rd_en
  .dout          (data_fifo_dout),           // output wire [520 : 0] dout
  .full          (),                         // output wire full
  .empty         (data_fifo_empty),          // output wire empty
  .valid         (data_fifo_rdack),          // output wire valid
  .prog_full     (data_fifo_prog_full),      // output wire prog_full
  .wr_rst_busy   (),                         // output wire wr_rst_busy
  .rd_rst_busy   ()                          // output wire rd_rst_busy
);




wire[0:0] info_fifo_dout ;
(*mark_debug = "true"*)reg info_fifo_wr;
(*mark_debug = "true"*)wire info_fifo_empty;
(*mark_debug = "true"*)wire info_fifo_prog_full;
(*mark_debug = "true"*)reg info_fifo_rd;
wire info_fifo_rdack;


always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		info_fifo_wr <= 1'b0;
	else
		info_fifo_wr <= new_s_rx_axis_tvalid & new_s_rx_axis_tlast;
end
		

sync_fw_fifo_1_256 u_info_fifo (
  .clk           (cmac_rx_clk),                  // input wire clk
  .srst          (reset),                        // input wire srst
  .din           (1'b1),                         // input wire [0 : 0] din
  .wr_en         (info_fifo_wr),                 // input wire wr_en
  .rd_en         (info_fifo_rd),                 // input wire rd_en
  .dout          (info_fifo_dout),               // output wire [0 : 0] dout
  .full          (),                             // output wire full
  .empty         (info_fifo_empty),              // output wire empty
  .valid         (info_fifo_rdack),              // output wire valid
  .wr_rst_busy   (),                             // output wire wr_rst_busy
  .rd_rst_busy   ()                              // output wire rd_rst_busy
);


////////////////////////////////////////////////////////////////////
//read fifo 
////////////////////////////////////////////////////////////////////

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		info_fifo_rd <= 1'b0;
	else if (info_fifo_rd)
		info_fifo_rd <= 1'b0;
	else if (~info_fifo_empty & ~data_fifo_rd)
		info_fifo_rd <= 1'b1;
	else if (~info_fifo_empty & data_fifo_rd & data_fifo_rdack & data_fifo_dout[519])
		info_fifo_rd <= 1'b1;
end

reg d1_info_fifo_rd;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		d1_info_fifo_rd <= 1'b0;
	else
		d1_info_fifo_rd <= info_fifo_rd;
end

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		data_fifo_rd <= 1'b0;
	else if (info_fifo_rd)
		data_fifo_rd <= 1'b1;
	else if (data_fifo_dout[519] & data_fifo_rdack & data_fifo_rd)
		data_fifo_rd <= 1'b0;
	else if (data_fifo_empty)
	    data_fifo_rd <= 1'b0;
end



////////////////////////////////////////////////////////////////////
//Generate a new bus 
////////////////////////////////////////////////////////////////////
reg			pre1_m_rx_axis_tstart;
reg			pre1_m_rx_axis_tvalid;
reg			pre1_m_rx_axis_tlast;
reg         pre1_m_rx_axis_tuser;
reg[511:0]  pre1_m_rx_axis_data;
reg[5:0]    pre1_m_rx_axis_tkeep;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		begin
			pre1_m_rx_axis_tuser  <= 1'b0;
			pre1_m_rx_axis_tlast  <= 1'b0;
			pre1_m_rx_axis_tvalid <= 1'b0;
			pre1_m_rx_axis_tkeep  <= 6'd0;
			pre1_m_rx_axis_data   <= 512'd0;
		end
	else if (data_fifo_rdack & data_fifo_rd)
		begin
			pre1_m_rx_axis_tuser  <= data_fifo_dout[520];
			pre1_m_rx_axis_tlast  <= data_fifo_dout[519];
			pre1_m_rx_axis_tvalid <= data_fifo_dout[518];
			pre1_m_rx_axis_tkeep  <= data_fifo_dout[517:512];
			pre1_m_rx_axis_data   <= data_fifo_dout[511:0];
		end
	else
		begin
			pre1_m_rx_axis_tuser  <= 1'b0;
			pre1_m_rx_axis_tlast  <= 1'b0;
			pre1_m_rx_axis_tvalid <= 1'b0;
			pre1_m_rx_axis_tkeep  <= 6'd0;
			pre1_m_rx_axis_data   <= 512'd0;
		end
end

always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		pre1_m_rx_axis_tstart <= 1'b0;
	else
		pre1_m_rx_axis_tstart <= d1_info_fifo_rd;
end


assign m_rx_axis_tstart = pre1_m_rx_axis_tstart;
assign m_rx_axis_tvalid = pre1_m_rx_axis_tvalid;
assign m_rx_axis_tlast  = pre1_m_rx_axis_tlast;
assign m_rx_axis_tuser  = pre1_m_rx_axis_tuser;
assign m_rx_axis_data   = pre1_m_rx_axis_data;
assign m_rx_axis_tkeep  = pre1_m_rx_axis_tkeep;
	

////////////////////////////////////////////////////////////////////
//debug 
////////////////////////////////////////////////////////////////////	
(*mark_debug = "true"*)reg[31:0] info_rd_cnt;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		info_rd_cnt <= 16'd0;
	else if (info_fifo_rd)
		info_rd_cnt <= info_rd_cnt + 1;
end

(*mark_debug = "true"*) reg[31:0] debug_sop_cnt;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		debug_sop_cnt <= 16'd0;
	else if (pre1_m_rx_axis_tstart & pre1_m_rx_axis_tvalid)
		debug_sop_cnt <= debug_sop_cnt + 1;
end

(*mark_debug = "true"*) reg[31:0] debug_eop_cnt;
always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		debug_eop_cnt <= 16'd0;
	else if (pre1_m_rx_axis_tlast & pre1_m_rx_axis_tvalid)
		debug_eop_cnt <= debug_eop_cnt + 1;
end

		

(*mark_debug = "true"*)  reg[31:0] debug_s_rx_axis_tlast_cnt;
 always @ (posedge cmac_rx_clk or posedge reset)
begin
	if(reset)
		debug_s_rx_axis_tlast_cnt <= 16'd0;
	else if (d2_s_rx_axis_tlast & d2_s_rx_axis_tvalid)
		debug_s_rx_axis_tlast_cnt <= debug_s_rx_axis_tlast_cnt + 1;
end


endmodule
