// Who ended each wait, one primitive at a time and one waker in flight (wake.h says why the truth holds). Every
// phase has its own threads and functions; the function that makes the waker's call is what the profiler names.
//
//   mx_static, mx_box, mx_heap  a mutex held 20 ms while one other thread waits for it: only the holder unlocks it
//   cv_signal, cv_broadcast     only one thread signals, after it saw the waiters asleep on the condition variable
//   barrier                     one thread arrives last, after it saw the other three asleep on the barrier
//   sem_ring                    one token: the only thread that may post a semaphore is its holder
//   join                        a thread ends after it saw the joiner asleep in its join
//   timeout                     nobody ever signals or posts the objects waited on
//   pshared                     two processes and two semaphores in shared memory, taken in turns
//   wait_pid, wait_any          a child ends after it saw its parent asleep in wait4; of several, one at a time
//   eintr                       a signal whose handler does not restart calls, to a thread asleep in sem_wait
#include "wake.h"
#include <semaphore.h>
#include <signal.h>

#define OBJ(x) ((struct obj){#x, &(x), sizeof(x)})
#define KEEP() __asm__ volatile("" ::: "memory")

static pthread_t start(void *(*f)(void *), void *arg) {
    pthread_t t;
    if (pthread_create(&t, 0, f, arg)) die("pthread_create");
    return t;
}
static void join(pthread_t t) { if (pthread_join(t, 0)) die("pthread_join"); }

// ---- mutexes: a static one, one inside a static struct, one on the heap ----
#define ROUNDS 6
static pthread_mutex_t plain_lock = PTHREAD_MUTEX_INITIALIZER;
static struct { long tag[5]; pthread_mutex_t m; } box = {{1}, PTHREAD_MUTEX_INITIALIZER};
static pthread_mutex_t *heap_lock;

#define MUTEX_PHASE(P, M, O)                                                                            \
    static _Atomic int P##_held, P##_taken;                                                             \
    static mailbox P##_box;                                                                             \
    NOINLINE void P##_take(void) { pthread_mutex_lock(M); KEEP(); }                                     \
    NOINLINE void P##_release(struct rec *r) {                                                          \
        waking(r, #P "_release"); pthread_mutex_unlock(M); woke(r);                                     \
    }                                                                                                   \
    static void *P##_holder(void *u) {                                                                  \
        for (int i = 1; i <= ROUNDS; i++) {                                                             \
            pthread_mutex_lock(M);                                                                      \
            atomic_store(&P##_held, i);                                                                 \
            struct rec *r = fetch(&P##_box);                                                            \
            asleep(r, SYS_futex);                                                                       \
            nap_us(20000);                                                                              \
            P##_release(r);                                                                             \
            UNTIL(atomic_load(&P##_taken) == i);                                                        \
        }                                                                                               \
        return u;                                                                                       \
    }                                                                                                   \
    static void *P##_waiter(void *u) {                                                                  \
        for (int i = 1; i <= ROUNDS; i++) {                                                             \
            UNTIL(atomic_load(&P##_held) == i);                                                         \
            struct rec *r = expect(#P, "thread", O);                                                    \
            post(&P##_box, r);                                                                          \
            r->from = mono(); P##_take(); r->to = mono();                                               \
            pthread_mutex_unlock(M);                                                                    \
            atomic_store(&P##_taken, i);                                                                \
        }                                                                                               \
        return u;                                                                                       \
    }                                                                                                   \
    static void P##_phase(void) {                                                                       \
        pthread_t h = start(P##_holder, 0), w = start(P##_waiter, 0);                                   \
        join(h); join(w);                                                                               \
    }

MUTEX_PHASE(mx_static, &plain_lock, OBJ(plain_lock))
MUTEX_PHASE(mx_box, &box.m, OBJ(box))
MUTEX_PHASE(mx_heap, heap_lock, ((struct obj){0, heap_lock, sizeof *heap_lock}))

// ---- condition variables ----
#define CV_ROUNDS 5
#define WATCHERS 3
static pthread_mutex_t sig_m = PTHREAD_MUTEX_INITIALIZER, bc_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t sig_cv = PTHREAD_COND_INITIALIZER, bc_cv = PTHREAD_COND_INITIALIZER;
static int sig_go, bc_go;
static _Atomic int sig_done, bc_done;
static mailbox sig_box, bc_box[WATCHERS];

NOINLINE void cv_signal_wait(void) {
    pthread_cond_wait(&sig_cv, &sig_m);
    KEEP();
}
NOINLINE void cv_signal_send(struct rec *r) {
    waking(r, "cv_signal_send");
    pthread_cond_signal(&sig_cv);
    woke(r);
}
static void *cv_signal_waiter(void *u) {
    for (int i = 1; i <= CV_ROUNDS; i++) {
        pthread_mutex_lock(&sig_m);
        struct rec *r = expect("cv_signal", "thread", OBJ(sig_cv));
        post(&sig_box, r);
        r->from = mono();
        while (sig_go < i) cv_signal_wait();
        r->to = mono();
        pthread_mutex_unlock(&sig_m);
        atomic_store(&sig_done, i);
    }
    return u;
}
static void *cv_signal_waker(void *u) {
    for (int i = 1; i <= CV_ROUNDS; i++) {
        struct rec *r = fetch(&sig_box);
        asleep(r, SYS_futex);
        nap_us(10000);
        pthread_mutex_lock(&sig_m);
        sig_go = i;
        pthread_mutex_unlock(&sig_m);
        cv_signal_send(r);
        UNTIL(atomic_load(&sig_done) == i);
    }
    return u;
}

NOINLINE void cv_broadcast_wait(void) {
    pthread_cond_wait(&bc_cv, &bc_m);
    KEEP();
}
NOINLINE void cv_broadcast_send(struct rec **r) {
    for (int k = 0; k < WATCHERS; k++) waking(r[k], "cv_broadcast_send");
    pthread_cond_broadcast(&bc_cv);
    for (int k = 0; k < WATCHERS; k++) woke(r[k]);
}
static void *cv_broadcast_waiter(void *box_) {
    mailbox *mine = box_;
    for (int i = 1; i <= CV_ROUNDS; i++) {
        UNTIL(atomic_load(&bc_done) == (i - 1) * WATCHERS);
        pthread_mutex_lock(&bc_m);
        struct rec *r = expect("cv_broadcast", "thread", OBJ(bc_cv));
        post(mine, r);
        r->from = mono();
        while (bc_go < i) cv_broadcast_wait();
        r->to = mono();
        pthread_mutex_unlock(&bc_m);
        atomic_fetch_add(&bc_done, 1);
    }
    return 0;
}
static void *cv_broadcast_waker(void *u) {
    for (int i = 1; i <= CV_ROUNDS; i++) {
        struct rec *r[WATCHERS];
        for (int k = 0; k < WATCHERS; k++) {
            r[k] = fetch(&bc_box[k]);
            asleep(r[k], SYS_futex);
        }
        nap_us(10000);
        pthread_mutex_lock(&bc_m);
        bc_go = i;
        pthread_mutex_unlock(&bc_m);
        cv_broadcast_send(r);
        UNTIL(atomic_load(&bc_done) == i * WATCHERS);
    }
    return u;
}
static void cv_phases(void) {
    pthread_t a = start(cv_signal_waiter, 0), b = start(cv_signal_waker, 0);
    join(a); join(b);
    pthread_t w[WATCHERS];
    for (int k = 0; k < WATCHERS; k++) w[k] = start(cv_broadcast_waiter, &bc_box[k]);
    pthread_t s = start(cv_broadcast_waker, 0);
    for (int k = 0; k < WATCHERS; k++) join(w[k]);
    join(s);
}

// ---- barrier: three arrive early, one last ----
#define EARLY 3
#define BAR_ROUNDS 5
static pthread_barrier_t bar;
static _Atomic int bar_left;
static mailbox bar_box[EARLY];

NOINLINE void bar_arrive_early(void) {
    pthread_barrier_wait(&bar);
    KEEP();
}
NOINLINE void bar_arrive_last(struct rec **r) {
    for (int k = 0; k < EARLY; k++) waking(r[k], "bar_arrive_last");
    pthread_barrier_wait(&bar);
    for (int k = 0; k < EARLY; k++) woke(r[k]);
}
static void *bar_early(void *box_) {
    mailbox *mine = box_;
    for (int i = 1; i <= BAR_ROUNDS; i++) {
        UNTIL(atomic_load(&bar_left) == (i - 1) * EARLY);
        struct rec *r = expect("barrier", "thread", OBJ(bar));
        post(mine, r);
        r->from = mono(); bar_arrive_early(); r->to = mono();
        atomic_fetch_add(&bar_left, 1);
    }
    return 0;
}
static void *bar_last(void *u) {
    for (int i = 1; i <= BAR_ROUNDS; i++) {
        struct rec *r[EARLY];
        for (int k = 0; k < EARLY; k++) {
            r[k] = fetch(&bar_box[k]);
            asleep(r[k], SYS_futex);
        }
        nap_us(10000);
        bar_arrive_last(r);
        UNTIL(atomic_load(&bar_left) == i * EARLY);
    }
    return u;
}
static void bar_phase(void) {
    if (pthread_barrier_init(&bar, 0, EARLY + 1)) die("barrier");
    pthread_t w[EARLY];
    for (int k = 0; k < EARLY; k++) w[k] = start(bar_early, &bar_box[k]);
    pthread_t l = start(bar_last, 0);
    for (int k = 0; k < EARLY; k++) join(w[k]);
    join(l);
}

// ---- a ring of semaphores with one token ----
#define RING 4
#define LAPS 4
static sem_t ring_sems[RING];
static mailbox ring_box[RING];

NOINLINE void sem_take(int i) {
    if (sem_wait(&ring_sems[i])) die("sem_wait");
}
NOINLINE void sem_pass(struct rec *r, int to) {
    waking(r, "sem_pass");
    sem_post(&ring_sems[to]);
    woke(r);
}
static void ring_wait(int i) {
    struct rec *r = expect("sem_ring", "thread", OBJ(ring_sems));
    post(&ring_box[i], r);
    r->from = mono(); sem_take(i); r->to = mono();
}
static void ring_pass(int i) {
    int to = (i + 1) % RING;
    struct rec *r = fetch(&ring_box[to]);
    asleep(r, SYS_futex);
    nap_us(3000);
    sem_pass(r, to);
}
static void *ring_thread(void *me) {
    int i = (int)(long)me;
    for (int lap = 0; lap < LAPS; lap++) {
        if (i == 0) { ring_pass(i); ring_wait(i); }
        else { ring_wait(i); ring_pass(i); }
    }
    return 0;
}
static void sem_phase(void) {
    pthread_t t[RING];
    for (int i = 0; i < RING; i++) sem_init(&ring_sems[i], 0, 0);
    for (long i = 1; i < RING; i++) t[i] = start(ring_thread, (void *)i);
    t[0] = start(ring_thread, 0);
    for (int i = 0; i < RING; i++) join(t[i]);
}

// ---- pthread_join: the kernel wakes the joiner as the thread ends ----
#define JOINED 4
static mailbox join_box[JOINED];
static pthread_t joined[JOINED];

static void *join_target(void *box_) {
    struct rec *r = fetch(box_);
    asleep(r, SYS_futex);
    // long enough that the thread's own wait is read, which says where its stack is
    nap_us(12000);
    waking(r, 0);
    return 0;
}
NOINLINE void join_one(int i) {
    join(joined[i]);
    KEEP();
}
static void *joiner(void *u) {
    for (int i = 0; i < JOINED; i++) {
        struct rec *r = expect("join", "thread exit", (struct obj){0, 0, 0});
        post(&join_box[i], r);
        r->from = mono(); join_one(i); r->to = mono();
    }
    return u;
}
static void join_phase(void) {
    for (int i = 0; i < JOINED; i++) joined[i] = start(join_target, &join_box[i]);
    join(start(joiner, 0));
}

// ---- timed waits that run out ----
#define TIMEOUTS 4
static pthread_mutex_t to_m = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t to_cv = PTHREAD_COND_INITIALIZER;
static sem_t to_sem;

static struct timespec in_ms(int ms) {
    struct timespec t;
    clock_gettime(CLOCK_REALTIME, &t);
    t.tv_nsec += ms * 1000000L;
    t.tv_sec += t.tv_nsec / 1000000000;
    t.tv_nsec %= 1000000000;
    return t;
}
NOINLINE void timeout_cond(void) {
    struct timespec t = in_ms(10);
    struct rec *r = expect("timeout", "timeout", (struct obj){0, 0, 0});
    r->from = mono();
    while (pthread_cond_timedwait(&to_cv, &to_m, &t) != ETIMEDOUT) {}
    r->to = mono();
}
NOINLINE void timeout_sem(void) {
    struct timespec t = in_ms(10);
    struct rec *r = expect("timeout", "timeout", (struct obj){0, 0, 0});
    r->from = mono();
    if (sem_timedwait(&to_sem, &t) != -1 || errno != ETIMEDOUT) die("sem_timedwait did not run out");
    r->to = mono();
}
static void *timeouts(void *u) {
    for (int i = 0; i < TIMEOUTS; i++) {
        pthread_mutex_lock(&to_m);
        timeout_cond();
        pthread_mutex_unlock(&to_m);
        timeout_sem();
    }
    return u;
}
static void timeout_phase(void) {
    sem_init(&to_sem, 0, 0);
    join(start(timeouts, 0));
}

// ---- a semaphore shared by two processes ----
#define TURNS 5
struct turns { sem_t ping, pong; mailbox to_parent, to_child; };

NOINLINE void ps_take(sem_t *s, mailbox *tell) {
    struct rec *r = expect("pshared", "thread", (struct obj){0, s, sizeof *s});
    post(tell, r);
    r->from = mono();
    if (sem_wait(s)) die("sem_wait");
    r->to = mono();
}
NOINLINE void ps_post_ping(struct rec *r, sem_t *s) { waking(r, "ps_post_ping"); sem_post(s); woke(r); }
NOINLINE void ps_post_pong(struct rec *r, sem_t *s) { waking(r, "ps_post_pong"); sem_post(s); woke(r); }

static void reap(pid_t p) {
    int status;
    if (waitpid(p, &status, 0) != p || status) die("child failed");
}
static void pshared_phase(void) {
    struct turns *s = mmap(0, sizeof *s, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (s == MAP_FAILED || sem_init(&s->ping, 1, 0) || sem_init(&s->pong, 1, 0)) die("pshared");
    pid_t p = fork();
    if (p < 0) die("fork");
    for (int i = 0; i < TURNS; i++) {
        if (p == 0) ps_take(&s->ping, &s->to_parent);
        struct rec *r = fetch(p == 0 ? &s->to_child : &s->to_parent);
        asleep(r, SYS_futex);
        nap_us(3000);
        if (p == 0) ps_post_pong(r, &s->pong);
        else {
            ps_post_ping(r, &s->ping);
            ps_take(&s->pong, &s->to_child);
        }
    }
    if (p == 0) _exit(0);
    reap(p);
}

// ---- children waited for by pid and as any ----
#define BY_PID 4
#define BY_ANY 3
struct kids { mailbox box[BY_PID + BY_ANY]; };

// In the child: ends once the parent is asleep waiting for it.
static void child_end(mailbox *m) {
    struct rec *r = fetch(m);
    asleep(r, SYS_wait4);
    // a wait4 is known only from a stop long enough to be read
    nap_us(12000);
    waking(r, 0);
    _exit(0);
}
NOINLINE pid_t wait_by_pid(pid_t p) {
    int status;
    pid_t got = (pid_t)syscall(SYS_wait4, p, &status, 0, 0);
    if (got != p || status) die("wait4(pid)");
    return got;
}
NOINLINE pid_t wait_by_any(void) {
    int status;
    pid_t got = (pid_t)syscall(SYS_wait4, -1, &status, 0, 0);
    if (got < 0 || status) die("wait4(-1)");
    return got;
}
static void wait_phases(void) {
    struct kids *k = mmap(0, sizeof *k, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (k == MAP_FAILED) die("mmap");
    for (int i = 0; i < BY_PID; i++) {
        pid_t p = fork();
        if (p < 0) die("fork");
        if (p == 0) child_end(&k->box[i]);
        struct rec *r = expect("wait_pid", "child exit", (struct obj){0, 0, 0});
        post(&k->box[i], r);
        r->from = mono(); wait_by_pid(p); r->to = mono();
    }
    pid_t kid[BY_ANY];
    for (int i = 0; i < BY_ANY; i++) {
        kid[i] = fork();
        if (kid[i] < 0) die("fork");
        if (kid[i] == 0) {
            // only the child whose turn it is ends: its record is posted after the wait before it returned
            struct rec *r;
            while (!(r = atomic_exchange(&k->box[BY_PID + i], 0))) nap_us(200);
            asleep(r, SYS_wait4);
            // a wait4 is known only from a stop long enough to be read
            nap_us(12000);
            waking(r, 0);
            _exit(0);
        }
    }
    for (int i = 0; i < BY_ANY; i++) {
        struct rec *r = expect("wait_any", "child exit", (struct obj){0, 0, 0});
        post(&k->box[BY_PID + i], r);
        r->from = mono();
        pid_t got = wait_by_any();
        r->to = mono();
        if (got != kid[i]) die("another child ended");
    }
}

// ---- a wait cut short by a signal ----
#define SIGNALS 4
static sem_t never_posted;
static mailbox intr_box;
static _Atomic int intr_done;

static void on_usr1(int s) { (void)s; }
NOINLINE void wait_interrupted(void) {
    struct rec *r = expect("eintr", "signal", OBJ(never_posted));
    post(&intr_box, r);
    r->from = mono();
    if (sem_wait(&never_posted) != -1 || errno != EINTR) die("sem_wait was not interrupted");
    r->to = mono();
}
static void *interrupted(void *u) {
    for (int i = 1; i <= SIGNALS; i++) {
        wait_interrupted();
        atomic_store(&intr_done, i);
    }
    return u;
}
static void eintr_phase(void) {
    struct sigaction a = {.sa_handler = on_usr1};  // no SA_RESTART
    if (sigaction(SIGUSR1, &a, 0) || sem_init(&never_posted, 0, 0)) die("sigaction");
    pthread_t t = start(interrupted, 0);
    for (int i = 1; i <= SIGNALS; i++) {
        struct rec *r = fetch(&intr_box);
        asleep(r, SYS_futex);
        nap_us(3000);
        if (pthread_kill(t, SIGUSR1)) die("pthread_kill");
        UNTIL(atomic_load(&intr_done) == i);
    }
    join(t);
}

int main(void) {
    truth_start = mono();
    wake_init();
    heap_lock = malloc(sizeof *heap_lock);
    if (!heap_lock || pthread_mutex_init(heap_lock, 0)) die("heap lock");
    mx_static_phase();
    mx_box_phase();
    mx_heap_phase();
    cv_phases();
    bar_phase();
    sem_phase();
    join_phase();
    timeout_phase();
    pshared_phase();
    wait_phases();
    eintr_phase();
    truth_begin("wakers");
    truth_waits();
    truth_end();
    puts("wakers done");
    return 0;
}
