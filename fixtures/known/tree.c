// The root forks two children; each child execs this program twice. Seven processes, one truth line each.
#include "known.h"

NOINLINE uint64_t tree_work(uint64_t units) { return spin(units, units); }

static void finish(const char *role, uint64_t work_ns, uint64_t main_ns) {
    truth_begin("tree");
    truth_add(",\"role\":\"%s\",\"work_ns\":%lu,\"main_ns\":%lu", role, work_ns, main_ns);
    truth_end();
}
static void reap(int n) {
    for (int i = 0; i < n; i++) {
        int st;
        if (wait(&st) < 0 || st) exit(1);
    }
}

int main(int argc, char **argv) {
    truth_start = mono();
    uint64_t ns = 0;
    if (argc > 2 && !strcmp(argv[1], "leaf")) {
        TIMED(ns, tree_work(strtoull(argv[2], 0, 10)));
        finish("exec", ns, tcpu());
        return 0;
    }
    for (int c = 0; c < 2; c++) {
        pid_t p = fork();
        if (p < 0) return 1;
        if (!p) {
            truth_start = mono();
            for (int g = 0; g < 2; g++) {
                pid_t q = fork();
                if (q < 0) return 1;
                if (!q) {
                    char units[16];
                    snprintf(units, sizeof units, "%d", 200 + 200 * (2 * c + g));
                    execl("/proc/self/exe", argv[0], "leaf", units, (char *)0);
                    _exit(127);
                }
            }
            TIMED(ns, tree_work(300 + 100 * c));
            reap(2);
            finish("forked", ns, tcpu());
            return 0;
        }
    }
    TIMED(ns, tree_work(500));
    reap(2);
    finish("root", ns, tcpu());
    puts("tree done");
    return 0;
}
