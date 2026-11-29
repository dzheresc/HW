// model_adapter.h - hook for verif's golden model (ku5p_exchange/model, branch tx-model).
// Until it lands this is a stub: available() is false and the TB compares against ref_lite only.
// When the model is in, build with -DME_GOLDEN and fill in process(): convert the input word to the
// model's input, run it, and append its outputs as engine words (same sideband bits). ts fields are
// masked in that comparison (bytes 24..31 of everything except OE 'E'), the log stream is compared
// on kind/code/words only.
#pragma once
#include <vector>
#include "../me_types.h"

struct GoldenOut {
  std::vector<oe_word> oe;
  std::vector<md_word> md;
  std::vector<log_word> log;
};

#ifdef ME_GOLDEN
#error "ME_GOLDEN: wire in ku5p_exchange/model here"
#else
class Golden {
 public:
  static constexpr bool available() { return false; }
  void process(const in_word&, uint64_t, GoldenOut&) {}
};
#endif
