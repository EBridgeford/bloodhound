# bh_traceid friction (Blood 0.0.25)

1. **A package's own layer cannot use another package's extern service from `main` without an `ffi` entry.**
   `provide { Probe.Live, bh_sys.Raw, ... }`, where `Probe.Live` `needs { bh_sys.Raw }`, is rejected with
   `service_wiring: package does not declare capability .Ffi` until `package.blood` has
   `ffi: Ffi { symbols: ["syscall"] }`, though the package declares no extern service.
