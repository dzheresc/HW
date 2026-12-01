// k7echo: control and read the k7_echo latency echo (SFP A) over PCIe.
// Build (static, in Docker on the build VM): g++ -O2 -std=c++23 -static -o k7echo k7echo.cpp
// Run on the PC holding the card:
//   sudo ./k7echo                 counters, link, min/mean/max latency
//   sudo ./k7echo clear [raw] [pf N]   clear stats/histogram; raw = echo unchanged (no MAC swap,
//                                 no filter); pf N = TX prefill N+1 words (default 2)
//   sudo ./k7echo watch [s]       print the summary every s seconds (default 1)
//   sudo ./k7echo hist            histogram of first-in to first-out (non-empty bins)
//   sudo ./k7echo log [n]         the last n per-frame entries (max 64)
//
// Times are XGMII to XGMII inside the FPGA: from the /S/ of the request leaving the RX PCS to
// the /S/ (first) or the end of the last FCS byte (total) of the reply entering the TX PCS.
// The histogram and the log share the window 0xC00..0xFFF (BAR0 is 4 KB), CTRL[8] picks one.
// Ticks are 322.265625 MHz (3.103 ns). The bias below (true minus counted, from sim/tb_echo.sv)
// covers the RX synchroniser and the register stages at both ends; per frame the result is
// good to about +-6 ns (the PCS clocks skip one edge in 33), the mean to well under 1 ns.
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>

namespace {

constexpr uint32_t kMagic = 0x4B375043;    // "K7PC"
constexpr uint32_t kVersion = 0x00060000;  // k7_echo (any 0x0006xxxx minor)
constexpr uint32_t kEcho = 0x200;
constexpr uint32_t kWin = 0xC00;   // CTRL[8]: 0 histogram, 1 log
constexpr double kTickNs = 1e3 / 322.265625;
constexpr double kByteNs = 0.8;
constexpr double kBiasFirstNs = 14.45;
constexpr double kBiasTotalNs = 14.58;

volatile uint32_t* bar = nullptr;
uint32_t Rd(uint32_t off) { return bar[off / 4]; }
void Wr(uint32_t off, uint32_t v) { bar[off / 4] = v; }

uint32_t ReadHex(const std::filesystem::path& path) {
  std::ifstream in(path);
  uint32_t value = 0;
  in >> std::hex >> value;
  return value;
}

std::filesystem::path FindDevice() {
  for (const auto& entry : std::filesystem::directory_iterator("/sys/bus/pci/devices")) {
    if (ReadHex(entry.path() / "vendor") == 0x10EE && ReadHex(entry.path() / "device") == 0x7022) {
      return entry.path();
    }
  }
  return {};
}

double FirstNs(uint32_t ticks) { return ticks * kTickNs + kBiasFirstNs; }
double TotalNs(uint32_t ticks) { return ticks * kTickNs + kBiasTotalNs; }

void Summary() {
  const uint32_t ctrl = Rd(kEcho + 0x10);
  std::printf("SFP A echo  %s  mode %s, prefill %u | rx starts %u, dropped %u, echoed %u, underflow %u\n",
              (Rd(kEcho + 0x2C) & 1) ? "LINK UP" : "link down", (ctrl & 1) ? "raw" : "swap",
              ((ctrl >> 4) & 3) + 1, Rd(kEcho + 0x00), Rd(kEcho + 0x04), Rd(kEcho + 0x08),
              Rd(kEcho + 0x0C));
  const uint32_t n = Rd(kEcho + 0x30);
  if (n == 0) {
    std::printf("  no frames measured since the last clear\n");
    return;
  }
  const uint32_t fmm = Rd(kEcho + 0x14), tmm = Rd(kEcho + 0x18);
  const uint64_t fsum = Rd(kEcho + 0x1C) | (uint64_t{Rd(kEcho + 0x20)} << 32);
  const uint64_t tsum = Rd(kEcho + 0x24) | (uint64_t{Rd(kEcho + 0x28)} << 32);
  std::printf("  %u frames  first in -> first out: min %.1f  mean %.2f  max %.1f ns\n", n,
              FirstNs(fmm & 0xFFFF), FirstNs(0) + kTickNs * double(fsum) / n, FirstNs(fmm >> 16));
  std::printf("  %*s  first in -> last out:  min %.1f  mean %.2f  max %.1f ns\n",
              int(std::to_string(n).size()) + 7, "", TotalNs(tmm & 0xFFFF),
              TotalNs(0) + kTickNs * double(tsum) / n, TotalNs(tmm >> 16));
}

void Page(int p) { Wr(kEcho + 0x10, (Rd(kEcho + 0x10) & 0x31u) | (uint32_t(p) << 8)); }

void Hist() {
  Page(0);
  uint64_t total = 0;
  uint32_t h[256];
  for (int i = 0; i < 256; ++i) total += (h[i] = Rd(kWin + 4 * i));
  std::printf("first in -> first out, %llu frames (bins of %.3f ns, lane offsets not applied)\n",
              static_cast<unsigned long long>(total), kTickNs);
  for (int i = 0; i < 256; ++i) {
    if (h[i] == 0) continue;
    std::printf("  %3d ticks %7.1f ns %10u  %5.1f%%\n", i, FirstNs(i), h[i], 100.0 * h[i] / total);
  }
}

void Log(int n) {
  const uint32_t count = Rd(kEcho + 0x38);
  if (n > 64) n = 64;
  if (uint32_t(n) > count) n = int(count);
  Page(1);
  std::printf("   entry        seq  bytes lane4  first ns  total ns  flags\n");
  for (uint32_t e = count - n; e < count; ++e) {
    const uint32_t base = kWin + 16 * (e % 64);
    const uint32_t w0 = Rd(base), w1 = Rd(base + 4), w2 = Rd(base + 8), w3 = Rd(base + 12);
    if ((w3 & 0xFFFF) != (e & 0xFFFF)) continue;  // overwritten while reading
    const int sh = (w2 >> 20) & 1, tl = (w2 >> 16) & 15;
    std::printf("%8u %10u %6u %5d %9.1f %9.1f  %s%s\n", e, w1, w2 & 0x3FFF, sh,
                FirstNs(w0 >> 16) - 4 * sh * kByteNs,
                TotalNs(w0 & 0xFFFF) + (tl - 4 * sh) * kByteNs, (w2 >> 21) & 1 ? "underflow " : "",
                (w2 >> 22) & 1 ? "raw" : "");
  }
}

}  // namespace

int main(int argc, char** argv) {
  const std::string cmd = argc > 1 ? argv[1] : "";
  const auto device = FindDevice();
  if (device.empty()) {
    std::fprintf(stderr, "no 10ee:7022 device found\n");
    return 1;
  }
  std::ofstream(device / "enable") << "1";  // no driver is bound: turn memory decoding on
  const int fd = open((device / "resource0").c_str(), O_RDWR | O_SYNC);
  if (fd < 0) {
    std::perror("open resource0 (run as root?)");
    return 1;
  }
  void* map = mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (map == MAP_FAILED) {
    std::perror("mmap BAR0");
    return 1;
  }
  bar = static_cast<volatile uint32_t*>(map);
  if (Rd(0) != kMagic || (Rd(4) >> 16) != (kVersion >> 16) || Rd(kEcho + 0x3C) != 0x4543484F) {
    std::fprintf(stderr, "not k7_echo: ID %08x VERSION %08x\n", Rd(0), Rd(4));
    return 1;
  }
  if (cmd == "clear") {
    uint32_t v = 0x80000000u | (2u << 4);
    for (int i = 2; i < argc; ++i) {
      if (!std::strcmp(argv[i], "raw")) v |= 1;
      if (!std::strcmp(argv[i], "pf") && i + 1 < argc) {
        v = (v & ~0x30u) | ((std::atoi(argv[++i]) & 3u) << 4);
      }
    }
    Wr(kEcho + 0x10, v);
    usleep(1000);
    Summary();
  } else if (cmd == "watch") {
    const int s = argc > 2 ? std::atoi(argv[2]) : 1;
    for (;;) {
      Summary();
      std::fflush(stdout);
      sleep(s > 0 ? s : 1);
    }
  } else if (cmd == "hist") {
    Hist();
  } else if (cmd == "log") {
    Log(argc > 2 ? std::atoi(argv[2]) : 16);
  } else {
    Summary();
  }
  return 0;
}
