`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company:
// Engineer:
//
// Create Date: 2023/05/04 16:33:39
// Design Name:
// Module Name: Byte_high_low_conversion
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
module Byte_high_low_conversion(
//system signal
	input			clk,
	input			reset,
	
//slave rx bus
	input			s_tx_axis_tvalid,
	input           s_tx_axis_tstart,
	input			s_tx_axis_tlast,
	input           s_tx_axis_tuser,
	input[511:0]    s_tx_axis_data,
	input[5:0]      s_tx_axis_tkeep,
	
//master tx bus
	output			m_tx_axis_tstart,
	output			m_tx_axis_tvalid,
	output			m_tx_axis_tlast,
	output          m_tx_axis_tuser,
	output[511:0]   m_tx_axis_data,
	output[63:0]    m_tx_axis_tkeep

    );
	
reg			d1_s_tx_axis_tvalid;
reg			d1_s_tx_axis_tstart;
reg			d1_s_tx_axis_tlast;
reg         d1_s_tx_axis_tuser;
reg[511:0]  d1_s_tx_axis_data;
reg[5:0]    d1_s_tx_axis_tkeep;
reg			d2_s_tx_axis_tvalid;
reg			d2_s_tx_axis_tstart;
reg			d2_s_tx_axis_tlast;
reg         d2_s_tx_axis_tuser;
reg[511:0]  d2_s_tx_axis_data;
reg[63:0]   d2_s_tx_axis_tkeep;

always @ (posedge clk or posedge reset)
begin
	if(reset)
		begin
			d1_s_tx_axis_tvalid <= 1'b0;
			d1_s_tx_axis_tstart <= 1'b0;
			d1_s_tx_axis_tlast  <= 1'b0;
			d1_s_tx_axis_tuser  <= 1'b0;
			d1_s_tx_axis_data   <= 512'd0;
			d1_s_tx_axis_tkeep  <= 64'd0;
			d2_s_tx_axis_tvalid <= 1'b0;
			d2_s_tx_axis_tstart <= 1'b0;
			d2_s_tx_axis_tlast  <= 1'b0;
			d2_s_tx_axis_tuser  <= 1'b0;
			d2_s_tx_axis_data   <= 512'd0;
		end
	else
		begin
			d1_s_tx_axis_tvalid <= s_tx_axis_tvalid;
			d1_s_tx_axis_tstart <= s_tx_axis_tstart;
			d1_s_tx_axis_tlast  <= s_tx_axis_tlast;
			d1_s_tx_axis_tuser  <= s_tx_axis_tuser;
			d1_s_tx_axis_data   <= s_tx_axis_data;
			d1_s_tx_axis_tkeep  <= s_tx_axis_tkeep;
			d2_s_tx_axis_tvalid <= d1_s_tx_axis_tvalid;
			d2_s_tx_axis_tstart <= d1_s_tx_axis_tstart;
			d2_s_tx_axis_tlast  <= d1_s_tx_axis_tlast;
			d2_s_tx_axis_tuser  <= d1_s_tx_axis_tuser;
			d2_s_tx_axis_data   <= d1_s_tx_axis_data;		
		end		
end


			
////////////////////////////////////////////////////////////////////////////
// axis data bus high and low byte position adjustment
///////////////////////////////////////////////////////////////////////////
reg[7:0] pkt_len_cnt;
always @ (posedge clk or posedge reset)
begin
	if(reset)
		pkt_len_cnt <= 8'd0;
	else if (d2_s_tx_axis_tvalid & d2_s_tx_axis_tlast)
		pkt_len_cnt <= 8'd0;
	else if (d2_s_tx_axis_tvalid)
		pkt_len_cnt <= pkt_len_cnt + 8'd1;
end


reg			new_s_tx_axis_tvalid;
reg         new_s_tx_axis_tstart;
reg			new_s_tx_axis_tlast;
reg         new_s_tx_axis_tuser;
reg[511:0]  new_s_tx_axis_data;
always @ (posedge clk or posedge reset)
begin
	if(reset)
		begin
			new_s_tx_axis_tvalid <= 1'b0;
			new_s_tx_axis_tlast  <= 1'b0;
			new_s_tx_axis_tuser  <= 1'b0;
			new_s_tx_axis_tstart  <= 1'b0;
		end 
	else
		begin
			new_s_tx_axis_tvalid <= d2_s_tx_axis_tvalid;
			new_s_tx_axis_tlast  <= d2_s_tx_axis_tlast;
			new_s_tx_axis_tuser  <= d2_s_tx_axis_tuser;
			new_s_tx_axis_tstart  <= d2_s_tx_axis_tstart;
		end 		
end

always @ (posedge clk or posedge reset)
begin
	if(reset)
		new_s_tx_axis_data <= 512'd0; 
	else if (d2_s_tx_axis_tvalid)
		begin
			new_s_tx_axis_data [511:504] <= d2_s_tx_axis_data[7:0];
			new_s_tx_axis_data [503:496] <= d2_s_tx_axis_data[15:8];
			new_s_tx_axis_data [495:488] <= d2_s_tx_axis_data[23:16];
			new_s_tx_axis_data [487:480] <= d2_s_tx_axis_data[31:24];
			new_s_tx_axis_data [479:472] <= d2_s_tx_axis_data[39:32];
			new_s_tx_axis_data [471:464] <= d2_s_tx_axis_data[47:40];
			new_s_tx_axis_data [463:456] <= d2_s_tx_axis_data[55:48];
			new_s_tx_axis_data [455:448] <= d2_s_tx_axis_data[63:56];
			new_s_tx_axis_data [447:440] <= d2_s_tx_axis_data[71:64];
			new_s_tx_axis_data [439:432] <= d2_s_tx_axis_data[79:72];
			new_s_tx_axis_data [431:424] <= d2_s_tx_axis_data[87:80];
			new_s_tx_axis_data [423:416] <= d2_s_tx_axis_data[95:88];		
			new_s_tx_axis_data [415:408] <= d2_s_tx_axis_data[103:96];
			new_s_tx_axis_data [407:400] <= d2_s_tx_axis_data[111:104];
			new_s_tx_axis_data [399:392] <= d2_s_tx_axis_data[119:112];
			new_s_tx_axis_data [391:384] <= d2_s_tx_axis_data[127:120];
			new_s_tx_axis_data [383:376] <= d2_s_tx_axis_data[135:128];
			new_s_tx_axis_data [375:368] <= d2_s_tx_axis_data[143:136];
			new_s_tx_axis_data [367:360] <= d2_s_tx_axis_data[151:144];
			new_s_tx_axis_data [359:352] <= d2_s_tx_axis_data[159:152];
			new_s_tx_axis_data [351:344] <= d2_s_tx_axis_data[167:160];
			new_s_tx_axis_data [343:336] <= d2_s_tx_axis_data[175:168];
			new_s_tx_axis_data [335:328] <= d2_s_tx_axis_data[183:176];
			new_s_tx_axis_data [327:320] <= d2_s_tx_axis_data[191:184];
			new_s_tx_axis_data [319:312] <= d2_s_tx_axis_data[199:192];
			new_s_tx_axis_data [311:304] <= d2_s_tx_axis_data[207:200];
			new_s_tx_axis_data [303:296] <= d2_s_tx_axis_data[215:208];
			new_s_tx_axis_data [295:288] <= d2_s_tx_axis_data[223:216];
			new_s_tx_axis_data [287:280] <= d2_s_tx_axis_data[231:224];
			new_s_tx_axis_data [279:272] <= d2_s_tx_axis_data[239:232];
			new_s_tx_axis_data [271:264] <= d2_s_tx_axis_data[247:240];
			new_s_tx_axis_data [263:256] <= d2_s_tx_axis_data[255:248];
			new_s_tx_axis_data [255:248] <= d2_s_tx_axis_data[263:256];
			new_s_tx_axis_data [247:240] <= d2_s_tx_axis_data[271:264];
			new_s_tx_axis_data [239:232] <= d2_s_tx_axis_data[279:272];
			new_s_tx_axis_data [231:224] <= d2_s_tx_axis_data[287:280];
			new_s_tx_axis_data [223:216] <= d2_s_tx_axis_data[295:288];
			new_s_tx_axis_data [215:208] <= d2_s_tx_axis_data[303:296];
			new_s_tx_axis_data [207:200] <= d2_s_tx_axis_data[311:304];
			new_s_tx_axis_data [199:192] <= d2_s_tx_axis_data[319:312];
			new_s_tx_axis_data [191:184] <= d2_s_tx_axis_data[327:320];
			new_s_tx_axis_data [183:176] <= d2_s_tx_axis_data[335:328];
			new_s_tx_axis_data [175:168] <= d2_s_tx_axis_data[343:336];
			new_s_tx_axis_data [167:160] <= d2_s_tx_axis_data[351:344];
			new_s_tx_axis_data [159:152] <= d2_s_tx_axis_data[359:352];
			new_s_tx_axis_data [151:144] <= d2_s_tx_axis_data[367:360];
			new_s_tx_axis_data [143:136] <= d2_s_tx_axis_data[375:368];
			new_s_tx_axis_data [135:128] <= d2_s_tx_axis_data[383:376];
			new_s_tx_axis_data [127:120] <= d2_s_tx_axis_data[391:384];
			new_s_tx_axis_data [119:112] <= d2_s_tx_axis_data[399:392];
			new_s_tx_axis_data [111:104] <= d2_s_tx_axis_data[407:400];
			new_s_tx_axis_data [103:96]  <= d2_s_tx_axis_data[415:408];
			new_s_tx_axis_data [95:88]   <= d2_s_tx_axis_data[423:416];
			new_s_tx_axis_data [87:80]   <= d2_s_tx_axis_data[431:424];
			new_s_tx_axis_data [79:72]   <= d2_s_tx_axis_data[439:432];
			new_s_tx_axis_data [71:64]   <= d2_s_tx_axis_data[447:440];
			new_s_tx_axis_data [63:56]   <= d2_s_tx_axis_data[455:448];
			new_s_tx_axis_data [55:48]   <= d2_s_tx_axis_data[463:456];
			new_s_tx_axis_data [47:40]   <= d2_s_tx_axis_data[471:464];
			new_s_tx_axis_data [39:32]   <= d2_s_tx_axis_data[479:472];
			new_s_tx_axis_data [31:24]   <= d2_s_tx_axis_data[487:480];
			new_s_tx_axis_data [23:16]   <= d2_s_tx_axis_data[495:488];
			new_s_tx_axis_data [15:8]    <= d2_s_tx_axis_data[503:496];
			new_s_tx_axis_data [7:0]     <= d2_s_tx_axis_data[511:504];
		end
end

always @ (posedge clk or posedge reset)
begin
	if(reset)
		d2_s_tx_axis_tkeep <= 6'd0;
	else if (d1_s_tx_axis_tvalid)
		case(d1_s_tx_axis_tkeep)
			6'd63	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_0001;
			6'd62	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_0003;
			6'd61	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_0007;
			6'd60	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_000f;
			6'd59	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_001f;
			6'd58	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_003f;
			6'd57	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_007f;
			6'd56	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_00ff;
			6'd55	: d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_01ff;
			6'd54   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_03ff;
			6'd53   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_07ff;
			6'd52   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_0fff;
			6'd51   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_1fff;
			6'd50   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_3fff;
			6'd49   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_7fff;
			6'd48   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0000_ffff;
			6'd47   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0001_ffff;
			6'd46   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0003_ffff;
			6'd45   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0007_ffff;
			6'd44   : d2_s_tx_axis_tkeep <= 64'h0000_0000_000f_ffff;
			6'd43   : d2_s_tx_axis_tkeep <= 64'h0000_0000_001f_ffff;
			6'd42   : d2_s_tx_axis_tkeep <= 64'h0000_0000_003f_ffff;
			6'd41   : d2_s_tx_axis_tkeep <= 64'h0000_0000_007f_ffff;
			6'd40   : d2_s_tx_axis_tkeep <= 64'h0000_0000_00ff_ffff;
			6'd39   : d2_s_tx_axis_tkeep <= 64'h0000_0000_01ff_ffff;
			6'd38   : d2_s_tx_axis_tkeep <= 64'h0000_0000_03ff_ffff;
			6'd37   : d2_s_tx_axis_tkeep <= 64'h0000_0000_07ff_ffff;
			6'd36   : d2_s_tx_axis_tkeep <= 64'h0000_0000_0fff_ffff;
			6'd35   : d2_s_tx_axis_tkeep <= 64'h0000_0000_1fff_ffff;
			6'd34   : d2_s_tx_axis_tkeep <= 64'h0000_0000_3fff_ffff;
			6'd33   : d2_s_tx_axis_tkeep <= 64'h0000_0000_7fff_ffff;
			6'd32   : d2_s_tx_axis_tkeep <= 64'h0000_0000_ffff_ffff;
			6'd31   : d2_s_tx_axis_tkeep <= 64'h0000_0001_ffff_ffff;
			6'd30   : d2_s_tx_axis_tkeep <= 64'h0000_0003_ffff_ffff;
			6'd29   : d2_s_tx_axis_tkeep <= 64'h0000_0007_ffff_ffff;
			6'd28   : d2_s_tx_axis_tkeep <= 64'h0000_000f_ffff_ffff;
			6'd27   : d2_s_tx_axis_tkeep <= 64'h0000_001f_ffff_ffff;
			6'd26   : d2_s_tx_axis_tkeep <= 64'h0000_003f_ffff_ffff;
			6'd25   : d2_s_tx_axis_tkeep <= 64'h0000_007f_ffff_ffff;
			6'd24   : d2_s_tx_axis_tkeep <= 64'h0000_00ff_ffff_ffff;
			6'd23   : d2_s_tx_axis_tkeep <= 64'h0000_01ff_ffff_ffff;
			6'd22   : d2_s_tx_axis_tkeep <= 64'h0000_03ff_ffff_ffff;
			6'd21   : d2_s_tx_axis_tkeep <= 64'h0000_07ff_ffff_ffff;
			6'd20   : d2_s_tx_axis_tkeep <= 64'h0000_0fff_ffff_ffff;
			6'd19   : d2_s_tx_axis_tkeep <= 64'h0000_1fff_ffff_ffff;
			6'd18   : d2_s_tx_axis_tkeep <= 64'h0000_3fff_ffff_ffff;
			6'd17   : d2_s_tx_axis_tkeep <= 64'h0000_7fff_ffff_ffff;
			6'd16   : d2_s_tx_axis_tkeep <= 64'h0000_ffff_ffff_ffff;
			6'd15   : d2_s_tx_axis_tkeep <= 64'h0001_ffff_ffff_ffff;
			6'd14   : d2_s_tx_axis_tkeep <= 64'h0003_ffff_ffff_ffff;
			6'd13   : d2_s_tx_axis_tkeep <= 64'h0007_ffff_ffff_ffff;
			6'd12   : d2_s_tx_axis_tkeep <= 64'h000f_ffff_ffff_ffff;
			6'd11   : d2_s_tx_axis_tkeep <= 64'h001f_ffff_ffff_ffff;
			6'd10   : d2_s_tx_axis_tkeep <= 64'h003f_ffff_ffff_ffff;
			6'd09   : d2_s_tx_axis_tkeep <= 64'h007f_ffff_ffff_ffff;
			6'd08   : d2_s_tx_axis_tkeep <= 64'h00ff_ffff_ffff_ffff;
			6'd07   : d2_s_tx_axis_tkeep <= 64'h01ff_ffff_ffff_ffff;
			6'd06   : d2_s_tx_axis_tkeep <= 64'h03ff_ffff_ffff_ffff;
			6'd05   : d2_s_tx_axis_tkeep <= 64'h07ff_ffff_ffff_ffff;
			6'd04   : d2_s_tx_axis_tkeep <= 64'h0fff_ffff_ffff_ffff;
			6'd03   : d2_s_tx_axis_tkeep <= 64'h1fff_ffff_ffff_ffff;
			6'd02   : d2_s_tx_axis_tkeep <= 64'h3fff_ffff_ffff_ffff;
			6'd01   : d2_s_tx_axis_tkeep <= 64'h7fff_ffff_ffff_ffff;
			6'd0    : d2_s_tx_axis_tkeep <= 64'hffff_ffff_ffff_ffff;
		endcase
	else
		d2_s_tx_axis_tkeep <= 6'd0;
end



reg[63:0]    new_s_tx_axis_tkeep;
always @ (posedge clk or posedge reset)
begin
	if(reset)
		new_s_tx_axis_tkeep <= 64'd0; 
	else
	    new_s_tx_axis_tkeep [63:0] <= d2_s_tx_axis_tkeep[63:0];
//		new_s_tx_axis_tkeep [63:56] <= d2_s_tx_axis_tkeep[7:0];
//		new_s_tx_axis_tkeep [55:48] <= d2_s_tx_axis_tkeep[15:8];
//		new_s_tx_axis_tkeep [47:40] <= d2_s_tx_axis_tkeep[23:16];
//		new_s_tx_axis_tkeep [39:32] <= d2_s_tx_axis_tkeep[31:24];
//		new_s_tx_axis_tkeep [31:24] <= d2_s_tx_axis_tkeep[39:32];
//		new_s_tx_axis_tkeep [23:16] <= d2_s_tx_axis_tkeep[47:40];
//		new_s_tx_axis_tkeep [15:8]  <= d2_s_tx_axis_tkeep[55:48];
//		new_s_tx_axis_tkeep [7:0]   <= d2_s_tx_axis_tkeep[63:56];
end


assign m_tx_axis_tstart = new_s_tx_axis_tstart;
assign m_tx_axis_tvalid = new_s_tx_axis_tvalid;
assign m_tx_axis_tlast  = new_s_tx_axis_tlast;
assign m_tx_axis_tuser  = new_s_tx_axis_tuser;
assign m_tx_axis_data   = new_s_tx_axis_data;
assign m_tx_axis_tkeep  = new_s_tx_axis_tkeep;
	

////////////////////////////////////////////////////////////////////
//debug 
////////////////////////////////////////////////////////////////////	


		

 


endmodule
