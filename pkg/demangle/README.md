# bh_demangle

Pure-Blood symbol demangler for bloodhound: Rust legacy, Rust v0, Blood (`blood$…`), Itanium C++ (a subset),
plain C names and a language guess. No dependencies beyond `bh_model` (for `Lang`).

## API

```blood
pub struct Demangled { name: str, lang: bh_model.Lang, hash: str }   // Show, Eq
pub fn demangle(sym: str) -> Demangled      // never fails
pub fn language_of(sym: str) -> bh_model.Lang   // prefixes and a structure walk; no printing
```

- `name` is the readable name without the hash. Rust legacy and v0 names are printed the way rustc-demangle's
  `{:#}` form prints them (no crate disambiguators, no constant type suffixes).
- `hash` is the hash as the symbol spells it: `h` plus hex digits for Rust legacy (e.g. `h05af221e174051e9`), 32
  hex digits for Blood, `""` otherwise.
- A symbol that does not decode comes back **raw**: `name` is the input, and `lang` says which scheme it was tried
  as. Nothing traps on bad input.
- A `.llvm.HEX` suffix (LLVM ThinLTO) is cut before decoding. A dotted suffix that is not one of those is kept
  in `name` (`_ZN3fooE` with suffix `.0` gives `foo.0`).

## Identity (identity.blood)

The cross-build identity that `bloodhound diff` joins on, stored as the functions table's `key`.

```blood
pub fn strip_clone_suffixes(sym: str) -> str   // .llvm.HEX, .cold, .cold.N, .part.N off the raw symbol, repeated
pub fn stable_name(sym: str) -> str           // demangle(strip_clone_suffixes(sym)).name: no legacy hash, no v0 disambiguator
pub fn module_base(path: str) -> str          // out/fixtures/rfx -> rfx
pub fn function_key(module: str, sym: str, fallback: str) -> str   // "rfx!rfx::hot_spin"
```

- The clone suffixes are cut from the raw symbol, before demangling: they sit after the mangled name, and a Blood
  function named `cold` (`blood$…$<hash>`) keeps its name because its symbol ends in the hash.
- `fallback` (the demangled name) keys a frame that has no symbol.
- Left out of the key: the legacy hash, the v0 disambiguator, the module's path and build-id, and Blood's `$<32 hex>`
  (stable across edits to other functions and to the function's own body, but it moves with the declaration; see
  `docs/tables.md`). The tests (`identity_tests.blood`) use real symbols from the identity builds.

## Languages

| Input | `lang` | `name` |
|---|---|---|
| `_ZN…17h<16 hex>E` (also `ZN…`, `__ZN…`) | Rust | the path with `::` and escapes decoded, hash removed |
| `_R…` / `__R…` followed by an uppercase letter | Rust | v0 printed path, see below; malformed: raw |
| `blood$…$<hash>` | Blood | the Blood path, see below |
| other `_Z…` / `__Z…` | Cpp | Itanium subset; anything else: raw |
| C identifier (`[A-Za-z_][A-Za-z0-9_]*`) | C | the input |
| anything else (`.fn_…`, spaces, empty) | Unknown | the input |

`language_of` on a legacy name runs only the structural walk (the length-prefixed elements, the `E` and a
symbol-like suffix), so it agrees with `demangle` without printing.

## Rust legacy

Elements are `<len><ident>`, joined with `::`. Inside an element: `..` is `::`, a single `.` stays, and
`$` escapes are `$SP$` @, `$BP$` \*, `$RF$` &, `$LT$` <, `$GT$` >, `$LP$` (, `$RP$` ), `$C$` `,`, and
`$uXX$` (lowercase hex, a scalar value that is not a control character). A leading `_$` (an identifier that
starts with an escape) loses its `_`. Rules as in rustc-demangle's `legacy.rs`; its `elements` count and
hash rule (last element, `h` and hex digits, any length) are kept.

```
_ZN4core3fmt5write17h…E                                     core::fmt::write                       hash h…
_ZN59_$LT$alloc..vec..Vec$LT$T$GT$$u20$as$u20$core..ops..drop..Drop$GT$4drop17h…E
                                                            <alloc::vec::Vec<T> as core::ops::drop::Drop>::drop
_ZN28_$u7b$$u7b$closure$u7d$$u7d$17h…E                     {{closure}}
```

## Rust v0

A port of rustc-demangle's `v0.rs` printer, kept to its `{:#}` form. It reads the symbol and prints as it goes:
paths (`C` crate roots, `N` nested with namespaces `{closure#N}` and `{shim:…}`, `M`/`X`/`Y` inherent and
trait impls as `<T as Trait>`, `I` generic args with `::<…>` in value position); types (basic tags, references,
pointers, arrays, slices, tuples, `fn` pointers with `extern` ABIs, `dyn Trait<Assoc = T> + …`, patterns
`u32 is 1..=9`); const generics (integers in hex with signs, `bool`, `char`, string and reference constants,
arrays, tuples, ADT values); lifetimes (`'a`, `for<…>` binders); `B` backrefs (an offset into the same
symbol, printed in place; depth and output bounded); punycode identifiers (`u…_…`, RFC 3492, see
`punycode.blood`); instantiating-crate paths and `.suffix` tails. Disambiguators are dropped, except the number
of a closure or shim, which is printed as rustc-demangle does.

Limits (each makes the symbol raw): nesting depth 500 (`MAX_DEPTH`), output 1 MiB (`MAX_OUT`), 4M steps
(`MAX_STEPS`), any base-62 number that overflows 64 bits.

## Blood

Blood's symbols are `blood$<path>$<hash>` (checked against `blood build --emit ir` of `pkg/demangle_fixture`):

```
blood$bh_demangle_fixture_bh_demangle_fixture.main$497840adef009be21d50e6c0ba16a7fd
        -> bh_demangle_fixture.main                 hash 497840adef009be21d50e6c0ba16a7fd
blood$spike_spike.prog$11263f65dbe7f184fe1b773af4b49523   -> spike.prog
blood$bh_demangle_fixture_bh_demangle_fixture.fx.Pt.sum$2776b17225ef918a5eb989e3e46480c7
        -> bh_demangle_fixture.fx.Pt.sum             (a method: Type.method)
blood$bh_demangle_fixture_bh_demangle_fixture.fx.id_ed59d0a9ce7f23c910$252cb3e9115704cd89be5ce3ce1c4a21
        -> bh_demangle_fixture.fx.id_ed59d0a9ce7f23c910   (a generic instance)
blood$bh_demangle_fixture_bh_demangle_fixture.fx.apply_7b87cbe322e42dc$c09894fb58daee940a5542acd975b023
        -> bh_demangle_fixture.fx.apply_7b87cbe322e42dc   (a closure inside apply)
blood$std.rt.block_release$272b73143a65bcea7dc77b48e2f66788
        -> std.rt.block_release                     (std has no package prefix)
blood$std.rt.guard_ensure_2dc42bf3a5d6befbe3e0ab22a588effe55b9a8bc5d7d$f5a7760a9a5638523f0c7c022dc2e4e5
        -> std.rt.guard_ensure_2dc42bf3a5d6befbe3e0ab22a588effe55b9a8bc5d7d
```

- The path repeats the package name in front (`pkg_pkg.rest`); the prefix is dropped, so `spike_spike.prog` is
  `spike.prog`. Names without that repetition (std) are kept as they are.
- A `_<hex>` key on the last component is what the compiler adds to generic instances and closures. It is not
  decoded, so it stays in `name`: the key is not a readable name, and the readable part is the path before it.
- The hash is the text after the last `$`, and must be hex digits.
- Runtime helpers `__blood_*` and `@blood_*` are plain C names (`C`). Compiler-local `.fn_<hash>` labels are
  `Unknown`, raw.

## Itanium C++ (subset)

Decoded: nested names (`N…E`, with `const`/`volatile`), unscoped and `St`-prefixed names, source names, anonymous
namespaces, constructors and destructors, operators (`operator new`, `operator<=>`, …), template arguments with
literals, builtin types, class types, pointers, references, `const`/`volatile`, arrays, substitutions (`S_`,
`S0_`, `Sa`, `Sb`, `Ss`, `Si`, `So`, `Sd`), and a function's parameters (`v` is `()`), with a template
function's return type first. Example: `_ZNSt6vectorIiSaIiEE9push_backERKi` gives
`std::vector<int, std::allocator<int> >::push_back(int const&)`.

Not decoded (raw, `lang` Cpp): function types `F…E`, lambdas and unnamed types, local names `Z…E`, special names
(vtables, guards, thunks, `TV`/`TI`/`GV`), template parameters `T_` (they need the outer arguments),
expressions and decltype, ref-qualifiers, and `.cold`/`.isra` clone suffixes.

## Testing

- `pkg/demangle/demangle_tests.blood`: rustc-demangle's v0 expectations, its legacy and dollar cases, the Blood
  names above, Itanium, C, language guesses, and a no-trap test over pseudo-random grammar strings.
- `scripts/test.d/demangle.sh` (run by `just test-scripts`): demangles real symbols (the v0 and legacy probes in
  `pkg/demangle_fixture/rust`, `librustc_driver`, and the std rlib) through `pkg/demangle_tool`. It compares
  against rustc-demangle 0.1.28 (the reference for both Rust schemes) and llvm-cxxfilt, and fails below 99.5%.
  It also times 100k symbols through the release build.

## Limits

- Only the subset above; everything else is raw, never a wrong guess (within the Rust schemes, the output is
  rustc-demangle's). The Itanium subset is not checked against an oracle beyond the unit tests.
- Legacy and v0 must be ASCII before the escapes; non-ASCII input is raw.
- A punycode identifier longer than 128 characters, or one that fails to decode, prints as `punycode{…}` (not
  raw), as rustc-demangle does.
- Strings are `str`; output is UTF-8 by construction.

## Re-check: callee names across a caller change (self-optimization item 2)

Two bfx builds, `--release --symbols`, that differ only in their callers: `mixed` passes `buffered_writes(20000001)`
instead of `20000000`, and `DEFAULT_HOT` is 121 instead of 120. The binaries differ. Each has 913 `blood$...` function
symbols, and the same 913 exact names: `blood$bfx_bfx.buffered_writes_05f19218...$78f325...`, `...small_writes_f7a9...$f827...`,
`...hot_spin$11b608...`. Nothing was lost, with or without the trailing `$<32 hex>`. Under `bloodhound top` the
readable name keeps the `_<40 hex>` after the function name (`bfx.buffered_writes_05f19218...`), and that is the name
`functions.key` is built from, so `diff` joins it unchanged.

Result: a callee's name keeps its suffix when its callers change. The suffix moves only with the function's own
declaration (docs/tables.md, the functions key), as the key's design already says. No key change was needed, so item 2
is closed. A rename or signature change still breaks the join; that is the same as any rename.