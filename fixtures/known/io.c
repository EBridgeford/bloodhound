// A known number of each system call: `io N`.
#include "known.h"
#include <sys/stat.h>

static int zero, null;
NOINLINE void do_reads(long n) { char b[16]; for (long i = 0; i < n; i++) if (read(zero, b, 16) != 16) exit(1); __asm__ volatile(""); }
NOINLINE void do_writes(long n) { for (long i = 0; i < n; i++) if (write(null, "12345678", 8) != 8) exit(1); __asm__ volatile(""); }
NOINLINE void do_opens(long n) {
    for (long i = 0; i < n; i++) { int fd = open("/dev/null", O_RDONLY); if (fd < 0) exit(1); close(fd); }
}
NOINLINE void do_stats(long n) { struct stat s; for (long i = 0; i < n; i++) if (stat("/dev/null", &s)) exit(1); __asm__ volatile(""); }
NOINLINE void do_getpids(long n) { for (long i = 0; i < n; i++) sink += syscall(SYS_getpid); }

// The kernel's own count, as of just before this read.
static int self_io(char *b, size_t cap) {
    int fd = open("/proc/self/io", O_RDONLY);
    if (fd < 0) return -1;
    ssize_t n = read(fd, b, cap - 1);
    close(fd);
    if (n < 0) return -1;
    b[n] = 0;
    return (int)n;
}

int main(int argc, char **argv) {
    truth_start = mono();
    long n = argc > 1 ? atol(argv[1]) : 100000;
    zero = open("/dev/zero", O_RDONLY);
    null = open("/dev/null", O_WRONLY);
    if (zero < 0 || null < 0) return 1;
    do_reads(n);
    do_writes(n);
    do_opens(n);
    do_stats(n);
    do_getpids(n);
    if (write(1, "io done\n", 8) != 8) return 1;
    char b[512];
    unsigned long rchar, wchar, syscr, syscw;
    int len = self_io(b, sizeof b);
    if (len < 0 || sscanf(b, "rchar: %lu wchar: %lu syscr: %lu syscw: %lu", &rchar, &wchar, &syscr, &syscw) != 4) return 1;
    truth_begin("io");
    truth_add(",\"n\":%ld,\"calls\":{\"read\":%ld,\"write\":%ld,\"openat\":%ld,\"stat\":%ld,\"getpid\":%ld}", n, n, n, n, n, n);
    // the counts above plus the read of /proc/self/io itself; the truth line's own write comes after
    truth_add(",\"syscr\":%lu,\"rchar\":%lu,\"syscw\":%lu,\"wchar\":%lu", syscr + 1, rchar + (unsigned long)len, syscw, wchar);
    truth_end();
    return 0;
}
