// C testbench (csim and C/RTL cosim): random buffers, several n/key, compare with the model.
#include <cstdio>
#include <cstdlib>
#include "hls_test.h"

int main() {
  int errors = 0;
  const uint32_t ns[] = {0, 1, 17, 63, 64, 1000};
  for (uint32_t n : ns) {
    uint32_t a[N], b[N];
    for (int i = 0; i < N; i++) a[i] = b[i] = uint32_t(std::rand()) * 2654435761u;
    const uint32_t key = 0x9E3779B9u ^ n;
    const uint32_t got = hls_test(a, n, key), want = hls_test_ref(b, n, key);
    for (int i = 0; i < N; i++) errors += a[i] != b[i];
    errors += got != want;
    std::printf("n %4u key %08x checksum %08x (model %08x)\n", n, key, got, want);
  }
  std::printf(errors ? "FAIL\n" : "PASS\n");
  return errors ? 1 : 0;
}
