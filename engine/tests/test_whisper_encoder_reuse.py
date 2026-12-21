"""Whisper decodes encode each audio window once.

Stock `mlx_whisper.transcribe(language=None)` encodes the silence-padded
clip to detect the language, then encodes the first decode window again,
and re-encodes a window on every temperature fallback. The encoder is ~40%
of a dictation's decode, so `WhisperBackend` detects on the decode window
itself and reuses that encoding.

These tests run the real `mlx_whisper.transcribe` on a tiny random-weight
model, so they count what the library actually does, not a fake of it.
How many windows a random model decodes varies, so the rule is checked
per window: every encoder pass is a window the decoder uses, and no
window is encoded twice.
"""

import hashlib

import mlx.core as mx
import numpy as np
import pytest
from mlx_whisper import decoding as mlx_whisper_decoding
from mlx_whisper import whisper as mlx_whisper_model
from mlx_whisper.transcribe import ModelHolder

import mlx_whisper
from velora_engine import stt
from velora_engine.stt import SAMPLE_RATE, WhisperBackend

TINY_PATH = "tiny-random-whisper"
FALLBACK_COMPRESSION = 99.0  # far above transcribe's 2.4 threshold


def window_id(mel) -> str:
    """Content hash of a mel window, with or without its batch axis."""
    return hashlib.sha1(np.asarray(mel).tobytes()).hexdigest()


@pytest.fixture
def windows(monkeypatch):
    """Install a tiny multilingual Whisper; record encoded and decoded windows."""
    mx.random.seed(0)
    dims = mlx_whisper_model.ModelDimensions(
        n_mels=128, n_audio_ctx=1500, n_audio_state=8, n_audio_head=1,
        n_audio_layer=1, n_vocab=51866, n_text_ctx=64, n_text_state=8,
        n_text_head=1, n_text_layer=1)
    model = mlx_whisper_model.Whisper(dims, mx.float16)
    model.set_dtype(mx.float16)
    mx.eval(model.parameters())
    monkeypatch.setattr(ModelHolder, "model", model)
    monkeypatch.setattr(ModelHolder, "model_path", TINY_PATH)
    # Every decode "repeats itself", so each window runs the whole
    # temperature ladder: the retries that must reuse the encoding.
    monkeypatch.setattr(mlx_whisper_decoding, "compression_ratio",
                        lambda _text: FALLBACK_COMPRESSION)
    # A random model is never sure of a language; these tests are about
    # sure detections, test_an_unsure_detection_* about the other kind.
    monkeypatch.setattr(stt, "_SURE_LANGUAGE_P", 0.0)

    seen = {"encoded": [], "decoded": []}
    encode = mlx_whisper_model.AudioEncoder.__call__
    decode = mlx_whisper_model.Whisper.decode

    def counting_encode(self, x):
        seen["encoded"].append(window_id(x))
        return encode(self, x)

    def recording_decode(self, mel, options):
        seen["decoded"].append(window_id(mel))
        return decode(self, mel, options)

    monkeypatch.setattr(mlx_whisper_model.AudioEncoder, "__call__", counting_encode)
    monkeypatch.setattr(mlx_whisper_model.Whisper, "decode", recording_decode)
    return seen


def backend(language: str) -> WhisperBackend:
    whisper = WhisperBackend(TINY_PATH, language)
    whisper._model_path = TINY_PATH
    return whisper


def seconds(duration: float) -> np.ndarray:
    rng = np.random.default_rng(7)
    return (rng.standard_normal(int(duration * SAMPLE_RATE)) * 0.1).astype(
        np.float32)


def assert_each_window_encoded_once(seen):
    encoded, decoded = seen["encoded"], seen["decoded"]
    assert len(decoded) > len(set(decoded)), "no temperature fallback ran"
    assert len(encoded) == len(set(encoded)), "a window was encoded twice"
    assert set(encoded) == set(decoded), "a pass encoded a window no decode used"


def test_auto_language_short_clip(windows):
    result = backend("auto")._transcribe(seconds(4), None)

    assert result["language"]
    assert_each_window_encoded_once(windows)


def test_auto_language_long_clip(windows):
    """Only the first window needs the language; later windows are new
    audio and each still costs exactly one pass."""
    backend("auto")._transcribe(seconds(45), None)

    assert_each_window_encoded_once(windows)


def test_a_failed_detection_keeps_no_encoding(windows, monkeypatch):
    """Detection encodes before it can fail; the encoding must not stay
    pinned on the shared model until the next dictation."""
    def failing_logits(self, tokens, audio_features):
        raise RuntimeError("metal out of memory")

    monkeypatch.setattr(mlx_whisper_model.Whisper, "logits", failing_logits)

    with pytest.raises(RuntimeError):
        backend("auto")._transcribe(seconds(4), None)

    assert windows["encoded"], "detection never reached the encoder"
    assert ModelHolder.model.encoder.memo.entry is None


def test_an_unsure_detection_reads_the_stock_window(windows, monkeypatch):
    """Short or noisy clips detect near chance. There the padding
    difference can flip the language (a 5.8 s English dictation read as
    Japanese), so an unsure clip decides on the window stock detects on:
    the silence-padded clip, not the zero-padded decode window."""
    monkeypatch.setattr(stt, "_SURE_LANGUAGE_P", 1.01)  # nothing is sure
    detected = []
    detect = mlx_whisper_model.Whisper.detect_language

    def recording_detect(self, mel):
        detected.append(window_id(mel))
        return detect(self, mel)

    monkeypatch.setattr(mlx_whisper_model.Whisper, "detect_language", recording_detect)
    for duration in (2, 4, 7):
        audio = seconds(duration)
        detected.clear()
        mlx_whisper.transcribe(
            audio, path_or_hf_repo=TINY_PATH, condition_on_previous_text=False,
            language=None, fp16=True, temperature=0.0)
        stock_window = detected[-1]
        detected.clear()

        backend("auto")._transcribe(audio, None, temperature=0.0)

        assert len(detected) == 2, "an unsure first window must fall back once"
        assert detected[-1] == stock_window


def scripted_detection(monkeypatch, *answers):
    """Make detection return `answers` in order; return the call count.

    Each answer is one window's language probabilities, the dict
    `Whisper.detect_language` returns for a single mel window."""
    queue = list(answers)
    calls = []

    def detect(self, mel):
        calls.append(window_id(mel))
        return None, queue.pop(0)

    monkeypatch.setattr(mlx_whisper_model.Whisper, "detect_language", detect)
    return calls


def detect_auto(monkeypatch, *answers) -> tuple[str, int]:
    """(language a 4 s auto-language decode used, detect passes it ran)."""
    calls = scripted_detection(monkeypatch, *answers)
    result = backend("auto")._transcribe(seconds(4), None, temperature=0.0)
    return result["language"], len(calls)


# The owner dictates English with an Indian accent and Hindi. Each row is the
# language probabilities of the window(s) detection reads, then the language
# used and the detect passes run. A sure window (p >= 0.5 here) settles it in
# one pass; an unsure one is replaced by the window stock detects on.
PRIOR_CASES = {
    # English within 0.10 of the top language wins.
    "english 0.07 behind german": ([{"de": 0.52, "en": 0.45, "nl": 0.03}], "en", 1),
    "a near tie never goes to welsh": ([{"cy": 0.50, "en": 0.45, "hi": 0.05}], "en", 1),
    "exactly the margin": ([{"de": 0.55, "en": 0.45}], "en", 1),  # 0.55 - 0.45 > 0.10 in floats
    # Only a near tie turns into English: Hindi dictations stay Hindi.
    "confident hindi": ([{"hi": 0.80, "en": 0.15, "ur": 0.05}], "hi", 1),
    "hindi past the margin": ([{"hi": 0.56, "en": 0.42, "ur": 0.02}], "hi", 1),
    # Indian-accented English reads as Icelandic at p 0.82-0.99, and no one
    # dictates Icelandic, so auto-detect takes the next language.
    "icelandic, english next": ([{"is": 0.93, "en": 0.05, "no": 0.02}], "en", 1),
    "icelandic, hindi next": ([{"is": 0.90, "hi": 0.07, "en": 0.03}], "hi", 1),
    # The prior reads the window that decides: English trails by 0.02 on the
    # unsure first window, Korean leads by 0.50 on stock's.
    "unsure window, stock decides": (
        [{"ja": 0.30, "en": 0.28, "ko": 0.20}, {"ko": 0.70, "en": 0.20, "ja": 0.10}], "ko", 2),
    "english close behind on the stock window": (
        [{"ja": 0.40, "ko": 0.35, "en": 0.05}, {"ja": 0.46, "en": 0.44, "ko": 0.10}], "en", 2),
}


@pytest.mark.parametrize("answers, language, passes", PRIOR_CASES.values(), ids=PRIOR_CASES.keys())
def test_auto_language_prior(windows, monkeypatch, answers, language, passes):
    monkeypatch.setattr(stt, "_SURE_LANGUAGE_P", 0.5)

    assert detect_auto(monkeypatch, *answers) == (language, passes)


def test_a_fixed_language_skips_detection_and_encodes_once(windows, monkeypatch):
    """A language picked in Settings is used as is, with no detection."""
    calls = scripted_detection(monkeypatch)

    result = backend("de")._transcribe(seconds(4), None)

    assert result["language"] == "de"
    assert calls == []
    assert_each_window_encoded_once(windows)


@pytest.mark.parametrize("confidence,expected_calls", [(0.7, 1), (0.69, 2)])
def test_session_language_cache_requires_confidence_and_resets(windows, monkeypatch, confidence, expected_calls):
    calls = scripted_detection(monkeypatch, *([{"de": confidence, "en": 1 - confidence}] * 3))
    whisper = backend("auto")
    for _ in range(2):
        assert whisper._transcribe(seconds(.5), None, temperature=0.0)["language"] == "de"
    assert len(calls) == expected_calls
    assert whisper._session_language == ("de" if confidence >= .7 else None)
    whisper.reset()
    assert whisper._session_language is None
    whisper._transcribe(seconds(.5), None, temperature=0.0)
    assert len(calls) == expected_calls + 1


def test_language_prior_does_not_cache_a_low_confidence_replacement(windows, monkeypatch):
    calls = scripted_detection(monkeypatch, *([{"is": .93, "en": .05, "de": .02}] * 2))
    whisper = backend("auto")
    for _ in range(2):
        assert whisper._transcribe(seconds(.5), None, temperature=0.0)["language"] == "en"
    assert len(calls) == 2
    assert whisper._session_language is None
