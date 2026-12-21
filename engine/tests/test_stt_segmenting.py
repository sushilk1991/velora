"""In-session segmenting (smartness-v2 §2/§4): SilenceTracker energy VAD,
WhisperBackend segment closing/stitching (with a monkeypatched mlx_whisper —
tests never load MLX), glossary prompt building, and the prompt-echo guard."""

import contextlib
import logging
import sys
import types

import numpy as np
import pytest

import velora_engine.stt as stt_mod
from velora_engine.stt import (
    HARD_SEGMENT_S,
    LONG_DICTATION_S,
    MIN_FINAL_AUDIO_S,
    MIN_SEGMENT_S,
    PREVIEW_FIRST_S,
    PREVIEW_MIN_SPAN_S,
    PREVIEW_PAUSE_S,
    PREVIEW_WINDOW_S,
    SAMPLE_RATE,
    SEGMENT_SILENCE_S,
    FakeBackend,
    SilenceTracker,
    WhisperBackend,
    build_glossary_prompt,
    speech_window_fraction,
    strip_prompt_echo,
    transcribe_clip,
)

CHUNK = SAMPLE_RATE // 10  # 100ms feed chunks, like the app sends


def loud(amplitude: float = 0.1) -> np.ndarray:
    return np.full(CHUNK, amplitude, dtype=np.float32)


def speechy() -> np.ndarray:
    """Deterministic voiced chunk with speech-like amplitude modulation."""
    t = np.arange(CHUNK, dtype=np.float32) / SAMPLE_RATE
    envelope = 0.15 + 0.85 * np.square(np.sin(2 * np.pi * 4 * t))
    return (0.1 * envelope * np.sin(2 * np.pi * 220 * t)).astype(np.float32)


def quiet() -> np.ndarray:
    return np.zeros(CHUNK, dtype=np.float32)


# ---- SilenceTracker ----------------------------------------------------------


def test_silence_tracker_counts_trailing_silence():
    t = SilenceTracker()
    for _ in range(5):
        t.feed(loud())
    assert t.trailing_silence_s == 0.0
    for i in range(7):
        t.feed(quiet())
    assert t.trailing_silence_s == pytest.approx(0.7)
    # speech resets the run
    t.feed(loud())
    assert t.trailing_silence_s == 0.0


def test_silence_tracker_ema_adapts_threshold():
    # Fresh tracker: 0.05 RMS is way above the initial threshold → speech.
    t = SilenceTracker()
    t.feed(loud(0.05))
    assert t.trailing_silence_s == 0.0
    # After sustained loud speech the EMA rises and 0.05 now reads as silence.
    t2 = SilenceTracker()
    for _ in range(50):
        t2.feed(loud(0.5))
    t2.feed(loud(0.05))
    assert t2.trailing_silence_s > 0.0


def test_silence_tracker_reset():
    t = SilenceTracker()
    for _ in range(50):
        t.feed(loud(0.5))
    t.feed(quiet())
    assert t.trailing_silence_s > 0
    t.reset()
    assert t.trailing_silence_s == 0.0
    # EMA is back at its start value: 0.05 counts as speech again.
    t.feed(loud(0.05))
    assert t.trailing_silence_s == 0.0


def test_speech_window_fraction_matches_batch_feed_windows():
    mixed = np.concatenate(
        [speechy() for _ in range(8)] + [quiet() for _ in range(2)]
    )
    assert speech_window_fraction(mixed, chunk_samples=CHUNK) == pytest.approx(0.8)
    assert speech_window_fraction(np.zeros(CHUNK * 10), chunk_samples=CHUNK) == 0


# ---- WhisperBackend segmenting (fake mlx_whisper) ------------------------------


class FakeWhisper:
    """Captures transcribe() calls; returns queued texts/results (last repeats)."""

    def __init__(self, texts):
        self.texts = list(texts)
        self.calls = []  # (n_samples, kwargs)
        self.fail_next = 0
        self.on_call = None

    def transcribe(self, audio, **kwargs):
        if self.fail_next > 0:
            self.fail_next -= 1
            raise RuntimeError("decode boom")
        self.calls.append((len(audio), kwargs))
        if self.on_call is not None:
            self.on_call(len(self.calls), kwargs)
        text = self.texts.pop(0) if len(self.texts) > 1 else self.texts[0]
        if isinstance(text, BaseException):
            raise text
        if isinstance(text, dict):
            return text
        return {"text": text, "segments": [{"text": text}]}


@pytest.fixture
def whisper(monkeypatch):
    # Faked decodes own no Metal buffers; keep cache hygiene off real hardware.
    monkeypatch.setattr(stt_mod, "_clear_mlx_cache", lambda: None)

    def make(texts, previews=False):
        fake = FakeWhisper(texts)
        mod = types.ModuleType("mlx_whisper")
        mod.transcribe = fake.transcribe
        monkeypatch.setitem(sys.modules, "mlx_whisper", mod)
        # No real model behind the fake library: keep the configured
        # language and skip the encoder memo (test_whisper_encoder_reuse).
        monkeypatch.setattr(
            stt_mod, "_encoding_once",
            lambda _path, _audio, language, _detected=None: contextlib.nullcontext(language))
        backend = WhisperBackend("mlx-community/whisper-large-v3-turbo", "auto")
        backend._loaded = True  # noqa: SLF001 — skip load(); decode is faked
        backend._model_path = "/fake/model"  # noqa: SLF001
        backend.preview_enabled = previews
        backend.start_session()
        return backend, fake

    return make


@pytest.mark.parametrize("end", ["finalize", "abort"])
def test_whisper_cache_at_stop(whisper, monkeypatch, end):
    backend, decoder = whisper(["some words"])
    weight_bytes = 1_600
    scratch_bytes = 800
    memory = types.SimpleNamespace(active=weight_bytes, cached=scratch_bytes)
    releases = []

    # Session scratch becomes unused at stop; loaded weights stay active.
    def release_cache():
        assert backend._samples == 0
        assert backend._chunks == []
        memory.cached = 0
        releases.append(True)

    monkeypatch.setattr(stt_mod, "_clear_mlx_cache", release_cache)
    feed_seconds(backend, 3)
    assert memory.cached == scratch_bytes
    assert releases == []

    if end == "finalize":
        assert backend.finalize() == "some words"
        assert len(decoder.calls) == 1
    else:
        backend.reset()
        assert decoder.calls == []

    assert memory.cached == 0
    assert memory.active == weight_bytes
    assert backend._loaded is True
    assert releases == [True]

    # An empty start/reset must not clear again before the next decode.
    backend.start_session()
    backend.reset()
    assert releases == [True]


def test_unloaded_cache_untouched(monkeypatch):
    releases = []
    monkeypatch.setattr(stt_mod, "_clear_mlx_cache", lambda: releases.append(True))
    backend = WhisperBackend("unused")
    backend.feed_chunk(loud())
    backend.reset()
    assert releases == []


def test_whisper_load_populates_transcribe_model_holder(monkeypatch):
    import mlx.core as mx
    from velora_engine import models

    evaluated = []

    class FakeModel:
        @staticmethod
        def parameters():
            return "model-parameters"

    class FakeHolder:
        calls = []
        model = FakeModel()

        @classmethod
        def get_model(cls, model_path, dtype):
            cls.calls.append((model_path, dtype))
            return cls.model

    transcribe_module = types.ModuleType("mlx_whisper.transcribe")
    transcribe_module.ModelHolder = FakeHolder
    monkeypatch.setitem(sys.modules, "mlx_whisper.transcribe", transcribe_module)
    monkeypatch.setattr(models, "ensure_downloaded", lambda _model_id: "/cached/whisper")
    monkeypatch.setattr(mx, "eval", lambda value: evaluated.append(value))

    backend = WhisperBackend("mlx-community/whisper-large-v3-turbo", "auto")
    backend.load()

    assert FakeHolder.calls == [("/cached/whisper", mx.float16)]
    assert evaluated == ["model-parameters"]
    assert backend._loaded is True


def feed_seconds(backend, seconds, chunk=None):
    partials = []
    samples = round(seconds * SAMPLE_RATE)
    data = loud() if chunk is None else chunk
    for start in range(0, samples, len(data)):
        p = backend.feed_chunk(data[:min(len(data), samples - start)])
        if p is not None:
            partials.append(p)
    return partials


def decode_pending_preview(backend):
    request = backend.take_preview_request()
    assert request is not None
    return backend.decode_preview(request), request


def test_audio_span_copies_only_requested_chunk_overlap(whisper, monkeypatch):
    backend, _fake = whisper(["unused"])
    backend._chunks = [
        np.arange(0, 3, dtype=np.float32),
        np.arange(3, 7, dtype=np.float32),
        np.arange(7, 12, dtype=np.float32),
    ]
    backend._samples = 12
    concatenated_lengths = []
    real_concatenate = np.concatenate

    def recording_concatenate(parts, *args, **kwargs):
        concatenated_lengths.append([len(part) for part in parts])
        return real_concatenate(parts, *args, **kwargs)

    monkeypatch.setattr(np, "concatenate", recording_concatenate)
    span = backend._audio_span(4, 10)

    np.testing.assert_array_equal(span, np.arange(4, 10, dtype=np.float32))
    assert concatenated_lengths == [[3, 3]]


def _full_speech_reference(backend):
    parts = []
    frame_samples = stt_mod._SPEECH_FRAME_SAMPLES
    for chunk in backend._chunks:
        frames = len(chunk) // frame_samples
        if not frames:
            continue
        audio = np.asarray(chunk[:frames * frame_samples], dtype=np.float32)
        frames = audio.reshape(frames, frame_samples)
        parts.append(np.sqrt(np.mean(np.square(frames, dtype=np.float64), axis=1)))

    if not parts:
        return backend._silence.speech_level
    return max(backend._silence.speech_level, float(np.percentile(np.concatenate(parts), 90)))


def test_speech_reference_parity():
    backend = WhisperBackend("unused")
    rng = np.random.default_rng(42)
    for size in [0, 1, 319, 320, 321, 1600, 48000, 640, 0]:
        backend.feed_chunk(rng.normal(0, 0.1, size).astype(np.float32))
        assert backend._speech_reference() == _full_speech_reference(backend)

    backend.reset()
    backend.feed_chunk(quiet())
    assert backend._speech_reference() == _full_speech_reference(backend)


def test_speech_rms_analyzed_once(monkeypatch):
    backend = WhisperBackend("unused")
    backend.feed_chunk(loud())
    backend._speech_reference()
    squared_samples = []
    real_square = np.square

    def square(audio, **kwargs):
        squared_samples.append(audio.size)
        return real_square(audio, **kwargs)

    with monkeypatch.context() as patch:
        patch.setattr(np, "square", square)
        backend._speech_reference()
    assert squared_samples == []

    backend.feed_chunk(loud(0.2))
    with monkeypatch.context() as patch:
        patch.setattr(np, "square", square)
        reference = backend._speech_reference()
    assert squared_samples == [CHUNK]
    assert reference == _full_speech_reference(backend)


def test_segment_closes_on_pause(whisper):
    backend, fake = whisper(["seg one"])
    partials = feed_seconds(backend, MIN_SEGMENT_S)  # 10s speech: not yet
    assert partials == [] and fake.calls == []
    partials = feed_seconds(backend, SEGMENT_SILENCE_S, chunk=quiet())  # 0.7s pause
    assert partials == ["seg one"]
    assert backend.take_new_segments() == ["seg one"]
    assert backend.take_new_segments() == []  # consumed
    n_samples, kwargs = fake.calls[0]
    assert n_samples == int((MIN_SEGMENT_S + SEGMENT_SILENCE_S) * SAMPLE_RATE)
    assert kwargs["condition_on_previous_text"] is False
    assert kwargs["initial_prompt"] is None
    assert kwargs["path_or_hf_repo"] == "/fake/model"


def test_production_whisper_does_not_queue_hud_previews_by_default():
    backend = WhisperBackend("mlx-community/whisper-large-v3-turbo", "auto")
    backend._loaded = True  # noqa: SLF001 — no decode occurs in this test
    backend.start_session()

    assert backend.preview_enabled is False
    assert feed_seconds(backend, PREVIEW_FIRST_S + 1) == []
    assert backend.take_preview_request() is None


def test_tiny_capture_tail_skips_whisper_decode(whisper):
    backend, fake = whisper(["invented transcript"])
    tiny = np.full(
        int(MIN_FINAL_AUDIO_S * SAMPLE_RATE) - 1,
        0.1,
        dtype=np.float32,
    )
    backend.feed_chunk(tiny)

    assert backend.finalize() == ""
    assert fake.calls == []


def test_preview_is_requested_early_without_decoding_in_feed(whisper):
    backend, fake = whisper(["early preview"], previews=True)
    assert feed_seconds(backend, PREVIEW_FIRST_S) == []
    assert fake.calls == []

    partial, request = decode_pending_preview(backend)

    assert partial == "early preview"
    assert len(request.audio) == int(PREVIEW_FIRST_S * SAMPLE_RATE)
    assert backend._decoded_samples == 0
    assert backend._segments == []
    assert backend.take_new_segments() == []


def test_early_pause_preview_does_not_commit_segment_state(whisper):
    backend, fake = whisper(["pause preview"], previews=True)
    assert feed_seconds(backend, PREVIEW_MIN_SPAN_S) == []
    assert feed_seconds(backend, PREVIEW_PAUSE_S, chunk=quiet()) == []

    partial, request = decode_pending_preview(backend)

    assert partial == "pause preview"
    assert backend._decoded_samples == 0
    assert backend._segments == []
    assert backend.take_new_segments() == []
    assert int(PREVIEW_MIN_SPAN_S * SAMPLE_RATE) <= len(request.audio) <= int(
        (PREVIEW_MIN_SPAN_S + PREVIEW_PAUSE_S) * SAMPLE_RATE)


def test_pending_preview_window_is_bounded_independently_of_hard_commit(whisper):
    backend, fake = whisper(["latest"], previews=True)
    feed_seconds(backend, PREVIEW_FIRST_S)
    first = backend.take_preview_request()
    assert first is not None

    # Stay below the authoritative hard commit; preview work stays bounded.
    span_s = HARD_SEGMENT_S - 0.1
    feed_seconds(backend, span_s - PREVIEW_FIRST_S)
    latest = backend.take_preview_request()

    assert latest is not None
    assert PREVIEW_WINDOW_S == 12.0 < HARD_SEGMENT_S
    assert len(latest.audio) == int(PREVIEW_WINDOW_S * SAMPLE_RATE)
    assert fake.calls == []


def test_preview_decode_duration_adapts_and_reset_restores_cadence(whisper, monkeypatch):
    backend, _fake = whisper(["adaptive"], previews=True)
    feed_seconds(backend, PREVIEW_FIRST_S)
    request = backend.take_preview_request()
    assert request is not None
    times = iter([10.0, 12.0])
    monkeypatch.setattr(stt_mod.time, "perf_counter", lambda: next(times))

    assert backend.decode_preview(request) == "adaptive"
    assert backend._preview_interval_s == 2.0

    backend.reset()
    assert backend._preview_interval_s == stt_mod.PREVIEW_BASE_INTERVAL_S


def test_committed_decode_still_covers_full_span_after_preview(whisper):
    backend, fake = whisper(
        ["early preview", "committed segment"], previews=True
    )
    feed_seconds(backend, PREVIEW_FIRST_S)
    partial, _request = decode_pending_preview(backend)
    assert partial == "early preview"
    feed_seconds(backend, MIN_SEGMENT_S - PREVIEW_FIRST_S)
    partials = feed_seconds(backend, SEGMENT_SILENCE_S, chunk=quiet())

    assert partials[-1] == "committed segment"
    assert backend.take_new_segments() == ["committed segment"]
    assert backend._decoded_samples == int((MIN_SEGMENT_S + SEGMENT_SILENCE_S) * SAMPLE_RATE)
    assert fake.calls[-1][0] == backend._decoded_samples


def test_preview_does_not_change_short_whole_clip_final(whisper):
    backend, fake = whisper(["early preview", "whole clip final"], previews=True)
    feed_seconds(backend, PREVIEW_FIRST_S)
    partial, _request = decode_pending_preview(backend)
    assert partial == "early preview"
    feed_seconds(backend, 1)

    assert backend.finalize() == "whole clip final"
    assert backend.segments_used_for_final is False
    assert fake.calls[-1][0] == int((PREVIEW_FIRST_S + 1) * SAMPLE_RATE)


def test_preview_does_not_change_long_committed_stitch(whisper):
    backend, _fake = whisper(["unused"], previews=True)

    def by_span(audio, **_kwargs):
        seconds = len(audio) / SAMPLE_RATE
        if seconds == pytest.approx(HARD_SEGMENT_S):
            return "committed segment"
        if seconds == pytest.approx(21):
            return "final tail"
        return "preview only"

    backend._decode = by_span
    feed_seconds(backend, HARD_SEGMENT_S)
    feed_seconds(backend, 21)

    assert backend.take_new_segments() == ["committed segment"]
    assert backend.finalize() == "committed segment final tail"
    assert backend.segments_used_for_final is True


def test_preview_is_not_repeated_during_same_silent_pause(whisper):
    backend, fake = whisper(["early preview"], previews=True)
    feed_seconds(backend, PREVIEW_MIN_SPAN_S)
    feed_seconds(backend, PREVIEW_PAUSE_S, chunk=quiet())
    partial, _request = decode_pending_preview(backend)
    assert partial == "early preview"
    calls_after_preview = len(fake.calls)
    feed_seconds(backend, 3, chunk=quiet())
    assert len(fake.calls) == calls_after_preview
    assert backend.take_preview_request() is None


def test_segment_closes_at_hard_cap_without_pause(whisper):
    backend, fake = whisper(["seg one"])
    partials = feed_seconds(backend, HARD_SEGMENT_S)  # continuous speech
    assert partials == ["seg one"]
    assert fake.calls[0][0] == int(HARD_SEGMENT_S * SAMPLE_RATE)


def test_short_dictation_finalize_redecodes_whole_clip(whisper):
    backend, fake = whisper(["seg one", "whole clip text"])
    feed_seconds(backend, MIN_SEGMENT_S)
    feed_seconds(backend, SEGMENT_SILENCE_S, chunk=quiet())  # one segment closed
    feed_seconds(backend, 5)  # below LONG_DICTATION_S
    text = backend.finalize()
    # Segments were preview-only: the final text is a whole-clip decode.
    assert text == "whole clip text"
    assert backend.segments_used_for_final is False
    assert fake.calls[-1][0] == round((MIN_SEGMENT_S + SEGMENT_SILENCE_S + 5) * SAMPLE_RATE)  # the WHOLE clip


def test_long_dictation_finalize_stitches_segments(whisper):
    backend, fake = whisper(["seg one", "seg two", "the tail"])
    feed_seconds(backend, MIN_SEGMENT_S)
    feed_seconds(backend, SEGMENT_SILENCE_S, chunk=quiet())  # first committed span
    feed_seconds(backend, HARD_SEGMENT_S)  # second span via hard cap
    tail_s = LONG_DICTATION_S + 1 - MIN_SEGMENT_S - SEGMENT_SILENCE_S - HARD_SEGMENT_S
    feed_seconds(backend, tail_s)  # over the whole-clip re-decode threshold
    assert backend.take_new_segments() == ["seg one", "seg two"]
    text = backend.finalize()
    assert text == "seg one seg two the tail"
    assert backend.segments_used_for_final is True
    assert backend.final_tail == "the tail"
    assert fake.calls[-1][0] == round(tail_s * SAMPLE_RATE)  # only the tail decoded
    # state fully reset for the next session
    backend.start_session()
    assert backend.segments_used_for_final is False and backend.final_tail == ""


def test_long_segmented_finalize_does_not_join_the_whole_recording(whisper, monkeypatch):
    backend, fake = whisper(["tail"])
    body_samples = int(LONG_DICTATION_S * SAMPLE_RATE)
    # The tail must carry real speech (built before np.concatenate is
    # patched) or the speechless-tail guard rightly skips its decode.
    tail_audio = np.concatenate([speechy() for _ in range(10)])
    backend._chunks = [np.zeros(body_samples, dtype=np.float32), tail_audio]
    backend._samples = body_samples + len(tail_audio)
    backend._decoded_samples = body_samples
    backend._segments = ["committed"]

    real_concatenate = np.concatenate

    def reject_whole_join(parts, *args, **kwargs):
        # numpy uses concatenate internally (np.percentile in the tail
        # evidence gate) — only the join of the WHOLE recording is the bug.
        sizes = [len(part) for part in parts]
        if sum(sizes) >= backend._samples:
            raise AssertionError(
                "segmented finalize must materialize only its tail")
        return real_concatenate(parts, *args, **kwargs)

    monkeypatch.setattr(np, "concatenate", reject_whole_join)
    assert backend.finalize() == "committed tail"
    assert fake.calls[-1][0] == SAMPLE_RATE


def test_empty_speech_tail_forces_whole_clip_redecode(whisper):
    backend, fake = whisper(["committed prefix", "", "whole clip rescue"])
    feed_seconds(backend, HARD_SEGMENT_S)
    assert backend.take_new_segments() == ["committed prefix"]
    feed_seconds(backend, LONG_DICTATION_S + 1 - HARD_SEGMENT_S)

    assert backend.finalize() == "whole clip rescue"
    assert backend.segments_used_for_final is False
    assert [samples for samples, _ in fake.calls[-2:]] == [
        int((LONG_DICTATION_S + 1 - HARD_SEGMENT_S) * SAMPLE_RATE),
        int((LONG_DICTATION_S + 1) * SAMPLE_RATE),
    ]


def test_initial_prompt_passed_to_every_decode(whisper):
    backend, fake = whisper(["seg one", "tail"])
    backend.initial_prompt = "Glossary: Velora."
    feed_seconds(backend, HARD_SEGMENT_S)
    feed_seconds(backend, 21)  # total 46s → stitched finalize (tail decode)
    backend.finalize()
    assert len(fake.calls) >= 2
    assert all(kw["initial_prompt"] == "Glossary: Velora." for _, kw in fake.calls)


def test_echo_guard_applied_on_segment_decode(whisper):
    backend, fake = whisper(["Glossary: Velora, Wispr Flow. hello there"])
    backend.initial_prompt = "Glossary: Velora, Wispr Flow."
    partials = feed_seconds(backend, HARD_SEGMENT_S)
    assert partials == ["hello there"]


def test_segment_decode_failure_degrades_to_batch(whisper):
    backend, fake = whisper(["whole clip rescue"])
    fake.fail_next = 1
    partials = feed_seconds(backend, HARD_SEGMENT_S)  # decode raises → swallowed
    assert partials == []
    feed_seconds(backend, 5)  # keeps accumulating, no more decode attempts
    assert fake.calls == []
    text = backend.finalize()
    assert text == "whole clip rescue"
    assert backend.segments_used_for_final is False
    assert fake.calls[-1][0] == int((HARD_SEGMENT_S + 5) * SAMPLE_RATE)


def test_transcribe_clip_disables_segmenting(whisper):
    backend, fake = whisper(["whole clip text"])
    pcm = np.concatenate([loud() for _ in range(int(HARD_SEGMENT_S * 10) + 50)])
    text = transcribe_clip(backend, pcm)
    # One whole-clip decode; no in-session segment decodes happened.
    assert text == "whole clip text"
    assert len(fake.calls) == 1
    assert fake.calls[0][0] == len(pcm)
    assert backend.segmenting_enabled is True  # restored


# ---- FakeBackend segment mode --------------------------------------------------


def test_fake_backend_segment_mode(monkeypatch):
    monkeypatch.setenv("VELORA_FAKE_STT_SEGMENTS", "seg one text|seg two text")
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "tail text")
    b = FakeBackend()
    b.start_session()
    partials = []
    for _ in range(4):
        p = b.feed_chunk(np.zeros(FakeBackend.SEGMENT_SAMPLES // 2, dtype=np.float32))
        if p:
            partials.append(p)
    assert partials == ["seg one text", "seg one text seg two text"]
    assert b.take_new_segments() == ["seg one text", "seg two text"]
    assert b.finalize() == "seg one text seg two text tail text"
    assert b.segments_used_for_final is True
    assert b.final_tail == "tail text"


def test_fake_backend_default_mode_unchanged(monkeypatch):
    monkeypatch.delenv("VELORA_FAKE_STT_SEGMENTS", raising=False)
    monkeypatch.delenv("VELORA_FAKE_STT_TEXT", raising=False)
    b = FakeBackend()
    b.start_session()
    assert b.feed_chunk(np.zeros(100, dtype=np.float32)) == "partial after 100 samples"
    assert b.finalize() == FakeBackend.DEFAULT_TEXT
    assert b.segments_used_for_final is False


# ---- glossary prompt -----------------------------------------------------------


def test_build_glossary_prompt_orders_least_to_most_important():
    out = build_glossary_prompt(["User"], ["Learned"], ["Auto"], ["Entity"])
    assert out == "Auto, Learned, User, Entity."


def test_build_glossary_prompt_empty_and_dedup():
    assert build_glossary_prompt([], [], [], []) is None
    assert build_glossary_prompt(["", "  "], [], [], []) is None
    # case-insensitive dedup keeps the most-important (later) spelling/slot
    out = build_glossary_prompt(["Velora"], [], ["velora"], [])
    assert out == "Velora."


def test_build_glossary_prompt_holds_only_vocabulary_words():
    # Whisper decodes prompt words into the transcript at window starts: a
    # "Glossary: " header came back as "Glossary, we can start" in place of
    # a spoken "So" (30 owner takes; 18 of 112 on replay, 0 without the
    # header). Every word the prompt carries must be a vocabulary term.
    out = build_glossary_prompt(["Velora"], ["Wispr Flow"], [], [])
    assert out == "Wispr Flow, Velora."


def test_build_glossary_prompt_cap_keeps_tail():
    user = [f"term{i}" for i in range(30)]
    out = build_glossary_prompt(user, [], [], ["Entity"], cap=5)
    # the cap keeps the LAST (most important) terms — entities above all
    assert out == "term26, term27, term28, term29, Entity."


# ---- prompt-echo guard ---------------------------------------------------------

PROMPT = "Glossary: Velora, Wispr Flow, authCheck."


def test_strip_prompt_echo_noop_cases():
    assert strip_prompt_echo("hello world", None) == "hello world"
    assert strip_prompt_echo("hello world", PROMPT) == "hello world"
    assert strip_prompt_echo("", PROMPT) == ""


def test_strip_prompt_echo_leading_preamble():
    text = "Glossary: Velora, Wispr Flow, authCheck. let's ship it today"
    assert strip_prompt_echo(text, PROMPT) == "let's ship it today"


def test_strip_prompt_echo_preamble_mid_text():
    text = "okay so Glossary: Velora, Wispr Flow. and then we shipped"
    assert strip_prompt_echo(text, PROMPT) == "okay so and then we shipped"


def test_strip_prompt_echo_fuzzy_prefix_without_preamble():
    text = "Velora, Wispr Flow, authCheck. real dictation follows"
    assert strip_prompt_echo(text, PROMPT) == "real dictation follows"


def test_strip_prompt_echo_full_echo_becomes_empty():
    assert strip_prompt_echo("Glossary: Velora, Wispr Flow, authCheck.", PROMPT) == ""


def test_strip_prompt_echo_keeps_real_use_of_terms():
    # A dictation genuinely starting with one or two glossary terms survives.
    assert strip_prompt_echo("Velora crashed again today", PROMPT) == "Velora crashed again today"
    assert strip_prompt_echo("Wispr Flow is the competitor", PROMPT) == "Wispr Flow is the competitor"


def test_strip_prompt_echo_keeps_dictated_word_glossary():
    # The word "glossary" in ordinary prose (no colon, no term run) survives.
    text = "add a glossary section to the doc"
    assert strip_prompt_echo(text, PROMPT) == text


def test_strip_prompt_echo_keeps_glossary_word_deep_in_text():
    # Review finding: "glossary" beyond the first words is dictation, never an
    # echo — even when followed by a real glossary term.
    text = "please add that to the glossary Velora is capitalized"
    assert strip_prompt_echo(text, PROMPT) == text


def test_strip_prompt_echo_requires_prompt_order():
    # Review finding: a genuine dictation reusing glossary words in a DIFFERENT
    # order must survive — only an in-prompt-order run reads as an echo.
    text = "authCheck broke Velora again this morning"
    assert strip_prompt_echo(text, PROMPT) == text


def test_strip_prompt_echo_removes_exact_prompt_tail_after_sentence():
    prompt = "Glossary: Velora, Wispr Flow, LLM, Airlearn."
    text = "Ship the current patch. LLM, Airlearn."
    assert strip_prompt_echo(text, prompt) == "Ship the current patch."


def test_strip_prompt_echo_keeps_single_or_prose_prompt_terms_at_end():
    prompt = "Glossary: Velora, Wispr Flow, LLM, Airlearn."
    assert strip_prompt_echo("We use Airlearn.", prompt) == "We use Airlearn."
    text = "We compare LLM and Airlearn."
    assert strip_prompt_echo(text, prompt) == text


def test_strip_prompt_echo_keeps_reversed_prompt_tail():
    prompt = "Glossary: Velora, Wispr Flow, LLM, Airlearn."
    text = "Ship the current patch. Airlearn, LLM."
    assert strip_prompt_echo(text, prompt) == text


def test_strip_prompt_echo_does_not_apply_trailing_guard_to_a_segment():
    prompt = "Glossary: Velora, Wispr Flow, Alice, Bob."
    text = "Confirmed the attendees. Alice, Bob."
    assert strip_prompt_echo(text, prompt, allow_trailing=False) == text


# ---- empty-decode speech protection (review finding) ----------------------------


def test_empty_speech_decode_keeps_audio_pending(whisper):
    # A span that HAD speech but decoded to "" must stay un-consumed: marking
    # it decoded would drop those words from the stitched final.
    backend, fake = whisper(["", "recovered text"])
    feed_seconds(backend, MIN_SEGMENT_S)
    feed_seconds(backend, SEGMENT_SILENCE_S, chunk=quiet())
    assert len(fake.calls) == 1  # decode happened, returned ""
    assert backend._decoded_samples == 0  # noqa: SLF001 — audio NOT consumed
    assert backend.take_new_segments() == []
    # after the ~3s backoff, the retry decodes the WHOLE span again (larger)
    feed_seconds(backend, 3.5)
    feed_seconds(backend, SEGMENT_SILENCE_S, chunk=quiet())
    assert len(fake.calls) == 2
    assert fake.calls[1][0] > fake.calls[0][0]  # span grew — nothing lost
    assert backend.take_new_segments() == ["recovered text"]


# Prompted decodes that must trigger the prompt-free retry: the model looping
# on the glossary, and a verbatim echo of the prompt.
PROMPT_HALLUCINATION = {
    "text": "Glossary. " * 20,
    "segments": [
        {
            "text": "Glossary. " * 20,
            "compression_ratio": 10.89,
            "avg_logprob": -0.1,
            "no_speech_prob": 0.0,
        }
    ],
}
PROMPT_ECHO = {
    "text": "Glossary: project.md.",
    "segments": [
        {
            "text": "Glossary: project.md.",
            "compression_ratio": 0.5,
            "avg_logprob": -0.1,
            "no_speech_prob": 0.0,
        }
    ],
}


def test_prompt_hallucination_retries_speech_without_glossary(whisper):
    backend, fake = whisper([PROMPT_HALLUCINATION, "recovered speech"])
    backend.initial_prompt = "Glossary: project.md."
    feed_seconds(backend, 2.5, chunk=speechy())

    assert backend.finalize() == "recovered speech"
    assert len(fake.calls) == 2
    assert fake.calls[0][1]["initial_prompt"] == "Glossary: project.md."
    assert fake.calls[1][1]["initial_prompt"] is None
    assert fake.calls[1][1]["temperature"] == 0.0


def test_prompt_echo_stripped_to_empty_retries_speech_without_glossary(whisper):
    backend, fake = whisper([PROMPT_ECHO, "recovered speech"])
    backend.initial_prompt = "Glossary: project.md."
    feed_seconds(backend, 2.5, chunk=speechy())

    assert backend.finalize() == "recovered speech"
    assert len(fake.calls) == 2
    assert fake.calls[-1][1]["initial_prompt"] is None
    assert fake.calls[-1][1]["temperature"] == 0.0


def test_prompt_hallucination_does_not_retry_silence(whisper):
    backend, fake = whisper([PROMPT_HALLUCINATION, "invented words"])
    backend.initial_prompt = "Glossary: project.md."
    feed_seconds(backend, 2.5, chunk=quiet())

    assert backend.finalize() == ""
    assert fake.calls == []


def test_non_prompt_empty_decode_on_noise_does_not_invent_words(whisper):
    no_speech = {
        "text": "",
        "segments": [
            {
                "text": "",
                "compression_ratio": 0.1,
                "avg_logprob": -2.0,
                "no_speech_prob": 0.99,
            }
        ],
    }
    backend, fake = whisper([no_speech, "invented words"])
    backend.initial_prompt = "Glossary: project.md."
    # Loud enough to reach the model: quiet stationary noise is room tone now.
    feed_seconds(backend, 2.5, chunk=loud(0.05))

    assert backend.finalize() == ""
    assert len(fake.calls) == 1


def test_prompt_hallucination_on_stationary_noise_does_not_retry(whisper):
    backend, fake = whisper([PROMPT_HALLUCINATION, "invented words"])
    backend.initial_prompt = "Glossary: project.md."
    # Loud enough to reach the model: quiet stationary noise is room tone now.
    feed_seconds(backend, 2.5, chunk=loud(0.05))

    assert backend.finalize() == ""
    assert len(fake.calls) == 1


def test_prompt_free_retry_failure_degrades_to_empty_final(whisper):
    backend, fake = whisper([PROMPT_HALLUCINATION, RuntimeError("retry decode boom")])
    backend.initial_prompt = "Glossary: project.md."
    feed_seconds(backend, 2.5, chunk=speechy())

    assert backend.finalize() == ""
    assert len(fake.calls) == 2


def test_prompt_retry_uses_session_snapshot_when_prompt_changes_mid_decode(whisper):
    backend, fake = whisper([PROMPT_ECHO, "recovered speech"])
    backend.initial_prompt = "Glossary: project.md."

    def replace_shared_prompt(call_number, _kwargs):
        if call_number == 1:
            backend.initial_prompt = "Glossary: another-session.md."

    fake.on_call = replace_shared_prompt
    feed_seconds(backend, 2.5, chunk=speechy())

    assert backend.finalize() == "recovered speech"
    assert len(fake.calls) == 2
    assert fake.calls[0][1]["initial_prompt"] == "Glossary: project.md."
    assert fake.calls[1][1]["initial_prompt"] is None


def test_prompt_hallucination_retries_whole_clip_after_segment_commit(whisper):
    backend, fake = whisper(["early segment", PROMPT_HALLUCINATION, "recovered whole clip"])
    backend.initial_prompt = "Glossary: project.md."
    feed_seconds(backend, MIN_SEGMENT_S, chunk=speechy())
    feed_seconds(backend, SEGMENT_SILENCE_S, chunk=quiet())

    assert backend._span_had_speech is False  # noqa: SLF001 — segment was committed
    assert backend.finalize() == "recovered whole clip"
    assert len(fake.calls) == 3
    assert fake.calls[-1][1]["initial_prompt"] is None
    assert fake.calls[-1][1]["temperature"] == 0.0


def test_true_silence_span_is_consumed(whisper):
    # An all-silence span is consumed without decoding or retrying.
    backend, fake = whisper([""])
    feed_seconds(backend, MIN_SEGMENT_S + 1, chunk=quiet())
    assert len(fake.calls) == 0
    assert backend._decoded_samples > 0  # noqa: SLF001 — silence consumed


# ---- speechless-span hallucination guard (field bug, 2026-08-04) -------------
# Two ~50s dictations came back with "Closed Captioning by ..." credits and a
# trailing "Thank you." fabricated from the stop pause / stop-key click. The
# segments carried confident metadata (no_speech_prob=0.00, clean logprob and
# compression), so only audio evidence can catch the class.


def test_speechless_direct_span_makes_no_model_call(whisper):
    backend, fake = whisper(["fabricated text"])

    assert backend._decode(np.zeros(SAMPLE_RATE, dtype=np.float32), had_speech=False) == ""
    assert fake.calls == []


def test_speechless_span_keeps_info_log(whisper, caplog):
    # Bench tooling reads this bounded info event when a decode is skipped.
    backend, _fake = whisper(["unused"])
    with caplog.at_level(logging.INFO, logger="velora.stt"):
        backend._decode(np.zeros(SAMPLE_RATE, dtype=np.float32), had_speech=False)

    assert any(
        record.name == "velora.stt"
        and record.levelno == logging.INFO
        and "skipped decode of a speechless span" in record.message
        for record in caplog.records
    )


def test_speechless_span_skips_prompt_free_recovery(whisper, monkeypatch):
    # A rejected prompted result used to trigger a second decode, then the
    # speechless guard discarded its text. Neither decode is needed now.
    rejected = {"text": "loop", "segments": [{"text": "loop", "compression_ratio": 9.0}]}
    backend, fake = whisper([rejected, "recovered words"])
    backend.initial_prompt = "Velora"
    monkeypatch.setattr(stt_mod, "_has_speech_like_modulation", lambda _audio: True)

    assert backend._decode(np.zeros(SAMPLE_RATE, dtype=np.float32), had_speech=True) == ""
    assert fake.calls == []


def test_speechless_span_skips_failed_recovery(whisper, monkeypatch):
    # The optional recovery could fail in base; its failure was caught and the
    # speechless guard still returned an empty result.
    rejected = {"text": "loop", "segments": [{"text": "loop", "compression_ratio": 9.0}]}
    backend, fake = whisper([rejected, RuntimeError("recovery failed")])
    backend.initial_prompt = "Velora"
    monkeypatch.setattr(stt_mod, "_has_speech_like_modulation", lambda _audio: True)

    assert backend._decode(np.zeros(SAMPLE_RATE, dtype=np.float32), had_speech=True) == ""
    assert fake.calls == []


def test_speech_level_span_keeps_stock_decode(whisper):
    # Speech evidence preserves the existing model call and returned text.
    backend, fake = whisper(["spoken words"])

    assert backend._decode(np.tile(speechy(), 4), had_speech=True) == "spoken words"
    assert len(fake.calls) == 1


def test_stop_click_tail_skips_model(whisper):
    # A stop click alone cannot supply speech evidence when the final 0.3 s is
    # excluded from the integrity check.
    backend, fake = whisper(["spoken words"])
    click = np.full(int(0.25 * SAMPLE_RATE), 0.1, dtype=np.float32)
    noise = np.concatenate((np.zeros(SAMPLE_RATE, dtype=np.float32), click))

    assert backend._decode(noise, had_speech=True, ignore_stop_tail=True) == ""
    assert fake.calls == []


def test_stop_tail_precheck_preserves_speech(whisper):
    # A real phrase before the stop click still sends the full span to Whisper.
    backend, fake = whisper(["spoken words"])
    click = np.full(int(0.25 * SAMPLE_RATE), 0.1, dtype=np.float32)
    speech = np.concatenate((np.tile(speechy(), 4), np.zeros(CHUNK), click))

    assert backend._decode(speech, had_speech=True, ignore_stop_tail=True) == "spoken words"
    assert len(fake.calls) == 1
    assert fake.calls[0][0] == len(speech)


def test_speechless_segment_error_contract(whisper):
    # A silent segment cannot fail decoding; later speech still uses the
    # existing failed-segment path and whole-clip fallback at stop.
    backend, fake = whisper([RuntimeError("decode boom"), "whole clip rescue"])
    feed_seconds(backend, HARD_SEGMENT_S, chunk=quiet())

    assert fake.calls == []
    assert backend._segment_decode_failed is False
    assert backend._decoded_samples > 0

    feed_seconds(backend, HARD_SEGMENT_S, chunk=speechy())

    assert backend._segment_decode_failed is True
    assert len(fake.calls) == 1
    assert fake.calls[0][0] == int(HARD_SEGMENT_S * SAMPLE_RATE)
    assert backend.finalize() == "whole clip rescue"
    assert backend.segments_used_for_final is False
    # The whole-clip decode drops the dead air before the first word and
    # keeps 0.3 s of lead-in.
    assert fake.calls[-1][0] == int((HARD_SEGMENT_S + 0.3) * SAMPLE_RATE)


def test_speechless_finalize_error_contract(whisper):
    # A stop click makes the tracker mark speech, but the final integrity
    # span is silent. Later real speech still reaches the caller error path.
    backend, fake = whisper([RuntimeError("decode boom")])
    feed_seconds(backend, 5, chunk=quiet())
    backend.feed_chunk(loud())

    assert backend.finalize() == ""
    assert fake.calls == []
    assert backend._segment_decode_failed is False

    feed_seconds(backend, 5, chunk=speechy())

    with pytest.raises(RuntimeError, match="decode boom"):
        backend.finalize()
    assert len(fake.calls) == 1
    assert fake.calls[0][0] == 5 * SAMPLE_RATE
    assert backend._segment_decode_failed is False


def test_speechless_batch_clip_skips_model_decode(whisper):
    backend, fake = whisper(["Closed Captioning by Example"])
    feed_seconds(backend, 5.0, chunk=quiet())

    assert backend.finalize() == ""
    assert fake.calls == []


def test_sparse_speech_in_long_batch_is_not_dropped(whisper):
    backend, fake = whisper(["sparse but real speech"])
    backend.segmenting_enabled = False
    feed_seconds(backend, 59.0, chunk=quiet())
    feed_seconds(backend, 1.0, chunk=speechy())

    assert backend.finalize() == "sparse but real speech"
    assert len(fake.calls) == 1


def test_batch_stop_click_does_not_become_transcript(whisper):
    backend, fake = whisper(["Thank you."])
    pcm = np.zeros(60 * SAMPLE_RATE, dtype=np.float32)
    pcm[-int(0.25 * SAMPLE_RATE):] = 0.1

    assert transcribe_clip(backend, pcm) == ""
    assert len(fake.calls) == 0


# Whisper reads 30 s per pass and pads a shorter remainder to a full window.
# Over a 30.4 s take that ends in a pause, the remainder pass writes
# "Thank you." stamped 30.0-60.0 s, past the end of the audio.
PADDED_REMAINDER = {
    "text": " we shipped it. Thank you.",
    "segments": [
        {"text": " we shipped it.", "start": 0.0, "end": 29.6,
         "compression_ratio": 1.2, "avg_logprob": -0.3, "no_speech_prob": 0.0},
        {"text": " Thank you.", "start": 30.0, "end": 60.0,
         "compression_ratio": 0.6, "avg_logprob": -0.7, "no_speech_prob": 0.0},
    ],
}


def test_padding_segment_over_a_pause_is_dropped(whisper):
    backend, _ = whisper([PADDED_REMAINDER])
    backend.segmenting_enabled = False
    feed_seconds(backend, 30.0, chunk=speechy())
    feed_seconds(backend, 0.4, chunk=quiet())

    assert backend.finalize() == "we shipped it."


def test_padding_segment_over_speech_is_kept(whisper):
    backend, _ = whisper([PADDED_REMAINDER])
    backend.segmenting_enabled = False
    feed_seconds(backend, 31.0, chunk=speechy())

    assert backend.finalize() == "we shipped it. Thank you."


def test_quiet_last_segment_ending_past_the_audio_is_kept(whisper):
    # Timestamps can overrun the audio a little on a normal last segment.
    # Mostly inside the audio, it is speech even below speaking level.
    overrun = {
        "text": " we shipped it. and then we left",
        "segments": [
            {"text": " we shipped it.", "start": 0.0, "end": 18.0,
             "compression_ratio": 1.2, "avg_logprob": -0.3, "no_speech_prob": 0.0},
            {"text": " and then we left", "start": 18.0, "end": 20.5,
             "compression_ratio": 1.1, "avg_logprob": -0.5, "no_speech_prob": 0.0},
        ],
    }
    backend, _ = whisper([overrun])
    backend.segmenting_enabled = False
    feed_seconds(backend, 18.0, chunk=speechy())
    feed_seconds(backend, 2.0, chunk=0.3 * speechy())

    assert backend.finalize() == "we shipped it. and then we left"


def test_speechless_tail_is_never_decoded(whisper):
    backend, fake = whisper(["segment one", "segment two", "Thank you."])
    feed_seconds(backend, HARD_SEGMENT_S)
    feed_seconds(backend, HARD_SEGMENT_S)
    # Trailing pause at room-tone level, then the stop-key click itself.
    feed_seconds(backend, 0.6, chunk=np.full(CHUNK, 0.006, dtype=np.float32))
    backend.feed_chunk(loud())
    text = backend.finalize()
    assert text == "segment one segment two"
    assert backend.final_tail == ""
    assert len(fake.calls) == 2  # the tail decode never ran


# ---- room tone (2026-10-28) ---------------------------------------------------
# Both speech gates compare a span with the session's own level, so a take of
# nothing but room tone sets that level itself. Archived take 604 was a steady
# room at 0.0024 RMS with 0.005 bumps, and it reached Whisper as "Thank you.".
# Over 1,108 archived takes with words, quiet speech rose at least 14.3 dB
# above the take's noise floor; no-speech takes that reached Whisper rose
# 8.9 dB at most.


def room(seconds: float, rms: float, seed: int = 7) -> np.ndarray:
    """Deterministic stationary noise at a given RMS."""
    noise = np.random.default_rng(seed).standard_normal(int(seconds * SAMPLE_RATE))
    return (rms * noise).astype(np.float32)


def bursts(seconds: float, peak_rms: float, floor_rms: float) -> np.ndarray:
    """Syllable-rate (4 Hz) voiced bursts over a room floor."""
    t = np.arange(int(seconds * SAMPLE_RATE), dtype=np.float32) / SAMPLE_RATE
    envelope = np.square(np.sin(2 * np.pi * 4 * t))
    voiced = np.sqrt(2) * peak_rms * envelope * np.sin(2 * np.pi * 180 * t)
    return (voiced + room(seconds, floor_rms, seed=11)).astype(np.float32)


def dictate(backend, take: np.ndarray) -> str:
    """Feed a take in the app's 100 ms chunks, then stop."""
    for start in range(0, len(take), CHUNK):
        backend.feed_chunk(take[start:start + CHUNK])
    return backend.finalize()


def test_room_tone_take_makes_no_model_call(whisper):
    # The take-604 shape: a quiet room whose bumps rise ~7 dB over its floor.
    backend, fake = whisper(["Thank you."])
    take = np.concatenate((room(1.0, 0.0024), room(1.2, 0.0055, seed=8), room(0.8, 0.0024, seed=9)))

    assert dictate(backend, take) == ""
    assert fake.calls == []


def test_room_tone_after_capture_warmup_makes_no_model_call(whisper):
    # Capture warm-up writes zeros first. They are digital silence, not room,
    # and must not pin the noise floor at zero.
    backend, fake = whisper(["Thank you."])
    warmup = np.zeros(int(0.6 * SAMPLE_RATE), dtype=np.float32)
    take = np.concatenate((warmup, room(1.0, 0.0024), room(1.2, 0.0055, seed=8), room(0.8, 0.0024, seed=9)))

    assert dictate(backend, take) == ""
    assert fake.calls == []


def test_quiet_speech_over_quiet_room_still_decodes(whisper):
    # The take-1047 shape: a quiet speaker (0.0066) rising ~17 dB over the room.
    backend, fake = whisper(["quiet but real words"])
    take = np.concatenate((room(0.5, 0.0009), bursts(3.0, 0.0066, 0.0009), room(0.5, 0.0009, seed=3)))

    assert dictate(backend, take) == "quiet but real words"
    assert len(fake.calls) == 1


def test_speech_over_a_loud_room_still_decodes(whisper):
    # A cafe: speech only ~8 dB over a loud floor. Loud spans are exempt.
    backend, fake = whisper(["order for Sushil"])
    take = np.concatenate((room(0.5, 0.03), bursts(3.0, 0.08, 0.03), room(0.5, 0.03, seed=3)))

    assert dictate(backend, take) == "order for Sushil"
    assert len(fake.calls) == 1


def test_speech_bearing_tail_still_decodes(whisper):
    backend, fake = whisper(["segment one", "segment two", "and that is it"])
    feed_seconds(backend, HARD_SEGMENT_S)
    feed_seconds(backend, HARD_SEGMENT_S)
    feed_seconds(backend, 0.5, chunk=speechy())
    feed_seconds(backend, 0.5, chunk=quiet())
    text = backend.finalize()
    assert text == "segment one segment two and that is it"
    assert backend.final_tail == "and that is it"
    assert len(fake.calls) == 3


def test_tail_speech_evidence_gates():
    level = 0.1
    room_tone = np.full(SAMPLE_RATE, 0.006, dtype=np.float32)
    assert not stt_mod._tail_speech_evidence(room_tone, level)
    # A click confined to the final 0.3s (the stop keypress) is not evidence.
    click = room_tone.copy()
    click[-int(0.25 * SAMPLE_RATE):] = 0.08
    assert not stt_mod._tail_speech_evidence(click, level)
    # A real trailing phrase before the stop is evidence.
    phrase = room_tone.copy()
    phrase[: int(0.4 * SAMPLE_RATE)] = 0.06
    assert stt_mod._tail_speech_evidence(phrase, level)


def test_single_blip_span_does_not_count_as_speech(whisper):
    # One 100ms room-tone blip over the adaptive threshold used to arm the
    # tail decode; a span needs a sustained 0.2s run to count.
    backend, _fake = whisper(["unused"])
    feed_seconds(backend, 1, chunk=quiet())
    backend.feed_chunk(loud())
    assert backend._span_had_speech is False  # noqa: SLF001 — single blip
    backend.feed_chunk(loud())
    backend.feed_chunk(loud())
    assert backend._span_had_speech is True  # noqa: SLF001 — sustained run
