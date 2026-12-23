"""Exports the lyric aligner's acoustic model for Core ML.

Source: Meta's Omnilingual ASR CTC 300M v2 (Apache-2.0), in the transformers
layout of bezzam/omniasr-ctc-300m-v2. It is a wav2vec 2.0 encoder with a
letter-level CTC head over 1,600+ languages. The app never transcribes with it:
it asks how well each lyric letter fits each 20 ms of singing.

uv run --python 3.12 --with torch --with coremltools --with safetensors --with scikit-learn \
    python scripts/lyrics-model/export.py model.safetensors out.mlpackage vocab.json [bits]
"""
import json
import sys

import coremltools as ct
import coremltools.optimize.coreml as cto
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from safetensors import safe_open

SAMPLES = 480_080  # 30 s, plus what the last frame's window needs
DIM, HEADS, LAYERS = 1024, 16, 24
STRIDES = [5, 2, 2, 2, 2, 2, 2]


class Conv(nn.Module):
    def __init__(self, w, b, nw, nb, stride):
        super().__init__()
        self.w, self.b = nn.Parameter(w), nn.Parameter(b)
        self.nw, self.nb = nn.Parameter(nw), nn.Parameter(nb)
        self.stride = stride

    def forward(self, x):
        x = F.conv1d(x, self.w, self.b, self.stride)
        x = F.layer_norm(x.transpose(1, 2), (512,), self.nw, self.nb, 1e-5)
        return F.gelu(x.transpose(1, 2))


class Layer(nn.Module):
    def __init__(self, t):
        super().__init__()
        for name, value in t.items():
            self.register_parameter(name.replace(".", "_"), nn.Parameter(value))

    def forward(self, x):
        p = self._parameters
        n = F.layer_norm(x, (DIM,), p["layer_norm_weight"], p["layer_norm_bias"], 1e-5)
        def split(name):
            y = F.linear(n, p[f"attention_{name}_proj_weight"], p[f"attention_{name}_proj_bias"])
            return y.reshape(1, -1, HEADS, DIM // HEADS).transpose(1, 2)
        a = F.scaled_dot_product_attention(split("q"), split("k"), split("v"))
        a = a.transpose(1, 2).reshape(1, -1, DIM)
        x = x + F.linear(a, p["attention_out_proj_weight"], p["attention_out_proj_bias"])
        n = F.layer_norm(x, (DIM,), p["final_layer_norm_weight"], p["final_layer_norm_bias"], 1e-5)
        n = F.gelu(F.linear(n, p["feed_forward_intermediate_dense_weight"], p["feed_forward_intermediate_dense_bias"]))
        return x + F.linear(n, p["feed_forward_output_dense_weight"], p["feed_forward_output_dense_bias"])


class Model(nn.Module):
    def __init__(self, path):
        super().__init__()
        f = safe_open(path, "pt")
        keys = list(f.keys())
        T = "model.audio_tower."
        g = lambda k: f.get_tensor(k).float()
        s = T + "subsampling."
        self.convs = nn.ModuleList(
            Conv(g(f"{s}conv_layers.{i}.conv.weight"), g(f"{s}conv_layers.{i}.conv.bias"),
                 g(f"{s}conv_layers.{i}.layer_norm.weight"), g(f"{s}conv_layers.{i}.layer_norm.bias"), k)
            for i, k in enumerate(STRIDES))
        self.nw, self.nb = nn.Parameter(g(s + "layer_norm.weight")), nn.Parameter(g(s + "layer_norm.bias"))
        self.pw, self.pb = nn.Parameter(g(s + "projection.weight")), nn.Parameter(g(s + "projection.bias"))
        pos = [k for k in keys if "pos" in k]
        g0 = [k for k in pos if k.endswith(("original0", "weight_g"))]
        if g0:
            v = g(next(k for k in pos if k.endswith(("original1", "weight_v"))))
            weight = g(g0[0]) * v / v.norm(dim=(0, 1), keepdim=True)
        else:
            weight = g(next(k for k in pos if k.endswith("weight")))
        self.posw, self.posb = nn.Parameter(weight), nn.Parameter(g(next(k for k in pos if k.endswith("bias"))))
        self.layers = nn.ModuleList()
        for i in range(LAYERS):
            q = f"{T}layers.{i}."
            self.layers.append(Layer({k[len(q):]: g(k) for k in keys if k.startswith(q)}))
        rest = [k for k in keys if ".layers." not in k and "subsampling" not in k and "pos" not in k]
        print("outside the encoder:", rest)
        norm = [k for k in rest if "norm" in k]
        self.ew = nn.Parameter(g(next(k for k in norm if k.endswith("weight"))))
        self.eb = nn.Parameter(g(next(k for k in norm if k.endswith("bias"))))
        head = [k for k in rest if "norm" not in k]
        self.hw = nn.Parameter(g(next(k for k in head if k.endswith("weight"))))
        self.hb = nn.Parameter(g(next(k for k in head if k.endswith("bias"))))

    def forward(self, audio):
        x = audio[:, None]
        for c in self.convs:
            x = c(x)
        x = F.layer_norm(x.transpose(1, 2), (512,), self.nw, self.nb, 1e-5)
        x = F.linear(x, self.pw, self.pb)
        p = F.conv1d(x.transpose(1, 2), self.posw, self.posb, padding=64, groups=16)[:, :, :-1]
        x = x + F.gelu(p).transpose(1, 2)
        for layer in self.layers:
            x = layer(x)
        x = F.layer_norm(x, (DIM,), self.ew, self.eb, 1e-5)
        return F.linear(x, self.hw, self.hb)


def main():
    source, out = sys.argv[1:3]
    bits = int(sys.argv[4]) if len(sys.argv) > 4 else 6
    with torch.no_grad():
        model = Model(source).eval()
        if out == "check":
            import wave
            w = wave.open(sys.argv[3])
            a = np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32768
            a = (a - a.mean()) / (a.std() + 1e-5)
            y = model(torch.from_numpy(a)[None])[0]
            np.save("check.npy", y.numpy())
            print(y.shape, y.argmax(1).tolist())
            return
        trace = getattr(torch.jit, "trace", None) or torch.jit._trace.trace  # moved in newer torch
        traced = trace(model, torch.zeros(1, SAMPLES), check_trace=False)
    del model
    ml = ct.convert(
        traced,
        inputs=[ct.TensorType(name="audio", shape=(1, SAMPLES), dtype=np.float16)],
        outputs=[ct.TensorType(name="logits", dtype=np.float16)],
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.CPU_ONLY,
        skip_model_load=True,
    )
    del traced
    ml = cto.palettize_weights(ml, cto.OptimizationConfig(global_config=cto.OpPalettizerConfig(
        mode="kmeans", nbits=bits, granularity="per_grouped_channel", group_size=16,
        weight_threshold=100_000)))
    ml.short_description = "Fits lyric letters to singing. Omnilingual ASR CTC 300M v2 (Meta, Apache-2.0)."
    # The app reads the letters from here, in the order of the output's columns.
    vocab = json.load(open(sys.argv[3]))
    ml.user_defined_metadata["letters"] = json.dumps(sorted(vocab, key=vocab.get), ensure_ascii=False)
    ml.save(out)


main()
