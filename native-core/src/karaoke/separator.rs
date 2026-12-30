//! The stem separator: SCNet (MIT, github.com/starrytong/SCNet), as exported by
//! demixr/scnet-executorch v0.1.2, splitting a ~7.8 s segment into drums, bass,
//! other and vocals. Port of upstream `StemSeparator.kt`, numerically the same:
//! a rectangular-window, `normalized` STFT of [FFT] every [HOP], centred
//! (reflect-padded), the right edge padded to an odd number of hops, and the
//! whole spectrum shifted and scaled by its mean and standard deviation. The
//! model returns each stem's complex spectrum on the same frames; what is kept
//! is each stem's share of every bin's power, on the frame grid the cut reads
//! by (frame `f` centred on sample `f * HOP` at [RATE]).

use super::fft;
use rten_tensor::NdTensorView;

/// The model's sample rate and the segment it was exported for (~7.8 s).
pub const RATE: f64 = 44_100.0;
pub const SEGMENT_SAMPLES: usize = 343_980;
pub const SEGMENT_SECONDS: f64 = SEGMENT_SAMPLES as f64 / RATE;

pub const FFT: usize = fft::SIZE;
pub const HOP: usize = 1024;
pub const BINS: usize = FFT / 2 + 1;
pub const CHANNELS: usize = 2;

/// SCNet's own right padding: up to a whole number of hops, and an odd one.
pub const PADDED_SAMPLES: usize = 345_088;
pub const FRAMES: usize = PADDED_SAMPLES / HOP + 1;

/// In the model's order.
pub const STEMS: usize = 4;
pub const DRUMS: usize = 0;
pub const BASS: usize = 1;
pub const OTHER: usize = 2;
pub const VOCALS: usize = 3;

/// Each stem's share of every bin, 0 none of it to 255 all of it,
/// `[stem][channel][bin][frame]` over the segment's real frames.
pub struct Stems {
    pub values: Vec<u8>,
    pub frames: usize,
}

impl Stems {
    pub fn share(&self, stem: usize, channel: usize, bin: usize, frame: usize) -> u8 {
        self.values[((stem * CHANNELS + channel) * BINS + bin) * self.frames + frame]
    }
}

/// The separator around one loaded graph. Owned by the karaoke inference
/// thread; never touched from the mixer thread.
pub struct StemSeparator {
    model: rten::Model,
}

impl Drop for StemSeparator {
    fn drop(&mut self) {
        crate::analyzer::models::reclaim_heap();
    }
}

impl StemSeparator {
    pub fn load(path: &str) -> Result<Self, String> {
        crate::analyzer::models::load_model_file(path)
            .map(|model| Self { model })
            .map_err(|e| e.to_string())
    }

    /// The stems of planar stereo at [RATE], at most [SEGMENT_SAMPLES] long
    /// (shorter is zero-padded, as at a track's end), or None when the model
    /// can't run. Returns the stems and how long the inference took.
    pub fn separate(&mut self, left: &[f32], right: &[f32]) -> Option<(Stems, std::time::Duration)> {
        assert_eq!(left.len(), right.len());
        assert!(left.len() >= 1 && left.len() <= SEGMENT_SAMPLES);
        let started = std::time::Instant::now();
        let mut input = vec![0.0f32; 4 * BINS * FRAMES];
        spectrum_of(left, 0, &mut input);
        spectrum_of(right, 1, &mut input);

        // Whole-spectrum normalisation, in the same operation order as
        // upstream: f32 values accumulated into f64 sums, f32 products.
        let count = 4 * BINS * FRAMES;
        let mut sum = 0.0f64;
        for i in 0..count {
            sum += input[i] as f64;
        }
        let mean = (sum / count as f64) as f32;
        let mut squares = 0.0f64;
        for i in 0..count {
            let d = input[i] - mean;
            squares += (d * d) as f64;
        }
        let std = (squares / (count - 1) as f64).sqrt() as f32;
        let scale = 1.0f32 / (1e-5f32 + std);
        for i in 0..count {
            input[i] = (input[i] - mean) * scale;
        }

        let input_id = *self.model.input_ids().first()?;
        let tensor = NdTensorView::from_data([1, 4, BINS, FRAMES], input.as_slice());
        let outputs = crate::analyzer::models::paced(|| {
            self.model.run(
                vec![(input_id, tensor.into())],
                self.model.output_ids(),
                Some(crate::analyzer::models::run_options()),
            )
        })
        .ok()?;
        let out = outputs.first()?.as_tensor_view::<f32>()?;
        let out_data: &[f32] = match out.data() {
            Some(data) => data,
            None => return None,
        };
        let frames = (left.len() - 1) / HOP + 1;
        let stems = shares_of(out_data, mean, std, frames);
        Some((stems, started.elapsed()))
    }
}

/// One channel's STFT into input channels `2c` (real) and `2c + 1`
/// (imaginary), bins major and frames minor, as the graph expects.
fn spectrum_of(samples: &[f32], channel: usize, into: &mut [f32]) {
    // The segment zero-padded to PADDED_SAMPLES, then reflect-padded by
    // FFT / 2 each side.
    let half = FFT / 2;
    let mut padded = vec![0.0f32; PADDED_SAMPLES + FFT];
    let at = |i: usize| -> f32 {
        if i < samples.len() {
            samples[i]
        } else {
            0.0
        }
    };
    for i in 0..PADDED_SAMPLES {
        padded[half + i] = at(i);
    }
    for i in 1..=half {
        padded[half - i] = at(i);
        padded[half + PADDED_SAMPLES - 1 + i] = at(PADDED_SAMPLES - 1 - i);
    }
    let mut re = vec![0.0f32; FFT];
    let mut im = vec![0.0f32; FFT];
    let norm = 1.0f32 / (FFT as f32).sqrt();
    let real_base = (2 * channel) * BINS * FRAMES;
    let imag_base = (2 * channel + 1) * BINS * FRAMES;
    for frame in 0..FRAMES {
        re.copy_from_slice(&padded[frame * HOP..frame * HOP + FFT]);
        im.fill(0.0);
        fft::transform(&mut re, &mut im, false);
        for bin in 0..BINS {
            into[real_base + bin * FRAMES + frame] = re[bin] * norm;
            into[imag_base + bin * FRAMES + frame] = im[bin] * norm;
        }
    }
}

/// Each stem's share of every bin's power, from the model's normalised stem
/// spectra. `out` is the flat [1, 4, 4, BINS, FRAMES] output: stem, then
/// channel-re/im, then bin, then frame.
fn shares_of(out: &[f32], mean: f32, std: f32, frames: usize) -> Stems {
    let mut values = vec![0u8; STEMS * CHANNELS * BINS * frames];
    let mut power = [0.0f32; STEMS];
    for channel in 0..CHANNELS {
        for bin in 0..BINS {
            for frame in 0..frames {
                let mut total = 0.0f32;
                for stem in 0..STEMS {
                    let re = out[((stem * 4 + 2 * channel) * BINS + bin) * FRAMES + frame] * std + mean;
                    let im =
                        out[((stem * 4 + 2 * channel + 1) * BINS + bin) * FRAMES + frame] * std + mean;
                    power[stem] = re * re + im * im;
                    total += power[stem];
                }
                for stem in 0..STEMS {
                    let share = if total > 0.0 { power[stem] / total } else { 0.25 };
                    // Kotlin's roundToInt is rint: ties to even.
                    values[((stem * CHANNELS + channel) * BINS + bin) * frames + frame] =
                        (share * 255.0).round_ties_even() as i32 as u8;
                }
            }
        }
    }
    Stems { values, frames }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The STFT of a constant signal puts everything in bin 0. Only frames
    /// wholly inside the constant region are checked: the edge frames see the
    /// reflect/zero padding by design, which is what the model was exported
    /// with.
    #[test]
    fn stft_of_a_constant_is_bin_zero() {
        let samples = vec![0.5f32; SEGMENT_SAMPLES];
        let mut input = vec![0.0f32; 4 * BINS * FRAMES];
        spectrum_of(&samples, 0, &mut input);
        let norm = 1.0f32 / (FFT as f32).sqrt();
        // Frame f covers padded[f*HOP .. f*HOP+FFT]; the constant region is
        // padded[FFT/2 .. FFT/2 + SEGMENT_SAMPLES).
        let first = (FFT / 2) / HOP;
        let last = (FFT / 2 + SEGMENT_SAMPLES - FFT) / HOP;
        for frame in first..=last {
            let bin0 = input[0 * FRAMES + frame];
            assert!(
                (bin0 - 0.5 * FFT as f32 * norm).abs() < 1e-2,
                "frame {frame} bin0 {bin0}"
            );
            for bin in 1..BINS {
                assert!(
                    input[bin * FRAMES + frame].abs() < 1e-2,
                    "frame {frame} bin {bin} not zero"
                );
            }
        }
    }

    #[test]
    fn shares_split_power_and_round_to_bytes() {
        // A synthetic model output: stem 0 takes all power in even bins,
        // stem 3 in odd bins, both channels.
        let frames = 4;
        let mut out = vec![0.0f32; STEMS * 4 * BINS * FRAMES];
        for stem in 0..STEMS {
            for c4 in 0..4 {
                for bin in 0..BINS {
                    for frame in 0..FRAMES {
                        let designated = (bin % 2 == 0 && stem == DRUMS) || (bin % 2 == 1 && stem == VOCALS);
                        let value = if designated && frame < frames { 2.0f32 } else { 0.0f32 };
                        out[((stem * 4 + c4) * BINS + bin) * FRAMES + frame] = value;
                    }
                }
            }
        }
        // mean 0, std 1 keeps the values as they are.
        let stems = shares_of(&out, 0.0, 1.0, frames);
        assert_eq!(stems.frames, frames);
        for bin in 0..BINS {
            for frame in 0..frames {
                let drums = stems.share(DRUMS, 0, bin, frame);
                let vocals = stems.share(VOCALS, 0, bin, frame);
                if bin % 2 == 0 {
                    assert_eq!(drums, 255, "bin {bin} frame {frame}");
                    assert_eq!(vocals, 0);
                } else {
                    assert_eq!(drums, 0);
                    assert_eq!(vocals, 255);
                }
                // Every bin's shares sum to 255 across the four stems.
                let total: u32 = (0..STEMS)
                    .map(|s| stems.share(s, 0, bin, frame) as u32)
                    .sum();
                assert!((total as i32 - 255).abs() <= 2, "bin {bin} sums to {total}");
            }
        }
    }

    #[test]
    fn silent_input_gives_even_shares() {
        // total == 0 falls back to 0.25 per stem, which rounds to 64.
        let out = vec![0.0f32; STEMS * 4 * BINS * FRAMES];
        let stems = shares_of(&out, 0.0, 1.0, 2);
        for stem in 0..STEMS {
            assert_eq!(stems.share(stem, 0, 100, 0), 64);
        }
    }
}

#[cfg(test)]
mod model_tests {
    //! The real SCNet graph, run manually (`cargo test --release -- --ignored`).
    //! Mixes a synthetic bass, noise drums and a vowel-like tone and reports
    //! each stem's share per band, so a separation regression is visible
    //! rather than silent.
    use super::*;

    fn model_path() -> Option<String> {
        let candidates = [
            std::env::var("BITCHORD_STEMS_MODEL").ok(),
            Some(concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/fixtures/models/model_stems_scnet_q8.onnx"
            ).to_string()),
        ];
        candidates
            .into_iter()
            .flatten()
            .find(|p| std::path::Path::new(p).is_file())
    }

    #[test]
    #[ignore]
    fn real_model_separates_a_synthetic_mix() {
        let Some(path) = model_path() else {
            eprintln!("skip: no stems model found (set BITCHORD_STEMS_MODEL)");
            return;
        };
        let mut separator = StemSeparator::load(&path).expect("stems model loads");
        // 7.8 s at the model rate: a 60 Hz bass, noise drum hits, and a
        // vowel-like harmonic stack around 150 Hz with formants.
        let n = SEGMENT_SAMPLES;
        let mut left = vec![0.0f32; n];
        let mut right = vec![0.0f32; n];
        let mut state = 0x12345678u32;
        for i in 0..n {
            let t = i as f64 / RATE;
            let bass = 0.4 * (2.0 * std::f64::consts::PI * 60.0 * t).sin();
            // Noise bursts four times a second, hard left.
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let noise = ((state >> 8) as f64 / (1u64 << 24) as f64 - 0.5) * 2.0;
            let hit = if (t * 4.0).fract() < 0.05 { 0.5 * noise } else { 0.0 };
            // Vowel: harmonics of 150 Hz shaped by two formants, centred.
            let mut vocal = 0.0;
            for h in 1..20 {
                let f = 150.0 * h as f64;
                let formant = if (f - 700.0).abs() < 130.0 || (f - 1200.0).abs() < 200.0 {
                    1.0
                } else {
                    0.15
                };
                vocal += formant / h as f64 * (2.0 * std::f64::consts::PI * f * t).sin();
            }
            let vocal = 0.25 * vocal;
            left[i] = (bass + hit + vocal) as f32;
            right[i] = (bass + vocal) as f32;
        }
        let (stems, elapsed) = separator
            .separate(&left, &right)
            .expect("separation runs");
        eprintln!("separated {} samples in {:?}", n, elapsed);
        // Mean share per stem in three bands.
        let bands = [(0usize, 20usize, "low <215Hz"), (20, 370, "mid 215-4kHz"), (370, BINS, "high >4kHz")];
        let mut means = [[0.0f64; 3]; STEMS];
        for (bi, (lo, hi, _)) in bands.iter().enumerate() {
            for stem in 0..STEMS {
                let mut sum = 0.0f64;
                let mut count = 0u64;
                for channel in 0..CHANNELS {
                    for bin in *lo..*hi {
                        for frame in 0..stems.frames {
                            sum += stems.share(stem, channel, bin, frame) as f64 / 255.0;
                            count += 1;
                        }
                    }
                }
                means[stem][bi] = sum / count.max(1) as f64;
            }
        }
        let names = ["drums", "bass", "other", "vocals"];
        for (bi, (_, _, name)) in bands.iter().enumerate() {
            let row: Vec<String> = (0..STEMS)
                .map(|s| format!("{}={:.3}", names[s], means[s][bi]))
                .collect();
            eprintln!("{name}: {}", row.join(" "));
        }
        // Every stem claims some bins somewhere.
        for stem in 0..STEMS {
            let total: f64 = means[stem].iter().sum();
            assert!(total > 0.0, "stem {} got no share at all", names[stem]);
        }
        // The bass lives low: its low-band share clearly exceeds its
        // high-band share, and the noise drums claim more high band than the
        // bass does.
        assert!(
            means[BASS][0] > means[BASS][2] * 1.5,
            "bass not low: low {:.3} high {:.3}",
            means[BASS][0],
            means[BASS][2]
        );
        assert!(
            means[DRUMS][2] > means[BASS][2],
            "drums not brighter than bass: {:.3} vs {:.3}",
            means[DRUMS][2],
            means[BASS][2]
        );
    }
}
