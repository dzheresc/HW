// trading_proto.h - trading sim wire protocol v1 (see ku5p_exchange/doc/protocol.md).
// Canonical copy: ku5p_exchange/include/. Byte-identical copies live in k7_trader/include/ and
// order_client/include/; change all three together. Little-endian, packed, C++17, no dependencies,
// usable from host C++ and from Vitis HLS (as plain structs; HLS code may use its own ap_uint views).
#pragma once
#include <cstdint>

namespace tp {

constexpr uint16_t kMagicOE = 0x454F;  // "OE" little-endian bytes 'O','E'
constexpr uint16_t kMagicMD = 0x444D;  // "MD"
constexpr uint8_t kVersion = 1;
constexpr uint16_t kPortOE = 9000;
constexpr uint16_t kPortMD = 9100;
constexpr int kNumSymbols = 4;
constexpr uint32_t kBandTicks = 4096;  // price band per symbol: [base, base + kBandTicks - 1]
constexpr int kMaxMsgsPerDgram = 40;
constexpr int kHdrBytes = 16;
constexpr int kMsgBytes = 32;
constexpr int kLogBytes = 64;

// Message types (byte 0)
enum : uint8_t {
  // order entry, client -> exchange
  kEnter = 'O', kCancel = 'X',
  // order entry, exchange -> client
  kAccepted = 'A', kExecuted = 'E', kCanceled = 'C', kRejected = 'J',
  // market data (share letters with OE; the datagram magic tells them apart)
  kMdAdd = 'A', kMdExec = 'E', kMdCancel = 'X', kMdTop = 'Q',
};
enum : uint8_t { kBuy = 'B', kSell = 'S' };
enum : uint8_t { kDay = 0, kIoc = 1 };
enum : uint8_t { kLiqAdded = 'A', kLiqRemoved = 'R' };
enum : uint8_t { kCxlUser = 'U', kCxlIoc = 'I', kCxlKilled = 'K' };
enum : uint8_t {
  kRejSymbol = 'S', kRejPrice = 'P', kRejQty = 'Q', kRejSideTif = 'D', kRejFull = 'F',
  kRejUnknownRef = 'R', kRejNotOwner = 'W', kRejHalted = 'H', kRejType = 'T',
};
enum : uint8_t { kTopBidValid = 1, kTopAskValid = 2 };

#pragma pack(push, 1)
struct Header {        // 16 bytes
  uint16_t magic;      // kMagicOE / kMagicMD
  uint8_t count;       // messages that follow (0 = heartbeat)
  uint8_t version;     // kVersion
  uint32_t seq;
  uint64_t ts;
};

struct Enter {         // 'O'
  uint8_t type, side, tif, rsvd0;
  uint16_t symbol, user;
  uint32_t token, price, qty;
  uint8_t rsvd1[12];
};
struct Cancel {        // 'X'
  uint8_t type, rsvd0[3];
  uint16_t symbol, user;
  uint32_t token, rsvd1, order_ref;
  uint8_t rsvd2[12];
};
struct Accepted {      // 'A'
  uint8_t type, side, tif, rsvd0;
  uint16_t symbol, user;
  uint32_t token, price, qty, order_ref;
  uint64_t ts;
};
struct Executed {      // 'E'
  uint8_t type, side, liquidity, rsvd0;
  uint16_t symbol, user;
  uint32_t token, price, qty, order_ref, match_id, leaves;
};
struct Canceled {      // 'C'
  uint8_t type, reason, rsvd0[2];
  uint16_t symbol, user;
  uint32_t token, rsvd1, qty, order_ref;
  uint64_t ts;
};
struct Rejected {      // 'J'
  uint8_t type, reason, rej_type, rsvd0;
  uint16_t symbol, user;
  uint32_t token;
  uint8_t rsvd1[12];
  uint64_t ts;
};

struct MdAdd {         // MD 'A'
  uint8_t type, side, rsvd0[2];
  uint16_t symbol, rsvd1;
  uint32_t order_ref, price, qty, rsvd2;
  uint64_t ts;
};
struct MdExec {        // MD 'E'
  uint8_t type, side, rsvd0[2];
  uint16_t symbol, rsvd1;
  uint32_t order_ref, price, qty, match_id;
  uint64_t ts;
};
struct MdCancel {      // MD 'X'
  uint8_t type, side, rsvd0[2];
  uint16_t symbol, rsvd1;
  uint32_t order_ref, canceled, remaining, rsvd2;
  uint64_t ts;
};
struct MdTop {         // MD 'Q'
  uint8_t type, flags, rsvd0[2];
  uint16_t symbol, rsvd1;
  uint32_t bid_px, bid_qty, ask_px, ask_qty;
  uint64_t ts;
};

union Msg {            // any 32-byte message
  uint8_t raw[32];
  uint8_t type;
  Enter enter; Cancel cancel;
  Accepted accepted; Executed executed; Canceled canceled; Rejected rejected;
  MdAdd md_add; MdExec md_exec; MdCancel md_cancel; MdTop md_top;
};

// Log record, 64 bytes (protocol.md "Logging")
enum : uint8_t { kCompExchange = 1, kCompTrader = 2, kCompClient = 3 };
enum : uint8_t {
  kLogOeIn = 0x01, kLogOeOut = 0x02, kLogMdOut = 0x03, kLogMdIn = 0x04, kLogHdr = 0x05,
  kLogDecision = 0x10, kLogState = 0x20, kLogError = 0x30, kLogStats = 0x40,
};
struct LogRecord {
  uint64_t ts;
  uint8_t component, kind, port, rsvd0;
  uint16_t code, rsvd1;
  uint32_t log_seq;
  uint32_t peer_ip;    // message copies; else event word
  uint16_t peer_port;  // message copies; else event word
  uint16_t rsvd2;
  uint32_t aux;        // latency in cycles where meaningful; else event word
  uint8_t msg[32];     // full protocol message, or event words
};
#pragma pack(pop)

static_assert(sizeof(Header) == kHdrBytes, "Header");
static_assert(sizeof(Enter) == 32 && sizeof(Cancel) == 32 && sizeof(Accepted) == 32 &&
              sizeof(Executed) == 32 && sizeof(Canceled) == 32 && sizeof(Rejected) == 32,
              "OE message size");
static_assert(sizeof(MdAdd) == 32 && sizeof(MdExec) == 32 && sizeof(MdCancel) == 32 &&
              sizeof(MdTop) == 32 && sizeof(Msg) == 32, "MD message size");
static_assert(sizeof(LogRecord) == kLogBytes, "LogRecord");

}  // namespace tp
