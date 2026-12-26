/* A BPF object for the relocation oracle: the program refers to globals, which the loader resolves
   through R_BPF_64_64 entries in .relprog. */
int counters[8];
int limit;

__attribute__((section("classifier"), used)) int prog(void *ctx) {
    counters[1] += 1;
    return limit + counters[2];
}

char _license[] __attribute__((section("license"), used)) = "GPL";
