// A program whose code changes between two reads:
//   change exec            blocks in before_exec, then executes itself and blocks in after_exec
//   change swap LIB1 LIB2  blocks inside LIB1, then unloads it, loads LIB2 (usually at the same place) and
//                          blocks inside that
#include <dlfcn.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define NOINL __attribute__((noinline, noclone))
#define AFTER __asm__ volatile("" ::: "memory")

static NOINL void before_exec(void) { usleep(600000); AFTER; }
static NOINL void after_exec(void) { pause(); AFTER; }

static void wait_ms(int ms) { poll(0, 0, ms); AFTER; }

static NOINL void in_lib(const char *path, const char *name, int ms) {
    void *h = dlopen(path, RTLD_NOW);
    if (!h) { fprintf(stderr, "%s\n", dlerror()); _exit(1); }
    void (*f)(void (*)(int), int) = (void (*)(void (*)(int), int))dlsym(h, name);
    f(wait_ms, ms);
    dlclose(h);
    AFTER;
}

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "exec")) {
        before_exec();
        execl("/proc/self/exe", argv[0], "after", (char *)0);
    }
    if (argc > 1 && !strcmp(argv[1], "after")) after_exec();
    if (argc > 3 && !strcmp(argv[1], "swap")) {
        in_lib(argv[2], "lib_one", 600);
        in_lib(argv[3], "lib_two", 100000);
    }
    return 1;
}
