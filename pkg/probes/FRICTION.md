# Blood friction: bh_probes

Blood 0.0.23. Items met while writing the probe sources (see also pkg/bpfc/FRICTION.md).

1. The helper service is an extern: `pub extern service Bpf` with `bpf_*` C names. Several Blood
   functions may share one C symbol; bpfc relies on that, since each call site becomes its own
   helper call (verified: the probes check and build with the shared names).
