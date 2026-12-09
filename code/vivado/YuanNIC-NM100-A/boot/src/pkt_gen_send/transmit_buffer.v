//********************************************************************** */
//   Module   : pkt_send_ch
//   Function : Read datas frm TxBuf ,adn Send them without spped limit
//   Version  : 0.1a
//   Date     : 2025.03.15
//   Function : ADD signal stream_sop,indicate start of packet
//   Version  : 0.1
//   Date     : 2024.11.17
//   To       : .........
//********************************************************************** */
`resetall
`timescale 1ns / 100ps
`default_nettype none

module pkt_send_ch_dbuf(
    input  wire         axis_clk,
    input  wire         rst_n,

    output wire [511:0] m_axis_tdata,
    output wire [63:0]  m_axis_tkeep,
    output reg [10:0]   m_axis_tuser,
    output wire         m_axis_tvalid,
    output wire         m_axis_tlast,
    input  wire         m_axis_tready,
    
    output wire [10:0]  m_axis_tuser_len,
    output wire [15:0]  m_axis_tuser_id,
    output wire         m_axis_tuser_stamp_en,
    output wire         m_axis_tuser_sop,

    output wire [6:0]   pkt_ram_rdptr,
    input  wire [6:0]   pkt_ram_wrptr,
    input  wire [511:0] pkt_ram_q,
    input  wire [10:0]  pkt_lena,
    input  wire [10:0]  pkt_lenb,
    input  wire [31:0]  interval_a,
    input  wire [31:0]  interval_b, 
    
    input  wire [15:0]  num_gap_a,
    input  wire [15:0]  gap_a,
    input  wire [15:0]  num_gap_b,
    input  wire [15:0]  gap_b,
    
    input  wire [63:0]  max_packet_count,
    input  wire [63:0]  max_send_time,
    output reg          pkt_send_stop_rst,
    output wire [31:0]  sending_status,
    
    input  wire         start_send,
    input  wire         us_ena,
    input  wire         ms_ena,
    input  wire         s_ena
);
    
    function [15:0] get_gap;
        input  [15:0]  gap_a;
        input  [15:0]  num_gap_a;
        input  [15:0]  gap_b;
        input  [15:0]  num_gap_b;
        input  [15:0]  index;
        begin
            if(index < num_gap_a)
                get_gap = gap_a;
            else 
                get_gap = gap_b;
        end
    endfunction
        
    (*mark_debug="true"*)reg [15:0] gap_index;
    reg [10:0] pkt_len_reg;
    reg start_send0,start_send1;

    always@(posedge axis_clk)
    begin
        if(!rst_n)
            {start_send1,start_send0} <= 2'b00;
        else
            {start_send1,start_send0} <= {start_send0,start_send};
    end

    reg [1:0] r_addr_p_reg,r_addr_p;
    reg [4:0] r_addr_w_reg,r_addr_w;

    wire [1:0] w_addr_p = pkt_ram_wrptr[6:5];
    wire [4:0] w_addr_w = pkt_ram_wrptr[4:0];

    wire [10:0] pkt_len  = r_addr_p_reg[0]?pkt_lenb:pkt_lena; 
    wire [31:0] interval = r_addr_p_reg[0]?interval_b:interval_a;

    reg last_word;

    always@(posedge axis_clk)
    begin
        if(!rst_n)
            last_word <= 1'b0;
        else if(m_axis_tlast&m_axis_tready)
            last_word <=1'b1;
        else if(m_axis_tvalid&m_axis_tready)
            last_word <= 1'b0;
    end

    wire [10:0] pkt_len_1 = last_word?pkt_len:pkt_len_reg;

    always@(posedge axis_clk)
    begin
        if(!rst_n)
            pkt_len_reg <= 11'd0;
        else if( start_send & ~start_send0) //TODO : generate start_send
            pkt_len_reg <= pkt_len;
        else if( m_axis_tlast&m_axis_tready)
            pkt_len_reg <= pkt_len;
        else if(m_axis_tvalid&m_axis_tready&last_word) // When last_word high,
            pkt_len_reg <= pkt_len_1 - 7'd64;
        else if(m_axis_tvalid&m_axis_tready)
            pkt_len_reg <= pkt_len_reg - 7'd64;
    end

    always@(*)
    begin
        if(m_axis_tlast & m_axis_tready)begin
            r_addr_w = 0;
            //r_addr_p = 0; //TODO : select next package
            if(r_addr_p_reg[1]^w_addr_p[1] && r_addr_p_reg[0]==w_addr_p[0])
                r_addr_p = r_addr_p_reg + 1'b1;
            else
                r_addr_p = r_addr_p_reg;
        end else if(m_axis_tvalid & m_axis_tready) begin
            r_addr_w = r_addr_w_reg + 1'b1;
            r_addr_p = r_addr_p_reg;
        end else begin
            r_addr_w = r_addr_w_reg;
            r_addr_p = r_addr_p_reg;
        end
    end
    
    always@(posedge axis_clk)
    begin
        r_addr_w_reg <= r_addr_w;
        r_addr_p_reg <= r_addr_p;
        if(!rst_n)begin
            r_addr_w_reg <= 0;
            r_addr_p_reg <= 0;
        end
    end
    
    assign pkt_ram_rdptr = {r_addr_p,r_addr_w};
    reg m_axis_tvalid_out = 1'b0;

    (* mark_debug="true" *) reg  [31:0] interval_reg;
    (* mark_debug="true" *) wire [15:0] interval_k = interval_reg[31:16];
    (* mark_debug="true" *) wire [15:0] interval_m = interval_reg[15:0];
   
    reg [63:0] packet_cnt;
    reg [63:0] time_cnt;
    
    (* mark_debug="true" *)reg pkt_count_stop;
    (* mark_debug="true" *)reg pkt_time_stop;
    (* mark_debug="true" *)reg direct_stop;
    (* mark_debug="true" *)reg sending;  
    reg [3:0] stop_dly_cnt;
    
    assign sending_status ={28'd0,pkt_time_stop,direct_stop,pkt_count_stop,sending};
    
    (*mark_debug="true"*) wire [15:0] current_gap;
    assign current_gap = get_gap(gap_a,num_gap_a,gap_b,num_gap_b,gap_index);
    wire pkt_stop_count_ena = (max_packet_count >0);
    wire pkt_stop_time_ena  = (max_send_time > 0);
    wire stream_sop;
    always@(posedge axis_clk)
    begin
        if(!rst_n)begin
            m_axis_tvalid_out <= 1'b0;
            interval_reg      <= 0;
            sending           <= 1'b0;
            pkt_send_stop_rst <= 1'b0;
            packet_cnt        <= 64'd0;
            stop_dly_cnt      <= 4'd0;
            pkt_count_stop    <= 1'b0;
            pkt_time_stop     <= 1'b0;
            direct_stop       <= 1'b0;
            gap_index         <= 16'd0;
	   end else if(start_send& ~start_send0 & ~sending)begin
            m_axis_tvalid_out <= 1'b1;
            interval_reg      <= 0;
            sending           <= 1'b1;
            pkt_send_stop_rst <= 1'b0;
            packet_cnt        <= 64'd0;
            stop_dly_cnt      <= 4'd0;
            pkt_count_stop    <= 1'b0;
            pkt_time_stop     <= 1'b0;
            direct_stop       <= 1'b0;
            gap_index         <= 16'd0;
	   end else if(m_axis_tvalid & m_axis_tlast & m_axis_tready & sending)begin
	        packet_cnt        <= packet_cnt + 1'b1;
            if(~start_send || (packet_cnt >= max_packet_count-1)&&(pkt_stop_count_ena == 1'b1) || (time_cnt >= max_send_time - 1) && (pkt_stop_time_ena == 1'b1)) begin
                sending             <= 1'b0;
                m_axis_tvalid_out   <= 1'b0;
                if ((packet_cnt >= max_packet_count-1)&&(pkt_stop_count_ena == 1'b1))begin
                    pkt_count_stop    <= 1'b1;
                    pkt_send_stop_rst <= 1'b1;
                end else if (time_cnt >= max_send_time - 1 && pkt_stop_time_ena == 1'b1) begin
                    pkt_time_stop     <= 1'b1;
                    pkt_send_stop_rst <= 1'b1;    
                end else begin
                    direct_stop       <= 1'b1;
                end
            end else if(current_gap == 16'd0) begin
                m_axis_tvalid_out <= 1'b1;
            end else begin
                m_axis_tvalid_out <= 1'b0;
                interval_reg <= current_gap - 1'b1;
            end
            
            if(gap_index < (num_gap_a+num_gap_b - 'b1))
                gap_index <= gap_index + 1'b1;
            else
                gap_index <= 16'd0;
            
        end else if(interval_reg > 0 && sending == 1'b1) begin
            m_axis_tvalid_out <= 1'b0;
            interval_reg <= interval_reg - 1'b1;
        end else if(sending) begin
            m_axis_tvalid_out <= 1'b1;
	    end else if(pkt_send_stop_rst & ~sending) begin
            stop_dly_cnt <= stop_dly_cnt + 1'b1;
            if (stop_dly_cnt >= 4'd10)
                pkt_send_stop_rst <= 1'b0;
        end   
    end

    always@(posedge axis_clk)
    begin
        if(!rst_n)
            time_cnt <= 64'd0;
        else if(sending)
            time_cnt <= time_cnt + 3'd4;
        else 
            time_cnt <= 64'd0;
    end

    wire m_axis_tlast_out;
    assign m_axis_tlast_out = (pkt_len <= 11'd64)? 1'b1: (pkt_len_1 <= 11'd64) ? 1'b1 : 1'b0;
    assign m_axis_tlast = m_axis_tlast_out & m_axis_tvalid_out;
    assign m_axis_tdata  = pkt_ram_q;
    assign m_axis_tkeep =  (pkt_len < 11'd64)? {64{1'b1}} >>(11'd64-pkt_len) : (pkt_len_1 < 11'd64)?  {64{1'b1}} >>(64-pkt_len_1) : {64{1'b1}}; 
    assign m_axis_tvalid = m_axis_tvalid_out;
    assign stream_sop = r_addr_w_reg == 5'd0 && m_axis_tvalid_out == 1'b1;
    
    assign m_axis_tuser_len = pkt_len;
    assign m_axis_tuser_sop = stream_sop;
    assign m_axis_tuser_id  = 16'd1;
    assign m_axis_tuser_stamp_en = 1'b1;
    
endmodule

`resetall







    

