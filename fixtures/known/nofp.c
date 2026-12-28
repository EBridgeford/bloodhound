// Built without frame pointers: with line tables (nofp), without (noline), and stripped (stripped).
#include "known.h"

NOINLINE uint64_t part_a(uint64_t x) { return spin(30, x ^ 1); }
NOINLINE uint64_t part_b(uint64_t x) { return spin(20, x ^ 2); }
NOINLINE uint64_t mid_1(uint64_t x) { return part_a(x + 1) + 1; }
NOINLINE uint64_t mid_2(uint64_t x) { return part_b(x + 2) + 2; }
NOINLINE uint64_t outer_1(uint64_t x) { return mid_1(x * 3) + 3; }
NOINLINE uint64_t outer_2(uint64_t x) { return mid_2(x * 5) + 4; }

int main(void) {
    truth_start = mono();
    uint64_t ns[2] = {0};
    for (int r = 0; r < 80; r++) {
        TIMED(ns[0], outer_1(r));
        TIMED(ns[1], outer_2(r));
    }
    truth_begin("nofp");
    truth_add(",\"funcs\":{\"part_a\":%lu,\"part_b\":%lu},\"under\":{\"outer_1\":%lu,\"outer_2\":%lu}", ns[0], ns[1], ns[0], ns[1]);
    truth_end();
    puts("nofp done");
    return 0;
}
