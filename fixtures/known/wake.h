// Truth about who ended each wait, for wakers.c and contend.c.
//
// A record is one blocking call. The waiter fills in when it called and when the call returned, and publishes the
// record; the waker waits until the kernel shows the waiter asleep in that call (/proc/PID/task/TID: state S, the
// system call and its first argument), then makes the call that ends it, between two clock reads. So the waiter is
// asleep on the word named before the waker acts, and the waker is the only thread that acts.
#ifndef WAKE_H
#define WAKE_H
#include "known.h"
#include <errno.h>
#include <linux/futex.h>
#include <stdatomic.h>
#include <sys/mman.h>
#include <sys/prctl.h>

// The object a wait is on, for the name of its lock. A null `sym`: memory with no name. No `base`: not graded.
struct obj { const char *sym; const void *base; size_t size; };

struct rec {
    const char *phase, *how, *fn, *sym;
    int pid, tid, waker;
    uint64_t from, to, wfrom, wto, addr;
    const void *base;
    size_t size;
};

#define MAX_RECS 48000
// in memory shared with forked children, so that one process prints every record
struct shared { _Atomic int nrec; struct rec rec[MAX_RECS]; };
static struct shared *sh;

static void die(const char *what) {
    fprintf(stderr, "wake: %s (errno %d)\n", what, errno);
    exit(1);
}
static void wake_init(void) {
    sh = mmap(0, sizeof *sh, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    if (sh == MAP_FAILED) die("mmap");
    // lets a child read its parent's /proc/PID/task/TID/syscall under Yama; no one attaches
    prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0);
}
INLINE void nap_us(long us) {
    struct timespec t = {us / 1000000, (us % 1000000) * 1000};
    nanosleep(&t, 0);
}
#define UNTIL(c) do { for (int n_ = 0; !(c); n_++) { if (n_ > 100000) die("waited too long: " #c); nap_us(100); } } while (0)

static struct rec *expect(const char *phase, const char *how, struct obj o) {
    int i = atomic_fetch_add(&sh->nrec, 1);
    if (i >= MAX_RECS) die("too many records");
    struct rec *r = &sh->rec[i];
    *r = (struct rec){.phase = phase, .how = how, .sym = o.sym, .base = o.base, .size = o.size,
                      .pid = getpid(), .tid = tid()};
    return r;
}

typedef _Atomic(struct rec *) mailbox;
INLINE void post(mailbox *m, struct rec *r) { atomic_store(m, r); }
static struct rec *fetch(mailbox *m) {
    struct rec *r;
    UNTIL((r = atomic_exchange(m, 0)) != 0);
    return r;
}

static int read_text(const char *path, char *buf, int cap) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    ssize_t n = read(fd, buf, (size_t)cap - 1);
    close(fd);
    buf[n > 0 ? n : 0] = 0;
    return n > 0;
}
// Until the thread is asleep in system call `nr`; returns the call's first argument. A thread stopped by a tracer
// is in state t, not S.
static uint64_t wait_asleep(int pid, int t, long nr) {
    char path[64], buf[512];
    for (int n = 0; n < 50000; n++, nap_us(100)) {
        snprintf(path, sizeof path, "/proc/%d/task/%d/stat", pid, t);
        if (!read_text(path, buf, sizeof buf)) continue;
        char *p = strrchr(buf, ')');
        if (!p || p[2] != 'S') continue;
        snprintf(path, sizeof path, "/proc/%d/task/%d/syscall", pid, t);
        if (!read_text(path, buf, sizeof buf)) continue;
        char *end;
        long got = strtol(buf, &end, 10);
        if (end != buf && got == nr) return strtoull(end, 0, 16);
    }
    die("the waiter never slept in the call expected");
    return 0;
}
// The waiter of `r` is asleep: notes the word, and for a futex checks that it is in the object meant.
static void asleep(struct rec *r, long nr) {
    uint64_t a = wait_asleep(r->pid, r->tid, nr);
    if (nr != SYS_futex) return;
    r->addr = a;
    if (r->base && (a < (uint64_t)r->base || a >= (uint64_t)r->base + r->size)) die("asleep on another word");
}
// Just before the call that ends the wait; `woke` just after it.
INLINE void waking(struct rec *r, const char *fn) {
    r->waker = tid();
    r->fn = fn;
    r->wfrom = mono();
}
INLINE void woke(struct rec *r) { r->wto = mono(); }

static void truth_waits(void) {
    int n = atomic_load(&sh->nrec);
    truth_add(",\"waits\":[");
    for (int i = 0; i < n; i++) {
        struct rec *r = &sh->rec[i];
        truth_add("%s{\"phase\":\"%s\",\"pid\":%d,\"tid\":%d,\"how\":\"%s\",\"from\":%lu,\"to\":%lu,\"waker\":%d,"
                  "\"wfrom\":%lu,\"wto\":%lu,\"addr\":%lu",
                  i ? "," : "", r->phase, r->pid, r->tid, r->how, r->from, r->to, r->waker, r->wfrom,
                  // a thread or process that ends as its way of waking acts until the wait is over
                  r->waker && !r->wto ? r->to : r->wto, r->addr);
        if (r->fn) truth_add(",\"fn\":\"%s\"", r->fn);
        if (r->base && r->addr) {
            if (r->sym) truth_add(",\"name\":[\"%s\",%lu]", r->sym, r->addr - (uint64_t)r->base);
            else truth_add(",\"name\":null");
        }
        truth_add("}");
    }
    truth_add("]");
}
#endif
