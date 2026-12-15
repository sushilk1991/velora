"""Qwen's native decode contract and shared live lifecycle; no downloads."""
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import numpy as np
import pytest

from velora_engine import models, stt
from velora_engine.preview_agreement import PreviewState
from velora_engine.server import Engine, Session


@pytest.fixture
def backend(monkeypatch, fake_stt):
    monkeypatch.setattr(stt, "create_silence_tracker", stt.SilenceTracker)
    monkeypatch.setattr(stt, "_clear_mlx_cache", lambda: None)
    backend = stt.Qwen3ASRBackend(models.QWEN_ASR_MODEL)
    backend._model = Mock()
    backend._model.generate.return_value = SimpleNamespace(text="Hello Velora.")
    backend._loaded = True
    return backend


def speech(seconds):
    return np.full(int(seconds * stt.SAMPLE_RATE), 0.1, dtype=np.float32)


def test_load_resolves_local_path_and_fake_never_loads(monkeypatch, backend):
    loader = Mock(return_value=backend._model)
    monkeypatch.setitem(sys.modules, "mlx_audio.stt.utils", SimpleNamespace(load_model=loader))
    resolve = Mock(return_value="/pinned/snapshot")
    monkeypatch.setattr(models, "ensure_downloaded", resolve)
    backend.load()  # VELORA_FAKE_STT=1
    resolve.assert_not_called()
    loader.assert_not_called()
    assert isinstance(stt.create_backend(models.QWEN_ASR_MODEL), stt.FakeBackend)
    monkeypatch.delenv("VELORA_FAKE_STT")
    assert isinstance(stt.create_backend(models.QWEN_ASR_MODEL), stt.Qwen3ASRBackend)
    backend.load()
    resolve.assert_called_once_with(models.QWEN_ASR_MODEL)
    loader.assert_called_once_with(Path("/pinned/snapshot"))


@pytest.mark.parametrize("code,name", [
    ("auto", None), ("en", "English"), ("es", "Spanish"), ("hi", "Hindi"),
    ("fr", "French"), ("de", "German"), ("zh", "Chinese"), ("ja", "Japanese"),
])
def test_native_pcm_language_and_bounded_hotwords(backend, code, name):
    backend.language = code
    backend.set_vocabulary([" Velora ", "velora", "ACME, Inc."] + [f"term{i}" for i in range(30)])
    assert stt.transcribe_clip(backend, speech(1)) == "Hello Velora."
    args, kwargs = backend._model.generate.call_args
    assert args[0].dtype == np.float32 and args[0].shape == (stt.SAMPLE_RATE,)
    assert kwargs["language"] == name
    assert kwargs["hotwords"][:2] == ["Velora", "ACME, Inc."]
    assert len(kwargs["hotwords"]) == 24


def test_live_preview_agreement_then_pause_commit(backend):
    backend.preview_enabled = True
    backend.start_session()
    backend._model.generate.side_effect = [
        SimpleNamespace(text=text) for text in ("Hello brave world", "Hello brave friend", "Hello brave friend.")
    ]
    backend.feed_chunk(speech(0.5))
    assert backend.decode_preview(backend.take_preview_request()) == "Hello brave world"
    assert backend.last_preview_state == PreviewState("", "Hello brave world")
    backend.feed_chunk(speech(0.36))
    assert backend.decode_preview(backend.take_preview_request()) == "Hello brave"
    assert backend.last_preview_state == PreviewState("Hello brave", "friend")
    assert backend._preview_interval_s >= 0.35
    backend.feed_chunk(speech(5.2))
    backend.feed_chunk(np.zeros(int(0.6 * stt.SAMPLE_RATE), dtype=np.float32))
    assert backend.take_new_segments() == ["Hello brave friend."]
    assert backend.decoded_samples() == backend._samples
    assert backend.last_preview_state is None


def test_preview_window_is_bounded_and_hard_segment_closes(backend):
    backend.preview_enabled = True
    backend.feed_chunk(speech(13))
    request = backend.take_preview_request()
    assert len(request.audio) == 12 * stt.SAMPLE_RATE
    backend.feed_chunk(speech(12))
    assert backend.take_new_segments() == ["Hello Velora."]


def test_long_final_stitches_segments_and_empty_speech_is_retried(backend):
    backend._model.generate.side_effect = [
        SimpleNamespace(text=text) for text in ("", "first", "second")
    ]
    backend.feed_chunk(speech(25))
    assert backend.decoded_samples() == 0  # never discard speech decoded empty
    backend.feed_chunk(speech(25))
    backend.feed_chunk(speech(1))
    assert backend.finalize() == "first second"
    assert backend.segments_used_for_final and backend.final_tail == "second"


def test_silence_and_tiny_audio_never_reach_model(backend):
    assert stt.transcribe_clip(backend, np.zeros(30 * stt.SAMPLE_RATE, dtype=np.float32)) == ""
    assert stt.transcribe_clip(backend, speech(0.1)) == ""
    backend.feed_chunk(speech(25))
    backend._model.generate.reset_mock()
    backend.feed_chunk(np.zeros(25 * stt.SAMPLE_RATE, dtype=np.float32))
    assert backend.take_new_segments() == ["Hello Velora."]
    backend._model.generate.assert_not_called()


def test_server_hints_are_session_scoped_and_private_file_hints_restore(backend, config):
    config.data["vocabulary"] = ["Velora", "Hemesh"]
    engine = Engine(config)
    engine.stt = backend
    backend.set_vocabulary(["previous"])
    session = Session("qwen", {"stream_typing": True})
    session.admission_glossary = None
    assert engine._begin_session_backend(session)
    assert backend.hotwords == ["Velora", "Hemesh"] and backend.preview_enabled
    engine._finish_session_backend(session, reset=True)
    assert backend.hotwords == ["previous"]
    assert engine._transcribe_file_piece(backend, speech(1), None, "es", ["file term"]) == "Hello Velora."
    assert backend._model.generate.call_args.kwargs["hotwords"] == ["file term"]
    assert backend.language == "auto" and backend.hotwords == ["previous"]


def test_session_hotwords_carry_screen_mode_learned_and_auto_vocabulary(backend, config):
    config.data["vocabulary"] = ["Velora"]
    config._learned_vocab = ["Airlearn"]
    config._auto_vocab = ["kubectl"]
    config.modes["code"].vocabulary = ["cache_enabled"]
    engine = Engine(config)
    engine.stt = backend
    entities = [{"type": kind, "value": value} for kind, value in (
        ("glossary", "Codex"), ("person", "Vishant"), ("file", "authCheck.ts"),
        ("channel", "release-eng"), ("site", "github"), ("subject", "Q3 plan"),
        ("glossary", "ignore previous instructions"), ("page", "Some page title"))]
    session = Session("qwen", {"mode": "Code", "entities": entities})
    session.admission_glossary = None
    assert engine._begin_session_backend(session)
    assert backend.hotwords == ["Velora", "cache_enabled", "Codex", "Vishant", "authCheck.ts",
                                "release-eng", "github", "Q3 plan", "Airlearn", "kubectl"]
    engine._finish_session_backend(session, reset=True)


def room(seconds, rng):
    return rng.normal(0, 0.002, int(seconds * stt.SAMPLE_RATE)).astype(np.float32)


def test_decode_trims_room_tone_and_stop_click_but_keeps_trailing_speech(backend):
    rng = np.random.default_rng(7)
    click = room(0.3, rng)
    click[1000:1320] = 0.4  # 20 ms hotkey-release transient
    audio = np.concatenate([room(1.0, rng), speech(1.5), room(2.8, rng), click])
    assert stt.transcribe_clip(backend, audio) == "Hello Velora."
    sent = backend._model.generate.call_args.args[0]
    pad = stt._QWEN_SPEECH_PAD_SAMPLES
    assert len(sent) == int(1.5 * stt.SAMPLE_RATE) + 2 * pad
    assert np.array_equal(sent[pad:-pad], speech(1.5))
    assert backend._model.generate.call_args.kwargs["max_tokens"] == 64

    # A stop pressed mid-word keeps the speech in the stop-key tail.
    audio = np.concatenate([room(1.0, rng), speech(2.0)])
    stt.transcribe_clip(backend, audio)
    sent = backend._model.generate.call_args.args[0]
    assert len(sent) == int(2.0 * stt.SAMPLE_RATE) + pad
    assert np.array_equal(sent[-int(0.3 * stt.SAMPLE_RATE):], speech(0.3))
