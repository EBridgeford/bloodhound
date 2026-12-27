
# Blood friction (model)

Blood 0.0.23. Each entry is a compiler refusal that cost a rewrite (messages quoted from `blood check`).

1. `byte_at` is not in scope in a package that does not define it (`bh_demangle` and `bh_dwarf` each define their own).
   Writing `byte_at(s, i)` in bh_model is refused: `unbound_name: byte_at is not bound`. Fix: the string method
   `s.byte(i)` (a u8), widened with `.to_u64()`. Found in `stackhash.blood` (`hash_str`).
