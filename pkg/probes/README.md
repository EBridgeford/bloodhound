# bh_probes

The first probes for bloodhound, written in Blood and compiled to BPF by bpfc (see pkg/bpfc/README.md).

- `syscalls.blood`: `bh_raw_tp__sys_enter` and `bh_raw_tp__sys_exit` count and time each syscall
  in the targeted processes (`targets`), into `stats` and the `events` ring buffer.
- `sched.blood`: `bh_raw_tp__sched_switch` measures off-CPU time into `offcpu`.
- `uprobe.blood`: `bh_uprobe__entry` and `bh_uretprobe__ret` time an instrumented function into `ustats`.
- `probes.manifest`: the programs and the map declarations (their layouts are in pkg/bpfc/README.md).
- `objects/`: the built objects (`NAME.o`) and listings (`NAME.lst`), committed. `pkg/probe_objects/`
  embeds them.

Rebuild with `out/bpfc build pkg/probes --out pkg/probes/objects --embed pkg/probe_objects/objects.blood`
after any change, or run `bash scripts/test.d/bpfc.sh` to check that they are current.
