# Performance Budgets & Benchmarking

[Documentation](README.md) / Performance

MarkDev targets fluid **60fps / 120fps ProMotion** interaction while editing large Markdown documents. The table below separates that design target from the looser thresholds the automated suite actually enforces.

---

## Performance Budgets

Two different numbers, kept apart on purpose. The **target** is the frame budget
the design aims at. The **enforced gate** is the assertion a test actually
fails on — which, for the Swift subsystems, is deliberately looser than the
target, for reasons the tests themselves record.

Conflating them is how a budget nobody enforces comes to read as one that is.
`core/tests/docs_contract.rs` re-derives this table from those assertions, so
the gate column cannot drift from what the suite really does.

<!-- BEGIN GENERATED: performance-budgets-table -->
| Subsystem | Measurement Target | Enforced Gate | Enforced In | Historical Local Sample |
|---|---|---|---|---|
| **Markdown Parser** | 10,000 lines CommonMark | `< 16.6ms` (Release) | `core/tests/performance.rs` | **2.55ms** |
| **Incremental Shift** | 10,000 lines single-word edit | *correctness only — no timing gate* | `core/tests/incremental.rs` | **0.01ms** |
| **Editor Keystroke** | 10,000 lines prose edit (Swift) | `< 50ms` (Debug) | `app/Tests/EditorPerformanceTests.swift` | **14.0ms** |
| **Caret Navigation** | Movement across collapsed runs | `< 16.6ms` (one frame) | `app/Tests/EditorPerformanceTests.swift` | **0.6ms** |
| **Focus Transition** | 10,000 lines focus gain/loss (Swift) | `< 50ms` (Debug) | `app/Tests/EditorPerformanceTests.swift` | *not yet recorded* |
| **Block Toggle** | 10,000 lines callout/failed-block toggle | `< 50ms` (Debug) | `app/Tests/EditorPerformanceTests.swift` | *not yet recorded* |
| **Live Resize (Tables + Math)** | 10,000 lines viewport-scoped resize tick | `< 50ms` (Debug) | `app/Tests/EditorPerformanceTests.swift` | *not yet recorded* |
<!-- END GENERATED: performance-budgets-table -->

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

**Incremental Shift** is gated on *behaviour*, not time: `core/tests/incremental.rs`
asserts that typing in plain prose yields `Reparse::Shifted` — no reparse at
all. The 0.01ms figure is a recorded observation consistent with that
property; nothing asserts the duration directly.

---

## 1. Parser Performance Gate (`cargo test --locked`)

<!-- BEGIN GENERATED: performance-fixture-description -->
The Rust parser benchmark parses a synthetic 10,000-line Markdown document (`large_document(10_000)`) containing ATX headings, inline bold, italic, code, and wikilinks, Obsidian tags and highlights, GFM task list items, bullet links, and multi-level nested lists, GFM tables, Swift fenced code blocks, and Obsidian note callouts.
<!-- END GENERATED: performance-fixture-description -->

### Running the Benchmark:
```bash
cd core && cargo test --locked --release --test performance
```

> [!IMPORTANT]
> **Always run parser performance benchmarks in `--release` mode.**
> Rust debug builds omit the release optimizer and Link-Time Optimization
> (LTO), so a debug parse takes ~25ms and does not reflect the shipping
> application's behavior. Scanner selection is architecture-specific in both
> profiles: the enabled `pulldown-cmark` feature can select SSSE3 at runtime on
> supported `x86_64` CPUs, while the `arm64` slice uses the scalar scanner.

---

## 2. Editor Keystroke, Focus, Toggle, & Live Resize Gates (`EditorPerformanceTests`)

The editor suite in `app/Tests/EditorPerformanceTests.swift` enforces scoped-work and latency gates on 10,000-line fixtures:
1. **Keystrokes**: Simulates typing in a 10,000-line document, measuring scoped attribute application (`MarkdownStyler`), Tree-sitter syntax highlighting (`SyntaxHighlighter`), and layout fragment invalidation while subtracting the measured debug FFI parse duration so Swift regressions cannot hide behind Rust variations.
2. **Sub-linear scoped styling**: Measures single-block `MarkdownStyler.apply` on 2,500 vs 10,000 lines to verify binary-searched range slicing over blocks, spans, markers, and hidden ranges scales with scope size rather than document size.
3. **Focus transitions & block toggles**: Verifies `becomeFirstResponder()`, `resignFirstResponder()`, `toggleCalloutFold(startingAt:)`, and `toggleFailedBlockSource(startingAt:)` restyle only the affected block ranges (`< 50ms` Debug) and skip restyling in `.source` and `.reading` modes where reveal does not follow the caret.
4. **Viewport-scoped live resize**: Verifies live pane resizing on a 10,000-line table-and-math fixture re-resolves only fragments intersecting the active viewport without invalidating `manager.documentRange` (`< 50ms` Debug), and lazily updates off-screen fragments and inline math on scroll. Inline math is typeset on the main actor; a formula that fits its column is drawn once and reused at every width.

```bash
just test-app MarkDevKitTests/EditorPerformanceTests
```

---

## 3. Benchmark Sampling Methodology

The Rust and Swift gates deliberately use different sampling rules, and neither
rule should be generalized to the whole suite:

- `core/tests/performance.rs` holds the **median** wall-clock time of seven full-parse samples to one 16.6ms frame. Its scaling gates time 4x the input against the original size, in alternation, and compare the **fastest CPU time** of each.
- `core/tests/export_performance.rs` times each Release stage 20 times, or 40 for the quicker ones, and holds the **median** and the **95th percentile** of CPU time to the budgets in `core/tests/perf_baselines.json`. The **fastest wall-clock** run must meet the median budget too. Its highlighting scaling gate uses the same rule as the two above.
- `EditorPerformanceTests` asserts the **fastest** of several deterministic Swift samples and prints the worst sample. Background contention can add latency, so the fastest sample is used as the closest estimate of code cost for those debug-only gates.

The Rust gates share one sampler, `core/tests/timing/mod.rs`, which times one
test at a time and reads two clocks around every sample. A busy machine suspends
a thread for 10 to 20ms, several times what most stages take, and CPU time does
not advance while it does. On a Mac with four times more work than cores, both the
wall-clock median and the wall-clock 95th percentile went over budget on unchanged
code.

| Slowdown | Caught by |
|---|---|
| Every call works longer | CPU median |
| One call in ten works longer | CPU 95th percentile |
| Every call waits longer, on a lock or a disk | Fastest wall-clock run |
| Only some calls wait longer | Nothing. The gated stages use no locks, files or threads |

Twenty is the fewest samples whose 95th percentile is not simply the worst one.
At 20, one outlier is tolerated and the second fails; at 40, two are tolerated.
A stage that is slow on every tenth call therefore always fails. If each call has
a 10% chance of being slow, one run of the suite catches it with a probability of
61% at 20 samples and 78% at 40.

The sampling alone cannot tell a runner that stays slow for as long as a stage is
being sampled from slow code. The scaling gates fail there, and so does a plain
`cargo test --locked --release`. It happened in two logged Intel CI jobs, where
even the fastest of seven samples was over the median budget for some stages.

### A broken timing budget

`just ci-core` goes one step further for the export budgets and the parse frame.
One commit passed on Intel on 2026-12-27 and then failed there twice: one job
broke four export limits, and job 161113349411 broke one, the CPU 95th
percentile of the math-heavy document export (118.564ms of 106ms, with its CPU
median at 53.609ms and its fastest run at 51.082ms).

`just test-core-perf` records what each Release stage of `export_performance.rs`,
and the full parse of `performance.rs`, measured instead of failing on a broken
budget. With none broken, that is the end. Otherwise `just core-perf-control`
times this commit and the previous one on the same machine, three runs each, in
alternation, and `tools/perf/budget_gate.py` judges every broken limit: an export
stage's CPU median, CPU 95th percentile and fastest wall-clock run, or the
parse's wall-clock median.

| In the three runs | Verdict |
|---|---|
| This commit breaks the limit fewer than two times | passes with a warning |
| Both commits break it at least two times, and this commit's best run is within the tolerance of the previous one's | passes with a warning |
| Anything else | fails |

The previous commit has to break the same limit, so a change that takes a stage
over budget on an ordinary machine still fails. This commit must also stay within
a tolerance of it:

| Statistic | Tolerance |
|---|---|
| Export stage, CPU median and fastest run | 15% |
| Export stage, CPU 95th percentile | 25% |
| Full parse, wall-clock median | 25% |

These come from comparisons of identical code on a busy Apple silicon Mac.
In fifteen comparisons of the export stages, their results exceeded the 10% step
of section 5 in 4% to 9% of cases. Of 41 comparisons of the parse, two were 15% apart or more, one 20% or more, and the
widest 21%. The spread on Intel runners has not been measured.

No failing Intel job has timed the parse, because `export_performance` failed
first and cargo stops there. The last one that passed read 13.78ms of the 16.6ms
frame.

"Previous" is the first parent, its sources timed by this checkout's tests and
budgets; of `performance.rs` only the parse test runs there. Every broken budget
stands if it cannot be compared: it does not compile against these tests, a run
fails or records less than every stage, or the whole comparison takes over 15
minutes. A limit that breaks only in the
comparison runs of a stage that kept its budgets in the first run is reported,
and passes, because the first run is the gate. Every other test fails the job at
once, as before.

It lets two things through on a machine where the previous commit is over budget
too: a slowdown smaller than the tolerance, and one in an earlier commit than the
last.

> [!TIP]
> For Swift tests, inspect the printed `worst` latency alongside the asserted fastest latency. A large divergence on an otherwise idle machine can indicate first-keystroke cache misses or allocation spikes. For Rust, compare the wall-clock and CPU figures: a wide gap between them means the machine was busy.

---

## 4. Incremental Parsing & Property Verification

The incremental parser in `core/crates/markdev-md/src/incremental.rs` uses a **shift-only fast path**:
- When inert words are typed inside prose without touching block markers, the existing AST is preserved and node offsets are shifted in memory; an earlier local run observed roughly 10 microseconds, but the suite gates the selected `Reparse::Shifted` path rather than that duration.
- If any ambiguity exists (e.g. typing near fences, indentation, or list prefixes), the parser safely falls back to a complete reparse.

### Property Testing:
Before modifying incremental parsing behavior, run the 1,500-case property test suite:
```bash
cd core && cargo test --locked --test incremental
```

---

## 5. CI Performance Trend Check

CI benchmarks the Rust stages on `macos-26` and `macos-26-intel` and the Release
Swift editor on `xcode-27`, then compares each metric with earlier runs from the
**same runner**. `tools/perf/trend_store.py` is the only comparison; the Rust,
Swift and corpus suites all go through it. The gates in section 1 and 2 are
separate assertions inside the test suites.

A metric's baseline is its last ten usable runs: the measured runs pinned in
`contracts/perf/baseline.json`, followed by the history on the `perf-data` branch.

| Status | Meaning | CI job |
|---|---|---|
| `OK` | Compared, and not 10% slower than the baseline | passes |
| `SLOWER, UNCONFIRMED` | At least 10% slower, but within what a busy runner produces | passes, reported |
| `NO BASELINE` | Nothing trustworthy to compare with, so nothing was checked | fails for contracted suites (`rust_core`, `swift_release`); warns for corpus until history accumulates |
| `REGRESSION` | Slower by more than runner noise explains | repeats the benchmark once, and fails if that confirms it |
| `NOT MEASURED`, `MISSING` | The benchmark recorded no duration, or left the metric out | fails |

A run is a regression when its **median** sample is at least 10% above the
median baseline run, beyond the spread between baseline runs, and its fastest
sample moved too. A busy machine delays some samples; slower code delays all of
them. The run's own scatter never counts in its favour, and a median three times
the baseline fails regardless. The fastest-sample check is skipped for a metric
that records none, such as the corpus totals. Both the repository corpus in
`.github/workflows/ci.yml` and the multi-repo ecosystem corpus in
`.github/workflows/corpus.yml` run `trend_store.py compare --fail-on-regression`
against their rolling 10-commit windows.

Hosted runners are shared, which limits what one run can show. Judging each of
the 17 recorded jobs by the others, with identical code, wrongly fails three:
two of thirteen on `macos-26` (`stage4_highlight`, +63% and +71%) and one of
four on `macos-26-intel` (`stage2_incremental`, +16%). In all three the fastest
sample was slower too, so the whole job ran on a slow machine. The same exercise
with the figures doubled fails every job.

The spread is measured once three baseline runs exist, and assumed to be 15%
before that.

On `macos-26-intel`, sub-3x Rust step regressions are verified on the same
machine against `HEAD~1` via `just bench-core-control` before failing CI; if
the previous commit is equally slow on that machine, the job passes with a
warning (`SLOW MACHINE`). When no same-machine control command is available
(such as corpus-only comparisons) or when the control run cannot execute (for
example, when `core/benches` itself changed in the PR), `macos-26-intel`
reports sub-3x slowdowns as `SLOWER, UNCONFIRMED` while still failing
immediately at three times the baseline (`GROSS_REGRESSION_PCT`). The tests and
budgets still fail on Intel (a timing budget of section 3 only after the
comparison there), and the full comparison still fails on `macos-26`.

### The repeat

When the comparison finds a regression, CI runs that benchmark once more on the
same machine, with the same build and baseline. The job fails if the **same
metric** regresses in both runs, whichever rule it broke: code 3.1 times slower may
measure 2.9 times slower the second time. Otherwise it passes with a warning, and
the job summary shows both runs. A metric that either run did not measure, or a
repeat that did not finish, still fails the job.

### The previous commit

A repeat clears a slow spell that has ended, not a machine that stays slow: three
Intel jobs on 2026-12-24 measured unchanged code up to 65% slower. So when the repeat
confirms a regression, CI builds the previous commit on that machine and runs both
commits three times, in alternation: `just bench-core-control` for the Rust stages,
`just bench-app-control` for the Swift editor. The regression counts only if this
commit's best run is also slower than the previous commit's best: by 10% in the
median and 5% in the fastest sample. Otherwise the job passes with a warning that
names the metric.

It fails safe. The regression stands if the previous commit cannot be built or
measured, if the benchmark changed between the two, or if it is cumulative drift,
which one commit adds too little of to show. The benchmark is `core/benches` for
Rust, and `app/MarkDevBench` with the `MarkDevBench` entries of `project.yml` for
Swift. The rest of `project.yml` is built into each side as that commit has it, so a
slower build setting is a slowdown like any other. "Previous" is the first parent,
which for a pull request or a merge is `main` without the change. After a direct push of several
commits it is only the last one's parent, so a slowdown in an earlier one just warns.

So a slowdown fails the change that brings it in, and no longer every later run on
`main`; from then on it is a warning. The check costs a build and six runs, only
after a confirmed regression.

`prose_keystroke_10k_lines` shows why Swift needs it. Unchanged app code measured
14 to 16ms in two `xcode-27` processes and 23 to 39ms in three others, two of them
in one job. In one of the three, the other editor timings were as usual; in the job
with two, opening a large table was slow as well. Where the level comes from is not
known.

### What the repeat cannot tell

A real slowdown close to a threshold can pass if one of the two runs lands below it.
How many false alarms the two checks prevent on hosted runners has not been measured.

The **Target** column repeats `budget_ms` and is not enforced.

A confirmed regression fails the Rust job and the run, but the macOS app is still
built and tested, as long as every other Rust check passed on both runners.

### How the baseline changes

Every push to `main` records its results, even when the comparison failed,
because the check cannot start without history. A regressed run is recorded and
never used as a baseline. An unconfirmed one widens the spread but does not move
the level. Only the first run is ever recorded, so a regression that the repeat did
not confirm is still recorded as one, and the better of two runs never becomes the
baseline.

To accept a deliberate slowdown, edit that run's snapshot on the `perf-data`
branch: in `snapshots/<runner>/<file>.json`, change the metric under
`verdict.metrics` from `regression` to `accepted`. Its baseline restarts there.

To compare a local Swift run with the pinned baseline:

```bash
just bench-app-release build/perf/swift-bench.json
python3 tools/perf/trend_store.py collect-swift --input build/perf/swift-bench.json \
  --runner xcode-27 --commit local --output build/perf/swift.json
python3 tools/perf/trend_store.py compare --candidate build/perf/swift.json \
  --baseline contracts/perf/baseline.json --fail-on-regression
```
