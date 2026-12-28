# Agent-test programs

One directory per case, used by `scripts/agent-test` (see the README there). Each case has two builds, A and B.

- C: one source; B is compiled with `-DALT`.
- Rust: one crate; B is built with the cargo feature `alt`.
- Blood: two source trees, `a/` and `b/`.

Held-out cases, to be used once and not for tuning the tool or the skill: `accesslog`, `assembly`, `freight`, `payroll`, `telemetry`,
`thumbs`, `timetable`, `yields`.

A program may write a scratch file into its working directory and removes it before it ends.

`truth.json` is the known answer and is only for graders: never copy it next to a recording.
