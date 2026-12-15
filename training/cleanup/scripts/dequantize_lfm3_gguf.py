"""Dequantize the shipped v4 Q4_K_M GGUF into an HF-layout LFM3 checkpoint.

Inverse of llama.cpp 4b77dee conversion/lfm3.py: tensor names via gguf's LFM3
TensorNameMap, conv weights unsqueezed back to (out, 1, k), rope_freqs dropped
(generated at conversion). Writes two snapshot-style directories:
  <out>/f32/   exact float32 dequantized values (export base)
  <out>/snapshots/<rev>/  bfloat16 copy for MLX training (rev = first 40 hex of the GGUF sha)
Config/tokenizer/template files are copied from the audited LiquidAI snapshot.
usage: gguf_to_hf.py V4.gguf HF_BASE_SNAPSHOT MLX_INDEX_JSON OUT_DIR
"""
import hashlib, json, shutil, sys
from pathlib import Path
import numpy as np
import torch
from safetensors.torch import save_file
import gguf
from gguf.quants import dequantize

src, hf_base, mlx_index, out = map(Path, sys.argv[1:5])
sha = hashlib.sha256(src.read_bytes()).hexdigest()
rev = sha[:40]
reader = gguf.GGUFReader(str(src))
arch_field = reader.fields["general.architecture"]
arch = bytes(arch_field.parts[arch_field.data[0]]).decode()
assert arch == "lfm3", arch
n_layers = int(reader.fields["lfm3.block_count"].parts[-1][0])
tmap = gguf.get_tensor_name_map(gguf.MODEL_ARCH.LFM3, n_layers)

# HF names actually used by the audited checkpoint (strip MLX prefixes/suffixes).
want = set()
for name in json.loads(mlx_index.read_text())["weight_map"]:
    name = name.removeprefix("language_model.")
    for suf in (".scales", ".biases"):
        if name.endswith(suf):
            name = name[: -len(suf)] + ".weight"
    want.add(name)

reverse = {}
for hf_key, (_, gg) in tmap.mapping.items():
    reverse.setdefault(gg, []).append(hf_key)

tensors32, report = {}, []
for t in reader.tensors:
    base, _, suffix = t.name.rpartition(".")
    if t.name == "rope_freqs.weight":
        continue
    cands = [k + "." + suffix for k in reverse.get(base, [])]
    hits = [c for c in cands if c in want]
    if len(hits) != 1:
        raise SystemExit(f"cannot map {t.name}: candidates {cands[:6]} hits {hits}")
    hf = hits[0]
    arr = dequantize(t.data, t.tensor_type).astype(np.float32)
    shape = tuple(int(x) for x in reversed(t.shape))
    arr = arr.reshape(shape)
    if "conv.conv" in hf:
        arr = arr[:, None, :]
    tensors32[hf] = torch.from_numpy(np.ascontiguousarray(arr))
    report.append({"gguf": t.name, "hf": hf, "type": t.tensor_type.name, "shape": list(arr.shape)})

missing = sorted(want - set(tensors32) - {"lm_head.weight"})
if missing:
    raise SystemExit(f"missing tensors: {missing[:10]}")

out.mkdir(parents=True, exist_ok=False)
copy = ["config.json", "generation_config.json", "tokenizer.json", "tokenizer_config.json",
        "special_tokens_map.json", "chat_template.jinja", "LICENSE"]
f32 = out / "f32"
snap = out / "snapshots" / rev
for d in (f32, snap):
    d.mkdir(parents=True)
    for name in copy:
        if (hf_base / name).exists():
            shutil.copy2(hf_base / name, d / name)
save_file(tensors32, str(f32 / "model.safetensors"), metadata={"format": "pt"})
save_file({k: v.to(torch.bfloat16) for k, v in tensors32.items()}, str(snap / "model.safetensors"), metadata={"format": "pt"})
types = {}
for r in report:
    types[r["type"]] = types.get(r["type"], 0) + 1
meta = {"source_gguf": str(src), "source_sha256": sha, "revision_id": rev, "tensors": len(report),
        "tensor_types": types, "hf_base": str(hf_base), "map": report}
(out / "provenance.json").write_text(json.dumps(meta, indent=1))
print(json.dumps({"rev": rev, "tensors": len(report), "types": types}))
# Embedded chat template for comparison with the HF template.
tpl = reader.fields.get("tokenizer.chat_template")
if tpl is not None:
    (out / "gguf_chat_template.jinja").write_text(bytes(tpl.parts[tpl.data[0]]).decode())
