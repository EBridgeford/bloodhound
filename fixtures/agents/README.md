# Agent-test programs

One directory per case, used by `scripts/agent-test` (see the README there). Each case has two builds, A and B.

- C: one source; B is compiled with `-DALT`.
- Rust: one crate; B is built with the cargo feature `alt`.
- Blood: two source trees, `a/` and `b/`.

`truth.json` is the known answer and is only for graders: never copy it next to a recording.
