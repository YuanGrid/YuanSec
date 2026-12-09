`resetall
`timescale 1ns / 100ps
`default_nettype none

module bram_tdp_512x64(
    input wire clk,
    input wire          wea,
    input wire  [5:0]   addra,
    input wire  [511:0] da,
    output wire [511:0] qa,
    
    input wire          web,
    input wire [5:0]    addrb,
    input wire [511:0]  db,
    output wire [511:0] qb
    
);  



    (* ram_style="block" *)reg [511:0] mem[0:63];
    always@(posedge clk)
    begin
        if(wea)
            mem[addra] <= da;
    end
    
    reg [5:0] addra_reg;
    always@(posedge clk)
        addra_reg <= addra;

    assign qa = mem[addra_reg];

    
    always@(posedge clk)
    begin
        if(web)
            mem[addrb] <= db;
    end
    
    reg [5:0] addrb_reg;
    always@(posedge clk)
        addrb_reg <= addrb;

    assign qb = mem[addrb_reg];
endmodule
`resetall

