// Programs for locks that are opened during the run: how waits ended, and the futex calls made, told by the program
// itself. The waits follow wake.h: the waker acts only once the waiter is asleep on the word named.
//
//     late churn      6 s; threads are started all the time, by two generations; two threads join them and wait for
//                     child processes
//     late race      1.5 s with eight threads computing, so that the locks are opened early, while threads are started
//                    every 8 ms by a thread and by what it started
//     late idle       3 s of two threads that hand a word back and forth with little CPU
//     late short      0.2 s of the same
//     late tree       2 s of four child processes that each do the same
#include "wake.h"
#include <signal.h>

#define MAX_CALLS 200000
struct calls { _Atomic int n; uint64_t at[MAX_CALLS]; };
static struct calls *made;

// the call itself, so that its function is the one that makes it
INLINE long futex_raw(_Atomic uint32_t *w, int op, uint32_t val) {
    int i = atomic_fetch_add(&made->n, 1);
    if (i < MAX_CALLS) made->at[i] = mono();
    long ret;
    register long r10 __asm__("r10") = 0;
    __asm__ volatile("syscall" : "=a"(ret)
                     : "a"(SYS_futex), "D"(w), "S"(op), "d"(val), "r"(r10)
                     : "rcx", "r11", "memory");
    return ret;
}
NOINLINE void late_wait(_Atomic uint32_t *w) {
    while (!atomic_load(w)) futex_raw(w, FUTEX_WAIT_PRIVATE, 0);
}
NOINLINE void late_wake(_Atomic uint32_t *w) {
    atomic_store(w, 1);
    futex_raw(w, FUTEX_WAKE_PRIVATE, 1);
}

// one hand-over: the waiter sleeps on a word of its own, `serve` wakes it once it does
struct turn { _Atomic uint32_t word; mailbox asked; };

static void wait_turn(struct turn *t, const char *phase) {
    struct rec *r = expect(phase, "thread", (struct obj){0, 0, 0});
    atomic_store(&t->word, 0);
    post(&t->asked, r);
    r->from = mono();
    late_wait(&t->word);
    r->to = mono();
}
static void serve(struct turn *t, long hold_us) {
    struct rec *r = fetch(&t->asked);
    asleep(r, SYS_futex);
    nap_us(hold_us);
    waking(r, "late_wake");
    late_wake(&t->word);
    woke(r);
}

// ---- churn ----

struct worker {
    struct turn turn;
    pthread_t thread;
    _Atomic int tid;
    int child;                  // starts a thread of its own and serves it
    _Atomic(struct rec *) joiner;
};

static void *grandchild(void *p) {
    wait_turn(p, "grandchild");
    return 0;
}
static void *grandchild_twice(void *p);

static void *work(void *p) {
    struct worker *w = p;
    atomic_store(&w->tid, tid());
    if (w->child) {
        struct turn t = {0};
        pthread_t g;
        pthread_create(&g, 0, grandchild, &t);
        serve(&t, 2000);
        pthread_join(g, 0);
    }
    wait_turn(&w->turn, "worker");
    // ends once it is joined: its end is what wakes the joiner
    struct rec *r = fetch(&w->joiner);
    asleep(r, SYS_futex);
    nap_us(2000);
    waking(r, 0);
    return 0;
}

#define WORKERS 110
static struct worker workers[WORKERS];
static _Atomic int started;

static void *join_all(void *p) {
    (void)p;
    for (int i = 0; i < WORKERS; i++) {
        UNTIL(atomic_load(&started) > i);
        struct worker *w = &workers[i];
        // after its own wait is over
        UNTIL(atomic_load(&w->turn.word) == 1);
        nap_us(1000);
        struct rec *r = expect("join", "thread exit", (struct obj){0, 0, 0});
        r->waker = atomic_load(&w->tid);
        r->from = mono();
        post(&w->joiner, r);
        pthread_join(w->thread, 0);
        r->to = mono();
    }
    return 0;
}

static void *reap(void *p) {
    (void)p;
    for (int i = 0; i < 20; i++) {
        struct rec *r = expect("child", "child exit", (struct obj){0, 0, 0});
        int parent = getpid(), me = tid();
        pid_t c = fork();
        if (c < 0) die("fork");
        if (c == 0) {
            wait_asleep(parent, me, SYS_wait4);
            nap_us(20000);
            r->waker = tid();
            r->wfrom = mono();
            _exit(0);
        }
        r->from = mono();
        if (waitpid(c, 0, 0) != c) die("waitpid");
        r->to = mono();
        nap_us(200000);
    }
    return 0;
}

static void churn(void) {
    pthread_t joiner, reaper;
    pthread_create(&joiner, 0, join_all, 0);
    pthread_create(&reaper, 0, reap, 0);
    for (int i = 0; i < WORKERS; i++) {
        struct worker *w = &workers[i];
        w->child = i % 5 == 0;
        pthread_create(&w->thread, 0, work, w);
        atomic_fetch_add(&started, 1);
        nap_us(20000);
        serve(&w->turn, 30000);
    }
    pthread_join(joiner, 0);
    pthread_join(reaper, 0);
}

// ---- race ----

static _Atomic int over;

static void *compute(void *p) {
    uint64_t x = (uintptr_t)p;
    while (!atomic_load(&over)) x = spin(1, x);
    sink = x;
    return 0;
}

// lengths that do not repeat, so that a wait is not taken for its neighbour when the clocks are matched
static long uneven(int n) { return (long)((unsigned)n * 7919u % 101u) * 40; }

static struct turn turns[150];

// starts a thread of its own and serves it, then waits to be served: a chain of three
static void *family(void *p) {
    struct turn *mine = p;
    int n = (int)(mine - turns);
    struct turn t = {0};
    pthread_t g;
    pthread_create(&g, 0, grandchild_twice, &t);
    serve(&t, 2000 + uneven(n));
    wait_turn(mine, "worker");
    serve(&t, 1000 + uneven(n + 50));
    pthread_join(g, 0);
    return 0;
}

static void *grandchild_twice(void *p) {
    wait_turn(p, "grandchild");
    wait_turn(p, "grandchild");
    return 0;
}

static void race(void) {
    enum { FAMILIES = 150 };
    static pthread_t made_[FAMILIES];
    pthread_t busy[8];
    for (int i = 0; i < 8; i++) pthread_create(&busy[i], 0, compute, (void *)(uintptr_t)i);
    uint64_t end = mono() + 1500000000u;
    int n = 0;
    for (; n < FAMILIES && mono() < end; n++) {
        pthread_create(&made_[n], 0, family, &turns[n]);
        nap_us(4000 + uneven(n + 20));
        serve(&turns[n], 1000 + uneven(n + 70));
    }
    for (int i = 0; i < n; i++) pthread_join(made_[i], 0);
    atomic_store(&over, 1);
    for (int i = 0; i < 8; i++) pthread_join(busy[i], 0);
}

// ---- two threads that hand over ----

struct pair { struct turn turn; int rounds; };

static void *taker(void *p) {
    struct pair *x = p;
    for (int i = 0; i < x->rounds; i++) wait_turn(&x->turn, "pair");
    return 0;
}

static void pair(int rounds, long hold_us) {
    static struct pair x;
    x.rounds = rounds;
    pthread_t t;
    pthread_create(&t, 0, taker, &x);
    for (int i = 0; i < rounds; i++) serve(&x.turn, hold_us);
    pthread_join(t, 0);
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "churn";
    truth_start = mono();
    wake_init();
    made = mmap(0, sizeof *made, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (made == MAP_FAILED) die("mmap");
    if (!strcmp(mode, "churn")) churn();
    else if (!strcmp(mode, "race")) race();
    else if (!strcmp(mode, "idle")) pair(60, 50000);
    else if (!strcmp(mode, "short")) pair(4, 50000);
    else {
        for (int k = 0; k < 4; k++) {
            pid_t c = fork();
            if (c < 0) die("fork");
            if (c == 0) {
                pair(40, 50000);
                _exit(0);
            }
        }
        for (int k = 0; k < 4; k++)
            if (waitpid(-1, 0, 0) < 0) die("waitpid");
    }
    truth_begin("late");
    truth_waits();
    int n = atomic_load(&made->n);
    if (n > MAX_CALLS) die("too many calls");
    truth_add(",\"calls\":[");
    for (int i = 0; i < n; i++) truth_add("%s%lu", i ? "," : "", made->at[i]);
    truth_add("]");
    truth_end();
    puts("late done");
    return 0;
}
