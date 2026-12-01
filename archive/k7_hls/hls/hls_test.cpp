// hls_test: Vitis HLS test kernel for the k7_hls / ku5p_hls bring-up.
// Everything goes through one AXI-Lite slave (control, arguments, the buffer):
//   buf[i] <- buf[i] * key + i  for i < n (n <= N), returns a rotate-xor checksum of the new
//   values, and how many cycles the loop took is visible from the host as the ap_done latency.
#include "hls_test.h"

uint32_t hls_test(uint32_t buf[N], uint32_t n, uint32_t key) {
#pragma HLS INTERFACE s_axilite port=buf
#pragma HLS INTERFACE s_axilite port=n
#pragma HLS INTERFACE s_axilite port=key
#pragma HLS INTERFACE s_axilite port=return
  uint32_t acc = 0;
loop:
  for (int i = 0; i < N; i++) {
#pragma HLS PIPELINE II=1
    if (i < (int)n) {
      const uint32_t v = buf[i] * key + uint32_t(i);
      buf[i] = v;
      acc = ((acc << 1) | (acc >> 31)) ^ v;
    }
  }
  return acc;
}
