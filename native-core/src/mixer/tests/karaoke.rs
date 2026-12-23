//! Karaoke integration tests: the real `Voice` driven with a fake share
//! source, proving the per-voice cut's contracts — off is bit-identical, all
//! levels 1 is the delayed input bit for bit, a stem at 0 removes its share,
//! a seek lands on the right shares, speed does not misalign them, and the
//! tail flush preserves the track's length.

use super::*;
use crate::karaoke::{ShareSource, BINS, DRUMS, FFT, HOP, LATENCY, STEMS, VOCALS};
use std::sync::Mutex;

const RATE: u32 = 44_100;

/// The StemCutTest signal as a 16-bit stereo WAV: a 220 Hz tone plus a
/// 3 kHz tone, the channels a little apart.
fn write_signal_wav(path: &std::path::Path, frames: usize) {
    let data_len = frames * 4;
    let mut bytes = Vec::new();
    bytes.extend_from_slice(b"RIFF");
    bytes.extend_from_slice(&(36 + data_len as u32).to_le_bytes());
    bytes.extend_from_slice(b"WAVE");
    bytes.extend_from_slice(b"fmt ");
    bytes.extend_from_slice(&16u32.to_le_bytes());
    bytes.extend_from_slice(&1u16.to_le_bytes());
    bytes.extend_from_slice(&2u16.to_le_bytes());
    bytes.extend_from_slice(&RATE.to_le_bytes());
    bytes.extend_from_slice(&(RATE * 4).to_le_bytes());
    bytes.extend_from_slice(&4u16.to_le_bytes());
    bytes.extend_from_slice(&16u16.to_le_bytes());
    bytes.extend_from_slice(b"data");
    bytes.extend_from_slice(&(data_len as u32).to_le_bytes());
    for i in 0..frames {
        for c in 0..2 {
            let t = i as f64 / RATE as f64;
            let sample = 0.5 * (2.0 * std::f64::consts::PI * 220.0 * t).sin()
                + 0.3 * (2.0 * std::f64::consts::PI * 3000.0 * t + c as f64).sin();
            let value = (sample * i16::MAX as f64) as i16;
            bytes.extend_from_slice(&value.to_le_bytes());
        }
    }
    std::fs::write(path, bytes).unwrap();
}

fn fixture(tag: &str, frames: usize) -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "bitchord-karaoke-test-{}-{}-{}",
        std::process::id(),
        tag,
        frames
    ));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("signal.wav");
    write_signal_wav(&path, frames);
    path
}

fn source(path: &std::path::Path) -> TrackSource {
    TrackSource {
        source: path.display().to_string(),
        title: "karaoke".into(),
        artist: String::new(),
        start_seconds: 0.0,
        plan: TransitionPlan::default(),
        headers: std::collections::HashMap::new(),
        claimed_kbps: 0,
        loudness_db: None,
        duration_seconds: 0.0,
    }
}

/// A voice at the source rate with every other stage neutral, so the only
/// thing that can change the samples is the karaoke cut.
fn open_voice(path: &std::path::Path) -> Voice {
    Voice::open(&source(path), false, 0.0, RATE, 1.0, 0.0, false, false).unwrap()
}

/// The raw decoded samples, for bit-exact comparison.
fn decode_all(path: &std::path::Path) -> Vec<f32> {
    let kind = crate::decode::SourceKind::parse(&path.display().to_string());
    let mut decoder =
        crate::decode::SymphoniaDecoder::open(&kind, &std::collections::HashMap::new()).unwrap();
    let mut all = Vec::new();
    loop {
        let chunk = decoder.read_stereo(8192).unwrap();
        if chunk.is_empty() {
            break;
        }
        all.extend_from_slice(&chunk);
    }
    all
}

fn pull_all(voice: &mut Voice) -> Vec<f32> {
    let mut out = Vec::new();
    loop {
        let chunk = voice.pull(8192, RATE);
        if chunk.is_empty() {
            break;
        }
        out.extend_from_slice(&chunk);
    }
    out
}

/// Every bin below ~750 Hz belongs to drums, everything above to vocals.
struct LowDrumsHighVocals;

impl ShareSource for LowDrumsHighVocals {
    fn shares_at(&self, _: i64, _: u32, _: usize, into: &mut [f32]) -> bool {
        into.fill(0.0);
        for k in 0..BINS {
            into[if k < 70 { DRUMS } else { VOCALS } * BINS + k] = 1.0;
        }
        true
    }
}

/// Records the centre sample each frame is asked about (channel 0) and
/// answers with no shares.
struct Recorder {
    centres: Mutex<Vec<i64>>,
}

impl ShareSource for Recorder {
    fn shares_at(&self, centre: i64, _: u32, channel: usize, _: &mut [f32]) -> bool {
        if channel == 0 {
            self.centres.lock().unwrap().push(centre);
        }
        false
    }
}

fn rms(values: &[f32]) -> f64 {
    let sum: f64 = values.iter().map(|v| *v as f64 * *v as f64).sum();
    (sum / values.len().max(1) as f64).sqrt()
}

/// Magnitude of one bin of a 4096-point Hann-windowed FFT of `samples`.
fn bin_magnitude(samples: &[f32], bin: usize) -> f64 {
    let mut re = vec![0.0f32; FFT];
    let mut im = vec![0.0f32; FFT];
    for t in 0..FFT {
        let w = 0.5 - 0.5 * (2.0 * std::f64::consts::PI * t as f64 / FFT as f64).cos();
        re[t] = samples[t] * w as f32;
    }
    crate::karaoke::fft::transform(&mut re, &mut im, false);
    ((re[bin] as f64).powi(2) + (im[bin] as f64).powi(2)).sqrt()
}

#[test]
fn off_is_bit_identical() {
    let path = fixture("a", RATE as usize * 3);
    let raw = decode_all(&path);
    let mut voice = open_voice(&path);
    let out = pull_all(&mut voice);
    assert_eq!(out.len(), raw.len(), "off changed the length");
    assert!(
        out.iter()
            .zip(raw.iter())
            .all(|(a, b)| a.to_bits() == b.to_bits()),
        "off was not bit-identical"
    );
}

#[test]
fn all_levels_one_is_the_input_bit_for_bit_with_no_silence_added() {
    let path = fixture("b", RATE as usize * 3);
    let raw = decode_all(&path);
    let frames = raw.len() / 2;
    let mut voice = open_voice(&path);
    voice.set_karaoke(true, [1.0; STEMS], Some(std::sync::Arc::new(LowDrumsHighVocals)));
    let out = pull_all(&mut voice);
    assert_eq!(out.len() / 2, frames, "a gapless album would gain a gap here");
    assert!(
        out.iter().zip(&raw).all(|(a, b)| a.to_bits() == b.to_bits()),
        "not the input"
    );
}

#[test]
fn a_stem_at_zero_removes_exactly_its_share() {
    let path = fixture("c", RATE as usize * 3);
    let raw = decode_all(&path);
    let mut voice = open_voice(&path);
    // Drums out, everything else as recorded.
    let mut levels = [1.0f32; STEMS];
    levels[DRUMS] = 0.0;
    voice.set_karaoke(true, levels, Some(std::sync::Arc::new(LowDrumsHighVocals)));
    let out = pull_all(&mut voice);
    // Settled region, aligned to the input: skip the first resynthesis
    // frames.
    let from = LATENCY * 3;
    let window_out = &out[from * 2..(from + FFT) * 2];
    let window_raw = &raw[from * 2..(from + FFT) * 2];
    let low_bin = (220.0 * FFT as f64 / RATE as f64).round() as usize;
    let high_bin = (3000.0 * FFT as f64 / RATE as f64).round() as usize;
    let out_low: f64 = (0..2)
        .map(|c| bin_magnitude(&window_out[c..].iter().step_by(2).copied().collect::<Vec<_>>(), low_bin))
        .sum();
    let raw_low: f64 = (0..2)
        .map(|c| bin_magnitude(&window_raw[c..].iter().step_by(2).copied().collect::<Vec<_>>(), low_bin))
        .sum();
    let out_high: f64 = (0..2)
        .map(|c| bin_magnitude(&window_out[c..].iter().step_by(2).copied().collect::<Vec<_>>(), high_bin))
        .sum();
    let raw_high: f64 = (0..2)
        .map(|c| bin_magnitude(&window_raw[c..].iter().step_by(2).copied().collect::<Vec<_>>(), high_bin))
        .sum();
    assert!(
        out_low < raw_low * 0.05,
        "drums bin not removed: out {out_low} vs raw {raw_low}"
    );
    assert!(
        (out_high - raw_high).abs() < raw_high * 0.25,
        "vocals bin damaged: out {out_high} vs raw {raw_high}"
    );
}

#[test]
fn a_seek_lands_on_the_right_shares() {
    let path = fixture("d", RATE as usize * 4);
    let recorder = std::sync::Arc::new(Recorder {
        centres: Mutex::new(Vec::new()),
    });
    let mut voice = open_voice(&path);
    let mut levels = [1.0f32; STEMS];
    levels[VOCALS] = 0.5; // not all 1, so the cut asks for shares
    voice.set_karaoke(true, levels, Some(recorder.clone()));
    let _ = voice.pull(8192, RATE);
    // The Seek command: seek, then reset_processing re-addresses the cut.
    voice.decoder.seek_seconds(2.0).unwrap();
    let landed = voice.decoder.position_seconds();
    voice.reset_processing();
    recorder.centres.lock().unwrap().clear();
    let _ = voice.pull(8192, RATE);
    let centres = recorder.centres.lock().unwrap().clone();
    assert!(!centres.is_empty(), "no shares asked after the seek");
    let start = (landed * RATE as f64).round() as i64;
    // The first frame after a reset is centred one hop in, half a window
    // back: start + HOP - FFT/2.
    assert_eq!(centres[0], start + HOP as i64 - (FFT / 2) as i64);
    for pair in centres.windows(2) {
        assert_eq!(pair[1] - pair[0], HOP as i64, "centres not on the hop grid");
    }
}

#[test]
fn speed_one_and_a_half_still_lines_up() {
    let path = fixture("e", RATE as usize * 3);
    let raw = decode_all(&path);
    let frames = raw.len() / 2;
    let recorder = std::sync::Arc::new(Recorder {
        centres: Mutex::new(Vec::new()),
    });
    let mut voice = open_voice(&path);
    voice.set_playback_speed(1.5, RATE);
    let mut levels = [1.0f32; STEMS];
    levels[VOCALS] = 0.5;
    voice.set_karaoke(true, levels, Some(recorder.clone()));
    let _ = pull_all(&mut voice);
    let centres = recorder.centres.lock().unwrap().clone();
    assert!(!centres.is_empty(), "no shares asked");
    // The cut runs on the source audio before the stretch, so the centres
    // advance by whole hops on the track's own sample grid whatever the
    // speed: the first askable centre is 0 (frame 2), then every HOP.
    assert_eq!(centres[0], 0, "first centre {}", centres[0]);
    for pair in centres.windows(2) {
        assert_eq!(pair[1] - pair[0], HOP as i64, "centres not on the hop grid");
    }
    // And they cover the whole track, so the stretch did not skip source
    // audio the shares are addressed by.
    let last = *centres.last().unwrap();
    assert!(
        last > frames as i64 - 4 * HOP as i64,
        "last centre {last} did not reach the end of {frames} frames"
    );
}

#[test]
fn total_length_is_preserved_at_the_end_of_a_track() {
    let path = fixture("f", RATE as usize * 2 + 12345); // not a whole number of hops
    let raw = decode_all(&path);
    let frames = raw.len() / 2;
    let mut off_voice = open_voice(&path);
    let off = pull_all(&mut off_voice);
    assert_eq!(off.len() / 2, frames);

    let mut voice = open_voice(&path);
    let mut levels = [1.0f32; STEMS];
    levels[VOCALS] = 0.2; // a real cut, so the flush runs under cut conditions
    voice.set_karaoke(true, levels, Some(std::sync::Arc::new(LowDrumsHighVocals)));
    let out = pull_all(&mut voice);
    assert_eq!(out.len() / 2, frames);
    let tail = &out[(frames - LATENCY) * 2..];
    assert!(
        rms(tail) > 1e-4,
        "the last {} frames were lost or silenced",
        LATENCY
    );
}


/// A mono WAV: Karaoke must leave it untouched — there is no centre to find.
fn write_mono_wav(path: &std::path::Path, frames: usize) {
    let data_len = frames * 2;
    let mut bytes = Vec::new();
    bytes.extend_from_slice(b"RIFF");
    bytes.extend_from_slice(&(36 + data_len as u32).to_le_bytes());
    bytes.extend_from_slice(b"WAVE");
    bytes.extend_from_slice(b"fmt ");
    bytes.extend_from_slice(&16u32.to_le_bytes());
    bytes.extend_from_slice(&1u16.to_le_bytes());
    bytes.extend_from_slice(&1u16.to_le_bytes());
    bytes.extend_from_slice(&RATE.to_le_bytes());
    bytes.extend_from_slice(&(RATE * 2).to_le_bytes());
    bytes.extend_from_slice(&2u16.to_le_bytes());
    bytes.extend_from_slice(&16u16.to_le_bytes());
    bytes.extend_from_slice(b"data");
    bytes.extend_from_slice(&(data_len as u32).to_le_bytes());
    for i in 0..frames {
        let t = i as f64 / RATE as f64;
        let value = (0.5 * (2.0 * std::f64::consts::PI * 440.0 * t).sin() * i16::MAX as f64) as i16;
        bytes.extend_from_slice(&value.to_le_bytes());
    }
    std::fs::write(path, bytes).unwrap();
}

#[test]
fn mono_is_left_untouched() {
    let dir = std::env::temp_dir().join(format!("bitchord-karaoke-test-{}-mono", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("mono.wav");
    write_mono_wav(&path, RATE as usize * 2);
    let raw = decode_all(&path);
    let mut voice = open_voice(&path);
    assert_eq!(voice.info.channels, 1);
    voice.set_karaoke(true, [0.0; STEMS], Some(std::sync::Arc::new(LowDrumsHighVocals)));
    assert!(voice.karaoke.is_none(), "a mono voice must not get a cut");
    let out = pull_all(&mut voice);
    assert_eq!(out.len(), raw.len());
    assert!(
        out.iter().zip(raw.iter()).all(|(a, b)| a.to_bits() == b.to_bits()),
        "mono was not bit-identical"
    );
}

fn pull_frames(voice: &mut Voice, frames: usize) -> Vec<f32> {
    let mut out = Vec::new();
    while out.len() < frames * 2 {
        let chunk = voice.pull(512, RATE);
        assert!(!chunk.is_empty());
        out.extend_from_slice(&chunk);
    }
    out
}

#[test]
fn switching_on_and_off_mid_song_loses_and_repeats_nothing() {
    let path = fixture("toggle", RATE as usize * 6);
    let raw = decode_all(&path);
    let shares = || Some(std::sync::Arc::new(LowDrumsHighVocals) as std::sync::Arc<dyn ShareSource>);
    let mut voice = open_voice(&path);
    let mut out = pull_frames(&mut voice, 40_000);
    voice.set_karaoke(true, [1.0; STEMS], shares());
    out.extend(pull_frames(&mut voice, 40_000));
    let at = out.len() / 2 + voice.pending_dev[voice.pending_dev_cursor..].len() / 2;
    assert!(
        (voice.position_seconds() - at as f64 / RATE as f64).abs() < 0.03,
        "playhead {} but {} was heard",
        voice.position_seconds(),
        at as f64 / RATE as f64
    );
    voice.set_karaoke(false, [1.0; STEMS], None);
    out.extend(pull_frames(&mut voice, 40_000));
    assert!(voice.karaoke.is_none());
    // Off and on again before the held audio has gone out.
    voice.set_karaoke(true, [1.0; STEMS], shares());
    out.extend(pull_frames(&mut voice, 10_000));
    voice.set_karaoke(false, [1.0; STEMS], None);
    voice.set_karaoke(true, [1.0; STEMS], shares());
    out.extend(pull_all(&mut voice));
    assert_eq!(out.len(), raw.len());
    let wrong = out.iter().zip(&raw).position(|(a, b)| a.to_bits() != b.to_bits());
    assert_eq!(wrong, None, "first difference at this sample");
}

#[test]
fn a_skipped_part_sounds_the_same_with_karaoke_as_without() {
    let path = fixture("skip", RATE as usize * 6);
    let run = |karaoke: bool| {
        let mut voice = open_voice(&path);
        voice.regions.excluded = vec![crate::playback_regions::PlaybackInterval {
            start_seconds: 2.0,
            end_seconds: 3.0,
        }];
        voice.skipped_regions = vec![false];
        if karaoke {
            voice.set_karaoke(true, [1.0; STEMS], Some(std::sync::Arc::new(LowDrumsHighVocals)));
        }
        pull_all(&mut voice)
    };
    let (plain, cut) = (run(false), run(true));
    assert!(plain.len() / 2 < RATE as usize * 6 - RATE as usize / 2, "nothing was skipped");
    assert_eq!(cut.len(), plain.len());
    let wrong = cut.iter().zip(&plain).position(|(a, b)| a.to_bits() != b.to_bits());
    assert_eq!(wrong, None, "first difference at this sample");
}

#[test]
fn a_caller_that_resets_before_it_seeks_still_gets_the_right_shares() {
    let path = fixture("late", RATE as usize * 4);
    let recorder = std::sync::Arc::new(Recorder { centres: Mutex::new(Vec::new()) });
    let mut voice = open_voice(&path);
    voice.set_karaoke(true, [0.5; STEMS], Some(recorder.clone()));
    let _ = voice.pull(8192, RATE);
    // The order update_armed_transition uses.
    voice.reset_processing();
    voice.decoder.seek_seconds(2.0).unwrap();
    let landed = (voice.decoder.position_seconds() * RATE as f64).round() as i64;
    recorder.centres.lock().unwrap().clear();
    let _ = voice.pull(8192, RATE);
    assert_eq!(recorder.centres.lock().unwrap()[0], landed + HOP as i64 - (FFT / 2) as i64);
}

#[test]
fn stems_follow_the_song_while_every_slider_is_at_full() {
    let path = fixture("follow", RATE as usize * 40);
    let asked = std::sync::Arc::new(Mutex::new(Vec::new()));
    let log = asked.clone();
    let masks = std::sync::Arc::new(crate::karaoke::TrackMasks::new(move |index| {
        log.lock().unwrap().push(index);
        crate::karaoke::TrackResult::NotYet
    }));
    let mut voice = open_voice(&path);
    voice.set_karaoke(true, [1.0; STEMS], Some(masks.clone()));
    let _ = pull_frames(&mut voice, RATE as usize * 30);
    masks.step();
    assert_eq!(asked.lock().unwrap().last(), Some(&4), "still preparing the start of the song");
}
