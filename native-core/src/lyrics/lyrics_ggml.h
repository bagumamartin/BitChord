#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct bitchord_lyrics_model bitchord_lyrics_model_t;

/// Load a GGUF wav2vec2 CTC model using read-only mmap (+ Metal no-copy buffer
/// on Apple Silicon when `use_gpu` is true). Returns NULL on failure.
bitchord_lyrics_model_t * bitchord_lyrics_load(const char * path, bool use_gpu, int n_threads);

/// Release model, Metal buffers, and mmap cleanly.
void bitchord_lyrics_free(bitchord_lyrics_model_t * model);

/// Return the JSON array of vocabulary letters stored in GGUF metadata
/// (`wav2vec2.letters`), or NULL if absent. Pointer is valid until `free`.
const char * bitchord_lyrics_letters_json(const bitchord_lyrics_model_t * model);

/// Compute expected output frame count for `n_samples` of 16 kHz mono audio.
int bitchord_lyrics_output_frames(int n_samples);

/// Run wav2vec2 CTC inference for `n_samples` of 16 kHz mono PCM (normalized
/// internally) and compute logits ONLY for the `n_active` token IDs in
/// `active_ids`. Writes `out_frames * n_active` f32 values in row-major
/// `[frame][active_idx]` order into `out_logits` (must hold at least
/// `bitchord_lyrics_output_frames(n_samples) * n_active` floats).
/// Returns the number of frames written (> 0) on success, or <= 0 on failure.
int bitchord_lyrics_infer(bitchord_lyrics_model_t * model,
                          const float *             audio,
                          int                       n_samples,
                          const int32_t *           active_ids,
                          int                       n_active,
                          float *                   out_logits);

#ifdef __cplusplus
}
#endif
