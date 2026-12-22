//! Audio benchmark & profiling suite (workstream C). Example only — never
//! shipped in the app. Renders inputs through the production mixer
//! (`run_mixer`, the same path the device callback drains) and reports
//! objective sound/resource metrics as JSON plus a readable table.
//!
//! ```text
//! cargo run --release --example audio_bench -- bench [--rate 48000] [--seconds 20]
//!     [--out result.json] [--keep-wav DIR]
//! cargo run --release --example audio_bench -- files <out.json> <input> [input...]
//!     [--seconds 60] [--keep-wav DIR]
//! cargo run --release --example audio_bench -- compare <a.wav> <b.wav> <out.json>
//!     [--seconds 120]
//! cargo run --release --example audio_bench -- soak <out.json> [input...]
//!     [--minutes 30] [--rate 48000] [--fast]
//! ```
//!
//! `bench` renders generated test signals (sine sweep, pink noise, quiet
//! acoustic-like, hot mastered-like, transient clicks) through every sound
//! mode, plus an equal-power crossfade between two of them. Each signal is
//! rendered twice: with normalization off, and (`+norm`) with the track's
//! measured loudness supplied, as the app does. Only the second reaches the
//! boost the Dynamic profile is allowed.
//! `files` renders real input files the same way.
//! `soak` plays a queue with a crossfade at every change, at real-time pace,
//! and samples CPU, memory and clipping once a minute.
//! `compare` is the recording-analysis mode: two WAV captures (e.g. our app
//! vs another app from the same device output) are loudness-matched and
//! reported with the same metrics plus a per-octave-band spectral difference.
//!
//! Metrics: integrated LUFS, short-term max, true peak (dBTP), PLR, crest
//! factor, LRA, clipped sample count, DC offset, inter-sample-peak overs
//! (4x Catmull-Rom approximation), octave-band magnitude deviation vs the
//! input, render cost per audio second, and peak process allocations during
//! the run.
//!
//! Two real-time factors are reported per run:
//! - `rtf` (wall): wall seconds per audio second. In this offline harness the
//!   consumer drains instantly, so the mixer's 4 ms idle sleep (taken whenever
//!   its queue target is reached) pace-limits wall RTF to roughly 0.5 — use it
//!   to compare runs against each other, not as an absolute CPU cost.
//! - `rtf_cpu`: process CPU seconds (getrusage) per audio second — the actual
//!   decode + render cost, which is the number to watch for regressions.

use ebur128::{EbuR128, Mode};
use native_core::decode::{SourceKind, SymphoniaDecoder};
use native_core::mixer::{
    run_mixer, Command, EngineEvents, NerdSnapshot, TrackInfo, TrackSource, TransitionPlan,
};
use native_core::{LoudnessMode, PlaybackState, SoundMode, TrackEndReason};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Peak-allocation counter (process-wide; the example binary only).
// ---------------------------------------------------------------------------

struct CountingAlloc;

static ALLOC_CURRENT: AtomicUsize = AtomicUsize::new(0);
static ALLOC_PEAK: AtomicUsize = AtomicUsize::new(0);

unsafe impl std::alloc::GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: std::alloc::Layout) -> *mut u8 {
        let ptr = std::alloc::System.alloc(layout);
        if !ptr.is_null() {
            let size = layout.size();
            let current = ALLOC_CURRENT.fetch_add(size, Ordering::Relaxed) + size;
            ALLOC_PEAK.fetch_max(current, Ordering::Relaxed);
        }
        ptr
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: std::alloc::Layout) {
        ALLOC_CURRENT.fetch_sub(layout.size(), Ordering::Relaxed);
        std::alloc::System.dealloc(ptr, layout)
    }
}

#[global_allocator]
static ALLOCATOR: CountingAlloc = CountingAlloc;

fn alloc_peak_reset() {
    ALLOC_PEAK.store(ALLOC_CURRENT.load(Ordering::Relaxed), Ordering::Relaxed);
}

fn alloc_peak() -> usize {
    ALLOC_PEAK.load(Ordering::Relaxed)
}

/// Process CPU seconds (user + system) via getrusage. Used for the true
/// render-cost real-time factor: the wall-clock RTF of this offline harness
/// is pace-limited by the mixer's 4 ms idle sleep once its queue target is
/// reached, so wall time alone understates fast renders and overstates slow
/// ones. Falls back to NaN off-Apple (libc is an Apple-target dependency).
#[cfg(target_vendor = "apple")]
fn process_cpu_seconds() -> f64 {
    unsafe {
        let mut ru: libc::rusage = std::mem::zeroed();
        if libc::getrusage(libc::RUSAGE_SELF, &mut ru) != 0 {
            return f64::NAN;
        }
        (ru.ru_utime.tv_sec as f64 + ru.ru_stime.tv_sec as f64)
            + (ru.ru_utime.tv_usec as f64 + ru.ru_stime.tv_usec as f64) / 1_000_000.0
    }
}

#[cfg(not(target_vendor = "apple"))]
fn process_cpu_seconds() -> f64 {
    f64::NAN
}

// ---------------------------------------------------------------------------
// Deterministic noise (xorshift64) so benchmark runs are reproducible.
// ---------------------------------------------------------------------------

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed | 1)
    }
    fn next_f32(&mut self) -> f32 {
        // xorshift64*
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        let v = x.wrapping_mul(0x2545F4914F6CDD1D);
        ((v >> 40) as f32) / ((1u64 << 24) as f32) - 1.0
    }
}

// ---------------------------------------------------------------------------
// Signal level helpers
// ---------------------------------------------------------------------------

/// One-pole DC blocker per channel (kills the near-DC buildup pink filters
/// accumulate).
fn dc_block(pcm: &mut [f32]) {
    let mut x1 = [0.0f64; 2];
    let mut y1 = [0.0f64; 2];
    for f in pcm.chunks_exact_mut(2) {
        for ch in 0..2 {
            let x0 = f[ch] as f64;
            let y0 = x0 - x1[ch] + 0.995 * y1[ch];
            x1[ch] = x0;
            y1[ch] = y0;
            f[ch] = y0 as f32;
        }
    }
}

/// Scale to a target RMS (dBFS), then pull the whole signal down if its peak
/// would exceed `peak_ceiling`.
fn normalize_rms(pcm: &mut [f32], target_dbfs: f64, peak_ceiling: f32) {
    let sum_sq: f64 = pcm.iter().map(|s| (*s as f64) * (*s as f64)).sum();
    let rms = (sum_sq / pcm.len().max(1) as f64).sqrt();
    if rms > 0.0 {
        let gain = 10f64.powf(target_dbfs / 20.0) / rms;
        for s in pcm.iter_mut() {
            *s = (*s as f64 * gain) as f32;
        }
    }
    let peak = pcm.iter().fold(0.0f32, |a, s| a.max(s.abs()));
    if peak > peak_ceiling {
        let g = peak_ceiling / peak;
        for s in pcm.iter_mut() {
            *s *= g;
        }
    }
}

// ---------------------------------------------------------------------------
// Test signal generators. All return interleaved stereo f32 at `rate`.
// ---------------------------------------------------------------------------

fn gen_sweep(rate: u32, seconds: f64) -> Vec<f32> {
    // Logarithmic 20 Hz -> 20 kHz sweep at -20 dBFS: exposes the magnitude
    // response per octave band when compared against the rendered output.
    let n = (seconds * rate as f64) as usize;
    let (f0, f1) = (20.0f64, 20_000.0f64);
    let amp = 0.1f64;
    let k = (f1 / f0).ln();
    let mut pcm = Vec::with_capacity(n * 2);
    for i in 0..n {
        let t = i as f64 / rate as f64;
        let phase = 2.0 * std::f64::consts::PI * f0 * seconds / k * ((f1 / f0).powf(t / seconds) - 1.0);
        let s = (amp * phase.sin()) as f32;
        pcm.push(s);
        pcm.push(s);
    }
    pcm
}

fn gen_pink(rate: u32, seconds: f64) -> Vec<f32> {
    // Paul Kellet's refined pink filter over white noise, DC-blocked and
    // normalized to -20 dBFS RMS. Broadband, so band-deviation and protector
    // behaviour are both exercised.
    let n = (seconds * rate as f64) as usize;
    let mut rng = Rng::new(0x9E3779B97F4A7C15);
    let (mut b0, mut b1, mut b2, mut b3, mut b4, mut b5, mut b6) =
        (0.0f32, 0.0f32, 0.0f32, 0.0f32, 0.0f32, 0.0f32, 0.0f32);
    let mut pcm = Vec::with_capacity(n * 2);
    for _ in 0..n {
        let white = rng.next_f32();
        b0 = 0.99886 * b0 + white * 0.0555179;
        b1 = 0.99332 * b1 + white * 0.0750759;
        b2 = 0.96900 * b2 + white * 0.1538520;
        b3 = 0.86650 * b3 + white * 0.3104856;
        b4 = 0.55000 * b4 + white * 0.5329522;
        b5 = -0.7616 * b5 - white * 0.0168980;
        let pink = b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362;
        b6 = white * 0.115926;
        pcm.push(pink);
        pcm.push(pink * 0.97); // slight stereo decorrelation
    }
    dc_block(&mut pcm);
    normalize_rms(&mut pcm, -20.0, 0.95);
    pcm
}

fn gen_quiet_acoustic(rate: u32, seconds: f64) -> Vec<f32> {
    // Quiet acoustic-like: sparse plucked-string notes (harmonic stacks with
    // exponential decays) over a very low noise floor, around -30 LUFS.
    let n = (seconds * rate as f64) as usize;
    let mut rng = Rng::new(0xC0FFEE);
    let notes = [220.0f64, 277.18, 329.63, 246.94, 293.66];
    let mut pcm = vec![0.0f32; n * 2];
    let note_len = 2.0f64;
    let mut note_idx = 0usize;
    let mut t_note = 0.0f64;
    for i in 0..n {
        let t = i as f64 / rate as f64;
        if t >= t_note + note_len {
            t_note += note_len;
            note_idx += 1;
        }
        let local = t - t_note;
        let f = notes[note_idx % notes.len()];
        let mut s = 0.0f64;
        for h in 1..=6 {
            let inharm = 1.0 + 0.0004 * (h * h) as f64;
            s += (2.0 * std::f64::consts::PI * f * h as f64 * inharm * local).sin()
                * (-local * (1.5 + 1.2 * h as f64)).exp()
                / h as f64;
        }
        s *= 0.05 * (1.0 - (-local * 40.0).exp()); // 25 ms attack
        let floor = rng.next_f32() as f64 * 0.0005;
        let v = (s + floor) as f32;
        pcm[i * 2] = v;
        pcm[i * 2 + 1] = v * 0.98;
    }
    normalize_rms(&mut pcm, -30.0, 0.95);
    pcm
}

fn gen_hot_mastered(rate: u32, seconds: f64) -> Vec<f32> {
    // Hot mastered-like: dense bass + mids + noise, driven into a tanh soft
    // clipper and normalized to a modern loud-master level (-10 dBFS RMS,
    // peaks near full scale) — leans on the output protector.
    let n = (seconds * rate as f64) as usize;
    let mut rng = Rng::new(0xBAD5EED);
    let mut pcm = Vec::with_capacity(n * 2);
    for i in 0..n {
        let t = i as f64 / rate as f64;
        let bass = (2.0 * std::f64::consts::PI * 55.0 * t).sin() * 0.5
            + (2.0 * std::f64::consts::PI * 110.0 * t).sin() * 0.25;
        let mut mid = 0.0f64;
        for h in 1..=8 {
            mid += (2.0 * std::f64::consts::PI * 220.0 * h as f64 * t).sin() / h as f64;
        }
        mid *= 0.18;
        let hat = rng.next_f32() as f64 * 0.15 * (t * 8.0).fract().powi(8);
        let driven = (2.0 * (bass + mid + hat)).tanh();
        let s = driven as f32;
        pcm.push(s);
        pcm.push(s);
    }
    normalize_rms(&mut pcm, -10.0, 0.98);
    pcm
}

fn gen_clicks(rate: u32, seconds: f64) -> Vec<f32> {
    // Transient clicks: a decaying noise burst every 500 ms over near
    // silence. Stresses the protector's lookahead and inter-sample peaks.
    let n = (seconds * rate as f64) as usize;
    let mut rng = Rng::new(0xC11C4);
    let period = (0.5 * rate as f64) as usize;
    let burst = (0.003 * rate as f64) as usize;
    let mut pcm = vec![0.0f32; n * 2];
    for start in (0..n).step_by(period) {
        for j in 0..burst.min(n - start) {
            let env = (-(j as f64) / (burst as f64) * 6.0).exp();
            let v = (rng.next_f32() * 0.9 * env as f32) as f32;
            pcm[(start + j) * 2] = v;
            pcm[(start + j) * 2 + 1] = v;
        }
    }
    for i in 0..n {
        if pcm[i * 2] == 0.0 {
            let floor = rng.next_f32() * 0.0003;
            pcm[i * 2] = floor;
            pcm[i * 2 + 1] = floor;
        }
    }
    pcm
}

// ---------------------------------------------------------------------------
// Metrics
// ---------------------------------------------------------------------------

#[derive(Default, Clone)]
struct Metrics {
    integrated_lufs: f64,
    short_term_max_lufs: f64,
    true_peak_dbtp: f64,
    sample_peak_dbfs: f64,
    rms_dbfs: f64,
    plr_db: f64,
    crest_db: f64,
    lra_lu: f64,
    clipped_samples: u64,
    intersample_overs: u64,
    dc_offset: f64,
}

impl Metrics {
    fn to_json(&self) -> Value {
        json!({
            "integrated_lufs": self.integrated_lufs,
            "short_term_max_lufs": self.short_term_max_lufs,
            "true_peak_dbtp": self.true_peak_dbtp,
            "sample_peak_dbfs": self.sample_peak_dbfs,
            "rms_dbfs": self.rms_dbfs,
            "plr_db": self.plr_db,
            "crest_db": self.crest_db,
            "lra_lu": self.lra_lu,
            "clipped_samples": self.clipped_samples,
            "intersample_overs": self.intersample_overs,
            "dc_offset": self.dc_offset,
        })
    }
}

/// BS.1770/EBU R128 measurement over interleaved stereo, plus the sample-domain
/// metrics the R128 meter does not provide.
fn measure(pcm: &[f32], rate: u32) -> Metrics {
    let mut m = Metrics::default();
    if pcm.is_empty() {
        return m;
    }
    let mut meter = EbuR128::new(
        2,
        rate,
        Mode::I | Mode::LRA | Mode::TRUE_PEAK | Mode::SAMPLE_PEAK,
    )
    .expect("ebur128 meter");
    // Feed in chunks so short-term loudness can be sampled over time.
    let chunk = 4096 * 2;
    let mut st_max = f64::NEG_INFINITY;
    for block in pcm.chunks(chunk) {
        meter.add_frames_f32(block).expect("add_frames_f32");
        if let Ok(v) = meter.loudness_shortterm() {
            if v.is_finite() {
                st_max = st_max.max(v);
            }
        }
    }
    m.integrated_lufs = meter.loudness_global().unwrap_or(f64::NAN);
    m.short_term_max_lufs = if st_max.is_finite() { st_max } else { f64::NAN };
    let tp = meter
        .true_peak(0)
        .unwrap_or(0.0)
        .max(meter.true_peak(1).unwrap_or(0.0));
    m.true_peak_dbtp = if tp > 0.0 { 20.0 * tp.log10() } else { f64::NEG_INFINITY };
    let sp = meter
        .sample_peak(0)
        .unwrap_or(0.0)
        .max(meter.sample_peak(1).unwrap_or(0.0));
    m.sample_peak_dbfs = if sp > 0.0 { 20.0 * sp.log10() } else { f64::NEG_INFINITY };
    m.lra_lu = meter.loudness_range().unwrap_or(f64::NAN);

    // Sample-domain metrics.
    let mut sum_sq = 0.0f64;
    let mut sum = [0.0f64; 2];
    let mut count = [0u64; 2];
    for (i, s) in pcm.iter().enumerate() {
        let x = *s as f64;
        sum_sq += x * x;
        let ch = i % 2;
        sum[ch] += x;
        count[ch] += 1;
        if x.abs() >= 1.0 {
            m.clipped_samples += 1;
        }
    }
    let rms = (sum_sq / pcm.len() as f64).sqrt();
    m.rms_dbfs = if rms > 0.0 { 20.0 * rms.log10() } else { f64::NEG_INFINITY };
    // Per-channel mean; report the larger magnitude.
    m.dc_offset = (sum[0] / count[0].max(1) as f64)
        .abs()
        .max((sum[1] / count[1].max(1) as f64).abs());
    m.plr_db = m.true_peak_dbtp - m.integrated_lufs;
    m.crest_db = m.sample_peak_dbfs - m.rms_dbfs;

    // Inter-sample-peak overs: 4x Catmull-Rom interpolation per channel,
    // counting interpolated points beyond full scale. An approximation of
    // the true (sinc) inter-sample peak — good enough to compare runs.
    let mut overs = 0u64;
    for ch in 0..2 {
        let xs: Vec<f64> = pcm.iter().skip(ch).step_by(2).map(|v| *v as f64).collect();
        for w in xs.windows(4) {
            let (x0, x1, x2, x3) = (w[0], w[1], w[2], w[3]);
            let m1 = (x2 - x0) * 0.5;
            let m2 = (x3 - x1) * 0.5;
            for t in [0.25f64, 0.5, 0.75] {
                let t2 = t * t;
                let t3 = t2 * t;
                let y = (2.0 * t3 - 3.0 * t2 + 1.0) * x1
                    + (t3 - 2.0 * t2 + t) * m1
                    + (-2.0 * t3 + 3.0 * t2) * x2
                    + (t3 - t2) * m2;
                if y.abs() > 1.0 {
                    overs += 1;
                }
            }
        }
    }
    m.intersample_overs = overs;
    m
}

// ---------------------------------------------------------------------------
// Octave-band energy via RBJ bandpass biquads (mono downmix).
// ---------------------------------------------------------------------------

const OCTAVE_CENTERS: [f64; 10] = [
    31.5, 63.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0,
];

/// Mean-square energy per octave band, in dB (10*log10). Bands at or above
/// 0.45 * rate are reported as NaN.
fn octave_band_db(pcm: &[f32], rate: u32) -> Vec<f64> {
    let mono: Vec<f64> = pcm
        .chunks_exact(2)
        .map(|f| (f[0] as f64 + f[1] as f64) * 0.5)
        .collect();
    OCTAVE_CENTERS
        .iter()
        .map(|&f0| {
            if f0 >= 0.45 * rate as f64 || mono.is_empty() {
                return f64::NAN;
            }
            // RBJ bandpass, constant 0 dB peak gain, Q = sqrt(2) (one octave).
            let w0 = 2.0 * std::f64::consts::PI * f0 / rate as f64;
            let alpha = w0.sin() / (2.0 * std::f64::consts::SQRT_2);
            let (b0, b1, b2) = (alpha, 0.0, -alpha);
            let (a0, a1, a2) = (1.0 + alpha, -2.0 * w0.cos(), 1.0 - alpha);
            let (b0, b1, b2, a1, a2) = (b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0);
            let (mut x1, mut x2, mut y1, mut y2) = (0.0, 0.0, 0.0, 0.0);
            let mut energy = 0.0f64;
            for &x0 in &mono {
                let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
                x2 = x1;
                x1 = x0;
                y2 = y1;
                y1 = y0;
                energy += y0 * y0;
            }
            let ms = energy / mono.len() as f64;
            if ms > 0.0 {
                10.0 * ms.log10()
            } else {
                f64::NEG_INFINITY
            }
        })
        .collect()
}

fn band_deviation_db(input: &[f32], output: &[f32], rate: u32) -> Vec<f64> {
    let a = octave_band_db(input, rate);
    let b = octave_band_db(output, rate);
    a.iter()
        .zip(b.iter())
        .map(|(x, y)| {
            if x.is_finite() && y.is_finite() {
                y - x
            } else {
                f64::NAN
            }
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Mixer harness: render through the production mixer and capture its output.
// ---------------------------------------------------------------------------

struct BenchEvents {
    ended: AtomicBool,
    handoffs: AtomicU64,
    errors: Mutex<Vec<String>>,
}

impl EngineEvents for BenchEvents {
    fn state_changed(&self, _: PlaybackState) {}
    fn track_ended(&self, _: TrackEndReason, _: String) {
        self.ended.store(true, Ordering::Release);
    }
    fn error(&self, message: String) {
        eprintln!("engine error: {message}");
        self.errors.lock().unwrap().push(message);
    }
    fn handoff(&self, _: TrackInfo) {
        self.handoffs.fetch_add(1, Ordering::Release);
    }
    fn duration_changed(&self, _: f64) {}
}

struct Capture {
    pcm: Vec<f32>,
    wall: Duration,
    cpu_seconds: f64,
    errors: Vec<String>,
}

fn track_source(path: &str, title: &str, start_seconds: f64, duration_seconds: f64, plan: TransitionPlan) -> TrackSource {
    TrackSource {
        source: path.to_string(),
        title: title.to_string(),
        artist: String::new(),
        start_seconds,
        plan,
        headers: HashMap::new(),
        claimed_kbps: 0,
        duration_seconds,
        loudness_db: None,
    }
}

/// Runs the production mixer over `load` (optionally with `next` queued for a
/// crossfade) at `rate`, draining the output ring as fast as possible.
/// Returns the captured interleaved stereo output and the wall time — the
/// wall time over captured seconds is the real-time factor (decode included,
/// since the mixer thread decodes ahead of the render).
fn capture_through_mixer(
    rate: u32,
    mode: SoundMode,
    load: TrackSource,
    next: Option<TrackSource>,
    capture_seconds: f64,
) -> Capture {
    let events = Arc::new(BenchEvents {
        ended: AtomicBool::new(false),
        handoffs: AtomicU64::new(0),
        errors: Mutex::new(Vec::new()),
    });
    let buffered = Arc::new(AtomicU64::new(0));
    let position = Arc::new(AtomicU64::new(0));
    let duration = Arc::new(AtomicU64::new(0));
    let shutdown = Arc::new(AtomicBool::new(false));
    let (tx, rx) = crossbeam_channel::unbounded::<Command>();
    let (producer, mut consumer) = rtrb::RingBuffer::<f32>::new(rate as usize * 2);
    let worker = {
        let events = events.clone();
        let buffered = buffered.clone();
        let position = position.clone();
        let duration = duration.clone();
        let shutdown = shutdown.clone();
        std::thread::spawn(move || {
            run_mixer(
                rx,
                producer,
                buffered,
                position,
                duration,
                rate,
                events,
                shutdown,
                Arc::new(AtomicBool::new(false)),
                Arc::new(AtomicBool::new(false)),
                Arc::new(Mutex::new(NerdSnapshot::default())),
            )
        })
    };
    tx.send(Command::SetSoundMode(mode)).unwrap();
    tx.send(Command::SetLoudnessMatch(load.title.ends_with(MATCHED))).unwrap();
    // A supplied figure is only useful with normalization on, and the other
    // way round, so the one implies the other.
    let loudness_mode = if load.loudness_db.is_some() { LoudnessMode::Track } else { LoudnessMode::Off };
    tx.send(Command::SetLoudnessMode(loudness_mode)).unwrap();
    let (reply_tx, reply_rx) = crossbeam_channel::bounded(1);
    tx.send(Command::Load {
        request: load,
        reply: reply_tx,
    })
    .unwrap();
    let load_result = reply_rx.recv_timeout(Duration::from_secs(60));
    if let Some(next) = next {
        tx.send(Command::QueueNext { request: next }).unwrap();
    }
    let mut early_errors: Vec<String> = Vec::new();
    match load_result {
        Ok(Ok(_)) => {}
        Ok(Err(e)) => early_errors.push(format!("load failed: {e}")),
        Err(e) => early_errors.push(format!("load reply failed: {e}")),
    }
    if !early_errors.is_empty() {
        tx.send(Command::Shutdown).ok();
        shutdown.store(true, Ordering::Release);
        let _ = worker.join();
        return Capture {
            pcm: Vec::new(),
            wall: Duration::ZERO,
            cpu_seconds: 0.0,
            errors: early_errors,
        };
    }

    alloc_peak_reset();
    let cpu_started = process_cpu_seconds();
    let started = Instant::now();
    let target = (capture_seconds * rate as f64 * 2.0) as usize;
    let mut pcm = Vec::new();
    let deadline = started + Duration::from_secs(300);
    while Instant::now() < deadline && pcm.len() < target {
        let mut frames = 0u64;
        while consumer.slots() >= 2 {
            pcm.push(consumer.pop().unwrap());
            pcm.push(consumer.pop().unwrap());
            frames += 1;
        }
        if frames > 0 {
            // Acknowledge the drained frames so the mixer keeps rendering
            // (same consumer-side accounting automix_render uses).
            let mut current = buffered.load(Ordering::Relaxed);
            while current > 0 {
                match buffered.compare_exchange_weak(
                    current,
                    current.saturating_sub(frames),
                    Ordering::Relaxed,
                    Ordering::Relaxed,
                ) {
                    Ok(_) => break,
                    Err(v) => current = v,
                }
            }
        }
        if events.ended.load(Ordering::Acquire) && consumer.slots() == 0 {
            break;
        }
        if frames == 0 {
            std::thread::sleep(Duration::from_micros(200));
        }
    }
    let wall = started.elapsed();
    let cpu_seconds = process_cpu_seconds() - cpu_started;
    tx.send(Command::Shutdown).ok();
    shutdown.store(true, Ordering::Release);
    let _ = worker.join();
    let errors = events.errors.lock().unwrap().clone();
    Capture {
        pcm,
        wall,
        cpu_seconds,
        errors,
    }
}

// ---------------------------------------------------------------------------
// Decoding helpers (input-side measurement and compare mode).
// ---------------------------------------------------------------------------

fn decode_file(path: &str, max_seconds: f64) -> Result<(Vec<f32>, u32), String> {
    let kind = SourceKind::parse(path);
    let mut decoder = SymphoniaDecoder::open(&kind, &HashMap::new()).map_err(|e| e.to_string())?;
    let rate = decoder.sample_rate();
    if rate == 0 {
        return Err(format!("{path}: zero sample rate"));
    }
    let want = (max_seconds * rate as f64) as usize * 2;
    let mut pcm = Vec::new();
    while pcm.len() < want {
        let chunk = decoder.read_stereo(4096).map_err(|e| e.to_string())?;
        if chunk.is_empty() {
            break;
        }
        pcm.extend_from_slice(&chunk);
    }
    Ok((pcm, rate))
}

fn file_duration(path: &str) -> f64 {
    let kind = SourceKind::parse(path);
    SymphoniaDecoder::open(&kind, &HashMap::new())
        .ok()
        .and_then(|d| d.duration_seconds())
        .filter(|s| s.is_finite() && *s > 0.0)
        .unwrap_or(0.0)
}

// ---------------------------------------------------------------------------
// Reporting
// ---------------------------------------------------------------------------

fn mode_name(mode: SoundMode) -> String {
    // Debug-derived name: stays correct when SoundMode gains variants (e.g.
    // Dynamic) without this example having to name them in a match.
    format!("{mode:?}").to_lowercase()
}

fn bench_modes() -> Vec<SoundMode> {
    vec![SoundMode::Transparent, SoundMode::Enhanced, SoundMode::Dynamic]
}

/// The loudness YouTube's `loudnessDb` is measured against, in LUFS. The app
/// passes that figure through, and the engine corrects towards it.
const REFERENCE_LUFS: f64 = -14.0;

/// Marks the runs that ask the engine to match the profiles' loudness.
const MATCHED: &str = "+matched";

/// Every profile, without a loudness figure, with the track's own, and with
/// the engine's own loudness matching for comparisons on top.
fn cells(name: &str, pcm: &[f32], rate: u32) -> Vec<(String, Option<f64>, SoundMode)> {
    let measured = measure(pcm, rate).integrated_lufs;
    let mut cells: Vec<_> = bench_modes().into_iter().map(|m| (name.to_string(), None, m)).collect();
    if measured.is_finite() {
        let db = Some(measured - REFERENCE_LUFS);
        for suffix in ["+norm", MATCHED] {
            cells.extend(bench_modes().into_iter().map(|m| (format!("{name}{suffix}"), db, m)));
        }
    }
    cells
}

/// What is left of each profile once loudness is taken out: its band levels
/// and dynamics against Transparent's, with the difference in integrated
/// loudness removed. A louder version of the same sound comes out as zeros,
/// so anything here is an actual change in the sound.
fn matched_to_transparent(runs: &[RunRecord]) -> Vec<Value> {
    let reference = mode_name(SoundMode::Transparent);
    runs.iter()
        .filter(|r| r.mode != reference)
        .filter_map(|r| {
            let base = runs.iter().find(|b| b.name == r.name && b.mode == reference)?;
            let gain = base.output.integrated_lufs - r.output.integrated_lufs;
            if !gain.is_finite() {
                return None;
            }
            let bands: Vec<f64> = r
                .output_bands_db
                .iter()
                .zip(&base.output_bands_db)
                .map(|(a, b)| a + gain - b)
                .collect();
            Some(json!({
                "name": r.name,
                "mode": r.mode,
                "louder_by_db": -gain,
                "band_difference_db": bands,
                "plr_difference_db": r.output.plr_db - base.output.plr_db,
                "lra_difference_lu": r.output.lra_lu - base.output.lra_lu,
            }))
        })
        .collect()
}

fn print_matched_summary(runs: &[RunRecord]) {
    println!("\nagainst Transparent, loudness matched (dB):");
    println!("  {:<28} {:<9} {:>7} {:>6} {:>6}  bands 31.5 Hz .. 16 kHz", "run", "mode", "louder", "PLR", "LRA");
    for row in matched_to_transparent(runs) {
        let number = |key: &str| row[key].as_f64().unwrap_or(f64::NAN);
        let bands = row["band_difference_db"]
            .as_array()
            .map(|b| b.iter().map(|v| fmt(v.as_f64().unwrap_or(f64::NAN), 5, 1)).collect::<Vec<_>>().join(" "))
            .unwrap_or_default();
        println!(
            "  {:<28} {:<9} {} {} {}  {bands}",
            row["name"].as_str().unwrap_or(""),
            row["mode"].as_str().unwrap_or(""),
            fmt(number("louder_by_db"), 7, 2),
            fmt(number("plr_difference_db"), 6, 2),
            fmt(number("lra_difference_lu"), 6, 2),
        );
    }
}

fn fmt(v: f64, width: usize, precision: usize) -> String {
    if v.is_finite() {
        format!("{v:width$.precision$}", width = width, precision = precision)
    } else {
        format!("{:>width$}", "-", width = width)
    }
}

fn print_run_row(name: &str, mode: &str, m: &Metrics, rtf: f64, rtf_cpu: f64, peak_alloc: usize) {
    println!(
        "{:<22} {:<11} {} {} {} {} {} {} {} {} {} {} {}",
        name,
        mode,
        fmt(m.integrated_lufs, 8, 2),
        fmt(m.short_term_max_lufs, 8, 2),
        fmt(m.true_peak_dbtp, 8, 2),
        fmt(m.plr_db, 6, 2),
        fmt(m.crest_db, 6, 2),
        fmt(m.lra_lu, 6, 2),
        format!("{:>7}", m.clipped_samples),
        format!("{:>7}", m.intersample_overs),
        fmt(rtf, 6, 3),
        fmt(rtf_cpu, 6, 3),
        format!("{:>9}", peak_alloc),
    );
}

fn print_header() {
    println!(
        "{:<22} {:<11} {:>8} {:>8} {:>8} {:>6} {:>6} {:>6} {:>7} {:>7} {:>6} {:>6} {:>9}",
        "run", "mode", "LUFS-I", "ST-max", "dBTP", "PLR", "crest", "LRA", "clip", "ISPovr", "RTF", "cpuRTF", "peakAlloc"
    );
}

struct RunRecord {
    name: String,
    kind: String,
    mode: String,
    input: String,
    seconds_captured: f64,
    wall_seconds: f64,
    cpu_seconds: f64,
    rtf: f64,
    rtf_cpu: f64,
    peak_alloc_bytes: usize,
    output: Metrics,
    input_metrics: Option<Metrics>,
    band_deviation_db: Option<Vec<f64>>,
    /// Octave-band level of the output, for comparing profiles at one loudness.
    output_bands_db: Vec<f64>,
    /// The loudness figure handed to the mixer; `None` is normalization off.
    loudness_db: Option<f64>,
    errors: Vec<String>,
}

impl RunRecord {
    fn to_json(&self) -> Value {
        json!({
            "name": self.name,
            "kind": self.kind,
            "mode": self.mode,
            "input": self.input,
            "seconds_captured": self.seconds_captured,
            "wall_seconds": self.wall_seconds,
            "cpu_seconds": self.cpu_seconds,
            "rtf": self.rtf,
            "rtf_cpu": self.rtf_cpu,
            "peak_alloc_bytes": self.peak_alloc_bytes,
            "output": self.output.to_json(),
            "input_metrics": self.input_metrics.as_ref().map(|m| m.to_json()),
            "octave_band_deviation_db": self.band_deviation_db,
            "octave_band_centers_hz": OCTAVE_CENTERS,
            "output_octave_band_db": self.output_bands_db,
            "loudness_db": self.loudness_db,
            "errors": self.errors,
        })
    }
}

fn run_one(
    name: &str,
    kind: &str,
    input_label: &str,
    rate: u32,
    mode: SoundMode,
    load: TrackSource,
    next: Option<TrackSource>,
    capture_seconds: f64,
    input_pcm: Option<&[f32]>,
    keep_wav_dir: Option<&Path>,
) -> RunRecord {
    let loudness_db = load.loudness_db;
    let capture = capture_through_mixer(rate, mode, load, next, capture_seconds);
    let seconds_captured = capture.pcm.len() as f64 / 2.0 / rate as f64;
    let rtf = if seconds_captured > 0.0 {
        capture.wall.as_secs_f64() / seconds_captured
    } else {
        f64::NAN
    };
    let rtf_cpu = if seconds_captured > 0.0 && capture.cpu_seconds.is_finite() {
        capture.cpu_seconds / seconds_captured
    } else {
        f64::NAN
    };
    let output = measure(&capture.pcm, rate);
    let output_bands_db = octave_band_db(&capture.pcm, rate);
    let (input_metrics, band_deviation_db) = match input_pcm {
        Some(input) if !input.is_empty() => {
            let im = measure(input, rate);
            let dev = band_deviation_db(input, &capture.pcm, rate);
            (Some(im), Some(dev))
        }
        _ => (None, None),
    };
    if let Some(dir) = keep_wav_dir {
        let _ = std::fs::create_dir_all(dir);
        let wav = dir.join(format!("{}-{}.wav", name, mode_name(mode)));
        if let Err(e) = native_core::diagnostics::write_float_wav(&wav, rate, &capture.pcm) {
            eprintln!("keep-wav failed for {wav:?}: {e}");
        }
    }
    print_run_row(name, &mode_name(mode), &output, rtf, rtf_cpu, alloc_peak());
    RunRecord {
        name: name.to_string(),
        kind: kind.to_string(),
        mode: mode_name(mode),
        input: input_label.to_string(),
        seconds_captured,
        wall_seconds: capture.wall.as_secs_f64(),
        cpu_seconds: capture.cpu_seconds,
        rtf,
        rtf_cpu,
        peak_alloc_bytes: alloc_peak(),
        output,
        input_metrics,
        band_deviation_db,
        output_bands_db,
        loudness_db,
        errors: capture.errors,
    }
}

// ---------------------------------------------------------------------------
// Modes
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------

/// Options that take a value; anything else starting with `--` is a flag.
const VALUE_OPTIONS: [&str; 5] = ["--rate", "--seconds", "--out", "--keep-wav", "--minutes"];

struct Parsed {
    positionals: Vec<String>,
    options: HashMap<String, String>,
}

fn parse_args(args: &[String]) -> Parsed {
    let mut parsed = Parsed {
        positionals: Vec::new(),
        options: HashMap::new(),
    };
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        if a.starts_with("--") {
            if VALUE_OPTIONS.contains(&a.as_str()) {
                if let Some(v) = args.get(i + 1) {
                    parsed.options.insert(a.clone(), v.clone());
                    i += 2;
                    continue;
                }
            }
            parsed.options.insert(a.clone(), String::new());
        } else {
            parsed.positionals.push(a.clone());
        }
        i += 1;
    }
    parsed
}

impl Parsed {
    fn option(&self, name: &str) -> Option<&str> {
        self.options.get(name).map(String::as_str)
    }
    fn parse_option<T: std::str::FromStr>(&self, name: &str, default: T) -> Result<T, String> {
        match self.option(name) {
            Some(v) => v
                .parse()
                .map_err(|_| format!("bad value for {name}: {v}")),
            None => Ok(default),
        }
    }
}

fn cmd_bench(args: &[String]) -> Result<(), String> {
    let parsed = parse_args(args);
    let rate: u32 = parsed.parse_option("--rate", 48000)?;
    let seconds: f64 = parsed.parse_option("--seconds", 20.0)?;
    let out = parsed.option("--out").map(str::to_string);
    let keep_wav = parsed.option("--keep-wav").map(PathBuf::from);

    // Generated signals are rendered through the mixer from real files, so
    // write them to a temp directory first (float WAV, decoded back by the
    // production decoder — the same path a local file takes in the app).
    let temp = std::env::temp_dir().join(format!("bitchord-audio-bench-{}", std::process::id()));
    std::fs::create_dir_all(&temp).map_err(|e| e.to_string())?;
    let signals: Vec<(&str, Vec<f32>)> = vec![
        ("sweep", gen_sweep(rate, seconds)),
        ("pink-noise", gen_pink(rate, seconds)),
        ("quiet-acoustic", gen_quiet_acoustic(rate, seconds)),
        ("hot-mastered", gen_hot_mastered(rate, seconds)),
        ("transient-clicks", gen_clicks(rate, seconds)),
    ];
    let mut signal_files: Vec<(String, PathBuf, Vec<f32>)> = Vec::new();
    for (name, pcm) in signals {
        let path = temp.join(format!("{name}.wav"));
        native_core::diagnostics::write_float_wav(&path, rate, &pcm).map_err(|e| e.to_string())?;
        signal_files.push((name.to_string(), path, pcm));
    }

    print_header();
    let mut runs = Vec::new();
    for (name, path, pcm) in &signal_files {
        for (name, loudness_db, mode) in cells(name, pcm, rate) {
            let mut load = track_source(
                &path.to_string_lossy(),
                &name,
                0.0,
                seconds,
                TransitionPlan::default(),
            );
            load.loudness_db = loudness_db;
            runs.push(run_one(
                &name,
                "signal",
                &format!("generated:{name}"),
                rate,
                mode,
                load,
                None,
                seconds + 1.0,
                Some(pcm),
                keep_wav.as_deref(),
            ));
        }
    }

    // Crossfade: quiet acoustic out, hot mastered in, 6 s equal-power fade,
    // started 6 s before the fade so the mixer's arm lead is satisfied (the
    // same shape automix_render uses).
    let xfade_seconds = 24.0f64;
    let fade = 6.0f64;
    let lead = 6.0f64;
    let quiet = gen_quiet_acoustic(rate, xfade_seconds);
    let hot = gen_hot_mastered(rate, xfade_seconds);
    let quiet_path = temp.join("xfade-out.wav");
    let hot_path = temp.join("xfade-in.wav");
    native_core::diagnostics::write_float_wav(&quiet_path, rate, &quiet).map_err(|e| e.to_string())?;
    native_core::diagnostics::write_float_wav(&hot_path, rate, &hot).map_err(|e| e.to_string())?;
    let start_at = xfade_seconds - fade - lead;
    for mode in bench_modes() {
        let mut plan = TransitionPlan::default();
        plan.fade_seconds = fade;
        plan.reason = "audio-bench crossfade".into();
        let load = track_source(
            &quiet_path.to_string_lossy(),
            "xfade-out",
            start_at,
            xfade_seconds,
            TransitionPlan::default(),
        );
        let next = track_source(&hot_path.to_string_lossy(), "xfade-in", 0.0, xfade_seconds, plan);
        runs.push(run_one(
            "crossfade-quiet-to-hot",
            "crossfade",
            "generated:quiet-acoustic->hot-mastered",
            rate,
            mode,
            load,
            Some(next),
            xfade_seconds - start_at + 2.0,
            None,
            keep_wav.as_deref(),
        ));
    }

    let _ = std::fs::remove_dir_all(&temp);

    let report = json!({
        "tool": "audio_bench",
        "schema": 1,
        "mode": "bench",
        "rate": rate,
        "created_unix": std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0),
        "runs": runs.iter().map(|r| r.to_json()).collect::<Vec<_>>(),
        "matched_to_transparent": matched_to_transparent(&runs),
    });
    write_report(&report, out.as_deref())?;
    print_deviation_summary(&runs);
    print_matched_summary(&runs);
    Ok(())
}

fn cmd_files(args: &[String]) -> Result<(), String> {
    let parsed = parse_args(args);
    // positionals: [0] = "files", [1] = out.json, rest = inputs.
    if parsed.positionals.len() < 3 {
        return Err("usage: audio_bench files <out.json> <input> [input...] [--seconds 60] [--keep-wav DIR]".into());
    }
    let out = parsed.positionals[1].clone();
    let inputs: Vec<String> = parsed.positionals[2..].to_vec();
    let max_seconds: f64 = parsed.parse_option("--seconds", 60.0)?;
    let keep_wav = parsed.option("--keep-wav").map(PathBuf::from);

    print_header();
    let mut runs = Vec::new();
    for path in &inputs {
        let (input_pcm, rate) = decode_file(path, max_seconds)?;
        let duration = file_duration(path);
        let capture_seconds = if duration > 0.0 {
            duration.min(max_seconds) + 1.0
        } else {
            max_seconds + 1.0
        };
        let name = Path::new(path)
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| path.clone());
        for (name, loudness_db, mode) in cells(&name, &input_pcm, rate) {
            let mut load = track_source(path, &name, 0.0, duration, TransitionPlan::default());
            load.loudness_db = loudness_db;
            runs.push(run_one(
                &name,
                "file",
                path,
                rate,
                mode,
                load,
                None,
                capture_seconds,
                Some(&input_pcm),
                keep_wav.as_deref(),
            ));
        }
    }

    let report = json!({
        "tool": "audio_bench",
        "schema": 1,
        "mode": "files",
        "created_unix": std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0),
        "runs": runs.iter().map(|r| r.to_json()).collect::<Vec<_>>(),
        "matched_to_transparent": matched_to_transparent(&runs),
    });
    write_report(&report, Some(&out))?;
    print_deviation_summary(&runs);
    print_matched_summary(&runs);
    Ok(())
}

/// Recording-analysis mode: two WAV captures of the same program (e.g. our
/// app vs another app, recorded from the same device output). Loudness-match
/// B to A, then report both with the full metric set plus the per-octave-band
/// spectral difference.
fn cmd_compare(args: &[String]) -> Result<(), String> {
    let parsed = parse_args(args);
    // positionals: [0] = "compare", [1] = a.wav, [2] = b.wav, [3] = out.json.
    if parsed.positionals.len() < 4 {
        return Err("usage: audio_bench compare <a.wav> <b.wav> <out.json> [--seconds 120]".into());
    }
    let (path_a, path_b, out) = (
        parsed.positionals[1].clone(),
        parsed.positionals[2].clone(),
        parsed.positionals[3].clone(),
    );
    let max_seconds: f64 = parsed.parse_option("--seconds", 120.0)?;

    let (pcm_a, rate_a) = decode_file(&path_a, max_seconds)?;
    let (pcm_b, rate_b) = decode_file(&path_b, max_seconds)?;
    if rate_a != rate_b {
        return Err(format!(
            "sample rates differ ({rate_a} vs {rate_b}); capture both at the same rate"
        ));
    }
    let rate = rate_a;
    let metrics_a = measure(&pcm_a, rate);
    let metrics_b = measure(&pcm_b, rate);

    // Loudness-match B to A (clamped to a sane range so a broken capture
    // cannot produce a ridiculous gain).
    let match_gain_db = if metrics_a.integrated_lufs.is_finite() && metrics_b.integrated_lufs.is_finite() {
        (metrics_a.integrated_lufs - metrics_b.integrated_lufs).clamp(-20.0, 20.0)
    } else {
        0.0
    };
    let gain = 10f64.powf(match_gain_db / 20.0) as f32;
    let pcm_b_matched: Vec<f32> = pcm_b.iter().map(|s| s * gain).collect();
    let metrics_b_matched = measure(&pcm_b_matched, rate);

    let bands_a = octave_band_db(&pcm_a, rate);
    let bands_b = octave_band_db(&pcm_b_matched, rate);
    let band_diff: Vec<f64> = bands_a
        .iter()
        .zip(bands_b.iter())
        .map(|(a, b)| if a.is_finite() && b.is_finite() { a - b } else { f64::NAN })
        .collect();

    println!("compare: A={path_a} B={path_b} (B gained {match_gain_db:+.2} dB to match A)");
    print_header();
    print_run_row("A", "capture", &metrics_a, f64::NAN, f64::NAN, 0);
    print_run_row("B", "capture", &metrics_b, f64::NAN, f64::NAN, 0);
    print_run_row("B-matched", "capture", &metrics_b_matched, f64::NAN, f64::NAN, 0);
    println!("\nper-octave-band level (dB, mono downmix) and difference A - B-matched:");
    println!("{:>10} {:>10} {:>10} {:>10}", "center Hz", "A", "B match", "diff");
    for (i, &f) in OCTAVE_CENTERS.iter().enumerate() {
        println!(
            "{:>10} {} {} {}",
            f as i64,
            fmt(bands_a[i], 10, 2),
            fmt(bands_b[i], 10, 2),
            fmt(band_diff[i], 10, 2),
        );
    }

    let report = json!({
        "tool": "audio_bench",
        "schema": 1,
        "mode": "compare",
        "rate": rate,
        "created_unix": std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0),
        "a": { "path": path_a, "metrics": metrics_a.to_json(), "octave_band_db": bands_a },
        "b": { "path": path_b, "metrics": metrics_b.to_json(), "octave_band_db": octave_band_db(&pcm_b, rate) },
        "match_gain_db": match_gain_db,
        "b_matched": { "metrics": metrics_b_matched.to_json(), "octave_band_db": bands_b },
        "band_difference_db": band_diff,
        "octave_band_centers_hz": OCTAVE_CENTERS,
    });
    write_report(&report, Some(&out))?;
    Ok(())
}

/// Resident memory of this process, in bytes.
#[cfg(target_vendor = "apple")]
fn resident_bytes() -> u64 {
    let pid = std::process::id().to_string();
    std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &pid])
        .output()
        .ok()
        .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<u64>().ok())
        .map_or(0, |kb| kb * 1024)
}

#[cfg(not(target_vendor = "apple"))]
fn resident_bytes() -> u64 {
    0
}

/// Plays a looping queue with a crossfade at each change, as the device would
/// pull it, and samples the cost once a minute. What it looks for is drift: a
/// number that is still climbing at the end.
fn cmd_soak(args: &[String]) -> Result<(), String> {
    let parsed = parse_args(args);
    if parsed.positionals.len() < 2 {
        return Err("usage: audio_bench soak <out.json> [input...] [--minutes 30] [--rate 48000] [--fast]".into());
    }
    let out = parsed.positionals[1].clone();
    let minutes: f64 = parsed.parse_option("--minutes", 30.0)?;
    let rate: u32 = parsed.parse_option("--rate", 48000)?;
    // Skips the pacing, to check the harness itself.
    let fast = parsed.option("--fast").is_some();

    let temp = std::env::temp_dir().join(format!("bitchord-audio-soak-{}", std::process::id()));
    std::fs::create_dir_all(&temp).map_err(|e| e.to_string())?;
    let mut tracks: Vec<(String, f64, Option<f64>)> = Vec::new();
    if parsed.positionals.len() > 2 {
        for path in &parsed.positionals[2..] {
            let (pcm, file_rate) = decode_file(path, 60.0)?;
            let lufs = measure(&pcm, file_rate).integrated_lufs;
            tracks.push((path.clone(), file_duration(path), lufs.is_finite().then_some(lufs - REFERENCE_LUFS)));
        }
    } else {
        let seconds = 60.0;
        for (name, pcm) in [
            ("quiet", gen_quiet_acoustic(rate, seconds)),
            ("hot", gen_hot_mastered(rate, seconds)),
            ("pink", gen_pink(rate, seconds)),
        ] {
            let path = temp.join(format!("{name}.wav"));
            native_core::diagnostics::write_float_wav(&path, rate, &pcm).map_err(|e| e.to_string())?;
            let lufs = measure(&pcm, rate).integrated_lufs;
            tracks.push((path.to_string_lossy().into_owned(), seconds, Some(lufs - REFERENCE_LUFS)));
        }
    }
    let track = |index: usize| {
        let (path, duration, loudness_db) = &tracks[index % tracks.len()];
        let mut plan = TransitionPlan::default();
        plan.fade_seconds = 6.0;
        plan.reason = "audio-bench soak".into();
        let mut source = track_source(path, &format!("soak-{index}"), 0.0, *duration, plan);
        source.loudness_db = *loudness_db;
        source
    };

    let events = Arc::new(BenchEvents {
        ended: AtomicBool::new(false),
        handoffs: AtomicU64::new(0),
        errors: Mutex::new(Vec::new()),
    });
    let buffered = Arc::new(AtomicU64::new(0));
    let shutdown = Arc::new(AtomicBool::new(false));
    let (tx, rx) = crossbeam_channel::unbounded::<Command>();
    let (producer, mut consumer) = rtrb::RingBuffer::<f32>::new(rate as usize * 2);
    let worker = {
        let (events, buffered, shutdown) = (events.clone(), buffered.clone(), shutdown.clone());
        std::thread::spawn(move || {
            run_mixer(
                rx,
                producer,
                buffered,
                Arc::new(AtomicU64::new(0)),
                Arc::new(AtomicU64::new(0)),
                rate,
                events,
                shutdown,
                Arc::new(AtomicBool::new(false)),
                Arc::new(AtomicBool::new(false)),
                Arc::new(Mutex::new(NerdSnapshot::default())),
            )
        })
    };
    tx.send(Command::SetSoundMode(SoundMode::Dynamic)).unwrap();
    tx.send(Command::SetLoudnessMode(LoudnessMode::Track)).unwrap();
    let (reply_tx, reply_rx) = crossbeam_channel::bounded(1);
    tx.send(Command::Load { request: track(0), reply: reply_tx }).unwrap();
    reply_rx
        .recv_timeout(Duration::from_secs(60))
        .map_err(|e| e.to_string())?
        .map_err(|e| format!("load failed: {e}"))?;
    tx.send(Command::QueueNext { request: track(1) }).unwrap();

    println!("{:>6} {:>6} {:>9} {:>9} {:>8} {:>6} {:>9}", "min", "cpu%", "alloc MB", "rss MB", "changes", "clip", "underrun");
    let started = Instant::now();
    let total = (minutes * 60.0 * rate as f64) as u64;
    let block = (rate / 100) as u64;
    let (mut played, mut queued, mut clipped, mut underruns, mut peak) = (0u64, 1u64, 0u64, 0u64, 0.0f32);
    let mut samples = Vec::new();
    let mut next_sample = 60 * rate as u64;
    let (mut cpu_mark, mut wall_mark) = (process_cpu_seconds(), Instant::now());
    while played < total && !events.ended.load(Ordering::Acquire) {
        if fast {
            while consumer.slots() < block as usize * 2 && !events.ended.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_micros(200));
            }
        } else {
            let due = started + Duration::from_secs_f64(played as f64 / rate as f64);
            if let Some(wait) = due.checked_duration_since(Instant::now()) {
                std::thread::sleep(wait);
            }
        }
        let ready = (consumer.slots() / 2).min(block as usize) as u64;
        if ready < block {
            underruns += 1;
        }
        for _ in 0..ready * 2 {
            let s = consumer.pop().unwrap_or(0.0).abs();
            peak = peak.max(s);
            clipped += (s >= 1.0) as u64;
        }
        buffered.fetch_sub(ready, Ordering::Relaxed);
        // Time passes on a device whether or not the samples were there.
        played += if fast { ready } else { block };
        let done = events.handoffs.load(Ordering::Acquire);
        if done >= queued {
            queued = done + 1;
            tx.send(Command::QueueNext { request: track(queued as usize) }).unwrap();
        }
        if played >= next_sample || played >= total {
            next_sample += 60 * rate as u64;
            let cpu = process_cpu_seconds();
            let percent = 100.0 * (cpu - cpu_mark) / wall_mark.elapsed().as_secs_f64().max(1e-9);
            (cpu_mark, wall_mark) = (cpu, Instant::now());
            let minute = played as f64 / rate as f64 / 60.0;
            let alloc = ALLOC_CURRENT.load(Ordering::Relaxed);
            let rss = resident_bytes();
            println!(
                "{minute:>6.1} {percent:>6.2} {:>9.1} {:>9.1} {done:>8} {clipped:>6} {underruns:>9}",
                alloc as f64 / 1e6,
                rss as f64 / 1e6,
            );
            samples.push(json!({
                "minute": minute, "cpu_percent": percent, "alloc_bytes": alloc,
                "rss_bytes": rss, "track_changes": done, "clipped_samples": clipped, "underruns": underruns,
            }));
        }
    }
    let stopped_early = played < total;
    tx.send(Command::Shutdown).ok();
    shutdown.store(true, Ordering::Release);
    let _ = worker.join();
    let _ = std::fs::remove_dir_all(&temp);
    let errors = events.errors.lock().unwrap().clone();
    write_report(
        &json!({
            "tool": "audio_bench", "schema": 1, "mode": "soak", "rate": rate,
            "realtime": !fast, "minutes": played as f64 / rate as f64 / 60.0,
            "peak_dbfs": 20.0 * (peak as f64).log10(), "stopped_early": stopped_early,
            "errors": errors, "samples": samples,
        }),
        Some(&out),
    )?;
    if stopped_early {
        return Err("the queue ended before the time was up".into());
    }
    Ok(())
}

fn write_report(report: &Value, out: Option<&str>) -> Result<(), String> {
    let text = serde_json::to_string_pretty(report).map_err(|e| e.to_string())?;
    match out {
        Some(path) => {
            if let Some(parent) = Path::new(path).parent() {
                std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            std::fs::write(path, text).map_err(|e| e.to_string())?;
            eprintln!("wrote {path}");
        }
        None => println!("{text}"),
    }
    Ok(())
}

fn print_deviation_summary(runs: &[RunRecord]) {
    println!("\nmax |octave-band deviation| vs input (dB):");
    for r in runs {
        if let Some(dev) = &r.band_deviation_db {
            let worst = dev
                .iter()
                .filter(|v| v.is_finite())
                .fold(0.0f64, |acc, v| acc.max(v.abs()));
            println!("  {:<22} {:<11} {:.2}", r.name, r.mode, worst);
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("bench") => cmd_bench(&args[1..]),
        Some("files") => cmd_files(&args),
        Some("compare") => cmd_compare(&args),
        Some("soak") => cmd_soak(&args),
        _ => Err(
            "usage:\n  audio_bench bench [--rate 48000] [--seconds 20] [--out result.json] [--keep-wav DIR]\n  audio_bench files <out.json> <input> [input...] [--seconds 60] [--keep-wav DIR]\n  audio_bench compare <a.wav> <b.wav> <out.json> [--seconds 120]\n  audio_bench soak <out.json> [input...] [--minutes 30] [--fast]"
                .into(),
        ),
    };
    if let Err(e) = result {
        eprintln!("audio_bench: {e}");
        std::process::exit(2);
    }
}
