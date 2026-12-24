//! The mix view's engine data: the running blend's reading, the planned
//! pair's layout and faders, and the three-band waveform.

use super::super::mixview::{
    assemble_mix_state, bass_swap_at_for, beat_lines, build_waveform, fader_curves, pair_info,
    MixGeometry,
};
use super::super::state::MixStateSnapshot;
use super::super::{fx, MIX_VIEW_FADER_POINTS};
use super::*;
use crate::analyzer::CachedAnalysisInfo;
use crate::mixer::{MixStateCell, TransitionPlan, TransitionStyle};

fn tones_wav(path: &std::path::Path, segments: &[(f32, f32)]) {
    // Minimal 44.1 kHz stereo 16-bit PCM WAV; each segment is (seconds, Hz).
    let rate = 44_100u32;
    let total: f32 = segments.iter().map(|s| s.0).sum();
    let frames = (rate as f32 * total) as usize;
    let data_len = frames * 4;
    let mut bytes = Vec::new();
    bytes.extend_from_slice(b"RIFF");
    bytes.extend_from_slice(&(36 + data_len as u32).to_le_bytes());
    bytes.extend_from_slice(b"WAVE");
    bytes.extend_from_slice(b"fmt ");
    bytes.extend_from_slice(&16u32.to_le_bytes());
    bytes.extend_from_slice(&1u16.to_le_bytes());
    bytes.extend_from_slice(&2u16.to_le_bytes());
    bytes.extend_from_slice(&rate.to_le_bytes());
    bytes.extend_from_slice(&(rate * 4).to_le_bytes());
    bytes.extend_from_slice(&4u16.to_le_bytes());
    bytes.extend_from_slice(&16u16.to_le_bytes());
    bytes.extend_from_slice(b"data");
    bytes.extend_from_slice(&(data_len as u32).to_le_bytes());
    for (seconds, freq) in segments {
        let segment_frames = (rate as f32 * seconds) as usize;
        for i in 0..segment_frames {
            let t = i as f32 / rate as f32;
            let sample = (2.0 * std::f32::consts::PI * freq * t).sin() * 0.5 * i16::MAX as f32;
            let value = sample as i16;
            bytes.extend_from_slice(&value.to_le_bytes());
            bytes.extend_from_slice(&value.to_le_bytes());
        }
    }
    std::fs::write(path, bytes).unwrap();
}

fn mean(values: &[f32]) -> f64 {
    values.iter().map(|v| *v as f64).sum::<f64>() / values.len().max(1) as f64
}

fn temp_dir(tag: &str) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("bitchord-mixview-{tag}-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// The full reading path: a real mixer state published into the cell, then
/// assembled with a stub beat grid. Listener speed 1.5 on both decks and a
/// 1.02 Automix stretch on the incoming.
#[test]
fn mix_state_reads_progress_and_wall_beat_at_speed_and_stretch() {
    let dir = temp_dir("state");
    let out = dir.join("out.wav");
    let inn = dir.join("in.wav");
    test_wav(&out, 20.0, 440.0);
    test_wav(&inn, 20.0, 550.0);
    let mut state = armed_test_state(&out, &inn, Phase::Fading);
    let rate = 44_100u64;
    // Listener speed 1.5 on both decks; the incoming also carries the plan's
    // 1.02 handoff stretch.
    state.playback_speed = 1.5;
    state.current.as_mut().unwrap().effective_speed = 1.5;
    state.current.as_mut().unwrap().base_position = 10.0;
    {
        let incoming = state.incoming.as_mut().unwrap();
        incoming.effective_speed = 1.5;
        incoming.plan_rate = 1.02;
        incoming.base_position = 8.0;
    }
    // One second of ring backlog.
    state.buffered_frames.store(rate, Ordering::Relaxed);
    // A quarter of the way through the four-second fade.
    state.incoming.as_mut().unwrap().emitted_dev_frames = rate;

    state.publish_mix_state();
    let snap = state.mix_cell.snapshot();
    assert!(snap.active);
    assert!((snap.progress - 0.25).abs() < 1e-9, "progress {}", snap.progress);
    assert!((snap.fade_seconds - 4.0).abs() < 1e-9);
    assert!(snap.playing);
    assert!((snap.outgoing_rate - 1.5).abs() < 1e-9);
    assert!((snap.incoming_rate - 1.5 * 1.02).abs() < 1e-9);
    // The outgoing's audible position subtracts the ring backlog at its own
    // rate: 10s emitted minus 1s of backlog at 1.5x.
    assert!(
        (snap.outgoing_audible_seconds - 8.5).abs() < 0.05,
        "outgoing audible {}",
        snap.outgoing_audible_seconds
    );

    // First half: the outgoing deck is dominant. The stub grid is half a
    // second per beat in the track's own seconds, a quarter second since the
    // last beat.
    let mut seen = Vec::new();
    let rec = assemble_mix_state(&snap, |source, position| {
        seen.push((source.to_string(), position));
        if source == snap.outgoing_source {
            Some((0.25, 0.5))
        } else {
            None
        }
    })
    .unwrap();
    assert_eq!(seen.len(), 1, "the dominant deck alone was asked");
    assert_eq!(seen[0].0, snap.outgoing_source);
    assert!((seen[0].1 - 8.5).abs() < 0.05);
    assert!((rec.beat_seconds.unwrap() - 0.5 / 1.5).abs() < 1e-9);
    assert!((rec.since_beat - 0.25 / 1.5).abs() < 1e-9);

    // Second half: the incoming deck is dominant, and with no grid of its own
    // the reading falls back to the outgoing deck's grid at the outgoing's
    // rate — as upstream's publishBlend does.
    state.incoming.as_mut().unwrap().emitted_dev_frames = 3 * rate;
    state.publish_mix_state();
    let snap = state.mix_cell.snapshot();
    assert!((snap.progress - 0.75).abs() < 1e-9);
    let mut seen = Vec::new();
    let rec = assemble_mix_state(&snap, |source, position| {
        seen.push((source.to_string(), position));
        if source == snap.outgoing_source {
            Some((0.1, 0.4))
        } else {
            None
        }
    })
    .unwrap();
    assert_eq!(seen.len(), 2, "dominant deck, then the fallback");
    assert_eq!(seen[0].0, snap.incoming_source);
    assert_eq!(seen[1].0, snap.outgoing_source);
    assert!((rec.beat_seconds.unwrap() - 0.4 / 1.5).abs() < 1e-9);
    assert!((rec.since_beat - 0.1 / 1.5).abs() < 1e-9);

    // No grid on either deck: the blend still reads, without a beat.
    let rec = assemble_mix_state(&snap, |_, _| None).unwrap();
    assert!(rec.beat_seconds.is_none());
    assert_eq!(rec.since_beat, 0.0);
    assert!(rec.playing);

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn mix_state_pause_keeps_the_blend_running_but_not_playing() {
    let dir = temp_dir("pause");
    let out = dir.join("out.wav");
    let inn = dir.join("in.wav");
    test_wav(&out, 20.0, 440.0);
    test_wav(&inn, 20.0, 550.0);
    let mut state = armed_test_state(&out, &inn, Phase::Fading);
    state.incoming.as_mut().unwrap().emitted_dev_frames = 44_100;
    state.playing = false;
    state.publish_mix_state();
    let snap = state.mix_cell.snapshot();
    assert!(snap.active, "a paused blend is still running");
    assert!(!snap.playing);
    let rec = assemble_mix_state(&snap, |_, _| Some((0.0, 0.5))).unwrap();
    assert!(!rec.playing);
    assert!((rec.progress - 0.25).abs() < 1e-9);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn mix_state_swap_and_arming_return_none() {
    let dir = temp_dir("swap");
    let out = dir.join("out.wav");
    let inn = dir.join("in.wav");
    test_wav(&out, 20.0, 440.0);
    test_wav(&inn, 20.0, 550.0);

    // A same-track source swap is not a queue advance.
    let mut state = armed_test_state(&out, &inn, Phase::Fading);
    state.transition.as_mut().unwrap().swap = true;
    state.incoming.as_mut().unwrap().emitted_dev_frames = 44_100;
    state.publish_mix_state();
    assert!(!state.mix_cell.snapshot().active);
    assert!(assemble_mix_state(&state.mix_cell.snapshot(), |_, _| Some((0.0, 0.5))).is_none());

    // Arming is not running yet either.
    let state = armed_test_state(&out, &inn, Phase::Arming);
    state.publish_mix_state();
    assert!(!state.mix_cell.snapshot().active);

    // No transition at all.
    let mut state = armed_test_state(&out, &inn, Phase::Fading);
    state.transition = None;
    state.publish_mix_state();
    assert!(!state.mix_cell.snapshot().active);
    let _ = std::fs::remove_dir_all(&dir);
}

/// The fader points the mix view draws must be the gains the renderer
/// actually applies: drive the real `drive_fade` at each sample point and
/// compare against the curves `pair_info` publishes.
#[test]
fn fader_points_equal_the_renderers_gains() {
    let dir = temp_dir("faders");
    let out = dir.join("out.wav");
    let inn = dir.join("in.wav");
    test_wav(&out, 20.0, 440.0);
    test_wav(&inn, 20.0, 550.0);
    let rate = 44_100u64;
    let span_frames = 4 * rate;
    let span_seconds = 4.0;

    let cases: Vec<(&str, TransitionPlan, bool)> = vec![
        (
            "equal-power",
            TransitionPlan {
                style: TransitionStyle::EqualPower,
                fade_seconds: span_seconds,
                reason: "safety:".into(),
                ..TransitionPlan::default()
            },
            false,
        ),
        (
            "dj-blend",
            TransitionPlan {
                style: TransitionStyle::DjBlend,
                fade_seconds: span_seconds,
                bed_fraction: 0.2,
                bed_gain_db: -14.0,
                bass_swap: true,
                bass_swap_fraction: 0.7,
                reason: "beat grid".into(),
                ..TransitionPlan::default()
            },
            false,
        ),
        (
            "cold-end",
            TransitionPlan {
                style: TransitionStyle::EqualPower,
                fade_seconds: span_seconds,
                outgoing_hold_seconds: 2.0,
                reason: "cold ending".into(),
                ..TransitionPlan::default()
            },
            false,
        ),
        (
            "echo-out",
            TransitionPlan {
                style: TransitionStyle::EchoOut,
                fade_seconds: span_seconds,
                beat_seconds: 0.5,
                reason: "low-vocal outro".into(),
                ..TransitionPlan::default()
            },
            true,
        ),
    ];

    for (name, plan, with_fx) in cases {
        let mut state = armed_test_state(&out, &inn, Phase::Fading);
        {
            let transition = state.transition.as_mut().unwrap();
            transition.plan = plan.clone();
            transition.fade_frames = span_frames;
            if with_fx {
                transition.fx = fx::DeckFx::new(plan.style, 44_100, plan.beat_seconds);
                assert!(transition.fx.is_some(), "{name}: effect created");
            }
        }
        let (fade_out, fade_in) = fader_curves(&plan, span_seconds);
        assert_eq!(fade_out.len(), MIX_VIEW_FADER_POINTS);
        assert_eq!(fade_in.len(), MIX_VIEW_FADER_POINTS);
        for i in [0usize, 16, 32, 48, 63] {
            let p = i as f64 / (MIX_VIEW_FADER_POINTS - 1) as f64;
            state.incoming.as_mut().unwrap().emitted_dev_frames =
                (p * span_frames as f64).round() as u64;
            state.drive_fade();
            let rendered_out = state.current.as_ref().unwrap().gain;
            let rendered_in = state.incoming.as_ref().unwrap().gain;
            assert!(
                (rendered_out - fade_out[i]).abs() < 2e-3,
                "{name} point {i}: render out {rendered_out} vs curve {}",
                fade_out[i]
            );
            assert!(
                (rendered_in - fade_in[i]).abs() < 2e-3,
                "{name} point {i}: render in {rendered_in} vs curve {}",
                fade_in[i]
            );
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn waveform_separates_low_mid_and_high_tones() {
    let dir = temp_dir("wave");
    let wav = dir.join("tones.wav");
    // Two seconds each of a low, a mid and a high tone.
    tones_wav(&wav, &[(2.0, 100.0), (2.0, 1000.0), (2.0, 8000.0)]);
    let source = wav.display().to_string();
    let headers = std::collections::HashMap::new();

    // A constant-tone region normalises every band to its own ceiling.
    let w = build_waveform(&source, 0.2, 1.8, &headers).unwrap();
    assert_eq!(w.bins, 64, "1.6s at 40 bins/s clamps to the 64 floor");
    assert!((w.decoded_from - 0.15).abs() < 0.05, "decoded from {}", w.decoded_from);
    let low_mean = mean(&w.low[4..60]);
    let mid_mean = mean(&w.mid[4..60]);
    let high_mean = mean(&w.high[4..60]);
    assert!((low_mean - 1.0).abs() < 0.05, "low ceiling {low_mean}");
    assert!((mid_mean - 0.82).abs() < 0.05, "mid ceiling {mid_mean}");
    assert!((high_mean - 0.5).abs() < 0.05, "high ceiling {high_mean}");

    // Across all three tones the bands separate in time: the low band lives
    // in the 100 Hz stretch, the high band in the 8 kHz stretch, and the mid
    // band peaks on the 1 kHz stretch. Region 0.2..5.8s at 40 bins/s = 224
    // bins; the tone boundaries sit at bins 72 and 152.
    let w = build_waveform(&source, 0.2, 5.8, &headers).unwrap();
    assert_eq!(w.bins, 224);
    let low_early = mean(&w.low[8..64]);
    let low_mid = mean(&w.low[80..144]);
    let low_late = mean(&w.low[160..216]);
    let mid_early = mean(&w.mid[8..64]);
    let mid_mid = mean(&w.mid[80..144]);
    let mid_late = mean(&w.mid[160..216]);
    let high_early = mean(&w.high[8..64]);
    let high_late = mean(&w.high[160..216]);
    assert!(
        low_early > 5.0 * low_mid && low_early > 5.0 * low_late,
        "low band follows the bass tone: {low_early} vs {low_mid} / {low_late}"
    );
    assert!(
        high_late > 3.0 * high_early,
        "high band follows the treble tone: {high_late} vs {high_early}"
    );
    assert!(
        mid_mid > 2.0 * mid_late && mid_mid > mid_early,
        "mid band peaks on the middle tone: {mid_mid} vs {mid_early} / {mid_late}"
    );

    // Bad regions are refused rather than inventing a picture.
    assert!(build_waveform(&source, 1.0, 1.0, &headers).is_none());
    assert!(build_waveform(&source, 2.0, 1.0, &headers).is_none());
    assert!(build_waveform("/nonexistent/nope.wav", 0.0, 1.0, &headers).is_none());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn geometry_for_a_plan_with_cue_and_stretch() {
    let plan = TransitionPlan {
        style: TransitionStyle::EqualPower,
        fade_seconds: 6.0,
        cue_seconds: 8.0,
        playback_rate: 1.03,
        transition_end_seconds: 100.0,
        beat_seconds: 0.5,
        reason: "beat grid".into(),
        ..TransitionPlan::default()
    };
    let info = pair_info("/nonexistent/out.wav", "/nonexistent/in.wav", &plan, 180.0, 200.0, 0.0);
    // The analysed anchor ends the blend; the fade keeps its planned length.
    assert!((info.out_end - 100.0).abs() < 1e-9);
    assert!((info.out_start - 94.0).abs() < 1e-9);
    // The incoming covers the blend at its own stretched rate from the cue.
    assert!((info.in_start - 8.0).abs() < 1e-9);
    assert!((info.in_end - (8.0 + 6.0 * 1.03)).abs() < 1e-9);
    // Waveform regions: the blend plus 0.24 of context and the 3 s pad,
    // scaled by the stretch on the incoming side.
    let pad = 6.0 * 0.24 + 3.0;
    assert!((info.out_wave_start - (94.0 - pad)).abs() < 1e-9);
    assert!((info.out_wave_end - (100.0 + pad)).abs() < 1e-9);
    assert!((info.in_wave_start - (8.0 - pad * 1.03)).abs() < 1e-9);
    assert!((info.in_wave_end - (8.0 + (6.0 + pad) * 1.03)).abs() < 1e-9);
    // Beats and faders.
    assert_eq!(info.beats, 12);
    assert_eq!(info.fade_out.len(), MIX_VIEW_FADER_POINTS);
    assert_eq!(info.fade_in.len(), MIX_VIEW_FADER_POINTS);
    assert!(info.bass_swap_at.is_none());
    // No cached analysis for these paths: the decks read as not analysed.
    assert!(!info.outgoing.analysed);
    assert!(!info.incoming.analysed);
    assert!(info.outgoing.bpm.is_none());
    assert!(info.outgoing.camelot_key.is_none());
    assert_eq!(info.outgoing.duration_seconds, 180.0);
    // Beat marks cover the context each side of the blend.
    assert!(!info.beat_marks.is_empty());
    assert!((info.beat_marks[0] + 0.24).abs() < 1e-6, "first mark {}", info.beat_marks[0]);
    assert!(info.beat_marks.last().unwrap() > &1.0);
    assert!(info.beat_marks.last().unwrap() <= &(1.0 + 0.24 + 1e-6));
}

#[test]
fn geometry_for_a_loopmix_plan() {
    // Outgoing loop 60..68s (2 bars at 60 BPM), incoming loop 10..18s (2 bars
    // at 60 BPM), fold 1, 8 total bars: the mix runs 32 outgoing beats.
    let plan = TransitionPlan {
        style: TransitionStyle::DjBlend,
        fade_seconds: 8.0,
        loopmix_out_loop_start: 60.0,
        loopmix_out_loop_end: 68.0,
        loopmix_in_loop_start: 10.0,
        loopmix_in_loop_end: 18.0,
        loopmix_fold: 1.0,
        loopmix_enter_bars: 1,
        loopmix_ramp_bars: 2,
        loopmix_exit_bars: 1,
        loopmix_total_bars: 8,
        loopmix_out_bars: 2,
        loopmix_in_bars: 2,
        reason: "loop mix".into(),
        ..TransitionPlan::default()
    };
    assert!(plan.is_loopmix());
    let info = pair_info("/nonexistent/out.wav", "/nonexistent/in.wav", &plan, 180.0, 200.0, 0.0);
    // The outgoing shows its loop region; the incoming runs from its loop
    // start to the release position (32 beats in at one second per beat).
    assert!((info.out_start - 60.0).abs() < 1e-9);
    assert!((info.out_end - 68.0).abs() < 1e-9);
    assert!((info.in_start - 10.0).abs() < 1e-9);
    assert!((info.in_end - 42.0).abs() < 1e-9, "in_end {}", info.in_end);
    assert_eq!(info.beats, 32);
    // The bass changes hands at the ramp's midpoint: beat 8 of 32.
    assert!((info.bass_swap_at.unwrap() - 0.25).abs() < 1e-9);
    // Faders follow the LoopMix envelopes: the outgoing opens from silence
    // over the handover and is gone at the release; the incoming ends at
    // unity.
    assert!(info.fade_out[0] < 0.05, "out opens {}", info.fade_out[0]);
    assert!(info.fade_out[63] < 1e-6, "out ends {}", info.fade_out[63]);
    assert!((info.fade_in[63] - 1.0).abs() < 1e-6);
    // Beat marks come off the mix clock: 0 and 1 are beats, with context
    // marks outside them.
    assert!(info.beat_marks.iter().any(|m| m.abs() < 1e-9));
    assert!(info.beat_marks.iter().any(|m| (m - 1.0).abs() < 1e-9));
    assert!(info.beat_marks.iter().any(|m| *m < 0.0));
    assert!(info.beat_marks.iter().any(|m| *m > 1.0));
}

#[test]
fn beat_lines_anchor_on_the_analysers_downbeats() {
    let geometry = MixGeometry {
        out_start: 94.0,
        out_end: 100.0,
        in_start: 8.0,
        in_end: 14.18,
        ratio: 1.03,
    };
    let plan = TransitionPlan {
        fade_seconds: 6.0,
        transition_end_seconds: 100.0,
        ..TransitionPlan::default()
    };
    // No cached grid and no plan beat: no lines at all.
    let (beats, marks) = beat_lines(&plan, &geometry, None);
    assert_eq!(beats, 0);
    assert!(marks.is_empty());

    // A cached grid supplies the beat and the downbeat anchor: the last
    // downbeat before the context start is 92s, so the first line lands on
    // the grid at 93s — a sixth of the blend before its start.
    let info = CachedAnalysisInfo {
        bpm: 120.0,
        beat_interval: 0.5,
        first_beat: 0.25,
        downbeats: (0..100).map(|i| i as f64 * 2.0).collect(),
        key: "C major".into(),
        duration: 200.0,
    };
    let (beats, marks) = beat_lines(&plan, &geometry, Some(&info));
    assert_eq!(beats, 12);
    assert!((marks[0] + 1.0 / 6.0).abs() < 1e-9, "first mark {}", marks[0]);
    assert!(marks.windows(2).all(|w| w[0] < w[1]), "marks increase");
}

#[test]
fn loopmix_faders_sample_the_clock_envelopes() {
    let plan = TransitionPlan {
        style: TransitionStyle::DjBlend,
        loopmix_out_loop_start: 60.0,
        loopmix_out_loop_end: 68.0,
        loopmix_in_loop_start: 10.0,
        loopmix_in_loop_end: 18.0,
        loopmix_fold: 1.0,
        loopmix_enter_bars: 1,
        loopmix_ramp_bars: 2,
        loopmix_exit_bars: 1,
        loopmix_total_bars: 8,
        loopmix_out_bars: 2,
        loopmix_in_bars: 2,
        ..TransitionPlan::default()
    };
    let clock = plan.loopmix_clock().unwrap();
    let (fade_out, fade_in) = fader_curves(&plan, clock.release_at());
    for i in [0usize, 21, 42, 63] {
        let t = i as f64 / 63.0 * clock.release_at();
        let expected_out =
            fx::loopmix_out_gain(t, clock.enter_end(), clock.ramp_end(), clock.release_at(), 0.025);
        let expected_in = fx::loopmix_in_gain(t, clock.enter_end(), clock.ramp_end());
        assert!((fade_out[i] - expected_out.clamp(0.0, 1.0)).abs() < 1e-6);
        assert!((fade_in[i] - expected_in.clamp(0.0, 1.0)).abs() < 1e-6);
    }
    // A plain plan's bass swap reads at its fraction; none without the flag.
    let swapping = TransitionPlan {
        bass_swap: true,
        bass_swap_fraction: 0.7,
        ..TransitionPlan::default()
    };
    assert_eq!(bass_swap_at_for(&swapping), Some(0.7));
    assert_eq!(bass_swap_at_for(&TransitionPlan::default()), None);
}

#[test]
fn assemble_mix_state_reads_nothing_when_inactive() {
    let snap = MixStateSnapshot::default();
    assert!(assemble_mix_state(&snap, |_, _| Some((0.0, 0.5))).is_none());
    // A cell that has never been published reads inactive too.
    let cell = MixStateCell::new();
    assert!(!cell.snapshot().active);
}

#[test]
fn the_incoming_is_read_behind_the_ring_but_never_before_it_came_in() {
    let dir = temp_dir("behind");
    let (out, inn) = (dir.join("out.wav"), dir.join("in.wav"));
    test_wav(&out, 20.0, 440.0);
    test_wav(&inn, 20.0, 550.0);
    let mut state = armed_test_state(&out, &inn, Phase::Fading);
    state.transition.as_mut().unwrap().handed_off = true;
    state.buffered_frames.store(44_100 / 4, Ordering::Relaxed);
    // It came in at 8 s and has served a tenth of a second.
    let held = (state.clarity.delay_frames() as usize + state.protector.delay_frames()) as f64 / 44_100.0;
    for (served, expected) in [(0.1, 8.0), (1.0, 8.75 - held)] {
        let incoming = state.incoming.as_mut().unwrap();
        incoming.base_position = 8.0 + served;
        incoming.emitted_dev_frames = (served * 44_100.0) as u64;
        state.publish_audible_position();
        let at = state.position_ms.load(Ordering::Relaxed) as f64 / 1000.0;
        assert!((at - expected).abs() < 0.03, "after {served}s: {at}, not {expected}");
        state.publish_mix_state();
        let deck = state.mix_cell.snapshot().incoming_audible_seconds;
        assert!((deck - expected).abs() < 0.03, "after {served}s the deck reads {deck}");
    }
}
