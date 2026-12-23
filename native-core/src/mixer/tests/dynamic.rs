//! Dynamic sound profile: +3 dB normalization boost with per-deck compression.

use super::*;
use super::super::deck::normalization_gain;
use crate::sound::{DynamicCompressor, SoundMode};

#[test]
fn transparent_loudness_gain_unchanged() {
    // Transparent keeps the 0 dB ceiling on the YouTube relative path.
    let (gain, db) = crate::mixer::loudness_gain(Some(-7.0), true, false);
    assert_eq!(db, Some(0.0), "Transparent must not boost");
    assert_eq!(gain, 1.0);
    // Attenuation still works.
    let (gain, db) = crate::mixer::loudness_gain(Some(6.0), true, false);
    assert_eq!(db, Some(-6.0));
    assert!((gain - 10f32.powf(-6.0 / 20.0)).abs() < 1e-6);
}

#[test]
fn dynamic_loudness_gain_allows_plus_three_db() {
    // A track 7 dB quieter than the reference asks for +7 dB; Dynamic caps
    // at +3 dB, Transparent caps at 0 dB.
    let (gain, db) = crate::mixer::loudness_gain(Some(-7.0), true, true);
    assert_eq!(db, Some(3.0), "Dynamic should boost up to +3 dB");
    assert!((gain - 10f32.powf(3.0 / 20.0)).abs() < 1e-6);
    // A track 2 dB quiet gets the full +2 dB (under the cap).
    let (gain, db) = crate::mixer::loudness_gain(Some(-2.0), true, true);
    assert_eq!(db, Some(2.0));
    assert!((gain - 10f32.powf(2.0 / 20.0)).abs() < 1e-6);
    // Attenuation is unchanged in Dynamic.
    let (_gain, db) = crate::mixer::loudness_gain(Some(6.0), true, true);
    assert_eq!(db, Some(-6.0));
    // The −15 dB floor still applies.
    let (_gain, db) = crate::mixer::loudness_gain(Some(20.0), true, true);
    assert_eq!(db, Some(-15.0));
}

#[test]
fn dynamic_boosts_quiet_signal_by_at_most_plus_three_db() {
    // A −20 LUFS-ish signal (amplitude ~0.1) with a relative loudness figure
    // of −7 dB: Dynamic asks for +7 dB, capped at +3 dB.
    let mut voice = open_voice(&levels().1);
    voice.dynamic = true;
    voice.loudness_db = Some(-7.0);
    voice.normalization_mode = LoudnessMode::Track;

    let (gain, db) = normalization_gain(&voice, true);
    assert_eq!(db, Some(3.0), "Dynamic cap should be +3 dB, got {db:?}");
    let expected = 10f32.powf(3.0 / 20.0);
    assert!((gain - expected).abs() < 1e-6, "gain {gain} != {expected}");

    // Same voice, non-Dynamic: capped at 0 dB.
    voice.dynamic = false;
    let (gain, db) = normalization_gain(&voice, true);
    assert_eq!(db, Some(0.0), "Transparent cap should be 0 dB");
    assert_eq!(gain, 1.0);
}

#[test]
fn dynamic_compressor_reduces_hot_mix_peak() {
    // Render a hot sine through a Dynamic voice's mix_into and verify the
    // compressor reduces the peak before the sum.
    let path = std::env::temp_dir().join(format!(
        "bitchord-dynamic-hot-{}.wav",
        std::process::id()
    ));
    // +6 dBFS sine (amplitude 2.0 in float, stored as 16-bit at 0.5 amplitude
    // and scaled up via loudness boost).
    level_wav(&path, 2.0, 440.0, 0.5);
    let mut voice = open_voice(&path);
    voice.dynamic = true;
    voice.loudness_db = Some(-7.0); // asks for +7 dB, capped at +3 dB
    voice.normalization_mode = LoudnessMode::Track;
    voice.arm_transition_match(None, true);

    let frames = voice.pull(48000, 48000);
    let mut out = vec![0.0f32; frames.len()];
    voice.mix_into(&frames, &mut out, 1.0, true);

    // The compressor should have engaged on the boosted signal.
    assert!(
        voice.compressor.reduction_db > 0.5,
        "compressor did not engage: {} dB",
        voice.compressor.reduction_db
    );
    // Output must be finite.
    assert!(out.iter().all(|v| v.is_finite()));
    let _ = std::fs::remove_file(path);
}

#[test]
fn dynamic_output_never_exceeds_limiter_ceiling() {
    // A hot source boosted by Dynamic and compressed per-deck, then passed
    // through the protector: the final output must stay under the ceiling.
    let path = std::env::temp_dir().join(format!(
        "bitchord-dynamic-ceiling-{}.wav",
        std::process::id()
    ));
    level_wav(&path, 2.0, 440.0, 0.9); // hot source
    let mut voice = open_voice(&path);
    voice.dynamic = true;
    voice.loudness_db = Some(-7.0);
    voice.normalization_mode = LoudnessMode::Track;
    voice.arm_transition_match(None, true);

    let mut protector = crate::sound::Protector::new(48000);
    let frames = voice.pull(48000, 48000);
    let mut out = vec![0.0f32; frames.len()];
    voice.mix_into(&frames, &mut out, 1.0, true);
    // Dynamic uses the Enhanced ceiling (−0.5 dBFS).
    protector.process(&mut out, true);
    let mut tail = vec![0.0f32; protector.delay_frames() * 2];
    protector.process(&mut tail, true);
    out.extend(tail);

    let ceiling = 10f32.powf(-0.5 / 20.0);
    let peak = out.iter().map(|v| v.abs()).fold(0f32, f32::max);
    assert!(
        peak <= ceiling + 1e-4,
        "output peak {peak} exceeds ceiling {ceiling}"
    );
    assert!(out.iter().all(|v| v.is_finite()));
    let _ = std::fs::remove_file(path);
}

#[test]
fn dynamic_compressor_bypassed_when_not_dynamic() {
    // The same hot signal through a non-Dynamic voice must be bit-identical
    // to the input (compressor early-returns).
    let path = std::env::temp_dir().join(format!(
        "bitchord-dynamic-bypass-{}.wav",
        std::process::id()
    ));
    level_wav(&path, 1.0, 440.0, 0.5);
    let mut voice = open_voice(&path);
    voice.dynamic = false;

    let frames = voice.pull(4800, 48000);
    let mut out = vec![0.0f32; frames.len()];
    voice.mix_into(&frames, &mut out, 1.0, false);

    // With normalization off and dynamic off, output == input * fade_gain.
    for (o, f) in out.iter().zip(&frames) {
        assert!((o - f).abs() < 1e-6, "non-Dynamic path modified samples");
    }
    assert_eq!(voice.compressor.reduction_db, 0.0);
    let _ = std::fs::remove_file(path);
}

#[test]
fn dynamic_mode_set_command_updates_voices() {
    let (loud, quiet) = levels();
    let mut state = armed_test_state(&loud, &quiet, Phase::Arming);
    let (mut producer, _consumer) = rtrb::RingBuffer::new(44_100 * 2);

    // Switch to Dynamic.
    super::super::commands::handle_command(
        &mut state,
        Command::SetSoundMode(SoundMode::Dynamic),
        &mut producer,
    );
    assert_eq!(state.sound_mode, SoundMode::Dynamic);
    if let Some(v) = &state.current {
        assert!(v.dynamic, "current voice not marked dynamic");
    }
    if let Some(v) = &state.incoming {
        assert!(v.dynamic, "incoming voice not marked dynamic");
    }

    // Switch back to Transparent.
    super::super::commands::handle_command(
        &mut state,
        Command::SetSoundMode(SoundMode::Transparent),
        &mut producer,
    );
    if let Some(v) = &state.current {
        assert!(!v.dynamic, "current voice still dynamic after Transparent");
    }
}

#[test]
fn compressor_constants_are_within_brief_spec() {
    // Verify the compressor constants match the brief's ranges.
    assert!(
        DynamicCompressor::THRESHOLD_DB >= -10.0 && DynamicCompressor::THRESHOLD_DB <= -6.0,
        "threshold {} outside −10..−6 dBFS",
        DynamicCompressor::THRESHOLD_DB
    );
    assert!(
        DynamicCompressor::RATIO >= 4.0 && DynamicCompressor::RATIO <= 7.0,
        "ratio {} outside 4:1..7:1",
        DynamicCompressor::RATIO
    );
    assert!(
        DynamicCompressor::KNEE_DB >= 4.0 && DynamicCompressor::KNEE_DB <= 8.0,
        "knee {} outside 4..8 dB",
        DynamicCompressor::KNEE_DB
    );
    assert!(
        DynamicCompressor::ATTACK_SECS >= 0.001 && DynamicCompressor::ATTACK_SECS <= 0.005,
        "attack {} outside 1..5 ms",
        DynamicCompressor::ATTACK_SECS
    );
    assert!(
        DynamicCompressor::RELEASE_SECS >= 0.050 && DynamicCompressor::RELEASE_SECS <= 0.150,
        "release {} outside 50..150 ms",
        DynamicCompressor::RELEASE_SECS
    );
}

#[test]
fn dynamic_is_louder_than_transparent_on_a_normal_master() {
    // Peaks at −6 dBFS sit inside the knee, so the compressor is working and
    // the makeup gain has to more than repay it.
    let path = std::env::temp_dir().join(format!(
        "bitchord-dynamic-makeup-{}.wav",
        std::process::id()
    ));
    level_wav(&path, 2.0, 440.0, 0.5);
    let render = |dynamic: bool| {
        let mut voice = open_voice(&path);
        voice.dynamic = dynamic;
        let frames = voice.pull(48000, 48000);
        let mut out = vec![0.0f32; frames.len()];
        voice.mix_into(&frames, &mut out, 1.0, false);
        let tail = &out[out.len() / 2..];
        let rms = (tail.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / tail.len() as f64).sqrt();
        (20.0 * rms.log10(), voice.compressor.reduction_db)
    };
    let (plain, _) = render(false);
    let (dynamic, reduction) = render(true);
    assert!(reduction > 0.5, "the compressor was idle");
    let lift = dynamic - plain;
    assert!((0.5..DynamicCompressor::MAKEUP_DB).contains(&lift), "lift {lift:.2} dB");
    let _ = std::fs::remove_file(path);
}
