//! Reads Criterion's generated `estimates.json` and `sample.json` after a
//! benchmark binary finishes and prints a statistical comparison (p50 & p95)
//! against committed baselines under `core/benches/baselines/`.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BaselineFile {
    pub suite: String,
    pub benchmarks: BTreeMap<String, BaselineEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BaselineEntry {
    pub p50_ms: f64,
    pub p95_ms: f64,
    pub mean_ms: f64,
    pub std_dev_ms: f64,
}

#[derive(Debug, Deserialize)]
struct CriterionEstimate {
    point_estimate: f64,
}

#[derive(Debug, Deserialize)]
struct CriterionEstimatesFile {
    median: CriterionEstimate,
    mean: CriterionEstimate,
    std_dev: CriterionEstimate,
}

#[derive(Debug, Deserialize)]
struct CriterionSampleFile {
    iters: Vec<f64>,
    times: Vec<f64>,
}

fn criterion_root() -> PathBuf {
    if let Ok(target_dir) = std::env::var("CARGO_TARGET_DIR") {
        return PathBuf::from(target_dir).join("criterion");
    }
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("target")
        .join("criterion")
}

fn baseline_path(suite: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("benches")
        .join("baselines")
        .join(format!("{suite}.json"))
}

fn read_measured(group: &str, bench_id: &str) -> Option<BaselineEntry> {
    let dir = criterion_root().join(group).join(bench_id).join("new");
    let estimates_raw = fs::read_to_string(dir.join("estimates.json")).ok()?;
    let estimates: CriterionEstimatesFile = serde_json::from_str(&estimates_raw).ok()?;

    let p50_ms = estimates.median.point_estimate / 1_000_000.0;
    let mean_ms = estimates.mean.point_estimate / 1_000_000.0;
    let std_dev_ms = estimates.std_dev.point_estimate / 1_000_000.0;

    let p95_ms = fs::read_to_string(dir.join("sample.json"))
        .ok()
        .and_then(|raw| serde_json::from_str::<CriterionSampleFile>(&raw).ok())
        .and_then(|sample| compute_p95_ms(&sample))
        .unwrap_or(p50_ms);

    Some(BaselineEntry {
        p50_ms,
        p95_ms,
        mean_ms,
        std_dev_ms,
    })
}

fn compute_p95_ms(sample: &CriterionSampleFile) -> Option<f64> {
    if sample.iters.is_empty() || sample.iters.len() != sample.times.len() {
        return None;
    }
    let mut per_iter_ms: Vec<f64> = sample
        .iters
        .iter()
        .zip(&sample.times)
        .filter(|(&iters, _)| iters > 0.0)
        .map(|(&iters, &time_ns)| (time_ns / iters) / 1_000_000.0)
        .collect();
    if per_iter_ms.is_empty() {
        return None;
    }
    per_iter_ms.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let idx = ((per_iter_ms.len() as f64 * 0.95).ceil() as usize)
        .saturating_sub(1)
        .min(per_iter_ms.len() - 1);
    Some(per_iter_ms[idx])
}

/// Prints a p50/p95 comparison table against `core/benches/baselines/<suite>.json`.
///
/// If `MARKDEV_UPDATE_BASELINES=1` is set in the environment, writes the fresh
/// measurements to `core/benches/baselines/<suite>.json`.
pub fn compare_or_update(suite: &str, group: &str, bench_ids: &[&str]) {
    let mut measured = BTreeMap::new();
    for &id in bench_ids {
        if let Some(entry) = read_measured(group, id) {
            measured.insert(id.to_string(), entry);
        }
    }
    if measured.is_empty() {
        return;
    }

    let path = baseline_path(suite);
    if std::env::var("MARKDEV_UPDATE_BASELINES").as_deref() == Ok("1") {
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let payload = BaselineFile {
            suite: suite.to_string(),
            benchmarks: measured,
        };
        let json = serde_json::to_string_pretty(&payload).expect("serialize baseline");
        fs::write(&path, format!("{json}\n")).expect("write baseline JSON");
        println!("[bench] updated baseline snapshot at {}", path.display());
        return;
    }

    let Ok(raw) = fs::read_to_string(&path) else {
        println!(
            "[bench] no committed baseline at {} — skipping comparison",
            path.display()
        );
        return;
    };
    let Ok(baseline) = serde_json::from_str::<BaselineFile>(&raw) else {
        println!("[bench] failed to parse baseline at {}", path.display());
        return;
    };

    println!(
        "\n[bench] Baseline comparison ({suite}) vs {}:",
        path.display()
    );
    println!(
        "  {:<36} {:>10} {:>10} {:>9} | {:>10} {:>10} {:>9}",
        "benchmark", "p50 (ms)", "base p50", "delta", "p95 (ms)", "base p95", "delta"
    );
    for (id, cur) in &measured {
        if let Some(base) = baseline.benchmarks.get(id) {
            let d50 = ((cur.p50_ms - base.p50_ms) / base.p50_ms.max(1e-6)) * 100.0;
            let d95 = ((cur.p95_ms - base.p95_ms) / base.p95_ms.max(1e-6)) * 100.0;
            println!(
                "  {:<36} {:>10.4} {:>10.4} {:>+8.1}% | {:>10.4} {:>10.4} {:>+8.1}%",
                id, cur.p50_ms, base.p50_ms, d50, cur.p95_ms, base.p95_ms, d95
            );
        } else {
            println!(
                "  {:<36} {:>10.4} {:>10} {:>9} | {:>10.4} {:>10} {:>9}",
                id, cur.p50_ms, "n/a", "new", cur.p95_ms, "n/a", "new"
            );
        }
    }
}
