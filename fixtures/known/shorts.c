// `threads N`: N threads of 0.2 to 20 ms of CPU, 16 at a time. `procs N`: N short processes.
// Each thread or process spends 70% of its time in short_a and 30% in short_b.
#include "known.h"

#define WAVE 16
// none near the 10 ms line that separates "too short to sample"
static const uint64_t lengths_us[] = {200, 500, 1000, 2000, 5000, 15000, 20000};

struct job { uint64_t ns, cpu, a_ns, b_ns; };

NOINLINE uint64_t short_a(uint64_t x, uint64_t until) {
    while (tcpu() < until) for (int i = 0; i < 20000; i++) { x = x * 3 + i; __asm__ volatile("" : "+r"(x)); }
    return x;
}
NOINLINE uint64_t short_b(uint64_t x, uint64_t until) {
    while (tcpu() < until) for (int i = 0; i < 20000; i++) { x = x * 5 + i; __asm__ volatile("" : "+r"(x)); }
    return x;
}
static void work(struct job *j) {
    uint64_t t0 = tcpu();
    sink += short_a(1, t0 + j->ns * 7 / 10);
    uint64_t t1 = tcpu();
    sink += short_b(1, t0 + j->ns);
    uint64_t t2 = tcpu();
    j->a_ns = t1 - t0;
    j->b_ns = t2 - t1;
}
static void *run(void *p) {
    struct job *j = p;
    work(j);
    j->cpu = tcpu();
    return 0;
}

int main(int argc, char **argv) {
    truth_start = mono();
    if (argc < 2) return 2;
    int procs = !strcmp(argv[1], "procs"), n = argc > 2 ? atoi(argv[2]) : procs ? 1000 : 2000;
    if (n < 1 || n > 100000) return 2;
    struct job *jobs = calloc(n, sizeof *jobs);
    if (!jobs) return 1;
    uint64_t children_ns = 0, a = 0, b = 0, own = 0, short_own = 0, short_n = 0;
    for (int i = 0; i < n; i++) jobs[i].ns = (procs ? lengths_us[i % 5] : lengths_us[i % 7]) * 1000;
    for (int i = 0; i < n; i += WAVE) {
        int m = n - i < WAVE ? n - i : WAVE;
        if (procs) {
            for (int k = 0; k < m; k++) {
                pid_t p = fork();
                if (p < 0) return 1;
                if (!p) { work(&jobs[i + k]); _exit(0); }
            }
            for (int k = 0; k < m; k++) {
                struct rusage r;
                int st;
                if (wait4(-1, &st, 0, &r) < 0 || st) return 1;
                children_ns += (uint64_t)(r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000000000u
                             + (uint64_t)(r.ru_utime.tv_usec + r.ru_stime.tv_usec) * 1000u;
            }
        } else {
            pthread_t th[WAVE];
            for (int k = 0; k < m; k++)
                if (pthread_create(&th[k], 0, run, &jobs[i + k])) return 1;
            for (int k = 0; k < m; k++) pthread_join(th[k], 0);
        }
    }
    for (int i = 0; i < n; i++) {
        a += jobs[i].a_ns;
        b += jobs[i].b_ns;
        own += jobs[i].cpu;
        if (jobs[i].cpu < 10000000u) { short_own += jobs[i].cpu; short_n++; }
    }
    truth_begin(procs ? "shorts-procs" : "shorts-threads");
    truth_add(",\"count\":%d", n);
    if (procs) {
        // children's memory is their own, so their split is only known from the lengths asked for
        truth_add(",\"children_ns\":%lu,\"main_ns\":%lu", children_ns, tcpu());
    } else {
        truth_add(",\"funcs\":{\"short_a\":%lu,\"short_b\":%lu}", a, b);
        truth_add(",\"own_ns\":%lu,\"short_n\":%lu,\"short_own_ns\":%lu,\"main_ns\":%lu", own, short_n, short_own, tcpu());
    }
    truth_end();
    puts("shorts done");
    return 0;
}
