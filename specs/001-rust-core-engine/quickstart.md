# Quickstart: 001 - Rust Core Engine

## Verification Commands

Validate this specification:

```bash
devcouncil spec validate 001-rust-core-engine --strict --json --project-root /Users/bharath/Code/devtools/MarkDev
```

Run the Rust core tests (builds `core/target/`; not run during authoring):

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile test-core
```

Run the parse-speed gate in release, as `docs/performance.md` requires:

```bash
cargo test --locked --release --test performance --manifest-path /Users/bharath/Code/devtools/MarkDev/core/Cargo.toml
```

Run the full core CI gate (pinned toolchain required):

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile ci-core
```

Run the specification gate:

```bash
just -f /Users/bharath/Code/devtools/MarkDev/justfile check-specs
```

To embed a single module, depend on the crate by path (`docs/core-integration.md` documents the feature and crate choices).
