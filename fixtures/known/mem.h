/* Shared by the memory programs: regions whose faults are one for each 4 KB page whatever huge pages the machine
   uses, the resident set as the program sees it, and the truth line. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>
#include <sys/mman.h>
#include <sys/resource.h>

#define PAGE 4096L

static char *region(long pages) {
    char *p = mmap(0, pages * PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) exit(3);
    madvise(p, pages * PAGE, MADV_NOHUGEPAGE);
    return p;
}

__attribute__((unused)) static long resident(void) {
    char b[256];
    int fd = open("/proc/self/statm", O_RDONLY);
    long n = read(fd, b, sizeof b - 1);
    close(fd);
    if (n <= 0) return 0;
    b[n] = 0;
    char *s = strchr(b, ' ');
    return s ? atol(s + 1) * PAGE : 0;
}

__attribute__((unused)) static uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + t.tv_nsec;
}

__attribute__((unused)) static void pause_ms(long ms) {
    struct timespec t = {ms / 1000, ms % 1000 * 1000000};
    nanosleep(&t, 0);
}

static FILE *truth_file(void) {
    const char *p = getenv("KNOWN_TRUTH");
    FILE *f = p ? fopen(p, "a") : 0;
    return f ? f : stderr;
}
