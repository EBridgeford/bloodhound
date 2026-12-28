// Two threads that keep a CPU busy and make futex calls at a rate set for each phase: wake-ups of a word nobody
// waits on, so each call is one call of the kernel that returns at once. With "steady" there is one rate
// throughout. The truth line says when each phase was, from the start of main, and how many calls were made in it.
#include <linux/futex.h>

#include "known.h"

#define THREADS 2
#define PHASE_NS 2000000000u
#define SLOT_NS 1000000u

static const unsigned varied[] = {40000, 4000, 40000, 20000};
static const unsigned steady[] = {30000, 30000, 30000};
static const unsigned *rates = varied;
static int phases = 4;
static uint32_t word;
static uint64_t made[THREADS][8];

NOINLINE void hammer(unsigned calls) {
    for (unsigned i = 0; i < calls; i++) syscall(SYS_futex, &word, FUTEX_WAKE_PRIVATE, 1, 0, 0, 0);
}

static void *work(void *arg) {
    uint64_t *count = made[(intptr_t)arg];
    for (uint64_t slot = 0;; slot++) {
        uint64_t phase = slot * SLOT_NS / PHASE_NS;
        if (phase >= (uint64_t)phases) return 0;
        unsigned calls = rates[phase] / (1000000000u / SLOT_NS);
        hammer(calls);
        count[phase] += calls;
        // the rest of the slot is computing; a thread that fell behind does not catch up in a burst
        while (mono() - truth_start < (slot + 1) * SLOT_NS) sink += spin(0, 1) + 1;
        uint64_t now = (mono() - truth_start) / SLOT_NS;
        if (now > slot + 1) slot = now - 1;
    }
}

int main(int argc, char **argv) {
    truth_start = mono();
    if (argc > 1 && !strcmp(argv[1], "steady")) {
        rates = steady;
        phases = 3;
    }
    pthread_t t[THREADS];
    for (intptr_t i = 0; i < THREADS; i++)
        if (pthread_create(&t[i], 0, work, (void *)i)) return 1;
    for (int i = 0; i < THREADS; i++) pthread_join(t[i], 0);
    truth_begin("phases");
    truth_add(",\"phases\":[");
    for (int p = 0; p < phases; p++) {
        uint64_t calls = 0;
        for (int i = 0; i < THREADS; i++) calls += made[i][p];
        truth_add("%s{\"from_ns\":%lu,\"to_ns\":%lu,\"calls\":%lu}", p ? "," : "", (uint64_t)p * PHASE_NS,
                  (uint64_t)(p + 1) * PHASE_NS, calls);
    }
    truth_add("]");
    truth_end();
    puts("phases done");
    return 0;
}
