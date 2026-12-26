// bh_sys: the flat C surface bloodhound needs that Blood's extern service cannot express directly:
// raw syscalls (perf_event_open, bpf), mmap'd ring buffers read with the kernel's memory ordering,
// a child held before execve so events can be attached first, and wait4 with rusage.
// Conventions: every pointer crosses as uint64_t (0 = NULL); buffers cross as (ptr, len); results
// are >= 0 on success and -errno on failure. Nothing here allocates. The one piece of state is the signal forwarder's target pid (bh_forward_signals),
// the only static in this file.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/perf_event.h>
#include <poll.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int64_t neg_errno(void) { return -(int64_t)errno; }

int64_t bh_perf_event_open(const uint8_t *attr, size_t attr_len, int32_t pid, int32_t cpu,
                           int32_t group_fd, uint64_t flags) {
    struct perf_event_attr a;
    memset(&a, 0, sizeof a);
    if (attr_len > sizeof a) return -EINVAL;
    memcpy(&a, attr, attr_len);
    a.size = (uint32_t)sizeof a;
    long fd = syscall(SYS_perf_event_open, &a, (pid_t)pid, cpu, group_fd, (unsigned long)flags);
    return fd < 0 ? neg_errno() : (int64_t)fd;
}

// bpf(cmd, attr, size). attr is read and written (the kernel fills out-fields such as prog ids).
int64_t bh_bpf(int32_t cmd, uint8_t *attr, size_t attr_len) {
    long r = syscall(SYS_bpf, cmd, attr, (unsigned int)attr_len);
    return r < 0 ? neg_errno() : (int64_t)r;
}

int64_t bh_ioctl(int32_t fd, uint64_t req, uint64_t arg) {
    int r = ioctl(fd, (unsigned long)req, (unsigned long)arg);
    return r < 0 ? neg_errno() : (int64_t)r;
}

int64_t bh_close(int32_t fd) { return close(fd) < 0 ? neg_errno() : 0; }

int64_t bh_read(int32_t fd, uint8_t *buf, size_t len) {
    ssize_t n = read(fd, buf, len);
    return n < 0 ? neg_errno() : (int64_t)n;
}

// mmap of a perf or BPF fd. Returns the address, or -errno (addresses never have the top bit set).
int64_t bh_mmap(int32_t fd, uint64_t len, int32_t prot, int32_t flags, uint64_t off) {
    void *p = mmap(NULL, (size_t)len, prot, flags, fd, (off_t)off);
    return p == MAP_FAILED ? neg_errno() : (int64_t)(uintptr_t)p;
}

int64_t bh_munmap(uint64_t addr, uint64_t len) {
    return munmap((void *)(uintptr_t)addr, (size_t)len) < 0 ? neg_errno() : 0;
}

// Copies len bytes from addr (memory this process mapped) into out.
int64_t bh_peek(uint64_t addr, uint8_t *out, size_t len) {
    memcpy(out, (const void *)(uintptr_t)addr, len);
    return (int64_t)len;
}

// Drains a perf_event mmap ring (one metadata page, then data_size bytes of data) into out.
// Copies whole records only, as many as fit, oldest first; advances data_tail with release
// ordering so the kernel may reuse the space. Returns the bytes copied (0: empty).
int64_t bh_perf_ring_drain(uint64_t base, uint8_t *out, size_t cap) {
    struct perf_event_mmap_page *m = (struct perf_event_mmap_page *)(uintptr_t)base;
    const uint8_t *data = (const uint8_t *)(uintptr_t)(base + m->data_offset);
    uint64_t size = m->data_size;
    uint64_t head = __atomic_load_n(&m->data_head, __ATOMIC_ACQUIRE);
    uint64_t tail = m->data_tail;
    size_t n = 0;
    while (tail < head) {
        struct perf_event_header h;
        uint64_t at = tail % size;
        for (size_t i = 0; i < sizeof h; i++) ((uint8_t *)&h)[i] = data[(at + i) % size];
        if (h.size < sizeof h || h.size > head - tail) break;
        if (n + h.size > cap) break;
        for (size_t i = 0; i < h.size; i++) out[n + i] = data[(at + i) % size];
        n += h.size;
        tail += h.size;
    }
    __atomic_store_n(&m->data_tail, tail, __ATOMIC_RELEASE);
    return (int64_t)n;
}

// Drains a BPF_MAP_TYPE_RINGBUF mapped at cons (consumer page, read-write) and prod (producer page
// followed by the data area mapped twice, read-only). Each record is copied out as
// [u32 len][len bytes], padded to 8. Discarded records are skipped. Returns bytes written.
int64_t bh_bpf_ring_drain(uint64_t cons, uint64_t prod, uint64_t data_size, uint8_t *out, size_t cap) {
    uint64_t *consumer = (uint64_t *)(uintptr_t)cons;
    uint64_t *producer = (uint64_t *)(uintptr_t)prod;
    const uint8_t *data = (const uint8_t *)(uintptr_t)(prod + (uint64_t)sysconf(_SC_PAGESIZE));
    uint64_t c = __atomic_load_n(consumer, __ATOMIC_ACQUIRE);
    uint64_t p = __atomic_load_n(producer, __ATOMIC_ACQUIRE);
    size_t n = 0;
    while (c < p) {
        const uint32_t *hdr = (const uint32_t *)(data + (c & (data_size - 1)));
        uint32_t len = __atomic_load_n(hdr, __ATOMIC_ACQUIRE);
        if (len & (1u << 31)) break; // BPF_RINGBUF_BUSY_BIT: still being written
        uint32_t body = len & ~(3u << 30);
        uint64_t rec = ((uint64_t)body + 8 + 7) & ~7ull;
        if (!(len & (1u << 30))) { // not BPF_RINGBUF_DISCARD_BIT
            size_t need = (4 + body + 7) & ~(size_t)7;
            if (n + need > cap) break;
            memcpy(out + n, &body, 4);
            memcpy(out + n + 4, (const uint8_t *)hdr + 8, body);
            memset(out + n + 4 + body, 0, need - 4 - body);
            n += need;
        }
        c += rec;
        __atomic_store_n(consumer, c, __ATOMIC_RELEASE);
    }
    return (int64_t)n;
}

// Starts argv (NUL-separated strings in a flat buffer) as a child that is held before execve:
// it blocks reading a pipe until bh_release(gate) is called, so perf/BPF can be attached to its
// pid first and see the exec and everything after. Writes the gate fd to *gate_out (an int32).
// Returns the child's pid, or -errno.
int64_t bh_spawn_held(const uint8_t *argv_flat, size_t len, uint8_t *gate_out) {
    char *argv[256];
    char buf[65536];
    if (len == 0 || len >= sizeof buf) return -E2BIG;
    memcpy(buf, argv_flat, len);
    buf[len] = 0;
    size_t argc = 0;
    for (size_t i = 0; i < len && argc < 255;) {
        argv[argc++] = &buf[i];
        while (i < len && buf[i]) i++;
        i++;
    }
    argv[argc] = NULL;
    int pipefd[2];
    if (pipe2(pipefd, O_CLOEXEC) < 0) return neg_errno();
    pid_t pid = fork();
    if (pid < 0) {
        int e = errno;
        close(pipefd[0]);
        close(pipefd[1]);
        return -(int64_t)e;
    }
    if (pid == 0) {
        char c;
        close(pipefd[1]);
        while (read(pipefd[0], &c, 1) < 0 && errno == EINTR) {}
        execv(argv[0], argv); // argv[0] is a resolved path (bh_sys.resolve_exe): exactly one execve
        _exit(127);
    }
    close(pipefd[0]);
    int32_t g = pipefd[1];
    memcpy(gate_out, &g, 4);
    return pid;
}

// Lets a held child exec. Closing the write end makes its read return 0.
int64_t bh_release(int32_t gate) { return close(gate) < 0 ? neg_errno() : 0; }

// wait4 on pid. Fills out[0..10] (u64 each): exit code (or 128+signal), signalled (0/1),
// utime_ns, stime_ns, maxrss_kb, minflt, majflt, nvcsw, nivcsw, inblock+oublock.
// Returns pid, 0 if options has WNOHANG and it is still running, or -errno.
int64_t bh_wait(int32_t pid, int32_t options, uint8_t *out, size_t out_len) {
    int status = 0;
    struct rusage ru;
    memset(&ru, 0, sizeof ru);
    pid_t r;
    do { r = wait4(pid, &status, options, &ru); } while (r < 0 && errno == EINTR);
    if (r < 0) return neg_errno();
    if (r == 0) return 0;
    uint64_t v[10];
    v[0] = WIFEXITED(status) ? (uint64_t)WEXITSTATUS(status) : 128u + (uint64_t)WTERMSIG(status);
    v[1] = WIFSIGNALED(status) ? 1 : 0;
    v[2] = (uint64_t)ru.ru_utime.tv_sec * 1000000000ull + (uint64_t)ru.ru_utime.tv_usec * 1000ull;
    v[3] = (uint64_t)ru.ru_stime.tv_sec * 1000000000ull + (uint64_t)ru.ru_stime.tv_usec * 1000ull;
    v[4] = (uint64_t)ru.ru_maxrss;
    v[5] = (uint64_t)ru.ru_minflt;
    v[6] = (uint64_t)ru.ru_majflt;
    v[7] = (uint64_t)ru.ru_nvcsw;
    v[8] = (uint64_t)ru.ru_nivcsw;
    v[9] = (uint64_t)(ru.ru_inblock + ru.ru_oublock);
    size_t n = out_len < sizeof v ? out_len : sizeof v;
    memcpy(out, v, n);
    return r;
}

int64_t bh_kill(int32_t pid, int32_t sig) { return kill(pid, sig) < 0 ? neg_errno() : 0; }

// poll(2) over fds (int32 each, packed; fds_len is in bytes). revents (int16 each) are written to
// revents_out. Returns the number of ready fds, 0 on timeout or EINTR, or -errno.
int64_t bh_poll(const uint8_t *fds, size_t fds_len, int32_t timeout_ms, uint8_t *revents_out,
                size_t revents_len) {
    struct pollfd p[64];
    size_t nfds = fds_len / 4;
    if (revents_len < 2 * nfds) return -EINVAL;
    if (nfds > 64) return -EINVAL;
    for (size_t i = 0; i < nfds; i++) {
        int32_t fd;
        memcpy(&fd, fds + 4 * i, 4);
        p[i].fd = fd;
        p[i].events = POLLIN;
        p[i].revents = 0;
    }
    int r = poll(p, (nfds_t)nfds, timeout_ms);
    if (r < 0) return errno == EINTR ? 0 : neg_errno();
    for (size_t i = 0; i < nfds; i++) memcpy(revents_out + 2 * i, &p[i].revents, 2);
    return r;
}

// clock_gettime(clockid) in nanoseconds (CLOCK_MONOTONIC = 1 is what perf's use_clockid uses).
int64_t bh_clock_ns(int32_t clockid) {
    struct timespec ts;
    if (clock_gettime(clockid, &ts) < 0) return neg_errno();
    return (int64_t)ts.tv_sec * 1000000000ll + ts.tv_nsec;
}

// Signal forwarding. bh_fwd_pid is the target of the forwarder: 0 (none) or the held child's pid. It is
// written on the main thread and read by the handler; sig_atomic_t makes each access atomic with respect
// to signal delivery.
static volatile sig_atomic_t bh_fwd_pid = 0;

static void bh_forward_handler(int sig, siginfo_t *info, void *ctx) {
    (void)ctx;
    int saved = errno;
    pid_t target = (pid_t)bh_fwd_pid;
    // Rule: forward only a signal sent by a process (si_pid != 0). A signal from the kernel or the tty (si_pid
    // 0, e.g. ^C) already reached the target, which shares the foreground process group; forwarding it too
    // would deliver it twice.
    if (target > 0 && info->si_pid != 0) kill(target, sig);
    errno = saved;
}

// Forwards SIGINT, SIGQUIT, SIGTERM and SIGHUP (sent by a process) to pid. Call with 0 after the child is
// reaped, so a late signal cannot reach a recycled pid. A signal already ignored when this runs stays ignored
// (a parent that ignores SIGINT, e.g. a background job, keeps its intent), and the handlers use SA_RESTART.
// Caught signals reset to default on exec, so the target keeps the normal dispositions. Returns 0 or -errno.
int64_t bh_forward_signals(int32_t pid) {
    static const int sigs[] = {SIGINT, SIGQUIT, SIGTERM, SIGHUP};
    if (pid < 0) return -EINVAL;
    bh_fwd_pid = pid;
    if (pid == 0) return 0;
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = bh_forward_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESTART;
    sigemptyset(&sa.sa_mask);
    for (size_t i = 0; i < sizeof sigs / sizeof sigs[0]; i++) {
        struct sigaction cur;
        if (sigaction(sigs[i], NULL, &cur) < 0) return neg_errno();
        if (cur.sa_handler == SIG_IGN) continue;
        if (sigaction(sigs[i], &sa, NULL) < 0) return neg_errno();
    }
    return 0;
}

// getenv(name) copied into out: the value's length, -ENOENT when unset, -E2BIG when it does not fit.
int64_t bh_env_get(const uint8_t *name, size_t name_len, uint8_t *out, size_t cap) {
    char key[256];
    if (name_len == 0 || name_len >= sizeof key) return -EINVAL;
    memcpy(key, name, name_len);
    key[name_len] = 0;
    const char *v = getenv(key);
    if (!v) return -ENOENT;
    size_t n = strlen(v);
    if (n > cap) return -E2BIG;
    memcpy(out, v, n);
    return (int64_t)n;
}

// 1 when path (len bytes, no NUL) names a regular file this process may execute (access X_OK, the check
// execvp makes), else 0. This is the only file metadata resolve_exe needs.
int64_t bh_is_exec_file(const uint8_t *path, size_t len) {
    char buf[4096];
    struct stat st;
    if (len == 0 || len >= sizeof buf) return 0;
    memcpy(buf, path, len);
    buf[len] = 0;
    if (stat(buf, &st) < 0 || !S_ISREG(st.st_mode)) return 0;
    return access(buf, X_OK) == 0 ? 1 : 0;
}

// realpath(path) copied into out: the resolved length, or -errno (ENOENT, ENAMETOOLONG, ...). Symlinks and
// relative parts are resolved, so the result is the path /proc/PID/maps reports for the file.
int64_t bh_realpath(const uint8_t *path, size_t len, uint8_t *out, size_t cap) {
    char key[4096], buf[4096];
    if (len == 0 || len >= sizeof key) return -EINVAL;
    memcpy(key, path, len);
    key[len] = 0;
    if (!realpath(key, buf)) return neg_errno();
    size_t n = strlen(buf);
    if (n > cap) return -E2BIG;
    memcpy(out, buf, n);
    return (int64_t)n;
}

int64_t bh_getpid(void) { return (int64_t)getpid(); }
int64_t bh_page_size(void) { return (int64_t)sysconf(_SC_PAGESIZE); }
int64_t bh_ncpus(void) { return (int64_t)sysconf(_SC_NPROCESSORS_CONF); }
