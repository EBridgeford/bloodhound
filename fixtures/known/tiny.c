#include "known.h"

uint64_t tiny_loop(uint64_t iterations, uint64_t x);

int main(int argc, char **argv) {
    truth_start = mono();
    uint64_t n = argc > 1 ? strtoull(argv[1], 0, 10) : 100000000u;
    uint64_t c0 = tcpu();
    sink += tiny_loop(n, 1);
    uint64_t loop_ns = tcpu() - c0;
    truth_begin("tiny");
    // exact: instructions executed. by latency, not measured: tiny_a has 4 of the 16 chained multiplies
    truth_add(",\"iterations\":%lu,\"instructions\":{\"tiny_loop\":%lu,\"tiny_a\":%lu,\"tiny_b\":%lu}", n, 6 * n, 5 * n, 13 * n);
    truth_add(",\"loop_ns\":%lu", loop_ns);
    truth_end();
    puts("tiny done");
    return 0;
}
