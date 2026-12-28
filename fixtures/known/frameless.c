// Built without frame pointers. Each mode is one difficulty for reading callers from a stack:
//   deep     a chain of 60 calls, split 70/30 at its foot
//   alloca   a frame whose size is only known when it runs
//   signal   work in a signal handler
//   thread   work on a second thread
//   big      a frame larger than any copy of the stack, which is cut and counted
//   locks    lock waits of 2 ms and 60 ms several calls deep
#include "known.h"
#include <alloca.h>
#include <signal.h>

NOINLINE uint64_t leaf_a(uint64_t x) { return spin(14, x ^ 1); }
NOINLINE uint64_t leaf_b(uint64_t x) { return spin(6, x ^ 2); }
NOINLINE uint64_t d0(uint64_t x) { return (x & 1 ? leaf_b(x) : leaf_a(x)) + 1; }
NOINLINE uint64_t d1(uint64_t x) { return d0(x + 1) + 1; }
NOINLINE uint64_t d2(uint64_t x) { return d1(x + 2) + 1; }
NOINLINE uint64_t d3(uint64_t x) { return d2(x + 3) + 1; }
NOINLINE uint64_t d4(uint64_t x) { return d3(x + 4) + 1; }
NOINLINE uint64_t d5(uint64_t x) { return d4(x + 5) + 1; }
NOINLINE uint64_t d6(uint64_t x) { return d5(x + 6) + 1; }
NOINLINE uint64_t d7(uint64_t x) { return d6(x + 7) + 1; }
NOINLINE uint64_t d8(uint64_t x) { return d7(x + 8) + 1; }
NOINLINE uint64_t d9(uint64_t x) { return d8(x + 9) + 1; }
NOINLINE uint64_t d10(uint64_t x) { return d9(x + 10) + 1; }
NOINLINE uint64_t d11(uint64_t x) { return d10(x + 11) + 1; }
NOINLINE uint64_t d12(uint64_t x) { return d11(x + 12) + 1; }
NOINLINE uint64_t d13(uint64_t x) { return d12(x + 13) + 1; }
NOINLINE uint64_t d14(uint64_t x) { return d13(x + 14) + 1; }
NOINLINE uint64_t d15(uint64_t x) { return d14(x + 15) + 1; }
NOINLINE uint64_t d16(uint64_t x) { return d15(x + 16) + 1; }
NOINLINE uint64_t d17(uint64_t x) { return d16(x + 17) + 1; }
NOINLINE uint64_t d18(uint64_t x) { return d17(x + 18) + 1; }
NOINLINE uint64_t d19(uint64_t x) { return d18(x + 19) + 1; }
NOINLINE uint64_t d20(uint64_t x) { return d19(x + 20) + 1; }
NOINLINE uint64_t d21(uint64_t x) { return d20(x + 21) + 1; }
NOINLINE uint64_t d22(uint64_t x) { return d21(x + 22) + 1; }
NOINLINE uint64_t d23(uint64_t x) { return d22(x + 23) + 1; }
NOINLINE uint64_t d24(uint64_t x) { return d23(x + 24) + 1; }
NOINLINE uint64_t d25(uint64_t x) { return d24(x + 25) + 1; }
NOINLINE uint64_t d26(uint64_t x) { return d25(x + 26) + 1; }
NOINLINE uint64_t d27(uint64_t x) { return d26(x + 27) + 1; }
NOINLINE uint64_t d28(uint64_t x) { return d27(x + 28) + 1; }
NOINLINE uint64_t d29(uint64_t x) { return d28(x + 29) + 1; }
NOINLINE uint64_t d30(uint64_t x) { return d29(x + 30) + 1; }
NOINLINE uint64_t d31(uint64_t x) { return d30(x + 31) + 1; }
NOINLINE uint64_t d32(uint64_t x) { return d31(x + 32) + 1; }
NOINLINE uint64_t d33(uint64_t x) { return d32(x + 33) + 1; }
NOINLINE uint64_t d34(uint64_t x) { return d33(x + 34) + 1; }
NOINLINE uint64_t d35(uint64_t x) { return d34(x + 35) + 1; }
NOINLINE uint64_t d36(uint64_t x) { return d35(x + 36) + 1; }
NOINLINE uint64_t d37(uint64_t x) { return d36(x + 37) + 1; }
NOINLINE uint64_t d38(uint64_t x) { return d37(x + 38) + 1; }
NOINLINE uint64_t d39(uint64_t x) { return d38(x + 39) + 1; }
NOINLINE uint64_t d40(uint64_t x) { return d39(x + 40) + 1; }
NOINLINE uint64_t d41(uint64_t x) { return d40(x + 41) + 1; }
NOINLINE uint64_t d42(uint64_t x) { return d41(x + 42) + 1; }
NOINLINE uint64_t d43(uint64_t x) { return d42(x + 43) + 1; }
NOINLINE uint64_t d44(uint64_t x) { return d43(x + 44) + 1; }
NOINLINE uint64_t d45(uint64_t x) { return d44(x + 45) + 1; }
NOINLINE uint64_t d46(uint64_t x) { return d45(x + 46) + 1; }
NOINLINE uint64_t d47(uint64_t x) { return d46(x + 47) + 1; }
NOINLINE uint64_t d48(uint64_t x) { return d47(x + 48) + 1; }
NOINLINE uint64_t d49(uint64_t x) { return d48(x + 49) + 1; }
NOINLINE uint64_t d50(uint64_t x) { return d49(x + 50) + 1; }
NOINLINE uint64_t d51(uint64_t x) { return d50(x + 51) + 1; }
NOINLINE uint64_t d52(uint64_t x) { return d51(x + 52) + 1; }
NOINLINE uint64_t d53(uint64_t x) { return d52(x + 53) + 1; }
NOINLINE uint64_t d54(uint64_t x) { return d53(x + 54) + 1; }
NOINLINE uint64_t d55(uint64_t x) { return d54(x + 55) + 1; }
NOINLINE uint64_t d56(uint64_t x) { return d55(x + 56) + 1; }
NOINLINE uint64_t foot(uint64_t x) { return d56(x) + 1; }

NOINLINE uint64_t sized(uint64_t n, uint64_t x) {
    volatile char *p = alloca(n % 512 + 64);
    p[0] = (char)x;
    return spin(10, x) + (uint64_t)p[0];
}
NOINLINE uint64_t over_sized(uint64_t x) { return sized(x * 24 + 100, x) + 1; }

static volatile uint64_t handled;
NOINLINE uint64_t work_in_handler(uint64_t x) { return spin(10, x); }
static void handler(int sig) { handled += work_in_handler((uint64_t)sig); }
NOINLINE uint64_t raising(uint64_t x) { raise(SIGUSR1); return x + handled; }

NOINLINE uint64_t in_thread(uint64_t x) { return spin(10, x); }
NOINLINE void *thread_body(void *arg) {
    uint64_t *sum = arg;
    for (int r = 0; r < 120; r++) TIMED(*sum, in_thread((uint64_t)r));
    return 0;
}

NOINLINE uint64_t under_big(uint64_t x) { return spin(10, x); }
NOINLINE uint64_t big_frame(uint64_t x) {
    volatile char buf[100000];
    buf[x % sizeof buf] = 1;
    return under_big(x) + (uint64_t)buf[0];
}

static pthread_mutex_t held = PTHREAD_MUTEX_INITIALIZER;
static pthread_barrier_t step;
NOINLINE void sync_point(void) { pthread_barrier_wait(&step); __asm__ volatile(""); }
NOINLINE void take_short(void) { pthread_mutex_lock(&held); pthread_mutex_unlock(&held); __asm__ volatile(""); }
NOINLINE void take_long(void) { pthread_mutex_lock(&held); pthread_mutex_unlock(&held); __asm__ volatile(""); }
#define CHAIN(name) \
    NOINLINE void name##_1(void) { take_##name(); __asm__ volatile(""); } \
    NOINLINE void name##_2(void) { name##_1(); __asm__ volatile(""); } \
    NOINLINE void name##_3(void) { volatile char pad[200]; pad[0] = 0; name##_2(); pad[1] = 0; } \
    NOINLINE void name##_4(void) { name##_3(); __asm__ volatile(""); }
CHAIN(short)
CHAIN(long)

NOINLINE void hold(long ms) {
    struct timespec t = {0, ms * 1000000L};
    pthread_mutex_lock(&held);
    sync_point();
    nanosleep(&t, 0);
    pthread_mutex_unlock(&held);
}
static void *holder(void *unused) {
    (void)unused;
    for (int i = 0; i < 5; i++) { hold(60); sync_point(); }
    for (int i = 0; i < 100; i++) { hold(2); sync_point(); }
    return 0;
}

int main(int argc, char **argv) {
    truth_start = mono();
    const char *mode = argc > 1 ? argv[1] : "deep";
    uint64_t ns = 0;
    const char *under = "";
    if (!strcmp(mode, "deep")) {
        under = "foot";
        for (int r = 0; r < 80; r++) TIMED(ns, foot((uint64_t)r));
    } else if (!strcmp(mode, "alloca")) {
        under = "over_sized";
        for (int r = 0; r < 80; r++) TIMED(ns, over_sized((uint64_t)r));
    } else if (!strcmp(mode, "signal")) {
        under = "raising";
        signal(SIGUSR1, handler);
        for (int r = 0; r < 80; r++) TIMED(ns, raising((uint64_t)r));
    } else if (!strcmp(mode, "thread")) {
        under = "thread_body";
        pthread_t th;
        if (pthread_create(&th, 0, thread_body, &ns)) return 1;
        pthread_join(th, 0);
    } else if (!strcmp(mode, "big")) {
        under = "big_frame";
        for (int r = 0; r < 80; r++) TIMED(ns, big_frame((uint64_t)r));
    } else if (!strcmp(mode, "locks")) {
        pthread_t th;
        pthread_barrier_init(&step, 0, 2);
        if (pthread_create(&th, 0, holder, 0)) return 1;
        for (int i = 0; i < 5; i++) { sync_point(); long_4(); sync_point(); }
        for (int i = 0; i < 100; i++) { sync_point(); short_4(); sync_point(); }
        pthread_join(th, 0);
    } else {
        return 2;
    }
    truth_begin("frameless");
    truth_add(",\"under\":{\"%s\":%lu}", under, ns);
    truth_end();
    printf("frameless %s done\n", mode);
    return 0;
}
