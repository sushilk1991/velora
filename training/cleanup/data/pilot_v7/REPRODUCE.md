# Reproduce the public v7 experiment

Run from the repository root on the Mac mini. Use a fresh directory for each run.
The original artifacts live in `/Volumes/Extreme/velora-models/lfm3-v7`.
The v6 archive supplies the dequantized training base and two comparison models.
No archived training text or owner data is needed.

## Tools and weights

```sh
export W=/Volumes/Extreme/scratch/velora-lfm3-v7-repro
export V=/Volumes/Extreme/velora-models/lfm3-v6
export D="$W/results"
mkdir -p "$W"
touch "$W/.disposable"
export UV_CACHE_DIR="$W/uv-cache"
export PYTHONDONTWRITEBYTECODE=1
uv venv --python 3.12 "$W/env"
export PATH="$W/env/bin:$PATH"
baton status --json
baton run --lane install -- uv pip install --python "$W/env/bin/python" \
  mlx==0.32.4 mlx-lm==0.32.2 transformers==5.22.1 numpy==2.5.5 \
  torch==2.16.0 sentencepiece protobuf requests pyyaml pytest
gh-axi release download models-lfm3-v4 --pattern velora-lfm3-q4_k_m.gguf --dir "$W"
curl -fLsS --retry 3 https://codeload.github.com/ggml-org/llama.cpp/tar.gz/4b77dee0524c64b8471869232e2958bd9589607d -o "$W/source.tgz"
mkdir "$W/llama.cpp"
tar xf "$W/source.tgz" -C "$W/llama.cpp" --strip-components=1
baton run --lane build -- cmake -S native/cleanup -B "$W/build" \
  -DLLAMA_SOURCE="$W/llama.cpp" -DCMAKE_BUILD_TYPE=Release
baton run --lane build -- cmake --build "$W/build" --target velora-cleanup-native -j6
baton run --lane build -- clang++ -dynamiclib \
  -Wl,-force_load,"$W/build/llama-build/ggml/src/libggml-base.a" -o "$W/quant.dylib"
export PYTHONPATH="$W/llama.cpp/gguf-py"
```

CMake verifies the unpacked source tree against `native/cleanup/UPSTREAM.json`.
The training script checks the archived BF16 weight file against
`11d6ddb0fd0deef25772cd5fc0b2315dab3b703d60c7a6103c6f8747386b3cd5`.
The archived snapshot was built with `dequantize_lfm3_gguf.py` from the same v4 file.

## Data and comparison

```sh
S=training/cleanup/scripts
python "$S/prepare_lfm3_v7.py" "$D"
(cd training/cleanup && baton run --lane auto -- python -m pytest -q)
benchmark_gguf() {
  PYTHONPATH=training/cleanup baton run --lane ml -- python native/cleanup/benchmark.py \
    --binary "$W/build/velora-cleanup-native" --model "$1" --sha256 "$2" \
    --data "$D/eval.jsonl" --out "$D/$3.jsonl" --limit 1859 --context 8192 \
    --research-long-context --bounded-swa --prefill-batch 512 --copy-draft \
    --draft-max 8 --prefix-cache --deadline-ms 120000 --max-output-tokens 1024 --max-tokens 1024
}
benchmark_gguf "$W/velora-lfm3-q4_k_m.gguf" \
  1b3716520b13517485335da2aefbaeebe5d047173ab12f5b191e129e680eb1fa v4
benchmark_gguf "$V/gguf/velora-lfm3-v6b-q4_k_m.gguf" \
  97d795468b338cf3c742c52bc8f0a2ea35a61f8f0d32543c7a4b435efae54c27 v6b
benchmark_gguf "$V/gguf/velora-lfm3-v6c-q4_k_m.gguf" \
  207550836e300c94880d37062cfbedbd49348a625925025770c452fa1dffe8d5 v6c
```

## Train, export and evaluate

```sh
runner="$S/run_lfm3_v7.py"
gguf="$D/velora-lfm3-v7-q4_k_m.gguf"
baton run --lane ml -- python -u "$runner" train \
  --base "$V/base/v4deq-bf16-training-base" --data "$D/train.jsonl" --out "$D/v7"
baton run --lane ml -- python "$runner" export --gguf "$W/velora-lfm3-q4_k_m.gguf" \
  --rows "$D/v7/rows.safetensors" --library "$W/quant.dylib" --out "$gguf"
benchmark_gguf "$gguf" "$(shasum -a 256 "$gguf" | cut -d' ' -f1)" v7
baton run --lane ml -- python -u "$runner" eval --base "$D"/v7/snapshots/* \
  --data "$D/eval.jsonl" --out "$D/mlx.jsonl"
gguf="$D/velora-lfm3-v7b-q4_k_m.gguf"
baton run --lane ml -- python -u "$runner" train \
  --base "$V/base/v4deq-bf16-training-base" --resume-rows "$D/v7/rows.safetensors" \
  --data "$D/numbers.jsonl" --out "$D/v7b"
baton run --lane ml -- python "$runner" export --gguf "$W/velora-lfm3-q4_k_m.gguf" \
  --rows "$D/v7b/rows.safetensors" --library "$W/quant.dylib" --out "$gguf"
benchmark_gguf "$gguf" "$(shasum -a 256 "$gguf" | cut -d' ' -f1)" v7b
baton run --lane ml -- python -u "$runner" eval --base "$D"/v7b/snapshots/* \
  --data "$D/eval.jsonl" --out "$D/mlxb.jsonl"
rev=1b3716520b13517485335da2aefbaeebe5d04717
mkdir -p "$W/snapshots"
ln -s "$V/base/v4deq-bf16-training-base" "$W/snapshots/$rev"
baton run --lane ml -- python -u "$runner" eval --base "$W/snapshots/$rev" \
  --data "$D/eval.jsonl" --out "$D/v4mlx.jsonl"
python "$S/score_lfm3_v7.py" "$D/eval.jsonl" "$D"/{v4mlx,mlx,mlxb}.jsonl
python "$S/score_lfm3_v7.py" "$D/eval.jsonl" "$D"/{mlx,v7}.jsonl
python "$S/score_lfm3_v7.py" "$D/eval.jsonl" "$D"/{mlxb,v7b}.jsonl
python "$S/score_lfm3_v7.py" "$D/eval.jsonl" "$D"/{v4,v4mlx,v6b,v6c,mlx,v7,mlxb,v7b}.jsonl
```

The first prediction file is the reference for exact agreement. Each call replaces
the corresponding `.scores.json` summaries. Keep the full native metadata for
protocol checks. The quality scorer rejects incomplete or reordered runs and
scores any unsuccessful generation as empty. Compare the MLX and GGUF passes
as end-to-end systems. They also differ in math kernels, precision and decoding
implementation, so their output differences cannot be attributed solely to
embedding quantization.
