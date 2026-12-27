//! Lastwave Reference acoustic contour, derived from ec11a43 (GPL-3.0).
//! Float headroom is retained until the shared output protector.
use std::collections::VecDeque;
use std::f64::consts::PI;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SoundMode {
    Transparent,
    Enhanced,
    /// Fuller, consistent perceived loudness: normalization may boost quiet
    /// tracks by up to +3 dB and a per-deck soft-knee compressor controls the
    /// peaks the boost would otherwise push into the limiter. The clarity
    /// exciter and spatial stages stay off — Dynamic is a loudness profile,
    /// not a tone colour.
    Dynamic,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ClarityPreset {
    Reference,
    Speaker,
    Headphone,
    Dac,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum LoudnessMode {
    Off,
    Track,
    Album,
}
#[derive(Debug, Clone, uniffi::Record)]
pub struct ClarityTuning {
    pub preset: ClarityPreset,
    pub wet: f32,
    pub trims_db: Vec<f32>,
}
impl Default for ClarityTuning {
    fn default() -> Self {
        Self {
            preset: ClarityPreset::Reference,
            wet: 1.0,
            trims_db: vec![0.0; 8],
        }
    }
}
impl ClarityTuning {
    fn trims(&self) -> [f64; 8] {
        let mut t = match self.preset {
            ClarityPreset::Reference => [0.0; 8],
            ClarityPreset::Speaker => [0.0, -1.5, 0.0, 0.0, 0.0, -0.5, 0.0, 0.0],
            ClarityPreset::Headphone => [0.0, -0.5, 0.0, 0.0, -1.0, 0.0, 0.0, 0.0],
            ClarityPreset::Dac => [0.0, 0.0, 0.0, 0.0, 0.0, -1.5, 0.0, -1.0],
        };
        for (i, v) in self.trims_db.iter().take(8).enumerate() {
            if v.is_finite() {
                t[i] = (t[i] + *v as f64).clamp(-12.0, 12.0);
            }
        }
        t
    }
}
/// An explicitly identified EBU R128/BS.1770 measurement. Never construct this
/// from YouTube's relative loudness field or a ReplayGain gain tag.
#[derive(Debug, Clone, uniffi::Record)]
pub struct LoudnessMeasurement {
    pub track_lufs: f64,
    pub album_lufs: Option<f64>,
    pub true_peak_dbtp: Option<f64>,
}
impl LoudnessMeasurement {
    pub fn gain_db(&self, mode: LoudnessMode) -> Option<f64> {
        if mode == LoudnessMode::Off {
            return None;
        }
        let measured = if mode == LoudnessMode::Album {
            self.album_lufs.unwrap_or(self.track_lufs)
        } else {
            self.track_lufs
        };
        if !measured.is_finite() || !(-100.0..=10.0).contains(&measured) {
            return None;
        }
        let mut gain = (-14.0 - measured).clamp(-15.0, 15.0);
        if let Some(peak) = self.true_peak_dbtp.filter(|p| p.is_finite()) {
            gain = gain.min(-0.5 - peak);
        }
        Some(gain)
    }
}
#[derive(Clone)]
struct Biquad {
    b: [f64; 3],
    a: [f64; 2],
    z: [[f64; 2]; 2],
}
impl Biquad {
    fn normalized(b: [f64; 3], a: [f64; 3]) -> Self {
        Self {
            b: b.map(|v| v / a[0]),
            a: [a[1] / a[0], a[2] / a[0]],
            z: [[0.0; 2]; 2],
        }
    }
    fn hp(rate: f64, hz: f64, q: f64) -> Self {
        let w = 2.0 * PI * hz.min(rate * 0.45) / rate;
        let c = w.cos();
        let alpha = w.sin() / (2.0 * q);
        Self::normalized(
            [(1.0 + c) * 0.5, -(1.0 + c), (1.0 + c) * 0.5],
            [1.0 + alpha, -2.0 * c, 1.0 - alpha],
        )
    }
    fn bell(rate: f64, hz: f64, q: f64, db: f64) -> Self {
        let w = 2.0 * PI * hz.min(rate * 0.45) / rate;
        let c = w.cos();
        let alpha = w.sin() / (2.0 * q);
        let amp = 10f64.powf(db / 40.0);
        Self::normalized(
            [1.0 + alpha * amp, -2.0 * c, 1.0 - alpha * amp],
            [1.0 + alpha / amp, -2.0 * c, 1.0 - alpha / amp],
        )
    }
    fn shelf(rate: f64, hz: f64, slope: f64, db: f64) -> Self {
        let w = 2.0 * PI * hz.min(rate * 0.45) / rate;
        let c = w.cos();
        let amp = 10f64.powf(db / 40.0);
        let alpha = w.sin() * 0.5 * ((amp + 1.0 / amp) * (1.0 / slope - 1.0) + 2.0).sqrt();
        let beta = 2.0 * amp.sqrt() * alpha;
        Self::normalized(
            [
                amp * ((amp + 1.0) + (amp - 1.0) * c + beta),
                -2.0 * amp * ((amp - 1.0) + (amp + 1.0) * c),
                amp * ((amp + 1.0) + (amp - 1.0) * c - beta),
            ],
            [
                (amp + 1.0) - (amp - 1.0) * c + beta,
                2.0 * ((amp - 1.0) - (amp + 1.0) * c),
                (amp + 1.0) - (amp - 1.0) * c - beta,
            ],
        )
    }
    fn tick(&mut self, x: f64, ch: usize) -> f64 {
        let y = self.b[0] * x + self.z[ch][0];
        self.z[ch][0] = self.b[1] * x - self.a[0] * y + self.z[ch][1];
        self.z[ch][1] = self.b[2] * x - self.a[1] * y;
        y
    }
}
#[derive(Clone)]
struct BiquadF32 {
    b: [f32; 3],
    a: [f32; 2],
    z: [[f32; 2]; 2],
}
impl BiquadF32 {
    fn hp(rate: f64, hz: f64, q: f64) -> Self {
        let s = Biquad::hp(rate, hz, q);
        Self {
            b: [s.b[0] as f32, s.b[1] as f32, s.b[2] as f32],
            a: [s.a[0] as f32, s.a[1] as f32],
            z: [[0.0; 2]; 2],
        }
    }
    #[inline(always)]
    fn tick(&mut self, x: f32, ch: usize) -> f32 {
        let y = self.b[0] * x + self.z[ch][0];
        self.z[ch][0] = self.b[1] * x - self.a[0] * y + self.z[ch][1];
        self.z[ch][1] = self.b[2] * x - self.a[1] * y;
        y
    }
}
// 4x interpolation/decimation FIR: fixed 16-frame latency each way. The
// nonlinear exciter runs between the two filters, never at the device rate.
// Stored as f32 so ARM64 NEON evaluates 4 lanes per instruction (fmla.4s) at
// half the L1 footprint while preserving >130 dB SNR.
const TAPS: usize = 129;
const HALF_TAPS: usize = TAPS / 2;
#[derive(Clone)]
struct Fir {
    taps: [f32; TAPS],
    hist_l: [f32; TAPS * 2],
    hist_r: [f32; TAPS * 2],
    cursor: usize,
}
fn bessel(x: f64) -> f64 {
    let (mut sum, mut term) = (1.0, 1.0);
    for k in 1..40 {
        term *= x * x / (4.0 * (k * k) as f64);
        sum += term;
    }
    sum
}
fn design_fir_taps_f64() -> [f64; TAPS] {
    let mut taps = [0.0; TAPS];
    let denom = bessel(10.0);
    for (i, t) in taps.iter_mut().enumerate() {
        let n = i as f64 - 64.0;
        let sinc = if n == 0.0 {
            0.25
        } else {
            (PI * 0.25 * n).sin() / (PI * n)
        };
        let win = bessel(10.0 * (1.0 - (n / 64.0).powi(2)).max(0.0).sqrt()) / denom;
        *t = sinc * win;
    }
    let sum: f64 = taps.iter().sum();
    for t in &mut taps {
        *t /= sum;
    }
    taps
}
impl Fir {
    fn new() -> Self {
        let taps64 = design_fir_taps_f64();
        let mut taps = [0.0f32; TAPS];
        for i in 0..TAPS {
            taps[i] = taps64[i] as f32;
        }
        Self {
            taps,
            hist_l: [0.0; TAPS * 2],
            hist_r: [0.0; TAPS * 2],
            cursor: 0,
        }
    }
    #[inline]
    fn push(&mut self, x: [f32; 2]) {
        let c = self.cursor;
        self.hist_l[c] = x[0];
        self.hist_l[c + TAPS] = x[0];
        self.hist_r[c] = x[1];
        self.hist_r[c + TAPS] = x[1];
        self.cursor = if c + 1 == TAPS { 0 } else { c + 1 };
    }
    #[inline]
    fn tick(&mut self, x: [f32; 2]) -> [f32; 2] {
        self.push(x);
        let hl: &[f32; TAPS] = self.hist_l[self.cursor..self.cursor + TAPS]
            .try_into()
            .unwrap();
        let hr: &[f32; TAPS] = self.hist_r[self.cursor..self.cursor + TAPS]
            .try_into()
            .unwrap();
        // Linear-phase symmetric FIR: taps[i] == taps[128 - i], so folding
        // symmetric pairs halves multiplications from 129 to 65 while keeping
        // contiguous forward f32 access for 4-wide NEON vectorization.
        let mut yl = hl[HALF_TAPS] * self.taps[HALF_TAPS];
        let mut yr = hr[HALF_TAPS] * self.taps[HALF_TAPS];
        for i in 0..HALF_TAPS {
            let t = self.taps[i];
            let j = (TAPS - 1) - i;
            yl += (hl[i] + hl[j]) * t;
            yr += (hr[i] + hr[j]) * t;
        }
        [yl, yr]
    }
}
// Polyphase interpolation skips the known inserted zeros. This evaluates the
// same FIR in the same nonzero-term order, with 33 rather than 129 input slots.
// Taps are stored pre-reversed per phase in f32 and history is split by channel
// so LLVM emits 4-wide NEON fmla.4s dot products across all 4 phases in one pass.
#[derive(Clone)]
struct Interpolator {
    taps_rev: [[f32; 33]; 4],
    hist_l: [f32; 66],
    hist_r: [f32; 66],
    cursor: usize,
}
impl Interpolator {
    fn new() -> Self {
        let fir = design_fir_taps_f64();
        let mut taps_rev = [[0.0f32; 33]; 4];
        for (i, t) in fir.iter().enumerate() {
            taps_rev[i % 4][32 - (i / 4)] = *t as f32;
        }
        Self {
            taps_rev,
            hist_l: [0.0; 66],
            hist_r: [0.0; 66],
            cursor: 0,
        }
    }
    /// The most any phase can come out at for input no louder than 1.
    fn worst_gain(&self) -> f64 {
        (0..4)
            .map(|phase| {
                self.taps_rev[phase]
                    .iter()
                    .map(|&t| (t as f64).abs() * 4.0)
                    .sum()
            })
            .fold(0.0, f64::max)
    }
    /// The loudest sample still in the filter.
    fn held_peak(&self) -> f64 {
        let pl = self.hist_l[..33]
            .iter()
            .fold(0.0f32, |peak, &v| peak.max(v.abs()));
        let pr = self.hist_r[..33]
            .iter()
            .fold(0.0f32, |peak, &v| peak.max(v.abs()));
        (pl.max(pr) as f64) / 4.0
    }
    #[inline]
    fn push(&mut self, x: [f32; 2]) {
        let l = x[0] * 4.0;
        let r = x[1] * 4.0;
        let c = self.cursor;
        self.hist_l[c] = l;
        self.hist_l[c + 33] = l;
        self.hist_r[c] = r;
        self.hist_r[c + 33] = r;
        self.cursor = if c + 1 == 33 { 0 } else { c + 1 };
    }
    #[inline]
    fn frame(&mut self, x: [f32; 2]) -> [[f32; 2]; 4] {
        self.push(x);
        let hl: &[f32; 33] = self.hist_l[self.cursor..self.cursor + 33]
            .try_into()
            .unwrap();
        let hr: &[f32; 33] = self.hist_r[self.cursor..self.cursor + 33]
            .try_into()
            .unwrap();
        let t0 = &self.taps_rev[0];
        let t1 = &self.taps_rev[1];
        let t2 = &self.taps_rev[2];
        let t3 = &self.taps_rev[3];
        let (mut l0, mut l1, mut l2, mut l3) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
        let (mut r0, mut r1, mut r2, mut r3) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
        for i in 0..33 {
            let sl = hl[i];
            let sr = hr[i];
            l0 += sl * t0[i];
            r0 += sr * t0[i];
            l1 += sl * t1[i];
            r1 += sr * t1[i];
            l2 += sl * t2[i];
            r2 += sr * t2[i];
            l3 += sl * t3[i];
            r3 += sr * t3[i];
        }
        [[l0, r0], [l1, r1], [l2, r2], [l3, r3]]
    }
}
/// Holds a profile at the loudness Transparent would have had, so switching
/// between profiles compares how they sound and not which one is louder.
///
/// Meters the mix before and after the profile's stages with the BS.1770
/// weighting and takes the difference back out. Off, it does nothing at all.
pub struct LoudnessMatch {
    rate: u32,
    enabled: bool,
    weighting: [[Biquad; 2]; 2],
    /// Running weighted power before and after the profile.
    power: [f64; 2],
    frames: f64,
    gain: Option<f64>,
}
impl LoudnessMatch {
    const WINDOW_S: f64 = 3.0;
    const LIMIT_DB: f64 = 12.0;

    pub fn new(rate: u32) -> Self {
        let r = rate as f64;
        let weighting = [Biquad::shelf(r, 1500.0, 1.0, 4.0), Biquad::hp(r, 38.0, 0.5)];
        Self {
            rate,
            enabled: false,
            weighting: [weighting.clone(), weighting],
            power: [0.0; 2],
            frames: 0.0,
            gain: None,
        }
    }
    pub fn set_enabled(&mut self, enabled: bool) {
        if self.enabled != enabled {
            self.reset();
            self.enabled = enabled;
        }
    }
    pub fn enabled(&self) -> bool {
        self.enabled
    }
    pub fn reset(&mut self) {
        let enabled = self.enabled;
        *self = Self::new(self.rate);
        self.enabled = enabled;
    }
    pub fn retarget(&mut self, rate: u32) {
        self.rate = rate;
        self.reset();
    }
    /// What is being applied, for the readout.
    pub fn gain_db(&self) -> f64 {
        20.0 * self.gain.unwrap_or(1.0).log10()
    }
    fn meter(&mut self, side: usize, pcm: &[f32]) {
        let mut sum = 0.0;
        for frame in pcm.chunks_exact(2) {
            for ch in 0..2 {
                let mut x = frame[ch] as f64;
                for stage in &mut self.weighting[side] {
                    x = stage.tick(x, ch);
                }
                sum += x * x;
            }
        }
        let frames = (pcm.len() / 2).max(1) as f64;
        // An average of everything heard until the window fills, so the figure
        // is usable from the first moments after a switch.
        let seen = (self.frames + frames).min(Self::WINDOW_S * self.rate as f64);
        self.power[side] += (sum / frames - self.power[side]) * frames / seen;
    }
    /// The mix as it enters the profile's stages.
    pub fn before(&mut self, pcm: &[f32]) {
        if self.enabled {
            self.meter(0, pcm);
        }
    }
    /// The mix as it leaves them. `extra_db` is what the profile had already
    /// added on the decks, ahead of `before`.
    pub fn after(&mut self, pcm: &mut [f32], extra_db: f64) {
        if !self.enabled || pcm.is_empty() {
            return;
        }
        self.meter(1, pcm);
        self.frames += (pcm.len() / 2) as f64;
        if self.power[0] < 1e-9 || self.power[1] < 1e-9 {
            // Silence has no loudness to match; stay where we are.
            let gain = self.gain.unwrap_or(1.0) as f32;
            pcm.iter_mut().for_each(|s| *s *= gain);
            return;
        }
        let limit = Self::LIMIT_DB;
        let db = (10.0 * (self.power[0] / self.power[1]).log10() - extra_db).clamp(-limit, limit);
        let target = 10f64.powf(db / 20.0);
        let start = self.gain.unwrap_or(target);
        let frames = pcm.len() / 2;
        let end = start + (target - start) * (1.0 - (-(frames as f64) / (0.2 * self.rate as f64)).exp());
        for (i, frame) in pcm.chunks_exact_mut(2).enumerate() {
            let gain = (start + (end - start) * i as f64 / frames as f64) as f32;
            frame[0] *= gain;
            frame[1] *= gain;
        }
        self.gain = Some(end);
    }
}
pub struct Clarity {
    rate: u32,
    mode: SoundMode,
    tuning: ClarityTuning,
    wet: f64,
    filters: [Biquad; 6],
    side: Biquad,
    air: BiquadF32,
    up: Interpolator,
    down: Fir,
    delay: [[f64; 2]; 32],
    dry_delay: [[f64; 2]; 32],
    delay_pos: usize,
    trims: [f64; 8],
    /// Precomputed linear gains for trims[0], trims[6] * 1.22, trims[7] * 0.18
    /// so process() never invokes 10f64.powf() inside the per-sample loop.
    gain0: f64,
    gain6: f64,
    gain7: f64,
    coeffs_dirty: bool,
    ticks: usize,
    dc: [[f64; 2]; 2],
}
impl Clarity {
    pub fn new(rate: u32) -> Self {
        let r = rate as f64;
        Self {
            rate,
            mode: SoundMode::Transparent,
            tuning: ClarityTuning::default(),
            wet: 0.0,
            filters: [
                Biquad::hp(r, 24.0, 0.7071067811865476),
                Biquad::bell(r, 72.0, 0.8, 3.2),
                Biquad::bell(r, 280.0, 0.9, -3.0),
                Biquad::bell(r, 750.0, 0.85, -1.4),
                Biquad::bell(r, 3400.0, 0.85, 3.8),
                Biquad::shelf(r, 10500.0, 0.85, 4.8),
            ],
            side: Biquad::hp(r, 130.0, 0.7071067811865476),
            air: BiquadF32::hp(r * 4.0, 6000.0, 0.7071067811865476),
            up: Interpolator::new(),
            down: Fir::new(),
            delay: [[0.0; 2]; 32],
            dry_delay: [[0.0; 2]; 32],
            delay_pos: 0,
            trims: [0.0; 8],
            gain0: 1.0,
            gain6: 1.22,
            gain7: 0.18,
            coeffs_dirty: true,
            ticks: 0,
            dc: [[0.0; 2]; 2],
        }
    }
    pub fn set(&mut self, mode: SoundMode, tuning: ClarityTuning) {
        self.mode = mode;
        self.tuning = tuning;
        self.coeffs_dirty = true;
    }
    pub fn active(&self) -> bool {
        self.mode == SoundMode::Enhanced || self.wet > 0.0
    }
    /// Dynamic is a loudness profile, not a tone colour: the clarity exciter
    /// and its filters stay off. Only Enhanced runs the wet path.
    pub fn dynamic_active(&self) -> bool {
        self.mode == SoundMode::Dynamic
    }
    pub fn reset(&mut self) {
        let mode = self.mode;
        let tuning = self.tuning.clone();
        *self = Self::new(self.rate);
        self.set(mode, tuning);
    }
    pub fn retarget(&mut self, rate: u32) {
        self.rate = rate;
        self.reset();
    }
    pub fn delay_frames(&self) -> u32 {
        if self.active() {
            32
        } else {
            0
        }
    }
    fn update_coefficients(&mut self) {
        if !self.coeffs_dirty {
            return;
        }
        let target = self.tuning.trims();
        let alpha = 1.0 - (-128.0 / (self.rate as f64 * 0.010)).exp();
        let mut converged = true;
        for (v, t) in self.trims.iter_mut().zip(target) {
            let delta = t - *v;
            if delta.abs() <= 1e-6 {
                *v = t;
            } else {
                *v += delta * alpha;
                converged = false;
            }
        }
        self.gain0 = 10f64.powf(self.trims[0] / 20.0);
        self.gain6 = 1.22 * 10f64.powf(self.trims[6] / 20.0);
        self.gain7 = 0.18 * 10f64.powf(self.trims[7] / 20.0);
        // Preserve histories during live tuning. Coefficients, not state, move.
        let r = self.rate as f64;
        let specs = [
            Biquad::hp(r, 24.0, 0.7071067811865476),
            Biquad::bell(r, 72.0, 0.8, 3.2 + self.trims[1]),
            Biquad::bell(r, 280.0, 0.9, -3.0 + self.trims[2]),
            Biquad::bell(r, 750.0, 0.85, -1.4 + self.trims[3]),
            Biquad::bell(r, 3400.0, 0.85, 3.8 + self.trims[4]),
            Biquad::shelf(r, 10500.0, 0.85, 4.8 + self.trims[5]),
        ];
        for (f, s) in self.filters.iter_mut().zip(specs) {
            f.b = s.b;
            f.a = s.a;
        }
        self.coeffs_dirty = !converged;
    }
    pub fn process(&mut self, samples: &mut [f32]) {
        if !self.active() {
            return;
        }
        let dc_pole = (-2.0 * PI * 10.0 / self.rate as f64).exp();
        let wet_step = 1.0 / (self.rate as f64 * 0.05);
        let target = if self.mode == SoundMode::Enhanced {
            if self.tuning.wet.is_finite() {
                self.tuning.wet.clamp(0.0, 1.0) as f64
            } else {
                1.0
            }
        } else {
            0.0
        };
        for frame in samples.chunks_exact_mut(2) {
            if self.ticks & 127 == 0 && self.coeffs_dirty {
                self.update_coefficients();
            }
            self.ticks += 1;
            if self.wet != target {
                self.wet += (target - self.wet).clamp(-wet_step, wet_step);
            }
            let mut dry = [frame[0] as f64, frame[1] as f64];
            for ch in 0..2 {
                let x = dry[ch];
                let y = x - self.dc[ch][0] + dc_pole * self.dc[ch][1];
                self.dc[ch] = [x, y];
                dry[ch] = y;
            }
            let gain0 = self.gain0;
            let mut wet = [
                self.filters[0].tick(dry[0], 0) * gain0,
                self.filters[0].tick(dry[1], 1) * gain0,
            ];
            for f in &mut self.filters[1..] {
                wet[0] = f.tick(wet[0], 0);
                wet[1] = f.tick(wet[1], 1);
            }
            let slot = self.delay_pos;
            let delayed_wet = self.delay[slot];
            self.delay[slot] = wet;
            wet = delayed_wet;
            let ups = self.up.frame([dry[0] as f32, dry[1] as f32]);
            let mut excited = [0.0f32; 2];
            for (phase, up) in ups.into_iter().enumerate() {
                let x0 = self.air.tick(up[0], 0);
                let x1 = self.air.tick(up[1], 1);
                let nonlinear = [x0 - 0.25 * x0 * x0 * x0, x1 - 0.25 * x1 * x1 * x1];
                if phase == 0 {
                    excited = self.down.tick(nonlinear);
                } else {
                    // Decimation consumes all phases but needs one FIR result.
                    self.down.push(nonlinear);
                }
            }
            wet[0] += excited[0] as f64 * self.gain7;
            wet[1] += excited[1] as f64 * self.gain7;
            let mid = (wet[0] + wet[1]) * 0.5;
            let side = self.side.tick((wet[0] - wet[1]) * 0.5, 0) * self.gain6;
            wet = [(mid + side) * 1.04, (mid - side) * 1.04];
            // Match latency in wet and dry branches; partial wet must not
            // introduce a 32-frame comb filter into an otherwise flat signal.
            let delayed_dry = self.dry_delay[slot];
            self.dry_delay[slot] = dry;
            self.delay_pos = (slot + 1) & 31;
            let w = self.wet;
            frame[0] = (delayed_dry[0] + (wet[0] - delayed_dry[0]) * w) as f32;
            frame[1] = (delayed_dry[1] + (wet[1] - delayed_dry[1]) * w) as f32;
        }
    }
}
struct QueuedFrame {
    samples: [f32; 2],
    bound: f64,
}
/// Stereo-linked lookahead. A future overload lays down a gain ramp across
/// queued samples; release persists across arbitrary render block boundaries.
pub struct Protector {
    rate: u32,
    queue: VecDeque<QueuedFrame>,
    detector: Interpolator,
    /// See [`Interpolator::worst_gain`].
    detector_gain: f64,
    gain: f64,
    release: f64,
    lookahead_release: f64,
    pub reduction_db: f32,
    pub interventions: u64,
}
impl Protector {
    pub fn new(rate: u32) -> Self {
        let detector = Interpolator::new();
        Self {
            rate,
            queue: VecDeque::with_capacity(rate as usize / 200 + 34),
            detector_gain: detector.worst_gain(),
            detector,
            gain: 1.0,
            release: (-1.0 / (rate as f64 * 0.150)).exp(),
            lookahead_release: (-((rate as usize / 200 + 33) as f64) / (rate as f64 * 0.150)).exp(),
            reduction_db: 0.0,
            interventions: 0,
        }
    }
    pub fn delay_frames(&self) -> usize {
        self.rate as usize / 200 + 32
    }
    pub fn reset(&mut self) {
        *self = Self::new(self.rate);
    }
    /// Both modes are limited the same way; only the ceiling differs.
    ///
    /// Transparent used to hard-clamp anything over full scale, on the view that
    /// a transparent path should not touch the signal. But a loud master decoded
    /// from Opus or AAC routinely peaks above 0 dBFS — a cached stream measured
    /// +1.8 dBFS, with overs in a third of its 10 ms blocks — and a clamp turns
    /// every kick and bass note in such a track into the crackle a listener
    /// hears as hiss. The look-ahead limiter leaves every sample below the
    /// ceiling exactly as it was (only delayed), and turns the overs down
    /// smoothly instead of cutting them off.
    pub fn process(&mut self, samples: &mut [f32], enhanced: bool) {
        const ENHANCED_CEILING: f64 = 0.9440608762859234; // 10^(-0.5 / 20)
        let ceiling = if enhanced { ENHANCED_CEILING } else { 1.0 };
        // Quiet enough that no peak between samples can reach the ceiling
        // either: only the filter's memory has to be kept up.
        let loudest = samples.iter().fold(0f32, |peak, s| peak.max(s.abs())) as f64;
        let quiet = loudest.max(self.detector.held_peak()) * self.detector_gain < ceiling * 0.999;
        for f in samples.chunks_exact_mut(2) {
            for s in f.iter_mut() {
                if !s.is_finite() {
                    *s = 0.0;
                    self.interventions += 1;
                }
            }
            self.queue.push_back(QueuedFrame {
                samples: [f[0], f[1]],
                bound: 1.0,
            });
            let mut peak = f[0].abs().max(f[1].abs()) as f64;
            let input = [f[0], f[1]];
            if quiet {
                self.detector.push(input);
            } else {
                for y in self.detector.frame(input) {
                    peak = peak.max(y[0].abs() as f64).max(y[1].abs() as f64);
                }
            }
            if peak > ceiling {
                self.interventions += 1; // Reserve 0.51 dB for reconstruction and the changing gain envelope.
                let target = (ceiling / peak / 1.06).min(1.0);
                let n = self.queue.len();
                let attack = (self.rate as usize / 200).max(1);
                // No queued sample can exceed the unconstrained release
                // envelope. Skip ramps that cannot bind any future output;
                // this preserves samples while avoiding O(lookahead) work for
                // every already-protected peak in a hot master.
                let projected_gain = 1.0 - (1.0 - self.gain) * self.lookahead_release;
                if projected_gain > target {
                    for (i, q) in self.queue.iter_mut().enumerate() {
                        let distance = n - 1 - i;
                        let bound = if distance <= 32 {
                            target
                        } else {
                            (target + (1.0 - target) * (distance - 32) as f64 / attack as f64)
                                .min(1.0)
                        };
                        q.bound = q.bound.min(bound);
                    }
                }
            }
            if self.queue.len() > self.delay_frames() {
                let q = self.queue.pop_front().unwrap();
                self.gain = (1.0 - (1.0 - self.gain) * self.release).min(q.bound);
                f[0] = (q.samples[0] as f64 * self.gain) as f32;
                f[1] = (q.samples[1] as f64 * self.gain) as f32;
            } else {
                f.fill(0.0);
            }
            for s in f.iter_mut() {
                if s.abs() > ceiling as f32 {
                    self.interventions += 1;
                    *s = s.clamp(-ceiling as f32, ceiling as f32);
                }
            }
        }
        self.reduction_db = (-20.0 * self.gain.max(1e-12).log10()) as f32;
    }
}
/// Per-deck stereo-linked feed-forward compressor for the Dynamic profile.
///
/// Dynamic raises quiet tracks by up to +3 dB of normalization gain; without
/// peak control that boost would push already-hot passages into the limiter,
/// trading one inconsistency for another. This compressor sits on each deck
/// *before* the two decks are summed, so during a crossfade each side is
/// controlled independently and the blend never stacks two uncontrolled peaks.
///
/// Feed-forward: the detector reads the input, not the output, so the gain
/// cannot oscillate against its own reduction. Stereo-linked: one gain for
/// both channels, computed from the louder side, so the image cannot shift.
/// Soft knee: the ratio eases in over `KNEE_DB` around the threshold rather
/// than switching on at a single level, which is what makes the reduction
/// inaudible as a distinct event. All state is plain fields — no allocation,
/// no locks, safe on the render thread. Bypassed entirely (early return)
/// unless the mode is Dynamic.
pub struct DynamicCompressor {
    rate: u32,
    /// Smoothed linear gain currently applied.
    gain: f64,
    /// Attack coefficient: how fast gain falls when the signal exceeds.
    attack: f64,
    /// Release coefficient: how fast gain recovers when it drops back.
    release: f64,
    /// Current gain reduction in dB (positive = turning down), for the readout.
    pub reduction_db: f32,
}

impl DynamicCompressor {
    /// Threshold above which compression begins, in dBFS.
    pub const THRESHOLD_DB: f64 = -8.0;
    /// Soft-knee half-width: the ratio eases in across ±3 dB around threshold.
    pub const KNEE_DB: f64 = 6.0;
    /// Compression ratio above the knee: 5:1 — strong enough to control a
    /// +3 dB boost on a hot master, gentle enough to stay transparent.
    pub const RATIO: f64 = 5.0;
    /// Attack time in seconds: fast enough to catch a transient, slow enough
    /// to let the first few ms of a drum hit through before clamping.
    pub const ATTACK_SECS: f64 = 0.003;
    /// Release time in seconds: slow enough that the gain does not pump
    /// audibly between peaks in a dense passage.
    pub const RELEASE_SECS: f64 = 0.120;
    /// Level given back after compression, in dB. On ordinary masters the
    /// compressor alone leaves the profile about 1 dB quieter than Transparent;
    /// this repays that and leaves a modest lift. It is the same for every
    /// track, so it does not disturb how evenly tracks sit beside each other.
    /// A sustained full-scale peak still leaves the deck near −4 dBFS.
    pub const MAKEUP_DB: f64 = 2.5;

    pub fn new(rate: u32) -> Self {
        Self {
            rate,
            gain: 1.0,
            attack: (-1.0 / (rate as f64 * Self::ATTACK_SECS)).exp(),
            release: (-1.0 / (rate as f64 * Self::RELEASE_SECS)).exp(),
            reduction_db: 0.0,
        }
    }

    pub fn reset(&mut self) {
        self.gain = 1.0;
        self.reduction_db = 0.0;
    }

    pub fn retarget(&mut self, rate: u32) {
        self.rate = rate;
        self.attack = (-1.0 / (rate as f64 * Self::ATTACK_SECS)).exp();
        self.release = (-1.0 / (rate as f64 * Self::RELEASE_SECS)).exp();
        self.reset();
    }

    /// The target gain reduction in dB for an input level, with the soft knee.
    /// Returns a positive dB value (amount of reduction), 0 below the knee.
    fn target_reduction_db(input_db: f64) -> f64 {
        let threshold = Self::THRESHOLD_DB;
        let knee = Self::KNEE_DB;
        let ratio = Self::RATIO;
        if input_db <= threshold - knee * 0.5 {
            0.0
        } else if input_db >= threshold + knee * 0.5 {
            (input_db - threshold) * (1.0 - 1.0 / ratio)
        } else {
            // Inside the knee: quadratic ease from 0 to the full-ratio slope.
            let x = input_db - threshold + knee * 0.5;
            (1.0 - 1.0 / ratio) * x * x / (2.0 * knee)
        }
    }

    /// Process one stereo frame through the compressor. Returns the
    /// gain-reduced (left, right). `active` gates the stage: when false this
    /// returns the input unchanged with zero cost.
    pub fn process_frame(&mut self, left: f32, right: f32, active: bool) -> (f32, f32) {
        if !active {
            return (left, right);
        }
        // Stereo-linked detector: the louder channel drives the gain.
        let peak = left.abs().max(right.abs()) as f64;
        let input_db = if peak > 1e-12 {
            20.0 * peak.log10()
        } else {
            -240.0
        };
        let target_db = Self::target_reduction_db(input_db);
        let target_gain = 10f64.powf(-target_db / 20.0);
        // Smooth toward the target: attack when reducing, release when
        // recovering. The coefficients are per-sample exponentials.
        let coeff = if target_gain < self.gain {
            self.attack
        } else {
            self.release
        };
        self.gain = target_gain + (self.gain - target_gain) * coeff;
        self.reduction_db = (-20.0 * self.gain.max(1e-12).log10()) as f32;
        (
            (left as f64 * self.gain) as f32,
            (right as f64 * self.gain) as f32,
        )
    }

    /// Process one interleaved stereo chunk in place. `active` gates the whole
    /// stage: when false this returns immediately with zero cost.
    pub fn process(&mut self, samples: &mut [f32], active: bool) {
        if !active {
            return;
        }
        for frame in samples.chunks_exact_mut(2) {
            let (l, r) = self.process_frame(frame[0], frame[1], true);
            frame[0] = l;
            frame[1] = r;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn polyphase_matches_zero_inserted_fir() {
        let mut reference = Fir::new();
        let mut polyphase = Interpolator::new();
        for i in 0..5000 {
            let input = [(i as f64 * 0.173).sin() as f32, ((i as f64 * 0.093).cos() * 1.7) as f32];
            let actual = polyphase.frame(input);
            for phase in 0..4 {
                let expected = reference.tick(if phase == 0 {
                    input.map(|v| v * 4.0)
                } else {
                    [0.0; 2]
                });
                assert!(
                    (actual[phase][0] - expected[0]).abs() < 1e-5
                        && (actual[phase][1] - expected[1]).abs() < 1e-5,
                    "phase {phase}: actual={:?} expected={:?}",
                    actual[phase],
                    expected
                );
            }
        }
    }
    #[test]
    fn quiet_blocks_leave_the_limiter_where_it_would_have_been() {
        // Loud, quiet, loud: the same audio whole and in blocks, where only
        // the blocks can take the quiet path.
        let src: Vec<f32> = (0..30_000)
            .flat_map(|i| {
                let level = if (10_000..20_000).contains(&i) { 0.2 } else { 1.3 };
                let s = (i as f32 * 0.9).sin() * level;
                [s, -s]
            })
            .collect();
        let mut whole = src.clone();
        Protector::new(48000).process(&mut whole, false);
        let mut blocks = src;
        let mut p = Protector::new(48000);
        for block in blocks.chunks_mut(512) {
            p.process(block, false);
        }
        assert_eq!(whole, blocks);
    }
    #[test]
    #[ignore]
    fn protector_speed() {
        let src: Vec<f32> = (0..48_000 * 60).map(|i| (i as f32 * 0.31).sin() * 0.9).collect();
        let (mut p, mut x) = (Protector::new(48000), src);
        let start = std::time::Instant::now();
        for block in x.chunks_mut(1024) {
            p.process(block, false);
        }
        eprintln!("30 s of audio in {:?}, gain bound {:.2}", start.elapsed(), p.detector_gain);
    }
    #[test]
    fn transparent_exact_below_full_scale() {
        let mut c = Clarity::new(48000);
        let mut p = Protector::new(48000);
        let input = vec![0.1, -0.9, 0.999, -0.0];
        let mut x = input.clone();
        c.process(&mut x);
        p.process(&mut x, false);
        let mut tail = vec![0.0; p.delay_frames() * 2];
        p.process(&mut tail, false);
        x.extend(tail);
        // Delayed by the look-ahead, otherwise sample-exact.
        assert_eq!(&x[x.len() - input.len()..], &input[..]);
        assert_eq!(p.interventions, 0);
    }
    #[test]
    fn transparent_limits_overs_instead_of_clipping() {
        // A loud master's decoded overshoot: a low tone peaking at +1.8 dBFS.
        let src: Vec<f32> = (0..48000)
            .flat_map(|i| {
                let s = (i as f32 * 2.0 * std::f32::consts::PI * 60.0 / 48000.0).sin() * 1.23;
                [s, s]
            })
            .collect();
        let mut p = Protector::new(48000);
        let mut x = src.clone();
        p.process(&mut x, false);
        assert!(x.iter().all(|v| v.abs() <= 1.0));
        // Limited, not clipped: no run of samples pinned at full scale.
        let pinned = x.windows(6).filter(|w| w.iter().all(|v| v.abs() >= 0.9999)).count();
        assert_eq!(pinned, 0);
        let mut nan = [f32::NAN, 0.0];
        p.process(&mut nan, false);
        assert!(p.interventions > 0);
    }
    #[test]
    fn protection_independent_of_partition() {
        let src: Vec<f32> = (0..20000).map(|i| (i as f32 * 0.071).sin() * 2.2).collect();
        let render = |n| {
            let mut p = Protector::new(48000);
            let mut x = src.clone();
            for b in x.chunks_mut(n) {
                p.process(b, true);
            }
            x
        };
        assert_eq!(render(1024), render(74));
        assert!(render(74)
            .iter()
            .all(|x| x.abs() <= 10f32.powf(-0.5 / 20.0)));
    }
    #[test]
    fn enhanced_finite_hot_input() {
        let mut c = Clarity::new(48000);
        c.set(SoundMode::Enhanced, ClarityTuning::default());
        let mut p = Protector::new(48000);
        let mut x: Vec<f32> = (0..20000).map(|i| (i as f32 * 0.173).sin() * 3.0).collect();
        c.process(&mut x);
        p.process(&mut x, true);
        assert!(x.iter().all(|x| x.is_finite() && x.abs() <= 0.9441));
    }
    #[test]
    fn protected_true_peak_is_below_ceiling() {
        for rate in [44100, 48000] {
            for frequency in [1000.0, 10000.0, 19000.0] {
                let mut p = Protector::new(rate);
                let mut x: Vec<f32> = (0..rate)
                    .flat_map(|i| {
                        let s = (2.0 * PI * frequency * i as f64 / rate as f64 + 0.4).sin() as f32
                            * 1.6;
                        [s, -s * 0.73]
                    })
                    .collect();
                p.process(&mut x, true);
                let mut tail = vec![0.0; p.delay_frames() * 2];
                p.process(&mut tail, true);
                x.extend(tail);
                let mut r = crate::decode::resampler::StreamResampler::stereo(rate, rate * 4);
                let mut oversampled = r.process(&x);
                oversampled.extend(r.flush());
                let peak = oversampled.iter().map(|v| v.abs()).fold(0f32, f32::max);
                assert!(
                    peak <= 10f32.powf(-0.5 / 20.0) + 1e-4,
                    "{rate} / {frequency}: {peak}"
                );
            }
        }
    }

    // ---- DynamicCompressor -------------------------------------------------

    #[test]
    fn compressor_bypassed_when_inactive() {
        let mut c = DynamicCompressor::new(48000);
        let input = [0.5f32, -0.8, 0.99, -0.01];
        let mut x = input;
        c.process(&mut x, false);
        assert_eq!(x, input, "inactive compressor must be bit-identical");
        assert_eq!(c.reduction_db, 0.0);
    }

    #[test]
    fn compressor_leaves_quiet_signal_untouched() {
        let mut c = DynamicCompressor::new(48000);
        // −20 dBFS sine: well below the −8 dBFS threshold.
        let mut x: Vec<f32> = (0..48000)
            .flat_map(|i| {
                let s = (i as f64 * 2.0 * PI * 440.0 / 48000.0).sin() as f32 * 0.1;
                [s, s]
            })
            .collect();
        let original = x.clone();
        c.process(&mut x, true);
        // After attack settles, a below-threshold signal passes unchanged.
        for (a, b) in x[4800..].iter().zip(&original[4800..]) {
            assert!((a - b).abs() < 1e-6, "quiet signal was modified: {a} vs {b}");
        }
        assert!(c.reduction_db < 0.01, "reduction {} dB on quiet signal", c.reduction_db);
    }

    #[test]
    fn compressor_reduces_hot_sine_by_expected_ratio() {
        let mut c = DynamicCompressor::new(48000);
        // +6 dBFS sine (amplitude 2.0): 14 dB above the −8 dBFS threshold.
        // At 5:1 ratio above the knee, expected reduction ≈ 14 × (1 − 1/5) = 11.2 dB.
        let amplitude = 2.0f32;
        let mut x: Vec<f32> = (0..48000)
            .flat_map(|i| {
                let s = (i as f64 * 2.0 * PI * 440.0 / 48000.0).sin() as f32 * amplitude;
                [s, s]
            })
            .collect();
        c.process(&mut x, true);
        // Measure the settled reduction over the last 100 ms.
        let tail = &x[x.len() - 9600..];
        let peak = tail.iter().map(|v| v.abs()).fold(0f32, f32::max);
        let output_db = 20.0 * (peak as f64).log10();
        let input_db = 20.0 * (amplitude as f64).log10();
        let reduction = input_db - output_db;
        // Expected: (6 − (−8)) × (1 − 1/5) = 14 × 0.8 = 11.2 dB.
        // Allow ±1.5 dB for the soft knee and attack/release smoothing.
        assert!(
            (reduction - 11.2).abs() < 1.5,
            "expected ~11.2 dB reduction, got {reduction:.2} dB"
        );
        assert!(c.reduction_db > 8.0, "reduction_db {} too low", c.reduction_db);
    }

    #[test]
    fn compressor_soft_knee_eases_in() {
        // Just above threshold (−7 dBFS): inside the 6 dB knee, so the
        // reduction should be small but non-zero.
        let mut c = DynamicCompressor::new(48000);
        let amplitude = 10f32.powf(-7.0 / 20.0); // ≈ 0.447
        let mut x: Vec<f32> = (0..48000)
            .flat_map(|i| {
                let s = (i as f64 * 2.0 * PI * 440.0 / 48000.0).sin() as f32 * amplitude;
                [s, s]
            })
            .collect();
        c.process(&mut x, true);
        let tail = &x[x.len() - 9600..];
        let peak = tail.iter().map(|v| v.abs()).fold(0f32, f32::max);
        let output_db = 20.0 * (peak as f64).log10();
        let reduction = -7.0 - output_db;
        // Inside the knee at 1 dB above threshold: reduction should be small.
        // Quadratic knee: (1 − 1/5) × (1 + 3)² / (2 × 6) = 0.8 × 16 / 12 ≈ 1.07 dB.
        assert!(
            reduction > 0.1 && reduction < 3.0,
            "soft knee reduction {reduction:.2} dB outside expected range"
        );
    }

    #[test]
    fn compressor_no_nan_on_silence_and_full_scale() {
        let mut c = DynamicCompressor::new(48000);
        // Digital silence.
        let mut silence = vec![0.0f32; 9600];
        c.process(&mut silence, true);
        assert!(silence.iter().all(|v| v.is_finite()), "NaN/inf on silence");
        // Full-scale square wave (worst case for the detector).
        let mut full: Vec<f32> = (0..4800).flat_map(|i| {
            let s = if i % 2 == 0 { 1.0f32 } else { -1.0f32 };
            [s, s]
        }).collect();
        c.process(&mut full, true);
        assert!(full.iter().all(|v| v.is_finite()), "NaN/inf on full-scale");
        // NaN input is sanitized to finite output.
        let mut nan = vec![f32::NAN, f32::INFINITY, f32::NEG_INFINITY, 0.0];
        c.process(&mut nan, true);
        // The compressor itself doesn't sanitize NaN (the protector does),
        // but the gain computation must not produce NaN from finite input.
        let mut c2 = DynamicCompressor::new(48000);
        let mut finite = vec![0.5f32, -0.5, 0.99, -0.99];
        c2.process(&mut finite, true);
        assert!(finite.iter().all(|v| v.is_finite()));
    }

    #[test]
    fn compressor_stereo_linked() {
        // One hot channel and one quiet channel: both must receive the same
        // gain reduction (stereo-linked), so the image cannot shift.
        let mut c = DynamicCompressor::new(48000);
        let mut x: Vec<f32> = (0..48000)
            .flat_map(|i| {
                let hot = (i as f64 * 2.0 * PI * 440.0 / 48000.0).sin() as f32 * 2.0;
                let quiet = (i as f64 * 2.0 * PI * 440.0 / 48000.0).sin() as f32 * 0.01;
                [hot, quiet]
            })
            .collect();
        c.process(&mut x, true);
        // After settling, the ratio between channels must be preserved.
        let tail = &x[x.len() - 9600..];
        for frame in tail.chunks_exact(2) {
            if frame[1].abs() > 1e-8 {
                let ratio = frame[0].abs() / frame[1].abs();
                // Original ratio was 200:1 (2.0 / 0.01). After linked
                // compression it must still be 200:1.
                assert!(
                    (ratio - 200.0).abs() < 1.0,
                    "stereo image shifted: ratio {ratio}"
                );
            }
        }
    }

    #[test]
    fn compressor_attack_and_release_are_smooth() {
        // A step from silence to full-scale must not produce a discontinuity
        // larger than the attack time allows.
        let mut c = DynamicCompressor::new(48000);
        let mut x = vec![0.0f32; 4800]; // 100 ms silence
        x.extend((0..4800).flat_map(|i| {
            let s = (i as f64 * 2.0 * PI * 440.0 / 48000.0).sin() as f32 * 2.0;
            [s, s]
        }));
        c.process(&mut x, true);
        // Find the maximum sample-to-sample jump after the step.
        let step_at = 4800 * 2;
        let mut max_jump: f32 = 0.0;
        for w in x[step_at..step_at + 960].windows(2) {
            max_jump = max_jump.max((w[1] - w[0]).abs());
        }
        // A 3 ms attack at 48 kHz means the gain moves at most ~1/144 per
        // sample. The output jump should be bounded well below the input step.
        assert!(
            max_jump < 0.5,
            "attack too fast: max jump {max_jump}"
        );
        assert!(c.reduction_db > 1.0, "compressor did not engage");
    }

    #[test]
    fn loudness_match_undoes_gain_and_leaves_the_sound_alone() {
        let mut matcher = LoudnessMatch::new(48000);
        matcher.set_enabled(true);
        let (mut phase, mut last) = (0.0f64, (0.0f32, 0.0f32));
        for _ in 0..200 {
            let dry: Vec<f32> = (0..512)
                .flat_map(|_| {
                    phase += 2.0 * PI * 440.0 / 48000.0;
                    [(phase.sin() * 0.2) as f32; 2]
                })
                .collect();
            // 1.5 dB from the deck is already in the mix; 2 dB comes after.
            matcher.before(&dry);
            let mut wet: Vec<f32> = dry.iter().map(|s| s * 10f32.powf(2.0 / 20.0)).collect();
            matcher.after(&mut wet, 1.5);
            last = (dry[100], wet[100]);
        }
        assert!((matcher.gain_db() + 3.5).abs() < 0.05, "applied {}", matcher.gain_db());
        assert!((last.1 / last.0 - 10f32.powf(-1.5 / 20.0)).abs() < 0.01);
    }

    #[test]
    fn loudness_match_is_inert_when_off() {
        let mut matcher = LoudnessMatch::new(48000);
        let dry: Vec<f32> = (0..1024).map(|i| (i as f32 * 0.01).sin()).collect();
        let mut wet = dry.clone();
        matcher.before(&dry);
        matcher.after(&mut wet, 3.0);
        assert_eq!(dry, wet);
    }
}
