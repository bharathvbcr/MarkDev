# Verification Plan: 001 - Rust Core Engine

## Deterministic Verification Matrix

| Check | Command | Expected Outcome | Run during authoring |
| :--- | :--- | :--- | :--- |
| Spec schema and strictness | `devcouncil spec validate 001-rust-core-engine --strict --json --project-root /Users/bharath/Code/devtools/MarkDev` | `valid: true`, no blocking findings | yes |
| Export count | `rg -c '#\[no_mangle\]' /Users/bharath/Code/devtools/MarkDev/core/src/ffi.rs` | 45 | yes |
| Header declarations | `rg -o '\bmd_[a-z0-9_]+\(' /Users/bharath/Code/devtools/MarkDev/core/include/markdev.h` piped to `sort -u` and `wc -l` | 45 | yes |
| Core tests | `just test-core` | all pass | no (no `core/target`) |
| Non-default feature sets | `just test-core-features` | all pass | no |
| Lints and formatting | `just lint-core`, `just fmt-check` | clean | no |
| Release parse gate | `cargo test --locked --release --test performance` in `core/` | median under 16.6 ms | no |
| Full core CI gate | `just ci-core` | exit 0 | no |
| Spec gate | `just check-specs` | exit 0 | see `specs/README.md` |

## Not Verified Here

No Rust test, clippy or benchmark was run. CI state on `main` was not checked. `markdev-sync` was read, not exercised against a relay.
