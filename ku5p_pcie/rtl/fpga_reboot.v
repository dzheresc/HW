// Reboot the FPGA from its configuration flash (IPROG through the ICAP), and read the
// configuration BOOTSTS register once after start-up (UltraScale+ only).
//
// FAMILY = "USP" uses ICAPE3 (UltraScale+), "7S" uses ICAPE2 (7 Series, no BOOTSTS read).
// icap_clk: any free-running clock within the ICAP limit (UG570/UG470), e.g.
// STARTUPE2/E3 CFGMCLK (~65 / ~50 MHz) through a BUFG.
//
// Reboot (a one-cycle `go` pulse in the clk domain, `sel` picks the start address):
//   sel 0: WBSTAR        (boot address 0 by default: the normal power-on path)
//   sel 1: WBSTAR_UPDATE (MultiBoot update slot)
//   sel 2: WBSTAR_GOLDEN (golden image)
// Sequence (UG570 "IPROG Using ICAPE3", UG470 "IPROG Reconfiguration"):
//   FFFFFFFF dummy, AA995566 sync, 20000000 NOOP,
//   30020001 write WBSTAR, <start address>,
//   30008001 write CMD, 0000000F IPROG, 20000000 NOOP
// The WBSTAR values are written as given: the caller encodes them the way Vivado's
// BITSTREAM.CONFIG.NEXT_CONFIG_ADDR does (see the README, MultiBoot).
//
// BOOTSTS read (USP, once, when the ICAP reports AVAIL after configuration):
//   write FFFFFFFF, 000000BB, 11220044 (bus width words: Xilinx's ICAPE3 simulation model needs them,
//   UG570 lists them; harmless on the device), FFFFFFFF, AA995566, 20000000, 20000000,
//   2802C001 (type 1 read, BOOTSTS = reg 0x16, 1 word), 20000000, 20000000;
//   CSIB high, RDWRB high; CSIB low for RD_CYC cycles: the first nonzero word on O is BOOTSTS;
//   CSIB high, RDWRB low; write 30008001, 0000000D (DESYNC), 20000000, 20000000.
// bootsts / bootsts_info are static once bootsts_done is set (they cross into the clk domain
// as quasi-static values behind the synchronised done flag).
// bootsts_info: [31] done, [30] no nonzero word seen, [15:8] number of nonzero words, [7:0] cycle of the first.
// A reboot request waits for the BOOTSTS read to finish.
// ICAP data is bit-swapped within each byte, in both directions.
`default_nettype none
module fpga_reboot #(
  parameter FAMILY = "USP",
  parameter [31:0] WBSTAR        = 32'h0000_0000,
  parameter [31:0] WBSTAR_UPDATE = 32'h0000_0000,
  parameter [31:0] WBSTAR_GOLDEN = 32'h0000_0000,
  parameter integer RD_CYC = 16,
  parameter [4:0]  RD_REG = 5'h16     // register read at start-up: BOOTSTS (0x0C IDCODE for tests)
) (
  input  wire        clk,
  input  wire        go,
  input  wire [1:0]  sel,
  input  wire        icap_clk,
  output wire        busy,          // clk domain: reboot requested (the device goes away)
  output reg  [31:0] bootsts = 32'd0,       // clk domain, valid when bootsts_info[31]
  output reg  [31:0] bootsts_info = 32'd0
);
  // clk -> icap_clk: toggle synchronizer, sticky (a reboot is never undone); sel is
  // captured with the request and never changes afterwards
  reg       req = 1'b0;
  reg [1:0] req_sel = 2'd0;
  always @(posedge clk) if (go && !req) begin req <= 1'b1; req_sel <= sel; end
  assign busy = req;
  (* ASYNC_REG = "TRUE" *) reg [2:0] req_s = 3'b000;
  always @(posedge icap_clk) req_s <= {req_s[1:0], req};

  function [31:0] bswap(input [31:0] w);
    integer b, i;
    begin
      for (b = 0; b < 4; b = b + 1)
        for (i = 0; i < 8; i = i + 1)
          bswap[8 * b + i] = w[8 * b + 7 - i];
    end
  endfunction

  wire [31:0] icap_o;
  wire        icap_avail;
  wire [31:0] wb = (req_sel == 2'd1) ? WBSTAR_UPDATE : (req_sel == 2'd2) ? WBSTAR_GOLDEN : WBSTAR;

  // ---------------- sequencer (icap_clk) ----------------
  localparam S_WAIT = 3'd0, S_RDCMD = 3'd1, S_RDSW = 3'd2, S_RD = 3'd3, S_RDEND = 3'd4,
             S_IDLE = 3'd5, S_PROG = 3'd6, S_DONE = 3'd7;
  reg [2:0]  st = (FAMILY == "USP") ? S_WAIT : S_IDLE;
  reg [7:0]  n = 8'd0;
  reg        csib = 1'b1, rdwrb = 1'b0;
  reg [31:0] data = 32'hFFFF_FFFF;
  reg [31:0] bs = 32'd0;
  reg [7:0]  bs_first = 8'd0, bs_cnt = 8'd0;
  reg        bs_done = 1'b0;

  reg [31:0] rd_word;   // register read command words (0..9), then DESYNC (10..13)
  always @* begin
    case (n[3:0])
      4'd0: rd_word = 32'hFFFF_FFFF;
      4'd1: rd_word = 32'h0000_00BB;   // bus width sync
      4'd2: rd_word = 32'h1122_0044;   // bus width detect
      4'd3: rd_word = 32'hFFFF_FFFF;
      4'd4: rd_word = 32'hAA99_5566;
      4'd7: rd_word = 32'h2800_0001 | ({27'd0, RD_REG} << 13);   // type 1 read, 1 word
      4'd10: rd_word = 32'h3000_8001;
      4'd11: rd_word = 32'h0000_000D;
      default: rd_word = 32'h2000_0000;
    endcase
  end
  reg [31:0] pg_word;   // IPROG words 0..7
  always @* begin
    case (n[3:0])
      4'd0: pg_word = 32'hFFFF_FFFF;
      4'd1: pg_word = 32'hAA99_5566;
      4'd2: pg_word = 32'h2000_0000;
      4'd3: pg_word = 32'h3002_0001;
      4'd4: pg_word = wb;
      4'd5: pg_word = 32'h3000_8001;
      4'd6: pg_word = 32'h0000_000F;
      default: pg_word = 32'h2000_0000;
    endcase
  end

  always @(posedge icap_clk) begin
    case (st)
      S_WAIT: if (icap_avail) begin st <= S_RDCMD; n <= 8'd0; end
      S_RDCMD: begin                       // 10 command words with CSIB low, then CSIB high
        csib <= (n == 8'd10);
        data <= bswap(rd_word);
        n    <= n + 8'd1;
        if (n == 8'd10) begin st <= S_RDSW; n <= 8'd0; end
      end
      S_RDSW: begin rdwrb <= 1'b1; st <= S_RD; end   // CSIB is high: switch to read
      S_RD: begin
        csib <= (n >= RD_CYC);
        if (!csib && rdwrb && icap_o != 32'd0) begin
          if (bs_cnt == 8'd0) begin bs <= bswap(icap_o); bs_first <= n; end
          bs_cnt <= bs_cnt + 8'd1;
        end
        n <= n + 8'd1;
        if (n == RD_CYC + 1) begin st <= S_RDEND; n <= 8'd10; end
      end
      S_RDEND: begin                       // back to write, then DESYNC + 2 NOOPs (words 10..13)
        if (rdwrb) rdwrb <= 1'b0;
        else begin
          csib <= (n == 8'd14);
          data <= bswap(rd_word);
          n    <= n + 8'd1;
          if (n == 8'd14) begin st <= S_IDLE; bs_done <= 1'b1; end
        end
      end
      S_IDLE: if (req_s[2]) begin st <= S_PROG; n <= 8'd0; end
      S_PROG: begin                        // 8 words with CSIB low, then release
        data <= bswap(pg_word);
        csib <= (n == 8'd8);
        n    <= n + 8'd1;
        if (n == 8'd8) st <= S_DONE;
      end
      default: ;
    endcase
  end

  // icap_clk -> clk: done flag through a synchronizer, the values are static by then
  (* ASYNC_REG = "TRUE" *) reg [1:0] done_s = 2'b00;
  always @(posedge clk) begin
    done_s <= {done_s[0], bs_done};
    if (done_s[1] && !bootsts_info[31]) begin
      bootsts      <= bs;
      bootsts_info <= {1'b1, (bs_cnt == 8'd0), 14'd0, bs_cnt, bs_first};
    end
  end

  generate if (FAMILY == "USP") begin : g_usp
    ICAPE3 #(.ICAP_AUTO_SWITCH("DISABLE"), .SIM_CFG_FILE_NAME("NONE")) icap (
      .AVAIL(icap_avail), .O(icap_o), .PRDONE(), .PRERROR(),
      .CLK(icap_clk), .CSIB(csib), .I(data), .RDWRB(rdwrb));
  end else begin : g_7s
    assign icap_avail = 1'b0;
    ICAPE2 #(.ICAP_WIDTH("X32"), .SIM_CFG_FILE_NAME("NONE")) icap (
      .O(icap_o), .CLK(icap_clk), .CSIB(csib), .I(data), .RDWRB(rdwrb));
  end endgenerate
endmodule
`default_nettype wire
