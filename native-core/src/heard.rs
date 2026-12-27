//! The clock of what is actually coming out of the speaker.
//!
//! The mixer works ahead of the listener twice over: it keeps a quarter of a
//! second queued, and the device holds each buffer for a while before it
//! sounds. Anything drawn against the music, such as a video's picture or a
//! lyric, has to follow the sound itself, so the mixer says where its rendered
//! audio ends, the device callback says when what it took will have been
//! heard, and a reader works back from the two.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};

/// A reading this far behind the last one is a jump nobody announced, not the
/// clock waiting for its sound, and is believed.
const MAX_WAIT_SECONDS: f64 = 2.5;

#[derive(Clone, Copy)]
struct Anchor {
    /// Song position just after the last frame in the ring.
    end: f64,
    /// Song seconds per second of output.
    rate: f64,
    sample_rate: f64,
    /// The clock never reads earlier than this: where the song last jumped to
    /// or was resumed from, then the latest position read since.
    floor: f64,
    /// Reads stay on `floor` until the mixer next says where it is.
    held: bool,
    /// Seeks asked for that the mixer has not got to. What it says until then
    /// is about the place being left.
    seeks: u32,
}

pub struct HeardClock {
    anchor: Mutex<Anchor>,
    /// When the last frame the device took will have been heard, in
    /// microseconds of `origin()`.
    heard_until: AtomicU64,
    /// Microseconds of music a stopped device is holding, or `MOVING` while it
    /// plays and `heard_until` counts them down.
    resting: AtomicU64,
    /// The longest delay the present route can have, in microseconds, and what
    /// to put in the place of a longer one. iOS has said two seconds of a
    /// Bluetooth headset, and a picture that believed it ran two seconds
    /// behind the song.
    longest_delay: AtomicU64,
    usual_delay: AtomicU64,
    /// The last impossible delay the device gave, and whether it was logged.
    refused: AtomicU64,
    refusal_logged: AtomicU64,
}

const MOVING: u64 = u64::MAX;

fn origin() -> Instant {
    static ORIGIN: OnceLock<Instant> = OnceLock::new();
    *ORIGIN.get_or_init(Instant::now)
}

fn micros(at: Instant) -> u64 {
    at.saturating_duration_since(origin()).as_micros() as u64
}

impl HeardClock {
    pub fn new() -> Self {
        // Started here so the audio callback never has to.
        origin();
        Self {
            anchor: Mutex::new(Anchor { end: 0.0, rate: 1.0, sample_rate: 0.0, floor: 0.0, held: true, seeks: 0 }),
            heard_until: AtomicU64::new(0),
            resting: AtomicU64::new(MOVING),
            longest_delay: AtomicU64::new(u64::MAX),
            usual_delay: AtomicU64::new(0),
            refused: AtomicU64::new(0),
            refusal_logged: AtomicU64::new(0),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Anchor> {
        self.anchor.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// The mixer: the ring now ends at `end`.
    pub fn publish(&self, end: f64, rate: f64, sample_rate: u32) {
        let mut anchor = self.lock();
        if anchor.seeks > 0 {
            return;
        }
        anchor.end = end;
        anchor.rate = rate;
        anchor.sample_rate = sample_rate as f64;
        anchor.held = false;
    }

    /// The song jumped to `at`, or another song starts there: wait on it until
    /// its sound arrives.
    pub fn jump(&self, at: f64) {
        let mut anchor = self.lock();
        anchor.floor = at.max(0.0);
        anchor.held = true;
    }

    /// A seek to `at` was asked for; the mixer answers with `seek_done`.
    pub fn seek_asked(&self, at: f64) {
        self.jump(at);
        self.lock().seeks += 1;
    }

    pub fn seek_done(&self) {
        let mut anchor = self.lock();
        anchor.seeks = anchor.seeks.saturating_sub(1);
    }

    /// Playback is starting again from rest. The clock stays where it stopped
    /// until the device has really made a sound.
    pub fn resume(&self, buffered_frames: u64) {
        self.read(buffered_frames);
    }

    /// The device callback: it took `frames` of music, the first of which
    /// sounds after `delay`.
    pub fn took(&self, now: Instant, delay: Duration, frames: usize, sample_rate: u32) {
        let delay = self.believable(delay);
        let length = Duration::from_secs_f64(frames as f64 / sample_rate.max(1) as f64);
        self.holds(now, delay + length, true);
    }

    /// What the present route usually holds and the longest it can. A longest
    /// of zero believes the device, for a route such as AirPlay that may
    /// really hold seconds.
    pub fn set_route_delay(&self, usual: f64, longest: f64) {
        let micros = |seconds: f64| (seconds.max(0.0) * 1_000_000.0) as u64;
        self.usual_delay.store(micros(usual), Ordering::Release);
        self.longest_delay.store(if longest > 0.0 { micros(longest) } else { u64::MAX }, Ordering::Release);
    }

    /// Runs in the device callback: no locks, no logging.
    fn believable(&self, delay: Duration) -> Duration {
        let given = delay.as_micros() as u64;
        if given <= self.longest_delay.load(Ordering::Acquire) {
            return delay;
        }
        self.refused.store(given, Ordering::Relaxed);
        Duration::from_micros(self.usual_delay.load(Ordering::Acquire))
    }

    /// An output with a long queue of its own: it holds `queue` of music, and
    /// is either playing it or stopped on it.
    pub fn holds(&self, now: Instant, queue: Duration, moving: bool) {
        if moving {
            self.heard_until.store(micros(now + queue), Ordering::Release);
            self.resting.store(MOVING, Ordering::Release);
        } else {
            self.resting.store(queue.as_micros() as u64, Ordering::Release);
        }
    }

    pub fn read(&self, buffered_frames: u64) -> f64 {
        let refused = self.refused.load(Ordering::Relaxed);
        if refused != self.refusal_logged.swap(refused, Ordering::Relaxed) {
            log::warn!(
                "the device says it holds {:.2} s of sound; using {:.2} s",
                refused as f64 / 1_000_000.0,
                self.usual_delay.load(Ordering::Relaxed) as f64 / 1_000_000.0
            );
        }
        self.read_at(buffered_frames, Instant::now())
    }

    fn read_at(&self, buffered_frames: u64, now: Instant) -> f64 {
        let mut anchor = self.lock();
        if anchor.held || anchor.sample_rate <= 0.0 {
            return anchor.floor;
        }
        let queued = buffered_frames as f64 / anchor.sample_rate;
        let in_device = match self.resting.load(Ordering::Acquire) {
            MOVING => self.heard_until.load(Ordering::Acquire).saturating_sub(micros(now)),
            held => held,
        } as f64
            / 1_000_000.0;
        let heard = (anchor.end - (queued + in_device) * anchor.rate).max(0.0);
        if heard > anchor.floor || anchor.floor - heard > MAX_WAIT_SECONDS {
            anchor.floor = heard;
        }
        anchor.floor
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: u32 = 48_000;
    const DELAY: Duration = Duration::from_millis(40);

    fn near(a: f64, b: f64) {
        assert!((a - b).abs() < 0.001, "{a} is not {b}");
    }

    #[test]
    fn the_queue_and_the_device_are_both_taken_off() {
        let clock = HeardClock::new();
        let now = Instant::now();
        clock.publish(10.0, 1.0, RATE);
        clock.took(now, DELAY, 480, RATE);
        // 250 ms queued, 40 ms of device, 10 ms of buffer.
        near(clock.read_at(12_000, now), 9.70);
        near(clock.read_at(12_000, now + Duration::from_millis(5)), 9.705);
    }

    #[test]
    fn an_impossible_delay_is_believed_only_where_it_can_be_true() {
        let clock = HeardClock::new();
        let now = Instant::now();
        let long = Duration::from_millis(2_020);
        clock.publish(10.0, 1.0, RATE);
        // AirPlay, or a route nobody described.
        clock.took(now, long, 480, RATE);
        near(clock.read_at(12_000, now), 7.72);
        // A Bluetooth headset.
        clock.set_route_delay(0.18, 0.6);
        clock.took(now, long, 480, RATE);
        near(clock.read_at(12_000, now), 9.56);
        // What it says is used while it is possible.
        clock.took(now, Duration::from_millis(160), 480, RATE);
        near(clock.read_at(12_000, now), 9.58);
        // The speaker, with the headset's figure not yet replaced.
        let later = now + Duration::from_secs(1);
        clock.jump(9.0);
        clock.publish(10.0, 1.0, RATE);
        clock.set_route_delay(0.04, 0.12);
        clock.took(later, Duration::from_millis(180), 480, RATE);
        near(clock.read_at(12_000, later), 9.70);
    }

    #[test]
    fn speed_scales_what_is_still_to_come() {
        let clock = HeardClock::new();
        let now = Instant::now();
        clock.publish(10.0, 2.0, RATE);
        clock.took(now, DELAY, 480, RATE);
        near(clock.read_at(12_000, now), 9.40);
    }

    #[test]
    fn a_resume_waits_for_the_sound() {
        let clock = HeardClock::new();
        let start = Instant::now();
        clock.publish(10.0, 1.0, RATE);
        clock.took(start, DELAY, 480, RATE);
        // Long paused: the device has played out what it had.
        let later = start + Duration::from_secs(5);
        near(clock.read_at(12_000, later), 9.75);
        // Still nothing taken: it does not run on.
        near(clock.read_at(12_000, later + Duration::from_millis(300)), 9.75);
        // The first buffer is taken, but not yet heard.
        let first = later + Duration::from_millis(400);
        clock.took(first, DELAY, 480, RATE);
        near(clock.read_at(11_520, first), 9.75);
        near(clock.read_at(11_520, first + DELAY), 9.75);
        near(clock.read_at(11_520, first + DELAY + Duration::from_millis(10)), 9.76);
    }

    #[test]
    fn a_long_queue_stands_still_while_the_device_is_stopped() {
        let clock = HeardClock::new();
        let now = Instant::now();
        let queue = Duration::from_millis(360);
        clock.publish(10.0, 1.0, RATE);
        // Starting: queued, but the device has not begun.
        clock.holds(now, queue, false);
        near(clock.read_at(12_000, now + Duration::from_millis(100)), 9.39);
        clock.holds(now, queue, true);
        near(clock.read_at(12_000, now + Duration::from_millis(100)), 9.49);
        // Paused with 260 ms still inside it.
        clock.holds(now, Duration::from_millis(260), false);
        near(clock.read_at(12_000, now + Duration::from_secs(5)), 9.49);
        // Back on the ordinary output.
        let later = now + Duration::from_secs(6);
        clock.took(later, DELAY, 480, RATE);
        near(clock.read_at(12_000, later), 9.70);
    }

    #[test]
    fn a_new_song_waits_behind_the_one_still_queued() {
        let clock = HeardClock::new();
        let now = Instant::now();
        clock.publish(200.0, 1.0, RATE);
        clock.took(now, Duration::ZERO, 0, RATE);
        near(clock.read_at(12_000, now), 199.75);
        clock.jump(30.0);
        near(clock.read_at(12_000, now), 30.0);
        // 100 ms of it rendered behind 150 ms of the old song.
        clock.publish(30.1, 1.0, RATE);
        near(clock.read_at(12_000, now), 30.0);
        clock.publish(30.3, 1.0, RATE);
        near(clock.read_at(12_000, now), 30.05);
    }

    #[test]
    fn a_seek_is_followed_from_the_moment_it_is_asked_for() {
        let clock = HeardClock::new();
        let now = Instant::now();
        clock.publish(100.0, 1.0, RATE);
        clock.seek_asked(40.0);
        // The mixer has not got to it yet.
        clock.publish(100.01, 1.0, RATE);
        near(clock.read_at(0, now), 40.0);
        clock.seek_done();
        clock.publish(40.2, 1.0, RATE);
        near(clock.read_at(4_800, now), 40.1);
    }

    #[test]
    fn a_seek_back_is_followed() {
        let clock = HeardClock::new();
        let now = Instant::now();
        clock.publish(100.0, 1.0, RATE);
        near(clock.read_at(0, now), 100.0);
        clock.jump(99.0);
        clock.publish(99.0, 1.0, RATE);
        near(clock.read_at(0, now), 99.0);
        // Even one nobody announced.
        clock.publish(20.0, 1.0, RATE);
        near(clock.read_at(0, now), 20.0);
    }
}
