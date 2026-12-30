"""Converts Meta's Omnilingual ASR CTC 300M v2 safetensors checkpoint to a
zero-copy mmap-compatible GGUF for BitChord's ggml wav2vec2 lyrics aligner.

Usage:
    uv run --python 3.12 --with safetensors --with numpy --with gguf \
        python scripts/lyrics-model/convert_gguf.py model.safetensors vocab.json out.gguf [q4_0|q8_0]
"""
import json
import sys

import gguf
import numpy as np
from safetensors import safe_open


def main() -> None:
    if len(sys.argv) < 4:
        raise SystemExit("usage: convert_gguf.py model.safetensors vocab.json out.gguf [q4_0|q8_0]")
    src, vocab_path, dst = sys.argv[1:4]
    qname = sys.argv[4] if len(sys.argv) > 4 else "q4_0"
    qtype = {
        "q4_0": gguf.GGMLQuantizationType.Q4_0,
        "q8_0": gguf.GGMLQuantizationType.Q8_0,
    }[qname]

    vocab = json.load(open(vocab_path))
    letters = json.dumps(sorted(vocab, key=vocab.get), ensure_ascii=False)

    f = safe_open(src, "numpy")
    keys = list(f.keys())
    w = gguf.GGUFWriter(dst, "wav2vec2_ctc")
    w.add_uint32("wav2vec2.dim", 1024)
    w.add_uint32("wav2vec2.heads", 16)
    w.add_uint32("wav2vec2.layers", 24)
    w.add_string("wav2vec2.letters", letters)

    def add(name: str, arr: np.ndarray, quantize: bool = False) -> None:
        arr = np.ascontiguousarray(arr, dtype=np.float32)
        if quantize and arr.ndim == 2 and arr.shape[-1] % 32 == 0:
            data = gguf.quants.quantize(arr, qtype)
            w.add_tensor(name, data, raw_dtype=qtype)
        elif arr.ndim >= 2 and "conv" in name and name.endswith(".w"):
            w.add_tensor(name, arr.astype(np.float16))
        else:
            w.add_tensor(name, arr)

    T = "model.audio_tower."
    s = T + "subsampling."
    for i in range(7):
        add(f"sub.{i}.conv.w", f.get_tensor(f"{s}conv_layers.{i}.conv.weight"))
        add(f"sub.{i}.conv.b", f.get_tensor(f"{s}conv_layers.{i}.conv.bias"))
        add(f"sub.{i}.ln.w", f.get_tensor(f"{s}conv_layers.{i}.layer_norm.weight"))
        add(f"sub.{i}.ln.b", f.get_tensor(f"{s}conv_layers.{i}.layer_norm.bias"))

    add("sub.ln.w", f.get_tensor(f"{s}layer_norm.weight"))
    add("sub.ln.b", f.get_tensor(f"{s}layer_norm.bias"))
    add("sub.proj.w", f.get_tensor(f"{s}projection.weight"), quantize=True)
    add("sub.proj.b", f.get_tensor(f"{s}projection.bias"))

    pos = [k for k in keys if "pos" in k]
    g0 = [k for k in pos if k.endswith(("original0", "weight_g"))]
    if g0:
        v = f.get_tensor(next(k for k in pos if k.endswith(("original1", "weight_v")))).astype(np.float32)
        pw = f.get_tensor(g0[0]).astype(np.float32) * v / np.linalg.norm(v, axis=(0, 1), keepdims=True)
    else:
        pw = f.get_tensor(next(k for k in pos if k.endswith("weight"))).astype(np.float32)
    add("pos.conv.w", pw)
    add("pos.conv.b", f.get_tensor(next(k for k in pos if k.endswith("bias"))))

    for i in range(24):
        p = f"{T}layers.{i}."
        add(f"blk.{i}.ln1.w", f.get_tensor(p + "layer_norm.weight"))
        add(f"blk.{i}.ln1.b", f.get_tensor(p + "layer_norm.bias"))
        for nm in ("q", "k", "v", "out"):
            add(f"blk.{i}.attn_{nm}.w", f.get_tensor(f"{p}attention.{nm}_proj.weight"), quantize=True)
            add(f"blk.{i}.attn_{nm}.b", f.get_tensor(f"{p}attention.{nm}_proj.bias"))
        add(f"blk.{i}.ln2.w", f.get_tensor(p + "final_layer_norm.weight"))
        add(f"blk.{i}.ln2.b", f.get_tensor(p + "final_layer_norm.bias"))
        add(f"blk.{i}.ffn_up.w", f.get_tensor(p + "feed_forward.intermediate_dense.weight"), quantize=True)
        add(f"blk.{i}.ffn_up.b", f.get_tensor(p + "feed_forward.intermediate_dense.bias"))
        add(f"blk.{i}.ffn_dn.w", f.get_tensor(p + "feed_forward.output_dense.weight"), quantize=True)
        add(f"blk.{i}.ffn_dn.b", f.get_tensor(p + "feed_forward.output_dense.bias"))

    add("enc.ln.w", f.get_tensor(T + "layer_norm.weight"))
    add("enc.ln.b", f.get_tensor(T + "layer_norm.bias"))
    add("ctc.w", f.get_tensor("ctc_head.weight"), quantize=True)
    add("ctc.b", f.get_tensor("ctc_head.bias"))

    w.write_header_to_file()
    w.write_kv_data_to_file()
    w.write_tensors_to_file()
    w.close()
    print(f"wrote {dst}")


if __name__ == "__main__":
    main()
