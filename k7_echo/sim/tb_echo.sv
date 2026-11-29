// lat_echo testbench (xsim). Random frames (64..1518 B, /S/ in lane 0 or 4, some for another
// MAC) on a gated RX clock 37 ppm off the TX clock, as on hardware. Checks every echoed frame
// (MACs swapped, payload, FCS; raw mode: unchanged), the counters, and compares the measured
// ticks with the true XGMII-to-XGMII time to give the host's bias constants.
`timescale 1ps/1ps
module tb_echo;
    localparam [47:0] MAC_K7 = 48'h02_4B_37_00_00_6E, MAC_KU = 48'h02_4B_55_00_02_01;
    localparam real TS_P = 3103.03;               // ps, 322.27 MHz
    localparam real RX_P = 2.0 * TS_P * (1.0 - 37e-6);

    // ---------------- clocks: ts, gated tx (32 of 33 edges of ts/2), gated rx ----------------
    reg ts_clk = 0, tx_raw = 0, rx_raw = 0, u_clk = 0;
    always #(TS_P/2) ts_clk = ~ts_clk;
    always @(posedge ts_clk) tx_raw <= ~tx_raw;
    initial begin #1234; forever #(RX_P/2) rx_raw = ~rx_raw; end
    always #2000 u_clk = ~u_clk;
    integer tx_ph = 0, rx_ph = 0;
    reg tx_en = 1, rx_en = 1;
    always @(negedge tx_raw) begin tx_ph = (tx_ph + 1) % 33; tx_en = (tx_ph != 0); end
    always @(negedge rx_raw) begin rx_ph = (rx_ph + 1) % 33; rx_en = (rx_ph != 7); end
    wire tx_clk = tx_raw & tx_en;
    wire rx_clk = rx_raw & rx_en;

    reg rx_rst = 1, tx_rst = 1;
    initial begin #50000; @(posedge rx_clk) rx_rst = 0; @(posedge tx_clk) tx_rst = 0; end

    reg  [63:0] rxd = {8{8'h07}};
    reg  [7:0]  rxc = 8'hFF;
    wire [63:0] txd;  wire [7:0] txc;
    reg  u_req = 0, u_we = 0;  reg [12:2] u_addr = 0;  reg [31:0] u_wdata = 0;
    wire [31:0] u_rdata;

    lat_echo #(.LOCAL_MAC(MAC_K7)) dut (
        .rx_clk(rx_clk), .rx_rst(rx_rst), .rxd(rxd), .rxc(rxc),
        .tx_clk(tx_clk), .tx_rst(tx_rst), .txd(txd), .txc(txc),
        .ts_clk(ts_clk), .u_clk(u_clk), .u_req(u_req), .u_we(u_we), .u_addr(u_addr),
        .u_wdata(u_wdata), .u_rdata(u_rdata), .link(1'b1), .act());

    // ---------------- CRC ----------------
    function automatic [31:0] crc32(input byte d[$]);
        reg [31:0] c;  integer i, j;
        c = 32'hFFFFFFFF;
        foreach (d[i]) begin
            c = c ^ d[i];
            for (j = 0; j < 8; j++) c = c[0] ? (c >> 1) ^ 32'hEDB88320 : c >> 1;
        end
        return ~c;
    endfunction

    // ---------------- RX stream ----------------
    typedef struct { byte b; bit c; } xb_t;
    xb_t q[$];
    byte sent[$][$];          // frames for us, as sent (dst..FCS)
    bit  sent_for_us[$];
    real t_rx[$];             // time of the /S/ byte at the PCS RX output, per frame for us
    integer n_sent = 0, n_other = 0;

    task automatic add_frame(input int len, input bit lane4, input bit for_us, input int seq);
        byte f[$];  reg [31:0] fcs;  int i;
        // dst, src, type, seq, payload
        for (i = 0; i < 6; i++) f.push_back(for_us ? MAC_K7[8*(5-i) +: 8] : 8'hAA);
        for (i = 0; i < 6; i++) f.push_back(MAC_KU[8*(5-i) +: 8]);
        f.push_back(8'h88);  f.push_back(8'hB5);
        for (i = 0; i < 4; i++) f.push_back(seq[8*(3-i) +: 8]);
        while (f.size() < len - 4) f.push_back($urandom);
        fcs = crc32(f);
        for (i = 0; i < 4; i++) f.push_back(fcs[8*i +: 8]);
        // idles so that /S/ lands in lane 0 or 4, at least 12 idle bytes before
        for (i = 0; i < 12; i++) q.push_back('{8'h07, 1});
        while ((q.size() % 8) != (lane4 ? 4 : 0)) q.push_back('{8'h07, 1});
        q.push_back('{8'hFB, 1});
        for (i = 0; i < 6; i++) q.push_back('{8'h55, 0});
        q.push_back('{8'hD5, 0});
        foreach (f[i]) q.push_back('{f[i], 0});
        q.push_back('{8'hFD, 1});
        if (for_us) begin sent.push_back(f); n_sent++; end else n_other++;
        sent_for_us.push_back(for_us);
    endtask

    integer wpos = 0;  // byte index of q[0] in the stream
    always @(posedge rx_clk) begin
        int i;  reg [63:0] d;  reg [7:0] c;
        for (i = 0; i < 8; i++) begin
            if (q.size() > 0) begin
                d[8*i +: 8] = q[0].b;  c[i] = q[0].c;
                if (q[0].c && q[0].b == 8'hFB && sent_for_us[0]) t_rx.push_back($realtime + i * 800.0);
                if (q[0].c && q[0].b == 8'hFB) sent_for_us.pop_front();
                q.pop_front();
            end else begin d[8*i +: 8] = 8'h07; c[i] = 1; end
        end
        rxd <= #100 d;  rxc <= #100 c;      // the PCS output register changes just after the edge
    end

    // ---------------- TX checker ----------------
    bit raw_mode = 0;
    byte cur[$];
    bit  inframe = 0;
    integer n_ok = 0, n_bad = 0;
    real off_tot_sum = 0, off_tot_min = 1e9, off_tot_max = -1e9;
    real off_fst_sum = 0, off_fst_min = 1e9, off_fst_max = -1e9;
    real t_s_out;
    always @(posedge tx_clk) begin
        int i;
        for (i = 0; i < 8; i++) begin
            if (txc[i] && txd[8*i +: 8] == 8'hFB) begin
                inframe = 1;  cur.delete();  t_s_out = $realtime + i * 800.0;
            end else if (inframe && txc[i]) begin
                byte exp[$];  bit ok;  real tt, tr;  int j;
                inframe = 0;
                tt = $realtime + i * 800.0;            // /T/ = end of the last FCS byte
                exp = sent.pop_front();
                tr  = t_rx.pop_front();
                if (!raw_mode) for (j = 0; j < 6; j++) begin
                    exp[j] = MAC_KU[8*(5-j) +: 8];  exp[6+j] = MAC_K7[8*(5-j) +: 8];
                end
                if (!raw_mode) begin
                    byte body[$];  reg [31:0] f;
                    body = exp[0:exp.size()-5];  f = crc32(body);
                    for (j = 0; j < 4; j++) exp[exp.size()-4+j] = f[8*j +: 8];
                end
                // strip preamble from cur
                ok = (cur.size() == exp.size() + 7);
                if (ok) for (j = 0; j < exp.size(); j++) if (cur[7+j] !== exp[j]) ok = 0;
                if (ok) n_ok++; else begin n_bad++; $display("BAD frame %0d: got %0d bytes, exp %0d", n_ok+n_bad, cur.size()-7, exp.size()); end
                lat_true.push_back(tt - tr);  fst_true.push_back(t_s_out - tr);
            end else if (inframe) cur.push_back(txd[8*i +: 8]);
        end
    end
    real lat_true[$], fst_true[$];

    // ---------------- register access ----------------
    task automatic rd(input [15:0] a, output [31:0] v);
        @(posedge u_clk) begin u_req <= 1; u_we <= 0; u_addr <= a[12:2]; end
        @(posedge u_clk) u_req <= 0;
        @(negedge u_clk) v = u_rdata;
    endtask
    task automatic wr(input [15:0] a, input [31:0] v);
        @(posedge u_clk) begin u_req <= 1; u_we <= 1; u_addr <= a[12:2]; u_wdata <= v; end
        @(posedge u_clk) begin u_req <= 0; u_we <= 0; end
    endtask

    // compare per-frame log entries with the true times
    task automatic check_log(input int nfr);
        reg [31:0] w0, w2, nlog;  int i, e;  real tot, fst, o;
        rd(16'h0238, nlog);
        for (i = 0; i < nfr && i < 64; i++) begin
            e = (nlog - nfr + i);
            if (e < 0 || e >= nlog) continue;
            rd(16'h0C00 + 16 * (e % 64), w0);
            rd(16'h0C08 + 16 * (e % 64), w2);
            // measured: ticks + lane offsets (bytes of 0.8 ns)
            tot = w0[15:0] * TS_P + (int'(w2[19:16]) - (w2[20] ? 4 : 0)) * 800.0;
            fst = w0[31:16] * TS_P - (w2[20] ? 4 : 0) * 800.0;
            o = lat_true[lat_true.size() - nfr + i] - tot;
            off_tot_sum += o;  if (o < off_tot_min) off_tot_min = o;  if (o > off_tot_max) off_tot_max = o;
            o = fst_true[fst_true.size() - nfr + i] - fst;
            off_fst_sum += o;  if (o < off_fst_min) off_fst_min = o;  if (o > off_fst_max) off_fst_max = o;
        end
    endtask

    integer errors = 0;
    initial begin
        reg [31:0] v, starts, drops, echoed, uf, nst;  int i, k, nus, nchk;
        nchk = 0;
        #200000;
        for (k = 0; k < 2; k++) begin
            raw_mode = k;
            wr(16'h0210, k ? 32'h8000_0121 : 32'h8000_0120);  // log page in the 0xC00 window
            #20000;
            for (i = 0; i < 300; i++) begin
                int len;  bit us;
                len = (i % 5 == 0) ? 64 : (i % 7 == 0) ? 1518 : 64 + $urandom % 1455;
                us  = raw_mode ? 1 : ($urandom % 8 != 0);
                add_frame(len, $urandom % 2, us, i);
                while (q.size() >= 64) @(posedge rx_clk);
                if (i % 50 == 49 || i == 299) begin
                    while (q.size() != 0) @(posedge rx_clk);  #60000000;    // drain, let the snapshot update
                    nus = 0;
                    check_log(32);
                    nchk += 32;
                end
            end
        end
        #2000000;
        rd(16'h0200, starts);  rd(16'h0204, drops);  rd(16'h0208, echoed);  rd(16'h020C, uf);
        rd(16'h0230, nst);

        $display("starts %0d (sent %0d + other %0d), dropped %0d, echoed %0d, underflow %0d, ok %0d bad %0d",
                 starts, n_sent, n_other, drops, echoed, uf, n_ok, n_bad);
        if (starts != n_sent + n_other || drops != n_other || echoed != n_sent || uf != 0 ||
            n_ok != n_sent || n_bad != 0 || nst != 300) errors++;
        $display("offset true - measured, total: mean %.0f ps, min %.0f, max %.0f (%0d frames)",
                 off_tot_sum / nchk, off_tot_min, off_tot_max, nchk);
        $display("offset true - measured, first: mean %.0f ps, min %.0f, max %.0f",
                 off_fst_sum / nchk, off_fst_min, off_fst_max);
        rd(16'h0214, v);  $display("raw-mode stats: first min %0d max %0d ticks", v[15:0], v[31:16]);
        rd(16'h0218, v);  $display("                total min %0d max %0d ticks", v[15:0], v[31:16]);
        if (errors) $display("FAIL"); else $display("PASS");
        $finish;
    end
    initial begin #(64'd3_000_000_000); $display("TIMEOUT"); $display("FAIL"); $finish; end
endmodule
