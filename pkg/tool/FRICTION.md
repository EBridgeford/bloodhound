# Blood friction: bloodhound

Blood 0.0.25.

1. A generic failure set is not inferred from a closure that fails nothing. `blood check` refuses the call with
   `type_argument` ("this target takes 1 type argument, but 0 were written"). Workaround in tool_tests.blood: no
   closure helper; each test opens and closes its own temporary directory.

   ```blood
   fn twice<E>(body: u64 -> () fails E) fails E { body(1u64)?
       body(2u64)? }
   pub fn quiet() { twice { n => let _ = n } }
   ```

2. `std.test.fail_msg` returns `()`, so it cannot be the other arm of an expression that yields a value:
   `let n: u64 = try { parse()? } catch { _ => std.test.fail_msg("no number") }` is `type_mismatch`. Test helpers
   declare `fails` and use `?` instead.
