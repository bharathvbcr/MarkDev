mod common;

use std::time::Duration;

use common::{baseline_compare, fixtures};
use criterion::{black_box, BatchSize, Criterion};
use markdev::md::{Document, Reparse};

const BENCH_IDS: &[&str] = &[
    "prose_shift_10k_lines",
    "table_row_inline_10k_rows",
    "table_row_link_10k_rows",
    "changelog_paragraph_inline",
];

fn bench_incremental(c: &mut Criterion) {
    let mixed = fixtures::mixed_10k_lines();
    let mixed_anchor = mixed
        .find("Plain prose paragraph in section 250")
        .expect("mid-document prose anchor")
        + 15;

    let table = fixtures::gfm_table_10k_rows();
    let table_anchor = table
        .find("Row 5001 benchmark cell text")
        .expect("mid-table row anchor");

    let changelog = fixtures::sanitized_framework_changelog();
    let para_anchor = changelog
        .find("**highlights**")
        .expect("isolated changelog paragraph anchor");

    let mixed_doc = Document::new(mixed);
    let table_doc = Document::new(table);
    let changelog_doc = Document::new(changelog);

    let mut group = c.benchmark_group("incremental");
    group.warm_up_time(Duration::from_secs(1));
    group.measurement_time(Duration::from_secs(2));
    group.sample_size(20);

    group.bench_function("prose_shift_10k_lines", |b| {
        b.iter_batched(
            || mixed_doc.clone(),
            |mut doc| {
                let outcome =
                    doc.replace(black_box(mixed_anchor..mixed_anchor), black_box("word "));
                assert!(matches!(outcome, Reparse::Shifted(_)));
                black_box(outcome)
            },
            BatchSize::SmallInput,
        );
    });

    group.bench_function("table_row_inline_10k_rows", |b| {
        b.iter_batched(
            || table_doc.clone(),
            |mut doc| {
                let outcome = doc.replace(
                    black_box(table_anchor..table_anchor + 8),
                    black_box("**Row 5000** `edited`"),
                );
                assert!(matches!(outcome, Reparse::Scoped(_)));
                black_box(outcome)
            },
            BatchSize::SmallInput,
        );
    });

    group.bench_function("table_row_link_10k_rows", |b| {
        b.iter_batched(
            || table_doc.clone(),
            |mut doc| {
                let outcome = doc.replace(
                    black_box(table_anchor..table_anchor + 8),
                    black_box("[Row 5000](https://example.com/edited/5000)"),
                );
                assert!(matches!(outcome, Reparse::Scoped(_)));
                black_box(outcome)
            },
            BatchSize::SmallInput,
        );
    });

    group.bench_function("changelog_paragraph_inline", |b| {
        b.iter_batched(
            || changelog_doc.clone(),
            |mut doc| {
                let outcome = doc.replace(
                    black_box(para_anchor..para_anchor + 14),
                    black_box("**updated highlights** and `code`"),
                );
                assert!(matches!(outcome, Reparse::Scoped(_)));
                black_box(outcome)
            },
            BatchSize::SmallInput,
        );
    });

    group.finish();
}

fn main() {
    let mut criterion = Criterion::default().configure_from_args();
    bench_incremental(&mut criterion);
    criterion.final_summary();
    baseline_compare::compare_or_update("incremental", "incremental", BENCH_IDS);
}
