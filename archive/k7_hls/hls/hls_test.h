#pragma once
#include <cstdint>
constexpr int N = 64;
uint32_t hls_test(uint32_t buf[N], uint32_t n, uint32_t key);

// software model, shared by the C testbench and the host tool
inline uint32_t hls_test_ref(uint32_t buf[N], uint32_t n, uint32_t key) {
  uint32_t acc = 0;
  for (uint32_t i = 0; i < uint32_t(N) && i < n; i++) {
    buf[i] = buf[i] * key + i;
    acc = ((acc << 1) | (acc >> 31)) ^ buf[i];
  }
  return acc;
}
