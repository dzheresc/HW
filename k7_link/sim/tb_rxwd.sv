// rx_lock_wd (K7 GT RX lock recovery, eth10g.v), unit level, with the design's PULSE (150 us) and a
// 1 ms backstop: data_valid follows block lock; PHY reset requests while the PCS is in reset are
// ignored; each request outside it forces data_valid low for exactly PULSE freerun cycles and counts
// a retry; a held block lock never triggers the backstop; with no lock and rxclk stopped the backstop
// fires every BACKSTOP_MS, and also when rxclk stops with the lock level stuck at 1 (no heartbeat),
// then with data_valid forced low, and when the PCS is held in reset (lock there is no heartbeat); restarts count rising edges of gt_restart (a long high counts
// once, a high from configuration not at all); both Gray counts step one bit at a time and saturate at 255.
`timescale 1ns/1ps
module tb_rxwd;
    reg fr = 0;   always #5 fr = ~fr;              // freerun 100 MHz
    reg rxc = 0;  reg rx_run = 1;  always #3.2 if (rx_run) rxc = ~rxc;
    reg rx_rst = 1, req = 0, lock = 0, gtr = 1;   // gt_restart high from configuration, as the wizard FSM's
    wire dv;  wire [7:0] rg, sg;
    rx_lock_wd #(.FR_HZ(100_000_000), .BACKSTOP_MS(1)) dut (.freerun(fr), .rxclk(rxc), .rx_rst(rx_rst),
        .reset_req(req), .block_lock(lock), .gt_restart(gtr), .data_valid(dv), .retries_gray(rg),
        .restarts_gray(sg));
    localparam integer PULSE = 15_000;             // the module default, used by eth10g.v
    function [7:0] g2b(input [7:0] x); integer i; begin g2b[7] = x[7]; for (i = 6; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ x[i]; end endfunction
    function integer popc(input [7:0] x); integer i; begin popc = 0; for (i = 0; i < 8; i = i + 1) popc = popc + x[i]; end endfunction
    // forced-low windows of data_valid, counted while mon (set only while lock is steady at 1)
    integer err = 0, npulse = 0, w = 0, bad_w = 0, gray_bad = 0;  reg mon = 0;
    reg [7:0] rg_d = 0, sg_d = 0;
    always @(posedge fr) begin
        if (mon && !dv) w = w + 1;
        else if (w != 0) begin
            npulse = npulse + 1;  if (w != PULSE) begin bad_w = bad_w + 1; $display("     window %0d cycles", w); end
            w = 0;
        end
        if (rg != rg_d && popc(rg ^ rg_d) != 1) gray_bad = gray_bad + 1;
        if (sg != sg_d && popc(sg ^ sg_d) != 1) gray_bad = gray_bad + 1;
        rg_d <= rg;  sg_d <= sg;
    end
    task phyreq; begin @(negedge rxc); req = 1; @(negedge rxc); req = 0; end endtask
    task restart(input integer cyc); begin @(posedge fr); gtr <= 1; repeat (cyc) @(posedge fr); gtr <= 0; repeat (3) @(posedge fr); end endtask
    task chk(input integer got, input integer want, input string what);
        begin if (got != want) begin $display("FAIL %s: %0d, want %0d", what, got, want); err = err + 1; end
              else $display("ok   %s = %0d", what, got); end
    endtask
    integer i, p0, r0;
    initial begin
        repeat (20) @(posedge fr);  gtr <= 0;
        chk(dv, 0, "data_valid without lock");
        lock = 1;  repeat (20) @(posedge fr);
        chk(dv, 1, "data_valid follows block lock");
        mon = 1;
        repeat (3) begin phyreq; repeat (200) @(posedge rxc); end
        chk(npulse, 0, "forced-low windows from requests during rx_rst");
        rx_rst = 0;
        for (i = 0; i < 5; i = i + 1) begin phyreq; repeat (PULSE * 2) @(posedge fr); end
        chk(npulse, 5, "forced-low windows from 5 PHY requests");
        chk(g2b(rg), 5, "retries");
        p0 = npulse;  #3ms;
        chk(npulse - p0, 0, "windows in 3 ms with block lock held");
        mon = 0;  lock = 0;  rx_run = 0;  r0 = g2b(rg);  #3.5ms;
        chk(g2b(rg) - r0, 3, "backstop firings in 3.5 ms without lock or rxclk");
        chk(dv, 0, "data_valid without lock (rxclk stopped)");
        rx_run = 1;  lock = 1;  repeat (PULSE + 20) @(posedge fr);
        chk(dv, 1, "data_valid back with lock");
        mon = 1;  rx_run = 0;  p0 = npulse;  r0 = g2b(rg);  #2.5ms;   // lock level frozen at 1, rxclk stopped
        chk(g2b(rg) - r0, 2, "backstop firings in 2.5 ms with rxclk stopped while locked");
        chk(npulse - p0, 2, "forced-low windows in 2.5 ms with rxclk stopped while locked");
        rx_run = 1;  repeat (PULSE + 20) @(posedge fr);
        rx_rst = 1;  r0 = g2b(rg);  #2.5ms;                    // lock 1, rxclk running, PCS held in reset
        chk(g2b(rg) - r0, 2, "backstop firings in 2.5 ms with lock but the PCS held in reset");
        rx_rst = 0;  repeat (PULSE + 20) @(posedge fr);
        chk(g2b(sg), 0, "restarts with gt_restart high only from configuration");
        restart(1);  restart(5);  restart(20000);
        chk(g2b(sg), 3, "restarts after 3 gt_restart pulses (1, 5, 20000 cycles)");
        chk(bad_w, 0, "forced-low windows not PULSE cycles");
        mon = 0;
        for (i = 0; i < 300; i = i + 1) begin phyreq; repeat (60) @(posedge rxc); end
        for (i = 0; i < 300; i = i + 1) restart(2);
        repeat (20) @(posedge fr);
        chk(g2b(rg), 255, "retries saturate");
        chk(g2b(sg), 255, "restarts saturate");
        chk(gray_bad, 0, "Gray steps changing more than one bit");
        if (!err) $display("PASS rxwd");
        $finish;
    end
endmodule
