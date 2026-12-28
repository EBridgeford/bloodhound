// Three busy threads for each CPU, for a second: most of their time is waiting for a CPU, none blocked.
#include "known.h"

#define MAX 1024
struct job { uint64_t created, until; int unsure; struct thread_truth t; };

NOINLINE uint64_t busy(uint64_t until) {
    uint64_t x = 1;
    while (mono() < until) x = spin(1, x);
    return x;
}
static void *run(void *p) {
    struct job *j = p;
    j->t.tid = tid();
    sink += busy(j->until);
    switches(&j->t.nvcsw, &j->t.nivcsw);
    j->t.cpu_ns = tcpu();
    j->t.life_ns = mono() - j->created;
    return 0;
}
int main(void) {
    truth_start = mono();
    cpu_set_t set;
    if (sched_getaffinity(0, sizeof set, &set)) return 1;
    int cpus = CPU_COUNT(&set), n = 3 * cpus < MAX ? 3 * cpus : MAX;
    static struct job jobs[MAX];
    static pthread_t th[MAX];
    static struct thread_truth t[MAX];
    uint64_t until = truth_start + 1000000000u;
    for (int i = 0; i < n; i++) {
        uint64_t v, before, after;
        jobs[i].until = until;
        switches(&v, &before);
        jobs[i].created = mono();
        if (pthread_create(&th[i], 0, run, &jobs[i])) return 1;
        // pushed off a CPU between the clock read and the clone, this thread's wait would count as the new one's
        switches(&v, &after);
        jobs[i].unsure = after != before;
    }
    for (int i = 0; i < n; i++) {
        pthread_join(th[i], 0);
        t[i] = jobs[i].t;
        t[i].unsure = jobs[i].unsure;
    }
    truth_begin("crowd");
    truth_add(",\"cpus\":%d", cpus);
    truth_threads(t, n);
    truth_end();
    puts("crowd done");
    return 0;
}
