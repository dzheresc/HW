// exlog - drain the ku5p_exchange event log (KU5P card, 10ee:9021) over PCIe BAR0.
// Build (on the build VM): see Makefile.  Run on oldgamer as root: exlog -o ex.log [--decode] [--follow]
#include "fpgalog.h"

// VERSION family of ku5p_exchange: PROVISIONAL until the exchange's BAR0 map is written.
constexpr uint16_t kExchangeVerMajor = 0x0010;

int main(int argc, char** argv) {
  const fpgalog::Target t{"exlog", "ku5p_exchange", 0x10EE, 0x9021, 0x4B555043 /* "KUPC" */, kExchangeVerMajor,
                          tp::kCompExchange};
  return fpgalog::run(t, argc, argv);
}
