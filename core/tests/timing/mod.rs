//! The one sampler behind the timing gates in `performance.rs` and
//! `export_performance.rs`.
//!
//! A shared CI machine makes runs slower without the code having changed: the
//! scheduler suspends the test for 10 or 20 milliseconds, several times the
//! length of the shorter stages. Every run is therefore timed on two clocks:
//!
//! - **CPU time** of the running thread stands still while it is suspended, so
//!   medians, 95th percentiles and scaling ratios are gated on it. With more
//!   work than cores, well over one run in twenty of a 1ms stage is suspended,
//!   and a run of 100ms is hardly ever left alone.
//! - **Wall-clock time** also counts what CPU time cannot see: waiting for a
//!   lock, a disk or a sleep. Only its fastest run says anything about the code,
//!   so a wait is caught if it is in every run, and missed if it is in some.
//!
//! CPU time is not immune to the host of a virtual machine, which can take the
//! processor away without the guest noticing. A budget gate tolerates that for
//! one run in twenty; if it lasts for as long as the gate samples, the gate
//! fails. `just test-core-perf` does not take that as final for an export budget
//! or the parse frame: it times the previous commit on the same machine before
//! failing (docs/performance.md, section 3).

mod record;

pub use record::{record, Recorder};

use std::array;
use std::cell::Cell;
use std::fmt;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

/// Work to time.
pub type Body<'a> = Box<dyn FnMut() + 'a>;

/// The fewest samples whose nearest-rank p95 is not the worst sample.
///
/// `n - ceil(0.95 n)` samples may lie above the p95: none below 20, one from 20
/// to 39, two from 40 to 59. So a single stall can never decide the gate, while
/// one slow call in every ten puts at least two in any 20 consecutive calls and
/// always does.
pub const TAIL_SAMPLES: usize = 20;

/// Sampling that takes longer than this is reported as a failure. The slowest
/// group, at its own p95 budgets, needs about 10 seconds.
const GIVE_UP_AFTER: Duration = Duration::from_secs(60);

/// A moment on both clocks.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Moment {
    pub wall: Duration,
    pub cpu: Duration,
}

/// Summary statistics of a set of runs on one clock, in milliseconds.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Spread {
    pub fastest: f64,
    pub median: f64,
    pub p95: f64,
    pub worst: f64,
}

impl Spread {
    fn of(mut samples: Vec<f64>) -> Spread {
        samples.sort_by(f64::total_cmp);
        let len = samples.len();
        let median = if len % 2 == 1 {
            samples[len / 2]
        } else {
            (samples[len / 2 - 1] + samples[len / 2]) / 2.0
        };
        // Nearest rank, in integers: 0.95 has no exact binary representation.
        let p95_rank = (len * 95).div_ceil(100);
        Spread {
            fastest: samples[0],
            median,
            p95: samples[p95_rank - 1],
            worst: samples[len - 1],
        }
    }
}

impl fmt::Display for Spread {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "median {:.3}ms, p95 {:.3}ms, fastest {:.3}ms, worst {:.3}ms",
            self.median, self.p95, self.fastest, self.worst
        )
    }
}

/// A set of runs of one body, on both clocks.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Timing {
    pub samples: usize,
    pub wall: Spread,
    pub cpu: Spread,
}

impl fmt::Display for Timing {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let Timing { samples, wall, cpu } = self;
        write!(f, "{samples} runs, wall {wall}, cpu {cpu}")
    }
}

/// Exclusive use of the machine among this binary's tests, which `cargo test`
/// otherwise runs in parallel. Take it before building fixtures, so that work
/// does not overlap another test's samples either. Cargo runs one test binary
/// at a time, so a lock per binary is enough.
pub struct Turn(#[expect(dead_code, reason = "held for its Drop")] MutexGuard<'static, ()>);

impl Turn {
    pub fn take() -> Turn {
        static TURN: Mutex<()> = Mutex::new(());
        // A failed gate poisons the lock, and must not fail the others.
        Turn(TURN.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Times `bodies` against the real clocks. See [`time_millis_by`].
    pub fn time_millis<const N: usize>(&self, rounds: usize, bodies: [Body<'_>; N]) -> [Timing; N] {
        let origin = Instant::now();
        let now = || Moment {
            wall: origin.elapsed(),
            cpu: thread_cpu_time().unwrap_or_else(|| origin.elapsed()),
        };
        time_millis_by(now, rounds, bodies)
    }
}

/// The CPU time this thread has used, or `None` where this suite does not know
/// how to ask; the gates then judge wall-clock time, which is never shorter.
#[cfg(target_os = "macos")]
fn thread_cpu_time() -> Option<Duration> {
    /// `struct timespec` in `<sys/_types/_timespec.h>`.
    #[repr(C)]
    struct Timespec {
        tv_sec: i64,
        tv_nsec: i64,
    }
    unsafe extern "C" {
        /// Declared in `<_time.h>`. Returns 0 on success.
        fn clock_gettime(clock_id: u32, time: *mut Timespec) -> i32;
    }
    /// From `<_time.h>`.
    const CLOCK_THREAD_CPUTIME_ID: u32 = 16;

    let mut time = Timespec {
        tv_sec: 0,
        tv_nsec: 0,
    };
    // SAFETY: `time` is a live, writable `struct timespec` for this call, which
    // keeps no pointer to it, and both fields are 64 bits on every macOS target.
    let status = unsafe { clock_gettime(CLOCK_THREAD_CPUTIME_ID, &mut time) };
    assert_eq!(status, 0, "clock_gettime(CLOCK_THREAD_CPUTIME_ID) failed");
    let secs = u64::try_from(time.tv_sec).expect("CPU time is not negative");
    let nanos = u32::try_from(time.tv_nsec).expect("nanoseconds are below a billion");
    Some(Duration::new(secs, nanos))
}

#[cfg(not(target_os = "macos"))]
fn thread_cpu_time() -> Option<Duration> {
    None
}

fn millis(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

/// Runs every body once untimed, to fill static tables and caches, and then
/// `rounds` times each, in alternation so that a busy spell falls on them all.
///
/// `now` reads any pair of monotonic clocks, so tests can state how long each
/// run took instead of sleeping and hoping the machine is idle.
///
/// # Panics
///
/// If the rounds take longer than [`GIVE_UP_AFTER`]: a partial set of samples
/// must not be judged as if it were whole.
pub fn time_millis_by<const N: usize>(
    now: impl Fn() -> Moment,
    rounds: usize,
    mut bodies: [Body<'_>; N],
) -> [Timing; N] {
    for body in &mut bodies {
        body();
    }
    let mut samples: [(Vec<f64>, Vec<f64>); N] = array::from_fn(|_| Default::default());
    let begin = now();
    for round in 0..rounds {
        let elapsed = now().wall - begin.wall;
        assert!(
            elapsed <= GIVE_UP_AFTER,
            "collected only {round} of {rounds} samples in {elapsed:?}: too few to judge"
        );
        for (body, (wall, cpu)) in bodies.iter_mut().zip(&mut samples) {
            let start = now();
            body();
            let end = now();
            wall.push(millis(end.wall - start.wall));
            cpu.push(millis(end.cpu - start.cpu));
        }
    }
    samples.map(|(wall, cpu)| Timing {
        samples: rounds,
        wall: Spread::of(wall),
        cpu: Spread::of(cpu),
    })
}

/// Fails if four times the input cost `ceiling` times the CPU time or more.
///
/// Linear work costs about 4x and quadratic work about 16x. Whatever disturbs a
/// run only adds to it, so the fastest runs are the closest to what the code
/// costs. Medians compared whichever runs were disturbed: they have reported 9x
/// for a linear parse, and 1.4x when it was the small runs that were held up.
pub fn assert_scales_linearly(what: &str, [small, large]: [Timing; 2], ceiling: f64) {
    assert!(small.cpu.fastest > 0.0, "{what}: the clock did not advance");
    let ratio = large.cpu.fastest / small.cpu.fastest;
    println!("{what}: 4x input cost {ratio:.2}x CPU time (small: {small}; large: {large})");
    assert!(
        ratio < ceiling,
        "{what}: 4x the input cost {ratio:.1}x the CPU time, over {ceiling:.1}x — that is \
         superlinear (small: {small}; large: {large})"
    );
}

/// One run for [`replay`]: milliseconds of work, and of being held up by
/// something the thread's CPU clock does not see.
#[derive(Debug, Clone, Copy)]
pub struct Run {
    pub cpu: f64,
    pub held_up: f64,
}

/// A run that nothing held up.
pub fn undisturbed(ms: f64) -> Run {
    Run {
        cpu: ms,
        held_up: 0.0,
    }
}

/// The [`Timing`] of each body when its timed runs are exactly as listed, after
/// a warm-up that must not count, on clocks that only the bodies move.
pub fn replay<const N: usize>(runs: [Vec<Run>; N]) -> [Timing; N] {
    let clock = Cell::new(Moment {
        wall: Duration::ZERO,
        cpu: Duration::ZERO,
    });
    let rounds = runs[0].len();
    let mut remaining = runs.map(|timed| std::iter::once(undisturbed(0.0)).chain(timed));
    let timings = time_millis_by(
        || clock.get(),
        rounds,
        remaining.each_mut().map(|runs| {
            Box::new(|| {
                let run = runs.next().expect("more runs than listed");
                let Moment { wall, cpu } = clock.get();
                clock.set(Moment {
                    wall: wall + Duration::from_secs_f64((run.cpu + run.held_up) / 1000.0),
                    cpu: cpu + Duration::from_secs_f64(run.cpu / 1000.0),
                });
            }) as Body<'_>
        }),
    );
    for mut runs in remaining {
        assert!(runs.next().is_none(), "fewer runs than listed");
    }
    timings
}

/// The [`Timing`] of undisturbed runs of exactly `samples` milliseconds.
pub fn timing_of(samples: &[f64]) -> Timing {
    let [timing] = replay([samples.iter().copied().map(undisturbed).collect()]);
    timing
}

/// One fast sample among slow ones, and a warm-up faster than any of them.
#[test]
fn timing_reports_the_fastest_and_worst_samples() {
    let Spread { fastest, worst, .. } = timing_of(&[40.0, 2.0, 41.0]).wall;
    assert_eq!((fastest, worst), (2.0, 41.0));
}

#[test]
fn timing_computes_median_and_p95_across_seven_samples() {
    assert_eq!(
        timing_of(&[45.0, 2.0, 16.0, 8.0, 20.0, 5.0, 12.0]).wall,
        Spread {
            fastest: 2.0,
            median: 12.0,
            p95: 45.0,
            worst: 45.0,
        }
    );
}

/// Seven samples cannot tell p95 from the worst sample, nor show the even-count
/// median; twenty separate both.
#[test]
fn timing_separates_p95_from_the_worst_of_twenty_samples() {
    let samples: Vec<f64> = (1..=20).rev().map(f64::from).collect();
    assert_eq!(
        timing_of(&samples).wall,
        Spread {
            fastest: 1.0,
            median: 10.5,
            p95: 19.0,
            worst: 20.0,
        }
    );
}

#[test]
fn twenty_is_the_fewest_samples_whose_p95_is_not_the_worst() {
    for n in 1..=100 {
        let samples: Vec<f64> = (1..=n).map(f64::from).collect();
        let timing = timing_of(&samples);
        assert_eq!(
            timing.cpu.p95 < timing.cpu.worst,
            timing.samples >= TAIL_SAMPLES,
            "{timing}"
        );
    }
}

#[test]
fn time_held_up_counts_on_the_wall_clock_only() {
    let held_up = Run {
        cpu: 3.0,
        held_up: 17.0,
    };
    let [timing] = replay([vec![held_up]]);
    assert_eq!((timing.wall.median, timing.cpu.median), (20.0, 3.0));
}

/// A clock that stood still, or a figure in seconds, would pass every budget.
/// A busy machine only lengthens a sleep, so this lower bound cannot flake.
#[test]
fn timing_reads_the_real_clock_in_milliseconds() {
    let sleep = Box::new(|| std::thread::sleep(Duration::from_millis(5)));
    let [timing] = Turn::take().time_millis(1, [sleep]);
    assert!(timing.wall.fastest > 1.0, "a 5ms sleep measured {timing}");
}

/// A CPU clock that runs slow would pass every gate without a word, so check it
/// against the wall: working until 1ms has passed there takes 1ms of CPU time,
/// except in a run that is suspended, which takes less. Under Rosetta the clock
/// counts about a fortieth, and this fails.
#[cfg(target_os = "macos")]
#[test]
fn cpu_time_keeps_pace_with_the_wall_while_working_and_stops_while_waiting() {
    let turn = Turn::take();
    let work = Box::new(|| {
        let start = Instant::now();
        while start.elapsed() < Duration::from_millis(1) {
            std::hint::spin_loop();
        }
    });
    let [work] = turn.time_millis(200, [work]);
    assert_cpu_clock_keeps_pace(&work);

    let sleep = Box::new(|| std::thread::sleep(Duration::from_millis(50)));
    let [sleep] = turn.time_millis(1, [sleep]);
    assert!(sleep.cpu.fastest < 5.0, "a 50ms sleep measured {sleep}");
}

/// Fails unless the CPU clock counted 1ms of work as the wall clock did.
///
/// Slow shows in the most any run took, because being suspended only lowers a
/// run. Fast shows in the median: the two clocks are read one after the other,
/// so an interrupt between the readings adds to one run's CPU time alone, while
/// a clock that is fast adds to them all.
fn assert_cpu_clock_keeps_pace(work: &Timing) {
    assert!(work.cpu.worst > 0.5, "1ms of work measured {work}");
    assert!(work.cpu.median <= work.wall.median * 1.01, "{work}");
}

/// 200 runs of 1ms on the wall, whose CPU times are `cpu`.
fn a_millisecond_of_work(cpu: impl Fn(usize) -> f64) -> Timing {
    Timing {
        samples: 200,
        wall: Spread::of(vec![1.0; 200]),
        cpu: Spread::of((0..200).map(cpu).collect()),
    }
}

/// A CI run failed on one reading of 1.017ms out of 200, its median 1.000ms.
#[test]
fn an_interrupt_between_the_two_clocks_does_not_make_the_cpu_clock_fast() {
    assert_cpu_clock_keeps_pace(&a_millisecond_of_work(
        |run| {
            if run == 7 {
                1.017
            } else {
                1.0
            }
        },
    ));
}

#[test]
#[should_panic(expected = "cpu median 1.020ms")]
fn a_cpu_clock_two_percent_fast_fails() {
    assert_cpu_clock_keeps_pace(&a_millisecond_of_work(|_| 1.02));
}

#[test]
#[should_panic(expected = "1ms of work measured")]
fn a_cpu_clock_that_counts_a_fortieth_fails() {
    assert_cpu_clock_keeps_pace(&a_millisecond_of_work(|_| 0.025));
}

#[test]
fn bodies_take_turns_within_each_round() {
    let order = std::cell::RefCell::new(String::new());
    let log = |name| {
        let order = &order;
        Box::new(move || order.borrow_mut().push(name)) as Body<'_>
    };
    let [_, _] = Turn::take().time_millis(3, [log('a'), log('b')]);
    assert_eq!(*order.borrow(), "abababab", "warm-up, then three rounds");
}

/// At 8 seconds a call, 20 samples would take 160: stop, and say so.
#[test]
#[should_panic(expected = "collected only 8 of 20 samples")]
fn a_runaway_body_fails_instead_of_being_judged_on_part_of_its_samples() {
    timing_of(&[8_000.0; TAIL_SAMPLES]);
}

/// CI job 155430799513 parsed 2,000 lines in 0.79ms and, by the median of five,
/// 8,000 lines in 7.14ms: 9.07x for a parse every other run put near 4x.
#[test]
fn a_busy_spell_does_not_fail_a_linear_parse() {
    let small = [0.79, 0.76, 0.79, 0.81, 0.80].map(undisturbed);
    let large = [0.0, 4.1, 4.3, 4.2, 0.1].map(|held_up| Run { cpu: 3.0, held_up });
    let [small, large] = replay([small.to_vec(), large.to_vec()]);
    let medians = large.wall.median / small.wall.median;
    assert!(medians > 8.0, "not the logged shape: {medians}");
    assert_scales_linearly("contended parse", [small, large], 8.0);
}

/// Runs of 100ms are suspended so often that none is left alone, so the fastest
/// on the wall clock is no refuge: a busy Mac measured 8x for this linear work.
#[test]
fn holding_up_every_large_run_does_not_fail_linear_work() {
    let small = vec![undisturbed(25.0); 5];
    let large = [110.0, 150.0, 130.0, 120.0, 180.0].map(|held_up| Run {
        cpu: 100.0,
        held_up,
    });
    let timings = replay([small, large.to_vec()]);
    assert!(timings[1].wall.fastest / timings[0].wall.fastest > 8.0);
    assert_scales_linearly("contended html prep", timings, 8.0);
}

/// The logged 1.40x came from small runs held up to 2.16ms. Under a median the
/// same delay hides a quadratic parse (0.75ms to 12ms) below the ceiling.
#[test]
#[should_panic(expected = "4x the input cost 16.0x the CPU time")]
fn a_busy_spell_does_not_hide_a_quadratic_parse() {
    let small = [1.41, 0.0, 1.45, 1.41, 0.02].map(|held_up| Run { cpu: 0.75, held_up });
    let timings = replay([small.to_vec(), vec![undisturbed(12.0); 5]]);
    let medians = timings[1].wall.median / timings[0].wall.median;
    assert!(medians < 8.0, "a median would catch it: {medians}");
    assert_scales_linearly("quadratic parse", timings, 8.0);
}

#[test]
#[should_panic(expected = "superlinear")]
fn a_cost_exactly_at_the_ceiling_fails() {
    let timings = [timing_of(&[1.0; 5]), timing_of(&[8.0; 5])];
    assert_scales_linearly("at the ceiling", timings, 8.0);
}
