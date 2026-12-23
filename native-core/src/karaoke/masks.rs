//! One track's stems, worked out a model segment at a time just ahead of where
//! the cut is asking, and let go of once it has passed them. Port of upstream
//! `TrackMasks.kt`.
//!
//! Window `k` covers [STEP_SECONDS] * k for ~7.8 s (the model's fixed segment),
//! so each overlaps the next by ~0.5 s. The edges of a segment are the least
//! trustworthy part of its stems, so a frame reads the earlier window until
//! [EDGE_SECONDS] into the overlap and the later one after.
//!
//! A device that falls behind (one heating up, or a seek) doesn't chase the
//! playhead through the window it is already in: it starts from the window the
//! playhead will be in by the time one is done, so the cut is back after one
//! gap instead of trailing from then on.
//!
//! `step` does one unit of work (or none) and is driven on the single
//! inference thread; `shares_at` is called from the audio thread. The windows
//! sit behind an RwLock that both take only briefly: the model run inside
//! `step` holds no lock the audio thread ever waits on.

use super::separator::{Stems, BINS, CHANNELS, HOP, RATE, STEMS};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering};
use std::sync::{Mutex, RwLock};

pub const STEP_SECONDS: f64 = 7.3;
pub const EDGE_SECONDS: f64 = 0.25;
pub const MODEL_RATE: f64 = RATE;
pub const MODEL_FPS: f64 = MODEL_RATE / HOP as f64;

pub struct Window {
    pub start_seconds: f64,
    pub stems: Stems,
}

impl Window {
    pub fn end_seconds(&self) -> f64 {
        self.start_seconds + self.stems.frames as f64 / MODEL_FPS
    }
}

pub enum TrackResult {
    Ready(Window),
    /// The audio for it isn't on disk yet.
    NotYet,
    PastEnd,
    Failed,
}

/// What the cut asks of a track's masks. Implemented by [`TrackMasks`]; the
/// voice holds one behind an `Arc` so a fake can be injected in tests.
pub trait ShareSource: Send + Sync {
    /// Fills `into` with each stem's share of every bin ([STEMS] runs of
    /// [BINS]) for `channel` of the frame centred on `track_sample` of a
    /// `sample_rate` stream, or returns false while that part isn't ready.
    fn shares_at(&self, track_sample: i64, sample_rate: u32, channel: usize, into: &mut [f32]) -> bool;

    /// Where the cut is when it has nothing to ask, so the stems are ready the
    /// moment a slider moves.
    fn playhead(&self, _seconds: f64) {}
}

pub struct TrackMasks {
    windows: RwLock<HashMap<i32, Window>>,
    wanted_bits: AtomicU64,
    last_index: AtomicI32,
    compute_bits: AtomicU64,
    failed: AtomicBool,
    /// Only ever locked by the inference thread inside `step`; the audio
    /// thread never touches it, so a long model run blocks nobody.
    compute: Mutex<Box<dyn FnMut(i32) -> TrackResult + Send>>,
}

impl TrackMasks {
    pub fn new(compute: impl FnMut(i32) -> TrackResult + Send + 'static) -> Self {
        Self {
            windows: RwLock::new(HashMap::new()),
            wanted_bits: AtomicU64::new(0.0f64.to_bits()),
            last_index: AtomicI32::new(i32::MAX),
            compute_bits: AtomicU64::new(0.0f64.to_bits()),
            failed: AtomicBool::new(false),
            compute: Mutex::new(Box::new(compute)),
        }
    }

    fn wanted(&self) -> f64 {
        f64::from_bits(self.wanted_bits.load(Ordering::Relaxed))
    }

    fn compute_seconds(&self) -> f64 {
        f64::from_bits(self.compute_bits.load(Ordering::Relaxed))
    }

    pub fn playhead_at(&self, seconds: f64) {
        self.wanted_bits.store(seconds.to_bits(), Ordering::Relaxed);
    }

    /// Whether the place the cut is at has its mask.
    pub fn ready(&self) -> bool {
        let windows = self.windows.read().unwrap();
        self.window_for(&windows, self.wanted()).is_some()
    }

    pub fn failed(&self) -> bool {
        self.failed.load(Ordering::Relaxed)
    }

    /// Nothing more to compute: every window to the end of the track is done.
    pub fn ended(&self) -> bool {
        let windows = self.windows.read().unwrap();
        let last = self.last_index.load(Ordering::Relaxed);
        !self
            .needed_indices(&windows)
            .any(|i| i <= last && !windows.contains_key(&i))
    }

    /// One window computed, or false when there was nothing to do (or nothing
    /// yet possible).
    pub fn step(&self) -> bool {
        if self.failed() {
            return false;
        }
        let playing = self.index_at(self.wanted());
        {
            let mut windows = self.windows.write().unwrap();
            let stale: Vec<i32> = windows.keys().filter(|k| **k < playing).copied().collect();
            for k in stale {
                windows.remove(&k);
            }
        }
        let index = {
            let windows = self.windows.read().unwrap();
            let last = self.last_index.load(Ordering::Relaxed);
            self.needed_indices(&windows)
                .into_iter()
                .find(|i| *i <= last && !windows.contains_key(i))
        };
        let Some(index) = index else {
            return false;
        };
        let began = std::time::Instant::now();
        let result = (self.compute.lock().unwrap())(index);
        match result {
            TrackResult::Ready(window) => {
                self.windows.write().unwrap().insert(index, window);
                self.compute_bits
                    .store(began.elapsed().as_secs_f64().to_bits(), Ordering::Relaxed);
                true
            }
            TrackResult::NotYet => false,
            TrackResult::PastEnd => {
                self.last_index.store(index - 1, Ordering::Relaxed);
                false
            }
            TrackResult::Failed => {
                self.failed.store(true, Ordering::Relaxed);
                false
            }
        }
    }

    /// The window under the cut and the two after it, ~15 s of song in hand;
    /// or, with the cut already past what is done, the three from where it
    /// will be once one more is.
    fn needed_indices(
        &self,
        windows: &HashMap<i32, Window>,
    ) -> std::ops::RangeInclusive<i32> {
        let wanted = self.wanted();
        let ahead = if self.window_for(windows, wanted).is_some() {
            0.0
        } else {
            self.compute_seconds()
        };
        let first = self.index_at(wanted + ahead);
        first..=first + 2
    }

    /// The window a frame at `seconds` reads, by index.
    fn index_at(&self, seconds: f64) -> i32 {
        let k = (seconds / STEP_SECONDS).floor() as i32;
        if k > 0 && seconds - k as f64 * STEP_SECONDS < EDGE_SECONDS {
            k - 1
        } else {
            k
        }
    }

    fn window_for<'a>(
        &self,
        windows: &'a HashMap<i32, Window>,
        seconds: f64,
    ) -> Option<&'a Window> {
        let k = (seconds / STEP_SECONDS).floor() as i32;
        let own = windows
            .get(&k)
            .filter(|w| seconds >= w.start_seconds && seconds < w.end_seconds());
        let earlier = windows.get(&(k - 1)).filter(|w| {
            seconds >= w.start_seconds && seconds < w.end_seconds() - EDGE_SECONDS
        });
        match (own, earlier) {
            (Some(own), earlier)
                if seconds - own.start_seconds >= EDGE_SECONDS || earlier.is_none() =>
            {
                Some(own)
            }
            (Some(_), Some(earlier)) => Some(earlier),
            (Some(own), None) => Some(own),
            (None, Some(earlier)) => Some(earlier),
            (None, None) => None,
        }
    }
}

impl ShareSource for TrackMasks {
    fn playhead(&self, seconds: f64) {
        self.playhead_at(seconds);
    }

    fn shares_at(&self, track_sample: i64, sample_rate: u32, channel: usize, into: &mut [f32]) -> bool {
        if track_sample < 0 || sample_rate == 0 || channel >= CHANNELS {
            return false;
        }
        let seconds = track_sample as f64 / sample_rate as f64;
        self.wanted_bits.store(seconds.to_bits(), Ordering::Relaxed);
        let windows = self.windows.read().unwrap();
        let Some(window) = self.window_for(&windows, seconds) else {
            return false;
        };
        let stems = &window.stems;
        let frame = ((seconds - window.start_seconds) * MODEL_FPS).round_ties_even() as i64;
        if frame < 0 || frame >= stems.frames as i64 {
            return false;
        }
        let frame = frame as usize;
        // The cut's bins are at the stream's rate, the model's at 44.1 kHz:
        // each takes the model bin nearest its frequency.
        let scale = sample_rate as f64 / MODEL_RATE;
        for bin in 0..BINS {
            let source = ((bin as f64 * scale + 0.5) as i64).min(BINS as i64 - 1) as usize;
            for stem in 0..STEMS {
                into[stem * BINS + bin] = stems.share(stem, channel, source, frame) as f32 / 255.0;
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    //! Port of upstream `TrackMasksTest.kt`.
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;

    const FRAMES: usize = 338;

    fn cells() -> Vec<u8> {
        vec![0u8; STEMS * CHANNELS * BINS * FRAMES]
    }

    /// A window whose every share holds `value`, tagging which window answered.
    fn window(_index: i32, value: u8, start: f64) -> Window {
        Window {
            start_seconds: start,
            stems: Stems {
                values: vec![value; STEMS * CHANNELS * BINS * FRAMES],
                frames: FRAMES,
            },
        }
    }

    fn answer(masks: &TrackMasks, seconds: f64, rate: u32) -> Option<i32> {
        let mut into = vec![0.0f32; STEMS * BINS];
        if !masks.shares_at((seconds * rate as f64) as i64, rate, 0, &mut into) {
            return None;
        }
        Some((into[0] * 255.0 + 0.5) as i32)
    }

    #[test]
    fn works_out_the_window_the_playhead_is_in_and_the_two_after_and_nothing_past_the_end() {
        let asked = Arc::new(Mutex::new(Vec::new()));
        let asked2 = asked.clone();
        let masks = TrackMasks::new(move |index| {
            asked2.lock().unwrap().push(index);
            if index < 3 {
                TrackResult::Ready(window(index, (index + 1) as u8, index as f64 * STEP_SECONDS))
            } else {
                TrackResult::PastEnd
            }
        });
        for _ in 0..6 {
            masks.step();
        }
        assert_eq!(*asked.lock().unwrap(), vec![0, 1, 2]);
        masks.playhead_at(25.0);
        for _ in 0..4 {
            masks.step();
        }
        assert_eq!(*asked.lock().unwrap(), vec![0, 1, 2, 3]);
        assert!(masks.ended());
    }

    #[test]
    fn reads_a_windows_middle_and_hands_over_a_moment_into_the_overlap() {
        let masks = TrackMasks::new(|index| {
            TrackResult::Ready(window(index, (index + 1) as u8, index as f64 * STEP_SECONDS))
        });
        for _ in 0..3 {
            masks.step();
        }
        assert_eq!(Some(1), answer(&masks, 5.0, 44_100));
        assert_eq!(
            Some(1),
            answer(&masks, STEP_SECONDS + EDGE_SECONDS - 0.1, 44_100)
        );
        assert_eq!(
            Some(2),
            answer(&masks, STEP_SECONDS + EDGE_SECONDS + 0.1, 44_100)
        );
    }

    #[test]
    fn lets_go_of_windows_behind_the_playhead() {
        let masks = TrackMasks::new(|index| {
            TrackResult::Ready(window(index, (index + 1) as u8, index as f64 * STEP_SECONDS))
        });
        for _ in 0..3 {
            masks.step();
        }
        masks.playhead_at(45.0);
        for _ in 0..3 {
            masks.step();
        }
        assert_eq!(None, answer(&masks, 5.0, 44_100));
        assert_eq!(Some(7), answer(&masks, 45.0, 44_100));
    }

    #[test]
    fn waits_for_audio_not_on_disk_yet_and_gives_up_on_a_model_that_fails() {
        let cached = Arc::new(AtomicBool::new(false));
        let cached2 = cached.clone();
        let masks = TrackMasks::new(move |index| {
            if !cached2.load(Ordering::Relaxed) {
                TrackResult::NotYet
            } else {
                TrackResult::Ready(window(index, (index + 1) as u8, index as f64 * STEP_SECONDS))
            }
        });
        masks.step();
        assert!(!masks.ready());
        cached.store(true, Ordering::Relaxed);
        masks.step();
        assert!(masks.ready());

        let broken = TrackMasks::new(|_| TrackResult::Failed);
        broken.step();
        assert!(broken.failed());
    }

    #[test]
    fn follows_a_windows_real_start_and_maps_bins_across_sample_rates() {
        // The decoder landed 0.5 s early; frame 0 is at 0.5 s of track time.
        // Stem 0, channel 0.
        let mut values = cells();
        for b in 0..BINS {
            values[b * FRAMES] = (b % 200) as u8;
        }
        let masks = TrackMasks::new(move |_| {
            TrackResult::Ready(Window {
                start_seconds: 0.5,
                stems: Stems {
                    values: values.clone(),
                    frames: FRAMES,
                },
            })
        });
        masks.step();
        let mut into = vec![0.0f32; STEMS * BINS];
        assert!(masks.shares_at(24_000, 48_000, 0, &mut into));
        // Sink bin 1000 at 48 kHz is model bin round(1000 * 48000 / 44100) = 1088.
        let expected = (1088 % 200) as f32 / 255.0;
        assert!(
            (into[1000] - expected).abs() < 1e-6,
            "into[1000] {} vs {expected}",
            into[1000]
        );
    }
}
