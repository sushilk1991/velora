"""Word/timestamp agreement, structured preview state and adaptive cadence."""

import numpy as np
import pytest

import velora_engine.stt as stt_mod
from velora_engine.preview_agreement import PreviewState, StreamingLocalAgreement, TimedLocalAgreement
from velora_engine.stt import (
    SAMPLE_RATE,
    ParakeetBackend,
    WhisperBackend,
    WhisperPreviewRequest,
)

pytestmark = pytest.mark.usefixtures("fake_stt")

CHUNK = SAMPLE_RATE // 10  # 100ms feed chunks, like the app sends


def loud() -> np.ndarray:
    return np.full(CHUNK, 0.1, dtype=np.float32)


def request(committed=()) -> WhisperPreviewRequest:
    return WhisperPreviewRequest(
        audio=np.zeros(SAMPLE_RATE, dtype=np.float32),
        committed_segments=tuple(committed),
    )


def sequence_decoder(texts):
    """Stub decode returning the queued texts in order (last repeats)."""
    queue = list(texts)

    def decode(_audio, **_kwargs):
        return queue.pop(0) if len(queue) > 1 else queue[0]

    return decode


# ---- pure gate: update() and the display policy --------------------------------

# method, then (decoded window, text the gate returns) per step.
GATE_SEQUENCES = {
    "stable prefix commits, volatile tail holds": ("update", [
        ("hello brave world", ""),  # one window: nothing agreed
        ("hello brave word", "hello brave"),
        ("hello brave word now", "hello brave word")]),
    "tail churn never reaches confirmed text": ("update", [
        ("hello brave world", ""), ("hello brave word", "hello brave"),
        ("hello brave worm", "hello brave"), ("hello brave worlds", "hello brave")]),
    # Words are keyed without case/edge punctuation; the newer decode's
    # surface form comes back, and a later window can still re-case it.
    "latest casing and punctuation win": ("update", [
        ("Hello world this", ""),
        ("hello, WORLD. this again", "hello, WORLD. this"),
        ("Hello world... this again now", "Hello world... this again")]),
    "pure punctuation tokens never agree": ("update", [
        ("hello , world", ""), ("hello . world", "hello")]),
    # Empty ticks do not break the pair: the next window still agrees.
    "empty input is not a window": ("update", [
        ("hello world", ""), ("", ""), ("   ", ""), ("hello world again", "hello world")]),
    "unanchored rewrite cannot replace confirmed words": ("update", [
        ("one two three", ""), ("one two three four", "one two three"),
        ("new unrelated words", "one two three"),
        ("new unrelated words again", "one two three")]),
    # A lone first preview still shows; from the second window only agreed words do.
    "display: first window passes through": ("display_update", [
        ("hello brave world", "hello brave world"), ("hello brave word", "hello brave"),
        ("hello brave word now", "hello brave word")]),
    # A fully rewritten hypothesis (or a slid window) shows the new text and
    # re-seeds agreement on it instead of emitting nothing.
    "display: zero overlap restarts": ("display_update", [
        ("hello world", "hello world"), ("goodbye now", "goodbye now"),
        ("goodbye now friend", "goodbye now")]),
    "display: empty input returns confirmed, not stale raw": ("display_update", [
        ("hello world", "hello world"), ("hello world again", "hello world"),
        ("", "hello world")]),
}


@pytest.mark.parametrize("method, steps", GATE_SEQUENCES.values(), ids=GATE_SEQUENCES.keys())
def test_gate_sequences(method, steps):
    gate = StreamingLocalAgreement()
    assert [getattr(gate, method)(text) for text, _ in steps] == [shown for _, shown in steps]


def test_reset_clears_previous_and_confirmed():
    gate = StreamingLocalAgreement()
    gate.update("hello world")
    gate.update("hello world again")
    assert gate.confirmed_text == "hello world"

    gate.reset()

    assert gate.confirmed_text == ""
    assert gate.tentative_text == ""
    assert gate.has_previous is False
    assert gate.update("hello world again") == ""  # back to a first window


# ---- backend wiring -------------------------------------------------------------


def test_parakeet_preview_gates_open_span_behind_verbatim_committed(monkeypatch):
    monkeypatch.setattr(stt_mod, "_clear_mlx_cache", lambda: None)
    backend = ParakeetBackend("unused")
    backend._transcribe = sequence_decoder(  # noqa: SLF001
        ["hello brave world", "hello brave word", "fresh span words"]
    )
    committed = ("Already DONE.",)

    assert (
        backend.decode_preview(request(committed))
        == "Already DONE. hello brave world"
    )
    assert backend.decode_preview(request(committed)) == "Already DONE. hello brave"
    # A new committed segment starts a new open span: agreement restarts and
    # the (single) first window of the new span passes through in full.
    assert (
        backend.decode_preview(request(("Already DONE.", "next seg")))
        == "Already DONE. next seg fresh span words"
    )


def test_backend_reset_clears_preview_agreement(monkeypatch):
    monkeypatch.setattr(stt_mod, "_clear_mlx_cache", lambda: None)
    backend = WhisperBackend("unused")
    backend._decode = sequence_decoder(["hello world", "hello world again"])  # noqa: SLF001
    backend.decode_preview(request())
    backend.decode_preview(request())
    assert backend._preview_agreement.confirmed_text == "hello world"  # noqa: SLF001

    backend.reset()

    assert backend._preview_agreement.has_previous is False  # noqa: SLF001
    assert backend._preview_agreement_committed == ()  # noqa: SLF001


# ---- adaptive cadence and structured state -------------------------------------


def test_parakeet_pacing_recovers_after_slow_decode(monkeypatch):
    backend = ParakeetBackend("unused")
    backend._transcribe = sequence_decoder(["hello world"])
    times = iter([0, 2, 2, 2.4, 2.4, 2.41])
    monkeypatch.setattr(stt_mod.time, "perf_counter", lambda: next(times))
    for expected in (1.5, 0.46, 0.25):
        backend.decode_preview(request())
        assert backend._preview_interval_s == pytest.approx(expected)
    backend.reset()
    assert backend._preview_interval_s == 0.25
    assert backend.last_preview_state is None


def test_state_first_window_is_tentative_and_never_fake_confirmed():
    gate = StreamingLocalAgreement()
    assert gate.state_update("hello brave world") == PreviewState("", "hello brave world")
    assert gate.state_update("hello brave word") == PreviewState("hello brave", "word")
    assert gate.state_update(None).full_text == "hello brave word"


@pytest.mark.parametrize("original,rewritten", [
    ("we do not want this", "we don't want this"),
    ("we don't want this", "we do not want this"),
    ("hello brave new world", "hello brave old world"),
])
def test_upstream_rewrite_reanchors_and_advances_without_retraction(original, rewritten):
    gate = StreamingLocalAgreement()
    gate.update(original)
    assert gate.update(original + " today") == original
    assert gate.update(rewritten + " today") == original
    assert gate.update(rewritten + " today again") == original + " today"
    assert gate.tentative_text == "again"
    assert gate.update(rewritten + " today again soon") == original + " today again"


def token(text, start, end):
    return stt_mod._Token(text, start, end)


def test_timed_agreement_holds_right_edge_then_confirms_and_slides():
    gate = TimedLocalAgreement()
    first = [token(" Hello", 0, .3), token(" world", .4, .9)]
    assert gate.state_update(first, 1.0) == PreviewState("", "Hello world")
    assert gate.state_update(first, 1.0) == PreviewState("Hello", "world")
    assert gate.last_committed_end_s == .3
    assert gate.state_update(first, 1.2) == PreviewState("Hello world", "")
    shifted = [token(" world", .45, .95), token(" again", 1.0, 1.4)]
    assert gate.state_update(shifted, 1.8) == PreviewState("Hello world", "again")
    assert gate.state_update(shifted, 1.9) == PreviewState("Hello world again", "")
    assert gate.last_committed_end_s == 1.4
    gate.reset()
    assert gate.last_committed_end_s == 0
    assert gate.state_update(shifted, 1.9).confirmed == ""


def test_timed_agreement_rejects_wrong_time_and_repeated_word_aliases():
    gate = TimedLocalAgreement()
    gate.state_update([token(" no", 0, .2), token(" no", .8, 1.0)], 1.5)
    # The second no is a distinct token, never the earlier word at t=0.
    assert gate.state_update([token(" no", .8, 1.0)], 1.5) == PreviewState("no", "")
    assert gate.state_update([token(" no", 2, 2.2)], 2.6) == PreviewState("no", "no")


@pytest.mark.parametrize("backend_type,method", [(WhisperBackend, "_decode"), (ParakeetBackend, "_transcribe")])
def test_backend_preview_gates_open_span_behind_verbatim_committed(backend_type, method):
    backend = backend_type("unused")
    setattr(backend, method, sequence_decoder(
        ["hello brave world", "hello brave word", "hello brave word now"]))
    committed = ("Already DONE.",)
    assert backend.decode_preview(request(committed)) == "Already DONE. hello brave world"
    assert backend.last_preview_state == PreviewState("Already DONE.", "hello brave world")
    assert backend.decode_preview(request(committed)) == "Already DONE. hello brave"
    assert backend.last_preview_state == PreviewState("Already DONE. hello brave", "word")
    assert backend.decode_preview(request(committed)) == "Already DONE. hello brave word"
    backend.reset()
    assert backend.last_preview_state is None


def test_parakeet_timed_preview_uses_absolute_offset_and_trims_window():
    backend = ParakeetBackend("unused")
    backend._decode_tokens = lambda audio: [token(" hello", 0, .4), token(" world", .5, .9)]
    snap = WhisperPreviewRequest(np.zeros(SAMPLE_RATE * 2, dtype=np.float32), ("prefix",), 20 * SAMPLE_RATE)
    assert backend.decode_preview(snap) == "prefix hello world"
    assert backend.last_preview_state == PreviewState("prefix", "hello world")
    assert backend.decode_preview(snap) == "prefix hello world"
    assert backend.last_preview_state == PreviewState("prefix hello world", "")
    assert backend._timed_agreement.last_committed_end_s == 20.9
    backend.preview_enabled = True
    backend._samples = 22 * SAMPLE_RATE
    backend._chunks = [np.zeros(SAMPLE_RATE, dtype=np.float32)] * 22
    backend._preview_had_new_speech = True
    backend._queue_preview_if_due()
    pending = backend.take_preview_request()
    assert pending.start_sample == int(19.9 * SAMPLE_RATE)
    assert len(pending.audio) < 3 * SAMPLE_RATE


def test_timed_parakeet_window_stays_small_and_keeps_all_confirmed_words():
    backend = ParakeetBackend("unused")
    backend._model = object()
    backend.preview_enabled = True
    sizes = []

    def decode(audio):
        sizes.append(len(audio))
        start = float(audio[0]) - 1
        end = float(audio[-1]) - 1 + 1 / SAMPLE_RATE
        return [token(" w" + str(i), i - start, i + .2 - start)
                for i in range(int(np.ceil(start)), int(np.floor(end - .2)) + 1)]

    backend._decode_tokens = decode
    samples = 35 * SAMPLE_RATE
    for start in range(0, samples, SAMPLE_RATE // 20):
        # Absolute time in the PCM lets the fake decoder report real offsets.
        chunk = np.arange(start, start + SAMPLE_RATE // 20, dtype=np.float32) / SAMPLE_RATE + 1
        backend.feed_chunk(chunk)
        pending = backend.take_preview_request()
        if pending is not None:
            backend.decode_preview(pending)
    state = backend.last_preview_state
    assert state is not None
    assert state.confirmed.split() == ["w" + str(i) for i in range(35)]
    assert max(sizes) < 3 * SAMPLE_RATE
    assert backend._decoded_samples == 0  # preview trim never commits final audio


def test_empty_timed_pass_preserves_confirmed_state():
    backend = ParakeetBackend("unused")
    backend._decode_tokens = lambda audio: [token(" hello", 0, .3)]
    backend.decode_preview(request())
    backend.decode_preview(request())
    backend._decode_tokens = lambda audio: []
    assert backend.decode_preview(request()) == "hello"
    assert backend.last_preview_state == PreviewState("hello", "")


@pytest.mark.parametrize("backend_type,method,ready", [
    (WhisperBackend, "_decode", "_loaded"),
    (ParakeetBackend, "_transcribe", "_model"),
])
def test_segment_commit_clears_structured_preview_state(backend_type, method, ready):
    backend = backend_type("unused")
    setattr(backend, ready, True)
    setattr(backend, method, sequence_decoder(["committed segment"]))
    backend.last_preview_state = PreviewState("old preview", "tail")
    backend._preview_agreement.state_update("old preview tail")
    for _ in range(round(stt_mod.MIN_SEGMENT_S * 20)):
        backend.feed_chunk(np.full(SAMPLE_RATE // 20, .1, dtype=np.float32))
    for _ in range(round(stt_mod.SEGMENT_SILENCE_S * 20)):
        backend.feed_chunk(np.zeros(SAMPLE_RATE // 20, dtype=np.float32))
    assert backend.take_new_segments() == ["committed segment"]
    assert backend.last_preview_state is None
    assert backend._preview_agreement.has_previous is False
