/* Fixture for the LLVM oracle in scripts/test.d/elf.sh: a static function, an alias pair (two symbols
   at one address), a data table and enough symbols to exercise sorting and lookup. */
#include <stdio.h>

static int twice(int x) { return x * 2; }

__attribute__((noinline)) int add(int a, int b) { return a + b + twice(a); }

__attribute__((noinline)) int mul(int a, int b) { return a * b; }

__attribute__((noinline, alias("mul"))) int mul_alias(int a, int b);

static int table[64];

int fill(int n) {
    for (int i = 0; i < n && i < 64; i++) table[i] = mul(i, i) + add(i, n);
    return table[n % 64];
}

int main(int argc, char **argv) {
    printf("%d %d\n", fill(argc), mul_alias(argc, 3));
    return argv[0][0] == 0;
}
