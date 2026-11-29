// strategy.h - C++ reference model of the k7_trader fair-value strategy (architecture.md "k7_trader",
// protocol.md version 2). Golden model for the HLS strategy core, the core of trsim, and the offline checker
// for trader logs. Plain C++17 + STL, single-threaded, deterministic: the caller passes the time.
//
//   tr::Strategy st;
//   tr::Output out;
//   st.on_param(tr::kPFv, sym, 12060, now, out);     // parameter write (param_wr)
//   st.on_md(msg, {gap, epoch_change, snapshot}, now, out);  // one MD message (flags: first message of its datagram)
//   st.on_oe(msg, now, out);                          // one OE response to the trader's own orders
// `out` is cleared, then filled with the orders to send (IOC 'O' messages) and the log records (component 2;
// log_seq, dgram_id, peer address and tick-to-trade aux are the transport's). MODEL-CHOICE marks behaviour the
// spec leaves open; see model/README.md.
#pragma once
#include <cstdint>
#include <vector>
#include "../include/trading_proto.h"

namespace tr {

// Parameter ids (param_wr). Per-symbol ids take a symbol; global ids ignore it.
enum : uint8_t {
  kPFv = 1, kPEdge = 2, kPClip = 3, kPMaxPos = 4, kPEnable = 5,  // per symbol
  kPKill = 16, kPUser = 17, kPRate = 18,                         // global
};

struct MdFlags {
  bool gap = false;           // MD seq gap before this datagram: every top is unknown
  bool epoch_change = false;  // new exchange epoch: every top is unknown
  bool snapshot = false;      // SNAPSHOT datagram (its 'Q's refresh the tops like sequenced ones)
};

// Log codes (component 2), proposal: k7_trader/model/README.md
enum : uint16_t {
  // kind 0x10: one record per evaluation; peer_port = symbol, peer_ip = fv, aux = order qty (fired) or 0,
  // rsvd0 (byte 11) = side considered ('B' / 'S' / 0), msg = the order (fired) or the top used (else 0)
  kDecFired = 1, kDecEdgeNotMet = 2, kDecPositionLimit = 3, kDecRateLimit = 4, kDecOutstanding = 5,
  kDecKill = 6, kDecDisabled = 7, kDecTopUnknown = 8,
  // kind 0x20 state change
  kStParam = 1,        // peer_ip = param id, peer_port = symbol, aux = value written (after clamping)
  kStPosition = 2,     // peer_ip = new position (two's complement), peer_port = symbol, aux = fill qty, msg = the 'E'
  kStTopsUnknown = 3,  // aux = 1 gap / 2 epoch change / 3 both
  kStOrderDone = 4,    // peer_ip = token, peer_port = symbol, aux = filled qty, msg = the final response
  // kind 0x30 error
  kErrUnmatched = 1,   // OE response for no outstanding order (symbol / token): peer_ip = token, peer_port = symbol
  kErrBadParam = 2,    // unknown param id or symbol >= NSYM: peer_ip = id, peer_port = symbol, aux = value
};

struct LogOptions {
  bool copies = true;  // kinds 0x04 MD in, 0x01 OE in, 0x02 OE out (the FPGA logger taps these)
};

struct Output {
  std::vector<tp::Msg> orders;
  std::vector<tp::LogRecord> log;
  void clear() { orders.clear(); log.clear(); }
};

struct SymParams {
  uint32_t fv = 0, edge = 0, clip = 0, max_pos = 0;
  bool enable = false;
};

struct Stats {
  uint32_t orders = 0, fills = 0, filled_qty = 0, rejects = 0, gaps = 0, epochs = 0, unmatched = 0;
  uint32_t decisions[9] = {};  // by decision code
};

class Strategy {
 public:
  Strategy() = default;

  void on_md(const tp::Msg& m, MdFlags f, uint64_t now, Output& out);
  void on_oe(const tp::Msg& m, uint64_t now, Output& out);
  void on_param(uint8_t id, uint16_t sym, uint32_t value, uint64_t now, Output& out);

  LogOptions log_opts;

  // Inspection
  struct Outstanding {
    bool active = false;
    uint32_t token = 0, qty = 0, price = 0, fv = 0, filled = 0, ref = 0;
    uint8_t side = 0;
  };
  int64_t position(uint16_t s) const { return pos_[s]; }
  const Outstanding& outstanding(uint16_t s) const { return out_[s]; }
  bool top_known(uint16_t s) const { return known_[s]; }
  const tp::MdTop& top(uint16_t s) const { return top_[s]; }
  const SymParams& params(uint16_t s) const { return p_[s]; }
  bool kill() const { return kill_; }
  uint16_t user() const { return user_; }
  uint32_t rate() const { return rate_; }
  int64_t edge_buy(uint16_t s) const { return edge_buy_[s]; }
  int64_t edge_sell(uint16_t s) const { return edge_sell_[s]; }
  const Stats& stats() const { return st_; }

 private:
  void evaluate(uint16_t s, uint64_t now, Output& out);
  void log(uint8_t kind, uint16_t code, uint64_t now, uint32_t w20, uint16_t w24, uint32_t aux, const void* msg,
           Output& out, uint8_t b11 = 0);
  void copy(uint8_t kind, const tp::Msg& m, uint64_t now, Output& out);
  void done(uint16_t s, const tp::Msg& m, uint64_t now, Output& out);

  SymParams p_[tp::kNumSymbols];
  bool kill_ = false;
  uint16_t user_ = 100;
  uint32_t rate_ = 1;  // orders per 1 ms window
  tp::MdTop top_[tp::kNumSymbols] = {};
  bool known_[tp::kNumSymbols] = {};
  int64_t pos_[tp::kNumSymbols] = {};
  int64_t edge_buy_[tp::kNumSymbols] = {}, edge_sell_[tp::kNumSymbols] = {};
  Outstanding out_[tp::kNumSymbols];
  uint64_t window_ = ~0ull;
  uint32_t in_window_ = 0;
  uint32_t next_token_ = 1;
  Stats st_;
};

}  // namespace tr
