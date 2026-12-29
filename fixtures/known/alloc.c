// Allocations with a known answer: five places, each with its share of the calls and its own sizes.
//
//     alloc heap THREADS SECONDS WORK [phases]   the places; WORK multiplications between two allocations
//     alloc exec SECONDS                         the places for half the time, then an exec of itself
//     alloc fork SECONDS                         the places, while children are forked that exec true
//     alloc arena SECONDS                        an allocator of its own: malloc is asked only for its blocks
//     alloc nest SECONDS                         posix_memalign of alignment 16 and realloc(NULL), which the C
//                                                library passes on to its own malloc
//
// Built with -DTWO_ALIGNED it also uses aligned_alloc, and there is a breakpoint for one of the two only.
//
// The truth line says, for each place, how many calls it made and the bytes they asked for.
#include "known.h"
#include <math.h>

#define PLACES 5
#define LIVE 1024
struct worker {
    uint64_t n[PLACES], b[PLACES], rng, x;
    void *live[LIVE];
};

static int work, phases;
static double seconds;
static uint64_t start;

INLINE uint64_t rnd(struct worker *w) {
    uint64_t x = w->rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return w->rng = x;
}

#define KEEP(p) __asm__ volatile("" ::"r"(p) : "memory")

NOINLINE void *place_small(struct worker *w) {
    size_t s = 16 + rnd(w) % 113;
    w->n[0]++, w->b[0] += s;
    void *p = malloc(s);
    KEEP(p);
    return p;
}
NOINLINE void *place_tail(struct worker *w) {
    size_t s = 32;
    while (s < 4096 && (rnd(w) & 3)) s += 64;
    w->n[1]++, w->b[1] += s;
    void *p = malloc(s);
    KEEP(p);
    return p;
}
NOINLINE void *place_zeroed(struct worker *w) {
    size_t k = 1 + rnd(w) % 8;
    w->n[2]++, w->b[2] += k * 24;
    void *p = calloc(k, 24);
    KEEP(p);
    return p;
}
NOINLINE void *place_grown(struct worker *w, void *old) {
    size_t s = 64 + rnd(w) % 4033;
    w->n[3]++, w->b[3] += s;
    void *p = realloc(old, s);
    KEEP(p);
    return p;
}
NOINLINE void *place_aligned(struct worker *w) {
    size_t s = 1024 + rnd(w) % 15361;
    w->n[4]++, w->b[4] += s;
    void *p = NULL;
    if (posix_memalign(&p, 64, s)) exit(1);
    KEEP(p);
    return p;
}

static const int share[2][PLACES] = {{400, 300, 150, 100, 50}, {50, 100, 150, 300, 400}};

static void *run(void *a) {
    struct worker *w = a;
    int phase = 0, spins = work;
    for (uint64_t i = 0;; i++) {
        if ((i & 255) == 0) {
            double e = (double)(mono() - start) * 1e-9;
            if (e > seconds) break;
            // 0.9 s of one mix, then 0.4 s of the other at three times the rate
            if (phases) {
                phase = fmod(e, 1.3) > 0.9;
                spins = phase ? work / 3 : work;
            }
        }
        uint64_t x = w->x;
        for (int k = 0; k < spins; k++) {
            x = x * 6364136223846793005u + 1;
            __asm__ volatile("" : "+r"(x));
        }
        w->x = x;
        unsigned r = rnd(w) % 1000, slot = rnd(w) % LIVE;
        int c = 0, below = share[phase][0];
        while (r >= (unsigned)below) below += share[phase][++c];
        void *p;
        if (c == 3) {
            p = place_grown(w, w->live[slot]);
        } else {
            free(w->live[slot]);
            p = c == 0 ? place_small(w) : c == 1 ? place_tail(w) : c == 2 ? place_zeroed(w) : place_aligned(w);
        }
        w->live[slot] = p;
    }
    return 0;
}

static struct worker workers[64];

static void truth(const char *mode, int threads) {
    static const char *names[PLACES] = {"place_small", "place_tail", "place_zeroed", "place_grown", "place_aligned"};
    truth_begin("alloc");
    truth_add(",\"mode\":\"%s\",\"places\":{", mode);
    for (int k = 0; k < PLACES; k++) {
        uint64_t n = 0, b = 0;
        for (int i = 0; i < threads; i++) n += workers[i].n[k], b += workers[i].b[k];
        truth_add("%s\"%s\":[%lu,%lu]", k ? "," : "", names[k], n, b);
    }
    truth_add("}");
    truth_end();
}

static void places(int threads) {
    pthread_t t[64];
    const char *seed = getenv("SEED");
    start = mono();
    for (int i = 0; i < threads; i++) {
        workers[i].rng = 0x9e3779b97f4a7c15u * (uint64_t)(i + 1) + (seed ? (uint64_t)atoi(seed) : 0);
        if (threads > 1) pthread_create(&t[i], 0, run, &workers[i]);
        else run(&workers[i]);
    }
    for (int i = 0; threads > 1 && i < threads; i++) pthread_join(t[i], 0);
}

static void *volatile nothing;

NOINLINE void place_aligned16(uint64_t *n) {
    void *p = NULL;
    if (posix_memalign(&p, 16, 100)) exit(1);
    KEEP(p);
    free(p);
    n[0]++;
}
NOINLINE void place_fresh(uint64_t *n) {
    void *p = realloc(nothing, 200);
    KEEP(p);
    free(p);
    n[1]++;
}

// A bump allocator over blocks of 64 KiB: what the program allocates is not what it asks malloc for.
NOINLINE void *arena_alloc(size_t s) {
    static char *at, *end;
    if ((size_t)(end - at) < s) {
        at = malloc(65536);
        if (!at) exit(1);
        end = at + 65536;
    }
    void *p = at;
    at += (s + 15) & ~(size_t)15;
    KEEP(p);
    return p;
}

int main(int argc, char **argv) {
    truth_start = mono();
    const char *mode = argc > 1 ? argv[1] : "";
#ifdef TWO_ALIGNED
    if (argc > 100) nothing = aligned_alloc(64, 64);
#endif
    if (!strcmp(mode, "heap")) {
        int threads = atoi(argv[2]);
        seconds = atof(argv[3]);
        work = atoi(argv[4]);
        phases = argc > 5;
        places(threads);
        truth(mode, threads);
    } else if (!strcmp(mode, "exec")) {
        seconds = atof(argv[2]) / 2;
        work = 200;
        places(1);
        if (argc < 4) {
            execl("/proc/self/exe", argv[0], "exec", argv[2], "again", (char *)0);
            return 1;
        }
        truth(mode, 1);
    } else if (!strcmp(mode, "fork")) {
        seconds = atof(argv[2]);
        work = 200;
        for (int i = 0; i < 3; i++) {
            pid_t child = fork();
            if (child == 0) {
                execlp("true", "true", (char *)0);
                _exit(1);
            }
            waitpid(child, 0, 0);
        }
        places(1);
        truth(mode, 1);
    } else if (!strcmp(mode, "nest")) {
        uint64_t end = mono() + (uint64_t)(atof(argv[2]) * 1e9), n[2] = {0, 0}, x = 1;
        while (mono() < end) {
            for (int i = 0; i < 256; i++) {
                for (int k = 0; k < 200; k++) {
                    x = x * 6364136223846793005u + 1;
                    __asm__ volatile("" : "+r"(x));
                }
                place_aligned16(n);
                place_fresh(n);
            }
        }
        sink += x;
        truth_begin("alloc");
        truth_add(",\"mode\":\"nest\",\"places\":{\"place_aligned16\":[%lu,%lu],\"place_fresh\":[%lu,%lu]}",
                  n[0], n[0] * 100, n[1], n[1] * 200);
        truth_end();
    } else if (!strcmp(mode, "arena")) {
        uint64_t end = mono() + (uint64_t)(atof(argv[2]) * 1e9), made = 0, blocks = 0;
        while (mono() < end) {
            for (int i = 0; i < 1000; i++, made++) sink += (uintptr_t)arena_alloc(64);
        }
        blocks = made / 1024 + 1;
        truth_begin("alloc");
        truth_add(",\"mode\":\"arena\",\"made\":%lu,\"blocks\":%lu", made, blocks);
        truth_end();
    } else {
        return 2;
    }
    return 0;
}
