// Two threads pass N numbered messages back and forth through pipes: N reads and N writes each.
#include "known.h"

static int to[2], from[2];
static uint64_t rounds;
static struct thread_truth t[2];

static void take(int fd, uint64_t want) {
    uint64_t got;
    if (read(fd, &got, 8) != 8 || got != want) exit(1);
}
static void give(int fd, uint64_t n) {
    if (write(fd, &n, 8) != 8) exit(1);
}
static void done(int i, uint64_t created) {
    t[i].tid = tid();
    switches(&t[i].nvcsw, &t[i].nivcsw);
    t[i].cpu_ns = tcpu();
    t[i].life_ns = mono() - created;
}
NOINLINE void *ponger(void *created) {
    for (uint64_t i = 0; i < rounds; i++) { take(to[0], i); give(from[1], i); }
    done(1, *(uint64_t *)created);
    return 0;
}
NOINLINE void pinger(void) {
    for (uint64_t i = 0; i < rounds; i++) { give(to[1], i); take(from[0], i); }
}
int main(int argc, char **argv) {
    truth_start = mono();
    rounds = argc > 1 ? strtoull(argv[1], 0, 10) : 20000;
    if (pipe(to) || pipe(from)) return 1;
    pthread_t th;
    uint64_t created = mono();
    if (pthread_create(&th, 0, ponger, &created)) return 1;
    pinger();
    pthread_join(th, 0);
    done(0, truth_start);
    truth_begin("pingpong");
    truth_add(",\"messages\":%lu", 2 * rounds);
    truth_threads(t, 2);
    truth_end();
    printf("pingpong %lu done\n", rounds);
    return 0;
}
