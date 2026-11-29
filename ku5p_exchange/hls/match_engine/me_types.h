// me_types.h - match_engine stream formats and message field helpers (HLS side).
// Messages are ap_uint<256> with the byte offsets of protocol.md (byte i = bits 8i+7..8i).
#pragma once
#include <ap_int.h>
#include <hls_stream.h>

typedef ap_uint<256> msg_t;

// Input word:  [255:0] msg, [257:256] src (0 OE, 1 CTRL), [261:258] session, [265:262] lane,
//              [281:266] dgram_id, [282] first message of its datagram (both for the logger tap).
typedef ap_uint<288> in_word;
// OE output:   [255:0] msg, [259:256] session, [260] last, [261] epoch (marker beat, msg = 0),
//              [277:262] dgram_id of the input message that caused it (latency bookkeeping).
typedef ap_uint<280> oe_word;
// MD output:   [255:0] msg, [256] last, [257] snapshot, [258] epoch (marker beat, msg = 0).
typedef ap_uint<264> md_word;
// Log output:  64-byte log record (protocol.md), log_seq and dgram_id left 0.
typedef ap_uint<512> log_word;

namespace me {
const int NSYM = 4;
const int NBOOK = 2 * NSYM;   // book index = sym * 2 + side, side 0 = bid (buy), 1 = ask (sell)
const int NLVL = 4096;
const int NSLOT = 16384;
const unsigned MAXQTY = (1u << 20) - 1;
const unsigned GENMAX = (1u << 18) - 1;
const unsigned DEFAULT_BASE = 10000;

enum { SRC_OE = 0, SRC_CTRL = 1 };

// CTRL messages (from the PCIe register block, same 32-byte container), byte 0:
//   'K' CLEAR
//   'B' band base: symbol @4 (u16), base @12 (u32); applied only while both books are empty
//   'H' halt:      symbol @4 (u16), byte 1 = 1 halt / 0 resume
//   'S' snapshot:  one 'Q' per symbol on md_out with the snapshot bit (1 ms heartbeat)
enum { CTL_CLEAR = 'K', CTL_BAND = 'B', CTL_HALT = 'H', CTL_SNAP = 'S' };

// Engine log records (decisions and state only; the RTL logger makes all message copies).
// Codes and fields follow verif's model (ku5p_exchange/model/match_engine.h) bit for bit:
// component 1, port 0, peer_ip / peer_port / aux as listed, msg = the given message or 0.
enum {
  LOG_DECISION = 0x10, LOG_STATE = 0x20, LOG_ERROR = 0x30,
  // 0x10: peer_ip = order ref (0 for reject)
  EV_REJECT = 1,      // aux = reason, msg = the input
  EV_ACCEPT = 2,      // aux = slot, msg = the input
  EV_MATCH = 3,       // peer_ip = aggressor ref, aux = match id, msg = the MD 'E'
  EV_REST = 4,        // aux = slot, msg = the MD 'A'
  EV_IOC_CANCEL = 5,  // aux = canceled qty, msg = the input
  EV_USER_CANCEL = 6, // aux = canceled qty, msg = the input 'X'
  // 0x20
  EV_FULL_ON = 1, EV_FULL_OFF = 2,  // aux = resting orders; checked after every input
  EV_HALT = 3,        // peer_ip = symbol, aux = 1 halted / 0 running
  EV_BAND = 4,        // peer_ip = symbol, aux = new base
  EV_CLEAR = 5,       // peer_port = new epoch, aux = orders canceled
  // 0x30
  EV_BAND_IGNORED = 1,  // peer_ip = symbol, aux = requested base (book not empty, base > 2^32-4096,
                        // or symbol >= NSYM)
  EV_BAD_CTRL = 10,     // engine only: unknown CTRL type, or halt for symbol >= NSYM;
                        // peer_ip = type byte, peer_port = symbol
};
}  // namespace me

template <int OFF, int N>
inline ap_uint<8 * N> fld(const msg_t& m) { return m.range(8 * OFF + 8 * N - 1, 8 * OFF); }
template <int OFF, int N>
inline void setf(msg_t& m, ap_uint<8 * N> v) { m.range(8 * OFF + 8 * N - 1, 8 * OFF) = v; }

void match_engine(hls::stream<in_word>& in, hls::stream<oe_word>& oe_out,
                  hls::stream<md_word>& md_out, hls::stream<log_word>& log_out,
                  ap_uint<64> now_ns);
