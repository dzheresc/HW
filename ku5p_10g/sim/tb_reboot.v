// fpga_reboot with a behavioural ICAPE3 stub: checks the BOOTSTS read sequence, the readback
// (bit swap, latency, first nonzero word), the IPROG word sequence for the three reboot
// targets, that a reboot requested before the read finishes waits for it, and that RDWRB only
// changes while CSIB is high.
`timescale 1ns/1ps
`include "mb_layout.vh"
module ICAPE3 #(parameter ICAP_AUTO_SWITCH = "DISABLE", parameter SIM_CFG_FILE_NAME = "NONE") (
  output reg AVAIL = 1'b0, output reg [31:0] O = 32'd0, output PRDONE, output PRERROR,
  input CLK, input CSIB, input [31:0] I, input RDWRB);
  localparam [31:0] BOOTSTS = 32'h1234_5681;   // distinct bytes, to catch swap errors
  function [31:0] bswap(input [31:0] w); integer b, i; begin
    for (b = 0; b < 4; b = b + 1) for (i = 0; i < 8; i = i + 1) bswap[8*b+i] = w[8*b+7-i]; end endfunction
  reg [31:0] got [0:31], raw [0:31]; integer n = 0, rdc = 0, viol = 0;
  initial #1000 AVAIL = 1'b1;
  always @(posedge CLK) begin
    if (!CSIB && !RDWRB) begin got[n] = bswap(I); raw[n] = I; n = n + 1; end
    // read: data on the 3rd read cycle only (the DUT must not assume a fixed latency)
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
  reg [2:0] go = 3'b000;
  always #2 clk = ~clk;
  always #10 iclk = ~iclk;
  wire [31:0] bs0, bs1, bs2, bi0, bi1, bi2;
  // the layout as top.v uses it: BOOT and GOLD -> MB_GOLDEN_ADDR, UPDT -> MB_UPDATE_ADDR
  localparam [31:0] UA = `MB_UPDATE_ADDR, GA = `MB_GOLDEN_ADDR;
  fpga_reboot #(.FAMILY("USP"), .WBSTAR(GA), .WBSTAR_UPDATE(UA), .WBSTAR_GOLDEN(GA)) d0 (
    .clk(clk), .go(go[0]), .sel(2'd0), .icap_clk(iclk), .busy(), .bootsts(bs0), .bootsts_info(bi0));
  fpga_reboot #(.FAMILY("USP"), .WBSTAR(GA), .WBSTAR_UPDATE(UA), .WBSTAR_GOLDEN(GA)) d1 (
    .clk(clk), .go(go[1]), .sel(2'd1), .icap_clk(iclk), .busy(), .bootsts(bs1), .bootsts_info(bi1));
  fpga_reboot #(.FAMILY("USP"), .WBSTAR(GA), .WBSTAR_UPDATE(UA), .WBSTAR_GOLDEN(GA)) d2 (
    .clk(clk), .go(go[2]), .sel(2'd2), .icap_clk(iclk), .busy(), .bootsts(bs2), .bootsts_info(bi2));

  reg [31:0] want [0:21]; integer k, err = 0;
  // the ICAP data word for WBSTAR, computed: every byte bit-reversed (UG570), not copied by hand
  function [31:0] icap_word(input [31:0] w); integer b, i; begin
    for (b = 0; b < 4; b = b + 1) for (i = 0; i < 8; i = i + 1) icap_word[8*b+i] = w[8*b+7-i]; end endfunction
  task check(input integer which, input [31:0] wb, input [31:0] n, input integer viol, input [31:0] bs,
             input [31:0] bi); begin
    want[14+4] = wb;
    if (n != 22) begin $display("FAIL d%0d: %0d words written, want 22", which, n); err = err + 1; end
    if (viol != 0) begin $display("FAIL d%0d: RDWRB changed with CSIB low (%0d)", which, viol); err = err + 1; end
    if (bs !== 32'h1234_5681) begin $display("FAIL d%0d: BOOTSTS %08x", which, bs); err = err + 1; end
    if (bi[31] !== 1'b1 || bi[30] !== 1'b0 || bi[15:8] != 8'd1) begin
      $display("FAIL d%0d: BOOTINFO %08x", which, bi); err = err + 1; end
  end endtask
  initial begin
    // BOOTSTS read (10), DESYNC (4), IPROG (8, unchanged from the original reboot)
    want[0]=32'hFFFFFFFF; want[1]=32'h000000BB; want[2]=32'h11220044; want[3]=32'hFFFFFFFF;
    want[4]=32'hAA995566; want[5]=32'h20000000; want[6]=32'h20000000; want[7]=32'h2802C001;
    want[8]=32'h20000000; want[9]=32'h20000000;
    want[10]=32'h30008001; want[11]=32'h0000000D; want[12]=32'h20000000; want[13]=32'h20000000;
    want[14]=32'hFFFFFFFF; want[15]=32'hAA995566; want[16]=32'h20000000; want[17]=32'h30020001;
    want[18]=32'h0; want[19]=32'h30008001; want[20]=32'h0000000F; want[21]=32'h20000000;
    // d2 asks before the ICAP is available: it must still read BOOTSTS first
    #100; @(posedge clk) go[2] <= 1; @(posedge clk) go[2] <= 0;
    #4000;
    @(posedge clk) go[1:0] <= 2'b11; @(posedge clk) go[1:0] <= 2'b00;
    #3000;
    $display("BOOTSTS %08x BOOTINFO %08x", bs0, bi0);
    if (UA !== 32'h0068_0000) $display("note: MB_UPDATE_ADDR is %08x (layout changed)", UA);
    if (d1.g_usp.icap.raw[18] !== icap_word(UA)) begin
      $display("FAIL d1: UPDT ICAP word %08x, want bit-swapped %08x = %08x", d1.g_usp.icap.raw[18], UA, icap_word(UA));
      err = err + 1; end
    else $display("ok   UPDT ICAP word %08x = bit-swapped MB_UPDATE_ADDR %08x", d1.g_usp.icap.raw[18], UA);
    check(0, GA, d0.g_usp.icap.n, d0.g_usp.icap.viol, bs0, bi0);
    for (k = 0; k < 22; k = k + 1) if (d0.g_usp.icap.got[k] !== want[k]) begin
      $display("FAIL d0 word %0d: %08x want %08x", k, d0.g_usp.icap.got[k], want[k]); err = err + 1; end
    check(1, UA, d1.g_usp.icap.n, d1.g_usp.icap.viol, bs1, bi1);
    for (k = 0; k < 22; k = k + 1) if (d1.g_usp.icap.got[k] !== want[k]) begin
      $display("FAIL d1 word %0d: %08x want %08x", k, d1.g_usp.icap.got[k], want[k]); err = err + 1; end
    check(2, GA, d2.g_usp.icap.n, d2.g_usp.icap.viol, bs2, bi2);
    for (k = 0; k < 22; k = k + 1) if (d2.g_usp.icap.got[k] !== want[k]) begin
      $display("FAIL d2 word %0d: %08x want %08x", k, d2.g_usp.icap.got[k], want[k]); err = err + 1; end
    if (!err) $display("PASS reboot: BOOTSTS read + BOOT/UPDT/GOLD IPROG sequences (22 words each)");
    $finish;
  end
endmodule
