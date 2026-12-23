//! Karaoke: real source separation into four stems (vocals, drums, bass,
//! other), each at its own level. Port of upstream Android's Karaoke
//! (`playback/karaoke/*`): an SCNet separator runs on one background thread
//! over a second decoder reading the same source the voice plays, and each
//! voice cuts its own decoded audio with the resulting per-bin stem shares
//! ([`cut::StemCut`]), addressed by the track's own sample position so seeks,
//! speed and pitch changes cannot misalign it.
//!
//! Threading rules, from upstream and the engine's own:
//! - the model and the decode run on ONE background thread ([`KaraokeHub`]);
//! - no lock the mixer thread needs is held across inference — the windows
//!   sit behind an RwLock taken only for map lookups and inserts;
//! - no allocation and no file IO happen on the mixer thread: the cut's
//!   buffers are pre-allocated and shares are copied into its scratch;
//! - inference honours `analyzer::models::paced` / `set_paced`, because iOS
//!   kills an app that averages too much CPU in the background;
//! - turning Karaoke off drops the shares and the model with its memory.

pub mod cut;
pub mod fft;
pub mod masks;
pub mod separator;

pub use cut::{StemCut, LATENCY};
pub use masks::{ShareSource, TrackMasks, TrackResult, Window, EDGE_SECONDS, MODEL_FPS, STEP_SECONDS};
pub use separator::{
    StemSeparator, Stems, BASS, BINS, CHANNELS, DRUMS, FFT, FRAMES, HOP, OTHER, PADDED_SAMPLES, RATE,
    SEGMENT_SAMPLES, SEGMENT_SECONDS, STEMS, VOCALS,
};

use crate::records::{KaraokeStatus, KaraokeStatusRec};
use masks::TrackMasks as Masks;
use separator::StemSeparator as Separator;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

/// What the inference thread reads to compute one window: the same source the
/// voice plays, with the headers playback uses.
#[derive(Clone)]
pub struct KaraokeTrack {
    pub source: String,
    pub headers: HashMap<String, String>,
    pub duration_seconds: f64,
}

struct TrackEntry {
    track: KaraokeTrack,
    masks: Arc<Masks>,
}

#[derive(Default)]
struct HubState {
    current: Option<TrackEntry>,
    next: Option<TrackEntry>,
}

struct ModelSlot {
    loaded_path: String,
    model: Option<Separator>,
}

/// The model path the host configured and the loaded graph. The path lock is
/// taken briefly per window; the slot lock is only ever held by the inference
/// thread (across a load or a run), and no other thread ever takes it — the
/// mixer thread must never wait on inference.
struct ModelCell {
    path: Mutex<String>,
    slot: Mutex<ModelSlot>,
}

impl ModelCell {
    fn clear(&self) {
        let mut slot = self.slot.lock().unwrap();
        slot.model = None;
        slot.loaded_path = String::new();
    }
}

/// The engine-wide karaoke state: which tracks are followed, whether the
/// feature is on, and the status the host reads.
pub struct KaraokeHub {
    state: Mutex<HubState>,
    model_cell: Arc<ModelCell>,
    generation: AtomicU64,
    stop_requested: AtomicBool,
    thread_running: AtomicBool,
    enabled: AtomicBool,
    failed: AtomicBool,
    awaiting_model: AtomicBool,
    model_loaded: AtomicBool,
    playing: AtomicBool,
    cutting: AtomicBool,
    /// The best of the timed windows' speeds, and how many were timed.
    speed_bits: AtomicU64,
    timed_windows: AtomicU32,
    /// The last window asked for is not downloaded yet.
    waiting: AtomicBool,
}

/// Full windows timed before a speed is reported. One window says too much
/// about whatever else the machine was doing while it ran.
const TIMED_WINDOWS: u32 = 3;
/// Times in a row a stream may fail to open before its track is given up on.
const STREAM_ATTEMPTS: u32 = 10;

static HUB: OnceLock<KaraokeHub> = OnceLock::new();

pub fn hub() -> &'static KaraokeHub {
    HUB.get_or_init(|| KaraokeHub {
        state: Mutex::new(HubState::default()),
        model_cell: Arc::new(ModelCell {
            path: Mutex::new(String::new()),
            slot: Mutex::new(ModelSlot {
                loaded_path: String::new(),
                model: None,
            }),
        }),
        generation: AtomicU64::new(0),
        stop_requested: AtomicBool::new(false),
        thread_running: AtomicBool::new(false),
        enabled: AtomicBool::new(false),
        failed: AtomicBool::new(false),
        awaiting_model: AtomicBool::new(false),
        model_loaded: AtomicBool::new(false),
        playing: AtomicBool::new(false),
        cutting: AtomicBool::new(false),
        speed_bits: AtomicU64::new(0),
        timed_windows: AtomicU32::new(0),
        waiting: AtomicBool::new(false),
    })
}

impl KaraokeHub {
    /// Configure the stems model path; empty unloads. The graph itself is
    /// loaded (and reloaded on change) on the inference thread, so this never
    /// blocks the caller on file IO.
    pub fn configure_model_path(&self, path: String) -> bool {
        *self.model_cell.path.lock().unwrap() = path.clone();
        self.generation.fetch_add(1, Ordering::SeqCst);
        if !path.is_empty() && self.enabled.load(Ordering::Relaxed) {
            self.ensure_thread();
        }
        !path.is_empty()
    }

    /// Karaoke on or off. Off drops every share and asks the inference thread
    /// to let the model go; on restarts the thread if it has exited.
    pub fn set_enabled(&self, enabled: bool) {
        self.enabled.store(enabled, Ordering::Relaxed);
        if enabled {
            self.stop_requested.store(false, Ordering::SeqCst);
            self.ensure_thread();
        } else {
            self.stop_requested.store(true, Ordering::SeqCst);
            self.generation.fetch_add(1, Ordering::SeqCst);
            {
                let mut state = self.state.lock().unwrap();
                state.current = None;
                state.next = None;
            }
            self.failed.store(false, Ordering::Relaxed);
            self.awaiting_model.store(false, Ordering::Relaxed);
            self.model_loaded.store(false, Ordering::Relaxed);
            self.cutting.store(false, Ordering::Relaxed);
            self.playing.store(false, Ordering::Relaxed);
            self.forget_speed();
        }
    }

    fn forget_speed(&self) {
        self.speed_bits.store(0, Ordering::Relaxed);
        self.timed_windows.store(0, Ordering::Relaxed);
    }

    /// The best speed seen, once enough windows have been timed; 0 before.
    fn speed(&self) -> f64 {
        if self.timed_windows.load(Ordering::Relaxed) < TIMED_WINDOWS {
            return 0.0;
        }
        f64::from_bits(self.speed_bits.load(Ordering::Relaxed))
    }

    fn time_window(&self, speed: f64) {
        let best = f64::from_bits(self.speed_bits.load(Ordering::Relaxed));
        self.speed_bits
            .store(best.max(speed).to_bits(), Ordering::Relaxed);
        self.timed_windows.fetch_add(1, Ordering::Relaxed);
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::Relaxed)
    }

    /// Whether the followed pair differs from these sources. Lets the mixer
    /// skip a follow (and its allocations) when nothing changed, without
    /// cloning anything to ask.
    pub fn follow_changed(&self, current: Option<&str>, next: Option<&str>) -> bool {
        let state = self.state.lock().unwrap();
        let cur = state.current.as_ref().map(|e| e.track.source.as_str());
        let nxt = state.next.as_ref().map(|e| e.track.source.as_str());
        cur != current || nxt != next
    }

    /// Point the inference thread at the playing track and the next one,
    /// current worked first; any other track's masks are let go. Existing
    /// entries are kept so a voice's share handle stays valid across follows.
    pub fn follow(&self, current: Option<KaraokeTrack>, next: Option<KaraokeTrack>) {
        if !self.enabled.load(Ordering::Relaxed) {
            return;
        }
        {
            let mut state = self.state.lock().unwrap();
            state.current = current.map(|track| self.entry(&state, track));
            state.next = next.map(|track| self.entry(&state, track));
        }
        self.ensure_thread();
    }

    fn entry(&self, state: &HubState, track: KaraokeTrack) -> TrackEntry {
        for existing in state.current.iter().chain(state.next.iter()) {
            if existing.track.source == track.source {
                return TrackEntry {
                    track,
                    masks: existing.masks.clone(),
                };
            }
        }
        let cell = self.model_cell.clone();
        let compute_track = track.clone();
        let mut refused = 0;
        let masks = Arc::new(Masks::new(move |index| {
            compute_window(&compute_track, index, &cell, &mut refused)
        }));
        TrackEntry { track, masks }
    }

    /// The masks for a source, for a voice to cut against.
    pub fn handle_for(&self, source: &str) -> Option<Arc<dyn ShareSource>> {
        let state = self.state.lock().unwrap();
        state
            .current
            .iter()
            .chain(state.next.iter())
            .find(|e| e.track.source == source)
            .map(|e| e.masks.clone() as Arc<dyn ShareSource>)
    }

    /// Published by the mixer: whether audio is playing and whether a voice is
    /// actually cutting it (false on a mono or bit-perfect output).
    pub fn set_playback(&self, playing: bool, cutting: bool) {
        self.playing.store(playing, Ordering::Relaxed);
        self.cutting.store(cutting, Ordering::Relaxed);
    }

    /// The status readout: off / preparing / singing / not on this output /
    /// failed, plus the measured speed (audio seconds per compute second),
    /// the best of the first few full windows, 0 until those are done.
    pub fn status(&self) -> KaraokeStatusRec {
        let speed = self.speed();
        if !self.enabled.load(Ordering::Relaxed) {
            return KaraokeStatusRec {
                status: KaraokeStatus::Off,
                speed: 0.0,
            };
        }
        if self.failed.load(Ordering::Relaxed) {
            return KaraokeStatusRec {
                status: KaraokeStatus::Failed,
                speed,
            };
        }
        {
            let state = self.state.lock().unwrap();
            if state.current.as_ref().is_some_and(|e| e.masks.failed()) {
                return KaraokeStatusRec {
                    status: KaraokeStatus::Failed,
                    speed,
                };
            }
        }
        if self.playing.load(Ordering::Relaxed) && !self.cutting.load(Ordering::Relaxed) {
            return KaraokeStatusRec {
                status: KaraokeStatus::NotOnThisOutput,
                speed,
            };
        }
        let model_ready = self.model_loaded.load(Ordering::Relaxed);
        let awaiting = self.awaiting_model.load(Ordering::Relaxed);
        let masks_ready = {
            let state = self.state.lock().unwrap();
            state.current.as_ref().is_some_and(|e| e.masks.ready())
        };
        let status = if !model_ready || awaiting || !masks_ready {
            KaraokeStatus::Preparing
        } else {
            KaraokeStatus::Singing
        };
        KaraokeStatusRec { status, speed }
    }

    fn ensure_thread(&self) {
        if self.thread_running.swap(true, Ordering::SeqCst) {
            return;
        }
        let spawned = std::thread::Builder::new()
            .name("native-core-karaoke".into())
            .spawn(move || hub().inference_main());
        if spawned.is_err() {
            self.thread_running.store(false, Ordering::SeqCst);
        }
    }

    /// The single inference thread: works the followed tracks' windows,
    /// current first, and lets the model go when stopped.
    fn inference_main(&'static self) {
        let mut generation = self.generation.load(Ordering::Relaxed);
        loop {
            if self.stop_requested.load(Ordering::Relaxed) {
                break;
            }
            let g = self.generation.load(Ordering::Relaxed);
            if g != generation {
                generation = g;
                // The model path changed (or karaoke was toggled): drop the
                // graph and the first-window speed measured with it.
                self.model_cell.clear();
                self.model_loaded.store(false, Ordering::Relaxed);
                self.failed.store(false, Ordering::Relaxed);
                self.forget_speed();
            }
            let works: Vec<Arc<Masks>> = {
                let state = self.state.lock().unwrap();
                state
                    .current
                    .iter()
                    .chain(state.next.iter())
                    .map(|e| e.masks.clone())
                    .collect()
            };
            if works.is_empty() {
                std::thread::sleep(Duration::from_millis(250));
                continue;
            }
            // One window at a time, the playing track's always first: a window
            // of the next track must not go ahead of the one about to be heard.
            self.waiting.store(false, Ordering::Relaxed);
            if !works.iter().any(|masks| masks.step()) {
                // Looking for a window that is still downloading decodes what
                // there is of it, so that is not asked four times a second.
                let waiting = self.waiting.load(Ordering::Relaxed);
                std::thread::sleep(Duration::from_millis(if waiting { 750 } else { 250 }));
            }
        }
        self.model_cell.clear();
        self.model_loaded.store(false, Ordering::Relaxed);
        self.thread_running.store(false, Ordering::SeqCst);
        // Switched on again while this was finishing: that call saw a thread
        // still running and left it to us.
        if self.enabled.load(Ordering::SeqCst) && !self.stop_requested.load(Ordering::SeqCst) {
            self.ensure_thread();
        }
    }
}

struct WindowDecode {
    pcm: Vec<f32>,
    real_start: f64,
    rate: u32,
}

/// Decode one model window from the same source the voice plays, reading only
/// what is on disk (a growing file or a stream ends at the bytes arrived).
fn decode_window(track: &KaraokeTrack, start: f64) -> Option<WindowDecode> {
    let kind = crate::decode::SourceKind::parse(&track.source);
    let mut decoder = crate::decode::SymphoniaDecoder::open_available(&kind, &track.headers).ok()?;
    if start > 0.0 {
        decoder.seek_seconds(start).ok()?;
    }
    let real_start = decoder.position_seconds();
    let rate = decoder.sample_rate();
    let end = start + SEGMENT_SECONDS;
    let want_frames = ((end - real_start).max(0.0) * rate as f64) as usize;
    let mut pcm: Vec<f32> = Vec::new();
    let mut read = 0usize;
    while read < want_frames {
        let chunk = decoder.read_stereo(4096).ok()?;
        if chunk.is_empty() {
            break;
        }
        read += chunk.len() / 2;
        pcm.extend_from_slice(&chunk);
    }
    Some(WindowDecode { pcm, real_start, rate })
}

/// Whether the source's bytes are all on disk: a plain local file, or a
/// growing download whose `.complete` marker has landed. A stream is never
/// complete from here — a short read waits rather than declares the end.
fn source_complete(source: &str) -> bool {
    match crate::decode::SourceKind::parse(source) {
        crate::decode::SourceKind::Path(path) => !crate::decode::growing_file::GrowingFile::is_growing(&path),
        crate::decode::SourceKind::Url(_) => false,
    }
}

/// One window of one track: decode, resample to the model rate, separate, and
/// turn the spectra into per-bin shares. Port of upstream `KaraokeMasks.window`.
fn compute_window(
    track: &KaraokeTrack,
    index: i32,
    model_cell: &Arc<ModelCell>,
    refused: &mut u32,
) -> TrackResult {
    let hub = hub();
    let is_stream = matches!(
        crate::decode::SourceKind::parse(&track.source),
        crate::decode::SourceKind::Url(_)
    );
    // A stream without a length is a live one: there is nothing ahead of the
    // playhead to prepare, and asking would connect to the station over and over.
    if is_stream && track.duration_seconds <= 0.0 {
        return TrackResult::Failed;
    }
    let not_yet = || {
        hub.waiting.store(true, Ordering::Relaxed);
        TrackResult::NotYet
    };
    let start = index as f64 * STEP_SECONDS;
    if track.duration_seconds > 0.0 && start >= track.duration_seconds {
        return TrackResult::PastEnd;
    }
    let path = model_cell.path.lock().unwrap().clone();
    if path.is_empty() {
        // The host has not installed the model yet; it downloads on demand.
        hub.awaiting_model.store(true, Ordering::Relaxed);
        return not_yet();
    }
    hub.awaiting_model.store(false, Ordering::Relaxed);
    let paced = crate::analyzer::models::is_paced();
    let began = Instant::now();
    let Some(decoded) = decode_window(track, start) else {
        return if source_complete(&track.source) {
            if index > 0 {
                TrackResult::PastEnd
            } else {
                TrackResult::Failed
            }
        } else {
            *refused += 1;
            if is_stream && *refused >= STREAM_ATTEMPTS {
                TrackResult::Failed
            } else {
                not_yet()
            }
        };
    };
    *refused = 0;
    let mut left: Vec<f32> = decoded.pcm.chunks_exact(2).map(|p| p[0]).collect();
    let mut right: Vec<f32> = decoded.pcm.chunks_exact(2).map(|p| p[1]).collect();
    if (decoded.rate as f64 - RATE).abs() > 1.0 {
        // The analyzer's resampler is centred (zero delay), so resampled
        // sample j still sits at track time real_start + j / RATE and the
        // shares line up with the cut sample for sample.
        left = crate::analyzer::resample(&left, decoded.rate as f64, RATE);
        right = crate::analyzer::resample(&right, decoded.rate as f64, RATE);
    }
    let end = start + SEGMENT_SECONDS;
    let clamped_end = if track.duration_seconds > 0.0 {
        end.min(track.duration_seconds)
    } else {
        end
    };
    let wanted = ((clamped_end - decoded.real_start).max(0.0) * RATE) as usize;
    let complete = source_complete(&track.source)
        || (track.duration_seconds > 0.0
            && decoded.real_start + left.len() as f64 / RATE >= track.duration_seconds - 0.25);
    // Short of what was asked for with more still to download: the rest isn't
    // on disk yet.
    if !complete && (left.len() as f64) < wanted as f64 * 0.98 {
        return not_yet();
    }
    let samples = left.len().min(SEGMENT_SAMPLES);
    if samples == 0 {
        return if index > 0 {
            TrackResult::PastEnd
        } else {
            TrackResult::Failed
        };
    }
    let preparing = began.elapsed();
    let separating;
    let separated = {
        let mut slot = model_cell.slot.lock().unwrap();
        if slot.loaded_path != path {
            slot.model = Separator::load(&path).ok();
            slot.loaded_path = path.clone();
            hub.model_loaded.store(slot.model.is_some(), Ordering::Relaxed);
        }
        // Every track asks again; a graph that did not load has not since.
        let Some(model) = slot.model.as_mut() else {
            hub.failed.store(true, Ordering::Relaxed);
            return TrackResult::Failed;
        };
        // Reading the graph in is a one-off, and no part of keeping up.
        separating = Instant::now();
        model.separate(&left[..samples], &right[..samples])
    };
    let Some((stems, _inference)) = separated else {
        return TrackResult::Failed;
    };
    // The first full windows decide whether this device can keep up: each
    // window takes the playhead STEP_SECONDS further and costs its decode as
    // well as the model. The host applies its own verdict to this speed.
    // Not in the background, where the work is slowed down on purpose.
    if samples as f64 >= SEGMENT_SAMPLES as f64 * 0.9
        && hub.timed_windows.load(Ordering::Relaxed) < TIMED_WINDOWS
        && !paced
        && !crate::analyzer::models::is_paced()
    {
        let elapsed = (preparing + separating.elapsed()).as_secs_f64();
        hub.time_window(STEP_SECONDS / elapsed.max(1e-3));
    }
    TrackResult::Ready(Window {
        start_seconds: decoded.real_start,
        stems,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cell(path: &str) -> Arc<ModelCell> {
        Arc::new(ModelCell {
            path: Mutex::new(path.to_string()),
            slot: Mutex::new(ModelSlot { loaded_path: String::new(), model: None }),
        })
    }

    fn track(source: String, duration_seconds: f64) -> KaraokeTrack {
        KaraokeTrack { source, headers: HashMap::new(), duration_seconds }
    }

    /// Eight seconds of 48 kHz stereo, so the window also has to be resampled.
    fn wav(name: &str) -> std::path::PathBuf {
        let path = std::env::temp_dir().join(format!("bitchord-karaoke-{}-{name}.wav", std::process::id()));
        let (rate, frames) = (48_000u32, 48_000u32 * 20);
        let mut b = Vec::new();
        b.extend_from_slice(b"RIFF");
        b.extend_from_slice(&(36 + frames * 4).to_le_bytes());
        b.extend_from_slice(b"WAVEfmt ");
        b.extend_from_slice(&16u32.to_le_bytes());
        b.extend_from_slice(&1u16.to_le_bytes());
        b.extend_from_slice(&2u16.to_le_bytes());
        b.extend_from_slice(&rate.to_le_bytes());
        b.extend_from_slice(&(rate * 4).to_le_bytes());
        b.extend_from_slice(&4u16.to_le_bytes());
        b.extend_from_slice(&16u16.to_le_bytes());
        b.extend_from_slice(b"data");
        b.extend_from_slice(&(frames * 4).to_le_bytes());
        for i in 0..frames {
            let t = i as f64 / rate as f64;
            // A low tone and a kick every half second.
            let beat = t % 0.5;
            let v = 0.3 * (t * 80.0 * std::f64::consts::TAU).sin()
                + 0.5 * (-beat * 40.0).exp() * (beat * 60.0 * std::f64::consts::TAU).sin();
            let s = ((v * 30_000.0) as i16).to_le_bytes();
            b.extend_from_slice(&s);
            b.extend_from_slice(&s);
        }
        std::fs::write(&path, b).unwrap();
        path
    }

    #[test]
    fn a_model_that_will_not_load_fails_every_track_and_panics_on_none() {
        let path = wav("bad-model");
        let cell = cell("/nonexistent/model.onnx");
        for _ in 0..2 {
            let track = track(path.display().to_string(), 20.0);
            assert!(matches!(compute_window(&track, 0, &cell, &mut 0), TrackResult::Failed));
        }
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn a_live_stream_is_never_connected_to() {
        // Port 9 refuses at once, which would read as "not yet", for ever.
        let live = track("http://127.0.0.1:9/live".into(), 0.0);
        assert!(matches!(compute_window(&live, 0, &cell("/x"), &mut 0), TrackResult::Failed));
        let song = track("http://127.0.0.1:9/song".into(), 200.0);
        let mut refused = 0;
        let mut tries = 0;
        while matches!(compute_window(&song, 0, &cell("/x"), &mut refused), TrackResult::NotYet) {
            tries += 1;
            assert!(tries < 50, "a dead address is asked for ever");
        }
    }

    #[test]
    fn a_speed_is_only_reported_from_the_best_of_several_windows() {
        let hub = hub();
        hub.forget_speed();
        hub.time_window(0.4);
        hub.time_window(3.0);
        assert_eq!(hub.speed(), 0.0);
        hub.time_window(0.9);
        assert_eq!(hub.speed(), 3.0);
        hub.forget_speed();
        assert_eq!(hub.speed(), 0.0);
    }

    /// The whole path the app takes, from a file to stems, with the real model:
    /// `BITCHORD_STEMS_MODEL=… cargo test --release -- --ignored whole_path`.
    #[test]
    #[ignore]
    fn whole_path_from_a_file_with_the_real_model() {
        let model = std::env::var("BITCHORD_STEMS_MODEL").expect("BITCHORD_STEMS_MODEL");
        let path = wav("whole");
        let source = path.display().to_string();
        let hub = hub();
        hub.set_enabled(true);
        hub.configure_model_path(model);
        hub.follow(Some(track(source.clone(), 20.0)), None);
        let shares = hub.handle_for(&source).expect("followed");
        let mut into = vec![0.0f32; STEMS * BINS];
        for second in [1i64, 9, 18] {
            let began = Instant::now();
            while !shares.shares_at(second * 48_000, 48_000, 0, &mut into) {
                assert!(began.elapsed() < Duration::from_secs(120), "no stems at {second}s");
                std::thread::sleep(Duration::from_millis(50));
            }
            let bin = (80.0 * FFT as f64 / 48_000.0).round() as usize;
            let low: Vec<f32> = (0..STEMS).map(|s| into[s * BINS + bin]).collect();
            eprintln!("{second}s after {:?}: drums/bass/other/vocals at 80 Hz {low:?}", began.elapsed());
            assert!(low[VOCALS] < 0.2 && low[BASS] + low[DRUMS] > 0.6, "{low:?}");
        }
        assert!(matches!(hub.status().status, KaraokeStatus::Singing));
        // Off and straight on again, as fast as a finger can.
        for _ in 0..20 {
            hub.set_enabled(false);
            hub.set_enabled(true);
        }
        hub.follow(Some(track(source.clone(), 20.0)), None);
        let shares = hub.handle_for(&source).unwrap();
        let began = Instant::now();
        while !shares.shares_at(48_000, 48_000, 0, &mut into) {
            assert!(began.elapsed() < Duration::from_secs(120), "dead after switching off and on");
            std::thread::sleep(Duration::from_millis(50));
        }
        hub.set_enabled(false);
        let _ = std::fs::remove_file(path);
    }
}
