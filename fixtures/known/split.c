// Work split 50/30/15/5 between four functions, on one thread or on N.
#include "known.h"

NOINLINE uint64_t part_a(uint64_t x) { return spin(50, x ^ 1); }
NOINLINE uint64_t part_b(uint64_t x) { return spin(30, x ^ 2); }
NOINLINE uint64_t part_c(uint64_t x) { return spin(15, x ^ 3); }
NOINLINE uint64_t part_d(uint64_t x) { return spin(5, x ^ 4); }

struct job { int rounds; uint64_t ns[4]; struct thread_truth t; uint64_t created; };

static void *run(void *p) {
    struct job *j = p;
    j->t.tid = tid();
    for (int r = 0; r < j->rounds; r++) {
        TIMED(j->ns[0], part_a(r));
        TIMED(j->ns[1], part_b(r));
        TIMED(j->ns[2], part_c(r));
        TIMED(j->ns[3], part_d(r));
    }
    j->t.cpu_ns = tcpu();
    switches(&j->t.nvcsw, &j->t.nivcsw);
    j->t.life_ns = mono() - j->created;
    return 0;
}

int main(int argc, char **argv) {
    truth_start = mono();
    int n = argc > 1 ? atoi(argv[1]) : 1;
    if (n < 1 || n > 256) return 2;
    static struct job jobs[256];
    static pthread_t th[256];
    int rounds = argc > 2 ? atoi(argv[2]) : (n == 1 ? 60 : 160 / n);
    for (int i = 0; i < n; i++) {
        jobs[i].rounds = rounds;
        jobs[i].created = mono();
        if (n > 1 && pthread_create(&th[i], 0, run, &jobs[i])) return 1;
    }
    if (n == 1) run(&jobs[0]);
    else for (int i = 0; i < n; i++) pthread_join(th[i], 0);
    uint64_t ns[4] = {0};
    static struct thread_truth t[256];
    for (int i = 0; i < n; i++) {
        for (int k = 0; k < 4; k++) ns[k] += jobs[i].ns[k];
        t[i] = jobs[i].t;
    }
    truth_begin("split");
    truth_add(",\"funcs\":{\"part_a\":%lu,\"part_b\":%lu,\"part_c\":%lu,\"part_d\":%lu}", ns[0], ns[1], ns[2], ns[3]);
    truth_threads(t, n);
    truth_end();
    puts("split done");
    return 0;
}
