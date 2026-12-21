"""Cohere Transcribe 2 Nano via transcribe.cpp: backend selection and decode contract.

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
    ("auto", None), ("", None), ("en", "en"),
    ("ES", "es"),  # case-folded
    ("hi", None),  # a language Cohere does not take gets no hint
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
