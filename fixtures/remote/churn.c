// Threads that keep waking while they are read, along call paths of different depth and frame size.
#include <pthread.h>
#include <time.h>
#include <unistd.h>

volatile long sink;
#define NOINL __attribute__((noinline, noclone))

static NOINL void nap(long ns) { struct timespec t = {0, ns}; nanosleep(&t, 0); sink++; }
static NOINL void shallow(long ns) { nap(ns); sink++; }
static NOINL void deep(int n, long ns) { volatile char pad[300]; pad[0] = (char)n; if (n) deep(n - 1, ns); else nap(ns); sink += pad[0]; }
static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
static NOINL void locked(long ns) { pthread_mutex_lock(&m); nap(ns); pthread_mutex_unlock(&m); sink++; }
static void *run(void *a) {
    long i = (long)a;
    for (long k = 0;; k++) {
        long ns = 1000 << (k % 10 + i % 3);
        if (k & 1) shallow(ns); else deep(1 + k % 20, ns);
        locked(ns);
    }
    return 0;
}
int main(void) {
    pthread_t t;
    for (long i = 0; i < 6; i++) pthread_create(&t, 0, run, (void *)i);
    sleep(100);
    return 0;
}
