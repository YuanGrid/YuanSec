`resetall
`timescale 1ns / 1ps
`default_nettype none

module axil_master_simple #(
    parameter DATA_WIDTH = 32,
    parameter ADDR_WIDTH = 32 
) (
    input wire                      ACLK,
    input wire                      ARESETn,
    
    input wire                      start,  // start one transit
    input wire                      rw,     // 0 : Write  1 : Read
    input wire [ADDR_WIDTH-1:0]     addr,   
    input wire [DATA_WIDTH-1:0]     wdata,  
    output reg [DATA_WIDTH-1:0]     rdata,  
    output reg                      done,   
    output reg [1:0]                error,  // 00=OK, 01=SLVERR, 10=DECERR
    
    output reg [ADDR_WIDTH-1:0]     M_AXI_AWADDR,
    output reg                      M_AXI_AWVALID,
    input wire                      M_AXI_AWREADY,
    
    output reg [DATA_WIDTH-1:0]     M_AXI_WDATA,
    output reg [(DATA_WIDTH/8)-1:0] M_AXI_WSTRB,
    output reg                      M_AXI_WVALID,
    input wire                      M_AXI_WREADY,
    
    input wire [1:0]                M_AXI_BRESP,
    input wire                      M_AXI_BVALID,
    output reg                      M_AXI_BREADY,
    
    output reg [ADDR_WIDTH-1:0]     M_AXI_ARADDR,
    output reg                      M_AXI_ARVALID,
    input wire                      M_AXI_ARREADY,
    
    input wire [DATA_WIDTH-1:0]     M_AXI_RDATA,
    input wire [1:0]                M_AXI_RRESP,
    input wire                      M_AXI_RVALID,
    output reg                      M_AXI_RREADY
);

localparam [2:0] 
    IDLE      = 3'b000,
    WRITE     = 3'b001,  
    WRITE_B   = 3'b010,
    READ_AR   = 3'b011,
    READ_R    = 3'b100;

reg [2:0] current_state, next_state;

always @(posedge ACLK or negedge ARESETn) begin
    if (!ARESETn) begin
        current_state <= IDLE;
    end else begin
        current_state <= next_state;
    end
end

always @(*) begin
    next_state = current_state;
    case (current_state)
        IDLE: begin
            if (start) begin
                next_state = rw ? READ_AR : WRITE;
            end
        end
        
        WRITE: begin
            if ((M_AXI_AWREADY || !M_AXI_AWVALID) && 
                (M_AXI_WREADY  || !M_AXI_WVALID)) begin
                next_state = WRITE_B;
            end
        end
        
        WRITE_B: begin
            if (M_AXI_BVALID) begin
                next_state = IDLE;
            end
        end
        
        READ_AR: begin
            if (M_AXI_ARREADY) begin
                next_state = READ_R;
            end
        end
        
        READ_R: begin
            if (M_AXI_RVALID) begin
                next_state = IDLE;
            end
        end
        
        default: next_state = IDLE;
    endcase
end

always @(posedge ACLK or negedge ARESETn) begin
    if (!ARESETn) begin
        M_AXI_AWADDR  <= {ADDR_WIDTH{1'b0}};
        M_AXI_AWVALID <= 1'b0;
    end else begin
        if (M_AXI_AWREADY && M_AXI_AWVALID) begin
            M_AXI_AWVALID <= 1'b0;  
        end else if (current_state == IDLE && start && !rw) begin
            M_AXI_AWADDR  <= addr;
            M_AXI_AWVALID <= 1'b1; 
        end
    end
end

always @(posedge ACLK or negedge ARESETn) begin
    if (!ARESETn) begin
        M_AXI_WDATA   <= {DATA_WIDTH{1'b0}};
        M_AXI_WSTRB   <= {(DATA_WIDTH/8){1'b0}};
        M_AXI_WVALID  <= 1'b0;
    end else begin
        if (M_AXI_WREADY && M_AXI_WVALID) begin
            M_AXI_WVALID <= 1'b0;
        end else if (current_state == IDLE && start && !rw) begin
            M_AXI_WDATA   <= wdata;
            M_AXI_WSTRB   <= {(DATA_WIDTH/8){1'b1}};
            M_AXI_WVALID  <= 1'b1;
        end
    end
end

always @(posedge ACLK or negedge ARESETn) begin
    if (!ARESETn) begin
        M_AXI_ARADDR  <= {ADDR_WIDTH{1'b0}};
        M_AXI_ARVALID <= 1'b0;
    end else begin
        if (M_AXI_ARREADY && M_AXI_ARVALID) begin
            M_AXI_ARVALID <= 1'b0;
        end else if (current_state == IDLE && start && rw) begin
            M_AXI_ARADDR  <= addr;
            M_AXI_ARVALID <= 1'b1;
        end
    end
end

always @(posedge ACLK or negedge ARESETn) begin
    if (!ARESETn) begin
        M_AXI_BREADY  <= 1'b0;
        M_AXI_RREADY  <= 1'b0;
        done          <= 1'b0;
        error         <= 2'b00;
        rdata         <= {DATA_WIDTH{1'b0}};
    end else begin
        done <= 1'b0;
        
        case (current_state)
            IDLE: begin
                M_AXI_BREADY <= 1'b0;
                M_AXI_RREADY <= 1'b0;
            end
            
            WRITE: begin
                if ((M_AXI_AWREADY || !M_AXI_AWVALID) && 
                    (M_AXI_WREADY  || !M_AXI_WVALID)) begin
                    M_AXI_BREADY <= 1'b1;
                end
            end
            
            WRITE_B: begin
                if (M_AXI_BVALID) begin
                    M_AXI_BREADY <= 1'b0;
                    done         <= 1'b1;
                    error        <= (M_AXI_BRESP == 2'b00) ? 2'b00 : 
                                    (M_AXI_BRESP == 2'b10) ? 2'b10 : 2'b01;
                end
            end
            
            READ_AR: begin
                if (M_AXI_ARREADY) begin
                    M_AXI_RREADY <= 1'b1;
                end
            end
            
            READ_R: begin
                if (M_AXI_RVALID) begin
                    M_AXI_RREADY <= 1'b0;
                    rdata        <= M_AXI_RDATA;
                    done         <= 1'b1;
                    error        <= (M_AXI_RRESP == 2'b00) ? 2'b00 : 
                                   (M_AXI_RRESP == 2'b10) ? 2'b10 : 2'b01;
                end
            end
        endcase
    end
end

endmodule
`resetall