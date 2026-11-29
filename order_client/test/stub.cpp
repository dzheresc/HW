// stub.cpp - oec-stub: tiny loopback stand-in for the exchange, to test oec without exsim.
// NOT a matching engine: orders never match. It answers 'O' with 'A' (or 'J' for the simple
// checks), IOC with 'A' + 'C' 'I' (or, with --fill-ioc, a canned full 'E'), 'X' with 'C' 'U' / 'J',
// publishes MD 'A'/'X' + 'Q' for resting orders and 1 ms snapshot heartbeats, and can inject MD
// gaps (--drop-md N) and an epoch change (--clear-after N).
#include "../include/trading_proto.h"
#include <arpa/inet.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <map>
#include <netinet/in.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <tuple>
#include <unistd.h>
#include <vector>

static uint64_t now_ns() {
  timespec t;
  clock_gettime(CLOCK_REALTIME, &t);
  return uint64_t(t.tv_sec) * 1000000000ull + t.tv_nsec;
}

struct Order { uint16_t sym, user; uint8_t side; uint32_t px, qty; std::tuple<uint32_t, uint16_t> sess; uint32_t token; };
struct Sess { uint32_t next = 1; };

static int oe_fd, md_fd;
static sockaddr_in md_dst;
static uint8_t epoch = 1;
static uint32_t md_seq = 1, next_ref = 1, match_id = 1;
static uint32_t drop_every = 0, md_dgrams = 0, clear_after = 0, n_in = 0;
static bool fill_ioc = false;
static std::map<uint32_t, Order> book;   // ref -> resting order
static std::map<std::tuple<uint32_t, uint16_t>, Sess> sessions;
static uint32_t band_base = tp::kDefaultBandBase;

static void send_dgram(int fd, const sockaddr_in& to, uint16_t magic, uint32_t seq, uint8_t flags,
                       const std::vector<tp::Msg>& m) {
  uint8_t buf[16 + 40 * 32];
  tp::Header h{};
  h.magic = magic;
  h.count = uint8_t(m.size());
  h.version = tp::kVersion;
  h.seq = seq;
  h.epoch = epoch;
  h.flags = flags;
  tp::set_ts48(h, now_ns());
  memcpy(buf, &h, 16);
  for (size_t i = 0; i < m.size(); i++) memcpy(buf + 16 + 32 * i, m[i].raw, 32);
  sendto(fd, buf, 16 + 32 * m.size(), 0, (const sockaddr*)&to, sizeof to);
}

static tp::Msg top_of(uint16_t sym, uint64_t ts) {
  tp::Msg q{};
  q.md_top.type = tp::kMdTop;
  q.md_top.symbol = sym;
  q.md_top.ts = ts;
  std::map<uint32_t, uint64_t> bids, asks;
  for (auto& kv : book)
    if (kv.second.sym == sym) (kv.second.side == tp::kBuy ? bids : asks)[kv.second.px] += kv.second.qty;
  if (!bids.empty()) {
    q.md_top.flags |= tp::kTopBidValid;
    q.md_top.bid_px = bids.rbegin()->first;
    q.md_top.bid_qty = uint32_t(bids.rbegin()->second);
  }
  if (!asks.empty()) {
    q.md_top.flags |= tp::kTopAskValid;
    q.md_top.ask_px = asks.begin()->first;
    q.md_top.ask_qty = uint32_t(asks.begin()->second);
  }
  return q;
}

static void publish(std::vector<tp::Msg>& md) {
  if (md.empty()) return;
  uint32_t seq = md_seq;
  md_seq += uint32_t(md.size());
  md_dgrams++;
  if (drop_every && md_dgrams % drop_every == 0) return;  // injected loss
  send_dgram(md_fd, md_dst, tp::kMagicMD, seq, 0, md);
}

int main(int argc, char** argv) {
  uint16_t port = tp::kPortOE, md_port = tp::kPortMD;
  for (int i = 1; i < argc; i++) {
    std::string a = argv[i];
    auto val = [&]() { return i + 1 < argc ? strtoul(argv[++i], nullptr, 0) : 0ul; };
    if (a == "--port") port = uint16_t(val());
    else if (a == "--md-port") md_port = uint16_t(val());
    else if (a == "--drop-md") drop_every = uint32_t(val());
    else if (a == "--clear-after") clear_after = uint32_t(val());
    else if (a == "--band-base") band_base = uint32_t(val());
    else if (a == "--fill-ioc") fill_ioc = true;
    else {
      fprintf(stderr, "usage: oec-stub [--port 9000] [--md-port 9100] [--drop-md N] [--clear-after N] [--fill-ioc]\n");
      return 2;
    }
  }
  oe_fd = socket(AF_INET, SOCK_DGRAM, 0);
  md_fd = socket(AF_INET, SOCK_DGRAM, 0);
  sockaddr_in a{};
  a.sin_family = AF_INET;
  a.sin_port = htons(port);
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(oe_fd, (sockaddr*)&a, sizeof a) < 0) return perror("bind"), 1;
  md_dst = a;
  md_dst.sin_port = htons(md_port);
  fprintf(stderr, "oec-stub: OE 127.0.0.1:%u, MD -> 127.0.0.1:%u (no matching)\n", port, md_port);
  uint64_t last_md = now_ns();
  for (;;) {
    pollfd p{oe_fd, POLLIN, 0};
    int pr = poll(&p, 1, 1);
    uint64_t t = now_ns();
    if (pr <= 0) {
      if (t - last_md >= 1000000) {  // 1 ms idle: snapshot heartbeat, one 'Q' per symbol
        std::vector<tp::Msg> s;
        for (uint16_t y = 0; y < tp::kNumSymbols; y++) s.push_back(top_of(y, t));
        send_dgram(md_fd, md_dst, tp::kMagicMD, md_seq, tp::kFlagSnapshot, s);
        last_md = t;
      }
      continue;
    }
    uint8_t buf[2048];
    sockaddr_in src{};
    socklen_t sl = sizeof src;
    ssize_t r = recvfrom(oe_fd, buf, sizeof buf, 0, (sockaddr*)&src, &sl);
    tp::Header h;
    if (r < 16) continue;
    memcpy(&h, buf, 16);
    if (h.magic != tp::kMagicOE || h.version != tp::kVersion || h.count > 40 || r != 16 + 32 * h.count) continue;
    auto key = std::make_tuple(ntohl(src.sin_addr.s_addr), ntohs(src.sin_port));
    auto& ss = sessions[key];
    std::map<std::tuple<uint32_t, uint16_t>, std::vector<tp::Msg>> out;  // per session
    std::vector<tp::Msg> md;
    for (int i = 0; i < h.count; i++) {
      tp::Msg m;
      memcpy(m.raw, buf + 16 + 32 * i, 32);
      n_in++;
      auto rej = [&](uint8_t reason) {
        tp::Msg j{};
        j.rejected.type = tp::kRejected;
        j.rejected.reason = reason;
        j.rejected.rej_type = m.type;
        j.rejected.symbol = m.enter.symbol;
        j.rejected.user = m.enter.user;
        j.rejected.token = m.enter.token;
        j.rejected.ts = t;
        out[key].push_back(j);
      };
      std::vector<uint16_t> touched;
      if (m.type == tp::kEnter) {
        auto& e = m.enter;
        if (e.symbol >= tp::kNumSymbols) { rej(tp::kRejSymbol); continue; }
        if ((e.side != tp::kBuy && e.side != tp::kSell) || e.tif > 1) { rej(tp::kRejSideTif); continue; }
        if (e.qty == 0 || e.qty > tp::kMaxQty) { rej(tp::kRejQty); continue; }
        if (e.price < band_base || e.price > band_base + tp::kBandTicks - 1) { rej(tp::kRejPrice); continue; }
        uint32_t ref = next_ref++;
        tp::Msg ac{};
        ac.accepted = {tp::kAccepted, e.side, e.tif, 0, e.symbol, e.user, e.token, e.price, e.qty, ref, t};
        out[key].push_back(ac);
        if (e.tif == tp::kIoc) {
          if (fill_ioc) {  // canned full fill, no counterparty
            tp::Msg ex{};
            ex.executed = {tp::kExecuted, e.side, tp::kLiqRemoved, 0, e.symbol, e.user, e.token, e.price, e.qty, ref,
                           match_id++, 0};
            out[key].push_back(ex);
          } else {
            tp::Msg c{};
            c.canceled = {tp::kCanceled, tp::kCxlIoc, {0, 0}, e.symbol, e.user, e.token, 0, e.qty, ref, t};
            out[key].push_back(c);
          }
          continue;
        }
        book[ref] = {e.symbol, e.user, e.side, e.price, e.qty, key, e.token};
        tp::Msg ad{};
        ad.md_add.type = tp::kMdAdd;
        ad.md_add.side = e.side;
        ad.md_add.symbol = e.symbol;
        ad.md_add.order_ref = ref;
        ad.md_add.price = e.price;
        ad.md_add.qty = e.qty;
        ad.md_add.ts = t;
        md.push_back(ad);
        md.push_back(top_of(e.symbol, t));
      } else if (m.type == tp::kCancel) {
        auto& x = m.cancel;
        if (x.symbol >= tp::kNumSymbols) { rej(tp::kRejSymbol); continue; }
        auto it = book.find(x.order_ref);
        if (it == book.end() || it->second.sym != x.symbol) { rej(tp::kRejUnknownRef); continue; }
        if (it->second.user != x.user) { rej(tp::kRejNotOwner); continue; }
        tp::Msg c{};
        c.canceled = {tp::kCanceled, tp::kCxlUser, {0, 0}, x.symbol, x.user, x.token, 0, it->second.qty, x.order_ref, t};
        out[it->second.sess].push_back(c);
        tp::Msg mx{};
        mx.md_cancel.type = tp::kMdCancel;
        mx.md_cancel.side = it->second.side;
        mx.md_cancel.symbol = x.symbol;
        mx.md_cancel.order_ref = x.order_ref;
        mx.md_cancel.canceled = it->second.qty;
        mx.md_cancel.ts = t;
        book.erase(it);
        md.push_back(mx);
        md.push_back(top_of(x.symbol, t));
      } else {
        rej(tp::kRejType);
      }
    }
    for (auto& kv : out) {
      auto& se = sessions[kv.first];
      sockaddr_in to{};
      to.sin_family = AF_INET;
      to.sin_addr.s_addr = htonl(std::get<0>(kv.first));
      to.sin_port = htons(std::get<1>(kv.first));
      send_dgram(oe_fd, to, tp::kMagicOE, se.next, 0, kv.second);
      se.next += uint32_t(kv.second.size());
    }
    (void)ss;
    publish(md);
    if (!md.empty()) last_md = t;
    if (clear_after && n_in >= clear_after) {  // CLEAR: kill everything, new epoch
      std::vector<tp::Msg> kx;
      for (auto& kv : book) {
        tp::Msg mx{};
        mx.md_cancel.type = tp::kMdCancel;
        mx.md_cancel.side = kv.second.side;
        mx.md_cancel.symbol = kv.second.sym;
        mx.md_cancel.order_ref = kv.first;
        mx.md_cancel.canceled = kv.second.qty;
        mx.md_cancel.ts = t;
        kx.push_back(mx);
        if (kx.size() == 39) publish(kx), kx.clear();
        tp::Msg c{};  // OE 'C' 'K' to the owner, old epoch
        c.canceled = {tp::kCanceled, tp::kCxlKilled, {0, 0}, kv.second.sym, kv.second.user, kv.second.token, 0,
                      kv.second.qty, kv.first, t};
        sockaddr_in to{};
        to.sin_family = AF_INET;
        to.sin_addr.s_addr = htonl(std::get<0>(kv.second.sess));
        to.sin_port = htons(std::get<1>(kv.second.sess));
        auto& se = sessions[kv.second.sess];
        send_dgram(oe_fd, to, tp::kMagicOE, se.next++, 0, {c});
      }
      publish(kx);
      book.clear();
      epoch = epoch == 255 ? 1 : epoch + 1;
      md_seq = next_ref = match_id = 1;
      sessions.clear();
      clear_after = 0;
      fprintf(stderr, "oec-stub: CLEAR, epoch %u\n", epoch);
    }
  }
}
