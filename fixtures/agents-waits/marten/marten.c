// Access-log digest: split each record into fields, add up per status, keep a checksum of the whole log.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define RECORDS 2500000
#define FIELDS 12
#define BATCH 1000
#define BATCH_BYTES (4u << 20)

// the program's own count of what it asks the allocator for
static unsigned long long field_calls, field_bytes, batch_calls, batch_bytes, line_calls, line_bytes;

static uint64_t mix(uint64_t x) {
    x ^= x >> 32;
    x *= 0xd6e8feb86659fd93u;
    return x ^ (x >> 32);
}

static __attribute__((noinline)) void load_batch(char *batch, uint64_t first) {
    for (size_t i = 0; i < BATCH_BYTES; i += 512) batch[i] = (char)('a' + (first + i) % 23);
}

static __attribute__((noinline)) size_t next_line(char *line, const char *batch, uint64_t record) {
    size_t n = 0;
    uint64_t h = mix(record + 1);
    for (int f = 0; f < FIELDS; f++) {
        int len = 3 + (int)((h >> (f * 4)) & 15);
        for (int i = 0; i < len; i++) line[n++] = batch[((record % BATCH) * 512 + (size_t)i * 512) % BATCH_BYTES];
        line[n++] = ' ';
    }
    line[n] = 0;
    return n;
}

// Fields are kept until the batch is added up.
static char *held[BATCH * FIELDS];
static size_t held_count;

static __attribute__((noinline)) int split_fields(const char *line, size_t n, char **fields) {
    int count = 0;
    size_t from = 0;
    for (size_t i = 0; i < n && count < FIELDS; i++) {
        if (line[i] != ' ') continue;
        size_t len = i - from;
#ifdef ALT
        static char store[FIELDS][64];
        char *field = store[count];
#else
        size_t room = len * 12 + 1;
        char *field = malloc(room);
        field_calls++;
        field_bytes += room;
        held[held_count++] = field;
#endif
        memcpy(field, line + from, len);
        field[len] = 0;
        fields[count++] = field;
        from = i + 1;
    }
    return count;
}

static __attribute__((noinline)) uint64_t checksum(uint64_t sum, const char *line, size_t n) {
    for (int pass = 0; pass < 2; pass++)
        for (size_t i = 0; i < n; i++) sum = (sum ^ (unsigned char)line[i]) * 0x100000001b3u;
    return sum;
}

int main(void) {
    struct timespec a, b;
    clock_gettime(CLOCK_MONOTONIC, &a);
    char *batch = NULL;
    uint64_t sum = 1469598103934665603u, by_status[8] = { 0 };
    for (uint64_t r = 0; r < RECORDS; r++) {
        if (r % BATCH == 0) {
#ifdef NO_BATCH
            static char fixed[BATCH_BYTES];
            batch = fixed;
#else
            free(batch);
            batch = malloc(BATCH_BYTES);
            batch_calls++;
            batch_bytes += BATCH_BYTES;
#endif
            load_batch(batch, r);
        }
        char *line = malloc(256);
        line_calls++;
        line_bytes += 256;
        size_t n = next_line(line, batch, r);
        char *fields[FIELDS];
        int count = split_fields(line, n, fields);
        by_status[(unsigned char)fields[count / 2][0] % 8] += strlen(fields[count - 1]);
        sum = checksum(sum, line, n);
#ifndef ALT
        if (r % BATCH == BATCH - 1)
            while (held_count) free(held[--held_count]);
#endif
        free(line);
    }
    clock_gettime(CLOCK_MONOTONIC, &b);
    printf("records=%d checksum=%016llx", RECORDS, (unsigned long long)sum);
    for (int s = 0; s < 8; s++) printf(" %llu", (unsigned long long)by_status[s]);
    printf("\n");
    fprintf(stderr, "malloc: fields %llu calls %llu B; line %llu calls %llu B; batch %llu calls %llu B; wall %.2f s\n",
            field_calls, field_bytes, line_calls, line_bytes, batch_calls, batch_bytes,
            (double)(b.tv_sec - a.tv_sec) + (double)(b.tv_nsec - a.tv_nsec) / 1e9);
    return 0;
}
