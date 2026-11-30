// fpga_reboot against Xilinx's own ICAPE3 simulation model (unisims_ver: ICAPE3 + SIM_CONFIGE3),
// which models the configuration registers: checks that the start-up register read protocol works
// on the real model (read IDCODE: must return the model's DEVICE_ID), shows what BOOTSTS reads as,
// and that a "UPDT" reboot writes WBSTAR = MB_UPDATE_ADDR into the model's WBSTAR register before IPROG.
// Needs -L unisims_ver and glbl.
`timescale 1ps/1ps
`include "mb_layout.vh"
module tb_icap_unisim;
  reg clk = 0, iclk = 0, go = 0, rdg = 0;
  always #2000 clk = ~clk;      // 250 MHz
  always #10000 iclk = ~iclk;   // 50 MHz (CFGMCLK)
  wire [31:0] id_v, id_i, bs_v, bs_i;
  fpga_reboot #(.FAMILY("USP"), .RD_REG(5'h0C)) d_id (
    .clk(clk), .go(1'b0), .sel(2'd0), .rd_go(rdg), .icap_clk(iclk), .busy(), .bootsts(id_v), .bootsts_info(id_i));
  fpga_reboot #(.FAMILY("USP"), .WBSTAR_UPDATE(`MB_UPDATE_ADDR)) d_bs (
    .clk(clk), .go(go), .sel(2'd1), .rd_go(rdg), .icap_clk(iclk), .busy(), .bootsts(bs_v), .bootsts_info(bs_i));

  // the model's WBSTAR register, as written by d_bs's IPROG sequence, and its IPROG
  reg [31:0] wb_seen = 32'hDEAD_BEEF;
  reg        iprog_seen = 1'b0;
  always @(negedge d_bs.g_usp.icap.SIM_CONFIGE3_INST.iprog_b_t) iprog_seen = 1'b1;
  always @(d_bs.g_usp.icap.SIM_CONFIGE3_INST.wbstar_reg[0])
    wb_seen = d_bs.g_usp.icap.SIM_CONFIGE3_INST.wbstar_reg[0];

  integer err = 0;
  initial begin
    // the read is on demand now: start it once the model has finished its initialization
    wait (d_id.icap_avail && d_bs.icap_avail);
    @(posedge clk) rdg <= 1; @(posedge clk) rdg <= 0;
    wait (id_i[27:16] != 0 && bs_i[27:16] != 0);
    $display("IDCODE read: %08x info %08x (first nonzero at read cycle %0d)", id_v, id_i, id_i[7:0]);
    $display("BOOTSTS read: %08x info %08x", bs_v, bs_i);
    if (id_v !== 32'h0362_8093 || id_i[30]) begin
      $display("FAIL: IDCODE via the start-up read is %08x, want the model's DEVICE_ID 03628093", id_v); err = err + 1; end
    // PR #35 review: a reboot while a read is in flight (read window) must still end in WBSTAR + IPROG
    @(posedge clk) rdg <= 1; @(posedge clk) rdg <= 0;
    wait (d_bs.st == 4'd4);
    @(posedge clk) go <= 1; @(posedge clk) go <= 0;
    #5000000;
    $display("model WBSTAR after UPDT reboot: %08x", wb_seen);
    if (wb_seen !== `MB_UPDATE_ADDR) begin $display("FAIL: WBSTAR %08x, want %08x", wb_seen, `MB_UPDATE_ADDR); err = err + 1; end
    if (!iprog_seen) begin $display("FAIL: the model saw no IPROG after the reboot mid-read"); err = err + 1; end
    else $display("model: IPROG seen after a reboot during a read (read completed first: info %08x)", bs_i);
    if (!err) $display("PASS icap_unisim: register read on the Xilinx model, WBSTAR written");
    $finish;
  end
  initial begin repeat (20) #1_000_000_000; $display("FAIL: timeout after 20 ms (no read done)"); $finish; end
endmodule
