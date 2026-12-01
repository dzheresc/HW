// lat_echo: cut-through 10G echo with latency measurement (k7_echo, SFP A).
//
// Datapath (no MAC, no store-and-forward), XGMII 64-bit:
//   RX (rx_clk, this port's recovered PCS clock):
//     aligner   - a start in lane 4 is realigned to lane 0 (combinational, no extra cycle)
//     lookahead - one aligned word of delay, needed to
//                 * decide before the start word goes out whether the frame is for us
//                   (destination MAC == LOCAL_MAC, known one word after /S/)
//                 * swap destination and source MAC (the source MAC ends in the next word)
//                 * place the new FCS (the /T/ position is known one word ahead)
//     The FCS is recomputed on the fly over the outgoing bytes (8 parallel CRC widths).
//   async FIFO (16 words, Gray pointers) into tx_clk (gated TX PCS clock)
//   TX: words leave as soon as the FIFO is not empty; idles between frames.
//   Raw mode (CTRL[0]=1): every frame is sent back unchanged, straight from the aligner
//   (no lookahead, no filter, original FCS): one RX cycle less.
//
// Measurement, in ts_clk (TXUSRCLK, 322.27 MHz, 3.103 ns, ungated, phase-locked to tx_clk):
//   RX: /S/ seen at the PCS RX XGMII output -> toggle -> 2-flop sync -> timestamp
//   TX: /S/ and /T/ words loaded into the TX XGMII register (synchronous to ts_clk)
//   first = TX /S/ - RX /S/,  total = TX /T/ - RX /S/  (ticks; the host adds lane offsets
//   and the synchroniser bias, see README)
//   Per-frame log (last 64), min/max/sum of both, histogram of `first` (256 one-tick bins).
//
// Registers (u_clk, read data valid one cycle after u_req; byte offsets):
//   0x200 RX_STARTS  frames started on RX (all /S/)      0x204 DROPPED  not for LOCAL_MAC
//   0x208 ECHOED     frames sent back (live)         0x20C UNDERFLOW TX FIFO ran dry mid-frame
//   0x210 CTRL  RW   [0] raw mode  [5:4] TX prefill: a frame starts once [5:4]+1 words are
//                    buffered (reset 2)  write [31]=1 clears stats, histogram and log
//   0x214.. stats below: snapshot every 51 us
//   0x214 FIRST [15:0] min [31:16] max     0x218 TOTAL [15:0] min [31:16] max
//   0x21C FIRST_SUM [31:0]  0x220 FIRST_SUM [47:32]  0x224 TOTAL_SUM [31:0]  0x228 TOTAL_SUM [47:32]
//   0x22C LINK [0]    0x230 STAT_COUNT frames in min/max/sum/histogram since clear
//   0x234 TICK_PS 3103   0x238 LOG_COUNT log entries written (= ECHOED, never cleared)   0x23C MAGIC "ECHO"
//   CTRL [8] selects what the window 0xC00..0xFFF shows (BAR0 is 4 KB):
//   page 0: HIST[i] at 0xC00 + 4 i, frames with first == i ticks (i = 255: >= 255)
//   page 1: LOG, entry i (i = n mod 64) at 0xC00 + 16 i:
//     +0 [15:0] total [31:16] first  +4 seq (payload bytes 0..3, big-endian)
//     +8 [13:0] frame bytes dst..FCS [19:16] /T/ lane on TX [20] RX /S/ was in lane 4
//        [21] underflow [22] raw mode   +C [15:0] entry number n [31:16] RX timestamp
`default_nettype none
module lat_echo #(
    parameter [47:0] LOCAL_MAC = 48'h02_4B_37_00_00_6E
) (
    input  wire        rx_clk, rx_rst,
    input  wire [63:0] rxd,
    input  wire [7:0]  rxc,
    input  wire        tx_clk, tx_rst,
    output reg  [63:0] txd = {8{8'h07}},
    output reg  [7:0]  txc = 8'hFF,
    input  wire        ts_clk,
    input  wire        u_clk,
    input  wire        u_req, u_we,
    input  wire [12:2] u_addr,
    input  wire [31:0] u_wdata,
    output wire [31:0] u_rdata,
    input  wire        link,          // any domain
    output reg         act = 1'b0     // ts domain, toggles about every 50 ms while echoing
);
    localparam [7:0] XS = 8'hFB, XT = 8'hFD, XI = 8'h07, XE = 8'hFE;

    // destination MAC as it appears in lanes 0..5 of the word after the preamble
    function [47:0] mac_wire(input [47:0] m);
        integer i;
        for (i = 0; i < 6; i = i + 1) mac_wire[8*i +: 8] = m[8*(5-i) +: 8];
    endfunction
    localparam [47:0] MAC_W = mac_wire(LOCAL_MAC);

    // lane of the first control character (8 if none)
    function [3:0] first_ctl(input [7:0] c);
        integer i;
        begin
            first_ctl = 4'd8;
            for (i = 7; i >= 0; i = i - 1) if (c[i]) first_ctl = i;
        end
    endfunction

    // ---------------- control from u_clk ----------------
    reg cfg_raw = 1'b0, clr_tgl = 1'b0;
    reg [1:0] cfg_pf = 2'd2;          // TX starts a frame once cfg_pf + 1 words are in the FIFO
    reg       cfg_page = 1'b0;        // 0xC00 window: 0 histogram, 1 log
    always @(posedge u_clk) if (u_req && u_we && u_addr == 11'h084) begin
        cfg_raw <= u_wdata[0];
        cfg_pf  <= u_wdata[5:4];
        cfg_page <= u_wdata[8];
        if (u_wdata[31]) clr_tgl <= ~clr_tgl;
    end
    (* ASYNC_REG = "TRUE" *) reg [1:0] raw_rs = 2'b00;
    always @(posedge rx_clk) raw_rs <= {raw_rs[0], cfg_raw};
    wire raw = raw_rs[1];

    // =====================================================================
    // RX
    // =====================================================================
    reg [63:0] r1 = {8{XI}};
    reg [7:0]  r1c = 8'hFF;
    always @(posedge rx_clk) begin r1 <= rxd; r1c <= rxc; end

    wire r_st0 = rxc[0] && rxd[7:0]   == XS;
    wire r_st4 = rxc[4] && rxd[39:32] == XS;

    reg inf = 1'b0, pend = 1'b0, sh = 1'b0;
    wire first_now = (~inf & ~pend & r_st0) | pend;
    wire av        = first_now | inf;
    wire use_sh    = pend | (inf & sh);
    wire [63:0] ad = use_sh ? {rxd[31:0], r1[63:32]} : rxd;
    wire [7:0]  ac = use_sh ? {rxc[3:0], r1c[7:4]}   : rxc;
    wire a_term    = inf & ~first_now & (|ac);
    wire [3:0] ta  = first_ctl(ac);

    reg sof_tgl = 1'b0;               // flips on every /S/ seen at the PCS output
    always @(posedge rx_clk) begin
        sof_tgl <= sof_tgl ^ (r_st0 | r_st4);
        if (rx_rst) begin
            inf <= 1'b0;  pend <= 1'b0;  sh <= 1'b0;
        end else if (~inf & ~pend) begin
            if (r_st0)      begin inf  <= 1'b1; sh <= 1'b0; end
            else if (r_st4) begin pend <= 1'b1; sh <= 1'b1; end
        end else if (pend) begin
            pend <= 1'b0;  inf <= 1'b1;
        end else if (a_term) inf <= 1'b0;
    end

    // lookahead register
    reg [63:0] hd = 0;  reg [7:0] hc = 8'hFF;
    reg hv = 1'b0, hfirst = 1'b0, hterm = 1'b0, hsh = 1'b0;
    reg [3:0] hidx = 4'd0;
    always @(posedge rx_clk) begin
        hv <= av & ~rx_rst;  hd <= ad;  hc <= ac;  hfirst <= first_now;  hterm <= a_term;  hsh <= use_sh;
        if (av) hidx <= first_now ? 4'd0 : (hidx == 4'd15 ? 4'd15 : hidx + 4'd1);
    end
    wire [3:0] th = first_ctl(hc);

    // swap mode: processing of the word in h, with the next aligned word (ad) as lookahead
    reg  [63:0] d1 = 0;               // original word 1 (destination MAC, source bytes 0..1)
    reg  [31:0] crc = 32'hFFFFFFFF;
    reg  [23:0] rem = 0;              // FCS bytes left for the /T/ word
    reg         fwd = 1'b0;
    wire        acc = (ad[47:0] == MAC_W);

    reg  [63:0] pre;                  // outgoing word before the FCS goes in
    always @* case (hidx)
        4'd0:    pre = hd;
        4'd1:    pre = {hd[15:0], ad[31:0], hd[63:48]};
        4'd2:    pre = {hd[63:32], d1[47:16]};
        default: pre = hd;
    endcase

    reg [3:0] n;                      // bytes of `pre` covered by the FCS
    always @* begin
        if (hterm)                   n = (th >= 4'd4) ? th - 4'd4 : 4'd0;
        else if (a_term && ta < 4'd4) n = 4'd4 + ta;
        else                         n = 4'd8;
    end

    wire [31:0] crc_n [0:8];
    assign crc_n[0] = crc;
    genvar k;
    generate for (k = 1; k <= 8; k = k + 1) begin : crcw
        lfsr #(.LFSR_WIDTH(32), .LFSR_POLY(32'h4c11db7), .LFSR_CONFIG("GALOIS"),
               .LFSR_FEED_FORWARD(0), .REVERSE(1), .DATA_WIDTH(8*k), .STYLE("AUTO"))
        u_crc (.data_in(pre[0 +: 8*k]), .state_in(crc), .data_out(), .state_out(crc_n[k]));
    end endgenerate
    wire [31:0] crc_next = crc_n[n];
    wire [31:0] fcs      = ~crc_next;

    reg [63:0] po;                    // outgoing word
    integer b;
    always @* begin
        po = pre;
        if (hidx != 4'd0) begin
            if (hterm) begin
                if (th >= 4'd4) begin
                    for (b = 0; b < 4; b = b + 1) po[8*(th-4+b) +: 8] = fcs[8*b +: 8];
                end else begin
                    for (b = 0; b < 3; b = b + 1) if (b < th) po[8*b +: 8] = rem[8*b +: 8];
                end
            end else if (a_term && ta < 4'd4) begin
                for (b = 0; b < 4; b = b + 1) if (4 + ta + b < 8) po[8*(4+ta+b) +: 8] = fcs[8*b +: 8];
            end
        end
    end

    // FIFO write
    reg [74:0] wdat;
    reg        wen;
    always @* begin
        if (raw) begin
            wen  = av;
            wdat = {use_sh, a_term, first_now, ac, ad};
        end else begin
            wen  = hv & (hfirst ? acc : fwd);
            wdat = {hsh, hterm, hfirst, hc, po};
        end
    end

    // acc_tgl flips once per frame written into the FIFO, at least one RX cycle after sof_tgl:
    // the two cross into ts_clk through separate synchronisers, and when they flip on the same
    // edge (raw mode) they can arrive a tick apart in either order, which paired the frame with
    // the previous frame's timestamp (seen on hardware in 0x00060000).
    reg acc_tgl = 1'b0;
    reg raw_acc_d = 1'b0;
    reg drop_ev = 1'b0;
    always @(posedge rx_clk) begin
        drop_ev <= 1'b0;
        raw_acc_d <= raw & wen & wdat[72];
        if (hv) begin
            if (hfirst) begin
                fwd <= acc;
                crc <= 32'hFFFFFFFF;
                drop_ev <= ~raw & ~acc;
            end else begin
                crc <= crc_next;
                if (a_term && ta < 4'd4) rem <= fcs >> (8 * (4 - ta));
            end
            if (hidx == 4'd1) d1 <= hd;
        end
        if ((~raw & wen & wdat[72]) | raw_acc_d) acc_tgl <= ~acc_tgl;
    end

    // ---------------- async FIFO rx_clk -> tx_clk ----------------
    reg [74:0] mem [0:15];
    reg [4:0]  wb = 0, wg = 0;
    always @(posedge rx_clk) begin
        if (rx_rst) begin
            wb <= 0;  wg <= 0;
        end else if (wen) begin
            mem[wb[3:0]] <= wdat;
            wb <= wb + 5'd1;
            wg <= (wb + 5'd1) ^ ((wb + 5'd1) >> 1);
        end
    end
    (* ASYNC_REG = "TRUE" *) reg [4:0] wg1 = 0, wg2 = 0;
    reg [4:0] rb = 0, rg = 0;
    always @(posedge tx_clk) begin wg1 <= wg; wg2 <= wg1; end
    wire        ne = (rg != wg2);
    wire [4:0]  wb2 = {wg2[4], wg2[4]^wg2[3], ^wg2[4:2], ^wg2[4:1], ^wg2[4:0]};
    (* ASYNC_REG = "TRUE" *) reg [1:0] pf_s0 = 2'd2, pf_s1 = 2'd2;
    always @(posedge tx_clk) begin pf_s0 <= cfg_pf; pf_s1 <= pf_s0; end
    wire [4:0]  lvl = wb2 - rb;
    // start a frame only with some words in hand: both PCS clocks skip one edge in 33, at
    // different times, so a reader right behind the writer would run dry inside the frame
    wire        go = (lvl > {3'd0, pf_s1});
    wire [74:0] q  = mem[rb[3:0]];
    wire        q_first = q[72], q_term = q[73], q_sh = q[74];
    wire [3:0]  q_t = first_ctl(q[71:64]);

    // =====================================================================
    // TX
    // =====================================================================
    reg infr = 1'b0, tx_sof_tgl = 1'b0, tx_eof_tgl = 1'b0, uf_ev = 1'b0, f_sh = 1'b0;
    reg [3:0]  widx = 0;
    reg [13:0] len = 0;
    reg [31:0] seq = 0;
    // frame info, held from /T/ until the next /T/
    reg [13:0] e_len = 0;  reg [31:0] e_seq = 0;  reg [3:0] e_tl = 0;  reg e_sh = 0, e_uf = 0;

    (* ASYNC_REG = "TRUE" *) reg [1:0] raw_ts = 2'b00;
    wire [4:0] rb1 = rb + 5'd1;
    always @(posedge tx_clk) begin
        txd   <= {8{XI}};
        txc   <= 8'hFF;
        uf_ev <= 1'b0;
        if (tx_rst) begin
            rb <= 0;  rg <= 0;  infr <= 1'b0;
        end else if (!infr) begin
            if (ne && (go || !q_first)) begin
                rb <= rb1;  rg <= rb1 ^ (rb1 >> 1);
                if (q_first) begin
                    txd <= q[63:0];  txc <= q[71:64];
                    infr <= 1'b1;  tx_sof_tgl <= ~tx_sof_tgl;
                    widx <= 4'd0;  len <= 14'd0;  f_sh <= q_sh;
                end
            end
        end else begin
            if (ne) begin
                rb <= rb1;  rg <= rb1 ^ (rb1 >> 1);
                txd <= q[63:0];  txc <= q[71:64];
                if (widx != 4'd15) widx <= widx + 4'd1;
                if (widx == 4'd1) seq[31:16] <= {q[55:48], q[63:56]};
                if (widx == 4'd2) seq[15:0]  <= {q[7:0], q[15:8]};
                if (q_term) begin
                    infr  <= 1'b0;  tx_eof_tgl <= ~tx_eof_tgl;
                    e_len <= len + q_t;  e_tl <= q_t;  e_sh <= f_sh;  e_uf <= 1'b0;
                    e_seq <= (widx == 4'd2) ? {seq[31:16], q[7:0], q[15:8]} : seq;
                end else len <= len + 14'd8;
            end else begin
                // ran dry inside a frame: end it with an error, drop the rest of it
                txd <= {{7{XI}}, XE};  txc <= 8'hFF;
                infr <= 1'b0;  tx_eof_tgl <= ~tx_eof_tgl;  uf_ev <= 1'b1;
                e_len <= len;  e_tl <= 4'd0;  e_sh <= f_sh;  e_uf <= 1'b1;  e_seq <= seq;
            end
        end
    end
    // words of a frame cut short by an underflow are skipped above (not q_first while !infr)
    // widx counts the words after the start word: 1 = word 2 of the frame (seq bytes 0..1 in
    // lanes 6..7), 2 = word 3 (seq bytes 2..3 in lanes 0..1).

    // =====================================================================
    // Timestamps and statistics (ts_clk)
    // =====================================================================
    reg [15:0] T = 0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] rs = 0, as = 0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] cs = 0;
    reg [1:0] ts_s = 0, te_s = 0;
    always @(posedge ts_clk) begin
        T  <= T + 16'd1;
        rs <= {rs[1:0], sof_tgl};
        as <= {as[1:0], acc_tgl};
        cs <= {cs[1:0], clr_tgl};
        ts_s <= {ts_s[0], tx_sof_tgl};
        te_s <= {te_s[0], tx_eof_tgl};
        raw_ts <= {raw_ts[0], cfg_raw};
    end
    wire rx_sof_ev = rs[2] ^ rs[1];
    wire rx_acc_ev = as[2] ^ as[1];
    wire clr_ev    = cs[2] ^ cs[1];
    wire tx_sof_ev = ts_s[1] ^ ts_s[0];
    wire tx_eof_ev = te_s[1] ^ te_s[0];

    reg [15:0] hold = 0, rx_t = 0, v_first = 0;
    reg [15:0] tq [0:3];
    reg [1:0]  tq_w = 0, tq_r = 0;
    wire [15:0] first_v = T - tq[tq_r];
    wire [15:0] total_v = T - rx_t;

    reg [15:0] fmin = 16'hFFFF, fmax = 0, tmin = 16'hFFFF, tmax = 0;
    reg [47:0] fsum = 0, tsum = 0;
    reg [31:0] nstat = 0, nlog = 0;   // nlog: entries written, never cleared (log index)
    reg [31:0] lw0 = 0, lw1 = 0, lw2 = 0, lw3 = 0;
    reg        lwe = 1'b0;
    reg [5:0]  lwa = 0;

    // histogram (BRAM, read-modify-write on one port, read by u_clk on the other)
    reg [31:0] hist [0:255];
    reg [7:0]  ha = 0;
    reg [31:0] hq = 0;
    reg        h1 = 1'b0, h2 = 1'b0, hclr = 1'b1;
    reg [8:0]  hc_cnt = 0;
    always @(posedge ts_clk) begin
        hq <= hist[ha];
        if (hclr)    hist[ha] <= 32'd0;
        else if (h2) hist[ha] <= hq + 32'd1;
    end

    reg [21:0] act_cnt = 0;
    reg        seen = 1'b0;
    always @(posedge ts_clk) begin
        lwe <= 1'b0;
        h2  <= h1;  h1 <= 1'b0;
        if (rx_sof_ev) hold <= T;
        if (rx_acc_ev) begin tq[tq_w] <= rx_sof_ev ? T : hold;  // raw mode: same tick as /S/
            tq_w <= tq_w + 2'd1; end
        if (tx_sof_ev) begin
            rx_t <= tq[tq_r];  v_first <= first_v;  tq_r <= tq_r + 2'd1;
        end
        if (tx_eof_ev) begin
            lwe <= 1'b1;  lwa <= nlog[5:0];  nlog <= nlog + 32'd1;
            lw0 <= {v_first, total_v};
            lw1 <= e_seq;
            lw2 <= {9'd0, raw_ts[1], e_uf, e_sh, e_tl, 2'b00, e_len};
            lw3 <= {rx_t, nlog[15:0]};
            if (!e_uf) begin
                nstat <= nstat + 32'd1;
                if (v_first < fmin) fmin <= v_first;
                if (v_first > fmax) fmax <= v_first;
                if (total_v < tmin) tmin <= total_v;
                if (total_v > tmax) tmax <= total_v;
                fsum <= fsum + v_first;
                tsum <= tsum + total_v;
                if (!hclr) begin ha <= (v_first > 16'd255) ? 8'd255 : v_first[7:0]; h1 <= 1'b1; end
            end
            seen <= 1'b1;
        end
        if (hclr) begin
            ha <= hc_cnt[7:0];
            hc_cnt <= hc_cnt + 9'd1;
            if (hc_cnt == 9'd256) begin hclr <= 1'b0; hc_cnt <= 0; end
        end
        if (clr_ev) begin
            fmin <= 16'hFFFF;  fmax <= 0;  tmin <= 16'hFFFF;  tmax <= 0;
            fsum <= 0;  tsum <= 0;  nstat <= 0;
            hclr <= 1'b1;  hc_cnt <= 0;
        end
        act_cnt <= act_cnt + 22'd1;
        if (&act_cnt) begin act <= seen ? ~act : 1'b0; seen <= 1'b0; end
    end

    reg [31:0] log0 [0:63], log1 [0:63], log2 [0:63], log3 [0:63];
    always @(posedge ts_clk) if (lwe) begin
        log0[lwa] <= lw0;  log1[lwa] <= lw1;  log2[lwa] <= lw2;  log3[lwa] <= lw3;
    end

    // snapshot of the ts-domain values for u_clk, every 2^14 ticks (51 us)
    reg [13:0] sn_cnt = 0;
    reg        sn_tgl = 1'b0;
    reg [31:0] s_fmm = 0, s_tmm = 0, s_nstat = 0;
    reg [47:0] s_fsum = 0, s_tsum = 0;
    always @(posedge ts_clk) begin
        sn_cnt <= sn_cnt + 14'd1;
        if (&sn_cnt) begin
            s_fmm <= {fmax, fmin};  s_tmm <= {tmax, tmin};
            s_fsum <= fsum;  s_tsum <= tsum;
            s_nstat <= nstat;
            sn_tgl <= ~sn_tgl;
        end
    end

    // =====================================================================
    // Counters from the RX and TX domains, register read (u_clk)
    // =====================================================================
    wire [31:0] c_starts, c_drop, c_uf;
    reg r1_tgl = 1'b0;
    always @(posedge rx_clk) r1_tgl <= sof_tgl;
    gray_cnt g0 (.sclk(rx_clk), .ev(sof_tgl ^ r1_tgl), .dclk(u_clk), .cnt(c_starts));
    gray_cnt g1 (.sclk(rx_clk), .ev(drop_ev),          .dclk(u_clk), .cnt(c_drop));
    gray_cnt g2 (.sclk(tx_clk), .ev(uf_ev),            .dclk(u_clk), .cnt(c_uf));
    wire [31:0] c_echo;               // = log entries written (live)
    gray_cnt g3 (.sclk(ts_clk), .ev(tx_eof_ev),        .dclk(u_clk), .cnt(c_echo));

    (* ASYNC_REG = "TRUE" *) reg [2:0] su = 0;
    (* ASYNC_REG = "TRUE" *) reg [1:0] lu = 0;
    reg [31:0] u_fmm = 0, u_tmm = 0, u_nstat = 0;
    reg [47:0] u_fsum = 0, u_tsum = 0;
    always @(posedge u_clk) begin
        su <= {su[1:0], sn_tgl};
        lu <= {lu[0], link};
        if (su[2] != su[1]) begin
            u_fmm <= s_fmm;  u_tmm <= s_tmm;  u_fsum <= s_fsum;  u_tsum <= s_tsum;
            u_nstat <= s_nstat;
        end
    end

    reg [31:0] rq = 0, hist_q = 0, log_q = 0;
    reg [1:0]  rsel = 0;
    wire [5:0] le = u_addr[9:4];
    always @(posedge u_clk) begin
        hist_q <= hist[u_addr[9:2]];
        case (u_addr[3:2])
            2'd0: log_q <= log0[le];
            2'd1: log_q <= log1[le];
            2'd2: log_q <= log2[le];
            default: log_q <= log3[le];
        endcase
        if (u_req) begin
            rsel <= (u_addr[11:10] != 2'b11) ? 2'd0 : cfg_page ? 2'd2 : 2'd1;
            case (u_addr[5:2])
                4'h0: rq <= c_starts;
                4'h1: rq <= c_drop;
                4'h2: rq <= c_echo;
                4'h3: rq <= c_uf;
                4'h4: rq <= {23'd0, cfg_page, 2'd0, cfg_pf, 3'd0, cfg_raw};
                4'h5: rq <= u_fmm;
                4'h6: rq <= u_tmm;
                4'h7: rq <= u_fsum[31:0];
                4'h8: rq <= {16'd0, u_fsum[47:32]};
                4'h9: rq <= u_tsum[31:0];
                4'hA: rq <= {16'd0, u_tsum[47:32]};
                4'hB: rq <= {31'd0, lu[1]};
                4'hC: rq <= u_nstat;
                4'hD: rq <= 32'd3103;
                4'hE: rq <= c_echo;
                default: rq <= 32'h4543484F;   // "ECHO"
            endcase
        end
    end
    assign u_rdata = (rsel == 2'd1) ? hist_q : (rsel == 2'd2) ? log_q : rq;
endmodule

// Event counter in sclk, read as a binary count in dclk (Gray-coded crossing).
module gray_cnt (
    input  wire sclk, input wire ev,
    input  wire dclk, output reg [31:0] cnt = 0
);
    reg [31:0] c = 0, g = 0;
    always @(posedge sclk) begin
        c <= c + ev;
        g <= c ^ (c >> 1);
    end
    (* ASYNC_REG = "TRUE" *) reg [31:0] g1 = 0, g2 = 0;
    function [31:0] g2b(input [31:0] g);
        integer i;
        begin
            g2b[31] = g[31];
            for (i = 30; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ g[i];
        end
    endfunction
    always @(posedge dclk) begin g1 <= g; g2 <= g1; cnt <= g2b(g2); end
endmodule
`default_nettype wire
