/* Oracle fixture for bh_dwarf: inlining at -O2 across two files, loops and out-of-line calls. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "helpers.h"

__attribute__((noinline)) uint64_t kernel(uint64_t n) {
    uint64_t acc = 1;
    for (uint64_t i = 0; i < n; i++) acc = bump(acc, i);
    return acc;
}

__attribute__((noinline)) uint64_t table_sum(const uint64_t *v, uint64_t n) {
    uint64_t s = 0;
    for (uint64_t i = 0; i < n; i++) s += bump(v[i], i & 7);
    return s;
}

__attribute__((noinline)) static uint64_t fold(uint64_t *v, uint64_t n) {
    uint64_t h = 0;
    for (uint64_t i = 0; i < n; i++) {
        v[i] = mix64(v[i] ^ h);
        h ^= v[i];
    }
    return h;
}


/* Forty out-of-line kernels with different inlined bodies, so the oracle has many functions. */
#define KERNEL(N, K)                                                   \
    __attribute__((noinline)) uint64_t kernel_##N(uint64_t n) {        \
        uint64_t acc = (K);                                            \
        for (uint64_t i = 0; i < n; i++) acc = bump(mix64(acc), i + (K)); \
        return acc;                                                    \
    }
KERNEL(0, 1) KERNEL(1, 2) KERNEL(2, 3) KERNEL(3, 4) KERNEL(4, 5)
KERNEL(5, 6) KERNEL(6, 7) KERNEL(7, 8) KERNEL(8, 9) KERNEL(9, 10)
KERNEL(10, 11) KERNEL(11, 12) KERNEL(12, 13) KERNEL(13, 14) KERNEL(14, 15)
KERNEL(15, 16) KERNEL(16, 17) KERNEL(17, 18) KERNEL(18, 19) KERNEL(19, 20)
KERNEL(20, 21) KERNEL(21, 22) KERNEL(22, 23) KERNEL(23, 24) KERNEL(24, 25)
KERNEL(25, 26) KERNEL(26, 27) KERNEL(27, 28) KERNEL(28, 29) KERNEL(29, 30)
KERNEL(30, 31) KERNEL(31, 32) KERNEL(32, 33) KERNEL(33, 34) KERNEL(34, 35)
KERNEL(35, 36) KERNEL(36, 37) KERNEL(37, 38) KERNEL(38, 39) KERNEL(39, 40)

int main(int argc, char **argv) {
    uint64_t n = (uint64_t)argc * 1000;
    uint64_t *v = malloc(n * sizeof *v);
    if (!v) return 1;
    for (uint64_t i = 0; i < n; i++) v[i] = i * 2654435761u;
    uint64_t total = kernel(n) ^ table_sum(v, n) ^ fold(v, n);
    for (uint64_t i = 0; i < 4; i++) total ^= kernel_0(i) ^ kernel_19(i) ^ kernel_39(i);
    printf("%llu\n", (unsigned long long)total);
    free(v);
    return 0;
}
