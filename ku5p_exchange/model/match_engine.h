// match_engine.h - C++ reference model of the ku5p_exchange matching engine (protocol version 2, spec rev 3).
// Golden model for the HLS match_engine testbench, the core of exsim, and the offline FPGA-log checker.
// Plain C++17 + STL, single-threaded, deterministic: the caller passes the time with every call.
//
// Usage:
//   tx::MatchEngine me;                      // band base kDefaultBandBase for every symbol, 16384 slots
//   tx::Output out;
//   me.process(msg, tag, now_ns, out);       // one OE input message (client -> exchange)
//   me.clear(now_ns, out);                   // operator CLEAR
//   me.set_band(sym, base, now_ns, out);     // PCIe band write (ignored unless both books are empty)
//   me.set_halt(sym, on, now_ns, out);       // PCIe halt write
// `out` is cleared, then filled with the OE responses (each with its destination session tag), the MD messages
// in publishing order (no header or sequence numbers: the transport adds them) and the engine's log records
// (log_seq and dgram_id = 0: the logger fills them in). Points the spec leaves open are marked "MODEL-CHOICE"
// in match_engine.cpp and listed in model/README.md.
#pragma once
#include <cstdint>
#include <vector>
#include "../include/trading_proto.h"

namespace tx {

// Session tag: opaque to the engine; it is stored with each resting order and returned as the destination of
// that order's responses. exsim uses make_tag(lane, ip, port); the HLS core can pass its session index.
using Tag = uint64_t;
inline Tag make_tag(uint8_t lane, uint32_t ip, uint16_t port) {
  return (uint64_t(lane) << 48) | (uint64_t(ip) << 16) | port;
}
inline uint8_t tag_lane(Tag t) { return uint8_t(t >> 48); }
inline uint32_t tag_ip(Tag t) { return uint32_t(t >> 16); }
inline uint16_t tag_port(Tag t) { return uint16_t(t); }

struct OeOut {
  Tag dst;
  tp::Msg msg;
};

struct Output {
  std::vector<OeOut> oe;             // responses, in processing order
  std::vector<tp::Msg> md;           // market data, in publishing order
  std::vector<tp::LogRecord> log;    // log records, in order
  bool new_epoch = false;            // CLEAR: everything above is in the old epoch; then epoch +1, MD seq 1
  void clear() { oe.clear(); md.clear(); log.clear(); new_epoch = false; }
};

// Exchange log event codes (proposal for the ku5p_exchange README, see model/README.md)
enum : uint16_t {
  // kind 0x10 decision; peer_ip = order ref (0 if none), aux = see below, msg = the input message
  kEvReject = 1,      // aux = reason char
  kEvAccept = 2,      // aux = slot
  kEvMatch = 3,       // peer_ip = aggressor ref, aux = match id, msg = the MD 'E'
  kEvRest = 4,        // aux = slot, msg = the MD 'A'
  kEvIocCancel = 5,   // aux = canceled qty
  kEvUserCancel = 6,  // aux = canceled qty
  // kind 0x20 state change; peer_ip = symbol where it applies, aux = value
  kEvBookFullOn = 1, kEvBookFullOff = 2,  // aux = live orders
  kEvHalt = 3,                            // aux = 1 halted / 0 running
  kEvBand = 4,                            // aux = new base
  kEvClear = 5,                           // aux = orders canceled, peer_port = new epoch
  // kind 0x30 error / drop (engine: band write ignored; the rest come from the transport, exsim / RTL)
  kEvBandIgnored = 1,                     // peer_ip = symbol, aux = requested base
  kEvBadMagic = 2, kEvBadVersion = 3, kEvBadLength = 4, kEvBadCount = 5, kEvUnknownPort = 6,
  kEvSessionsFull = 7, kEvInputFull = 8, kEvSocket = 9,
  // kind 0x05 datagram header
  kEvHdrIn = 1, kEvHdrOut = 2,
  // kind 0x40 stats
  kEvStats = 1,
};

struct Stats {
  uint32_t orders = 0, fills = 0, cancels = 0, rejects = 0;
};

class MatchEngine {
 public:
  explicit MatchEngine(uint32_t capacity = tp::kOrderSlots, uint32_t band_base = tp::kDefaultBandBase);

  void process(const tp::Msg& in, Tag tag, uint64_t now, Output& out);
  void clear(uint64_t now, Output& out);
  bool set_band(uint16_t sym, uint32_t base, uint64_t now, Output& out);  // false: ignored (book not empty)
  void set_halt(uint16_t sym, bool halted, uint64_t now, Output& out);

  // Inspection (tests, invariant checks, exsim)
  struct RestingOrder {
    uint32_t ref, price, qty, token;
    uint16_t user;
    uint8_t side;
    Tag tag;
  };
  // Every resting order of a symbol: bids best first, then asks best first, oldest first within a price.
  std::vector<RestingOrder> book(uint16_t sym) const;
  tp::MdTop top(uint16_t sym, uint64_t ts = 0) const;  // totals saturate at 2^32-1
  uint32_t live() const { return live_; }               // resting orders (= used slots between messages)
  uint32_t capacity() const { return cap_; }
  uint32_t band_base(uint16_t sym) const { return sym_[sym].base; }
  bool halted(uint16_t sym) const { return sym_[sym].halted; }
  uint8_t epoch() const { return epoch_; }
  uint32_t next_match() const { return next_match_; }
  const Stats& stats() const { return st_; }

 private:
  static constexpr int32_t kNil = -1;
  static constexpr int kLevels = int(tp::kBandTicks);
  struct Slot {
    uint32_t gen = 0;  // generation of the current / last allocation (0 = never allocated)
    bool live = false; // resting in a book
    uint32_t price, qty, token;
    uint16_t sym, user;
    uint8_t side;
    Tag tag;
    int32_t prev, next;  // FIFO within the price level
    uint32_t ref = 0;    // make_ref(gen, slot index) of the current allocation
  };
  struct Level {
    int32_t head = kNil, tail = kNil;
    uint64_t total = 0;
  };
  struct Side {
    std::vector<Level> lv = std::vector<Level>(kLevels);
    int best = -1;  // level index, -1 = empty
    uint32_t count = 0;
  };
  struct Sym {
    uint32_t base = 0;
    bool halted = false;
    Side bid, ask;
  };

  void enter(const tp::Enter& o, Tag tag, uint64_t now, Output& out);
  void cancel(const tp::Cancel& x, Tag tag, uint64_t now, Output& out);
  void reject(const tp::Msg& in, uint8_t reason, Tag tag, uint64_t now, Output& out);
  bool slot_free() const { return !free_.empty() || hwm_ < cap_; }
  int32_t alloc();
  void release(int32_t s);
  void link(Side& sd, int lvl, int32_t s);
  void unlink(Side& sd, int lvl, int32_t s, bool is_bid);  // updates best
  static int scan_best(const Side& sd, bool is_bid, int from);
  void emit_oe(Tag dst, const tp::Msg& m, uint64_t now, Output& out);
  void emit_md(const tp::Msg& m, uint64_t now, Output& out);
  void log_event(uint8_t kind, uint16_t code, uint64_t now, uint32_t w20, uint32_t aux, const void* msg,
                 Output& out, uint16_t w24 = 0);
  void full_state(uint64_t now, Output& out);

  uint32_t cap_;
  std::vector<Slot> slots_;
  std::vector<int32_t> free_;  // LIFO of released slots
  uint32_t hwm_ = 0;           // next never-used slot
  uint32_t live_ = 0;
  bool full_ = false;
  uint32_t next_match_ = 1;
  uint8_t epoch_ = 1;
  Sym sym_[tp::kNumSymbols];
  Stats st_;
};

}  // namespace tx
