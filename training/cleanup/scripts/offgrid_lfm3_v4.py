"""Off-grid reconstruction of v4's pre-quantization weights.
W_hat = base8 + (v4_deq - Q4(base8)_deq): keeps base8's position inside each Q4 cell (so later
LoRA deltas requantize without bias) while landing in v4's cells. usage: vhat.py BASE8 V4DEQ QBASE8 OUT"""
import json, shutil, sys
from pathlib import Path
import torch
from safetensors.torch import load_file, save_file
b8, v4, qb, out = map(Path, sys.argv[1:5])
B = load_file(str(b8 / 'model.safetensors')); V = load_file(str(v4 / 'model.safetensors')); Q = load_file(str(qb / 'model.safetensors'))
assert set(B) == set(V) == set(Q)
W = {}; flips = {}
for k in V:
    corr = V[k] - Q[k]
    W[k] = (B[k] + corr).contiguous()
    flips[k] = (corr != 0).float().mean().item()
out.mkdir(parents=True, exist_ok=False)
for f in v4.iterdir():
    if f.name != 'model.safetensors':
        shutil.copy2(f, out / f.name)
save_file(W, str(out / 'model.safetensors'), metadata={'format': 'pt'})
vals = sorted(flips.values())
print(json.dumps({'tensors': len(W), 'frac_nonzero_correction_median': vals[len(vals) // 2], 'max': vals[-1]}))
