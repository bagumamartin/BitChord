//! Karaoke's mixer: sets drums, bass, other and vocals to their own levels in
//! a stream of interleaved stereo PCM, frame by frame, from each stem's share
//! of every bin ([`super::separator`]). Port of upstream `StemCut.kt`.
//!
//! Each bin keeps `Σ level · share / Σ share` of itself, so at every level 1
//! it keeps all of itself, and a stem at 0 takes away the part of each bin the
//! model gave it. A periodic Hann of [FFT] samples every [HOP], frame `f`
//! centred on sample `f * HOP`, the grid the shares are on. Resynthesis
//! windows again and overlap-adds; four Hann² a quarter-frame apart sum to
//! exactly 1.5, which is divided out.
//!
//! Output is the input [LATENCY] samples later. Wherever the last four frames
//! were all left untouched (no shares yet, or every level at 1) the output is
//! that delayed input itself rather than its resynthesis, so Karaoke at 100%
//! is the original audio bit for bit.

use super::fft;
use super::separator::{BINS, FFT, HOP, STEMS};
use std::sync::OnceLock;

/// Samples between a sample going in and the same sample coming out.
pub const LATENCY: usize = FFT;

const OVERLAP: f32 = 1.5;
const GLIDE: f32 = 0.5;
const SETTLED: f32 = 0.01;

fn window() -> &'static [f32; FFT] {
    static WINDOW: OnceLock<[f32; FFT]> = OnceLock::new();
    WINDOW.get_or_init(|| {
        let mut w = [0.0f32; FFT];
        for (i, v) in w.iter_mut().enumerate() {
            // f64 cosine narrowed to f32, as upstream's Double computation
            // .toFloat() does.
            *v = (0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / FFT as f64).cos()) as f32;
        }
        w
    })
}

pub struct StemCut {
    /// The sliders, in the separator's stem order: 1 as recorded, 0 gone.
    pub levels: [f32; STEMS],
    /// The levels actually in use, gliding toward [levels] a frame at a time.
    pub applied: [f32; STEMS],
    position: i64,
    filled: usize,
    cut_frames: u32,
    history: [Vec<f32>; 2],
    sum: [Vec<f32>; 2],
    ready: [Vec<f32>; 2],
    re: Vec<f32>,
    im: Vec<f32>,
    shares: Vec<f32>,
}

impl StemCut {
    pub fn new() -> Self {
        Self {
            levels: [1.0; STEMS],
            applied: [1.0; STEMS],
            position: 0,
            filled: 0,
            cut_frames: 0,
            history: [vec![0.0; FFT], vec![0.0; FFT]],
            sum: [vec![0.0; FFT], vec![0.0; FFT]],
            ready: [vec![0.0; HOP], vec![0.0; HOP]],
            re: vec![0.0; FFT],
            im: vec![0.0; FFT],
            shares: vec![0.0; STEMS * BINS],
        }
    }

    pub fn set_levels(&mut self, levels: [f32; STEMS]) {
        self.levels = levels;
    }

    /// Forgets everything; the next sample in is track sample `start_sample`
    /// (after a seek).
    pub fn reset(&mut self, start_sample: i64) {
        self.position = start_sample;
        self.filled = 0;
        self.cut_frames = 0;
        self.applied = self.levels;
        for c in 0..2 {
            self.history[c].fill(0.0);
            self.sum[c].fill(0.0);
            self.ready[c].fill(0.0);
        }
    }

    /// Processes interleaved stereo frames from `input` into `output` (same
    /// length). `shares_at` fills one channel's shares, [STEMS] runs of [BINS]
    /// each in 0..1, for the frame centred on a track sample, or returns
    /// false when it has none for it yet; that frame then passes untouched.
    pub fn process(
        &mut self,
        input: &[f32],
        output: &mut [f32],
        shares_at: &mut dyn FnMut(i64, usize, &mut [f32]) -> bool,
    ) {
        let frames = input.len() / 2;
        for i in 0..frames {
            for c in 0..2 {
                self.history[c][FFT - HOP + self.filled] = input[i * 2 + c];
                output[i * 2 + c] = self.ready[c][self.filled];
            }
            self.filled += 1;
            if self.filled == HOP {
                self.filled = 0;
                self.position += HOP as i64;
                self.frame(shares_at);
            }
        }
    }

    fn frame(&mut self, shares_at: &mut dyn FnMut(i64, usize, &mut [f32]) -> bool) {
        let window = window();
        let mut untouched = true;
        for s in 0..STEMS {
            let step = self.levels[s] - self.applied[s];
            self.applied[s] = if step.abs() < SETTLED {
                self.levels[s]
            } else {
                self.applied[s] + step * GLIDE
            };
            if self.applied[s] != 1.0 {
                untouched = false;
            }
        }
        let centre = self.position - (FFT / 2) as i64;
        let mut cut = false;
        for c in 0..2 {
            if !untouched && shares_at(centre, c, &mut self.shares) {
                cut = true;
                for t in 0..FFT {
                    self.re[t] = self.history[c][t] * window[t];
                    self.im[t] = 0.0;
                }
                fft::transform(&mut self.re, &mut self.im, false);
                for k in 0..BINS {
                    let mut kept = 0.0f32;
                    let mut total = 0.0f32;
                    for s in 0..STEMS {
                        let share = self.shares[s * BINS + k];
                        kept += self.applied[s] * share;
                        total += share;
                    }
                    let keep = if total > 0.0 { kept / total } else { 1.0 };
                    self.re[k] *= keep;
                    self.im[k] *= keep;
                }
                for k in 1..FFT / 2 {
                    self.re[FFT - k] = self.re[k];
                    self.im[FFT - k] = -self.im[k];
                }
                fft::transform(&mut self.re, &mut self.im, true);
                for t in 0..FFT {
                    self.sum[c][t] += self.re[t] * window[t] / OVERLAP;
                }
            } else {
                for t in 0..FFT {
                    self.sum[c][t] +=
                        self.history[c][t] * window[t] * window[t] / OVERLAP;
                }
            }
        }
        if cut {
            self.cut_frames = (FFT / HOP) as u32;
        }
        for c in 0..2 {
            // The block leaving now is covered by this frame and the three
            // before it.
            if self.cut_frames > 0 {
                self.ready[c].copy_from_slice(&self.sum[c][0..HOP]);
            } else {
                self.ready[c].copy_from_slice(&self.history[c][0..HOP]);
            }
            self.sum[c].copy_within(HOP..FFT, 0);
            self.sum[c][FFT - HOP..].fill(0.0);
            self.history[c].copy_within(HOP..FFT, 0);
        }
        if self.cut_frames > 0 {
            self.cut_frames -= 1;
        }
    }
}

#[cfg(test)]
mod tests {
    //! Port of upstream `StemCutTest.kt`.
    use super::*;
    use super::super::separator::{BASS, DRUMS, OTHER, VOCALS};

    const RATE: f64 = 44_100.0;

    /// Interleaved stereo: a low tone and a high one, the channels a little
    /// apart.
    fn signal(frames: usize) -> Vec<f32> {
        (0..frames * 2)
            .map(|i| {
                let t = (i / 2) as f64;
                let c = (i % 2) as f64;
                (0.5 * (2.0 * std::f64::consts::PI * 220.0 * t / RATE).sin()
                    + 0.3 * (2.0 * std::f64::consts::PI * 3000.0 * t / RATE + c).sin())
                    as f32
            })
            .collect()
    }

    fn run(
        cut: &mut StemCut,
        input: &[f32],
        chunk: usize,
        mut shares: impl FnMut(i64, usize, &mut [f32]) -> bool,
    ) -> Vec<f32> {
        let mut out = vec![0.0f32; input.len()];
        let mut at = 0usize;
        while at < input.len() / 2 {
            let n = chunk.min(input.len() / 2 - at);
            let mut out_chunk = vec![0.0f32; n * 2];
            cut.process(
                &input[at * 2..(at + n) * 2],
                &mut out_chunk,
                &mut shares,
            );
            out[at * 2..(at + n) * 2].copy_from_slice(&out_chunk);
            at += n;
        }
        out
    }

    fn delayed_error(input: &[f32], out: &[f32]) -> f64 {
        let mut worst = 0.0f64;
        for i in LATENCY * 2..out.len() {
            worst = worst.max((out[i] - input[i - LATENCY * 2]).abs() as f64);
        }
        worst
    }

    fn rms(values: &[f32], from: usize) -> f64 {
        let sum: f64 = values[from..]
            .iter()
            .map(|v| *v as f64 * *v as f64)
            .sum();
        (sum / (values.len() - from) as f64).sqrt()
    }

    /// Everything below ~750 Hz is drums, everything above vocals.
    fn low_drums_high_vocals(_: i64, _: usize, into: &mut [f32]) -> bool {
        into.fill(0.0);
        for k in 0..BINS {
            into[if k < 70 { DRUMS } else { VOCALS } * BINS + k] = 1.0;
        }
        true
    }

    #[test]
    fn every_level_at_one_passes_the_input_through_exactly_a_fixed_latency_later() {
        let input = signal(LATENCY * 4);
        let mut cut = StemCut::new();
        let out = run(&mut cut, &input, 4_410, low_drums_high_vocals);
        assert_eq!(0.0, delayed_error(&input, &out));
    }

    #[test]
    fn no_shares_pass_the_input_through_exactly_whatever_the_levels() {
        let input = signal(LATENCY * 4);
        let mut cut = StemCut::new();
        cut.levels = [0.0; STEMS];
        let out = run(&mut cut, &input, 4_410, |_, _, _| false);
        assert_eq!(0.0, delayed_error(&input, &out));
    }

    #[test]
    fn shares_split_evenly_resynthesise_the_input_when_the_levels_average_one() {
        let input = signal(LATENCY * 6);
        let mut cut = StemCut::new();
        cut.levels[DRUMS] = 0.5;
        cut.levels[BASS] = 1.5;
        cut.levels[OTHER] = 1.0;
        cut.levels[VOCALS] = 1.0;
        let out = run(&mut cut, &input, 37, |_, _, into: &mut [f32]| {
            into.fill(0.25);
            true
        });
        let mut worst = 0.0f64;
        for i in LATENCY * 2 * 3..out.len() {
            worst = worst.max((out[i] - input[i - LATENCY * 2]).abs() as f64);
        }
        assert!(worst < 1e-4, "error {worst}");
    }

    #[test]
    fn a_stem_at_zero_takes_its_bins_out_and_leaves_the_others() {
        let input = signal(LATENCY * 6);
        let mut cut = StemCut::new();
        cut.levels[DRUMS] = 0.0;
        let out = run(&mut cut, &input, 4_410, low_drums_high_vocals);
        let from = LATENCY * 2 * 3;
        let high: Vec<f32> = (0..out.len())
            .map(|i| {
                let t = (i / 2) as f64 - LATENCY as f64;
                (0.3 * (2.0 * std::f64::consts::PI * 3000.0 * t / RATE + (i % 2) as f64).sin()) as f32
            })
            .collect();
        let residual: Vec<f32> = out.iter().zip(high.iter()).map(|(o, h)| o - h).collect();
        assert!(
            rms(&residual, from) < 0.01 * rms(&high, from),
            "residual {} vs high {}",
            rms(&residual, from),
            rms(&high, from)
        );
    }

    #[test]
    fn every_stem_at_zero_is_silence_once_the_levels_have_settled() {
        let input = signal(LATENCY * 6);
        let mut cut = StemCut::new();
        cut.levels = [0.0; STEMS];
        let out = run(&mut cut, &input, 4_410, low_drums_high_vocals);
        assert!(rms(&out, LATENCY * 2 * 3) < 1e-5);
    }

    #[test]
    fn asks_for_each_frame_by_the_track_sample_it_is_centred_on() {
        let mut centres = Vec::new();
        let mut cut = StemCut::new();
        cut.levels[VOCALS] = 0.0;
        cut.reset(44_100);
        run(&mut cut, &signal(HOP * 3), HOP * 3, |centre, channel, _| {
            if channel == 0 {
                centres.push(centre);
            }
            false
        });
        let hop = HOP as i64;
        assert_eq!(
            vec![
                44_100 + hop - 2_048,
                44_100 + 2 * hop - 2_048,
                44_100 + 3 * hop - 2_048
            ],
            centres
        );
    }
}
