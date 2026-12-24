//! The heard clock against a real mixer and the real device callback: a click
//! in the song must sound at the moment the clock says it does.

use super::*;
use crate::render::{render_f32, BailRamp};
use std::sync::atomic::AtomicU32;
use std::time::{Duration, Instant};

const RATE: u32 = 44_100;
const CLICK_EVERY: f64 = 0.6;
const DELAY: Duration = Duration::from_millis(60);
const BUFFER: usize = 512;

/// Silence with a short click every `CLICK_EVERY` seconds, or none at all.
fn click_wav(path: &std::path::Path, seconds: f64, clicks: bool) {
    test_wav(path, seconds as f32, 0.0);
    if !clicks {
        return;
    }
    let mut bytes = std::fs::read(path).unwrap();
    let mut at = CLICK_EVERY;
    while at < seconds - 0.1 {
        let start = (at * RATE as f64) as usize;
        for frame in start..start + 24 {
            let value = if (frame - start) % 4 < 2 { 16_000i16 } else { -16_000 };
            for channel in 0..2 {
                let offset = 44 + frame * 4 + channel * 2;
                bytes[offset..offset + 2].copy_from_slice(&value.to_le_bytes());
            }
        }
        at += CLICK_EVERY;
    }
    std::fs::write(path, bytes).unwrap();
}

fn song(path: &std::path::Path) -> TrackSource {
    TrackSource {
        source: path.display().to_string(),
        title: path.display().to_string(),
        artist: String::new(),
        start_seconds: 0.0,
        plan: TransitionPlan::default(),
        headers: std::collections::HashMap::new(),
        claimed_kbps: 0,
        loudness_db: None,
        duration_seconds: 0.0,
    }
}

struct Device {
    consumer: rtrb::Consumer<f32>,
    buffered: Arc<AtomicU64>,
    flush: Arc<AtomicBool>,
    bail: Arc<AtomicBool>,
    paused: Arc<AtomicBool>,
    volume: Arc<AtomicU32>,
    underruns: Arc<AtomicU64>,
    peak: Arc<AtomicU32>,
    ramp: BailRamp,
    cell: Arc<MixStateCell>,
    /// When each click will be heard.
    clicks: Vec<Instant>,
    /// How far the clock was from the nearest click as each one sounded.
    errors: Vec<f64>,
    next: Instant,
}

impl Device {
    fn heard(&self) -> f64 {
        self.cell.heard.read(self.buffered.load(Ordering::Relaxed))
    }

    fn run(&mut self, seconds: f64) {
        self.next = Instant::now();
        let end = Instant::now() + Duration::from_secs_f64(seconds);
        while Instant::now() < end {
            let now = Instant::now();
            let mut data = [0.0f32; BUFFER * 2];
            let taken = render_f32(
                &mut self.consumer,
                &self.volume,
                &self.buffered,
                &self.underruns,
                &self.peak,
                &self.flush,
                &self.bail,
                &self.paused,
                &mut self.ramp,
                RATE,
                2,
                &mut data,
            );
            if taken > 0 {
                self.cell.heard.took(now, DELAY, taken, RATE);
            }
            if let Some(at) = data.chunks_exact(2).position(|f| f[0].abs() > 0.004) {
                let when = now + DELAY + Duration::from_secs_f64(at as f64 / RATE as f64);
                if self.clicks.last().is_none_or(|last| when.duration_since(*last) > Duration::from_millis(100)) {
                    self.clicks.push(when);
                }
            }
            self.next += Duration::from_secs_f64(BUFFER as f64 / RATE as f64);
            while Instant::now() < self.next {
                let now = Instant::now();
                if self.clicks.first().is_some_and(|click| *click <= now) {
                    let since = now.duration_since(self.clicks.remove(0)).as_secs_f64();
                    let at = self.heard() - since;
                    self.errors.push(at - (at / CLICK_EVERY).round() * CLICK_EVERY);
                }
                std::thread::sleep(Duration::from_millis(1));
            }
        }
    }

    fn check(&mut self, what: &str, at_least: usize) {
        let errors = std::mem::take(&mut self.errors);
        assert!(errors.len() >= at_least, "{what}: only {} clicks", errors.len());
        // A test machine under load is late waking up, so the middle one.
        let mut sorted: Vec<f64> = errors.iter().map(|e| e.abs()).collect();
        sorted.sort_by(|a, b| a.partial_cmp(b).unwrap());
        assert!(sorted[sorted.len() / 2] < 0.015, "{what}: off by {errors:?}");
    }
}

#[test]
fn a_click_sounds_when_the_heard_clock_says() {
    let dir = std::env::temp_dir().join("bitchord-heard-clock");
    std::fs::create_dir_all(&dir).unwrap();
    let (a, b) = (dir.join("a.wav"), dir.join("b.wav"));
    click_wav(&a, 4.0, false);
    click_wav(&b, 30.0, true);

    let (tx, rx) = crossbeam_channel::unbounded::<Command>();
    let (producer, consumer) = rtrb::RingBuffer::<f32>::new(RATE as usize * 2);
    let shutdown = Arc::new(AtomicBool::new(false));
    let events = Arc::new(RecordedEvents::default());
    let mut device = Device {
        consumer,
        buffered: Arc::new(AtomicU64::new(0)),
        flush: Arc::new(AtomicBool::new(false)),
        bail: Arc::new(AtomicBool::new(false)),
        paused: Arc::new(AtomicBool::new(false)),
        volume: Arc::new(AtomicU32::new(1.0f32.to_bits())),
        underruns: Arc::new(AtomicU64::new(0)),
        peak: Arc::new(AtomicU32::new(0)),
        ramp: BailRamp { app_gain: 1.0, recovery_gain: 1.0, prebuffer: true, ..BailRamp::default() },
        cell: Arc::new(MixStateCell::new()),
        clicks: Vec::new(),
        errors: Vec::new(),
        next: Instant::now(),
    };
    let mixer = std::thread::spawn({
        let (buffered, events, shutdown) = (device.buffered.clone(), events.clone(), shutdown.clone());
        let (flush, bail, cell) = (device.flush.clone(), device.bail.clone(), device.cell.clone());
        move || {
            run_mixer(
                rx,
                producer,
                buffered,
                Arc::new(AtomicU64::new(0)),
                Arc::new(AtomicU64::new(0)),
                RATE,
                events,
                shutdown,
                flush,
                bail,
                Arc::new(Mutex::new(NerdSnapshot::default())),
                cell,
            )
        }
    });
    tx.send(Command::SetCrossfadeWindow(2.5)).unwrap();
    tx.send(Command::Load { request: song(&a), reply: crossbeam_channel::bounded(1).0 }).unwrap();
    tx.send(Command::QueueNext { request: song(&b) }).unwrap();

    // Through the start of the blend, where the queue is still the old song's.
    let limit = Instant::now() + Duration::from_secs(10);
    while events.handoffs.lock().unwrap().is_empty() && Instant::now() < limit {
        device.run(0.02);
    }
    assert!(device.heard() < 0.01, "the new song had not been heard at the handoff");
    device.run(2.2);
    device.check("in a mix", 2);
    device.run(2.5);
    device.check("after a mix", 2);

    // A pause: nothing moves until the first buffer is heard again.
    tx.send(Command::Pause).unwrap();
    device.paused.store(true, Ordering::Release);
    device.run(0.3);
    let stopped = device.heard();
    std::thread::sleep(Duration::from_millis(300));
    assert!((device.heard() - stopped).abs() < 0.001, "it ran on while paused");
    device.cell.heard.resume(device.buffered.load(Ordering::Relaxed));
    device.paused.store(false, Ordering::Release);
    tx.send(Command::Play).unwrap();
    device.run(0.03);
    assert!((device.heard() - stopped).abs() < 0.002, "it started before the sound did");
    device.errors.clear();
    device.run(2.5);
    device.check("after a resume", 2);

    tx.send(Command::Seek { seconds: 3.0 }).unwrap();
    device.run(0.3);
    device.clicks.clear();
    device.errors.clear();
    device.run(2.5);
    device.check("after a seek", 2);
    assert!((4.0..7.0).contains(&device.heard()), "at {}", device.heard());

    shutdown.store(true, Ordering::Relaxed);
    let _ = mixer.join();
}
