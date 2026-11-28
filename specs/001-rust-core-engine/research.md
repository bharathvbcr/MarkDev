# Technical Research & Alternatives

## 1. Options Evaluated

- **Crate split versus one crate.** The umbrella `markdev` keeps `libmarkdev.a`, `core/include/markdev.h` and `core/target/` where they were while each module became a crate (`core/Cargo.toml` comments). The cost is that the umbrella must re-export under old paths (`core/src/lib.rs`).
- **Flat structs versus JSON across the FFI.** The editor path crosses on every keystroke and uses flat struct buffers; vault queries run on open or search and use JSON (`CLAUDE.md`, section "The vault index").
- **Shift-only incremental parsing versus block-slice reparse.** A block-slice design was dismantled by the property tests; only inert prose edits shift offsets and everything else reparses (`CLAUDE.md`, "Incremental parsing"; `core/tests/incremental.rs`).
- **Header constants.** Swift's ClangImporter accepts a literal, an identifier or one binary operation between two literals, so constants are written as `16 * 1_048_576` and held to that grammar by `core/tests/header_contract.rs`.
- **Scalar scanner on arm64.** `pulldown-cmark`'s `simd` feature selects an SSSE3 scanner at runtime on supported x86_64 only; the arm64 slice uses the scalar scanner (`docs/architecture.md`).

## 2. Benchmarks & Memory Impact

- The only committed timing gate in the core is `core/tests/performance.rs`: a release median under 16.6 ms for 10,000 lines, a loose debug ceiling, and a scaling-ratio test. `docs/performance.md` records 2.55 ms as a historical sample on one machine; this specification does not re-measure it and quotes it only as a sample.
- Incremental shift has no timing gate by design; it is gated on `Reparse::Shifted`.
- Memory is bounded by constants rather than measured: `MAX_DOCUMENT_BYTES`, `MAX_PARSE_EVENTS`, `MAX_STRUCTURAL_RECORDS`, `MAX_TOTAL_STRING_BYTES` in `core/crates/markdev-md/src/model.rs`, mirrored in the header as `MDMAX_*`.

## 3. Navigation Evidence

- DevMap: `devmap status` against this checkout returned a built index (store generation 127) whose exported artifacts lag three generations behind (`artifacts.current: false`). Paths, symbols and test names in this specification were therefore confirmed with `rg` and direct reads, not with graph queries. That is a recorded gap, not a graph confirmation.
- Waylode Insights MCP tools were not available to this authoring session; `git status --porcelain` and `git worktree list` were used instead. One worktree (`main`), and twelve dirty files from other sessions (README, brand, website, `justfile` and similar). This specification touches none of them except the single `check-specs` entry in `justfile`.

## 4. Unverified

- **No Rust test was run** during authoring (no build of `core/target`); test counts and pass state are not claimed. Test names were read from source.
- **Exact `#[test]` counts** per file were counted with `rg -c "#\[test\]"`, which does not include proptest macros, so they are not quoted as metrics.
- **`markdev-sync` relay behaviour** against a live `gitpulse-relay` was not checked; only its unit tests were read.
- **Graph determinism** is asserted by `CLAUDE.md`; this specification cites only the truncation tests it could read.
- **`docs/architecture.md` accuracy**: it names `src/md/parse.rs`, `src/html.rs`, `src/highlight/` and `src/vault/`, and `core/src/` holds only `ffi.rs` and `lib.rs`. The code wins; the document is stale (Phase 7).
