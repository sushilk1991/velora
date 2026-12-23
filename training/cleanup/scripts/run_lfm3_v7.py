"""Tune sparse, tied v4 embedding rows and export them without rebuilding the backbone."""
import argparse
import ctypes
import json
import math
from pathlib import Path
import shutil
import time
from types import SimpleNamespace

from prepare_lfm3_v7 import CLEANUP
from cleanup import evaluation
from cleanup.data import digest, read
from cleanup.lfm3_compat import SOURCE_REPO_PATH, lfm3_architecture
from cleanup.optimization import make_optimizer, schedule_value
from cleanup.provenance import load_local_snapshot
from cleanup.training import encode_example

PORT = CLEANUP.parents[1] / SOURCE_REPO_PATH
V4 = '1b3716520b13517485335da2aefbaeebe5d047173ab12f5b191e129e680eb1fa'
BF16 = '11d6ddb0fd0deef25772cd5fc0b2315dab3b703d60c7a6103c6f8747386b3cd5'
TRAIN = '26a4ba36d8dd5b94aa52321a1b3ec154f5baa63c0c89132c3bc401ed8cdf5fc6'
NUMERIC_TRAIN = 'ffdd0657b367d06987012f6637ca4e43702b91e00a82605cb5ec306d9fe76c2e'
# Subwords from the cleanup system message and the JSON keys romanize,
# vocabulary and transcript. No extra prompt tokens or runtime logic.
PIECES = (' faith', 'fully', 'orre', ' preserve', ' supplied', ' edits', ' Output',
          'roman', 'voc', 'abulary', 'trans', 'cript')


def first_difference(chosen, rejected):
    for i, (good, bad) in enumerate(zip(chosen, rejected)):
        if good != bad:
            return i, good, bad
    raise ValueError('contrast must diverge before or at EOS')


def train(args):
    import mlx.core as mx
    import mlx.nn as nn
    expected = NUMERIC_TRAIN if args.resume_rows else TRAIN
    if digest(args.data) != expected or digest(args.base / 'model.safetensors') != BF16:
        raise ValueError('unrecognized training corpus or v4 snapshot')
    # Variable prompt lengths otherwise let MLX retain many large activation buffers.
    mx.set_cache_limit(512 * 1024 * 1024)
    rows = read(args.data)
    model, tok = load_local_snapshot(str(args.base))
    ids = [tok.encode(s, add_special_tokens=False) for s in PIECES]
    if any(len(i) != 1 for i in ids):
        raise ValueError('unexpected tokenization')
    ids = [i[0] for i in ids]
    index = mx.array(ids)
    embed = model.model.embed_tokens
    initial = embed.weight[index].astype(mx.float32)
    if args.resume_rows:
        earlier = mx.load(str(args.resume_rows))
        if earlier['ids'].tolist() != ids:
            raise ValueError('incompatible first pass')
        initial = earlier['weights'].astype(mx.float32)
    delta = mx.zeros_like(initial)
    grad = mx.zeros_like(delta)
    updates = math.ceil(len(rows) / 4)
    peak = 0.0001 if args.resume_rows else 0.0006
    opt = make_optimizer(lambda step: schedule_value(step, peak=peak, total_updates=updates,
                                                     warmup_updates=12, cosine=True, backend=mx), 1.0)

    def loss(change, tokens, offset, contrast):
        # Only gather differentiable rows. Avoid a full vocabulary-sized gradient.
        x = tokens[:, :-1]
        selected = (initial + change).astype(embed.weight.dtype)
        mask = x[..., None] == index
        inputs = mx.where(mx.any(mask, axis=-1, keepdims=True),
                          selected[mx.argmax(mask.astype(mx.int32), axis=-1)], embed(x))
        h = model.model(x, input_embeddings=inputs)[0, offset - 1:]
        logits = embed.as_linear(h)
        logits[:, index] = h @ selected.T
        logits = logits.astype(mx.float32)
        ce = nn.losses.cross_entropy(logits, tokens[0, offset:]).sum()
        if contrast:
            i, good, bad = contrast
            ce = ce + 2 * mx.logaddexp(0., 2. + logits[i, bad] - logits[i, good])
        return ce / (tokens.shape[1] - offset)

    args.out.mkdir(parents=True, exist_ok=False)
    started = time.monotonic()
    value_grad = mx.value_and_grad(loss)
    running = []
    for n, row in enumerate(rows, 1):
        tokens, offset = encode_example(tok, row, 4096)
        contrast = None
        if 'rejected' in row:
            rejected = list(tok.encode(row['rejected'], add_special_tokens=False)) + [tok.eos_token_id]
            contrast = first_difference(tokens[offset:], rejected)
        value, g = value_grad(delta, mx.array([tokens]), offset, contrast)
        grad = grad + g
        if n % 4 == 0 or n == len(rows):
            delta = opt.apply_gradients({'d': grad / ((n - 1) % 4 + 1)}, {'d': delta})['d']
            grad = mx.zeros_like(delta)
        mx.eval(value, grad, delta, opt.state)
        running.append(value.item())
        if not math.isfinite(running[-1]):
            raise ValueError('nonfinite loss')
        if n == 1 or n % 100 == 0 or n == len(rows):
            print(n, 'loss', sum(running) / len(running), 'seconds', round(time.monotonic() - started, 2),
                  'delta_rms', mx.sqrt(mx.mean(delta ** 2)).item(), flush=True)
            running.clear()
    if not mx.all(mx.isfinite(delta)).item():
        raise ValueError('nonfinite embedding update')
    trained = (initial + delta).astype(mx.bfloat16)
    mx.save_safetensors(str(args.out / 'rows.safetensors'), {'ids': index, 'weights': trained})
    weights = mx.load(str(args.base / 'model.safetensors'))
    weights['model.embed_tokens.weight'][index] = trained
    snapshot = args.out / 'snapshots' / digest(args.out / 'rows.safetensors')[:40]
    snapshot.mkdir(parents=True)
    for path in args.base.iterdir():
        if path.suffix in ('.json', '.jinja') or path.name == 'LICENSE':
            shutil.copyfile(path, snapshot / path.name)
    mx.save_safetensors(str(snapshot / 'model.safetensors'), weights, metadata={'format': 'pt'})
    print(snapshot, digest(snapshot / 'model.safetensors'))


def export(args):
    import gguf
    import mlx.core as mx
    import numpy as np
    if digest(args.gguf) != V4:
        raise ValueError('expected the shipped v4 GGUF')
    data = mx.load(str(args.rows))
    ids = np.array(data['ids'])
    values = np.array(data['weights'].astype(mx.float32))
    if (ids.shape != (len(PIECES),) or not np.issubdtype(ids.dtype, np.integer)
            or len(np.unique(ids)) != len(ids) or np.any(ids < 0) or np.any(ids >= 128000)):
        raise ValueError('invalid embedding indices')
    if values.shape != (len(ids), 2048) or not np.isfinite(values).all():
        raise ValueError('invalid embedding shape or values')
    quant = ctypes.CDLL(str(args.library.resolve())).ggml_quantize_chunk
    quant.restype = ctypes.c_size_t
    quant.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p,
                      ctypes.c_int64, ctypes.c_int64, ctypes.c_int64, ctypes.c_void_p]
    with args.gguf.open('rb') as src, args.out.open('xb') as dest:
        shutil.copyfileobj(src, dest)
    reader = gguf.GGUFReader(args.out, mode='r+')
    table = next(t for t in reader.tensors if t.name == 'token_embd.weight')
    if table.tensor_type != gguf.GGMLQuantizationType.Q6_K:
        raise ValueError('expected Q6_K embeddings in mixed Q4_K_M')
    packed = np.empty_like(table.data[ids])
    size = quant(int(table.tensor_type), values.ctypes.data, packed.ctypes.data,
                 0, len(ids), values.shape[1], None)
    if size != packed.nbytes:
        raise ValueError('unexpected quantized size')
    table.data[ids] = packed
    reader.data.flush()
    print(args.out, digest(args.out), 'updated bytes', size)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    for command, options in [('train', ['base', 'data']), ('export', ['gguf', 'rows', 'library']),
                             ('eval', ['base', 'data'])]:
        sub = commands.add_parser(command)
        if command == 'train':
            sub.add_argument('--resume-rows', type=Path, help='v7 rows for numeric refinement')
        for key in options + ['out']:
            sub.add_argument('--' + key, type=Path, required=True)
    args = parser.parse_args()
    if args.command == 'export':
        export(args)
        return
    with lfm3_architecture(PORT):
        if args.command == 'train':
            train(args)
        else:
            import mlx.core as mx
            mx.set_cache_limit(512 * 1024 * 1024)
            evaluation.run(SimpleNamespace(base=str(args.base), base_revision=args.base.name,
                                           data=str(args.data), adapter=None, max_tokens=1024,
                                           out=str(args.out)))


if __name__ == '__main__':
    main()
