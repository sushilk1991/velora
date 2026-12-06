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


# ---- pure gate: update() ------------------------------------------------------


def test_two_windows_commit_stable_prefix_and_hold_volatile_tail():
    gate = StreamingLocalAgreement()

    assert gate.update("hello brave world") == ""  # one window: nothing agreed
    assert gate.update("hello brave word") == "hello brave"
    assert gate.tentative_text == "word"
    assert gate.update("hello brave word now") == "hello brave word"


def test_tail_word_changes_never_reach_confirmed_text():
    gate = StreamingLocalAgreement()
    outputs = [
        gate.update(text)
        for text in (
            "hello brave world",
            "hello brave word",
            "hello brave worm",
            "hello brave worlds",
        )
    ]

    assert outputs == ["", "hello brave", "hello brave", "hello brave"]


def test_punctuation_and_casing_match_with_latest_surface_form():
    gate = StreamingLocalAgreement()
    gate.update("Hello world this")

    # Same words keyed without case/edge punctuation; the newer decode's
    # surface form is what comes back.
    assert gate.update("hello, WORLD. this again") == "hello, WORLD. this"
    # An agreed word can still be re-cased/re-punctuated by a later window.
    assert gate.update("Hello world... this again now") == "Hello world... this again"


def test_pure_punctuation_tokens_do_not_agree_with_each_other():
    gate = StreamingLocalAgreement()
    gate.update("hello , world")

    assert gate.update("hello . world") == "hello"


def test_empty_input_is_not_a_window():
    gate = StreamingLocalAgreement()
    gate.update("hello world")

    assert gate.update("") == ""
    assert gate.update("   ") == ""
    # The empty ticks did not break the pair: window two still agrees.
    assert gate.update("hello world again") == "hello world"


def test_confirmed_prefix_never_retracts_under_an_early_rewrite():
    gate = StreamingLocalAgreement()
    gate.update("hello brave new world")
    assert gate.update("hello brave new world today") == "hello brave new world"

    # A rewrite inside the confirmed prefix cannot retract shown words;
    # it is corrected (if at all) when the segment commits, not mid-preview.
    assert gate.update("hello brave old world today") == "hello brave new world"


def test_reset_clears_previous_and_confirmed():
    gate = StreamingLocalAgreement()
    gate.update("hello world")
    gate.update("hello world again")
    assert gate.confirmed_text == "hello world"

    gate.reset()

    assert gate.confirmed_text == ""
    assert gate.latest_text == ""
    assert gate.tentative_text == ""
    assert gate.has_previous is False
    assert gate.update("hello world again") == ""  # back to a first window


# ---- display policy: display_update() -----------------------------------------


def test_display_first_window_passes_through_then_holds_the_tail():
    gate = StreamingLocalAgreement()

    # Lone first preview still shows (existing decode_preview contract)…
    assert gate.display_update("hello brave world") == "hello brave world"
    # …but from the second window only agreed words show.
    assert gate.display_update("hello brave word") == "hello brave"
    assert gate.display_update("hello brave word now") == "hello brave word"


def test_display_zero_overlap_restarts_instead_of_blanking():
    gate = StreamingLocalAgreement()
    assert gate.display_update("hello world") == "hello world"

    # Fully rewritten hypothesis (or a slid preview window): show the new
    # text and re-seed agreement on it instead of emitting nothing.
    assert gate.display_update("goodbye now") == "goodbye now"
    assert gate.display_update("goodbye now friend") == "goodbye now"


def test_display_empty_input_returns_confirmed_not_stale_raw():
    gate = StreamingLocalAgreement()
    gate.display_update("hello world")
    gate.display_update("hello world again")

    assert gate.display_update("") == "hello world"


# ---- backend wiring -------------------------------------------------------------


def test_parakeet_single_preview_still_emits_its_text(monkeypatch):
    monkeypatch.setattr(stt_mod, "_clear_mlx_cache", lambda: None)
    backend = ParakeetBackend("unused")
    backend._transcribe = sequence_decoder(["only preview"])  # noqa: SLF001

    assert backend.decode_preview(request()) == "only preview"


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


def test_whisper_preview_gates_open_span_behind_verbatim_committed(monkeypatch):
    monkeypatch.setattr(stt_mod, "_clear_mlx_cache", lambda: None)
    backend = WhisperBackend("unused")
    backend._decode = sequence_decoder(  # noqa: SLF001
        ["hello brave world", "hello brave word", "hello brave word now"]
    )
    committed = ("committed words.",)

    assert (
        backend.decode_preview(request(committed))
        == "committed words. hello brave world"
    )
    assert backend.decode_preview(request(committed)) == "committed words. hello brave"
    assert (
        backend.decode_preview(request(committed))
        == "committed words. hello brave word"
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


def test_preview_cadence_constants():
    assert stt_mod._PARAKEET_PREVIEW_INTERVAL_S == 0.25
    assert stt_mod.PREVIEW_FIRST_S == 0.45
    assert stt_mod.PREVIEW_MIN_SPAN_S == 0.40
    assert stt_mod.PREVIEW_PAUSE_S == 0.22
    assert stt_mod.PREVIEW_BASE_INTERVAL_S == 0.45
    assert stt_mod.PREVIEW_MIN_NEW_S == 0.30
    assert stt_mod.PREVIEW_BACKOFF == 1.15
    assert stt_mod.PREVIEW_MAX_INTERVAL_S == 2.0
    assert stt_mod.PREVIEW_WINDOW_S == 12.0
    assert stt_mod.MIN_SEGMENT_S == 6.0
    assert stt_mod.SEGMENT_SILENCE_S == 0.55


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


def test_unanchored_rewrite_cannot_replace_confirmed_words():
    gate = StreamingLocalAgreement()
    gate.update("one two three")
    gate.update("one two three four")
    assert gate.update("new unrelated words") == "one two three"
    assert gate.update("new unrelated words again") == "one two three"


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
def test_backend_structured_state_preserves_committed_prefix(backend_type, method):
    backend = backend_type("unused")
    setattr(backend, method, sequence_decoder(["hello world", "hello word"]))
    assert backend.decode_preview(request(("Already done.",))) == "Already done. hello world"
    assert backend.last_preview_state == PreviewState("Already done.", "hello world")
    backend.decode_preview(request(("Already done.",)))
    assert backend.last_preview_state == PreviewState("Already done. hello", "word")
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
