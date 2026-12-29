// A program whose chain of waits is known by construction: what the main thread's end waited for, step by step.
//
//   main    computes (step_setup), makes the threads, B last, and waits on a semaphore that A posts at the end
//   B       computes (step_b) and posts the semaphore A waits on
//   A       waits for B, computes (step_a), forks a child and waits for it, sleeps, asks W for a byte and reads it
//           from a pipe (nothing records who ends a read), computes (step_after) and posts main's semaphore
//   child   computes (step_child) and exits
//   W       computes (step_w) while A reads, and writes the byte: not part of what is known to lead to the end
//   decoy   computes (step_decoy) all the time, and nothing waits for it
//
// So the chain, from the start, is main, B, A, child, A, main. CLOCK_MONOTONIC is read before and after each call
// that hands on: the chain's boundary lies between the two, however busy the machine is.
#include "known.h"
#include <semaphore.h>
#include <sys/mman.h>

#define UNITS 300

static sem_t to_a, to_w, to_main;
static int pipe_fd[2];
// in memory shared with the child
static struct { uint64_t child_end; uint64_t child_cpu; } *shared;
static struct {
    uint64_t start, made, post_a, forked, child_back, sleep_from, sleep_to, read_from, read_to, post_main, end;
    uint64_t made_done, post_a_done, forked_done, post_main_done;
} at;
static uint64_t cpu[8];
static int tids[6];
// the threads that are on no chain say that they have started, so that starting them holds up nobody later
static _Atomic int started;

// each step has a loop of its own, so that its samples are under its own name
#define LOOP(units)                                                      \
    do {                                                                 \
        uint64_t x = sink;                                               \
        for (uint64_t i = 0; i < (uint64_t)(units) * UNIT; i++) {        \
            x = x * 6364136223846793005u + i;                            \
            __asm__ volatile("" : "+r"(x));                              \
        }                                                                \
        sink += x;                                                       \
    } while (0)
#define STEP(name, units, slot)                                          \
    NOINLINE void name(void) {                                           \
        uint64_t t0 = tcpu();                                            \
        LOOP(units);                                                     \
        cpu[slot] += tcpu() - t0;                                        \
    }
STEP(step_setup, UNITS, 0)
STEP(step_b, 3 * UNITS, 1)
STEP(step_a, 2 * UNITS, 2)
STEP(step_after, UNITS / 2, 3)
STEP(step_end, UNITS, 4)
STEP(step_w, UNITS, 5)
NOINLINE void step_child(void) {
    uint64_t t0 = tcpu();
    LOOP(3 * UNITS / 2);
    shared->child_cpu = tcpu() - t0;
}
NOINLINE void step_decoy(void) {
    for (;;) LOOP(1);
}

static void *decoy(void *u) {
    tids[4] = tid();
    started++;
    step_decoy();
    return u;
}
static void *writer(void *u) {
    tids[5] = tid();
    started++;
    sem_wait(&to_w);
    step_w();
    if (write(pipe_fd[1], "x", 1) != 1) exit(1);
    for (;;) pause();
    return u;
}
static void *b_thread(void *u) {
    tids[2] = tid();
    step_b();
    at.post_a = mono();
    sem_post(&to_a);
    at.post_a_done = mono();
    for (;;) pause();
    return u;
}
static void *a_thread(void *u) {
    tids[1] = tid();
    sem_wait(&to_a);
    step_a();
    at.forked = mono();
    pid_t child = fork();
    if (child == 0) {
        step_child();
        shared->child_end = mono();
        _exit(0);
    }
    at.forked_done = mono();
    if (child < 0) exit(1);
    tids[3] = child;
    if (waitpid(child, 0, 0) != child) exit(1);
    at.child_back = mono();
    struct timespec t = {0, 150000000};
    at.sleep_from = mono();
    nanosleep(&t, 0);
    at.sleep_to = mono();
    sem_post(&to_w);
    char c;
    at.read_from = mono();
    if (read(pipe_fd[0], &c, 1) != 1) exit(1);
    at.read_to = mono();
    step_after();
    at.post_main = mono();
    sem_post(&to_main);
    at.post_main_done = mono();
    for (;;) pause();
    return u;
}

static void start(void *(*f)(void *)) {
    pthread_t t;
    if (pthread_create(&t, 0, f, 0)) exit(1);
}

int main(void) {
    truth_start = at.start = mono();
    tids[0] = tid();
    shared = mmap(0, sizeof *shared, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (shared == MAP_FAILED || pipe(pipe_fd)) return 1;
    sem_init(&to_a, 0, 0);
    sem_init(&to_w, 0, 0);
    sem_init(&to_main, 0, 0);
    step_setup();
    start(decoy);
    start(writer);
    while (started < 2) sched_yield();
    start(a_thread);
    at.made = mono();
    start(b_thread);
    at.made_done = mono();
    sem_wait(&to_main);
    step_end();
    at.end = mono();

    truth_begin("chain");
    truth_add(",\"segments\":[");
    // each step's thread, and the two reads around the call or exit that ends it (0: the program's end has none after)
    const uint64_t edges[][2] = {{at.made, at.made_done},          {at.post_a, at.post_a_done},
                                 {at.forked, at.forked_done},      {shared->child_end, at.child_back},
                                 {at.post_main, at.post_main_done}, {at.end, 0}};
    const int who[] = {tids[0], tids[2], tids[1], tids[3], tids[1], tids[0]};
    for (int i = 0; i < 6; i++)
        truth_add("%s{\"tid\":%d,\"end\":[%lu,%lu]}", i ? "," : "", who[i], edges[i][0], edges[i][1]);
    truth_add("],\"never\":[%d,%d]", tids[4], tids[5]);
    truth_add(",\"timer\":{\"from\":%lu,\"to\":%lu},\"gap\":{\"from\":%lu,\"to\":%lu}", at.sleep_from, at.sleep_to,
              at.read_from, at.read_to);
    truth_add(",\"functions\":{\"step_setup\":%lu,\"step_b\":%lu,\"step_a\":%lu,\"step_child\":%lu,"
              "\"step_after\":%lu,\"step_end\":%lu}",
              cpu[0], cpu[1], cpu[2], shared->child_cpu, cpu[3], cpu[4]);
    truth_add(",\"not_on_chain\":[\"step_w\",\"step_decoy\"]");
    truth_end();
    puts("chain done");
    return 0;
}