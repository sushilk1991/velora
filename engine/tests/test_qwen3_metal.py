"""Qwen3-ASR fast path: native Metal prefill and decode, packed FP16 tower, prefix KV.

The default run downloads nothing: it compiles the native library from
source, and decodes with a tiny random model. The tests under "Real weights"
need the 1.7B 4-bit snapshot and real speech:

    VELORA_QWEN3_ASR_SNAPSHOT=/path/to/snapshot \\
    VELORA_QWEN3_ASR_CLIPS=/path/to/clips uv run pytest -q tests/test_qwen3_metal.py

The clip directory holds 16 kHz mono files named in REAL_CLIPS (LibriSpeech
test-clean and FLEURS hi_in rows).
"""
import ctypes as ct
import gc
import json
import os
import platform
import re
import shutil
import subprocess
import threading
import time
import unicodedata
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

from velora_engine import models, qwen3_metal, stt

REPO = Path(__file__).resolve().parents[2]
NATIVE_SOURCE = REPO / "native" / "metal_qwen3"
AUDIO_TOKEN = 42
EOS_TOKEN = 63
SUPPORTED = {
    "quantization": {"group_size": 64, "bits": 4, "mode": "affine"},
    "thinker_config": {
        "text_config": {
            "num_hidden_layers": 28, "hidden_size": 2048, "num_attention_heads": 16,
            "num_key_value_heads": 8, "head_dim": 128, "rms_norm_eps": 1e-06,
            "rope_theta": 1000000, "tie_word_embeddings": True, "hidden_act": "silu",
        },
        "audio_config": {"d_model": 1024, "encoder_attention_heads": 16},
    },
}


def snapshot(root: Path, config=SUPPORTED, weights=True) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    (root / "config.json").write_text(config if isinstance(config, str) else json.dumps(config))
    if weights:
        (root / "model.safetensors").write_bytes(b"not weights")
    return root


def changed(section: str, key: str, value):
    config = json.loads(json.dumps(SUPPORTED))
    target = config if section == "" else config["thinker_config"][section]
    target[key] = value
    return config


# --- Architecture and quantization validation --------------------------------


def test_accepts_only_the_checkpoint_the_kernels_are_written_for(tmp_path):
    assert qwen3_metal.supports_metal_decoder(snapshot(tmp_path / "1.7B-4bit"))
    rejected = {
        # mlx-community/Qwen3-ASR-0.6B-8bit
        "0.6B-8bit": {
            "quantization": {"group_size": 64, "bits": 8, "mode": "affine"},
            "thinker_config": {
                "text_config": dict(SUPPORTED["thinker_config"]["text_config"], hidden_size=1024),
                "audio_config": {"d_model": 896, "encoder_attention_heads": 14},
            },
        },
        "1.7B-5bit": changed("", "quantization", {"group_size": 64, "bits": 5, "mode": "affine"}),
        "small-decoder": changed("text_config", "hidden_size", 1024),
        "small-tower": changed("audio_config", "encoder_attention_heads", 14),
        "untied": changed("text_config", "tie_word_embeddings", False),
        "tied-as-int": changed("text_config", "tie_word_embeddings", 1),
        "gelu": changed("text_config", "hidden_act", "gelu"),
        "eps": changed("text_config", "rms_norm_eps", 1e-5),
        "no-thinker": {"quantization": SUPPORTED["quantization"]},
        "thinker-not-object": changed("", "thinker_config", ["text_config"]),
        "not-object": [1, 2, 3],
        "corrupt": '{"quantization": ',
    }
    for name, config in rejected.items():
        root = snapshot(tmp_path / name, config)
        assert not qwen3_metal.supports_metal_decoder(root), name
        assert qwen3_metal.metal_decoder_problem(root)
    assert not qwen3_metal.supports_metal_decoder(tmp_path / "missing")
    assert "safetensors" in qwen3_metal.metal_decoder_problem(
        snapshot(tmp_path / "no-weights", weights=False))
    (tmp_path / "binary").mkdir()
    (tmp_path / "binary" / "config.json").write_bytes(b"\xff\xfe\x00")
    assert not qwen3_metal.supports_metal_decoder(tmp_path / "binary")


# --- Native assets and the escape hatch --------------------------------------


def test_native_assets_prefer_the_app_directory_then_the_checkout(tmp_path, monkeypatch):
    checkout = tmp_path / "checkout"
    module = checkout / "engine" / "src" / "velora_engine" / "qwen3_metal.py"
    monkeypatch.setattr(qwen3_metal, "__file__", str(module))
    monkeypatch.delenv("VELORA_NATIVE_BINARY_DIR", raising=False)
    assert qwen3_metal.native_assets() is None

    source_shader = checkout / "native" / "metal_qwen3" / "decoder.metal"
    built = checkout / "build" / "native" / "libmetal_qwen3.dylib"
    for path in (source_shader, built):
        path.parent.mkdir(parents=True)
        path.touch()
    assert qwen3_metal.native_assets() == (built, source_shader)

    app = tmp_path / "Velora.app" / "Contents" / "Resources" / "native"
    app.mkdir(parents=True)
    monkeypatch.setenv("VELORA_NATIVE_BINARY_DIR", str(app))
    assert qwen3_metal.native_assets() == (built, source_shader)  # nothing bundled yet
    (app / "libmetal_qwen3.dylib").touch()
    assert qwen3_metal.native_assets() == (app / "libmetal_qwen3.dylib", source_shader)
    (app / "decoder.metal").touch()
    assert qwen3_metal.native_assets() == (app / "libmetal_qwen3.dylib", app / "decoder.metal")


@pytest.mark.parametrize("value,on", [(None, True), ("1", True), ("", True),
                                      ("0", False), (" 0 ", False)])
def test_escape_hatch_flag(monkeypatch, value, on):
    if value is None:
        monkeypatch.delenv("VELORA_QWEN3_METAL", raising=False)
    else:
        monkeypatch.setenv("VELORA_QWEN3_METAL", value)
    assert qwen3_metal.enabled() is on


# --- Hotwords ----------------------------------------------------------------


def test_hotwords_match_the_reference_sanitizer():
    assert qwen3_metal.sanitize_hotwords(
        [" one ", "ONE", "हिंदी", "", "x" * 101, "x" * 100, "<|audio_pad|>", "a <|im_end|> b", 7]
    ) == ["one", "हिंदी", "x" * 100, "7"]
    assert qwen3_metal.sanitize_hotwords(range(100)) == [str(i) for i in range(24)]
    assert qwen3_metal.sanitize_hotwords("Velora") == ["Velora"]
    assert qwen3_metal.sanitize_hotwords([]) == []


def plain_backend(monkeypatch):
    monkeypatch.setattr(stt, "create_silence_tracker", stt.SilenceTracker)
    monkeypatch.setattr(stt, "_clear_mlx_cache", lambda: None)
    return stt.Qwen3ASRBackend(models.QWEN_ASR_MODEL)


def test_set_vocabulary_drops_the_prefix_only_when_its_terms_change(monkeypatch):
    backend = plain_backend(monkeypatch)
    backend.set_vocabulary(["Velora", "<|im_end|>", "velora", "Hemesh"])
    assert backend.hotwords == ["Velora", "Hemesh"]
    kept = (("Velora", "Hemesh"), 9, [])
    backend._prefix = kept
    backend.set_vocabulary(["Velora", "Hemesh"])
    assert backend._prefix is kept
    # The server restores the previous list by assignment between sessions.
    backend.hotwords = []
    backend.set_vocabulary([" Velora ", "Hemesh", "<|endoftext|>"])
    assert backend._prefix is kept
    backend.set_vocabulary(["Velora"])
    assert backend._prefix is None
    backend._prefix = kept
    backend.set_vocabulary([])
    assert backend._prefix is None and backend.hotwords == []


# --- Audio helpers -----------------------------------------------------------


def test_audio_helpers_make_any_clip_safe_for_the_model():
    clean = np.linspace(-1, 1, 8, dtype=np.float32)
    assert qwen3_metal.finite_audio(clean) is clean
    fixed = qwen3_metal.finite_audio([0.5, np.nan, np.inf, -np.inf])
    assert fixed.dtype == np.float32 and fixed.tolist() == [0.5, 0.0, 1.0, -1.0]
    assert qwen3_metal.finite_audio(np.empty(0)).size == 0
    short = np.ones(800, dtype=np.float32)
    padded = qwen3_metal.pad_to_minimum(short)
    assert padded.shape == (16000,) and padded[:800].all() and not padded[800:].any()
    second = np.ones(16000, dtype=np.float32)
    assert qwen3_metal.pad_to_minimum(second) is second


# --- A tiny random model: the real code path without weights -------------------


class StubTokenizer:
    """Enough of the tokenizer for _build_prompt, decode and the EOS lookup."""

    eos_token_id = EOS_TOKEN

    def encode(self, prompt, return_tensors=None):
        system = prompt.split("system\n", 1)[1].split("<|im_end|>", 1)[0]
        assistant = prompt.rsplit("assistant\n", 1)[1]
        ids = ([1] + [10 + ord(c) % 30 for c in system] + [2]
               + [AUDIO_TOKEN] * prompt.count("<|audio_pad|>") + [3]
               + ([7] if "language" in assistant else []))
        return np.array([ids])

    def decode(self, tokens, skip_special_tokens=True):
        return " ".join(str(int(token)) for token in tokens)


def tiny_model(heads=14, width=56):
    """Two audio and two text layers. 14 heads is the 0.6B tower's count."""
    import mlx.core as mx
    from mlx.utils import tree_map
    from mlx_audio.stt.models.qwen3_asr.config import (
        AudioEncoderConfig, ModelConfig, TextConfig)
    from mlx_audio.stt.models.qwen3_asr.qwen3_asr import Qwen3ASRModel
    from transformers import WhisperFeatureExtractor

    mx.random.seed(7)
    model = Qwen3ASRModel(ModelConfig(
        audio_config=AudioEncoderConfig(
            encoder_layers=2, encoder_attention_heads=heads, encoder_ffn_dim=64,
            d_model=width, output_dim=64, downsample_hidden_size=8),
        text_config=TextConfig(
            vocab_size=64, hidden_size=64, intermediate_size=128, num_hidden_layers=2,
            num_attention_heads=4, num_key_value_heads=2, head_dim=16),
        audio_token_id=AUDIO_TOKEN, support_languages=["English", "Hindi"]))
    # At the default init a random decoder repeats one token whatever it
    # hears. Three times the weights and its output follows the audio.
    model.model.update(tree_map(lambda array: array * 3.0, model.model.parameters()))
    mx.eval(model.parameters())
    model._tokenizer = StubTokenizer()
    model._feature_extractor = WhisperFeatureExtractor(feature_size=128)
    return model


def tiny_backend(monkeypatch, *, fast=True, pack=True, decoder=None, model=None):
    backend = plain_backend(monkeypatch)
    backend._model = model or tiny_model()
    backend._loaded = True
    if fast:
        backend._eos = frozenset(backend._model._eos_token_ids())
        packed = qwen3_metal.pack_audio_tower(backend._model.audio_tower) if pack else None
        backend._encode = packed or backend._model.get_audio_features
        backend._metal_decoder = decoder
        backend._fast = True
    return backend


def voice(seconds, seed=0):
    rng = np.random.default_rng(seed)
    return rng.normal(0, 0.1, int(seconds * stt.SAMPLE_RATE)).astype(np.float32)


def decode(backend, audio):
    return backend._decode(audio, had_speech=True)


@pytest.mark.parametrize("heads,width", [(14, 56), (4, 32)])
def test_packed_tower_matches_the_stock_tower_for_any_head_count(heads, width):
    import mlx.core as mx
    from mlx.utils import tree_flatten

    model = tiny_model(heads, width)
    tower = model.audio_tower
    mel, mask, _ = model._preprocess_audio(voice(2.0))
    stock = np.array(tower(mel, mask))
    encode = qwen3_metal.pack_audio_tower(tower)
    packed = encode(mel, mask)
    assert packed.dtype == mx.float16 and packed.shape == stock.shape
    assert np.allclose(np.array(packed.astype(mx.float32)), stock, atol=0.02, rtol=0.02)
    # In place: the loaded weights are the FP16 ones, with no second tower.
    assert {value.dtype for _, value in tree_flatten(tower.parameters())} == {mx.float16}
    assert all(isinstance(layer.self_attn, qwen3_metal._PackedAttention)
               for layer in tower.layers)
    assert tower.layers[0].self_attn.heads == heads
    assert tower.layers[0].self_attn.scale == (width // heads) ** -0.5
    # mlx-audio's own entry point still runs on the converted tower.
    assert np.allclose(np.array(model.get_audio_features(mel, mask)), stock,
                       atol=0.02, rtol=0.02)


def test_unpackable_tower_is_left_untouched():
    import mlx.core as mx
    import mlx.nn as nn
    from mlx.utils import tree_flatten

    model = tiny_model()
    tower = model.audio_tower
    tower.layers[1].self_attn.k_proj = nn.Linear(56, 56, bias=False)
    assert qwen3_metal.pack_audio_tower(tower) is None
    assert {value.dtype for _, value in tree_flatten(tower.parameters())} == {mx.float32}
    assert not isinstance(tower.layers[0].self_attn, qwen3_metal._PackedAttention)
    assert qwen3_metal.pack_audio_tower(SimpleNamespace(layers=[])) is None


@pytest.mark.parametrize("language", ["auto", "en", "hi"])
@pytest.mark.parametrize("hotwords", [[], ["Velora", "Hemesh"]])
def test_mlx_decode_loop_matches_stock_generate(monkeypatch, language, hotwords):
    """Same tower, same weights: the prefix KV and the pipelined loop must
    produce the tokens generate() does."""
    stock = tiny_backend(monkeypatch, fast=False)
    fast = tiny_backend(monkeypatch, pack=False)
    for backend in (stock, fast):
        backend.language = language
        backend.set_vocabulary(hotwords)
    for seconds in (2.0, 0.5, 3.0, 2.0):
        audio = voice(seconds, seed=int(seconds * 10))
        expected = decode(stock, audio)
        assert expected.split() and decode(fast, audio) == expected
    assert (fast._prefix is not None) == bool(hotwords)

    # Stop where generate() stops: on EOS, and on the token limit.
    tokens = [int(token) for token in expected.split()]
    eos = next(token for token in tokens if tokens.index(token) > 0)
    for backend in (stock, fast):
        backend._model._tokenizer.eos_token_id = eos
    fast._eos = frozenset({eos})
    assert decode(fast, audio) == decode(stock, audio) == " ".join(map(str, tokens[:tokens.index(eos)]))


def test_prefix_kv_is_reused_across_lengths_and_never_after_a_failure(monkeypatch):
    backend = tiny_backend(monkeypatch)
    fresh = tiny_backend(monkeypatch)
    terms = ["Velora", "Hemesh"]
    backend.set_vocabulary(terms)
    long, short = voice(3.0, 1), voice(0.4, 2)

    def uncached(audio):
        fresh._prefix = None
        fresh.set_vocabulary(terms)
        return decode(fresh, audio)

    first = decode(backend, long)
    _, split, cache = backend._prefix
    assert first == uncached(long)
    assert decode(backend, short) == uncached(short)
    assert decode(backend, long) == first
    assert backend._prefix[2] is cache and all(layer.offset >= split for layer in cache)

    # Other terms: a new prefix, also when the list was assigned directly.
    backend.hotwords = ["Airlearn"]
    other = decode(backend, long)
    assert backend._prefix[0] == ("Airlearn",) and backend._prefix[2] is not cache
    fresh.set_vocabulary(["Airlearn"])
    assert other == decode(fresh, long)

    # A decode that fails part-way must not leave a prefix to trim and reuse.
    for failure in (RuntimeError("out of memory"), KeyboardInterrupt()):
        decode(backend, long)
        assert backend._prefix is not None

        def boom(*_args, failure=failure):
            raise failure

        with monkeypatch.context() as patch:
            patch.setattr(qwen3_metal, "mlx_tokens", boom)
            with pytest.raises(type(failure)):
                decode(backend, short)
        assert backend._prefix is None
        assert decode(backend, long) == other

    # A prefix whose layers disagree is rebuilt, not trimmed.
    backend._prefix[2][1].offset = 0
    assert decode(backend, long) == other

    # No hotwords: nothing is kept.
    backend.set_vocabulary([])
    decode(backend, long)
    assert backend._prefix is None


def test_session_end_cuts_the_kept_prefix_back_to_the_prefix(monkeypatch):
    backend = tiny_backend(monkeypatch)
    backend.set_vocabulary(["Velora", "Hemesh"])
    expected = decode(backend, voice(3.0, 1))
    _, split, cache = backend._prefix
    assert cache[0].keys.shape[2] > split
    backend._release_decode_cache()
    assert all(layer.keys.shape[2] == layer.values.shape[2] == layer.offset == split
               for layer in cache)
    assert decode(backend, voice(3.0, 1)) == expected
    backend._release_decode_cache()
    backend._release_decode_cache()  # already compact
    assert decode(backend, voice(3.0, 1)) == expected


def test_audio_edge_cases_never_crash_the_decode(monkeypatch):
    backend = tiny_backend(monkeypatch)
    seen = []
    infer = backend._infer

    def recording(audio, language, limit):
        seen.append((audio.copy(), limit))
        return infer(audio, language, limit)

    monkeypatch.setattr(backend, "_infer", recording)
    assert decode(backend, None) == ""
    assert decode(backend, np.empty(0, dtype=np.float32)) == ""
    assert decode(backend, np.zeros(2 * stt.SAMPLE_RATE, dtype=np.float32)) == ""
    assert decode(backend, voice(0.05)) == ""  # 800 samples: under the 0.15 s floor
    assert seen == []

    for seconds in (0.2, 0.5, 0.9):
        assert decode(backend, voice(seconds)).split()
        audio, limit = seen[-1]
        # Padded to the one second the mel and conv frontend need.
        assert audio.shape == (stt.SAMPLE_RATE,) and limit == 64
        assert not audio[int(seconds * stt.SAMPLE_RATE):].any()
    assert decode(backend, voice(2.0)).split()
    assert seen[-1][0].shape == (2 * stt.SAMPLE_RATE,) and seen[-1][1] == 64
    assert decode(backend, voice(20.0)).split()
    assert seen[-1][1] == 20 * 32

    broken = voice(2.0)
    broken[100:200] = np.nan
    broken[5000] = np.inf
    broken[6000] = -np.inf
    assert decode(backend, broken).split()
    audio, _ = seen[-1]
    assert np.isfinite(audio).all() and audio[5000] == 1.0 and audio[6000] == -1.0
    assert not audio[100:200].any()

    # The whole-clip lifecycle too: a NaN-only clip is silence, not a crash.
    assert stt.transcribe_clip(backend, np.full(stt.SAMPLE_RATE, np.nan, dtype=np.float32)) == ""
    assert stt.transcribe_clip(backend, voice(0.5)).split()


@pytest.mark.parametrize("seconds,expected", [
    (64, 2048), (65, 2080), (90, 2880), (150, 4800), (256, 8192), (300, 8192)])
def test_long_clips_keep_the_full_token_budget_on_the_fast_path(monkeypatch, seconds, expected):
    """32 tokens a second up to 8,192, as generate() gets. A 2,048 cap here
    truncated every transcript past 64 s of speech."""
    backend = tiny_backend(monkeypatch)
    monkeypatch.setattr(stt, "_QWEN_FAST_MAX_AUDIO_S", 600.0)  # reach the ceiling
    limits = []
    monkeypatch.setattr(backend, "_infer",
                        lambda audio, language, limit: limits.append(limit) or "text")
    stock = []
    monkeypatch.setattr(backend._model, "stream_generate",
                        lambda audio, **kwargs: stock.append(kwargs["max_tokens"])
                        or [(7, None)])
    audio = voice(seconds)
    assert decode(backend, audio) == "text"
    backend._fast = False
    assert decode(backend, audio) == "7"
    assert limits == stock == [expected]


def test_decoder_accepts_the_whole_token_budget(library):
    decoder = qwen3_metal.MetalDecoder("/snapshot", [EOS_TOKEN], "/lib.dylib", "/decoder.metal")
    assert decoder.decode(prefilled(), 9, stt._QWEN_MAX_TOKENS) == [9]
    decoder.close()
    # The longest clip on the fast path, plus the prompt token decode() starts from.
    assert stt._QWEN_FAST_MAX_AUDIO_S * 32 + 1 <= stt._QWEN_MAX_TOKENS


def test_clips_past_the_fast_path_bound_take_stock_stream(monkeypatch):
    backend = tiny_backend(monkeypatch)
    calls = []

    def generate(audio, **kwargs):
        calls.append((len(audio), kwargs["max_tokens"]))
        return [(7, None), (8, None)]

    monkeypatch.setattr(backend._model, "stream_generate", generate)
    monkeypatch.setattr(backend, "_infer", lambda *_: "fast")
    assert decode(backend, voice(150.0)) == "fast"
    assert decode(backend, voice(151.0)) == "7 8"
    assert calls == [(151 * stt.SAMPLE_RATE, 151 * 32)]


# --- Fallbacks ---------------------------------------------------------------


class FailingDecoder:
    def __init__(self, error):
        self.error = error
        self.calls = 0
        self.closed = 0

    def generate(self, prompt, last, limit):
        self.calls += 1
        raise self.error

    decode = generate

    def close(self):
        self.closed += 1


@pytest.mark.parametrize("error", [
    RuntimeError("Invalid predicted token ID"),
    ValueError("Expected BF16 prompt embeddings [1, length, 2048]"),
    RuntimeError("Metal decoder is closed"),
])
@pytest.mark.parametrize("native_prefill", [True, False])
def test_metal_failure_at_run_time_falls_back_to_mlx_for_good(
        monkeypatch, caplog, error, native_prefill):
    monkeypatch.setattr(qwen3_metal, "native_prefill_is_faster", lambda: native_prefill)
    expected_backend = tiny_backend(monkeypatch)
    decoder = FailingDecoder(error)
    backend = tiny_backend(monkeypatch, decoder=decoder)
    for each in (expected_backend, backend):
        each.set_vocabulary(["Velora"])
    audio = voice(2.0)
    expected = decode(expected_backend, audio)
    with caplog.at_level("WARNING", logger="velora.stt"):
        assert decode(backend, audio) == expected
    assert str(error) in caplog.text
    assert backend._metal_decoder is None and (decoder.calls, decoder.closed) == (1, 1)
    assert backend._prefix is not None  # rebuilt by the retry, not the failed call's
    assert decode(backend, voice(1.0, 3)) == decode(expected_backend, voice(1.0, 3))
    assert decoder.calls == 1


class ScriptedDecoder(FailingDecoder):
    """Returns one scripted token list per generate() call."""

    def __init__(self, *outputs):
        super().__init__(None)
        self.outputs = list(outputs)
        self.prompts = []

    def generate(self, prompt, last, limit):
        self.prompts.append((prompt, last, limit))
        return self.outputs.pop(0)

    def decode(self, cache, first, limit):
        self.prompts.append((cache[0].keys[0, 0, :cache[0].offset], first, limit))
        return self.outputs.pop(0)


@pytest.mark.parametrize("architecture,native", [
    ("applegpu_g16s", True), ("applegpu_g16g", True), ("applegpu_g17s", False),
    ("applegpu_g13g", False), ("applegpu_g15d", False), ("", False), (None, False)])
def test_native_prefill_runs_only_where_it_measured_faster(monkeypatch, architecture, native):
    import mlx.core as mx

    info = {} if architecture is None else {"architecture": architecture}
    monkeypatch.setattr(mx, "device_info", lambda: info)
    assert qwen3_metal.native_prefill_is_faster.__wrapped__() is native


def test_mlx_prefill_hands_its_kv_to_the_native_decoder(monkeypatch):
    monkeypatch.setattr(qwen3_metal, "native_prefill_is_faster", lambda: False)
    decoder = ScriptedDecoder([11, 12], [13])
    backend = tiny_backend(monkeypatch, decoder=decoder)
    backend.set_vocabulary(["Velora"])
    assert decode(backend, voice(2.0)) == "11 12" and decode(backend, voice(1.0)) == "13"
    assert backend._prefix is not None and len(decoder.prompts) == 2
    # The first token is the one MLX selects after the whole prompt.
    decoder, backend._metal_decoder = backend._metal_decoder, None
    expected = decode(backend, voice(2.0)).split()
    assert decoder.prompts[0][1] == int(expected[0]) and decoder.prompts[0][2] == 64


@pytest.mark.parametrize("language,suffix", [("auto", [3]), ("en", [3, 7])])
@pytest.mark.parametrize("hotwords", [[], ["Velora", "Hemesh"]])
def test_native_prompt_is_the_mlx_prompt_with_its_last_token_held_back(
        monkeypatch, language, suffix, hotwords):
    import mlx.core as mx

    monkeypatch.setattr(qwen3_metal, "native_prefill_is_faster", lambda: True)
    decoder = ScriptedDecoder([11, 12])
    backend = tiny_backend(monkeypatch, decoder=decoder)
    backend.language = language
    backend.set_vocabulary(hotwords)
    audio = voice(2.0)
    assert decode(backend, audio) == "11 12"
    (prompt, last, limit), = decoder.prompts
    assert last == suffix[-1] and limit == 64
    assert backend._prefix is None  # no MLX KV is kept beside the native one

    m = backend._model
    ids, split = backend._prompt_ids({"auto": None, "en": "English"}[language])
    mel, mask, _ = m._preprocess_audio(audio)
    features = backend._encode(mel, mask)
    ids = ids.tolist()[0]
    assert ids[split + 1:] == suffix
    whole = mx.concatenate([
        m.model.embed_tokens(mx.array([ids[:split]])),
        features.astype(prompt.dtype)[None],
        m.model.embed_tokens(mx.array([suffix]))], axis=1)
    assert mx.array_equal(prompt, whole[:, :-1]).item()


@pytest.mark.parametrize("native_prefill", [True, False])
def test_native_loop_is_split_once_and_keeps_the_ending(monkeypatch, native_prefill):
    """The "10x, 10x, ..." failure on the native path: the decoder returns the
    IDs up to the cycle it stopped on, and each half is decoded afresh."""
    monkeypatch.setattr(qwen3_metal, "native_prefill_is_faster", lambda: native_prefill)
    cycle = [20, 21, 22]
    start, ending = [5, 6], [30, 31]
    decoder = ScriptedDecoder(start + cycle * 8, start + cycle * 2, ending)
    backend = tiny_backend(monkeypatch, decoder=decoder)
    audio = voice(12.0)
    audio[5 * stt.SAMPLE_RATE:6 * stt.SAMPLE_RATE] = 0
    assert decode(backend, audio) == "5 6 20 21 22 20 21 22 30 31"
    assert len(decoder.prompts) == 3 and decoder.closed == 0
    assert backend._metal_decoder is decoder  # a loop is not a native failure
    whole, left, right = (prompt.shape[-2] for prompt, *_ in decoder.prompts)
    assert left < whole and right < whole

    # Still looping after the split: two copies, and no third attempt.
    decoder = backend._metal_decoder = ScriptedDecoder(*[start + cycle * 100] * 3)
    assert decode(backend, audio) == "5 6 20 21 22 20 21 22"
    assert len(decoder.prompts) == 3
    # Too short to split: stop at two copies at once.
    decoder = backend._metal_decoder = ScriptedDecoder(start + cycle * 100)
    assert decode(backend, voice(3.0)) == "5 6 20 21 22 20 21 22"
    assert len(decoder.prompts) == 1


def test_mlx_failure_is_not_blamed_on_metal(monkeypatch):
    decoder = FailingDecoder(RuntimeError("never reached"))
    backend = tiny_backend(monkeypatch, decoder=decoder)

    def boom(*_args):
        raise RuntimeError("prefill failed")

    monkeypatch.setattr(backend, "_encode", boom)
    with pytest.raises(RuntimeError, match="prefill failed"):
        decode(backend, voice(2.0))
    assert backend._metal_decoder is decoder and decoder.calls == decoder.closed == 0


def load_tiny(monkeypatch, tmp_path, config=None):
    """backend.load() with the tiny model standing in for the snapshot."""
    import mlx_audio.stt.utils as utils

    loads = []

    def load_model(path):
        loads.append(path)
        return tiny_model()

    root = snapshot(tmp_path / "snapshot", config or {"quantization": {"bits": 8}})
    monkeypatch.delenv("VELORA_FAKE_STT", raising=False)
    monkeypatch.setattr(utils, "load_model", load_model)
    monkeypatch.setattr(models, "ensure_downloaded", lambda _: str(root))
    backend = plain_backend(monkeypatch)
    backend.load()
    return backend, loads, root


def test_load_with_the_flag_off_is_stock_stream_on_the_stock_tower(monkeypatch, tmp_path):
    monkeypatch.setenv("VELORA_QWEN3_METAL", "0")
    backend, loads, _ = load_tiny(monkeypatch, tmp_path, SUPPORTED)
    assert backend._loaded and not backend._fast
    assert backend._metal_decoder is None and backend._encode is None
    assert not isinstance(backend._model.audio_tower.layers[0].self_attn,
                          qwen3_metal._PackedAttention)
    generate = backend._model.stream_generate
    calls = []
    monkeypatch.setattr(backend._model, "stream_generate",
                        lambda *args, **kwargs: calls.append(kwargs) or generate(*args, **kwargs))
    backend.set_vocabulary(["Velora"])
    assert decode(backend, voice(2.0)).split()
    assert calls[0]["system_prompt"] == "Velora" and calls[0]["max_tokens"] == 64
    assert backend._prefix is None and len(loads) == 1


def test_load_falls_back_to_mlx_for_an_unsupported_model(monkeypatch, tmp_path, caplog):
    with caplog.at_level("INFO", logger="velora.stt"):
        backend, loads, _ = load_tiny(monkeypatch, tmp_path)
    assert backend._fast and backend._metal_decoder is None and len(loads) == 1
    assert "decodes on MLX" in caplog.text and "4-bit" in caplog.text
    assert isinstance(backend._model.audio_tower.layers[0].self_attn,
                      qwen3_metal._PackedAttention)
    assert decode(backend, voice(2.0)).split()
    backend.close()
    assert backend._model is None and backend._encode is None and not backend._fast
    with pytest.raises(RuntimeError, match="not loaded"):
        decode(backend, voice(2.0))


def test_load_survives_a_missing_library_and_a_failed_tower_conversion(
        monkeypatch, tmp_path, caplog):
    import mlx.core as mx

    monkeypatch.setattr(qwen3_metal, "native_assets", lambda: None)

    def half_converted(tower):
        tower.set_dtype(mx.float16)
        raise MemoryError("out of memory")

    monkeypatch.setattr(qwen3_metal, "pack_audio_tower", half_converted)
    with caplog.at_level("WARNING", logger="velora.stt"):
        backend, loads, _ = load_tiny(monkeypatch, tmp_path, SUPPORTED)
    assert "is not installed" in caplog.text and "reloading the stock tower" in caplog.text
    assert len(loads) == 2  # the half-converted tower was thrown away
    assert backend._fast and backend._metal_decoder is None
    assert backend._encode == backend._model.get_audio_features
    assert decode(backend, voice(2.0)).split()


# --- MetalDecoder lifecycle against a recording library ------------------------


@pytest.fixture
def library(monkeypatch):
    state = SimpleNamespace(active=0, peak=0, decodes=0, created=[], destroyed=[], calls=[],
                            used_after_free=0, error="", handle=4242)
    guard = threading.Lock()

    def qasr_create(snapshot_path, shader):
        state.created.append((snapshot_path, shader))
        return state.handle

    def qasr_destroy(handle):
        state.destroyed.append(handle)

    def qasr_error():
        return state.error.encode()

    def qasr_decode(handle, kv, length, first, eos, eos_count, out, limit, logits):
        with guard:
            state.decodes += 1
            state.active += 1
            state.peak = max(state.peak, state.active)
            state.used_after_free += handle in state.destroyed
        time.sleep(0.002)
        with guard:
            state.active -= 1
        if state.error:
            return -1
        state.calls.append(("decode", threading.get_ident(), kv is None, length, limit))
        ct.cast(out, ct.POINTER(ct.c_int))[0] = first
        return 1

    def qasr_prefill(handle, embeddings, length, limit, kv, logits):
        state.used_after_free += handle in state.destroyed
        if state.error:
            return -1
        state.calls.append(("prefill", threading.get_ident(), embeddings is None, length, limit))
        time.sleep(0.001)
        return 7

    lib = SimpleNamespace(qasr_create=qasr_create, qasr_destroy=qasr_destroy,
                          qasr_error=qasr_error, qasr_decode=qasr_decode,
                          qasr_prefill=qasr_prefill)
    monkeypatch.setattr(qwen3_metal.ct, "CDLL", lambda path: lib)
    return state


def prefilled(layers=28, length=2):
    import mlx.core as mx

    array = mx.zeros((1, 8, length, 128), dtype=mx.bfloat16)
    return [SimpleNamespace(offset=length, state=(array, array)) for _ in range(layers)]


def test_close_is_idempotent_and_decode_after_close_is_a_clean_error(library):
    decoder = qwen3_metal.MetalDecoder("/snapshot", {EOS_TOKEN, 5}, "/lib.dylib", "/decoder.metal")
    assert library.created == [(b"/snapshot", b"/decoder.metal")]
    assert decoder.decode(prefilled(), 9, 4) == [9]
    decoder.close()
    decoder.close()
    assert library.destroyed == [4242] and decoder.handle is None
    assert not decoder._finalizer.alive
    with pytest.raises(RuntimeError, match="closed"):
        decoder.decode(prefilled(), 9, 4)
    assert library.decodes == 1 and library.used_after_free == 0
    del decoder
    gc.collect()
    assert library.destroyed == [4242]


def test_dropped_decoder_is_destroyed_once_by_its_finalizer(library):
    decoder = qwen3_metal.MetalDecoder("/snapshot", [EOS_TOKEN], "/lib.dylib", "/decoder.metal")
    del decoder
    gc.collect()
    assert library.destroyed == [4242]


def test_decode_and_close_are_serialized_across_threads(library):
    decoder = qwen3_metal.MetalDecoder("/snapshot", [EOS_TOKEN], "/lib.dylib", "/decoder.metal")
    outcomes = []
    start = threading.Barrier(9)

    def work():
        cache = prefilled()  # MLX arrays belong to the thread that made them
        start.wait()
        for _ in range(6):
            try:
                outcomes.append(decoder.decode(cache, 9, 4))
            except RuntimeError as exc:
                outcomes.append(str(exc))

    def closer():
        start.wait()
        time.sleep(0.02)
        decoder.close()
        decoder.close()

    threads = [threading.Thread(target=work) for _ in range(8)]
    threads.append(threading.Thread(target=closer))
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(timeout=30)
    assert not any(thread.is_alive() for thread in threads)
    assert len(outcomes) == 48 and set(map(str, outcomes)) <= {"[9]", "Metal decoder is closed"}
    assert [9] in outcomes and "Metal decoder is closed" in outcomes
    # One call inside the library at a time, none on a destroyed handle,
    # and exactly one destroy.
    assert library.peak == 1 and library.used_after_free == 0
    assert library.destroyed == [4242]


def test_generate_prefills_then_decodes_without_another_thread_between(library):
    import mlx.core as mx

    decoder = qwen3_metal.MetalDecoder("/snapshot", [EOS_TOKEN], "/lib.dylib", "/decoder.metal")
    outputs = []

    def work():
        prompt = mx.zeros((1, 20, 2048), dtype=mx.bfloat16)
        outputs.extend(decoder.generate(prompt, 9, 64) for _ in range(5))

    threads = [threading.Thread(target=work) for _ in range(4)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(timeout=30)
    # The held-back prompt token is the first decode step, never output.
    assert outputs == [[]] * 20
    assert len(library.calls) == 40
    for prefill_call, decode_call in zip(library.calls[::2], library.calls[1::2]):
        assert prefill_call[0] == "prefill" and prefill_call[2:] == (False, 20, 65)
        assert decode_call[0] == "decode" and decode_call[2:] == (True, 0, 65)
        assert prefill_call[1] == decode_call[1]

    for shape, dtype in [((1, 20, 1024), mx.bfloat16), ((2, 20, 2048), mx.bfloat16),
                         ((20, 2048), mx.bfloat16), ((1, 20, 2048), mx.float16)]:
        with pytest.raises(ValueError, match="BF16 prompt embeddings"):
            decoder.generate(mx.zeros(shape, dtype=dtype), 9, 64)
    library.error = "Invalid predicted token ID"
    with pytest.raises(RuntimeError, match="Invalid predicted token ID"):
        decoder.generate(mx.zeros((1, 20, 2048), dtype=mx.bfloat16), 9, 64)
    decoder.close()
    with pytest.raises(RuntimeError, match="closed"):
        decoder.generate(mx.zeros((1, 20, 2048), dtype=mx.bfloat16), 9, 64)
    assert len(library.calls) == 40 and library.used_after_free == 0


def test_decoder_rejects_foreign_kv_and_reports_native_errors(library):
    import mlx.core as mx

    decoder = qwen3_metal.MetalDecoder("/snapshot", [EOS_TOKEN], "/lib.dylib", "/decoder.metal")
    with pytest.raises(ValueError, match="28 layers"):
        decoder.decode(prefilled(layers=27), 9, 4)
    floats = mx.zeros((1, 8, 2, 128), dtype=mx.float32)
    with pytest.raises(ValueError, match="BF16"):
        decoder.decode([SimpleNamespace(offset=2, state=(floats, floats))] * 28, 9, 4)
    assert library.decodes == 0
    library.error = "Invalid predicted token ID"
    with pytest.raises(RuntimeError, match="Invalid predicted token ID"):
        decoder.decode(prefilled(), 9, 4)
    decoder.close()

    library.handle = None  # qasr_create returned NULL
    library.error = "Missing model.safetensors"
    with pytest.raises(RuntimeError, match="Missing model.safetensors"):
        qwen3_metal.MetalDecoder("/snapshot", [EOS_TOKEN], "/lib.dylib", "/decoder.metal")


def test_load_opens_the_bundled_decoder_and_survives_its_failure(
        monkeypatch, tmp_path, library, caplog):
    app = tmp_path / "native"
    app.mkdir()
    (app / "libmetal_qwen3.dylib").touch()
    (app / "decoder.metal").touch()
    monkeypatch.setenv("VELORA_NATIVE_BINARY_DIR", str(app))
    backend, _, root = load_tiny(monkeypatch, tmp_path, SUPPORTED)
    assert backend._metal_decoder is not None
    assert library.created == [(os.fsencode(root), os.fsencode(app / "decoder.metal"))]
    decoder = backend._metal_decoder
    backend.close()
    backend.close()
    assert backend._metal_decoder is None and decoder.handle is None
    assert library.destroyed == [4242]

    library.handle = None
    library.error = "Cannot read decoder.metal"
    with caplog.at_level("WARNING", logger="velora.stt"):
        backend, _, _ = load_tiny(monkeypatch, tmp_path, SUPPORTED)
    assert backend._loaded and backend._fast and backend._metal_decoder is None
    assert "Cannot read decoder.metal" in caplog.text
    assert decode(backend, voice(2.0)).split()


# --- The compiled library ----------------------------------------------------


@pytest.fixture(scope="session")
def native_dir(tmp_path_factory):
    """libmetal_qwen3.dylib built from this checkout, with its shader."""
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        pytest.skip("the native decoder is arm64 macOS only")
    if not Path("/usr/bin/clang++").exists():
        pytest.skip("clang++ is not installed")
    directory = tmp_path_factory.mktemp("metal-qwen3")
    build = subprocess.run(
        [str(NATIVE_SOURCE / "build.sh"), str(directory / "libmetal_qwen3.dylib")],
        capture_output=True, text=True, timeout=300)
    assert build.returncode == 0, build.stderr
    assert build.stderr == "", "the native decoder must compile without warnings"
    shutil.copy(NATIVE_SOURCE / "decoder.metal", directory / "decoder.metal")
    return directory


@pytest.fixture
def native(native_dir):
    lib = ct.CDLL(str(native_dir / "libmetal_qwen3.dylib"))
    lib.qasr_create.argtypes = [ct.c_char_p, ct.c_char_p]
    lib.qasr_create.restype = ct.c_void_p
    lib.qasr_destroy.argtypes = [ct.c_void_p]
    lib.qasr_destroy.restype = None
    lib.qasr_error.restype = ct.c_char_p
    lib.qasr_decode.argtypes = [ct.c_void_p, ct.c_void_p, ct.c_int, ct.c_int, ct.c_void_p,
                                ct.c_int, ct.c_void_p, ct.c_int, ct.c_void_p]
    lib.qasr_decode.restype = ct.c_int
    lib.qasr_prefill.argtypes = [ct.c_void_p, ct.c_void_p, ct.c_int, ct.c_int,
                                 ct.c_void_p, ct.c_void_p]
    lib.qasr_prefill.restype = ct.c_int
    return lib


def test_native_library_fails_closed_without_crashing(native, native_dir, tmp_path):
    shader = os.fsencode(native_dir / "decoder.metal")
    native.qasr_destroy(None)
    native.qasr_destroy(None)

    kv = np.zeros(56 * 8 * 128, dtype=np.uint16)
    eos = np.array([EOS_TOKEN], dtype=np.int32)
    out = np.zeros(4, dtype=np.int32)
    assert native.qasr_decode(None, kv.ctypes.data, 1, 0, eos.ctypes.data, 1,
                              out.ctypes.data, 4, None) == -1
    assert native.qasr_error() == b"Missing decoder"
    prompt = np.zeros((17, 2048), dtype=np.uint16)
    assert native.qasr_prefill(None, prompt.ctypes.data, 17, 4, None, None) == -1
    assert native.qasr_error() == b"Missing decoder"

    assert native.qasr_create(None, None) is None
    assert native.qasr_error() == b"Missing snapshot or shader path"
    assert native.qasr_create(os.fsencode(tmp_path), None) is None
    assert native.qasr_create(os.fsencode(tmp_path), os.fsencode(tmp_path / "none.metal")) is None
    assert native.qasr_error() == b"Cannot read decoder.metal"

    # The shaders compile on this GPU, then each bad weights file is refused.
    assert native.qasr_create(os.fsencode(tmp_path), shader) is None
    if native.qasr_error() == b"Metal unavailable":
        pytest.skip("no Metal device (a virtual machine without a GPU)")
    assert native.qasr_error() == b"Missing model.safetensors"
    weights = tmp_path / "model.safetensors"
    weights.write_bytes(b"invalid")
    assert native.qasr_create(os.fsencode(tmp_path), shader) is None
    assert native.qasr_error() == b"Missing model.safetensors"
    weights.write_bytes((1 << 40).to_bytes(8, "little") + b"{}")
    assert native.qasr_create(os.fsencode(tmp_path), shader) is None
    assert native.qasr_error() == b"Invalid safetensors header"
    weights.write_bytes((2).to_bytes(8, "little") + b"[]")
    assert native.qasr_create(os.fsencode(tmp_path), shader) is None
    assert native.qasr_error() == b"Invalid safetensors index"
    weights.write_bytes((2).to_bytes(8, "little") + b"{}")
    assert native.qasr_create(os.fsencode(tmp_path), shader) is None
    assert native.qasr_error().startswith(b"Missing tensor model.embed_tokens")

    broken = tmp_path / "broken.metal"
    broken.write_text("kernel void embed( {")
    assert native.qasr_create(os.fsencode(tmp_path), os.fsencode(broken)) is None
    assert native.qasr_error()


def test_wrapper_raises_instead_of_returning_a_dead_decoder(native_dir, tmp_path):
    with pytest.raises(RuntimeError, match="model.safetensors|Metal unavailable"):
        qwen3_metal.MetalDecoder(tmp_path, [EOS_TOKEN], native_dir / "libmetal_qwen3.dylib",
                                 native_dir / "decoder.metal")
    with pytest.raises(OSError):
        qwen3_metal.MetalDecoder(tmp_path, [EOS_TOKEN], tmp_path / "missing.dylib",
                                 native_dir / "decoder.metal")


# --- Real weights (opt in, see the module docstring) -----------------------------

REAL_CLIPS = [
    ("clean-902.flac", "auto", []),
    ("clean-49.flac", "en", []),
    ("clean-691.flac", "auto", ["Fluffinose", "Whittaws", "Bellingham"]),
    ("clean-327.flac", "en", ["Fluffinose", "Whittaws", "Bellingham"]),
    ("hi-4.wav", "hi", []),
    ("hi-8.wav", "auto", []),
    ("hi-8.wav", "auto", ["Fluffinose", "Whittaws", "Bellingham"]),
]


def normalize(text):
    text = unicodedata.normalize("NFKC", text).casefold()
    chars = (c if unicodedata.category(c)[0] in "LMN" else " " for c in text if c not in "'’")
    return " ".join("".join(chars).split())


def clip(name):
    import soundfile as sf

    directory = os.environ.get("VELORA_QWEN3_ASR_CLIPS")
    if not directory or not (Path(directory) / name).is_file():
        pytest.skip("set VELORA_QWEN3_ASR_CLIPS to the directory of test clips")
    audio, rate = sf.read(Path(directory) / name, dtype="float32")
    assert rate == stt.SAMPLE_RATE and audio.ndim == 1
    return audio


@pytest.fixture(params=["native prefill", "MLX prefill"])
def either_prefill(request, monkeypatch):
    """Both prefill paths on any GPU, whichever this one would use."""
    native = request.param == "native prefill"
    monkeypatch.setattr(qwen3_metal, "native_prefill_is_faster", lambda: native)
    return native


def same_kernels():
    """MLX rounds prompt matrices differently on the M5's neural accelerators."""
    import mlx.core as mx

    generation = re.match(r"applegpu_g(\d+)", mx.device_info()["architecture"])
    return int(generation[1]) < 17


@pytest.fixture(scope="module")
def real(native_dir):
    path = os.environ.get("VELORA_QWEN3_ASR_SNAPSHOT")
    if not path:
        pytest.skip("set VELORA_QWEN3_ASR_SNAPSHOT to the Qwen3-ASR-1.7B-4bit snapshot")
    with pytest.MonkeyPatch.context() as patch:
        patch.delenv("VELORA_FAKE_STT", raising=False)
        patch.delenv("VELORA_QWEN3_METAL", raising=False)
        patch.setenv("VELORA_NATIVE_BINARY_DIR", str(native_dir))
        patch.setattr(stt, "create_silence_tracker", stt.SilenceTracker)
        backend = stt.Qwen3ASRBackend(path)
        backend.load()
        yield backend
        backend.close()


def transcribe(backend, name, language, hotwords):
    backend.language = language
    backend.set_vocabulary(hotwords)
    return stt.transcribe_clip(backend, clip(name))


def prefill(backend, audio, hotwords=()):
    import mlx.core as mx

    m = backend._model
    inputs, cache = prompt_inputs(backend, audio, hotwords)
    hidden = m.model(inputs_embeds=inputs, cache=cache)[:, -1, :]
    return mx.argmax(m.model.embed_tokens.as_linear(hidden), axis=-1), cache


def prompt_inputs(backend, audio, hotwords=()):
    m = backend._model
    backend._prefix = None
    backend.hotwords = list(hotwords)
    mel, mask, _ = m._preprocess_audio(audio)
    return backend._prompt(backend._encode(mel, mask), None)


def test_real_load_uses_metal_and_the_packed_tower(real):
    import mlx.core as mx
    from mlx.utils import tree_flatten

    assert real._fast and real._metal_decoder is not None
    tower = real._model.audio_tower
    assert {value.dtype for _, value in tree_flatten(tower.parameters())} == {mx.float16}
    assert isinstance(tower.layers[0].self_attn, qwen3_metal._PackedAttention)


@pytest.mark.parametrize("name,language,hotwords", REAL_CLIPS)
def test_real_metal_tokens_match_the_mlx_loop(real, either_prefill, name, language, hotwords):
    metal = transcribe(real, name, language, hotwords)
    decoder, real._metal_decoder = real._metal_decoder, None
    try:
        mlx = transcribe(real, name, language, hotwords)
    finally:
        real._metal_decoder = decoder
    assert metal
    if either_prefill and (hotwords or not same_kernels()):
        # MLX prefills the hotwords apart from the audio, which can round a
        # near-tied token the other way.
        assert normalize(metal) == normalize(mlx)
    else:
        assert metal == mlx


@pytest.mark.parametrize("name", ["clean-902.flac", "hi-4.wav"])
def test_real_logits_match_mlx_step_by_step(real, name):
    import mlx.core as mx

    token, cache = prefill(real, clip(name))
    for _ in range(4):
        actual = real._metal_decoder.decode(cache, token.item(), 1, return_logits=True)
        expected = real._model(token[:, None], cache=cache).reshape(-1)
        assert mx.max(mx.abs(actual - expected)).item() < 1e-2
        token = mx.argmax(expected, keepdims=True)
        assert mx.argmax(actual).item() == token.item()


@pytest.mark.parametrize("name", ["clean-902.flac", "clean-49.flac", "hi-4.wav"])
def test_real_native_prefill_matches_mlx_exactly(real, name):
    """The KV, the logits after it and the logits after the held-back last
    prompt token, against MLX in stock generate()'s order."""
    import mlx.core as mx

    if not same_kernels():
        pytest.skip("MLX rounds differently on this GPU")
    m, decoder = real._model, real._metal_decoder
    inputs, cache = prompt_inputs(real, clip(name))
    hidden = m.model(inputs_embeds=inputs[:, :-1], cache=cache)[:, -1, :]
    expected = m.model.embed_tokens.as_linear(hidden).reshape(-1)
    token, kv, logits = decoder.prefill(inputs[:, :-1], 8, return_state=True)
    assert token == mx.argmax(expected).item()
    assert mx.array_equal(logits, expected).item()
    assert mx.array_equal(kv, mx.stack([a for layer in cache for a in layer.state])).item()

    ids, _ = real._prompt_ids(None)
    last = ids[0, -1].item()
    after = decoder.decode(None, last, 1, return_logits=True)
    hidden = m.model(inputs_embeds=inputs[:, -1:], cache=cache)[:, -1, :]
    expected = m.model.embed_tokens.as_linear(hidden).reshape(-1)
    assert mx.array_equal(after, expected).item()


def test_real_batches_stop_exactly_at_the_limit_and_at_eos(real, monkeypatch):
    """The GPU runs 16 steps per command buffer; neither edge may show."""
    decoder = real._metal_decoder
    inputs, _ = prompt_inputs(real, clip("clean-49.flac"))
    last = real._prompt_ids(None)[0][0, -1].item()
    prompt = inputs[:, :-1]
    whole = decoder.generate(prompt, last, 400)
    assert 33 < len(whole) < 400  # ended on EOS, past two batches
    for limit in (1, 14, 15, 16, 17, 31, 32, 33):
        assert decoder.generate(prompt, last, limit) == whole[:limit]
    # EOS in every position around a batch edge, including the first step.
    for position in (0, 1, 14, 15, 16, 17):
        stop = whole[position]
        monkeypatch.setattr(decoder, "_eos", np.array([-1, stop], dtype=np.int32))
        assert decoder.generate(prompt, last, 400) == whole[:whole.index(stop)]


def test_real_native_decode_stops_on_a_sustained_cycle(real):
    """A prompt full of "10x," makes the model copy it. Decoding must stop
    after eight copies, not at the token limit, and recovery keeps two."""
    m, decoder = real._model, real._metal_decoder
    tokenizer = m._tokenizer
    import mlx.core as mx

    cycle = tokenizer.encode(" 10x,", add_special_tokens=False)
    ids = tokenizer.encode("We need this", add_special_tokens=False) + list(cycle) * 60
    prompt = m.model.embed_tokens(mx.array([ids[:-1]]))
    tokens = decoder.generate(prompt, ids[-1], 800)
    assert len(tokens) == max(24, 8 * len(cycle))
    kept = tokens[:stt.loop_cut(tokens)]
    assert tokenizer.decode(kept).count("10x") <= 3
    # The first ID is the prompt's own and never counts towards a cycle.
    whole = decoder.prefill(prompt, 801) and decoder.decode(None, ids[-1], 801)
    assert whole == [ids[-1]] + tokens


def test_real_prefill_refuses_bad_prompts_and_a_replaced_prefix(real):
    import mlx.core as mx

    decoder = real._metal_decoder
    inputs, _ = prompt_inputs(real, clip("clean-902.flac"))
    last = real._prompt_ids(None)[0][0, -1].item()
    prompt = inputs[:, :-1]
    good = decoder.generate(prompt, last, 8)
    with pytest.raises(RuntimeError, match="17 to 32768"):
        decoder.generate(prompt[:, :16], last, 8)
    with pytest.raises(RuntimeError, match="No matching resident prefix"):
        decoder.decode(None, last, 8)  # the refused prefill dropped the old one
    with pytest.raises(RuntimeError, match="Invalid prefill arguments"):
        decoder.prefill(prompt, 8193)
    with pytest.raises(RuntimeError, match="Invalid predicted token ID"):
        decoder.generate(mx.full(prompt.shape, float("nan"), dtype=mx.bfloat16), last, 8)
    token, cache = prefill(real, clip("clean-902.flac"))
    decoder.prefill(prompt, 8)
    decoder.decode(cache, token.item(), 1)
    with pytest.raises(RuntimeError, match="No matching resident prefix"):
        decoder.decode(None, last, 8)  # an imported KV replaced it
    # A budget past the kept scratch: freed on return, then allocated again.
    assert decoder.generate(prompt, last, 4000)[:8] == good
    with pytest.raises(RuntimeError, match="No matching resident prefix"):
        decoder.decode(None, last, 8)
    assert decoder.generate(prompt, last, 8) == good


def test_real_decoder_limits_eos_and_leaves_the_cache_alone(real):
    import mlx.core as mx

    m, decoder = real._model, real._metal_decoder
    token, cache = prefill(real, clip("clean-902.flac"))
    first, position = token.item(), cache[0].offset
    assert decoder.decode(cache, next(iter(real._eos)), 3) == []
    assert decoder.decode(cache, first, 1) == [first]
    actual = decoder.decode(cache, first, 4)
    assert cache[0].offset == position
    # 2048 more positions is past the KV the decoder keeps between calls: it
    # frees that cache on return and the next call allocates again.
    whole = decoder.decode(cache, first, 2048)
    assert whole[:4] == actual and decoder.decode(cache, first, 2048) == whole
    assert decoder.decode(cache, first, stt._QWEN_MAX_TOKENS) == whole  # the full budget
    assert decoder.decode(cache, first, 4) == actual
    expected = []
    for _ in range(4):
        expected.append(token.item())
        token = mx.argmax(m(token[:, None], cache=cache)[:, -1, :], axis=-1)
    assert actual == expected


def test_real_decoder_refuses_bad_arguments_and_non_finite_logits(real):
    import mlx.core as mx

    decoder = real._metal_decoder
    token, cache = prefill(real, clip("clean-902.flac"))
    first = token.item()
    good = decoder.decode(cache, first, 8)
    for bad_first, bad_limit in ((-1, 8), (151936, 8), (first, 0), (first, 8193)):
        with pytest.raises(RuntimeError, match="Invalid decode arguments"):
            decoder.decode(cache, bad_first, bad_limit)
    # NaN keys and values make every logit NaN. The GPU must not turn that
    # into a token; the call fails and the decoder stays usable.
    poisoned = [SimpleNamespace(offset=layer.offset,
                                state=tuple(mx.full(array.shape, float("nan"), dtype=array.dtype)
                                            for array in layer.state))
                for layer in cache]
    with pytest.raises(RuntimeError, match="Invalid predicted token ID"):
        decoder.decode(poisoned, first, 8)
    assert decoder.decode(cache, first, 8) == good


def test_real_runtime_failure_falls_back_and_keeps_transcribing(real, either_prefill):
    name, language, hotwords = REAL_CLIPS[2]
    expected = transcribe(real, name, language, hotwords)
    hindi = transcribe(real, "hi-4.wav", "hi", [])
    decoder = real._metal_decoder
    try:
        failing = FailingDecoder(RuntimeError("Invalid predicted token ID"))
        real._metal_decoder = failing
        assert transcribe(real, name, language, hotwords) == expected
        assert real._metal_decoder is None and (failing.calls, failing.closed) == (1, 1)
        assert transcribe(real, "hi-4.wav", "hi", []) == hindi
    finally:
        real._metal_decoder = decoder
    assert transcribe(real, name, language, hotwords) == expected


@pytest.mark.parametrize("name,language,hotwords", REAL_CLIPS)
def test_real_stock_generate_still_runs_on_the_packed_tower(real, name, language, hotwords):
    """Clips past the fast-path bound take generate() on the converted tower."""
    real.language = language
    real.set_vocabulary(hotwords)
    audio = real._speech_only_audio(clip(name), had_speech=True, ignore_stop_tail=False)
    fast = real._decode(audio, had_speech=True)
    hint = {"auto": None, "en": "English", "hi": "Hindi"}[language]
    stock = real._model.generate(audio, language=hint, hotwords=hotwords,
                                 max_tokens=max(64, len(audio) // 500)).text.strip()
    assert fast and normalize(stock) == normalize(fast)


def test_real_native_text_is_exact_against_stock_on_the_stock_tower(
        real, native_dir, monkeypatch, either_prefill):
    """VELORA_QWEN3_METAL=0 against the native decoder with the tower left as
    loaded: every character equal. The MLX prefill runs the hotwords apart from
    the audio, which can round a near-tied token the other way (2 of 13 hotword
    decodes when this was measured), so those compare as words."""
    monkeypatch.setenv("VELORA_QWEN3_METAL", "0")
    stock = stt.Qwen3ASRBackend(real.model_id)
    stock.load()
    monkeypatch.delenv("VELORA_QWEN3_METAL")
    monkeypatch.setenv("VELORA_NATIVE_BINARY_DIR", str(native_dir))
    monkeypatch.setattr(qwen3_metal, "pack_audio_tower", lambda tower: None)
    metal = stt.Qwen3ASRBackend(real.model_id)
    metal.load()
    try:
        assert not stock._fast and metal._metal_decoder is not None
        for name, language, hotwords in REAL_CLIPS:
            texts = []
            for backend in (stock, metal, metal):
                backend.language = language
                backend.set_vocabulary(hotwords)
                texts.append(backend._decode(clip(name), had_speech=True))
            assert texts[0] and texts[1] == texts[2], name
            exact = same_kernels() if either_prefill else not hotwords
            compare = str if exact else normalize
            assert compare(texts[0]) == compare(texts[1]), name
    finally:
        stock.close()
        metal.close()


def test_real_clip_past_64_seconds_decodes_whole_on_metal(real, monkeypatch):
    """90 s of speech: a 2,880-token budget and more KV than the decoder keeps."""
    names = ["clean-49.flac", "clean-327.flac", "clean-691.flac", "clean-902.flac"]
    pieces = [clip(name) for name in names]
    audio = np.concatenate((pieces * 8))[:90 * stt.SAMPLE_RATE]
    assert len(audio) == 90 * stt.SAMPLE_RATE
    monkeypatch.setattr(qwen3_metal, "native_prefill_is_faster", lambda: True)
    limits = []
    generate_native = real._metal_decoder.generate
    monkeypatch.setattr(real._metal_decoder, "generate",
                        lambda prompt, last, limit: limits.append(limit)
                        or generate_native(prompt, last, limit))
    real.language = "en"
    real.set_vocabulary([])
    metal = real._decode(audio, had_speech=True)
    assert limits == [2880]
    decoder, real._metal_decoder = real._metal_decoder, None
    try:
        assert real._decode(audio, had_speech=True) == metal
    finally:
        real._metal_decoder = decoder
    # Every repeat of the last piece is there: nothing was cut off.
    words = normalize(metal)
    last = normalize(real._decode(pieces[0], had_speech=True))
    assert words.count(last.split()[0]) >= 2 and len(words.split()) > 150
    assert real._decode(pieces[3], had_speech=True)  # the decoder reallocates after the shrink


def test_real_short_clips_and_repeats_are_stable(real):
    audio = clip("clean-902.flac")
    whole = transcribe(real, "clean-902.flac", "auto", [])
    assert [transcribe(real, "clean-902.flac", "auto", []) for _ in range(5)] == [whole] * 5
    real.set_vocabulary([])
    start = int(np.argmax(np.abs(audio) > 0.05))
    for seconds in (0.2, 0.5, 0.9):
        piece = audio[start:start + int(seconds * stt.SAMPLE_RATE)]
        assert isinstance(real._decode(piece, had_speech=True), str)
    assert stt.transcribe_clip(real, np.zeros(3 * stt.SAMPLE_RATE, dtype=np.float32)) == ""
    noisy = audio.copy()
    noisy[::4000] = np.nan
    assert normalize(real._decode(noisy, had_speech=True))


def test_real_prefix_survives_other_lengths_and_shrinks_at_session_end(real, monkeypatch):
    """The MLX fallback keeps the hotword prefix; the native decoder does not."""
    import mlx.core as mx

    monkeypatch.setattr(real, "_metal_decoder", None)
    terms = ["Edison", "Myrtilus"]
    short, long = clip("clean-902.flac"), clip("clean-49.flac")
    real.language = "auto"
    real.set_vocabulary(terms)
    expected = real._decode(short, had_speech=True)
    cache = real._prefix[2]
    longer = real._decode(long, had_speech=True)
    assert real._prefix[2] is cache
    assert real._decode(short, had_speech=True) == expected
    grown = cache[0].keys.shape[2]
    assert grown > real._prefix[1]

    # A command buffer still running holds its arrays, so wait at each reading.
    mx.synchronize()
    mx.clear_cache()
    before = mx.get_active_memory()
    real._release_decode_cache()
    mx.synchronize()
    released = before - mx.get_active_memory()
    split = real._prefix[1]
    assert cache[0].keys.shape[2] == split
    # 28 layers of keys and values, 8 heads of 128 BF16s a position. The new
    # prefix-sized arrays take up to 3 MiB of that back (11% here), depending
    # on whether MLX serves them from its buffer cache.
    assert released >= 0.8 * (grown - split) * 28 * 2 * 8 * 128 * 2
    assert real._decode(short, had_speech=True) == expected
    assert real._decode(long, had_speech=True) == longer
    real._prefix = None
    assert real._decode(short, had_speech=True) == expected
