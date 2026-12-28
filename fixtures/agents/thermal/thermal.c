/* thermal: heat diffusion on a plate, split into bands among worker threads. */
#define _GNU_SOURCE
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define NX 768
#define NY 512
#define NSTEPS 6400
#define NWORKERS 3
#define NSOURCES 24
#define PROBE_EVERY 100

struct source {
    int x, y;
    float power;
    int period;
};

struct band {
    int index;
    int first;
    int last;
    float residual;
    float hottest;
    double energy;
};

struct plate {
    float *now;
    float *next;
    float *conductivity;
    struct source sources[NSOURCES];
    int step;
    pthread_barrier_t barrier;
    struct band bands[NWORKERS];
};

static float *alloc_field(void)
{
    float *f = aligned_alloc(64, sizeof(float) * NX * NY);
    if (!f) {
        fprintf(stderr, "out of memory\n");
        exit(1);
    }
    memset(f, 0, sizeof(float) * NX * NY);
    return f;
}

static void init_conductivity(float *k)
{
    for (int y = 0; y < NY; y++) {
        for (int x = 0; x < NX; x++) {
            float dx = (float)(x - NX / 2) / NX, dy = (float)(y - NY / 2) / NY;
            float r = sqrtf(dx * dx + dy * dy);
            k[y * NX + x] = r < 0.2f ? 0.23f : (r < 0.35f ? 0.11f : 0.19f);
        }
    }
}

static void init_sources(struct source *s)
{
    unsigned state = 12345;
    for (int i = 0; i < NSOURCES; i++) {
        state = state * 1103515245u + 12345u;
        s[i].x = 2 + (int)((state >> 8) % (NX - 4));
        state = state * 1103515245u + 12345u;
        s[i].y = 2 + (int)((state >> 8) % (NY - 4));
        s[i].power = 5.0f + (float)(i % 7);
        s[i].period = 40 + 13 * (i % 5);
    }
}

__attribute__((noinline)) static void add_sources(struct plate *p, int first, int last)
{
    for (int i = 0; i < NSOURCES; i++) {
        const struct source *s = &p->sources[i];
        if (s->y < first || s->y >= last)
            continue;
        if ((p->step / s->period) % 2 == 0)
            p->next[s->y * NX + s->x] += s->power;
    }
}

__attribute__((noinline)) static float diffuse_band(struct plate *p, int first, int last)
{
    const float *now = p->now, *k = p->conductivity;
    float *next = p->next;
    float residual = 0;
    for (int y = first; y < last; y++) {
        if (y == 0 || y == NY - 1)
            continue;
        for (int x = 1; x < NX - 1; x++) {
            int i = y * NX + x;
            float lap = now[i - 1] + now[i + 1] + now[i - NX] + now[i + NX] - 4.0f * now[i];
            next[i] = now[i] + k[i] * lap;
            residual += fabsf(lap);
        }
    }
    return residual;
}

static void scan_band(const struct plate *p, struct band *b)
{
    b->hottest = 0;
    b->energy = 0;
    for (int i = b->first * NX; i < b->last * NX; i++) {
        if (p->now[i] > b->hottest)
            b->hottest = p->now[i];
        b->energy += p->now[i];
    }
}

static void report_step(const struct plate *p)
{
    float residual = 0, hottest = 0;
    double energy = 0;
    for (int w = 0; w < NWORKERS; w++) {
        residual += p->bands[w].residual;
        energy += p->bands[w].energy;
        if (p->bands[w].hottest > hottest)
            hottest = p->bands[w].hottest;
    }
    printf("step %4d residual=%.1f energy=%.1f hottest=%.3f\n", p->step, residual, energy, hottest);
}

static void advance(struct plate *p)
{
    float *t = p->now;
    p->now = p->next;
    p->next = t;
    p->step++;
}

struct job {
    struct plate *plate;
    struct band *band;
};

__attribute__((noinline)) static void place_worker(int index)
{
    cpu_set_t allowed, one;
    if (sched_getaffinity(0, sizeof allowed, &allowed) != 0)
        return;
    int count = CPU_COUNT(&allowed);
#ifdef ALT
    int want = (index / NWORKERS) % count;
#else
    int want = (index % NWORKERS) % count;
#endif
    for (int cpu = 0, seen = 0; cpu < CPU_SETSIZE; cpu++) {
        if (!CPU_ISSET(cpu, &allowed))
            continue;
        if (seen++ == want) {
            CPU_ZERO(&one);
            CPU_SET(cpu, &one);
            pthread_setaffinity_np(pthread_self(), sizeof one, &one);
            return;
        }
    }
}

static void *worker(void *arg)
{
    struct job *job = arg;
    struct plate *p = job->plate;
    struct band *b = job->band;
    place_worker(b->index);
    for (int step = 0; step < NSTEPS; step++) {
        b->residual = diffuse_band(p, b->first, b->last);
        add_sources(p, b->first, b->last);
        if (pthread_barrier_wait(&p->barrier) == PTHREAD_BARRIER_SERIAL_THREAD)
            advance(p);
        pthread_barrier_wait(&p->barrier);
        if (step % PROBE_EVERY == PROBE_EVERY - 1) {
            scan_band(p, b);
            if (pthread_barrier_wait(&p->barrier) == PTHREAD_BARRIER_SERIAL_THREAD)
                report_step(p);
            pthread_barrier_wait(&p->barrier);
        }
    }
    return NULL;
}

static void split_bands(struct plate *p)
{
    for (int w = 0; w < NWORKERS; w++) {
        p->bands[w].index = w;
        p->bands[w].first = NY * w / NWORKERS;
        p->bands[w].last = NY * (w + 1) / NWORKERS;
    }
}

/* Coarse picture of the final temperatures, one character for each cell block. */
static void print_map(const struct plate *p)
{
    static const char shades[] = " .:-=+*#%@";
    enum { COLS = 48, ROWS = 16 };
    float cells[ROWS][COLS];
    float top = 0;
    for (int r = 0; r < ROWS; r++) {
        for (int c = 0; c < COLS; c++) {
            double sum = 0;
            int n = 0;
            for (int y = r * NY / ROWS; y < (r + 1) * NY / ROWS; y++) {
                for (int x = c * NX / COLS; x < (c + 1) * NX / COLS; x++, n++)
                    sum += p->now[y * NX + x];
            }
            cells[r][c] = (float)(sum / n);
            if (cells[r][c] > top)
                top = cells[r][c];
        }
    }
    for (int r = 0; r < ROWS; r++) {
        char line[COLS + 1];
        for (int c = 0; c < COLS; c++) {
            int level = top > 0 ? (int)(cells[r][c] / top * 9.0f) : 0;
            line[c] = shades[level < 0 ? 0 : (level > 9 ? 9 : level)];
        }
        line[COLS] = '\0';
        puts(line);
    }
}

int main(void)
{
    static struct plate plate;
    plate.now = alloc_field();
    plate.next = alloc_field();
    plate.conductivity = alloc_field();
    init_conductivity(plate.conductivity);
    init_sources(plate.sources);
    split_bands(&plate);
    pthread_barrier_init(&plate.barrier, NULL, NWORKERS);
    pthread_t threads[NWORKERS];
    struct job jobs[NWORKERS];
    for (int w = 0; w < NWORKERS; w++) {
        jobs[w].plate = &plate;
        jobs[w].band = &plate.bands[w];
        if (pthread_create(&threads[w], NULL, worker, &jobs[w]) != 0) {
            fprintf(stderr, "cannot start worker\n");
            return 1;
        }
    }
    for (int w = 0; w < NWORKERS; w++)
        pthread_join(threads[w], NULL);
    pthread_barrier_destroy(&plate.barrier);
    print_map(&plate);
    printf("done steps=%d\n", plate.step);
    free(plate.now);
    free(plate.next);
    free(plate.conductivity);
    return 0;
}
