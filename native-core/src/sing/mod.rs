//! Sing vocal reduction (spec §3.6): center-channel extraction with a
//! frequency-selective vocal-band emphasis, optionally guided by the
//! open-unmix vocals model already loaded for Automix.
//!
//! Two stages, both allocation-free on the audio thread:
//!
//! 1. **Center extraction** — vocals sit in the mid channel (L==R) while most
//!    instrumentation is panned. `mid = (L+R)/2`, and the reduced signal is
//!    `L' = L - k·mid`, `R' = R - k·mid`. At `k=1` a perfectly centered source
//!    is fully cancelled; at `k=0` the signal is bit-identical passthrough.
//!
//! 2. **Vocal-band emphasis** — a pair of biquads (high-pass at 200 Hz,
//!    low-pass at 4 kHz, matching the open-unmix model's training band)
//!    isolates the spectral region where vocals dominate. The filters run
//!    on the *mid* signal, off the audio path, so they add no phase shift
//!    to the output; a smoothed ratio of band-passed to full-band center
//!    energy then scales the extraction gain — full inside the band, half
//!    outside it — so bass and cymbals, which also carry center energy,
//!    are left mostly intact.
//!
//! When the open-unmix vocals ONNX graph is loaded (shared with Automix via
//! `analyzer::models`), a third optional stage computes a per-frame vocal
//! probability curve offline and the mixer feeds it in via `set_vocal_curve`.
//! The curve scales the extraction gain per 1024-sample frame, giving
//! model-guided reduction without running inference on the audio thread.
//!
//! Bit-perfect: when the mixer is in bit-perfect mode the entire stage is
//! bypassed — `active()` returns false and `process()` is never called.

use std::f64::consts::PI;

/// Vocal band edges, matching `analyzer::vocal::LOW_HZ` / `HIGH_HZ`.
const LOW_HZ: f64 = 200.0;
const HIGH_HZ: f64 = 4000.0;
/// Smoothing time for the level parameter, in seconds. A slider drag must
/// not step the gain between chunks.
const LEVEL_SMOOTH_SECS: f64 = 0.030;
/// Smoothing time for the per-frame vocal curve, in seconds.
const CURVE_SMOOTH_SECS: f64 = 0.080;
/// Frames per vocal-curve entry the host pushes in (1024-sample hops at the
/// model's 44.1 kHz, matching `analyzer::vocal::HOP`).
pub const CURVE_HOP_FRAMES: usize = 1024;

/// One biquad section, same transposed-direct-form-II as `sound::Biquad` but
/// with f32 state so the Sing stage stays in the mixer's f32 domain.
#[derive(Clone)]
struct Biquad {
    b: [f32; 3],
    a: [f32; 2],
    z: [[f32; 2]; 2],
}

impl Biquad {
    fn normalized(b: [f32; 3], a: [f32; 3]) -> Self {
        Self {
            b: b.map(|v| v / a[0]),
            a: [a[1] / a[0], a[2] / a[0]],
            z: [[0.0; 2]; 2],
        }
    }

    fn hp(rate: f32, hz: f32, q: f32) -> Self {
        let w = 2.0 * PI as f32 * hz.min(rate * 0.45) / rate;
        let c = w.cos();
        let alpha = w.sin() / (2.0 * q);
        Self::normalized(
            [(1.0 + c) * 0.5, -(1.0 + c), (1.0 + c) * 0.5],
            [1.0 + alpha, -2.0 * c, 1.0 - alpha],
        )
    }

    fn lp(rate: f32, hz: f32, q: f32) -> Self {
        let w = 2.0 * PI as f32 * hz.min(rate * 0.45) / rate;
        let c = w.cos();
        let alpha = w.sin() / (2.0 * q);
        Self::normalized(
            [(1.0 - c) * 0.5, 1.0 - c, (1.0 - c) * 0.5],
            [1.0 + alpha, -2.0 * c, 1.0 - alpha],
        )
    }

    fn tick(&mut self, x: f32, ch: usize) -> f32 {
        let y = self.b[0] * x + self.z[ch][0];
        self.z[ch][0] = self.b[1] * x - self.a[0] * y + self.z[ch][1];
        self.z[ch][1] = self.b[2] * x - self.a[1] * y;
        y
    }

    fn reset(&mut self) {
        self.z = [[0.0; 2]; 2];
    }
}

/// The Sing vocal-reduction stage. One instance lives on `MixerState` and
/// processes the mixed stereo stream once per render chunk, after the decks
/// are summed and before EQ / clarity / protector.
pub struct SingProcessor {
    rate: u32,
    /// Target reduction level, 0.0 (off) … 1.0 (full).
    target_level: f32,
    /// Smoothed level actually applied.
    level: f32,
    /// Per-sample smoothing coefficient for `level`.
    level_alpha: f32,
    /// Vocal-band isolation filters, run on the mid signal to compute the
    /// per-frame emphasis. Not in the audio path.
    band_hp: Biquad,
    band_lp: Biquad,
    /// Smoothed mean-square energy of the band-passed mid.
    band_energy: f32,
    /// Smoothed mean-square energy of the full-band mid. The ratio of the
    /// two energies is the per-frame vocal-band emphasis; both share one
    /// one-pole so the ratio is stable per frame — a per-sample ratio would
    /// modulate the extraction gain at the waveform rate and distort.
    mid_energy: f32,
    /// Smoothed per-frame vocal probability from the host (0.0 = none).
    vocal_curve: Vec<f32>,
    vocal_curve_cursor: usize,
    vocal_curve_smoothed: f32,
    /// Target of the current vocal-curve hop.
    curve_target: f32,
    curve_alpha: f32,
    /// Frames until the next vocal-curve entry is due.
    frames_to_next_curve: usize,
    /// Pre-allocated scratch for one chunk's mid/side decomposition.
    mid_scratch: Vec<f32>,
}

impl SingProcessor {
    pub fn new(rate: u32) -> Self {
        let r = rate.max(1) as f32;
        Self {
            rate,
            target_level: 0.0,
            level: 0.0,
            level_alpha: (1.0 - (-1.0 / (r * LEVEL_SMOOTH_SECS as f32)).exp()) as f32,
            band_hp: Biquad::hp(r, LOW_HZ as f32, 0.7071),
            band_lp: Biquad::lp(r, HIGH_HZ as f32, 0.7071),
            band_energy: 0.0,
            mid_energy: 0.0,
            vocal_curve: Vec::new(),
            vocal_curve_cursor: 0,
            vocal_curve_smoothed: 0.0,
            curve_target: 0.0,
            curve_alpha: (1.0 - (-1.0 / (r * CURVE_SMOOTH_SECS as f32)).exp()) as f32,
            frames_to_next_curve: 0,
            mid_scratch: Vec::new(),
        }
    }

    /// Set the reduction level, 0.0 (off) … 1.0 (full). The change is smoothed
    /// over ~30 ms inside `process` so a slider drag never steps.
    pub fn set_level(&mut self, level: f32) {
        self.target_level = if level.is_finite() {
            level.clamp(0.0, 1.0)
        } else {
            0.0
        };
    }

    pub fn level(&self) -> f32 {
        self.target_level
    }

    /// True when the stage will modify audio. False at level 0 — the render
    /// loop skips the call entirely, so off is zero-cost and bit-identical.
    pub fn active(&self) -> bool {
        self.target_level > 0.0001 || self.level > 0.0001
    }

    /// Push a vocal-probability curve computed offline (e.g. by the open-unmix
    /// model on a background thread). One entry per `CURVE_HOP_FRAMES` frames.
    /// Replaces any previous curve; call with an empty slice to clear.
    ///
    /// This is called from the command thread, never the audio thread. The
    /// curve is copied into a pre-allocated buffer.
    pub fn set_vocal_curve(&mut self, curve: &[f32]) {
        if curve.len() != self.vocal_curve.len() {
            self.vocal_curve = vec![0.0; curve.len()];
        }
        self.vocal_curve.copy_from_slice(curve);
        self.vocal_curve_cursor = 0;
        self.frames_to_next_curve = 0;
    }

    pub fn clear_vocal_curve(&mut self) {
        self.vocal_curve.clear();
        self.vocal_curve_cursor = 0;
        self.vocal_curve_smoothed = 0.0;
        self.curve_target = 0.0;
    }

    pub fn reset(&mut self) {
        self.level = 0.0;
        self.band_hp.reset();
        self.band_lp.reset();
        self.band_energy = 0.0;
        self.mid_energy = 0.0;
        self.vocal_curve_cursor = 0;
        self.vocal_curve_smoothed = 0.0;
        self.curve_target = 0.0;
        self.frames_to_next_curve = 0;
    }

    pub fn retarget(&mut self, rate: u32) {
        *self = Self::new(rate);
    }

    /// Process one interleaved stereo chunk in place. No allocation: the mid
    /// scratch is pre-grown on first use and reused.
    ///
    /// The algorithm per frame:
    ///   mid  = (L + R) * 0.5
    ///   band = bandpass(mid)                      // vocal-region center energy
    ///   ratio = smoothed(band²) / smoothed(mid²)   // in [0, 1], stable per frame
    ///   emphasis = 0.5 + 0.5 * ratio              // in [0.5, 1.0]
    ///   k = clamp(level * emphasis * curve_gain, 0, 1)
    ///   L' = L - k * mid
    ///   R' = R - k * mid
    ///
    /// At `k=0` the output is bit-identical to the input. At `k=1` a
    /// perfectly centered source is fully cancelled; `k` never exceeds 1,
    /// so the center is never re-added phase-inverted.
    pub fn process(&mut self, samples: &mut [f32]) {
        if !self.active() {
            return;
        }
        let frames = samples.len() / 2;
        if frames == 0 {
            return;
        }
        // Grow the mid scratch once, never per-call.
        if self.mid_scratch.len() < frames {
            self.mid_scratch.resize(frames, 0.0);
        }

        let rate = self.rate.max(1) as f32;
        // Energy smoothing for the band emphasis: ~50 ms window.
        let energy_alpha = 1.0 - (-1.0 / (rate * 0.050)).exp();

        for index in 0..frames {
            let l = samples[index * 2];
            let r = samples[index * 2 + 1];
            let mid = (l + r) * 0.5;

            // Advance the smoothed level toward the target.
            self.level += (self.target_level - self.level) * self.level_alpha;
            if (self.target_level - self.level).abs() < 1e-6 {
                self.level = self.target_level;
            }

            // Band-pass the mid to find vocal-region center energy. This runs
            // on a copy — the audio path below uses the raw mid.
            let band = self.band_lp.tick(self.band_hp.tick(mid, 0), 0);

            // Smoothed mean-square energies of the band-passed and full-band
            // mid, sharing one one-pole so their ratio is a stable per-frame
            // measure. A per-sample ratio would modulate the extraction gain
            // at the waveform rate and distort the output.
            self.band_energy += (band * band - self.band_energy) * energy_alpha;
            self.mid_energy += (mid * mid - self.mid_energy) * energy_alpha;

            // Fraction of center power inside the vocal band, in [0, 1]:
            // near 0 for non-vocal center content (bass, kick), near 1 for
            // vocal-dominant center content.
            let band_ratio = if self.mid_energy > 1e-12 {
                (self.band_energy / self.mid_energy).clamp(0.0, 1.0)
            } else {
                0.0
            };
            // Map [0,1] -> [0.5, 1.0]: in-band center gets the full
            // extraction, out-of-band center is spared so bass and cymbals
            // stay intact.
            let emphasis = 0.5 + 0.5 * band_ratio;

            // Advance the vocal curve one entry per CURVE_HOP_FRAMES frames.
            if self.frames_to_next_curve == 0 && !self.vocal_curve.is_empty() {
                self.curve_target = self
                    .vocal_curve
                    .get(self.vocal_curve_cursor)
                    .copied()
                    .unwrap_or(0.0);
                self.vocal_curve_cursor += 1;
                self.frames_to_next_curve = CURVE_HOP_FRAMES;
            }
            if self.frames_to_next_curve > 0 {
                self.frames_to_next_curve -= 1;
            }
            // Glide toward the current hop's target (~80 ms) so the gain
            // never steps at hop boundaries.
            if !self.vocal_curve.is_empty() {
                self.vocal_curve_smoothed +=
                    (self.curve_target - self.vocal_curve_smoothed) * self.curve_alpha;
            }

            // When a vocal curve is present it gates the extraction: no curve
            // means uniform reduction, a curve means reduction follows the
            // model's vocal probability. Blend: curve present -> use it,
            // absent -> 1.0 (uniform).
            let curve_gain = if self.vocal_curve.is_empty() {
                1.0
            } else {
                // Map [0,1] probability -> [0.3, 1.5] gain so even
                // low-probability frames get some reduction.
                0.3 + self.vocal_curve_smoothed.clamp(0.0, 1.0) * 1.2
            };

            // Clamp at 1.0: k=1 exactly cancels a centered source, while
            // k>1 would re-add it phase-inverted — worse than no reduction.
            let k = (self.level * emphasis * curve_gain).clamp(0.0, 1.0);

            samples[index * 2] = l - k * mid;
            samples[index * 2 + 1] = r - k * mid;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A centered sine (vocals) plus a hard-panned sine (instrument).
    fn test_signal(frames: usize, rate: f32) -> Vec<f32> {
        let mut out = Vec::with_capacity(frames * 2);
        for i in 0..frames {
            let t = i as f32 / rate;
            // Centered 440 Hz "vocal"
            let vocal = (2.0 * PI as f32 * 440.0 * t).sin() * 0.5;
            // Hard-left 110 Hz "bass"
            let bass_l = (2.0 * PI as f32 * 110.0 * t).sin() * 0.3;
            let bass_r = 0.0f32;
            out.push(vocal + bass_l);
            out.push(vocal + bass_r);
        }
        out
    }

    #[test]
    fn off_is_bit_identical() {
        let mut sing = SingProcessor::new(48000);
        sing.set_level(0.0);
        let input = test_signal(4800, 48000.0);
        let mut output = input.clone();
        sing.process(&mut output);
        assert_eq!(input, output, "level 0 must be bit-identical passthrough");
    }

    /// Process `signal` (interleaved stereo) in two halves and return the
    /// output/input energy ratio of the second half. By then the level
    /// smoothing (~30 ms) and the band energies (~50 ms) have settled, so
    /// this measures realistic steady-state behavior, not transients.
    fn steady_state_ratio(sing: &mut SingProcessor, signal: &[f32]) -> f32 {
        let half = signal.len() / 2;
        let mut output = signal.to_vec();
        sing.process(&mut output[..half]);
        sing.process(&mut output[half..]);
        let input_energy: f32 = signal[half..].iter().map(|v| v * v).sum();
        let output_energy: f32 = output[half..].iter().map(|v| v * v).sum();
        output_energy / input_energy.max(1e-20)
    }

    /// One second of a sine at `freq` Hz, amplitude 0.5, either centered
    /// (L == R) or hard-panned left (R == 0).
    fn tone(frames: usize, freq: f32, centered: bool) -> Vec<f32> {
        let mut out = Vec::with_capacity(frames * 2);
        for i in 0..frames {
            let s = (2.0 * PI as f32 * freq * i as f32 / 48000.0).sin() * 0.5;
            out.push(s);
            out.push(if centered { s } else { 0.0 });
        }
        out
    }

    #[test]
    fn full_reduction_cancels_centered_signal() {
        let mut sing = SingProcessor::new(48000);
        sing.set_level(1.0);
        // A centered 1 kHz tone sits inside the vocal band (200 Hz – 4 kHz):
        // at full reduction the center extraction must cancel it once the
        // smoothing has settled.
        let centered = tone(48000, 1000.0, true);
        let ratio = steady_state_ratio(&mut sing, &centered);
        assert!(
            ratio < 0.01,
            "centered vocal-band signal not cancelled: ratio={ratio}"
        );
    }

    #[test]
    fn panned_signal_survives() {
        let mut sing = SingProcessor::new(48000);
        sing.set_level(1.0);
        // A hard-panned 1 kHz tone lives entirely in the side channel.
        // Center extraction removes the mid, so the output is the side
        // component: L' = L·(1-k/2), R' = -k·L/2, which at k≈1 keeps half
        // the input energy across the two channels.
        let panned = tone(48000, 1000.0, false);
        let ratio = steady_state_ratio(&mut sing, &panned);
        assert!(ratio > 0.25, "panned signal over-reduced: ratio={ratio}");
    }

    #[test]
    fn centered_bass_is_spared() {
        let mut sing = SingProcessor::new(48000);
        sing.set_level(1.0);
        // An 80 Hz centered tone sits below the vocal band, so the emphasis
        // must leave substantially more of it than of an in-band tone
        // (which full reduction cancels to ~1e-5): bass and kick stay
        // intact while vocals are removed.
        let bass = tone(48000, 80.0, true);
        let ratio = steady_state_ratio(&mut sing, &bass);
        assert!(
            ratio > 0.15,
            "centered bass over-reduced by the vocal emphasis: ratio={ratio}"
        );
    }

    #[test]
    fn vocal_curve_gates_the_reduction() {
        let centered = tone(48000, 1000.0, true);

        // Model confident there are vocals: the extraction gain rises to
        // full and the centered tone is cancelled.
        let mut sing = SingProcessor::new(48000);
        sing.set_level(1.0);
        sing.set_vocal_curve(&[1.0; 64]);
        let ratio = steady_state_ratio(&mut sing, &centered);
        assert!(
            ratio < 0.01,
            "vocal curve of 1.0 did not cancel the center: ratio={ratio}"
        );

        // Model confident there are no vocals: the gain drops to its 0.3
        // floor and most of the center survives.
        let mut sing = SingProcessor::new(48000);
        sing.set_level(1.0);
        sing.set_vocal_curve(&[0.0; 64]);
        let ratio = steady_state_ratio(&mut sing, &centered);
        assert!(
            ratio > 0.3,
            "vocal curve of 0.0 over-reduced the center: ratio={ratio}"
        );
    }

    #[test]
    fn no_allocation_on_steady_state() {
        let mut sing = SingProcessor::new(48000);
        sing.set_level(0.5);
        // First call may grow the scratch.
        let mut chunk = vec![0.0f32; 1024];
        sing.process(&mut chunk);
        // Subsequent calls at the same size must not grow.
        let capacity_before = sing.mid_scratch.capacity();
        for _ in 0..100 {
            sing.process(&mut chunk);
        }
        assert_eq!(
            sing.mid_scratch.capacity(),
            capacity_before,
            "mid_scratch grew during steady-state processing"
        );
    }

    #[test]
    fn level_smoothing_is_gradual() {
        let mut sing = SingProcessor::new(48000);
        sing.set_level(1.0);
        let mut chunk = vec![0.5f32; 128]; // 64 frames
        sing.process(&mut chunk);
        // After one 64-frame chunk at 48kHz (~1.3ms), the smoothed level
        // should have moved but not reached 1.0 (30ms smoothing).
        assert!(sing.level > 0.0, "level did not move");
        assert!(sing.level < 0.5, "level moved too fast: {}", sing.level);
    }

    #[test]
    fn retarget_resets_state() {
        let mut sing = SingProcessor::new(48000);
        sing.set_level(0.8);
        let mut chunk = vec![0.3f32; 2048];
        sing.process(&mut chunk);
        sing.retarget(44100);
        assert_eq!(sing.rate, 44100);
        assert_eq!(sing.level, 0.0);
        assert_eq!(sing.target_level, 0.0);
    }
}
