// One small leaf function without a frame, called from two callers that one function calls. The first does 70 % of
// the calls. Built with -momit-leaf-frame-pointer, so a sample in the leaf has its caller only on the stack.
// With the argument "waits", the leaf is instead one that makes a futex call of its own, without a frame.
#include <linux/futex.h>

#include "known.h"

NOINLINE uint64_t leaf(uint64_t x) {
    for (int i = 0; i < 12; i++) {
        x = x * 6364136223846793005u + 1;
        __asm__ volatile("" : "+r"(x));
    }
    return x;
}
NOINLINE uint64_t caller_a(uint64_t x, long n) {
    for (long i = 0; i < n; i++) x = leaf(x);
    return x;
}
NOINLINE uint64_t caller_b(uint64_t x, long n) {
    for (long i = 0; i < n; i++) x = leaf(x + 1);
    return x;
}
NOINLINE uint64_t grand(uint64_t *ns) {
    uint64_t x = 1;
    for (int r = 0; r < 12000; r++) {
        TIMED(ns[0], x = caller_a(x, 70000));
        TIMED(ns[1], x = caller_b(x, 30000));
    }
    return x;
}

static uint32_t word;

// a futex wait that times out, the syscall instruction in the function itself
NOINLINE long raw_wait(const struct timespec *t) {
    long r;
    register const struct timespec *r10 __asm__("r10") = t;
    __asm__ volatile("syscall" : "=a"(r) : "a"((long)SYS_futex), "D"(&word), "S"(FUTEX_WAIT_PRIVATE), "d"(0), "r"(r10)
                     : "rcx", "r11", "memory");
    return r;
}
NOINLINE long wait_a(const struct timespec *t) { return raw_wait(t) + 1; }
NOINLINE long wait_b(const struct timespec *t) { return raw_wait(t) + 2; }
NOINLINE long wait_grand(void) {
    struct timespec t = {0, 2000000};
    long s = 0;
    for (int i = 0; i < 70; i++) s += wait_a(&t);
    for (int i = 0; i < 30; i++) s += wait_b(&t);
    return s;
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "waits")) {
        sink += (uint64_t)wait_grand();
        puts("leaf waits done");
        return 0;
    }
    truth_start = mono();
    uint64_t ns[2] = {0};
    sink += grand(ns);
    truth_begin("leaf");
    truth_add(",\"under\":{\"caller_a\":%lu,\"caller_b\":%lu}", ns[0], ns[1]);
    truth_end();
    puts("leaf done");
    return 0;
}