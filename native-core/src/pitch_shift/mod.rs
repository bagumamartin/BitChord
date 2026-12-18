//! Pitch shifting — semitone transposition without tempo change.
//!
//! ## Why this exists
//!
//! The listener's speed control ([`crate::time_stretch`]) changes tempo while
//! preserving pitch. Its mirror — changing pitch while preserving tempo — is
//! what a "Speed & Pitch" sheet needs for key matching, vocal range
//! accommodation, or simply listening to a record in a different key.
//!
//! ## The algorithm
//!
//! Pitch shift is a tempo change followed by a resample that cancels the
//! tempo change while keeping the pitch change:
//!
//! 1. **WSOLA time-stretch at rate `1/ratio`, running at `device_rate`.**
//!    WSOLA preserves pitch, so this yields a `ratio`× longer copy of the
//!    input that sounds identical to the original — same pitch, `ratio`×
//!    the duration.
//! 2. **One resample from `device_rate` to `device_rate / ratio`.** The
//!    resampler's output is played at `device_rate`, not at its nominal
//!    output rate, and that mismatch is the pitch shift: the waveform is
//!    compressed `ratio`× in time, so it sounds `ratio`× higher, and its
//!    sample count drops by `ratio` — exactly the samples the stretch added.
//!
//! Net effect: pitch × `ratio`, tempo × 1. At `ratio = 1.0` both stages are
//! passthrough and the stage is bypassed entirely (`None` in the voice).
//!
//! ## Why the stretch runs first, at device rate
//!
//! The stretcher always sees the original recording, at the original pitch,
//! at the device rate — the same operating point every other WSOLA stage in
//! the engine runs at, so its frame and search window keep their designed
//! meaning (85 ms frames; a 25 ms search radius that covers a 20 Hz cycle)
//! at any ratio. Run after the resample instead, it would see pitch-shifted
//! material: at negative shifts the bass cycles lengthen past the search
//! window and the "pitch-preserving" stretch would wobble the low notes it
//! exists to protect. The resample that performs the actual pitch shift is
//! frequency-agnostic — soxr's anti-alias filter handles whatever the
//! stretch hands it.
//!
//! ## Why a self-contained stage rather than folding into the voice's resampler
//!
//! The voice's main [`StreamResampler`] converts source rate to device rate.
//! Folding pitch into it would couple the pitch ratio to the source/device
//! rate pair, so a route change (AirPods connect) or a source swap would need
//! to recompute the pitch stage's rates as a side effect. A self-contained
//! stage with a device-rate → device-rate interface keeps pitch independent
//! of every other rate in the system.
//!
//! ## Latency
//!
//! The stretch holds `frame + search` input samples (about 110 ms at 48 kHz)
//! and the resampler adds its group delay. The stretch rate (`1/ratio`) is
//! the exact inverse of the resample's count ratio, so held input samples map
//! one-to-one onto device-rate output frames: both readings are already in
//! device frames and [`PitchShifter::latency_frames`] simply sums them. The
//! voice subtracts the total from the published playhead, same as the
//! existing stretch stages.

use crate::decode::resampler::StreamResampler;
use crate::time_stretch::TimeStretch;

/// Semitone range the sheet exposes. Matches the task spec: ±12.
pub const MAX_SEMITONES: f32 = 12.0;

/// Converts semitones to a linear pitch ratio: `2^(semitones/12)`.
pub fn semitones_to_ratio(semitones: f32) -> f64 {
    2f64.powf((semitones.clamp(-MAX_SEMITONES, MAX_SEMITONES)) as f64 / 12.0)
}

/// The resampler's output rate for `ratio`: `device_rate / ratio`, rounded
/// to whole Hz. The rounding moves the pitch by well under a cent at any
/// audio rate.
fn resampler_output_rate(device_rate: u32, ratio: f64) -> u32 {
    ((device_rate as f64 / ratio).round() as u32).max(1)
}

/// A pitch-shifting stage with a device-rate → device-rate interface.
///
/// Internally: WSOLA stretch at `1/ratio` running at `device_rate`, then one
/// resample to `device_rate / ratio` whose output is played at `device_rate`.
/// At `ratio == 1.0` the caller should hold `None` rather than an instance —
/// every stage is passthrough at unity and the bypass is free.
pub struct PitchShifter {
    /// WSOLA at rate `1/ratio`, running at `device_rate` on the original
    /// signal. Stretches the stream by `ratio` while preserving pitch.
    stretcher: TimeStretch,
    /// `device_rate` → `device_rate / ratio`. Played at `device_rate`, its
    /// output sounds `ratio`× higher and holds `1/ratio`× the samples —
    /// cancelling the stretch's tempo change while keeping the pitch shift.
    resampler: StreamResampler,
    ratio: f64,
    device_rate: u32,
}

impl PitchShifter {
    /// Creates a pitch shifter for `semitones` at `device_rate`.
    ///
    /// Returns `None` when the semitone value is effectively zero — the
    /// neutral case costs nothing.
    pub fn new(semitones: f32, device_rate: u32) -> Option<Self> {
        let semitones = semitones.clamp(-MAX_SEMITONES, MAX_SEMITONES);
        if semitones.abs() < 1e-4 {
            return None;
        }
        let ratio = semitones_to_ratio(semitones);
        Some(Self {
            stretcher: TimeStretch::with_sample_rate(1.0 / ratio, device_rate),
            resampler: StreamResampler::stereo(device_rate, resampler_output_rate(device_rate, ratio)),
            ratio,
            device_rate,
        })
    }

    /// Changes the pitch shift mid-stream. Rebuilds the internal stages;
    /// the overlap-add state does not carry across a ratio change, so the
    /// caller should expect a brief crossfade rather than a glide.
    pub fn set_semitones(&mut self, semitones: f32, device_rate: u32) {
        let semitones = semitones.clamp(-MAX_SEMITONES, MAX_SEMITONES);
        if semitones.abs() < 1e-4 {
            // Caller drops the stage on neutral; nothing to do here.
            return;
        }
        let ratio = semitones_to_ratio(semitones);
        if (ratio - self.ratio).abs() < 1e-6 && device_rate == self.device_rate {
            return;
        }
        self.stretcher = TimeStretch::with_sample_rate(1.0 / ratio, device_rate);
        self.resampler = StreamResampler::stereo(device_rate, resampler_output_rate(device_rate, ratio));
        self.ratio = ratio;
        self.device_rate = device_rate;
    }

    /// The current pitch ratio (`2^(semitones/12)`).
    pub fn ratio(&self) -> f64 {
        self.ratio
    }

    /// Total latency in device-domain frames: the stretch's held input plus
    /// the resampler's group delay. Both readings are already in device
    /// frames — the stretcher's input is the device-rate signal and the
    /// resampler's output is played at the device rate — and because the
    /// stretch rate is the exact inverse of the resample's count ratio,
    /// held input samples map one-to-one onto output frames.
    pub fn latency_frames(&self) -> f64 {
        self.stretcher.latency_frames() + self.resampler.delay_frames()
    }

    /// Consumes interleaved stereo input at `device_rate` and returns
    /// whatever pitch-shifted output at `device_rate` is ready. May be
    /// empty while the stage primes.
    pub fn process_and_take(&mut self, input: &[f32]) -> Vec<f32> {
        let stretched = self.stretcher.process_and_take(input);
        if stretched.is_empty() {
            return Vec::new();
        }
        self.resampler.process(&stretched)
    }

    /// Finishes the stream: drains the stretch, pushes the tail through the
    /// resampler, and drains that too, so no held audio is lost. A second
    /// call returns nothing.
    pub fn flush(&mut self) -> Vec<f32> {
        self.stretcher.flush();
        let tail = self.stretcher.take();
        if tail.is_empty() {
            return self.resampler.flush();
        }
        let mut out = self.resampler.process(&tail);
        out.extend(self.resampler.flush());
        out
    }

    /// Resets all internal state (seek, track change). The stage stays
    /// engaged at the same ratio.
    pub fn reset(&mut self) {
        self.resampler.reset();
        self.stretcher = TimeStretch::with_sample_rate(1.0 / self.ratio, self.device_rate);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A stereo sine at `freq` Hz, `frames` long, at 48 kHz.
    fn tone(freq: f64, frames: usize, rate: u32) -> Vec<f32> {
        (0..frames * 2)
            .map(|i| {
                let t = (i / 2) as f64 / rate as f64;
                (0.5 * (2.0 * std::f64::consts::PI * freq * t).sin()) as f32
            })
            .collect()
    }

    /// Estimates the dominant frequency via zero-crossing rate on the left
    /// channel. Good enough to verify a semitone shift on a pure tone.
    fn dominant_freq(samples: &[f32], rate: u32) -> f64 {
        let left: Vec<f32> = samples.chunks_exact(2).map(|c| c[0]).collect();
        let mut crossings = 0usize;
        for w in left.windows(2) {
            if w[0] < 0.0 && w[1] >= 0.0 {
                crossings += 1;
            }
        }
        let seconds = left.len() as f64 / rate as f64;
        if seconds <= 0.0 {
            return 0.0;
        }
        crossings as f64 / seconds
    }

    /// Renders `input` through a fresh shifter at 48 kHz in `chunk_frames`-sized
    /// pieces (0 means one whole-buffer call), then flushes.
    fn render(semitones: f32, input: &[f32], chunk_frames: usize) -> Vec<f32> {
        let mut shifter = PitchShifter::new(semitones, 48_000).unwrap();
        let mut out = Vec::new();
        if chunk_frames == 0 {
            out.extend(shifter.process_and_take(input));
        } else {
            for chunk in input.chunks(chunk_frames * 2) {
                out.extend(shifter.process_and_take(chunk));
            }
        }
        out.extend(shifter.flush());
        out
    }

    #[test]
    fn neutral_semitones_returns_none() {
        assert!(PitchShifter::new(0.0, 48_000).is_none());
        assert!(PitchShifter::new(1e-5, 48_000).is_none());
        assert!(PitchShifter::new(-1e-5, 48_000).is_none());
    }

    #[test]
    fn semitones_clamp_to_plus_or_minus_twelve() {
        assert!(PitchShifter::new(24.0, 48_000).is_some());
        assert!(PitchShifter::new(-24.0, 48_000).is_some());
        let shifter = PitchShifter::new(24.0, 48_000).unwrap();
        // +24 clamped to +12 → ratio = 2.0
        assert!((shifter.ratio() - 2.0).abs() < 1e-6);
    }

    #[test]
    fn semitones_to_ratio_is_twelve_tet() {
        assert!((semitones_to_ratio(0.0) - 1.0).abs() < 1e-12);
        assert!((semitones_to_ratio(12.0) - 2.0).abs() < 1e-12);
        assert!((semitones_to_ratio(-12.0) - 0.5).abs() < 1e-12);
        assert!((semitones_to_ratio(7.0) - 2f64.powf(7.0 / 12.0)).abs() < 1e-12);
    }

    #[test]
    fn pitch_up_one_octave_doubles_frequency() {
        const RATE: u32 = 48_000;
        // Two seconds of input, mirroring the down-octave test: the stage
        // holds ~110 ms and the flush drains that tail at unity, so one
        // second in yields slightly under one second out — a one-second skip
        // would leave no measurement window at all.
        let input = tone(440.0, RATE as usize * 2, RATE); // 2 seconds of A4
        let mut shifter = PitchShifter::new(12.0, RATE).unwrap();
        let mut output = Vec::new();
        // Feed in chunks the way the voice pull loop does.
        for chunk in input.chunks(512 * 2) {
            output.extend(shifter.process_and_take(chunk));
        }
        output.extend(shifter.flush());
        // Skip the priming transient; measure the steady state.
        let skip = RATE as usize; // 1 second in
        let measured = dominant_freq(&output[skip * 2..], RATE);
        // +12 semitones = 2× frequency = 880 Hz. Allow 5% for zero-crossing
        // quantisation and WSOLA frame boundaries.
        assert!(
            (measured - 880.0).abs() < 44.0,
            "expected ~880 Hz, got {measured:.1} Hz"
        );
    }

    #[test]
    fn pitch_down_one_octave_halves_frequency() {
        const RATE: u32 = 48_000;
        let input = tone(440.0, RATE as usize * 2, RATE); // 2 seconds of A4
        let mut shifter = PitchShifter::new(-12.0, RATE).unwrap();
        let mut output = Vec::new();
        for chunk in input.chunks(512 * 2) {
            output.extend(shifter.process_and_take(chunk));
        }
        output.extend(shifter.flush());
        let skip = RATE as usize;
        let measured = dominant_freq(&output[skip * 2..], RATE);
        // −12 semitones = 0.5× frequency = 220 Hz.
        assert!(
            (measured - 220.0).abs() < 22.0,
            "expected ~220 Hz, got {measured:.1} Hz"
        );
    }

    #[test]
    fn tempo_is_preserved() {
        const RATE: u32 = 48_000;
        // 2 seconds of input should produce approximately 2 seconds of
        // output (within the WSOLA latency window).
        let input = tone(440.0, RATE as usize * 2, RATE);
        let mut shifter = PitchShifter::new(7.0, RATE).unwrap();
        let mut output = Vec::new();
        for chunk in input.chunks(512 * 2) {
            output.extend(shifter.process_and_take(chunk));
        }
        output.extend(shifter.flush());
        let input_frames = input.len() / 2;
        let output_frames = output.len() / 2;
        // Allow ±15% for WSOLA frame alignment and resampler padding.
        let ratio = output_frames as f64 / input_frames as f64;
        assert!(
            (ratio - 1.0).abs() < 0.15,
            "tempo changed: {input_frames} → {output_frames} frames (ratio {ratio:.3})"
        );
    }

    #[test]
    fn reset_clears_state_and_keeps_ratio() {
        const RATE: u32 = 48_000;
        let mut shifter = PitchShifter::new(5.0, RATE).unwrap();
        let ratio_before = shifter.ratio();
        let input = tone(440.0, 4096, RATE);
        let _ = shifter.process_and_take(&input);
        shifter.reset();
        assert!((shifter.ratio() - ratio_before).abs() < 1e-12);
        // After reset the stage should still produce output.
        let output = shifter.process_and_take(&input);
        // May be empty on the first call after reset (priming), but must not
        // panic.
        let _ = output;
    }

    #[test]
    fn chunked_streaming_matches_the_whole_buffer() {
        // The voice pulls in device-sized pieces; the DSP must not care how
        // the input is chopped up.
        const RATE: u32 = 48_000;
        let input = tone(440.0, RATE as usize / 2, RATE);
        let whole = render(7.0, &input, 0);
        for chunk in [7usize, 512, 4096] {
            let streamed = render(7.0, &input, chunk);
            assert_eq!(
                streamed.len(),
                whole.len(),
                "chunk {chunk} changed the output length"
            );
            let max_diff = streamed
                .iter()
                .zip(whole.iter())
                .map(|(a, b)| (a - b).abs())
                .fold(0.0f32, f32::max);
            assert!(
                max_diff < 1e-3,
                "chunk {chunk} diverged from the whole buffer by {max_diff}"
            );
        }
    }

    #[test]
    fn chunked_pitch_shift_hits_the_target_frequency() {
        // Regression for the former two-resampler design, whose resamples
        // cancelled: +12 came out at 440 Hz and the tempo ran ~1.47×.
        const RATE: u32 = 48_000;
        for (semitones, expected) in [
            (12.0f32, 880.0f64),
            (-12.0, 220.0),
            (7.0, 440.0 * 2f64.powf(7.0 / 12.0)),
            (-5.0, 440.0 * 2f64.powf(-5.0 / 12.0)),
        ] {
            // 384-frame chunks: not a multiple of the WSOLA frame, the way a
            // device pull buffer arrives.
            let input = tone(440.0, RATE as usize * 2, RATE);
            let output = render(semitones, &input, 384);
            let frames = output.len() / 2;
            let input_frames = RATE as usize * 2;
            // Tempo: the flush tail drains at unity, so allow the same slack
            // the existing tempo test allows.
            let ratio = frames as f64 / input_frames as f64;
            assert!(
                (ratio - 1.0).abs() < 0.15,
                "semitones {semitones}: tempo changed, {input_frames} → {frames} frames (ratio {ratio:.3})"
            );
            // Pitch: skip the priming transient and the flush tail, measure
            // the steady state in between.
            let start = RATE as usize;
            let end = frames - RATE as usize / 2;
            assert!(
                end > start,
                "semitones {semitones}: only {frames} frames of output"
            );
            let measured = dominant_freq(&output[start * 2..end * 2], RATE);
            let tolerance = expected * 0.05;
            assert!(
                (measured - expected).abs() < tolerance,
                "semitones {semitones}: expected ~{expected:.1} Hz, got {measured:.1} Hz"
            );
        }
    }

    #[test]
    fn latency_is_bounded_and_does_not_grow() {
        const RATE: u32 = 48_000;
        let mut shifter = PitchShifter::new(5.0, RATE).unwrap();
        let input = tone(440.0, RATE as usize, RATE);
        let mut fed = 0usize;
        let mut first = 0.0f64;
        let mut worst = 0.0f64;
        for chunk in input.chunks(2048 * 2) {
            let _ = shifter.process_and_take(chunk);
            fed += chunk.len() / 2;
            if fed < 8192 {
                continue; // priming: the stage is still filling its window
            }
            let latency = shifter.latency_frames();
            if first == 0.0 {
                first = latency;
            }
            worst = worst.max(latency);
            // The stretch's reading jitters by up to a hop as placements land
            // either side of the anchor; it must not walk.
            assert!(
                (latency - first).abs() < 4096.0,
                "latency drifted from {first} to {latency} frames — it must not accumulate"
            );
        }
        // frame + search at 48 kHz is 5296; leave room for the hop jitter and
        // the resampler's group delay.
        assert!(
            worst < 24_000.0,
            "latency reached {worst} frames — the stage is holding unbounded audio"
        );
    }

    #[test]
    fn a_second_flush_is_empty() {
        const RATE: u32 = 48_000;
        let mut shifter = PitchShifter::new(9.0, RATE).unwrap();
        let input = tone(440.0, 4096, RATE);
        let _ = shifter.process_and_take(&input);
        let _ = shifter.flush();
        assert!(
            shifter.flush().is_empty(),
            "a drained stage must not emit audio twice"
        );
    }
}
