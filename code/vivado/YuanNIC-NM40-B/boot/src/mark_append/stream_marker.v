`timescale 1ns / 1ps
module stream_mark #(parameter DATA_WIDTH = 512 )(
    input                   axis_aclk,
    input                   rst_n,

    input                   s_axis_tvalid,
    input [DATA_WIDTH-1:0]  s_axis_tdata,
    input                   s_axis_tlast,
    input [63:0]            s_axis_tkeep,
    input                   s_axis_tuser_sop,
    input [10:0]            s_axis_tuser_len,
    input [15:0]            s_axis_tuser_id,
    input                   s_axis_tuser_stamp_en,
    output                  s_axis_tready,

    output                  m_axis_tvalid,
    output [DATA_WIDTH-1:0] m_axis_tdata,
    output                  m_axis_tlast,
    output [63:0]           m_axis_tkeep,
    input                   m_axis_tready,

    input  [63:0]           time_stamp

);
    reg [DATA_WIDTH-1:0] d0_tdata;
    reg [DATA_WIDTH-1:0] d1_tdata;
    reg [DATA_WIDTH-1:0] d2_tdata;
    reg [DATA_WIDTH-1:0] d3_tdata;
    reg [DATA_WIDTH-1:0] d4_tdata;

    reg [63:0]           d0_tkeep;
    reg [63:0]           d1_tkeep;
    reg [63:0]           d2_tkeep;
    reg [63:0]           d3_tkeep;
    reg [63:0]           d4_tkeep;

    reg                  d0_tuser_sop;
    reg                  d1_tuser_sop;
    reg                  d2_tuser_sop;
    reg                  d3_tuser_sop;
    reg                  d4_tuser_sop;

    reg [10:0]           d0_tuser_len;
    reg [10:0]           d1_tuser_len;
    reg [10:0]           d2_tuser_len;
    reg [10:0]           d3_tuser_len;
    reg [10:0]           d4_tuser_len;

    reg [15:0]           d0_tuser_id;
    reg [15:0]           d1_tuser_id;
    reg [15:0]           d2_tuser_id;
    reg [15:0]           d3_tuser_id;
    reg [15:0]           d4_tuser_id;

    reg                  d0_tuser_stamp_en;
    reg                  d1_tuser_stamp_en;
    reg                  d2_tuser_stamp_en;
    reg                  d3_tuser_stamp_en;
    reg                  d4_tuser_stamp_en;

    reg                  d0_tvalid;
    reg                  d1_tvalid;
    reg                  d2_tvalid;
    reg                  d3_tvalid;
    reg                  d4_tvalid;

    reg                  d0_tlast;
    reg                  d1_tlast;
    reg                  d2_tlast;
    reg                  d3_tlast;
    reg                  d4_tlast;

    reg  [10:0]          d0_mark_pos;
    reg  [10:0]          d1_mark_pos;
    reg  [10:0]          d2_mark_pos;
    reg  [10:0]          d3_mark_pos;
    reg  [10:0]          d4_mark_pos;

    reg  [31:0]          d1_stream_id_cnt;
    reg  [31:0]          d2_stream_id_cnt;
    reg  [31:0]          d3_stream_id_cnt;
    reg  [31:0]          d4_stream_id_cnt;   


    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            {d0_tkeep,d0_tvalid,d0_tlast}<= {s_axis_tkeep,s_axis_tvalid,s_axis_tlast};
            {d1_tkeep,d1_tvalid,d1_tlast}<= {d0_tkeep,d0_tvalid,d0_tlast};
            {d2_tkeep,d2_tvalid,d2_tlast}<= {d1_tkeep,d1_tvalid,d1_tlast};
            {d3_tkeep,d3_tvalid,d3_tlast}<= {d2_tkeep,d2_tvalid,d2_tlast};
            {d4_tkeep,d4_tvalid,d4_tlast}<= {d3_tkeep,d3_tvalid,d3_tlast};
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tuser_len <= s_axis_tuser_len;
            d1_tuser_len <= d0_tuser_len;
            d2_tuser_len <= d1_tuser_len;
            d3_tuser_len <= d2_tuser_len;
            d4_tuser_len <= d3_tuser_len;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tuser_id <= s_axis_tuser_id;
            d1_tuser_id <= d0_tuser_id;
            d2_tuser_id <= d1_tuser_id;
            d3_tuser_id <= d2_tuser_id;
            d4_tuser_id <= d3_tuser_id;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tuser_stamp_en <= s_axis_tuser_stamp_en;
            d1_tuser_stamp_en <= d0_tuser_stamp_en;
            d2_tuser_stamp_en <= d1_tuser_stamp_en;
            d3_tuser_stamp_en <= d2_tuser_stamp_en;
            d4_tuser_stamp_en <= d3_tuser_stamp_en;
        end
    end

   

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_mark_pos = s_axis_tuser_len - 5'd16; // 1 checksum fix word
            d1_mark_pos = d0_mark_pos;
            d2_mark_pos = d1_mark_pos;
            d3_mark_pos = d2_mark_pos;
            d4_mark_pos = d3_mark_pos;
        end
    end

    reg [5:0] packet_cnt;
    always@(posedge axis_aclk)
    begin
        if(m_axis_tready & s_axis_tuser_sop) 
            packet_cnt <= 6'd0;
        else if(m_axis_tready & s_axis_tvalid)
            packet_cnt <= packet_cnt + 6'd1;
    end
    //reg [5:0] d0_packet_cnt;
    reg [5:0] d1_packet_cnt;
    reg [5:0] d2_packet_cnt;
    reg [5:0] d3_packet_cnt;
    reg [5:0] d4_packet_cnt;

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d1_packet_cnt <= packet_cnt;
            d2_packet_cnt <= d1_packet_cnt;
            d3_packet_cnt <= d2_packet_cnt;
            d4_packet_cnt <= d3_packet_cnt;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tdata <= s_axis_tdata;
            d1_tdata <= d0_tdata;
            d2_tdata <= d1_tdata;
        end
    end

    reg [127:0] d2_mark_data;
    reg [127:0] d3_mark_data;
    reg [127:0] d4_mark_data;
    
    reg [31:0]  stream_id_cnt;

    function [15:0] checksum_fix;
        input [127:0] data_in;
        reg [127:0] cur_data;
        integer i;
        reg carry ;
        reg [16:0] add_1st[0:3];
        reg [17:0] add_2nd[0:1];
        reg [18:0] dout;
        begin : calc_block
            cur_data = data_in;
            for(i=0;i<4;i=i+1) begin
                add_1st[i]= cur_data[i*2*16 +:16] + cur_data[((i*2+1)*16)+:16];
            end
            for(i=0;i<2;i=i+1) begin
                add_2nd[i] = add_1st[i*2] + add_1st[i*2+1];
            end
            dout = add_2nd[0] + add_2nd[1];
            dout = dout[15:0] + dout[18:16];
            dout = dout[15:0] + dout[18:16];
            checksum_fix = ~dout[15:0];
        end
    endfunction

    function [127:0] swap_endian_w128;
        input [127:0] data_in;
        integer i;
        reg [127:0] temp;
        begin
            temp[7:0] = data_in[127:120];
            temp[15:8] = data_in[119:112];
            temp[23:16] = data_in[111:104];
            temp[31:24] = data_in[103:96];
            temp[39:32] = data_in[95:88];
            temp[47:40] = data_in[87:80];
            temp[55:48] = data_in[79:72];
            temp[63:56] = data_in[71:64];
            temp[71:64] = data_in[63:56];
            temp[79:72] = data_in[55:48];
            temp[87:80] = data_in[47:40];
            temp[95:88] = data_in[39:32];
            temp[103:96] = data_in[31:24];
            temp[111:104] = data_in[23:16];
            temp[119:112] = data_in[15:8];
            temp[127:120] = data_in[7:0];
            swap_endian_w128 = temp;
        end
    endfunction

    function [15:0] swap_endian_w16;
        input [15:0] data_in;
        reg [15:0] temp;
        begin
            temp[7:0] = data_in[15:8];
            temp[15:8] = data_in[7:0];
            swap_endian_w16 = temp;
        end
    endfunction

    wire [8*16-1:0] stream_mark_unfixed;
    assign stream_mark_unfixed = {d1_tuser_id,d1_stream_id_cnt,16'h0000,time_stamp};
    wire [15:0] d2_stream_mark_checksum;
    

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1 && d1_packet_cnt == d1_mark_pos[10:6] && d1_tuser_stamp_en == 1'b1) begin
           d2_mark_data <= swap_endian_w128({d1_tuser_id,d1_stream_id_cnt,checksum_fix(stream_mark_unfixed),time_stamp});
        end
        if(m_axis_tready == 1'b1)begin
            d3_mark_data <= d2_mark_data;
            d4_mark_data <= d3_mark_data;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1 && s_axis_tuser_sop == 1'b1) begin
            stream_id_cnt <= stream_id_cnt + 1'b1;
        end
        if(m_axis_tready == 1'b1) begin
            d1_stream_id_cnt <= stream_id_cnt;
            d2_stream_id_cnt <= d1_stream_id_cnt;
            d3_stream_id_cnt <= d2_stream_id_cnt;
            d4_stream_id_cnt <= d3_stream_id_cnt;
        end
        if(!rst_n) begin
            stream_id_cnt    <= 32'd0;
            d1_stream_id_cnt <= 32'd0; 
            d2_stream_id_cnt <= 32'd0;
            d3_stream_id_cnt <= 32'd0;
            d4_stream_id_cnt <= 32'd0;
        end
  
    end


    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1 && d2_packet_cnt == d2_mark_pos[10:6]+1'b1 && d2_tuser_stamp_en == 1'b1) begin
            case(d2_mark_pos[5:0])
                6'd49 : d3_tdata <= {504'd0,d2_mark_data[127:120]};
                6'd50 : d3_tdata <= {496'd0,d2_mark_data[127:112]};
                6'd51 : d3_tdata <= {488'd0,d2_mark_data[127:104]};
                6'd52 : d3_tdata <= {480'd0,d2_mark_data[127:96]};
                6'd53 : d3_tdata <= {472'd0,d2_mark_data[127:88]};
                6'd54 : d3_tdata <= {464'd0,d2_mark_data[127:80]};
                6'd55 : d3_tdata <= {456'd0,d2_mark_data[127:72]};
                6'd56 : d3_tdata <= {448'd0,d2_mark_data[127:64]};
                6'd57 : d3_tdata <= {440'd0,d2_mark_data[127:56]};
                6'd58 : d3_tdata <= {432'd0,d2_mark_data[127:48]};
                6'd59 : d3_tdata <= {424'd0,d2_mark_data[127:40]};
                6'd60 : d3_tdata <= {416'd0,d2_mark_data[127:32]};
                6'd61 : d3_tdata <= {408'd0,d2_mark_data[127:24]};
                6'd62 : d3_tdata <= {400'd0,d2_mark_data[127:16]};
                6'd63 : d3_tdata <= {392'd0,d2_mark_data[127:8]};
                default : d3_tdata <= d2_tdata;
            endcase
        end else if(m_axis_tready == 1'b1)
            d3_tdata <= d2_tdata;
    end


    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1 && d3_packet_cnt == d3_mark_pos[10:6] && d3_tuser_stamp_en == 1'b1) begin
            case(d3_mark_pos[5:0])
                6'd0  : d4_tdata <= {384'd0, d3_mark_data[127:0]               };
                6'd1  : d4_tdata <= {376'd0, d3_mark_data[127:0],d3_tdata[7:0] };
                6'd2  : d4_tdata <= {368'd0, d3_mark_data[127:0],d3_tdata[15:0]};
                6'd3  : d4_tdata <= {360'd0, d3_mark_data[127:0],d3_tdata[23:0]}; 
                6'd4  : d4_tdata <= {352'd0, d3_mark_data[127:0],d3_tdata[31:0]};
                6'd5  : d4_tdata <= {344'd0, d3_mark_data[127:0],d3_tdata[39:0]};
                6'd6  : d4_tdata <= {336'd0, d3_mark_data[127:0],d3_tdata[47:0]};
                6'd7  : d4_tdata <= {328'd0, d3_mark_data[127:0],d3_tdata[55:0]};
                6'd8  : d4_tdata <= {320'd0, d3_mark_data[127:0],d3_tdata[63:0]};
                6'd9  : d4_tdata <= {312'd0, d3_mark_data[127:0],d3_tdata[71:0]};
                6'd10 : d4_tdata <= {304'd0, d3_mark_data[127:0],d3_tdata[79:0]};
                6'd11 : d4_tdata <= {296'd0, d3_mark_data[127:0],d3_tdata[87:0]};
                6'd12 : d4_tdata <= {288'd0, d3_mark_data[127:0],d3_tdata[95:0]};
                6'd13 : d4_tdata <= {280'd0, d3_mark_data[127:0],d3_tdata[103:0]};
                6'd14 : d4_tdata <= {272'd0, d3_mark_data[127:0],d3_tdata[111:0]};
                6'd15 : d4_tdata <= {264'd0, d3_mark_data[127:0],d3_tdata[119:0]};
                6'd16 : d4_tdata <= {256'd0, d3_mark_data[127:0],d3_tdata[127:0]};
                6'd17 : d4_tdata <= {248'd0, d3_mark_data[127:0],d3_tdata[135:0]};
                6'd18 : d4_tdata <= {240'd0, d3_mark_data[127:0],d3_tdata[143:0]};
                6'd19 : d4_tdata <= {232'd0, d3_mark_data[127:0],d3_tdata[151:0]};
                6'd20 : d4_tdata <= {224'd0, d3_mark_data[127:0],d3_tdata[159:0]};
                6'd21 : d4_tdata <= {216'd0, d3_mark_data[127:0],d3_tdata[167:0]};
                6'd22 : d4_tdata <= {208'd0, d3_mark_data[127:0],d3_tdata[175:0]};
                6'd23 : d4_tdata <= {200'd0, d3_mark_data[127:0],d3_tdata[183:0]};
                6'd24 : d4_tdata <= {192'd0, d3_mark_data[127:0],d3_tdata[191:0]};
                6'd25 : d4_tdata <= {184'd0, d3_mark_data[127:0],d3_tdata[199:0]};
                6'd26 : d4_tdata <= {176'd0, d3_mark_data[127:0],d3_tdata[207:0]};
                6'd27 : d4_tdata <= {168'd0, d3_mark_data[127:0],d3_tdata[215:0]};
                6'd28 : d4_tdata <= {160'd0, d3_mark_data[127:0],d3_tdata[223:0]};
                6'd29 : d4_tdata <= {152'd0, d3_mark_data[127:0],d3_tdata[231:0]};
                6'd30 : d4_tdata <= {144'd0, d3_mark_data[127:0],d3_tdata[239:0]};
                6'd31 : d4_tdata <= {136'd0, d3_mark_data[127:0],d3_tdata[247:0]};
                6'd32 : d4_tdata <= {128'd0, d3_mark_data[127:0],d3_tdata[255:0]};
                6'd33 : d4_tdata <= {120'd0, d3_mark_data[127:0],d3_tdata[263:0]};
                6'd34 : d4_tdata <= {112'd0, d3_mark_data[127:0],d3_tdata[271:0]};
                6'd35 : d4_tdata <= {104'd0, d3_mark_data[127:0],d3_tdata[279:0]};
                6'd36 : d4_tdata <= {96'd0,  d3_mark_data[127:0],d3_tdata[287:0]};
                6'd37 : d4_tdata <= {88'd0,  d3_mark_data[127:0],d3_tdata[295:0]};
                6'd38 : d4_tdata <= {80'd0,  d3_mark_data[127:0],d3_tdata[303:0]};
                6'd39 : d4_tdata <= {72'd0,  d3_mark_data[127:0],d3_tdata[311:0]};
                6'd40 : d4_tdata <= {64'd0,  d3_mark_data[127:0],d3_tdata[319:0]};
                6'd41 : d4_tdata <= {56'd0,  d3_mark_data[127:0],d3_tdata[327:0]};
                6'd42 : d4_tdata <= {48'd0,  d3_mark_data[127:0],d3_tdata[335:0]};
                6'd43 : d4_tdata <= {40'd0,  d3_mark_data[127:0],d3_tdata[343:0]};
                6'd44 : d4_tdata <= {32'd0,  d3_mark_data[127:0],d3_tdata[351:0]};
                6'd45 : d4_tdata <= {24'd0,  d3_mark_data[127:0],d3_tdata[359:0]};
                6'd46 : d4_tdata <= {16'd0,  d3_mark_data[127:0],d3_tdata[367:0]};
                6'd47 : d4_tdata <= {8'd0,   d3_mark_data[127:0],d3_tdata[375:0]};
                6'd48 : d4_tdata <= {        d3_mark_data[127:0],d3_tdata[383:0]};
                6'd49 : d4_tdata <= {        d3_mark_data[119:0],d3_tdata[391:0]};
                6'd50 : d4_tdata <= {        d3_mark_data[111:0],d3_tdata[399:0]};
                6'd51 : d4_tdata <= {        d3_mark_data[103:0],d3_tdata[407:0]};
                6'd52 : d4_tdata <= {        d3_mark_data[95:0], d3_tdata[415:0]};
                6'd53 : d4_tdata <= {        d3_mark_data[87:0], d3_tdata[423:0]};
                6'd54 : d4_tdata <= {        d3_mark_data[79:0], d3_tdata[431:0]};
                6'd55 : d4_tdata <= {        d3_mark_data[71:0], d3_tdata[439:0]};
                6'd56 : d4_tdata <= {        d3_mark_data[63:0], d3_tdata[447:0]};
                6'd57 : d4_tdata <= {        d3_mark_data[55:0], d3_tdata[455:0]};
                6'd58 : d4_tdata <= {        d3_mark_data[47:0], d3_tdata[463:0]};
                6'd59 : d4_tdata <= {        d3_mark_data[39:0], d3_tdata[471:0]};
                6'd60 : d4_tdata <= {        d3_mark_data[31:0], d3_tdata[479:0]};
                6'd61 : d4_tdata <= {        d3_mark_data[23:0], d3_tdata[487:0]};
                6'd62 : d4_tdata <= {        d3_mark_data[15:0], d3_tdata[495:0]};
                6'd63 : d4_tdata <= {        d3_mark_data[7:0],  d3_tdata[503:0]};
                default : d4_tdata <= d3_tdata;
            endcase
        end else if(m_axis_tready == 1'b1)
            d4_tdata <= d3_tdata;
    end


    assign m_axis_tdata = d4_tdata;
    assign m_axis_tkeep = d4_tkeep;
    assign m_axis_tlast = d4_tlast;
    assign m_axis_tvalid = d4_tvalid;

    assign s_axis_tready = m_axis_tready;





endmodule
