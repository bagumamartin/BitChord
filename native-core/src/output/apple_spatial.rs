use super::{render_f32, BailRamp, OutputControl};
use crate::records::EngineError;
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

extern "C" {
    fn bch_spatial_create(rate: i32) -> *mut c_void;
    fn bch_spatial_update_transport(handle: *mut c_void, paused: bool, flush: bool, idle: bool);
    fn bch_spatial_ready(handle: *mut c_void) -> i32;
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

                let frames = (rate / 100).max(1);
                let mut samples = vec![0.0; frames as usize * 2];
                let mut ramp = BailRamp {
                    app_gain: 1.0,
                    recovery_gain: 1.0,
                    last_frame: [0.0; 2],
                    primed: false,
                    prebuffer: true,
                    waited_frames: 0,
                    buffer: Vec::with_capacity((rate as usize * 120 / 1000) * 2),
                    cursor: 0,
                    total_frames: 0,
                };
                while !worker_stop.load(Ordering::Acquire) {
                    if !worker_running.load(Ordering::Acquire) {
                        thread::park_timeout(Duration::from_millis(3));
                        continue;
                    }
                    let held = control.output_holds.load(Ordering::Acquire) > 0;
                    let paused = control.output_paused.load(Ordering::Acquire);
                    let flush = control.flush_ring.load(Ordering::Acquire)
                        || control.bail_flush.load(Ordering::Acquire);
                    let idle = !flush
                        && ramp.cursor >= ramp.buffer.len()
                        && control.buffered.load(Ordering::Relaxed) == 0;
                    unsafe {
                        bch_spatial_update_transport(
                            renderer.0,
                            paused || held,
                            flush && !held,
                            idle,
                        )
                    };
                    if held || (paused && !flush) || idle {
                        if idle || paused {
                            control
                                .output_peak
                                .store(0.0f32.to_bits(), Ordering::Relaxed);
                        }
                        thread::sleep(Duration::from_millis(5));
                        continue;
                    }
                    let ready = unsafe { bch_spatial_ready(renderer.0) };
                    if ready == 0 {
                        thread::sleep(Duration::from_millis(3));
                        continue;
                    }
                    if ready < 0 {
                        break;
                    }
                    render_f32(
                        &mut consumer,
                        &control.volume_bits,
                        &control.buffered,
                        &control.callback_underruns,
                        &control.output_peak,
                        &control.flush_ring,
                        &control.bail_flush,
                        &control.output_paused,
                        &mut ramp,
                        rate,
                        2,
                        &mut samples,
                    );
                    if !paused
                        && !unsafe {
                            bch_spatial_enqueue(renderer.0, samples.as_ptr(), frames as i32)
                        }
                    {
                        break;
                    }
                }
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
