//! Duty-cycle pacing for background analysis.
//!
//! A transition plan, the Music Understanding decode and the lyrics feed are
//! background work: their result is wanted minutes before it is used. Run flat
//! out, each held a whole core for seconds, and beside the interface and the
//! mixer that put the app past 100% in Activity Monitor at every track change.
//! Paced, the same work runs at a fraction of a core and finishes a little
//! later. Nothing it computes changes; only when it rests.
//!
//! Pacing is per thread and only where an analysis entry point arms it, so the
//! audio render thread, which decodes through the same code, never rests here.
//! Work the armed thread waits on elsewhere (a model run on the inference pool,
//! a Neural Engine call) counts too, because the budget is wall time.

use std::cell::Cell;
use std::time::{Duration, Instant};

/// Work between checks before a rest is due. Short enough that a sampler
/// averaging over a second sees the duty cycle, not a burst.
const SLICE: Duration = Duration::from_millis(40);
/// One indivisible step (a model window) can run long; its rest is capped so
/// pacing never stalls an analysis for a noticeable stretch.
const LONGEST_REST: Duration = Duration::from_millis(1500);

/// The share of a core background analysis outside a plan may use.
pub(crate) const BACKGROUND_DUTY: f64 = 0.25;

/// The share while a song is about to end and its transition still has no plan.
/// Capped at 50% of one core so urgent transition planning still finishes well
/// within the 60 s window without stacking past 100% CPU alongside video/audio.
const HURRIED_DUTY: f64 = 0.5;
static HURRIED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Whether the result is needed soon rather than minutes from now.
#[allow(dead_code)]
pub(crate) fn hurry(needed_soon: bool) {
    HURRIED.store(needed_soon, std::sync::atomic::Ordering::Relaxed);
}

/// Scoped RAII guard for `HURRIED` so urgent transition pacing never leaks
/// into subsequent decodes, alignments, or loudness scans.
pub(crate) struct HurryGuard {
    previous: bool,
}

impl HurryGuard {
    pub(crate) fn enter(needed_soon: bool) -> Self {
        let previous = HURRIED.swap(needed_soon, std::sync::atomic::Ordering::Relaxed);
        Self { previous }
    }
}

impl Drop for HurryGuard {
    fn drop(&mut self) {
        HURRIED.store(self.previous, std::sync::atomic::Ordering::Relaxed);
    }
}

thread_local! {
    /// (duty, start of the current work slice) while armed on this thread.
    static STATE: Cell<Option<(f64, Instant)>> = const { Cell::new(None) };
}

/// Arms pacing on the calling thread until dropped. `None` leaves the thread
/// unpaced (the Performance tier). Nesting restores the outer setting.
pub(crate) struct Paced {
    previous: Option<(f64, Instant)>,
    _thread_bound: std::marker::PhantomData<std::rc::Rc<()>>,
}

impl Paced {
    pub(crate) fn arm(duty: Option<f64>) -> Self {
        let next = duty
            .filter(|d| d.is_finite() && *d > 0.0 && *d < 1.0)
            .map(|d| (d, Instant::now()));
        let previous = STATE.with(|state| state.replace(next));
        Self { previous, _thread_bound: std::marker::PhantomData }
    }
}

impl Drop for Paced {
    fn drop(&mut self) {
        STATE.with(|state| state.set(self.previous));
    }
}

/// Whether pacing is currently armed on this thread.
#[inline]
pub(crate) fn is_armed() -> bool {
    STATE.with(|state| state.get().is_some())
}

fn unhurried_with(background_paced: bool, armed: bool, hurried: bool) -> bool {
    background_paced || (armed && !hurried)
}

fn effective_duty(armed: f64, background_paced: bool, hurried: bool) -> f64 {
    if background_paced {
        armed.min(BACKGROUND_DUTY)
    } else if hurried {
        armed.max(HURRIED_DUTY)
    } else {
        armed
    }
}

/// Whether this thread's work is being spread out, and nothing is waiting on it.
pub(crate) fn unhurried() -> bool {
    unhurried_with(
        crate::analyzer::models::is_paced(),
        is_armed(),
        HURRIED.load(std::sync::atomic::Ordering::Relaxed),
    )
}

/// Called from hot loops. Unarmed it is one thread-local read; armed, once a
/// slice of work has passed, it sleeps long enough to hold the duty cycle.
#[inline]
pub(crate) fn tick() {
    STATE.with(|state| {
        let Some((armed, start)) = state.get() else { return };
        let worked = start.elapsed();
        if worked < SLICE {
            return;
        }
        // In the background on iOS, never let `HURRIED` push CPU usage toward
        // the system's 80%/60s background CPU termination threshold.
        let duty = effective_duty(
            armed,
            crate::analyzer::models::is_paced(),
            HURRIED.load(std::sync::atomic::Ordering::Relaxed),
        );
        let rest = worked.mul_f64((1.0 - duty) / duty).min(LONGEST_REST);
        std::thread::sleep(rest);
        state.set(Some((armed, Instant::now())));
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unarmed_threads_never_rest() {
        let start = Instant::now();
        for _ in 0..100_000 {
            tick();
        }
        assert!(start.elapsed() < Duration::from_millis(50));
    }

    #[test]
    fn armed_work_rests_to_its_duty_and_disarms_on_drop() {
        let busy = |until: Instant| while Instant::now() < until {};
        {
            let _paced = Paced::arm(Some(0.5));
            let start = Instant::now();
            let mut worked = Duration::ZERO;
            while worked < Duration::from_millis(200) {
                let step = Instant::now();
                busy(step + Duration::from_millis(5));
                worked += step.elapsed();
                tick();
            }
            let wall = start.elapsed();
            // Half duty: about as long resting as working.
            assert!(wall >= Duration::from_millis(330), "{wall:?}");
        }
        assert!(STATE.with(|s| s.get()).is_none());
    }

    #[test]
    fn performance_tier_is_unpaced() {
        let _paced = Paced::arm(None);
        assert!(STATE.with(|s| s.get()).is_none());
    }

    #[test]
    fn background_pacing_ignores_hurry() {
        assert!(unhurried_with(true, true, true));
        assert!(unhurried_with(true, false, true));
        assert!(!unhurried_with(false, true, true));
        assert!((effective_duty(0.5, true, true) - BACKGROUND_DUTY).abs() < 1e-9);
        assert!((effective_duty(0.15, true, true) - 0.15).abs() < 1e-9);
        assert!((effective_duty(0.5, false, true) - HURRIED_DUTY).abs() < 1e-9);
    }
}
