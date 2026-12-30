use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::cell::Cell;

use rten::Model;
use rten_tensor::prelude::*;
use sha2::{Digest, Sha256};

use super::BeatAccelerator;

static BEAT: Mutex<Slot> = Mutex::new(Slot::new("beat", BEAT_IDLE));
static VOCAL: Mutex<Slot> = Mutex::new(Slot::new("vocal", VOCAL_IDLE));

/// How long a graph stays loaded after its last pass. A track is analysed in
/// one burst and the next burst is a song away, so keeping hundreds of MB of
/// weights resident between tracks stacks on top of Core ML and playback RAM.
const BEAT_IDLE: std::time::Duration = std::time::Duration::from_secs(5);
const VOCAL_IDLE: std::time::Duration = std::time::Duration::from_secs(5);

/// One graph, loaded by the first pass that needs it and let go when idle.
struct Slot {
    name: &'static str,
    idle: std::time::Duration,
    path: String,
    model: Option<Model>,
    /// The file did not load; not tried again until it is configured anew.
    broken: bool,
    last_used: Option<std::time::Instant>,
    reaping: bool,
}

/// Loads a graph via `Model::load_mmap` when possible so `.rten` (and
/// external-weight ONNX) files stay clean, file-backed pages outside
/// `ri_phys_footprint`. Falls back to `Model::load_file`, and finally to
/// magic-byte buffer loading (`Model::load`) so `.prev` fallback graphs parked
/// during an automatic model update load cleanly regardless of extension.
///
/// Safety: model files in BitChord's model store are immutable once verified
/// and replaced atomically via rename, never truncated in place.
pub(crate) fn load_model_file(path: &str) -> Result<Model, rten::LoadError> {
    // SAFETY: BitChord verifies model files before exposing their paths and
    // replaces updates atomically rather than mutating mapped files in place.
    unsafe { Model::load_mmap(path) }
        .or_else(|_| Model::load_file(path))
        .or_else(|err| match std::fs::read(path) {
            Ok(bytes) => Model::load(bytes),
            Err(_) => Err(err),
        })
}

/// Ask Apple's `libmalloc` to return freed large allocations (e.g. temporary
/// `rten` inference buffers or a dropped model) to the OS immediately instead
/// of retaining them in magazine caches inside `ri_phys_footprint`.
pub(crate) fn reclaim_heap() {
    #[cfg(target_vendor = "apple")]
    {
        extern "C" {
            fn malloc_zone_pressure_relief(zone: *mut std::ffi::c_void, goal: usize) -> usize;
        }
        unsafe {
            let _ = malloc_zone_pressure_relief(std::ptr::null_mut(), 0);
        }
    }
}

impl Slot {
    const fn new(name: &'static str, idle: std::time::Duration) -> Self {
        Self { name, idle, path: String::new(), model: None, broken: false, last_used: None, reaping: false }
    }

    fn configure(&mut self, path: &str) {
        self.path = path.to_string();
        self.model = None;
        self.broken = !path.is_empty() && !std::path::Path::new(path).is_file();
    }

    fn ready(&self) -> bool {
        !self.path.is_empty() && !self.broken
    }

    fn load(&mut self) -> Option<&Model> {
        if self.model.is_none() && self.ready() {
            let started = std::time::Instant::now();
            match load_model_file(&self.path) {
                Ok(model) => {
                    log::info!("automix: loaded {} model in {} ms", self.name, started.elapsed().as_millis());
                    self.model = Some(model);
                }
                Err(err) => {
                    log::warn!("automix: {} model failed to load ({err})", self.name);
                    self.broken = true;
                }
            }
        }
        self.model.as_ref()
    }
}

/// Runs `f` on the loaded graph, then leaves it to be dropped once idle.
fn with_slot<T>(slot: &'static Mutex<Slot>, f: impl FnOnce(&Model) -> T) -> Option<T> {
    let output = {
        let mut held = slot.lock().unwrap();
        let output = held.load().map(f);
        held.last_used = Some(std::time::Instant::now());
        if held.model.is_some() && !held.reaping {
            held.reaping = true;
            let started = std::thread::Builder::new()
                .name("automix-models".into())
                .stack_size(64 * 1024)
                .spawn(move || reap(slot));
            if started.is_err() {
                held.reaping = false;
            }
        }
        output
    };
    reclaim_heap();
    output
}

fn reap(slot: &'static Mutex<Slot>) {
    let mut rest = slot.lock().unwrap().idle;
    while let Some(left) = {
        std::thread::sleep(rest);
        reap_now(slot)
    } {
        rest = left;
    }
}

/// Drops an idle graph, or says how long it has left.
fn reap_now(slot: &Mutex<Slot>) -> Option<std::time::Duration> {
    let dropped = {
        let mut held = slot.lock().unwrap();
        let timeout = held.idle;
        let idle = held.last_used.map_or(timeout, |used| used.elapsed());
        if held.model.is_some() && idle < timeout {
            return Some(timeout - idle);
        }
        let had = held.model.take().is_some();
        held.reaping = false;
        had
    };
    if dropped {
        reclaim_heap();
    }
    None
}
/// A digest of the two graphs this process actually loaded. The analysis cache
/// keys on it, so a model change cannot reuse an Analysis made by the old one.
static IDENTITY: Mutex<String> = Mutex::new(String::new());
static CONFIGURED: Mutex<(String, String)> = Mutex::new((String::new(), String::new()));

/// The host's accelerated beat backend, when one is registered. The digest is
/// the artifact's SHA-256, supplied by the host: the native side never reads the
/// compiled Core ML bundle, and the digest is what separates its analyses from
/// the rten ones in the cache.
struct Accelerator {
    imp: Option<Arc<dyn BeatAccelerator>>,
    identity: String,
}

static ACCELERATOR: Mutex<Accelerator> = Mutex::new(Accelerator {
    imp: None,
    identity: String::new(),
});

thread_local! {
    static INFERENCE_THREADS: Cell<usize> = const { Cell::new(2) };
}

/// Per-plan budget, restored on scope exit (including panics). Avoid changing
/// process-wide runtime state when two engines plan concurrently.
pub(crate) struct InferenceBudget {
    previous: usize,
    _thread_bound: std::marker::PhantomData<std::rc::Rc<()>>,
}
impl InferenceBudget {
    pub(crate) fn new(threads: usize) -> Self {
        let previous = INFERENCE_THREADS.with(|value| value.replace(threads));
        Self { previous, _thread_bound: std::marker::PhantomData }
    }
}
impl Drop for InferenceBudget {
    fn drop(&mut self) { INFERENCE_THREADS.with(|value| value.set(self.previous)); }
}

/// Set while the host app is in the background.
static PACED: AtomicBool = AtomicBool::new(false);

/// Background pacing: one thread, resting as long as it works.
///
/// iOS kills an app that averages over 80% of a core for a minute in the
/// background, and one inference thread flat out is 100%. It has done so.
pub fn set_paced(paced: bool) {
    PACED.store(paced, Ordering::Relaxed);
}

/// Whether work here is currently slowed down on purpose.
pub(crate) fn is_paced() -> bool {
    PACED.load(Ordering::Relaxed)
}

/// Runs one graph evaluation, then rests once according to either the thread's
/// armed duty-cycle budget (`pace::tick()`) or the standalone background rest
/// when called outside a `Paced` scope — never stacking both sleeps.
pub(crate) fn paced<T>(run: impl FnOnce() -> T) -> T {
    if crate::pace::is_armed() {
        let output = run();
        crate::pace::tick();
        output
    } else {
        rest_after(PACED.load(Ordering::Relaxed), run)
    }
}

fn rest_after<T>(rest: bool, run: impl FnOnce() -> T) -> T {
    let started = std::time::Instant::now();
    let output = run();
    if rest {
        std::thread::sleep(started.elapsed().min(std::time::Duration::from_secs(5)));
    }
    output
}

pub(crate) fn run_options() -> rten::RunOptions {
    static ONE: OnceLock<Arc<rten::ThreadPool>> = OnceLock::new();
    static TWO: OnceLock<Arc<rten::ThreadPool>> = OnceLock::new();
    static FOUR: OnceLock<Arc<rten::ThreadPool>> = OnceLock::new();
    // Read per evaluation, so work begun in the foreground slows down too.
    // Cap at 2 threads even when hurried: BeatThis runs on Core ML/ANE on Apple
    // Silicon and umxhq BiLSTM is sequential across frames, so 4 threads pegs
    // 350% CPU with almost no wall-clock speedup.
    let requested = if PACED.load(Ordering::Relaxed) || crate::pace::unhurried() {
        1
    } else {
        INFERENCE_THREADS.with(|value| value.get()).min(2)
    };
    let (slot, threads) = match requested { 1 => (&ONE, 1), 4 => (&FOUR, 4), _ => (&TWO, 2) };
    let pool = slot.get_or_init(|| {
        let available = std::thread::available_parallelism().map_or(1, |n| n.get());
        Arc::new(rten::ThreadPool::with_num_threads(threads.min(available)))
    });
    rten::RunOptions::default().with_thread_pool(Some(pool.clone()))
}

/// Set the ONNX graphs to use, from paths the Swift model store resolved (downloaded from
/// the project's GitHub releases). Empty paths unload that model. Returns
/// whether the beat tracker can run (vocals are optional — Automix still
/// beat-matches without a mask).
pub fn configure(beat_path: &str, vocal_path: &str) -> bool {
    // Configuration is serialized, including identity publication. Unchanged
    // graphs stay loaded when only the other model/tier changed.
    let mut configured = CONFIGURED.lock().unwrap();
    let beat_identity = digest(beat_path);
    let vocal_identity = digest(vocal_path);
    // Only remembered here; the first pass that needs a graph loads it.
    {
        let mut slot = BEAT.lock().unwrap();
        if configured.0 != beat_identity || slot.broken {
            slot.configure(beat_path);
        }
    }
    {
        let mut slot = VOCAL.lock().unwrap();
        if configured.1 != vocal_identity || slot.broken {
            slot.configure(vocal_path);
        }
    }
    let identity = format!(
        "beat={};vocal={}",
        beat_identity,
        vocal_identity
    );
    *IDENTITY.lock().unwrap() = identity;
    *configured = (beat_identity, vocal_identity);
    analyzer_ready()
}

/// Register, replace or clear the accelerated beat backend.
///
/// `identity` is the digest of the artifact the host loaded, not one this side
/// computes: the compiled `.mlmodelc` is derived from the verified archive, and
/// only the host knows which archive that was. Returns whether the backend set
/// changed, so the caller can drop analyses it can no longer stand behind.
pub(crate) fn set_beat_accelerator(
    accelerator: Option<Box<dyn BeatAccelerator>>,
    identity: String,
) -> bool {
    let mut slot = ACCELERATOR.lock().unwrap();
    let was_registered = slot.imp.is_some();
    let was_identity = slot.identity.clone();
    slot.imp = accelerator.map(Arc::from);
    slot.identity = if slot.imp.is_some() {
        if identity.is_empty() {
            "missing".into()
        } else {
            identity
        }
    } else {
        String::new()
    };
    was_registered != slot.imp.is_some() || was_identity != slot.identity
}

/// The registered accelerated backend. The returned handle is cloned out of the
/// lock and is safe to call without it: a model swap waits for no inference.
pub(crate) fn accelerator() -> Option<Arc<dyn BeatAccelerator>> {
    ACCELERATOR.lock().unwrap().imp.clone()
}

/// The digest of the two graphs the caller asked for (not whether they loaded):
/// a path that failed to load is still a different model set from another path,
/// and the analysis cache should not cross them.
fn digest(path: &str) -> String {
    if path.is_empty() {
        return "none".into();
    }
    // Asked again on every playback start and preference change; the bytes are
    // only read again when the file has changed.
    type Seen = std::collections::HashMap<String, (u64, Option<std::time::SystemTime>, String)>;
    static SEEN: Mutex<Option<Seen>> = Mutex::new(None);
    let stamp = std::fs::metadata(path).ok().map(|m| (m.len(), m.modified().ok()));
    let Some((size, modified)) = stamp else { return "missing".into() };
    let mut seen = SEEN.lock().unwrap();
    let seen = seen.get_or_insert_with(Seen::new);
    if let Some((old_size, old_modified, hex)) = seen.get(path) {
        if *old_size == size && *old_modified == modified {
            return hex.clone();
        }
    }
    let hex = read_digest(path);
    if hex != "missing" {
        seen.insert(path.into(), (size, modified, hex.clone()));
    }
    hex
}

fn read_digest(path: &str) -> String {
    match std::fs::File::open(path) {
        Ok(mut file) => {
            use std::io::Read;
            let mut hasher = Sha256::new();
            let mut bytes = [0u8; 64 * 1024];
            loop {
                let Ok(count) = file.read(&mut bytes) else { return "missing".into() };
                if count == 0 { break; }
                hasher.update(&bytes[..count]);
            }
            // sha2 0.11: digest output no longer implements `LowerHex`.
            let digest = hasher.finalize();
            digest.iter().map(|b| format!("{b:02x}")).collect()
        }
        Err(_) => "missing".into(),
    }
}

/// The model set the current analyses were made with, for the disk cache key.
///
/// The accelerated backend is part of the set: an analysis whose beats came
/// from Core ML is not interchangeable with one whose beats came from rten, so
/// the two can never alias even when both are installed.
pub(crate) fn analysis_identity() -> String {
    let base = IDENTITY.lock().unwrap().clone();
    let accelerator = ACCELERATOR.lock().unwrap();
    compose_identity(
        &base,
        accelerator
            .imp
            .is_some()
            .then_some(accelerator.identity.as_str()),
    )
}

/// The analysis set with no accelerator registered is the old base identity:
/// adding the field unconditionally would change every existing listener's cache
/// key and force a one-time re-analysis of every cached track for an accelerator
/// they do not have.
pub(super) fn compose_identity(base: &str, accelerator: Option<&str>) -> String {
    match accelerator {
        Some(identity) => format!("{base};beat_accel={identity}"),
        None => base.to_string(),
    }
}

pub fn analyzer_ready() -> bool {
    BEAT.lock().unwrap().ready()
}

pub fn vocal_ready() -> bool {
    VOCAL.lock().unwrap().ready()
}

pub fn with_beat<T>(f: impl FnOnce(&Model) -> T) -> Option<T> {
    with_slot(&BEAT, f)
}

pub fn with_vocal<T>(f: impl FnOnce(&Model) -> T) -> Option<T> {
    with_slot(&VOCAL, f)
}

/// Flatten an rten output tensor of unknown rank into a contiguous f32 buffer.
pub fn flatten_f32(value: &rten::Value) -> Option<Vec<f32>> {
    value.as_tensor_view::<f32>().map(|view| view.to_vec())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn per_plan_budget_is_scoped_and_reuses_bounded_pools() {
        let balanced = run_options().thread_pool.unwrap();
        {
            let _scope = InferenceBudget::new(1);
            let first = run_options().thread_pool.unwrap();
            let second = run_options().thread_pool.unwrap();
            assert!(Arc::ptr_eq(&first, &second));
            assert!(!Arc::ptr_eq(&first, &balanced));
            assert_eq!(INFERENCE_THREADS.with(Cell::get), 1);
        }
        assert_eq!(INFERENCE_THREADS.with(Cell::get), 2);
        assert!(Arc::ptr_eq(&balanced, &run_options().thread_pool.unwrap()));
        let _ = std::panic::catch_unwind(|| {
            let _scope = InferenceBudget::new(4);
            assert_eq!(INFERENCE_THREADS.with(Cell::get), 4);
            panic!("exercise scoped restoration");
        });
        assert_eq!(INFERENCE_THREADS.with(Cell::get), 2);
    }

    #[test]
    fn a_graph_loads_on_first_use_and_leaves_when_idle() {
        static SLOT: Mutex<Slot> = Mutex::new(Slot::new("test", VOCAL_IDLE));
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/fixtures/models/vocals_umxhq_int8.onnx");
        SLOT.lock().unwrap().configure("/nowhere/none.onnx");
        assert!(!SLOT.lock().unwrap().ready());
        assert!(with_slot(&SLOT, |_| ()).is_none());
        if !std::path::Path::new(path).is_file() {
            eprintln!("skip: {path} not present (run scripts/fetch-automix-models.sh)");
            return;
        }
        SLOT.lock().unwrap().configure(path);
        assert!(SLOT.lock().unwrap().ready() && SLOT.lock().unwrap().model.is_none());
        assert!(with_slot(&SLOT, |_| ()).is_some());
        assert!(SLOT.lock().unwrap().model.is_some());
        SLOT.lock().unwrap().last_used = std::time::Instant::now().checked_sub(VOCAL_IDLE);
        reap_now(&SLOT);
        assert!(SLOT.lock().unwrap().model.is_none());
        assert!(with_slot(&SLOT, |_| ()).is_some());
    }

    #[test]
    fn load_beat_model_from_dev_cache() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/fixtures/models/beat_this.onnx"
        );
        if !std::path::Path::new(path).is_file() {
            eprintln!("skip: {path} not present (run scripts/fetch-automix-models.sh)");
            return;
        }
        let model = Model::load_file(path).expect("beat model should load");
        assert!(!model.input_ids().is_empty());
        assert!(
            model.output_ids().len() >= 2,
            "Beat This! has beat + downbeat heads, got {}",
            model.output_ids().len()
        );
        eprintln!(
            "beat inputs={} outputs={} params={}",
            model.input_ids().len(),
            model.output_ids().len(),
            model.total_params()
        );
        for (i, id) in model.input_ids().iter().enumerate() {
            let info = model.node_info(*id).unwrap();
            eprintln!("  in[{i}] {:?} {:?}", info.name(), info.shape());
        }
        for (i, id) in model.output_ids().iter().enumerate() {
            let info = model.node_info(*id).unwrap();
            eprintln!("  out[{i}] {:?} {:?}", info.name(), info.shape());
        }
        // One dummy chunk so a missing op fails here instead of at Automix time.
        let frames = 64usize;
        let chunk = vec![0.0f32; frames * 128];
        let tensor = rten_tensor::NdTensor::from_data([1, frames, 128], chunk);
        let outputs = model
            .run(
                vec![(*model.input_ids().first().unwrap(), tensor.into())],
                model.output_ids(),
                None,
            )
            .expect("beat dummy infer");
        assert!(flatten_f32(&outputs[0]).map(|v| v.len()).unwrap_or(0) >= frames);
    }

    #[test]
    fn load_vocal_model_from_dev_cache() {
        let path = concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/fixtures/models/vocals_umxhq_int8.onnx"
        );
        if !std::path::Path::new(path).is_file() {
            eprintln!("skip: {path} not present (run scripts/fetch-automix-models.sh)");
            return;
        }
        match Model::load_file(path) {
            Ok(model) => {
                eprintln!(
                    "vocal inputs={} outputs={} params={}",
                    model.input_ids().len(),
                    model.output_ids().len(),
                    model.total_params()
                );
                for (i, id) in model.input_ids().iter().enumerate() {
                    let info = model.node_info(*id).unwrap();
                    eprintln!("  in[{i}] {:?} {:?}", info.name(), info.shape());
                }
            }
            Err(err) => {
                eprintln!("vocal model did not load ({err}); Automix continues without a mask");
            }
        }
    }
}

#[cfg(test)]
mod pacing_tests {
    use super::*;
    use std::time::{Duration, Instant};

    #[test]
    fn paced_work_rests_as_long_as_it_ran() {
        let busy = || std::thread::sleep(Duration::from_millis(40));
        let started = Instant::now();
        rest_after(true, busy);
        let elapsed = started.elapsed();
        assert!(elapsed >= Duration::from_millis(80), "ran for {elapsed:?}");
    }
}
