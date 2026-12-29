// Programs for repeated comparisons (bloodhound diff --runs). Each says what it did in one line of
// $KNOWN_TRUTH: its mode, the loop iterations of busy() and which call of this counter it was.
//   repeat work UNITS             UNITS million iterations
//   repeat cached FILE UNITS      a first call, without FILE, writes it and does twice the work
//   repeat drift FILE UNITS       call k (from 0, counted in FILE) does (1 + 0.02 k) times the work
//   repeat fail FILE AT UNITS     call AT (from 1) writes a line to stderr and exits 5
//   repeat block MS               sleeps MS in wait_here()
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

__attribute__((noinline)) unsigned long busy(unsigned long x, long n) {
    for (long i = 0; i < n; i++) {
        x = x * 1103515245 + 12345;
        __asm__ volatile("" : "+r"(x));
    }
    return x;
}

__attribute__((noinline)) void wait_here(long ms) {
    struct timespec t = {ms / 1000, ms % 1000 * 1000000};
    while (nanosleep(&t, &t)) {}
}

// The calls before this one, counted in path.
static long counted(const char *path) {
    long k = 0;
    FILE *f = fopen(path, "r");
    if (f) {
        if (fscanf(f, "%ld", &k) != 1) k = 0;
        fclose(f);
    }
    f = fopen(path, "w");
    if (!f) exit(2);
    fprintf(f, "%ld\n", k + 1);
    fclose(f);
    return k;
}

static void truth(const char *mode, long iters, long call) {
    const char *path = getenv("KNOWN_TRUTH");
    FILE *f = path ? fopen(path, "a") : stderr;
    if (!f) exit(2);
    fprintf(f, "{\"mode\":\"%s\",\"iters\":%ld,\"call\":%ld}\n", mode, iters, call);
    if (path) fclose(f);
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    const char *mode = argv[1];
    long iters = 0, call = 0;
    if (!strcmp(mode, "work")) {
        iters = atol(argv[2]) * 1000000;
    } else if (!strcmp(mode, "cached") && argc == 4) {
        iters = atol(argv[3]) * 1000000;
        if (access(argv[2], F_OK)) {
            call = 1;
            iters *= 2;
            counted(argv[2]);
        }
    } else if (!strcmp(mode, "drift") && argc == 4) {
        call = counted(argv[2]);
        iters = atol(argv[3]) * 1000000 / 50 * (50 + call);
    } else if (!strcmp(mode, "fail") && argc == 5) {
        call = counted(argv[2]) + 1;
        iters = atol(argv[4]) * 1000000;
        if (call == atol(argv[3])) {
            truth(mode, 0, call);
            fprintf(stderr, "repeat: broke at call %ld\n", call);
            return 5;
        }
    } else if (!strcmp(mode, "block")) {
        iters = 1000000;
    } else {
        return 2;
    }
    printf("%lu\n", busy(1, iters));
    if (!strcmp(mode, "block")) wait_here(atol(argv[2]));
    truth(mode, iters, call);
    return 0;
}
