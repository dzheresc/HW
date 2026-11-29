// Reboot the FPGA from its configuration flash (IPROG through the ICAP), and read the
// configuration BOOTSTS register on demand (UltraScale+ only).
//
// FAMILY = "USP" uses ICAPE3 (UltraScale+), "7S" uses ICAPE2 (7 Series, no BOOTSTS read).
// icap_clk: any free-running clock within the ICAP limit (UG570/UG470), e.g.
// STARTUPE2/E3 CFGMCLK (~65 / ~50 MHz) through a BUFG.
//
// Reboot (a one-cycle `go` pulse in the clk domain, `sel` picks the start address):
//   sel 0: WBSTAR        (boot address 0 by default: the normal power-on path)
//   sel 1: WBSTAR_UPDATE (MultiBoot update slot)
//   sel 2: WBSTAR_GOLDEN (golden image)
// IPROG sequence, unchanged from ku5p_10g v3 (UG570 "IPROG Using ICAPE3"):
//   FFFFFFFF dummy, AA995566 sync, 20000000 NOOP,
//   30020001 write WBSTAR, <start address>,
//   30008001 write CMD, 0000000F IPROG, 20000000 NOOP
// The WBSTAR values are written as given (byte address, RS bits 0, as Vivado writes
// BITSTREAM.CONFIG.NEXT_CONFIG_ADDR).
//
// REBOOT never depends on the BOOTSTS read: from S_IDLE (and while a read only waits for AVAIL,
// or before its first word) a request goes straight to the IPROG sequence. A request that arrives
// while the read's sync words are going out, before the read command (2802C001) is sent, aborts the
// read with DESYNC + 2 NOOPs, then the IPROG sequence. Once the read command is out, the read is
// finished (bounded: under 1 us) and the IPROG sequence follows: aborting a pending readback is not
// a documented UG570 sequence (PR #35 review). Every read state is bounded: the AVAIL wait times out
// after AV_TIMEOUT cycles, the others are fixed-length.
//
// BOOTSTS read (USP, on demand: `rd_go` pulse in the clk domain, e.g. a BAR0 read of BOOTSTS;
// ignored while a read or a reboot is running):
//   wait for AVAIL (timeout -> done with the timeout flag);
//   write FFFFFFFF, 000000BB, 11220044 (bus width words: Xilinx's ICAPE3 simulation model needs
//   them, UG570 lists them; harmless on the device), FFFFFFFF, AA995566, 20000000, 20000000,
//   2802C001 (type 1 read, BOOTSTS = reg 0x16, 1 word), 20000000, 20000000;
//   CSIB high, RDWRB high; CSIB low for RD_CYC cycles: the first nonzero word on O is BOOTSTS;
//   CSIB high, RDWRB low; write 30008001, 0000000D (DESYNC), 20000000, 20000000.
// Results cross into the clk domain with a toggle (values static after it):
//   bootsts       the last BOOTSTS value read
//   bootsts_info  [31] a read has completed  [30] it returned nothing (all zero)  [29] AVAIL timeout
//                 [28] the last read was aborted by a reboot  [27:16] completed reads (wraps)
//                 [15:8] nonzero words seen  [7:0] read cycle of the first one
// ICAP data is bit-swapped within each byte, in both directions.
`default_nettype none
module fpga_reboot #(
  parameter FAMILY = "USP",
  parameter [31:0] WBSTAR        = 32'h0000_0000,
  parameter [31:0] WBSTAR_UPDATE = 32'h0000_0000,
  parameter [31:0] WBSTAR_GOLDEN = 32'h0000_0000,
  parameter integer RD_CYC = 16,
  parameter integer AV_TIMEOUT = 4096,      // icap_clk cycles to wait for AVAIL
  parameter [4:0]  RD_REG = 5'h16            // register read: BOOTSTS (0x0C IDCODE for tests)
) (
  input  wire        clk,
  input  wire        go,
  input  wire [1:0]  sel,
  input  wire        rd_go,                  // clk domain: start a BOOTSTS read
  input  wire        icap_clk,
  output wire        busy,                   // clk domain: reboot requested (the device goes away)
  output reg  [31:0] bootsts = 32'd0,
  output reg  [31:0] bootsts_info = 32'd0
);
  // clk -> icap_clk: reboot request, sticky (a reboot is never undone); sel captured with it
  reg       req = 1'b0;
  reg [1:0] req_sel = 2'd0;
  always @(posedge clk) if (go && !req) begin req <= 1'b1; req_sel <= sel; end
  assign busy = req;
  (* ASYNC_REG = "TRUE" *) reg [2:0] req_s = 3'b000;
  always @(posedge icap_clk) req_s <= {req_s[1:0], req};
  wire rq = req_s[2];
  // clk -> icap_clk: read request, toggle
  reg       rdt = 1'b0;
  always @(posedge clk) if (rd_go) rdt <= ~rdt;
  (* ASYNC_REG = "TRUE" *) reg [2:0] rdt_s = 3'b000;
  always @(posedge icap_clk) rdt_s <= {rdt_s[1:0], rdt};
  wire rd_req = rdt_s[2] ^ rdt_s[1];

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
  localparam S_IDLE = 4'd0, S_WAIT = 4'd1, S_RDCMD = 4'd2, S_RDSW = 4'd3, S_RD = 4'd4, S_RDEND = 4'd5,
             S_PROG = 4'd6, S_DONE = 4'd7;
  reg [3:0]  st = S_IDLE;
  reg [7:0]  n = 8'd0;
  reg [12:0] tmo = 13'd0;
  reg        csib = 1'b1, rdwrb = 1'b0;
  reg [31:0] data = 32'hFFFF_FFFF;
  reg [31:0] bs = 32'd0;
  reg [7:0]  bs_first = 8'd0, bs_cnt = 8'd0;
  reg [11:0] bs_reads = 12'd0;
  reg        bs_to = 1'b0, bs_ab = 1'b0, bs_any = 1'b0;
  reg        bs_tgl = 1'b0;                   // flips when a read ends (done, timeout or abort)
  reg        abort = 1'b0;                    // the read in S_RDEND is being cut short by a reboot

  reg [31:0] rd_word;   // read command words (0..9), then DESYNC (10..13)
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
  reg [31:0] pg_word;   // IPROG words 0..7 (v3)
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
      S_IDLE: begin
        csib <= 1'b1;  rdwrb <= 1'b0;
        if (rq)                              begin st <= S_PROG; n <= 8'd0; end
        else if (rd_req && FAMILY == "USP")  begin st <= S_WAIT; tmo <= 13'd0; end
      end
      S_WAIT: begin                          // nothing sent yet: a reboot goes straight to IPROG
        if (rq) begin st <= S_PROG; n <= 8'd0; end
        else if (icap_avail) begin st <= S_RDCMD; n <= 8'd0; end
        else if (tmo == AV_TIMEOUT) begin
          bs_to <= 1'b1;  bs_ab <= 1'b0;  bs_tgl <= ~bs_tgl;  st <= S_IDLE;
        end else tmo <= tmo + 1'b1;
      end
      S_RDCMD: begin                         // 10 command words with CSIB low, then CSIB high
        // word n is loaded now and sent next cycle: until word 7 (the read command) is loaded, a
        // reboot may still abort (nothing sent yet: straight to IPROG; else DESYNC first)
        if (rq && n == 8'd0) begin
          st <= S_PROG;  n <= 8'd0;
        end else if (rq && n <= 8'd7) begin
          abort <= 1'b1;  st <= S_RDEND;  n <= 8'd10;   // RDWRB is low: DESYNC right away
        end else begin
          csib <= (n == 8'd10);
          data <= bswap(rd_word);
          n    <= n + 8'd1;
          if (n == 8'd10) begin st <= S_RDSW; n <= 8'd0; end
        end
      end
      S_RDSW: begin                          // CSIB is high: switch to read (a reboot waits)
        rdwrb <= 1'b1; st <= S_RD;
      end
      S_RD: begin                            // the read command is out: finish (a reboot waits)
        begin
          csib <= (n >= RD_CYC);
          if (!csib && rdwrb && icap_o != 32'd0) begin
            if (bs_cnt == 8'd0) begin bs <= bswap(icap_o); bs_first <= n; end
            bs_cnt <= bs_cnt + 8'd1;
          end
          n <= n + 8'd1;
          if (n == RD_CYC + 1) begin st <= S_RDEND; n <= 8'd10; end
        end
      end
      S_RDEND: begin                         // RDWRB low (with CSIB high), then DESYNC + 2 NOOPs
        if (rdwrb) begin csib <= 1'b1; rdwrb <= 1'b0; end
        else begin
          csib <= (n == 8'd14);
          data <= bswap(rd_word);
          n    <= n + 8'd1;
          if (n == 8'd14) begin
            bs_reads <= bs_reads + 1'b1;
            bs_to <= 1'b0;  bs_ab <= abort;  bs_any <= ~abort;
            bs_tgl <= ~bs_tgl;
            abort <= 1'b0;
            if (rq) begin st <= S_PROG; n <= 8'd0; end else st <= S_IDLE;
          end
        end
      end
      S_PROG: begin                          // 8 words with CSIB low, then release (v3)
        rdwrb <= 1'b0;
        data <= bswap(pg_word);
        csib <= (n == 8'd8);
        n    <= n + 8'd1;
        if (n == 8'd8) st <= S_DONE;
      end
      default: ;
    endcase
    // a new read starts with fresh counters
    if (st == S_IDLE && !rq && rd_req) begin bs_cnt <= 8'd0; bs_first <= 8'd0; bs <= 32'd0; end
  end

  // icap_clk -> clk: the toggle through a synchronizer, the values are static by then
  (* ASYNC_REG = "TRUE" *) reg [2:0] tg_s = 3'b000;
  always @(posedge clk) begin
    tg_s <= {tg_s[1:0], bs_tgl};
    if (tg_s[2] != tg_s[1]) begin
      bootsts      <= bs;
      bootsts_info <= {bs_any | bootsts_info[31], (bs_cnt == 8'd0), bs_to, bs_ab, bs_reads, bs_cnt, bs_first};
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
