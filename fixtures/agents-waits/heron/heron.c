// Order desk: worker threads apply orders to a shared stock table while an auditor keeps a report of low stock.
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define WORKERS 8
#define ORDERS 30000
#define ITEMS 60000

struct item { uint32_t stock, reserved, reorder, price; };

static struct item stock[ITEMS];
static pthread_mutex_t stock_lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_int done;
static char report[1 << 20];

// the program's own account of the lock
static atomic_ullong worker_wait_ns, worker_hold_ns, auditor_hold_ns, auditor_outside_ns, audits;

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static __attribute__((noinline)) uint64_t quote_order(uint64_t x) {
    for (int i = 0; i < 9000; i++) x = (x ^ (x >> 29)) * 0xbf58476d1ce4e5b9u + (uint64_t)i;
    return x;
}

static __attribute__((noinline)) void apply_order(uint32_t at, uint32_t n) {
    struct item *it = &stock[at];
    if (it->stock < n) it->stock += 500;
    it->stock -= n;
    it->reserved += n;
}

static void *worker(void *arg) {
    uint64_t seed = (uintptr_t)arg * 0x9e3779b97f4a7c15u + 1, sum = 0;
    for (int i = 0; i < ORDERS; i++) {
        uint64_t q = quote_order(seed + (uint64_t)i);
        sum += q;
        uint64_t t0 = now();
        pthread_mutex_lock(&stock_lock);
        uint64_t t1 = now();
        apply_order((uint32_t)(q % ITEMS), 1 + (uint32_t)(q >> 40) % 5);
        uint64_t t2 = now();
        pthread_mutex_unlock(&stock_lock);
        atomic_fetch_add_explicit(&worker_wait_ns, t1 - t0, memory_order_relaxed);
        atomic_fetch_add_explicit(&worker_hold_ns, t2 - t1, memory_order_relaxed);
    }
    return (void *)(uintptr_t)sum;
}

static __attribute__((noinline)) size_t write_report(const struct item *table) {
    size_t used = 0;
    uint64_t value = 0;
    for (int i = 0; i < ITEMS; i++) {
        const struct item *it = &table[i];
        value += (uint64_t)it->stock * it->price;
        if (used + 64 > sizeof report) used = 0;
        if (it->reserved || it->stock < it->reorder)
            used += (size_t)snprintf(report + used, 64, "item %d: %u left, %u held\n", i, it->stock, it->reserved);
    }
    return used + (size_t)(value & 1);
}

static void *auditor(void *arg) {
    static struct item copy[ITEMS];
    size_t total = 0;
    while (!atomic_load(&done)) {
        pthread_mutex_lock(&stock_lock);
        uint64_t t0 = now();
#ifdef ALT
        memcpy(copy, stock, sizeof stock);
#else
        total += write_report(stock);
#endif
        uint64_t t1 = now();
        pthread_mutex_unlock(&stock_lock);
#ifdef ALT
        total += write_report(copy);
#endif
        atomic_fetch_add(&auditor_hold_ns, t1 - t0);
        atomic_fetch_add(&auditor_outside_ns, now() - t1);
        atomic_fetch_add(&audits, 1);
        usleep(1000);
    }
    (void)copy;
    (void)arg;
    return (void *)(uintptr_t)total;
}

int main(void) {
    for (int i = 0; i < ITEMS; i++)
        stock[i] = (struct item){ 100 + (uint32_t)i % 700, 0, i % 11 == 0 ? 400 : 20, 1 + (uint32_t)i % 90 };
    uint64_t start = now();
    pthread_t w[WORKERS], a;
    pthread_create(&a, NULL, auditor, NULL);
    for (int i = 0; i < WORKERS; i++) pthread_create(&w[i], NULL, worker, (void *)(uintptr_t)i);
    for (int i = 0; i < WORKERS; i++) pthread_join(w[i], NULL);
    atomic_store(&done, 1);
    pthread_join(a, NULL);
    uint64_t wall = now() - start, held = 0;
    for (int i = 0; i < ITEMS; i++) held += stock[i].reserved;
    printf("orders=%d reserved=%llu\n", WORKERS * ORDERS, (unsigned long long)held);
    printf("batch took %.2f s\n", wall / 1e9);
    fprintf(stderr, "lock: workers waited %.2f thread-s, held %.3f s; auditor held %.2f s in %llu audits (%.2f s after release); wall %.2f s\n",
            worker_wait_ns / 1e9, worker_hold_ns / 1e9, auditor_hold_ns / 1e9, (unsigned long long)audits,
            auditor_outside_ns / 1e9, wall / 1e9);
    return 0;
}
