# Blood friction (pkg/record)

Blood 0.0.25.

1. **`std.sys.Fs.read_regular_bounded` refuses every sysfs file under a small bound.** sysfs gives each file a
   size of one page, so `std.sys.Fs.read_regular_bounded("/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq", 64u64)`
   fails although the file holds 8 bytes. With `?? std.bytes.Bytes.new()` it read as an empty file, and the sampler
   silently fell back. The bound is 4096 here.
