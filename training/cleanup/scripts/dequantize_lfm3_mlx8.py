"""Dequantize the LFM3-1.7B-MLX-8bit training base (v4's pre-LoRA base) to f32 with the HF names/layout
of v4deq/f32.  usage: base8_to_f32.py MLX8_SNAPSHOT_DIR REF_F32_DIR OUT_DIR"""
import json, shutil, sys
from pathlib import Path
import torch
from safetensors.torch import load_file, save_file

src, ref, out = map(Path, sys.argv[1:4])
cfg = json.loads((src / 'config.json').read_text())['quantization']
assert cfg['bits'] == 8 and cfg['mode'] == 'affine'
gs = cfg['group_size']
Q = load_file(str(src / 'model.safetensors'))
R = load_file(str(ref / 'model.safetensors'))
outw = {}
for k, v in Q.items():
    if k.endswith('.scales') or k.endswith('.biases'):
        continue
    name = k[len('language_model.'):] if k.startswith('language_model.') else k
    if name == 'lm_head.weight':
        continue
    stem = k[: -len('.weight')]
    if v.dtype == torch.uint32 or (k.endswith('.weight') and stem + '.scales' in Q):
        packed = v.view(torch.int32).to(torch.int64) & 0xFFFFFFFF
        q = torch.stack([(packed >> (8 * i)) & 0xFF for i in range(4)], dim=-1).reshape(v.shape[0], -1).to(torch.float32)
        s = Q[stem + '.scales'].to(torch.float32); b = Q[stem + '.biases'].to(torch.float32)
        w = (q.reshape(q.shape[0], -1, gs) * s.unsqueeze(-1) + b.unsqueeze(-1)).reshape(q.shape[0], -1)
    else:
        w = v.to(torch.float32)
    if name not in R:
        raise SystemExit(f'unmapped {name}')
    if w.shape != R[name].shape:
        if w.dim() == 3 and w.transpose(1, 2).shape == R[name].shape:
            w = w.transpose(1, 2)
        else:
            raise SystemExit(f'shape {name} {tuple(w.shape)} vs {tuple(R[name].shape)}')
    outw[name] = w.contiguous()
missing = set(R) - set(outw)
assert not missing, sorted(missing)[:5]
rel = {n: ((outw[n] - R[n]).abs().mean() / R[n].abs().mean().clamp_min(1e-12)).item() for n in list(R)[:: max(1, len(R) // 12)]}
out.mkdir(parents=True, exist_ok=False)
for f in ref.iterdir():
    if f.name != 'model.safetensors':
        shutil.copy2(f, out / f.name)
save_file(outw, str(out / 'model.safetensors'), metadata={'format': 'pt'})
print(json.dumps({'tensors': len(outw), 'mean_rel_diff_vs_v4deq_sample': rel}, indent=0))
