# Performance Budgets & Benchmarking

[Documentation](README.md) / Performance

MarkDev targets fluid **60fps / 120fps ProMotion** interaction while editing large Markdown documents. The table below separates that design target from the thresholds the automated suite actually enforces.

---

## Performance Budgets

Two different numbers, kept apart on purpose. The **target** is the frame budget
the design aims at. The **enforced gate** is the assertion a test actually
fails on — which, for the Swift subsystems, is deliberately looser than the
target, for reasons the tests themselves record.

Conflating them is how a budget nobody enforces comes to read as one that is.
`core/tests/docs_contract.rs` re-derives this table from those assertions, so
the gate column cannot drift from what the suite really does.

| Subsystem | Measurement Target | Enforced Gate | Enforced In | Historical Local Sample |
|---|---|---|---|---|
| **Markdown Parser** | 10,000 lines mixed CommonMark | `< 16.6ms` (Release) | `core/tests/performance.rs` | **2.55ms** |
| **Incremental Shift** | 10,000 lines plain-prose edit | `< 1.0ms` (Release) | `core/tests/performance.rs` | **0.09ms** |
| **Scoped Incremental Reparse** | 10,000-row table row / isolated paragraph | `< 16.6ms` (Release) | `core/tests/performance.rs` | **0.71ms** |
| **Editor Keystroke** | 10,000 lines prose edit (Swift) | `< 50ms` (Debug) | `app/Tests/EditorPerformanceTests.swift` | **14.0ms** |
| **Caret Navigation** | Movement across collapsed runs | `< 16.6ms` (one frame) | `app/Tests/EditorPerformanceTests.swift` | **0.6ms** |

The sample column records earlier observations on one development machine. It
is useful for spotting large shifts, but it is not a portable guarantee and is
not recomputed by this document.

**Why the Swift gates are loose.** `@testable import` does not link against a
Release build of the framework, so these figures are debug Swift over debug
Rust. In the recorded 14ms keystroke sample, 9.4ms was `md_document_replace` plus copying the
parse back across the FFI — neither of which that target can improve — leaving
roughly 3ms of headroom against 16.6ms. An assertion that tight fails when the
machine is busy rather than when the code is wrong, and it did exactly that on
a contended run. The gate is therefore set where it catches the failure that
matters: work that grows with the document. The quadratic marker lookup that
once cost 5,000ms fails it immediately.

The honest consequence is that **release performance for the Swift editor path
is unverified**, and this table says so rather than implying a gate that is not
there.

**Incremental Shift & Scoped Reparse** are gated both on *behaviour* (`core/tests/incremental.rs`
asserts `Reparse::Shifted` for plain prose and `Reparse::Scoped` for GFM table body rows and
isolated paragraphs, with exact AST equivalence against `parse_checked`) and on *release timing*
(`core/tests/performance.rs` enforces `< 1.0ms` for 10k-line plain-prose shift and `< 16.6ms`
for 10,000-row table-row and isolated-paragraph scoped reparses).

---

## 1. Parser Release Sanity Gates (`cargo test --locked`)

`core/tests/performance.rs` runs fast release sanity checks:
- Full parse of a synthetic 10,000-line Markdown fixture (`large_document`) containing headings, inline formatting, wikilinks, tags, highlights, task lists, links, fenced code blocks, and callouts (`< 16.6ms`).
- Linear scaling check comparing 2,000-line vs 8,000-line parses (`< 8.0x` in release).
- Plain-prose `Reparse::Shifted` edit on 10,000 lines (`< 1.0ms`).
- Scoped `Reparse::Scoped` edit on a single row of a 10,000-row GFM table and on an isolated inline-formatted paragraph (`< 16.6ms`).

### Running the Release Sanity Gates:
```bash
cd core && cargo test --locked --release --test performance -- --nocapture
```

> [!IMPORTANT]
> **Always run parser performance checks in `--release` mode.**
> Rust debug builds omit the release optimizer and Link-Time Optimization
> (LTO), so a debug parse takes ~25ms and does not reflect the shipping
> application's behavior. Scanner selection is architecture-specific in both
> profiles: the enabled `pulldown-cmark` feature can select SSSE3 at runtime on
> supported `x86_64` CPUs, while the `arm64` slice uses the scalar scanner.

---

## 2. Criterion Benchmark Suite & Committed Baselines

Statistical latency distributions (`p50` and `p95`) are tracked with Criterion in
`core/benches/` against committed JSON baselines under `core/benches/baselines/`:

- `core/benches/parse.rs` (`core/benches/baselines/parse.json`): full `parse_checked` across the 10,000-line mixed fixture, a 10,000-row single GFM table, a multi-table document, and two sanitized link-dense changelogs.
- `core/benches/incremental.rs` (`core/benches/baselines/incremental.json`): `Document::replace` for 10k-line plain-prose `Reparse::Shifted`, 10,000-row GFM table inline/link `Reparse::Scoped` edits, and isolated changelog paragraph `Reparse::Scoped` edits.

### Running Criterion Benchmarks Locally:
```bash
cd core && cargo bench --locked
```

Or run the full CI benchmark + baseline verification step:
```bash
just bench-core
# Equivalent without just:
cd core && cargo bench --locked --bench parse --bench incremental
python3 tools/ci/check_bench_baselines.py
```

`just ci-core` (executed by `.github/workflows/ci.yml`) runs both the fast release
sanity gates and the Criterion baseline comparison step (`tools/ci/check_bench_baselines.py`).

To intentionally refresh committed baselines after an expected performance change:
```bash
cd core && MARKDEV_UPDATE_BASELINES=1 cargo bench --locked --bench parse --bench incremental
```

---

## 3. Editor Keystroke Performance Gate (`EditorPerformanceTests`)

The editor gate measures the full TextKit 2 restyling pass in `app/Tests/EditorPerformanceTests.swift`:
1. Simulates typing a character in a 10,000-line document.
2. Measures scoped attribute application (`MarkdownStyler`).
3. Measures Tree-sitter syntax highlighting token spans (`SyntaxHighlighter`).
4. Measures layout fragment invalidation.

```bash
just test-app MarkDevKitTests/EditorPerformanceTests
```

To isolate regressions in the Swift framework, the test subtracts the measured debug FFI parse duration so that Swift framework regressions cannot hide behind Rust variations.

---

## 4. Benchmark Sampling Methodology

The Rust and Swift gates deliberately use different sampling rules, and neither
rule should be generalized to the whole suite:

- `core/tests/performance.rs` asserts the **median** of seven samples (and five samples for the scaling ratio).
- `core/benches/` uses **Criterion** with bounded warm-up and measurement windows, reporting `p50` and `p95` distributions against `core/benches/baselines/`.
- `EditorPerformanceTests` asserts the **fastest** of several deterministic Swift samples and prints the worst sample. Background contention can add latency, so the fastest sample is used as the closest estimate of code cost for those debug-only gates.

> [!TIP]
> For Swift tests, inspect the printed `worst` latency alongside the asserted fastest latency. A large divergence on an otherwise idle machine can indicate first-keystroke cache misses or allocation spikes. For Rust, inspect both the release sanity medians and Criterion `p50`/`p95` deltas.

---

## 5. Incremental Parsing & Property Verification

The incremental parser in `core/crates/markdev-md/src/incremental.rs` uses a three-tier strategy:
- **Shift-only fast path (`Reparse::Shifted`)**: when inert words are typed inside plain prose clear of line prefixes and adjacent markers, cached UTF-16 checkpoints and binary search shift only the affected tail offsets.
- **Scoped partial reparse (`Reparse::Scoped`)**: for single-line edits inside a GFM table body row (reparse header + delimiter + edited row) or edits strictly inside a blank-line-separated top-level paragraph free of structural hazards, only that bounded slice is reparsed and spliced into `ParseResult`.
- **Full reparse (`Reparse::Full`)**: whenever any boundary, structural, or string-table invariant is uncertain (e.g. code fences, indentation, list continuations, link reference definitions, or table headers/delimiters), the parser falls back to a complete reparse.

### Property Testing:
Before modifying incremental parsing behavior, run the expanded 1,500-case property test suites covering prose, multi-row/ragged GFM tables, link reference definitions, fenced code blocks, and inline-formatted paragraphs:
```bash
cd core && cargo test --locked --test incremental
```
