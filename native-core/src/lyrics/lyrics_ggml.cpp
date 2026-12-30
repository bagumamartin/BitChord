#include "lyrics_ggml.h"

#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpu.h"
#include "ggml.h"
#include "gguf.h"

#if defined(__APPLE__) && defined(GGML_USE_METAL)
#    include "ggml-metal.h"
#    define BITCHORD_HAS_METAL 1
#else
#    define BITCHORD_HAS_METAL 0
#endif

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

struct bitchord_lyrics_model {
    void *                mapped    = nullptr;
    size_t                fsize     = 0;
    gguf_context *        gguf_ctx  = nullptr;
    ggml_context *        ctx_meta  = nullptr;
    ggml_backend_t        primary   = nullptr;
    ggml_backend_t        cpu       = nullptr;
    ggml_backend_buffer_t wbuf      = nullptr;
    bool                  use_metal = false;
    int                   n_threads = 2;
    int                   dim       = 1024;
    int                   heads     = 16;
    int                   layers    = 24;
    int                   vocab     = 10288;
    std::string           letters_json;
};

static ggml_tensor * layer_norm(ggml_context * ctx, ggml_tensor * x, ggml_tensor * w, ggml_tensor * b) {
    ggml_tensor * n = ggml_norm(ctx, x, 1e-5f);
    return ggml_add(ctx, ggml_mul(ctx, n, w), b);
}

int bitchord_lyrics_output_frames(int n_samples) {
    static const int kernels[7] = { 10, 3, 3, 3, 3, 2, 2 };
    static const int strides[7] = { 5, 2, 2, 2, 2, 2, 2 };
    int len = n_samples;
    for (int i = 0; i < 7; ++i) {
        if (len < kernels[i]) {
            return 0;
        }
        len = (len - kernels[i]) / strides[i] + 1;
    }
    return len;
}

bitchord_lyrics_model_t * bitchord_lyrics_load(const char * path, bool use_gpu, int n_threads) {
    if (!path || path[0] == '\0') {
        return nullptr;
    }

    int fd = ::open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return nullptr;
    }
    struct stat sb{};
    if (::fstat(fd, &sb) != 0 || !S_ISREG(sb.st_mode) || sb.st_size <= 0) {
        ::close(fd);
        return nullptr;
    }
    const size_t fsize = static_cast<size_t>(sb.st_size);
    void * mapped = ::mmap(nullptr, fsize, PROT_READ, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED) {
        ::close(fd);
        return nullptr;
    }

#if defined(__APPLE__)
    const off_t chunk = off_t(1) << 30;
    for (off_t off = 0; off < static_cast<off_t>(fsize); off += chunk) {
        struct radvisory ra{};
        ra.ra_offset = off;
        ra.ra_count  = static_cast<int>(std::min<off_t>(chunk, static_cast<off_t>(fsize) - off));
        (void) ::fcntl(fd, F_RDADVISE, &ra);
    }
#endif
    ::close(fd);

    ggml_context * ctx_meta = nullptr;
    gguf_init_params gp{ true, &ctx_meta };
    gguf_context * gguf_ctx = gguf_init_from_file(path, gp);
    if (!gguf_ctx || !ctx_meta) {
        if (gguf_ctx) gguf_free(gguf_ctx);
        if (ctx_meta) ggml_free(ctx_meta);
        ::munmap(mapped, fsize);
        return nullptr;
    }

    auto * m = new bitchord_lyrics_model();
    m->mapped    = mapped;
    m->fsize     = fsize;
    m->gguf_ctx  = gguf_ctx;
    m->ctx_meta  = ctx_meta;
    m->n_threads = std::max(1, n_threads);

    auto read_u32 = [&](const char * key, int fallback) {
        const int64_t idx = gguf_find_key(gguf_ctx, key);
        if (idx >= 0 && gguf_get_kv_type(gguf_ctx, idx) == GGUF_TYPE_UINT32) {
            return static_cast<int>(gguf_get_val_u32(gguf_ctx, idx));
        }
        return fallback;
    };
    m->dim    = read_u32("wav2vec2.dim", 1024);
    m->heads  = read_u32("wav2vec2.heads", 16);
    m->layers = read_u32("wav2vec2.layers", 24);
    if (ggml_tensor * ctc_w = ggml_get_tensor(ctx_meta, "ctc.w")) {
        m->vocab = static_cast<int>(ctc_w->ne[1]);
    }
    const int64_t letters_idx = gguf_find_key(gguf_ctx, "wav2vec2.letters");
    if (letters_idx >= 0 && gguf_get_kv_type(gguf_ctx, letters_idx) == GGUF_TYPE_STRING) {
        const char * s = gguf_get_val_str(gguf_ctx, letters_idx);
        if (s) m->letters_json = s;
    }

    ggml_backend_dev_t dev = nullptr;
#if BITCHORD_HAS_METAL
    if (use_gpu) {
        ggml_backend_reg_t reg = ggml_backend_metal_reg();
        if (reg && ggml_backend_reg_dev_count(reg) > 0) {
            ggml_backend_dev_t mdev = ggml_backend_reg_dev_get(reg, 0);
            ggml_backend_t mbe = ggml_backend_dev_init(mdev, nullptr);
            if (mbe && ggml_backend_metal_supports_family(mbe, 7)) {
                m->primary   = mbe;
                m->use_metal = true;
                dev          = mdev;
            } else if (mbe) {
                ggml_backend_free(mbe);
            }
        }
    }
#else
    (void) use_gpu;
#endif

    m->cpu = ggml_backend_cpu_init();
    if (!m->cpu) {
        bitchord_lyrics_free(m);
        return nullptr;
    }
    ggml_backend_cpu_set_n_threads(m->cpu, m->n_threads);
    if (!m->primary) {
        m->primary = m->cpu;
        dev        = ggml_backend_get_device(m->cpu);
    }

    size_t max_tensor = 0;
    for (ggml_tensor * t = ggml_get_first_tensor(ctx_meta); t; t = ggml_get_next_tensor(ctx_meta, t)) {
        max_tensor = std::max(max_tensor, ggml_nbytes(t));
    }
    const size_t data_off = gguf_get_data_offset(gguf_ctx);

    // Wrap the page-aligned mmap region directly (zero-copy on CPU & Metal UMA).
    m->wbuf = ggml_backend_dev_buffer_from_host_ptr(dev, mapped, fsize, max_tensor);
    if (!m->wbuf) {
        bitchord_lyrics_free(m);
        return nullptr;
    }
    ggml_backend_buffer_set_usage(m->wbuf, GGML_BACKEND_BUFFER_USAGE_WEIGHTS);

    for (ggml_tensor * t = ggml_get_first_tensor(ctx_meta); t; t = ggml_get_next_tensor(ctx_meta, t)) {
        const int64_t idx = gguf_find_tensor(gguf_ctx, t->name);
        if (idx < 0) {
            bitchord_lyrics_free(m);
            return nullptr;
        }
        const size_t toff = gguf_get_tensor_offset(gguf_ctx, idx);
        if (data_off + toff + ggml_nbytes(t) > fsize) {
            bitchord_lyrics_free(m);
            return nullptr;
        }
        void * addr = static_cast<char *>(mapped) + data_off + toff;
        if (ggml_backend_tensor_alloc(m->wbuf, t, addr) != GGML_STATUS_SUCCESS) {
            bitchord_lyrics_free(m);
            return nullptr;
        }
    }

    return m;
}

void bitchord_lyrics_free(bitchord_lyrics_model_t * m) {
    if (!m) return;
    if (m->wbuf) {
        ggml_backend_buffer_free(m->wbuf);
        m->wbuf = nullptr;
    }
    if (m->gguf_ctx) {
        gguf_free(m->gguf_ctx);
        m->gguf_ctx = nullptr;
    }
    if (m->ctx_meta) {
        ggml_free(m->ctx_meta);
        m->ctx_meta = nullptr;
    }
    if (m->primary && m->primary != m->cpu) {
        ggml_backend_free(m->primary);
    }
    if (m->cpu) {
        ggml_backend_free(m->cpu);
    }
    if (m->mapped) {
        ::munmap(m->mapped, m->fsize);
    }
    delete m;
}

const char * bitchord_lyrics_letters_json(const bitchord_lyrics_model_t * m) {
    if (!m || m->letters_json.empty()) return nullptr;
    return m->letters_json.c_str();
}

int bitchord_lyrics_infer(bitchord_lyrics_model_t * m,
                          const float *             audio,
                          int                       n_samples,
                          const int32_t *           active_ids,
                          int                       n_active,
                          float *                   out_logits) {
    if (!m || !audio || n_samples < 400 || !active_ids || n_active <= 0 || !out_logits) {
        return -1;
    }
    const int T = bitchord_lyrics_output_frames(n_samples);
    if (T <= 0) {
        return -1;
    }

    // Zero-mean, unit-variance audio normalization matching export.py.
    double sum = 0.0;
    for (int i = 0; i < n_samples; ++i) sum += audio[i];
    const double mean = sum / static_cast<double>(n_samples);
    double power = 0.0;
    for (int i = 0; i < n_samples; ++i) {
        const double d = audio[i] - mean;
        power += d * d;
    }
    const float inv_std = static_cast<float>(1.0 / (std::sqrt(power / static_cast<double>(n_samples)) + 1e-5));
    std::vector<float> norm_audio(static_cast<size_t>(n_samples));
    for (int i = 0; i < n_samples; ++i) {
        norm_audio[static_cast<size_t>(i)] = static_cast<float>((audio[i] - mean) * inv_std);
    }

    std::vector<ggml_backend_t> backends;
    backends.push_back(m->primary);
    if (m->use_metal) {
        backends.push_back(m->cpu);
    }
    ggml_backend_sched_t sched = ggml_backend_sched_new(
        backends.data(), nullptr, static_cast<int>(backends.size()), 8192, false, true);
    if (!sched) {
        return -2;
    }

    const size_t n_nodes = 4096;
    ggml_init_params cp{ ggml_tensor_overhead() * n_nodes + ggml_graph_overhead_custom(n_nodes, false), nullptr, true };
    ggml_context * gctx = ggml_init(cp);
    if (!gctx) {
        ggml_backend_sched_free(sched);
        return -3;
    }
    ggml_cgraph * gf = ggml_new_graph_custom(gctx, n_nodes, false);

    auto get = [&](const char * name) { return ggml_get_tensor(m->ctx_meta, name); };

    // Input audio: [n_samples, 1]
    ggml_tensor * audio_in = ggml_new_tensor_2d(gctx, GGML_TYPE_F32, n_samples, 1);
    ggml_set_input(audio_in);
    ggml_tensor * ids_t = ggml_new_tensor_1d(gctx, GGML_TYPE_I32, n_active);
    ggml_set_input(ids_t);
    ggml_tensor * x = audio_in;

    static const int strides[7] = { 5, 2, 2, 2, 2, 2, 2 };
    char buf[64];

    // 7-layer Conv1d feature extractor
    for (int i = 0; i < 7; ++i) {
        std::snprintf(buf, sizeof(buf), "sub.%d.conv.w", i); ggml_tensor * cw  = get(buf);
        std::snprintf(buf, sizeof(buf), "sub.%d.conv.b", i); ggml_tensor * cb  = get(buf);
        std::snprintf(buf, sizeof(buf), "sub.%d.ln.w", i);   ggml_tensor * lnw = get(buf);
        std::snprintf(buf, sizeof(buf), "sub.%d.ln.b", i);   ggml_tensor * lnb = get(buf);

        // x: [L, IC] -> conv_1d -> [L_out, 512]
        x = ggml_conv_1d(gctx, cw, x, strides[i], 0, 1);
        x = ggml_add(gctx, x, ggml_reshape_2d(gctx, cb, 1, cb->ne[0]));
        // Transpose to [512, L_out] for channel-wise LayerNorm + GELU
        x = ggml_cont(gctx, ggml_transpose(gctx, x));
        x = layer_norm(gctx, x, lnw, lnb);
        x = ggml_gelu_erf(gctx, x);
        if (i < 6) {
            // Back to [L_out, 512] for the next conv_1d
            x = ggml_cont(gctx, ggml_transpose(gctx, x));
        }
    }

    // Subsampling LayerNorm + Linear(512 -> 1024), x is [512, T]
    x = layer_norm(gctx, x, get("sub.ln.w"), get("sub.ln.b"));
    x = ggml_add(gctx, ggml_mul_mat(gctx, get("sub.proj.w"), x), get("sub.proj.b"));
    // x is now [D, T]

    // Grouped positional Conv1d (groups=16, kernel=128, pad=64, drop last frame)
    {
        ggml_tensor * pw = get("pos.conv.w");  // [128, 64, 1024]
        ggml_tensor * pb = get("pos.conv.b");  // [1024]
        ggml_tensor * x_t = ggml_cont(gctx, ggml_transpose(gctx, x));  // [T, 1024]
        const int g_ch = m->dim / 16;  // 64
        ggml_tensor * pos_cat = nullptr;
        for (int g = 0; g < 16; ++g) {
            ggml_tensor * xg = ggml_cont(
                gctx, ggml_view_2d(gctx, x_t, T, g_ch, x_t->nb[1], static_cast<size_t>(g) * g_ch * x_t->nb[1]));
            ggml_tensor * wg = ggml_view_3d(
                gctx, pw, pw->ne[0], pw->ne[1], g_ch, pw->nb[1], pw->nb[2],
                static_cast<size_t>(g) * g_ch * pw->nb[2]);
            ggml_tensor * yg = ggml_conv_1d(gctx, wg, xg, 1, 64, 1);  // [T + 1, 64]
            // Trim trailing 1 frame: [T, 64]
            yg = ggml_cont(gctx, ggml_view_2d(gctx, yg, T, g_ch, yg->nb[1], 0));
            pos_cat = pos_cat ? ggml_concat(gctx, pos_cat, yg, 1) : yg;
        }
        // pos_cat: [T, 1024] -> [1024, T]
        ggml_tensor * p = ggml_cont(gctx, ggml_transpose(gctx, pos_cat));
        p = ggml_gelu_erf(gctx, ggml_add(gctx, p, pb));
        x = ggml_add(gctx, x, p);
    }

    // 24-layer Pre-LN Transformer encoder
    const int D = m->dim, H = m->heads, HD = D / H;
    const float scale = 1.0f / std::sqrt(static_cast<float>(HD));
    for (int i = 0; i < m->layers; ++i) {
        std::snprintf(buf, sizeof(buf), "blk.%d.ln1.w", i); ggml_tensor * ln1w = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.ln1.b", i); ggml_tensor * ln1b = get(buf);
        ggml_tensor * n = layer_norm(gctx, x, ln1w, ln1b);

        std::snprintf(buf, sizeof(buf), "blk.%d.attn_q.w", i); ggml_tensor * qw = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.attn_q.b", i); ggml_tensor * qb = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.attn_k.w", i); ggml_tensor * kw = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.attn_k.b", i); ggml_tensor * kb = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.attn_v.w", i); ggml_tensor * vw = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.attn_v.b", i); ggml_tensor * vb = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.attn_out.w", i); ggml_tensor * ow = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.attn_out.b", i); ggml_tensor * ob = get(buf);

        ggml_tensor * q = ggml_add(gctx, ggml_mul_mat(gctx, qw, n), qb);
        ggml_tensor * k = ggml_add(gctx, ggml_mul_mat(gctx, kw, n), kb);
        ggml_tensor * v = ggml_add(gctx, ggml_mul_mat(gctx, vw, n), vb);

        q = ggml_permute(gctx, ggml_reshape_3d(gctx, q, HD, H, T), 0, 2, 1, 3);
        k = ggml_cast(gctx, ggml_permute(gctx, ggml_reshape_3d(gctx, k, HD, H, T), 0, 2, 1, 3), GGML_TYPE_F16);
        v = ggml_cast(gctx, ggml_permute(gctx, ggml_reshape_3d(gctx, v, HD, H, T), 0, 2, 1, 3), GGML_TYPE_F16);

        ggml_tensor * attn = ggml_flash_attn_ext(gctx, q, k, v, nullptr, scale, 0.0f, 0.0f);
        attn = ggml_reshape_2d(gctx, ggml_cont(gctx, attn), D, T);
        x = ggml_add(gctx, x, ggml_add(gctx, ggml_mul_mat(gctx, ow, attn), ob));

        std::snprintf(buf, sizeof(buf), "blk.%d.ln2.w", i); ggml_tensor * ln2w = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.ln2.b", i); ggml_tensor * ln2b = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.ffn_up.w", i); ggml_tensor * upw = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.ffn_up.b", i); ggml_tensor * upb = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.ffn_dn.w", i); ggml_tensor * dnw = get(buf);
        std::snprintf(buf, sizeof(buf), "blk.%d.ffn_dn.b", i); ggml_tensor * dnb = get(buf);

        ggml_tensor * n2 = layer_norm(gctx, x, ln2w, ln2b);
        ggml_tensor * ff = ggml_gelu_erf(gctx, ggml_add(gctx, ggml_mul_mat(gctx, upw, n2), upb));
        x = ggml_add(gctx, x, ggml_add(gctx, ggml_mul_mat(gctx, dnw, ff), dnb));
    }

    x = layer_norm(gctx, x, get("enc.ln.w"), get("enc.ln.b"));

    // Dynamic sub-vocab CTC head: only gather the `n_active` rows for this song.
    ggml_tensor * sub_w = ggml_get_rows(gctx, get("ctc.w"), ids_t);
    ggml_tensor * sub_b = ggml_get_rows(gctx, ggml_reshape_2d(gctx, get("ctc.b"), 1, m->vocab), ids_t);
    // logits: [n_active, T] (row-major [frame][active_idx] in memory!)
    ggml_tensor * logits = ggml_add(gctx, ggml_mul_mat(gctx, sub_w, x), ggml_reshape_1d(gctx, sub_b, n_active));
    ggml_set_output(logits);

    ggml_build_forward_expand(gf, logits);
    if (!ggml_backend_sched_alloc_graph(sched, gf)) {
        ggml_backend_sched_free(sched);
        ggml_free(gctx);
        return -4;
    }

    ggml_backend_tensor_set(audio_in, norm_audio.data(), 0, norm_audio.size() * sizeof(float));
    ggml_backend_tensor_set(ids_t, active_ids, 0, static_cast<size_t>(n_active) * sizeof(int32_t));

    const enum ggml_status st = ggml_backend_sched_graph_compute(sched, gf);
    if (st == GGML_STATUS_SUCCESS) {
        ggml_backend_tensor_get(logits, out_logits, 0, static_cast<size_t>(T) * static_cast<size_t>(n_active) * sizeof(float));
    }

    // Release all per-run activation scratch immediately (Hex pattern).
    ggml_backend_sched_free(sched);
    ggml_free(gctx);

    return st == GGML_STATUS_SUCCESS ? T : -5;
}
