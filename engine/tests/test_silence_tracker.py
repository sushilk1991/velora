"""The energy-based silence tracker: pauses while recording, and the trim of
dead air before the final decode."""

from __future__ import annotations

import numpy as np
import pytest

from velora_engine.stt import (
    SAMPLE_RATE,
    ParakeetBackend,
    SilenceTracker,
    WhisperBackend,
)


def _tone(seconds: float, amp: float = 0.15) -> np.ndarray:
    n = int(round(seconds * SAMPLE_RATE))
    t = np.arange(n, dtype=np.float32) / SAMPLE_RATE
    return (amp * np.sin(2 * np.pi * 220 * t)).astype(np.float32)


def _silence(seconds: float) -> np.ndarray:
    return np.zeros(int(round(seconds * SAMPLE_RATE)), dtype=np.float32)


def test_trailing_silence_counts_since_the_last_speech():
    tracker = SilenceTracker()
    assert tracker.feed(_tone(0.1, amp=0.1)) is True
    assert tracker.trailing_silence_s == 0.0
    for _ in range(5):
        assert tracker.feed(_silence(0.1)) is False
    assert tracker.trailing_silence_s == pytest.approx(0.5)

    level = tracker.speech_level
    tracker.consume_pause()
    assert tracker.trailing_silence_s == 0.0
    assert tracker.speech_level == level


def test_trim_drops_dead_air_and_never_the_whole_clip():
    tracker = SilenceTracker()
    tracker.feed(_tone(0.1, amp=0.1))
    clip = np.concatenate([_silence(1.0), _tone(1.0), _silence(1.0)])
    kept = clip[int(0.7 * SAMPLE_RATE):int(2.3 * SAMPLE_RATE)]
    assert np.array_equal(tracker.trim_silence(clip), kept)
    tight = np.concatenate([_silence(0.4), _tone(1.0), _silence(0.5)])
    assert tracker.trim_silence(tight) is tight
    assert tracker.trim_silence(_silence(2.0)).size == 2 * SAMPLE_RATE


@pytest.mark.parametrize("backend_type, ready, decode", [
    (WhisperBackend, "_loaded", "_decode"), (ParakeetBackend, "_model", "_transcribe")])
def test_finalize_trims_leading_and_trailing_silence(monkeypatch, backend_type, ready, decode):
    clip = np.concatenate([_silence(1.0), _tone(1.0, amp=0.2), _silence(2.5)])
    chunk = SAMPLE_RATE // 10
    backend = backend_type("unused")
    setattr(backend, ready, True)
    seen: list[int] = []
    monkeypatch.setattr(
        backend, decode, lambda audio, **_kwargs: seen.append(len(audio)) or "hello world")

    for i in range(0, len(clip), chunk):
        backend.feed_chunk(clip[i : i + chunk])

    assert backend.finalize() == "hello world"
    assert len(seen) == 1
    assert seen[0] < len(clip) * 0.5
