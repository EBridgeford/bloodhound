# Blood friction: bh_dwarf

Blood version: 0.0.23.

## `mut` parameters must be places

Passing an rvalue to a `mut` parameter is refused. Bind the value to a local first:

```
let c = cur(d, 0u64, d.len())?
assert uleb(d, mut c)? == 624485u64      // c is a place: fine
```

## `?` needs a failable callee

`?` is refused on a call that does not declare `fails`. Either give the callee `fails { E }` or
use `??` to supply a default.

## Moved parameters

A parameter that is moved out of must be declared `move`. Otherwise the checker refuses:

```
pub fn sections(info: Vec<u8>) -> DwarfSections { DwarfSections { info: info, ... } }
// error: cannot move out of read parameter `info`
pub fn sections(move info: Vec<u8>) -> DwarfSections { ... }   // ok
```

## Interpolation of members

`$` interpolation in strings needs braces for member access: write `${l.function}`, not
`$l.function`.

## Test names

A test named the same as a function in the package clashes with it. Give tests descriptive names
that differ from every function.

## `view_of` is not on `str`

There is no `view_of` on `str`. Use `std.bytes.of_str(s)` to get the bytes.

## No comma-separated statements

A comma between statements is a syntax error. Put each statement on its own line.
