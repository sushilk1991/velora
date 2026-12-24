"""Native Metal prefill and decode, and a packed FP16 audio tower, for Qwen3-ASR.

MLX still loads the model, encodes the audio and embeds the prompt.
native/metal_qwen3 (see decoder.h) then prefills that prompt, on the GPUs
where it beats MLX at that, and generates every token on Metal. The native
decoder accepts only the 1.7B affine 4-bit group-64 checkpoint; every other
model prefills and decodes on MLX.

MLX is imported inside the functions that need it, so importing this module
(and stt.py) loads no model code.
"""

from __future__ import annotations

import ctypes as ct
import functools
import json
import os
import re
import threading
from collections.abc import Callable, Iterable
from pathlib import Path
from typing import Any
from weakref import finalize

import numpy as np

from .repetition import loop_cut

ENV_FLAG = "VELORA_QWEN3_METAL"
LIBRARY_NAME = "libmetal_qwen3.dylib"
SHADER_NAME = "decoder.metal"
MAX_HOTWORDS = 24
MAX_HOTWORD_CHARS = 100
# Mel extraction and the conv frontend need a full second of samples.
MIN_SAMPLES = 16_000
_VOCAB = 151_936
# GPU generations where native prefill measured faster than MLX: M4 (g16), 2 to
# 5 times. On an M5 Pro (g17) MLX uses the neural accelerators and is twice as
# fast as native; M1 to M3 are unmeasured. Both keep the MLX prefill.
_NATIVE_PREFILL_GPUS = frozenset({"16"})
_QUANTIZATION = {"bits": 4, "group_size": 64, "mode": "affine"}
# (section, key, value) the native kernels are written for.
_ARCHITECTURE = (
    ("text_config", "num_hidden_layers", 28),
    ("text_config", "hidden_size", 2048),
    ("text_config", "num_attention_heads", 16),
    ("text_config", "num_key_value_heads", 8),
    ("text_config", "head_dim", 128),
    ("text_config", "rms_norm_eps", 1e-6),
    ("text_config", "rope_theta", 1_000_000),
    ("text_config", "tie_word_embeddings", True),
    ("text_config", "hidden_act", "silu"),
    ("audio_config", "d_model", 1024),
    ("audio_config", "encoder_attention_heads", 16),
)


def enabled() -> bool:
    """False only for VELORA_QWEN3_METAL=0: stock tower and mlx-audio token stream."""
    return os.environ.get(ENV_FLAG, "1").strip() != "0"


@functools.cache
def native_prefill_is_faster() -> bool:
    import mlx.core as mx

    gpu = re.match(r"applegpu_g(\d+)", str(mx.device_info().get("architecture", "")))
    return gpu is not None and gpu[1] in _NATIVE_PREFILL_GPUS


def sanitize_hotwords(terms: Iterable[Any]) -> list[str]:
    """Up to 24 distinct terms of at most 100 characters.

    A term containing `<|` is dropped: it could spell a special token, and the
    prompt is split at the first audio token.
    """
    if isinstance(terms, str):
        terms = [terms]
    unique: dict[str, str] = {}
    for term in terms:
        term = str(term).strip()
        if term and len(term) <= MAX_HOTWORD_CHARS and "<|" not in term:
            unique.setdefault(term.casefold(), term)
        if len(unique) == MAX_HOTWORDS:
            break
    return list(unique.values())


def finite_audio(audio: Any) -> np.ndarray:
    """`audio` as float32 with NaN silenced and infinities at full scale."""
    samples = np.asarray(audio, dtype=np.float32)
    if samples.size and not np.isfinite(samples).all():
        samples = np.nan_to_num(samples, nan=0.0, posinf=1.0, neginf=-1.0)
    return samples


def pad_to_minimum(audio: np.ndarray) -> np.ndarray:
    """Zero-pad a clip shorter than one second, as stock generate() does."""
    if len(audio) >= MIN_SAMPLES:
        return audio
    return np.pad(audio, (0, MIN_SAMPLES - len(audio)))


def metal_decoder_problem(snapshot: str | os.PathLike[str]) -> str | None:
    """Why the native decoder cannot run this snapshot; None when it can."""
    root = Path(snapshot)
    try:
        config = json.loads((root / "config.json").read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:  # missing, unreadable, not UTF-8, not JSON
        return f"config.json is unreadable ({type(exc).__name__})"
    if not isinstance(config, dict):
        return "config.json is not an object"
    if config.get("quantization") != _QUANTIZATION:
        return "weights are not affine 4-bit with group size 64"
    thinker = config.get("thinker_config")
    for section, key, expected in _ARCHITECTURE:
        values = thinker.get(section) if isinstance(thinker, dict) else None
        actual = values.get(key) if isinstance(values, dict) else None
        # `True == 1` in Python; the checkpoint must hold the same JSON type.
        if isinstance(actual, bool) != isinstance(expected, bool) or actual != expected:
            return f"{section}.{key} is {actual!r}, not {expected!r}"
    if not (root / "model.safetensors").is_file():
        return "model.safetensors is missing"
    return None


def supports_metal_decoder(snapshot: str | os.PathLike[str]) -> bool:
    return metal_decoder_problem(snapshot) is None


def native_assets() -> tuple[Path, Path] | None:
    """(library, shader source) of the native decoder, or None if not installed.

    The app exports its Resources/native as VELORA_NATIVE_BINARY_DIR. A source
    checkout builds the library into build/native and keeps the shader in
    native/metal_qwen3.
    """
    repo = Path(__file__).resolve().parents[3]
    directories = [repo / "build" / "native"]
    explicit = os.environ.get("VELORA_NATIVE_BINARY_DIR")
    if explicit:
        directories.insert(0, Path(explicit).expanduser())
    for directory in directories:
        library = directory / LIBRARY_NAME
        if not library.is_file():
            continue
        for shader in (directory / SHADER_NAME, repo / "native" / "metal_qwen3" / SHADER_NAME):
            if shader.is_file():
                return library, shader
    return None


class MetalDecoder:
    """One native decoder handle. Calls into it and close() are serialized."""

    def __init__(self, snapshot: str | os.PathLike[str], eos: Iterable[int],
                 library: str | os.PathLike[str], shader: str | os.PathLike[str]) -> None:
        lib = ct.CDLL(os.fspath(library))
        pointer, integer = ct.c_void_p, ct.c_int
        lib.qasr_create.argtypes = [ct.c_char_p, ct.c_char_p]
        lib.qasr_create.restype = pointer
        lib.qasr_destroy.argtypes = [pointer]
        lib.qasr_destroy.restype = None
        lib.qasr_error.argtypes = []
        lib.qasr_error.restype = ct.c_char_p
        lib.qasr_prefill.argtypes = [pointer, pointer, integer, integer, pointer, pointer]
        lib.qasr_prefill.restype = integer
        lib.qasr_decode.argtypes = [pointer, pointer, integer, integer, pointer, integer,
                                    pointer, integer, pointer]
        lib.qasr_decode.restype = integer
        self._lib = lib
        self._lock = threading.RLock()  # generate() holds it across both calls
        self._eos = np.array(sorted({int(token) for token in eos}), dtype=np.int32)
        self.handle: int | None = lib.qasr_create(os.fsencode(snapshot), os.fsencode(shader))
        if not self.handle:
            raise RuntimeError(self._last_error())
        # Only for a decoder dropped without close(); close() detaches it.
        self._finalizer = finalize(self, lib.qasr_destroy, self.handle)

    def _last_error(self) -> str:
        # Per thread in the library: read it on the thread whose call failed.
        return (self._lib.qasr_error() or b"").decode("utf-8", "replace") or "native decoder failed"

    def generate(self, prompt: Any, last: int, limit: int) -> list[int]:
        """Up to `limit` greedy tokens after `prompt` and the token `last`.

        `prompt` holds BF16 embeddings [1, length, 2048] of every prompt
        position but the last. Stock generate() prefills the last one alone,
        and one pass over all of them can round a near-tied token the other
        way, so `last` is the first decode step here.
        """
        with self._lock:
            self.prefill(prompt, limit + 1)
            return self.decode(None, last, limit + 1)[1:]

    def prefill(self, prompt: Any, limit: int, *, return_state: bool = False) -> Any:
        """Prefill `prompt` on the GPU with room for `limit` steps; the next token.

        With return_state: (token, KV, logits), copied out for parity checks.
        """
        import mlx.core as mx

        if prompt.dtype != mx.bfloat16 or prompt.ndim != 3 or prompt.shape[::2] != (1, 2048):
            raise ValueError("Expected BF16 prompt embeddings [1, length, 2048]")
        length = prompt.shape[1]
        raw = np.ascontiguousarray(prompt.view(mx.uint16))
        kv = np.empty((56, 1, 8, length, 128), dtype=np.uint16) if return_state else None
        logits = np.empty(_VOCAB, dtype=np.uint16) if return_state else None
        with self._lock:
            token = self._check(self._lib.qasr_prefill(
                self._open(), raw.ctypes.data, length, limit,
                kv.ctypes.data if kv is not None else None,
                logits.ctypes.data if logits is not None else None))
        if not return_state:
            return token
        return token, mx.array(kv).view(mx.bfloat16), mx.array(logits).view(mx.bfloat16)

    def decode(self, cache: list[Any] | None, first: int, limit: int, *,
               return_logits: bool = False) -> Any:
        """Greedy tokens starting with `first`, after the last prefill() or `cache`.

        An MLX `cache` is copied in and never advanced. With return_logits the
        result is instead the BF16 logits of the last step (limit should be 1).
        """
        import mlx.core as mx

        length, raw = 0, None
        if cache is not None:
            length = cache[0].offset
            kv = mx.stack([array for layer in cache for array in layer.state])
            if kv.dtype != mx.bfloat16 or kv.shape != (56, 1, 8, length, 128):
                raise ValueError("Expected 28 layers of BF16 Qwen3-ASR KV")
            raw = np.ascontiguousarray(kv.view(mx.uint16))
        out = np.empty(limit, dtype=np.int32)
        logits = np.empty(_VOCAB, dtype=np.uint16) if return_logits else None
        with self._lock:
            count = self._check(self._lib.qasr_decode(
                self._open(), raw.ctypes.data if raw is not None else None, length, int(first),
                self._eos.ctypes.data, len(self._eos), out.ctypes.data, limit,
                logits.ctypes.data if logits is not None else None))
        if logits is not None:
            if not count:
                raise ValueError("No forward pass for EOS")
            return mx.array(logits).view(mx.bfloat16)
        return out[:count].tolist()

    def _open(self) -> int:
        if not self.handle:
            raise RuntimeError("Metal decoder is closed")
        return self.handle

    def _check(self, result: int) -> int:
        if result < 0:
            raise RuntimeError(self._last_error())
        return result

    def close(self) -> None:
        """Free the native decoder now. Safe to call twice and from any thread."""
        with self._lock:
            handle, self.handle = self.handle, None
            if handle:
                self._finalizer.detach()
                self._lib.qasr_destroy(handle)


class _PackedAttention:
    """One QKV projection for an audio layer. Keeps its mask and output layer."""

    def __init__(self, attention: Any, heads: int, head_dim: int) -> None:
        import mlx.core as mx

        parts = (attention.q_proj, attention.k_proj, attention.v_proj)
        self.weight = mx.concatenate([part.weight for part in parts])
        self.bias = mx.concatenate([part.bias for part in parts])
        self.out = attention.out_proj
        self.heads = heads
        self.head_dim = head_dim
        self.scale = head_dim ** -0.5
        self._mx = mx

    def __call__(self, x: Any, mask: Any = None) -> Any:
        mx = self._mx
        batch, length, _ = x.shape
        projected = mx.addmm(self.bias, x, self.weight.T)
        q, k, v = (
            part.reshape(batch, length, self.heads, self.head_dim).transpose(0, 2, 1, 3)
            for part in mx.split(projected, 3, -1))
        y = mx.fast.scaled_dot_product_attention(q, k, v, scale=self.scale, mask=mask)
        return self.out(y.transpose(0, 2, 1, 3).reshape(x.shape))


def pack_audio_tower(tower: Any) -> Callable[[Any, Any], Any] | None:
    """Convert `tower` in place to FP16 with one QKV projection per layer.

    Returns its encoder, (mel, mask) -> features, or None with the tower
    untouched when a layer is not the plain attention this packs. If it
    raises, the tower may be half converted: reload the model.
    """
    import mlx.core as mx
    import mlx.nn as nn

    config = getattr(tower, "config", None)
    heads = getattr(config, "encoder_attention_heads", None)
    width = getattr(config, "d_model", None)
    layers = getattr(tower, "layers", None)
    positions = getattr(tower, "max_source_positions", None)
    if not (isinstance(heads, int) and isinstance(width, int) and heads > 0
            and width % heads == 0 and isinstance(layers, list) and layers
            and isinstance(positions, int)
            and callable(getattr(tower, "positional_embedding", None))):
        return None
    for layer in layers:
        attention = getattr(layer, "self_attn", None)
        for name in ("q_proj", "k_proj", "v_proj", "out_proj"):
            projection = getattr(attention, name, None)
            if (type(projection) is not nn.Linear or "bias" not in projection
                    or projection.weight.shape != (width, width)):
                return None

    tower.set_dtype(mx.float16)
    table = tower.positional_embedding(positions).astype(mx.float16)
    packed = [_PackedAttention(layer.self_attn, heads, width // heads) for layer in layers]
    mx.eval(tower.parameters(), table, [(attention.weight, attention.bias)
                                         for attention in packed])
    # Nothing above changed how the tower computes; swap the layers only now.
    tower.positional_embedding = lambda length: table[:length]
    for layer, attention in zip(layers, packed):
        layer.self_attn = attention
    return lambda mel, mask: tower(mel.astype(mx.float16), mask)


def mlx_tokens(model: Any, token: Any, cache: list[Any], limit: int,
               eos: frozenset[int]) -> list[int]:
    """Greedy decode on MLX from the prefill's first `token`."""
    import mlx.core as mx

    mx.async_eval(token)
    tokens: list[int] = []
    for _ in range(limit):
        # Keep one token in flight across the scalar EOS check.
        following = mx.argmax(model(token[:, None], cache=cache)[:, -1, :], axis=-1)
        mx.async_eval(following)
        value = token.item()
        if value in eos:
            break
        tokens.append(value)
        if loop_cut(tokens) is not None:
            break
        token = following
    return tokens
