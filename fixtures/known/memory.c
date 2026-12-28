// The same number of dependent loads through the same kind of loop: in address order, and in random order.
#include "known.h"

#define SLOTS (1u << 23) // one per cache line: 512 MB
struct line { uint32_t next; char pad[60]; };

#define CHASE(name, steps) \
    NOINLINE uint64_t name(const struct line *m, uint64_t n) { \
        uint32_t at = 0; \
        for (uint64_t i = 0; i < n; i++) at = m[at].next; \
        return at; \
    }
CHASE(read_seq, n)
NOINLINE uint64_t read_rand(const struct line *m, uint64_t n) {
    uint32_t at = 0;
    for (uint64_t i = 0; i < n; i++) at = m[at].next;
    __asm__ volatile("" : "+r"(at));
    return at;
}

int main(void) {
    truth_start = mono();
    struct line *seq = aligned_alloc(64, (size_t)SLOTS * 64), *rnd = aligned_alloc(64, (size_t)SLOTS * 64);
    uint32_t *order = malloc((size_t)SLOTS * 4);
    if (!seq || !rnd || !order) return 1;
    for (uint32_t i = 0; i < SLOTS; i++) { seq[i].next = (i + 1) % SLOTS; order[i] = i; }
    uint64_t x = 88172645463325252u;
    for (uint32_t i = SLOTS - 1; i > 0; i--) {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;
        uint32_t k = x % (i + 1), v = order[i];
        order[i] = order[k]; order[k] = v;
    }
    for (uint32_t i = 0; i < SLOTS; i++) rnd[order[i]].next = order[(i + 1) % SLOTS];
    free(order);
    uint64_t ns[2] = {0}, accesses = 0;
    for (int r = 0; r < 3; r++) {
        TIMED(ns[0], read_seq(seq, SLOTS));
        TIMED(ns[1], read_rand(rnd, SLOTS));
        accesses += SLOTS;
    }
    // unmapping the arrays is a tenth of a second of CPU: before the clocks are read, not after
    free(seq);
    free(rnd);
    truth_begin("memory");
    truth_add(",\"accesses_each\":%lu,\"funcs\":{\"read_seq\":%lu,\"read_rand\":%lu}", accesses, ns[0], ns[1]);
    truth_end();
    puts("memory done");
    return 0;
}
