// trlog - drain the k7_trader event log (K7 card, 10ee:7022) over PCIe BAR0.
// Build (on the build VM): see Makefile.  Run on oldgamer as root: trlog -o tr.log [--decode] [--follow]
#include "fpgalog.h"

// VERSION family of k7_trader: PROVISIONAL until R3's BAR0 map in k7_trader/README.md fixes it.
constexpr uint16_t kTraderVerMajor = 0x0011;

int main(int argc, char** argv) {
  const fpgalog::Target t{"trlog", "k7_trader", 0x10EE, 0x7022, 0x4B375043 /* "K7PC" */, kTraderVerMajor,
                          tp::kCompTrader};
  return fpgalog::run(t, argc, argv);
}
