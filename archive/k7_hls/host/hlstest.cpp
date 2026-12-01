// hlstest: run the Vitis HLS test kernel (hls/hls_test.cpp) on the K7 (k7_hls) or the KU5P
// (ku5p_hls) over PCIe and check it against the C model.
// Build (static, in Docker on the build VM):
//   g++ -O2 -std=c++23 -static -I../hls -o hlstest hlstest.cpp
// Run on the PC holding the cards:  sudo ./hlstest -b k7|ku5p [iterations]
//
// BAR0 0xC00..0xFFF is the kernel's s_axilite slave (HLS map: 0x00 control, 0x10 return,
// 0x18 n, 0x20 key, 0x100..0x1FF buf[64]); the rest of BAR0 is the usual spi_regs.
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <random>
#include <string>

#include "hls_test.h"

namespace {

struct Board {
  const char* name;
  uint16_t device;
  uint32_t id, version;  // ID register, VERSION major (bits 31:16)
};
constexpr Board kBoards[] = {
    {"k7", 0x7022, 0x4B375043, 0x0007},    // k7_hls
    {"ku5p", 0x9021, 0x4B555043, 0x000B},  // ku5p_hls
};

constexpr uint32_t kK = 0xC00;  // kernel base in BAR0
constexpr uint32_t kCtrl = kK + 0x00, kRet = kK + 0x10, kN = kK + 0x18, kKey = kK + 0x20,
                   kBuf = kK + 0x100;

volatile uint32_t* bar = nullptr;
uint32_t Rd(uint32_t off) { return bar[off / 4]; }
void Wr(uint32_t off, uint32_t v) { bar[off / 4] = v; }

uint32_t ReadHex(const std::filesystem::path& path) {
  std::ifstream in(path);
  uint32_t value = 0;
  in >> std::hex >> value;
  return value;
}

std::filesystem::path FindDevice(uint16_t device) {
  for (const auto& entry : std::filesystem::directory_iterator("/sys/bus/pci/devices")) {
    if (ReadHex(entry.path() / "vendor") == 0x10EE && ReadHex(entry.path() / "device") == device) {
      return entry.path();
    }
  }
  return {};
}

}  // namespace

int main(int argc, char** argv) {
  const Board* board = nullptr;
  int iters = 1000;
  for (int i = 1; i < argc; ++i) {
    if (!std::strcmp(argv[i], "-b") && i + 1 < argc) {
      for (const auto& b : kBoards) {
        if (!std::strcmp(argv[i + 1], b.name)) board = &b;
      }
      ++i;
    } else {
      iters = std::atoi(argv[i]);
    }
  }
  if (!board) {
    std::fprintf(stderr, "usage: hlstest -b k7|ku5p [iterations]\n");
    return 2;
  }
  const auto device = FindDevice(board->device);
  if (device.empty()) {
    std::fprintf(stderr, "no 10ee:%04x device found\n", board->device);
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
  if (Rd(0) != board->id || (Rd(4) >> 16) != board->version) {
    std::fprintf(stderr, "not the %s HLS design: ID %08x VERSION %08x\n", board->name, Rd(0), Rd(4));
    return 1;
  }
  std::printf("%s %s  ID %08x  VERSION %08x  kernel control %08x\n", board->name,
              device.filename().c_str(), Rd(0), Rd(4), Rd(kCtrl));

  std::mt19937 rng(12345);
  int fails = 0;
  double busy_us = 0;
  for (int it = 0; it < iters; ++it) {
    uint32_t buf[N], want[N];
    const uint32_t n = it == 0 ? N : rng() % (N + 8), key = rng();
    for (int i = 0; i < N; ++i) {
      buf[i] = want[i] = rng();
      Wr(kBuf + 4 * i, buf[i]);
    }
    const uint32_t ref = hls_test_ref(want, n, key);
    Wr(kN, n);
    Wr(kKey, key);
    const auto t0 = std::chrono::steady_clock::now();
    Wr(kCtrl, 1);  // ap_start
    uint32_t c = 0;
    int polls = 0;
    while (!((c = Rd(kCtrl)) & 2) && ++polls < 100000) {
    }  // ap_done (clear on read)
    busy_us += std::chrono::duration<double, std::micro>(std::chrono::steady_clock::now() - t0).count();
    if (!(c & 2)) {
      std::printf("iteration %d: no ap_done (control %08x)\n", it, c);
      return 1;
    }
    const uint32_t got = Rd(kRet);
    int bad = got != ref;
    for (int i = 0; i < N; ++i) bad += Rd(kBuf + 4 * i) != want[i];
    if (bad && fails++ < 5) {
      std::printf("iteration %d: n %u key %08x checksum %08x (model %08x), %d mismatches\n", it, n,
                  key, got, ref, bad);
    }
  }
  std::printf("%d iterations, %d failed, %.2f us per call from ap_start to ap_done seen (PCIe polling)\n",
              iters, fails, busy_us / iters);
  std::printf(fails ? "FAIL\n" : "PASS\n");
  return fails ? 1 : 0;
}
