// trlog - drain the k7_trader event log (K7 card, 10ee:7022) over PCIe BAR0.
// Build (on the build VM): see Makefile.  Run on oldgamer as root: trlog -o tr.log [--decode] [--follow]
#include "fpgalog.h"

// k7_trader identity (R3's K7 shell, k7_trader/README.md): VERSION 0x0011xxxx, MAGIC "TRDR".
constexpr uint16_t kTraderVerMajor = 0x0011;
constexpr uint32_t kTraderMagic = 0x54524452;  // "TRDR"

// Register names of k7_trader/README.md "BAR0" (0xE00..0xFFC).
static std::string trader_reg(uint32_t off) {
  std::string n = fpgalog::log_reg_name(off);
  if (!n.empty()) return n;
  switch (off) {
    case 0xE10: return "KILL";
    case 0xE14: return "USER";
    case 0xE18: return "RATE";
    case 0xE1C: return "EX_MAC_LO";
    case 0xE20: return "EX_MAC_HI";
    case 0xE24: return "T2T_CTRL";
    case 0xE2C: return "STATUS";
    case 0xE30: return "T2T_SUM_HI";
    case 0xE38: return "EX_IP";
    case 0xE3C: return "ACK_TIMEOUT";
  }
  char b[32];
  if (off >= 0xE40 && off < 0xEC0) {  // per symbol, stride 0x20
    static const char* f[] = {"FV", "EDGE", "CLIP", "MAX_POS", "ENABLE", "", "", ""};
    const char* x = f[(off & 0x1F) >> 2];
    if (*x) return std::snprintf(b, sizeof b, "%s[%u]", x, (off - 0xE40) >> 5), b;
  }
  return "";
}

static std::string trader_describe(const tp::LogRecord& r) {
  char b[240];
  uint32_t w[8];
  std::memcpy(w, r.msg, 32);
  if (r.kind == tp::kLogState && r.code == fpgalog::kCodeRegWrite)
    return fpgalog::reg_write_text(r.peer_ip, r.aux, trader_reg(r.peer_ip));
  if (r.kind == tp::kLogState && r.code == 0x0101) {
    std::snprintf(b, sizeof b, "md-epoch %u -> %u", r.peer_ip, r.aux);
    return b;
  }
  if (r.kind == tp::kLogState && r.code == 3) {
    std::snprintf(b, sizeof b, "position sym %u = %d", r.peer_ip, int32_t(r.aux));
    return b;
  }
  if (r.kind == tp::kLogDecision && r.code >= 1 && r.code <= 8) {
    static const char* d[] = {nullptr, "fired", "edge-not-met", "position-limit", "rate-limit", "order-outstanding",
                              "kill-switch", "disabled", "top-unknown"};
    std::snprintf(b, sizeof b, "eval sym %u %s qty %u", r.peer_ip, d[r.code], r.aux);
    return b;
  }
  if (r.kind == tp::kLogError && r.code >= 1 && r.code <= 9) {
    static const char* d[] = {nullptr, "bad-fcs", "ip-fragment", "bad-magic", "bad-version", "count>40",
                              "bad-length", "buffer-full", "md-seq-gap", "kill-gate-drop"};
    if (r.code == 8) std::snprintf(b, sizeof b, "md-seq-gap expected %u got %u", r.peer_ip, r.aux);
    else if (r.code == 9) std::snprintf(b, sizeof b, "kill-gate-drop aux %u", r.aux);
    else
      std::snprintf(b, sizeof b, "drop %s from %s:%u udp-len %u", d[r.code], fpgalog::ip_str(r.peer_ip).c_str(),
                    r.peer_port, r.aux);
    return b;
  }
  if (r.kind == tp::kLogStats && r.code == 1) {
    std::snprintf(b, sizeof b,
                  "stats fills %u rejects %u | md-dgrams %u md-msgs %u oe-dgrams %u oe-msgs %u orders %u rx-drops %u "
                  "seq-gaps %u log-drops %u",
                  r.peer_ip, r.aux, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
    return b;
  }
  if (r.kind == tp::kLogStats && r.code == 2) {
    std::snprintf(b, sizeof b,
                  "evals fired %u edge-not-met %u position-limit %u rate-limit %u order-outstanding %u kill %u "
                  "disabled %u top-unknown %u",
                  w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
    return b;
  }
  return "";
}

// --stats: counters, tick-to-trade stats and histogram, parameters (read-only).
static void trader_stats(fpgalog::Bar& b) {
  struct R { uint32_t off; const char* name; };
  static const R cnt[] = {{0xEC0, "MD_DGRAMS"}, {0xEC4, "MD_MSGS"}, {0xEC8, "OE_DGRAMS"}, {0xECC, "OE_MSGS"},
                          {0xED0, "ORDERS"}, {0xED4, "KILL_DROPS"}, {0xED8, "RX_DROPS"}, {0xEDC, "SEQ_GAPS"},
                          {0xEE0, "EPOCH_CHANGES"}, {0xEE4, "FILLS"}, {0xEE8, "REJECTS"}, {0xEEC, "FILLED_QTY"}};
  std::printf("STATUS        0x%x (SFP A link %s)\nKILL          %u\nUSER          %u\nRATE          %u\n"
              "LOG_SEQ       %u\nLOG_DROPS     %u\n",
              b.rd(0xE2C), (b.rd(0xE2C) & 1) ? "up" : "down", b.rd(0xE10) & 1, b.rd(0xE14) & 0xFFFF, b.rd(0xE18),
              b.rd(fpgalog::R_LOG_SEQ), b.rd(fpgalog::R_LOG_DROPS));
  for (auto& r : cnt) std::printf("%-13s %u\n", r.name, b.rd(r.off));
  std::printf("sym        fv   edge   clip max_pos enable\n");
  for (uint32_t s = 0; s < 4; s++) {
    uint32_t base = 0xE40 + 0x20 * s;
    std::printf("%3u %9u %6u %6u %7u %6u\n", s, b.rd(base), b.rd(base + 4), b.rd(base + 8), b.rd(base + 0xC),
                b.rd(base + 0x10) & 1);
  }
  uint32_t n = b.rd(0xEF8), mn = b.rd(0xEF0), mx = b.rd(0xEF4);
  uint64_t sum = (uint64_t(b.rd(0xE30)) << 32) | b.rd(0xEFC);
  if (n == 0) {
    std::printf("T2T           no orders yet\n");
    return;
  }
  // 156.25 M counted edges per second: 6.4 ns per cycle (protocol.md).
  std::printf("T2T cycles    count %u min %u max %u mean %.2f  (ns: min %.1f max %.1f mean %.1f)\n", n, mn, mx,
              double(sum) / n, mn * 6.4, mx * 6.4, double(sum) / n * 6.4);
  std::printf("T2T histogram (4-cycle bins, non-zero):");
  for (uint32_t i = 0; i < 64; i++) {
    uint32_t c = b.rd(0xF00 + 4 * i);
    if (c) {
      if (i == 63) std::printf(" >=252:%u", c);
      else std::printf(" %u-%u:%u", 4 * i, 4 * i + 3, c);
    }
  }
  std::printf("\n");
}

// RW/WO registers of the trader's BAR0 map (writes to them are logged as 0x20/0x0100).
static bool trader_writable(uint32_t off) {
  if (off == 0xE0C || (off >= 0xE10 && off <= 0xE24) || off == 0xE38 || off == 0xE3C) return true;
  if (off >= 0xE40 && off < 0xEC0) return (off & 0x1F) <= 0x10;  // FV, EDGE, CLIP, MAX_POS, ENABLE [s]
  return false;
}

int main(int argc, char** argv) {
  const fpgalog::Target t{"trlog", "k7_trader", 0x10EE, 0x7022, 0x4B375043 /* "K7PC" */, kTraderVerMajor, kTraderMagic,
                          tp::kCompTrader, trader_stats, trader_describe, trader_writable};
  return fpgalog::run(t, argc, argv);
}
