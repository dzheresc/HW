# k7_trader

Fair-value arbitrage market taker on the K7 card, event log over PCIe. Part of the trading sim; see `ku5p_exchange/doc/architecture.md` and `ku5p_exchange/doc/protocol.md`.

Status: phase 2. `model/` holds the C++ reference model of the strategy (tr::Strategy, unit tests, randomized checker) and `trsim`, the trader as a UDP process; see `model/README.md`. No FPGA design yet.

`include/trading_proto.h` is a byte-identical copy of the canonical `ku5p_exchange/include/trading_proto.h` (sha256 prefix `17bc4acf34d6d9b4`); change all three copies together.
