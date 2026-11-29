# ku5p_exchange

Exchange on the KU5P card: order ingestion, order books, matching engine, market data publisher, event log over PCIe. Part of the trading sim; see `ku5p_exchange/doc/architecture.md` and `ku5p_exchange/doc/protocol.md`.

Status: spec only (phase 1). Nothing to build yet.

`include/trading_proto.h` is the canonical protocol header (copies in `k7_trader/include` and `order_client/include`) (sha256 prefix `2e9ef06ecd955cbc`); change all three copies together.
