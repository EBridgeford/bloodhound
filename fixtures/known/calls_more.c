// Three builds. base: target is called 500 times; often: ten times as often; slow: ten times the work a call.
// Both changed builds spend the same time in target, and nothing but the call count tells them apart.
#include "known.h"

#ifndef CALLS
#define CALLS 500
#define ITERS 200000
#endif

NOINLINE uint64_t target(uint64_t x) {
    for (int i = 0; i < ITERS; i++) { x = x * 6364136223846793005u + i; __asm__ volatile("" : "+r"(x)); }
    return x;
}
NOINLINE uint64_t other(uint64_t x) { return spin(1500, x); }

int main(void) {
    truth_start = mono();
    uint64_t ns[2] = {0};
    TIMED(ns[1], other(1));
    uint64_t t0 = tcpu();
    for (int i = 0; i < CALLS; i++) sink += target(i);
    ns[0] = tcpu() - t0;
    truth_begin("calls_more");
    truth_add(",\"calls\":%d,\"iterations\":%d,\"funcs\":{\"target\":%lu,\"other\":%lu}", CALLS, ITERS, ns[0], ns[1]);
    truth_end();
    puts("calls_more done");
    return 0;
}
