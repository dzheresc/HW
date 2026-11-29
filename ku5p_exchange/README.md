# ku5p_exchange

Exchange on the KU5P card: order ingestion, order books, matching engine, market data publisher, event log over PCIe. Part of the trading sim; see `ku5p_exchange/doc/architecture.md` and `ku5p_exchange/doc/protocol.md`.

Status: phase 2. `model/` holds the C++ reference model (MatchEngine, unit tests, randomized invariant checker) and `exsim`, the UDP software exchange; see `model/README.md`. No FPGA design yet.

`include/trading_proto.h` is the canonical protocol header (copies in `k7_trader/include` and `order_client/include`) (sha256 prefix `17bc4acf34d6d9b4`); change all three copies together.
