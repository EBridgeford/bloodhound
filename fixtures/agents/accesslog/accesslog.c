/* Counts a generated web server log by status, method and size with several threads. */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define THREADS 4
#define LINES 200000
#define PASSES 15000
#define KINDS 6

struct entry {
    uint16_t status;
    uint8_t method;
    uint8_t path;
    uint32_t bytes;
    uint32_t micros;
};

struct counts {
    uint64_t by_class[KINDS];
#ifndef ALT
} __attribute__((aligned(128)));
#else
};
#endif

struct task {
    const struct entry *entries;
    size_t count;
    struct counts *mine;
    uint64_t bytes;
    uint64_t slowest;
};

static struct counts tallies[THREADS] __attribute__((aligned(128)));
static pthread_barrier_t day_end;

static uint64_t mix(uint64_t x) {
    x ^= x >> 29;
    x *= 0x94d049bb133111ebULL;
    x ^= x >> 31;
    x *= 0xbf58476d1ce4e5b9ULL;
    return x ^ (x >> 32);
}

static void write_line(char *line, size_t room, uint32_t n) {
    static const char *const methods[] = {"GET", "GET", "GET", "POST", "PUT", "HEAD"};
    static const int statuses[] = {200, 200, 200, 204, 301, 304, 404, 500};
    uint64_t h = mix(n + 9);
    snprintf(line, room, "%s /p%u %d %u %u", methods[h % 6], (unsigned)((h >> 8) % 200),
             statuses[(h >> 16) % 8], (unsigned)((h >> 24) % 90000), (unsigned)((h >> 44) % 20000));
}

static int method_of(const char *word) {
    if (!strcmp(word, "GET"))
        return 0;
    if (!strcmp(word, "POST"))
        return 1;
    if (!strcmp(word, "PUT"))
        return 2;
    return 3;
}

static struct entry parse_line(const char *line) {
    char method[8];
    unsigned path, status, bytes, micros;
    struct entry e = {0};
    if (sscanf(line, "%7s /p%u %u %u %u", method, &path, &status, &bytes, &micros) == 5) {
        e.method = (uint8_t)method_of(method);
        e.path = (uint8_t)path;
        e.status = (uint16_t)status;
        e.bytes = bytes;
        e.micros = micros;
    }
    return e;
}

static struct entry *load(void) {
    struct entry *entries = malloc(LINES * sizeof *entries);
    if (!entries)
        return NULL;
    char line[96];
    for (uint32_t n = 0; n < LINES; n++) {
        write_line(line, sizeof line, n);
        entries[n] = parse_line(line);
    }
    return entries;
}

__attribute__((noinline)) static void count_entries(struct task *t) {
    uint64_t bytes = 0, slowest = 0;
    struct counts *mine = t->mine;
    for (size_t i = 0; i < t->count; i++) {
        const struct entry *e = &t->entries[i];
        mine->by_class[e->status / 100]++;
        mine->by_class[e->method == 0 ? 0 : 1]++;
        bytes += e->bytes;
        if (e->micros > slowest)
            slowest = e->micros;
    }
    t->bytes += bytes;
    if (slowest > t->slowest)
        t->slowest = slowest;
}

static void *counter(void *arg) {
    struct task *t = arg;
    pthread_barrier_wait(&day_end);
    for (int pass = 0; pass < PASSES; pass++)
        count_entries(t);
    return NULL;
}

static void report(const struct task *tasks) {
    uint64_t total[KINDS] = {0}, bytes = 0, slowest = 0;
    for (int i = 0; i < THREADS; i++) {
        for (int k = 0; k < KINDS; k++)
            total[k] += tallies[i].by_class[k];
        bytes += tasks[i].bytes;
        if (tasks[i].slowest > slowest)
            slowest = tasks[i].slowest;
        printf("part %d entries=%zu bytes=%llu\n", i, tasks[i].count, (unsigned long long)tasks[i].bytes);
    }
    printf("get=%llu other=%llu\n", (unsigned long long)total[0], (unsigned long long)total[1]);
    for (int k = 2; k < KINDS; k++)
        printf("%dxx=%llu\n", k, (unsigned long long)total[k]);
    printf("bytes=%llu slowest_us=%llu\n", (unsigned long long)bytes, (unsigned long long)slowest);
}

int main(void) {
    struct entry *entries = load();
    if (!entries) {
        fputs("out of memory\n", stderr);
        return 1;
    }
    pthread_t threads[THREADS];
    struct task tasks[THREADS] = {0};
    pthread_barrier_init(&day_end, NULL, THREADS);
    for (int i = 0; i < THREADS; i++) {
        tasks[i].entries = entries + i * (LINES / THREADS);
        tasks[i].count = LINES / THREADS;
        tasks[i].mine = &tallies[i];
        if (pthread_create(&threads[i], NULL, counter, &tasks[i])) {
            fputs("cannot start a thread\n", stderr);
            return 1;
        }
    }
    for (int i = 0; i < THREADS; i++)
        pthread_join(threads[i], NULL);
    report(tasks);
    pthread_barrier_destroy(&day_end);
    free(entries);
    return 0;
}
