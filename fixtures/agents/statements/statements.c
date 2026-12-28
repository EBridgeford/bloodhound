/* statements: renders monthly account statements, using helper processes of the same program. */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define NACCOUNTS 6000
#define PARALLEL 4
#ifdef ALT
#define BATCH_MAX 1
#else
#define BATCH_MAX 60
#endif
#define GLYPHS 4096
#define LINES_PER_ACCOUNT 900
#define PAGE_WIDTH 612.0

struct entry {
    int day;
    int kind;
    long cents;
    char memo[40];
};

struct metrics {
    float advance[GLYPHS];
    float kern[96][96];
};

struct page {
    double cursor;
    int number;
    size_t used;
    char text[1 << 15];
};

struct summary {
    long credit;
    long debit;
    int pages;
    uint32_t checksum;
};

static const char *memos[] = {"card payment", "bank transfer", "direct debit", "cash withdrawal",
                              "refund", "standing order", "interest", "service fee"};

static uint32_t mix(uint32_t x)
{
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    return x ^ (x >> 16);
}

__attribute__((noinline)) static void load_metrics(struct metrics *m)
{
    for (int g = 0; g < GLYPHS; g++) {
        uint32_t h = (uint32_t)g;
        for (int k = 0; k < 40; k++)
            h = mix(h + (uint32_t)k);
        m->advance[g] = 4.0f + (float)(h % 700) / 100.0f;
    }
    for (int a = 0; a < 96; a++) {
        for (int b = 0; b < 96; b++) {
            uint32_t h = (uint32_t)(a * 96 + b);
            for (int k = 0; k < 12; k++)
                h = mix(h);
            m->kern[a][b] = (h % 16 == 0) ? -0.4f : 0.0f;
        }
    }
}

static void make_entry(struct entry *e, int account, int line)
{
    uint32_t h = mix((uint32_t)(account * 1009 + line));
    e->day = 1 + line * 28 / LINES_PER_ACCOUNT;
    e->kind = (int)(h % 8);
    e->cents = (long)(h >> 8) % 250000 - 110000;
    snprintf(e->memo, sizeof e->memo, "%s ref %06u", memos[e->kind], h % 1000000);
}

__attribute__((noinline)) static double measure(const struct metrics *m, const char *s)
{
    double width = 0;
    int prev = -1;
    for (; *s; s++) {
        int c = ((unsigned char)*s) % 96;
        width += m->advance[(unsigned char)*s];
        if (prev >= 0)
            width += m->kern[prev][c];
        prev = c;
    }
    return width;
}

/* Longest prefix of the memo that fits in the column. */
__attribute__((noinline)) static int fit_column(const struct metrics *m, const char *s, double limit)
{
    char part[64];
    int n = (int)strlen(s);
    while (n > 0) {
        memcpy(part, s, (size_t)n);
        part[n] = '\0';
        if (measure(m, part) <= limit)
            break;
        n--;
    }
    return n;
}

static void page_break(struct page *p)
{
    p->number++;
    p->cursor = 720.0;
}

static void emit(struct page *p, const char *line)
{
    size_t n = strlen(line);
    if (p->used + n >= sizeof p->text)
        p->used = 0;
    memcpy(p->text + p->used, line, n);
    p->used += n;
}

static void typeset_line(struct page *p, const struct metrics *m, const struct entry *e, long balance)
{
    char money[32], line[160];
    snprintf(money, sizeof money, "%s%ld.%02ld", balance < 0 ? "-" : "", labs(balance) / 100,
             labs(balance) % 100);
    int shown = fit_column(m, e->memo, PAGE_WIDTH / 8);
    double right = PAGE_WIDTH - 36.0 - measure(m, money);
    snprintf(line, sizeof line, "%02d %-.*s @%.1f %s\n", e->day, shown, e->memo, right, money);
    if (p->cursor < 60.0)
        page_break(p);
    p->cursor -= 12.5;
    emit(p, line);
}

__attribute__((noinline)) static struct summary render_account(const struct metrics *m, int account)
{
    static struct page page;
    struct summary s = {0, 0, 0, 2166136261u};
    page.used = 0;
    page.number = 0;
    page_break(&page);
    long balance = 0;
    for (int line = 0; line < LINES_PER_ACCOUNT; line++) {
        struct entry e;
        make_entry(&e, account, line);
        balance += e.cents;
        if (e.cents >= 0)
            s.credit += e.cents;
        else
            s.debit -= e.cents;
        typeset_line(&page, m, &e, balance);
    }
    s.pages = page.number;
    for (size_t i = 0; i < page.used; i++)
        s.checksum = (s.checksum ^ (unsigned char)page.text[i]) * 16777619u;
    return s;
}

static void add_summary(struct summary *total, const struct summary *s)
{
    total->credit += s->credit;
    total->debit += s->debit;
    total->pages += s->pages;
    total->checksum ^= s->checksum;
}

static int write_full(int fd, const void *data, size_t n)
{
    const char *p = data;
    while (n) {
        ssize_t w = write(fd, p, n);
        if (w < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

static int run_helper(int first, int count, int fd)
{
    static struct metrics metrics;
    load_metrics(&metrics);
    struct summary total = {0};
    for (int a = first; a < first + count; a++) {
        struct summary s = render_account(&metrics, a);
        add_summary(&total, &s);
    }
    return write_full(fd, &total, sizeof total) == 0 ? 0 : 1;
}

struct helper {
    pid_t pid;
    int fd;
};

static int start_helper(struct helper *h, int first, int count)
{
    int fds[2];
    if (pipe(fds) != 0)
        return -1;
    pid_t pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        close(fds[0]);
        char a[16], b[16], c[16];
        snprintf(a, sizeof a, "%d", first);
        snprintf(b, sizeof b, "%d", count);
        snprintf(c, sizeof c, "%d", fds[1]);
        execl("/proc/self/exe", "statements", "--part", a, b, c, (char *)NULL);
        _exit(127);
    }
    close(fds[1]);
    h->pid = pid;
    h->fd = fds[0];
    return 0;
}

static int finish_helper(struct helper *h, struct summary *total)
{
    struct summary s;
    ssize_t n = read(h->fd, &s, sizeof s);
    close(h->fd);
    int status = 0;
    if (waitpid(h->pid, &status, 0) < 0 || n != (ssize_t)sizeof s || status != 0)
        return -1;
    add_summary(total, &s);
    return 0;
}

static int run_all(struct summary *total)
{
    struct helper pool[PARALLEL];
    int busy = 0, oldest = 0;
    for (int first = 0; first < NACCOUNTS; first += BATCH_MAX) {
        int count = NACCOUNTS - first < BATCH_MAX ? NACCOUNTS - first : BATCH_MAX;
        if (busy == PARALLEL) {
            if (finish_helper(&pool[oldest], total) != 0)
                return -1;
            oldest = (oldest + 1) % PARALLEL;
            busy--;
        }
        if (start_helper(&pool[(oldest + busy) % PARALLEL], first, count) != 0)
            return -1;
        busy++;
    }
    while (busy--) {
        if (finish_helper(&pool[oldest], total) != 0)
            return -1;
        oldest = (oldest + 1) % PARALLEL;
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc == 5 && strcmp(argv[1], "--part") == 0)
        return run_helper(atoi(argv[2]), atoi(argv[3]), atoi(argv[4]));
    struct summary total = {0};
    if (run_all(&total) != 0) {
        fprintf(stderr, "a helper failed\n");
        return 1;
    }
    printf("accounts=%d pages=%d credit=%ld debit=%ld checksum=%08x\n", NACCOUNTS, total.pages,
           total.credit, total.debit, total.checksum);
    return 0;
}
