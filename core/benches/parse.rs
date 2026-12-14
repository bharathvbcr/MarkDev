mod common;

use std::time::Duration;

use common::{baseline_compare, fixtures};
use criterion::{black_box, Criterion, Throughput};
use markdev::parse_checked;

const BENCH_IDS: &[&str] = &[
    "mixed_10k_lines",
    "gfm_table_10k_rows",
    "multi_table_doc",
    "sanitized_release_changelog",
    "sanitized_framework_changelog",
];

fn bench_full_parse(c: &mut Criterion) {
    let corpora: [(&str, String); 5] = [
        ("mixed_10k_lines", fixtures::mixed_10k_lines()),
        ("gfm_table_10k_rows", fixtures::gfm_table_10k_rows()),
        ("multi_table_doc", fixtures::multi_table_doc()),
        (
            "sanitized_release_changelog",
            fixtures::sanitized_release_changelog(),
        ),
        (
            "sanitized_framework_changelog",
            fixtures::sanitized_framework_changelog(),
        ),
    ];

    let mut group = c.benchmark_group("full_parse");
    group.warm_up_time(Duration::from_secs(1));
    group.measurement_time(Duration::from_secs(2));
    group.sample_size(20);

    for (name, source) in &corpora {
        group.throughput(Throughput::Bytes(source.len() as u64));
        group.bench_function(*name, |b| {
            b.iter(|| {
                let result = parse_checked(black_box(source)).expect("benchmark corpus must parse");
                black_box(result.blocks.len())
            });
        });
    }

    group.finish();
}

fn main() {
    let mut criterion = Criterion::default().configure_from_args();
    bench_full_parse(&mut criterion);
    criterion.final_summary();
    baseline_compare::compare_or_update("parse", "full_parse", BENCH_IDS);
}
