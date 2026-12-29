// Nightly export: prepare previews, load the ledger, write it out in a child process, then report.
#include <fcntl.h>
#include <pthread.h>
#include <semaphore.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define ROWS 160000
#define FIELDS 6
#define PREVIEWERS 4

static uint64_t *ledger;
static sem_t exported;

static uint64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static __attribute__((noinline)) uint64_t render_preview(uint64_t x) {
    for (uint64_t i = 0; i < 450000000u; i++) x = (x ^ (x >> 31)) * 0x94d049bb133111ebu + i;
    return x;
}

static __attribute__((noinline)) void load_ledger(void) {
    for (uint64_t i = 0; i < (uint64_t)ROWS * FIELDS; i++) {
        uint64_t x = i;
        for (int k = 0; k < 60; k++) x = (x ^ (x >> 27)) * 0x3c79ac492ba7b653u + (uint64_t)k;
        ledger[i] = x % 1000000;
    }
}

// Writes one field and its separator.
static __attribute__((noinline)) int format_field(char *out, uint64_t v, int last) {
    int n = 0;
    char digits[24];
    int d = 0;
    do digits[d++] = (char)('0' + v % 10); while (v /= 10);
    while (d) out[n++] = digits[--d];
    out[n++] = last ? '\n' : ',';
    return n;
}

static __attribute__((noinline)) int write_rows(int fd) {
#ifdef ALT
    static char buffer[1 << 16];
    size_t used = 0;
#endif
    for (size_t r = 0; r < ROWS; r++) {
        for (int f = 0; f < FIELDS; f++) {
            char text[32];
            int n = format_field(text, ledger[r * FIELDS + (size_t)f], f == FIELDS - 1);
#ifdef ALT
            if (used + (size_t)n > sizeof buffer) {
                if (write(fd, buffer, used) != (ssize_t)used) return 1;
                used = 0;
            }
            for (int i = 0; i < n; i++) buffer[used++] = text[i];
#else
            if (write(fd, text, (size_t)n) != n) return 1;
#endif
        }
    }
#ifdef ALT
    if (write(fd, buffer, used) != (ssize_t)used) return 1;
#endif
    return 0;
}

static void *previewer(void *arg) {
    return (void *)(uintptr_t)render_preview((uintptr_t)arg);
}

static void *loader(void *arg) {
    load_ledger();
    return arg;
}

static double child_s;

static void *exporter(void *arg) {
    pthread_t l;
    pthread_create(&l, NULL, loader, NULL);
    pthread_join(l, NULL);
    uint64_t t0 = now();
    pid_t child = fork();
    if (child == 0) {
        int fd = open("export.csv", O_WRONLY | O_CREAT | O_TRUNC, 0600);
        _exit(fd < 0 ? 1 : write_rows(fd));
    }
    int status = 0;
    if (waitpid(child, &status, 0) != child || status != 0) exit(1);
    child_s = (double)(now() - t0) / 1e9;
    unlink("export.csv");
    sem_post(&exported);
    return arg;
}

static void *coordinator(void *arg) {
    sem_wait(&exported);
    return arg;
}

int main(void) {
    uint64_t start = now();
    ledger = malloc(sizeof *ledger * ROWS * FIELDS);
    sem_init(&exported, 0, 0);
    pthread_t p[PREVIEWERS], e, c;
    for (int i = 0; i < PREVIEWERS; i++) pthread_create(&p[i], NULL, previewer, (void *)(uintptr_t)i);
    pthread_create(&e, NULL, exporter, NULL);
    pthread_create(&c, NULL, coordinator, NULL);
    pthread_join(c, NULL);
    double export_done = (double)(now() - start) / 1e9;
    uint64_t sum = 0;
    for (int i = 0; i < PREVIEWERS; i++) {
        void *got;
        pthread_join(p[i], &got);
        sum += (uintptr_t)got;
    }
    pthread_join(e, NULL);
    printf("exported %d rows, previews %016llx\n", ROWS, (unsigned long long)sum);
    fprintf(stderr, "child %.2f s; export done at %.2f s; end at %.2f s\n", child_s, export_done,
            (double)(now() - start) / 1e9);
    return 0;
}
