"""Fuse an MLX LoRA adapter into the dequantized v4 f32 HF weights.

usage: fuse_f32.py BASE_F32_DIR ADAPTER_DIR CHECKPOINT.safetensors OUT_DIR
W' = W + scale * (lora_a @ lora_b).T  (mlx_lm LoRALinear: y = xW^T + scale * (x A) B)
"""
import json, shutil, sys
from pathlib import Path
import torch
from safetensors.torch import load_file, save_file

base_dir, adapter_dir, ckpt, out = map(Path, sys.argv[1:5])
cfg = json.loads((adapter_dir / "adapter_config.json").read_text())
lp = cfg["lora_parameters"]
scale = float(lp["scale"])
assert float(lp.get("dropout", 0)) == 0.0
W = load_file(str(base_dir / "model.safetensors"))
A = load_file(str(ckpt))
stems = sorted(k[: -len(".lora_a")] for k in A if k.endswith(".lora_a"))
assert stems and len(A) == 2 * len(stems), (len(A), len(stems))
for stem in stems:
    name = stem + ".weight"
    if name not in W and name.startswith("model.") is False:
        name = "model." + name
    assert name in W, stem
    a = A[stem + ".lora_a"].to(torch.float32)
    b = A[stem + ".lora_b"].to(torch.float32)
    w = W[name]
    assert w.dtype == torch.float32 and w.shape == (b.shape[1], a.shape[0]), (name, w.shape, a.shape, b.shape)
    W[name] = (w + scale * (a @ b).T).contiguous()
out.mkdir(parents=True, exist_ok=False)
for f in base_dir.iterdir():
    if f.name != "model.safetensors":
        shutil.copy2(f, out / f.name)
save_file(W, str(out / "model.safetensors"), metadata={"format": "pt"})
print(json.dumps({"fused_modules": len(stems), "scale": scale, "rank": lp.get("rank"), "checkpoint": str(ckpt)}))
