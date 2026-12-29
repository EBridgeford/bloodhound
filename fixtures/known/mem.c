/* Page faults with known places and counts, and resident memory with known steps. The argument picks the case.

   phases: three functions touch known numbers of pages in turn, then memory is given back by munmap and by free
           with malloc_trim; a pause after each step, so that resident memory is read there.
           "phases small" and "tree small" touch a tenth, few enough that every fault is recorded.
   large:  four threads map, touch and unmap over and over, big_a three pages for each one of big_b.
   beat:   one page at a time, in a fixed cycle of functions: a period that shares a factor with the cycle would
           credit one of them.
   tree:   a child process touches pages of its own.
   procs:  hundreds of short processes, each with a few thousand faults among much computing and many futex calls:
           the faults after the last record of each process's count have none, so the period must stay small. */
#include <linux/futex.h>
#include <malloc.h>
#include <pthread.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include "mem.h"

#define NOINLINE __attribute__((noinline))
#define TOUCH(name)                                                                  \
    NOINLINE static void name(char *p, long pages) {                                 \
        for (long i = 0; i < pages; i++) p[i * PAGE] = 1;                            \
        __asm__ volatile("" ::: "memory");                                           \
    }
TOUCH(fill_a)
TOUCH(fill_b)
TOUCH(fill_c)
TOUCH(heap_fill)
TOUCH(big_a)
TOUCH(big_b)
TOUCH(child_fill)
TOUCH(parent_fill)
TOUCH(proc_a)
TOUCH(proc_b)

static uint64_t t0;
static long part = 1;   // 10 for the small cases
static int steps;
static FILE *out;
static void step(const char *name, long pause) {
    pause_ms(pause);
    fprintf(out, "%s{\"step\":\"%s\",\"t_ns\":%llu,\"resident\":%ld}", steps++ ? "," : "", name,
            (unsigned long long)(now_ns() - t0), resident());
}

/* In pieces: a burst of thousands of faults can outrun the profiler's buffer, which the exact cases are not about. */
static void in_pieces(void (*fill)(char *, long), char *p, long pages) {
    for (long done = 0; done < pages; done += 500) {
        fill(p + done * PAGE, pages - done < 500 ? pages - done : 500);
        pause_ms(3);
    }
}

static void phases(void) {
    mallopt(M_MMAP_THRESHOLD, 1 << 30);
    mallopt(M_TOP_PAD, 0);
    long na = 6000 / part, nb = 10000 / part, nc = 4000 / part, nh = 5000 / part;
    fprintf(out, "{\"program\":\"mem-phases\",\"faults\":{\"fill_a\":%ld,\"fill_b\":%ld,\"fill_c\":%ld,"
                 "\"heap_fill\":%ld},\"steps\":[", na, nb, nc, nh);
    step("start", 200);
    char *a = region(na);
    in_pieces(fill_a, a, na);
    step("a", 300);
    char *b = region(nb);
    in_pieces(fill_b, b, nb);
    step("b", 300);
    char *c = region(nc);
    in_pieces(fill_c, c, nc);
    step("c", 300);
    munmap(b, nb * PAGE);
    step("unmap b", 300);
    char *h = malloc(nh * PAGE + 64);
    madvise((void *)(((uintptr_t)h + PAGE - 1) & ~(uintptr_t)(PAGE - 1)), (nh - 1) * PAGE, MADV_NOHUGEPAGE);
    in_pieces(heap_fill, h, nh);
    step("heap", 300);
    free(h);
    malloc_trim(0);
    step("trim", 300);
    fprintf(out, "]}\n");
}

static long rounds = 150;
static void *large_thread(void *arg) {
    (void)arg;
    for (long r = 0; r < rounds; r++) {
        char *p = region(1000);
        if (r % 4 == 3) big_b(p, 1000);
        else big_a(p, 1000);
        munmap(p, 1000 * PAGE);
    }
    return 0;
}

static void large(void) {
    pthread_t t[4];
    rounds = 152;
    for (int i = 0; i < 4; i++) pthread_create(&t[i], 0, large_thread, 0);
    for (int i = 0; i < 4; i++) pthread_join(t[i], 0);
    fprintf(out, "{\"program\":\"mem-large\",\"faults\":{\"big_a\":456000,\"big_b\":152000}}\n");
}

#define BEAT(name) TOUCH(name)
BEAT(beat_0)
BEAT(beat_1)
BEAT(beat_2)
BEAT(beat_3)
BEAT(beat_4)
BEAT(beat_5)
BEAT(beat_6)
BEAT(beat_7)

static void beat(int cycle) {
    void (*f[8])(char *, long) = {beat_0, beat_1, beat_2, beat_3, beat_4, beat_5, beat_6, beat_7};
    long total = 240000;
    char *p = region(8000);
    for (long i = 0; i < total; i++) {
        if (i % 8000 == 0 && i) madvise(p, 8000 * PAGE, MADV_DONTNEED);
        f[i % cycle](p + (i % 8000) * PAGE, 1);
    }
    fprintf(out, "{\"program\":\"mem-beat\",\"faults\":{");
    for (int k = 0; k < cycle; k++) fprintf(out, "%s\"beat_%d\":%ld", k ? "," : "", k, total / cycle);
    fprintf(out, "}}\n");
}

static void tree(void) {
    pause_ms(100);
    long np = 3000 / part, nc = 9000 / part;
    char *a = region(np);
    in_pieces(parent_fill, a, np);
    pid_t pid = fork();
    if (pid == 0) {
        char *p = region(nc);
        in_pieces(child_fill, p, nc);
        pause_ms(500);
        _exit(0);
    }
    waitpid(pid, 0, 0);
    pause_ms(200);
    fprintf(out, "{\"program\":\"mem-tree\",\"faults\":{\"parent_fill\":%ld,\"child_fill\":%ld},\"resident\":%ld}\n",
            np, nc, resident());
}

static uint64_t cpu_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
    return (uint64_t)t.tv_sec * 1000000000u + t.tv_nsec;
}

/* `ms` of CPU time, with a futex call that wakes nobody every 20 us: calls that alone are over what recording may
   cost. */
static void busy(long ms) {
    static int word;
    uint64_t end = cpu_ns() + ms * 1000000u, at = cpu_ns();
    while (at < end) {
        uint64_t next = at + 20000;
        while ((at = cpu_ns()) < next) {}
        syscall(SYS_futex, &word, FUTEX_WAKE_PRIVATE, 1, 0, 0, 0);
    }
}

/* 400 processes, 16 at a time, 100 ms of CPU and 3,500 faults each: not a multiple of 599 or near one */
static void procs(void) {
    long children = 400, na = 2625, nb = 875;
    for (long i = 0; i < children; i++) {
        if (i >= 16) wait(0);
        pid_t pid = fork();
        if (pid < 0) exit(3);
        if (pid == 0) {
            proc_a(region(na), na);
            busy(100);
            proc_b(region(nb), nb);
            _exit(0);
        }
    }
    while (wait(0) > 0) {}
    fprintf(out, "{\"program\":\"mem-procs\",\"faults\":{\"proc_a\":%ld,\"proc_b\":%ld}}\n",
            children * na, children * nb);
}

int main(int argc, char **argv) {
    const char *which = argc > 1 ? argv[1] : "phases";
    if (argc > 2 && !strcmp(argv[2], "small")) part = 10;
    t0 = now_ns();
    out = truth_file();
    if (!strcmp(which, "phases")) phases();
    else if (!strcmp(which, "large")) large();
    else if (!strcmp(which, "beat")) beat(argc > 2 ? atoi(argv[2]) : 2);
    else if (!strcmp(which, "tree")) tree();
    else if (!strcmp(which, "procs")) procs();
    else return 2;
    return 0;
}
