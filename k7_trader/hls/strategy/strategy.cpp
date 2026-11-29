// strategy.cpp - k7_trader fair-value strategy core (Vitis HLS 2024.2). See README.md.
// One call = one event: a parameter write (prm, served first) or one input message (in). ap_ctrl_none: the
// hardware restarts the body at once and waits until one of the two streams has data.
// Rules: architecture.md "Strategy core: interface and exact rules"; bit-exact against k7_trader/model.
#include "st_types.h"

using namespace st;

// ---- state (registers; arrays are completely partitioned) -------------------------------------
static ap_uint<32> p_fv[NSYM], p_edge[NSYM];
static ap_uint<20> p_clip[NSYM];
static ap_uint<31> p_maxpos[NSYM];
static bool p_enable[NSYM];
static bool kill_sw;
static ap_uint<16> user_id = 100;
static ap_uint<32> rate = 1;
static ap_uint<64> ack_ns = 1000000;  // ack_timeout_us * 1000 (reset 1000 us); 0 = no timeout
static bool tdis[NSYM];               // timed out: disabled until the next enable write
static msg_t top[NSYM];               // last 'Q' as received
static bool known[NSYM];
static ap_int<64> pos[NSYM], eb[NSYM], es[NSYM];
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

static void log_put(hls::stream<log_word>& lg, ap_uint<8> kind, ap_uint<16> code, ap_uint<32> w20,
                    ap_uint<16> w24, ap_uint<32> aux, msg_t m) {
#pragma HLS INLINE
  log_word r = 0;
  r(79, 72) = kind; r(111, 96) = code;
  r(191, 160) = w20; r(207, 192) = w24; r(255, 224) = aux; r(511, 256) = m;
  lg.write(r);
}

// The 4 compares run in parallel; the rare hits are handled (and logged in symbol order) after.
static void check_timeouts(hls::stream<log_word>& lg, ap_uint<64> now) {
#pragma HLS INLINE
  ap_uint<NSYM> hit = 0;
  for (int s = 0; s < NSYM; s++) {
#pragma HLS UNROLL
    hit[s] = ack_ns != 0 && o_act[s] && ap_uint<64>(now - o_sent[s]) > ack_ns;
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
static void evaluate(int s, ap_uint<64> now, ap_uint<64> now_ms, ap_uint<32> aux, bool auxv,
                     hls::stream<ord_word>& orders, hls::stream<log_word>& lg, hls::stream<ev_word>& ev) {
#pragma HLS INLINE
  ap_uint<32> fv = p_fv[s];
  msg_t t = top[s];
  ap_uint<8> flags = fld<1, 1>(t);
  ap_uint<32> bid_px = fld<8, 4>(t), bid_qty = fld<12, 4>(t), ask_px = fld<16, 4>(t), ask_qty = fld<20, 4>(t);
  // all candidate results in parallel; the first failing check wins
  ap_int<35> lo = ap_int<35>(fv) - ap_int<35>(p_edge[s]);
  ap_int<35> hi = ap_int<35>(fv) + ap_int<35>(p_edge[s]);
  bool buy = flags[1] && ap_int<35>(ask_px) <= lo;
  bool sell = flags[0] && ap_int<35>(bid_px) >= hi;
  ap_int<64> q = buy ? ap_int<64>(ask_qty) : ap_int<64>(bid_qty);
  if (ap_int<64>(p_clip[s]) < q) q = p_clip[s];
  ap_int<64> room = buy ? ap_int<64>(ap_int<64>(p_maxpos[s]) - pos[s]) : ap_int<64>(ap_int<64>(p_maxpos[s]) + pos[s]);
  if (room < q) q = room;
  bool new_win = !win_ok || now_ms != window;
  ap_uint<32> inw = new_win ? ap_uint<32>(0) : in_window;
  ap_uint<8> side_c = buy ? 'B' : 'S';

  ap_uint<4> code;
  if (!known[s]) code = D_UNKNOWN;
  else if (kill_sw) code = D_KILL;
  else if (!p_enable[s] || p_clip[s] == 0 || tdis[s]) code = D_DISABLED;
  else if (o_act[s]) code = D_OUTST;
  else if (!buy && !sell) code = D_EDGE;
  else if (q <= 0) code = D_POS;
  else if (inw >= rate) code = D_RATE;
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
    setf<0, 1>(o, 'O'); setf<1, 1>(o, side_c); setf<2, 1>(o, 1); setf<4, 2>(o, s); setf<6, 2>(o, user_id);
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
static void fill(int s, bool sell, ap_uint<32> fv, msg_t m, hls::stream<log_word>& lg) {
#pragma HLS INLINE
  ap_uint<32> q = fld<16, 4>(m), px = fld<12, 4>(m);
  ap_int<34> d = sell ? ap_int<34>(ap_int<34>(px) - ap_int<34>(fv)) : ap_int<34>(ap_int<34>(fv) - ap_int<34>(px));
  ap_int<64> e = ap_int<64>(d * ap_int<34>(q));
  if (sell) { pos[s] = pos[s] - q; es[s] = es[s] + e; }
  else { pos[s] = pos[s] + q; eb[s] = eb[s] + e; }
  log_put(lg, K_STATE, S_POSITION, pos[s](31, 0), s, q, m);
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
#pragma HLS INTERFACE mode=axis port=in
#pragma HLS INTERFACE mode=axis port=prm
#pragma HLS INTERFACE mode=axis port=orders
#pragma HLS INTERFACE mode=axis port=log
#pragma HLS INTERFACE mode=ap_fifo port=ev
#pragma HLS INTERFACE mode=ap_none port=now_ns
#pragma HLS INTERFACE mode=ap_none port=now_ms
#pragma HLS INTERFACE mode=ap_none port=pos_o
#pragma HLS INTERFACE mode=ap_none port=eb_o
#pragma HLS INTERFACE mode=ap_none port=es_o
#pragma HLS INTERFACE mode=ap_none port=n_timeouts
#pragma HLS INTERFACE mode=ap_none port=n_late
#pragma HLS INTERFACE mode=ap_none port=n_unmatched
#pragma HLS ARRAY_PARTITION variable=p_fv type=complete
#pragma HLS ARRAY_PARTITION variable=p_edge type=complete
#pragma HLS ARRAY_PARTITION variable=p_clip type=complete
#pragma HLS ARRAY_PARTITION variable=p_maxpos type=complete
#pragma HLS ARRAY_PARTITION variable=p_enable type=complete
#pragma HLS ARRAY_PARTITION variable=tdis type=complete
#pragma HLS ARRAY_PARTITION variable=top type=complete
#pragma HLS ARRAY_PARTITION variable=known type=complete
#pragma HLS ARRAY_PARTITION variable=pos type=complete
#pragma HLS ARRAY_PARTITION variable=eb type=complete
#pragma HLS ARRAY_PARTITION variable=es type=complete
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
wait_event:
  while (in.empty() && prm.empty()) {
  }
  bool take_prm = !prm.empty();
#endif
  ap_uint<64> now = now_ns, ms = now_ms;  // latched once per event
  if (take_prm) {
    // ---- parameter write ----
    prm_word pw = prm.read();
    ap_uint<8> id = pw(7, 0), sym = pw(15, 8);
    ap_uint<32> v = pw(47, 16);
    check_timeouts(log, now);
    bool per_sym = id >= P_FV && id <= P_ENABLE;
    bool global = id == P_KILL || id == P_USER || id == P_RATE || id == P_ACK;
    if ((!per_sym && !global) || (per_sym && sym >= NSYM)) {
      log_put(log, K_ERR, E_BAD_PARAM, id, sym, v, 0);
    } else {
      ap_uint<2> s = sym(1, 0);
      if (id == P_FV) p_fv[s] = v;
      else if (id == P_EDGE) p_edge[s] = v;
      else if (id == P_CLIP) { v = v > MAXQTY ? ap_uint<32>(MAXQTY) : v; p_clip[s] = v; }
      else if (id == P_MAXPOS) { v = v > MAXPOS ? ap_uint<32>(MAXPOS) : v; p_maxpos[s] = v; }
      else if (id == P_ENABLE) { p_enable[s] = v != 0; v = v != 0; tdis[s] = false; }
      else if (id == P_KILL) { kill_sw = v != 0; v = v != 0; }
      else if (id == P_USER) { user_id = v(15, 0); v = v(15, 0); }
      else if (id == P_RATE) rate = v;
      else ack_ns = ap_uint<64>(v) * 1000;
      log_put(log, K_STATE, S_PARAM, id, per_sym ? ap_uint<16>(sym) : ap_uint<16>(0), v, 0);
      if (per_sym) evaluate(s, now, ms, 0, false, orders, log, ev);
      else {
        for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
          evaluate(k, now, ms, 0, false, orders, log, ev);
        }
      }
    }
  } else {
    in_word iw = in.read();
    msg_t m = iw(255, 0);
    ap_uint<64> rx_ts = iw(319, 256);
    ap_uint<16> flags = iw(399, 384);
    ap_uint<8> type = fld<0, 1>(m);
    ap_uint<16> sym = fld<4, 2>(m);
    ap_uint<2> s = sym(1, 0);
    check_timeouts(log, now);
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
        top[s] = m;
        known[s] = true;
        evaluate(s, now, ms, rx_ts(31, 0), true, orders, log, ev);
      }
    } else {
      // ---- OE response ----
      ap_uint<32> token = fld<8, 4>(m);
      bool exec = type == 'E';
      bool live = sym < NSYM && o_act[s] && o_tok[s] == token;
      bool late = sym < NSYM && !live && l_act[s] && l_tok[s] == token;
      bool known_t = type == 'A' || exec || type == 'C' || type == 'J';
      if (sym >= NSYM) {
        cnt_unmatched++;
        log_put(log, K_ERR, E_UNMATCHED, token, sym, 0, m);
      } else if (exec && !live && !late) {
        // a fill that belongs to no known order still moves the position (its own side, the current fv)
        ap_uint<8> es_c = fld<1, 1>(m);
        log_put(log, K_ERR, E_UNMATCHED_FILL, token, sym, fld<16, 4>(m), m);
        if (es_c == 'B' || es_c == 'S') fill(s, es_c == 'S', p_fv[s], m, log);
      } else if (late && known_t) {
        cnt_late++;
        log_put(log, K_ERR, E_LATE, token, sym, exec ? ap_uint<32>(fld<16, 4>(m)) : ap_uint<32>(0), m);
        if (exec) fill(s, l_sell[s], l_fv[s], m, log);
        if (type == 'C' || type == 'J' || (exec && fld<28, 4>(m) == 0)) l_act[s] = false;
      } else if (!live || !known_t) {
        cnt_unmatched++;
        log_put(log, K_ERR, E_UNMATCHED, token, sym, 0, m);
      } else if (exec) {
        o_filled[s] += fld<16, 4>(m);
        fill(s, o_sell[s], o_fv[s], m, log);
        if (fld<28, 4>(m) == 0) { log_put(log, K_STATE, S_DONE, token, sym, o_filled[s], m); o_act[s] = false; }
      } else if (type == 'C' || type == 'J') {
        log_put(log, K_STATE, S_DONE, token, sym, o_filled[s], m);
        o_act[s] = false;
      }
      // 'A': nothing to record
    }
  }
  ap_uint<128> po;
  ap_uint<256> b, e;
  for (int k = 0; k < NSYM; k++) {
#pragma HLS UNROLL
    po(32 * k + 31, 32 * k) = pos[k](31, 0);
    b(64 * k + 63, 64 * k) = eb[k];
    e(64 * k + 63, 64 * k) = es[k];
  }
  *pos_o = po; *eb_o = b; *es_o = e;
  *n_timeouts = cnt_timeouts; *n_late = cnt_late; *n_unmatched = cnt_unmatched;
}
