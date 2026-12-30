//! Choosing a pair's plan: the tier, the mix shape, and whether an effect is
//! earned.

use super::analysis::{Analysis, Tier};
use super::cue::{
    aligned_transition_start, cue_for, incoming_entry, incoming_handoff, realized_window,
};
use super::edges::{
    align_tempo_octave, assess, normalized_tempo_ratio, section_fade_cap, transparent_playback_rate,
};
use super::key::{key_distance, keys_clash, trusted_key};
use super::mix_out::{bass_swap_fraction_for, resolve_mix_out_anchor};
use super::technique::{
    clean_crossfade, handover_is_busy, last_strong_downbeat, long_blend_allowed, technique_plan,
};
use super::vocal_overlap::{handover_vocal_clash, planned_vocal_overlap};
use super::{
    plain_fallback, ARRANGEMENT_OVERLAP_BEATS, AUTO_FAST_TRACK_MIN_SECONDS, AUTO_MIN_SECONDS,
    AUTO_TRANSITION_MAX_BEATS, AUTO_TRANSITION_MAX_SECONDS, BED_GAIN_DB,
    DEFAULT_BASS_SWAP_FRACTION, FILTER_SWEEP, LONG_BLEND_BEATS, LONG_BLEND_SECONDS,
    MAX_BEATMATCH_STRETCH, MAX_DISCARDED_MUSIC_SECONDS, MIN_CLEARANCE_SECONDS,
    MIN_SMART_DURATION_SECONDS, POST_BLEND_GLIDE_BEATS,
};
use crate::mixer::{
    LoopMixCheck, LoopMixPick, LoopMixPlan, TransitionPlan, TransitionStyle, MAX_DUCK_DEPTH,
    LOOPMIX_ENTER_BARS, LOOPMIX_EXIT_BARS, LOOPMIX_IN_SEARCH_SEC, LOOPMIX_LOOP_BARS,
    LOOPMIX_LOOP_LENGTHS, LOOPMIX_MAX_BPM_PER_BAR, LOOPMIX_MAX_RAMP_BARS, LOOPMIX_MAX_SUNG_RUN_SEC,
    LOOPMIX_MAX_SUNG_SHARE, LOOPMIX_MIN_LOUDNESS, LOOPMIX_MIN_RAMP_BARS, LOOPMIX_OUT_SEARCH_SEC,
    LOOPMIX_SILENT_RMS,
};

#[cfg(test)]
pub(super) fn plan_from(
    outgoing: &Analysis,
    incoming: &Analysis,
    fade: f64,
    allow_effects: bool,
) -> TransitionPlan {
    plan_from_with_phrase_bars(outgoing, incoming, fade, allow_effects, 0, true)
}

// ---- LoopMix planning (port of upstream `playback.smart.LoopMix`) ----------

/// A candidate loop: bar-aligned start and end in track seconds.
struct LoopCandidate {
    start: f64,
    end: f64,
}

/// `bars`-bar loops lying in `from`..`to`, aligned to the analysis downbeats
/// when enough exist, else to the constant grid. A loop whose end lands more
/// than a quarter beat from `bars` bars on (a missed downbeat between) is
/// skipped. Port of upstream `LoopMix.loopsBetween`.
fn loopmix_loops_between(
    analysis: &Analysis,
    from: f64,
    to: f64,
    bars: u32,
) -> Vec<LoopCandidate> {
    let mut loops = Vec::new();
    let downbeats = &analysis.downbeats;
    let beat_sec = if analysis.beat_interval > 0.0 {
        analysis.beat_interval
    } else if analysis.bpm > 0.0 {
        60.0 / analysis.bpm
    } else {
        return loops;
    };
    // With enough detected downbeats, each loop runs from a detected beat 1
    // to the detected beat 1 `bars` bars on, so its seam is the music's own
    // bar line however the tempo wanders.
    if downbeats.len() >= (bars + 1) as usize && analysis.bpm > 0.0 {
        let beat = 60.0 / analysis.bpm;
        for &start in downbeats {
            if start < from {
                continue;
            }
            let target = start + bars as f64 * 4.0 * beat;
            // Nearest downbeat to the target.
            let end = downbeats
                .iter()
                .min_by(|a, b| {
                    (*a - target)
                        .abs()
                        .partial_cmp(&(*b - target).abs())
                        .unwrap_or(std::cmp::Ordering::Equal)
                })
                .copied()
                .unwrap_or(target);
            if (end - target).abs() > beat / 4.0 || end > to {
                continue;
            }
            loops.push(LoopCandidate { start, end });
        }
        if !loops.is_empty() {
            return loops;
        }
    }
    // Fallback: the constant grid from the first downbeat (or first beat).
    if to < from {
        return loops;
    }
    let anchor = downbeats
        .first()
        .copied()
        .filter(|v| v.is_finite())
        .or_else(|| Some(analysis.first_beat).filter(|v| v.is_finite()))
        .unwrap_or(0.0);
    let bar = beat_sec * 4.0;
    let length = bars as f64 * bar;
    let mut t = anchor + ((from - anchor) / bar).ceil() * bar;
    while t + length <= to {
        loops.push(LoopCandidate {
            start: t,
            end: t + length,
        });
        t += bar;
    }
    loops
}

/// Mean energy over `from`..`to` from the energy curve; `None` where the
/// curve does not reach.
fn loopmix_mean_energy(analysis: &Analysis, from: f64, to: f64) -> Option<f64> {
    let curve = &analysis.energy_curve;
    if curve.is_empty() || to <= from {
        return None;
    }
    let mut sum = 0.0;
    let mut count = 0usize;
    for point in curve {
        if point.time >= from && point.time < to && point.energy.is_finite() {
            sum += point.energy;
            count += 1;
        }
    }
    (count > 0).then(|| sum / count as f64)
}

/// The RMS of the quietest of a loop's bars, from the energy curve; `None`
/// where the curve does not reach. Port of upstream `LoopMix.quietestBar`.
fn loopmix_quietest_bar(analysis: &Analysis, loop_: &LoopCandidate, bars: u32) -> Option<f64> {
    if analysis.energy_curve.is_empty() {
        return None;
    }
    let bar = (loop_.end - loop_.start) / bars as f64;
    let mut quietest = f64::INFINITY;
    for b in 0..bars {
        let rms = loopmix_mean_energy(
            analysis,
            loop_.start + b as f64 * bar,
            loop_.start + (b + 1) as f64 * bar,
        )?;
        quietest = quietest.min(rms);
    }
    Some(quietest)
}

/// How much of `from`..`to` the vocal mask calls sung, and its longest sung
/// run; `None` when the mask does not cover enough of the window. Port of
/// upstream `LoopMix.maskStats`, reading the native per-curve-point mask.
fn loopmix_mask_stats(analysis: &Analysis, from: f64, to: f64) -> Option<(f64, f64)> {
    let mask = &analysis.vocal_activity_mask;
    let curve = &analysis.energy_curve;
    if mask.is_empty() || mask.len() != curve.len() || to <= from {
        return None;
    }
    let mut sung = 0usize;
    let mut n = 0usize;
    let mut run = 0usize;
    let mut longest = 0usize;
    // Estimate the frame rate from the curve's median gap.
    let mut gaps: Vec<f64> = curve
        .windows(2)
        .map(|w| w[1].time - w[0].time)
        .filter(|g| g.is_finite() && *g > 0.0)
        .collect();
    gaps.sort_by(|a, b| a.total_cmp(b));
    let frame_sec = gaps.get(gaps.len() / 2).copied().unwrap_or(0.1);
    let fps = if frame_sec > 0.0 { 1.0 / frame_sec } else { 10.0 };
    for index in 0..mask.len() {
        let time = curve[index].time;
        if !time.is_finite() || time < from || time >= to {
            continue;
        }
        n += 1;
        if mask[index] > super::VOCAL_ACTIVE_THRESHOLD {
            sung += 1;
            run += 1;
            longest = longest.max(run);
        } else {
            run = 0;
        }
    }
    if n == 0 {
        return None;
    }
    // Coverage: how much of the window the mask actually spans.
    let covered = n as f64 / fps;
    if covered < (to - from) * crate::mixer::LOOPMIX_MIN_MASK_COVERAGE {
        return None;
    }
    Some((sung as f64 / n as f64, longest as f64 / fps))
}

/// The first loop (in candidate order) that is instrumental and grooves,
/// trying 4 bars, then 2, then 1. Port of upstream `LoopMix.firstClean`,
/// using the vocal mask alone (native-core has no synced lyrics in Analysis).
fn loopmix_first_clean(
    analysis: &Analysis,
    from: f64,
    to: f64,
    reverse: bool,
) -> Option<LoopMixPick> {
    for &bars in LOOPMIX_LOOP_LENGTHS.iter() {
        let mut candidates = loopmix_loops_between(analysis, from, to, bars);
        if reverse {
            candidates.reverse();
        }
        if candidates.is_empty() {
            continue;
        }
        // Loudness reference: the 60th-percentile quietest-bar across candidates.
        let louds: Vec<Option<f64>> = candidates
            .iter()
            .map(|c| loopmix_quietest_bar(analysis, c, bars))
            .collect();
        let mut known: Vec<f64> = louds.iter().filter_map(|v| *v).collect();
        known.sort_by(|a, b| a.total_cmp(b));
        let typical = if known.is_empty() {
            f64::NAN
        } else {
            known[((known.len() - 1) as f64 * 0.6) as usize]
        };
        let beat_sec = if analysis.beat_interval > 0.0 {
            analysis.beat_interval
        } else {
            60.0 / analysis.bpm.max(1.0)
        };
        for (index, candidate) in candidates.iter().enumerate() {
            // Groove check: every bar at least MIN_LOUDNESS of the typical loop.
            if let Some(loud) = louds[index] {
                if !typical.is_nan()
                    && (loud < typical * LOOPMIX_MIN_LOUDNESS || loud <= LOOPMIX_SILENT_RMS)
                {
                    continue;
                }
            }
            // Instrumental check: the vocal mask must cover the loop and the
            // beat before it, and find almost nothing sung there.
            let mask_from = candidate.start - beat_sec;
            let Some((share, longest_run)) = loopmix_mask_stats(analysis, mask_from, candidate.end)
            else {
                continue;
            };
            if share > LOOPMIX_MAX_SUNG_SHARE || longest_run > LOOPMIX_MAX_SUNG_RUN_SEC {
                continue;
            }
            let loop_beat = (candidate.end - candidate.start) / (bars * 4) as f64;
            return Some(LoopMixPick {
                loop_start: candidate.start,
                loop_end: candidate.end,
                bars,
                beat_sec: loop_beat,
                bpm: 60.0 / loop_beat,
                vocal: share,
                checked_by: LoopMixCheck::Mask,
            });
        }
    }
    None
}

/// Build a LoopMix transition plan from two analyses, or `None` when there is
/// no loop mix to make: either song has no usable grid, or no instrumental
/// bars at all. Port of upstream `LoopMix.plan`.
///
/// `earliest_out_sec` is the earliest the outgoing loop may start (the
/// playhead plus setup time).
pub(super) fn loopmix_plan(
    outgoing: &Analysis,
    incoming: &Analysis,
    earliest_out_sec: f64,
) -> Option<TransitionPlan> {
    // Both sides need a usable tempo grid.
    if outgoing.bpm <= 0.0 || outgoing.beat_interval <= 0.0 {
        return None;
    }
    if incoming.bpm <= 0.0 || incoming.beat_interval <= 0.0 {
        return None;
    }
    let out_duration = if outgoing.duration > 0.0 {
        outgoing.duration
    } else {
        outgoing.content_end
    };
    let in_duration = if incoming.duration > 0.0 {
        incoming.duration
    } else {
        incoming.content_end
    };
    if out_duration <= 0.0 || in_duration <= 0.0 {
        return None;
    }

    // Outgoing: the latest instrumental loop that ends before the song does.
    let out_end = out_duration - 0.5;
    let out_first = earliest_out_sec.max(out_duration - LOOPMIX_OUT_SEARCH_SEC);
    let out_pick = loopmix_first_clean(outgoing, out_first, out_end, true)?;

    // Incoming: the earliest instrumental loop in its opening.
    let in_bar_sec = incoming.beat_interval * 4.0;
    let in_end = (LOOPMIX_IN_SEARCH_SEC + LOOPMIX_LOOP_BARS as f64 * in_bar_sec)
        .min(in_duration - 20.0);
    if in_end <= 0.0 {
        return None;
    }
    let in_pick = loopmix_first_clean(incoming, 0.0, in_end, false)?;

    let out_beat = (out_pick.loop_end - out_pick.loop_start) / (out_pick.bars * 4) as f64;
    let in_beat = (in_pick.loop_end - in_pick.loop_start) / (in_pick.bars * 4) as f64;
    let out_bpm = 60.0 / out_beat;
    let in_bpm = 60.0 / in_beat;

    // Fold: 1, or 2 / 0.5 when double or half time is closer.
    let fold = [1.0f64, 2.0, 0.5]
        .iter()
        .min_by(|a, b| {
            (in_bpm / **a / out_bpm)
                .ln()
                .abs()
                .partial_cmp(&(in_bpm / **b / out_bpm).ln().abs())
                .unwrap_or(std::cmp::Ordering::Equal)
        })
        .copied()
        .unwrap_or(1.0);
    let target = in_bpm / fold;
    let ramp_bars = ((target - out_bpm).abs() / LOOPMIX_MAX_BPM_PER_BAR)
        .ceil()
        .max(LOOPMIX_MIN_RAMP_BARS as f64)
        .min(LOOPMIX_MAX_RAMP_BARS as f64) as u32;
    // The incoming loop lets go only at its own loop boundary: round the mix
    // up to whole incoming loops.
    let in_loop_out_bars = in_pick.bars as f64 / fold;
    let total_bars = (((LOOPMIX_ENTER_BARS + ramp_bars + LOOPMIX_EXIT_BARS) as f64
        / in_loop_out_bars)
        .ceil()
        * in_loop_out_bars)
        .round() as u32;
    let exit_bars = total_bars
        .saturating_sub(LOOPMIX_ENTER_BARS + ramp_bars);

    let plan = LoopMixPlan {
        out: out_pick.clone(),
        inn: in_pick.clone(),
        fold,
        enter_bars: LOOPMIX_ENTER_BARS,
        ramp_bars,
        exit_bars,
        total_bars,
    };
    let clock = crate::mixer::LoopMixClock::new(plan);
    let fade_seconds = clock.release_at();

    Some(TransitionPlan {
        style: TransitionStyle::DjBlend,
        bass_swap: true,
        bass_swap_fraction: 0.5,
        filter_sweep: 0.0,
        vocal_overlap: 0.0,
        fade_seconds,
        outgoing_hold_seconds: 0.0,
        bridge_start_seconds: 0.0,
        bridge_seconds: 0.0,
        bridge_repeats: 0,
        effect_seconds: 0.0,
        effect_start_seconds: 0.0,
        transition_end_seconds: out_pick.loop_start + fade_seconds,
        cue_seconds: in_pick.loop_start,
        playback_rate: 1.0,
        bed_fraction: 0.0,
        bed_gain_db: 0.0,
        dip_depth: 0.0,
        dip_width: 0.0,
        post_glide_seconds: 0.0,
        outgoing_duration_seconds: out_duration,
        beat_seconds: out_beat,
        reason: format!(
            "loopmix: out {:.1}s-{:.1}s ({} bars), in {:.1}s-{:.1}s ({} bars), fold={:.1}, ramp={} bars",
            out_pick.loop_start,
            out_pick.loop_end,
            out_pick.bars,
            in_pick.loop_start,
            in_pick.loop_end,
            in_pick.bars,
            fold,
            ramp_bars,
        ),
        loopmix_out_loop_start: out_pick.loop_start,
        loopmix_out_loop_end: out_pick.loop_end,
        loopmix_in_loop_start: in_pick.loop_start,
        loopmix_in_loop_end: in_pick.loop_end,
        loopmix_fold: fold,
        loopmix_enter_bars: LOOPMIX_ENTER_BARS,
        loopmix_ramp_bars: ramp_bars,
        loopmix_exit_bars: exit_bars,
        loopmix_total_bars: total_bars,
        loopmix_out_bars: out_pick.bars,
        loopmix_in_bars: in_pick.bars,
    })
}

pub(super) fn plan_from_with_phrase_bars(
    outgoing: &Analysis,
    incoming: &Analysis,
    fade: f64,
    allow_effects: bool,
    phrase_bars: u32,
    loopmix_enabled: bool,
) -> TransitionPlan {
    let entry = incoming_entry(incoming);
    // Upstream `MIN_SMART_DURATION_SECONDS`: a track too short to spend a smart
    // transition on gets a plain crossfade (TransitionPlanner.kt:880-882).
    let too_short = (outgoing.duration > 0.0 && outgoing.duration < MIN_SMART_DURATION_SECONDS)
        || (incoming.duration > 0.0 && incoming.duration < MIN_SMART_DURATION_SECONDS);
    let tier = assess(outgoing, incoming);
    // The analysed blend is the default; an effect only seasons a pair the
    // blend cannot take. A track too short to spend a smart transition on gets
    // a plain fade, as upstream does.
    if too_short {
        let mut plan = plain_fallback(fade, outgoing);
        plan.cue_seconds = entry;
        plan.reason = "fade: a track is too short for a technique".into();
        return plan;
    }
    if matches!(tier, Tier::Plain) {
        if allow_effects {
            if let Some(plan) = technique_plan(
                outgoing,
                incoming,
                tier,
                entry,
                None,
                None,
                phrase_bars,
            ) {
                return plan;
            }
        }
        let mut plan = plain_fallback(fade, outgoing);
        plan.cue_seconds = entry;
        plan.reason = "fade: no usable tempo on either side".into();
        return plan;
    }

    let out_bpm = outgoing.bpm;
    let in_bpm = incoming.bpm;
    let ratio = normalized_tempo_ratio(out_bpm, in_bpm);
    let same_beat = (1.0 - ratio).abs() <= MAX_BEATMATCH_STRETCH
        && (outgoing.beat_confidence >= 0.2 || incoming.beat_confidence >= 0.2);
    // Only Beatmatched may stretch, and only inside MAX_BEATMATCH_STRETCH.
    // DjAssisted used to warp up to ±10% on the 0.9–1.1 band — that is the
    // Apple failure mode (tempo morph that draws attention to itself). A weak
    // grid keeps unity rate and lets the filter ride mask the gap instead.
    let playback_rate = if matches!(tier, Tier::Beatmatched) {
        transparent_playback_rate(out_bpm, in_bpm, MAX_BEATMATCH_STRETCH).unwrap_or(1.0)
    } else {
        1.0
    };
    // The whole-track vocal probability cannot answer "does this handover put
    // two singers together": it sits at 0.82–0.86 on all thirteen corpus
    // tracks, sung or not. The windows the handover actually covers do
    // discriminate — 0.28 through an instrumental outro, 0.91 through a sung
    // one — so the clash is read there.
    let (anchor, _) = resolve_mix_out_anchor(outgoing);
    let vocal_conflict = handover_vocal_clash(outgoing, incoming, anchor, entry);
    // A confident beat match with both voices out of the way earns the long
    // blend. Two singers, or a weak grid, stays inside upstream's 8–16 beats.
    let long = long_blend_allowed(outgoing, incoming) && !vocal_conflict;
    let key_distance = key_distance(&trusted_key(outgoing), &trusted_key(incoming));
    // A loop repeats the handover, so keep the normal tempo, vocal and key
    // safeguards and respect the session's effect budget. The host's LoopMix
    // switch gates this technique alone; every other effect is unaffected.
    if allow_effects && loopmix_enabled && same_beat && long && matches!(tier, Tier::Beatmatched)
        && key_distance.is_none_or(|d| d <= 4)
        && outgoing.beat_confidence >= 0.5 && incoming.beat_confidence >= 0.5
    {
        if let Some(plan) = loopmix_plan(outgoing, incoming, 0.0) {
            return plan;
        }
    }
    let overlap_beats = if long {
        LONG_BLEND_BEATS as f64
    } else if !vocal_conflict && ((1.0 - ratio).abs() > 0.08 || key_distance.is_some_and(|d| d > 4))
    {
        16.0
    } else {
        8.0
    };
    let beat_seconds = if out_bpm > 0.0 { 60.0 / out_bpm } else { 0.5 };
    let min_overlap = if out_bpm >= 140.0 {
        AUTO_FAST_TRACK_MIN_SECONDS
    } else {
        AUTO_MIN_SECONDS
    };
    let max_seconds = if long {
        LONG_BLEND_SECONDS
    } else {
        AUTO_TRANSITION_MAX_SECONDS
    };
    let max_beats_cap = if long {
        LONG_BLEND_BEATS as f64
    } else {
        AUTO_TRANSITION_MAX_BEATS
    };
    let overlap = (overlap_beats * beat_seconds).clamp(min_overlap, max_seconds);

    // Where the outgoing record should be gone: its mix-out anchor, pulled
    // forward by an arrangement overlap when that anchor is just the content
    // end (upstream `outgoingArrangementOverlap`).
    let content_end = if outgoing.content_end > 0.0 {
        outgoing.content_end
    } else {
        outgoing.duration
    };
    let arrangement = if same_beat && (anchor - content_end).abs() < 0.05 && out_bpm > 0.0 {
        (ARRANGEMENT_OVERLAP_BEATS * 60.0 / out_bpm).min(MAX_DISCARDED_MUSIC_SECONDS)
    } else {
        0.0
    };
    let mix_end = (anchor - arrangement).max(0.0);
    let mut max_overlap = (max_beats_cap * beat_seconds)
        .min(max_seconds)
        .min((mix_end * 0.4).max(min_overlap))
        .min(if incoming.duration > 0.0 {
            (incoming.duration * 0.4).max(min_overlap)
        } else {
            max_seconds
        })
        .max(min_overlap);
    // Mixxx Auto DJ: fade length ≈ min(usable outro, usable intro) when both
    // sections are known. Caps the overlap before handoff math so the cue and
    // the fade agree.
    if let Some(cap) = section_fade_cap(outgoing, incoming) {
        max_overlap = max_overlap.min(cap.max(min_overlap));
    }

    let handoff_beats = if same_beat { 8.0 } else { 4.0 };
    let handoff_seconds = if out_bpm > 0.0 {
        (handoff_beats * 60.0 / out_bpm).clamp(2.0, if same_beat { 6.0 } else { 5.0 })
    } else {
        4.0
    };

    // The drop is the handoff, not the cue. Playback starts `overlap` earlier,
    // and never more than eight seconds past the entry.
    let drop = incoming_handoff(incoming, max_overlap);
    let aligned_in = align_tempo_octave(out_bpm, in_bpm);
    let requested_handoff = if same_beat && aligned_in > 0.0 {
        drop + ARRANGEMENT_OVERLAP_BEATS * 60.0 / aligned_in
    } else {
        drop
    };
    let max_in_handoff = incoming.duration - MIN_CLEARANCE_SECONDS;
    let handoff = if max_in_handoff >= drop {
        requested_handoff.min(max_in_handoff)
    } else {
        drop
    };

    // A Beatmatched pair with a transparent stretch earns DjBlend. Anything
    // else — DjAssisted, far tempo, refused stretch — rides filters so the
    // ear never hears a chipmunk or a slow-mo vocal.
    let beatmatched_blend = matches!(tier, Tier::Beatmatched)
        && same_beat
        && (playback_rate - 1.0).abs() <= MAX_BEATMATCH_STRETCH + 1e-6;

    let (transition_start, fade_seconds) = if beatmatched_blend && beat_seconds > 0.0 {
        let intro_span = handoff / playback_rate.max(0.8);
        let total = intro_span.clamp(12.0_f64.min(max_overlap), max_overlap);
        let target = (mix_end - total).max(0.0);
        let earliest = (mix_end - max_overlap).max(0.0);
        let start = aligned_transition_start(
            outgoing,
            target,
            (mix_end - 0.05).max(earliest),
            true,
            earliest,
        );
        realized_window(mix_end, start, total, min_overlap)
    } else {
        let desired = overlap.max(handoff_seconds * 0.42);
        let actual = desired.clamp(handoff_seconds.min(max_overlap), max_overlap);
        let target = (mix_end - actual).max(0.0);
        let earliest = (mix_end - max_overlap).max(0.0);
        let start = aligned_transition_start(
            outgoing,
            target,
            (mix_end - 0.05).max(earliest),
            desired > overlap + 0.5,
            earliest,
        );
        realized_window(mix_end, start, actual, min_overlap)
    };
    let cue = cue_for(entry, handoff, fade_seconds, playback_rate);

    let incoming_beat_seconds = if in_bpm > 0.0 { 60.0 / in_bpm } else { 0.5 };
    let bass_swap_fraction = if beatmatched_blend {
        bass_swap_fraction_for(
            outgoing,
            incoming,
            transition_start,
            cue,
            beat_seconds,
            incoming_beat_seconds,
            fade_seconds,
            overlap_beats as usize,
        )
    } else {
        DEFAULT_BASS_SWAP_FRACTION
    };
    let vocal_overlap = planned_vocal_overlap(
        outgoing,
        incoming,
        transition_start,
        transition_start + fade_seconds,
        cue,
        playback_rate,
    );
    let style = if beatmatched_blend {
        TransitionStyle::DjBlend
    } else {
        TransitionStyle::DjFilter
    };
    let shape = mix_shape(
        style,
        beatmatched_blend,
        vocal_overlap,
        vocal_conflict,
        fade_seconds,
        beat_seconds,
        bass_swap_fraction,
        playback_rate,
        out_bpm,
    );

    // A usable blend is the answer for every pair except a real clash: a key
    // the stretch cannot reconcile (so the two never overlap dry), a tempo gap
    // past the filter blend's 7 % band, or a vocal-on-vocal overlap the planner
    // could not shorten below the clash threshold. Only then may an effect
    // replace the blend; the v0.1.3 blend remains the default.
    let tempo_gap = (1.0 - ratio).abs();
    // A stretch does not change key; a wide key distance is a real clash on
    // its own. The corpus firing rates will decide whether that should earn an
    // effect or a shorter filtered blend.
    let key_clash = keys_clash(
        &outgoing.key,
        outgoing.key_confidence,
        &incoming.key,
        incoming.key_confidence,
    );
    // An unmatched tempo or a key clash earns a technique, and the session's
    // pacing (`allow_effects`, up to three transitions in four) decides whether it
    // gets one. The owner's call (2026-10-24): the effects are part of the
    // set, so a spent budget, not a falling tail, is what sends an unmatched
    // pair to the clean crossfade below (principle H, now the default
    // rather than the rule).
    let out_busy = handover_is_busy(outgoing, mix_end);
    let in_busy = handover_is_busy(incoming, cue);
    log::info!(
        "automix clash check [{:?}]: key_clash={key_clash} tempo_gap={tempo_gap:.3} \
         vocal_conflict={vocal_conflict} vocal_overlap={vocal_overlap:.3} \
         out_busy={out_busy} in_busy={in_busy}",
        tier
    );
    let effect_wanted = effect_earned(key_clash, tempo_gap);
    if effect_wanted && allow_effects {
        if let Some(plan) = technique_plan(
            outgoing,
            incoming,
            tier,
            entry,
            Some((transition_start, fade_seconds, cue)),
            if out_busy {
                None
            } else {
                last_strong_downbeat(outgoing, mix_end)
            },
            phrase_bars,
        ) {
            return plan;
        }
    }
    if !key_clash && tempo_gap > 0.07 && falls_away(out_busy, in_busy) {
        // The tempo gap is the only reason an effect was on the table, and the
        // outgoing record falls away: cross over where it does, for as long as
        // it takes, at the rate the record already plays. Both sides busy is
        // the one case with nowhere to cross, so it is not offered here.
        if let Some(plan) = clean_crossfade(outgoing, mix_end, entry) {
            return plan;
        }
    }

    TransitionPlan {
        // Beatmatched + transparent stretch → DjBlend. DjAssisted used to
        // blend on tempo proximity alone; that stretched weak grids. Filter.
        style,
        bass_swap: true,
        bass_swap_fraction,
        filter_sweep: if same_beat { 0.0 } else { FILTER_SWEEP },
        vocal_overlap,
        fade_seconds,
        outgoing_hold_seconds: 0.0,
        bridge_start_seconds: 0.0,
        bridge_seconds: 0.0,
        bridge_repeats: 0,
        loopmix_out_loop_start: 0.0,
        loopmix_out_loop_end: 0.0,
        loopmix_in_loop_start: 0.0,
        loopmix_in_loop_end: 0.0,
        loopmix_fold: 0.0,
        loopmix_enter_bars: 0,
        loopmix_ramp_bars: 0,
        loopmix_exit_bars: 0,
        loopmix_total_bars: 0,
        loopmix_out_bars: 0,
        loopmix_in_bars: 0,
        effect_seconds: 0.0,
        effect_start_seconds: 0.0,
        transition_end_seconds: transition_start + fade_seconds,
        cue_seconds: cue,
        playback_rate,
        bed_fraction: shape.bed_fraction,
        bed_gain_db: shape.bed_gain_db,
        dip_depth: shape.dip_depth,
        dip_width: shape.dip_width,
        post_glide_seconds: shape.post_glide_seconds,
        outgoing_duration_seconds: outgoing.duration,
        beat_seconds: 0.0,
        reason: if effect_wanted && !allow_effects {
            // The pair earned a technique by the planner's own rules and the
            // session's pacing budget said no.
            "pacing: effect budget spent, so the pair is blended".to_string()
        } else if vocal_conflict {
            format!(
                "blend: both records sing through the handover; mids ducked {:.0}% for {:.0}% of it",
                shape.dip_depth * 100.0,
                vocal_overlap * 100.0
            )
        } else {
            String::new()
        },
    }
}

pub(super) struct MixShape {
    pub(super) bed_fraction: f64,
    pub(super) bed_gain_db: f64,
    pub(super) dip_depth: f64,
    pub(super) dip_width: f64,
    pub(super) post_glide_seconds: f64,
}

/// Bed, dip and post-blend glide for one planned blend. A plain crossfade
/// gets zeros, which is how the mixer knows to stay equal-power.
pub(super) fn mix_shape(
    style: TransitionStyle,
    same_beat: bool,
    vocal_overlap: f64,
    vocal_conflict: bool,
    fade_seconds: f64,
    beat_seconds: f64,
    swap_fraction: f64,
    playback_rate: f64,
    bpm: f64,
) -> MixShape {
    if !matches!(style, TransitionStyle::DjBlend | TransitionStyle::DjFilter) {
        return MixShape {
            bed_fraction: 0.0,
            bed_gain_db: 0.0,
            dip_depth: 0.0,
            dip_width: 0.0,
            post_glide_seconds: 0.0,
        };
    }
    let clash = vocal_overlap
        .clamp(0.0, 1.0)
        .max(if vocal_conflict { 0.7 } else { 0.0 });
    let dip = if same_beat {
        (0.28 + 0.5 * clash).clamp(0.0, MAX_DUCK_DEPTH)
    } else {
        (0.2 * clash).clamp(0.0, MAX_DUCK_DEPTH)
    };
    let rise = if fade_seconds > 0.0 && beat_seconds > 0.0 {
        (2.0 * beat_seconds / fade_seconds).clamp(0.08, 0.3)
    } else {
        0.15
    };
    let bed = (swap_fraction - rise).clamp(0.15, 0.8);
    let dip_width = if fade_seconds > 0.0 && beat_seconds > 0.0 {
        (beat_seconds / fade_seconds).clamp(0.02, 0.2)
    } else {
        0.06
    };
    let post_glide_seconds = if same_beat && (playback_rate - 1.0).abs() > 1e-3 && bpm > 0.0 {
        POST_BLEND_GLIDE_BEATS * 60.0 / bpm
    } else {
        0.0
    };
    MixShape {
        bed_fraction: bed,
        bed_gain_db: BED_GAIN_DB,
        dip_depth: dip,
        dip_width,
        post_glide_seconds,
    }
}

// ---- DJ techniques ---------------------------------------------------------
//
// A blend needs two grids that agree. Most pairs an autoplay run produces do
// not: different tempos, different genres, a vocal on both sides. A DJ does not
// fade those — they finish the outgoing record with an effect and drop the next
// one on its own downbeat. [`technique_plan`] picks which effect, from what the
// two ends of the pair actually sound like, and returns `None` only when a
// blend is the better move (a real beatmatch) or nothing is known.

/// Mean energy over `[start, end]`, 0…1-ish; `None` with no curve.
pub(super) fn energy_between(analysis: &Analysis, start: f64, end: f64) -> Option<f64> {
    let values: Vec<f64> = analysis
        .energy_curve
        .iter()
        .filter(|p| p.time.is_finite() && p.time >= start && p.time <= end && p.energy.is_finite())
        .map(|p| p.energy)
        .collect();
    (!values.is_empty()).then(|| values.iter().sum::<f64>() / values.len() as f64)
}

/// Deterministic variety: the same pair always gets the same technique (so a
/// replan does not flip it), different pairs spread across the eligible set.
pub(super) fn pair_salt(outgoing: &Analysis, incoming: &Analysis) -> usize {
    let a = (outgoing.duration * 1000.0) as u64;
    let b = (incoming.duration * 1000.0) as u64;
    let c = (outgoing.bpm * 100.0) as u64 ^ ((incoming.bpm * 100.0) as u64).rotate_left(17);
    (a.wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ b.rotate_left(29) ^ c) as usize
}

/// Whether a pair's blend is a clash an effect should season. The 7–7.5 %
/// DjFilter band is still a usable resonant filter blend; only a gap past
/// 7.5 % or a key the stretch cannot reconcile earns an effect.
///
/// A vocal overlap is deliberately *not* on this list. Two records singing at
/// once is what a filter blend and the mid duck are for — `mix_shape` deepens
/// the dip with the overlap, and the style falls to DjFilter — so the answer is
/// a ducked blend rather than an effect that throws the outgoing record away.
/// The overlap measured by `simultaneous_vocal_fraction` runs 0.0–1.0 across the
/// corpus, so it can tell a real one from silence; it is simply not evidence
/// that a blend is impossible.
pub(super) fn effect_earned(key_clash: bool, tempo_gap: f64) -> bool {
    key_clash || tempo_gap > 0.08
}

/// Does at least one side fall away under the handover?
///
/// Principle H: an unmatched pair is answered with a clean crossfade *when
/// there is somewhere to cross over*. That means the outgoing record's tail is
/// quieter than the record, or the incoming's opening is — the two cases where
/// an equal-power fade has room to work. Two records still at full energy on
/// both sides of the join leave nothing to fade through, and that is when a
/// technique is the musical answer.
pub(super) fn falls_away(out_busy: bool, in_busy: bool) -> bool {
    !(out_busy && in_busy)
}
