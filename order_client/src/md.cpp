// md.cpp - oec md: market data listener with sequence-gap detection, live top of book and an
// optional L3 book that cross-checks every 'Q'.
#include "oec.h"
#include <arpa/inet.h>
#include <algorithm>
#include <cerrno>
#include <cstring>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>

namespace oec {

namespace {

struct L3 {
  struct O { uint8_t side; uint32_t px, qty; };
  std::map<uint32_t, O> orders;                          // ref -> order
  std::map<uint32_t, uint64_t> bids, asks;               // price -> total qty
  void lvl(uint8_t side, uint32_t px, int64_t d) {
    auto& m = side == tp::kBuy ? bids : asks;
    int64_t q = int64_t(m[px]) + d;
    if (q <= 0) m.erase(px);
    else m[px] = uint64_t(q);
  }
};

struct Top {
  tp::MdTop q{};
  bool have = false;
  uint32_t last_px = 0, last_qty = 0;
  uint64_t msgs = 0, trades = 0;
};

}  // namespace

// oec md [--top] [--check] [--hb] [--duration S] [--count N] [--from IP]
int cmd_md(Common& c, std::vector<std::string>& a) {
  Opts o(a);
  bool top = o.flag("--top"), check = o.flag("--check"), verbose_hb = o.flag("--hb");
  double dur = 0;
  uint32_t count = 0;
  std::string from;
  o.dbl("--duration", dur);
  o.u32("--count", count);
  o.str("--from", from);
  if (o.bad_left("md")) return 2;
  if (!a.empty()) {
    fprintf(stderr, "usage: oec md [--top] [--check] [--hb] [--duration S] [--count N] [--from IP] [--quiet]\n");
    return 2;
  }
  uint32_t from_ip = from.empty() ? 0 : parse_ip(from);
  int fd = open_md_socket(c);
  if (fd < 0) return 1;
  // Ready line on stderr, also with --quiet / --top: scripts wait for it before sending (the socket
  // is bound at this point, so nothing sent afterwards is missed).
  fprintf(stderr, "md: listening on %s:%u%s\n", c.bind_ip.empty() ? "0.0.0.0" : c.bind_ip.c_str(), c.md_port,
          check ? " (L3 check on)" : "");
  g_log.event(tp::kLogState, kStStart, c.md_port, 0, 0);

  uint64_t dgrams = 0, msgs = 0, hbs = 0, gaps = 0, missing = 0, resets = 0, bad = 0, mismatches = 0, backwards = 0;
  uint32_t expected = 0;  // next expected seq (0 = unknown, first datagram)
  uint8_t epoch = 0;
  uint32_t sock_drops = 0;  // kernel drops on the MD socket (they show up as seq gaps too)
  bool last_ended_q = true;  // last sequenced datagram ended with a 'Q' (event complete)
  bool book_ok = true;
  std::map<uint16_t, L3> books;
  std::map<uint16_t, Top> tops;
  const uint64_t t0 = mono_ns(), end = dur > 0 ? t0 + uint64_t(dur * 1e9) : 0;
  uint64_t last_draw = 0, last_stats = t0;
  uint8_t buf[2048];

  auto draw = [&](bool force) {
    uint64_t n = mono_ns();
    if (!force && n - last_draw < 100000000ull) return;
    last_draw = n;
    printf("\033[H\033[2J");
    printf("oec md  port %u  epoch %u  seq next %u  dgrams %llu msgs %llu hb %llu  gaps %llu (missing %llu)  resets %llu%s\n\n",
           c.md_port, epoch, expected, (unsigned long long)dgrams, (unsigned long long)msgs, (unsigned long long)hbs,
           (unsigned long long)gaps, (unsigned long long)missing, (unsigned long long)resets,
           check ? (book_ok ? "  L3 ok" : "  L3 unreliable (gap)") : "");
    printf("%4s %10s %16s | %-16s %10s | %10s %10s %8s\n", "sym", "bid qty", "bid", "ask", "ask qty", "last",
           "last qty", "msgs");
    for (auto& kv : tops) {
      auto& t = kv.second;
      char bq[16] = "", bp[24] = "--", ap[24] = "--", aq[16] = "";
      if (!t.have) {
        printf("%4u %10s %16s | %-16s %10s | %10u %10u %8llu\n", kv.first, "?", "unknown", "unknown", "?", t.last_px,
               t.last_qty, (unsigned long long)t.msgs);
        continue;
      }
      if (t.q.flags & tp::kTopBidValid) snprintf(bq, 16, "%u", t.q.bid_qty), snprintf(bp, 24, "%s", px_str(t.q.bid_px).c_str());
      if (t.q.flags & tp::kTopAskValid) snprintf(ap, 24, "%s", px_str(t.q.ask_px).c_str()), snprintf(aq, 16, "%u", t.q.ask_qty);
      printf("%4u %10s %16s | %-16s %10s | %10u %10u %8llu\n", kv.first, bq, bp, ap, aq, t.last_px, t.last_qty,
             (unsigned long long)t.msgs);
    }
    if (check) printf("\nL3 vs Q mismatches: %llu\n", (unsigned long long)mismatches);
    fflush(stdout);
  };

  while (!g_stop) {
    if (end && mono_ns() >= end) break;
    if (count && msgs >= count) break;
    pollfd p{fd, POLLIN, 0};
    int pr = poll(&p, 1, 100);
    if (pr < 0 && errno != EINTR) break;
    if (top) draw(false);
    if (mono_ns() - last_stats >= 1000000000ull) {
      uint32_t w[8] = {uint32_t(dgrams), uint32_t(msgs), uint32_t(hbs), uint32_t(gaps),
                       uint32_t(missing), uint32_t(resets), uint32_t(bad), uint32_t(mismatches)};
      g_log.event(tp::kLogStats, kStatMd, expected, 0, 0, w, 8);
      last_stats = mono_ns();
    }
    if (pr <= 0) continue;
    sockaddr_in src{};
    socklen_t sl = sizeof src;
    (void)sl;
    ssize_t r = recv_counted(fd, buf, sizeof buf, &src, &sock_drops);
    uint64_t t = now_ns();
    if (r < 0) {
      if (errno == EINTR) continue;
      g_log.event(tp::kLogError, kErrSocket, uint32_t(errno), 2, 0);
      fprintf(stderr, "oec md: recv: %s\n", strerror(errno));
      break;
    }
    uint32_t sip = ntohl(src.sin_addr.s_addr);
    uint16_t sport = ntohs(src.sin_port);
    if (from_ip && sip != from_ip) continue;
    tp::Header h;
    if (r < tp::kHdrBytes) {
      bad++;
      g_log.event(tp::kLogError, kErrMalformed, uint32_t(r), 0, sip);
      continue;
    }
    memcpy(&h, buf, sizeof h);
    g_log.hdr(false, t, sip, sport, h);
    if (h.magic != tp::kMagicMD || h.version != tp::kVersion || h.count > tp::kMaxMsgsPerDgram ||
        r != tp::kHdrBytes + h.count * tp::kMsgBytes) {
      bad++;
      uint32_t w[2] = {h.magic, h.version};
      bool not_md = h.magic != tp::kMagicMD || h.version != tp::kVersion;
      g_log.event(tp::kLogError, not_md ? kErrNotMd : kErrMalformed, uint32_t(r), h.count, sip, w, 2);
      if (!top) printf("!! malformed MD datagram from %s: %zd bytes, %s\n", ip_str(sip).c_str(), r, fmt_hdr(h).c_str());
      continue;
    }
    dgrams++;
    const bool snap = h.flags & tp::kFlagSnapshot;
    // ---- epoch: +1 per CLEAR; everything restarts (seq 1, refs, match ids) ----
    if (epoch && h.epoch != epoch) {
      resets++;
      uint32_t w[3] = {epoch, h.epoch, h.seq};
      g_log.event(tp::kLogError, kErrMdReset, expected, epoch, h.epoch, w, 3);
      if (!top) printf("!! MD epoch %u -> %u (CLEAR or restart), seq %u\n", epoch, h.epoch, h.seq);
      books.clear();
      for (auto& kv : tops) kv.second.have = false;
      book_ok = true;
      expected = 1;  // a new epoch starts at seq 1 (a later first seq is a gap)
    }
    epoch = h.epoch;
    // ---- sequence check: seq = first message's number; snapshot: next number (not consumed) ----
    if (expected && h.seq != expected) {
      uint32_t w[2] = {expected, h.seq};
      if (h.seq > expected) {
        gaps++;
        missing += h.seq - expected;
        g_log.event(tp::kLogError, kErrMdGap, expected, 0, h.seq - expected, w, 2);
        if (!top) printf("!! MD gap: expected seq %u, got %u (%u messages lost)\n", expected, h.seq, h.seq - expected);
        book_ok = false;
        for (auto& kv : tops) kv.second.have = false;  // top unknown until the next 'Q'
      } else {
        backwards++;
        g_log.event(tp::kLogError, kErrMdGap, expected, 1, 0, w, 2);
        if (!top) printf("!! MD seq went back: expected %u, got %u (duplicate or reordered)\n", expected, h.seq);
      }
    }
    if (!expected && h.seq != 1 && check && book_ok) {
      // Joined mid-stream (the first datagram of this epoch we see is not seq 1): orders added before
      // it are unknown, so the L3 book can't be trusted until the next epoch. Tops are fine (next 'Q').
      book_ok = false;
      uint32_t w[2] = {1, h.seq};
      g_log.event(tp::kLogError, kErrMdGap, 1, 2, h.seq - 1, w, 2);
      if (!top) printf("!! joined mid-stream at seq %u: L3 check off until the next epoch\n", h.seq);
    }
    if (!expected || h.seq >= expected) expected = h.seq + (snap ? 0 : h.count);
    if (snap) {
      hbs++;
      for (int i = 0; i < h.count; i++) {
        tp::Msg m;
        memcpy(m.raw, buf + tp::kHdrBytes + i * 32, 32);
        g_log.msg(tp::kLogMdIn, t, sip, sport, m);
        if (m.type != tp::kMdTop) continue;
        auto& tt = tops[m.md_top.symbol];
        bool changed = !tt.have || memcmp(&tt.q.flags, &m.md_top.flags, 1) || tt.q.bid_px != m.md_top.bid_px ||
                       tt.q.bid_qty != m.md_top.bid_qty || tt.q.ask_px != m.md_top.ask_px ||
                       tt.q.ask_qty != m.md_top.ask_qty;
        // Only meaningful between events: if the last sequenced datagram did not end with a 'Q',
        // an event's MD may be split around this snapshot (L3 sent, its 'Q' still to come).
        if (changed && tt.have && book_ok && last_ended_q) {
          // A snapshot must equal the last sequenced 'Q' unless messages were lost.
          mismatches++;
          g_log.event(tp::kLogError, kErrBookCheck, h.seq, m.md_top.symbol, 1);
          if (!top) printf("!! snapshot Q sym %u differs from the last sequenced Q\n", m.md_top.symbol);
        }
        tt.q = m.md_top;
        tt.have = true;
        if (verbose_hb && !top && !c.quiet) printf("hb %u %s\n", h.seq, fmt_msg(Dir::Md, m).c_str());
      }
      continue;
    }
    if (h.count == 0) continue;  // sequenced but empty (not a snapshot): nothing to apply, seq unchanged
    last_ended_q = buf[tp::kHdrBytes + (h.count - 1) * 32] == tp::kMdTop;
    for (int i = 0; i < h.count; i++) {
      tp::Msg m;
      memcpy(m.raw, buf + tp::kHdrBytes + i * 32, 32);
      g_log.msg(tp::kLogMdIn, t, sip, sport, m);
      msgs++;
      uint16_t sym = m.md_add.symbol;  // same offset in every MD message
      auto& tp_ = tops[sym];
      tp_.msgs++;
      if (m.type == tp::kMdTop) tp_.q = m.md_top, tp_.have = true;
      if (m.type == tp::kMdExec) tp_.last_px = m.md_exec.price, tp_.last_qty = m.md_exec.qty, tp_.trades++;
      if (!top && !c.quiet) printf("%u %s\n", h.seq + i, fmt_msg(Dir::Md, m).c_str());
      if (!check) continue;
      auto& b = books[sym];
      auto mismatch = [&](const char* what, uint32_t ref) {
        mismatches++;
        uint32_t w[1] = {m.type};
        g_log.event(tp::kLogError, kErrBookCheck, h.seq + i, sym, ref, w, 1);
        if (!top) printf("!! L3 check (seq %u sym %u): %s\n", h.seq + i, sym, what);
      };
      switch (m.type) {
        case tp::kMdAdd: {
          auto& x = m.md_add;
          if (b.orders.count(x.order_ref)) mismatch("add of a ref already in the book", x.order_ref);
          b.orders[x.order_ref] = {x.side, x.price, x.qty};
          b.lvl(x.side, x.price, x.qty);
          break;
        }
        case tp::kMdExec: {
          auto& x = m.md_exec;
          auto it = b.orders.find(x.order_ref);
          if (it == b.orders.end()) {
            if (book_ok) mismatch("exec of an unknown ref", x.order_ref);
            break;
          }
          if (x.qty > it->second.qty) mismatch("exec qty above resting qty", x.order_ref);
          if (x.price != it->second.px) mismatch("exec price differs from resting price", x.order_ref);
          uint32_t q = std::min(x.qty, it->second.qty);
          b.lvl(it->second.side, it->second.px, -int64_t(q));
          if ((it->second.qty -= q) == 0) b.orders.erase(it);
          break;
        }
        case tp::kMdCancel: {
          auto& x = m.md_cancel;
          auto it = b.orders.find(x.order_ref);
          if (it == b.orders.end()) {
            if (book_ok) mismatch("cancel of an unknown ref", x.order_ref);
            break;
          }
          uint32_t q = std::min(x.canceled, it->second.qty);
          b.lvl(it->second.side, it->second.px, -int64_t(q));
          it->second.qty -= q;
          if (it->second.qty != x.remaining) mismatch("remaining qty differs", x.order_ref);
          if (x.remaining == 0 || it->second.qty == 0) {
            if (it->second.qty) b.lvl(it->second.side, it->second.px, -int64_t(it->second.qty));
            b.orders.erase(it);
          }
          break;
        }
        case tp::kMdTop: {
          if (!book_ok) break;
          auto& q = m.md_top;
          bool bv = !b.bids.empty(), av = !b.asks.empty();
          bool ok = bool(q.flags & tp::kTopBidValid) == bv && bool(q.flags & tp::kTopAskValid) == av;
          if (ok && bv) ok = q.bid_px == b.bids.rbegin()->first && q.bid_qty == b.bids.rbegin()->second;
          if (ok && av) ok = q.ask_px == b.asks.begin()->first && q.ask_qty == b.asks.begin()->second;
          if (!ok) {
            char w[160];
            snprintf(w, sizeof w, "Q differs from L3 book: L3 bid %s ask %s",
                     bv ? (std::to_string(b.bids.rbegin()->second) + "@" + std::to_string(b.bids.rbegin()->first)).c_str() : "--",
                     av ? (std::to_string(b.asks.begin()->second) + "@" + std::to_string(b.asks.begin()->first)).c_str() : "--");
            mismatch(w, 0);
          }
          break;
        }
      }
    }
  }
  if (top) draw(true);
  close(fd);
  printf("md: %llu datagrams, %llu messages, %llu heartbeats, %llu gaps (%llu lost), %llu backwards, %llu resets, "
         "%llu malformed, socket drops %u%s\n",
         (unsigned long long)dgrams, (unsigned long long)msgs, (unsigned long long)hbs, (unsigned long long)gaps,
         (unsigned long long)missing, (unsigned long long)backwards, (unsigned long long)resets,
         (unsigned long long)bad, sock_drops,
         check ? (", L3 mismatches " + std::to_string(mismatches)).c_str() : "");
  uint32_t w[8] = {uint32_t(dgrams), uint32_t(msgs), uint32_t(hbs), uint32_t(gaps),
                   uint32_t(missing), uint32_t(resets), uint32_t(bad), uint32_t(mismatches)};
  g_log.event(tp::kLogStats, kStatMd, expected, 1, 0, w, 8);
  g_log.event(tp::kLogState, kStStop, 0, 0, 0);
  return gaps || bad || mismatches ? 1 : 0;
}

}  // namespace oec
