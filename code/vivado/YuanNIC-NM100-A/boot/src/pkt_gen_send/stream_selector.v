`timescale 1ns / 100ps
module axis_select #(parameter DATA_WIDTH = 8,KEEP_WIDTH = 1)(
    input axis_aclk,
    input rst_n,

    input [DATA_WIDTH-1:0]s0_axis_tdata,
    input [KEEP_WIDTH-1:0] s0_axis_tkeep,
    input s0_axis_tlast,
    input s0_axis_tvalid,
    output s0_axis_tready,

    input [DATA_WIDTH-1:0]s1_axis_tdata,
    input [KEEP_WIDTH-1:0] s1_axis_tkeep,
    input s1_axis_tlast,
    input s1_axis_tvalid,
    output s1_axis_tready,

    output [DATA_WIDTH-1:0]m0_axis_tdata,
    output [KEEP_WIDTH-1:0] m0_axis_tkeep,
    output m0_axis_tlast,
    output m0_axis_tvalid,
    input m0_axis_tready



);

    reg selected = 1'b0;
    reg sm_axis = 1'b0;
    localparam IDLE=1'b0,START=1'b1;

    always@(posedge axis_aclk)
    begin
        if(!rst_n)
            sm_axis <= IDLE;
        else if(s0_axis_tvalid&s0_axis_tready&~s0_axis_tlast | s1_axis_tvalid&s1_axis_tready&~s1_axis_tlast)
            sm_axis <= START;
        else if(s0_axis_tvalid&s0_axis_tlast&s0_axis_tready | s1_axis_tvalid&s1_axis_tlast&s1_axis_tready)
            sm_axis <= IDLE;
    end

    always@(posedge axis_aclk)
    begin
        if(!rst_n) 
            selected <= 1'b0;
        else if( sm_axis==IDLE  && s0_axis_tvalid==1'b1 && s0_axis_tready==1'b1 && s0_axis_tlast ==1'b0)
            selected <= 1'b0;
        else if(sm_axis==IDLE  && s1_axis_tvalid==1'b1 && s1_axis_tready ==1'b1 &&s1_axis_tlast ==1'b0)
            selected <= 1'b1;
        else if( s1_axis_tlast & s1_axis_tready & selected)
            selected <= 1'b0;
    end

    wire channel =  ((sm_axis==IDLE) &&(s0_axis_tvalid == 1'b1) || (sm_axis==START) && (selected==1'b0))?1'b1:1'b0;

    assign s0_axis_tready = m0_axis_tready & channel;
    assign s1_axis_tready = m0_axis_tready & ~channel;

    assign m0_axis_tdata = channel? s0_axis_tdata:s1_axis_tdata;
    assign m0_axis_tkeep = channel? s0_axis_tkeep:s1_axis_tkeep;
    assign m0_axis_tvalid = channel? s0_axis_tvalid:s1_axis_tvalid;
    assign m0_axis_tlast = channel? s0_axis_tlast:s1_axis_tlast;

endmodule

`ifdef AXIS_SELECT_TEST


`timescale 1ns /100ps
module axis_select_tb;
    reg clk ,rst_n;
    reg [7:0] axis0_tdata;
    reg [0:0]axis0_tkeep;
    reg axis0_tvalid;
    reg axis0_tlast;
    reg [7:0] axis1_tdata;
    reg [0:0]axis1_tkeep;
    reg axis1_tvalid;
    reg axis1_tlast;

    wire axis0_tready,axis1_tready;

    wire [7:0] m_axis_tdata;
    wire [0:0]m_axis_tkeep;
    wire m_axis_tvalid;
    wire m_axis_tlast;
    reg m_axis_tready;

    reg [3:0] s0_cnt,s1_cnt;

    always@(posedge clk)
    begin
        if(!rst_n)begin
            axis0_tdata <= 8'd0;
            axis0_tkeep <= 1'b0;
            axis0_tvalid <= 1'b0;
            axis0_tlast <= 1'b0;
            s0_cnt <= 4'd0;
        end else if(axis0_tvalid & axis0_tlast & axis0_tready) begin
            axis0_tvalid <= 1'b0;
            axis0_tlast <= 1'b0;
            if({$random}%31 <2) begin
                axis0_tvalid <= 1'b1;
                if({$random}%16 <4)
                    axis0_tlast <= 1'b1;
            end
            axis0_tdata <= 8'd0;
            axis0_tkeep <= 1'b0;
            s0_cnt <= s0_cnt + 1'b1;
        end else if(axis0_tvalid & axis0_tready) begin
            axis0_tlast <= 1'b0;
            axis0_tdata <= axis0_tdata + 1'b1;
            if({$random}%16 <2)
                    axis0_tlast <= 1'b1;
        end else if(!axis0_tvalid)begin
            axis0_tvalid <= 1'b0;
            axis0_tlast <= 1'b0;
            if({$random}%8 <6) begin
                    axis0_tvalid <= 1'b1;
                    if({$random}%16 <4)
                        axis0_tlast <= 1'b1;
            end
        end

    end

    always@(posedge clk)
    begin
        if(!rst_n)begin
            axis1_tdata <= 8'd0;
            axis1_tkeep <= 1'b0;
            axis1_tvalid <= 1'b0;
            axis1_tlast <= 1'b0;
            s1_cnt <= 4'd0;
        end else if(axis1_tvalid & axis1_tlast & axis1_tready) begin
            axis1_tvalid <= 1'b0;
            axis1_tlast <= 1'b0;
            if({$random}%31 <2) begin
                axis1_tvalid <= 1'b1;
                if({$random}%8 <4)
                    axis1_tlast <= 1'b1;
            end
            axis1_tdata <= 8'd0;
            axis1_tkeep <= 1'b0;
            s1_cnt <= s1_cnt + 1'b1;
        end else if(axis1_tvalid & axis1_tready) begin
            axis1_tlast <= 1'b0;
            axis1_tdata <= axis1_tdata + 1'b1;
            if({$random}%8 <4)
                    axis1_tlast <= 1'b1;
        end else if(!axis1_tvalid)begin
            axis1_tvalid <= 1'b0;
            axis1_tlast <= 1'b0;
            if({$random}%8 <6) begin
                    axis1_tvalid <= 1'b1;
                    if({$random}%8 <4)
                        axis1_tlast <= 1'b1;
            end
        end

    end



    initial
    begin
        $dumpfile("_axis_select_debug.vcd");
        $dumpvars(0,axis_select_tb);
        rst_n = 1'b0;
        repeat(5) @(posedge clk);
        rst_n = 1'b1;
        repeat(5) @(posedge clk);
        wait( s0_cnt >10 || s1_cnt >10);

        $dumpflush;
        $stop;

    end

    initial
    begin
        clk = 1'b0;
        forever #5 clk = ~clk;
    end
    integer i;
    always@(posedge clk)
    begin
        if(!rst_n)
            i =0;
        else
            i = {$random}%32;
    end

    always@(posedge clk)
    begin
        if(!rst_n)
            m_axis_tready <= 1'b0;
        else if(i<30)
            m_axis_tready <= 1'b1;
        else
            m_axis_tready <= 1'b0;
    end




    axis_select   #(.DATA_WIDTH(8),.KEEP_WIDTH(1))
        u_axis_select(
            .axis_aclk               ( axis_aclk                        ),
            .rst_n                   ( rst_n                            ),
            .s0_axis_tdata           ( axis0_tdata   [8-1:0] ),
            .s0_axis_tkeep           ( axis0_tkeep   [1-1:0] ),
            .s0_axis_tlast           ( axis0_tlast                    ),
            .s0_axis_tvalid          ( axis0_tvalid                   ),
            .s1_axis_tdata           ( axis1_tdata   [8-1:0] ),
            .s1_axis_tkeep           ( axis1_tkeep   [1-1:0] ),
            .s1_axis_tlast           ( axis1_tlast                    ),
            .s1_axis_tvalid          ( axis1_tvalid                   ),
            .m0_axis_tready          ( m_axis_tready                   ),

            .s0_axis_tready          ( axis0_tready                   ),
            .s1_axis_tready          ( axis1_tready                   ),
            .m0_axis_tdata           ( m_axis_tdata   [8-1:0] ),
            .m0_axis_tkeep           ( m_axis_tkeep   [1-1:0] ),
            .m0_axis_tlast           ( m_axis_tlast                    ),
            .m0_axis_tvalid          ( m_axis_tvalid                   )
);



endmodule

`endif

        
        
        
