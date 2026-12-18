//! Pitch-shift continuity: ratio changes and neutral handovers must not drop
//! queued or in-flight audio.

use super::*;

/// Pulls every remaining frame from a voice, draining `pending_dev` and the
/// decoder, and returns the total frames served across all pulls.
fn drain_all(voice: &mut Voice, device_rate: u32) -> u64 {
    let mut total = 0u64;
    loop {
        let chunk = voice.pull(512, device_rate);
        if chunk.is_empty() {
            break;
        }
        total += (chunk.len() / 2) as u64;
        if voice.finished && voice.pending_dev_cursor >= voice.pending_dev.len() {
            // One more pull to confirm the tail is truly empty.
            let extra = voice.pull(512, device_rate);
            total += (extra.len() / 2) as u64;
            break;
        }
    }
    total
}

#[test]
fn pitch_ratio_change_preserves_queued_and_inflight_samples() {
    let path = std::env::temp_dir().join(format!(
        "bitchord-pitch-ratio-{}.wav",
        std::process::id()
    ));
    // 3 seconds of tone — long enough to have a meaningful pipeline tail.
    test_wav(&path, 3.0, 440.0);
    let mut voice = open_voice(&path);
    let device_rate = 48_000u32;

    // Engage pitch shift and pull some audio so the stage is primed and
    // `pending_dev` holds queued samples.
    voice.set_pitch_semitones(7.0, device_rate);
    let first = voice.pull(512, device_rate);
    assert!(!first.is_empty(), "expected audio after engaging pitch");

    // Pull again but don't serve everything — leave a backlog in pending_dev.
    let second = voice.pull(256, device_rate);
    let pending_before = voice.pending_dev.len() - voice.pending_dev_cursor;
    assert!(
        pending_before > 0,
        "expected unconsumed pending_dev before ratio change"
    );

    // Change ratio mid-stream. The old code rebuilt the shifter's internal
    // stages, discarding the samples it was holding.
    voice.set_pitch_semitones(-5.0, device_rate);

    // The unconsumed pending_dev must survive the ratio change.
    let pending_after = voice.pending_dev.len() - voice.pending_dev_cursor;
    assert!(
        pending_after >= pending_before,
        "pending_dev shrank across ratio change: {pending_before} → {pending_after}"
    );

    // Drain everything and count total frames. The total must account for
    // every input frame — nothing dropped on the floor.
    let served_so_far = ((first.len() + second.len()) / 2) as u64;
    let rest = drain_all(&mut voice, device_rate);
    let total = served_so_far + rest;

    // 3 seconds at 44.1 kHz source, resampled to 48 kHz device rate.
    // Allow generous tolerance for resampler padding and WSOLA frame
    // alignment, but a dropped buffer would cost far more than this.
    let expected_min = (3.0 * 48_000.0 * 0.90) as u64;
    assert!(
        total >= expected_min,
        "lost audio across ratio change: expected ≥{expected_min} frames, got {total}"
    );

    drop(voice);
    std::fs::remove_file(path).unwrap();
}

#[test]
fn returning_to_neutral_preserves_unconsumed_pending_dev() {
    let path = std::env::temp_dir().join(format!(
        "bitchord-pitch-neutral-{}.wav",
        std::process::id()
    ));
    test_wav(&path, 3.0, 440.0);
    let mut voice = open_voice(&path);
    let device_rate = 48_000u32;

    voice.set_pitch_semitones(12.0, device_rate);
    // Pull a small amount so a large backlog builds in pending_dev.
    let first = voice.pull(128, device_rate);
    assert!(!first.is_empty());

    let pending_before = voice.pending_dev.len() - voice.pending_dev_cursor;
    assert!(
        pending_before > 0,
        "expected unconsumed pending_dev before neutral handover"
    );

    // Return to neutral. The old code overwrote pending_dev with the flush
    // tail, discarding every queued sample.
    voice.set_pitch_semitones(0.0, device_rate);

    assert!(voice.pitch_shift.is_none(), "stage should be retired at neutral");
    let pending_after = voice.pending_dev.len() - voice.pending_dev_cursor;
    assert!(
        pending_after >= pending_before,
        "pending_dev shrank on neutral handover: {pending_before} → {pending_after}"
    );

    // Drain everything; total must cover the full track.
    let served_so_far = (first.len() / 2) as u64;
    let rest = drain_all(&mut voice, device_rate);
    let total = served_so_far + rest;
    let expected_min = (3.0 * 48_000.0 * 0.90) as u64;
    assert!(
        total >= expected_min,
        "lost audio on neutral handover: expected ≥{expected_min} frames, got {total}"
    );

    drop(voice);
    std::fs::remove_file(path).unwrap();
}

#[test]
fn engaging_pitch_from_neutral_starts_clean() {
    let path = std::env::temp_dir().join(format!(
        "bitchord-pitch-engage-{}.wav",
        std::process::id()
    ));
    test_wav(&path, 2.0, 440.0);
    let mut voice = open_voice(&path);
    let device_rate = 48_000u32;

    // Pull some clean audio first.
    let clean = voice.pull(512, device_rate);
    assert!(!clean.is_empty());
    assert!(voice.pitch_shift.is_none());

    // Engage pitch — no drain needed since no stage exists yet.
    voice.set_pitch_semitones(3.0, device_rate);
    assert!(voice.pitch_shift.is_some());

    // Audio must still flow.
    let shifted = voice.pull(512, device_rate);
    assert!(
        !shifted.is_empty(),
        "no audio after engaging pitch from neutral"
    );

    drop(voice);
    std::fs::remove_file(path).unwrap();
}
