// rx_lock_wd (GT RX lock recovery, qsfp10g.v): PHY reset requests while the PCS is in reset are ignored;
// each request outside it gives one RX datapath reset pulse of PULSE freerun cycles and counts a retry;
// a held block lock never triggers the backstop; with no lock and no requests (rxclk stopped) the backstop
// fires every BACKSTOP_MS, and also when rxclk stops with the lock level stuck at 1 (no heartbeat); the manual bit passes through; the Gray retry count saturates at 255.
`timescale 1ns/1ps
module tb_rxwd;
    reg fr = 0;   always #5 fr = ~fr;              // freerun 100 MHz
    reg rxc = 0;  reg rx_run = 1;  always #3.2 if (rx_run) rxc = ~rxc;
    reg rx_rst = 1, req = 0, lock = 0, manual = 0;
    wire dp;  wire [7:0] rg;
    rx_lock_wd #(.FR_HZ(100_000_000), .BACKSTOP_MS(1), .PULSE(16)) dut (.freerun(fr), .rxclk(rxc), .rx_rst(rx_rst),
        .reset_req(req), .block_lock(lock), .manual(manual), .rx_dp_reset(dp), .retries_gray(rg));
    function [7:0] g2b(input [7:0] x); integer i; begin g2b[7] = x[7]; for (i = 6; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ x[i]; end endfunction
    integer err = 0, npulse = 0, w = 0, bad_w = 0;  reg was_manual = 0;
    always @(posedge fr) begin
        if (dp) begin w = w + 1; if (manual) was_manual = 1; end
        else if (w != 0) begin
            if (!was_manual) begin npulse = npulse + 1; if (w != 16) bad_w = bad_w + 1; end
            w = 0;  was_manual = 0;
        end
    end
    task phyreq; begin @(negedge rxc); req = 1; @(negedge rxc); req = 0; end endtask
    task chk(input integer got, input integer want, input string what);
        begin if (got != want) begin $display("FAIL %s: %0d, want %0d", what, got, want); err = err + 1; end
              else $display("ok   %s = %0d", what, got); end
    endtask
    integer i, p0;
    initial begin
        lock = 1;  repeat (50) @(posedge fr);
        repeat (3) begin phyreq; repeat (200) @(posedge rxc); end
        chk(npulse, 0, "pulses from requests during rx_rst");
        rx_rst = 0;
        for (i = 0; i < 5; i = i + 1) begin phyreq; repeat (300) @(posedge rxc); end
        chk(npulse, 5, "pulses from 5 PHY requests");
        chk(g2b(rg), 5, "retries");
        p0 = npulse;  #3ms;
        chk(npulse - p0, 0, "pulses in 3 ms with block lock held");
        lock = 0;  rx_run = 0;  p0 = npulse;  #3.5ms;
        chk(npulse - p0, 3, "backstop pulses in 3.5 ms without lock or rxclk");
        rx_run = 1;  lock = 1;
        manual = 1;  repeat (100) @(posedge fr);
        chk(dp, 1, "manual reset passes through");
        manual = 0;  repeat (20) @(posedge fr);
        rx_run = 0;  p0 = npulse;  #2.5ms;                    // lock level frozen at 1, rxclk stopped
        chk(npulse - p0, 2, "backstop pulses in 2.5 ms with rxclk stopped while locked");
        rx_run = 1;  repeat (20) @(posedge fr);
        for (i = 0; i < 300; i = i + 1) begin phyreq; repeat (60) @(posedge rxc); end
        repeat (20) @(posedge fr);
        chk(g2b(rg), 255, "retries saturate");
        chk(bad_w, 0, "pulses not 16 cycles wide");
        if (!err) $display("PASS rxwd");
        $finish;
    end
endmodule
