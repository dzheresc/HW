// tb_rtl.sv - checks the DEPLOYED ap_ctrl_none RTL of the strategy core (work/hls/syn/verilog) against the golden
// model's expected outputs, event by event. The vectors come from the C TB (ST_VEC=file ./run.sh csim): per event
// the input (param beat or input word) with now_ns / now_ms, then the expected orders, log records, evaluation
// counts per code and status outputs. Co-sim only covers the ap_ctrl_hs variant, so this is the deployed check.
// Each event: set now_*, offer the beat until it is taken, then collect every output beat for WIN cycles.
`timescale 1ns/1ps
module tb_rtl;
  localparam WIN = 120;
  reg clk = 0, rst_n = 0;
  always #3.1 clk = ~clk;
  reg  [399:0] in_d = 0; reg in_v = 0; wire in_rd;
  reg  [47:0]  prm_d = 0; reg prm_v = 0; wire prm_r;
  wire [295:0] ord_d; wire ord_v; wire [511:0] log_d; wire log_v; wire [7:0] ev_d; wire ev_v;
  reg  [63:0]  now_ns = 0, now_ms = 0;
  wire [127:0] pos; wire [255:0] eb, es; wire [31:0] nto, nlate, nunm;
  strategy dut (
    .ap_clk(clk), .ap_rst_n(rst_n),
    .in_r_dout(in_d), .in_r_empty_n(in_v), .in_r_read(in_rd),
    .prm_TDATA(prm_d), .prm_TVALID(prm_v), .prm_TREADY(prm_r),
    .orders_TDATA(ord_d), .orders_TVALID(ord_v), .orders_TREADY(1'b1),
    .log_TDATA(log_d), .log_TVALID(log_v), .log_TREADY(1'b1),
    .ev_TDATA(ev_d), .ev_TVALID(ev_v), .ev_TREADY(1'b1),
    .now_ns(now_ns), .now_ms(now_ms),
    .pos_o(pos), .eb_o(eb), .es_o(es), .n_timeouts(nto), .n_late(nlate), .n_unmatched(nunm));

  // expected outputs of the current event
  reg [288:0] eo [0:15]; reg [511:0] el [0:31]; integer neo, nel; integer ev_exp [1:8];
  reg [127:0] spos; reg [255:0] seb, ses; reg [31:0] snto, snlate, snunm;
  // collected
  reg [288:0] go [0:15]; reg [511:0] gl [0:31]; integer ngo, ngl; integer ev_got [0:15];
  integer collecting = 0;
  integer dbg = 0;
  initial dbg = $test$plusargs("dbg");
  always @(posedge clk) if (dbg) begin
    if (ord_v) $display("%t order %h", $time, ord_d[288:0]);
    if (log_v) $display("%t log kind %h code %h", $time, log_d[79:72], log_d[111:96]);
    if (ev_v) $display("%t ev %0d", $time, ev_d[3:0]);
    if (prm_v && prm_r) $display("%t prm taken", $time);
    if (in_v && in_rd) $display("%t in taken", $time);
  end
  always @(posedge clk) if (collecting) begin
    if (ord_v) begin if (ngo < 16) go[ngo] = ord_d[288:0]; ngo = ngo + 1; end
    if (log_v) begin if (ngl < 32) gl[ngl] = log_d; ngl = ngl + 1; end
    if (ev_v) ev_got[ev_d[3:0]] = ev_got[ev_d[3:0]] + 1;
  end

  integer fd, r, ev, errors = 0, i, k, maxlat = 0;
  reg [8*2-1:0] tok;
  reg [63:0] tns, tms; reg [399:0] w; reg [47:0] p; reg isp;
  reg [288:0] o; reg [511:0] l; integer c [1:8];
  initial begin
    if (!$value$plusargs("vec=%s", tok)) ;
    fd = $fopen("vectors.txt", "r");
    if (fd == 0) begin $display("FAIL: no vectors.txt"); $finish; end
    repeat (10) @(posedge clk); rst_n = 1; repeat (10) @(posedge clk);
    ev = 0;
    while (!$feof(fd)) begin
      r = $fscanf(fd, " %s", tok);
      if (r != 1) break;
      isp = tok == "P";
      if (isp) r = $fscanf(fd, " %h %h %h", tns, tms, p); else r = $fscanf(fd, " %h %h %h", tns, tms, w);
      neo = 0; nel = 0; for (k = 1; k <= 8; k = k + 1) ev_exp[k] = 0;
      forever begin
        r = $fscanf(fd, " %s", tok);
        if (tok == "X") break;
        else if (tok == "O") begin r = $fscanf(fd, " %h", o); eo[neo] = o; neo = neo + 1; end
        else if (tok == "L") begin r = $fscanf(fd, " %h", l); el[nel] = l; nel = nel + 1; end
        else if (tok == "V") begin r = $fscanf(fd, " %h %h %h %h %h %h %h %h", c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8]);
          for (k = 1; k <= 8; k = k + 1) ev_exp[k] = c[k]; end
        else if (tok == "S") r = $fscanf(fd, " %h %h %h %h %h %h", spos, seb, ses, snto, snlate, snunm);
      end
      // drive the event
      now_ns = tns; now_ms = tms;
      repeat (3) @(posedge clk);  // the core registers now_* at its boundary
      ngo = 0; ngl = 0; for (k = 0; k < 16; k = k + 1) ev_got[k] = 0; collecting = 1;
      @(negedge clk);
      if (isp) begin prm_d = p; prm_v = 1; end else begin in_d = w; in_v = 1; end
      @(posedge clk);
      while (!(isp ? prm_r : in_rd)) @(posedge clk);
      @(negedge clk); prm_v = 0; in_v = 0;
      repeat (WIN) @(posedge clk);
      collecting = 0;
      // compare
      if (ngo != neo || ngl != nel) begin
        $display("MISMATCH event %0d (%s): orders %0d/%0d logs %0d/%0d (dut/model)", ev, isp ? "param" : "input", ngo, neo, ngl, nel);
        errors = errors + 1;
      end else begin
        for (i = 0; i < neo; i = i + 1) if (go[i] !== eo[i]) begin
          $display("MISMATCH event %0d: order %0d dut %h model %h", ev, i, go[i], eo[i]); errors = errors + 1; end
        for (i = 0; i < nel; i = i + 1) if (gl[i] !== el[i]) begin
          $display("MISMATCH event %0d: log %0d code %0h/%0h kind %0h/%0h\n  dut   %h\n  model %h", ev, i, gl[i][111:96], el[i][111:96],
                   gl[i][79:72], el[i][79:72], gl[i][255:0], el[i][255:0]); errors = errors + 1; end
      end
      for (k = 1; k <= 8; k = k + 1) if (ev_got[k] != ev_exp[k]) begin
        $display("MISMATCH event %0d: ev code %0d x%0d, model x%0d", ev, k, ev_got[k], ev_exp[k]); errors = errors + 1; end
      if (pos !== spos || eb !== seb || es !== ses || nto !== snto || nlate !== snlate || nunm !== snunm) begin
        $display("MISMATCH event %0d: status outputs pos %h/%h eb %h/%h", ev, pos, spos, eb, seb); errors = errors + 1; end
      if (errors) begin $display("input: %s %h", isp ? "P" : "I", isp ? {352'b0, p} : w); $display("FAIL (%0d errors)", errors); $finish; end
      ev = ev + 1;
    end
    $display("PASS: %0d events, ap_ctrl_none RTL == model", ev);
    $finish;
  end
endmodule
