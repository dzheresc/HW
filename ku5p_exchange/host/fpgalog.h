// fpgalog.h - shared core of exlog (ku5p_exchange/host) and trlog (k7_trader/host): drains the
// trading sim's v1 PIO event log through BAR0 (protocol.md "Logging"), writes raw 64-byte records
// and/or decodes them, and reports log_seq gaps and LOG_DROPS.
// Byte-identical copies live in ku5p_exchange/host/ and k7_trader/host/; change both together.
// Each front end defines a Target and calls fpgalog::run(). Header-only, C++17, no dependencies
// besides ../include/trading_proto.h.
#pragma once
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#include "../include/trading_proto.h"

namespace fpgalog {

// ---- register map: the only place the offsets live -------------------------------------------
// 0x000/0x004 are the common ID/VERSION registers of every design (ku5p_pcie / k7_cap base).
// The log registers are the same on both cards (team lead, 2026-11-29; R3 uses them on the K7).
constexpr uint32_t R_ID = 0x000, R_VER = 0x004;
constexpr uint32_t R_LOG_COUNT = 0xE00;  // complete records waiting in the FIFO (read restarts a partial record)
constexpr uint32_t R_LOG_DATA = 0xE04;   // 16 reads = one record, little-endian words; popped on the 16th
constexpr uint32_t R_LOG_DROPS = 0xE08;  // records dropped because the FIFO was full (cumulative)
constexpr uint32_t R_LOG_CTRL = 0xE0C;   // enable bit per kind + LOG_CLEAR (layout TBD: read-only here)
constexpr size_t kBarBytes = 4096;
constexpr uint32_t kAllOnes = 0xFFFFFFFFu;

// What a front end drains.
struct Target {
  const char* tool;       // "exlog"
  const char* design;     // "ku5p_exchange"
  uint16_t vendor, device;
  uint32_t id;            // BAR0 0x000 board ID ("KUPC" / "K7PC")
  uint16_t ver_major;     // VERSION >> 16 = design family
  uint8_t component;      // tp::kCompExchange / kCompTrader
};

[[noreturn]] inline void die(const std::string& m) { throw std::runtime_error(m); }

// ---- BAR access ------------------------------------------------------------------------------
class Bar {
 public:
  virtual ~Bar() = default;
  virtual uint32_t rd(uint32_t off) = 0;
  virtual std::string where() const = 0;
};

// Real device: sysfs resource0 of the PCI function (needs root, no driver bound).
class SysfsBar : public Bar {
 public:
  explicit SysfsBar(const std::string& bdf) : bdf_(bdf) {
    std::string base = "/sys/bus/pci/devices/" + bdf;
    if (FILE* en = std::fopen((base + "/enable").c_str(), "w")) {  // memory decoding on
      std::fputs("1", en);
      std::fclose(en);
    }
    fd_ = open((base + "/resource0").c_str(), O_RDWR | O_SYNC);
    if (fd_ < 0) die("open " + base + "/resource0: " + strerror(errno) + " (run as root?)");
    void* p = mmap(nullptr, kBarBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, 0);
    if (p == MAP_FAILED) die("mmap BAR0 failed");
    p_ = static_cast<volatile uint32_t*>(p);
  }
  ~SysfsBar() override {
    munmap(const_cast<uint32_t*>(p_), kBarBytes);
    close(fd_);
  }
  uint32_t rd(uint32_t off) override { return p_[off / 4]; }
  std::string where() const override { return bdf_; }

 private:
  std::string bdf_;
  int fd_ = -1;
  volatile uint32_t* p_ = nullptr;
};

// Test double: a file mmap'd in place of resource0 (ID, VERSION, LOG_DROPS, LOG_CTRL are read from
// it at their offsets, so a test can change them while the tool runs), plus a model of the log
// FIFO with the hardware's read side effects, fed from a file of raw 64-byte records:
//   - LOG_COUNT returns the records waiting (at most `visible` new ones per read, to emulate a
//     FIFO that fills while it is drained) and restarts a partially read record at word 0;
//   - LOG_DATA returns the next word of the head record and pops it on the 16th word;
//   - every `drop_every`-th record is "dropped" (never enters the FIFO) and LOG_DROPS in the file is
//     incremented, as the FPGA does when the FIFO is full.
class FakeBar : public Bar {
 public:
  FakeBar(const std::string& bar_file, const std::string& fifo_file, uint32_t visible, uint32_t drop_every)
      : file_(bar_file), visible_(visible ? visible : 0xFFFFFFFFu), drop_every_(drop_every) {
    fd_ = open(bar_file.c_str(), O_RDWR);
    if (fd_ < 0) die("open fake BAR " + bar_file + ": " + strerror(errno));
    struct stat st;
    if (fstat(fd_, &st) < 0 || size_t(st.st_size) < kBarBytes) die("fake BAR file must be >= 4096 bytes");
    void* p = mmap(nullptr, kBarBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd_, 0);
    if (p == MAP_FAILED) die("mmap fake BAR failed");
    p_ = static_cast<volatile uint32_t*>(p);
    if (!fifo_file.empty()) {
      std::ifstream f(fifo_file, std::ios::binary);
      if (!f) die("open fake FIFO " + fifo_file);
      tp::LogRecord r;
      uint32_t n = 0;
      while (f.read(reinterpret_cast<char*>(&r), sizeof r)) {
        if (drop_every_ && ++n % drop_every_ == 0) {
          dropped_.push_back(pending_.size());  // dropped just before this position
          continue;
        }
        pending_.push_back(r);
      }
    }
  }
  ~FakeBar() override {
    munmap(const_cast<uint32_t*>(p_), kBarBytes);
    close(fd_);
  }
  uint32_t rd(uint32_t off) override {
    if (off == R_LOG_COUNT) {
      word_ = 0;  // restart a partial record
      // Make up to `visible` more records "arrive"; count drops that happened before them.
      size_t target = std::min(pending_.size(), size_t(head_ + avail_) + visible_);
      while (arrived_ < target) {
        while (di_ < dropped_.size() && dropped_[di_] <= arrived_) {
          p_[R_LOG_DROPS / 4] = p_[R_LOG_DROPS / 4] + 1;
          di_++;
        }
        arrived_++;
      }
      if (arrived_ == pending_.size())  // drops after the last record happen too
        for (; di_ < dropped_.size(); di_++) p_[R_LOG_DROPS / 4] = p_[R_LOG_DROPS / 4] + 1;
      avail_ = uint32_t(arrived_ - head_);
      return avail_;
    }
    if (off == R_LOG_DATA) {
      if (head_ >= arrived_) return 0;  // empty FIFO: hardware returns 0 (no pop)
      uint32_t w;
      std::memcpy(&w, reinterpret_cast<const uint8_t*>(&pending_[head_]) + 4 * word_, 4);
      if (++word_ == 16) {
        word_ = 0;
        head_++;
        if (avail_) avail_--;
      }
      return w;
    }
    return p_[off / 4];
  }
  std::string where() const override { return "fake " + file_; }

 private:
  std::string file_;
  int fd_ = -1;
  volatile uint32_t* p_ = nullptr;
  std::vector<tp::LogRecord> pending_;
  std::vector<size_t> dropped_;
  size_t head_ = 0, arrived_ = 0, di_ = 0;
  uint32_t avail_ = 0, word_ = 0, visible_, drop_every_;
};

// ---- device selection (as fpgaflash) ---------------------------------------------------------
inline std::string read1(const std::string& p) {
  std::ifstream f(p);
  std::string s;
  std::getline(f, s);
  return s;
}
inline std::vector<std::string> scan(const Target& t) {
  std::vector<std::string> out;
  DIR* d = opendir("/sys/bus/pci/devices");
  if (!d) die("cannot open /sys/bus/pci/devices");
  while (dirent* e = readdir(d)) {
    if (e->d_name[0] == '.') continue;
    std::string b = std::string("/sys/bus/pci/devices/") + e->d_name;
    if (std::strtoul(read1(b + "/vendor").c_str(), nullptr, 16) == t.vendor &&
        std::strtoul(read1(b + "/device").c_str(), nullptr, 16) == t.device)
      out.push_back(e->d_name);
  }
  closedir(d);
  return out;
}

// ---- decoding --------------------------------------------------------------------------------
inline char pc(uint8_t c) { return c >= 32 && c < 127 ? char(c) : '?'; }
inline std::string ip_str(uint32_t ip) {
  char b[20];
  std::snprintf(b, sizeof b, "%u.%u.%u.%u", ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255);
  return b;
}
inline const char* comp_name(uint8_t c) {
  return c == tp::kCompExchange ? "EX" : c == tp::kCompTrader ? "TR" : c == tp::kCompClient ? "CL" : "??";
}
inline const char* kind_name(uint8_t k) {
  switch (k) {
    case tp::kLogOeIn: return "OE-in ";
    case tp::kLogOeOut: return "OE-out";
    case tp::kLogMdOut: return "MD-out";
    case tp::kLogMdIn: return "MD-in ";
    case tp::kLogHdr: return "HDR   ";
    case tp::kLogDecision: return "DECIDE";
    case tp::kLogState: return "STATE ";
    case tp::kLogError: return "ERROR ";
    case tp::kLogStats: return "STATS ";
  }
  return "KIND? ";
}

// One 32-byte protocol message. `request`: client -> exchange set ('O'/'X'); else responses or MD.
inline std::string fmt_msg(const tp::Msg& m, bool md, bool request) {
  char b[200];
  if (md) {
    switch (m.type) {
      case tp::kMdAdd:
        std::snprintf(b, sizeof b, "A add     sym %u %c %u@%u ref %u", m.md_add.symbol, pc(m.md_add.side),
                      m.md_add.qty, m.md_add.price, m.md_add.order_ref);
        return b;
      case tp::kMdExec:
        std::snprintf(b, sizeof b, "E exec    sym %u %c %u@%u ref %u match %u", m.md_exec.symbol,
                      pc(m.md_exec.side), m.md_exec.qty, m.md_exec.price, m.md_exec.order_ref, m.md_exec.match_id);
        return b;
      case tp::kMdCancel:
        std::snprintf(b, sizeof b, "X reduce  sym %u %c ref %u canceled %u remaining %u", m.md_cancel.symbol,
                      pc(m.md_cancel.side), m.md_cancel.order_ref, m.md_cancel.canceled, m.md_cancel.remaining);
        return b;
      case tp::kMdTop: {
        auto& q = m.md_top;
        char bid[32] = "--", ask[32] = "--";
        if (q.flags & tp::kTopBidValid) std::snprintf(bid, sizeof bid, "%u@%u", q.bid_qty, q.bid_px);
        if (q.flags & tp::kTopAskValid) std::snprintf(ask, sizeof ask, "%u@%u", q.ask_qty, q.ask_px);
        std::snprintf(b, sizeof b, "Q top     sym %u bid %s ask %s", q.symbol, bid, ask);
        return b;
      }
    }
  } else if (request) {
    if (m.type == tp::kEnter) {
      auto& e = m.enter;
      std::snprintf(b, sizeof b, "O enter   sym %u %c %s %u@%u user %u tok %u", e.symbol, pc(e.side),
                    e.tif == tp::kIoc ? "IOC" : e.tif == tp::kDay ? "DAY" : "tif?", e.qty, e.price, e.user, e.token);
      return b;
    }
    if (m.type == tp::kCancel) {
      auto& x = m.cancel;
      std::snprintf(b, sizeof b, "X cancel  sym %u ref %u user %u tok %u", x.symbol, x.order_ref, x.user, x.token);
      return b;
    }
  } else {
    switch (m.type) {
      case tp::kAccepted: {
        auto& a = m.accepted;
        std::snprintf(b, sizeof b, "A accept  sym %u %c %s %u@%u user %u tok %u ref %u", a.symbol, pc(a.side),
                      a.tif == tp::kIoc ? "IOC" : "DAY", a.qty, a.price, a.user, a.token, a.order_ref);
        return b;
      }
      case tp::kExecuted: {
        auto& e = m.executed;
        std::snprintf(b, sizeof b, "E exec    sym %u %c %u@%u %c user %u tok %u ref %u match %u leaves %u", e.symbol,
                      pc(e.side), e.qty, e.price, pc(e.liquidity), e.user, e.token, e.order_ref, e.match_id, e.leaves);
        return b;
      }
      case tp::kCanceled: {
        auto& c = m.canceled;
        std::snprintf(b, sizeof b, "C cancel  sym %u qty %u reason %c user %u tok %u ref %u", c.symbol, c.qty,
                      pc(c.reason), c.user, c.token, c.order_ref);
        return b;
      }
      case tp::kRejected: {
        auto& j = m.rejected;
        std::snprintf(b, sizeof b, "J reject  sym %u of '%c' reason %c user %u tok %u", j.symbol, pc(j.rej_type),
                      pc(j.reason), j.user, j.token);
        return b;
      }
    }
  }
  std::string s = std::string(1, pc(m.type)) + " ?       ";
  for (int i = 0; i < 32; i++) {
    std::snprintf(b, sizeof b, "%02x%s", m.raw[i], i % 4 == 3 && i != 31 ? " " : "");
    s += b;
  }
  return s;
}

inline std::string fmt_record(const tp::LogRecord& r) {
  char pre[160];
  std::snprintf(pre, sizeof pre, "%llu %s #%-8u p%u d%-5u %s ", (unsigned long long)r.ts, comp_name(r.component),
                r.log_seq, r.port, r.dgram_id, kind_name(r.kind));
  std::string s = pre;
  tp::Msg m;
  std::memcpy(m.raw, r.msg, 32);
  // Message sets: on the exchange OE-in = requests; on the trader/client OE-out = requests.
  bool exch = r.component == tp::kCompExchange;
  char b[200];
  std::string peer = " [" + ip_str(r.peer_ip) + ":" + std::to_string(r.peer_port) + "]";
  std::string lat = r.aux ? " lat " + std::to_string(r.aux) + (r.component == tp::kCompClient ? " ns" : " cyc") : "";
  switch (r.kind) {
    case tp::kLogOeIn: return s + fmt_msg(m, false, exch) + peer + lat;
    case tp::kLogOeOut: return s + fmt_msg(m, false, !exch) + peer + lat;
    case tp::kLogMdOut:
    case tp::kLogMdIn: return s + fmt_msg(m, true, false) + peer + lat;
    case tp::kLogHdr: {
      tp::Header h;
      std::memcpy(&h, r.msg, sizeof h);
      std::snprintf(b, sizeof b, "%s %s(%04x) v%u count %u seq %u epoch %u flags %u ts48 %llu",
                    r.code == 1 ? "in " : r.code == 2 ? "out" : "?  ",
                    h.magic == tp::kMagicOE ? "OE" : h.magic == tp::kMagicMD ? "MD" : "??", h.magic, h.version,
                    h.count, h.seq, h.epoch, h.flags, (unsigned long long)tp::get_ts48(h));
      return s + b + peer;
    }
    default: {
      uint32_t w[8];
      std::memcpy(w, r.msg, 32);
      // Event codes are per component (each README); printed numerically.
      std::snprintf(b, sizeof b, "code %u w20 0x%x w24 %u aux %u words %x %x %x %x %x %x %x %x", r.code, r.peer_ip,
                    r.peer_port, r.aux, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]);
      return s + b;
    }
  }
}

// ---- drain -----------------------------------------------------------------------------------
inline volatile std::sig_atomic_t g_stop = 0;

struct Options {
  std::string bdf, out, fake_bar, fake_fifo;
  bool decode = false, follow = false, quiet = false, force_ver = false;
  int expect_major = -1;
  uint32_t batch = 256, visible = 0, drop_every = 0;
  double duration = 0;
  int interval_us = 1000;
};

inline void usage(const Target& t) {
  std::fprintf(stderr,
               "usage: %s [-d BDF] [-o FILE] [--decode] [--follow] [--duration S] [--interval-us N] [--batch N]\n"
               "       %s --list\n"
               "  Drains the %s event log FIFO (BAR0 LOG_COUNT/LOG_DATA, protocol.md \"Logging\").\n"
               "  -o FILE       append raw 64-byte records to FILE (default: decode to stdout)\n"
               "  --decode      also decode to stdout when -o is given\n"
               "  --follow      keep polling until Ctrl-C / --duration (default: drain once and exit)\n"
               "  --batch N     at most N records per LOG_COUNT read (256)\n"
               "  --expect-major 0xNNNN  accept another VERSION family (bring-up only)\n"
               "  test: --fake-bar FILE [--fake-fifo RECORDS] [--fake-visible N] [--fake-drop-every N]\n",
               t.tool, t.tool, t.design);
}

inline uint32_t num(const char* opt, const char* v) {
  // base 10, or explicit 0x hex; no trailing junk
  if (!v || !*v) die(std::string(opt) + " needs a value");
  bool hex = v[0] == '0' && (v[1] == 'x' || v[1] == 'X');
  char* e;
  errno = 0;
  unsigned long long x = std::strtoull(v + (hex ? 2 : 0), &e, hex ? 16 : 10);
  if (*e || errno || x > 0xFFFFFFFFull || v[0] == '-') die(std::string("bad value for ") + opt + ": " + v);
  return uint32_t(x);
}

inline int run(const Target& t, int argc, char** argv) {
  Options o;
  bool list = false;
  try {
    for (int i = 1; i < argc; i++) {
      std::string a = argv[i];
      auto val = [&]() -> const char* { return i + 1 < argc ? argv[++i] : nullptr; };
      if (a == "-d") o.bdf = val() ? argv[i] : "";
      else if (a == "-o") { const char* v = val(); if (!v) die("-o needs a file"); o.out = v; }
      else if (a == "--decode") o.decode = true;
      else if (a == "--follow") o.follow = true;
      else if (a == "--quiet" || a == "-q") o.quiet = true;
      else if (a == "--list") list = true;
      else if (a == "--duration") { const char* v = val(); if (!v) die("--duration needs a value"); o.duration = std::atof(v); }
      else if (a == "--interval-us") o.interval_us = int(num("--interval-us", val()));
      else if (a == "--batch") o.batch = num("--batch", val());
      else if (a == "--expect-major") o.expect_major = int(num("--expect-major", val()) & 0xFFFF);
      else if (a == "--fake-bar") { const char* v = val(); if (!v) die("--fake-bar needs a file"); o.fake_bar = v; }
      else if (a == "--fake-fifo") { const char* v = val(); if (!v) die("--fake-fifo needs a file"); o.fake_fifo = v; }
      else if (a == "--fake-visible") o.visible = num("--fake-visible", val());
      else if (a == "--fake-drop-every") o.drop_every = num("--fake-drop-every", val());
      else if (a == "-h" || a == "--help") { usage(t); return 0; }
      else { usage(t); die("unknown argument " + a); }
    }
    if (o.batch == 0) die("--batch must be >= 1");
    if (o.out.empty()) o.decode = true;

    if (list) {
      for (auto& b : scan(t)) std::printf("%s  %04x:%04x\n", b.c_str(), t.vendor, t.device);
      return 0;
    }
    std::unique_ptr<Bar> bar;
    if (!o.fake_bar.empty()) {
      bar.reset(new FakeBar(o.fake_bar, o.fake_fifo, o.visible, o.drop_every));
    } else {
      std::string bdf = o.bdf;
      if (!bdf.empty() && bdf.find(':') == bdf.rfind(':')) bdf = "0000:" + bdf;
      auto all = scan(t);
      if (bdf.empty()) {
        if (all.empty()) die("no " + std::string(t.design) + " device (PCI ID " + [&] {
          char b[16]; std::snprintf(b, sizeof b, "%04x:%04x", t.vendor, t.device); return std::string(b); }() + ") found");
        if (all.size() > 1) {
          std::string m = "several devices found, pick one with -d:";
          for (auto& b : all) m += "\n  " + b;
          die(m);
        }
        bdf = all[0];
      } else {
        bool ok = false;
        for (auto& b : all) ok = ok || b == bdf;
        if (!ok) die(bdf + " is not a " + t.design + " device (wrong PCI ID or not present)");
      }
      bar.reset(new SysfsBar(bdf));
    }

    // Identify the design before touching the FIFO (a LOG_DATA read pops a record).
    uint32_t id = bar->rd(R_ID), ver = bar->rd(R_VER);
    if (id == kAllOnes && ver == kAllOnes) die("BAR0 reads all-ones: link down or device gone");
    uint16_t want = o.expect_major >= 0 ? uint16_t(o.expect_major) : t.ver_major;
    if (id != t.id || (ver >> 16) != want) {
      char b[200];
      std::snprintf(b, sizeof b, "%s: ID 0x%08x VERSION 0x%08x is not %s (want ID 0x%08x, VERSION 0x%04xxxxx)",
                    bar->where().c_str(), id, ver, t.design, t.id, want);
      die(b);
    }
    uint32_t ctrl = bar->rd(R_LOG_CTRL), drops0 = bar->rd(R_LOG_DROPS);
    if (!o.quiet)
      std::fprintf(stderr, "%s: %s on %s, VERSION 0x%08x, LOG_CTRL 0x%08x, LOG_DROPS %u\n", t.tool, t.design,
                   bar->where().c_str(), ver, ctrl, drops0);

    FILE* out = nullptr;
    if (!o.out.empty()) {
      out = std::fopen(o.out.c_str(), "ab");
      if (!out) die("open " + o.out + ": " + strerror(errno));
      std::setvbuf(out, nullptr, _IOFBF, 1 << 20);
    }
    std::signal(SIGINT, [](int) { g_stop = 1; });
    std::signal(SIGTERM, [](int) { g_stop = 1; });

    uint64_t n = 0, gaps = 0, lost = 0, other_comp = 0;
    uint32_t last_seq = 0;
    bool have_seq = false;
    timespec t0;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    auto elapsed = [&]() {
      timespec t1;
      clock_gettime(CLOCK_MONOTONIC, &t1);
      return double(t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9;
    };
    while (!g_stop) {
      if (o.duration > 0 && elapsed() >= o.duration) break;
      uint32_t cnt = bar->rd(R_LOG_COUNT);
      if (cnt == kAllOnes) die("LOG_COUNT reads all-ones: link down or device gone");
      if (cnt == 0) {
        if (!o.follow) break;
        if (out) std::fflush(out);
        usleep(useconds_t(o.interval_us));
        continue;
      }
      uint32_t take = cnt < o.batch ? cnt : o.batch;
      for (uint32_t k = 0; k < take; k++) {
        uint32_t w[16];
        for (int i = 0; i < 16; i++) w[i] = bar->rd(R_LOG_DATA);  // popped on the 16th read
        tp::LogRecord r;
        std::memcpy(&r, w, sizeof r);
        n++;
        if (r.component != t.component) other_comp++;
        if (have_seq && r.log_seq != last_seq + 1) {
          gaps++;
          uint32_t miss = r.log_seq > last_seq ? r.log_seq - last_seq - 1 : 0;
          lost += miss;
          if (!o.quiet)
            std::fprintf(stderr, "%s: WARNING log_seq gap: %u -> %u (%u records lost; LOG_DROPS now %u)\n", t.tool,
                         last_seq, r.log_seq, miss, bar->rd(R_LOG_DROPS));
        }
        last_seq = r.log_seq;
        have_seq = true;
        if (out) std::fwrite(&r, sizeof r, 1, out);
        if (o.decode) std::printf("%s\n", fmt_record(r).c_str());
      }
    }
    if (out) std::fclose(out);
    std::fflush(stdout);
    uint32_t drops1 = bar->rd(R_LOG_DROPS);
    if (!o.quiet || gaps || drops1 != drops0)
      std::fprintf(stderr,
                   "%s: %llu records in %.2f s, log_seq gaps %llu (%llu lost), LOG_DROPS %u -> %u (+%u)%s%s\n", t.tool,
                   (unsigned long long)n, elapsed(), (unsigned long long)gaps, (unsigned long long)lost, drops0, drops1,
                   drops1 - drops0, other_comp ? ", WARNING records of another component" : "",
                   (gaps || drops1 != drops0) ? " -- replay is not exact" : "");
    return gaps || drops1 != drops0 ? 1 : 0;
  } catch (const std::exception& e) {
    std::fprintf(stderr, "%s: %s\n", t.tool, e.what());
    return 2;
  }
}

}  // namespace fpgalog
