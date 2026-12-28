// Sleeps and mutex waits of known length, by place. Each stop is bracketed with CLOCK_MONOTONIC.
#include "known.h"

#define MAX_STOPS 1024
struct stop { int tid; const char *place; uint64_t from, dur; };
static struct stop stops[MAX_STOPS];
static int nstops;
static pthread_mutex_t list = PTHREAD_MUTEX_INITIALIZER, held = PTHREAD_MUTEX_INITIALIZER;
static pthread_barrier_t step;

// Called after the stop, on the only thread that records at that moment.
static void note(const char *place, uint64_t from) {
    uint64_t now = mono();
    pthread_mutex_lock(&list);
    if (nstops < MAX_STOPS) stops[nstops++] = (struct stop){tid(), place, from, now - from};
    pthread_mutex_unlock(&list);
}
INLINE void nap_ms(int ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&t, 0);
}
NOINLINE void nap_long(void) { uint64_t t = mono(); nap_ms(100); note("nap_long", t); }
NOINLINE void nap_short(void) { uint64_t t = mono(); nap_ms(2); note("nap_short", t); }
NOINLINE void lock_long(void) { uint64_t t = mono(); pthread_mutex_lock(&held); note("lock_long", t); pthread_mutex_unlock(&held); }
NOINLINE void lock_short(void) { uint64_t t = mono(); pthread_mutex_lock(&held); note("lock_short", t); pthread_mutex_unlock(&held); }
NOINLINE void sync_point(void) { pthread_barrier_wait(&step); __asm__ volatile(""); }
NOINLINE void hold(int ms) {
    pthread_mutex_lock(&held);
    sync_point();
    nap_ms(ms);
    pthread_mutex_unlock(&held);
}

#define LONG_LOCKS 5
#define SHORT_LOCKS 50
static struct thread_truth t[2];

static void done(int i, uint64_t created) {
    t[i].tid = tid();
    t[i].cpu_ns = tcpu();
    switches(&t[i].nvcsw, &t[i].nivcsw);
    t[i].life_ns = mono() - created;
}
static void *holder(void *created) {
    for (int i = 0; i < LONG_LOCKS; i++) { hold(80); sync_point(); }
    for (int i = 0; i < SHORT_LOCKS; i++) { hold(3); sync_point(); }
    done(1, *(uint64_t *)created);
    return 0;
}

int main(void) {
    truth_start = mono();
    for (int i = 0; i < 5; i++) {
        nap_long();
        for (int k = 0; k < 20; k++) nap_short();
    }
    pthread_barrier_init(&step, 0, 2);
    pthread_t th;
    uint64_t created = mono();
    if (pthread_create(&th, 0, holder, &created)) return 1;
    for (int i = 0; i < LONG_LOCKS; i++) { sync_point(); lock_long(); sync_point(); }
    for (int i = 0; i < SHORT_LOCKS; i++) { sync_point(); lock_short(); sync_point(); }
    pthread_join(th, 0);
    done(0, truth_start);
    truth_begin("waits");
    truth_add(",\"stops\":[");
    for (int i = 0; i < nstops; i++)
        truth_add("%s[%d,\"%s\",%lu,%lu]", i ? "," : "", stops[i].tid, stops[i].place, stops[i].from, stops[i].dur);
    truth_add("]");
    truth_threads(t, 2);
    truth_end();
    puts("waits done");
    return 0;
}
