//! The mix view's engine data: the running blend's reading, a planned pair's
//! layout, and the three-band region waveform — ports of upstream
//! `CrossfadeController`'s mix-view publication and `MixWaveform`.
//!
//! Three surfaces live here:
//!
//! * [`assemble_mix_state`] turns the mixer's published snapshot into the
//!   `mix_state` record, placing the beat grid on the dominant deck.
//! * [`pair_info`] lays a pair + plan out for the mix view: geometry on both
//!   timelines, beat lines, the fader curves the mixer will ride, and each
//!   deck's analysed figures from the cache.
//! * [`build_waveform`] decodes one region into low/mid/high peak bands.
//!
//! Nothing here analyses, decodes whole files, or takes the mixer's locks:
//! the cache lookups are read-only and the waveform decodes only its region.

use super::curves::{
    automix_gains, cold_end_gains, effect_intro_db, effect_intro_gains, fade_gains, hold_fraction,
};
use super::state::MixStateSnapshot;
use super::types::{TransitionPlan, TransitionStyle, LOOPMIX_HANDOVER_SEC};
use super::{fx, MIX_VIEW_CONTEXT, MIX_PREFETCH_PAD_SECONDS, MIX_VIEW_FADER_POINTS};
use crate::analyzer::CachedAnalysisInfo;
use crate::records::{MixDeckInfoRec, MixPairInfoRec, MixStateRec, MixWaveformRec};

/// Assembles the engine's `mix_state` record from the mixer's published
/// snapshot. `beat_lookup` is the analysis cache in production (a stub in
/// tests): seconds since the last beat and the beat's length, in the track's
/// own seconds, at a position in those same seconds.
///
/// The grid follows the dominant deck — the outgoing in the first half of
/// the blend, the incoming in the second, as upstream's `publishBlend` does —
/// falling back to the other deck when the dominant one has no usable grid.
/// The beat length and the since-beat are divided by the deck's real rate
/// (the listener's speed times any Automix stretch) so both read in wall
/// seconds.
pub(crate) fn assemble_mix_state(
    snap: &MixStateSnapshot,
    mut beat_lookup: impl FnMut(&str, f64) -> Option<(f64, f64)>,
) -> Option<MixStateRec> {
    if !snap.active {
        return None;
    }
    let incoming_dominant = snap.progress >= 0.5;
    let (first, second) = if incoming_dominant {
        (
            (&snap.incoming_source, snap.incoming_audible_seconds, snap.incoming_rate),
            (&snap.outgoing_source, snap.outgoing_audible_seconds, snap.outgoing_rate),
        )
    } else {
        (
            (&snap.outgoing_source, snap.outgoing_audible_seconds, snap.outgoing_rate),
            (&snap.incoming_source, snap.incoming_audible_seconds, snap.incoming_rate),
        )
    };
    for (source, position, rate) in [first, second] {
        if source.is_empty() {
            continue;
        }
        let Some((since_file, beat_file)) = beat_lookup(source, position) else {
            continue;
        };
        let rate = if rate.is_finite() && rate > 0.0 { rate } else { 1.0 };
        return Some(MixStateRec {
            progress: snap.progress,
            fade_seconds: snap.fade_seconds,
            playing: snap.playing,
            beat_seconds: Some(beat_file / rate),
            since_beat: since_file / rate,
            outgoing_source: snap.outgoing_source.clone(),
            incoming_source: snap.incoming_source.clone(),
        });
    }
    Some(MixStateRec {
        progress: snap.progress,
        fade_seconds: snap.fade_seconds,
        playing: snap.playing,
        beat_seconds: None,
        since_beat: 0.0,
        outgoing_source: snap.outgoing_source.clone(),
        incoming_source: snap.incoming_source.clone(),
    })
}

/// The blend's end on the outgoing track's own timeline, mirroring the
/// mixer's `outgoing_end_s` against the duration the caller knows: the
/// plan's analysed anchor wins, capped at the audio the regions allow.
pub(super) fn planned_out_end(plan: &TransitionPlan, duration: f64, source: &str) -> f64 {
    let regions = crate::playback_regions::get(source);
    let analyzed = (plan.transition_end_seconds.is_finite() && plan.transition_end_seconds > 0.0)
        .then_some(plan.transition_end_seconds);
    let decoded = (duration.is_finite() && duration > 0.0).then_some(duration);
    if let Some(end) = analyzed {
        return decoded.map_or(end, |d| end.min(regions.effective_end(d)));
    }
    if let Some(d) = decoded {
        return regions.effective_end(d);
    }
    if plan.outgoing_duration_seconds.is_finite() && plan.outgoing_duration_seconds > 0.0 {
        return plan.outgoing_duration_seconds;
    }
    duration
}

/// The plain-blend length the mixer would arm, mirroring `blend_seconds`:
/// region-limited sources keep the plan's figure, a real plan keeps its
/// length, and a sub-four-second fade on a long track is floored at four.
fn blend_seconds_for(
    planned: f64,
    track_seconds: f64,
    outgoing_source: &str,
    incoming_source: &str,
) -> f64 {
    let planned = planned.max(0.0);
    // A region-limited handoff must never be expanded across a skipped
    // interval. The regions come from the same process-wide store the mixer
    // constrains its plans against.
    let regions_active = [outgoing_source, incoming_source].iter().any(|source| {
        let regions = crate::playback_regions::get(source);
        regions.audible_start_seconds > 0.0
            || regions.audible_end_seconds.is_some()
            || !regions.excluded.is_empty()
    });
    if regions_active {
        return planned;
    }
    if planned == 0.0 || planned >= 4.0 {
        return planned;
    }
    if track_seconds > 0.0 && track_seconds < 12.0 {
        return planned;
    }
    4.0
}

/// The fade length the mixer would arm for this plan, mirroring
/// `consider_arm`: a plan with its own fade keeps it (effect techniques keep
/// it verbatim, plain blends take the blend floor), and a plan without one
/// falls back to the engine's crossfade window capped at a third of the
/// outgoing track.
pub(super) fn planned_fade_seconds(
    plan: &TransitionPlan,
    track_seconds: f64,
    outgoing_source: &str,
    incoming_source: &str,
    crossfade_seconds: f64,
) -> f64 {
    if plan.fade_seconds > 0.0 {
        if plan.style.is_effect() {
            return plan.fade_seconds;
        }
        return blend_seconds_for(plan.fade_seconds, track_seconds, outgoing_source, incoming_source);
    }
    let window = crossfade_seconds.max(0.0);
    if track_seconds > 0.0 {
        window.min(track_seconds / 3.0)
    } else {
        window
    }
}

/// Where the blend sits on each track's own timeline.
pub(super) struct MixGeometry {
    pub out_start: f64,
    pub out_end: f64,
    pub in_start: f64,
    pub in_end: f64,
    /// Incoming seconds per outgoing second across the blend; scales the
    /// incoming's context and waveform padding.
    pub ratio: f64,
}

/// The blend's geometry for a plan, mirroring upstream's `MixGeometry` and
/// the mixer's arming. A LoopMix plan lays out on its loops: the outgoing's
/// loop region (what the listener hears repeated) and the incoming's run
/// from its loop start to the release.
pub(super) fn pair_geometry(
    plan: &TransitionPlan,
    outgoing_duration: f64,
    outgoing_source: &str,
    incoming_source: &str,
    crossfade_seconds: f64,
) -> MixGeometry {
    if plan.is_loopmix() {
        if let Some(clock) = plan.loopmix_clock() {
            let out_start = plan.loopmix_out_loop_start;
            let out_end = plan.loopmix_out_loop_end;
            let in_start = plan.loopmix_in_loop_start;
            let in_end = clock.in_release_position();
            let ratio = if out_end > out_start {
                (in_end - in_start) / (out_end - out_start)
            } else {
                1.0
            };
            return MixGeometry {
                out_start,
                out_end,
                in_start,
                in_end,
                ratio,
            };
        }
    }
    let out_end = planned_out_end(plan, outgoing_duration, outgoing_source);
    let fade = planned_fade_seconds(
        plan,
        outgoing_duration,
        outgoing_source,
        incoming_source,
        crossfade_seconds,
    );
    // Upstream keeps the blend at least half a second long on the timeline.
    let out_start = (out_end - fade.max(0.5)).max(0.0);
    let ratio = if plan.playback_rate > 0.05 {
        plan.playback_rate
    } else {
        1.0
    };
    let in_start = plan.cue_seconds.max(0.0);
    let in_end = in_start + (out_end - out_start) * ratio;
    MixGeometry {
        out_start,
        out_end,
        in_start,
        in_end,
        ratio,
    }
}

/// The overlap's length in beats and its beat lines as fractions of the
/// blend, covering the 0.24 context each side (so marks outside 0..1
/// appear). The grid is the plan's beat when it has one, else the cached
/// analysis's nominal interval; the lines anchor on the analyser's
/// downbeats, as upstream's `beatMarks` does. A LoopMix plan's lines come
/// from its own beat clock — the tempo ramps, so the fractions are not
/// evenly spaced.
pub(super) fn beat_lines(
    plan: &TransitionPlan,
    geometry: &MixGeometry,
    outgoing_info: Option<&CachedAnalysisInfo>,
) -> (i32, Vec<f64>) {
    let span = geometry.out_end - geometry.out_start;
    if span <= 0.0 || !span.is_finite() {
        return (0, Vec::new());
    }
    let context = span * MIX_VIEW_CONTEXT;
    if plan.is_loopmix() {
        let Some(clock) = plan.loopmix_clock() else {
            return (0, Vec::new());
        };
        let release_at = clock.release_at();
        if release_at <= 0.0 {
            return (0, Vec::new());
        }
        let out_beat = (plan.loopmix_out_loop_end - plan.loopmix_out_loop_start)
            / (plan.loopmix_out_bars.max(1) * 4) as f64;
        let mut marks: Vec<f64> = Vec::new();
        // Before the blend: whole outgoing beats back from the loop start.
        let mut back: Vec<f64> = Vec::new();
        let mut t = -out_beat;
        while out_beat > 0.0 && t / release_at >= -MIX_VIEW_CONTEXT - 1e-9 {
            back.push(t / release_at);
            t -= out_beat;
        }
        marks.extend(back.into_iter().rev());
        for k in 0..=clock.beats as usize {
            marks.push(clock.beat_times[k] / release_at);
        }
        // After the release the settle beats continue at the arrived tempo.
        for k in (clock.beats as usize + 1)..clock.beat_times.len() {
            let fraction = clock.beat_times[k] / release_at;
            if fraction > 1.0 + MIX_VIEW_CONTEXT + 1e-9 {
                break;
            }
            marks.push(fraction);
        }
        return (clock.beats as i32, marks);
    }
    let nominal = |info: &CachedAnalysisInfo| -> f64 {
        let from_tempo = if info.bpm > 0.0 { 60.0 / info.bpm } else { 0.0 };
        if info.beat_interval > 0.0
            && (from_tempo <= 0.0 || (info.beat_interval / from_tempo - 1.0).abs() < 0.25)
        {
            info.beat_interval
        } else {
            from_tempo
        }
    };
    let beat = if plan.beat_seconds.is_finite() && plan.beat_seconds > 0.0 {
        plan.beat_seconds
    } else {
        outgoing_info.map(nominal).unwrap_or(0.0)
    };
    if beat <= 0.0 || !beat.is_finite() {
        return (0, Vec::new());
    }
    let beats = (span / beat).round() as i32;
    let from = geometry.out_start - context;
    let to = geometry.out_end + context;
    let anchor = outgoing_info
        .and_then(|info| info.downbeats.iter().rev().find(|d| **d <= from).copied())
        .or_else(|| outgoing_info.map(|info| info.first_beat).filter(|f| f.is_finite()))
        .unwrap_or(from);
    let first = if anchor <= from {
        anchor + ((from - anchor) / beat).ceil() * beat
    } else {
        anchor - ((anchor - from) / beat).ceil() * beat
    };
    let mut marks = Vec::new();
    let mut t = first;
    while t <= to + 1e-6 {
        marks.push((t - geometry.out_start) / span);
        t += beat;
    }
    (beats, marks)
}

/// The faders the blend rides, 64 points each over its progress — computed
/// with the same gain functions `drive_fade` and `drive_loopmix` use, so the
/// picture matches what the listener hears. Returns (fade_out, fade_in).
pub(super) fn fader_curves(plan: &TransitionPlan, span_seconds: f64) -> (Vec<f32>, Vec<f32>) {
    let samples = MIX_VIEW_FADER_POINTS;
    let mut fade_out = Vec::with_capacity(samples);
    let mut fade_in = Vec::with_capacity(samples);
    if plan.is_loopmix() {
        if let Some(clock) = plan.loopmix_clock() {
            let release_at = clock.release_at();
            let enter_end = clock.enter_end();
            let ramp_end = clock.ramp_end();
            for i in 0..samples {
                let t = i as f64 / (samples - 1) as f64 * release_at;
                fade_out.push(
                    fx::loopmix_out_gain(t, enter_end, ramp_end, release_at, LOOPMIX_HANDOVER_SEC)
                        .clamp(0.0, 1.0),
                );
                fade_in.push(fx::loopmix_in_gain(t, enter_end, ramp_end).clamp(0.0, 1.0));
            }
            return (fade_out, fade_in);
        }
    }
    let hold = hold_fraction(plan, span_seconds);
    let dj = plan.bed_fraction > 0.0
        && matches!(plan.style, TransitionStyle::DjBlend | TransitionStyle::DjFilter);
    // The effect branch of `drive_fade` is taken whenever the fade started
    // with a technique — an effect style, or a skip-mix echo.
    let has_fx = plan.style.is_effect() || plan.reason.starts_with("skip-mix:");
    for i in 0..samples {
        let p = i as f64 / (samples - 1) as f64;
        let (rise, fall) = if has_fx {
            effect_intro_gains(p, hold, effect_intro_db(plan))
        } else if dj {
            automix_gains(p, plan, hold)
        } else if hold > 0.0 {
            cold_end_gains(p, hold)
        } else {
            fade_gains(p, false)
        };
        fade_out.push(fall.clamp(0.0, 1.0));
        fade_in.push(rise.clamp(0.0, 1.0));
    }
    (fade_out, fade_in)
}

/// Where in the blend (0..1) the low end changes hands, when it does. A
/// LoopMix swaps the bass over one bar centred on the ramp's midpoint.
pub(super) fn bass_swap_at_for(plan: &TransitionPlan) -> Option<f64> {
    if plan.is_loopmix() {
        let clock = plan.loopmix_clock()?;
        let release_at = clock.release_at();
        if release_at <= 0.0 {
            return None;
        }
        return Some((clock.handoff_at() / release_at).clamp(0.0, 1.0));
    }
    plan.bass_swap
        .then(|| plan.bass_swap_fraction.clamp(0.05, 0.95))
}

/// Lays a pair + the plan that would be played out for the mix view. Reads
/// the analysis cache only — no decoding, no analysis — so it is cheap
/// enough to re-run whenever the plan changes.
pub(crate) fn pair_info(
    outgoing_source: &str,
    incoming_source: &str,
    plan: &TransitionPlan,
    outgoing_duration: f64,
    incoming_duration: f64,
    crossfade_seconds: f64,
) -> MixPairInfoRec {
    let out_info = crate::analyzer::cached_analysis_info(outgoing_source);
    let in_info = crate::analyzer::cached_analysis_info(incoming_source);
    let geometry = pair_geometry(
        plan,
        outgoing_duration,
        outgoing_source,
        incoming_source,
        crossfade_seconds,
    );
    let span = (geometry.out_end - geometry.out_start).max(0.0);
    // Upstream decodes the waveform regions ahead of the popup's own context.
    let pad = span * MIX_VIEW_CONTEXT + MIX_PREFETCH_PAD_SECONDS;
    let (beats, beat_marks) = beat_lines(plan, &geometry, out_info.as_ref());
    let (fade_out, fade_in) = fader_curves(plan, span);
    // A deck counts as analysed the way upstream's `isUsable` reads it: a
    // tempo the planner could actually use.
    let deck = |info: Option<&CachedAnalysisInfo>, duration: f64| {
        let usable = info.is_some_and(|i| i.bpm > 0.0);
        MixDeckInfoRec {
            analysed: usable,
            bpm: info.and_then(|i| (i.bpm > 0.0).then_some(i.bpm)),
            camelot_key: if usable {
                info.and_then(|i| crate::analyzer::camelot_code(&i.key))
            } else {
                None
            },
            duration_seconds: duration,
        }
    };
    MixPairInfoRec {
        outgoing: deck(out_info.as_ref(), outgoing_duration),
        incoming: deck(in_info.as_ref(), incoming_duration),
        out_start: geometry.out_start,
        out_end: geometry.out_end,
        in_start: geometry.in_start,
        in_end: geometry.in_end,
        out_wave_start: (geometry.out_start - pad).max(0.0),
        out_wave_end: geometry.out_end + pad,
        in_wave_start: (geometry.in_start - pad * geometry.ratio).max(0.0),
        in_wave_end: geometry.in_start + (span + pad) * geometry.ratio,
        beats,
        beat_marks,
        fade_out,
        fade_in,
        bass_swap_at: bass_swap_at_for(plan),
    }
}

// ---- The three-band region waveform (port of upstream `MixWaveform`) ------

/// Below this is the bass layer.
const WAVE_LOW_HZ: f64 = 200.0;
/// Above this is the highs layer; between the two, mids.
const WAVE_HIGH_HZ: f64 = 2_500.0;
/// Audio decoded ahead of the window to settle the filters.
const WAVE_WARM_UP_SECONDS: f64 = 0.05;
/// Bins per second of region; the count is clamped to 64..=3000.
const WAVE_BINS_PER_SECOND: f64 = 40.0;
const WAVE_MIN_BINS: usize = 64;
const WAVE_MAX_BINS: usize = 3_000;

/// The DJ-style three-band waveform of one region of one track: lows, mids
/// and highs as separate peak envelopes. Decoded fresh from the region —
/// never the whole file — streamed in chunks so the PCM is never held.
///
/// `None` when the region cannot be decoded. Support for http sources with
/// headers, growing files and local files is exactly the analysis path's:
/// the same decoder, opened with `open_available`.
pub(crate) fn build_waveform(
    source: &str,
    from_seconds: f64,
    to_seconds: f64,
    headers: &std::collections::HashMap<String, String>,
) -> Option<MixWaveformRec> {
    if !from_seconds.is_finite() || !to_seconds.is_finite() || to_seconds <= from_seconds {
        return None;
    }
    let bins = (((to_seconds - from_seconds) * WAVE_BINS_PER_SECOND) as isize)
        .max(WAVE_MIN_BINS as isize) as usize;
    let bins = bins.min(WAVE_MAX_BINS);
    let span = to_seconds - from_seconds;
    let bins_per_second = bins as f64 / span;
    let warm_from = from_seconds - WAVE_WARM_UP_SECONDS;
    let decode_from = warm_from.max(0.0);
    let mut low = vec![0.0f32; bins];
    let mut mid = vec![0.0f32; bins];
    let mut high = vec![0.0f32; bins];
    // Two one-pole stages per split: a gentle 12 dB/octave, which is all a
    // picture needs and keeps this cheap enough to run at full rate.
    let mut low_a = 0.0f32;
    let mut high_a = 0.0f32;
    let mut configured_rate = 0u32;
    let (mut l1, mut l2, mut h1, mut h2) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
    let kind = crate::decode::SourceKind::parse(source);
    let mut decoder = crate::decode::SymphoniaDecoder::open_available(&kind, headers).ok()?;
    if decode_from > 0.0 {
        decoder.seek_seconds(decode_from).ok()?;
    }
    let actual_start = decoder.position_seconds();
    let rate = decoder.sample_rate();
    if rate == 0 {
        return None;
    }
    let want_frames = ((to_seconds - decode_from).max(0.0) * rate as f64) as usize;
    let mut read_frames = 0usize;
    while read_frames < want_frames {
        let chunk = decoder.read_stereo(4096).ok()?;
        if chunk.is_empty() {
            break;
        }
        let frames = chunk.len() / 2;
        let at = actual_start + read_frames as f64 / rate as f64;
        read_frames += frames;
        if rate != configured_rate {
            configured_rate = rate;
            low_a = (1.0 - (-2.0 * std::f64::consts::PI * WAVE_LOW_HZ / rate as f64).exp()) as f32;
            high_a =
                (1.0 - (-2.0 * std::f64::consts::PI * WAVE_HIGH_HZ / rate as f64).exp()) as f32;
        }
        // Filters settle in a few ms; audio further ahead of the window than
        // the warm-up is skipped whole rather than filtered for nothing.
        if at + frames as f64 / rate as f64 <= warm_from {
            continue;
        }
        let first_bin = (at - from_seconds) * bins_per_second;
        let bin_step = bins_per_second / rate as f64;
        for (index, pair) in chunk.chunks_exact(2).enumerate() {
            let x = (pair[0] + pair[1]) * 0.5;
            l1 += low_a * (x - l1);
            l2 += low_a * (l1 - l2);
            h1 += high_a * (x - h1);
            h2 += high_a * (h1 - h2);
            let position = first_bin + index as f64 * bin_step;
            if position < 0.0 {
                continue;
            }
            let bin = position as usize;
            if bin >= bins {
                break;
            }
            let lo = l2.abs();
            let mi = (h2 - l2).abs();
            let hi = (x - h2).abs();
            if lo > low[bin] {
                low[bin] = lo;
            }
            if mi > mid[bin] {
                mid[bin] = mi;
            }
            if hi > high[bin] {
                high[bin] = hi;
            }
        }
    }
    // Nothing decoded at all — a region past the end of a growing download,
    // say — is a failure, not a flat picture.
    if read_frames == 0 {
        return None;
    }
    normalize_band(&mut low, 1.0);
    normalize_band(&mut mid, 0.82);
    normalize_band(&mut high, 0.5);
    Some(MixWaveformRec {
        low,
        mid,
        high,
        bins: bins as u32,
        decoded_from: actual_start,
    })
}

/// Scales a band so its loud passages reach `ceiling`, judged by the 97th
/// percentile rather than the single biggest peak, which one transient would
/// otherwise set for the whole picture (upstream `MixWaveform.normalize`).
fn normalize_band(band: &mut [f32], ceiling: f32) {
    let mut sorted: Vec<f32> = band.iter().copied().filter(|v| *v > 0.0).collect();
    if sorted.is_empty() {
        return;
    }
    sorted.sort_by(f32::total_cmp);
    let reference = sorted[((sorted.len() as f64 * 0.97) as usize).min(sorted.len() - 1)];
    if reference <= 1e-6 {
        return;
    }
    for value in band.iter_mut() {
        *value = (*value / reference * ceiling).min(ceiling * 1.08);
    }
}
