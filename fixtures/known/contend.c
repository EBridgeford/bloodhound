// A hot lock with many wakers in flight and a truth that names each waker.
//
// Eight threads take and give back one of PERMITS places without ever sleeping outside them. The threads that find
// none queue themselves (under a spin lock in user memory) and sleep in FUTEX_WAIT_BITSET on one word, each with
// its own bit. The one giving back its place hands it to the first in the queue: it wakes that bit until the call
// returns 1, so that call, and no other, ended that sleep. With one place it is a lock; with three, three threads
// hand places on at once. The word never changes, so a sleep ends only by such a call, or the program fails.
#include "wake.h"
#include <limits.h>

#define THREADS 8
#define ITERS 1500

static uint32_t hot_word;
static atomic_flag spin_guard = ATOMIC_FLAG_INIT;
static int permits, queue[THREADS], head, tail;
static struct rec *waiting[THREADS];
static const char *phase_name;

static void spin_lock(void) { while (atomic_flag_test_and_set_explicit(&spin_guard, memory_order_acquire)) sched_yield(); }
static void spin_unlock(void) { atomic_flag_clear_explicit(&spin_guard, memory_order_release); }

// a macro, so that the function making the call is hot_release or hot_take, not an inlined helper
#define futex_bit(op, val, bit) syscall(SYS_futex, &hot_word, op, (uint32_t)(val), 0, 0, (uint32_t)(bit))

NOINLINE void hot_take(int me) {
    spin_lock();
    if (permits > 0) {
        permits--;
        spin_unlock();
        return;
    }
    struct rec *r = expect(phase_name, "thread", (struct obj){"hot_word", &hot_word, sizeof hot_word});
    r->addr = (uint64_t)&hot_word;
    waiting[me] = r;
    queue[tail++ % THREADS] = me;
    spin_unlock();
    r->from = mono();
    if (futex_bit(FUTEX_WAIT_BITSET_PRIVATE, 0, 1u << me) != 0) die("the wait did not end with a wake");
    r->to = mono();
}
NOINLINE void hot_release(void) {
    spin_lock();
    if (head == tail) {
        permits++;
        spin_unlock();
        return;
    }
    int next = queue[head++ % THREADS];
    struct rec *r = waiting[next];
    spin_unlock();
    for (;;) {
        uint64_t before = mono();
        long n = futex_bit(FUTEX_WAKE_BITSET_PRIVATE, INT_MAX, 1u << next);
        uint64_t after = mono();
        if (n == 1) {
            // written by the only thread that knows; the waiter does not read it
            r->waker = tid();
            r->fn = "hot_release";
            r->wfrom = before;
            r->wto = after;
            return;
        }
        if (n != 0) die("woke more than one");
        sched_yield();  // not asleep yet
    }
}
static void *worker(void *me) {
    int i = (int)(long)me;
    uint64_t x = 0;
    for (int k = 0; k < ITERS; k++) {
        hot_take(i);
        for (int j = 0; j < 4000; j++) __asm__ volatile("" : "+r"(x));
        hot_release();
    }
    return 0;
}
static void hot_phase(const char *name, int places) {
    phase_name = name;
    permits = places;
    head = tail = 0;
    pthread_t t[THREADS];
    for (long i = 0; i < THREADS; i++)
        if (pthread_create(&t[i], 0, worker, (void *)i)) die("pthread_create");
    for (int i = 0; i < THREADS; i++) pthread_join(t[i], 0);
}

// One long wait before the others, so that the profiler's clock can be matched to the program's.
static uint32_t anchor_word;
static mailbox anchor_box;
static void *anchor_waiter(void *u) {
    struct rec *r = expect("anchor", "thread", (struct obj){"anchor_word", &anchor_word, sizeof anchor_word});
    post(&anchor_box, r);
    r->from = mono();
    if (syscall(SYS_futex, &anchor_word, FUTEX_WAIT_PRIVATE, 0, 0, 0, 0)) die("anchor");
    r->to = mono();
    return u;
}
NOINLINE void anchor_wake(struct rec *r) {
    waking(r, "anchor_wake");
    if (syscall(SYS_futex, &anchor_word, FUTEX_WAKE_PRIVATE, 1, 0, 0, 0) != 1) die("anchor wake");
    woke(r);
}
static void anchor(void) {
    pthread_t t;
    if (pthread_create(&t, 0, anchor_waiter, 0)) die("pthread_create");
    struct rec *r = fetch(&anchor_box);
    asleep(r, SYS_futex);
    nap_us(20000);
    anchor_wake(r);
    pthread_join(t, 0);
}

int main(void) {
    truth_start = mono();
    wake_init();
    anchor();
    hot_phase("hot1", 1);
    hot_phase("hot3", 3);
    truth_begin("contend");
    truth_waits();
    truth_end();
    puts("contend done");
    return 0;
}
