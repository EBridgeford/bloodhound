/* Inline helpers in a header, so inlined frames name a second source file. */
#include <stdint.h>

static inline uint64_t mix64(uint64_t x) {
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    return x;
}

static inline uint64_t bump(uint64_t x, uint64_t k) {
    uint64_t m = mix64(x + k);
    return m + (k << 3);
}
