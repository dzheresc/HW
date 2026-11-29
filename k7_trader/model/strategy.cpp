// strategy.cpp - see strategy.h. Rule: architecture.md "k7_trader".
#include "strategy.h"

#include <cstring>

namespace tr {

namespace {
template <class T>
T zero() {
  T t;
  std::memset(&t, 0, sizeof t);
  return t;
}
}  // namespace

void Strategy::log(uint8_t kind, uint16_t code, uint64_t now, uint32_t w20, uint16_t w24, uint32_t aux,
                   const void* msg, Output& out, uint8_t b11) {
  auto r = zero<tp::LogRecord>();
  r.ts = now;
  r.component = tp::kCompTrader;
  r.kind = kind;
  r.rsvd0 = b11;
  r.code = code;
  r.peer_ip = w20;
  r.peer_port = w24;
  r.aux = aux;
  if (msg) std::memcpy(r.msg, msg, 32);
  out.log.push_back(r);
}

void Strategy::copy(uint8_t kind, const tp::Msg& m, uint64_t now, Output& out) {
  if (log_opts.copies) log(kind, 0, now, 0, 0, 0, m.raw, out);
}

void Strategy::on_md(const tp::Msg& m, MdFlags f, uint64_t now, Output& out) {
  out.clear();
  copy(tp::kLogMdIn, m, now, out);
  if (f.gap || f.epoch_change) {
    // MODEL-CHOICE: every top becomes unknown, then this datagram's messages apply. Position and outstanding
    // orders are kept.
    for (bool& k : known_) k = false;
    st_.gaps += f.gap;
    st_.epochs += f.epoch_change;
    log(tp::kLogState, kStTopsUnknown, now, 0, 0, (f.gap ? 1u : 0u) | (f.epoch_change ? 2u : 0u), nullptr, out);
  }
  if (m.type != tp::kMdTop || m.md_top.symbol >= tp::kNumSymbols) return;  // only 'Q' matters in v1
  const uint16_t s = m.md_top.symbol;
  top_[s] = m.md_top;
  known_[s] = true;
  evaluate(s, now, out);
}

// One evaluation of symbol s against its last known top; one 0x10 record with the outcome.
// MODEL-CHOICE: check order (first failing wins): top unknown, kill, disabled, order outstanding, edge not met,
// position limit, rate limit, then fired. Buy is considered before sell.
void Strategy::evaluate(uint16_t s, uint64_t now, Output& out) {
  const SymParams& p = p_[s];
  auto decide = [&](uint16_t code, uint8_t side, uint32_t qty, const void* msg) {
    st_.decisions[code]++;
    log(tp::kLogDecision, code, now, p.fv, s, qty, msg, out, side);
  };
  if (!known_[s]) return decide(kDecTopUnknown, 0, 0, nullptr);
  const tp::MdTop& t = top_[s];
  if (kill_) return decide(kDecKill, 0, 0, &t);
  if (!p.enable) return decide(kDecDisabled, 0, 0, &t);
  if (out_[s].active) return decide(kDecOutstanding, 0, 0, &t);
  const int64_t fv = p.fv, edge = p.edge;
  const bool buy = (t.flags & tp::kTopAskValid) && int64_t(t.ask_px) <= fv - edge;
  const bool sell = (t.flags & tp::kTopBidValid) && int64_t(t.bid_px) >= fv + edge;
  if (!buy && !sell) return decide(kDecEdgeNotMet, 0, 0, &t);
  const uint8_t side = buy ? tp::kBuy : tp::kSell;
  int64_t q = buy ? int64_t(t.ask_qty) : int64_t(t.bid_qty);
  if (int64_t(p.clip) < q) q = p.clip;
  const int64_t room = buy ? int64_t(p.max_pos) - pos_[s] : int64_t(p.max_pos) + pos_[s];
  if (room < q) q = room;
  // MODEL-CHOICE: clip = 0 also lands here (q = 0)
  if (q <= 0) return decide(kDecPositionLimit, side, 0, &t);
  // MODEL-CHOICE: fixed 1 ms windows of the injected clock; at most rate_ orders per window; rate 0 blocks.
  const uint64_t w = now / 1000000ull;
  if (w != window_) { window_ = w; in_window_ = 0; }
  if (in_window_ >= rate_) return decide(kDecRateLimit, side, uint32_t(q), &t);
  in_window_++;

  tp::Msg o;
  std::memset(o.raw, 0, 32);
  o.enter.type = tp::kEnter;
  o.enter.side = side;
  o.enter.tif = tp::kIoc;
  o.enter.symbol = s;
  o.enter.user = user_;
  o.enter.token = next_token_++;
  if (next_token_ == 0) next_token_ = 1;
  o.enter.price = buy ? t.ask_px : t.bid_px;
  o.enter.qty = uint32_t(q);
  Outstanding& os = out_[s];
  os = Outstanding{};
  os.active = true;
  os.token = o.enter.token;
  os.qty = o.enter.qty;
  os.price = o.enter.price;
  os.fv = p.fv;
  os.side = side;
  st_.orders++;
  decide(kDecFired, side, uint32_t(q), o.raw);
  out.orders.push_back(o);
  copy(tp::kLogOeOut, o, now, out);
}

void Strategy::done(uint16_t s, const tp::Msg& m, uint64_t now, Output& out) {
  log(tp::kLogState, kStOrderDone, now, out_[s].token, s, out_[s].filled, m.raw, out);
  out_[s].active = false;
}

void Strategy::on_oe(const tp::Msg& m, uint64_t now, Output& out) {
  out.clear();
  copy(tp::kLogOeIn, m, now, out);
  uint16_t s;
  uint32_t token;
  std::memcpy(&s, m.raw + 4, 2);  // symbol and token sit at offsets 4 and 8 in every OE response
  std::memcpy(&token, m.raw + 8, 4);
  if (s >= tp::kNumSymbols || !out_[s].active || out_[s].token != token) {
    st_.unmatched++;
    log(tp::kLogError, kErrUnmatched, now, token, s, 0, m.raw, out);
    return;
  }
  Outstanding& os = out_[s];
  switch (m.type) {
    case tp::kAccepted: os.ref = m.accepted.order_ref; break;
    case tp::kExecuted: {
      const auto& e = m.executed;
      const int64_t q = e.qty;
      pos_[s] += os.side == tp::kBuy ? q : -q;
      // MODEL-CHOICE: realised edge per side, positive = good, against the fv at order time
      if (os.side == tp::kBuy) edge_buy_[s] += (int64_t(os.fv) - int64_t(e.price)) * q;
      else edge_sell_[s] += (int64_t(e.price) - int64_t(os.fv)) * q;
      os.filled += e.qty;
      st_.fills++;
      st_.filled_qty += e.qty;
      log(tp::kLogState, kStPosition, now, uint32_t(int32_t(pos_[s])), s, e.qty, m.raw, out);
      if (e.leaves == 0) done(s, m, now, out);
      break;
    }
    case tp::kCanceled: done(s, m, now, out); break;
    case tp::kRejected: st_.rejects++; done(s, m, now, out); break;
    default:
      st_.unmatched++;
      log(tp::kLogError, kErrUnmatched, now, token, s, 0, m.raw, out);
  }
}

void Strategy::on_param(uint8_t id, uint16_t sym, uint32_t value, uint64_t now, Output& out) {
  out.clear();
  const bool per_sym = id >= kPFv && id <= kPEnable;
  const bool global = id == kPKill || id == kPUser || id == kPRate;
  if ((!per_sym && !global) || (per_sym && sym >= tp::kNumSymbols)) {
    log(tp::kLogError, kErrBadParam, now, id, sym, value, nullptr, out);
    return;
  }
  if (per_sym) {
    SymParams& p = p_[sym];
    switch (id) {
      case kPFv: p.fv = value; break;
      case kPEdge: p.edge = value; break;
      case kPClip: p.clip = value > tp::kMaxQty ? tp::kMaxQty : value; value = p.clip; break;
      case kPMaxPos: p.max_pos = value > 0x7FFFFFFFu ? 0x7FFFFFFFu : value; value = p.max_pos; break;
      case kPEnable: p.enable = value != 0; value = p.enable; break;
    }
  } else {
    switch (id) {
      case kPKill: kill_ = value != 0; value = kill_; break;
      case kPUser: user_ = uint16_t(value); value = user_; break;
      case kPRate: rate_ = value; break;
    }
  }
  log(tp::kLogState, kStParam, now, id, per_sym ? sym : 0, value, nullptr, out);
  // MODEL-CHOICE: a per-symbol write re-evaluates that symbol; a global write every symbol, ascending
  if (per_sym) evaluate(sym, now, out);
  else for (uint16_t s = 0; s < tp::kNumSymbols; s++) evaluate(s, now, out);
}

}  // namespace tr
