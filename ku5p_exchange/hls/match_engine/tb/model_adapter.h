// model_adapter.h - verif's golden model (ku5p_exchange/model, tx::MatchEngine) as the TB reference.
// Turns each engine input word into the model call and the model's Output into the exact engine output
// words, sideband bits included, so the TB can compare bit for bit:
// - src = OE: process(msg, tag = session index, now). src = CTRL: 'K' clear(), 'B' set_band(),
//   'H' set_halt(), 'S' snapshot = one top(sym, now) per symbol with the snapshot bit.
// - OE outputs carry the destination session (tag & 15) and the input's dgram_id; the last word of an
//   input gets last = 1. MD likewise. Output.new_epoch adds the epoch beats (oe and md) after the rest.
// - The model also returns message-copy log records (kinds 0x01/0x02/0x03); in hardware the RTL logger
//   makes those, so they are dropped here. Decision/state records are compared as they are.
// - Engine-only behaviour the model does not cover (CTRL edge cases the register block never sends):
//   band for symbol >= NSYM is "band ignored", halt for symbol >= NSYM or an unknown CTRL type is
//   EV_BAD_CTRL. These few records are built here.
#pragma once
#include <cstring>
#include <vector>
#include "../../../model/match_engine.h"
#include "../me_types.h"

struct GoldenOut {
  std::vector<oe_word> oe;
  std::vector<md_word> md;
  std::vector<log_word> log;
};

class Golden {
 public:
  static constexpr bool available() { return true; }
  const tx::MatchEngine& model() const { return me_; }

  void process(const in_word& w, uint64_t now, GoldenOut& g) {
    g.oe.clear(); g.md.clear(); g.log.clear();
    tp::Msg m;
    for (int i = 0; i < 32; i++) m.raw[i] = (uint8_t)(unsigned)w(8 * i + 7, 8 * i);
    unsigned src = w(257, 256), sess = w(261, 258), dgram = w(281, 266);
    unsigned type = m.raw[0], sym = m.raw[4] | (m.raw[5] << 8);
    bool snap = false;
    o_.clear();
    if (src == me::SRC_CTRL) {
      if (type == me::CTL_CLEAR) {
        me_.clear(now, o_);
      } else if (type == me::CTL_BAND) {
        uint32_t base;
        std::memcpy(&base, m.raw + 12, 4);
        if (sym < (unsigned)me::NSYM) me_.set_band(sym, base, now, o_);
        else rec(g, now, me::LOG_ERROR, me::EV_BAND_IGNORED, sym, 0, base);
      } else if (type == me::CTL_HALT) {
        if (sym < (unsigned)me::NSYM) me_.set_halt(sym, m.raw[1] != 0, now, o_);
        else rec(g, now, me::LOG_ERROR, me::EV_BAD_CTRL, type, sym, 0);
      } else if (type == me::CTL_SNAP) {
        snap = true;
        for (int s = 0; s < me::NSYM; s++) {
          tp::MdTop q = me_.top(s, now);
          tp::Msg qm;
          std::memcpy(qm.raw, &q, 32);
          o_.md.push_back(qm);
        }
      } else {
        rec(g, now, me::LOG_ERROR, me::EV_BAD_CTRL, type, 0, 0);
      }
    } else {
      me_.process(m, sess, now, o_);
    }
    for (auto& x : o_.oe) {
      oe_word ow = 0;
      ow(255, 0) = bytes(x.msg.raw);
      ow(259, 256) = (unsigned)(x.dst & 15);
      ow(277, 262) = dgram;
      g.oe.push_back(ow);
    }
    for (auto& x : o_.md) {
      md_word mw = 0;
      mw(255, 0) = bytes(x.raw);
      mw[257] = snap;
      g.md.push_back(mw);
    }
    if (o_.new_epoch) {
      oe_word ow = 0; ow[261] = 1; ow(277, 262) = dgram; g.oe.push_back(ow);
      md_word mw = 0; mw[258] = 1; g.md.push_back(mw);
    }
    if (!g.oe.empty()) g.oe.back()[260] = 1;
    if (!g.md.empty()) g.md.back()[256] = 1;
    for (auto& r : o_.log) {
      if (r.kind == tp::kLogOeIn || r.kind == tp::kLogOeOut || r.kind == tp::kLogMdOut) continue;
      uint8_t b[64];
      std::memcpy(b, &r, 64);
      log_word lw = 0;
      for (int i = 0; i < 64; i++) lw(8 * i + 7, 8 * i) = b[i];
      g.log.push_back(lw);
    }
  }

 private:
  tx::MatchEngine me_;
  tx::Output o_;

  static msg_t bytes(const uint8_t* p) {
    msg_t v = 0;
    for (int i = 0; i < 32; i++) v(8 * i + 7, 8 * i) = p[i];
    return v;
  }
  static void rec(GoldenOut& g, uint64_t now, unsigned kind, unsigned code, uint32_t w0, uint32_t w1,
                  uint32_t aux) {
    log_word r = 0;
    r(63, 0) = now; r(71, 64) = 1; r(79, 72) = kind; r(111, 96) = code;
    r(191, 160) = w0; r(207, 192) = w1; r(255, 224) = aux;
    g.log.push_back(r);
  }
};
