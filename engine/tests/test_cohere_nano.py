"""Cohere Transcribe 2 Nano via transcribe.cpp: catalog pins and decode contract.

The native session is faked; no downloads, no Metal.
"""
import inspect
import sys
from types import SimpleNamespace

import numpy as np
import pytest

from velora_engine import models, stt


class FakeSession:
    text = "Hello Velora."

    def __init__(self):
        self.calls = []
        self.closed = False

    def run(self, pcm, **kwargs):
        self.calls.append((np.array(pcm, copy=True), kwargs))
        return SimpleNamespace(text=f" {self.text} ")

    def close(self):
        self.closed = True


class FakeModel:
    def __init__(self, path):
        self.path = path
        self.native_session = FakeSession()
        self.closed = False

    def session(self):
        return self.native_session

    def close(self):
        assert self.native_session.closed, "session must close before its model"
        self.closed = True


@pytest.fixture
def backend(monkeypatch):
    monkeypatch.setitem(sys.modules, "transcribe_cpp", SimpleNamespace(Model=FakeModel))
    monkeypatch.setattr(models, "ensure_downloaded", lambda _model_id: "/cache/nano.gguf")
    monkeypatch.setattr(stt, "create_silence_tracker", stt.SilenceTracker)
    backend = stt.TranscribeCppCohereBackend(models.COHERE_NANO_MODEL)
    backend.load()
    return backend


def speech(seconds):
    return np.full(int(seconds * stt.SAMPLE_RATE), 0.1, dtype=np.float32)


def room(seconds, rng):
    return rng.normal(0, 0.002, int(seconds * stt.SAMPLE_RATE)).astype(np.float32)


def native(backend):
    return backend._native_model.native_session


def test_catalog_entry_is_pinned_to_one_verified_gguf():
    info = models.lookup(models.COHERE_NANO_MODEL)
    assert info is not None and info.kind == "stt"
    assert info.backend == "transcribe-cpp-cohere"
    assert info.name == "Cohere Transcribe 2 Nano" and info.size == "0.34 GB"
    stt_ids = [m.id for m in models.REGISTRY if m.kind == "stt"]
    assert stt_ids.index(models.COHERE_NANO_MODEL) == 3  # right after Qwen3-ASR
    assert models.hub_repo(models.COHERE_NANO_MODEL) == models.COHERE_NANO_REPO
    assert models._SINGLE_FILE_MODELS[models.COHERE_NANO_MODEL] == (
        "cohere-transcribe-2.0-nano-Q4_K_M.gguf")
    assert models._SINGLE_FILE_REVISIONS[models.COHERE_NANO_MODEL] == (
        "e964315c3683c5c767418452ccce0819f455ac11")
    assert models._SINGLE_FILE_SHA256[models.COHERE_NANO_MODEL] == (
        "96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81")


def test_english_scope_recommends_nano_and_multilingual_keeps_qwen():
    for ram in (8, 16, 64):
        assert models.recommended_stt_model("english", ram) == models.COHERE_NANO_MODEL
    assert models.recommended_stt_model("multilingual", 16) == models.QWEN_ASR_MODEL
    assert models.recommended_stt_model("multilingual", 8) == models.QWEN_ASR_FAST_MODEL


def test_create_backend_selects_cohere_without_whisper_fallback(monkeypatch):
    monkeypatch.delenv("VELORA_FAKE_STT", raising=False)
    backend = stt.create_backend(models.COHERE_NANO_MODEL, "es")
    assert type(backend) is stt.TranscribeCppCohereBackend
    assert backend.language == "es"
    # A load failure must surface, not switch to a 1.6 GB Whisper download,
    # and the server must not hand Cohere hotwords it cannot use.
    assert getattr(backend, "fallback_model_id", None) is None
    assert not hasattr(backend, "set_vocabulary")
    assert backend.preview_interval_s == 0.25


@pytest.mark.parametrize("code,hint", [
    ("auto", None), ("", None), ("en", "en"), ("ES", "es"), ("ja", "ja"),
    ("ar", "ar"), ("hi", None), ("ru", None),
])
def test_clean_style_and_language_hints(backend, code, hint):
    backend.language = code
    assert stt.transcribe_clip(backend, speech(1)) == "Hello Velora."
    pcm, kwargs = native(backend).calls[-1]
    assert pcm.dtype == np.float32
    assert kwargs == {"language": hint, "transcript_style": "clean"}


def test_trims_room_tone_and_stop_click_and_skips_speechless_audio(backend):
    rng = np.random.default_rng(7)
    click = room(0.3, rng)
    click[1000:1320] = 0.4  # 20 ms hotkey-release transient
    audio = np.concatenate([room(1.0, rng), speech(1.5), room(2.8, rng), click])
    assert stt.transcribe_clip(backend, audio) == "Hello Velora."
    sent = native(backend).calls[-1][0]
    pad = stt._QWEN_SPEECH_PAD_SAMPLES
    assert len(sent) == int(1.5 * stt.SAMPLE_RATE) + 2 * pad
    assert np.array_equal(sent[pad:-pad], speech(1.5))

    calls = len(native(backend).calls)
    assert stt.transcribe_clip(backend, np.concatenate([room(3.0, rng), click])) == ""
    assert len(native(backend).calls) == calls


def test_prompt_echo_stripping_is_bypassed(backend):
    # Whisper strips text that repeats the glossary prompt; Cohere never sees
    # a prompt, so identical text is real speech and must survive.
    backend.initial_prompt = "Hello Velora."
    assert stt.transcribe_clip(backend, speech(1)) == "Hello Velora."


def test_close_releases_session_before_model(backend):
    model = backend._native_model
    backend.close()
    assert model.native_session.closed and model.closed
    assert not backend._loaded


def test_pinned_runtime_accepts_the_cohere_run_contract():
    import transcribe_cpp

    assert transcribe_cpp.__version__ == "0.6.0"
    inspect.signature(transcribe_cpp.Session.run).bind(
        None, np.zeros(160, dtype=np.float32), language=None, transcript_style="clean")
