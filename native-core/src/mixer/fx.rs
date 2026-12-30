//! Deck effects for the DJ techniques that do not need two matching tempos.
//!
//! A crossfade, however it is filtered, needs the two records to sit on top of
//! each other for a while, which only sounds right when their grids agree. The
//! techniques here are the ones a DJ reaches for when they don't: the outgoing
//! record is *finished off* by an effect — an echo, a beat repeat, a reverb, a
//! filter build — and the incoming one lands on its cue.
//!
//! They still cross over. Every technique ramps the outgoing dry down while the
//! incoming ramps up over an overlap of **two beats or one second, whichever is
//! longer** (a quarter beat, minimum 60 ms, for DropCut), so the incoming is
//! never a step from silence and the outgoing dry never cuts while the incoming
//! is still silent. Echo and reverb tails ring over the crossing. Loop roll and
//! cut grow their windows by the overlap; the echo and the wash already have
//! room after their landing.
//!
//! Each technique is a schedule over the transition window, in frames:
//!
//! | technique   | outgoing deck                                   | incoming lands |
//! |-------------|--------------------------------------------------|----------------|
//! | Echo out    | echo thrown on the last beat; dry ramps down over the overlap; tail rings out | after 1 beat |
//! | Loop roll   | captures a beat, repeats ½, ¼, ⅛ under a rising high-pass; then ramps out over the overlap | at the old window end |
//! | Reverb wash | dry dissolves while the send rises; incoming rises over the overlap; tail washes over | halfway |
//! | Cut         | a high-pass build, then a quarter-beat (min 60 ms) crossfade | at the cut |
//!
//! The incoming voice is *held* (not decoded) until its landing frame, so its
//! cue is the downbeat it lands on, exactly — not a guess at where it will be
//! after the window has run.

use super::TransitionStyle;

/// The shortest overlap an effect handover may use (except DropCut).
const MIN_OVERLAP_SECONDS: f64 = 1.0;
/// The overlap in beats, so a slower record gets a longer crossing.
const OVERLAP_BEATS: f64 = 2.0;
/// DropCut stays a cut: a quarter-beat edge, never shorter than this.
const DROP_CUT_MIN_SECONDS: f64 = 0.06;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Technique {
    EchoOut,
    LoopRoll,
    ReverbWash,
    Cut,
    Texture,
    Brake,
    Backspin,
    DubEcho,
}

impl Technique {
    pub(crate) fn of(style: TransitionStyle) -> Option<Self> {
        match style {
            TransitionStyle::EchoOut => Some(Self::EchoOut),
            TransitionStyle::LoopRoll => Some(Self::LoopRoll),
            TransitionStyle::ReverbWash => Some(Self::ReverbWash),
            TransitionStyle::DropCut => Some(Self::Cut),
            TransitionStyle::Texture => Some(Self::Texture),
            TransitionStyle::Brake => Some(Self::Brake),
            TransitionStyle::Backspin => Some(Self::Backspin),
            TransitionStyle::DubEcho => Some(Self::DubEcho),
            _ => None,
        }
    }

    /// The base window, in beats, and where in it the incoming record lands.
    /// Loop roll, cut, brake, and backspin add the overlap on top of this;
    /// the others already have that much room after their landing.
    pub(crate) fn shape(self) -> (f64, f64) {
        match self {
            // One beat to throw the echo, four for it to ring out under the
            // new record.
            Self::EchoOut | Self::DubEcho => (5.0, 1.0 / 5.0),
            // Capture one beat, then ½, ¼ and ⅛ repeats, one beat each.
            Self::LoopRoll => (4.0, 1.0),
            // Four beats of wash, the new record arriving halfway.
            Self::ReverbWash => (8.0, 0.5),
            // A two-beat build into the cut.
            Self::Cut => (2.0, 1.0),
            Self::Texture => (8.0, 0.5),
            Self::Brake => (4.0, 1.0),
            // Capture two beats, then whip them backward over two beats into beat 1.
            Self::Backspin => (4.0, 1.0),
        }
    }

    /// Whether the window has to grow by the overlap after the landing.
    fn extends_window(self) -> bool {
        matches!(
            self,
            Self::LoopRoll | Self::Cut | Self::Brake | Self::Backspin
        )
    }
}

/// The crossing length for a technique, in seconds.
fn overlap_seconds(style: TransitionStyle, beat_seconds: f64) -> f64 {
    let Some(technique) = Technique::of(style) else {
        return 0.0;
    };
    let beat = sane_beat(beat_seconds);
    match technique {
        Technique::Cut | Technique::Backspin => (beat / 4.0).max(DROP_CUT_MIN_SECONDS),
        Technique::EchoOut | Technique::DubEcho | Technique::LoopRoll => (beat * 0.5).max(0.12),
        _ => (beat * OVERLAP_BEATS).max(MIN_OVERLAP_SECONDS),
    }
}

/// The window length a technique needs at `beat_seconds`.
pub(crate) fn window_seconds(style: TransitionStyle, beat_seconds: f64) -> Option<f64> {
    let technique = Technique::of(style)?;
    let beat = sane_beat(beat_seconds);
    let base = technique.shape().0 * beat;
    Some(if technique.extends_window() {
        base + overlap_seconds(style, beat_seconds)
    } else {
        base
    })
}

/// A requested phrase window for the two effects whose tails can span it.
/// The phrase length is bounded by the outgoing and incoming material at the
/// planner, so an upstream-style 30 s clamp would truncate valid phrases.
pub(crate) fn window_seconds_for_phrase(
    style: TransitionStyle,
    beat_seconds: f64,
    phrase_bars: u32,
) -> Option<f64> {
    let beat = sane_beat(beat_seconds);
    if matches!(
        style,
        TransitionStyle::EchoOut | TransitionStyle::DubEcho | TransitionStyle::ReverbWash
    ) && matches!(phrase_bars, 8 | 16)
    {
        Some(phrase_bars as f64 * 4.0 * beat)
    } else {
        window_seconds(style, beat_seconds)
    }
}

/// Where the incoming lands, as a fraction of [`window_seconds`].
pub(crate) fn landing_fraction(style: TransitionStyle, beat_seconds: f64) -> Option<f64> {
    let technique = Technique::of(style)?;
    let beat = sane_beat(beat_seconds);
    let base = technique.shape().0 * beat;
    let land = technique.shape().1 * base;
    let window = window_seconds(style, beat_seconds)?;
    Some((land / window).clamp(0.0, 1.0))
}

pub(crate) fn landing_fraction_for_window(
    style: TransitionStyle,
    beat_seconds: f64,
    planned_window_seconds: f64,
) -> Option<f64> {
    let adaptive_window = window_seconds(style, beat_seconds)?;
    if matches!(
        style,
        TransitionStyle::EchoOut | TransitionStyle::DubEcho | TransitionStyle::ReverbWash
    ) && planned_window_seconds.is_finite()
        && planned_window_seconds > adaptive_window
    {
        Some(
            ((planned_window_seconds - 4.0 * sane_beat(beat_seconds)) / planned_window_seconds)
                .clamp(0.0, 1.0),
        )
    } else {
        landing_fraction(style, beat_seconds)
    }
}

fn sane_beat(beat_seconds: f64) -> f64 {
    if beat_seconds.is_finite() && (0.25..=1.5).contains(&beat_seconds) {
        beat_seconds
    } else {
        0.5
    }
}

pub(crate) struct DeckFx {
    technique: Technique,
    rate: f64,
    beat_frames: usize,
    window_frames: u64,
    land_frame: u64,
    overlap_frames: u64,
    elapsed: u64,
    delay: StereoDelay,
    reverb: Reverb,
    roll: BeatRepeat,
    build: HighPass,
    texture: Flanger,
    brake: BrakeStop,
    backspin: VinylBackspin,
}

impl DeckFx {
    pub(crate) fn new(style: TransitionStyle, device_rate: u32, beat_seconds: f64) -> Option<Self> {
        Self::new_with_window(style, device_rate, beat_seconds, None)
    }

    pub(crate) fn new_with_window(
        style: TransitionStyle,
        device_rate: u32,
        beat_seconds: f64,
        requested_window_seconds: Option<f64>,
    ) -> Option<Self> {
        let technique = Technique::of(style)?;
        let rate = device_rate.max(8_000) as f64;
        let beat = sane_beat(beat_seconds);
        let beat_frames = (beat * rate).round().max(1.0) as usize;
        let (base_beats, base_land) = technique.shape();
        let base_window_frames = (base_beats * beat_frames as f64).round().max(1.0) as u64;
        let phrase_window_frames = requested_window_seconds
            .filter(|_| {
                matches!(
                    style,
                    TransitionStyle::EchoOut
                        | TransitionStyle::DubEcho
                        | TransitionStyle::ReverbWash
                )
            })
            .filter(|seconds| seconds.is_finite() && *seconds > 0.0)
            .map(|seconds| (seconds * rate).round().max(1.0) as u64);
        let window_base_frames = phrase_window_frames.unwrap_or(base_window_frames);
        let land_frame = if phrase_window_frames.is_some() {
            match technique {
                Technique::EchoOut | Technique::DubEcho | Technique::ReverbWash => {
                    window_base_frames.saturating_sub(4 * beat_frames as u64)
                }
                _ => (base_land * window_base_frames as f64).round() as u64,
            }
        } else {
            (base_land * window_base_frames as f64).round() as u64
        };
        let wanted_overlap = (overlap_seconds(style, beat_seconds) * rate).round().max(1.0) as u64;
        let (window_frames, overlap_frames) = if phrase_window_frames.is_some() {
            (
                window_base_frames,
                wanted_overlap.min(window_base_frames.saturating_sub(land_frame)).max(1),
            )
        } else if technique.extends_window() {
            (window_base_frames + wanted_overlap, wanted_overlap)
        } else {
            (
                window_base_frames,
                wanted_overlap.min(window_base_frames.saturating_sub(land_frame)).max(1),
            )
        };
        // A dotted eighth: the delay DJs set by default, because it lands
        // between the beats instead of doubling them.
        let echo_frames = (beat_frames as f64 * 0.75).round() as usize;
        let mut delay = StereoDelay::new(echo_frames.max(1), rate);
        if technique == Technique::DubEcho {
            delay.feedback = 0.72;
        }
        Some(Self {
            technique,
            rate,
            beat_frames,
            window_frames: window_frames.max(1),
            land_frame,
            overlap_frames,
            elapsed: 0,
            delay,
            reverb: Reverb::new(rate),
            roll: BeatRepeat::new(beat_frames),
            build: HighPass::default(),
            texture: Flanger::new(rate),
            brake: BrakeStop::new(beat_frames),
            backspin: VinylBackspin::new(beat_frames),
        })
    }

    /// A manual skip is too short for the normal five-beat EchoOut phrase.
    /// Keep the throw and ring inside a two-beat window, landing the incoming
    /// after the first beat and crossing over the second.
    pub(crate) fn new_skip_echo(device_rate: u32, beat_seconds: f64) -> Option<Self> {
        let mut fx = Self::new(TransitionStyle::EchoOut, device_rate, beat_seconds)?;
        fx.window_frames = (fx.beat_frames as u64 * 2).max(1);
        fx.land_frame = fx.beat_frames as u64;
        fx.overlap_frames = fx.beat_frames as u64;
        Some(fx)
    }

    /// Whether the incoming voice should be decoding yet. It is held until
    /// the first chunk at or after its landing frame, so its first rendered
    /// sample is its cue — never a chunk decoded at zero gain and lost.
    #[allow(dead_code)]
    pub(crate) fn incoming_live(&self) -> bool {
        self.elapsed >= self.land_frame
    }

    /// Where the technique's own landing falls, in window frames (for the
    /// render harness).
    pub(crate) fn land_frame(&self) -> u64 {
        self.land_frame
    }

    #[cfg(test)]
    pub(crate) fn window_frames(&self) -> u64 {
        self.window_frames
    }

    /// Level of the incoming voice for the next sample: nothing before it
    /// lands, then a sine up over the overlap.
    #[allow(dead_code)]
    pub(crate) fn incoming_gain(&self) -> f32 {
        if !self.incoming_live() {
            return 0.0;
        }
        let into = (self.elapsed - self.land_frame) as f64;
        let p = (into / self.overlap_frames.max(1) as f64).clamp(0.0, 1.0);
        (p * core::f64::consts::FRAC_PI_2).sin() as f32
    }

    /// The outgoing dry level for the next sample.
    ///
    /// * `ReverbWash` dissolves dry into the landing while a high-pass clears its bass.
    /// * Every other technique holds dry at unity until `land_frame` and then
    ///   crosses out on an equal-power cosine matching `incoming_gain()` over
    ///   `overlap_frames` (½ beat for EchoOut/DubEcho/LoopRoll, ¼ beat for Cut/Backspin).
    pub(crate) fn dry_gain(&self) -> f32 {
        match self.technique {
            Technique::ReverbWash => {
                let p = (self.elapsed as f64 / self.land_frame.max(1) as f64).clamp(0.0, 1.0);
                (p * core::f64::consts::FRAC_PI_2).cos() as f32
            }
            _ => {
                if self.elapsed < self.land_frame {
                    return 1.0;
                }
                let p = ((self.elapsed - self.land_frame) as f64
                    / self.overlap_frames.max(1) as f64)
                    .clamp(0.0, 1.0);
                (p * core::f64::consts::FRAC_PI_2).cos() as f32
            }
        }
    }

    #[allow(dead_code)]
    #[allow(dead_code)]
    pub(crate) fn finished(&self) -> bool {
        self.elapsed >= self.window_frames
    }

    /// Renders `frames` stereo frames of the outgoing deck through the
    /// technique and adds them to `dest`. `input` may be short — the outgoing
    /// file can end inside the window — and the effect tails keep sounding.
    pub(crate) fn render(&mut self, input: &[f32], dest: &mut [f32], frames: usize) {
        let window = self.window_frames as f64;
        let land = self.land_frame as f64;
        let beat = self.beat_frames as f64;
        for i in 0..frames.min(dest.len() / 2) {
            let n = self.elapsed as f64;
            let (l, r) = if i * 2 + 1 < input.len() {
                (input[i * 2], input[i * 2 + 1])
            } else {
                (0.0, 0.0)
            };
            let (out_l, out_r) = match self.technique {
                Technique::EchoOut => {
                    let dry = self.dry_gain();
                    // Thrown on the beat before the landing; nothing after it
                    // feeds the echo, so it rings out rather than piling up.
                    let send = echo_send_gain(n, land, beat, window);
                    let (wl, wr) = self.delay.process(l * send, r * send);
                    // The last beat of the window fades what is left.
                    let tail = ((window - n) / beat).clamp(0.0, 1.0) as f32;
                    (l * dry + wl * tail, r * dry + wr * tail)
                }
                Technique::LoopRoll => {
                    let segment = (n / beat).floor() as usize;
                    let (sl, sr) = if segment == 0 {
                        self.roll.capture(l, r);
                        (l, r)
                    } else {
                        // ½, ¼, ⅛ of the captured beat.
                        let divisor = 1usize << segment.min(3);
                        self.roll.repeat(self.beat_frames / divisor)
                    };
                    // The rising high-pass across the roll builds real DJ tension
                    // up to 1.8 kHz, then snaps out cleanly on the landing drop.
                    let rise = if land > beat {
                        ((n - beat) / (land - beat)).clamp(0.0, 1.0)
                    } else {
                        1.0
                    };
                    self.build.set(glide(20.0, 1_800.0, rise * rise), self.rate);
                    let (hl, hr) = self.build.process(sl, sr);
                    let out = self.dry_gain();
                    (hl * out, hr * out)
                }
                Technique::ReverbWash => {
                    let dry = self.dry_gain();
                    let p = (n / land).clamp(0.0, 1.0);
                    // High-pass the outgoing dry as the wash swells so the low
                    // end clears out for the incoming track's kick/bass.
                    self.build.set(glide(20.0, 1_400.0, p * p), self.rate);
                    let (hl, hr) = self.build.process(l, r);
                    let send = (p.sqrt()) as f32;
                    let (wl, wr) = self.reverb.process(hl * send, hr * send);
                    let tail = ((window - n) / (window - land).max(1.0)).clamp(0.0, 1.0) as f32;
                    (hl * dry + wl * tail, hr * dry + wr * tail)
                }
                Technique::Cut => {
                    let rise = (n / land).clamp(0.0, 1.0);
                    self.build.set(glide(20.0, 1_400.0, rise * rise * rise), self.rate);
                    let (hl, hr) = self.build.process(l, r);
                    let out = self.dry_gain();
                    (hl * out, hr * out)
                }
                Technique::Texture => {
                    let send = texture_send_gain(n, land, beat);
                    let (wl, wr) = self.texture.process(l * send, r * send, n, self.rate);
                    let wet_fade = ((window - n) / (window - land).max(1.0)).clamp(0.0, 1.0) as f32;
                    let dry = self.dry_gain();
                    let wet_mix = wet_fade * 0.55;
                    let dry_trim = 1.0 - wet_mix * 0.45 * send;
                    (l * dry * dry_trim + wl * wet_mix, r * dry * dry_trim + wr * wet_mix)
                }
                Technique::Brake => {
                    let (bl, br) = self.brake.process(l, r, n, beat, land);
                    let dry = self.dry_gain();
                    (bl * dry, br * dry)
                }
                Technique::Backspin => {
                    let (bl, br) = self.backspin.process(l, r, n, beat, land);
                    let spin_start = 2.0 * beat;
                    let (out_l, out_r) = if n >= spin_start {
                        let p = ((n - spin_start) / (land - spin_start).max(1.0)).clamp(0.0, 1.0);
                        self.build.set(glide(80.0, 2_200.0, p * p), self.rate);
                        self.build.process(bl, br)
                    } else {
                        (bl, br)
                    };
                    let dry = self.dry_gain();
                    (out_l * dry, out_r * dry)
                }
                Technique::DubEcho => {
                    let dry = self.dry_gain();
                    let send = echo_send_gain(n, land, beat, window);
                    // Rising high-pass sweep feeds the dub delay so each repeat
                    // climbs out of the incoming track's bass/kick pocket.
                    let sweep_p = (n / window.max(1.0)).clamp(0.0, 1.0);
                    self.build.set(glide(140.0, 3_200.0, sweep_p), self.rate);
                    let (sl, sr) = self.build.process(l * send, r * send);
                    let (wl, wr) = self.delay.process(sl, sr);
                    let tail = ((window - n) / beat).clamp(0.0, 1.0) as f32;
                    (l * dry + wl * tail, r * dry + wr * tail)
                }
            };
            dest[i * 2] += out_l;
            dest[i * 2 + 1] += out_r;
            self.elapsed += 1;
        }
    }
}

fn texture_send_gain(elapsed: f64, land: f64, beat: f64) -> f32 {
    if elapsed >= land {
        return 0.0;
    }
    ((elapsed - (land - 2.0 * beat)) / (2.0 * beat).max(1.0)).clamp(0.0, 1.0) as f32
}

struct Flanger {
    buffer: Vec<[f32; 2]>,
    write: usize,
    feedback: f32,
}

impl Flanger {
    fn new(rate: f64) -> Self {
        Self {
            buffer: vec![[0.0; 2]; (rate * 0.02).ceil().max(2.0) as usize],
            write: 0,
            feedback: 0.55,
        }
    }

    fn process(&mut self, left: f32, right: f32, elapsed: f64, rate: f64) -> (f32, f32) {
        let phase = elapsed / rate.max(1.0) * 2.0 * core::f64::consts::PI * 0.55;
        let delay = (rate * (0.0015 + 0.0070 * (phase.sin() * 0.5 + 0.5)))
            .clamp(1.0, (self.buffer.len() - 1) as f64);
        let read = (self.write as f64 - delay).rem_euclid(self.buffer.len() as f64);
        let index = read.floor() as usize;
        let next = (index + 1) % self.buffer.len();
        let fraction = (read - index as f64) as f32;
        let delayed = [
            self.buffer[index][0] + (self.buffer[next][0] - self.buffer[index][0]) * fraction,
            self.buffer[index][1] + (self.buffer[next][1] - self.buffer[index][1]) * fraction,
        ];
        self.buffer[self.write] = [
            (left + delayed[0] * self.feedback).clamp(-1.0, 1.0),
            (right + delayed[1] * self.feedback).clamp(-1.0, 1.0),
        ];
        self.write = (self.write + 1) % self.buffer.len();
        let norm = 1.0 / (1.0 + self.feedback);
        (delayed[0] * norm, delayed[1] * norm)
    }
}

/// Iconic DJ vinyl backspin: records two beats of the outgoing track, then
/// whips the platter backward at accelerating speed (1.0× -> 3.8×) into beat 1
/// of the incoming track.
struct VinylBackspin {
    buffer: Vec<[f32; 2]>,
    cursor: f64,
    spinning: bool,
}

impl VinylBackspin {
    fn new(beat_frames: usize) -> Self {
        Self {
            buffer: Vec::with_capacity(beat_frames.max(1) * 3),
            cursor: 0.0,
            spinning: false,
        }
    }

    fn process(&mut self, left: f32, right: f32, elapsed: f64, beat: f64, land: f64) -> (f32, f32) {
        let spin_start = 2.0 * beat;
        if elapsed < spin_start {
            self.buffer.push([left, right]);
            return (left, right);
        }
        let len = self.buffer.len();
        if len < 2 {
            return (left, right);
        }
        if !self.spinning {
            self.spinning = true;
            self.cursor = (len - 1) as f64;
        }
        let speed = backspin_speed(elapsed, spin_start, land);
        let pos = self.cursor.rem_euclid(len as f64);
        let index = pos.floor() as usize;
        let next = (index + 1) % len;
        let fraction = (pos - index as f64) as f32;
        let out_l = self.buffer[index][0] + (self.buffer[next][0] - self.buffer[index][0]) * fraction;
        let out_r = self.buffer[index][1] + (self.buffer[next][1] - self.buffer[index][1]) * fraction;
        // Fade the tail smoothly right before the landing drop.
        let p = ((elapsed - spin_start) / (land - spin_start).max(1.0)).clamp(0.0, 1.0);
        let env = (1.0 - p * p * 0.45) as f32;
        self.cursor -= speed;
        (out_l * env, out_r * env)
    }
}

fn backspin_speed(elapsed: f64, spin_start: f64, land: f64) -> f64 {
    let p = ((elapsed - spin_start) / (land - spin_start).max(1.0)).clamp(0.0, 1.0);
    1.0 + 2.8 * p.powf(1.6)
}

/// True continuous vinyl/turntable power-down brake. Audio streams into a
/// contiguous history buffer while a decelerating playhead slows smoothly from
/// 1.0× down to 0.0× at the landing beat — no looping stutter.
struct BrakeStop {
    buffer: Vec<[f32; 2]>,
    cursor: f64,
    started: bool,
}

impl BrakeStop {
    fn new(beat_frames: usize) -> Self {
        Self {
            buffer: Vec::with_capacity(beat_frames.max(1) * 4),
            cursor: 0.0,
            started: false,
        }
    }

    fn process(&mut self, left: f32, right: f32, elapsed: f64, beat: f64, land: f64) -> (f32, f32) {
        if elapsed < beat {
            return (left, right);
        }
        if !self.started {
            self.started = true;
            self.cursor = 0.0;
        }
        self.buffer.push([left, right]);
        let len = self.buffer.len();
        if len < 2 {
            return (left, right);
        }
        let rate = brake_varispeed(elapsed, beat, land);
        let max_idx = (len - 1) as f64;
        let pos = self.cursor.clamp(0.0, max_idx);
        let index = (pos.floor() as usize).min(len - 2);
        let fraction = (pos - index as f64) as f32;
        let out_l = self.buffer[index][0] + (self.buffer[index + 1][0] - self.buffer[index][0]) * fraction;
        let out_r = self.buffer[index][1] + (self.buffer[index + 1][1] - self.buffer[index][1]) * fraction;
        // Smoothly mute right as the platter comes to a dead stop (rate -> 0).
        let stop_fade = (rate / 0.08).clamp(0.0, 1.0) as f32;
        self.cursor += rate;
        (out_l * stop_fade, out_r * stop_fade)
    }
}

fn brake_varispeed(elapsed: f64, beat: f64, land: f64) -> f64 {
    let progress = ((elapsed - beat) / (land - beat).max(1.0)).clamp(0.0, 1.0);
    (1.0 - progress).powf(2.2)
}

fn echo_send_gain(elapsed: f64, land: f64, beat: f64, _window: f64) -> f32 {
    if elapsed >= land {
        return 0.0;
    }
    // Adaptive and phrase windows throw the same way: the send opens over a
    // quarter beat into the final beat before landing and nothing earlier
    // feeds the echo. A phrase ride stays dry, because opening the send any
    // sooner stacks repeats and lands louder than the adaptive throw.
    (((elapsed - (land - beat)) / (beat * 0.25)).clamp(0.0, 1.0)) as f32
}

fn glide(from: f64, to: f64, amount: f64) -> f64 {
    from * (to / from).powf(amount.clamp(0.0, 1.0))
}

// ---- LoopMix envelopes (port of upstream `LoopMixSession.build` gains) -----

/// The outgoing deck's gain at mix time `t`, from the upstream envelope:
/// unity through the entry, falling to 0.6 across the ramp, then to 0 at the
/// release. Smoothed over `HANDOVER_SEC` at t0.
pub(crate) fn loopmix_out_gain(
    t: f64,
    enter_end: f64,
    ramp_end: f64,
    release_at: f64,
    handover_sec: f64,
) -> f32 {
    let gain = if t < enter_end {
        1.0
    } else if t < ramp_end {
        1.0 + (0.6 - 1.0) * (t - enter_end) / (ramp_end - enter_end).max(1e-9)
    } else if t < release_at {
        0.6 * (1.0 - (t - ramp_end) / (release_at - ramp_end).max(1e-9))
    } else {
        0.0
    };
    let smoothed = if t < handover_sec && handover_sec > 0.0 {
        gain * (t / handover_sec)
    } else {
        gain
    };
    smoothed as f32
}

/// The incoming deck's gain at mix time `t`: 0 at t0, rising to 0.55 at the
/// entry end, then to unity at the ramp end.
pub(crate) fn loopmix_in_gain(t: f64, enter_end: f64, ramp_end: f64) -> f32 {
    let gain = if t < enter_end {
        0.55 * (t / enter_end.max(1e-9))
    } else if t < ramp_end {
        0.55 + (1.0 - 0.55) * (t - enter_end) / (ramp_end - enter_end).max(1e-9)
    } else {
        1.0
    };
    gain as f32
}

/// The bass-swap progress at mix time `t`: 0 before the swap window, 1 after
/// it. The swap runs over one bar centred on the ramp midpoint.
pub(crate) fn loopmix_bass_swap_progress(t: f64, handoff_at: f64, swap_bar: f64) -> f64 {
    let from = handoff_at - swap_bar / 2.0;
    let to = handoff_at + swap_bar / 2.0;
    ((t - from) / (to - from).max(1e-9)).clamp(0.0, 1.0)
}

/// The outgoing's high-pass drain cutoff at mix time `t`: exponential from
/// `FROM_HZ` at the ramp end to `TO_HZ` at the release. Returns `OFF_HZ`
/// (filter bypassed) before the ramp ends.
pub(crate) fn loopmix_out_high_pass_hz(
    t: f64,
    ramp_end: f64,
    release_at: f64,
    from_hz: f64,
    to_hz: f64,
    off_hz: f32,
) -> f32 {
    if t < ramp_end {
        return off_hz;
    }
    let p = ((t - ramp_end) / (release_at - ramp_end).max(1e-9)).clamp(0.0, 1.0);
    (from_hz * (to_hz / from_hz).powf(p)) as f32
}

/// Maps a bass-cut amount (0 = full bass, 1 = fully cut) to a high-pass
/// cutoff frequency, for the TransitionFilter's high-pass stage.
pub(crate) fn loopmix_bass_cut_hz(cut: f64, off_hz: f32) -> f32 {
    (off_hz as f64 + (250.0 - off_hz as f64) * cut.clamp(0.0, 1.0)) as f32
}

/// Feedback delay with the repeats darkened and thinned on every pass, the way
/// a tape or dub echo loses top and bottom — so the tail sits behind the new
/// record instead of fighting its kick and its vocal.
struct StereoDelay {
    buffer: Vec<f32>,
    write: usize,
    length: usize,
    feedback: f32,
    tone: [OnePole; 2],
    thin: [HighPass1; 2],
}

impl StereoDelay {
    fn new(length: usize, rate: f64) -> Self {
        let mut tone = [OnePole::default(), OnePole::default()];
        let mut thin = [HighPass1::default(), HighPass1::default()];
        for t in &mut tone {
            t.set(3_600.0, rate);
        }
        for t in &mut thin {
            t.set(220.0, rate);
        }
        Self {
            buffer: vec![0.0; length * 2],
            write: 0,
            length,
            feedback: 0.68,
            tone,
            thin,
        }
    }

    fn process(&mut self, l: f32, r: f32) -> (f32, f32) {
        let i = self.write * 2;
        let (dl, dr) = (self.buffer[i], self.buffer[i + 1]);
        let fl = self.thin[0].process(self.tone[0].process(dl));
        let fr = self.thin[1].process(self.tone[1].process(dr));
        // Ping-pong: each repeat crosses sides.
        self.buffer[i] = l + fr * self.feedback;
        self.buffer[i + 1] = r + fl * self.feedback;
        self.write = (self.write + 1) % self.length;
        (dl, dr)
    }
}

/// One beat captured, then replayed in shrinking slices.
struct BeatRepeat {
    buffer: Vec<f32>,
    captured: usize,
    cursor: usize,
    slice: usize,
}

impl BeatRepeat {
    fn new(beat_frames: usize) -> Self {
        Self {
            buffer: vec![0.0; beat_frames * 2],
            captured: 0,
            cursor: 0,
            slice: beat_frames,
        }
    }

    fn capture(&mut self, l: f32, r: f32) {
        if self.captured * 2 + 1 < self.buffer.len() {
            self.buffer[self.captured * 2] = l;
            self.buffer[self.captured * 2 + 1] = r;
            self.captured += 1;
        }
    }

    fn repeat(&mut self, slice: usize) -> (f32, f32) {
        let slice = slice.clamp(1, self.captured.max(1));
        if slice != self.slice {
            self.slice = slice;
            self.cursor = 0;
        }
        if self.captured == 0 {
            return (0.0, 0.0);
        }
        let i = self.cursor % slice;
        self.cursor = (self.cursor + 1) % slice;
        // A few frames of fade at each slice edge, so the loop seam is a
        // stutter and not a click.
        let edge = 64.min(slice / 4).max(1) as f32;
        let from_start = i as f32;
        let to_end = (slice - 1 - i) as f32;
        let g = (from_start / edge).min(to_end / edge).min(1.0);
        (self.buffer[i * 2] * g, self.buffer[i * 2 + 1] * g)
    }
}

/// Schroeder–Moorer reverb (Freeverb's tunings, scaled to the device rate):
/// eight damped combs into four all-passes per side, a long, dark room.
struct Reverb {
    combs: [Vec<Comb>; 2],
    allpasses: [Vec<AllPass>; 2],
}

const COMB_TUNING: [usize; 8] = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617];
const ALLPASS_TUNING: [usize; 4] = [556, 441, 341, 225];
const STEREO_SPREAD: usize = 23;

impl Reverb {
    fn new(rate: f64) -> Self {
        let scale = rate / 44_100.0;
        let side = |spread: usize| {
            (
                COMB_TUNING
                    .iter()
                    .map(|t| Comb::new(((t + spread) as f64 * scale) as usize, 0.88, 0.3))
                    .collect::<Vec<_>>(),
                ALLPASS_TUNING
                    .iter()
                    .map(|t| AllPass::new(((t + spread) as f64 * scale) as usize))
                    .collect::<Vec<_>>(),
            )
        };
        let (cl, al) = side(0);
        let (cr, ar) = side(STEREO_SPREAD);
        Self {
            combs: [cl, cr],
            allpasses: [al, ar],
        }
    }

    fn process(&mut self, l: f32, r: f32) -> (f32, f32) {
        let input = (l + r) * 0.015;
        let mut out = [0.0f32; 2];
        for side in 0..2 {
            let mut acc = 0.0;
            for comb in &mut self.combs[side] {
                acc += comb.process(input);
            }
            for allpass in &mut self.allpasses[side] {
                acc = allpass.process(acc);
            }
            out[side] = acc;
        }
        (out[0], out[1])
    }
}

struct Comb {
    buffer: Vec<f32>,
    index: usize,
    feedback: f32,
    damp: f32,
    store: f32,
}

impl Comb {
    fn new(length: usize, feedback: f32, damp: f32) -> Self {
        Self {
            buffer: vec![0.0; length.max(1)],
            index: 0,
            feedback,
            damp,
            store: 0.0,
        }
    }

    fn process(&mut self, input: f32) -> f32 {
        let output = self.buffer[self.index];
        self.store = output * (1.0 - self.damp) + self.store * self.damp;
        self.buffer[self.index] = input + self.store * self.feedback;
        self.index = (self.index + 1) % self.buffer.len();
        output
    }
}

struct AllPass {
    buffer: Vec<f32>,
    index: usize,
}

impl AllPass {
    fn new(length: usize) -> Self {
        Self {
            buffer: vec![0.0; length.max(1)],
            index: 0,
        }
    }

    fn process(&mut self, input: f32) -> f32 {
        let buffered = self.buffer[self.index];
        let output = buffered - input;
        self.buffer[self.index] = input + buffered * 0.5;
        self.index = (self.index + 1) % self.buffer.len();
        output
    }
}

#[derive(Default)]
struct OnePole {
    a: f32,
    z: f32,
}

impl OnePole {
    fn set(&mut self, hz: f64, rate: f64) {
        self.a = (1.0 - (-2.0 * core::f64::consts::PI * hz / rate).exp()) as f32;
    }

    fn process(&mut self, x: f32) -> f32 {
        self.z += self.a * (x - self.z);
        self.z
    }
}

#[derive(Default)]
struct HighPass1 {
    low: OnePole,
}

impl HighPass1 {
    fn set(&mut self, hz: f64, rate: f64) {
        self.low.set(hz, rate);
    }

    fn process(&mut self, x: f32) -> f32 {
        x - self.low.process(x)
    }
}

/// Stereo 12 dB/oct high-pass (two one-pole stages): the build.
#[derive(Default)]
struct HighPass {
    stages: [[HighPass1; 2]; 2],
}

impl HighPass {
    fn set(&mut self, hz: f64, rate: f64) {
        for side in &mut self.stages {
            for stage in side {
                stage.set(hz, rate);
            }
        }
    }

    fn process(&mut self, l: f32, r: f32) -> (f32, f32) {
        let [left, right] = &mut self.stages;
        let l = left[0].process(l);
        let l = left[1].process(l);
        let r = right[0].process(r);
        let r = right[1].process(r);
        (l, r)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(frames: usize, rate: f64) -> Vec<f32> {
        (0..frames)
            .flat_map(|i| {
                let s = (i as f64 * 440.0 * 2.0 * core::f64::consts::PI / rate).sin() as f32 * 0.5;
                [s, s]
            })
            .collect()
    }

    fn peak(samples: &[f32]) -> f32 {
        samples.iter().fold(0.0f32, |m, s| m.max(s.abs()))
    }

    #[test]
    fn phrase_windows_extend_only_echo_and_wash_and_keep_adaptive_default() {
        let beat = 0.5;
        assert_eq!(window_seconds_for_phrase(TransitionStyle::EchoOut, beat, 0), Some(2.5));
        assert_eq!(window_seconds_for_phrase(TransitionStyle::ReverbWash, beat, 0), Some(4.0));
        assert_eq!(window_seconds_for_phrase(TransitionStyle::EchoOut, beat, 8), Some(16.0));
        assert_eq!(window_seconds_for_phrase(TransitionStyle::EchoOut, beat, 16), Some(32.0));
        assert_eq!(window_seconds_for_phrase(TransitionStyle::ReverbWash, beat, 8), Some(16.0));
        assert_eq!(window_seconds_for_phrase(TransitionStyle::ReverbWash, beat, 16), Some(32.0));
        assert_eq!(window_seconds_for_phrase(TransitionStyle::LoopRoll, beat, 16), Some(2.25));
        assert_eq!(
            window_seconds_for_phrase(TransitionStyle::DropCut, beat, 16),
            window_seconds(TransitionStyle::DropCut, beat)
        );

        let adaptive = landing_fraction(TransitionStyle::EchoOut, beat).unwrap();
        assert_eq!(adaptive, 0.2);
        assert_eq!(landing_fraction(TransitionStyle::ReverbWash, beat), Some(0.5));
        assert_eq!(
            landing_fraction_for_window(TransitionStyle::EchoOut, beat, 2.5),
            Some(adaptive)
        );
        assert_eq!(
            landing_fraction_for_window(TransitionStyle::ReverbWash, beat, 4.0),
            Some(0.5)
        );
        assert_eq!(
            landing_fraction_for_window(TransitionStyle::EchoOut, beat, 32.0),
            Some(15.0 / 16.0)
        );
        assert_eq!(
            landing_fraction_for_window(TransitionStyle::ReverbWash, beat, 32.0),
            Some(15.0 / 16.0)
        );

        let mut phrase_fx =
            DeckFx::new_with_window(TransitionStyle::EchoOut, 48_000, beat, Some(32.0)).unwrap();
        assert_eq!(phrase_fx.window_frames, 32 * 48_000);
        let expected_land = 32 * 48_000 - 4 * 24_000;
        assert_eq!(phrase_fx.land_frame, expected_land);
        let beat = phrase_fx.beat_frames as f64;
        let input = tone(phrase_fx.window_frames as usize, 48_000.0);
        let ride_end = phrase_fx.land_frame - 4 * phrase_fx.beat_frames as u64;
        let mut ride_peak = 0.0f32;
        let mut ride_input_peak = 0.0f32;
        let mut last_bar_peak = 0.0f32;
        for frame in 0..phrase_fx.window_frames {
            let sample = &input[frame as usize * 2..frame as usize * 2 + 2];
            let mut output = [0.0, 0.0];
            if frame < phrase_fx.land_frame {
                assert_eq!(phrase_fx.dry_gain(), 1.0, "echo dry changed at frame {frame}");
            }
            // Open from a quarter beat into the throw beat, as adaptive is.
            if frame >= phrase_fx.land_frame - (phrase_fx.beat_frames as u64 * 3) / 4
                && frame < phrase_fx.land_frame
            {
                assert_eq!(
                    echo_send_gain(
                        frame as f64,
                        phrase_fx.land_frame as f64,
                        beat,
                        phrase_fx.window_frames as f64,
                    ),
                    1.0,
                    "echo send closed during the throw at frame {frame}"
                );
            }
            phrase_fx.render(sample, &mut output, 1);
            if frame < ride_end {
                ride_peak = ride_peak.max(peak(&output));
                ride_input_peak = ride_input_peak.max(peak(sample));
            } else if frame < phrase_fx.land_frame {
                last_bar_peak = last_bar_peak.max(peak(&output));
            }
        }
        assert!(phrase_fx.finished());
        assert!((ride_peak - ride_input_peak).abs() < 1e-6);

        let mut adaptive_fx = DeckFx::new(TransitionStyle::EchoOut, 48_000, 0.5).unwrap();
        let adaptive_throw_start = adaptive_fx.land_frame - adaptive_fx.beat_frames as u64;
        let mut adaptive_throw_peak = 0.0f32;
        for frame in 0..adaptive_fx.window_frames {
            let sample = &input[frame as usize * 2..frame as usize * 2 + 2];
            let mut output = [0.0, 0.0];
            adaptive_fx.render(sample, &mut output, 1);
            if frame >= adaptive_throw_start && frame < adaptive_fx.land_frame {
                adaptive_throw_peak = adaptive_throw_peak.max(peak(&output));
            }
        }
        assert!(
            last_bar_peak <= adaptive_throw_peak * 10.0f32.powf(1.0 / 20.0),
            "last-bar peak {last_bar_peak} exceeded adaptive throw-beat peak {adaptive_throw_peak} by more than 1 dB"
        );

        let mut phrase_wash =
            DeckFx::new_with_window(TransitionStyle::ReverbWash, 48_000, 0.5, Some(32.0)).unwrap();
        assert_eq!(phrase_wash.land_frame, expected_land);
        for frame in 0..phrase_wash.land_frame {
            assert!(phrase_wash.dry_gain() > 0.0, "wash dry ended at frame {frame}");
            let sample = &input[frame as usize * 2..frame as usize * 2 + 2];
            let mut output = [0.0, 0.0];
            phrase_wash.render(sample, &mut output, 1);
        }
    }

    /// Render one frame at a time until `target`, so gains can be sampled
    /// exactly at the landing and across the crossing.
    fn advance_to(fx: &mut DeckFx, target: u64) {
        let input = tone(2, 48_000.0);
        let mut out = vec![0.0f32; 2];
        while fx.elapsed < target && !fx.finished() {
            fx.render(&input, &mut out, 1);
        }
    }

    #[test]
    fn every_technique_finishes_its_window_without_clipping() {
        for style in [
            TransitionStyle::EchoOut,
            TransitionStyle::LoopRoll,
            TransitionStyle::ReverbWash,
            TransitionStyle::DropCut,
            TransitionStyle::Texture,
            TransitionStyle::Brake,
        ] {
            let rate = 48_000u32;
            let mut fx = DeckFx::new(style, rate, 0.5).unwrap();
            let input = tone(512, rate as f64);
            let mut rendered = 0u64;
            let mut loudest = 0.0f32;
            while !fx.finished() {
                let mut out = vec![0.0f32; 1024];
                fx.render(&input, &mut out, 512);
                loudest = loudest.max(peak(&out));
                rendered += 512;
                assert!(rendered < 10 * rate as u64, "{style:?} never finished");
            }
            assert!(loudest < 1.0, "{style:?} peaked at {loudest}");
            assert!(fx.incoming_gain() > 0.99, "{style:?} left the incoming down");
        }
    }

    #[test]
    fn texture_and_brake_change_the_outgoing_render_without_clipping() {
        for style in [
            TransitionStyle::Texture,
            TransitionStyle::Brake,
            TransitionStyle::Backspin,
            TransitionStyle::DubEcho,
        ] {
            let rate = 48_000u32;
            let mut fx = DeckFx::new(style, rate, 0.5).unwrap();
            let input = tone(fx.window_frames as usize, rate as f64);
            let mut output = vec![0.0; input.len()];
            fx.render(&input, &mut output, input.len() / 2);
            let changed = input
                .iter()
                .zip(&output)
                .map(|(dry, wet)| (dry - wet).abs())
                .fold(0.0f32, f32::max);
            assert!(changed > 0.05, "{style:?} did not color the outgoing signal");
            assert!(peak(&output) < 1.0, "{style:?} peaked at {}", peak(&output));
            let land = fx.land_frame as usize;
            let end = fx.window_frames as usize;
            let near_end = peak(&output[(end - 128) * 2..end * 2]);
            assert!(near_end < 0.02, "{style:?} did not fade by the window end: {near_end}");
            let mut gain_probe = DeckFx::new(style, rate, 0.5).unwrap();
            let three_quarters_overlap =
                land + gain_probe.overlap_frames as usize * 3 / 4;
            advance_to(&mut gain_probe, three_quarters_overlap as u64);
            assert!(
                gain_probe.dry_gain() < 0.4,
                "{style:?} dry gain at three quarters of overlap: {}",
                gain_probe.dry_gain()
            );
            assert!(fx.finished(), "{style:?} did not finish its render window");
        }
    }

    #[test]
    fn the_incoming_is_held_then_ramps_over_the_overlap() {
        let mut fx = DeckFx::new(TransitionStyle::EchoOut, 48_000, 0.5).unwrap();
        assert!(!fx.incoming_live());
        assert_eq!(fx.incoming_gain(), 0.0);
        let land = fx.land_frame;
        let overlap = fx.overlap_frames;
        advance_to(&mut fx, land);
        assert_eq!(fx.elapsed, land);
        assert_eq!(fx.incoming_gain(), 0.0);
        assert_eq!(fx.dry_gain(), 1.0);
        advance_to(&mut fx, land + overlap);
        assert_eq!(fx.elapsed, land + overlap);
        assert!((fx.incoming_gain() - 1.0).abs() < 0.001);
        assert!(fx.dry_gain() < 0.001);
    }

    #[test]
    fn echo_loop_and_cut_cross_over_equal_power() {
        for style in [
            TransitionStyle::EchoOut,
            TransitionStyle::DubEcho,
            TransitionStyle::LoopRoll,
            TransitionStyle::DropCut,
            TransitionStyle::Backspin,
        ] {
            let rate = 48_000u32;
            let mut fx = DeckFx::new(style, rate, 0.5).unwrap();
            let land = fx.land_frame;
            let overlap = fx.overlap_frames;
            advance_to(&mut fx, land);
            assert!((fx.dry_gain() - 1.0).abs() < 0.001, "{style:?} dry at landing");
            assert!(fx.incoming_gain() < 0.001, "{style:?} incoming at landing");
            advance_to(&mut fx, land + overlap / 2);
            let dry = fx.dry_gain();
            let incoming = fx.incoming_gain();
            let power = dry * dry + incoming * incoming;
            assert!(
                (power - 1.0).abs() < 0.01,
                "{style:?} crossing power {power} (dry {dry}, incoming {incoming})"
            );
            advance_to(&mut fx, land + overlap);
            assert!(fx.dry_gain() < 0.001, "{style:?} dry at crossing end");
            assert!((fx.incoming_gain() - 1.0).abs() < 0.001, "{style:?} incoming at crossing end");
        }
    }

    #[test]
    fn skip_echo_crosses_smoothly_inside_two_beats() {
        let rate = 48_000u32;
        let mut fx = DeckFx::new_skip_echo(rate, 0.5).unwrap();
        assert_eq!(fx.window_frames, rate as u64);
        assert_eq!(fx.land_frame, rate as u64 / 2);
        assert_eq!(fx.overlap_frames, rate as u64 / 2);
        assert!(fx.overlap_frames as f64 / rate as f64 >= 0.004);

        let initial = (fx.dry_gain(), fx.incoming_gain());
        assert!((initial.0 - 1.0).abs() < 0.001);
        assert!(initial.1 < 0.001);
        let land = fx.land_frame;
        advance_to(&mut fx, land);
        assert!((fx.dry_gain() - 1.0).abs() < 0.001);
        assert!(fx.incoming_gain() < 0.001);
        let window = fx.window_frames;
        advance_to(&mut fx, window);
        assert!(fx.dry_gain() < 0.001);
        assert!((fx.incoming_gain() - 1.0).abs() < 0.001);
    }

    #[test]
    fn reverb_wash_keeps_its_own_dry_dissolve_and_a_ramped_incoming() {
        let mut fx = DeckFx::new(TransitionStyle::ReverbWash, 48_000, 0.5).unwrap();
        let land = fx.land_frame;
        let overlap = fx.overlap_frames;
        advance_to(&mut fx, land / 2);
        let half = fx.dry_gain();
        assert!(half > 0.6 && half < 0.8, "wash dry at half {half}");
        advance_to(&mut fx, land);
        assert!(fx.dry_gain() < 0.001, "wash dry at landing");
        assert!(fx.incoming_gain() < 0.001, "wash incoming at landing");
        advance_to(&mut fx, land + overlap / 2);
        assert!((fx.incoming_gain() - core::f64::consts::FRAC_1_SQRT_2 as f32).abs() < 0.01);
        advance_to(&mut fx, land + overlap);
        assert!((fx.incoming_gain() - 1.0).abs() < 0.001);
    }

    #[test]
    fn drop_cut_keeps_a_short_overlap() {
        let rate = 48_000f64;
        let fx = DeckFx::new(TransitionStyle::DropCut, rate as u32, 0.5).unwrap();
        let seconds = fx.overlap_frames as f64 / rate;
        assert!(
            (0.06..=0.13).contains(&seconds),
            "DropCut overlap {seconds}s"
        );
    }

    #[test]
    fn texture_send_ramps_to_the_landing_and_brake_reaches_full_stop() {
        let beat = 24_000.0;
        let land = 4.0 * beat;
        assert_eq!(texture_send_gain(land - 2.0 * beat, land, beat), 0.0);
        assert_eq!(texture_send_gain(land - beat, land, beat), 0.5);
        assert_eq!(texture_send_gain(land, land, beat), 0.0);
        assert!((brake_varispeed(beat, beat, land) - 1.0).abs() < 1e-9);
        assert!(brake_varispeed(2.0 * beat, beat, land) < 1.0);
        assert!(brake_varispeed(land, beat, land).abs() < 1e-9);
        assert!((backspin_speed(2.0 * beat, 2.0 * beat, land) - 1.0).abs() < 1e-9);
        assert!(backspin_speed(land, 2.0 * beat, land) > 3.5);
    }

    #[test]
    fn only_the_window_extending_techniques_grow() {
        let beat = 0.5;
        assert!((window_seconds(TransitionStyle::EchoOut, beat).unwrap() - 2.5).abs() < 1e-9);
        assert!((window_seconds(TransitionStyle::DubEcho, beat).unwrap() - 2.5).abs() < 1e-9);
        assert!((window_seconds(TransitionStyle::ReverbWash, beat).unwrap() - 4.0).abs() < 1e-9);
        assert!((window_seconds(TransitionStyle::LoopRoll, beat).unwrap() - 2.25).abs() < 1e-9);
        assert!((window_seconds(TransitionStyle::DropCut, beat).unwrap() - 1.125).abs() < 1e-9);
        assert!((window_seconds(TransitionStyle::Texture, beat).unwrap() - 4.0).abs() < 1e-9);
        assert!((window_seconds(TransitionStyle::Brake, beat).unwrap() - 3.0).abs() < 1e-9);
        assert!((window_seconds(TransitionStyle::Backspin, beat).unwrap() - 2.125).abs() < 1e-9);
        assert!(
            (landing_fraction(TransitionStyle::LoopRoll, beat).unwrap() - 2.0 / 2.25).abs() < 1e-9
        );
        assert!((landing_fraction(TransitionStyle::EchoOut, beat).unwrap() - 0.2).abs() < 1e-9);
        assert!((landing_fraction(TransitionStyle::DubEcho, beat).unwrap() - 0.2).abs() < 1e-9);
    }

    #[test]
    fn the_echo_rings_on_after_the_dry_signal_stops() {
        let mut fx = DeckFx::new(TransitionStyle::EchoOut, 48_000, 0.5).unwrap();
        let input = tone(512, 48_000.0);
        while !fx.incoming_live() {
            let mut out = vec![0.0; 1024];
            fx.render(&input, &mut out, 512);
        }
        // Past the landing, with the outgoing file ended: only the tail.
        let mut tail = 0.0f32;
        for _ in 0..40 {
            let mut out = vec![0.0; 1024];
            fx.render(&[], &mut out, 512);
            tail = tail.max(peak(&out));
        }
        assert!(tail > 0.05, "echo tail was {tail}");
    }
}
