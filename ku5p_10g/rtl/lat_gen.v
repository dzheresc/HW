// Echo-latency generator for one ku5p_10g port (used on lane 1, breakout end 2 -> K7 SFP A).
//
// Sends one test frame at a time to the echo partner (k7_echo by R3: dst/src swapped, new FCS;
// or raw mode, frame back unchanged), waits for the reply, then waits GAP cycles and sends the
// next. Frame (bytes on the wire, before the FCS the MAC adds):
//   0..5 dst MAC (cfg_dmac)  6..11 src MAC (local_mac)  12..13 EtherType (cfg_etype)
//   14..17 sequence number, big-endian, from 0  18.. byte n = n[7:0]
// cfg_len is the frame length on the wire including the FCS (64..9000).
//
// Timestamps (tx_clk cycles, 6.4 ns), taken at the XGMII between MAC and PCS:
//   t0  start of our frame leaving (TX /S/)       t0e its terminate (TX /T/)
//   t1  start of the next frame coming back (RX /S/), t2 its terminate (RX /T/)
// RX events cross from rx_clk by a toggle synchronizer: t1 and t2 include its 2-3 cycles.
//   A = t2 - t0  first byte out -> last byte back      B = t1 - t0  first byte out -> first byte back
// The reply is checked on the MAC RX stream (good FCS, same EtherType, sequence and length);
// only then are A and B counted. Anything else with our EtherType ends the wait as "bad";
// frames with other EtherTypes (ARP, IP) are ignored. No reply within cfg_timeout: "lost".
`default_nettype none
module lat_gen (
    input  wire        clk, rst,                 // the port's tx_clk / tx_rst
    // config: quasi-static, already synchronized into clk; set before raising run
    input  wire        cfg_run,                  // 0->1: clear stats, start; 1->0: stop after the frame in flight
    input  wire [13:0] cfg_len,
    input  wire [31:0] cfg_gap,
    input  wire [31:0] cfg_count,                // frames to send, 0 = until run drops
    input  wire [47:0] cfg_dmac,
    input  wire [15:0] cfg_etype,
    input  wire [31:0] cfg_timeout,
    input  wire [47:0] local_mac,
    // frames out (into link_port's aux TX input)
    output reg  [63:0] m_tdata,
    output reg  [7:0]  m_tkeep,
    output wire        m_tvalid,
    input  wire        m_tready,
    output reg         m_tlast,
    // MAC RX stream tap (clk domain): one accepted beat per beat strobe
    input  wire [63:0] r_tdata,
    input  wire [7:0]  r_tkeep,
    input  wire        r_beat,
    input  wire        r_tlast,
    input  wire        r_tuser,
    // XGMII taps
    input  wire [63:0] xgmii_txd,                // clk domain
    input  wire [7:0]  xgmii_txc,
    input  wire        rx_clk,
    input  wire [63:0] xgmii_rxd,                // rx_clk domain
    input  wire [7:0]  xgmii_rxc,
    // stats: 16 x 32 bit snapshot, held 2^16 cycles after each st_tgl flip
    output reg  [511:0] st = 512'd0,
    output reg          st_tgl = 1'b0
);
    function has_ctl; input [63:0] d; input [7:0] c; input [7:0] code; integer k;
        begin has_ctl = 1'b0; for (k = 0; k < 8; k = k + 1) if (c[k] && d[8*k +: 8] == code) has_ctl = 1'b1; end
    endfunction

    // ---- RX /S/ and /T/ events, rx_clk -> clk ----
    reg rs_t = 1'b0, rt_t = 1'b0;
    always @(posedge rx_clk) begin
        if (has_ctl(xgmii_rxd, xgmii_rxc, 8'hFB)) rs_t <= ~rs_t;
        if (has_ctl(xgmii_rxd, xgmii_rxc, 8'hFD)) rt_t <= ~rt_t;
    end
    (* ASYNC_REG = "TRUE" *) reg [2:0] rs_s = 3'd0, rt_s = 3'd0;
    always @(posedge clk) begin rs_s <= {rs_s[1:0], rs_t}; rt_s <= {rt_s[1:0], rt_t}; end
    wire rx_sof = rs_s[2] ^ rs_s[1];
    wire rx_eof = rt_s[2] ^ rt_s[1];
    wire tx_sof = has_ctl(xgmii_txd, xgmii_txc, 8'hFB);
    wire tx_eof = has_ctl(xgmii_txd, xgmii_txc, 8'hFD);

    // ---- state ----
    localparam S_IDLE = 3'd0, S_GAP = 3'd1, S_SEND = 3'd2, S_WAIT = 3'd3;
    reg [2:0]  state = S_IDLE;
    reg        run_q = 1'b0, done = 1'b0;
    reg [31:0] now = 32'd0, cnt = 32'd0, seq = 32'd0;
    reg [10:0] w = 11'd0;                         // word index of the frame being sent
    wire [13:0] flen = (cfg_len < 14'd64 ? 14'd64 : cfg_len > 14'd9000 ? 14'd9000 : cfg_len) - 14'd4;
    wire [10:0] last_w = (flen - 14'd1) >> 3;
    wire [2:0]  last_b = flen[2:0];

    // timestamps of the frame in flight
    reg        got_t0 = 1'b0, got_t0e = 1'b0, got_t1 = 1'b0, got_t2 = 1'b0;
    reg [31:0] t0 = 0, t0e = 0, t1 = 0, t2 = 0;

    // stats
    reg [31:0] n_sent = 0, n_good = 0, n_lost = 0, n_bad = 0;
    reg [31:0] a_last = 0, a_min = 32'hFFFF_FFFF, a_max = 0, b_last = 0, b_min = 32'hFFFF_FFFF, b_max = 0, ser_last = 0;
    reg [47:0] a_sum = 0, b_sum = 0;

    // reply parser
    reg [10:0] rw = 11'd0;                        // word index in the received frame
    reg [13:0] rbytes = 14'd0;
    reg        r_et_ok = 1'b0, r_seq_ok = 1'b0;
    reg [15:0] r_seq_hi = 16'd0;
    integer k;
    reg [3:0]  nb;
    always @* begin nb = 4'd0; for (k = 0; k < 8; k = k + 1) nb = nb + r_tkeep[k]; end

    // frame words
    function [7:0] pat; input [10:0] wi; input [2:0] j; pat = {wi[4:0], j}; endfunction
    always @* begin
        case (w)
            11'd0: m_tdata = {local_mac[39:32], local_mac[47:40], cfg_dmac[7:0], cfg_dmac[15:8],
                              cfg_dmac[23:16], cfg_dmac[31:24], cfg_dmac[39:32], cfg_dmac[47:40]};
            11'd1: m_tdata = {seq[23:16], seq[31:24], cfg_etype[7:0], cfg_etype[15:8],
                              local_mac[7:0], local_mac[15:8], local_mac[23:16], local_mac[31:24]};
            11'd2: m_tdata = {pat(w,7), pat(w,6), pat(w,5), pat(w,4), pat(w,3), pat(w,2), seq[7:0], seq[15:8]};
            default: m_tdata = {pat(w,7), pat(w,6), pat(w,5), pat(w,4), pat(w,3), pat(w,2), pat(w,1), pat(w,0)};
        endcase
        m_tlast = (w == last_w);
        m_tkeep = (m_tlast && last_b != 3'd0) ? ((8'd1 << last_b) - 8'd1) : 8'hFF;
    end
    assign m_tvalid = (state == S_SEND);

    always @(posedge clk) begin
        now   <= now + 1'b1;
        run_q <= cfg_run;
        if (rst) begin
            state <= S_IDLE;  done <= 1'b0;
        end else begin
            // timestamps (first event of each kind after the send started)
            if (state == S_SEND || state == S_WAIT) begin
                if (tx_sof && !got_t0) begin t0 <= now; got_t0 <= 1'b1; end
                if (tx_eof && got_t0 && !got_t0e) begin t0e <= now; got_t0e <= 1'b1; end
                if (rx_sof && got_t0 && !got_t1) begin t1 <= now; got_t1 <= 1'b1; end
                if (rx_eof && got_t1 && !got_t2) begin t2 <= now; got_t2 <= 1'b1; end
            end
            // reply parser (always tracks frame boundaries)
            if (r_beat) begin
                rw <= r_tlast ? 11'd0 : rw + 1'b1;
                rbytes <= r_tlast ? 14'd0 : rbytes + nb;
                if (rw == 11'd1) begin
                    r_et_ok  <= {r_tdata[39:32], r_tdata[47:40]} == cfg_etype;
                    r_seq_hi <= {r_tdata[55:48], r_tdata[63:56]};
                end
                if (rw == 11'd2) r_seq_ok <= {r_seq_hi, r_tdata[7:0], r_tdata[15:8]} == seq;
            end
            case (state)
                S_IDLE: if (cfg_run && !run_q) begin
                    n_sent <= 0; n_good <= 0; n_lost <= 0; n_bad <= 0;
                    a_last <= 0; a_min <= 32'hFFFF_FFFF; a_max <= 0; a_sum <= 0;
                    b_last <= 0; b_min <= 32'hFFFF_FFFF; b_max <= 0; b_sum <= 0; ser_last <= 0;
                    seq <= 0; cnt <= 0; done <= 1'b0; state <= S_GAP;
                end
                S_GAP: begin
                    cnt <= cnt + 1'b1;
                    if (!cfg_run || (cfg_count != 0 && n_sent == cfg_count)) begin
                        done <= 1'b1; state <= S_IDLE;
                    end else if (cnt >= cfg_gap) begin
                        w <= 11'd0; got_t0 <= 1'b0; got_t0e <= 1'b0; got_t1 <= 1'b0; got_t2 <= 1'b0;
                        state <= S_SEND;
                    end
                end
                S_SEND: if (m_tready) begin
                    w <= w + 1'b1;
                    if (m_tlast) begin n_sent <= n_sent + 1'b1; cnt <= 0; state <= S_WAIT; end
                end
                S_WAIT: begin
                    cnt <= cnt + 1'b1;
                    // a frame with our EtherType ends the wait (good or bad); others are ignored.
                    // Frames are >= 60 bytes, so EtherType and sequence are parsed by the last beat.
                    if (r_beat && r_tlast && rw >= 11'd3) begin
                        if (r_et_ok) begin
                            if (!r_tuser && r_seq_ok && rbytes + nb == flen && got_t2) begin
                                n_good <= n_good + 1'b1;
                                a_last <= t2 - t0;  b_last <= t1 - t0;  ser_last <= t0e - t0;
                                a_sum  <= a_sum + (t2 - t0);  b_sum <= b_sum + (t1 - t0);
                                if (t2 - t0 < a_min) a_min <= t2 - t0;
                                if (t2 - t0 > a_max) a_max <= t2 - t0;
                                if (t1 - t0 < b_min) b_min <= t1 - t0;
                                if (t1 - t0 > b_max) b_max <= t1 - t0;
                            end else n_bad <= n_bad + 1'b1;
                            seq <= seq + 1'b1; cnt <= 0; state <= S_GAP;
                        end
                    end else if (cnt >= cfg_timeout) begin
                        n_lost <= n_lost + 1'b1; seq <= seq + 1'b1; cnt <= 0; state <= S_GAP;
                    end
                end
                default: state <= S_IDLE;
            endcase
        end
    end

    // snapshot for the register clock
    reg [15:0] snap = 16'd0;
    always @(posedge clk) begin
        snap <= snap + 1'b1;
        if (&snap) begin
            st <= {{29'd0, state == S_WAIT, done, state != S_IDLE}, ser_last,
                   {16'd0, b_sum[47:32]}, b_sum[31:0], b_max, b_min, b_last,
                   {16'd0, a_sum[47:32]}, a_sum[31:0], a_max, a_min, a_last,
                   n_bad, n_lost, n_good, n_sent};
            st_tgl <= ~st_tgl;
        end
    end
endmodule
`default_nettype wire
