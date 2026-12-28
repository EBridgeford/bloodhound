/* framestat: per-frame filtering and statistics for a stream of synthetic camera images. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define WIDTH 640
#define HEIGHT 400
#define PIXELS (WIDTH * HEIGHT)
#define NFRAMES 1200
#define ARENA_BYTES (24u << 20)
#define TILE 32

struct arena {
    unsigned char *base;
    size_t size;
    size_t used;
    size_t peak;
};

struct planes {
    uint8_t *raw;
    uint8_t *smooth;
    uint8_t *edges;
    uint8_t *mask;
    uint16_t *rows;
    uint32_t *integral;
    int64_t *gradient;
    uint32_t *labels;
};

struct frame_stats {
    uint32_t histogram[256];
    uint32_t threshold;
    uint32_t lit;
    uint32_t runs;
    uint64_t energy;
    int brightest_tile;
};

struct totals {
    uint64_t lit;
    uint64_t runs;
    uint64_t energy;
    uint32_t worst_frame;
    uint32_t worst_runs;
};

static int arena_init(struct arena *a, size_t size)
{
    void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED)
        return -1;
    madvise(p, size, MADV_NOHUGEPAGE);
    a->base = p;
    a->size = size;
    a->used = 0;
    a->peak = 0;
    return 0;
}

static void *arena_take(struct arena *a, size_t bytes)
{
    size_t need = (bytes + 63) & ~(size_t)63;
    if (a->used + need > a->size) {
        fprintf(stderr, "scratch space exhausted\n");
        exit(1);
    }
    void *p = a->base + a->used;
    a->used += need;
    if (a->used > a->peak)
        a->peak = a->used;
    return p;
}

__attribute__((noinline)) static void arena_reset(struct arena *a)
{
#ifdef ALT
    madvise(a->base, a->used, MADV_DONTNEED);
#endif
    a->used = 0;
}

static struct planes take_planes(struct arena *a)
{
    struct planes p;
    p.raw = arena_take(a, PIXELS);
    p.smooth = arena_take(a, PIXELS);
    p.edges = arena_take(a, PIXELS);
    p.mask = arena_take(a, PIXELS);
    p.rows = arena_take(a, PIXELS * sizeof *p.rows);
    p.integral = arena_take(a, PIXELS * sizeof *p.integral);
    p.gradient = arena_take(a, PIXELS * sizeof *p.gradient);
    p.labels = arena_take(a, PIXELS * sizeof *p.labels);
    return p;
}

__attribute__((noinline)) static void capture(uint8_t *out, int frame)
{
    uint32_t noise = 2166136261u ^ (uint32_t)frame;
    int cx = (frame * 7) % WIDTH, cy = (frame * 3) % HEIGHT;
    for (int y = 0; y < HEIGHT; y++) {
        for (int x = 0; x < WIDTH; x++) {
            noise = noise * 1664525u + 1013904223u;
            int dx = x - cx, dy = y - cy;
            int spot = dx * dx + dy * dy < 3600 ? 90 : 0;
            out[y * WIDTH + x] = (uint8_t)(((x + y + frame) & 127) + spot + (noise >> 28));
        }
    }
}

__attribute__((noinline)) static void smooth_frame(const uint8_t *in, uint16_t *rows, uint8_t *out)
{
    for (int y = 0; y < HEIGHT; y++) {
        const uint8_t *src = in + y * WIDTH;
        uint16_t *dst = rows + y * WIDTH;
        dst[0] = (uint16_t)(src[0] * 4);
        for (int x = 1; x + 1 < WIDTH; x++)
            dst[x] = (uint16_t)(src[x - 1] + 2 * src[x] + src[x + 1]);
        dst[WIDTH - 1] = (uint16_t)(src[WIDTH - 1] * 4);
    }
    for (int y = 0; y < HEIGHT; y++) {
        int up = y ? y - 1 : y, down = y + 1 < HEIGHT ? y + 1 : y;
        for (int x = 0; x < WIDTH; x++) {
            int sum = rows[up * WIDTH + x] + 2 * rows[y * WIDTH + x] + rows[down * WIDTH + x];
            out[y * WIDTH + x] = (uint8_t)(sum >> 4);
        }
    }
}

__attribute__((noinline)) static uint64_t find_edges(const uint8_t *in, int64_t *gradient, uint8_t *out)
{
    uint64_t energy = 0;
    memset(out, 0, PIXELS);
    for (int y = 1; y + 1 < HEIGHT; y++) {
        for (int x = 1; x + 1 < WIDTH; x++) {
            int i = y * WIDTH + x;
            int gx = in[i + 1] - in[i - 1], gy = in[i + WIDTH] - in[i - WIDTH];
            int m = abs(gx) + abs(gy);
            gradient[i] = m;
            out[i] = (uint8_t)(m > 255 ? 255 : m);
            energy += (uint64_t)m;
        }
    }
    return energy;
}

static uint32_t choose_threshold(const uint8_t *edges, uint32_t *histogram)
{
    memset(histogram, 0, 256 * sizeof *histogram);
    for (int i = 0; i < PIXELS; i++)
        histogram[edges[i]]++;
    uint32_t seen = 0;
    for (uint32_t level = 255; level > 0; level--) {
        seen += histogram[level];
        if (seen > PIXELS / 20)
            return level;
    }
    return 0;
}

static void apply_threshold(const uint8_t *edges, uint32_t level, uint8_t *mask, struct frame_stats *s)
{
    s->lit = 0;
    for (int i = 0; i < PIXELS; i++) {
        mask[i] = edges[i] > level;
        s->lit += mask[i];
    }
}

__attribute__((noinline)) static uint32_t label_runs(const uint8_t *mask, uint32_t *labels)
{
    uint32_t next = 0;
    for (int y = 0; y < HEIGHT; y++) {
        uint32_t current = 0;
        for (int x = 0; x < WIDTH; x++) {
            int i = y * WIDTH + x;
            if (!mask[i])
                current = 0;
            else if (!current)
                current = ++next;
            labels[i] = current;
        }
    }
    return next;
}

static int brightest_tile(const uint8_t *in, uint32_t *integral)
{
    for (int y = 0; y < HEIGHT; y++) {
        uint32_t row = 0;
        for (int x = 0; x < WIDTH; x++) {
            row += in[y * WIDTH + x];
            integral[y * WIDTH + x] = row + (y ? integral[(y - 1) * WIDTH + x] : 0);
        }
    }
    int best = 0;
    int64_t best_sum = -1;
    for (int ty = 1; ty < HEIGHT / TILE; ty++) {
        for (int tx = 1; tx < WIDTH / TILE; tx++) {
            int x1 = (tx + 1) * TILE - 1, y1 = (ty + 1) * TILE - 1, x0 = tx * TILE - 1, y0 = ty * TILE - 1;
            int64_t sum = (int64_t)integral[y1 * WIDTH + x1] - integral[y0 * WIDTH + x1] -
                          integral[y1 * WIDTH + x0] + integral[y0 * WIDTH + x0];
            if (sum > best_sum) {
                best_sum = sum;
                best = ty * (WIDTH / TILE) + tx;
            }
        }
    }
    return best;
}

static void process_frame(struct arena *a, int frame, struct frame_stats *s)
{
    struct planes p = take_planes(a);
    capture(p.raw, frame);
    smooth_frame(p.raw, p.rows, p.smooth);
    s->energy = find_edges(p.smooth, p.gradient, p.edges);
    s->threshold = choose_threshold(p.edges, s->histogram);
    apply_threshold(p.edges, s->threshold, p.mask, s);
    s->runs = label_runs(p.mask, p.labels);
    s->brightest_tile = brightest_tile(p.smooth, p.integral);
    arena_reset(a);
}

static void accumulate(struct totals *t, const struct frame_stats *s, int frame)
{
    t->lit += s->lit;
    t->runs += s->runs;
    t->energy += s->energy;
    if (s->runs > t->worst_runs) {
        t->worst_runs = s->runs;
        t->worst_frame = (uint32_t)frame;
    }
}

int main(void)
{
    struct arena a;
    if (arena_init(&a, ARENA_BYTES) != 0) {
        perror("mmap");
        return 1;
    }
    struct totals t = {0};
    struct frame_stats s;
    for (int frame = 0; frame < NFRAMES; frame++) {
        process_frame(&a, frame, &s);
        accumulate(&t, &s, frame);
        if (frame % 100 == 99)
            printf("frame %d threshold=%u tile=%d\n", frame, s.threshold, s.brightest_tile);
    }
    printf("frames=%d lit=%llu runs=%llu energy=%llu worst=%u scratch=%zu\n", NFRAMES,
           (unsigned long long)t.lit, (unsigned long long)t.runs, (unsigned long long)t.energy,
           t.worst_frame, a.peak);
    return 0;
}
