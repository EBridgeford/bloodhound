// Built twice, with -DNAME=lib_one and -DNAME=lib_two -DPAD: the same shape, different code.
volatile int sink;
#ifdef PAD
__attribute__((noinline)) void padding(void) { for (int i = 0; i < 10; i++) sink += i * 7; }
#endif
__attribute__((noinline)) static void inner(void (*wait)(int), int ms) { wait(ms); sink++; }
void NAME(void (*wait)(int), int ms) { inner(wait, ms); sink++; }
