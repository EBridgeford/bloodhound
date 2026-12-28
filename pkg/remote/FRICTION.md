# FRICTION: bh_remote (Blood 0.0.25)

- **No thread CPU clock in std.** `std.perf.now_ns()` is the monotonic clock; nothing gives
  `CLOCK_THREAD_CPUTIME_ID` (`blood map --sig std/perf.blood`), and `std.os.Libc` has no `clock_gettime`.
  The checker reads `/proc/thread-self/schedstat` around a batch of reads instead, which is too coarse to time
  one read.
