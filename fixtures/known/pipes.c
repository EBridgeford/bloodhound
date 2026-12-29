// A parent that waits for its children as a compiler's driver does: the read ends of their output pipes in an epoll
// set, rounds of at most 10 ms, wait4(WNOHANG) after each. Every round of a wait is written to KNOWN_TRUTH: when,
// and the children whose pipes it found closed (0 for a pipe that its child closed itself and lived on).
#define _GNU_SOURCE
#include <sys/epoll.h>
#include <sys/wait.h>
#include "known.h"

enum kind { PLAIN, SHELL, EARLY, CLOSES, GRAND, UNTIL, TALK };
static const char *names[] = {"plain", "shell", "early", "closes", "grand", "until", "talk"};

struct child {
    pid_t pid, ender;      // whose end closes its pipes, 0 when nobody's does
    int fd[2];             // read ends, -1 once closed
};

static FILE *out;

static void nap(int ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000L};
    while (nanosleep(&t, &t)) {}
}

// what a child does once it has been exec'd
static int act(enum kind kind, int ms, uint64_t at) {
    if (kind == EARLY) (void)!write(1, "early\n", 6);
    if (kind == GRAND) {
        if (fork() == 0) {
            nap(2 * ms);
            _exit(0);
        }
    }
    if (kind == UNTIL || kind == TALK) {
        struct timespec t = {at / 1000000000ull, at % 1000000000ull};
        clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &t, 0);
        if (kind == TALK) {
            (void)!write(1, "talk\n", 5);
            nap(ms);
        }
        return 0;
    }
    nap(ms);
    if (kind == CLOSES) {
        close(1);
        close(2);
        nap(ms);
    }
    return 0;
}

static struct child spawn(enum kind kind, int ms, uint64_t at) {
    int o[2], e[2];
    if (pipe2(o, O_CLOEXEC) || pipe2(e, O_CLOEXEC)) exit(1);
    char a[3][32];
    snprintf(a[0], sizeof a[0], "%d", ms);
    snprintf(a[1], sizeof a[1], "%llu", (unsigned long long)at);
    snprintf(a[2], sizeof a[2], "sleep %d.%03d; true", ms / 1000, ms % 1000);
    pid_t pid = fork();
    if (pid == 0) {
        dup2(o[1], 1);
        dup2(e[1], 2);
        if (kind == SHELL) execl("/bin/sh", "sh", "-c", a[2], (char *)0);
        else execl("/proc/self/exe", "pipes", names[kind], a[0], a[1], (char *)0);
        _exit(127);
    }
    close(o[1]);
    close(e[1]);
    fcntl(o[0], F_SETFL, O_NONBLOCK);
    fcntl(e[0], F_SETFL, O_NONBLOCK);
    return (struct child){pid, kind == CLOSES || kind == GRAND ? 0 : pid, {o[0], e[0]}};
}

// Wait in rounds until every child's pipes gave EOF.
static void drain(const char *phase, int ep, struct child *c, int n) {
    int open = 2 * n;
    while (open > 0) {
        struct epoll_event ev[32];
        struct timespec round = {0, 10000000};
        uint64_t t0 = mono();
        int k = epoll_pwait2(ep, ev, 32, &round, 0);
        uint64_t t1 = mono();
        pid_t enders[32];
        int ne = 0, data = 0;
        for (int i = 0; i < k; i++) {
            struct child *x = &c[ev[i].data.u64 / 2];
            int s = ev[i].data.u64 % 2;
            char buf[256];
            ssize_t got;
            while ((got = read(x->fd[s], buf, sizeof buf)) > 0) data = 1;
            if (got != 0) continue;
            enders[ne++] = x->ender;
            epoll_ctl(ep, EPOLL_CTL_DEL, x->fd[s], 0);
            close(x->fd[s]);
            x->fd[s] = -1;
            open--;
        }
        fprintf(out, "{\"phase\":\"%s\",\"tid\":%d,\"from\":%llu,\"to\":%llu,\"data\":%d,\"enders\":[", phase, tid(),
                (unsigned long long)t0, (unsigned long long)t1, data);
        for (int i = 0; i < ne; i++) fprintf(out, "%s%d", i ? "," : "", enders[i]);
        fprintf(out, "]}\n");
        for (int i = 0; i < n; i++) waitpid(c[i].pid, 0, WNOHANG);
    }
}

static void phase(const char *name, int n, const enum kind *kinds, const int *ms, int each_alone) {
    struct child c[16];
    uint64_t at = mono() + (uint64_t)ms[0] * 1000000ull;
    for (int done = 0; done < n; done += each_alone ? 1 : n) {
        int m = each_alone ? 1 : n;
        int ep = epoll_create1(EPOLL_CLOEXEC);
        for (int i = 0; i < m; i++) {
            c[i] = spawn(kinds[done + i], ms[done + i], at);
            for (int s = 0; s < 2; s++) {
                struct epoll_event ev = {EPOLLIN, {.u64 = 2 * i + s}};
                if (epoll_ctl(ep, EPOLL_CTL_ADD, c[i].fd[s], &ev)) exit(1);
            }
        }
        drain(name, ep, c, m);
        close(ep);
        for (int i = 0; i < m; i++) waitpid(c[i].pid, 0, 0);
    }
}

// The case in which the wrong child can be named: one child says something and lives on, and another ends right after,
// so the data ended the wait and the end lies near it. A round that the data ended has no ender.
static void talk(void) {
    for (int r = 0; r < 8; r++) {
        uint64_t at = mono() + 60000000ull;
        struct child c[2] = {spawn(TALK, 40, at), spawn(UNTIL, 0, at + 100000)};
        int ep = epoll_create1(EPOLL_CLOEXEC);
        for (int i = 0; i < 4; i++) {
            struct epoll_event ev = {EPOLLIN, {.u64 = i}};
            if (epoll_ctl(ep, EPOLL_CTL_ADD, c[i / 2].fd[i % 2], &ev)) exit(1);
        }
        drain("talk", ep, c, 2);
        close(ep);
        for (int i = 0; i < 2; i++) waitpid(c[i].pid, 0, 0);
    }
}

int main(int argc, char **argv) {
    for (int k = 0; argc == 4 && k < 7; k++)
        if (!strcmp(argv[1], names[k])) return act(k, atoi(argv[2]), strtoull(argv[3], 0, 10));
    int rounds = argc > 1 ? atoi(argv[1]) : 1;
    const char *path = getenv("KNOWN_TRUTH");
    out = path ? fopen(path, "a") : stderr;
    setvbuf(out, 0, _IOFBF, 1 << 16);
    fcntl(fileno(out), F_SETFD, FD_CLOEXEC);
#define P(...) do { fflush(out); __VA_ARGS__; } while (0)
    for (int r = 0; r < rounds; r++) {
        P(phase("seq", 4, (enum kind[]){PLAIN, SHELL, PLAIN, SHELL}, (int[]){120, 80, 60, 160}, 1));
        P(phase("jobs", 6, (enum kind[]){PLAIN, SHELL, PLAIN, SHELL, PLAIN, PLAIN}, (int[]){60, 90, 140, 200, 250, 40}, 0));
        P(phase("same", 2, (enum kind[]){UNTIL, UNTIL}, (int[]){80, 80}, 0));
        P(phase("early", 2, (enum kind[]){EARLY, EARLY}, (int[]){100, 160}, 0));
        P(phase("closes", 2, (enum kind[]){CLOSES, PLAIN}, (int[]){50, 150}, 0));
        P(phase("grand", 2, (enum kind[]){GRAND, PLAIN}, (int[]){60, 180}, 0));
        P(phase("short", 4, (enum kind[]){PLAIN, PLAIN, PLAIN, PLAIN}, (int[]){0, 1, 2, 3}, 1));
        P(talk());
    }
    fclose(out);
    puts("pipes done");
    return 0;
}
