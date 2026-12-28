// Threads blocked in known places. Each records the return addresses of its own chain before it blocks:
// "case leaf-function tid ra(innermost) ... ra(outermost)" into the file named by argv[1].
#define _GNU_SOURCE
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <time.h>
#include <poll.h>
#include <signal.h>
#include <alloca.h>
#include <sys/syscall.h>
#include <sys/auxv.h>
#include <sys/time.h>
#include <ucontext.h>
#include <immintrin.h>

static __thread void *chain[256];
static __thread int depth;
static FILE *out;
static pthread_mutex_t outlock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t held = PTHREAD_MUTEX_INITIALIZER, cm = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static int pipes[2];
volatile int sink;

#define NOINL __attribute__((noinline, noclone))
#define ENTER (chain[depth++] = __builtin_return_address(0))
#define AFTER __asm__ volatile("" ::: "memory")

static NOINL void record(const char *name, const char *leaf) {
    pthread_mutex_lock(&outlock);
    fprintf(out, "%s %s %ld", name, leaf, (long)syscall(SYS_gettid));
    for (int i = depth - 1; i >= 0; i--) fprintf(out, " %lu", (unsigned long)chain[i]);
    fprintf(out, "\n");
    fflush(out);
    pthread_mutex_unlock(&outlock);
}
#define REC(n) record(n, __func__)

static NOINL void leaf_sleep(void) { ENTER; REC("nanosleep"); struct timespec t = {100, 0}; nanosleep(&t, 0); AFTER; }
static NOINL void leaf_mutex(void) { ENTER; REC("mutex"); pthread_mutex_lock(&held); AFTER; }
static NOINL void leaf_cond(void) { ENTER; REC("condwait"); pthread_mutex_lock(&cm); for (;;) pthread_cond_wait(&cv, &cm); AFTER; }
static NOINL void leaf_read(void) { ENTER; REC("pipe-read"); char c; sink = read(pipes[0], &c, 1); AFTER; }
static NOINL void leaf_poll(void) { ENTER; REC("poll"); struct pollfd p = {pipes[0], POLLIN, 0}; sink = poll(&p, 1, -1); AFTER; }

static NOINL void d5(void) { ENTER; leaf_cond(); AFTER; }
static NOINL void d4(void) { ENTER; d5(); AFTER; }
static NOINL void d3(void) { ENTER; d4(); AFTER; }
static NOINL void d2(void) { ENTER; d3(); AFTER; }
static NOINL void deep_cond(void) { ENTER; d2(); AFTER; }

static NOINL void big_frame(void) { ENTER; volatile char buf[200000]; buf[0] = 1; buf[199999] = 2; REC("bigframe"); struct timespec t = {100, 0}; nanosleep(&t, 0); sink = buf[0] + buf[199999]; }

__attribute__((target("avx2"))) static NOINL void avx_frame(void) {
    ENTER; volatile __m256i v; v = _mm256_set1_epi32(7); REC("avx32"); struct timespec t = {100, 0}; nanosleep(&t, 0); __m256i w = v; sink = _mm256_extract_epi32(w, 0); }
static NOINL void align64_frame(void) { ENTER; _Alignas(64) volatile char b[192]; b[0] = 1; b[191] = 1; REC("align64"); struct timespec t = {100, 0}; nanosleep(&t, 0); sink = b[0] + b[191]; }

static NOINL void rec_n(int n) { ENTER; if (n > 0) rec_n(n - 1); else leaf_sleep(); AFTER; depth--; }
static NOINL void recurse60(void) { ENTER; rec_n(60); AFTER; }

static void (*volatile fp)(void);
static NOINL void indirect(void) { ENTER; fp = leaf_read; fp(); AFTER; }

/* raw system calls: nothing between the program and the kernel can reveal rbp, so it must be computed */
#define RAW_SLEEP() do { struct timespec t_ = {100, 0}; long r_; \
    __asm__ volatile("syscall" : "=a"(r_) : "a"(35L), "D"(&t_), "S"(0L) : "rcx", "r11", "memory"); sink = r_; } while (0)
static NOINL void raw_big(void) { ENTER; volatile char buf[200000]; buf[0] = 1; buf[199999] = 2; REC("raw-bigframe"); RAW_SLEEP(); sink = buf[0] + buf[199999]; }
__attribute__((target("avx2"))) static NOINL void raw_avx(void) {
    ENTER; volatile __m256i v; v = _mm256_set1_epi32(7); REC("raw-avx32"); RAW_SLEEP(); __m256i w = v; sink = _mm256_extract_epi32(w, 0); }
static NOINL void raw_align64(void) { ENTER; _Alignas(64) volatile char b[192]; b[0] = 1; b[191] = 1; REC("raw-align64"); RAW_SLEEP(); sink = b[0] + b[191]; }
static NOINL void raw_align4k(void) { ENTER; _Alignas(4096) volatile char b[64]; b[0] = 1; REC("raw-align4096"); RAW_SLEEP(); sink = b[0]; }
static NOINL void raw_alloca(void) { ENTER; volatile int n = 100; char *p = alloca(n); memset(p, 1, n); REC("raw-alloca"); RAW_SLEEP(); sink = p[5]; }
static NOINL void raw_switch(int k) { ENTER; volatile long x[5]; x[0] = 1; switch (k) { case 0: sink = 1; break; case 1: sink = 2; break; case 2: sink = 3; break; case 3: sink = 4; break;
    case 4: sink = 5; break; case 5: REC("raw-jumptable"); RAW_SLEEP(); break; case 6: sink = 9; break; } sink = x[0]; }
static void run_switch(void) { ENTER; raw_switch(5); AFTER; }
static NOINL void raw_leaf(void) { ENTER; REC("raw-indirect"); RAW_SLEEP(); AFTER; }
static void (*volatile rfp)(void);
static NOINL void raw_indirect(void) { ENTER; rfp = raw_leaf; rfp(); AFTER; }
static NOINL void raw_tail_target(void) { ENTER; REC("raw-tailcalled"); RAW_SLEEP(); AFTER; }
static NOINL void raw_tail_mid(void) { raw_tail_target(); }
static NOINL void raw_tail(void) { ENTER; raw_tail_mid(); AFTER; }

static NOINL void d_avx(void) { ENTER; raw_avx(); AFTER; }
static NOINL void d_align64(void) { ENTER; raw_align64(); AFTER; }
static NOINL void inline_sys(void) {
    ENTER; REC("inline-syscall"); struct timespec t = {100, 0}; long r;
    register long r10 __asm__("r10") = 0; (void)r10;
    __asm__ volatile("syscall" : "=a"(r) : "a"(35L), "D"(&t), "S"(0L) : "rcx", "r11", "memory");
    sink = r;
}
static NOINL void inline_top(void) { ENTER; inline_sys(); AFTER; }

static int cmp_block(const void *a, const void *b) { ENTER; leaf_poll(); AFTER; return 0; }
static NOINL void via_qsort(void) { ENTER; int a[2] = {2, 1}; qsort(a, 2, sizeof a[0], cmp_block); AFTER; }

static void on_sig(int s) { ENTER; REC("signal"); pause(); AFTER; }
static NOINL void in_signal(void) { ENTER; signal(SIGUSR1, on_sig); raise(SIGUSR1); AFTER; }

static NOINL void many_args(long a, long b, long c, long d, long e, long f, long g, long h, long i) { ENTER; sink = a+b+c+d+e+f+g+h+i; REC("stackargs-callee"); struct timespec t = {100, 0}; nanosleep(&t, 0); AFTER; }
static NOINL void stack_args(void) { ENTER; volatile long x = 1; many_args(x, x, x, x, x, x, x, x, x); AFTER; }

static NOINL void use_alloca(void) { ENTER; volatile int n = 100; char *p = alloca(n); memset(p, 1, n); REC("alloca"); struct timespec t = {100, 0}; nanosleep(&t, 0); sink = p[5]; }

/* A signal that interrupts the vDSO: the handler sleeps only then, so the chain goes through the signal frame
   and the vDSO's own unwind table. */
static volatile int in_vdso;
static NOINL void on_tick(int s, siginfo_t *i, void *u) {
    unsigned long pc = ((ucontext_t *)u)->uc_mcontext.gregs[REG_RIP];
    unsigned long vdso = getauxval(AT_SYSINFO_EHDR);
    if (in_vdso || pc < vdso || pc >= vdso + 0x2000) return;
    in_vdso = 1;
    ENTER; REC("vdso-signal"); pause(); AFTER;
}
static NOINL void spin_vdso(void) { ENTER; struct timespec t; while (!in_vdso) { clock_gettime(CLOCK_MONOTONIC, &t); sink += t.tv_nsec; } AFTER; }
static NOINL void in_vdso_signal(void) {
    ENTER;
    struct sigaction a; memset(&a, 0, sizeof a); a.sa_sigaction = on_tick; a.sa_flags = SA_SIGINFO; sigaction(SIGALRM, &a, 0);
    sigset_t set; sigemptyset(&set); sigaddset(&set, SIGALRM); pthread_sigmask(SIG_UNBLOCK, &set, 0);
    struct itimerval it = {{0, 1000}, {0, 1000}}; setitimer(ITIMER_REAL, &it, 0);
    spin_vdso(); AFTER;
}

static void spin(void) { for (;;) sink++; }
static void *run(void *a) { ENTER; ((void (*)(void))a)(); AFTER; return 0; }

int main(int argc, char **argv) {
    out = fopen(argv[1], "w");
    sink = pipe(pipes);
    pthread_mutex_lock(&held);
    /* only the vDSO case takes the timer's signal */
    sigset_t block; sigemptyset(&block); sigaddset(&block, SIGALRM); pthread_sigmask(SIG_BLOCK, &block, 0);
    void (*cases[])(void) = {leaf_sleep, leaf_mutex, leaf_cond, leaf_read, leaf_poll, deep_cond, big_frame, avx_frame,
        align64_frame, recurse60, indirect, inline_top, via_qsort, in_signal, stack_args, use_alloca,
        raw_big, raw_avx, raw_align64, raw_align4k, raw_alloca, run_switch, raw_indirect, raw_tail, d_avx, d_align64, in_vdso_signal, spin};
    pthread_t th[40];
    for (unsigned i = 0; i < sizeof cases / sizeof cases[0]; i++) pthread_create(&th[i], 0, run, (void *)cases[i]);
    ENTER; REC("main-join");
    pthread_join(th[0], 0);
    return 0;
}