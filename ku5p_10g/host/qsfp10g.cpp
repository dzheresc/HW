// qsfp10g: status/control for ku5p_10g (KU5P QSFP28, 4 x 10GBASE-R) over PCIe BAR0.
//   sudo ./qsfp10g [-d BDF] status [-w N]      print status (repeat every second, N times; 0 = forever)
//   sudo ./qsfp10g [-d BDF] reset [lanes]      pulse GT reset_all, or per-lane RX datapath reset (mask, e.g. 0x2)
//   sudo ./qsfp10g [-d BDF] rxpol MASK | txpol MASK | loopback 0|2|4 | diff 0..31 | lpmode 0|1 | modreset 0|1
//   sudo ./qsfp10g [-d BDF] ip LANE A.B.C.D    set a port's IP (lane 0..3 = breakout end 1..4)
//   sudo ./qsfp10g [-d BDF] mac LANE XX:XX:XX:XX:XX:XX
//   sudo ./qsfp10g [-d BDF] raw                dump 0xC00..0xCBC and 0xD00..0xDFC
// Build on the build machine (not on the lab hosts), static so it runs on any of them:
//   docker run --rm -u $(id -u):$(id -g) -v $PWD:/w -w /w node:22-bookworm g++ -O2 -Wall -static -o qsfp10g qsfp10g.cpp
// then copy the binary to the PC with the card.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <string>
#include <sys/mman.h>
#include <unistd.h>

static volatile uint32_t* bar;
static uint32_t rd(uint32_t off) { return bar[off / 4]; }
static void wr(uint32_t off, uint32_t v) { bar[off / 4] = v; }
static void die(const char* m) { std::fprintf(stderr, "error: %s\n", m); std::exit(1); }

enum : uint32_t { QCTRL = 0xC00, QSTAT = 0xC04, TXHZ = 0xC08, QID = 0xC0C, LANE0 = 0xC20, PORT0 = 0xD00 };
static uint32_t pbase(int n) { return PORT0 + 0x40 * n; }

static void enableMem(const std::string& bdf) {
  std::string p = "/sys/bus/pci/devices/" + bdf + "/enable";
  int fd = open(p.c_str(), O_WRONLY);
  if (fd >= 0) { (void)!write(fd, "1", 1); close(fd); }
}

static void bits4(const char* name, uint32_t v) {
  std::printf(" %s %d%d%d%d", name, (v >> 0) & 1, (v >> 1) & 1, (v >> 2) & 1, (v >> 3) & 1);
}

static void status() {
  uint32_t c = rd(QCTRL), s = rd(QSTAT);
  std::printf("QSFP module %s  IntL %u  LPMode %u  ResetL %s  ModSelL %u | QPLL0 lock %u  TX clock %.6f MHz\n",
              (s & 2) ? "ABSENT" : "present", (s >> 2) & 1, (c >> 24) & 1, (c >> 25) & 1 ? "held low" : "high",
              (c >> 26) & 1, s & 1, rd(TXHZ) / 1e6);
  std::printf("lanes 1..4:");
  bits4("pgood", s >> 4); bits4("txdone", s >> 8); bits4("rxdone", s >> 12);
  bits4("txclk", s >> 16); bits4("rxclk", s >> 20); bits4("cdr", s >> 24); bits4("dvdrop", s >> 28);
  std::printf("\nrxpol 0x%x txpol 0x%x loopback %u txdiff %u\n", (c >> 8) & 15, (c >> 12) & 15, (c >> 16) & 7,
              (c >> 19) & 31);
  std::printf("lane end  lock hiber ok | RX MHz      idle/s     LF/s       RF/s       bad/s      SOF/s\n");
  for (int n = 0; n < 4; n++) {
    uint32_t b = LANE0 + 0x20 * n, st = rd(b);
    std::printf("%d    %d     %u    %u     %u  | %10.6f %10u %10u %10u %10u %10u\n", n, n + 1, st & 1, (st >> 1) & 1,
                (st >> 2) & 1, rd(b + 4) / 1e6, rd(b + 8), rd(b + 12), rd(b + 16), rd(b + 20), rd(b + 24));
  }
  std::printf("port end IP               MAC                | rx good  bad FCS  bad frm  ovf | arp  ping  udp  tx\n");
  for (int n = 0; n < 4; n++) {
    uint32_t b = pbase(n), ip = rd(b + 0x20), mh = rd(b + 0x24), ml = rd(b + 0x28);
    char ips[20], macs[20];
    std::snprintf(ips, sizeof ips, "%u.%u.%u.%u", ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255);
    std::snprintf(macs, sizeof macs, "%02x:%02x:%02x:%02x:%02x:%02x", (mh >> 8) & 255, mh & 255, ml >> 24,
                  (ml >> 16) & 255, (ml >> 8) & 255, ml & 255);
    std::printf("%d    %d   %-16s %s | %8u %8u %8u %3u | %u %u %u %u\n", n, n + 1, ips, macs, rd(b), rd(b + 4),
                rd(b + 8), rd(b + 12), rd(b + 16), rd(b + 20), rd(b + 24), rd(b + 28));
  }
}

int main(int argc, char** argv) {
  std::string bdf = "0000:01:00.0";
  int i = 1;
  if (i + 1 < argc && std::strcmp(argv[i], "-d") == 0) { bdf = argv[i + 1]; i += 2; }
  if (i >= argc) die("usage: qsfp10g [-d BDF] status [-w N] | reset [mask] | rxpol M | txpol M | loopback N | diff N | lpmode B | modreset B | raw");
  std::string op = argv[i++];
  enableMem(bdf);
  std::string res = "/sys/bus/pci/devices/" + bdf + "/resource0";
  int fd = open(res.c_str(), O_RDWR | O_SYNC);
  if (fd < 0) die(("open " + res).c_str());
  void* m = mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (m == MAP_FAILED) die("mmap BAR0");
  bar = static_cast<volatile uint32_t*>(m);
  uint32_t id = rd(0x000), ver = rd(0x004);
  if (id == 0xFFFFFFFF) die("BAR reads all-ones (device gone or link down)");
  if (id != 0x4B555043 || (ver >> 16) != 0x000A || rd(QID) != 0x51534650 || (ver & 0xFFFF) < 2) {
    std::fprintf(stderr, "error: not ku5p_10g (ID %08x VER %08x QID %08x)\n", id, ver, rd(QID));
    return 1;
  }
  auto arg = [&](void) -> uint32_t {
    if (i >= argc) die("missing argument");
    return uint32_t(std::strtoul(argv[i++], nullptr, 0));
  };
  auto field = [&](int lo, int w, uint32_t v) {
    uint32_t mask = ((1u << w) - 1) << lo;
    wr(QCTRL, (rd(QCTRL) & ~mask) | ((v << lo) & mask));
  };
  if (op == "status") {
    int n = 1;
    if (i + 1 < argc && std::strcmp(argv[i], "-w") == 0) n = std::atoi(argv[i + 1]);
    std::printf("device %s  VER %08x\n", bdf.c_str(), ver);
    for (int k = 0; n == 0 || k < n; k++) {
      if (k) { sleep(1); std::printf("\n"); }
      status();
    }
  } else if (op == "reset") {
    uint32_t c = rd(QCTRL);
    if (i < argc) {
      uint32_t mask = arg() & 15;
      wr(QCTRL, c | (mask << 4));
      usleep(1000);
      wr(QCTRL, c & ~(15u << 4));
    } else {
      wr(QCTRL, c | 1);
      usleep(1000);
      wr(QCTRL, c & ~1u);
    }
    std::printf("reset done (wait ~1 s for the rates to refresh)\n");
  } else if (op == "rxpol") field(8, 4, arg());
  else if (op == "txpol") field(12, 4, arg());
  else if (op == "loopback") field(16, 3, arg());
  else if (op == "diff") field(19, 5, arg());
  else if (op == "lpmode") field(24, 1, arg());
  else if (op == "modreset") field(25, 1, arg());
  else if (op == "ip" || op == "mac") {
    int n = int(arg());
    if (n < 0 || n > 3 || i >= argc) die("usage: ip|mac LANE VALUE");
    std::string v = argv[i++];
    if (op == "ip") {
      unsigned a, b, c, d;
      if (std::sscanf(v.c_str(), "%u.%u.%u.%u", &a, &b, &c, &d) != 4 || a > 255 || b > 255 || c > 255 || d > 255)
        die("bad IP");
      wr(pbase(n) + 0x20, (a << 24) | (b << 16) | (c << 8) | d);
    } else {
      unsigned m[6];
      if (std::sscanf(v.c_str(), "%x:%x:%x:%x:%x:%x", &m[0], &m[1], &m[2], &m[3], &m[4], &m[5]) != 6) die("bad MAC");
      if (m[0] & 1) die("multicast MAC");
      wr(pbase(n) + 0x24, (m[0] << 8) | m[1]);
      wr(pbase(n) + 0x28, (m[2] << 24) | (m[3] << 16) | (m[4] << 8) | m[5]);
    }
    std::printf("lane %d %s set to %s (volatile: back to the default after a reboot)\n", n, op.c_str(), v.c_str());
  } else if (op == "raw") {
    for (uint32_t a = 0xD00; a < 0xE00; a += 16)
      std::printf("%03x: %08x %08x %08x %08x\n", a, rd(a), rd(a + 4), rd(a + 8), rd(a + 12));
    for (uint32_t a = 0xC00; a < 0xCC0; a += 16)
      std::printf("%03x: %08x %08x %08x %08x\n", a, rd(a), rd(a + 4), rd(a + 8), rd(a + 12));
  } else die("unknown command");
  return 0;
}
