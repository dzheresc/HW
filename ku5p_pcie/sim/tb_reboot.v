// fpga_reboot with a behavioural ICAPE3 stub (AVAIL driven by the TB). PR #35 review: REBOOT must
// not depend on the BOOTSTS read. Six DUTs:
//   d0  BOOT with AVAIL stuck low and no read: exactly the v3 IPROG sequence (8 words, WBSTAR 0)
//   d1  UPDT: the 8 words with WBSTAR = MB_UPDATE_ADDR; the ICAP data word is asserted as the computed
//       bit swap of MB_UPDATE_ADDR
//   d2  a read with AVAIL stuck low: times out (BOOTINFO[29]), nothing written; then GOLD: 8 words
//   d3  a normal read: the 14-word read/DESYNC sequence, BOOTSTS = the stub's value (bit swap, latency),
//       BOOTINFO done / 1 read; then BOOT: the v3 8 words
//   d4  REBOOT while the read is in its read window (S_RD): the read completes (14 words, BOOTSTS valid,
//       not aborted), then the v3 8 words (PR #35 review: no abort once the read command is out)
//   d5  REBOOT while the read's sync words go out, before the read command: aborted (BOOTINFO[28]),
//       DESYNC + 2 NOOPs, then the v3 8 words
//   d6  REBOOT right after the read command was loaded: the read completes, then the v3 8 words
// Every DUT: RDWRB never changes while CSIB is low.
`timescale 1ns/1ps
`include "mb_layout.vh"
module ICAPE3 #(parameter ICAP_AUTO_SWITCH = "DISABLE", parameter SIM_CFG_FILE_NAME = "NONE") (
  output reg AVAIL = 1'b0, output reg [31:0] O = 32'd0, output PRDONE, output PRERROR,
  input CLK, input CSIB, input [31:0] I, input RDWRB);
  localparam [31:0] BOOTSTS = 32'h1234_5681;
  function [31:0] bswap(input [31:0] w); integer b, i; begin
    for (b = 0; b < 4; b = b + 1) for (i = 0; i < 8; i = i + 1) bswap[8*b+i] = w[8*b+7-i]; end endfunction
  reg [31:0] got [0:63], raw [0:63]; integer n = 0, rdc = 0, viol = 0;
  always @(posedge CLK) begin
    if (!CSIB && !RDWRB) begin got[n] = bswap(I); raw[n] = I; n = n + 1; end
    if (!CSIB && RDWRB) begin rdc = rdc + 1; O <= (rdc == 3) ? bswap(BOOTSTS) : 32'd0; end
    else O <= 32'd0;
  end
  reg rdwrb_q = 1'b0;
  always @(posedge CLK) begin
    if (RDWRB !== rdwrb_q && !CSIB) viol = viol + 1;
    rdwrb_q <= RDWRB;
  end
endmodule

module tb_reboot;
  reg clk = 0, iclk = 0;
  always #2 clk = ~clk;
  always #10 iclk = ~iclk;
  localparam [31:0] UA = `MB_UPDATE_ADDR, GA = `MB_GOLDEN_ADDR;
  reg  [6:0] go = 0, rd = 0;
  wire [31:0] bs [0:6], bi [0:6];
  genvar g;
  generate for (g = 0; g < 7; g = g + 1) begin : d
    fpga_reboot #(.FAMILY("USP"), .WBSTAR(GA), .WBSTAR_UPDATE(UA), .WBSTAR_GOLDEN(GA), .AV_TIMEOUT(64)) dut (
      .clk(clk), .go(go[g]), .sel(g == 1 ? 2'd1 : g == 2 ? 2'd2 : 2'd0), .rd_go(rd[g]), .icap_clk(iclk),
      .busy(), .bootsts(bs[g]), .bootsts_info(bi[g]));
  end endgenerate

  function [31:0] icap_word(input [31:0] w); integer b, i; begin
    for (b = 0; b < 4; b = b + 1) for (i = 0; i < 8; i = i + 1) icap_word[8*b+i] = w[8*b+7-i]; end endfunction
  reg [31:0] v3 [0:7], rdq [0:13];
  integer err = 0, k;
  task pulse_go(input integer i); begin @(posedge clk) go[i] <= 1; @(posedge clk) go[i] <= 0; end endtask
  task pulse_rd(input integer i); begin @(posedge clk) rd[i] <= 1; @(posedge clk) rd[i] <= 0; end endtask
  // the last 8 words of instance i must be the v3 sequence with WBSTAR w, starting at word `at`
  task chk_prog(input integer i, input integer n, input integer at, input [31:0] w);
    integer j; reg [31:0] gotw;
    begin
      if (n != at + 8) begin $display("FAIL d%0d: %0d words, want %0d", i, n, at + 8); err = err + 1; end
      for (j = 0; j < 8; j = j + 1) begin
        case (i) 0: gotw = d[0].dut.g_usp.icap.got[at+j]; 1: gotw = d[1].dut.g_usp.icap.got[at+j];
                 2: gotw = d[2].dut.g_usp.icap.got[at+j]; 3: gotw = d[3].dut.g_usp.icap.got[at+j];
                 4: gotw = d[4].dut.g_usp.icap.got[at+j]; 5: gotw = d[5].dut.g_usp.icap.got[at+j];
                 default: gotw = d[6].dut.g_usp.icap.got[at+j]; endcase
        if (gotw !== ((j == 4) ? w : v3[j])) begin
          $display("FAIL d%0d IPROG word %0d: %08x want %08x", i, j, gotw, (j == 4) ? w : v3[j]); err = err + 1; end
      end
    end
  endtask
  task chk_desync(input integer i, input integer at);
    integer j; reg [31:0] gotw;
    begin
      for (j = 0; j < 4; j = j + 1) begin
        case (i) 4: gotw = d[4].dut.g_usp.icap.got[at+j]; 5: gotw = d[5].dut.g_usp.icap.got[at+j]; default: gotw = d[6].dut.g_usp.icap.got[at+j]; endcase
        if (gotw !== rdq[10+j]) begin $display("FAIL d%0d DESYNC word %0d: %08x", i, j, gotw); err = err + 1; end
      end
    end
  endtask
  integer n4, n5;
  initial begin
    v3[0]=32'hFFFFFFFF; v3[1]=32'hAA995566; v3[2]=32'h20000000; v3[3]=32'h30020001;
    v3[4]=32'h0;        v3[5]=32'h30008001; v3[6]=32'h0000000F; v3[7]=32'h20000000;
    rdq[0]=32'hFFFFFFFF; rdq[1]=32'h000000BB; rdq[2]=32'h11220044; rdq[3]=32'hFFFFFFFF; rdq[4]=32'hAA995566;
    rdq[5]=32'h20000000; rdq[6]=32'h20000000; rdq[7]=32'h2802C001; rdq[8]=32'h20000000; rdq[9]=32'h20000000;
    rdq[10]=32'h30008001; rdq[11]=32'h0000000D; rdq[12]=32'h20000000; rdq[13]=32'h20000000;
    #100;
    d[1].dut.g_usp.icap.AVAIL = 1; d[3].dut.g_usp.icap.AVAIL = 1;
    d[4].dut.g_usp.icap.AVAIL = 1; d[5].dut.g_usp.icap.AVAIL = 1;
    // d0: BOOT, AVAIL low, no read
    pulse_go(0);
    // d1: UPDT
    pulse_go(1);
    // d2: read with AVAIL stuck low -> timeout; then GOLD
    pulse_rd(2);
    #3000;
    if (!bi[2][29] || d[2].dut.g_usp.icap.n != 0) begin
      $display("FAIL d2: no AVAIL timeout (info %08x, %0d words)", bi[2], d[2].dut.g_usp.icap.n); err = err + 1; end
    pulse_go(2);
    // d3: normal read, then BOOT
    pulse_rd(3);
    #2000;
    if (bs[3] !== 32'h1234_5681 || !bi[3][31] || bi[3][27:16] != 12'd1 || bi[3][28] || bi[3][29]) begin
      $display("FAIL d3: BOOTSTS %08x info %08x", bs[3], bi[3]); err = err + 1; end
    for (k = 0; k < 14; k = k + 1) if (d[3].dut.g_usp.icap.got[k] !== rdq[k]) begin
      $display("FAIL d3 read word %0d: %08x want %08x", k, d[3].dut.g_usp.icap.got[k], rdq[k]); err = err + 1; end
    pulse_go(3);
    // d4: REBOOT during the read window
    pulse_rd(4);
    wait (d[4].dut.st == 4'd4 && d[4].dut.n == 8'd5);
    @(posedge clk) go[4] <= 1; @(posedge clk) go[4] <= 0;
    // d5: REBOOT while the sync words go out (before the read command)
    pulse_rd(5);
    wait (d[5].dut.st == 4'd2 && d[5].dut.n == 8'd3);
    @(posedge clk) go[5] <= 1; @(posedge clk) go[5] <= 0;
    // d6: REBOOT right after the read command was loaded
    d[6].dut.g_usp.icap.AVAIL = 1;
    pulse_rd(6);
    wait (d[6].dut.st == 4'd2 && d[6].dut.n == 8'd8);
    @(posedge clk) go[6] <= 1; @(posedge clk) go[6] <= 0;
    #3000;

    chk_prog(0, d[0].dut.g_usp.icap.n, 0, GA);
    chk_prog(1, d[1].dut.g_usp.icap.n, 0, UA);
    if (d[1].dut.g_usp.icap.raw[4] !== icap_word(UA)) begin
      $display("FAIL d1: UPDT ICAP word %08x, want bit-swapped %08x = %08x", d[1].dut.g_usp.icap.raw[4], UA, icap_word(UA));
      err = err + 1; end
    chk_prog(2, d[2].dut.g_usp.icap.n, 0, GA);
    chk_prog(3, d[3].dut.g_usp.icap.n, 14, GA);
    // d4: the whole read (14 words), then IPROG (8)
    n4 = d[4].dut.g_usp.icap.n;
    for (k = 0; k < 14; k = k + 1) if (d[4].dut.g_usp.icap.got[k] !== rdq[k]) begin
      $display("FAIL d4 read word %0d: %08x", k, d[4].dut.g_usp.icap.got[k]); err = err + 1; end
    chk_prog(4, n4, 14, GA);
    if (bi[4][28] || bs[4] !== 32'h1234_5681) begin $display("FAIL d4: read not completed (BOOTSTS %08x info %08x)", bs[4], bi[4]); err = err + 1; end
    // d6: the same
    for (k = 0; k < 14; k = k + 1) if (d[6].dut.g_usp.icap.got[k] !== rdq[k]) begin
      $display("FAIL d6 read word %0d: %08x", k, d[6].dut.g_usp.icap.got[k]); err = err + 1; end
    chk_prog(6, d[6].dut.g_usp.icap.n, 14, GA);
    if (bi[6][28]) begin $display("FAIL d6: marked aborted (info %08x)", bi[6]); err = err + 1; end
    // d5: a partial read command, then DESYNC (4), then IPROG (8)
    n5 = d[5].dut.g_usp.icap.n;
    chk_desync(5, n5 - 12);  chk_prog(5, n5, n5 - 8, GA);
    if (n5 - 12 >= 8) begin $display("FAIL d5: the read command went out (%0d words)", n5); err = err + 1; end
    for (k = 0; k < n5 - 12; k = k + 1) if (d[5].dut.g_usp.icap.got[k] === 32'h2802C001) begin
      $display("FAIL d5: read command sent before the abort"); err = err + 1; end
    if (!bi[5][28]) begin $display("FAIL d5: not marked aborted (info %08x)", bi[5]); err = err + 1; end
    for (k = 0; k < 7; k = k + 1) begin
      case (k) 0: n4 = d[0].dut.g_usp.icap.viol; 1: n4 = d[1].dut.g_usp.icap.viol; 2: n4 = d[2].dut.g_usp.icap.viol;
               3: n4 = d[3].dut.g_usp.icap.viol; 4: n4 = d[4].dut.g_usp.icap.viol; 5: n4 = d[5].dut.g_usp.icap.viol;
               default: n4 = d[6].dut.g_usp.icap.viol; endcase
      if (n4 != 0) begin $display("FAIL d%0d: RDWRB changed with CSIB low (%0d)", k, n4); err = err + 1; end
    end
    if (!err) $display("PASS reboot: v3 IPROG without any read, UPDT/GOLD words, AVAIL timeout, read, reboot mid-read completes the read, abort only before the read command");
    $finish;
  end
  initial begin #100000; $display("FAIL timeout"); $finish; end
endmodule
