/* Turns raw sensor packets into calibrated readings and writes them out as CSV. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SENSORS 64
#define RECORDS 1200000
#define WINDOW 640
#define OUTPUT "telemetry.csv"

struct packet {
    uint32_t sequence;
    uint16_t sensor;
    uint16_t raw;
    uint32_t millis;
    uint32_t check;
};

struct channel {
    double gain;
    double offset;
    double recent[WINDOW];
    int filled;
    int next;
    long count;
    double low, high, sum;
};

static uint64_t mix(uint64_t x) {
    x ^= x >> 30;
    x *= 0xbf58476d1ce4e5b9ULL;
    x ^= x >> 27;
    x *= 0x94d049bb133111ebULL;
    return x ^ (x >> 31);
}

static uint32_t checksum(const struct packet *p) {
    uint32_t h = 2166136261u;
    const unsigned char *bytes = (const unsigned char *)p;
    for (size_t i = 0; i < offsetof(struct packet, check); i++)
        h = (h ^ bytes[i]) * 16777619u;
    return h;
}

static struct packet receive(uint32_t sequence) {
    uint64_t h = mix(sequence + 5);
    struct packet p = {
        .sequence = sequence,
        .sensor = (uint16_t)(h % SENSORS),
        .raw = (uint16_t)(512 + (h >> 16) % 3000),
        .millis = sequence * 3 + (uint32_t)(h >> 60),
    };
    p.check = checksum(&p);
    /* One packet in a few thousand arrives damaged. */
    if ((h >> 40) % 4096 == 0)
        p.raw ^= 1;
    return p;
}

static void calibrate(struct channel *channels) {
    for (int i = 0; i < SENSORS; i++) {
        uint64_t h = mix(1000u + (unsigned)i);
        memset(&channels[i], 0, sizeof channels[i]);
        channels[i].gain = 0.02 + (double)(h % 100) / 20000.0;
        channels[i].offset = -20.0 + (double)((h >> 20) % 400) / 10.0;
        channels[i].low = 1e9;
        channels[i].high = -1e9;
    }
}

__attribute__((noinline)) static double smooth(struct channel *c, double value) {
    c->recent[c->next] = value;
    c->next = (c->next + 1) % WINDOW;
    if (c->filled < WINDOW)
        c->filled++;
    double total = 0;
    for (int i = 0; i < c->filled; i++)
        total += c->recent[i];
    return total / c->filled;
}

static void track(struct channel *c, double value) {
    c->count++;
    c->sum += value;
    if (value < c->low)
        c->low = value;
    if (value > c->high)
        c->high = value;
}

__attribute__((noinline)) static void write_record(FILE *out, const struct packet *p, double value, double average) {
    fprintf(out, "%u,%u,%u,%.3f,%.3f\n", p->sequence, p->sensor, p->millis, value, average);
#ifdef ALT
    fflush(out);
#endif
}

static int convert(FILE *out, struct channel *channels, long *damaged) {
    fputs("sequence,sensor,millis,value,average\n", out);
    for (uint32_t n = 0; n < RECORDS; n++) {
        struct packet p = receive(n);
        if (checksum(&p) != p.check) {
            ++*damaged;
            continue;
        }
        struct channel *c = &channels[p.sensor];
        double value = p.raw * c->gain + c->offset;
        double average = smooth(c, value);
        track(c, value);
        write_record(out, &p, value, average);
    }
    return ferror(out) ? -1 : 0;
}

/* Reads the file back once to make sure that all of it arrived. */
static int verify(uint64_t *digest, long *bytes) {
    FILE *in = fopen(OUTPUT, "rb");
    if (!in)
        return -1;
    static unsigned char block[1 << 16];
    size_t got;
    while ((got = fread(block, 1, sizeof block, in)) > 0) {
        *bytes += (long)got;
        for (size_t i = 0; i < got; i++)
            *digest = (*digest ^ block[i]) * 1099511628211ULL;
    }
    int failed = ferror(in);
    fclose(in);
    return failed ? -1 : 0;
}

static void report(const struct channel *channels) {
    for (int i = 0; i < SENSORS; i += 7) {
        const struct channel *c = &channels[i];
        printf("sensor %2d count=%ld low=%.2f high=%.2f mean=%.4f\n", i, c->count, c->low, c->high,
               c->sum / (double)c->count);
    }
}

int main(void) {
    static struct channel channels[SENSORS];
    calibrate(channels);
    FILE *out = fopen(OUTPUT, "wb");
    if (!out) {
        perror(OUTPUT);
        return 1;
    }
    long damaged = 0;
    int failed = convert(out, channels, &damaged);
    if (fclose(out) || failed) {
        perror(OUTPUT);
        return 1;
    }
    uint64_t digest = 14695981039346656037ULL;
    long bytes = 0;
    if (verify(&digest, &bytes)) {
        perror(OUTPUT);
        return 1;
    }
    unlink(OUTPUT);
    report(channels);
    printf("records=%d damaged=%ld bytes=%ld digest=%016llx\n", RECORDS, damaged, bytes,
           (unsigned long long)digest);
    return 0;
}
