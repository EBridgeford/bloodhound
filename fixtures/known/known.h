// Shared by the C programs with known answers: clocks, fixed work, and the truth line.
#ifndef KNOWN_H
#define KNOWN_H
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define NOINLINE __attribute__((noinline))
#define INLINE static inline __attribute__((always_inline))

INLINE uint64_t clock_of(clockid_t c) {
    struct timespec t;
    clock_gettime(c, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}
INLINE uint64_t mono(void) { return clock_of(CLOCK_MONOTONIC); }
INLINE uint64_t tcpu(void) { return clock_of(CLOCK_THREAD_CPUTIME_ID); }
INLINE uint64_t pcpu(void) { return clock_of(CLOCK_PROCESS_CPUTIME_ID); }
INLINE int tid(void) { return (int)syscall(SYS_gettid); }

// One unit is about a third of a millisecond. Inlined so the time is the caller's own.
#define UNIT (1u << 18)
INLINE uint64_t spin(uint64_t units, uint64_t x) {
    for (uint64_t i = 0; i < units * UNIT; i++) {
        x = x * 6364136223846793005u + i;
        __asm__ volatile("" : "+r"(x));
    }
    return x;
}

// Runs f(x) and adds the thread CPU time it took to *sum.
#define TIMED(sum, call) do { uint64_t t0_ = tcpu(); sink += (call); (sum) += tcpu() - t0_; } while (0)
static volatile uint64_t sink;

// `unsure`: life_ns may hold time that was not the thread's, so no waiting time can be judged from it
struct thread_truth { int tid; uint64_t cpu_ns, life_ns, nvcsw, nivcsw; int unsure; };

INLINE void switches(uint64_t *v, uint64_t *iv) {
    struct rusage r;
    getrusage(RUSAGE_THREAD, &r);
    *v = (uint64_t)r.ru_nvcsw;
    *iv = (uint64_t)r.ru_nivcsw;
}

// The truth line: one JSON object, appended with a single write to $KNOWN_TRUTH or to stderr.
static char *truth_buf;
static size_t truth_len, truth_cap;
static uint64_t truth_start;

static __attribute__((format(printf, 1, 2))) void truth_add(const char *fmt, ...) {
    va_list ap;
    for (;;) {
        va_start(ap, fmt);
        int n = vsnprintf(truth_buf + truth_len, truth_cap - truth_len, fmt, ap);
        va_end(ap);
        if (truth_len + (size_t)n < truth_cap) { truth_len += (size_t)n; return; }
        truth_cap = truth_cap * 2 + (size_t)n + 4096;
        truth_buf = (char *)realloc(truth_buf, truth_cap);
        if (!truth_buf) exit(1);
    }
}
static void truth_begin(const char *prog) {
    truth_len = 0;
    truth_add("{\"prog\":\"%s\",\"pid\":%d,\"ppid\":%d", prog, getpid(), getppid());
}
static void truth_threads(const struct thread_truth *t, int n) {
    truth_add(",\"threads\":[");
    for (int i = 0; i < n; i++)
        truth_add("%s{\"tid\":%d,\"cpu_ns\":%lu,\"life_ns\":%lu,\"nvcsw\":%lu,\"nivcsw\":%lu%s}", i ? "," : "",
                  t[i].tid, t[i].cpu_ns, t[i].life_ns, t[i].nvcsw, t[i].nivcsw, t[i].unsure ? ",\"unsure\":1" : "");
    truth_add("]");
}
static void truth_end(void) {
    truth_add(",\"lifetime_ns\":%lu,\"cpu_ns\":%lu}\n", mono() - truth_start, pcpu());
    const char *path = getenv("KNOWN_TRUTH");
    int fd = path ? open(path, O_WRONLY | O_APPEND | O_CREAT, 0644) : 2;
    if (fd < 0 || write(fd, truth_buf, truth_len) != (ssize_t)truth_len) exit(1);
    if (path) close(fd);
}
#endif
