//! Rendering the decks into the output ring, mixed or bit-perfect.

use super::curves::fall_gain;
use super::deck::{normalization_gain, normalization_gain_for};
use super::state::{MixerState, Phase};
use super::voice::{Voice, CHUNK_FRAMES};
use super::BAIL_MS;
use crate::sound::SoundMode;
use rtrb::Producer;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

fn diagnostic_stage_signature(state: &MixerState) -> u32 {
    let primary = if state.transition.as_ref().is_some_and(|t| t.handed_off) {
        state.incoming.as_ref().or(state.current.as_ref())
    } else {
        state.current.as_ref()
    };
    let mut signature = 0u32;
    let mut set = |bit: u32, active: bool| {
        if active {
            signature |= 1 << bit;
        }
    };
    if let Some(voice) = primary {
        set(0, !voice.resampler.passthrough());
        set(1, voice.info.channels != 2);
        set(2, voice.user_stretch.is_some());
        set(3, voice.stretch.is_some());
        set(4, voice.spatial.enabled());
        set(5, voice.skip_silence);
    }
    set(6, state.transition.is_some());
    set(7, state.volume != 1.0 || state.sleep_gain != 1.0);
    set(8, state.clarity.active());
    set(9, state.clarity.active() && state.eq.active());
    set(
        10,
        state
            .current
            .iter()
            .chain(state.incoming.iter())
            .any(|voice| voice.spatial.enabled()),
    );
    set(
        11,
        state
            .current
            .iter()
            .chain(state.incoming.iter())
            .any(|voice| voice.stretch.is_some()),
    );
    set(
        12,
        state
            .current
            .iter()
            .chain(state.incoming.iter())
            .any(|voice| voice.user_stretch.is_some()),
    );
    set(
        13,
        state
            .current
            .iter()
            .chain(state.incoming.iter())
            .any(|voice| voice.filter.active()),
    );
    let (_, loudness_gain_db) = primary.map_or((1.0, None), |voice| {
        normalization_gain(voice, state.loudness_enabled)
    });
    set(14, loudness_gain_db.is_some());
    set(
        15,
        loudness_gain_db.is_none()
            && state
                .current
                .as_ref()
                .is_some_and(|voice| voice.smoothed_normalization != 1.0),
    );
    set(16, state.sing.active());
    set(17, state.sound_mode == SoundMode::Dynamic);
    set(
        18,
        state.loudness_match.enabled() && state.sound_mode != SoundMode::Transparent,
    );
    let loudness_origin_bits: u32 = match primary {
        Some(v) if v.replay_gain.gain_db(v.normalization_mode).is_some() => 1,
        Some(v) if v.measured_loudness.is_some() => 2,
        Some(v) if v.loudness_db.is_some() => 3,
        _ => 0,
    };
    signature |= loudness_origin_bits << 19;
    signature
}

// A failed progressive download publishes .complete to wake blocked readers.
// Even a clean packet boundary can therefore be a transport failure. Keep
// the current source selected until the controller drains the recovery event.
fn hold_failed_download(state: &mut MixerState) -> bool {
    let Some(voice) = state.current.as_ref().filter(|v| v.finished) else {
        return false;
    };
    let source = &voice.info.source;
    if !source.starts_with('/') || !std::path::Path::new(&format!("{source}.failed")).exists() {
        return false;
    }
    if state.playing {
        state.playing = false;
        state.events.source_error(source.clone(), "progressive download failed".into());
    }
    true
}

/// Renders while the ring has room for a chunk.
pub(super) fn render_available(state: &mut MixerState, ring: &mut Producer<f32>) {
    if state.underrun_counter.is_some()
        && (state.flush_ring.load(Ordering::Acquire) || state.bail_flush.load(Ordering::Acquire))
    {
        return;
    }
    if state.bit_perfect {
        render_bitperfect_available(state, ring);
        return;
    }
    for voice in state.current.iter_mut().chain(state.incoming.iter_mut()) {
        voice.normalization_mode = state.loudness_mode;
    }
    let chunk_samples = CHUNK_FRAMES * 2;
    let mut scratch = std::mem::take(&mut state.render_scratch);
    let mut voice_scratch = std::mem::take(&mut state.voice_output_scratch);
    let mut dry_scratch = std::mem::take(&mut state.effect_dry_scratch);
    let mut retiring_storage = std::mem::take(&mut state.retiring_scratch);
    loop {
        if hold_failed_download(state) {
            break;
        }
        // Maintenance, evaluated per chunk rather than once per top-up.
        //
        // These decisions are about where the *audible* playhead is — arm the
        // incoming, start the fade — and this loop renders until the ring is
        // full, which is however much the device callback has drained since the
        // previous pass. While the callback keeps up, that is a handful of
        // chunks and checking once was equivalent. When it does not — a cold
        // ring, a slow decoder, a harness draining as fast as it can — a single
        // pass can render the whole fade window, or the whole track, before the
        // check runs again, and the blend lands wherever the ring ran out
        // instead of where the plan said.
        //
        // Upstream evaluates this on a 30 ms timer (`CrossfadeController.tick`),
        // which is the shape matched here: a cadence tied to the playhead, not
        // to buffer occupancy.
        state.consider_arm();
        state.consider_start_fade();
        // A newly armed incoming or promoted voice re-points the karaoke hub
        // and the voices' cuts; a no-op while karaoke is off or nothing
        // changed.
        state.sync_karaoke(false);
        if state.buffered_frames.load(Ordering::Relaxed)
            >= state.device_rate as u64 * state.queue_target_ms / 1000
        {
            break;
        }
        let free = ring.slots();
        if free < chunk_samples {
            break;
        }
        scratch.resize(chunk_samples, 0.0);
        scratch.fill(0.0);
        let mut audible = false;
        // Samples actually rendered this pass — zero padding beyond this is
        // NOT audio and must not enter the ring (it would pin `buffered` and
        // stall every tail computation after the current track ends).
        let mut produced = 0usize;

        // Fade drive.
        let transition_done = state.drive_fade();
        if transition_done {
            state.finish_transition();
        }

        // Gapless fallback: current ended with an incoming already armed, or
        // a pending next that never got a fade window (unknown duration).
        let current_finished = state
            .current
            .as_ref()
            .is_some_and(|c| c.finished && c.pending_dev_cursor >= c.pending_dev.len());
        if current_finished && state.transition.is_none() {
            if state.incoming.is_some() {
                state.promote_incoming();
            } else if state.pending_next.is_some() {
                state.promote_pending();
            }
        }

        // Retiring voices (bail/skip ramps) keep decoding while they fade.
        std::mem::swap(&mut state.retiring, &mut retiring_storage);
        while let Some(mut ret) = retiring_storage.pop() {
            let elapsed = ret.started_at.elapsed().as_millis() as f64 / BAIL_MS as f64;
            if elapsed < 1.0 {
                ret.voice
                    .pull_into(CHUNK_FRAMES, state.device_rate, &mut voice_scratch);
                if !voice_scratch.is_empty() {
                    audible = true;
                    produced = produced.max(voice_scratch.len());
                    ret.voice.mix_into(
                        &voice_scratch,
                        &mut scratch,
                        ret.from_gain * fall_gain(elapsed),
                        state.loudness_enabled,
                    );
                }
                state.retiring.push(ret);
            }
        }

        // A swap fades a recording into another copy of itself, so the one
        // number that decides whether the curve is right is how correlated the
        // two copies are, and only a real upgrade can supply it. The samples
        // are already decoded and aligned here, so the probe is nearly free.
        let swap_fade = state.transition.as_ref().is_some_and(|t| t.swap);
        if let Some(voice) = &mut state.current {
            if state.playing {
                let rate = state.device_rate;
                let speed = state.playback_speed;
                voice.drive_tempo_glide(rate, speed);
                voice.pull_into(CHUNK_FRAMES, rate, &mut voice_scratch);
                let frames = &voice_scratch;
                voice.note_glide_frames((frames.len() / 2) as u64);
                let effect_active = state.transition.as_ref().is_some_and(|t| {
                    t.phase == Phase::Fading
                        && t.fx.is_some()
                        && state
                            .incoming
                            .as_ref()
                            .is_some_and(|voice| voice.emitted_dev_frames >= t.effect_start_frame)
                });
                let effect = if effect_active {
                    state
                        .transition
                        .as_mut()
                        .filter(|t| t.phase == Phase::Fading)
                        .and_then(|t| {
                            let gain = *t.effect_input_gain.get_or_insert(voice.gain);
                            t.fx.as_mut().map(|fx| (fx, gain))
                        })
                } else {
                    None
                };
                if let Some((effect, input_gain)) = effect {
                    // The outgoing deck runs through its effect, and keeps
                    // running after its file ends: the tail is the point.
                    dry_scratch.resize(frames.len(), 0.0);
                    dry_scratch.fill(0.0);
                    voice.mix_into(
                        &frames,
                        &mut dry_scratch,
                        input_gain,
                        state.loudness_enabled,
                    );
                    effect.render(&dry_scratch, &mut scratch, CHUNK_FRAMES);
                    audible = true;
                    produced = produced.max(chunk_samples);
                } else if !frames.is_empty() {
                    audible = true;
                    produced = produced.max(frames.len());
                    if swap_fade {
                        state.swap_probe.observe_current(&frames);
                    }
                    voice.mix_into(&frames, &mut scratch, voice.gain, state.loudness_enabled);
                }
            }
        }
        if hold_failed_download(state) {
            break;
        }
        for voice in state.current.iter_mut().chain(state.incoming.iter_mut()) {
            if let Some(error) = voice.decode_error.take() {
                state.events.source_error(voice.info.source.clone(), error);
            }
        }
        if state.playing {
            state.publish_audible_position();
        }

        // The incoming rises across the whole blend (the effect only dresses
        // the outgoing), so it is pulled from the first frame.
        let incoming_renders = state
            .transition
            .as_ref()
            .is_some_and(|t| t.phase == Phase::Fading);
        if let Some(voice) = &mut state.incoming {
            if state.playing && incoming_renders {
                voice.pull_into(CHUNK_FRAMES, state.device_rate, &mut voice_scratch);
                if !voice_scratch.is_empty() {
                    audible = true;
                    produced = produced.max(voice_scratch.len());
                    if swap_fade {
                        state.swap_probe.observe_incoming(&voice_scratch);
                    }
                    voice.mix_into(
                        &voice_scratch,
                        &mut scratch,
                        voice.gain,
                        state.loudness_enabled,
                    );
                }
            }
        }

        let draining_pipeline = produced == 0 && state.pipeline_tail_frames > 0;
        if produced > 0 {
            // The limiter's look-ahead holds audio in both modes; Enhanced also
            // rings out its spatial and clarity stages.
            state.pipeline_tail_frames = state.protector.delay_frames()
                + state.clarity.delay_frames() as usize
                + if state.sound_mode == SoundMode::Enhanced {
                    state.device_rate as usize * 3
                } else {
                    0
                };
        } else if produced == 0 && state.pipeline_tail_frames > 0 {
            let frames = state.pipeline_tail_frames.min(CHUNK_FRAMES);
            produced = frames * 2;
            state.pipeline_tail_frames -= frames;
            audible = true;
        }
        if !audible {
            // No voice produced audio this chunk. The queue is truly spent
            // only when nothing is loaded, mid-transition, or winding down —
            // a finished current voice alone still has the armed incoming
            // promotion (above) or must end the queue.
            let any_pending = state.current.as_ref().is_some_and(|c| !c.finished)
                || state.incoming.is_some()
                || state.pending_next.is_some()
                || state.transition.is_some();
            let ring_drained = state.buffered_frames.load(Ordering::Relaxed) == 0;
            if !any_pending && ring_drained && state.retiring.is_empty() {
                if state.playing {
                    log::info!("queue drained; natural end");
                    state.playing = false;
                    state.set_state(crate::PlaybackState::Stopped);
                    state.events.track_ended(
                        crate::TrackEndReason::Natural,
                        state
                            .current
                            .as_ref()
                            .map(|v| v.info.source.clone())
                            .unwrap_or_default(),
                    );
                }
                break;
            }
        }

        // Push only rendered audio. Protection carries detector and gain state
        // across render blocks, after the float-headroom processing stages.
        let mut pushed = 0;
        if produced > 0 {
            // Sing vocal reduction runs on the mixed stream, after the decks
            // are summed and before EQ / clarity / protector. Skipped entirely
            // in bit-perfect mode (render_bitperfect_available never reaches
            // here) and at level 0 (active() is false, zero cost).
            if state.sing.active() {
                state.sing.process(&mut scratch[..produced]);
            }
            // Transparent is the reference the others are matched to.
            let matching = state.loudness_match.enabled() && state.sound_mode != SoundMode::Transparent;
            if matching {
                state.loudness_match.before(&scratch[..produced]);
            }
            if state.sound_mode == SoundMode::Enhanced {
                state.eq.process(&mut scratch[..produced]);
            }
            state.clarity.process(&mut scratch[..produced]);
            if matching {
                let deck_db = primary_voice(state).map_or(0.0, |v| profile_gain_db(v, state.loudness_enabled));
                state.loudness_match.after(&mut scratch[..produced], deck_db);
            }
            // Dynamic uses the Enhanced ceiling (−0.5 dBFS): the +3 dB
            // normalization boost needs the headroom, and the per-deck
            // compressor has already controlled the peaks before the sum.
            let enhanced_ceiling = matches!(
                state.sound_mode,
                SoundMode::Enhanced | SoundMode::Dynamic
            );
            state.protector.process(
                &mut scratch[..produced],
                enhanced_ceiling,
            );
            let signature = diagnostic_stage_signature(state);
            let now = Instant::now();
            let signature_changed = state.last_diagnostic_signature != Some(signature);
            let publish_diagnostics = signature_changed
                || state
                    .last_diagnostic_publish
                    .is_none_or(|last| now.duration_since(last) >= Duration::from_millis(250));
            if publish_diagnostics {
                state.last_diagnostic_signature = Some(signature);
                state.last_diagnostic_publish = Some(now);
            }
            if publish_diagnostics {
                if let Ok(mut nerd) = state.nerd.lock() {
                    let primary = primary_voice(state);
                    let needs_stage_rebuild = signature_changed
                        || nerd.active_stages.is_empty()
                        || matching
                        || state.sound_mode == SoundMode::Dynamic;
                    if let Some(v) = primary {
                        nerd.converter_delay_frames = v.resampler.delay_frames();
                        nerd.loudness_gain_db = normalization_gain(v, state.loudness_enabled).1;
                        if signature_changed || nerd.decoder_implementation.is_empty() {
                            nerd.decoder_implementation = v.decoder.implementation().into();
                            nerd.decoded_layout = v.decoder.layout();
                        }
                        if signature_changed || nerd.loudness_origin.is_empty() {
                            nerd.loudness_origin =
                                if v.replay_gain.gain_db(v.normalization_mode).is_some() {
                                    "ReplayGain metadata"
                                } else if v.measured_loudness.is_some() {
                                    "EBU R128 / BS.1770 LUFS"
                                } else if v.loudness_db.is_some() {
                                    "YouTube relative loudness (not LUFS)"
                                } else {
                                    "No measurement"
                                }
                                .into();
                        }
                    }
                    if needs_stage_rebuild {
                        let mut stages = Vec::new();
                        if let Some(v) = primary {
                            if !v.resampler.passthrough() {
                                stages.push("Rate conversion (libsoxr HQ)".into());
                            }
                            if v.info.channels != 2 {
                                stages.push("Channel mapping".into());
                            }
                            if v.user_stretch.is_some() {
                                stages.push("Pitch-preserving speed".into());
                            }
                            if v.stretch.is_some() {
                                stages.push("Automix tempo matching".into());
                            }
                            if v.spatial.enabled() {
                                stages.push("Spatial / head tracking".into());
                            }
                            if v.skip_silence {
                                stages.push("Silence trimming".into());
                            }
                        }
                        if state.transition.is_some() {
                            stages.push("Transition".into());
                        }
                        if state.volume != 1.0 || state.sleep_gain != 1.0 {
                            stages.push("Application volume".into());
                        }
                        if state.clarity.active() {
                            stages.push("Enhanced clarity (4× exciter)".into());
                            if state.eq.active() {
                                stages.push("Manual EQ / tone".into());
                            }
                            stages.push("True-peak protection".into());
                        }
                        if matching {
                            stages.push(format!("Loudness matched for comparison ({:+.1} dB)", state.loudness_match.gain_db()));
                        }
                        if state.sing.active() {
                            stages.push("Sing vocal reduction".into());
                        }
                        if state.sound_mode == SoundMode::Dynamic {
                            stages.push("Dynamic loudness".into());
                            if let Some(v) = primary {
                                let gr = v.compressor.reduction_db;
                                if gr > 0.05 {
                                    stages.push(format!("Dynamic compressor (−{gr:.1} dB)"));
                                } else {
                                    stages.push("Dynamic compressor".into());
                                }
                            }
                            stages.push("True-peak protection".into());
                        }
                        for v in state.current.iter().chain(state.incoming.iter()) {
                            for (active, name) in [
                                (v.spatial.enabled(), "Spatial / head tracking"),
                                (v.stretch.is_some(), "Automix tempo matching"),
                                (v.user_stretch.is_some(), "Pitch-preserving speed"),
                                (v.filter.active(), "Transition filters"),
                            ] {
                                if active && !stages.iter().any(|s| s == name) {
                                    stages.push(name.into());
                                }
                            }
                        }
                        if nerd.loudness_gain_db.is_some() {
                            stages.push("Normalization".into());
                        } else if state
                            .current
                            .as_ref()
                            .is_some_and(|v| v.smoothed_normalization != 1.0)
                        {
                            stages.push("Normalization settling".into());
                        }
                        nerd.active_stages = stages;
                    }
                    nerd.protection_reduction_db = state.protector.reduction_db;
                    nerd.protection_interventions = state.protector.interventions
                        + state
                            .current
                            .as_ref()
                            .map(|v| v.decoder.sanitized_samples())
                            .unwrap_or(0);
                    nerd.queued_target_ms = state.queue_target_ms;
                    nerd.sing_level = state.sing.level();
                    if nerd.build_revision.is_empty() {
                        nerd.build_revision = env!("BITCHORD_CORE_REVISION").into();
                    }
                }
            }

            if draining_pipeline
                && state.pipeline_tail_frames < state.device_rate as usize * 3
                && scratch[..produced].iter().all(|s| s.abs() < 1e-7)
            {
                state.pipeline_tail_frames = 0;
            }
            crate::diagnostics::capture(2, &scratch[..produced]);
            state
                .buffered_frames
                .fetch_add(produced as u64 / 2, Ordering::Release);
            for &sample in &scratch[..produced] {
                if ring.push(sample).is_ok() {
                    pushed += 1;
                } else {
                    break;
                }
            }
        }
        if pushed < produced {
            let missing = ((produced - pushed) / 2) as u64;
            let _ = state
                .buffered_frames
                .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |v| {
                    Some(v.saturating_sub(missing))
                });
        }

        // Karaoke's status readout: whether a voice is actually cutting this
        // output (false on a mono or bit-perfect route).
        let cutting = produced > 0 && primary_voice(state).is_some_and(|v| v.karaoke.is_some());
        crate::karaoke::hub().set_playback(state.playing, cutting);

        break;
    }
    state.render_scratch = scratch;
    state.voice_output_scratch = voice_scratch;
    state.effect_dry_scratch = dry_scratch;
    state.retiring_scratch = retiring_storage;
}

/// The voice the listener is meant to be following.
fn primary_voice(state: &MixerState) -> Option<&Voice> {
    if state.transition.as_ref().is_some_and(|t| t.handed_off) {
        state.incoming.as_ref().or(state.current.as_ref())
    } else {
        state.current.as_ref()
    }
}

/// What the Dynamic profile has done to this deck beyond what Transparent
/// would have: the extra normalization and makeup, less what its compressor
/// takes back.
fn profile_gain_db(voice: &Voice, normalized: bool) -> f64 {
    if !voice.dynamic {
        return 0.0;
    }
    let plain = normalization_gain_for(voice, normalized, false).0;
    20.0 * (voice.smoothed_normalization as f64 / plain as f64).max(1e-6).log10()
        + crate::sound::DynamicCompressor::MAKEUP_DB
        - voice.compressor.reduction_db as f64
}

/// Direct one-voice render for the qualified integer output path. It avoids
/// gain multiplication, EQ, fades, clamping, and crossfade scheduling so the
/// decoded PCM reaches the integer output packer unchanged.
pub(super) fn render_bitperfect_available(state: &mut MixerState, ring: &mut Producer<f32>) {
    if state.underrun_counter.is_some()
        && (state.flush_ring.load(Ordering::Acquire) || state.bail_flush.load(Ordering::Acquire))
    {
        return;
    }
    let chunk_samples = CHUNK_FRAMES * 2;
    let mut voice_scratch = std::mem::take(&mut state.voice_output_scratch);
    while ring.slots() >= chunk_samples {
        if state.buffered_frames.load(Ordering::Relaxed)
            >= state.device_rate as u64 * state.queue_target_ms / 1000
        {
            break;
        }
        if !state.playing {
            break;
        }
        let frame_count = match &mut state.current {
            Some(voice) if voice.bit_perfect && voice.info.sample_rate == state.device_rate => {
                voice.pull_into(CHUNK_FRAMES, state.device_rate, &mut voice_scratch);
                voice_scratch.len()
            }
            Some(_) => {
                // A route changed underneath an active direct stream. Do not
                // lie about the clock match; drop back to the resampling path.
                state.voice_output_scratch = voice_scratch;
                state.bit_perfect = false;
                return render_available(state, ring);
            }
            None => {
                voice_scratch.clear();
                0
            }
        };
        if hold_failed_download(state) {
            break;
        }
        if let Some(voice) = &mut state.current {
            if let Some(error) = voice.decode_error.take() {
                state.events.source_error(voice.info.source.clone(), error);
            }
        }
        if frame_count == 0 {
            let exhausted = state.current.as_ref().is_none_or(|voice| voice.finished);
            if exhausted && state.buffered_frames.load(Ordering::Relaxed) == 0 {
                state.playing = false;
                state.set_state(crate::PlaybackState::Stopped);
                state.events.track_ended(
                    crate::TrackEndReason::Natural,
                    state
                        .current
                        .as_ref()
                        .map(|v| v.info.source.clone())
                        .unwrap_or_default(),
                );
            }
            break;
        }
        state.publish_audible_position();
        let signature = 1 << 31;
        let now = Instant::now();
        let publish_diagnostics = state.last_diagnostic_signature != Some(signature)
            || state
                .last_diagnostic_publish
                .is_none_or(|last| now.duration_since(last) >= Duration::from_millis(250));
        if publish_diagnostics {
            state.last_diagnostic_signature = Some(signature);
            state.last_diagnostic_publish = Some(now);
        }
        if publish_diagnostics {
            if let Ok(mut nerd) = state.nerd.lock() {
                nerd.active_stages.clear();
                nerd.converter_delay_frames = 0.0;
                nerd.protection_reduction_db = 0.0;
                nerd.protection_interventions = 0;
                nerd.loudness_gain_db = None;
                nerd.loudness_origin = "Bypassed for qualified integer output".into();
                nerd.queued_target_ms = state.queue_target_ms;
                nerd.build_revision = env!("BITCHORD_CORE_REVISION").into();
                if let Some(v) = state.current.as_ref() {
                    nerd.decoder_implementation = v.decoder.implementation().into();
                    nerd.decoded_layout = v.decoder.layout();
                }
            }
        }
        let frames_len = frame_count as u64;
        state
            .buffered_frames
            .fetch_add(frames_len / 2, Ordering::Release);
        let mut pushed = 0u64;
        for &sample in &voice_scratch[..frame_count] {
            if ring.push(sample).is_ok() {
                pushed += 1;
            } else {
                break;
            }
        }
        if pushed < frames_len {
            let _ = state
                .buffered_frames
                .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |v| {
                    Some(v.saturating_sub((frames_len - pushed) / 2))
                });
        }
        break;
    }
    state.voice_output_scratch = voice_scratch;
}
