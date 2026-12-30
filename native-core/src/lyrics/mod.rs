//! Zero-copy mmap + Metal/CPU `ggml` wav2vec 2.0 CTC runner for lyric word timing.
//!
//! Replaces the 236 MB Core ML bundle (~388 MiB peak ANE footprint, ~229 MB
//! retained after release) with a read-only `mmap`'d GGUF (`PROT_READ | MAP_SHARED`
//! + `F_RDADVISE`) wrapped in Metal's `newBufferWithBytesNoCopy`, FlashAttention,
//! and a dynamic sub-vocab CTC head (~55 MiB peak on Metal, 0 MB retained once
//! released).

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::sync::Mutex;

#[repr(C)]
struct BitchordLyricsModel {
    _private: [u8; 0],
}

extern "C" {
    fn bitchord_lyrics_load(
        path: *const c_char,
        use_gpu: bool,
        n_threads: c_int,
    ) -> *mut BitchordLyricsModel;
    fn bitchord_lyrics_free(model: *mut BitchordLyricsModel);
    fn bitchord_lyrics_letters_json(model: *const BitchordLyricsModel) -> *const c_char;
    fn bitchord_lyrics_output_frames(n_samples: c_int) -> c_int;
    fn bitchord_lyrics_infer(
        model: *mut BitchordLyricsModel,
        audio: *const f32,
        n_samples: c_int,
        active_ids: *const i32,
        n_active: c_int,
        out_logits: *mut f32,
    ) -> c_int;
}

struct Loaded {
    path: String,
    use_gpu: bool,
    ptr: *mut BitchordLyricsModel,
}

// SAFETY: `Loaded` is only ever accessed while holding `SLOT`.
unsafe impl Send for Loaded {}

impl Drop for Loaded {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { bitchord_lyrics_free(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

static SLOT: Mutex<Option<Loaded>> = Mutex::new(None);

fn ensure_loaded<'a>(
    slot: &'a mut Option<Loaded>,
    path: &str,
    use_gpu: bool,
    n_threads: u32,
) -> Option<&'a mut Loaded> {
    let matches = slot
        .as_ref()
        .is_some_and(|m| m.path == path && m.use_gpu == use_gpu);
    if !matches {
        *slot = None;
        let cpath = CString::new(path).ok()?;
        let threads = n_threads.clamp(1, 8) as c_int;
        let ptr = unsafe { bitchord_lyrics_load(cpath.as_ptr(), use_gpu, threads) };
        if ptr.is_null() {
            return None;
        }
        *slot = Some(Loaded {
            path: path.to_owned(),
            use_gpu,
            ptr,
        });
    }
    slot.as_mut()
}

/// Read the vocabulary letter array embedded in the GGUF (`wav2vec2.letters`).
/// Uses CPU mmap (1.8 ms, ~1 MB) so it never touches the GPU just to read metadata.
pub fn letters(path: &str) -> Option<Vec<String>> {
    let cpath = CString::new(path).ok()?;
    let ptr = unsafe { bitchord_lyrics_load(cpath.as_ptr(), false, 1) };
    if ptr.is_null() {
        return None;
    }
    let result = unsafe {
        let raw = bitchord_lyrics_letters_json(ptr);
        let parsed = if raw.is_null() {
            None
        } else {
            CStr::from_ptr(raw)
                .to_str()
                .ok()
                .and_then(|s| serde_json::from_str::<Vec<String>>(s).ok())
        };
        bitchord_lyrics_free(ptr);
        parsed
    };
    crate::analyzer::models::reclaim_heap();
    result
}

/// Run wav2vec 2.0 CTC inference on `audio` (16 kHz mono PCM) and return
/// flattened `[frame][active_idx]` f32 logits for ONLY the requested `active_ids`.
pub fn infer(
    path: &str,
    audio: &[f32],
    active_ids: &[i32],
    use_gpu: bool,
    n_threads: u32,
) -> Option<Vec<f32>> {
    if audio.len() < 400 || active_ids.is_empty() {
        return None;
    }
    let n_samples = i32::try_from(audio.len()).ok()?;
    let n_active = i32::try_from(active_ids.len()).ok()?;
    let frames = unsafe { bitchord_lyrics_output_frames(n_samples) };
    if frames <= 0 {
        return None;
    }

    let mut guard = SLOT.lock().ok()?;
    let loaded = ensure_loaded(&mut guard, path, use_gpu, n_threads)?;
    let mut out = vec![0.0f32; frames as usize * active_ids.len()];
    let got = unsafe {
        bitchord_lyrics_infer(
            loaded.ptr,
            audio.as_ptr(),
            n_samples,
            active_ids.as_ptr(),
            n_active,
            out.as_mut_ptr(),
        )
    };
    if got != frames {
        return None;
    }
    Some(out)
}

/// Release the loaded lyrics model, Metal buffers, and mmap immediately.
pub fn release() {
    if let Ok(mut guard) = SLOT.lock() {
        *guard = None;
    }
    crate::analyzer::models::reclaim_heap();
}
