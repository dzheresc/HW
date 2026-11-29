// Register bus (req strobe, ack some cycles later) to an AXI4-Lite master, for an HLS
// s_axilite slave. One transfer at a time: req must not come again before ack (the PCIe
// targets wait for ack on reads and writes). A slave that never answers is cut off after
// 255 cycles (ack with rdata 0xDEADBEEF) so the PCIe completion is not lost.
`default_nettype none
module bus2axil #(
    parameter AW = 10
) (
    input  wire          clk, rst,
    input  wire          req, we,
    input  wire [AW-1:0] addr,         // byte address inside the slave
    input  wire [31:0]   wdata,
    output reg           ack = 1'b0,
    output reg  [31:0]   rdata = 32'd0,

    output reg  [AW-1:0] awaddr = 0,  output reg awvalid = 1'b0,  input wire awready,
    output reg  [31:0]   wdata_o = 0, output reg wvalid = 1'b0,   input wire wready,
    output wire [3:0]    wstrb,
    input  wire [1:0]    bresp,       input wire bvalid,          output reg bready = 1'b0,
    output reg  [AW-1:0] araddr = 0,  output reg arvalid = 1'b0,  input wire arready,
    input  wire [31:0]   rdata_i,     input wire [1:0] rresp,
    input  wire          rvalid,      output reg rready = 1'b0
);
    assign wstrb = 4'hF;
    localparam S_IDLE = 2'd0, S_W = 2'd1, S_R = 2'd2;
    reg [1:0] st = S_IDLE;
    reg [7:0] to = 8'd0;
    always @(posedge clk) begin
        ack <= 1'b0;
        if (rst) begin
            st <= S_IDLE;  awvalid <= 1'b0;  wvalid <= 1'b0;  bready <= 1'b0;
            arvalid <= 1'b0;  rready <= 1'b0;
        end else case (st)
            S_IDLE: if (req) begin
                to <= 8'd0;
                if (we) begin
                    awaddr <= addr;  wdata_o <= wdata;  awvalid <= 1'b1;  wvalid <= 1'b1;  bready <= 1'b1;
                    st <= S_W;
                end else begin
                    araddr <= addr;  arvalid <= 1'b1;  rready <= 1'b1;
                    st <= S_R;
                end
            end
            S_W: begin
                to <= to + 8'd1;
                if (awready) awvalid <= 1'b0;
                if (wready)  wvalid  <= 1'b0;
                if (bvalid || &to) begin
                    awvalid <= 1'b0;  wvalid <= 1'b0;  bready <= 1'b0;  ack <= 1'b1;  st <= S_IDLE;
                end
            end
            S_R: begin
                to <= to + 8'd1;
                if (arready) arvalid <= 1'b0;
                if (rvalid || &to) begin
                    arvalid <= 1'b0;  rready <= 1'b0;  ack <= 1'b1;  st <= S_IDLE;
                    rdata <= rvalid ? rdata_i : 32'hDEADBEEF;
                end
            end
            default: st <= S_IDLE;
        endcase
    end
endmodule
`default_nettype wire
