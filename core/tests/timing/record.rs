//! What a Release timing gate records, instead of failing, for
//! `tools/perf/budget_gate.py` to judge. Both timing test binaries write the same
//! record.

use std::fs;
use std::io::Write;
use std::path::PathBuf;

use serde_json::{json, Value};

use super::{Spread, Timing};

/// Where one run records its stages, and the commit it timed.
pub struct Recorder {
    dir: PathBuf,
    pub commit: String,
}

impl Recorder {
    pub fn new(dir: PathBuf, commit: String) -> Recorder {
        Recorder { dir, commit }
    }

    /// The recorder `MARKDEV_PERF_RECORD_DIR` asks for, if it does. A Debug run
    /// judges its own ceilings and records nothing.
    pub fn from_env() -> Option<Recorder> {
        let dir = std::env::var_os("MARKDEV_PERF_RECORD_DIR")
            .filter(|dir| !dir.is_empty() && !cfg!(debug_assertions))?;
        let commit = std::env::var("MARKDEV_PERF_COMMIT")
            .expect("MARKDEV_PERF_RECORD_DIR needs MARKDEV_PERF_COMMIT");
        Some(Recorder::new(PathBuf::from(dir), commit))
    }

    /// Writes `record` as `<dir>/<stage>.json`, never over an earlier one.
    pub fn write(&self, stage: &str, record: &Value) {
        let path = self.dir.join(format!("{stage}.json"));
        fs::create_dir_all(&self.dir)
            .and_then(|()| fs::File::create_new(&path))
            .and_then(|mut file| writeln!(file, "{record:#}"))
            .unwrap_or_else(|error| panic!("could not record {}: {error}", path.display()));
    }
}

/// One stage's record: its timing, the limits it is held to, and each limit it
/// broke, by the name the judge knows it by, with the reason.
pub fn record(
    stage: &str,
    commit: &str,
    timing: &Timing,
    limits: Value,
    breaches: Vec<(&str, String)>,
) -> Value {
    let spread = |s: Spread| json!({"fastest": s.fastest, "median": s.median, "p95": s.p95, "worst": s.worst});
    let breaches: Vec<Value> = breaches
        .into_iter()
        .map(|(limit, why)| json!({"limit": limit, "why": why}))
        .collect();
    json!({
        "stage": stage,
        "commit": commit,
        "samples": timing.samples,
        "wall": spread(timing.wall),
        "cpu": spread(timing.cpu),
        "limits": limits,
        "breaches": breaches,
    })
}
