// v2 log DMA (doc/logdma.md): ex_log + ex_logdma against an RQ sink and a host-memory / host-consumer
// model. The TB pushes numbered records into ex_log (only with room, so every lost record is a URAM-FIFO
// drop that uses up a log_seq) and checks, for MPS 256 and then MPS 128:
//   - every TLP: MWr, payload <= MPS, no MPS-boundary crossing, address = the ring position of the bytes
//     sent so far through the block table (3 scrambled blocks of 4 KB, one above 4 GB), never past
//     TAIL + R (no overwrite), tkeep / tlast framing;
//   - head writebacks: 8 bytes to STAT, a multiple of 64, equal to the data bytes sent before it;
//   - ring contents: each record byte-identical to what was pushed (ts / component / seq filled in by
//     ex_log), log_seq - push index constant (a gap only where a record was dropped), so
//     received + LOG_DROPS == pushed, and the seq gaps add up to LOG_DROPS;
//   - wrap: many passes over the 12 KB ring with random RQ backpressure;
//   - backpressure: host stops consuming -> ring full (STATUS[3], STALLS) -> FIFO full -> drops;
//   - LOG_DATA reads return 0 while EN; EN = 0 drains, writes the final head back, clears BUSY;
//     HEAD reads the last written-back head; then PIO reads continue at the next log_seq;
//   - LOG_CLEAR while DMA runs: the marker never reaches the ring, the LOG_CLEAR record does.
`timescale 1ns/1ps
module tb_logdma;
    `include "ex_defs.vh"
    reg clk = 0;  always #3.2 clk = ~clk;      // core 156.25 MHz
    reg uclk = 0; always #2 uclk = ~uclk;      // PCIe user clock 250 MHz
    reg rst = 1;
    reg [63:0] tsc = 64'h1111_0000_0000_0001;      // protocol clock stand-in (low word never 0)
    always @(posedge clk) tsc <= tsc + 64'd7;

    // ---------------- DUT ----------------
    reg  [1:0]   lpush = 0;
    reg  [511:0] lrec0 = 0;
    wire [1:0]   lroom, lroom2;
    wire [31:0]  drops, seq_last;
    reg          rd_count = 0, rd_data = 0, clear = 0;
    wire [31:0]  log_rdata;
    reg          clr_v = 0;  reg [511:0] clr_rec = 0;
    wire         pio_off, dm_valid, dm_rec, dm_pop;  wire [511:0] dm_data;
    ex_log #(.NS(2)) lg (.clk(clk), .rst(rst), .now_ns(tsc), .push(lpush),
        .rec({512'd0, lrec0}), .room(lroom), .room2(lroom2), .kind_en(9'h1FF), .clr_v(clr_v), .clr_rec(clr_rec),
        .clr_busy(), .drops(drops), .seq_last(seq_last), .uclk(uclk), .urst(rst), .rd_count(rd_count),
        .rd_data(rd_data), .clear(clear), .rdata(log_rdata), .pio_off(pio_off), .dm_valid(dm_valid),
        .dm_data(dm_data), .dm_rec(dm_rec), .dm_pop(dm_pop));

    reg          req = 0, we = 0;  reg [11:2] addr = 0;  reg [31:0] wdata = 0;
    wire [31:0]  rdata;
    reg  [1:0]   mps = 2'd1;
    reg          bme = 1;
    wire [255:0] rq_tdata;  wire [7:0] rq_tkeep;  wire rq_tlast, rq_tvalid;  wire [61:0] rq_tuser;
    reg          rq_tready = 0;
    ex_logdma dma (.clk(uclk), .rst(rst), .req(req), .we(we), .addr(addr), .wdata(wdata), .rdata(rdata),
        .max_payload(mps), .bme(bme), .s_valid(dm_valid), .s_data(dm_data), .s_rec(dm_rec), .s_pop(dm_pop),
        .pio_off(pio_off), .rq_tdata(rq_tdata), .rq_tkeep(rq_tkeep), .rq_tlast(rq_tlast), .rq_tvalid(rq_tvalid),
        .rq_tuser(rq_tuser), .rq_tready(rq_tready));

    integer err = 0;
    task fail(input string m); begin $display("FAIL %s (t=%0t)", m, $time); err = err + 1; end endtask

    // ---------------- register bus ----------------
    task wr(input [11:0] a, input [31:0] d);
        begin @(negedge uclk); req = 1; we = 1; addr = a[11:2]; wdata = d; @(negedge uclk); req = 0; we = 0; end
    endtask
    task rd(input [11:0] a, output [31:0] d);
        begin @(negedge uclk); req = 1; we = 0; addr = a[11:2]; @(negedge uclk); req = 0; d = rdata; end
    endtask

    // ---------------- ring geometry (TB copy) ----------------
    localparam integer SHIFT = 12, NBLK = 3;
    localparam longint R = NBLK << SHIFT;                 // 12 KB = 192 records
    longint tbl [0:NBLK-1] = '{64'h0000_0001_0000_3000, 64'h0000_0000_0008_0000, 64'h0000_0002_0000_7000};
    localparam longint STAT = 64'h0000_0000_9000_0040;
    function longint ring_addr(input longint pos);
        longint p; begin p = pos % R; ring_addr = tbl[p >> SHIFT] + (p & ((1 << SHIFT) - 1)); end
    endfunction

    // ---------------- RQ sink and host memory ----------------
    bit [7:0] mem [longint];
    longint data_tx = 0;          // data bytes received in TLPs
    longint stat_h = 0;           // last head written back
    longint tail_w = 0;           // last TAIL the host wrote (full count)
    integer n_tlp = 0, n_stat = 0, rq_bp = 30;   // rq_bp: % of cycles with tready low
    reg [31:0] dws [0:127];  integer ndw = 0, nbeat = 0;  reg [127:0] dsc;
    always @(posedge uclk) rq_tready <= ($urandom % 100) >= rq_bp;
    always @(posedge uclk) if (rq_tvalid && rq_tready) begin : sink
        integer k, kmax;  longint a;  integer dwc, bytes, mpsb;
        kmax = 0;  for (k = 0; k < 8; k = k + 1) if (rq_tkeep[k]) kmax = k + 1;
        if (rq_tkeep != (8'hFF >> (8 - kmax))) fail("tkeep not contiguous");
        if (rq_tuser[7:0] != 8'hFF) fail("first/last BE not F");
        for (k = (nbeat == 0) ? 4 : 0; k < kmax; k = k + 1) begin dws[ndw] = rq_tdata[32*k +: 32]; ndw = ndw + 1; end
        if (nbeat == 0) dsc = rq_tdata[127:0];
        nbeat = nbeat + 1;
        if (rq_tlast) begin
            a = {dsc[63:2], 2'b00};  dwc = dsc[74:64];  bytes = 4 * dwc;  mpsb = (mps == 0) ? 128 : 256;
            n_tlp = n_tlp + 1;
            if (dsc[78:75] != 4'b0001) fail("not a MWr");
            if (ndw != dwc) fail($sformatf("payload %0d DWs, descriptor %0d", ndw, dwc));
            if (a == STAT) begin
                longint h;
                if (dwc != 2) fail("head writeback not 8 bytes");
                h = {dws[1], dws[0]};
                if (h % 64 != 0) fail("head not a multiple of 64");
                if (h != data_tx) fail($sformatf("head %0d != data bytes sent %0d", h, data_tx));
                if (h < stat_h) fail("head went back");
                stat_h = h;  n_stat = n_stat + 1;
            end else begin
                if (bytes > mpsb || bytes % 64 != 0 || bytes == 0) fail($sformatf("payload %0d bytes", bytes));
                if ((a % mpsb) + bytes > mpsb) fail($sformatf("TLP at %h, %0d bytes crosses an MPS boundary", a, bytes));
                if (a != ring_addr(data_tx)) fail($sformatf("TLP at %h, want %h (pos %0d)", a, ring_addr(data_tx), data_tx));
                if (data_tx + bytes - tail_w > R) fail($sformatf("overwrite: head %0d + %0d, tail %0d", data_tx, bytes, tail_w));
                for (k = 0; k < bytes; k = k + 1) mem[a + k] = dws[k / 4][8 * (k % 4) +: 8];
                data_tx = data_tx + bytes;
            end
            ndw = 0;  nbeat = 0;
        end
    end

    // ---------------- record pusher (core clock) ----------------
    integer npush = 0, ptarget = 0, pgap = 0;   // push up to ptarget, pgap idle cycles between pushes
    integer pw = 0;
    function [511:0] mkrec(input integer i);
        mkrec = 0;
        mkrec[511:256] = {8{i ^ 32'h5A5A0000}};
        mkrec[255:192] = {i, ~i};
        mkrec[191:160] = 32'hC0DE0000 | (i & 16'hFFFF);
        mkrec[111:96]  = 16'h0042;   // event code
        mkrec[79:72]   = K_DECISION;
        mkrec[87:80]   = 8'd2;       // port
    endfunction
    always @(posedge clk) begin
        lpush[0] <= 1'b0;
        if (!rst) begin
            if (pw > 0) pw <= pw - 1;
            else if (npush < ptarget && lroom2[0] && !lpush[0]) begin
                lpush[0] <= 1'b1;  lrec0 <= mkrec(npush);  npush <= npush + 1;  pw <= pgap;
            end
        end
    end

    // ---------------- host consumer ----------------
    longint T = 0, T_w = 0;           // consumed bytes, last TAIL written
    integer nrec = 0, seq_off = 0, have_off = 0, last_tag = -1, last_seq = 0, gaps = 0, n_clr = 0;
    bit     clr_mode = 0;
    task check_rec(input longint pos);
        reg [511:0] r, e;  integer b, tag, sq;
        begin
            for (b = 0; b < 64; b = b + 1) r[8*b +: 8] = mem[ring_addr(pos) + b];
            sq = r[159:128];
            if (r[79:72] == 8'hFF) fail("LOG_CLEAR marker in the ring");
            if (r[71:64] != 8'd1) fail("component not 1");
            if (nrec > 0 && sq <= last_seq) fail($sformatf("seq %0d after %0d", sq, last_seq));
            if (r[79:72] == K_STATE && r[111:96] == S_PCIE_WRITE) begin n_clr = n_clr + 1; last_seq = sq; nrec = nrec + 1; end
            else begin
                tag = r[255:224];
                e = mkrec(tag);
                if (r[511:160] != e[511:160] || r[127:80] != e[127:80]) fail($sformatf("record at %0d: content differs (tag %0d)", pos, tag));
                if (!clr_mode) begin
                    if (!have_off) begin seq_off = sq - tag; have_off = 1; end
                    else if (sq - tag != seq_off) fail($sformatf("seq %0d tag %0d: offset %0d, want %0d", sq, tag, sq - tag, seq_off));
                    if (nrec > 0) gaps = gaps + (sq - last_seq - 1);
                end
                if (tag <= last_tag) fail($sformatf("tag %0d after %0d", tag, last_tag));
                last_tag = tag;  last_seq = sq;  nrec = nrec + 1;
            end
        end
    endtask
    task consume(input integer max_rec);
        integer c;
        begin
            c = 0;
            while (T < stat_h && c < max_rec) begin check_rec(T); T = T + 64; c = c + 1; end
            if (T != T_w && (T - T_w >= R / 8 || T == stat_h)) begin wr(12'h12C, T[31:0]); T_w = T; tail_w = T; end
        end
    endtask

    // ---------------- sequence ----------------
    reg [31:0] v;  integer i, t0, phase;
    task setup;
        begin
            wr(12'h100, 32'd0);
            wr(12'h100, 32'd2);                              // RESET
            wr(12'h10C, (NBLK << 16) | SHIFT);
            for (i = 0; i < NBLK; i = i + 1) begin wr(12'h110, i); wr(12'h114, tbl[i][31:0]); wr(12'h118, tbl[i][63:32]); end
            wr(12'h120, STAT[31:0]);  wr(12'h124, STAT[63:32]);
            wr(12'h128, 32'd1024);  wr(12'h11C, 32'd50);  wr(12'h12C, 32'd0);
            T = 0; T_w = 0; tail_w = 0; data_tx = 0; stat_h = 0;
            wr(12'h100, 32'd1);
        end
    endtask
    task run_until(input integer target, input integer timeout_us);
        begin
            t0 = $time;
            while ((nrec + drops < target || T < stat_h) && $time - t0 < timeout_us * 1000) begin consume(16); repeat (8) @(negedge uclk); end
        end
    endtask
    task stop_and_check;
        integer w;
        begin
            wr(12'h100, 32'd0);
            w = 0;
            do begin consume(64); rd(12'h104, v); w = w + 1; end while (v[1] && w < 20000);
            if (v[1]) fail("BUSY stuck after EN = 0");
            consume(100000);
            rd(12'h130, v);  if (v != stat_h[31:0]) fail($sformatf("HEAD_LO %0d != last writeback %0d", v, stat_h));
            rd(12'h134, v);  if (v != stat_h[63:32]) fail("HEAD_HI");
            if (T != stat_h) fail("host did not reach the final head");
        end
    endtask

    // two LOG_CLEARs back to back (user side, then the core side's two marker + record pairs): the drain
    // ends at the first marker, the second marker must be dropped, never read or sent to the ring
    task double_clear;
        begin
            @(negedge uclk); clear = 1; @(negedge uclk); clear = 0; @(negedge uclk); clear = 1; @(negedge uclk); clear = 0;
            repeat (20) @(negedge clk);
            repeat (2) begin
                @(negedge clk); clr_v = 1; clr_rec = lrec(K_STATE, 2'd0, S_PCIE_WRITE, 16'd0, 32'hE0C, 16'd0, 32'h80000000 | 32'h1FF, 256'd0);
                @(negedge clk); clr_v = 0;  repeat (10) @(negedge clk);
            end
        end
    endtask
    // ---------------- ABORT / keep-alive (logdma.md "Abort and keep-alive") ----------------
    integer a1, a2, p0, nt0, ka_t, nbusy_rd;  reg [511:0] pr;  reg mid, rd_busy;
    task wait_idle(input string what);
        integer w;
        begin
            w = 0;  do begin rd(12'h104, v); w = w + 1; end while (v[1] && w < 100);
            if (v[1]) fail($sformatf("%s: BUSY not cleared within ~1 us", what));
        end
    endtask
    task abort_tests;
        begin
            // 8: ABORT (with EN in the same write: ABORT wins) while a data TLP is on the stream
            clr_mode = 0;  nrec = 0;  have_off = 0;  gaps = 0;  last_tag = npush - 1;
            setup;
            rq_bp = 85;  pgap = 1;  p0 = npush;  ptarget = npush + 3000;
            repeat (1500) begin consume(4); @(negedge uclk); end
            @(posedge uclk); while (!(dma.st == 3'd3 && dma.t_n >= 2)) @(posedge uclk);
            nt0 = n_tlp;
            @(negedge uclk); req = 1; we = 1; addr = 12'h100 >> 2; wdata = 32'h5; mid = dma.sending;
            @(negedge uclk); req = 0; we = 0;
            if (!mid) fail("TB: the abort did not hit a TLP on the stream");
            wait_idle("abort");
            if (v[5:0] != 6'b010_100) fail($sformatf("STATUS %h after ABORT (want ABORTED, BME only)", v));
            if (n_tlp != nt0 + 1) fail($sformatf("%0d TLPs completed after the abort, want 1 (the one in flight)", n_tlp - nt0));
            nt0 = n_tlp;  repeat (2000) @(negedge uclk);
            if (n_tlp != nt0) fail("TLPs after the abort");
            rd(12'h130, v);  if (v != data_tx[31:0]) fail($sformatf("HEAD %0d after abort, data sent %0d", v, data_tx));
            rd(12'h144, v);  a1 = v;
            if (a1 == 0) fail("ABORT_RECS 0: nothing was discarded");
            rd(12'h100, v);  if (v[0]) fail("EN reads 1 after ABORT");
            wr(12'h100, 32'd1);  rd(12'h100, v);  if (v[0]) fail("EN set after ABORT without RESET");
            rd(12'h104, v);  if (v[1]) fail("EN write after ABORT made it BUSY");
            stat_h = data_tx;  consume(100000);                       // host takes the ring up to HEAD
            @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0; repeat (4) @(negedge uclk);
            pio_rec(pr);                                              // the FIFO is for the next reader (PIO)
            if (pr[159:128] != last_seq + a1 + 1) fail($sformatf("PIO seq %0d after abort, want %0d (+%0d discarded)", pr[159:128], last_seq + a1 + 1, a1));
            gaps = gaps + (pr[159:128] - last_seq - 1);  last_seq = pr[159:128];  last_tag = pr[255:224];  nrec = nrec + 1;
            // 10: restart after RESET (sticky bits and ABORT_RECS clear), keep-alive kept up by TAIL writes
            wr(12'h100, 32'd2);
            rd(12'h104, v);  if (v[5:4] != 0) fail("ABORTED / KA_EXPIRED not cleared by RESET");
            rd(12'h144, v);  if (v != 0) fail("ABORT_RECS not cleared by RESET");
            rq_bp = 30;
            setup;  wr(12'h108, 32'd1);                               // KA 1 ms
            for (i = 0; i < 60; i = i + 1) begin                      // 3 ms: a TAIL write every 50 us
                t0 = $time;
                while ($time - t0 < 50000) begin consume(16); repeat (8) @(negedge uclk); end
                wr(12'h12C, T[31:0]);  T_w = T;  tail_w = T;
            end
            rd(12'h104, v);  if (v[4]) fail("keep-alive expired although TAIL was written every 50 us");
            // 9: keep-alive expiry: the host goes silent (no TAIL writes, records still arriving)
            ptarget = npush + 300;  ka_t = $time;
            do begin repeat (250) @(negedge uclk); rd(12'h104, v); end while (!v[4] && $time - ka_t < 2000000);
            if (!v[4] || !v[5]) fail($sformatf("STATUS %h: no keep-alive abort", v));
            else if ($time - ka_t < 1000000 || $time - ka_t > 1100000) fail($sformatf("keep-alive fired after %0d ns, want 1..1.1 ms", $time - ka_t));
            wait_idle("keep-alive abort");
            if (v[0]) fail("EN still set after keep-alive expiry");
            rd(12'h144, v);  a2 = v;
            rd(12'h130, v);  stat_h = v;  consume(100000);
            // restart once more and drain everything; the seq gaps must be exactly the discarded records
            wr(12'h100, 32'd2);  setup;  wr(12'h108, 32'd200);
            t0 = $time;
            while (npush < ptarget || lg.n_wr_u != lg.n_rd || T < stat_h) begin
                consume(16); repeat (8) @(negedge uclk); if ($time - t0 > 2000000) break;
            end
            stop_and_check;
            $display("abort tests: ABORT mid-TLP discarded %0d, keep-alive abort discarded %0d, %0d records + 1 by PIO, seq gaps %0d, LOG_DROPS %0d",
                     a1, a2, nrec - 1, gaps, drops);
            if (gaps != a1 + a2 + drops) fail($sformatf("seq gaps %0d != discarded %0d + %0d + LOG_DROPS %0d", gaps, a1, a2, drops));
            if (nrec + a1 + a2 + drops != npush - p0) fail($sformatf("records %0d + discarded %0d + drops %0d != pushed %0d", nrec, a1 + a2, drops, npush - p0));
        end
    endtask
    task pio_rec(output reg [511:0] r);
        integer k;
        for (k = 0; k < 16; k = k + 1) begin
            @(negedge uclk); rd_data = 1; @(negedge uclk); rd_data = 0; @(negedge uclk); r[32*k +: 32] = log_rdata;
            repeat (3) @(negedge uclk);       // >= 5 cycles between register accesses, as on the bus
        end
    endtask
    initial begin
        repeat (20) @(negedge clk); rst = 0; repeat (40) @(negedge clk);
        rd(12'h17C, v);  if (v != 32'h4C444D41) fail("LDMA_ID");
        rd(12'h108, v);  if (v != 200) fail("KA_MS reset not 200");
        for (phase = 0; phase < 2; phase = phase + 1) begin
            mps = (phase == 0) ? 2'd1 : 2'd0;
            nrec = 0; have_off = 0; last_tag = -1; gaps = 0;
            setup;
            rd(12'h104, v);  if (v[2:0] != 3'b111) fail($sformatf("STATUS %h after enable", v));
            // 1: steady flow, many ring passes, random RQ backpressure
            rq_bp = 30;  pgap = 3;  ptarget = npush + 3000;
            run_until(3000, 2000);
            if (nrec != 3000 || drops != 0) fail($sformatf("steady: %0d records, %0d drops", nrec, drops));
            // EN stop / restart every 80 cycles while records flow (EN = 0 drains, EN = 1 resumes): no loss,
            // no duplicate, seq contiguous (check_rec), every record still delivered
            pgap = 2;  ptarget = npush + 1500;  nbusy_rd = 0;
            for (i = 0; i < 200; i = i + 1) begin
                t0 = $time;  wr(12'h100, i % 2);
                if (i % 2 == 0) begin                 // a LOG_DATA read right after EN = 0: 0 and no pop while BUSY
                    @(negedge uclk); rd_data = 1; rd_busy = dma.busy; @(negedge uclk); rd_data = 0; @(negedge uclk);
                    if (rd_busy) begin nbusy_rd = nbusy_rd + 1; if (log_rdata != 0) fail("LOG_DATA not 0 right after EN = 0 (BUSY)"); end
                end
                consume(8);
                while ($time - t0 < 80 * 4) @(negedge uclk);
            end
            if (nbusy_rd < 50) fail($sformatf("only %0d of the 100 reads after EN = 0 hit BUSY", nbusy_rd));
            wr(12'h100, 32'd1);
            run_until(4500, 2000);
            if (nrec != 4500 || drops != 0) fail($sformatf("EN stop/restart: %0d records, %0d drops", nrec, drops));
            // LOG_DATA returns 0 while EN, with records waiting in the FIFO (host paused)
            pgap = 0;  ptarget = npush + 300;  repeat (3000) @(negedge uclk);
            @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0;
            @(negedge uclk); rd_data = 1; @(negedge uclk); rd_data = 0; @(negedge uclk);
            if (log_rdata != 0) fail("LOG_DATA not 0 while EN");
            // 2: host stalled, FIFO overflows
            ptarget = npush + 6000;
            repeat (20000) @(negedge uclk);
            rd(12'h104, v);  if (!v[3]) fail("STATUS[3] (waiting for ring space) not set while stalled");
            rd(12'h140, v);  if (v == 0) fail("STALLS 0 after a stall");
            if (drops == 0) fail("no drops with the host stalled");
            // EN = 0 with the ring full: BUSY stays (records in the engine), PIO must still not read
            wr(12'h100, 32'd0);
            rd(12'h104, v);  if (v[0] || !v[1]) fail($sformatf("STATUS %h after EN = 0 with a full ring (want EN 0, BUSY 1)", v));
            @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0;
            @(negedge uclk); rd_data = 1; @(negedge uclk); rd_data = 0; @(negedge uclk);
            if (log_rdata != 0) fail("LOG_DATA not 0 while BUSY (EN = 0)");
            wr(12'h100, 32'd1);
            run_until(10800, 4000);
            // the drops are the last pushes of the burst: their seq gap shows at the next record
            pgap = 3;  ptarget = npush + 10;
            run_until(10810, 1000);
            $display("phase %0d (MPS %0d): %0d records, LOG_DROPS %0d, seq gaps %0d, %0d TLPs, %0d head writebacks",
                     phase, mps ? 256 : 128, nrec, drops, gaps, n_tlp, n_stat);
            if (gaps != drops) fail($sformatf("seq gaps %0d != LOG_DROPS %0d", gaps, drops));
            if (nrec + drops != 10810) fail($sformatf("received %0d + dropped %0d != pushed 10810", nrec, drops));
            // 3: stop (drain), HEAD, then PIO continues at the next seq
            stop_and_check;
            ptarget = npush + 3;  repeat (2000) @(negedge uclk);
            begin : pio
                reg [511:0] r;  integer k;
                @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0; @(negedge uclk);
                if (log_rdata != 3) fail($sformatf("LOG_COUNT %0d after stop, want 3", log_rdata));
                pio_rec(r);
                if (r[159:128] != last_seq + 1) fail($sformatf("PIO seq %0d, want %0d", r[159:128], last_seq + 1));
                if (r[255:224] != last_tag + 1) fail("PIO record is not the next one");
                for (k = 0; k < 2; k = k + 1) pio_rec(r);   // drain the other two by PIO
            end
            // reset the ex_log drop counter between phases with two back-to-back LOG_CLEARs, in PIO mode:
            // the two LOG_CLEAR records come out, the second marker never does
            double_clear;  repeat (200) @(negedge uclk);
            begin : drain_pio
                reg [511:0] r;  integer k;
                @(negedge uclk); rd_count = 1; @(negedge uclk); rd_count = 0; @(negedge uclk);
                if (log_rdata != 2) fail($sformatf("LOG_COUNT %0d after two LOG_CLEARs, want 2", log_rdata));
                for (k = 0; k < 2; k = k + 1) begin
                    pio_rec(r);
                    if (r[79:72] == 8'hFF) fail("PIO read a LOG_CLEAR marker");
                    else if (r[79:72] != K_STATE || r[111:96] != S_PCIE_WRITE) fail("PIO: not the LOG_CLEAR record");
                end
                pio_rec(r);  if (r != 0) fail("PIO: a third record after two LOG_CLEARs");
            end
            last_seq = last_seq + 2; last_tag = npush - 1;
        end
        // 4: LOG_CLEAR while the DMA runs
        mps = 2'd1;  nrec = 0;  clr_mode = 1;  n_clr = 0;  last_tag = npush - 1;
        setup;
        pgap = 1;  ptarget = npush + 2000;
        repeat (3000) begin consume(4); @(negedge uclk); end
        double_clear;
        t0 = $time;
        while (npush < ptarget || lg.n_wr_u != lg.n_rd || T < stat_h) begin
            consume(16); repeat (8) @(negedge uclk); if ($time - t0 > 2000000) break;
        end
        stop_and_check;
        if (n_clr != 2) fail($sformatf("%0d LOG_CLEAR records in the ring, want 2", n_clr));
        $display("phase 2 (two LOG_CLEARs during DMA): %0d records incl. the LOG_CLEAR records, last tag %0d of %0d", nrec, last_tag, npush - 1);
        if (last_tag != npush - 1) fail("records after the clear missing");
        abort_tests;
        if (!err) $display("PASS logdma: MPS 256 and 128, wrap, EN stop/restart every 80 cycles, backpressure drops, PIO off while BUSY, drain/stop, PIO fallback, back-to-back LOG_CLEARs, ABORT mid-TLP, keep-alive, restart after abort");
        $finish;
    end
    initial begin #20ms; $display("FAIL timeout"); $finish; end
endmodule
