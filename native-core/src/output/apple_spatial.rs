//! Apple's spatialization-capable renderer, fed from the mixer's ring.
//!
//! Spatial Bluetooth output starts late and needs a long queue, so this one
//! keeps `QUEUE` ahead and is topped up by a worker that sleeps in between.
//! What it holds is reported to the heard clock, and volume is applied by the
//! renderer as it plays, so neither trails behind that queue.

use super::{render_f32, BailRamp, OutputControl};
use crate::records::EngineError;
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// Bluetooth can start almost 200 ms behind the first sample; this leaves room
/// for that and the renderer's own queue.
const QUEUE: f64 = 0.36;
/// Below this the renderer is given what there is, rather than waited on.
const LOW: f64 = 0.06;
/// Mixed audio to gather before a start, as the device callback does.
const PRIME: Duration = Duration::from_millis(150);
const TOP_UP: Duration = Duration::from_millis(20);
const RESTING: Duration = Duration::from_millis(100);

extern "C" {
    fn bch_spatial_create(rate: i32) -> *mut c_void;
    fn bch_spatial_state(handle: *mut c_void, lead: *mut f64, clock: *mut f64) -> i32;
    fn bch_spatial_run(handle: *mut c_void, running: bool);
    fn bch_spatial_volume(handle: *mut c_void, volume: f32);
    fn bch_spatial_flush(handle: *mut c_void);
    fn bch_spatial_enqueue(handle: *mut c_void, samples: *const f32, frames: i32) -> bool;
    fn bch_spatial_destroy(handle: *mut c_void);
}

// The handle is created, used, and destroyed exclusively on the output worker.
struct Renderer(*mut c_void);
impl Drop for Renderer {
    fn drop(&mut self) {
        unsafe { bch_spatial_destroy(self.0) };
    }
}

impl Renderer {
    /// Seconds queued, the renderer's clock, and whether it takes more. `None`
    /// once it has failed.
    fn state(&self) -> Option<(f64, f64, bool)> {
        let (mut lead, mut clock) = (0.0, 0.0);
        match unsafe { bch_spatial_state(self.0, &mut lead, &mut clock) } {
            0 => Some((lead, clock, false)),
            1 => Some((lead, clock, true)),
            _ => None,
        }
    }

    fn run(&self, running: bool) {
        unsafe { bch_spatial_run(self.0, running) };
    }

    fn volume(&self, volume: f32) {
        unsafe { bch_spatial_volume(self.0, volume) };
    }

    /// Drops the queue, fading first if it is sounding.
    fn flush(&self, volume: f32, sounding: bool) {
        if sounding {
            for step in [0.6, 0.3, 0.1, 0.0] {
                self.volume(volume * step);
                thread::sleep(Duration::from_millis(8));
            }
        }
        unsafe { bch_spatial_flush(self.0) };
        self.volume(volume);
    }

    fn enqueue(&self, samples: &[f32]) -> bool {
        unsafe { bch_spatial_enqueue(self.0, samples.as_ptr(), (samples.len() / 2) as i32) }
    }
}

pub(crate) struct SpatialStream {
    running: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl SpatialStream {
    pub(super) fn open(
        rate: u32,
        mut consumer: rtrb::Consumer<f32>,
        control: OutputControl,
    ) -> Result<Self, EngineError> {
        let running = Arc::new(AtomicBool::new(false));
        let stop = Arc::new(AtomicBool::new(false));
        let worker_running = running.clone();
        let worker_stop = stop.clone();
        let (initialized, initialization) = std::sync::mpsc::sync_channel(0);
        let worker = thread::Builder::new()
            .name("native-core-apple-spatial".into())
            .spawn(move || {
                let handle = unsafe { bch_spatial_create(rate as i32) };
                if handle.is_null() {
                    let _ = initialized.send(false);
                    return;
                }
                let renderer = Renderer(handle);
                if initialized.send(true).is_err() {
                    return;
                }

                crate::qos::raise_current_thread();
                feed(&renderer, rate, &mut consumer, &control, &worker_running, &worker_stop);
                if !worker_stop.load(Ordering::Acquire) && !control.shutdown.load(Ordering::Acquire)
                {
                    log::warn!(
                        "Apple Spatial Audio renderer failed; returning to CoreAudio output"
                    );
                    control.spatial_failed.store(true, Ordering::Release);
                    control.request_rebuild(true);
                }
            })
            .map_err(|error| EngineError::StreamInit(error.to_string()))?;
        if initialization.recv() != Ok(true) {
            let _ = worker.join();
            return Err(EngineError::StreamInit(
                "Apple Spatial Audio initialization failed".into(),
            ));
        }
        Ok(Self {
            running,
            stop,
            worker: Some(worker),
        })
    }

    pub(super) fn play(&self) {
        self.running.store(true, Ordering::Release);
        if let Some(worker) = &self.worker {
            worker.thread().unpark();
        }
    }
}

impl SpatialStream {
    pub(super) fn wake(&self) {
        if let Some(worker) = &self.worker {
            worker.thread().unpark();
        }
    }
}

/// Keeps the renderer supplied until told to stop, or until it fails.
fn feed(
    renderer: &Renderer,
    rate: u32,
    consumer: &mut rtrb::Consumer<f32>,
    control: &OutputControl,
    running: &AtomicBool,
    stop: &AtomicBool,
) {
    let frames = (rate / 50).max(1) as usize;
    let chunk = frames as f64 / rate.max(1) as f64;
    let mut samples = vec![0.0; frames * 2];
    let mut ring = Ring::new(rate);
    let heard = &control.mix_cell.heard;
    let holds = |lead: f64, moving: bool| {
        heard.holds(Instant::now(), Duration::from_secs_f64(lead.max(0.0)), moving)
    };
    let mut volume = f32::NAN;
    let mut last_clock = 0.0;
    let mut primed = false;
    let mut priming: Option<Instant> = None;
    let mut idle_since: Option<Instant> = None;
    while !stop.load(Ordering::Acquire) {
        if !running.load(Ordering::Acquire) {
            thread::park_timeout(TOP_UP);
            continue;
        }
        let wanted = f32::from_bits(control.volume_bits.load(Ordering::Relaxed)).clamp(0.0, 1.0);
        if wanted != volume {
            volume = wanted;
            renderer.volume(volume);
        }
        let Some((mut lead, clock, mut ready)) = renderer.state() else { return };
        let moving = clock > last_clock;
        last_clock = clock;

        // Another output is being put in place, and the ring with it.
        if control.output_holds.load(Ordering::Acquire) > 0 {
            renderer.run(false);
            holds(lead, false);
            thread::park_timeout(Duration::from_millis(5));
            continue;
        }
        let paused = control.output_paused.load(Ordering::Acquire);
        let flush = control.flush_ring.load(Ordering::Acquire);
        let bail = control.bail_flush.load(Ordering::Acquire);
        if flush || bail {
            // A cut after the ring ran dry is a song that ended by itself: let
            // its last moments play out ahead of the next one.
            let ended = !flush && !paused && control.buffered.load(Ordering::Relaxed) == 0;
            if !ended {
                renderer.flush(volume, moving && lead > 0.0);
                lead = 0.0;
                primed = false;
                priming = None;
            }
            // Never the ring's own ramp-out: that audio is a queue's length
            // later than what was just heard. This drains it instead.
            ring.drain.store(true, Ordering::Release);
            ring.render(consumer, control, &mut []);
            control.flush_ring.store(false, Ordering::Release);
            control.bail_flush.store(false, Ordering::Release);
            holds(lead, moving && lead > 0.0);
        }
        if paused {
            renderer.run(false);
            holds(lead, false);
            control.output_peak.store(0.0f32.to_bits(), Ordering::Relaxed);
            thread::park_timeout(RESTING);
            continue;
        }

        let queued = control.buffered.load(Ordering::Relaxed);
        if queued == 0 && lead <= 0.0 {
            // Nothing to play: stop the clock where it is.
            renderer.run(false);
            holds(0.0, false);
            control.output_peak.store(0.0f32.to_bits(), Ordering::Relaxed);
            primed = false;
            priming = None;
            let since = *idle_since.get_or_insert_with(Instant::now);
            thread::park_timeout(if since.elapsed() > Duration::from_secs(2) { RESTING } else { TOP_UP });
            continue;
        }
        idle_since = None;
        if !primed && queued > 0 {
            let since = *priming.get_or_insert_with(Instant::now);
            if queued < rate as u64 * PRIME.as_millis() as u64 / 1000 && since.elapsed() < PRIME {
                thread::park_timeout(Duration::from_millis(5));
                continue;
            }
            primed = true;
        }

        while primed && ready && lead < QUEUE {
            let available = control.buffered.load(Ordering::Relaxed);
            if available == 0 || (available < frames as u64 && lead > LOW) {
                break;
            }
            if control.flush_ring.load(Ordering::Acquire) || control.bail_flush.load(Ordering::Acquire) {
                break;
            }
            // Counted before it leaves the ring, so a reader never finds it in
            // neither place and runs ahead.
            holds(lead + chunk, moving);
            ring.render(consumer, control, &mut samples);
            let peak = f32::from_bits(control.output_peak.load(Ordering::Relaxed));
            control.output_peak.store((peak * volume).to_bits(), Ordering::Relaxed);
            if !renderer.enqueue(&samples) {
                return;
            }
            match renderer.state() {
                Some((now, _, more)) => (lead, ready) = (now, more),
                None => return,
            }
        }
        holds(lead, moving);
        renderer.run(lead > 0.0);
        thread::park_timeout(TOP_UP);
    }
}

/// The shared render, with the switches it would otherwise obey itself held
/// here: a pause or a cut must reach the renderer's queue too, so only `feed`
/// acts on them. Volume is the renderer's.
struct Ring {
    unity: Arc<AtomicU32>,
    drain: Arc<AtomicBool>,
    never: Arc<AtomicBool>,
    ramp: BailRamp,
    rate: u32,
}

impl Ring {
    fn new(rate: u32) -> Self {
        Self {
            unity: Arc::new(AtomicU32::new(1.0f32.to_bits())),
            drain: Arc::new(AtomicBool::new(false)),
            never: Arc::new(AtomicBool::new(false)),
            ramp: BailRamp { app_gain: 1.0, recovery_gain: 1.0, ..BailRamp::default() },
            rate,
        }
    }

    fn render(&mut self, consumer: &mut rtrb::Consumer<f32>, control: &OutputControl, samples: &mut [f32]) {
        render_f32(
            consumer,
            &self.unity,
            &control.buffered,
            &control.callback_underruns,
            &control.output_peak,
            &self.drain,
            &self.never,
            &self.never,
            &mut self.ramp,
            self.rate,
            2,
            samples,
        );
    }
}

impl Drop for SpatialStream {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(worker) = self.worker.take() {
            worker.thread().unpark();
            // Finish flushing the outgoing renderer before the replacement plays.
            let _ = worker.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use crate::records::LoadRequest;
    use crate::PlayerEngine;
    use std::time::{Duration, Instant};

    fn song(name: &str, seconds: u32) -> LoadRequest {
        const RATE: u32 = 44_100;
        let path = std::env::temp_dir().join(name);
        let bytes = seconds * RATE * 4;
        let mut wav = Vec::with_capacity(44 + bytes as usize);
        wav.extend(b"RIFF");
        wav.extend((36 + bytes).to_le_bytes());
        wav.extend(b"WAVEfmt ");
        wav.extend(16u32.to_le_bytes());
        wav.extend([1u16, 2].map(u16::to_le_bytes).concat());
        wav.extend([RATE, RATE * 4].map(u32::to_le_bytes).concat());
        wav.extend([4u16, 16].map(u16::to_le_bytes).concat());
        wav.extend(b"data");
        wav.extend(bytes.to_le_bytes());
        for frame in 0..seconds * RATE {
            let value = ((frame as f32 * 0.05).sin() * 8_000.0) as i16;
            wav.extend([value, value].map(i16::to_le_bytes).concat());
        }
        std::fs::write(&path, wav).unwrap();
        LoadRequest {
            source: path.display().to_string(),
            title: name.into(),
            artist: String::new(),
            start_seconds: 0.0,
            plan: None,
            headers: None,
            claimed_kbps: None,
            loudness_db: None,
            duration_seconds: None,
        }
    }

    /// The song must run at the speed of the wall clock, and nowhere else.
    fn runs_true(engine: &PlayerEngine, what: &str) {
        let (at, from) = (Instant::now(), engine.heard_position_seconds());
        std::thread::sleep(Duration::from_millis(1_500));
        let drift = engine.heard_position_seconds() - from - at.elapsed().as_secs_f64();
        println!("{what}: from {from:.3}, drift {:.1} ms", drift * 1000.0);
        assert!(drift.abs() < 0.03, "{what}: drifted {drift}");
    }

    #[test]
    #[ignore = "plays, at zero volume, through this Mac's own output"]
    fn the_real_renderer_keeps_the_heard_clock_true() {
        let _ = env_logger::try_init();
        let engine = PlayerEngine::new();
        engine.set_volume(0.0);
        engine.set_apple_spatial_audio(true);
        engine.start(None, None).unwrap();
        assert_eq!(engine.output_health().output_rebuilds, 0, "the output was opened twice");
        engine.load_track(song("bitchord-spatial-a.wav", 30)).unwrap();
        engine.play().unwrap();
        let started = Instant::now();
        while engine.heard_position_seconds() <= 0.0 {
            assert!(started.elapsed() < Duration::from_secs(3), "never started");
            std::thread::sleep(Duration::from_millis(1));
        }
        println!("first sound after {:?}", started.elapsed());
        std::thread::sleep(Duration::from_millis(500));
        runs_true(&engine, "playing");
        println!("mixer is ahead by {:.0} ms", (engine.position_seconds() - engine.heard_position_seconds()) * 1000.0);

        engine.pause().unwrap();
        std::thread::sleep(Duration::from_millis(60));
        let stopped = engine.heard_position_seconds();
        std::thread::sleep(Duration::from_millis(600));
        assert!((engine.heard_position_seconds() - stopped).abs() < 0.002, "ran on while paused");
        engine.play().unwrap();
        std::thread::sleep(Duration::from_millis(400));
        let resumed = engine.heard_position_seconds() - stopped;
        println!("400 ms after a resume it had moved {:.0} ms", resumed * 1000.0);
        assert!((0.2..0.45).contains(&resumed), "resume moved {resumed}");
        runs_true(&engine, "after a pause");

        engine.seek(12.0);
        std::thread::sleep(Duration::from_millis(900));
        assert!((12.2..12.95).contains(&engine.heard_position_seconds()), "seek at {}", engine.heard_position_seconds());
        runs_true(&engine, "after a seek");

        engine.load_track(song("bitchord-spatial-b.wav", 20)).unwrap();
        engine.play().unwrap();
        std::thread::sleep(Duration::from_millis(900));
        assert!((0.2..0.95).contains(&engine.heard_position_seconds()), "skip at {}", engine.heard_position_seconds());
        runs_true(&engine, "after a skip");

        // To the ordinary output and back, in the middle of a song.
        for enabled in [false, true] {
            engine.set_apple_spatial_audio(enabled);
            std::thread::sleep(Duration::from_millis(1_800));
            runs_true(&engine, if enabled { "switched on" } else { "switched off" });
        }
        let health = engine.output_health();
        println!("{health:?}");
        assert!(health.callback_underruns <= 4, "{health:?}");
    }
}
