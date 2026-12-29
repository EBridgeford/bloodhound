// A thread that holds a lock and sleeps 30 ms, 20 times, while three others wait for the lock: every wait is long
// enough to be read from outside, so each has a known call. The truth is each sleep and each lock wait with the
// clock read around it.
#include "known.h"

#define ROUNDS 20
#define WAITERS 3
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
struct span { int tid; uint64_t ns; };
static struct span sleeps[ROUNDS], locks[WAITERS * ROUNDS];
static uint64_t last_ns;

INLINE void nap_ms(int ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, 0);
}

static void *sleeper(void *a) {
    (void)a;
    for (int i = 0; i < ROUNDS; i++) {
        pthread_mutex_lock(&lock);
        uint64_t from = mono();
        nap_ms(30);
        sleeps[i] = (struct span){tid(), mono() - from};
        pthread_mutex_unlock(&lock);
        nap_ms(1);
    }
    return 0;
}

static void *waiter(void *a) {
    struct span *mine = a;
    for (int i = 0; i < ROUNDS; i++) {
        uint64_t from = mono();
        pthread_mutex_lock(&lock);
        mine[i] = (struct span){tid(), mono() - from};
        pthread_mutex_unlock(&lock);
        nap_ms(1);
    }
    return 0;
}

static void spans(const char *name, const struct span *s, int n) {
    truth_add(",\"%s\":[", name);
    for (int i = 0; i < n; i++) truth_add("%s{\"tid\":%d,\"ns\":%lu}", i ? "," : "", s[i].tid, s[i].ns);
    truth_add("]");
}

int main(void) {
    truth_start = mono();
    pthread_t t[1 + WAITERS];
    if (pthread_create(&t[0], 0, sleeper, 0)) return 1;
    for (int i = 0; i < WAITERS; i++)
        if (pthread_create(&t[1 + i], 0, waiter, &locks[i * ROUNDS])) return 1;
    for (int i = 0; i <= WAITERS; i++) pthread_join(t[i], 0);
    uint64_t from = mono();
    nap_ms(200);
    last_ns = mono() - from;
    truth_begin("held");
    spans("sleeps", sleeps, ROUNDS);
    spans("locks", locks, WAITERS * ROUNDS);
    truth_add(",\"last_sleep_ns\":%lu", last_ns);
    truth_end();
    puts("held done");
    return 0;
}
