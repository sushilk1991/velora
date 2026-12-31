"""STT backends behind one interface.

- Qwen3ASRBackend: mlx-audio — multilingual native PCM recognition with
  hotword biasing, shared pause segments and LocalAgreement previews. The
  1.7B 4-bit model decodes on the native Metal decoder (qwen3_metal.py).
- TranscribeCppCohereBackend: transcribe.cpp — Cohere Transcribe 2 Nano in
  clean style; same audio-only gating and lifecycle as Qwen3-ASR.
- TinyASRBackend: TinyASR's C library (tinyasr.py) — one 32 MB pack per
  language on the CPU; same audio-only gating.
- ParakeetBackend: parakeet-mlx — each pause-bounded segment is decoded whole
  DURING recording, so stop→transcript only decodes the tail.
- WhisperBackend: mlx-whisper — accumulates PCM, batch-transcribes on stop,
  with hallucination guard (compression/repetition checks, repeated-tail trim).
  Long recordings are additionally decoded in pause-aligned SEGMENTS during
  recording (smartness-v2 §2): live partials for the HUD, and past
  LONG_DICTATION_S the final text is stitched from those segments so the
  stop→final latency stays flat instead of growing with the dictation.
- FakeBackend: for tests (VELORA_FAKE_STT=1), no model downloads.

All heavy imports are lazy (inside load()) so tests never touch MLX.
"""

from __future__ import annotations

import contextlib
import functools
import logging
import math
import os
import re
import time
import zlib
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Protocol

import numpy as np

from . import qwen3_metal
from .repetition import loop_cut
from .media import quietest_cut
from .preview_agreement import PreviewState, StreamingLocalAgreement, TimedLocalAgreement

log = logging.getLogger("velora.stt")

SAMPLE_RATE = 16_000
# AVCapture can finish opening just as a very short hotkey press is released,
# leaving only a few dozen milliseconds of device noise. Whisper pads that to
# its inference window and can spend 3-6 seconds producing a repeated prompt
# hallucination. No intelligible utterance fits in this span; fail fast.
MIN_FINAL_AUDIO_S = 0.15

# Parakeet decodes each span whole (see ParakeetBackend). Attention memory grows
# with the square of span length (12 GB peak on one 440 s clip), so longer spans
# decode in windows that share 15 s of audio for the merge to align on.
_PARAKEET_WINDOW_S = 120.0
_PARAKEET_OVERLAP_S = 15.0
# The same token decoded by two windows lands within this many seconds of
# itself (up to 1.3 s apart on 24 seams of 58 min of Indian-English audio), and
# this many identical tokens in a row is an alignment, not chance. parakeet-mlx's
# own merge accepts half the overlap (7.5 s): at that width a repeated word
# ("no no no") pairs with a copy several words away and the join drops or
# repeats words.
_MERGE_TIME_TOLERANCE_S = 1.5
_MERGE_MIN_RUN = 3
# After a speech-bearing span decodes empty, wait this long before decoding it
# again with the audio that arrived since (a standing pause would otherwise
# retry on every chunk). Each retry decodes the whole growing span, so the
# wait doubles on every consecutive empty decode, up to the max: 5 minutes of
# hum the tracker hears as speech costs 10 span decodes, not about 48.
_EMPTY_SPAN_RETRY_S = 3.0
_EMPTY_SPAN_RETRY_MAX_S = 48.0
# Past HARD_SEGMENT_S a segment closes at the first quiet stretch this long.
# A single quiet 100 ms chunk can be the closure inside a word. Audio that is
# never quiet (steady room noise) is never cut: it decodes whole at stop.
_HARD_CUT_QUIET_S = 0.2
# Stream Typing previews decode the open span this often (then back off with
# decode time). Parakeet runs about 110x real time (p50 over the owner's
# clips), so a 10 s open span costs about 0.1 s.
_PARAKEET_PREVIEW_INTERVAL_S = 0.25
_PARAKEET_PREVIEW_WINDOW_S = 10.0
_QWEN_ASR_PREVIEW_INTERVAL_S = 0.35
PARAKEET_SPAN_CAP_S = 90.0
_PARAKEET_SEAM_SEARCH_S = 15.0

# --- in-session segmenting (whisper; parakeet reuses the pause rules) ---------
# Whisper decodes ~97x realtime but the cleanup LLM does not; segments decoded
# DURING recording let the server clean them concurrently, so at stop only the
# tail remains (flat stop→final latency at any dictation length).
MIN_SEGMENT_S = 6.0  # min un-decoded audio before a pause may close a segment
SEGMENT_SILENCE_S = 0.55  # trailing-pause length that closes a segment
HARD_SEGMENT_S = 25.0  # close even mid-speech past this much un-decoded audio
# Optional display-only preview lane used by Stream Typing. Ordinary dictation
# leaves it disabled because the extra decodes compete with authoritative
# Whisper and Qwen work even though they never feed final stitching.
PREVIEW_FIRST_S = 0.45
PREVIEW_MIN_SPAN_S = 0.40
PREVIEW_PAUSE_S = 0.22
PREVIEW_BASE_INTERVAL_S = 0.45
PREVIEW_MAX_INTERVAL_S = 2.0
PREVIEW_MIN_NEW_S = 0.30
# A preview decodes at most the last PREVIEW_WINDOW_S of the uncommitted span.
# Independent of the authoritative segment cap; previews never feed finals.
PREVIEW_WINDOW_S = 12.0
PREVIEW_BACKOFF = 1.15
# Below this total duration, finalize re-decodes the WHOLE clip exactly like the
# pre-segmenting code (segments were preview-only) so short/medium quality is
# unchanged; above it, the stitched segments become the final text (those
# dictations previously blew the cleanup budget and fell back to raw anyway).
LONG_DICTATION_S = 45.0
WINDOWED_FINALIZE_S = 90.0


@dataclass(frozen=True)
class WhisperPreviewRequest:
    """Immutable, display-only audio snapshot for one HUD preview (Whisper or
    Parakeet)."""

    audio: np.ndarray
    committed_segments: tuple[str, ...]
    start_sample: int = 0


class SilenceTracker:
    """Trailing-silence duration from per-chunk RMS at 16 kHz (energy VAD).

    The silence threshold adapts to the speaker/mic level: an EMA of RMS over
    non-silent chunks, floored so a dead-quiet room can't push the threshold
    to zero. No new deps — this only needs numpy.
    """

    _EMA_ALPHA = 0.1
    _EMA_START = 0.02
    _MIN_THRESHOLD = 0.003
    # Final-decode trim. Deliberately loose: a frame counts as speech at a
    # tenth of the session's speech level, 0.3 s is kept on each side for soft
    # onsets and trailing consonants, and an edge shorter than 0.6 s is left
    # alone. Only real dead air goes — the hold before the first word and the
    # pause before the key came up.
    _TRIM_LEVEL_FRACTION = 0.10
    _TRIM_PAD_S = 0.30
    _TRIM_MIN_DEAD_S = 0.60

    def __init__(self) -> None:
        self._speech_ema = self._EMA_START
        self._trailing_silence_samples = 0

    def feed(self, chunk: np.ndarray) -> bool:
        """Track one chunk; returns True when the chunk carried speech."""
        if chunk.size == 0:
            return False
        rms = float(np.sqrt(np.mean(np.square(chunk, dtype=np.float64))))
        threshold = max(self._MIN_THRESHOLD, 0.15 * self._speech_ema)
        if rms < threshold:
            self._trailing_silence_samples += len(chunk)
            return False
        self._trailing_silence_samples = 0
        self._speech_ema += self._EMA_ALPHA * (rms - self._speech_ema)
        return True

    @property
    def trailing_silence_s(self) -> float:
        return self._trailing_silence_samples / SAMPLE_RATE

    @property
    def speech_level(self) -> float:
        """The adapted per-session speech RMS (EMA over speechy chunks)."""
        return self._speech_ema

    def trim_silence(self, audio: np.ndarray) -> np.ndarray:
        """Drop dead air at either end of a clip before the final decode.

        Returns the clip unchanged when there is nothing safe to drop, and
        never returns an empty clip: with no frame at speech level the caller's
        own no-speech handling decides.
        """
        threshold = max(self._MIN_THRESHOLD, self._TRIM_LEVEL_FRACTION * self._speech_ema)
        bounds = _speech_bounds(audio, threshold)
        if bounds is None:
            return audio
        pad = int(self._TRIM_PAD_S * SAMPLE_RATE)
        min_dead = int(self._TRIM_MIN_DEAD_S * SAMPLE_RATE)
        first, last = bounds
        start = first - pad if first >= min_dead else 0
        end = last + pad if len(audio) - last >= min_dead else len(audio)
        if start == 0 and end == len(audio):
            return audio
        return audio[start:end]

    def consume_pause(self) -> None:
        """Zero the trailing-silence run (a segment consumed this pause) while
        KEEPING the adapted speech level — a full reset per segment would throw
        away the mic/speaker calibration for no reason (review finding)."""
        self._trailing_silence_samples = 0

    def reset(self) -> None:
        self._speech_ema = self._EMA_START
        self._trailing_silence_samples = 0


def speech_window_fraction(
    audio: np.ndarray, chunk_samples: int = SAMPLE_RATE
) -> float:
    """Fraction of batch-feed windows carrying tracker-level speech evidence."""
    if len(audio) == 0 or chunk_samples <= 0:
        return 0.0
    tracker = SilenceTracker()
    active = 0
    total = 0
    for start in range(0, len(audio), chunk_samples):
        active += tracker.feed(audio[start : start + chunk_samples])
        total += 1
    return active / total


class STTBackend(Protocol):
    """Interface: load, feed_chunk, finalize, reset (+ optional segmenting).

    Segmenting surface (whisper and parakeet implement it; fake keeps no-op
    defaults unless configured, so the server can call these unconditionally):
    - `initial_prompt`: glossary text biasing recognition (whisper only).
    - `take_new_segments()`: raw segment texts finalized since the last call —
      the server kicks off per-segment cleanup from these.
    - After `finalize()`, `segments_used_for_final` says whether the returned
      text was stitched from the in-session segments (long dictation) or is a
      fresh whole-clip decode; `final_tail` is the tail text decoded at stop
      when stitched (the only part the server still has to clean).
    """

    model_id: str
    initial_prompt: str | None
    segments_used_for_final: bool
    final_tail: str

    def load(self) -> None: ...

    def start_session(self) -> None: ...

    def feed_chunk(self, chunk: np.ndarray) -> str | None:
        """Feed Float32 PCM; may return an updated partial transcript."""
        ...

    def take_new_segments(self) -> list[str]:
        """Raw segment texts finalized since the last call (may be empty)."""
        ...

    def decoded_samples(self) -> int: ...

    def pending_decode_samples(self) -> int: ...

    def finalize_decode_samples(self) -> int: ...

    def finalize(self) -> str:
        """End the session and return the full transcript."""
        ...

    def reset(self) -> None:
        """Discard any in-flight session state."""
        ...


# --- STT contextual biasing (whisper initial_prompt) ---------------------------


def build_glossary_prompt(
    user_vocab: list[str],
    learned_vocab: list[str],
    auto_vocab: list[str],
    entity_names: list[str],
    cap: int = 24,
) -> str | None:
    """Render vocab sources into a whisper `initial_prompt` glossary, or None.

    Whisper attends most to the END of the prompt, so terms are ordered least
    important first / most important LAST: auto-mined, learned, user-configured,
    then on-screen entity names (what the user is looking at right now). Dedup
    is case-insensitive keeping the LAST (most important) occurrence, and the
    cap keeps the tail — well under whisper's 224-token prompt budget.

    The prompt is the bare term list ("Wispr Flow, Velora."), no header word:
    Whisper decodes prompt words into the transcript, and a "Glossary: "
    header came back in place of a window's first spoken word ("So, we can
    start" -> "Glossary, we can start"). An owner replay of 112 takes leaked
    it 18 times with the header and never without it, with no measurable
    wording change.
    """
    ordered: list[str] = []
    for source in (auto_vocab, learned_vocab, user_vocab, entity_names):
        for term in source or []:
            term = str(term).strip()
            if term:
                ordered.append(term)
    seen: set[str] = set()
    kept_rev: list[str] = []
    for term in reversed(ordered):  # keep the most-important (last) occurrence
        key = term.lower()
        if key in seen:
            continue
        seen.add(key)
        kept_rev.append(term)
    terms = list(reversed(kept_rev))[-cap:]
    if not terms:
        return None
    return ", ".join(terms) + "."


_ECHO_WORD_RE = re.compile(r"\S+")


def _echo_norm(word: str) -> str:
    return re.sub(r"[^a-z0-9]+", "", word.lower())


def strip_prompt_echo(
    text: str,
    prompt: str | None,
    *,
    allow_trailing: bool = True,
) -> str:
    """Remove a leaked initial_prompt from decoded text (known whisper failure:
    the glossary is echoed into the transcript, especially over silence).

    Conservative on purpose (review-hardened): a leading echo is anchored to
    the start of the text, and a matched term run must follow the PROMPT'S
    ORDER. A second guard removes an exact comma-separated run of at least two
    glossary terms from the END of a completed sentence. Whisper sometimes
    appends that prompt tail after long recordings without repeating the
    "Glossary:" preamble.
    """
    if not text or not prompt:
        return text
    ptokens = [t for t in (_echo_norm(w) for w in prompt.split()) if t]
    if not ptokens:
        return text

    def run_end(words: list[re.Match[str]], idx: int) -> tuple[int | None, int]:
        """From word `idx`, consume words that match prompt tokens IN PROMPT
        ORDER (subsequence); returns (end char offset, matched-word count)."""
        end: int | None = None
        matched = 0
        ppos = 0
        while idx < len(words):
            norm = _echo_norm(words[idx].group(0))
            if not norm:  # bare punctuation token — part of the echoed list
                idx += 1
                continue
            try:
                ppos = ptokens.index(norm, ppos) + 1
            except ValueError:
                break
            matched += 1
            end = words[idx].end()
            idx += 1
        return end, matched

    # Bounded loop: whisper occasionally echoes the prompt more than once.
    for _ in range(3):
        words = list(_ECHO_WORD_RE.finditer(text))
        if not words:
            break
        stripped = False
        # Case 1: the literal preamble word within the first three words →
        # strip it and the in-order term run. To protect genuinely dictated
        # uses ("add a glossary section" is not start-anchored; "glossary
        # Kubernetes" mid-text is never touched), the word must carry the
        # echoed colon ("Glossary:") or be followed by ≥2 in-order terms.
        for i, w in enumerate(words[:3]):
            if _echo_norm(w.group(0)) != "glossary":
                continue
            end, matched = run_end(words, i + 1)
            if matched < 2 and not w.group(0).rstrip(".").endswith(":"):
                continue  # bare prose use of the word — not an echo
            end = end if end is not None else w.end()
            text = (text[: w.start()] + " " + text[end:]).strip()
            stripped = True
            break
        if stripped:
            text = re.sub(r"\s{2,}", " ", text)
            continue
        # Case 2: fuzzy prefix of the glossary at the very start (allow the
        # preamble word itself to have been dropped by the decoder). Requires
        # ≥3 prompt tokens matched in order from the first word.
        first = _echo_norm(words[0].group(0))
        if first and first in (ptokens[0], ptokens[1] if len(ptokens) > 1 else ptokens[0]):
            end, matched = run_end(words, 0)
            if end is not None and matched >= min(3, len(ptokens)):
                text = text[end:].strip()
                text = re.sub(r"\s{2,}", " ", text)
                continue
        break
    if not allow_trailing:
        return text.strip()

    # Case 3: an exact prompt-tail run appended after completed dictation.
    # Require at least two comma-separated terms, prompt order, and a sentence
    # boundary before the run. A genuine single-term ending or ordinary prose
    # such as "LLM and Airlearn" is untouched.
    body = re.sub(r"^\s*Glossary:\s*", "", prompt, flags=re.IGNORECASE).strip()
    terms = [term.strip() for term in body.rstrip(".").split(",") if term.strip()]
    for count in range(min(6, len(terms)), 1, -1):
        suffix = r",\s*".join(re.escape(term) for term in terms[-count:])
        match = re.search(r"(?<!\w)" + suffix + r"[.!?]*\s*$", text, re.IGNORECASE)
        if match is None:
            continue
        prefix = text[:match.start()].rstrip()
        if prefix and prefix[-1] in ".!?":
            return prefix
    return text.strip()


@dataclass(frozen=True)
class _Token:
    """One decoded parakeet token, times in seconds."""

    text: str
    start: float
    end: float


def _same_token(a: _Token, b: _Token) -> bool:
    return a.text == b.text and abs(a.start - b.start) < _MERGE_TIME_TOLERANCE_S


def _merge_overlap(
    kept: list[_Token],
    new: list[_Token],
    *,
    seam_start_s: float,
    seam_end_s: float,
) -> list[_Token]:
    """Join two windows' tokens so the words in their shared audio appear once.

    Both windows decoded [seam_start_s, seam_end_s). The longest run of tokens
    the two agree on (same text at the same time) anchors the join: `kept`
    through the run, then `new` after it. Of equally long runs, the one whose
    timings agree best wins: in "no no no" a run shifted by one word also
    matches within tolerance. Without such a run, cut in the widest gap
    between words (see _widest_gap_cut).

        kept  ... w103 w104 w105 ... w119
        new                 w105 ... w119 w120 w121 ...
                            '-- run --'
        out   ... w103 w104 w105 ... w119 w120 w121 ...
    """
    if not kept:
        return list(new)
    if not new:
        return list(kept)

    # Only tokens inside the seam can pair up.
    kept_from = next((i for i, t in enumerate(kept) if t.end > seam_start_s), len(kept))
    new_to = next((j for j, t in enumerate(new) if t.start >= seam_end_s), len(new))

    best_len, best_error, best_i, best_j = 0, 0.0, 0, 0
    for i in range(kept_from, len(kept)):
        for j in range(new_to):
            run, error = 0, 0.0
            while (
                i + run < len(kept)
                and j + run < new_to
                and _same_token(kept[i + run], new[j + run])
            ):
                error += abs(kept[i + run].start - new[j + run].start)
                run += 1
            if run > best_len or (run == best_len and run > 0 and error < best_error):
                best_len, best_error, best_i, best_j = run, error, i, j

    if best_len >= _MERGE_MIN_RUN:
        return kept[: best_i + best_len] + new[best_j + best_len :]

    cut_s = _widest_gap_cut(kept[kept_from:] + new[:new_to], seam_start_s, seam_end_s)
    return [t for t in kept if t.start < cut_s] + [t for t in new if t.start >= cut_s]


def _widest_gap_cut(tokens: list[_Token], seam_start_s: float, seam_end_s: float) -> float:
    """The middle of the longest stretch of the seam where no window placed a
    word.

    Both windows' tokens count, so the cut lands where both heard nothing and
    no word straddles it. A word the two windows place on opposite sides of
    the seam midpoint (drift) sits on one side of a real pause in both.

        seam   |......okay(kept)....okay(new)......|
        gaps   '--6.3 s--'         '1.9'    '--5.8 s--'
        cut        ^ keep kept words before, new words after
    """
    spans = sorted((max(t.start, seam_start_s), min(t.end, seam_end_s)) for t in tokens)
    widest, cut_s = -1.0, (seam_start_s + seam_end_s) / 2
    cursor = seam_start_s
    for start, end in [*spans, (seam_end_s, seam_end_s)]:
        if start - cursor > widest:
            widest, cut_s = start - cursor, (cursor + start) / 2
        cursor = max(cursor, end)
    return cut_s


def _chunk_span(chunks: list[np.ndarray], start_sample: int, end_sample: int) -> np.ndarray:
    """Samples [start_sample, end_sample) of a chunked buffer, copying only
    that range. Joining every chunk first costs O(session) per segment: about
    230 MB per decode at the one-hour limit. WhisperBackend._audio_span
    slices the same way.
    """
    pieces: list[np.ndarray] = []
    cursor = 0
    for chunk in chunks:
        next_cursor = cursor + len(chunk)
        if cursor >= end_sample:
            break
        local_start = max(0, start_sample - cursor)
        local_end = min(len(chunk), end_sample - cursor)
        if local_start < local_end:
            pieces.append(chunk[local_start:local_end])
        cursor = next_cursor

    if not pieces:
        return np.empty(0, dtype=np.float32)
    if len(pieces) == 1:
        return pieces[0]
    return np.concatenate(pieces)


def _tail_chunks(chunks: list[np.ndarray], start_sample: int) -> list[np.ndarray]:
    """Keep views after a committed cursor without joining the full clip."""
    tail: list[np.ndarray] = []
    cursor = 0
    for chunk in chunks:
        end = cursor + len(chunk)
        if end > start_sample:
            tail.append(chunk[max(0, start_sample - cursor):])
        cursor = end
    return tail


def _has_tracked_speech(audio: np.ndarray) -> bool:
    """Whether a fresh SilenceTracker, fed the app's 100 ms chunks, flags at
    least _MIN_SPAN_SPEECH_SAMPLES of this audio as speech."""
    chunk = SAMPLE_RATE // 10
    speech_samples = speech_window_fraction(audio, chunk) * len(audio)
    return speech_samples >= _MIN_SPAN_SPEECH_SAMPLES


def _clear_mlx_cache() -> None:
    """Return MLX's buffer cache to the OS; the model weights stay loaded.

    Decoding grows the cache to the largest working set (3.25 GB for a
    120 s window) and MLX keeps it for the life of the process otherwise.
    """
    try:
        import mlx.core as mx

        mx.clear_cache()
    except Exception:  # noqa: BLE001 — memory hygiene must never fail a session
        log.debug("mlx cache clear failed", exc_info=True)


class ParakeetBackend:
    """Parakeet-mlx STT that decodes each bounded segment whole.

    Segments close on whisper's pause rule (MIN_SEGMENT_S of audio, then a
    SEGMENT_SILENCE_S pause), and past HARD_SEGMENT_S at the first 200 ms of
    quiet (see _segment_due). Continuous speech is cut at a quietest seam
    by PARAKEET_SPAN_CAP_S, so model attention cannot grow without bound. The
    server cleans each segment while the user keeps talking; at stop only the
    tail is decoded. Stream Typing previews decode a timestamp-trimmed window
    of at most ten seconds, paced from 0.25 s according to decode cost.

        audio   |---- seg 1 ----|..|---- seg 2 ----|..|- tail -|
        decode                     ^ pause            ^ pause    ^ stop
        final   "seg 1 seg 2 tail"

    This replaced transcribe_stream fed in 0.5 s steps: its 256-frame
    attention context scored about 25% WER on Common Voice India, against
    about 10% for the same model decoding each clip whole.
    """

    def __init__(self, model_id: str) -> None:
        self.model_id = model_id
        # Coordinator temporarily substitutes a verified local path while
        # loading. Cache keys must keep the short logical catalog identity.
        self._quant_cache_id = model_id
        self._model: Any = None
        # Segmenting surface (see STTBackend). Parakeet has no prompt input,
        # so the whisper glossary is ignored.
        self.initial_prompt: str | None = None
        self.segmenting_enabled = True  # transcribe_clip: one whole decode
        self.segments_used_for_final = False
        self.final_tail = ""
        # All PCM stays buffered: after a failed segment decode, finalize
        # recovers every word with one whole-clip decode.
        self._chunks: list[np.ndarray] = []
        self.windowed_finalize = False
        self.needs_windowed_fallback = False
        self._samples = 0
        self._decoded_samples = 0  # offset of the first un-decoded sample
        self._segments: list[str] = []
        self._new_segments: list[str] = []
        self._silence = SilenceTracker()
        # Tracker-flagged speech since the last committed span. An empty
        # decode of a span with speech is not evidence that it was empty.
        self._span_speech_samples = 0
        self._retry_at_samples = 0  # backoff after an empty speech-span decode
        self._retry_wait_s = _EMPTY_SPAN_RETRY_S  # doubles per consecutive one
        # Display-only preview lane, driven by the server for Stream Typing.
        # Previews read the open span and never touch segment state.
        self.preview_enabled = False
        self._last_preview_samples = 0
        self._preview_had_new_speech = False
        self._preview_interval_s = _PARAKEET_PREVIEW_INTERVAL_S
        self._pending_preview: WhisperPreviewRequest | None = None
        # LocalAgreement over the open-span preview text (committed segments
        # always pass through verbatim ahead of it), keyed to the committed
        # prefix its windows belong to — a new commit restarts agreement.
        self._preview_agreement = StreamingLocalAgreement()
        self._preview_agreement_committed: tuple[str, ...] = ()
        self._timed_agreement = TimedLocalAgreement()
        self._last_transcribe_tokens: list[_Token] | None = None
        self.last_preview_state: PreviewState | None = None
        self._segment_decode_failed = False

    def take_new_segments(self) -> list[str]:
        out = self._new_segments
        self._new_segments = []
        return out

    @property
    def _span_had_speech(self) -> bool:
        return self._span_speech_samples >= _MIN_SPAN_SPEECH_SAMPLES

    def load(self) -> None:
        from parakeet_mlx import from_pretrained

        from .models import ensure_downloaded, hub_repo, parakeet_requested_bits

        t0 = time.perf_counter()
        # Resolve to the local snapshot so a cached model loads with zero
        # network requests (local-first). `:int8` aliases share the parent repo.
        source = ensure_downloaded(hub_repo(self.model_id))
        bits = parakeet_requested_bits(self.model_id)
        if bits is not None:
            # Keep the RAM contract even if a derived cache fails: surface a
            # recoverable load error, never silently allocate the fp16 model.
            from .quant_cache import ensure_quantized, load_quantized_parakeet

            cache_dir = ensure_quantized(Path(source), self._quant_cache_id, bits)
            self._model = load_quantized_parakeet(cache_dir)
            log.info("parakeet loaded %s int%d in %.2fs",
                     self.model_id, bits, time.perf_counter() - t0)
            return
        self._model = from_pretrained(source)
        log.info("parakeet loaded %s in %.2fs", self.model_id, time.perf_counter() - t0)

    def start_session(self) -> None:
        self.reset()
        self.needs_windowed_fallback = False

    def take_fallback_chunks(self) -> tuple[str, list[np.ndarray]]:
        """Transfer only uncommitted PCM and its committed text."""
        prefix = " ".join(self._segments)
        chunks = _tail_chunks(self._chunks, self._decoded_samples if self._segments else 0)
        self.reset()
        return prefix, chunks

    def decoded_samples(self) -> int:
        return self._decoded_samples

    def pending_decode_samples(self) -> int:
        return self._samples - self._decoded_samples

    def finalize_decode_samples(self) -> int:
        pending = self.pending_decode_samples()
        if not self._segments or (self._segment_decode_failed
                                  and self._samples <= WINDOWED_FINALIZE_S * SAMPLE_RATE):
            pending = self._samples
        return min(pending, int(WINDOWED_FINALIZE_S * SAMPLE_RATE)) \
            if self.windowed_finalize else pending

    def feed_chunk(self, chunk: np.ndarray) -> str | None:
        self._chunks.append(chunk)
        self._samples += len(chunk)
        if self._silence.feed(chunk):
            self._span_speech_samples += len(chunk)
            self._preview_had_new_speech = True
        if self._model is None or not self.segmenting_enabled or self._segment_decode_failed:
            return None
        backing_off = self._samples < self._retry_at_samples
        if backing_off or not self._segment_due():
            self._queue_preview_if_due()
            return None

        # The segment decode supersedes any preview of the same open span.
        self._pending_preview = None
        capped = self.pending_decode_samples() >= int(PARAKEET_SPAN_CAP_S * SAMPLE_RATE)
        end = (
            quietest_cut(
                self._samples, self._audio_span,
                _PARAKEET_SEAM_SEARCH_S, SAMPLE_RATE,
            ) if capped else self._samples
        )
        try:
            text = self._transcribe(self._audio_span(self._decoded_samples, end))
        except Exception:  # noqa: BLE001 — a failed decode must not kill the feed loop
            log.exception("parakeet segment decode failed — decoding the whole clip at stop")
            self._segment_decode_failed = True
            return None

        if not text and self._span_had_speech:
            # Keep the span pending: the next close decodes it again with
            # more audio, or the tail decode at stop covers it.
            self._retry_at_samples = self._samples + int(self._retry_wait_s * SAMPLE_RATE)
            self._retry_wait_s = min(self._retry_wait_s * 2, _EMPTY_SPAN_RETRY_MAX_S)
            return None

        self._decoded_samples = end
        self.last_preview_state = None
        self._preview_agreement.reset()
        self._timed_agreement.reset()
        # A forced seam leaves speech after it. Keep that tail marked as
        # speech so an empty later decode cannot silently discard it.
        self._span_speech_samples = self._samples - end if capped else 0
        self._retry_wait_s = _EMPTY_SPAN_RETRY_S
        self._silence.consume_pause()  # the pause that closed this segment
        self._last_preview_samples = self._samples
        self._preview_had_new_speech = False
        if not text:
            return None  # a span without speech or words: consumed
        self._segments.append(text)
        self._new_segments.append(text)
        return " ".join(self._segments)

    def _segment_due(self) -> bool:
        """Whether the open span closes now, at the end of the audio (always
        inside a pause, so no word is split).

            open audio         needs
            >= MIN_SEGMENT_S   SEGMENT_SILENCE_S pause
            >= HARD_SEGMENT_S  _HARD_CUT_QUIET_S quiet
        """
        undecoded_s = (self._samples - self._decoded_samples) / SAMPLE_RATE
        silence_s = self._silence.trailing_silence_s
        if undecoded_s >= MIN_SEGMENT_S and silence_s >= SEGMENT_SILENCE_S:
            return True
        if undecoded_s >= PARAKEET_SPAN_CAP_S:
            return True
        return undecoded_s >= HARD_SEGMENT_S and silence_s >= _HARD_CUT_QUIET_S

    def _queue_preview_if_due(self) -> None:
        """Replace the pending preview once enough new speech arrived.

        No model work here: the server decodes the request between feeds.
        Replacing rather than queueing means a slow decode always catches up
        to the newest audio instead of working through a backlog.
        """
        if not self.preview_enabled or not self._preview_had_new_speech:
            return
        new_s = (self._samples - self._last_preview_samples) / SAMPLE_RATE
        if new_s < self._preview_interval_s:
            return

        # Retain one second of committed-token overlap, at most ten seconds.
        # Absolute token times keep confirmation stable as this window slides.
        window_samples = int(_PARAKEET_PREVIEW_WINDOW_S * SAMPLE_RATE)
        start = max(
            self._decoded_samples,
            int(max(0.0, self._timed_agreement.last_committed_end_s - 1.0) * SAMPLE_RATE),
            self._samples - window_samples,
        )
        audio = np.array(self._audio_span(start, self._samples), copy=True)
        self._pending_preview = WhisperPreviewRequest(
            audio=audio,
            committed_segments=tuple(self._segments),
            start_sample=start,
        )
        self._last_preview_samples = self._samples
        self._preview_had_new_speech = False

    def take_preview_request(self) -> WhisperPreviewRequest | None:
        request = self._pending_preview
        self._pending_preview = None
        return request

    def discard_preview_request(self) -> None:
        self._pending_preview = None

    def decode_preview(self, request: WhisperPreviewRequest) -> str | None:
        """Decode a bounded display window, adapting to this pass's cost."""
        self.last_preview_state = None
        if request.committed_segments != self._preview_agreement_committed:
            self._preview_agreement.reset()
            self._timed_agreement.reset()
            self._preview_agreement_committed = request.committed_segments
        started = time.perf_counter()
        self._last_transcribe_tokens = None
        try:
            text = self._transcribe(request.audio)
        except Exception:  # noqa: BLE001 — previews never affect final transcription
            log.exception("parakeet preview decode failed — final transcription remains available")
            return None
        finally:
            elapsed = time.perf_counter() - started
            self._preview_interval_s = min(1.5, max(0.25, elapsed * 1.15))
        if self._last_transcribe_tokens is not None:
            offset = request.start_sample / SAMPLE_RATE
            tokens = [_Token(t.text, t.start + offset, t.end + offset)
                      for t in self._last_transcribe_tokens]
            state = self._timed_agreement.state_update(
                tokens, offset + len(request.audio) / SAMPLE_RATE)
            display = state.full_text
        else:
            # Compatibility for text-only backends/stubs; state never pretends
            # the first window's words are already confirmed.
            display = self._preview_agreement.display_update(text)
            state = PreviewState(self._preview_agreement.confirmed_text,
                                 self._preview_agreement.tentative_text)
        self.last_preview_state = PreviewState(
            " ".join(part for part in (*request.committed_segments, state.confirmed) if part),
            state.tentative,
        )
        parts = [*request.committed_segments, *([display] if display else [])]
        return " ".join(parts) or None

    def _audio_span(self, start_sample: int, end_sample: int) -> np.ndarray:
        if end_sample != self._samples:
            return _chunk_span(self._chunks, start_sample, end_sample)
        # Preview reads visit only recent chunks, even in an hour-long take.
        pieces = []
        cursor = self._samples
        for chunk in reversed(self._chunks):
            start = cursor - len(chunk)
            if cursor <= start_sample:
                break
            pieces.append(chunk[max(0, start_sample - start):])
            cursor = start
        if not pieces:
            return np.empty(0, dtype=np.float32)
        return pieces[0] if len(pieces) == 1 else np.concatenate(pieces[::-1])

    def finalize(self) -> str:
        self.segments_used_for_final = False
        self.final_tail = ""
        try:
            return self._final_text()
        finally:
            if not self.needs_windowed_fallback:
                self.reset()

    def _final_text(self) -> str:
        """Committed segments plus the decoded tail, or one whole-clip decode
        when nothing was committed, segmenting failed, or the tail lost its
        words.

            committed   [seg 1][blank][seg 2]   decode the tail only
            nothing     [...............tail]   decode the whole clip

        No tracked speech is no reason to skip: Parakeet hears speakers below
        the tracker's floor, and has no integrity guard that discards their
        words the way Whisper's does.
        """
        if not self._decoded_samples or self._segment_decode_failed:
            return self._decode_whole_clip()
        if self.windowed_finalize \
                and self._samples - self._decoded_samples > WINDOWED_FINALIZE_S * SAMPLE_RATE:
            self.needs_windowed_fallback = True
            return ""

        try:
            tail_audio = self._silence.trim_silence(
                self._audio_span(self._decoded_samples, self._samples)
            )
            tail = self._transcribe(tail_audio)
        except Exception:  # noqa: BLE001 — the whole-clip decode below recovers
            log.exception("parakeet tail decode failed — decoding the whole clip")
            return self._decode_whole_clip()
        if not tail and self._span_had_speech:
            log.warning("empty parakeet tail over speech — decoding the whole clip")
            return self._decode_whole_clip()

        # Only a cleaned segment makes this a streamed result for the server.
        if self._segments:
            self.segments_used_for_final = True
            self.final_tail = tail
        return " ".join(self._segments + ([tail] if tail else []))

    def _decode_whole_clip(self) -> str:
        if self.windowed_finalize and self._samples > WINDOWED_FINALIZE_S * SAMPLE_RATE:
            # The server reads preserved PCM in meeting-plan windows and
            # reports each decoded window before this can become one long call.
            self.needs_windowed_fallback = True
            return ""
        return self._transcribe(
            self._silence.trim_silence(self._audio_span(0, self._samples))
        )

    def _transcribe(self, audio: np.ndarray) -> str:
        """Decode one span; past _PARAKEET_WINDOW_S, in overlapping windows.

            span      0 ................................... 250 s
            window 1  [0 ......... 120)
            window 2           [105 ......... 225)
            window 3                     [210 ......... 250)
                                ^^^^^^^ decoded twice, merged once
        """
        self._last_transcribe_tokens = []
        if len(audio) < MIN_FINAL_AUDIO_S * SAMPLE_RATE:
            return ""

        window = int(_PARAKEET_WINDOW_S * SAMPLE_RATE)
        step = window - int(_PARAKEET_OVERLAP_S * SAMPLE_RATE)
        merged: list[_Token] = []
        prev_end = 0
        for start in range(0, len(audio), step):
            end = min(start + window, len(audio))
            offset_s = start / SAMPLE_RATE
            tokens = [
                _Token(t.text, t.start + offset_s, t.end + offset_s)
                for t in self._decode_tokens(audio[start:end])
            ]
            # An empty window over speech is a model failure, and the merge
            # would keep the other windows' words without a trace. No retry:
            # the whole-clip decode fails the same way. Log where it was.
            windowed = len(audio) > window
            if windowed and not tokens and _has_tracked_speech(audio[prev_end:end]):
                log.warning("parakeet window at %.1f s decoded empty over speech", offset_s)
            merged = _merge_overlap(
                merged,
                tokens,
                seam_start_s=offset_s,
                seam_end_s=prev_end / SAMPLE_RATE,
            )
            prev_end = end
            if end == len(audio):
                break
        self._last_transcribe_tokens = merged
        return "".join(t.text for t in merged).strip()

    def _decode_tokens(self, audio: np.ndarray) -> list[_Token]:
        """The model call: one span in, span-relative tokens out."""
        import mlx.core as mx
        from parakeet_mlx.audio import get_logmel

        mel = get_logmel(mx.array(audio), self._model.preprocessor_config)
        result = self._model.generate(mel)[0]
        return [_Token(t.text, t.start, t.end) for t in result.tokens]

    def reset(self) -> None:
        had_audio = self._samples > 0
        self._chunks = []
        self._samples = 0
        self._decoded_samples = 0
        self._segments = []
        self._new_segments = []
        self._silence.reset()
        self._span_speech_samples = 0
        self._retry_at_samples = 0
        self._retry_wait_s = _EMPTY_SPAN_RETRY_S
        self._last_preview_samples = 0
        self._preview_had_new_speech = False
        self._preview_interval_s = _PARAKEET_PREVIEW_INTERVAL_S
        self._pending_preview = None
        self._preview_agreement.reset()
        self._preview_agreement_committed = ()
        self._timed_agreement.reset()
        self._last_transcribe_tokens = []
        self.last_preview_state = None
        self._segment_decode_failed = False
        # initial_prompt / segments_used_for_final / final_tail survive a reset:
        # the server reads the finalize flags after finalize() has reset.

        # Finalize and abort both end here. Release the session's decode
        # buffers now; between sessions they would only hold memory.
        if had_audio and self._model is not None:
            _clear_mlx_cache()


# --- whisper hallucination guard ---------------------------------------------

_COMPRESSION_RATIO_THRESHOLD = 2.4
_LOGPROB_THRESHOLD = -1.2
_SPEECH_MODULATION_RATIO = 1.6
_SPEECH_FRAME_SAMPLES = SAMPLE_RATE // 50  # 20 ms
_SPEECH_ACTIVE_RMS = 0.003
# Minimum tracker-flagged speech for a span to be worth decoding at all.
_MIN_SPAN_SPEECH_SAMPLES = int(0.2 * SAMPLE_RATE)
# A decoded span must also REACH speaking level: its loudest frames (p95)
# at least this fraction of the session's adapted speech RMS. Breath and
# room-tone bumps measured 28-42% of speaking level in the field clips;
# deliberate trailing words reach well past half. Below this, decoded text
# is treated as fabricated — inserting a made-up sentence is strictly worse
# for dictation than dropping an inaudible trail-off.
_SPAN_SPEECH_LEVEL_RATIO = 0.5


def _reaches_speech_level(audio: np.ndarray, speech_level: float) -> bool:
    """True when a sustained 0.2 s of the span approaches speaking level.

    A percentile over the whole span makes the decision depend on duration: a
    one-second answer inside a minute-long meeting falls below p95 even though
    it is real speech. Key the gate to a fixed evidence window instead.
    """
    frame_count = len(audio) // _SPEECH_FRAME_SAMPLES
    evidence_frames = max(
        1, _MIN_SPAN_SPEECH_SAMPLES // _SPEECH_FRAME_SAMPLES
    )
    if frame_count < evidence_frames:
        return False
    framed = np.asarray(
        audio[: frame_count * _SPEECH_FRAME_SAMPLES], dtype=np.float32
    ).reshape(frame_count, _SPEECH_FRAME_SAMPLES)
    rms = np.sqrt(np.mean(np.square(framed, dtype=np.float64), axis=1))
    sustained_peak = float(np.partition(rms, -evidence_frames)[-evidence_frames])
    return sustained_peak >= max(
        _SPEECH_ACTIVE_RMS, _SPAN_SPEECH_LEVEL_RATIO * speech_level
    )


# A quiet span must also rise clearly above the recording's noise floor (its
# 5th-percentile 20 ms frame). The gates above compare a span with the
# session's own level, so a take of nothing but room tone sets that level
# itself and passes them: archived take 604, a steady room at 0.0024 RMS with
# 0.005 bumps, reached Whisper as "Thank you." (2026-10-28). Replaying all
# 1,108 archived takes with words, 15 had a quiet span this rule judged, and
# the lowest rose 14.3 dB above its floor; the no-speech takes that reached
# Whisper rose 8.9 dB at most. 11 dB sits between the two. A sustained peak
# at or above about -30 dBFS is exempt, so speech over a loud room (a café)
# is never judged by this rule.
_ROOM_TONE_RISE_DB = 11.0
_ROOM_TONE_RISE = 10 ** (_ROOM_TONE_RISE_DB / 20)
_ROOM_TONE_MAX_RMS = 0.03
# Frames below -80 dBFS are digital silence (the capture warm-up writes
# zeros), not room. No archived room measured below 0.0009 RMS, 20 dB above
# this. Counting the zeros would pin the floor at 0 and switch the rule off
# for every take that starts with them.
_DIGITAL_SILENCE_RMS = 1e-4


def _is_room_tone(audio: np.ndarray, noise_floor: float) -> bool:
    """True when a quiet span never rises clearly above its room.

        loudest sustained 0.2 s ──┬─ ≥ 0.03 RMS ─────────────► not judged (loud)
                                  ├─ < floor × 3.5 (11 dB) ───► room tone
                                  └─ otherwise ───────────────► speech evidence

    Example: a fan at 0.0024 RMS with 0.0055 bumps rises 7 dB, so it is room
    tone; a quiet speaker at 0.0066 over a 0.0009 room rises 17 dB. A floor of
    zero (a recording with no room at all) never marks a span as room tone.
    """
    frame_count = len(audio) // _SPEECH_FRAME_SAMPLES
    evidence_frames = max(
        1, _MIN_SPAN_SPEECH_SAMPLES // _SPEECH_FRAME_SAMPLES
    )
    if frame_count < evidence_frames:
        return False

    framed = np.asarray(
        audio[: frame_count * _SPEECH_FRAME_SAMPLES], dtype=np.float32
    ).reshape(frame_count, _SPEECH_FRAME_SAMPLES)
    rms = np.sqrt(np.mean(np.square(framed, dtype=np.float64), axis=1))
    sustained_peak = float(np.partition(rms, -evidence_frames)[-evidence_frames])
    if sustained_peak >= _ROOM_TONE_MAX_RMS:
        return False

    return sustained_peak < _ROOM_TONE_RISE * noise_floor


# The final ~0.3s of a recording is mechanically suspect: it holds the sound
# of the stop keypress itself, a loud transient that passes every energy gate
# and that Whisper happily decodes as "Thank you." (field bug, 2026-08-04).
_STOP_NOISE_SAMPLES = int(0.3 * SAMPLE_RATE)


def _tail_speech_evidence(audio: np.ndarray, speech_level: float) -> bool:
    """Does the recording tail carry real speech, ignoring stop-key noise?

    Evidence must be sustained (≥0.2s of frames over the tracker's silence
    threshold) AND reach speaking level (p95 ≥ 35% of the session's speech
    RMS) — measured on the tail minus its final 0.3s. A genuine trailing
    phrase sits earlier in the tail at full level; a keypress click lives
    exactly in that final window, and a word that started inside it was
    clipped by the stop anyway. Both cuts are relative to the session's own
    adapted speech level, never absolute."""
    evidence = audio[:-_STOP_NOISE_SAMPLES] if len(audio) > _STOP_NOISE_SAMPLES else audio[:0]
    frame_count = len(evidence) // _SPEECH_FRAME_SAMPLES
    if frame_count < 3:
        return False
    framed = np.asarray(
        evidence[: frame_count * _SPEECH_FRAME_SAMPLES], dtype=np.float32
    ).reshape(frame_count, _SPEECH_FRAME_SAMPLES)
    rms = np.sqrt(np.mean(np.square(framed, dtype=np.float64), axis=1))
    threshold = max(_SPEECH_ACTIVE_RMS, 0.15 * speech_level)
    sustained = float((rms >= threshold).sum()) * _SPEECH_FRAME_SAMPLES
    return (sustained >= _MIN_SPAN_SPEECH_SAMPLES
            and _reaches_speech_level(evidence, speech_level))


def _has_speech_like_modulation(audio: np.ndarray) -> bool:
    """Independent retry gate that rejects stationary fan/static/noise.

    Energy VAD alone only says a signal is loud enough. Speech has a changing
    amplitude envelope across 20 ms frames; steady tones and broadband noise do
    not. This deliberately gates only the optional second decode, never the
    authoritative first pass, so quiet/atypical speech quality is unchanged.
    """
    frame_count = len(audio) // _SPEECH_FRAME_SAMPLES
    if frame_count < 5:
        return False
    framed = np.asarray(
        audio[: frame_count * _SPEECH_FRAME_SAMPLES], dtype=np.float32
    ).reshape(frame_count, _SPEECH_FRAME_SAMPLES)
    rms = np.sqrt(np.mean(np.square(framed, dtype=np.float64), axis=1))
    active = rms[rms >= _SPEECH_ACTIVE_RMS]
    if active.size < 5:
        return False
    low = max(float(np.percentile(active, 20)), _SPEECH_ACTIVE_RMS)
    high = float(np.percentile(active, 90))
    return high / low >= _SPEECH_MODULATION_RATIO


def _trim_repeated_tail(text: str) -> str:
    """Trim Whisper's classic end-of-audio repetition loops.

    Repeatedly drops the final phrase (5..2 words) while it is an immediate
    repeat of the preceding words.
    """
    words = text.split()
    changed = True
    while changed and len(words) >= 4:
        changed = False
        for n in range(5, 1, -1):
            if len(words) >= 2 * n:
                tail = [w.strip(".,!?;:").lower() for w in words[-n:]]
                prev = [w.strip(".,!?;:").lower() for w in words[-2 * n : -n]]
                if tail == prev:
                    words = words[:-n]
                    changed = True
                    break
    return " ".join(words)


def _text_compression_ratio(text: str) -> float:
    encoded = text.encode("utf-8")
    return len(encoded) / len(zlib.compress(encoded)) if encoded else 0.0


def guard_whisper_result(result: dict[str, Any]) -> str:
    """Drop hallucinated segments, then trim repeated tails."""
    segments = result.get("segments") or []
    kept: list[str] = []
    for seg in segments:
        seg_text = (seg.get("text") or "").strip()
        if not seg_text:
            continue
        cr = seg.get("compression_ratio")
        lp = seg.get("avg_logprob")
        # Log lengths only — never transcript text (privacy: engine.log is plaintext).
        if cr is not None and cr > _COMPRESSION_RATIO_THRESHOLD:
            log.info("whisper guard: dropped segment (compression_ratio=%.2f, %d chars)", cr, len(seg_text))
            continue
        if lp is not None and lp < _LOGPROB_THRESHOLD and cr is not None and cr > 2.0:
            log.info("whisper guard: dropped segment (logprob=%.2f cr=%.2f, %d chars)", lp, cr, len(seg_text))
            continue
        # Drop non-text junk (e.g. "!!!!" runs) without rejecting valid
        # Devanagari/CJK/Arabic text from this multilingual model.
        if not any(char.isalnum() for char in seg_text):
            continue
        kept.append(seg_text)
    # If Whisper supplied segment metadata, never restore the aggregate after
    # every segment was explicitly rejected above. The aggregate is only a
    # compatibility fallback for upstream results with no segments at all.
    text = " ".join(kept).strip() if segments else (result.get("text") or "").strip()
    return _trim_repeated_tail(text)


def _drop_padding_segments(
    result: dict[str, Any],
    duration_s: float,
    evidence: np.ndarray,
    speech_level: float,
) -> dict[str, Any]:
    """Remove segments Whisper decoded from its own padding, not from speech.

    `duration_s` is the length of the audio Whisper decoded; `evidence` is
    that audio, minus the stop-key tail when the caller ignores it.

    Whisper reads at most 30 s per pass and pads a shorter remainder to a
    full window. When the remainder is only the pause before the stop key,
    that pass writes "Thank you." stamped past the end of the audio:

        audio   |=========== speech ===========|.pause.|   30.4 s
        pass 1  [0 s ───────────────────────── 30 s]
        pass 2                                 [30 s ── remainder + padding ── 60 s]
                                                └ "Thank you." with no speech under it

    Owner takes of 30.0-30.5 s did this 9 times; word timestamps put the
    phrase at 0.00-0.03x speaking level. Only a segment whose span lies
    mostly past the audio is judged: there it ran about 29.5 s past and had
    at most 0.5 s of audio under it, while a normal last segment overruns by
    under a second (one held 3 quiet real words at 0.38x speaking level). A
    judged segment is kept when the audio under it reaches speaking level,
    so a word really spoken in the remainder stays.
    """
    segments = result.get("segments")
    if not segments:
        return result

    kept = []
    for seg in segments:
        start, end = seg.get("start"), seg.get("end")
        if start is None or end is None or end - duration_s <= duration_s - start:
            kept.append(seg)  # mostly real audio, not padding
            continue
        if _reaches_speech_level(evidence[int(start * SAMPLE_RATE):], speech_level):
            kept.append(seg)
            continue
        # Log lengths only — never transcript text (privacy: engine.log is plaintext).
        log.info("whisper guard: dropped segment decoded over padding (%.2fs of audio, %d chars)",
                 max(0.0, duration_s - start), len((seg.get("text") or "").strip()))

    # The aggregate text must agree, or guard_whisper_result's no-segment
    # fallback would restore the dropped words.
    text = "".join(seg.get("text") or "" for seg in kept)
    return {**result, "segments": kept, "text": text}


def whisper_language(language: str | None) -> str | None:
    """Map config `language` to mlx-whisper's arg: "auto"/empty → None (autodetect)."""
    if not language:
        return None
    language = language.strip()
    if not language or language.lower() == "auto":
        return None
    return language


# Top-language probability at which first-window detection is trusted.
# Below it (short or noisy clips, near chance) the zero-padded window and
# stock's silence-padded clip can disagree, so stock decides instead.
_SURE_LANGUAGE_P = 0.5

# English prior on auto-detect: English wins when it trails the top
# language by at most this much on the window that decided. Indian-accented
# English is often read as another language with English close behind;
# clips 0.25.0 detected as Hindi or Urdu all lead English by more.
_ENGLISH_MARGIN = 0.10

# Slack on that comparison for floating-point subtraction: a gap of exactly
# the margin must count as within it, but 0.55 - 0.45 is 0.10000000000000003.
# Far below any difference detection can resolve.
_MARGIN_SLACK = 1e-9

# Languages auto-detect never answers. Indian-accented English reads as
# Icelandic at p 0.82-0.99, and Settings does not offer Icelandic; such a
# window takes the next most likely language instead.
_NEVER_DETECTED = frozenset({"is"})


class _EncodingMemo:
    """The last Whisper encoder pass as (mel window, encoding), or None.

    A plain object on purpose: MLX modules register tuple and array
    attributes as parameters, so the pair cannot live on the encoder."""

    __slots__ = ("entry",)

    def __init__(self) -> None:
        self.entry: tuple[Any, Any] | None = None


@functools.cache
def _memo_encoder_class() -> type:
    """AudioEncoder that returns its previous encoding for an equal window.

    Built on first use because the engine imports MLX lazily. The encoder
    is deterministic, so a hit returns exactly what a fresh pass would:

        detect_language(window) ─encode─▶ memo ◀─hit─ decode(window)
                                               ◀─hit─ temperature fallbacks
    """
    import mlx.core as mx
    from mlx_whisper.whisper import AudioEncoder

    class MemoEncoder(AudioEncoder):
        def __call__(self, x: Any) -> Any:
            # Hit: same window as the last pass. Shape and dtype first so
            # a mismatch never pays for the element-wise compare.
            entry = self.memo.entry
            if entry is not None:
                seen, encoded = entry
                if seen is x or (
                    seen.shape == x.shape
                    and seen.dtype == x.dtype
                    and mx.array_equal(seen, x).item()
                ):
                    return encoded

            encoded = super().__call__(x)
            self.memo.entry = (x, encoded)
            return encoded

    return MemoEncoder


def _install_encoder_memo(model: Any) -> _EncodingMemo:
    """Make `model.encoder` reuse its last pass; return that pass's slot.

    Swapping the instance's class keeps the parameter tree untouched, so
    the loaded weights and ModelHolder's cache stay as they are."""
    memo_class = _memo_encoder_class()
    encoder = model.encoder
    if not isinstance(encoder, memo_class):
        encoder.__class__ = memo_class
        encoder.memo = _EncodingMemo()
    return encoder.memo


def _detect_on_first_window(
    model: Any, audio: np.ndarray, detected: list[tuple[str, float]] | None = None
) -> str | None:
    """Detect the language on the exact window the first decode will see.

    Stock mlx-whisper detects on the silence-padded clip, which differs
    from the decode window, so the two cannot share an encoding. This
    rebuilds the first window the way `transcribe` does (log-mel padded by
    30 s, first ≤30 s of content, zero-padded to 3000 frames, fp16), so
    the decode's encoder call hits the memo. English-only models return
    None and let `transcribe` pick "en" without detecting.

    An unsure answer (below `_SURE_LANGUAGE_P`) is replaced by stock's own
    detection, so an unsure clip decodes in the same language as before
    at stock's cost of one extra pass. On 838 archived dictations the two
    inputs disagreed on 3 clips, all with top p ≤ 0.40; at 0.5, 24 clips
    (2.9%) fall back and no disagreement remains.

    The deciding window's probabilities then go through `_lean_english`."""
    import mlx.core as mx
    from mlx_whisper.audio import N_FRAMES, N_SAMPLES, log_mel_spectrogram, pad_or_trim

    if not model.is_multilingual:
        return None

    mel = log_mel_spectrogram(audio, n_mels=model.dims.n_mels, padding=N_SAMPLES)
    content_frames = mel.shape[-2] - N_FRAMES
    window = mel[: min(N_FRAMES, content_frames)]
    window = pad_or_trim(window, N_FRAMES, axis=-2).astype(mx.float16)
    _, probs = model.detect_language(window)
    language = max(probs, key=probs.get)
    if probs[language] < _SURE_LANGUAGE_P:
        stock_window = pad_or_trim(mel, N_FRAMES, axis=-2).astype(mx.float16)
        _, probs = model.detect_language(stock_window)
    selected = _lean_english(probs)
    if detected is not None:
        detected.append((selected, probs.get(selected, 0.0)))
    return selected


def _lean_english(probs: dict[str, float]) -> str:
    """The language to decode with, given one window's detection.

    English wins a near tie; otherwise the top language does, skipping
    `_NEVER_DETECTED`. Both read the same window, so the prior costs no
    extra detection pass:

        top − p(en) ≤ 0.10 ──▶ "en"         {de .52, en .45} ─▶ en
              │ no
              ▼
        top outside _NEVER_DETECTED         {hi .80, en .15} ─▶ hi
                                            {is .93, en .05} ─▶ en

    The margin is measured from the raw top, Icelandic included; measured
    after dropping it, one more Hindi clip turned English.

    On 2016 clips (archived dictations, Monsoon, Common Voice India and
    Hindi) this fixes 15 of the 17 English clips 0.25.0 decoded in
    another language and turns no clip 0.25.0 decoded as Hindi or Urdu
    into English; Hindi read as Hindi or Urdu goes from 360 to 363 of
    400. The cost: 16 Hindi clips 0.25.0 already decoded in a wrong
    language (15 as Icelandic) now decode as English."""
    top = max(probs, key=probs.get)
    if probs[top] - probs.get("en", 0.0) <= _ENGLISH_MARGIN + _MARGIN_SLACK:
        return "en"

    return max((lang for lang in probs if lang not in _NEVER_DETECTED), key=probs.get)


@contextlib.contextmanager
def _encoding_once(
    model_path: str, audio: np.ndarray, language: str | None,
    detected: list[tuple[str, float]] | None = None,
) -> Iterator[str | None]:
    """Scope one decode in which the loaded model encodes each window once.

    Yields the language to decode with: `language` itself when fixed,
    else detected on the first decode window. The memo is emptied on the
    way out, detection failures included, so no encoding outlives it."""
    import mlx.core as mx
    from mlx_whisper.transcribe import ModelHolder

    model = ModelHolder.get_model(model_path, mx.float16)
    memo = _install_encoder_memo(model)
    try:
        if language is None:
            language = _detect_on_first_window(model, audio, detected)
        yield language
    finally:
        memo.entry = None


class WhisperBackend:
    """Batch STT via mlx-whisper, with hallucination guard and in-session
    segmenting: pause-aligned spans are decoded DURING recording so the server
    can clean them concurrently (and the HUD finally gets whisper partials)."""

    preview_interval_s = PREVIEW_BASE_INTERVAL_S

    def __init__(self, model_id: str, language: str = "auto") -> None:
        self.model_id = model_id
        self.language = language
        self._session_language: str | None = None
        self.last_preview_state: PreviewState | None = None
        self._model_path = model_id  # resolved to a local path in load()
        self._chunks: list[np.ndarray] = []
        self.windowed_finalize = False
        self.needs_windowed_fallback = False
        self._loaded = False
        # Glossary biasing (set by the server per session; smartness-v2 §4).
        self.initial_prompt: str | None = None
        # In-session segmenting exists for LIVE latency; transcribe_clip
        # (reprocess) turns it off so an archived clip stays one batch decode.
        self.segmenting_enabled = True
        # Segmenting state. ALL pcm is kept in _chunks even after a segment is
        # decoded — the whole-clip re-decode at finalize must stay possible.
        self._samples = 0
        self._decoded_samples = 0  # offset of the first un-decoded sample
        self._segments: list[str] = []
        self._new_segments: list[str] = []
        self._silence = SilenceTracker()
        self._speech_rms = np.empty(0, dtype=np.float64)
        self._speech_rms_chunks = 0
        self._speech_p90 = 0.0
        self._speech_p5 = 0.0  # the recording's noise floor
        # Samples of tracker-flagged speech since the last decode point. A
        # span only counts as speech-bearing past a sustained run — a single
        # 100 ms room-tone blip over the adaptive threshold used to arm the
        # tail decode, and Whisper turned that pause into "Thank you." /
        # "Closed Captioning by ..." credits (field bug, 2026-08-04).
        self._span_speech_samples = 0
        self._session_had_speech = False  # speech seen anywhere in the buffered clip
        self._retry_at_samples = 0  # backoff cursor after an empty speech-span decode
        self.preview_enabled = False
        self._last_preview_samples = 0
        self._preview_had_new_speech = False
        self._preview_interval_s = self.preview_interval_s
        self._pending_preview: WhisperPreviewRequest | None = None
        # Word agreement for the open span; commits restart the gate.
        self._preview_agreement = StreamingLocalAgreement()
        self._preview_agreement_committed: tuple[str, ...] = ()
        # Sticky per-session kill switch: one failed segment decode degrades
        # the whole session to today's batch path (never raise into the feed).
        self._segment_decode_failed = False
        # Read by the server right after finalize() (see STTBackend Protocol).
        self.segments_used_for_final = False
        self.final_tail = ""

    def load(self) -> None:
        import mlx.core as mx
        from mlx_whisper.transcribe import ModelHolder

        from .models import ensure_downloaded

        self._model_path = ensure_downloaded(self.model_id)
        t0 = time.perf_counter()
        # Warm the same holder used by mlx_whisper.transcribe. Loading a throwaway
        # model here made the first real decode allocate/load all weights again.
        model = ModelHolder.get_model(self._model_path, mx.float16)
        mx.eval(model.parameters())
        self._loaded = True
        log.info("whisper weights warmed %s in %.2fs", self.model_id, time.perf_counter() - t0)

    def start_session(self) -> None:
        self.reset()
        self.needs_windowed_fallback = False
        self.segments_used_for_final = False
        self.final_tail = ""

    def take_fallback_chunks(self) -> tuple[str, list[np.ndarray]]:
        """Transfer only uncommitted PCM and its committed text."""
        prefix = " ".join(self._segments)
        chunks = _tail_chunks(self._chunks, self._decoded_samples if self._segments else 0)
        self.reset()
        return prefix, chunks

    def decoded_samples(self) -> int:
        return self._decoded_samples

    def pending_decode_samples(self) -> int:
        return self._samples - self._decoded_samples

    def finalize_decode_samples(self) -> int:
        if not self._session_had_speech and not self._segments:
            return 0
        if self._samples <= LONG_DICTATION_S * SAMPLE_RATE:
            return self._samples
        pending = self.pending_decode_samples()
        if not self._segments or (self._segment_decode_failed
                                  and self._samples <= WINDOWED_FINALIZE_S * SAMPLE_RATE):
            pending = self._samples
        return min(pending, int(WINDOWED_FINALIZE_S * SAMPLE_RATE)) \
            if self.windowed_finalize else pending

    @property
    def _span_had_speech(self) -> bool:
        """Speech-bearing span = a sustained run, not one borderline chunk.

        0.2 s is far below any real word's above-threshold footprint in a
        ≥10 s segment span or a pause tail, but above the isolated breath /
        room-tone blips that sit just over the adaptive silence threshold."""
        return self._span_speech_samples >= _MIN_SPAN_SPEECH_SAMPLES

    def _speech_reference(self) -> float:
        """Speaking-level reference for the fabrication gates.

        The tracker's EMA alone cannot be trusted here: quiet speech walks it
        down, then the absolute floor lets breath and room tone keep feeding
        it, and it ratchets to the noise floor (measured 0.009 after a 50 s
        dictation whose speech ran 0.02-0.15). The p90 of 20 ms frame RMS
        over the whole buffered recording sits inside actual speech for any
        real dictation, so the gates key off the louder of the two."""
        # Buffered PCM is immutable. Analyze each chunk once and retain only
        # its frame RMS (400 bytes/second), preserving the exact percentile
        # and per-chunk framing used by the speech guards.
        if self._speech_rms_chunks == len(self._chunks):
            return max(self._silence.speech_level, self._speech_p90)

        rms_parts = [self._speech_rms]
        for index in range(self._speech_rms_chunks, len(self._chunks)):
            chunk = self._chunks[index]
            frame_count = len(chunk) // _SPEECH_FRAME_SAMPLES
            if frame_count:
                framed = np.asarray(
                    chunk[: frame_count * _SPEECH_FRAME_SAMPLES],
                    dtype=np.float32,
                ).reshape(frame_count, _SPEECH_FRAME_SAMPLES)
                rms_parts.append(
                    np.sqrt(np.mean(np.square(framed, dtype=np.float64), axis=1))
                )
        self._speech_rms_chunks = len(self._chunks)
        if len(rms_parts) > 1:
            self._speech_rms = np.concatenate(rms_parts)
            self._speech_p90 = float(np.percentile(self._speech_rms, 90))
            room = self._speech_rms[self._speech_rms > _DIGITAL_SILENCE_RMS]
            self._speech_p5 = float(np.percentile(room, 5)) if room.size else 0.0
        return max(self._silence.speech_level, self._speech_p90)

    def _noise_floor(self) -> float:
        """The recording's room level: its 5th-percentile 20 ms frame RMS,
        digital silence excluded.

        Keyed to the whole buffered recording, not the span, so a segment cut
        between pauses still sees the room it was recorded in."""
        self._speech_reference()  # brings the frame RMS up to date
        return self._speech_p5

    def _transcribe(
        self,
        audio: np.ndarray,
        initial_prompt: str | None,
        *,
        temperature: float | None = None,
    ) -> dict[str, Any]:
        """Run one engine decode and return the mlx-whisper result shape.

        Each audio window is encoded once. Stock auto-language encodes the
        first window twice (detect, then decode) and re-encodes it on every
        temperature fallback; the encoder is ~40% of a dictation's decode.
        """
        import mlx_whisper

        options: dict[str, Any] = {}
        if temperature is not None:
            options["temperature"] = temperature

        detected: list[tuple[str, float]] = []
        with _encoding_once(
            self._model_path, audio, whisper_language(self.language) or self._session_language,
            detected,
        ) as language:
            if whisper_language(self.language) is None and detected and detected[-1][1] >= 0.7:
                self._session_language = detected[-1][0]
            return mlx_whisper.transcribe(
                audio,
                path_or_hf_repo=self._model_path,
                condition_on_previous_text=False,
                language=language,
                fp16=True,
                initial_prompt=initial_prompt,
                **options,
            )

    def transcribe_timed(self, audio: np.ndarray, language: str = "auto") -> dict[str, Any]:
        """One bounded subtitle decode on the existing STT executor.

        Never load/switch/download a model here. The caller owns scheduling
        and validates the actual aligned words before publishing cues.
        """
        from .meeting_subtitles import SUPPORTED_MODELS, SubtitleError
        if self.model_id not in SUPPORTED_MODELS or not self._loaded:
            raise SubtitleError("Subtitles currently require the installed full Whisper Turbo speech model. Select it in Models, or export a timed transcript.")
        if not Path(self._model_path).is_dir():
            raise SubtitleError("The selected speech model is not available locally. Reopen Models, or export a timed transcript.")
        import mlx_whisper
        from mlx_whisper.transcribe import ModelHolder
        if ModelHolder.model is None or ModelHolder.model_path != self._model_path:
            raise SubtitleError("The selected Whisper model is not warm. Restart the speech engine and try again, or export a timed transcript.")
        # The matching warmed holder bypasses even mlx-whisper's internal
        # model loader, so cache deletion cannot enter its Hub fallback.
        # Keep translation off: aligned source words
        # are not timing for a separately translated sentence.
        return mlx_whisper.transcribe(
            audio, path_or_hf_repo=self._model_path,
            condition_on_previous_text=False, language=whisper_language(language),
            task="transcribe", fp16=True, word_timestamps=True,
            temperature=0.0, hallucination_silence_threshold=1.0,
        )

    def _decode(
        self,
        audio: np.ndarray,
        *,
        had_speech: bool | None = None,
        ignore_stop_tail: bool = False,
    ) -> str:
        """One guarded Whisper decode (segment, tail, or whole clip)."""
        if had_speech is None:
            had_speech = self._span_had_speech
        # The backend is shared by live and file transcription. Snapshot
        # session-scoped decode options before model work so another session
        # cannot change how this result is stripped or retried mid-decode.
        prompt = self.initial_prompt

        integrity_audio = (
            audio[:-_STOP_NOISE_SAMPLES]
            if ignore_stop_tail and len(audio) > _STOP_NOISE_SAMPLES
            else audio
        )
        if not had_speech or not _reaches_speech_level(
            integrity_audio, self._speech_reference()
        ):
            # The dual of the empty-speech-span integrity rule below: text
            # decoded from a span that never carried sustained, speaking-level
            # audio is fabricated. This is where "Thank you." / "Closed
            # Captioning by ..." credits enter — Whisper decoding a trailing
            # pause or breath bump with confident metadata (nsp=0.00, clean
            # logprob/compression), so no metadata threshold can catch it
            # (field bug, 2026-08-04). Both gates are relative to the
            # session's own adapted speech level, never absolute.
            # This audio-only verdict always returned empty after decoding;
            # skip the model and its optional prompt-free recovery entirely.
            log.info(
                "whisper guard: skipped decode of a speechless span (%.1fs audio)",
                len(audio) / SAMPLE_RATE,
            )
            return ""

        if _is_room_tone(integrity_audio, self._noise_floor()):
            # Room tone passes the two gates above because it sets the
            # session level they compare against. Whisper turns it into
            # "Thank you." with confident metadata, so skip the model. The
            # event keeps the speechless-span wording bench tooling counts.
            log.info(
                "whisper guard: skipped decode of a speechless span "
                "(room tone, %.1fs audio)",
                len(audio) / SAMPLE_RATE,
            )
            return ""

        duration_s = len(audio) / SAMPLE_RATE
        speech_level = self._speech_reference()
        result = _drop_padding_segments(
            self._transcribe(audio, prompt), duration_s, integrity_audio, speech_level)
        guarded_text = guard_whisper_result(result)
        # Every segment/preview needs the leading-header guard, but applying the
        # trailing-list guard independently at every seam creates many chances
        # to delete a genuine spoken list. The trailing guard runs once on the
        # assembled authoritative final in `finalize`.
        text = strip_prompt_echo(guarded_text, prompt, allow_trailing=False)

        segments = result.get("segments") or []
        prompt_echo_removed = bool(guarded_text) and not text
        quality_rejected = any(
            (seg.get("text") or "").strip()
            and (
                (seg.get("compression_ratio") is not None
                 and seg["compression_ratio"] > _COMPRESSION_RATIO_THRESHOLD)
                or (
                    seg.get("avg_logprob") is not None
                    and seg["avg_logprob"] < _LOGPROB_THRESHOLD
                    and seg.get("compression_ratio") is not None
                    and seg["compression_ratio"] > 2.0
                )
            )
            for seg in segments
        )
        likely_speech = not segments or any(
            (seg.get("text") or "").strip()
            and (seg.get("no_speech_prob") is None or seg["no_speech_prob"] < 0.6)
            for seg in segments
        )
        retry_prompt_failure = prompt_echo_removed or quality_rejected

        if (
            not text
            and prompt
            and had_speech
            and likely_speech
            and retry_prompt_failure
            and _has_speech_like_modulation(audio)
        ):
            # A glossary prompt can trap Whisper in a high-compression prompt
            # loop or return a clean-looking prompt echo on short/quiet speech.
            # Retry only those explicit failures; energy alone is too weak and
            # could turn background noise into invented words.
            log.warning("glossary-biased whisper decode rejected/empty — retrying without prompt")
            try:
                text = guard_whisper_result(_drop_padding_segments(
                    self._transcribe(audio, None, temperature=0.0),
                    duration_s, integrity_audio, speech_level))
            except Exception:  # noqa: BLE001 — optional recovery must not fail the session
                log.exception("prompt-free whisper recovery decode failed")
        return text

    def _speech_only_audio(
        self, audio: np.ndarray, *, had_speech: bool | None,
        ignore_stop_tail: bool,
    ) -> np.ndarray | None:
        """Audio trimmed to its speech-level span, or None when it has none.

        For models that decode every sample they are handed (Qwen3-ASR,
        Cohere): leading/trailing room tone and the stop-key click are cut
        here instead of with text heuristics after the decode."""
        if had_speech is None:
            had_speech = self._span_had_speech
        evidence = (audio[:-_STOP_NOISE_SAMPLES]
                    if ignore_stop_tail and len(audio) > _STOP_NOISE_SAMPLES else audio)
        reference = self._speech_reference()
        if (not had_speech or len(audio) < MIN_FINAL_AUDIO_S * SAMPLE_RATE
                or not _reaches_speech_level(evidence, reference)
                or _is_room_tone(evidence, self._noise_floor())):
            return None
        # The stop-key tail stays only when it carries speech (a stop pressed
        # mid-word); a click or room tone there is never decoded.
        search = audio
        if evidence is not audio and not _reaches_speech_level(
                audio[-_STOP_NOISE_SAMPLES:], reference):
            search = evidence
        # Same adaptive level as SilenceTracker: 15% of speech, 0.003 floor.
        bounds = _speech_bounds(search, max(_SPEECH_ACTIVE_RMS, 0.15 * reference))
        if bounds is None:
            return None
        return audio[max(0, bounds[0] - _QWEN_SPEECH_PAD_SAMPLES):
                     min(len(search), bounds[1] + _QWEN_SPEECH_PAD_SAMPLES)]

    def _strip_final_prompt_echo(self, text: str) -> str:
        stripped = strip_prompt_echo(text, self.initial_prompt, allow_trailing=True)
        if stripped != text.strip():
            log.warning(
                "whisper final prompt-tail echo removed (%d chars)",
                len(text.strip()) - len(stripped),
            )
        return stripped

    def _audio_span(self, start_sample: int, end_sample: int) -> np.ndarray:
        """Materialize only the requested sample range from buffered chunks.

        Preview and committed-segment decodes need only the uncommitted tail.
        Concatenating every chunk accumulated in a long recording before
        slicing that tail caused avoidable O(total recording) copies on each
        preview. Whole-clip finalize still concatenates once by design.
        """
        start = max(0, start_sample)
        end = min(max(start, end_sample), self._samples)
        if start >= end or not self._chunks:
            return np.empty(0, dtype=np.float32)

        pieces: list[np.ndarray] = []
        cursor = 0
        for chunk in self._chunks:
            next_cursor = cursor + len(chunk)
            if next_cursor <= start:
                cursor = next_cursor
                continue
            if cursor >= end:
                break
            local_start = max(0, start - cursor)
            local_end = min(len(chunk), end - cursor)
            if local_start < local_end:
                pieces.append(chunk[local_start:local_end])
            cursor = next_cursor

        if not pieces:
            return np.empty(0, dtype=np.float32)
        if len(pieces) == 1:
            return pieces[0]
        return np.concatenate(pieces)

    def feed_chunk(self, chunk: np.ndarray) -> str | None:
        self._chunks.append(chunk)
        self._samples += len(chunk)
        if self._silence.feed(chunk):
            self._span_speech_samples += len(chunk)
            self._session_had_speech = True
            self._preview_had_new_speech = True
        if not self._loaded or not self.segmenting_enabled or self._segment_decode_failed:
            return None
        if self._samples < self._retry_at_samples:
            return None  # backing off after an empty decode of a speech span
        undecoded_s = (self._samples - self._decoded_samples) / SAMPLE_RATE
        pause_close = undecoded_s >= MIN_SEGMENT_S and self._silence.trailing_silence_s >= SEGMENT_SILENCE_S
        commit_due = pause_close or undecoded_s >= HARD_SEGMENT_S
        if not commit_due:
            self._queue_preview_if_due(undecoded_s)
            return None
        # A committed decode supersedes any display-only snapshot of the same
        # uncommitted span. The server may still be finishing an older request;
        # its current-session guard prevents a stale result after stop/cancel.
        self._pending_preview = None
        try:
            span = self._audio_span(self._decoded_samples, self._samples)
            text = self._decode(span)
        except Exception:  # noqa: BLE001 — a failed decode must not kill the feed loop
            # Degrade to the batch path for the rest of the session; the audio
            # is still all in _chunks, so finalize recovers everything.
            log.exception("segment decode failed — falling back to batch decode at stop")
            self._segment_decode_failed = True
            return None
        if not text and self._span_had_speech:
            # Empty decode for a span that HAD speech (guard misfire): marking
            # it decoded would drop those words from the stitched final
            # (review finding). Leave the audio pending — the next attempt or
            # the tail decode at stop re-covers it with more context — and
            # back off ~3s so a standing pause doesn't retry every frame.
            self._retry_at_samples = self._samples + int(3 * SAMPLE_RATE)
            return None
        self._decoded_samples = self._samples
        self.last_preview_state = None
        self._preview_agreement.reset()
        self._silence.consume_pause()  # the pause that closed this segment is consumed
        self._span_speech_samples = 0
        self._last_preview_samples = self._samples
        self._preview_had_new_speech = False
        if not text:
            return None  # true silence-only span — consumed, nothing to say
        self._segments.append(text)
        self._new_segments.append(text)
        return " ".join(self._segments)

    def _queue_preview_if_due(self, undecoded_s: float) -> None:
        """Replace the pending HUD snapshot when enough useful audio arrived.

        This method performs no model work. Replacing rather than appending is
        the coalescing contract: a slow device always decodes the newest view
        instead of building a backlog of obsolete previews.
        """
        if not self.preview_enabled or not self._preview_had_new_speech:
            return
        new_preview_s = (self._samples - self._last_preview_samples) / SAMPLE_RATE
        first_in_span = self._last_preview_samples <= self._decoded_samples
        first_due = first_in_span and undecoded_s >= PREVIEW_FIRST_S
        pause_due = (
            undecoded_s >= PREVIEW_MIN_SPAN_S
            and self._silence.trailing_silence_s >= PREVIEW_PAUSE_S
            and new_preview_s >= PREVIEW_MIN_NEW_S
        )
        interval_due = not first_in_span and new_preview_s >= self._preview_interval_s
        if not (first_due or pause_due or interval_due):
            return

        window_samples = int(PREVIEW_WINDOW_S * SAMPLE_RATE)
        start = max(self._decoded_samples, self._samples - window_samples)
        # Always own the snapshot: reset/finalize may release the backend's
        # chunk list while an already-scheduled preview is still completing.
        audio = np.array(self._audio_span(start, self._samples), copy=True)
        if audio.size == 0:
            return
        self._pending_preview = WhisperPreviewRequest(
            audio=audio,
            committed_segments=tuple(self._segments),
        )
        self._last_preview_samples = self._samples
        self._preview_had_new_speech = False
        log.debug(
            "whisper preview queued span_ms=%d window_ms=%d committed_samples=%d",
            int(undecoded_s * 1000),
            int(len(audio) / SAMPLE_RATE * 1000),
            self._decoded_samples,
        )

    def take_preview_request(self) -> WhisperPreviewRequest | None:
        request = self._pending_preview
        self._pending_preview = None
        return request

    def discard_preview_request(self) -> None:
        self._pending_preview = None

    def decode_preview(self, request: WhisperPreviewRequest) -> str | None:
        """Decode one immutable HUD request without touching final STT state.

        Like Parakeet's lane, the open span passes the LocalAgreement gate
        (committed segments verbatim ahead of it); the Whisper cadence floor
        stays at PREVIEW_BASE_INTERVAL_S."""
        self.last_preview_state = None
        started = time.perf_counter()
        try:
            # Previews are queued only after the tracker heard new speech, but
            # by decode time a committed segment may have consumed the span
            # flag — pass True so the HUD lane never loses a frame to the
            # speechless-span guard (it is display-only, never stitched).
            text = self._decode(request.audio, had_speech=True)
        except Exception:  # noqa: BLE001 — optional preview must not affect final STT
            log.exception("preview decode failed — final transcription remains available")
            return None
        finally:
            elapsed = time.perf_counter() - started
            self._preview_interval_s = min(
                PREVIEW_MAX_INTERVAL_S,
                max(self.preview_interval_s, elapsed * PREVIEW_BACKOFF),
            )
        log.debug(
            "whisper preview emitted decode_ms=%d window_ms=%d next_interval_ms=%d",
            int(elapsed * 1000),
            int(len(request.audio) / SAMPLE_RATE * 1000),
            int(self._preview_interval_s * 1000),
        )
        if request.committed_segments != self._preview_agreement_committed:
            self._preview_agreement.reset()
            self._preview_agreement_committed = request.committed_segments
        display = self._preview_agreement.display_update(text)
        self.last_preview_state = PreviewState(
            " ".join(part for part in (*request.committed_segments,
                                      self._preview_agreement.confirmed_text) if part),
            self._preview_agreement.tentative_text,
        )
        parts = [*request.committed_segments, *([display] if display else [])]
        return " ".join(parts).strip() or None

    def take_new_segments(self) -> list[str]:
        out = self._new_segments
        self._new_segments = []
        return out

    def finalize(self) -> str:
        self.segments_used_for_final = False
        self.final_tail = ""
        if not self._chunks:
            self.reset()
            return ""
        duration_s = self._samples / SAMPLE_RATE
        if duration_s < MIN_FINAL_AUDIO_S:
            log.info("whisper clip too short to decode (%d samples)", self._samples)
            self.reset()
            return ""
        if not self._session_had_speech and not self._segments:
            # _decode's speechless pre-check would skip the model for this
            # exact state anyway. Return before it to also skip joining the
            # whole clip, a large allocation on an archived meeting track for
            # a known-empty result, and the long-batch latency warning.
            log.debug(
                "whisper skipped %.1fs batch with no tracked speech", duration_s
            )
            self.reset()
            return ""
        # Long dictation with usable segments: decode only the un-decoded tail
        # and stitch — stop→final stays flat however long the user spoke. Short
        # and medium clips re-decode WHOLE, exactly like the pre-segmenting
        # code, so their quality is unchanged (segments were preview-only).
        if duration_s > LONG_DICTATION_S and self._segments and not self._segment_decode_failed:
            if self.windowed_finalize \
                    and self._samples - self._decoded_samples > WINDOWED_FINALIZE_S * SAMPLE_RATE:
                self.needs_windowed_fallback = True
                return ""
            try:
                tail_audio = self._silence.trim_silence(
                    self._audio_span(self._decoded_samples, self._samples)
                )
                # A tail without real speech evidence is the pause the user
                # stopped on plus the stop-key transient — decoding it is
                # where trailing hallucinations came from, and skipping it
                # saves the decode.
                tail_worth_decoding = bool(len(tail_audio)) and _tail_speech_evidence(
                    tail_audio, self._speech_reference())
                # had_speech=True: the audio evidence above is the stronger,
                # stop-noise-aware form of the same judgment — re-applying the
                # chunk counter inside _decode could only contradict it.
                tail = (self._decode(tail_audio, had_speech=True)
                        if tail_worth_decoding else "")
            except Exception:  # noqa: BLE001 — fall through to the whole-clip decode
                log.exception("tail decode failed — re-decoding the whole clip")
            else:
                if tail or not tail_worth_decoding:
                    parts = self._segments + ([tail] if tail else [])
                    text = self._strip_final_prompt_echo(" ".join(parts).strip())
                    self.reset()
                    self.segments_used_for_final = True
                    self.final_tail = tail
                    return text
                # Same integrity rule as a live segment: an empty decode over a
                # speech-bearing span is not evidence that the span was empty.
                # Re-decode the whole clip instead of silently dropping it.
                log.warning("empty speech-bearing whisper tail — re-decoding the whole clip")
        if duration_s > 60:
            log.warning("whisper batch transcribe of %.0fs of audio — expect high stop→final latency", duration_s)
        if self.windowed_finalize and duration_s > WINDOWED_FINALIZE_S:
            # Avoid a duration-sized concatenate and hand fallback decoding
            # to the server's bounded, progress-reporting window planner.
            self.needs_windowed_fallback = True
            return ""
        audio = self._silence.trim_silence(np.concatenate(self._chunks))
        try:
            if len(audio) < MIN_FINAL_AUDIO_S * SAMPLE_RATE:
                return ""
            text = self._strip_final_prompt_echo(
                self._decode(
                    audio,
                    had_speech=self._session_had_speech,
                    ignore_stop_tail=True,
                )
            )
        finally:
            self.reset()
        return text

    def reset(self) -> None:
        had_audio = self._samples > 0
        self._session_language = None
        self.last_preview_state = None
        self._chunks = []
        self._samples = 0
        self._decoded_samples = 0
        self._segments = []
        self._new_segments = []
        self._silence.reset()
        self._speech_rms = np.empty(0, dtype=np.float64)
        self._speech_rms_chunks = 0
        self._speech_p90 = 0.0
        self._speech_p5 = 0.0  # the recording's noise floor
        self._segment_decode_failed = False
        self._span_speech_samples = 0
        self._session_had_speech = False
        self._retry_at_samples = 0
        self._last_preview_samples = 0
        self._preview_had_new_speech = False
        self._preview_interval_s = self.preview_interval_s
        self._pending_preview = None
        self._preview_agreement.reset()
        self._preview_agreement_committed = ()
        # NOTE: initial_prompt / segments_used_for_final / final_tail survive a
        # reset on purpose — the server sets the prompt per session and reads
        # the finalize flags right after finalize() has reset the audio state.

        # Stop/abort -> drained STT executor -> reset -> unused decode buffers.
        # Keep weights loaded; clearing between audio chunks would churn buffers.
        if had_audio and self._loaded:
            self._release_decode_cache()

    def _release_decode_cache(self) -> None:
        """Release unused decode scratch while retaining the loaded weights."""
        _clear_mlx_cache()


# Qwen3-ASR decodes every sample it is handed: a 2.8 s flat 0.002 RMS tail
# plus the stop-key click came back as invented trailing words ("So pretty.",
# "and.") in the field (2026-12-07). Speech is padded on both sides so soft
# onsets and word endings below the frame threshold are kept. Cohere Nano
# shares the same trim (_speech_only_audio).
_QWEN_SPEECH_PAD_SAMPLES = int(0.2 * SAMPLE_RATE)
# Cohere Nano decodes a dictation window in ~36 ms (M5 Max, Q4_K_M), so the
# HUD preview can refresh at the shared floor's 0.25 s rather than Qwen's 0.35.
_COHERE_PREVIEW_INTERVAL_S = 0.25


def _speech_bounds(audio: np.ndarray, threshold: float) -> tuple[int, int] | None:
    """Sample range from the first to the last 20 ms frame at speech level."""
    frame_count = len(audio) // _SPEECH_FRAME_SAMPLES
    if not frame_count:
        return None
    framed = np.asarray(
        audio[: frame_count * _SPEECH_FRAME_SAMPLES], dtype=np.float32
    ).reshape(frame_count, _SPEECH_FRAME_SAMPLES)
    rms = np.sqrt(np.mean(np.square(framed, dtype=np.float64), axis=1))
    active = np.flatnonzero(rms >= threshold)
    if not active.size:
        return None
    return int(active[0]) * _SPEECH_FRAME_SAMPLES, (int(active[-1]) + 1) * _SPEECH_FRAME_SAMPLES


# The fast path prefills a whole prompt in one step. Past this length a clip
# takes mlx-audio's token stream, which prefills in 2048-token steps and splits
# at 20 minutes. Live windows, file pieces and meeting chunks all stay under it.
_QWEN_FAST_MAX_AUDIO_S = 150.0
# Token budget of one decode: 32 a second of audio, at least 64, at most this.
# The fast path's 4,800 stays under the native decoder's own limit (decoder.h).
_QWEN_MAX_TOKENS = 8192


class _QwenLoop(Exception):
    """Never put transcript content in an exception message or engine.log."""

    def __init__(self, prefix: str):
        super().__init__("Qwen3-ASR repeated token cycle")
        self.prefix = prefix


def _without_overlap(head: str, tail: str) -> str:
    """`tail` without the opening words that already close `head`."""
    words = tail.split()
    ends, starts = ([word.casefold().strip(",.;:!?…、。，！？।") for word in text]
                    for text in (head.split(), words))
    for count in range(min(len(ends), len(starts)), 0, -1):
        if ends[-count:] == starts[:count]:
            return " ".join(words[count:])
    return tail


class _MetalDecodeFailed(Exception):
    """The native decoder raised. The MLX work before it had succeeded."""


class Qwen3ASRBackend(WhisperBackend):
    """Native MLX Qwen3-ASR with the shared pause/preview lifecycle.

    Only audio evidence gates decoding; Whisper-specific prompt stripping and
    text heuristics are deliberately bypassed for this model.

    load() turns on the fast path unless VELORA_QWEN3_METAL=0: an FP16 audio
    tower with packed attention, prefill on the native Metal decoder or on MLX
    (whichever is faster on this GPU; MLX keeps the hotword prompt prefix as KV
    between decodes), and greedy decoding on the native decoder. Each part falls
    back alone: the stock tower when the layers cannot be packed, a pipelined
    MLX loop when the native decoder is missing, rejects the model or fails.
    With the flag off, consume mlx-audio's stock token stream directly.
    """

    preview_interval_s = _QWEN_ASR_PREVIEW_INTERVAL_S

    def __init__(self, model_id: str, language: str = "auto") -> None:
        super().__init__(model_id, language)
        self._model: Any = None
        self.hotwords: list[str] = []
        self._fast = False
        self._encode: Any = None  # (mel, mask) -> audio features
        self._metal_decoder: qwen3_metal.MetalDecoder | None = None
        self._eos: frozenset[int] = frozenset()
        # (hotwords, prefix length, KV cache) of the prompt up to the audio.
        self._prefix: tuple[tuple[str, ...], int, list[Any]] | None = None

    def load(self) -> None:
        if fake_stt_enabled():
            return
        from mlx_audio.stt.utils import load_model
        from .models import ensure_downloaded

        # Resolve first: the loader must never choose a remote revision itself.
        self._model_path = ensure_downloaded(self.model_id)
        self._model = load_model(Path(self._model_path))
        if qwen3_metal.enabled():
            self._enable_fast_path(load_model)
        else:
            log.info("Qwen3-ASR fast path is off (%s=0)", qwen3_metal.ENV_FLAG)
        self._loaded = True

    def _enable_fast_path(self, load_model: Any) -> None:
        self._close_metal()  # a second load() replaces the first one's decoder
        self._prefix = None
        try:
            self._eos = frozenset(int(token) for token in self._model._eos_token_ids())
        except Exception:  # noqa: BLE001 — an unknown model still loads and decodes
            log.warning("Qwen3-ASR fast path unavailable; using stock decoding", exc_info=True)
            return
        try:
            encode = qwen3_metal.pack_audio_tower(self._model.audio_tower)
        except Exception:  # noqa: BLE001
            # The tower was being converted in place and may be half done.
            log.warning("Qwen3-ASR audio tower packing failed; reloading the stock tower",
                        exc_info=True)
            self._model = load_model(Path(self._model_path))
            encode = None
        if encode is None:
            log.info("Qwen3-ASR audio tower kept as loaded for %s", self.model_id)
        self._encode = encode or self._model.get_audio_features
        self._metal_decoder = self._open_metal_decoder()
        self._fast = True

    def _open_metal_decoder(self) -> qwen3_metal.MetalDecoder | None:
        problem = qwen3_metal.metal_decoder_problem(self._model_path)
        if problem is not None:
            log.info("Qwen3-ASR decodes on MLX: the native Metal decoder does not run %s (%s)",
                     self.model_id, problem)
            return None
        assets = qwen3_metal.native_assets()
        if assets is None:
            log.warning("Qwen3-ASR decodes on MLX: %s is not installed",
                        qwen3_metal.LIBRARY_NAME)
            return None
        try:
            decoder = qwen3_metal.MetalDecoder(self._model_path, self._eos, *assets)
        except Exception as exc:  # noqa: BLE001 — dlopen, shader compile, weights
            log.warning("Qwen3-ASR decodes on MLX: the native Metal decoder did not start (%s)",
                        exc)
            return None
        log.info("Qwen3-ASR decodes on the native Metal decoder (%s), prefilling on %s", assets[0],
                 "Metal" if qwen3_metal.native_prefill_is_faster() else "MLX")
        return decoder

    def set_vocabulary(self, terms: list[str]) -> None:
        self.hotwords = qwen3_metal.sanitize_hotwords(terms)
        # The server restores the previous list by assignment after a session,
        # so compare with what the kept prefix was built from: the same terms
        # next session reuse it, any other list drops it.
        if self._prefix is not None and self._prefix[0] != tuple(self.hotwords):
            self._prefix = None

    def _decode(
        self, audio: np.ndarray, *, had_speech: bool | None = None,
        ignore_stop_tail: bool = False,
    ) -> str:
        if audio is None or not len(audio):
            return ""
        audio = self._speech_only_audio(
            qwen3_metal.finite_audio(audio), had_speech=had_speech,
            ignore_stop_tail=ignore_stop_tail)
        if audio is None:
            return ""
        if self._model is None:
            raise RuntimeError("Qwen3-ASR is not loaded")
        from .models import QWEN_ASR_LANGUAGES

        hint = self.language.strip().lower()
        language = QWEN_ASR_LANGUAGES.get(hint)
        if language is None:
            language = next((name for name in QWEN_ASR_LANGUAGES.values()
                             if name.lower() == hint), None)
        if len(audio) <= 1200 * SAMPLE_RATE:
            return self._decode_window(audio, language)

        # Preserve mlx-audio's long-file seams and per-window budgets.
        from mlx_audio.stt.models.qwen3_asr.qwen3_asr import _join_chunk_texts, split_audio_into_chunks

        parts = [self._decode_window(x, language) for x, _ in split_audio_into_chunks(audio, SAMPLE_RATE)]
        return _join_chunk_texts(parts, [language] * len(parts))

    def _decode_window(self, audio: np.ndarray, language: str | None) -> str:
        try:
            return self._decode_once(audio, language)
        except _QwenLoop as loop:
            prefix = loop.prefix

        # A hard boundary can strand the decoder mid-speech. Retry each
        # half once with a fresh prompt, preserving speech after the loop.
        if len(audio) < 4 * SAMPLE_RATE:
            return prefix
        cut = quietest_cut(len(audio) // 2 + SAMPLE_RATE, lambda a, b: audio[a:b],
                           2.0, SAMPLE_RATE)
        parts, loops = [], 0
        for piece in (audio[:cut], audio[cut:]):
            try:
                parts.append(self._decode_once(piece, language))
            except _QwenLoop as loop:
                parts.append(loop.prefix)
                loops += 1
        left, right = parts
        if not left:
            # The window opens with speech (_speech_only_audio), so an empty
            # first half lost words the whole window had. That text may already
            # reach into the second half.
            left, right = prefix, _without_overlap(prefix, right)
        elif loops == 2 and right == left:  # both halves stuck in one loop
            return left
        from mlx_audio.stt.models.qwen3_asr.qwen3_asr import _join_chunk_texts

        return _join_chunk_texts([left, right], [language, language])

    def _decode_once(self, audio: np.ndarray, language: str | None) -> str:
        limit = min(_QWEN_MAX_TOKENS, max(64, len(audio) // 500))
        audio = qwen3_metal.pad_to_minimum(audio)
        if self._fast and len(audio) <= _QWEN_FAST_MAX_AUDIO_S * SAMPLE_RATE:
            return self._fast_decode(audio, language, limit)

        # generate() consumes the entire budget before returning any text.
        # Its stock iterator handles the prompt, greedy sampling and EOS.
        from mlx_audio.stt.utils import merge_hotwords

        tokens = []
        for token, _ in self._model.stream_generate(
            audio, language=language, max_tokens=limit,
            system_prompt=merge_hotwords(None, self.hotwords),
        ):
            tokens.append(int(token))
            if loop_cut(tokens) is not None:
                break
        return self._decode_text(tokens, language)

    def _decode_text(self, tokens: list[int], language: str | None) -> str:
        cut = loop_cut(tokens)
        if cut is not None:
            tokens = tokens[:cut]
        text = self._model._tokenizer.decode(tokens, skip_special_tokens=True)
        if language is None:
            _, text = self._model.extract_language(text)
        if cut is not None:
            raise _QwenLoop(text.rstrip(" ,，、�").strip())
        return text.strip()

    def _fast_decode(self, audio: np.ndarray, language: str | None, limit: int) -> str:
        try:
            try:
                return self._infer(audio, language, limit)
            except _MetalDecodeFailed as failure:
                log.warning("Qwen3-ASR native Metal decode failed (%s); this backend now "
                            "decodes on MLX", failure.__cause__)
                self._close_metal()
                self._prefix = None
                return self._infer(audio, language, limit)
        except BaseException:
            # The kept prefix KV may be partly written, or hold arrays whose
            # evaluation failed. Never trim and reuse it after a failed decode.
            self._prefix = None
            raise

    def _infer(self, audio: np.ndarray, language: str | None, limit: int) -> str:
        import mlx.core as mx

        m = self._model
        language = m._language_name(language)
        if language not in m.config.support_languages:
            language = None
        mel, mask, _ = m._preprocess_audio(audio)
        features = self._encode(mel, mask)
        decoder = self._metal_decoder
        if decoder is not None and qwen3_metal.native_prefill_is_faster():
            ids, split = self._prompt_ids(language)
            embed = m.model.embed_tokens
            head = embed(ids[:, :split])
            prompt = mx.concatenate([head, features.astype(head.dtype)[None],
                                     embed(ids[:, split + 1:-1])], axis=1)
            mx.eval(prompt)  # an MLX error here is not a native failure
            last = ids[0, -1].item()
            try:
                tokens = decoder.generate(prompt, last, limit)
            except Exception as exc:  # noqa: BLE001 — any native failure falls back
                raise _MetalDecodeFailed() from exc
            return self._decode_text(tokens, language)
        inputs, cache = self._prompt(features, language)
        # generate() prefills every position but the last, then the last alone.
        # One pass over all of them rounds differently in BF16 and flipped a
        # near-tied token in 2 of 101 test decodes; this order matches it.
        if inputs.shape[1] > 1:
            m.model(inputs_embeds=inputs[:, :-1], cache=cache)
            mx.eval([layer.state for layer in cache])
            inputs = inputs[:, -1:]
        hidden = m.model(inputs_embeds=inputs, cache=cache)[:, -1, :]
        project = m.lm_head if m.lm_head is not None else m.model.embed_tokens.as_linear
        token = mx.argmax(project(hidden), axis=-1)
        if decoder is None:
            tokens = qwen3_metal.mlx_tokens(m, token, cache, limit, self._eos)
        else:
            first = token.item()
            try:
                tokens = decoder.decode(cache, first, limit)
            except Exception as exc:  # noqa: BLE001 — any native failure falls back
                raise _MetalDecodeFailed() from exc
        return self._decode_text(tokens, language)

    def _prompt_ids(self, language: str | None) -> tuple[Any, int]:
        """Prompt token IDs with one audio placeholder, and its position."""
        from mlx_audio.stt.utils import merge_hotwords

        m = self._model
        ids = m._build_prompt(1, language, merge_hotwords(None, list(self.hotwords)))
        return ids, ids.tolist()[0].index(m.config.audio_token_id)

    def _prompt(self, features: Any, language: str | None) -> tuple[Any, list[Any]]:
        """Embeddings still to prefill, and the KV cache to prefill them into."""
        import mlx.core as mx

        m = self._model
        key = tuple(self.hotwords)
        ids, split = self._prompt_ids(language)
        embed = m.model.embed_tokens
        suffix = embed(ids[:, split + 1:])
        audio = features.astype(suffix.dtype)[None]
        if not key:
            self._prefix = None
            return (mx.concatenate([embed(ids[:, :split]), audio, suffix], axis=1),
                    m.make_cache())

        # The causal prefix ends before the first audio token. Language follows audio.
        prefix = self._prefix
        if (prefix is None or prefix[0] != key or prefix[1] != split
                or any(layer.keys is None or layer.offset < split for layer in prefix[2])):
            cache = m.make_cache()
            m.model(inputs_embeds=embed(ids[:, :split]), cache=cache)
            mx.eval([layer.state for layer in cache])
            self._prefix = prefix = key, split, cache
        cache = prefix[2]
        for layer in cache:
            layer.trim(layer.offset - split)
        return mx.concatenate([audio, suffix], axis=1), cache

    def _compact_prefix(self) -> None:
        """Cut the kept prefix KV back to the prefix itself.

        A decode leaves the cache arrays as long as its whole prompt, about
        115 KB a position; only the first `split` positions are ever reused.
        """
        if self._prefix is None:
            return
        _, split, cache = self._prefix
        try:
            import mlx.core as mx

            if all(layer.keys.shape[2] == split for layer in cache):
                return
            for layer in cache:
                # A slice shares its parent's buffer; contiguous() copies it out.
                layer.state = [mx.contiguous(array[..., :split, :])
                               for array in (layer.keys, layer.values)]
            mx.eval([layer.state for layer in cache])
        except Exception:  # noqa: BLE001 — memory hygiene must never fail a session
            log.debug("Qwen3-ASR prefix compaction failed", exc_info=True)
            self._prefix = None

    def _release_decode_cache(self) -> None:
        self._compact_prefix()
        super()._release_decode_cache()

    def _close_metal(self) -> None:
        decoder, self._metal_decoder = self._metal_decoder, None
        if decoder is not None:
            decoder.close()

    def _strip_final_prompt_echo(self, text: str) -> str:
        return text.strip()

    def close(self) -> None:
        self.reset()
        self._close_metal()
        self._prefix = None
        self._encode = None
        self._fast = False
        self._model = None
        self._loaded = False
        self._release_decode_cache()


_transcribe_cpp_logs_routed = False


def _route_transcribe_cpp_logs() -> None:
    """Send transcribe.cpp's native log through `logging`, chatter at DEBUG.

    0.6.0 prints scheduler lines to stderr on every decode, and the app
    captures engine stderr into engine.log: several lines a second at a
    0.25 s preview cadence. Installed once, before the first model load.
    """
    global _transcribe_cpp_logs_routed
    if _transcribe_cpp_logs_routed:
        return
    import transcribe_cpp

    set_log_callback = getattr(transcribe_cpp, "set_log_callback", None)
    if set_log_callback is None:
        return
    native_log = logging.getLogger("velora.transcribe_cpp")
    levels = {2: logging.WARNING, 3: logging.ERROR}  # 1 info, 4 debug
    set_log_callback(lambda level, message: native_log.log(
        levels.get(level, logging.DEBUG), "%s", message.rstrip()))
    _transcribe_cpp_logs_routed = True


class TranscribeCppWhisperBackend(WhisperBackend):
    """Whisper Q8 through transcribe.cpp, retaining Velora's session logic."""

    fallback_model_id = "mlx-community/whisper-large-v3-turbo"

    def _release_decode_cache(self) -> None:
        """Native decode owns no MLX buffers; close() releases its handles."""

    def __init__(self, model_id: str, language: str = "auto") -> None:
        super().__init__(model_id, language)
        self._native_model: Any = None
        self._native_session: Any = None

    def load(self) -> None:
        from transcribe_cpp import Model

        from .models import ensure_downloaded

        self._model_path = ensure_downloaded(self.model_id)
        _route_transcribe_cpp_logs()
        t0 = time.perf_counter()
        self._native_model = Model(self._model_path)
        self._native_session = self._native_model.session()
        self._loaded = True
        log.info(
            "transcribe.cpp whisper weights loaded %s in %.2fs",
            self.model_id,
            time.perf_counter() - t0,
        )

    def close(self) -> None:
        """Release native handles explicitly on their owning STT thread."""
        session, self._native_session = self._native_session, None
        model, self._native_model = self._native_model, None
        self._loaded = False
        try:
            if session is not None:
                session.close()
        finally:
            if model is not None:
                model.close()

    def _transcribe(
        self,
        audio: np.ndarray,
        initial_prompt: str | None,
        *,
        temperature: float | None = None,
    ) -> dict[str, Any]:
        from transcribe_cpp import WhisperRunOptions

        if self._native_session is None:
            raise RuntimeError("transcribe.cpp backend is not loaded")
        options: dict[str, Any] = {
            "initial_prompt": initial_prompt,
            "condition_on_prev_tokens": False,
        }
        if temperature is not None:
            options["temperature"] = temperature
            # Shared prompt recovery requests deterministic temperature zero.
            # transcribe.cpp otherwise keeps its default +0.2 fallback ladder.
            options["temperature_inc"] = 0.0
        # English-only ggml weights have no other language to detect; asking
        # for auto/hi/… would make whisper.cpp log a warning per window and
        # some builds mis-decode. "en" is the only language the model has.
        language = whisper_language(self.language)
        from .models import is_english_only_whisper_cpp
        if is_english_only_whisper_cpp(str(self._model_path)):
            language = "en"
        result = self._native_session.run(
            np.ascontiguousarray(audio, dtype=np.float32),
            language=language,
            timestamps="segment",
            family=WhisperRunOptions(**options),
        )
        # transcribe.cpp applies Whisper's compression/logprob/no-speech
        # thresholds internally. Its stable Python Result exposes accepted
        # segment text but not per-window trace values, so retain Velora's
        # text-level junk/echo/repetition guards over that accepted surface.
        return {
            "text": result.text,
            "segments": [
                {
                    "text": segment.text,
                    # Match mlx-whisper's public compression metric so the
                    # existing >2.4 hallucination guard stays engine-neutral.
                    "compression_ratio": _text_compression_ratio(segment.text),
                }
                for segment in result.segments
            ],
        }


class TranscribeCppCohereBackend(WhisperBackend):
    """Cohere Transcribe 2 Nano through transcribe.cpp (Metal, else CPU).

    Like Qwen3-ASR, only audio evidence gates decoding: the shared speech
    trim drops room tone and the stop-key click, and Whisper's prompt-echo
    and segment-quality heuristics are bypassed. `clean` style removes
    fillers and false starts in the model itself. Cohere has no context
    prompt or vocabulary, so this backend deliberately has no
    set_vocabulary(); load failures surface instead of switching to a
    1.6 GB Whisper download.
    """

    preview_interval_s = _COHERE_PREVIEW_INTERVAL_S

    def __init__(self, model_id: str, language: str = "auto") -> None:
        super().__init__(model_id, language)
        self._native_model: Any = None
        self._native_session: Any = None

    def load(self) -> None:
        from transcribe_cpp import Model

        from .models import ensure_downloaded

        self._model_path = ensure_downloaded(self.model_id)
        _route_transcribe_cpp_logs()
        t0 = time.perf_counter()
        self._native_model = Model(self._model_path)
        self._native_session = self._native_model.session()
        self._loaded = True
        log.info("transcribe.cpp cohere weights loaded %s in %.2fs",
                 self.model_id, time.perf_counter() - t0)

    def close(self) -> None:
        """Release native handles explicitly on their owning STT thread."""
        session, self._native_session = self._native_session, None
        model, self._native_model = self._native_model, None
        self._loaded = False
        try:
            if session is not None:
                session.close()
        finally:
            if model is not None:
                model.close()

    def _release_decode_cache(self) -> None:
        """Native decode owns no MLX buffers; close() releases its handles."""

    def _language_hint(self) -> str | None:
        from .models import COHERE_NANO_LANGUAGES

        hint = (whisper_language(self.language) or "").lower()
        # Unsupported hints (hi, ru, ...) fall back to auto-LID: the chat
        # template rejects them outright.
        return hint if hint in COHERE_NANO_LANGUAGES else None

    def _decode(
        self, audio: np.ndarray, *, had_speech: bool | None = None,
        ignore_stop_tail: bool = False,
    ) -> str:
        audio = self._speech_only_audio(
            audio, had_speech=had_speech, ignore_stop_tail=ignore_stop_tail)
        if audio is None:
            return ""
        if self._native_session is None:
            raise RuntimeError("Cohere Transcribe is not loaded")
        result = self._native_session.run(
            np.ascontiguousarray(audio, dtype=np.float32),
            language=self._language_hint(), transcript_style="clean",
        )
        return (result.text or "").strip()

    def _strip_final_prompt_echo(self, text: str) -> str:
        return text.strip()


class TinyASRBackend(WhisperBackend):
    """One TinyASR language pack. The catalog entry fixes the language, so the
    dictation language setting is ignored. Like Cohere it takes no hotwords
    (no set_vocabulary) and surfaces load failures."""

    preview_interval_s = _QWEN_ASR_PREVIEW_INTERVAL_S

    def __init__(self, model_id: str, language: str = "auto") -> None:
        from .models import TINYASR_PACKS

        super().__init__(model_id, language)
        # Read now: the server swaps model_id for a file path around load().
        self._pack_language = TINYASR_PACKS[model_id].language
        self._native: Any = None

    def load(self) -> None:
        from .models import ensure_downloaded
        from .tinyasr import TinyASR

        self._model_path = ensure_downloaded(self.model_id)
        t0 = time.perf_counter()
        self._native = TinyASR(self._model_path, self._pack_language)
        self._loaded = True
        log.info("tinyasr loaded %s in %.2fs", self.model_id, time.perf_counter() - t0)

    def close(self) -> None:
        native, self._native = self._native, None
        self._loaded = False
        if native is not None:
            native.close()

    def _release_decode_cache(self) -> None:
        """The decode owns no MLX buffers."""

    def _decode(
        self, audio: np.ndarray, *, had_speech: bool | None = None,
        ignore_stop_tail: bool = False,
    ) -> str:
        audio = self._speech_only_audio(
            audio, had_speech=had_speech, ignore_stop_tail=ignore_stop_tail)
        if audio is None:
            return ""
        if self._native is None:
            raise RuntimeError("TinyASR is not loaded")
        return self._native.transcribe(audio)

    def _strip_final_prompt_echo(self, text: str) -> str:
        return text.strip()


class FakeBackend:
    """Deterministic backend for tests — no models, no downloads.

    Selected when VELORA_FAKE_STT=1. Transcript comes from VELORA_FAKE_STT_TEXT
    (default below); finalize also reports the number of samples received so
    integration tests can assert audio actually flowed.

    Segmenting mode: VELORA_FAKE_STT_SEGMENTS="seg one|seg two" makes the
    backend emit one raw segment per SEGMENT_SAMPLES of audio (mimicking the
    whisper in-session segment pipeline), with finalize returning the stitched
    join plus VELORA_FAKE_STT_TEXT as the tail when set. Default behavior
    (env var unset) is exactly the historical one.
    """

    DEFAULT_TEXT = "hello world this is a fake transcript"
    SEGMENT_SAMPLES = 3200  # one fake segment per 0.2s of audio

    def __init__(self, model_id: str = "fake", language: str = "auto") -> None:
        self.model_id = model_id
        self.language = language
        self.samples = 0
        self.sessions = 0
        self.initial_prompt: str | None = None
        self.segments_used_for_final = False
        self.final_tail = ""
        self._pending_segments: list[str] = []
        self._emitted_segments: list[str] = []
        self._new_segments: list[str] = []
        self._samples_since_segment = 0

    def load(self) -> None:
        pass

    def start_session(self) -> None:
        self.samples = 0
        self.sessions += 1
        spec = os.environ.get("VELORA_FAKE_STT_SEGMENTS", "")
        self._pending_segments = [s.strip() for s in spec.split("|") if s.strip()]
        self._emitted_segments = []
        self._new_segments = []
        self._samples_since_segment = 0
        self.segments_used_for_final = False
        self.final_tail = ""

    def feed_chunk(self, chunk: np.ndarray) -> str | None:
        self.samples += len(chunk)
        if not (self._pending_segments or self._emitted_segments):
            return f"partial after {self.samples} samples"
        # Segment mode: like whisper, partials only appear when a segment closes.
        self._samples_since_segment += len(chunk)
        if self._samples_since_segment < self.SEGMENT_SAMPLES or not self._pending_segments:
            return None
        self._samples_since_segment = 0
        seg = self._pending_segments.pop(0)
        self._emitted_segments.append(seg)
        self._new_segments.append(seg)
        return " ".join(self._emitted_segments)

    def decoded_samples(self) -> int:
        return self.samples - self._samples_since_segment

    def pending_decode_samples(self) -> int:
        return self._samples_since_segment

    def finalize_decode_samples(self) -> int:
        return self.samples

    def take_new_segments(self) -> list[str]:
        out = self._new_segments
        self._new_segments = []
        return out

    def finalize(self) -> str:
        if self._emitted_segments:
            tail = os.environ.get("VELORA_FAKE_STT_TEXT", "")
            parts = self._emitted_segments + ([tail] if tail else [])
            text = " ".join(parts)
            self.reset()
            self.segments_used_for_final = True
            self.final_tail = tail
            return text
        text = os.environ.get("VELORA_FAKE_STT_TEXT", self.DEFAULT_TEXT)
        self.reset()
        return text

    def reset(self) -> None:
        self.samples = 0
        self._pending_segments = []
        self._emitted_segments = []
        self._new_segments = []
        self._samples_since_segment = 0


def fake_stt_enabled() -> bool:
    return os.environ.get("VELORA_FAKE_STT", "") == "1"


def create_backend(model_id: str, language: str = "auto") -> STTBackend:
    """Backend selection from config (and VELORA_FAKE_STT for tests).

    Qwen3-ASR, Cohere and Whisper honor `language` ("auto" → autodetect).
    """
    if fake_stt_enabled():
        return FakeBackend(model_id, language)
    from .models import lookup

    info = lookup(model_id)
    if info is not None and info.backend == "qwen3_asr":
        return Qwen3ASRBackend(model_id, language)
    if info is not None and info.backend == "transcribe-cpp":
        return TranscribeCppWhisperBackend(model_id, language)
    if info is not None and info.backend == "transcribe-cpp-cohere":
        return TranscribeCppCohereBackend(model_id, language)
    if info is not None and info.backend == "tinyasr":
        return TinyASRBackend(model_id, language)
    path = Path(model_id).expanduser()
    if path.is_file() and path.suffix.lower() in (".bin", ".gguf"):
        with path.open("rb") as handle:
            magic = handle.read(4)
        if magic not in (b"lmgg", b"GGUF"):
            raise ValueError("Choose whisper.cpp ggml .bin or GGUF weights, not .pt or MLX files")
        return TranscribeCppWhisperBackend(model_id, language)
    if "whisper" in model_id.lower():
        return WhisperBackend(model_id, language)
    return ParakeetBackend(model_id)


def transcribe_clip(backend: STTBackend, pcm: np.ndarray, chunk_samples: int = SAMPLE_RATE) -> str:
    """Batch-transcribe a whole PCM clip through any backend (used by reprocess).

    Drives the same start/feed/finalize path a live session uses, so streaming
    (parakeet) and batch (whisper) backends both work. Runs on the caller's
    thread — MLX is thread-affine, so call this on the STT executor.
    In-session segmenting is disabled for the duration: it exists for LIVE
    latency; a reprocessed clip should stay one whole-clip decode.
    """
    segmenting = getattr(backend, "segmenting_enabled", None)
    windowed = getattr(backend, "windowed_finalize", None)
    if segmenting is not None:
        backend.segmenting_enabled = False  # type: ignore[attr-defined]
    if windowed is not None:
        backend.windowed_finalize = False  # type: ignore[attr-defined]
    try:
        backend.start_session()
        for i in range(0, len(pcm), chunk_samples):
            backend.feed_chunk(pcm[i : i + chunk_samples])
        return backend.finalize()
    finally:
        if segmenting is not None:
            backend.segmenting_enabled = segmenting  # type: ignore[attr-defined]
        if windowed is not None:
            backend.windowed_finalize = windowed  # type: ignore[attr-defined]


def pcm_from_payload(payload: bytes) -> np.ndarray:
    """Decode an AUDIO frame payload: 16kHz mono Float32 LE."""
    if len(payload) % 4 != 0:
        raise ValueError(f"audio payload length {len(payload)} not a multiple of 4")
    arr = np.frombuffer(payload, dtype="<f4").astype(np.float32, copy=False)
    if arr.size and not math.isfinite(float(np.max(np.abs(arr)))):
        arr = np.nan_to_num(arr)
    return arr
