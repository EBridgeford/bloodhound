// Time under deep recursion and under mutual recursion, with other work outside both.
#include "known.h"

#define DEEP 2000
static uint64_t deep_ns, mutual_ns, top_ns;

NOINLINE uint64_t leaf_deep(uint64_t x) { return spin(30, x ^ 1); }
NOINLINE uint64_t leaf_mutual(uint64_t x) { return spin(20, x ^ 2); }
NOINLINE uint64_t leaf_top(uint64_t x) { return spin(10, x ^ 3); }

NOINLINE uint64_t down(int n, uint64_t x) {
    if (n == 0) { uint64_t r = 0; TIMED(deep_ns, leaf_deep(x)); return r + x; }
    return down(n - 1, x + 1) + 1;
}
NOINLINE uint64_t odd_step(int n, uint64_t x);
NOINLINE uint64_t even_step(int n, uint64_t x) {
    if (n == 0) { TIMED(mutual_ns, leaf_mutual(x)); return x; }
    return odd_step(n - 1, x + 1) + 1;
}
NOINLINE uint64_t odd_step(int n, uint64_t x) { return even_step(n - 1, x + 3) + 2; }

int main(void) {
    truth_start = mono();
    for (int r = 0; r < 60; r++) {
        sink += down(DEEP, r);
        sink += even_step(DEEP, r);
        TIMED(top_ns, leaf_top(r));
    }
    truth_begin("recurse");
    truth_add(",\"funcs\":{\"leaf_deep\":%lu,\"leaf_mutual\":%lu,\"leaf_top\":%lu}", deep_ns, mutual_ns, top_ns);
    truth_add(",\"under\":{\"down\":%lu,\"even_step\":%lu,\"odd_step\":%lu}", deep_ns, mutual_ns, mutual_ns);
    truth_end();
    puts("recurse done");
    return 0;
}
