/* logpack: compresses generated service logs in a pool of worker processes. */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define NWORKERS 4
#define NBLOCKS 7680
#define BLOCK 65536
#define HASH_BITS 14
#define MIN_MATCH 4
#define MAX_MATCH 250
#define CHAIN_LIMIT 24

struct result {
    uint32_t block;
    uint32_t packed;
    uint32_t matches;
    uint32_t crc;
};

static const char *services[] = {"auth", "cart", "search", "mailer", "billing", "gateway"};
static const char *verbs[] = {"accepted", "rejected", "retried", "completed", "queued", "expired"};

static uint32_t crc_table[256];

static void init_crc(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++)
            c = (c & 1) ? 0xedb88320u ^ (c >> 1) : c >> 1;
        crc_table[i] = c;
    }
}

__attribute__((noinline)) static uint32_t block_crc(const uint8_t *data, size_t n)
{
    uint32_t c = 0xffffffffu;
    for (size_t i = 0; i < n; i++)
        c = crc_table[(c ^ data[i]) & 0xff] ^ (c >> 8);
    return ~c;
}

static void fill_block(uint8_t *out, uint32_t block)
{
    uint32_t state = block * 2654435761u + 1;
    size_t used = 0;
    unsigned line = 0;
    while (used < BLOCK) {
        char text[128];
        state = state * 69069u + 1;
        int n = snprintf(text, sizeof text, "%02u:%02u:%02u.%03u %s request %08x %s in %u ms\n",
                         block % 24, (line / 600) % 60, (line / 10) % 60, state % 1000,
                         services[(state >> 9) % 6], state ^ 0x5bd1e995u, verbs[(state >> 17) % 6],
                         (state >> 21) % 900);
        size_t room = BLOCK - used;
        size_t take = (size_t)n < room ? (size_t)n : room;
        memcpy(out + used, text, take);
        used += take;
        line++;
    }
}

static uint32_t hash4(const uint8_t *p)
{
    uint32_t v;
    memcpy(&v, p, 4);
    return (v * 2654435761u) >> (32 - HASH_BITS);
}

struct finder {
    int head[1 << HASH_BITS];
    int prev[BLOCK];
};

__attribute__((noinline)) static int longest_match(const struct finder *f, const uint8_t *data, int at,
                                                   int *distance)
{
    int best = 0;
    int candidate = f->head[hash4(data + at)];
    for (int tries = 0; candidate >= 0 && tries < CHAIN_LIMIT; tries++) {
        int n = 0;
        while (at + n < BLOCK && n < MAX_MATCH && data[candidate + n] == data[at + n])
            n++;
        if (n > best) {
            best = n;
            *distance = at - candidate;
        }
        candidate = f->prev[candidate];
    }
    return best;
}

static void remember(struct finder *f, const uint8_t *data, int at)
{
    if (at + MIN_MATCH > BLOCK)
        return;
    uint32_t h = hash4(data + at);
    f->prev[at] = f->head[h];
    f->head[h] = at;
}

__attribute__((noinline)) static size_t compress_block(struct finder *f, const uint8_t *data, uint8_t *out,
                                                       uint32_t *matches)
{
    memset(f->head, -1, sizeof f->head);
    size_t used = 0;
    int at = 0;
    while (at < BLOCK) {
        int distance = 0;
        int n = at + MIN_MATCH <= BLOCK ? longest_match(f, data, at, &distance) : 0;
        if (n >= MIN_MATCH) {
            out[used++] = 0xff;
            out[used++] = (uint8_t)n;
            out[used++] = (uint8_t)(distance >> 8);
            out[used++] = (uint8_t)distance;
            for (int i = 0; i < n; i++)
                remember(f, data, at + i);
            at += n;
            (*matches)++;
        } else {
            out[used++] = data[at];
            remember(f, data, at);
            at++;
        }
    }
    return used;
}

/* Restores a block from its packed form; returns the restored length, or 0 if it is damaged. */
static size_t expand_block(const uint8_t *in, size_t n, uint8_t *out)
{
    size_t at = 0;
    for (size_t i = 0; i < n;) {
        if (in[i] != 0xff) {
            if (at >= BLOCK)
                return 0;
            out[at++] = in[i++];
            continue;
        }
        if (i + 4 > n)
            return 0;
        size_t length = in[i + 1], distance = (size_t)in[i + 2] << 8 | in[i + 3];
        if (distance == 0 || distance > at || at + length > BLOCK)
            return 0;
        for (size_t k = 0; k < length; k++, at++)
            out[at] = out[at - distance];
        i += 4;
    }
    return at;
}

static int read_full(int fd, void *data, size_t n)
{
    char *p = data;
    while (n) {
        ssize_t r = read(fd, p, n);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            return -1;
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int write_full(int fd, const void *data, size_t n)
{
    const char *p = data;
    while (n) {
        ssize_t w = write(fd, p, n);
        if (w < 0 && errno == EINTR)
            continue;
        if (w < 0)
            return -1;
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

static void serve(int in, int out)
{
    static uint8_t data[BLOCK], packed[BLOCK * 2];
    static uint8_t restored[BLOCK];
    static struct finder finder;
    uint32_t block;
    while (read_full(in, &block, sizeof block) == 0) {
        struct result r = {block, 0, 0, 0};
        fill_block(data, block);
        r.packed = (uint32_t)compress_block(&finder, data, packed, &r.matches);
        r.crc = block_crc(packed, r.packed);
        if (block % 64 == 0 &&
            (expand_block(packed, r.packed, restored) != BLOCK || memcmp(restored, data, BLOCK) != 0))
            break;
        if (write_full(out, &r, sizeof r) != 0)
            break;
    }
}

struct worker {
    pid_t pid;
    int to;
    int from;
};

static int spawn_worker(struct worker *w, struct worker *others, int count)
{
    int down[2], up[2];
    if (pipe(down) != 0 || pipe(up) != 0)
        return -1;
    w->pid = fork();
    if (w->pid < 0)
        return -1;
    if (w->pid == 0) {
        for (int i = 0; i < count; i++) {
            close(others[i].to);
            close(others[i].from);
        }
        close(down[1]);
        close(up[0]);
        serve(down[0], up[1]);
        _exit(0);
    }
    close(down[0]);
    close(up[1]);
    w->to = down[1];
    w->from = up[0];
    return 0;
}

int main(void)
{
    init_crc();
    struct worker workers[NWORKERS];
    for (int i = 0; i < NWORKERS; i++) {
        if (spawn_worker(&workers[i], workers, i) != 0) {
            perror("spawn");
            return 1;
        }
    }
    uint64_t packed = 0, matches = 0;
    uint32_t digest = 0;
    for (uint32_t block = 0; block < NBLOCKS; block += NWORKERS) {
        for (int i = 0; i < NWORKERS; i++) {
            uint32_t id = block + (uint32_t)i;
            if (write_full(workers[i].to, &id, sizeof id) != 0)
                return 1;
        }
        for (int i = 0; i < NWORKERS; i++) {
            struct result r;
            if (read_full(workers[i].from, &r, sizeof r) != 0)
                return 1;
            packed += r.packed;
            matches += r.matches;
            digest = digest * 31 + r.crc;
        }
    }
    for (int i = 0; i < NWORKERS; i++) {
        close(workers[i].to);
        close(workers[i].from);
        waitpid(workers[i].pid, NULL, 0);
    }
    printf("blocks=%d in=%llu out=%llu matches=%llu digest=%08x\n", NBLOCKS,
           (unsigned long long)NBLOCKS * BLOCK, (unsigned long long)packed,
           (unsigned long long)matches, digest);
    return 0;
}
