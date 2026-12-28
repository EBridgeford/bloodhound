// Ways to end. Every mode writes to stdout and stderr first, so output can be compared.
//   abort | segv | exit7 | term          end by themselves
//   catch                                 waits; SIGTERM or SIGINT: says which, exits 3
//   ignore-once                           waits; says so on the first SIGTERM, exits 3 on the second
//   forever [FILE]                        busy until signalled, appending a byte to FILE every 20 ms
#include "known.h"
#include <signal.h>

static volatile sig_atomic_t got, count;
static void on(int s) { got = s; count++; }

NOINLINE uint64_t last_work(void) { return spin(600, 7); }

static void say(const char *s) {
    if (write(1, s, strlen(s)) < 0) _exit(1);
}
static void nap(void) {
    struct timespec t = {0, 20000000};
    nanosleep(&t, 0);
}

int main(int argc, char **argv) {
    truth_start = mono();
    if (argc < 2) return 2;
    const char *m = argv[1];
    fprintf(stderr, "deaths: %s on stderr\n", m);
    struct sigaction sa = {.sa_handler = on};
    if (!strcmp(m, "catch") || !strcmp(m, "ignore-once")) {
        sigaction(SIGTERM, &sa, 0);
        sigaction(SIGINT, &sa, 0);
    }
    sink += last_work();
    truth_begin("deaths");
    truth_end();
    char line[64];
    snprintf(line, sizeof line, "ready %d\n", getpid());
    say(line);
    uint64_t limit = mono() + 20000000000u; // never outlive a broken checker
    if (!strcmp(m, "abort")) abort();
    if (!strcmp(m, "segv")) { *(volatile int *)8 = 1; }
    if (!strcmp(m, "exit7")) return 7;
    if (!strcmp(m, "term")) { raise(SIGTERM); return 1; }
    if (!strcmp(m, "catch")) {
        while (!got && mono() < limit) nap();
        snprintf(line, sizeof line, "got %d\n", (int)got);
        say(line);
        return 3;
    }
    if (!strcmp(m, "ignore-once")) {
        while (count < 1 && mono() < limit) nap();
        say("ignored\n");
        while (count < 2 && mono() < limit) nap();
        say("leaving\n");
        return 3;
    }
    if (!strcmp(m, "forever")) {
        int fd = argc > 2 ? open(argv[2], O_WRONLY | O_APPEND | O_CREAT, 0644) : -1;
        uint64_t next = 0;
        while (mono() < limit) {
            sink += spin(1, sink);
            if (fd >= 0 && mono() >= next) {
                if (write(fd, ".", 1) != 1) return 1;
                next = mono() + 20000000;
            }
        }
        return 1;
    }
    return 2;
}
