// strategy.cpp - k7_trader fair-value strategy core (Vitis HLS 2024.2). See README.md.
// One call = one event: a parameter write (prm, served first) or one input message (in). ap_ctrl_none: the
// hardware restarts the body at once and waits until one of the two streams has data.
// Rules: architecture.md "Strategy core: interface and exact rules"; bit-exact against k7_trader/model.
#include "st_types.h"

using namespace st;

// ---- state ---------------------------------------------------------------------------------------------
// Per-symbol state as statics (registers). The global parameters (kill, user, rate, ack) are copied into a local
// per event and used from there: read as statics, HLS 2024.2 hoisted their loads above the same event's param store
// in the ap_ctrl_none RTL (a USER write, then a fire with the old user). Checked by the ap_ctrl_none RTL test
// (rtl/, ./run.sh rtl), which also caught the other stale-state cases this structure avoids.
static ap_uint<32> p_fv[NSYM], p_edge[NSYM];
static ap_int<35> p_lo[NSYM], p_hi[NSYM];  // fv - edge, fv + edge: computed at the write, off the 'Q' path
static ap_uint<20> p_clip[NSYM];
static ap_uint<31> p_maxpos[NSYM];
static bool p_enable[NSYM];
static bool kill_sw;
static ap_uint<16> user_id = 100;
static ap_uint<32> rate = 1;
static ap_uint<64> ack_ns = 1000000;  // ack_timeout_us * 1000 (reset 1000 us); 0 = no timeout
static bool tdis[NSYM];               // timed out: disabled until the next enable write
// last 'Q' per symbol, as the fields the core uses: flags 8, bid px/qty, ask px/qty (4 x 32), ts 64 = 200 bits
// (not the whole 256-bit message: narrower, and less fanout on its load enable). The 0x10 record's msg is rebuilt
// from these; a 'Q''s reserved bytes are 0 on the wire (protocol.md), so the rebuilt message equals the received one.
static ap_uint<200> top[NSYM];
static bool known[NSYM];
// position per symbol, 64-bit, packed (symbol s at [64s +: 64]); kept packed like the edges, see fill()
static ap_uint<256> pos64_pk;
// max_pos - pos (buy room) and max_pos + pos (sell room), kept up to date at every max_pos write and fill, so
// the 'Q' path has no 64-bit add
static ap_int<64> room_b[NSYM], room_s[NSYM];
static ap_uint<4> last_dec[NSYM];     // reason of the last 0x10 record written (dedup), 0 = none
// outstanding order
static bool o_act[NSYM];
static ap_uint<32> o_tok[NSYM], o_filled[NSYM], o_fv[NSYM];
static ap_uint<1> o_sell[NSYM];
static ap_uint<64> o_sent[NSYM];
// last timed-out order (its late responses still count)
static bool l_act[NSYM];
static ap_uint<32> l_tok[NSYM], l_fv[NSYM];
static ap_uint<1> l_sell[NSYM];
// rate window (index = now_ms, as in the model's floor(now / 1 ms); reset: none) and token
static bool win_ok;
static ap_uint<64> window;
static ap_uint<32> in_window;
static ap_uint<32> next_token = 1;
static ap_uint<32> cnt_timeouts, cnt_late, cnt_unmatched;
// the status outputs as packed registers, updated where they change (a fill) and copied to the ports at the end of
// every event (packing pos / eb / es there made HLS load all 12 values into wide registers with one high-fanout
// enable, the OOC critical path; the ports are written every event so co-sim sees them per transaction)
static ap_uint<128> pos_pk;
static ap_uint<256> eb_pk, es_pk;


struct Glob { bool kill; ap_uint<16> user; ap_uint<32> rate; ap_uint<64> ack_ns; };
struct Status { ap_uint<128>* pos_o; ap_uint<256>* eb_o; ap_uint<256>* es_o; ap_uint<32>* n_to; ap_uint<32>* n_late; ap_uint<32>* n_unm; };

static void log_put(hls::stream<log_word>& lg, ap_uint<8> kind, ap_uint<16> code, ap_uint<32> w20,
                    ap_uint<16> w24, ap_uint<32> aux, msg_t m) {
#pragma HLS INLINE
  log_word r = 0;
  r(79, 72) = kind; r(111, 96) = code;
  r(191, 160) = w20; r(207, 192) = w24; r(255, 224) = aux; r(511, 256) = m;
  lg.write(r);
}

// The 4 compares run in parallel; the rare hits are handled (and logged in symbol order) after.
static void check_timeouts(const Glob& g, hls::stream<log_word>& lg, ap_uint<64> now, Status& o) {
#pragma HLS INLINE
  ap_uint<NSYM> hit = 0;
  for (int s = 0; s < NSYM; s++) {
#pragma HLS UNROLL
    hit[s] = g.ack_ns != 0 && o_act[s] && ap_uint<64>(now - o_sent[s]) > g.ack_ns;
  }
  if (hit == 0) return;
  for (int s = 0; s < NSYM; s++) {
#pragma HLS UNROLL
    if (hit[s]) {
      cnt_timeouts++;
      log_put(lg, K_ERR, E_TIMEOUT, o_tok[s], s, o_filled[s], 0);
      l_act[s] = true; l_tok[s] = o_tok[s]; l_sell[s] = o_sell[s]; l_fv[s] = o_fv[s];
      o_act[s] = false;
      tdis[s] = true;
    }
  }
}

// One evaluation of symbol s against its last known top: one ev beat, a 0x10 record when it fires or the
// reason changed since the last record for s, and maybe one order.
static void evaluate(const Glob& g, int s, ap_uint<64> now, ap_uint<64> now_ms, ap_uint<32> aux, bool auxv,
                     hls::stream<ord_word>& orders, hls::stream<log_word>& lg, hls::stream<ev_word>& ev) {
#pragma HLS INLINE
  ap_uint<32> fv = p_fv[s];
  ap_uint<200> tp = top[s];
  ap_uint<8> flags = tp(7, 0);
  ap_uint<32> bid_px = tp(39, 8), bid_qty = tp(71, 40), ask_px = tp(103, 72), ask_qty = tp(135, 104);
  msg_t t = 0;  // the 'Q' as received
  setf<0, 1>(t, 'Q'); setf<1, 1>(t, flags); setf<4, 2>(t, s);
  setf<8, 4>(t, bid_px); setf<12, 4>(t, bid_qty); setf<16, 4>(t, ask_px); setf<20, 4>(t, ask_qty);
  setf<24, 8>(t, tp(199, 136));
  // all candidate results in parallel; the first failing check wins
  ap_int<35> lo = p_lo[s], hi = p_hi[s];
  bool buy = flags[1] && ap_int<35>(ask_px) <= lo;
  bool sell = flags[0] && ap_int<35>(bid_px) >= hi;
  ap_int<64> q = buy ? ap_int<64>(ask_qty) : ap_int<64>(bid_qty);
  if (ap_int<64>(p_clip[s]) < q) q = p_clip[s];
  ap_int<64> room = buy ? room_b[s] : room_s[s];
  if (room < q) q = room;
  bool new_win = !win_ok || now_ms != window;
  ap_uint<32> inw = new_win ? ap_uint<32>(0) : in_window;
  ap_uint<8> side_c = buy ? 'B' : 'S';

  ap_uint<4> code;
  if (!known[s]) code = D_UNKNOWN;
  else if (g.kill) code = D_KILL;
  else if (!p_enable[s] || p_clip[s] == 0 || tdis[s]) code = D_DISABLED;
  else if (o_act[s]) code = D_OUTST;
  else if (!buy && !sell) code = D_EDGE;
  else if (q <= 0) code = D_POS;
  else if (inw >= g.rate) code = D_RATE;
  else code = D_FIRED;

  // the model updates the window when the rate check is reached (position limit passed)
  if (code == D_RATE || code == D_FIRED) { win_ok = true; window = now_ms; in_window = inw; }
  ev.write(code);
  msg_t rec_msg = code == D_UNKNOWN ? msg_t(0) : t;
  ap_uint<8> rec_side = (code == D_POS || code == D_RATE || code == D_FIRED) ? side_c : ap_uint<8>(0);
  ap_uint<32> rec_aux = (code == D_RATE || code == D_FIRED) ? ap_uint<32>(q(31, 0)) : ap_uint<32>(0);
  if (code == D_FIRED) {
    in_window = inw + 1;
    msg_t o = 0;
    ap_uint<32> tok = next_token;
    next_token = next_token + 1 == 0 ? ap_uint<32>(1) : ap_uint<32>(next_token + 1);
    setf<0, 1>(o, 'O'); setf<1, 1>(o, side_c); setf<2, 1>(o, 1); setf<4, 2>(o, s); setf<6, 2>(o, g.user);
    setf<8, 4>(o, tok); setf<12, 4>(o, buy ? ask_px : bid_px); setf<16, 4>(o, q(31, 0));
    o_act[s] = true; o_tok[s] = tok; o_filled[s] = 0; o_sell[s] = !buy; o_sent[s] = now; o_fv[s] = fv;
    ord_word ow = 0;
    ow(255, 0) = o; ow(287, 256) = aux; ow[288] = auxv;
    orders.write(ow);  // the order first: the log record does not hold it up
    rec_msg = o;
  }
  if (code == D_FIRED || code != last_dec[s]) {
    last_dec[s] = code;
    log_put(lg, K_DEC, code, fv, (ap_uint<16>(rec_side) << 8) | s, rec_aux, rec_msg);
  }
}

// every 'E' moves position and realised edge (fv: the order's, or the current one for an unmatched 'E').
// The sums are 64-bit two's complement and wrap (architecture.md "Position and edge"): d * q is 34 x 34 bits,
// truncated to 64, as the model's explicitly wrapping arithmetic. Only a stray 'E' with a huge qty gets there.
static void fill(int s, bool sell, ap_uint<32> fv, msg_t m, hls::stream<log_word>& lg, Status& o) {
#pragma HLS INLINE
  ap_uint<32> q = fld<16, 4>(m), px = fld<12, 4>(m);
  ap_int<34> d = sell ? ap_int<34>(ap_int<34>(px) - ap_int<34>(fv)) : ap_int<34>(ap_int<34>(fv) - ap_int<34>(px));
  ap_int<64> e = ap_int<64>(d * ap_int<34>(q));
  // new values in locals first; arrays and packed output registers are written from them
  ap_int<64> np = 0;
  for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
    if (k == s) {
      ap_int<64> op = pos64_pk(64 * k + 63, 64 * k);
      np = sell ? ap_int<64>(op - q) : ap_int<64>(op + q);
      pos64_pk(64 * k + 63, 64 * k) = np;
    }
  }
  // rooms move by q from their own registers (max_pos - pos / max_pos + pos), not via the new pos: one add each
  room_b[s] = sell ? ap_int<64>(room_b[s] + q) : ap_int<64>(room_b[s] - q);
  room_s[s] = sell ? ap_int<64>(room_s[s] - q) : ap_int<64>(room_s[s] + q);
  // position and realised edges live only in packed registers, read-modify-written per constant symbol index:
  // separate per-symbol arrays next to them lost their accumulated values in the RTL (co-sim and the ap_ctrl_none
  // check; HLS kept stale branch-local copies), this form is verified
  for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
    if (k == s) {
      pos_pk(32 * k + 31, 32 * k) = np(31, 0);
      if (sell) es_pk(64 * k + 63, 64 * k) = ap_int<64>(es_pk(64 * k + 63, 64 * k)) + e;
      else eb_pk(64 * k + 63, 64 * k) = ap_int<64>(eb_pk(64 * k + 63, 64 * k)) + e;
    }
  }
  log_put(lg, K_STATE, S_POSITION, np(31, 0), s, q, m);
}

// OE response for symbol k (< NSYM), called with a constant k
static void oe_resp(int k, msg_t m, ap_uint<8> type, ap_uint<32> token, ap_uint<16> sym, hls::stream<log_word>& log,
                    Status& st_o) {
#pragma HLS INLINE
      bool exec = type == 'E';
      bool live = o_act[k] && o_tok[k] == token;
      bool late = !live && l_act[k] && l_tok[k] == token;
      bool known_t = type == 'A' || exec || type == 'C' || type == 'J';
      if (exec && !live && !late) {
        // a fill that belongs to no known order still moves the position (its own side, the current fv)
        ap_uint<8> es_c = fld<1, 1>(m);
        log_put(log, K_ERR, E_UNMATCHED_FILL, token, sym, fld<16, 4>(m), m);
        if (es_c == 'B' || es_c == 'S') fill(k, es_c == 'S', p_fv[k], m, log, st_o);
      } else if (late && known_t) {
        cnt_late++;
        log_put(log, K_ERR, E_LATE, token, sym, exec ? ap_uint<32>(fld<16, 4>(m)) : ap_uint<32>(0), m);
        if (exec) fill(k, l_sell[k], l_fv[k], m, log, st_o);
        if (type == 'C' || type == 'J' || (exec && fld<28, 4>(m) == 0)) l_act[k] = false;
      } else if (!live || !known_t) {
        cnt_unmatched++;
        log_put(log, K_ERR, E_UNMATCHED, token, sym, 0, m);
      } else if (exec) {
        o_filled[k] += fld<16, 4>(m);
        fill(k, o_sell[k], o_fv[k], m, log, st_o);
        if (fld<28, 4>(m) == 0) { log_put(log, K_STATE, S_DONE, token, sym, o_filled[k], m); o_act[k] = false; }
      } else if (type == 'C' || type == 'J') {
        log_put(log, K_STATE, S_DONE, token, sym, o_filled[k], m);
        o_act[k] = false;
      }
}

void strategy(hls::stream<in_word>& in, hls::stream<prm_word>& prm, hls::stream<ord_word>& orders,
              hls::stream<log_word>& log, hls::stream<ev_word>& ev, ap_uint<64> now_ns, ap_uint<64> now_ms,
              ap_uint<128>* pos_o, ap_uint<256>* eb_o, ap_uint<256>* es_o, ap_uint<32>* n_timeouts,
              ap_uint<32>* n_late, ap_uint<32>* n_unmatched
#ifdef ST_CTRL_HS
              , bool cosim_prm
#endif
) {
// Co-sim does not take ap_ctrl_none with scalar ports; hls_config_cosim.cfg builds ap_ctrl_hs.
#ifdef ST_CTRL_HS
#pragma HLS INTERFACE mode=ap_ctrl_hs port=return
#else
#pragma HLS INTERFACE mode=ap_ctrl_none port=return
#endif
#pragma HLS INTERFACE mode=ap_fifo port=in
#pragma HLS INTERFACE mode=axis port=prm
#pragma HLS INTERFACE mode=axis port=orders
#pragma HLS INTERFACE mode=axis port=log
#pragma HLS INTERFACE mode=axis port=ev  // registered (regslice); the shell ties ev_TREADY high
// The ap_none levels are registered at the core boundary (register): now_ns / now_ms reach the core's logic one
// cycle after the port (harmless for the 1 ms window and the timeout; C-sim and the model see the same value),
// and the status outputs come straight from flops.
#ifdef ST_CTRL_HS  // co-sim build: plain ap_none (co-sim hangs at transaction 0 with registered levels)
#pragma HLS INTERFACE mode=ap_none port=now_ns
#pragma HLS INTERFACE mode=ap_none port=now_ms
#pragma HLS INTERFACE mode=ap_none port=pos_o
#pragma HLS INTERFACE mode=ap_none port=eb_o
#pragma HLS INTERFACE mode=ap_none port=es_o
#pragma HLS INTERFACE mode=ap_none port=n_timeouts
#pragma HLS INTERFACE mode=ap_none port=n_late
#pragma HLS INTERFACE mode=ap_none port=n_unmatched
#else
#pragma HLS INTERFACE mode=ap_none port=now_ns
#pragma HLS INTERFACE mode=ap_none port=now_ms
#pragma HLS INTERFACE mode=ap_none port=pos_o
#pragma HLS INTERFACE mode=ap_none port=eb_o
#pragma HLS INTERFACE mode=ap_none port=es_o
#pragma HLS INTERFACE mode=ap_none port=n_timeouts
#pragma HLS INTERFACE mode=ap_none port=n_late
#pragma HLS INTERFACE mode=ap_none port=n_unmatched
#endif
#pragma HLS ARRAY_PARTITION variable=p_fv type=complete
#pragma HLS ARRAY_PARTITION variable=p_edge type=complete
#pragma HLS ARRAY_PARTITION variable=p_lo type=complete
#pragma HLS ARRAY_PARTITION variable=p_hi type=complete
#pragma HLS ARRAY_PARTITION variable=p_clip type=complete
#pragma HLS ARRAY_PARTITION variable=p_maxpos type=complete
#pragma HLS ARRAY_PARTITION variable=p_enable type=complete
#pragma HLS ARRAY_PARTITION variable=tdis type=complete
#pragma HLS ARRAY_PARTITION variable=top type=complete
#pragma HLS ARRAY_PARTITION variable=known type=complete
#pragma HLS ARRAY_PARTITION variable=room_b type=complete
#pragma HLS ARRAY_PARTITION variable=room_s type=complete
#pragma HLS ARRAY_PARTITION variable=last_dec type=complete
#pragma HLS ARRAY_PARTITION variable=o_act type=complete
#pragma HLS ARRAY_PARTITION variable=o_tok type=complete
#pragma HLS ARRAY_PARTITION variable=o_filled type=complete
#pragma HLS ARRAY_PARTITION variable=o_fv type=complete
#pragma HLS ARRAY_PARTITION variable=o_sell type=complete
#pragma HLS ARRAY_PARTITION variable=o_sent type=complete
#pragma HLS ARRAY_PARTITION variable=l_act type=complete
#pragma HLS ARRAY_PARTITION variable=l_tok type=complete
#pragma HLS ARRAY_PARTITION variable=l_fv type=complete
#pragma HLS ARRAY_PARTITION variable=l_sell type=complete

  // Wait for an event; a parameter write goes first. The co-sim build (ap_ctrl_hs) is told which stream has
  // the event instead: the co-sim stream feed does not present data to a core that polls empty() before
  // reading (it hangs at transaction 0). Everything after the choice is the same code.
#ifdef ST_CTRL_HS
  bool take_prm = cosim_prm;
#else
  // no busy-wait loop: with ap_ctrl_none the body restarts every cycle anyway. (A while(empty) loop here made
  // HLS 2024.2 emit registered "_load_load" copies of the state in the decision state, which fed the next
  // event a one-event-stale value: R3's stale-top and MAX_POS bugs.)
  bool has_prm = !prm.empty(), has_in = !in.empty();
  if (!has_prm && !has_in) return;
  bool take_prm = has_prm;
#endif
  ap_uint<64> now = now_ns, ms = now_ms;  // latched once per event
  Glob g = {kill_sw, user_id, rate, ack_ns};  // the globals, read once; a param write updates g and the statics
  Status st_o = {pos_o, eb_o, es_o, n_timeouts, n_late, n_unmatched};
  // Evaluations requested by this event, done once at the end: one call site, a constant symbol index per
  // unrolled instance. Calling evaluate() from three branches with a variable symbol index made HLS keep
  // branch-local copies of the per-symbol state, which in the ap_ctrl_none RTL were stale or never loaded
  // (R3's integration: FIRED on a pre-gap top after a param write; FIRED past max_pos after a MAX_POS write).
  ap_uint<NSYM> evmask = 0;
  ap_uint<32> eaux = 0;
  bool eauxv = false;
  if (take_prm) {
    // ---- parameter write ----
    prm_word pw = prm.read();
    ap_uint<8> id = pw(7, 0), sym = pw(15, 8);
    ap_uint<32> v = pw(47, 16);
    check_timeouts(g, log, now, st_o);
    bool per_sym = id >= P_FV && id <= P_ENABLE;
    bool global = id == P_KILL || id == P_USER || id == P_RATE || id == P_ACK;
    if ((!per_sym && !global) || (per_sym && sym >= NSYM)) {
      log_put(log, K_ERR, E_BAD_PARAM, id, sym, v, 0);
    } else {
      ap_uint<2> s = sym(1, 0);
      if (per_sym) {
        if (id == P_CLIP) v = v > MAXQTY ? ap_uint<32>(MAXQTY) : v;
        else if (id == P_MAXPOS) v = v > MAXPOS ? ap_uint<32>(MAXPOS) : v;
        else if (id == P_ENABLE) v = v != 0;
        for (int k = 0; k < NSYM; k++) {  // constant symbol index (see evmask)
#pragma HLS UNROLL
          if (k == s) {
            if (id == P_FV) p_fv[k] = v;
            if (id == P_EDGE) p_edge[k] = v;
            if (id == P_FV || id == P_EDGE) {
              ap_uint<32> f = id == P_FV ? v : p_fv[k], e = id == P_EDGE ? v : p_edge[k];
              p_lo[k] = ap_int<35>(f) - ap_int<35>(e);
              p_hi[k] = ap_int<35>(f) + ap_int<35>(e);
            }
            if (id == P_CLIP) p_clip[k] = v;
            if (id == P_MAXPOS) {
              p_maxpos[k] = v;
              ap_int<64> pk = pos64_pk(64 * k + 63, 64 * k);
              room_b[k] = ap_int<64>(v) - pk;
              room_s[k] = ap_int<64>(v) + pk;
            }
            if (id == P_ENABLE) { p_enable[k] = v != 0; tdis[k] = false; }
          }
        }
      } else if (id == P_KILL) { v = v != 0; g.kill = v != 0; }
      else if (id == P_USER) { v = v(15, 0); g.user = v(15, 0); }
      else if (id == P_RATE) g.rate = v;
      else g.ack_ns = ap_uint<64>(v) * 1000;
      kill_sw = g.kill; user_id = g.user; rate = g.rate; ack_ns = g.ack_ns;
      log_put(log, K_STATE, S_PARAM, id, per_sym ? ap_uint<16>(sym) : ap_uint<16>(0), v, 0);
      evmask = per_sym ? ap_uint<NSYM>(ap_uint<NSYM>(1) << s) : ap_uint<NSYM>((1 << NSYM) - 1);
    }
  } else {
    in_word iw = in.read();
    msg_t m = iw(255, 0);
    ap_uint<64> rx_ts = iw(383, 320);  // tag = {rx_ts[63:0], peer_ip, peer_port, dgram_id}, MSB first
    ap_uint<16> flags = iw(399, 384);
    ap_uint<8> type = fld<0, 1>(m);
    ap_uint<16> sym = fld<4, 2>(m);
    ap_uint<2> s = sym(1, 0);
    check_timeouts(g, log, now, st_o);
    if (flags & IN_MD) {
      // ---- market data ----
      bool gap = flags & IN_GAP, ep = flags & IN_EPOCH;
      if (gap || ep) {
        for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
          known[k] = false;
        }
        log_put(log, K_STATE, S_TOPS_UNKNOWN, 0, 0, (gap ? 1 : 0) | (ep ? 2 : 0), 0);
      }
      if (type == 'Q' && sym < NSYM) {
        ap_uint<200> tq;
        tq(7, 0) = fld<1, 1>(m); tq(135, 8) = m(191, 64); tq(199, 136) = fld<24, 8>(m);
        for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
          if (k == s) { top[k] = tq; known[k] = true; }
        }
        evmask[s] = 1;
        eaux = rx_ts(31, 0);
        eauxv = true;
      }
    } else {
      // ---- OE response ----
      ap_uint<32> token = fld<8, 4>(m);
      if (sym >= NSYM) {
        cnt_unmatched++;
        log_put(log, K_ERR, E_UNMATCHED, token, sym, 0, m);
      } else {
        oe_resp(s, m, type, token, sym, log, st_o);
      }
      // 'A': nothing to record
    }
  }
  for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
    if (evmask[k]) evaluate(g, k, now, ms, eaux, eauxv, orders, log, ev);
  }
  *pos_o = pos_pk; *eb_o = eb_pk; *es_o = es_pk;
  *n_timeouts = cnt_timeouts; *n_late = cnt_late; *n_unmatched = cnt_unmatched;
}
