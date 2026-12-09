`resetall
`timescale 1ns /100ps
`default_nettype none
module pkt_gen_ch(
    input wire clk,
    input wire rst_n,

    output reg [10:0] pkt_tem_rdptr, // ADDR for Template buf READ
    input wire [511:0] pkt_tem_data, // DATA from Template buf

    output reg [10:0] pkt_trans_rdptr, //ADDR  for Tranisition Table
    input wire [255:0] pkt_trans_data, //DATA from Transiston Table

    output wire [6:0] pkt_send_wrptr,  // Writing PTR for PKT_RAM (to pkt_send_ch)
    output wire [511:0] pkt_send_data, // Writing PKT Data
    output reg [10:0] pkt_lena,   
    output reg [10:0] pkt_lenb,
    input wire [6:0] pkt_send_rdptr,   // Reading PTR from pkt_send_ch

    input wire stream_cfg_done,
    
    input wire [10:0] pkt_length,// include mac layer fcs length(4)?
    input wire [10:0] pkt_header_length, 

    input wire [31:0]   dyn_sip_start,
    input wire [31:0]   dyn_sip_end,
    input wire [15:0]   dyn_sip_step,
    input wire          dyn_sip_en,
    input wire [31:0]   dyn_dip_start,
    input wire [31:0]   dyn_dip_end,
    input wire [15:0]   dyn_dip_step,
    input wire          dyn_dip_en,
    input wire [15:0]   dyn_sport_start,
    input wire [15:0]   dyn_sport_end,
    input wire [15:0]   dyn_sport_step,
    input wire          dyn_sport_en,
    input wire [15:0]   dyn_dport_start,
    input wire [15:0]   dyn_dport_end,
    input wire [15:0]   dyn_dport_step,
    input wire          dyn_dport_en,
 
    output reg start_send
);
    // for Dynamic Change of Four-Tuble
    reg [31:0] dyn_sip_d;
    reg [31:0] dyn_dip_d;

    reg [15:0] dyn_sport_d;
    reg [15:0] dyn_dport_d;

    // 512bit*64 buffer
    // 2048B *2
    reg [4:0] w_addr_w;
    reg [1:0] w_addr_p;

    // Page Pointer of package buf
    // When buf_not_full,Write NEW PKT into PKT_RAM (A/B Toggle)
    wire [1:0] sbuf_rdp = pkt_send_rdptr[6:5];
    wire [1:0] sbuf_wrp = pkt_send_wrptr[6:5];
    wire buf_full =  (sbuf_rdp[1]^sbuf_wrp[1] && sbuf_rdp[0] == sbuf_wrp[0])?1'b1:1'b0;  
    wire buf_not_full = ~buf_full;

    (* mark_debug="true" *) reg [511:0] pkt_ram_din;
    (* mark_debug="true" *) reg pkt_ram_we;
    
    reg [10:0] pkt_length_reg;


               
    reg [3:0]  ip_version   = 4'd0;
    reg [3:0]  ip_header_len=  4'd0;
    reg [7:0]  ip_tos       = 8'h0;
    reg [15:0] ip_length    = 16'd0;
    reg [15:0] ip_header_checksum = 16'h0000;
    reg [31:0] ip_sip       = 32'h00000000;
    reg [31:0] ip_dip       = 32'h00000000;
    reg [15:0] udp_sport    = 16'h0000;
    reg [15:0] udp_dport    = 16'h0000;
    reg [15:0] udp_length   = 16'h0000;
    
    localparam IP_PKT_START_POS = 14<<3;
    localparam IP_PKT_VERSION_OFFSET = IP_PKT_START_POS;
    localparam IP_PKT_HEADER_LEN_OFFSET = IP_PKT_VERSION_OFFSET +4;
    localparam IP_PKT_TOS_OFFSET = IP_PKT_HEADER_LEN_OFFSET +4;
    localparam IP_PKT_LENGTH_OFFSET = IP_PKT_TOS_OFFSET + 8;
    localparam IP_PKT_IDENT_OFFSET = IP_PKT_LENGTH_OFFSET + 16;
    localparam IP_PKT_FLAGS_OFFSET = IP_PKT_IDENT_OFFSET + 16;
    localparam IP_PKT_FRAGMENT_OFFSET = IP_PKT_FLAGS_OFFSET +3;
    localparam IP_PKT_TTL_OFFSET = IP_PKT_FRAGMENT_OFFSET + 13;
    localparam IP_PKT_PROTOCOL_OFFSET = IP_PKT_TTL_OFFSET + 8;
    localparam IP_PKT_HEADER_CHECKSUM_OFFSET = IP_PKT_PROTOCOL_OFFSET + 8;
    localparam IP_PKT_SRC_IP = IP_PKT_HEADER_CHECKSUM_OFFSET + 16;
    localparam IP_PKT_DEST_IP = IP_PKT_SRC_IP + 32;
    localparam IP_PKT_HEADER_OPTIONAL_OFFSET = IP_PKT_DEST_IP + 32;
    
    localparam UDP_PKT_START_POS = IP_PKT_HEADER_OPTIONAL_OFFSET + 0; //no optional
    localparam UDP_PKT_SPORT_OFFSET = UDP_PKT_START_POS;
    localparam UDP_PKT_DPORT_OFFSET = UDP_PKT_SPORT_OFFSET + 16;
    localparam UDP_PKT_LENGTH_OFFSET= UDP_PKT_DPORT_OFFSET + 16;
    localparam UDP_PKT_CHECKSUM_OFFSET = UDP_PKT_LENGTH_OFFSET + 16;
    
    
    wire [42*8-1:0] pkt_header_data; //42bytes header
    wire [15:0] ip_pkt_length = pkt_length_reg - 4'd14; // ip total length
    wire [15:0] udp_pkt_length = ip_pkt_length - 5'd20; // udp header+data length
    assign pkt_header_data[IP_PKT_LENGTH_OFFSET-1:0] = pkt_tem_data[IP_PKT_LENGTH_OFFSET-1:0];
    assign pkt_header_data[IP_PKT_LENGTH_OFFSET +:16]= {ip_pkt_length[7:0],ip_pkt_length[15:8]};
    //assign pkt_header_data[IP_PKT_IDENT_OFFSET +:20*8] = pkt_tem_data[IP_PKT_IDENT_OFFSET +:20*8];
    assign pkt_header_data[IP_PKT_SRC_IP-1:IP_PKT_IDENT_OFFSET] = pkt_tem_data[IP_PKT_SRC_IP-1:IP_PKT_IDENT_OFFSET];
    assign pkt_header_data[IP_PKT_SRC_IP +: 32]  = dyn_sip_en? {dyn_sip_d[7:0],dyn_sip_d[15:8],dyn_sip_d[23:16],dyn_sip_d[31:24]} : pkt_tem_data[IP_PKT_SRC_IP +: 32];
    assign pkt_header_data[IP_PKT_DEST_IP +: 32] = dyn_dip_en? {dyn_dip_d[7:0],dyn_dip_d[15:8],dyn_dip_d[23:16],dyn_dip_d[31:24]} : pkt_tem_data[IP_PKT_DEST_IP +: 32];
    assign pkt_header_data[UDP_PKT_SPORT_OFFSET +:16] = dyn_sport_en? {dyn_sport_d[7:0],dyn_sport_d[15:8]} : pkt_tem_data[UDP_PKT_SPORT_OFFSET +: 16];
    assign pkt_header_data[UDP_PKT_DPORT_OFFSET +:16] = dyn_dport_en? {dyn_dport_d[7:0],dyn_dport_d[15:8]} : pkt_tem_data[UDP_PKT_DPORT_OFFSET +: 16];
    assign pkt_header_data[UDP_PKT_LENGTH_OFFSET +:16] = {udp_pkt_length[7:0],udp_pkt_length[15:8]};
    assign pkt_header_data[UDP_PKT_CHECKSUM_OFFSET +:16] = pkt_tem_data[UDP_PKT_CHECKSUM_OFFSET +:16];
    
    //wire [20*8-1:0] ip_header = pkt_tem_data[IP_PKT_VERSION_OFFSET +:160]; writeback IP/UDP length
    wire [20*8-1:0] ip_header = pkt_header_data[IP_PKT_VERSION_OFFSET +:160];
    //wire [20*8-1:0] udp_header= ;

    
    (*mark_debug="true"*)reg [3:0] sm_gen;
    localparam  SM_IDLE         =4'd0,
                SM_STARTGEN     =4'd1,
                SM_WAITDATA     =4'd2,
                SM_GETDATA0     =4'd3,
                SM_GETDATA1     =4'd4,
                SM_GETTEMEND    =4'd5,
                SM_GENPAYLOAD   =4'd6,
                SM_MODIFY_BEGIN = 4'd7,
                SM_UDPCHECK     = 4'd8,
                SM_UDPCHECK_RDBUF       = 4'd9,
                SM_UDPCHECK_WRITEBACK   = 4'd10,               
                SM_END          =4'd11,
                SM_IPCHK        =4'd12;  // 2026-12-05: IP 校验和单独一拍

    reg [159:0] ip_header_r = 160'd0;
    
    reg [20*8-1:0] udp_full_header;
    reg [15:0] udp_checksum_t;
    reg [15:0] udp_payload_len_remain;

    wire [511:0] pkt_ram_rdout;
    always@(posedge clk)
    begin
        if(sm_gen == SM_GETDATA0) begin
            //udp_full_header <= {ip_sip,ip_dip,8'h00,8'h11,{5'd0,pkt_length_reg-20-14},udp_sport,udp_dport,{5'd0,pkt_length_reg-20-14},16'd0};
            udp_full_header <= {16'h0000,{udp_pkt_length[7:0],udp_pkt_length[15:8]},pkt_header_data[UDP_PKT_DPORT_OFFSET +:16],pkt_header_data[UDP_PKT_SPORT_OFFSET +: 16],{udp_pkt_length[7:0],udp_pkt_length[15:8]},{8'h11,8'h00},pkt_header_data[IP_PKT_DEST_IP +:32],pkt_header_data[IP_PKT_SRC_IP +:32]};
        end
        if(!rst_n)
            udp_full_header <= 160'd0; 
    end

    always@(posedge clk)
    begin
        if(sm_gen == SM_GETDATA0) begin
            ip_version   <= pkt_tem_data[IP_PKT_VERSION_OFFSET+4-1:IP_PKT_VERSION_OFFSET];
            ip_header_len<= pkt_tem_data[IP_PKT_HEADER_LEN_OFFSET+4-1 :IP_PKT_HEADER_LEN_OFFSET];
            ip_tos       <= pkt_tem_data[IP_PKT_TOS_OFFSET+8-1:IP_PKT_TOS_OFFSET];
            ip_length           <= pkt_tem_data[IP_PKT_LENGTH_OFFSET +16-1 :IP_PKT_LENGTH_OFFSET];
            ip_sip   <= pkt_tem_data[IP_PKT_SRC_IP + 32-1 : IP_PKT_SRC_IP];
            ip_dip        <= pkt_tem_data[IP_PKT_DEST_IP + 32-1 : IP_PKT_DEST_IP ];
            udp_sport    <= pkt_tem_data[UDP_PKT_SPORT_OFFSET + 16-1: UDP_PKT_SPORT_OFFSET ];
            udp_dport    <= pkt_tem_data[UDP_PKT_DPORT_OFFSET + 16-1: UDP_PKT_DPORT_OFFSET];
            udp_length[15:8]  <= pkt_tem_data[UDP_PKT_LENGTH_OFFSET +8-1 : UDP_PKT_LENGTH_OFFSET];
            udp_length[7:0]   <= pkt_tem_data[UDP_PKT_LENGTH_OFFSET +16-1: UDP_PKT_LENGTH_OFFSET +8];
        end
        
        if(!rst_n) begin
            ip_length    <= 16'd0;
            ip_header_len<= 4'd0;
            ip_version   <= 4'd0;
            ip_tos       <= 8'h0;
            ip_sip       <= 32'h00000000;
            ip_dip       <= 32'h00000000;
            udp_sport    <= 16'h0000;
            udp_dport    <= 16'h0000;
            udp_length   <= 16'h0000;
        end 
    end 
    
    function [15:0] compute_ip_chk_old;
        input [20*8-1:0] cur_data;
        integer i;
        reg [15:0] sum ;
        reg        carry ;
        reg [7:0]  byte_0;
        reg [7:0]  byte_1;
        reg [15:0] data ;
        begin : calc_block
            sum = 0;
            carry = 0;
            for(i=0;i<5*2;i=i+1)begin
                if(i == 5)
                    data = 16'd0;
                else begin
                    byte_0  = cur_data[i*16 +:  8];
                    byte_1  = cur_data[(8+i*16) +: 8];
                    data    = {byte_0,byte_1}; 
                end
                {carry,sum} = sum + data + carry;
                $display("i = %02d data = 0x%04x carry = 0x%02x  sum = 0x%04x",i,data,carry,sum);
            end
            sum = sum + carry;
            compute_ip_chk_old = ~{sum[7:0],sum[15:8]};
        end
    endfunction
    
    
    function [15:0] compute_ip_chk;
        input [20*8-1:0] cur_data;
        integer i;
        reg [15:0] sum ;
        reg        carry ;
        reg [7:0]  byte_0;
        reg [7:0]  byte_1;
        reg [159:0] data_in ;
        begin : calc_block
            sum = 0;
            carry = 0;
            data_in  = cur_data;
            data_in[95:80] = 16'd0; 
            sum = ipudp_checksum_f(data_in,16'd0);
            compute_ip_chk = ~{sum[7:0],sum[15:8]};
        end
    endfunction

    function [15:0] swap_bytes;
        input [15:0] data_in;
        begin : swap
            swap_bytes = {data_in[7:0],data_in[15:8]};
        end
    endfunction

    function [15:0] ipudp_checksum_f;
        input [159:0] data_in;
        input [15:0] pre_chk;
        reg [159:0] cur_data;
        integer i;
        reg carry ;
        reg [16:0] add_1st[0:4];
        reg [17:0] add_2nd[0:2];
        reg [18:0] add_3rd[0:1];
        reg [19:0] dout;
        begin : calc_block
            cur_data = data_in;
            for(i=0;i<5;i=i+1) begin
                add_1st[i]= swap_bytes(cur_data[i*2*16 +:16]) + swap_bytes(cur_data[((i*2+1)*16)+:16]);
            end
            for(i=0;i<2;i=i+1) begin
                add_2nd[i] = add_1st[i*2] + add_1st[i*2+1];
            end
            add_2nd[2] = {1'b0,add_1st[4]};
            add_3rd[0] = add_2nd[0] + add_2nd[1];
            add_3rd[1] = {1'b0,add_2nd[2]};
            dout = add_3rd[0] + add_3rd[1];
            dout = dout + pre_chk;
            dout = dout[15:0] + dout[19:16];
            dout = dout[15:0] + dout[19:16];
            ipudp_checksum_f = dout[15:0];
        end
    endfunction
    
    
    reg [10:0] pkt_length_remain = 11'd0;

    always@(posedge clk)
    begin
        if(!rst_n) begin
            dyn_sip_d <= 32'd0;
            dyn_dip_d <= 32'd0;
            dyn_sport_d <= 16'd0;
            dyn_dport_d <= 16'd0;
        end else if(sm_gen == SM_STARTGEN) begin
            if(dyn_dip_en) begin
                if(dyn_dip_d < dyn_dip_start || dyn_dip_d >= dyn_dip_end) begin
                    dyn_dip_d <= dyn_dip_start;
                end else begin
                    dyn_dip_d <= dyn_dip_d + dyn_dip_step;
                end
            end

            if(dyn_sip_en) begin
                if(dyn_sip_d < dyn_sip_start || dyn_sip_d >= dyn_sip_end) begin
                    dyn_sip_d <= dyn_sip_start;
                end else begin
                    dyn_sip_d <= dyn_sip_d + dyn_sip_step;
                end
            end 
                    

            if(dyn_dport_en) begin
                if(dyn_dport_d < dyn_dport_start || dyn_dport_d >= dyn_dport_end) begin
                    dyn_dport_d <= dyn_dport_start;
                end else begin
                    dyn_dport_d <= dyn_dport_d + dyn_dport_step;
                end
            end
            if(dyn_sport_en) begin
                if(dyn_sport_d < dyn_sport_start || dyn_sport_d >= dyn_sport_end) begin
                    dyn_sport_d <= dyn_sport_start;
                end else begin
                    dyn_sport_d <= dyn_sport_d + dyn_sport_step;
                end
            end
        end
    end


    always@(posedge clk)
    begin
        if(!rst_n) begin
            sm_gen <= SM_IDLE;
            pkt_tem_rdptr <= 11'd0;
            start_send <= 1'b0;
            pkt_ram_we <= 1'b0;

            w_addr_w <= 0;
            w_addr_p <= 0;

            udp_checksum_t <= 16'd0;
        end
        else if(stream_cfg_done) begin
            pkt_ram_we <= 1'b0;
            case (sm_gen) 
                SM_IDLE : if(buf_not_full) begin
                    sm_gen <= SM_STARTGEN;
                    udp_checksum_t <= 16'd0;
                    pkt_length_reg <= pkt_length;
                end
                SM_STARTGEN : begin 
                    sm_gen <= SM_WAITDATA;
                    pkt_tem_rdptr[0:0] <= 1'b0; 
                end
                SM_WAITDATA : begin
                    sm_gen <= SM_GETDATA0;
                    // 2026-12-05: 地址 1 推迟到 GETDATA0 再给, 让 word0 在 IPCHK 拍仍保持

                end
                SM_GETDATA0 : begin
                    // 2026-12-05: 先锁存 IP 头, 校验和在 SM_IPCHK 计算后再写 word0 (原来 BRAM 输出直接算校验和, 250MHz 不收敛)
                    sm_gen <= SM_IPCHK;
                    pkt_tem_rdptr[0:0] <= 1'b1;
                    ip_header_r <= ip_header;
                    pkt_ram_din[IP_PKT_HEADER_CHECKSUM_OFFSET-1:0] <= pkt_tem_data[IP_PKT_HEADER_CHECKSUM_OFFSET-1:0];
                    pkt_ram_din[IP_PKT_HEADER_CHECKSUM_OFFSET +:16] <= 16'd0;
                    pkt_ram_din[IP_PKT_LENGTH_OFFSET +:16] <= pkt_header_data[IP_PKT_LENGTH_OFFSET +:16];
                    pkt_ram_din[511:IP_PKT_SRC_IP] <=  pkt_tem_data[511:IP_PKT_SRC_IP];
                    pkt_ram_din[UDP_PKT_LENGTH_OFFSET +:16] <= pkt_header_data[UDP_PKT_LENGTH_OFFSET +:16];

                    pkt_ram_din[IP_PKT_SRC_IP +: 32] <= pkt_header_data[IP_PKT_SRC_IP +: 32];
                    pkt_ram_din[IP_PKT_DEST_IP +: 32] <= pkt_header_data[IP_PKT_DEST_IP +: 32];
                    pkt_ram_din[UDP_PKT_SPORT_OFFSET +:16] <= pkt_header_data[UDP_PKT_SPORT_OFFSET +: 16];
                    pkt_ram_din[UDP_PKT_DPORT_OFFSET +:16] <= pkt_header_data[UDP_PKT_DPORT_OFFSET +: 16];

                end
                SM_IPCHK : begin
                    sm_gen <= SM_GETDATA1;
                    pkt_ram_din[IP_PKT_HEADER_CHECKSUM_OFFSET +:16] <= compute_ip_chk(ip_header_r);
                    pkt_ram_we <= 1'b1;
                    w_addr_w <= 0;
                end
                SM_GETDATA1 : begin
                        sm_gen <= SM_GETTEMEND;
                        pkt_ram_din <= pkt_tem_data;
                        pkt_ram_we <= 1'b1;
                        w_addr_w <= 1;
                    end
                SM_GETTEMEND : begin
                        pkt_ram_we <= 1'b0;
                        if( pkt_length_reg > 11'd128 ) begin
                            sm_gen <= SM_GENPAYLOAD;
                            pkt_length_remain <= pkt_length_reg - 11'd128;
                            pkt_ram_din <= 512'd0;
                            pkt_ram_we <= 1'b1;
                            w_addr_w <= w_addr_w + 1'b1;
                        end else begin
                            sm_gen <= SM_MODIFY_BEGIN;
                            w_addr_w <= 0;
                        end
                    end
                SM_GENPAYLOAD: begin
                    pkt_ram_we <= 1'b0; 
                    if(pkt_length_remain <= 11'd64)begin
                        w_addr_w <= 0;
                        sm_gen <= SM_MODIFY_BEGIN;
                    end else begin
                        pkt_length_remain <= pkt_length_remain - 11'd64;
                        pkt_ram_din <= 512'd0;
                        pkt_ram_we <= 1'b1;
                        w_addr_w <= w_addr_w + 1'b1;
                    end 
                    end  
                
                SM_MODIFY_BEGIN: begin
                    udp_checksum_t <= ipudp_checksum_f(udp_full_header,0);
                    if(udp_length>8) begin
                        udp_payload_len_remain <= udp_length-8;
                        sm_gen <= SM_UDPCHECK;
                    end else
                        sm_gen <= SM_UDPCHECK_RDBUF;
                    end
                SM_UDPCHECK: begin
                    udp_checksum_t <= ipudp_checksum_f(160'd0,udp_checksum_t); // 160'd0 should be replaced with PRBS data
                    if(udp_payload_len_remain >20) begin
                        udp_payload_len_remain <= udp_payload_len_remain - 20;
                    end else begin
                        sm_gen <= SM_UDPCHECK_RDBUF;
                    end
                    end
                
                SM_UDPCHECK_RDBUF: begin
                        pkt_ram_din <= pkt_ram_rdout;
                        udp_checksum_t <= ~{udp_checksum_t[7:0],udp_checksum_t[15:8]};
                        sm_gen <= SM_UDPCHECK_WRITEBACK;
                    end
                SM_UDPCHECK_WRITEBACK: begin
                        w_addr_w <= 0;
                        pkt_ram_we <= 1'b1;
                        pkt_ram_din[UDP_PKT_CHECKSUM_OFFSET +:16] <= udp_checksum_t;
                        sm_gen <= SM_END;
                    end
                SM_END: begin
                    sm_gen <= SM_IDLE;
                    w_addr_w <= 0;
                    w_addr_p <= w_addr_p + 1'b1;
                    if(w_addr_p[0])
                        pkt_lenb <= pkt_length_reg;
                    else
                        pkt_lena <= pkt_length_reg;

                    start_send <= 1'b1;
                end
                default: begin
                    sm_gen <= SM_IDLE;

                end
            endcase
        end else begin
            sm_gen <= SM_IDLE;
            pkt_tem_rdptr <= 11'd0;
            start_send <= 1'b0;
            pkt_ram_we <= 1'b0;

            w_addr_w <= 0;
            w_addr_p <= 0;
        end
        
    end

    wire [6:0] pkt_ram_wrptr = {w_addr_p,w_addr_w}; 
    assign     pkt_send_wrptr= pkt_ram_wrptr;  

    
    // True Dual Port Memory . approx 14.5 BRAMs
    bram_tdp_512x64 sending_buf_inst(
        .clk  (clk),
        .wea  (pkt_ram_we),
        .addra(pkt_ram_wrptr[5:0]),
        .da   (pkt_ram_din),
        .qa   (pkt_ram_rdout),
          
        .web  (1'b0),
        .addrb(pkt_send_rdptr[5:0]),
        .db   (),
        .qb   (pkt_send_data)
    );
        


endmodule

`resetall

