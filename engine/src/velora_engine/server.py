"""velora-engine: asyncio unix-socket server (single client).

Lifecycle:
- Control commands stay available before speech loads. Authoritative download
  snapshots precede `ready`; writing acquisition is independent of dictation.
- start → audio frames stream into the STT backend during recording →
  stop → finalize transcript → formatting pipeline → `transcript` then `final`.
- cancel discards. Malformed frames/commands produce an `error` event, never a
  crash.
- Exits on SIGTERM, or when the client has disconnected AND the parent pid
  (--parent-pid) is gone.
"""

from __future__ import annotations

import argparse
import asyncio
from bisect import bisect_right
import contextlib
import copy
import ctypes
import json
import logging
import os
import re
import signal
import sys
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from enum import Enum
from pathlib import Path
from typing import Any, Callable, TypeVar

import numpy as np

from . import (
    __version__, action_brain, action_skills, actions,
    batch_priority, diarization, editing, formatting, models, protocol,
    text_formatting,
)
from .audio_store import ActiveAudioSpool, AudioStore
from .cleanup import (
    BASE_WORDS,
    CleanupResult,
    MS_PER_WORD,
    TIMEOUT_CEILING_MS,
    TIMEOUT_MS,
    HARD_TIMEOUT_GRACE_S,
    QUEUE_TIMEOUT_S,
    _RETRACTION_RE,
    adaptive_timeout_ms,
    check_divergence,
)
from .cleanup_process import CleanupProcess, respawn_backoff_s
from .native_cleanup import NativeCleanupRouter
from .native_contract import build_native_context
from .native_runtime import discover_package
from .downloads import DownloadCoordinator, DownloadError, DownloadResult
from .config import Config, MAX_MODE_NAME_CHARS, VALID_BACKENDS, velora_home
from .remote_cleanup import BENCHMARK_SAMPLE, RemoteCleanup, remote_timeout_s
from .formatting import STATIC_SYSTEM_PROMPT
from .media import (
    MEETING_FAILURE_SUFFIX, MEETING_SLICE_S, MeetingAudio, MeetingTrackTooShort,
    TransientMediaError, batch_ranges, load_media, load_meeting_media,
    plan_meeting_slices, split_for_batch,
    sweep_meeting_failures, sweep_meeting_temp,
)
from .meeting_notes import (
    MAX_NOTE_ITEMS,
    REMOTE_AUDIO_SILENT_NOTE,
    chunk_transcript,
    compose_condensed_transcript,
    group_notes_for_reduce,
    merge_notes,
    parse_notes_json,
    split_head_middle_tail,
    with_omission_note,
)
from .meeting_intelligence import chapters_in_chunk, prepare_passages, validate_chapters
from .stt import (
    SAMPLE_RATE,
    STTBackend,
    WINDOWED_FINALIZE_S,
    build_glossary_prompt,
    create_backend,
    fake_stt_enabled,
    pcm_from_payload,
    speech_window_fraction,
    transcribe_clip,
)
from .vocab_miner import VocabMiner

T = TypeVar("T")

log = logging.getLogger("velora.server")


class _ActionModelUnavailable(Exception):
    """A chained Action model call failed before returning a verdict."""


class _ActionContextTooLarge(Exception):
    """The bounded screen still exceeds Action Mode's local prefill ceiling."""


# Controller results refused before any worker ran them: the model was
# loading, being replaced, unhealthy, or the queue wait ran out, or the
# worker's pipe was already gone (CleanupProcess raises before writing).
# Such a call warmed no prefix and rejected no reply.
_NOT_RUN_REASONS = frozenset((
    "llm_recovering", "llm_not_loaded", "llm_unhealthy", "timeout_queue",
    "error:cleanup worker is not connected"))






class SpoolDisposition(Enum):
    preserve = "preserve"
    discard = "discard"


class _ModelJobOrigin(Enum):
    # Startup may yield to a user pick; selection/recovery must adopt their
    # candidate even when an older working cleanup model remains installed.
    startup = "startup"
    selection = "selection"
    recovery = "recovery"


@dataclass
class _ModelReplies:
    # A generation owns one terminal outcome and cursor, independent of the
    # caller's cancellation: outcome -> cursor -> captured-connection drain.
    requests: list[str | None]
    client_generation: int
    writer: asyncio.StreamWriter | None
    event: dict[str, Any] | None = None
    next_request: int = 0
    drain: asyncio.Task[None] | None = None


class _ModelSuperseded(Exception):
    """A newer selection owns adoption, not a transfer or backend failure."""


class _InputStage(Enum):
    raw = "raw"
    gated = "gated"


class _NotesFailure(Enum):
    """Why one meeting-notes generation call produced no notes."""

    # This section hit its own deadline: a smaller retry of it can still
    # succeed, and the timeout counts toward the failure streak.
    section_timeout = "section_timeout"
    # This section hit its output limit or returned malformed JSON: a
    # smaller retry of it can still succeed, and it cost no timeout.
    section_retryable = "section_retryable"
    # This section failed for a reason a retry will not change.
    section = "section"
    # The notes model itself is gone (absent, not loaded, unhealthy,
    # recovering): every later section would fail the same way.
    model = "model"


def _memory_pressure_level() -> int:
    """Return Darwin's current memory-pressure flag, or normal/unknown as 0.

    The kernel uses the dispatch memory-pressure flag values: normal=1,
    warning=2, critical=4. Failure is intentionally fail-open for latency: a
    missing signal keeps the warm model rather than unloading on a guess.
    """
    if sys.platform != "darwin":
        return 0
    try:
        value = ctypes.c_int(0)
        size = ctypes.c_size_t(ctypes.sizeof(value))
        libc = ctypes.CDLL(None, use_errno=True)
        sysctlbyname = libc.sysctlbyname
        sysctlbyname.argtypes = [
            ctypes.c_char_p, ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t,
        ]
        sysctlbyname.restype = ctypes.c_int
        if sysctlbyname(
            b"kern.memorystatus_vm_pressure_level",
            ctypes.byref(value), ctypes.byref(size), None, 0,
        ) != 0:
            return 0
        return int(value.value)
    except (AttributeError, OSError, TypeError, ValueError):
        return 0


CLEANUP_RESTART_EXIT_CODE = os.EX_TEMPFAIL
CLEANUP_RESTART_GRACE_S = 0.1
CLEANUP_RESTART_ARCHIVE_GRACE_S = 1.0
# A retry of a failed startup cleanup load waits for the dictation in flight
# to finish, checking this often (see _retry_cleanup_load).
CLEANUP_RETRY_IDLE_POLL_S = 0.25
# A retry load in flight checks this often whether foreground work has
# started, and abandons the load when it has.
CLEANUP_RETRY_INTERRUPT_POLL_S = 0.02
# A retry attempt starts only after the engine has stayed idle this long, so
# a burst of dictations with gaps shorter than a load (3-7 s) does not spawn
# a worker in every gap only for the next dictation to kill it.
CLEANUP_RETRY_IDLE_S = 2.0
# set_model's reply once shutdown has begun: it loads no model then.
SET_MODEL_SHUTTING_DOWN = "set_model: engine is shutting down"

PARENT_POLL_S = 2.0
_DOWNLOAD_POLL_S = 0.1
# Byte-only download progress publishes at most this often. The worker
# reports every network read (~2,500/s on a fast link); state changes still
# publish at once.
_DOWNLOAD_PROGRESS_S = 0.25
_STT_LOAD_S = 60.0
_MODEL_LOAD_RETRIES = 3

# Full CPU diarization costs roughly two seconds per audio-minute, while the
# measured Whisper path costs about 3.5 seconds per minute. It can repay that
# pass only below ~43% active windows. Long meetings skip it regardless: the
# silence fast-path already avoids empty Whisper chunks, while serial CPU
# planning delays the first transcript segment by minutes. Both fallbacks keep
# the same honest "Them" label.
_DIARIZATION_DENSE_ACTIVITY_FRACTION = 0.43
_DIARIZATION_MAX_TRACK_S = 30 * 60

# Admission stops at max_recording_s, so queued Float32 PCM is duration-bounded
# without blocking the socket reader behind STT. At 60 min it is 230.4 MB.
# The app's shipped short-dictation watchdog is 20s. A backend step taking
# four times its audio span has stopped making useful real-time progress.
STALL_FLOOR_S = 20.0
_STALL_REALTIME_MARGIN = 4.0
STALL_MARGIN_S = 5.0
CLEANUP_RESPONSE_GRACE_S = 0.2

# Streaming-cleanup finalize: chunk cleanups run DURING recording and are
# nearly always done at stop; this bound only catches a wedged task (each has
# its own internal timeouts) before we give up and fall back to the whole-text
# pipeline.
# Streaming cleanup happens while the user speaks. Stop should wait only for a
# nearly-finished chunk; otherwise cancel it and use the whole-text path. A
# long wait here is pure post-hotkey latency and previously reached 15 seconds.
STREAM_GATHER_TIMEOUT_S = 1.5
# The whole-text cleanup waits this long for the stop-time warm-up, then
# cancels it. Measured warm-ups (one idle-cold forward plus a ~600-token prompt
# extension) finish within ~1.9 s of stop, and STT finalize covers part of that.
# A longer wait would only hold the final behind a wedged worker.
CLEANUP_WARMUP_WAIT_S = 2.0
# A cancelled warm-up stops between prefill steps within ~50 ms. The finalize,
# the next start and shutdown wait this long for one to free the worker; one
# still running is wedged, and a queue timeout or its own watchdog retires it.
CLEANUP_WARMUP_SETTLE_S = 1.0
# finalize_cancel is a threading.Event, so waits that end on it poll it.
FINALIZE_CANCEL_POLL_S = 0.01
# A start waits this long for a cancelled finalize to unwind before refusing
# it as busy. Its waits return within one poll; STT finalize cannot be cut.
FINALIZE_CANCEL_UNWIND_S = 1.0
# Transliteration rewrites every word, so it gets more than cleanup's budget.
ROMANIZE_TIMEOUT_MS = 4000
# Cleanup replacement stays deferred for the complete foreground session.
# Failed-worker formatting uses the lossless deterministic fallback; recovery
# resumes only after the user-facing final event has been sent.

# Idle gap before (and between) vocab-mining steps — mining must only ever use
# compute nobody is waiting on, and yields the moment a session starts.
MINE_IDLE_S = 20.0
# STT bias also takes a short window subject ("Q3 plan"); the shared sanitizer
# still bounds it and rejects instruction-shaped values.
_STT_CONTEXT_TYPES = formatting._CONTEXT_TYPES | {"subject"}
_MEMORY_PRESSURE_WARNING = 2
MINE_STARTUP_DELAY_S = 60.0

# Resume cursors are indexes into this exact cached plan. Bump whenever plan
# semantics change so an upgraded app restarts the track instead of mixing old
# fragmented labels with the corrected plan.
MEETING_PLAN_VERSION = 3
_MEETING_PLANS_PATH = Path("cache") / "meeting-plans"
# A track whose loudest sample stays within one 16-bit step is digital
# silence: the device delivered zeros (lid-closed built-in mic, a muted
# interface). A quiet room still has a noise floor well above this. The
# app's silent-mic alert uses the same line (MeetingPCMLevel.isSilent).
MEETING_SILENT_TRACK_MAX_PEAK = 1.0 / 32768.0
# The failure code for a track file that can never be transcribed (the
# loader rejected its format or decode). The app skips only such a track;
# any other failure is transient and retries the whole job.
MEETING_UNSUPPORTED_AUDIO = "unsupported_audio"
# The failure code for a track file that could not be read this time
# (converter timeout, full disk, file still changing). The app retries it
# like "busy" and never skips the track.
MEETING_AUDIO_LOAD_FAILED = "audio_load_failed"
# The failure code for a valid track shorter than MEETING_MIN_TRACK_S: it
# holds no speech, so the app records its own "too short" issue.
MEETING_TRACK_TOO_SHORT = "too_short"
MEETING_MIN_TRACK_S = 0.2

# Meeting notes are a bounded transformation, but they are materially larger
# than dictation cleanup. Keep each map context small enough that Qwen3.5-4B
# cannot grow a multi-GB working cache from one long transcript slice. Partial
# notes need less output than the final reducer; separate ceilings prevent a
# verbose map from consuming the whole hard deadline.
MEETING_NOTES_TIMEOUT_MS = 20_000
MEETING_NOTES_CHUNK_CHARS = 4_000
MEETING_NOTES_RETRY_CHUNK_CHARS = 2_000
# Ceilings, not targets: generation stops at EOS. Rich sections and a 20-item
# reducer must close their JSON instead of being cut off mid-object.
MEETING_NOTES_MAP_MAX_TOKENS = 768
MEETING_NOTES_REDUCE_MAX_TOKENS = 2048
# A meeting whose transcript fits this many UTF-8 bytes (~14K tokens of
# English; bytes, not characters, so CJK and Devanagari stay inside the same
# token budget) is noted in one call that reads it whole. Measured on a 60-min
# meeting with Qwen3.5-4B: 13.0 s instead of 63.8 s for map/reduce, 8/8
# decisions instead of 3/8. Any failure of that call falls back to the
# chunked path below, so reliability is never lower than map/reduce alone.
MEETING_NOTES_SINGLE_PASS_MAX_BYTES = 56_000
# The single call reads up to ~14K prompt tokens before it writes anything.
# Prefill and decode on a slower Mac need more than one section's deadline;
# dictation still preempts it between prefill batches and tokens.
MEETING_NOTES_SINGLE_PASS_TIMEOUT_MS = 60_000
# Legacy transcripts without passages past this size have their middle
# condensed before the map stage; head and tail stay verbatim.
MEETING_NOTES_CONDENSE_ABOVE_CHARS = 5 * MEETING_NOTES_CHUNK_CHARS
# One middle digest is a short paragraph, not notes.
MEETING_NOTES_CONDENSE_MAX_TOKENS = 512
# Consecutive middle sections that fail to condense before the rest are
# omitted outright. Each attempt can cost a full timeout, and a model that
# just timed out twice will not recover on the 40th section of a 2h meeting.
MEETING_NOTES_MAX_CONDENSE_FAILURES = 2
# A section whose first attempt times out costs that timeout plus its split
# retry. After this many sections in a row time out on their first attempt,
# each later section gets one attempt and no split retry, so a slow model
# cannot hold the notes queue for minutes per section. An output-limit,
# malformed or content failure costs no timeout and leaves the count alone.
MEETING_NOTES_MAX_CONSECUTIVE_FAILURES = 3
# Cleanup reasons that mean the notes model itself is gone, not that one
# section failed: every later section would fail the same way.
MEETING_NOTES_MODEL_GONE_REASONS = frozenset({
    "llm_not_loaded", "llm_unhealthy", "llm_recovering",
})
# Cleanup reasons one section can hit on its own (deadline, output length);
# a smaller retry of that section can still succeed. Only the deadlines
# count toward MEETING_NOTES_MAX_CONSECUTIVE_FAILURES.
MEETING_NOTES_SECTION_TIMEOUT_REASONS = frozenset({
    "timeout", "timeout_hard", "timeout_queue",
})
MEETING_NOTES_SECTION_RETRY_REASONS = MEETING_NOTES_SECTION_TIMEOUT_REASONS | {"length"}
# The server advertises STT readiness before the cleanup worker finishes its
# background warm-up. Relaunch recovery can therefore submit durable notes a
# few seconds before Qwen is usable. Wait only for an existing, healthy worker;
# an absent or unhealthy model still fails honestly instead of hanging.
MEETING_NOTES_MODEL_READY_WAIT_S = 15.0

# Bound request metadata while duplicate selections share one adoption job.
_MODEL_REQUESTS_MAX = 64
_MODEL_REQUEST_ID_MAX = 128
# Terminal replies get one fixed transport budget, including shutdown drains.
_MODEL_REPLY_DRAIN_S = 2.0

# CleanupProcess replaces a wedged model child asynchronously. Action Mode is
# already inside a 150-second app-side turn backstop, so wait for that bounded
# replacement once instead of burning repair/rejection budgets against the
# brief `loaded = false` interval. The observed replacement takes ~6 seconds.
ACTION_MODEL_RECOVERY_WAIT_S = 12.0
# A replacement delayed by a crash-loop backoff or a retired worker's exit is
# due by the proxy's recovery deadline, so Action Mode waits until then. One
# due later than this fails the turn now instead of at the app's 150-second
# backstop. It covers the longest retired-worker wait plus a load (60 + 20 s).
ACTION_MODEL_RECOVERY_WAIT_MAX_S = 90.0
# Avoid unload/reload churn when the user chains actions. Under pressure the
# weight-owning writing-model child is reaped only after the whole engine has
# remained idle for this grace period.
ACTION_HIBERNATE_IDLE_S = 8.0

# The shipped streaming prompt keeps its 15-word tail. New whole-text pieces
# receive two base-budget spans for list, tone, and correction context.
CHUNK_CONTEXT_WORDS = 15
PIECE_CONTEXT_WORDS = BASE_WORDS * 2
# A retraction marker within a segment's first few words refers back across
# the segment boundary — merge with the previous segment and re-clean.
RETRACTION_HEAD_WORDS = 4
# These failures can come from copying the preceding context rather than the
# new transcript. One retry without context can still clean this exact piece.
SEAM_RETRY_REASONS = frozenset({"length", "context_limit"})
# Keep half the ceiling's extra-word budget in reserve. A cached 100-word
# generation measured 3.2–5.4 s here; shorter pieces leave room for slower
# modes and prompt extensions while the 6 s ceiling still guards ONE call.
CLEANUP_PIECE_BUDGET_FRACTION = 0.5
CLEANUP_PIECE_WORDS = BASE_WORDS + int(
    (TIMEOUT_CEILING_MS - TIMEOUT_MS) / MS_PER_WORD
    * CLEANUP_PIECE_BUDGET_FRACTION
)
CLEANUP_SENTENCE_MIN_UNITS = CLEANUP_PIECE_WORDS // 2
CLEANUP_PIECE_RESERVE_MS = int(
    (TIMEOUT_CEILING_MS - TIMEOUT_MS) * (1 - CLEANUP_PIECE_BUDGET_FRACTION)
)
CLEANUP_SINGLE_CALL_UNITS = BASE_WORDS + (
    TIMEOUT_CEILING_MS - TIMEOUT_MS
) // MS_PER_WORD
NATIVE_SINGLE_CALL_CHARS = CLEANUP_PIECE_WORDS * 2
SEAM_LOOKBACK_CHARS = 32
SEAM_LOOKAHEAD_CHARS = 64
PIECE_RECOVERY_POLL_S = 0.25
PIECE_RECOVERY_WAIT_MAX_S = ACTION_MODEL_RECOVERY_WAIT_MAX_S
_SCRIPT_CHAR_RE = re.compile(
    r"[\u0e00-\u0eff\u0f00-\u0fff\u1000-\u109f\u1780-\u17ff"
    r"\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af]"
)
_UNBREAKABLE_RE = re.compile(
    r"^(?:[\w+.-]+@[\w.-]+|[a-z]+://\S+|[/~]\S+|[A-Za-z]:[/\\]\S+)$",
    re.IGNORECASE,
)
_LIST_ITEM_START_RE = re.compile(r"^(?:\d+[.)]|[-*])\s+")
_NUMBERED_ITEM_RE = re.compile(r"(?m)^\s*(\d+)[.)]\s+")


@dataclass
class _ChunkResult:
    """Cleaned text for one raw segment (ms = LLM time, 0 for deterministic;
    applied = the LLM actually cleaned it, False for deterministic fallback)."""

    text: str
    ms: int
    applied: bool = False
    partial: bool = False


@dataclass
class _CleanupContext:
    """The same sticky prompt fields used by live streaming chunks."""

    stream_prompt: str
    stream_allowed_terms: list[str]
    stream_prefix_candidates: list[tuple[str, str]]
    # The take's student controls; each piece sends its own transcript.
    native_context: dict[str, Any] | None = None
    # A mode that may reword (formal tone, examples) skips the copy guard.
    stream_rewrite: bool = False
    stream_examples: tuple[tuple[str, str], ...] = ()
    stream_replacements: dict[str, str] | None = None


def _cleanup_units(raw: str) -> int:
    """Count every character in native-script tokens, other tokens as words."""
    return sum(
        len(token) if _SCRIPT_CHAR_RE.search(token) else 1
        for token in raw.split()
    )


def _split_cleanup_pieces(raw: str) -> list[str]:
    """Bound model work while retaining every source character and token."""
    spans: list[tuple[int, int, int]] = []
    for match in re.finditer(r"\S+", raw):
        token = match.group()
        if not _SCRIPT_CHAR_RE.search(token) or _UNBREAKABLE_RE.search(token):
            spans.append((
                match.start(), match.end(),
                len(token) if _SCRIPT_CHAR_RE.search(token) else 1,
            ))
            continue
        start = match.start()
        for offset, char in enumerate(token):
            end = match.start() + offset + 1
            spans.append((start, end, 1))
            start = end

    if not spans:
        return []
    pieces: list[str] = []
    start_index = 0
    while start_index < len(spans):
        end_index = start_index
        units = 0
        while end_index < len(spans) \
                and units + spans[end_index][2] <= CLEANUP_PIECE_WORDS:
            units += spans[end_index][2]
            end_index += 1
        if end_index == start_index:
            end_index += 1  # one protected URL/path/email cannot be split
        if end_index < len(spans):
            # Prefer a sentence ending in the latter half of this budget.
            # The remaining text is packed afresh, so no piece grows past it.
            for candidate in range(end_index - 1,
                                   start_index + CLEANUP_SENTENCE_MIN_UNITS - 2, -1):
                if raw[spans[candidate][0]:spans[candidate][1]].endswith(
                    (".", "?", "!", "。", "？", "！")
                ):
                    end_index = candidate + 1
                    break
            # Put a correction and its preceding sentence in the next call.
            # Moving a seam never enlarges either call beyond the budget.
            seam = spans[end_index - 1][1]
            nearby = [match for match in _RETRACTION_RE.finditer(raw)
                      if seam - SEAM_LOOKBACK_CHARS <= match.start()
                      <= seam + SEAM_LOOKAHEAD_CHARS]
            for marker in reversed(nearby):
                prior_sentence = max(
                    raw.rfind(".", spans[start_index][0], marker.start()),
                    raw.rfind("?", spans[start_index][0], marker.start()),
                    raw.rfind("!", spans[start_index][0], marker.start()),
                )
                sentence_start = prior_sentence + 1 if prior_sentence >= 0 else marker.start()
                if not raw[sentence_start:marker.start()].strip() and prior_sentence >= 0:
                    # A sentence-initial correction retracts the sentence
                    # before the marker, not the empty prefix before itself.
                    earlier = max(
                        raw.rfind(".", spans[start_index][0], prior_sentence),
                        raw.rfind("?", spans[start_index][0], prior_sentence),
                        raw.rfind("!", spans[start_index][0], prior_sentence),
                    )
                    if earlier < 0:
                        # No earlier sentence edge exists. Keep a useful
                        # preceding span with the correction, not one word.
                        sentence_start = spans[max(
                            start_index + 1,
                            end_index - CLEANUP_SENTENCE_MIN_UNITS,
                        )][0]
                    else:
                        sentence_start = earlier + 1
                elif prior_sentence < 0:
                    # A run-on has no sentence seam. Move back within the
                    # prior piece budget so the correction keeps its target.
                    sentence_start = spans[max(
                        start_index + 1,
                        end_index - CLEANUP_SENTENCE_MIN_UNITS,
                    )][0]
                target = next(
                    (index for index in range(start_index + 1, end_index)
                     if spans[index][0] >= sentence_start), None
                )
                if target is not None:
                    end_index = target
                    break
        pieces.append(raw[spans[start_index][0]:spans[end_index - 1][1]])
        start_index = end_index
    return pieces


def _join_chunks(parts: list[str]) -> str:
    """Join cleaned chunks with a single space — unless a chunk already ends
    with a line/paragraph break (spoken 'new paragraph'), which is kept as the
    separator instead of gluing a space after it."""
    out = ""
    for part in parts:
        cleaned = part.strip("\r ")
        if not cleaned.strip():
            # A chunk that was ONLY a spoken break command cleans to bare
            # newline(s) — contribute the break (line vs paragraph) instead
            # of vanishing.
            if "\n" in cleaned and out:
                wanted = min(2, cleaned.count("\n"))
                have = len(out) - len(out.rstrip("\n"))
                out += "\n" * max(0, wanted - have)
            continue
        if not out:
            out = cleaned
        elif out.endswith("\n"):
            out += cleaned.lstrip("\n")
        elif _LIST_ITEM_START_RE.match(cleaned.lstrip("\n")):
            # A list item generated in the next segment must remain a new
            # line. Gluing it with a space produces "2. Previous 3. Next".
            out += "\n" + cleaned.lstrip("\n")
        else:
            out += " " + cleaned
    # Trailing breaks are dictated content ("… new paragraph" at the end) —
    # strip everything else, keep up to one blank line.
    trailing = len(out) - len(out.rstrip("\n"))
    return out.strip() + "\n" * min(2, trailing)


def _project_partial(
    raw_partial: str,
    raw_chunks: list[str],
    cleaned_chunks: list[str],
    *,
    confirmed: str | None = None,
    live_cleaned_raw_words: int = 0,
    live_cleaned_text: str = "",
) -> str:
    """Compose committed cleanup, live cleanup and the confirmed source tail.

    Structured previews contain committed words by construction; punctuation
    can change without changing their word offsets. Legacy backends still
    require matching source words before replacing their prefix.
    """
    source = (raw_partial if confirmed is None else confirmed).strip()
    words = source.split()
    count = min(len(raw_chunks), len(cleaned_chunks))
    replaced = sum(len(chunk.split()) for chunk in raw_chunks[:count])
    if not count and not live_cleaned_raw_words:
        return source
    if confirmed is None:
        prefix = " ".join(raw_chunks[:count]).split()
        key = lambda word: word.casefold().strip(".,!?;:")
        if [key(word) for word in words[:replaced]] != [key(word) for word in prefix]:
            return source
    parts = cleaned_chunks[:count]
    if live_cleaned_raw_words and live_cleaned_text:
        committed = sum(len(chunk.split()) for chunk in raw_chunks)
        parts = parts + [" ".join(words[replaced:committed]), live_cleaned_text]
        replaced = committed + live_cleaned_raw_words
    return _join_chunks(parts + [" ".join(words[replaced:])])


def _numbering_restarts(parts: list[str]) -> bool:
    """Return True when independently cleaned chunks produce invalid numbering.

    Streaming chunks are generated separately. A restart, backward step,
    skipped number, or list that does not begin at 1 would publish a corrupt
    list. This is a validity check over model output, not a rewrite: the caller
    falls back to the existing whole-text cleanup path.
    """
    expected = 1
    for part in parts:
        for match in _NUMBERED_ITEM_RE.finditer(part):
            number = int(match.group(1))
            if number != expected:
                return True
            expected += 1
    return False


def _continue_numbering(text: str, previous: list[str]) -> str:
    """Continue a numbered list when one piece restarted it at one."""
    current = list(_NUMBERED_ITEM_RE.finditer(text))
    if not current or int(current[0].group(1)) != 1 \
            or current[0].start() != 0 or not previous:
        return text
    # Only an open list at the previous piece's end can continue. A later
    # independent list begins again at one.
    prior = list(_NUMBERED_ITEM_RE.finditer(previous[-1]))
    last_line = previous[-1].rstrip().splitlines()[-1]
    if not prior or _NUMBERED_ITEM_RE.match(last_line) is None:
        return text
    offset = int(prior[-1].group(1))
    return _NUMBERED_ITEM_RE.sub(
        lambda match: match.group().replace(match.group(1),
                                            str(int(match.group(1)) + offset), 1),
        text)


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


class Session:
    def __init__(self, session_id: str, context: dict[str, Any], owner: asyncio.StreamWriter | None = None) -> None:
        self.id = session_id
        self.context = context or {}
        # The page URL and the selection/clipboard reference text ride with
        # the screen entities, so every gate call site sees them.
        self.context["entities"] = formatting.context_entities(self.context)
        self.queue: asyncio.Queue[Any] = asyncio.Queue()
        self.feeder: asyncio.Task[None] | None = None
        self.preview_task: asyncio.Task[None] | None = None
        self.last_partial = ""
        self.last_raw_partial = ""
        self.preview_confirmed: str | None = None
        self.preview_tentative = ""
        self.last_partial_state: tuple[str, str, str] | None = None
        self.live_cleaned_raw_words = 0
        self.live_cleaned_text = ""
        self.live_clean_task: asyncio.Task[None] | None = None
        self.live_clean_cancel = threading.Event()
        self.live_clean_generation = 0
        # Capture the consumer's start-time choice; ordinary sessions retain
        # raw text for cleanup warm-up without projecting or sending drafts.
        self._partials_enabled = (self.context.get("stream_typing") is True
                                  or self.context.get("preview_only") is True)
        self.cancelled = False
        self.samples = 0
        self.stt_time_s = 0.0
        self.stt_decoded_samples = 0
        self.failed_window_count = 0
        self.failed_window_s = 0.0
        self.stt_processed_samples = 0
        self.current_feed_samples = 0
        self.started = time.perf_counter()
        # The connection that started this session. A displaced client's
        # cleanup must only abort a session it still owns (reconnect race).
        self.owner = owner
        self.admission_cancel = threading.Event()
        self.backend_released = False
        # Crash-readable audio archive source. Appended before admission to the
        # duration-bounded STT queue so a freeze can recover all accepted PCM.
        self.spool: ActiveAudioSpool | None = None
        # Streaming-cleanup state (smartness-v2 §2): raw segment texts taken
        # from the backend during recording, and the cleanup task per chunk
        # (chunk_tasks[i] cleans chunk_raws[i]).
        self.chunk_raws: list[str] = []
        self.chunk_tasks: list[asyncio.Task[_ChunkResult]] = []
        self.chunk_cancel_events: dict[asyncio.Task[_ChunkResult], threading.Event] = {}
        # Sticky: once any streaming gate fails (config off, no LLM, non-Latin
        # segment) the segments stay preview-only and finalize takes the
        # classic whole-text path.
        self.streaming_disabled = False
        # Finalization runs beside the socket reader so an explicit cancel can
        # preempt cleanup before any final or audio archive becomes durable.
        self.finalize_cancel = threading.Event()
        # Stop-time cleanup warm-up (Engine._start_cleanup_warmup) and the
        # event that stops it between prefill steps. The session owns both, so
        # a later session can neither replace nor orphan them.
        self.cleanup_warmup: asyncio.Task[Any] | None = None
        self.cleanup_warmup_cancel = threading.Event()
        # ONE system prompt for every chunk of this session, computed from the
        # first segment's gate. Per-chunk run_gate applied end-of-utterance
        # transforms (short-utterance period, per-chunk replacements/tag/strip)
        # at every seam — one gate, one final postprocess matches the
        # whole-text semantics (review finding).
        self.stream_prompt: str | None = None
        self.stream_replacements: dict[str, str] = {}
        # Context kinds the final's mode put in front of the model.
        self.context_used: tuple[str, ...] = ()
        # Exact stable mode/strength prompt probes. The first real cleanup
        # extends the static cache while doing prompt work it already needed;
        # no separate prefill job runs at session start or during recording.
        self.stream_prefix_candidates: list[tuple[str, str]] = []
        # Divergence allow-list paired with the sticky prompt: global personal
        # dictionary plus this session's active mode vocabulary, never terms
        # from inactive modes.
        self.stream_allowed_terms: list[str] = []
        # Entities snapshotted at start: during-speech chunks must use these —
        # `stop` merges richer entities into `context` later, and a chunk task
        # reading context lazily must not see them (they belong to the final
        # whole-text postprocess only).
        self.start_entities: list[dict[str, Any]] = [
            e for e in (self.context.get("entities") or []) if isinstance(e, dict)
        ]


class Engine:
    def __init__(
        self,
        config: Config,
        parent_pid: int | None = None,
        hard_exit: Callable[[int], Any] = os._exit,
    ) -> None:
        self.config = config
        self.parent_pid = parent_pid
        self.stt: STTBackend = create_backend(config.stt_model, config.language)
        # A lazily-loaded backend used only for reprocessing history with a
        # DIFFERENT model than the live one; cached so re-transcribing several
        # clips with the same model doesn't reload it each time.
        self._reprocess_backend: STTBackend | None = None
        self._keyboard_backend: STTBackend | None = None
        self._backend_session_owners: dict[int, Session] = {}
        self._starting_owner: object | None = None
        self._starting_session: Session | None = None
        self._idle_since: float | None = None
        # Reprocess runs off the dispatch loop. Crash recoveries queue behind
        # one another, while a live start waits only for the recovery already
        # holding the thread-affine STT backend and pauses the remaining queue.
        self._reprocessing = False
        self._reprocess_task: asyncio.Task[None] | None = None
        self._reprocess_recovery = False
        self._reprocess_audio: str | None = None
        self._reprocess_id: Any = None
        self._reprocess_request_id: str | None = None
        self._reprocess_leases: dict[str, str] = {}
        self._recovery_queue: list[tuple[dict[str, Any], str]] = []
        self._recovery_paused = False
        self._reprocess_preempt = threading.Event()
        self._reprocess_window_bound_s: float | None = None
        self._start_wait_deadline: float | None = None
        self._start_task: asyncio.Task[None] | None = None
        self._start_session_id: str | None = None
        self._start_context: dict[str, Any] = {}
        self._start_audio: list[bytes] = []
        self._start_audio_samples = 0
        self._start_stop: dict[str, Any] | None = None
        self._start_spool: ActiveAudioSpool | None = None
        # Lossless FIFO queue of continuation segments created by `split`
        # (Send while recording) while an earlier segment is still finalizing.
        self._pending_segments: list[dict[str, Any]] = []
        # File transcription (background job). Unlike reprocess it does NOT
        # block dictation: the job yields between chunks whenever a live
        # session is active, so the hotkey always wins.
        self._transcribing = False
        self._transcribe_cancel = False
        self._transcribe_preempt = threading.Event()
        self._file_transcribe_job_id: Any = None
        self._meeting_transcribe_cancel = False
        self._meeting_convert_cancel = threading.Event()
        self._meeting_transcribe_job_id: Any = None
        self._subtitle_task: asyncio.Task[None] | None = None
        self._subtitle_job_id: str | None = None
        self._subtitle_cancel = threading.Event()
        # Safe Voice Edit: sub-second cleanup-model job. A dictation start
        # PREEMPTS it (cancel event → cleanup returns between tokens) rather
        # than being refused — the hotkey always wins.
        self._editing = False
        self._edit_cancel = threading.Event()
        self._format_request_id: str | None = None
        self._format_task: asyncio.Task[None] | None = None
        # Action Mode planning: same model, same preemption contract as an edit
        # — the user is waiting on it, and a dictation hotkey outranks it.
        self._planning = False
        self._action_cancel = threading.Event()
        # The one live observe→decide→act session (None between actions). One
        # at a time by design: it holds budgets the app must not be able to
        # reset by opening a second loop.
        self._action_session: actions.ActionSession | None = None
        self._action_id: Any = None
        # A terminal reply keeps the session identity until the app confirms
        # it has finished presenting/handling that result with action_end.
        # Dropping the id at failure time made the matching release unable to
        # clear this session's planner KV prefix.
        self._action_terminal = False
        # Post-action KV release and pressure hibernation run outside the
        # command dispatcher. A new foreground job cancels this task so stale
        # action_end traffic cannot reap the model underneath new work.
        self._action_cleanup_task: asyncio.Task[None] | None = None
        # Meeting notes share the cleanup model but are chunked and
        # cooperatively preempted whenever live dictation starts.
        self._meeting_notes_running = False
        self._meeting_notes_cancel = False
        self._meeting_notes_preempt = threading.Event()
        self._meeting_notes_job_id: Any = None
        # True while a session's finalize is reading accumulated backend state.
        # `self.session` is already None then — the transcribe-file job must
        # ALSO wait on this, or its transcribe_clip() could reset the backend
        # between session-clear and finalize (transcript loss).
        self._finalizing = False
        self._finalizing_session_id: str | None = None
        self._finalizing_session: Session | None = None
        self._finalize_task: asyncio.Task[None] | None = None
        # Sessions whose stop-time cleanup warm-up is still running. A warm-up
        # can outlive its final, so the next start and shutdown settle these.
        self._warming_sessions: set[Session] = set()
        # V-02 key-down prewarm: at most one in-flight task, rate-limited 1/s.
        self._prewarm_task: asyncio.Task[None] | None = None
        # Optional Ollama / CLI writing backends; local cleanup is the fallback.
        self.remote = RemoteCleanup()
        self._remote_jobs: set[asyncio.Task[Any]] = set()
        self._prewarm_cancel = threading.Event()
        self._last_prewarm_at: float = 0.0
        # Mirror-image guard for START: `self.session` is published only after
        # the (possibly queued) start_session call returns, and a transcribe
        # chunk submitted in that window would destroy the fresh live stream
        # (review P0). Set synchronously at the top of _cmd_start.
        self._starting = False
        self.audio = AudioStore(config.audio_dir)
        self.stt_ready = asyncio.Event()
        # Transfers remain shared across clients; adoption jobs own candidates.
        # socket -> job -> coordinator -> verified cache -> live adoption
        self._downloads = DownloadCoordinator()
        self._model_jobs: dict[tuple[str, str], asyncio.Task] = {}
        self._adoption_jobs: set[asyncio.Task] = set()
        self._model_generation: dict[str, int] = {}
        self._model_targets: dict[str, str] = {}
        self._model_origins: dict[str, _ModelJobOrigin] = {}
        self._model_notifications: dict[tuple[str, int], _ModelReplies] = {}
        self._adoption_lock = asyncio.Lock()
        self._adopting = False
        self._stt_pending: set[asyncio.Future] = set()
        self._stt_quarantined = False
        self._download_sequence: int | None = None
        # Onboarding waits for both the speech and writing model setup. This is
        # deliberately stricter than stt_ready, which unlocks raw dictation as
        # soon as the speech model is usable.
        self.setup_complete = False
        self.cleanup: CleanupProcess | NativeCleanupRouter | None = None
        # Publish the writing worker only after acquisition verifies its local
        # source. Notes can wait on this proxy while its offline load runs.
        self._cleanup_loading: CleanupProcess | NativeCleanupRouter | None = None
        # Background retry of a startup cleanup load that failed or timed out.
        self._cleanup_retry_task: asyncio.Task[None] | None = None
        # One writing-model load at a time: the startup load, the retry and
        # set_model each load under this lock, so two copies of the weights
        # never load together.
        self._cleanup_load_lock = asyncio.Lock()
        # The monotonic clock that model-wait deadlines read; tests drive it.
        self._clock: Callable[[], float] = time.monotonic
        self.session: Session | None = None
        self.writer: asyncio.StreamWriter | None = None
        self.shutdown = asyncio.Event()
        self._hard_exit = hard_exit
        self._cleanup_restart_scheduled = False
        self._cleanup_restart_task: asyncio.Task[None] | None = None
        self._cleanup_restart_timer: threading.Timer | None = None
        self._cleanup_recovery_deferred = False
        self._cleanup_unhealthy_watch_task: asyncio.Task[None] | None = None
        self._cancelling_session = False
        self._cancel_active_task: asyncio.Task[None] | None = None
        self._archive_tasks: set[asyncio.Task[Any]] = set()
        # A completed final keeps its active spool until Swift confirms the
        # History row is durable. A crash between those events is recoverable.
        self._final_archives: dict[str, asyncio.Task[bool]] = {}
        self._pending_final_sessions: set[str] = set()
        self._final_ack_tasks: dict[str, asyncio.Task[None]] = {}
        self._cancel_confirm_tasks: set[asyncio.Task[None]] = set()
        self._interrupted_tasks: set[asyncio.Task[None]] = set()
        self._recoverable_sessions: set[str] = set()
        self._server: asyncio.Server | None = None
        self._client_gen = 0
        self._ready_client_gen: int | None = None
        self._setup_complete_sent_gen: int | None = None
        # MLX streams are thread-affine: all STT model work must run on ONE
        # dedicated thread (the cleanup LLM likewise owns its own thread).
        self._stt_executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="stt")
        # Idle vocabulary miner (created lazily; runs only when nothing else
        # is using the machine — see _mine_when_idle). The event preempts an
        # in-flight mining GENERATION the moment a session starts: cancelling
        # the asyncio task alone leaves the executor thread generating, and a
        # dictation's cleanup would queue behind it on the model lock.
        self._miner: VocabMiner | None = None
        self._miner_task: asyncio.Task[None] | None = None
        self._mine_cancel = threading.Event()
        # Batch scheduling: while these jobs run with no dictation active, the
        # engine + cleanup sidecar are demoted to Darwin background so they
        # never fight the user's foreground apps (see batch_priority module).
        self._batch_jobs = 0
        self._backgrounded_pids: set[int] = set()

    async def _stt_call(self, fn: Callable[..., T], *args: Any) -> T:
        # Cancellation cannot stop executor work. Keep its real future until it
        # settles so a timed-out load cannot overlap or be adopted later.
        future = asyncio.get_running_loop().run_in_executor(self._stt_executor, fn, *args)
        self._stt_pending.add(future)
        future.add_done_callback(self._stt_settled)
        return await asyncio.shield(future)

    def _stt_settled(self, future: asyncio.Future) -> None:
        self._stt_pending.discard(future)
        if not self._stt_pending:
            self._stt_quarantined = False
        if not future.cancelled():
            future.exception()

    # ---------------- batch scheduling + memory ----------------

    def _begin_batch_job(self, *, lower_priority: bool) -> None:
        """Track work that is safe to put in Darwin background.

        User-visible meeting processing is deliberately *not* counted. Darwin
        background lowers CPU and disk priority enough to turn a one-minute
        Whisper chunk into tens of seconds under ordinary desktop load. Live
        dictation still preempts meeting work through the existing busy gates.
        """
        if lower_priority:
            self._batch_jobs += 1
            self._refresh_batch_priority()

    def _end_batch_job(self, *, lower_priority: bool) -> None:
        if lower_priority:
            self._batch_jobs = max(0, self._batch_jobs - 1)
            self._refresh_batch_priority()

    def _refresh_batch_priority(self) -> None:
        """Apply the demote-while-batching policy to self + cleanup child.

        Recomputed from live state on every call (cheap syscalls, only on
        change) because the cleanup child can respawn mid-job and a restored
        pid set must track it, not the pid we demoted originally.
        """
        want_background = (
            self._batch_jobs > 0
            and self.session is None
            and not self._starting
            and not self._finalizing
        )
        cleanup_pid = getattr(self.cleanup, "pid", None)
        live = {os.getpid()} | ({cleanup_pid} if cleanup_pid else set())
        pids: set[int] = live if want_background else set()
        # Restore everything we demoted PLUS every live pid: a cleanup child
        # spawned while the parent was demoted inherits Darwin background
        # without ever being tracked (review P1), and a transiently failed
        # restore must be retried on the next refresh, not recorded as done.
        for pid in (self._backgrounded_pids | live) - pids:
            batch_priority.set_background(pid, False)
        for pid in pids - self._backgrounded_pids:
            batch_priority.set_background(pid, True)
        if pids != self._backgrounded_pids:
            log.info(
                "batch priority: %s",
                f"background pids={sorted(pids)}" if pids else "normal")
        self._backgrounded_pids = pids

    def _release_stt_memory(self) -> None:
        """Return MLX's Metal buffer cache to the OS after a batch job.

        The cache grows to the largest decode working set and is otherwise
        retained for the life of the process — after an hour-long meeting the
        engine's footprint stayed hundreds of MB high. Runs on the STT
        executor via _stt_call; never between chunks (reallocation churn).
        """
        try:
            import mlx.core as mx

            mx.clear_cache()
        except Exception:  # noqa: BLE001 — memory hygiene must never fail a job
            log.debug("mlx cache clear failed", exc_info=True)

    async def _close_stt_backend(self, backend: STTBackend) -> None:
        cancel_load = getattr(backend, "cancel_load", None)
        if callable(cancel_load):
            cancel_load()
        close = getattr(backend, "close", None)
        if callable(close):
            try:
                await self._stt_call(close)
            except Exception:  # noqa: BLE001 — replacement is already usable
                log.exception("failed to close retired STT backend %s", backend.model_id)

    async def _defer_cleanup_recovery(self) -> None:
        defer = getattr(self.cleanup, "defer_recovery", None)
        if callable(defer):
            self._cleanup_recovery_deferred = True
            await defer()

    def _resume_cleanup_recovery(self) -> None:
        if not self._cleanup_recovery_deferred:
            return
        self._cleanup_recovery_deferred = False
        resume = getattr(self.cleanup, "resume_recovery", None)
        if callable(resume):
            resume()

    def _new_cleanup_process(self, model_id: str, *,
                             local_model_path: str | None = None) -> CleanupProcess | NativeCleanupRouter:
        # Keep logical identity public; every real load/respawn uses the
        # coordinator's verified source rather than acquiring inside a child.
        standard = CleanupProcess(
            model_id,
            local_model_path=local_model_path,
            on_unhealthy=self._queue_cleanup_unhealthy_restart,
        )
        # LFM3 is native by identity.
        if model_id == models.NATIVE_LFM3_MODEL:
            package = discover_package(self.config.home)
            if package is not None:
                return NativeCleanupRouter(standard, package)
            raise RuntimeError("selected native writing model is unavailable")
        return standard

    def _queue_cleanup_unhealthy_restart(self) -> None:
        """Restart only after any user-facing fallback/result is delivered."""
        current = self._cleanup_unhealthy_watch_task
        if current is not None and not current.done():
            return

        async def restart_when_safe() -> None:
            while (
                self.session is not None
                or self._starting
                or self._finalizing
                or self._cancelling_session
                or self._editing
                or self._reprocessing
                or self._transcribing
                or self._meeting_notes_running
            ):
                if self.shutdown.is_set():
                    return
                await asyncio.sleep(0.02)
            self._restart_if_cleanup_unhealthy()

        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            # The loop is already gone; the parent process is shutting down.
            log.warning("cleanup became unhealthy after the event loop closed")
            return
        self._cleanup_unhealthy_watch_task = loop.create_task(
            restart_when_safe()
        )

    def _restart_if_cleanup_unhealthy(
        self, *, include_recovering: bool = False
    ) -> bool:
        """Restart after cleanup wedges or misses a durable-job deadline.

        The caller must first send the user's raw fallback/result or leave its
        durable job active for reconnect recovery. Reusing the model from a
        replacement Python thread would violate MLX thread ownership while the
        old worker may still be inside native code, so a clean process restart
        is the only safe recovery boundary.
        """
        cleanup = self.cleanup
        cleanup_failed = cleanup is not None and (
            getattr(cleanup, "unhealthy", False)
            or (
                include_recovering
                and getattr(cleanup, "recovering", False)
            )
        )
        if not cleanup_failed:
            return False
        if self._cleanup_restart_scheduled:
            return True
        self._cleanup_restart_scheduled = True
        log.error("cleanup worker is unavailable — restarting engine after fallback")
        self.shutdown.set()
        # `shutdown` normally lets `serve()` unwind cleanly. A wedged native
        # MLX call can also strand asyncio/executor teardown, which previously
        # left the process alive and every later dictation on `llm_unhealthy`.
        # The final/raw fallback has already been drained to the client before
        # every caller reaches here, so use a short hard-exit backstop and let
        # the Swift supervisor replace the sidecar from a clean process.
        # Keep a loop-independent daemon timer as the actual backstop. If
        # `serve()` unwinds and `asyncio.run()` cancels pending tasks, a wedged
        # non-daemon MLX executor thread would otherwise keep Python alive
        # forever. The async task normally exits earlier after archive writes.
        timer = threading.Timer(
            CLEANUP_RESTART_ARCHIVE_GRACE_S + CLEANUP_RESTART_GRACE_S,
            self._hard_exit,
            args=(CLEANUP_RESTART_EXIT_CODE,),
        )
        timer.daemon = True
        timer.start()
        self._cleanup_restart_timer = timer
        self._cleanup_restart_task = asyncio.create_task(self._hard_exit_after_archives())
        return True

    async def _hard_exit_after_archives(self) -> None:
        """Preserve the just-finished dictation's optional audio, then exit.

        Audio encoding normally stays off the final-result path. A cleanup
        recovery is rare and process-destructive, so give already-started
        archive writes one bounded second before replacing the sidecar.
        """
        pending = tuple(self._archive_tasks)
        if pending:
            _done, unfinished = await asyncio.wait(
                pending, timeout=CLEANUP_RESTART_ARCHIVE_GRACE_S
            )
            if unfinished:
                log.warning(
                    "engine restart timed out waiting for %d audio archive write(s)",
                    len(unfinished),
                )
        await asyncio.sleep(CLEANUP_RESTART_GRACE_S)
        if self._cleanup_restart_timer is not None:
            self._cleanup_restart_timer.cancel()
        self._hard_exit(CLEANUP_RESTART_EXIT_CODE)

    # ---------------- model loading ----------------

    async def _send_setup_complete_if_ready(self, gen: int | None = None) -> None:
        """Send setup completion once per client, and never before `ready`."""
        gen = self._client_gen if gen is None else gen
        if (
            not self.setup_complete
            or gen != self._client_gen
            or self._ready_client_gen != gen
            or self._setup_complete_sent_gen == gen
        ):
            return
        self._setup_complete_sent_gen = gen
        await self._send({"event": "setup_complete"})

    async def _publish_downloads(self, *, force: bool = False) -> None:
        # Reconnects force a detached snapshot; unchanged watch/adoption
        # publications check the sequence before copying the listed entries.
        snapshot = (self._downloads.snapshot() if force
                    else self._downloads._snapshot_after(self._download_sequence))
        if snapshot is None:
            return

        self._download_sequence = snapshot["sequence"]
        await self._send({"event": "download_status", **snapshot})

    async def _watch_downloads(self) -> None:
        # Block between authoritative mutations. A mutation during a socket
        # send remains visible through its newer sequence on the next wait.
        while True:
            await self._downloads._wait_changed(self._download_sequence)
            material = self._downloads._material
            await self._publish_downloads()

            # Each snapshot is complete, so skipping byte-only ones loses
            # nothing: the next publish carries the latest bytes.
            #
            #   publish ─▶ state change ──────────▶ publish at once
            #          └─▶ bytes only ─(interval)─▶ publish latest
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(
                    self._downloads._wait_material(material), _DOWNLOAD_PROGRESS_S)

    def _queue_model_job(self, model: str, kind: str, *,
                         origin: _ModelJobOrigin = _ModelJobOrigin.selection,
                         client_generation: int | None = None) -> asyncio.Task:
        key = (model, kind)
        previous = self._model_jobs.get(key)
        replies = self._model_notifications.get((kind, self._model_generation.get(kind, 0)))
        if (origin is not _ModelJobOrigin.recovery and self._model_targets.get(kind) == model
                and self._model_origins.get(kind) is origin
                and previous is not None and not previous.done()
                and (client_generation is None or (replies is not None
                     and replies.client_generation == client_generation))):
            return previous
        self._model_targets[kind] = model
        self._model_origins[kind] = origin
        generation = self._model_generation.get(kind, 0) + 1
        self._model_generation[kind] = generation
        task = asyncio.create_task(self._follow_model(previous, model, kind, generation, origin))
        self._model_jobs[key] = task
        self._adoption_jobs.add(task)
        task.add_done_callback(self._model_job_done)
        return task

    async def _set_model_error(self, model: str | None, kind: str | None,
                               request_id: str | None, message: str,
                               error: dict | None = None) -> None:
        # Attribute only validated selection metadata, never arbitrary JSON IDs.
        event = {"event": "error", "message": message, "command": "set_model",
                 "model": model, "kind": kind, "request_id": request_id}
        if error is not None:
            event["error"] = error
        await self._send(event)

    async def _reply_model_selection(self, model: str, kind: str, generation: int,
                                     message: str | None = None,
                                     error: dict | None = None) -> None:
        # Establish the outcome once; caller cancellation cannot turn an
        # already adopted/failed selection into a different terminal result.
        key = (kind, generation)
        replies = self._model_notifications.get(key)
        if replies is None:
            return
        if replies.event is None:
            if message is None:
                replies.event = {"event": "model_set", "model": model, "kind": kind}
            else:
                replies.event = {"event": "error", "message": message, "command": "set_model",
                                 "model": model, "kind": kind}
                if error is not None:
                    replies.event["error"] = error
        if replies.drain is None:
            replies.drain = asyncio.create_task(self._drain_model_replies(key, replies))
        cancelled: asyncio.CancelledError | None = None
        while not replies.drain.done():
            try:
                await asyncio.shield(replies.drain)
            except asyncio.CancelledError as exc:
                cancelled = exc
        replies.drain.result()
        if cancelled is not None:
            raise cancelled

    async def _drain_model_replies(self, key: tuple[str, int], replies: _ModelReplies) -> None:
        # Advance before a send: its frame may already have reached the socket
        # when drain blocks. Keep settled IDs for deduplication, never replay them.
        try:
            async with asyncio.timeout(_MODEL_REPLY_DRAIN_S):
                while replies.next_request < len(replies.requests):
                    if (self._model_notifications.get(key) is not replies
                            or self._client_gen != replies.client_generation
                            or self.writer is not replies.writer):
                        return
                    request_id = replies.requests[replies.next_request]
                    replies.next_request += 1
                    event = dict(replies.event)
                    error = event.get("error")
                    if error is not None and error["category"] == "cancelled" and request_id is None:
                        continue
                    if request_id is not None or event["event"] == "error":
                        event["request_id"] = request_id
                    await self._send(event)
        except TimeoutError:
            # Fence only the original blocked connection. Abort is nonblocking;
            # wait_closed could otherwise add an unbounded shutdown wait.
            if (self._client_gen == replies.client_generation
                    and self.writer is replies.writer and replies.writer is not None):
                replies.writer.close()
                replies.writer.transport.abort()
            log.warning("model selection reply drain timed out")
        finally:
            if self._model_notifications.get(key) is replies:
                self._model_notifications.pop(key, None)

    def _model_job_done(self, task: asyncio.Task) -> None:
        self._adoption_jobs.discard(task)
        if not task.cancelled():
            task.exception()

    async def _follow_model(self, previous: asyncio.Task | None, model: str,
                            kind: str, generation: int, origin: _ModelJobOrigin) -> Exception | None:
        try:
            if previous is not None and not previous.done():
                await asyncio.gather(asyncio.shield(previous), return_exceptions=True)
            return await self._acquire_model(model, kind, generation, origin)
        except asyncio.CancelledError:
            # Cancellation can arrive before acquisition starts, while a shared
            # predecessor settles. That request still needs its terminal reply.
            await self._reply_model_selection(model, kind, generation,
                "Model selection was cancelled.", {
                    "category": "cancelled", "code": "model_selection_cancelled",
                    "message": "Model selection was cancelled.", "retryable": False})
            raise

    def _model_idle(self, kind: str) -> bool:
        return (self._idle_but_for_notes() and (not self._meeting_notes_running
                or (kind == "cleanup" and self.cleanup is None))
                and not self._starting and not self._finalizing
                and not self._transcribing and not self._stt_pending
                and (kind == "cleanup" or not self._cleanup_load_lock.locked()))

    async def _load_stt_local(self, backend: STTBackend, path: str | None, *, installed_only: bool = False) -> None:
        # Retain the registered backend type, but resolve only the verified
        # local path during load. Restore the logical ID even on timeout.
        def load() -> None:
            model = backend.model_id
            try:
                if path is not None:
                    backend.model_id = path
                if installed_only:
                    with models.installed_only():
                        backend.load()
                else:
                    backend.load()
            finally:
                backend.model_id = model

        try:
            # A pinned CoreML backend may need a one-time ANE compile.
            # Only trusted backend code supplies this bound, never the wire.
            bound = getattr(backend, "load_timeout_s", _STT_LOAD_S)
            bound = min(600.0, max(_STT_LOAD_S, float(bound)))
            if installed_only and self._start_task is asyncio.current_task():
                self._start_wait_deadline = time.monotonic() + bound + _STT_LOAD_S
            await asyncio.wait_for(self._stt_call(load), bound)
        except (asyncio.TimeoutError, asyncio.CancelledError):
            cancel_load = getattr(backend, "cancel_load", None)
            if callable(cancel_load):
                cancel_load()
            self._stt_quarantined = bool(self._stt_pending)
            raise

    async def _acquire_model(self, model: str, kind: str, generation: int,
                             origin: _ModelJobOrigin) -> Exception | None:
        result: DownloadResult | None = None
        candidate: Any = None
        retry_cleanup = False
        loading_candidate = None
        failure = None
        cleanup_stop_started = False
        startup_cleanup = kind == "cleanup" and origin is _ModelJobOrigin.startup
        lfm3_cleanup = kind == "cleanup" and model == models.NATIVE_LFM3_MODEL
        try:
            if (origin is _ModelJobOrigin.selection
                    and self._serving_model(model, kind, lfm3_cleanup)
                    and await self._keep_serving_model(model, kind, generation, lfm3_cleanup)):
                return None
            # LFM3 acquires its pinned GGUF through the same progress/retry
            # coordinator as every other model.
            if not fake_stt_enabled():
                if origin is _ModelJobOrigin.selection:
                    # Choosing a failed or superseded model again is the retry.
                    item = next((item for item in self._downloads.snapshot()["downloads"]
                                 if item["model"] == model and item["kind"] == kind), None)
                    if item is not None and item["state"] == "failed":
                        await self._downloads.retry(model, kind, item["attempt"])
                        await self._publish_downloads()
                result = await self._downloads.ensure(model, kind)
                await self._publish_downloads()
            if (result is not None and not Path(model).expanduser().exists()
                    and not await asyncio.to_thread(models.is_cached, model)):
                raise RuntimeError("verified model cache is no longer available")
            if kind == "cleanup":
                # Retry cancellation belongs to the stop/load operation even
                # in fake-STT mode, where there is no DownloadResult.
                cleanup_stop_started = True
                await self._stop_cleanup_retry()
            async with self._adoption_lock:
                while not self.shutdown.is_set() and not self._model_idle(kind):
                    await asyncio.sleep(_DOWNLOAD_POLL_S)
                if self.shutdown.is_set():
                    raise RuntimeError(SET_MODEL_SHUTTING_DOWN)
                if self._model_generation.get(kind) != generation:
                    raise _ModelSuperseded("model selection superseded")
                self._adopting = kind == "stt" or origin is not _ModelJobOrigin.startup
                try:
                    if result is not None:
                        await self._downloads.mark_loading(model, kind, result.attempt)
                        await self._publish_downloads()
                    self.config.reload()
                    if kind == "stt":
                        candidate = create_backend(model, self.config.language)
                        await self._load_stt_local(candidate, result.path if result else None)
                    else:
                        if candidate is None:
                            # Fake-STT fixtures have no acquisition result;
                            # production proxies always receive a verified source.
                            options = {"local_model_path": result.path} if result is not None else {}
                            candidate = self._new_cleanup_process(model, **options)
                        self._cleanup_loading = candidate
                        loading_candidate = candidate
                        async with self._cleanup_load_lock:
                            if (self.cleanup is not None and self.cleanup is not candidate
                                    and (isinstance(candidate, NativeCleanupRouter)
                                         or isinstance(self.cleanup, NativeCleanupRouter))):
                                if not await self.cleanup.park_for_backend_switch():
                                    raise RuntimeError("the previous cleanup model is still busy")
                            if not fake_stt_enabled():
                                await candidate.load_async(STATIC_SYSTEM_PROMPT)
                    # A newer request or shutdown can arrive during a load.
                    if startup_cleanup and self.cleanup is not None:
                        raise _ModelSuperseded("startup writing model already replaced")
                    if self.shutdown.is_set():
                        raise RuntimeError(SET_MODEL_SHUTTING_DOWN)
                    if self._model_generation.get(kind) != generation and not startup_cleanup:
                        raise _ModelSuperseded("model selection superseded")
                    self.config.reload()
                    if kind == "stt":
                        candidate.language = self.config.language
                    self._save_model_choice("stt_model" if kind == "stt" else "cleanup_model", model)
                    old = self.stt if kind == "stt" else self.cleanup
                    if kind == "stt":
                        self.stt = candidate
                    else:
                        self.cleanup = candidate
                    candidate = None
                    if result is not None:
                        await self._downloads.mark_ready(model, kind, result.attempt)
                        await self._publish_downloads()
                    if kind == "stt":
                        self.stt_ready.set()
                    if old is not None and old is not (self.stt if kind == "stt" else self.cleanup):
                        if kind == "stt":
                            await self._close_stt_backend(old)
                        else:
                            await self._close_replaced(old)
                    if startup_cleanup:
                        await self._prune_superseded_models()
                    await self._reply_model_selection(model, kind, generation)
                finally:
                    self._adopting = False
        except asyncio.CancelledError:
            retry_cleanup = ((result is not None or cleanup_stop_started) and kind == "cleanup"
                             and self.cleanup is None and self.config.cleanup_enabled)
            raise
        except _ModelSuperseded:
            await self._reply_model_selection(model, kind, generation,
                "Model selection changed before adoption.", {
                    "category": "cancelled", "code": "model_selection_superseded",
                    "message": "Model selection changed before adoption.", "retryable": False})
            # A -> B -> A shares A's verified result. Only fail an inactive
            # superseded entry; an obsolete job cannot poison the latest A.
            if result is not None and self._model_targets.get(kind) != model:
                with contextlib.suppress(DownloadError):
                    await self._downloads.mark_failed(model, kind, result.attempt, {
                        "category": "cancelled", "code": "model_selection_superseded",
                        "message": "Model selection changed before adoption. Retry to select it again.",
                        "retryable": False})
                await self._publish_downloads()
            return None
        except Exception as error:
            # Do not publish backend exception text: it can contain signed URLs.
            if result is not None:
                with contextlib.suppress(DownloadError):
                    await self._downloads.mark_failed(model, kind, result.attempt, {
                        "category": "loading", "code": "model_load_failed",
                        "message": "Model could not be loaded. Retry or choose another model.",
                        "retryable": False})
            await self._publish_downloads()
            log.warning("%s model acquisition failed: %s (%s)", kind, model, type(error).__name__)
            # A failed download waits for an explicit retry; only a failed load
            # of a downloaded model retries itself.
            if (result is not None
                    and kind == "cleanup" and self.cleanup is None
                    and self.config.cleanup_enabled and not self.shutdown.is_set()):
                retry_cleanup = True
            failure = error
            return None if self.shutdown.is_set() else error
        finally:
            if self._cleanup_loading is loading_candidate:
                self._cleanup_loading = None
            if candidate is not None:
                if kind == "stt":
                    # Queue close behind the actual thread completion. Retry
                    # cannot load while _stt_pending still contains that work.
                    await self._close_stt_backend(candidate)
                else:
                    await self._close_replaced(candidate)
            if retry_cleanup and not self.shutdown.is_set():
                self._start_cleanup_retry()
            if failure is not None:
                if self.shutdown.is_set():
                    await self._reply_model_selection(model, kind, generation,
                                                      SET_MODEL_SHUTTING_DOWN)
                elif isinstance(failure, DownloadError):
                    # Coordinator messages are fixed strings, never exception text.
                    await self._reply_model_selection(model, kind, generation,
                        f"set_model: {failure.error['message']}", failure.error)
                else:
                    await self._reply_model_selection(model, kind, generation,
                        "set_model: Model could not be loaded. Retry or choose another model.")

    def _serving_model(self, model: str, kind: str, native_cleanup: bool) -> bool:
        if kind == "stt":
            return (self.stt is not None and self.stt.model_id == model
                    and self.stt_ready.is_set())
        return (self.cleanup is not None and self.cleanup.model_id == model
                and bool(getattr(self.cleanup, "loaded", False))
                and native_cleanup == isinstance(self.cleanup, NativeCleanupRouter))

    async def _keep_serving_model(self, model: str, kind: str, generation: int,
                                  native_cleanup: bool) -> bool:
        """Re-select the live model without reloading it.

        This is how a client cancels a pending switch: the abandoned transfer
        stops now instead of finishing a download nobody will load. Returns
        False when the live model changed meanwhile, so the caller loads it.
        """
        async with self._adoption_lock:
            if self.shutdown.is_set():
                raise RuntimeError(SET_MODEL_SHUTTING_DOWN)
            if self._model_generation.get(kind) != generation:
                raise _ModelSuperseded("model selection superseded")
            if not self._serving_model(model, kind, native_cleanup):
                return False
            self.config.reload()
            if kind == "stt":
                if self.config.stt_model != model:
                    self._save_model_choice("stt_model", model)
            elif self.config.cleanup_model != model:
                self._save_model_choice("cleanup_model", model)
            await self._downloads.supersede_inflight(model, kind)
            await self._publish_downloads()
            await self._reply_model_selection(model, kind, generation)
            return True

    async def _cmd_download_retry(self, msg: dict[str, Any]) -> None:
        model, kind, attempt = (msg.get(key) for key in ("model", "kind", "attempt"))
        if (not isinstance(model, str) or not model or kind not in ("stt", "cleanup")
                or not isinstance(attempt, str) or not attempt):
            await self._error("download recovery requires model, kind and attempt")
            return
        item = next((item for item in self._downloads.snapshot()["downloads"]
                     if item["model"] == model and item["kind"] == kind), None)
        if (kind == "stt" and self._stt_pending and item is not None
                and item["attempt"] == attempt and item["state"] == "failed"):
            # A timed-out Python thread still owns its weights. Do not launch
            # a recovery transfer/load until that executor work really settles.
            error = {"category": "loading", "code": "stt_load_settling",
                     "message": "Speech model load is still stopping. Retry after it settles.",
                     "retryable": False}
            await self._send({"event": "error", "message": error["message"], "error": error})
            await self._publish_downloads(force=True)
            return
        try:
            accepted = await self._downloads.retry(model, kind, attempt,
                                        restart=msg["cmd"] == "restart_download")
        except DownloadError as error:
            await self._send({"event": "error", "message": str(error), "error": error.error})
            await self._publish_downloads(force=True)
            return
        await self._publish_downloads(force=True)
        item = next(item for item in accepted["downloads"]
                    if item["model"] == model and item["kind"] == kind)
        if item["attempt"] != attempt:
            self._queue_model_job(model, kind, origin=_ModelJobOrigin.recovery)

    async def _prune_superseded_models(self) -> None:
        """Reclaim disk from writing models an upgrade replaced.

        Called ONLY after the replacement has loaded and been adopted, so a
        user whose download failed keeps a working model. Skips whatever is
        currently configured, and `models.remove_from_cache` independently
        refuses anything outside the superseded map — deleting multi-GB
        weights deserves two locks, not one.
        """
        current = self.config.cleanup_model
        for old_id in models.SUPERSEDED_CLEANUP_MODELS:
            if old_id == current:
                continue
            try:
                freed = await asyncio.to_thread(models.remove_from_cache, old_id)
            except Exception:  # noqa: BLE001 — reclaiming disk is best-effort
                log.exception("could not remove superseded writing model %s", old_id)
                continue
            if freed:
                log.info("removed superseded writing model %s (reclaimed %.1f GB)",
                         old_id, freed / 1024**3)

    async def _load_models(self) -> None:
        model = self.stt.model_id
        await asyncio.shield(self._queue_model_job(model, "stt", origin=_ModelJobOrigin.startup))
        if not self.stt_ready.is_set():
            fallback = getattr(self.stt, "fallback_model_id", None)
            if isinstance(fallback, str) and fallback:
                await asyncio.shield(self._queue_model_job(fallback, "stt", origin=_ModelJobOrigin.startup))
        # A failed speech acquisition leaves control traffic connected. A
        # later successful manual recovery resumes optional startup work.
        await self.stt_ready.wait()
        await self._finish_startup()

    async def _finish_startup(self) -> None:
        if self.setup_complete:
            return
        if self.config.save_audio:
            with contextlib.suppress(Exception):
                await asyncio.to_thread(self.audio.prune, self.config.audio_retention_days,
                                        self.config.audio_max_bytes)
        if self.config.cleanup_enabled and not fake_stt_enabled() and self.cleanup is None:
            # Speech finishing cannot create a newer writing selection. Await
            # a pre-ready user job, even on failure, instead of queuing the old
            # durable model and superseding that user's pending candidate.
            model = self._model_targets.get("cleanup")
            if self._model_origins.get("cleanup") in (
                    _ModelJobOrigin.selection, _ModelJobOrigin.recovery):
                job = self._model_jobs.get((model, "cleanup"))
                if job is not None:
                    await asyncio.shield(job)
            else:
                await asyncio.shield(self._queue_model_job(
                    self.config.cleanup_model, "cleanup", origin=_ModelJobOrigin.startup))
        self.setup_complete = True
        await self._send_setup_complete_if_ready()
        self._schedule_mining(delay=MINE_STARTUP_DELAY_S)

    def _start_cleanup_retry(self) -> None:
        """Start the retry unless one is already running."""
        task = self._cleanup_retry_task
        if task is not None and not task.done():
            return
        self._cleanup_retry_task = asyncio.create_task(self._retry_cleanup_load())
        self._cleanup_retry_task.add_done_callback(self._log_cleanup_retry_failure)

    @staticmethod
    def _log_cleanup_retry_failure(task: asyncio.Task[None]) -> None:
        """Log a retry that ends in an error, as it ends.

        Nothing else reads the retry's result: a stop may come much later or
        never, and a stop whose caller is cancelled raises that cancel.
        """
        if task.cancelled():
            return
        error = task.exception()
        if error is not None:
            log.warning("writing model retry failed; dictations stay raw", exc_info=error)

    async def _end_cleanup_retry(self) -> asyncio.CancelledError | None:
        """Cancel the retry and wait until it has ended, its worker reaped.

        Never raises, so shutdown's `finally` runs on past it. `asyncio.wait`
        does not carry a cancel of the caller into the retry, so the retry's
        reap runs to its end; that cancel is returned for the caller to
        raise. One the caller swallowed earlier does not count.
        """
        task = self._cleanup_retry_task
        if task is None:
            return None
        task.cancel()  # a no-op on a retry that has already ended
        caller_cancel: asyncio.CancelledError | None = None
        while not task.done():
            try:
                await asyncio.wait({task})
            except asyncio.CancelledError as exc:
                caller_cancel = exc
        return caller_cancel

    async def _stop_cleanup_retry(self) -> None:
        """End the retry as `_end_cleanup_retry` does, then raise a cancel of
        the caller that landed meanwhile."""
        caller_cancel = await self._end_cleanup_retry()
        if caller_cancel is not None:
            raise caller_cancel

    def _cleanup_retry_may_load(self) -> bool:
        """A retry loads only while no dictation, job or batch work runs.

        Meeting notes are the exception: they need the model, and wait on
        `_cleanup_loading` for the retry's load as they do for startup's.
        """
        return (self._idle_but_for_notes() and self._batch_jobs == 0
                and not self._adopting and not self._stt_pending)

    async def _wait_for_retry_idle(self) -> None:
        """Return once the retry may load and has been able to for
        CLEANUP_RETRY_IDLE_S without a break.

            busy ─┐  idle 0.5 s  ┌─ busy ─┐  idle 2 s ─────────▶ load
                  └──────────────┘        └──── (0.5 s restarts the wait)
        """
        idle_since: float | None = None
        while True:
            if not self._cleanup_retry_may_load():
                idle_since = None
            elif idle_since is None:
                idle_since = self._clock()
            if idle_since is not None and self._clock() - idle_since >= CLEANUP_RETRY_IDLE_S:
                return
            await asyncio.sleep(CLEANUP_RETRY_IDLE_POLL_S)

    async def _retry_cleanup_load(self) -> None:
        """Retry the writing model after the startup load failed or timed out.

        Dictations return raw text meanwhile. The first retry that loads
        restores cleanup for the next dictation, with no app restart. Waits
        follow the worker respawn backoff, so a model that never loads costs
        at most three delayed attempts rather than an unbounded hidden loop:

            startup fails → 5 s → retry 1 → 10 s → retry 2 → 20 s → retry 3
                                                              → explicit recovery

        An attempt loads only while the engine is otherwise idle, so a load
        never competes with a dictation or job for the GPU. Work that starts
        mid-load abandons that load; it runs again, with no extra wait, once
        the engine is idle.
        """
        attempt = 0
        while attempt < _MODEL_LOAD_RETRIES:
            attempt += 1
            await asyncio.sleep(respawn_backoff_s(attempt - 1))
            if await self._retry_cleanup_attempt(attempt):
                return

    async def _retry_cleanup_attempt(self, attempt: int) -> bool:
        """Run one retry attempt. False means back off and try again."""
        while True:
            await self._wait_for_retry_idle()

            # A set_model since startup already installed a working engine.
            if self.cleanup is not None:
                return True

            # Loading an uncached model would download it inside the worker,
            # without progress UI; a failed download waits for the next launch.
            model_id = self.config.cleanup_model
            native_cleanup = model_id == models.NATIVE_LFM3_MODEL
            if native_cleanup and discover_package(self.config.home) is None:
                log.warning("selected native writing model is unavailable; stopped retrying")
                return True
            if not native_cleanup and not await asyncio.to_thread(models.is_cached, model_id):
                log.warning("writing model %s is not downloaded; stopped retrying", model_id)
                return True

            async with self._cleanup_load_lock:
                # A set_model may have held the lock. Work that started during
                # any await above is caught by _load_unless_busy before its
                # load spawns a worker.
                if self.cleanup is not None:
                    return True
                result = None
                if not fake_stt_enabled() and not native_cleanup:
                    item = next((item for item in self._downloads.snapshot()["downloads"]
                                 if item["model"] == model_id and item["kind"] == "cleanup"), None)
                    if item is not None and item["state"] in ("failed", "retry_wait"):
                        await self._downloads.retry(model_id, "cleanup", item["attempt"])
                    result = await self._downloads.ensure(model_id, "cleanup")
                    await self._downloads.mark_loading(model_id, "cleanup", result.attempt)
                    await self._publish_downloads()
                engine = (self._new_cleanup_process(model_id, local_model_path=result.path)
                          if result is not None else self._new_cleanup_process(model_id))
                self._cleanup_loading = engine
                try:
                    loaded = await self._load_unless_busy(engine)
                except asyncio.CancelledError:
                    # aclose finishes its reap through a further cancel. A
                    # shield let that cancel end the retry mid-reap, and a
                    # replacement could then load beside the worker.
                    await engine.aclose()
                    raise
                except Exception:
                    log.exception("writing model retry %d failed; dictations stay raw", attempt)
                    if result is not None:
                        await self._downloads.mark_failed(model_id, "cleanup", result.attempt, {
                            "category": "loading", "code": "model_load_failed",
                            "message": "Writing model could not be loaded. Retry the model.",
                            "retryable": False})
                        await self._publish_downloads()
                    with contextlib.suppress(Exception):
                        await engine.aclose()
                    return False
                finally:
                    if self._cleanup_loading is engine:
                        self._cleanup_loading = None

                if not loaded:
                    log.info("writing model retry %d paused for foreground work", attempt)
                    await engine.aclose()
                    continue

                # Same adoption rule as startup: never clobber a newer engine.
                if self.cleanup is None and self.config.cleanup_model == engine.model_id:
                    self.cleanup = engine
                    if result is not None:
                        await self._downloads.mark_ready(model_id, "cleanup", result.attempt)
                        await self._publish_downloads()
                    log.info("writing model loaded on retry %d; cleanup restored", attempt)
                    await self._prune_superseded_models()
                    return True
                await engine.aclose()
                # Config now names another model: load that one next.
                return self.cleanup is not None

    async def _load_unless_busy(self, engine: CleanupProcess) -> bool:
        """Load `engine`, abandoning the load when foreground work starts.

        Returns False when abandoned; load errors propagate.
        """
        load = asyncio.create_task(engine.load_async(STATIC_SYSTEM_PROMPT))
        try:
            while not load.done():
                if not self._cleanup_retry_may_load():
                    load.cancel()
                    # asyncio.wait, not `await load` under suppress: that
                    # also swallowed a cancel of this task, and the retry
                    # then waited for idle through shutdown.
                    await asyncio.wait({load})
                    if not load.cancelled():
                        load.result()  # a load that failed first still raises
                    return False
                await asyncio.wait({load}, timeout=CLEANUP_RETRY_INTERRUPT_POLL_S)
        except asyncio.CancelledError:
            # An abandon above may have cancelled the load already, and it
            # is now reaping: a second cancel would cut that reap short.
            if not load.cancelling():
                load.cancel()
            # The load reaps its worker as it ends. Wait that out through a
            # further cancel, or the retry ends mid-reap; the raise below
            # still ends the retry cancelled.
            while not load.done():
                with contextlib.suppress(asyncio.CancelledError):
                    await asyncio.wait({load})
            if not load.cancelled():
                load.exception()  # retrieved: the caller's cancellation wins
            raise
        load.result()
        return True

    # ---------------- serving ----------------

    async def serve(self, socket_path: Path) -> None:
        socket_path.parent.mkdir(parents=True, exist_ok=True)
        with contextlib.suppress(FileNotFoundError):
            socket_path.unlink()
        # Pre-set a restrictive umask so the socket is never world-accessible,
        # even for the instant between bind and the explicit chmod below.
        old_umask = os.umask(0o177)
        try:
            self._server = await asyncio.start_unix_server(self._on_client, path=str(socket_path))
        finally:
            os.umask(old_umask)
        os.chmod(socket_path, 0o600)
        log.info("listening on %s (pid %d, parent %s)", socket_path, os.getpid(), self.parent_pid)

        loader = asyncio.create_task(self._load_models())
        watchdog = asyncio.create_task(self._watch_parent())
        download_watch = asyncio.create_task(self._watch_downloads())
        idle_watch = asyncio.create_task(self._watch_idle_memory())
        try:
            await self.shutdown.wait()
        finally:
            # A cancel of serve() is held to the end of this shutdown only
            # at the retry stop and the close sweep, where ending early would
            # strand a worker. At another await below it may end shutdown
            # early. Production never cancels serve(): SIGTERM and SIGINT set
            # `shutdown`, and asyncio.run cancels only what is left once
            # serve() has returned.
            watchdog.cancel()
            download_watch.cancel()
            idle_watch.cancel()
            loader.cancel()
            jobs = list(self._adoption_jobs)
            for job in jobs:
                job.cancel()
            await self._downloads.close()
            await asyncio.gather(download_watch, idle_watch, *jobs, return_exceptions=True)
            # Cancellation owns cleanup too: wait until _load_models has
            # reaped any cold-start sidecar before serve() can return. A bare
            # cancel left that child alive during app replacement.
            await asyncio.gather(watchdog, loader, return_exceptions=True)
            # Cancelling reaps the worker a retry may be loading. A cancel of
            # serve() meanwhile waits for that reap, and is raised once the
            # rest of this shutdown has run.
            retry_cancel = await self._end_cleanup_retry()
            if self._miner_task is not None:
                self._miner_task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await self._miner_task
            if self._action_cleanup_task is not None:
                self._action_cleanup_task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await self._action_cleanup_task
            if self._finalize_task is not None:
                self._finalize_task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await self._finalize_task
            # Every socket recovery and in-flight abort belongs to this
            # engine. Join them before the audio store and models close.
            if self._subtitle_task is not None:
                self._subtitle_cancel.set()
                # Do not cancel the executor-backed job: storage leases must
                # outlive its actual native decoder and converted-file reader.
                await asyncio.gather(self._subtitle_task, return_exceptions=True)
            pending_jobs = [task for task in (
                self._cancel_active_task, self._reprocess_task, self._format_task,
                *self._interrupted_tasks, *self._cancel_confirm_tasks,
            ) if task is not None]
            for task in pending_jobs:
                task.cancel()
            if pending_jobs:
                await asyncio.gather(*pending_jobs, return_exceptions=True)
            if self._final_ack_tasks:
                await asyncio.gather(*self._final_ack_tasks.values(), return_exceptions=True)
            # Stop warm-ups before their worker closes below; a wedged one
            # ends when that close kills the worker.
            if self._prewarm_task is not None:
                self._prewarm_cancel.set()
                self._prewarm_task.cancel()
                with contextlib.suppress(asyncio.CancelledError, Exception):
                    await self._prewarm_task
                self._prewarm_task = None
            warming = list(self._warming_sessions)
            for session in warming:
                await self._settle_cleanup_warmup(session)
            self._server.close()
            with contextlib.suppress(asyncio.CancelledError):
                await self._server.wait_closed()
            with contextlib.suppress(FileNotFoundError):
                socket_path.unlink()
            # Normally loader completion leaves only self.cleanup. Keep the
            # identity-deduplicated sweep so an exceptional loader cannot
            # strand a separately published _cleanup_loading instance.
            cleanup_candidates = (self.cleanup, self._cleanup_loading)
            self.cleanup = None
            self._cleanup_loading = None
            closed_cleanup_ids: set[int] = set()
            sweep_cancel: asyncio.CancelledError | None = None
            for cleanup in cleanup_candidates:
                if cleanup is None or id(cleanup) in closed_cleanup_ids:
                    continue
                closed_cleanup_ids.add(id(cleanup))
                close_cleanup_async = getattr(cleanup, "aclose", None)
                if callable(close_cleanup_async):
                    # A failed or cancelled close has still reaped its
                    # worker. Log a failure, hold a cancel until the end, and
                    # go on, so the other engine closes and shutdown ends.
                    try:
                        await close_cleanup_async()
                    except asyncio.CancelledError as exc:
                        sweep_cancel = exc
                    except Exception:
                        log.exception("cleanup engine close failed during shutdown")
                else:
                    close_cleanup = getattr(cleanup, "close", None)
                    if callable(close_cleanup):
                        close_cleanup()
            wedged = [
                session.cleanup_warmup
                for session in warming
                if session.cleanup_warmup is not None and not session.cleanup_warmup.done()
            ]
            if wedged:
                await asyncio.wait(wedged, timeout=CLEANUP_WARMUP_SETTLE_S)
            # Executor cancellation is not thread cancellation. Settle real
            # STT work before releasing native handles and its owning thread.
            if self._stt_pending:
                await asyncio.wait(self._stt_pending)
            await self._close_stt_backend(self.stt)
            if self._keyboard_backend is not None and self._keyboard_backend is not self.stt:
                await self._close_stt_backend(self._keyboard_backend)
            if self._reprocess_backend is not None and self._reprocess_backend is not self.stt:
                await self._close_stt_backend(self._reprocess_backend)
            self._stt_executor.shutdown(wait=False)
            log.info("engine shut down")
            if retry_cancel is not None:
                raise retry_cancel
            if sweep_cancel is not None:
                raise sweep_cancel

    async def _watch_parent(self) -> None:
        if self.parent_pid is None:
            return
        while True:
            await asyncio.sleep(PARENT_POLL_S)
            if not _pid_alive(self.parent_pid):
                if self.writer is None:
                    log.info("parent pid %d gone and no client — exiting", self.parent_pid)
                    self.shutdown.set()
                    return
                log.warning("parent pid %d gone; will exit when client disconnects", self.parent_pid)

    async def _on_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        # The Swift app owns the single control connection. A diagnostic or
        # stray same-user client must never evict it mid-dictation: reject the
        # newcomer and leave the active session untouched. Once the owner
        # disconnects, its handler clears `self.writer` and normal reconnects
        # are accepted by the next call.
        if self.writer is not None:
            log.warning("additional client rejected; active client retained")
            try:
                writer.write(protocol.encode_json({
                    "event": "error",
                    "message": "Engine already has an active client",
                    "fatal": True,
                }))
                await writer.drain()
            except (ConnectionResetError, BrokenPipeError):
                pass
            finally:
                writer.close()
                with contextlib.suppress(Exception):
                    await writer.wait_closed()
            return

        self._model_notifications.clear()
        self._client_gen += 1
        gen = self._client_gen
        self.writer = writer
        log.info("client %d connected", gen)
        ready_task: asyncio.Task | None = None
        try:
            await self._publish_downloads(force=True)
            ready_task = asyncio.create_task(self._client_ready(gen, writer))
            while True:
                try:
                    frame_type, payload = await protocol.read_frame(reader)
                except (asyncio.IncompleteReadError, ConnectionResetError):
                    break
                except protocol.ProtocolError as exc:
                    # Framing desync is unrecoverable on this connection.
                    await self._send({"event": "error", "message": str(exc), "fatal": True})
                    break
                await self._dispatch(frame_type, payload)
        except Exception:
            log.exception("client handler error")
        finally:
            if ready_task is not None:
                ready_task.cancel()
                await asyncio.gather(ready_task, return_exceptions=True)
            if self._ready_client_gen == gen:
                self._ready_client_gen = None
            await self._client_cleanup(writer)
            log.info("client %d disconnected", gen)
            if self.parent_pid is not None and not _pid_alive(self.parent_pid):
                log.info("client gone and parent pid dead — exiting")
                self.shutdown.set()

    async def _client_ready(self, gen: int, writer: asyncio.StreamWriter) -> None:
        await self.stt_ready.wait()
        # A newer client can replace this one while both handlers are
        # waiting for the speech model. A superseded handler must not send
        # its ready frame through the new client's writer or overwrite the
        # generation that owns the later setup-complete event.
        if gen != self._client_gen or self.writer is not writer:
            return
        setup_complete_at_ready = self.setup_complete
        await self._send(
            {
                "event": "ready",
                "stt_model": self.stt.model_id,
                "cleanup_model": self.config.cleanup_model if self.config.cleanup_enabled else None,
                "version": __version__,
                "setup_complete": setup_complete_at_ready,
                "reprocess_jobs": [{"request_id": key, "audio": audio}
                                   for key, audio in self._reprocess_leases.items()],
            }
        )
        self._ready_client_gen = gen
        if setup_complete_at_ready:
            # The ready frame already carried the completion snapshot; do
            # not leave a redundant event queued behind it.
            self._setup_complete_sent_gen = gen
        await self._send_setup_complete_if_ready(gen)
        pending = self.audio.pending_interrupted() if self.config.save_audio else ()
        if self._finalizing_session_id is not None:
            # The old socket may have gone away while finalization still
            # owns this spool. Only a process crash makes it interrupted.
            pending = tuple(session for session in pending
                            if session != self._finalizing_session_id)
        if pending:
            task = asyncio.create_task(self._emit_interrupted(pending, gen, writer))
            self._interrupted_tasks.add(task)
            task.add_done_callback(self._interrupted_tasks.discard)

    async def _client_cleanup(self, writer: asyncio.StreamWriter) -> None:
        """Tear down one connection. Only aborts the session it still owns:
        a displaced old handler must never discard a session the new client
        started (reconnect race)."""
        if self.writer is writer:
            self._model_notifications.clear()
            self.writer = None
            # An admitted start may still be waiting for STT. Stop that task
            # before it can publish a session owned by a closed connection.
            if self._start_task is not None:
                self._start_task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await self._start_task
                self._start_task = None
                self._start_session_id = None
                self._start_context = {}
            self._discard_pending_segments()
        with contextlib.suppress(Exception):
            writer.close()
        session = self.session
        if session is not None and session.owner is writer:
            await self._abort_session("client disconnected")

    async def _emit_interrupted(
        self, sessions: tuple[str, ...], gen: int, writer: asyncio.StreamWriter,
    ) -> None:
        recovered = await asyncio.to_thread(self.audio.recover_interrupted, sessions)
        if gen != self._client_gen or self.writer is not writer:
            return
        for item in recovered:
            self._recoverable_sessions.add(item.session)
            await self._send({
                "event": "interrupted_dictation",
                "session": item.session,
                "audio": item.audio,
                "duration_s": item.duration_s,
            })

    async def _send(self, obj: dict[str, Any]) -> None:
        writer = self.writer
        if writer is None:
            return
        try:
            writer.write(protocol.encode_json(obj))
            await writer.drain()
        except (ConnectionResetError, BrokenPipeError):
            log.warning("client write failed (disconnected)")

    async def _error(self, message: str, session: str | None = None) -> None:
        log.warning("error event: %s", message)
        evt: dict[str, Any] = {"event": "error", "message": message}
        if session:
            evt["session"] = session
        await self._send(evt)

    async def _reprocess_failed(
        self, msg: dict[str, Any], error: str, code: str = "failed"
    ) -> None:
        evt: dict[str, Any] = {
            "event": "reprocess_failed", "error": error, "code": code,
        }
        if msg.get("id") is not None:
            evt["id"] = msg.get("id")
        await self._send(evt)

    async def _reject_adoption(self, msg: dict[str, Any]) -> None:
        # A bare error leaves job consumers pending. Echo the existing job or
        # session identity so each caller can settle its rejected request.
        command = msg["cmd"]
        error = "busy adopting a model"
        if command == "start":
            await self._error(error, msg.get("session"))
            return
        if command == "reprocess":
            await self._reprocess_failed(msg, error, "busy")
            if isinstance(msg.get("request_id"), str):
                await self._send({"event": "reprocess_activity", "request_id": msg["request_id"], "active": False})
            return
        if command == "meeting_subtitles":
            await self._send({"event": "meeting_subtitles_failed", "id": msg.get("id"),
                "meeting_id": msg.get("meeting_id"), "error": error, "code": "busy"})
            if isinstance(msg.get("id"), str) and msg["id"] not in self._reprocess_leases:
                await self._send({"event": "reprocess_activity", "request_id": msg["id"], "active": False})
            return
        events = {"transcribe_file": "transcribe_failed", "edit_text": "edit_failed",
                  "action_start": "action_failed", "action_observe": "action_failed",
                  "meeting_transcribe": "meeting_transcribe_failed",
                  "meeting_notes": "meeting_notes_failed"}
        event = {"event": events[command], "id": msg.get("id"), "error": error}
        if command != "transcribe_file":
            event["code"] = "busy"
        if command in ("meeting_transcribe", "meeting_notes"):
            meeting = msg.get("meeting_id")
            event["meeting_id"] = meeting if isinstance(meeting, str) else ""
        if command == "meeting_transcribe":
            event["speaker"] = msg.get("speaker")
        await self._send(event)

    # ---------------- dispatch ----------------

    async def _dispatch(self, frame_type: int, payload: bytes) -> None:
        if frame_type == protocol.FRAME_AUDIO:
            if self.shutdown.is_set():
                return
            if self._pending_segments:
                tail = self._pending_segments[-1]
                try:
                    chunk = pcm_from_payload(payload)
                except ValueError as exc:
                    await self._error(f"bad audio frame: {exc}", tail["session"])
                    return
                limit = int(self.config.max_recording_s * SAMPLE_RATE)
                if tail["stop_msg"] is None and tail["samples"] < limit:
                    chunk = chunk[:limit - tail["samples"]]
                    tail["audio"].append(chunk.tobytes())
                    tail["samples"] += len(chunk)
                    if tail["spool"] is not None and not tail["spool"].append(chunk):
                        tail["spool"].close()
                        tail["spool"] = None
                return
            if self._start_task is not None:
                # Start can wait for one recovery window. Keep incoming PCM
                # behind that admission fence, capped by recording duration.
                try:
                    chunk = pcm_from_payload(payload)
                except ValueError as exc:
                    await self._error(f"bad audio frame: {exc}", self._start_session_id)
                    return
                limit = int(self.config.max_recording_s * SAMPLE_RATE)
                if self._start_stop is None and self._start_audio_samples < limit:
                    # Store only admitted samples; the spool and drain must see the same cap.
                    chunk = chunk[:limit - self._start_audio_samples]
                    self._start_audio.append(chunk.tobytes())
                    self._start_audio_samples += len(chunk)
                    if self._start_spool is not None and not self._start_spool.append(chunk):
                        self._start_spool.close()
                        self._start_spool = None
                return
            await self._on_audio(payload)
            return
        if frame_type != protocol.FRAME_JSON:
            await self._error(f"unknown frame type 0x{frame_type:02x}")
            return
        try:
            msg = json.loads(payload.decode("utf-8"))
            if not isinstance(msg, dict):
                raise ValueError("control frame is not a JSON object")
        except (ValueError, UnicodeDecodeError) as exc:
            await self._error(f"malformed control frame: {exc}")
            return
        cmd = msg.get("cmd")
        if self.shutdown.is_set():
            if cmd == "set_model":
                await self._cmd_set_model(msg, wait=False)
            else:
                await self._error("engine shutting down", msg.get("session"))
            return
        if self._adopting and cmd in (
                "start", "reprocess", "transcribe_file", "meeting_transcribe",
                "edit_text", "action_start", "action_observe", "meeting_notes", "meeting_subtitles"):
            await self._reject_adoption(msg)
            return
        try:
            if cmd == "start":
                if self._start_task is not None or self._pending_segments:
                    await self._error("busy starting a dictation", msg.get("session"))
                else:
                    self._start_session_id = str(msg.get("session") or uuid.uuid4())
                    msg["session"] = self._start_session_id
                    ctx = msg.get("context")
                    self._start_context = copy.deepcopy(ctx) if isinstance(ctx, dict) else {}
                    if self.config.save_audio:
                        self._start_spool = self.audio.begin_active(self._start_session_id)
                    self._start_task = asyncio.create_task(self._start_and_drain(msg))
            elif cmd == "split":
                await self._cmd_split(msg)
            elif cmd == "stop":
                if (self._pending_segments
                        and self._pending_segments[-1]["session"] == msg.get("session")
                        and self._pending_segments[-1]["stop_msg"] is None):
                    self._pending_segments[-1]["stop_msg"] = msg
                elif self._start_task is not None and msg.get("session") == self._start_session_id:
                    self._start_stop = msg
                    bound = self._reprocess_window_bound_s if self._reprocessing else None
                    if self._start_wait_deadline is not None or bound is not None:
                        # Give the app longer than the engine's remaining wait.
                        remaining = (max(0.0, self._start_wait_deadline - time.monotonic())
                                     if self._start_wait_deadline is not None else bound)
                        await self._send({
                            "event": "finalize_started", "session": self._start_session_id,
                            "stall_after_s": remaining + STALL_MARGIN_S,
                        })
                else:
                    await self._cmd_stop(msg)
            elif cmd == "cancel":
                if await self._cancel_pending_segment(msg.get("session")):
                    pass
                elif self._start_task is not None and msg.get("session") == self._start_session_id:
                    if self._starting_session is not None:
                        self._starting_session.admission_cancel.set()
                    self._start_task.cancel()
                    self._start_audio.clear()
                    self._start_audio_samples = 0
                    self._start_stop = None
                    self._start_wait_deadline = None
                    if self._start_spool is not None:
                        self.audio.discard_active(self._start_spool)
                        self._start_spool = None
                    self._start_task = None
                    self._start_session_id = None
                    self._recovery_paused = False
                    self._start_next_recovery()
                    if self.session is not None and self.session.id == msg.get("session"):
                        asyncio.create_task(self._cmd_cancel(msg))
                    else:
                        await self._send({"event": "cancelled", "session": msg.get("session")})
                elif self._start_task is not None:
                    log.debug("ignored cancel for %r while %r is active",
                              msg.get("session"), self._start_session_id)
                else:
                    await self._cmd_cancel(msg)
            elif cmd == "interrupt":
                await self._cmd_interrupt(msg)
            elif cmd == "ack_interrupted":
                await self._cmd_ack_interrupted(msg)
            elif cmd == "ack_final":
                await self._cmd_ack_final(msg)
            elif cmd == "ping":
                await self._send({"event": "pong", "ts": time.time()})
            elif cmd == "warm":
                await self._cmd_warm(msg)
            elif cmd == "status":
                await self._cmd_status()
            elif cmd == "reload_config":
                self.config.reload()
                # Whisper reads `language` at transcribe time; propagate the
                # (possibly changed) setting without reloading the backend.
                if (self.session is None and not self._finalizing and not self._starting
                        and not self._stt_pending and hasattr(self.stt, "language")):
                    self.stt.language = self.config.language
                if not self.config.cleanup_enabled:
                    self._schedule_action_cleanup()
                await self._send({"event": "config_reloaded"})
            elif cmd == "download_status":
                await self._publish_downloads(force=True)
            elif cmd == "remove_model":
                await self._cmd_remove_model(msg)
            elif cmd in ("retry_download", "restart_download"):
                # Retry can await worker reaping; it must not hold the reader.
                task = asyncio.create_task(self._cmd_download_retry(msg))
                self._adoption_jobs.add(task)
                task.add_done_callback(self._model_job_done)
            elif cmd == "set_model":
                await self._cmd_set_model(msg, wait=False)
            elif cmd == "reprocess":
                await self._cmd_reprocess(msg)
            elif cmd == "transcribe_file":
                await self._cmd_transcribe_file(msg)
            elif cmd == "transcribe_cancel":
                requested = msg.get("id")
                if self._file_transcribe_job_id is not None and (
                    requested is None or requested == self._file_transcribe_job_id
                ):
                    self._transcribe_cancel = True
                    self._transcribe_preempt.set()
            elif cmd == "meeting_subtitles":
                await self._cmd_meeting_subtitles(msg)
            elif cmd == "meeting_subtitles_cancel":
                if msg.get("id") == self._subtitle_job_id:
                    self._subtitle_cancel.set()
            elif cmd == "meeting_transcribe":
                await self._cmd_meeting_transcribe(msg)
            elif cmd == "meeting_transcribe_cancel":
                requested = msg.get("id")
                if self._meeting_transcribe_job_id is not None and (
                    requested is None or requested == self._meeting_transcribe_job_id
                ):
                    self._meeting_transcribe_cancel = True
                    self._meeting_convert_cancel.set()
            elif cmd in ("format_text", "test_mode"):
                await self._cmd_format_text(msg)
            elif cmd == "test_dictionary":
                await self._cmd_test_dictionary(msg)
            elif cmd == "detect_cleanup_backends":
                await self._cmd_detect_cleanup_backends(msg)
            elif cmd == "benchmark_cleanup":
                await self._cmd_benchmark_cleanup(msg)
            elif cmd == "format_text_cancel":
                if (self._format_request_id is not None
                        and msg.get("request_id") == self._format_request_id):
                    self._edit_cancel.set()
            elif cmd == "edit_text":
                await self._cmd_edit_text(msg)
            elif cmd == "edit_cancel":
                if self._editing:
                    self._edit_cancel.set()
            elif cmd == "action_start":
                await self._cmd_action_start(msg)
            elif cmd == "action_observe":
                await self._cmd_action_observe(msg)
            elif cmd == "action_end":
                requested = msg.get("id")
                if (isinstance(requested, str) and requested
                        and requested == self._action_id
                        and self._drop_action_session(requested)):
                    self._schedule_action_cleanup()
            elif cmd == "action_cancel":
                requested = msg.get("id")
                matches = (
                    self._action_session is None
                    or requested is None
                    or requested == self._action_id
                )
                if matches:
                    if self._planning:
                        self._action_cancel.set()
                    if self._drop_action_session(requested):
                        self._schedule_action_cleanup()
            elif cmd == "meeting_notes":
                await self._cmd_meeting_notes(msg)
            elif cmd == "meeting_notes_cancel":
                requested = msg.get("id")
                if self._meeting_notes_job_id is not None and (
                    requested is None or requested == self._meeting_notes_job_id
                ):
                    self._meeting_notes_cancel = True
                    self._meeting_notes_preempt.set()
            else:
                await self._error(f"unknown command: {cmd!r}")
        except Exception as exc:  # noqa: BLE001 — commands must never crash the engine
            log.exception("command %r failed", cmd)
            await self._error(f"command {cmd!r} failed: {exc}")

    # ---------------- session state machine ----------------

    async def _start_and_drain(self, msg: dict[str, Any]) -> None:
        keep_spool = False
        try:
            keep_spool = await self._cmd_start(msg)
            while self._start_audio and self.session is not None:
                frames, self._start_audio = self._start_audio, []
                for payload in frames:
                    await self._on_audio(payload, already_archived=True)
            if self._start_stop is not None and self.session is not None:
                await self._cmd_stop(self._start_stop)
        except asyncio.CancelledError:
            # A disconnected client may have spoken while admission waited.
            keep_spool = True
            raise
        except Exception:
            log.exception("deferred start failed")
            await self._error("start failed", msg.get("session"))
        finally:
            if self._start_task is asyncio.current_task():
                # A cancelled older start cannot dispose a newer take's state.
                if self._start_spool is not None:
                    if keep_spool:
                        # Recovery refusal survives the app's engine restart.
                        self._start_spool.close()
                    else:
                        # Every other refusal owns no recoverable dictation.
                        self.audio.discard_active(self._start_spool)
                    self._start_spool = None
                self._start_audio.clear()
                self._start_audio_samples = 0
                self._start_stop = None
                self._start_wait_deadline = None
                self._start_task = None
                self._start_session_id = None
                self._start_context = {}

    async def _cmd_start(self, msg: dict[str, Any]) -> bool:
        if not self.stt_ready.is_set() or self._adopting or self._stt_quarantined:
            await self._error("speech model is not ready", msg.get("session"))
            return False
        # An acknowledged Esc may still be draining a slow STT call. Reset
        # that backend before admitting a new session onto its one thread.
        if self._cancel_active_task is not None:
            await asyncio.shield(self._cancel_active_task)
        await self._await_cancelled_finalize()
        if self._finalizing:
            await self._error(
                "busy finalizing the previous dictation", msg.get("session"))
            return False
        if self._reprocessing:
            bound = self._reprocess_window_bound_s
            if bound is None:
                await self._error(
                    "busy reprocessing a clip — try again in a moment",
                    msg.get("session"))
                return False
            self._recovery_paused = True
            self._reprocess_preempt.set()
            task = self._reprocess_task
            if task is not None:
                self._start_wait_deadline = time.monotonic() + bound
                try:
                    await asyncio.wait_for(asyncio.shield(task), bound)
                except asyncio.TimeoutError:
                    await self._send({
                        "event": "error", "message": "busy recovering",
                        "session": msg.get("session"),
                        "recovering_id": self._reprocess_id,
                    })
                    return True
                finally:
                    if self._start_task is asyncio.current_task():
                        self._start_wait_deadline = None
        self._idle_since = None
        self._cancel_action_cleanup()
        # Explicit-mode file cleanup uses the same writing model as foreground
        # dictation. Stop it between tokens and retry the exact chunk later.
        self._transcribe_preempt.set()
        if self._editing:
            # An in-flight voice edit is sub-second and preemptible: cancel it
            # (the cleanup loop checks the event between tokens) and wait
            # briefly instead of refusing — the dictation hotkey always wins.
            self._edit_cancel.set()
            for _ in range(20):
                if not self._editing:
                    break
                await asyncio.sleep(0.1)
            if self._editing:
                # The wedge-restart backstop will catch a truly stuck worker;
                # log so the rare fall-through is visible rather than silent.
                log.warning("edit did not yield within 2s of a dictation start")
        if self._planning:
            # Same contract as an edit: an action plan is a short foreground
            # model job, and pressing the dictation hotkey abandons it.
            self._action_cancel.set()
            for _ in range(20):
                if not self._planning:
                    break
                await asyncio.sleep(0.1)
            if self._planning:
                log.warning("action plan did not yield within 2s of a dictation start")
        # Fence the transcribe-file job out for the WHOLE start sequence:
        # start_session below queues behind any in-flight file chunk on the
        # single STT executor, and self.session isn't published until it
        # returns — without this flag the job would slip its next chunk in
        # between and wipe the just-started live stream (review P0).
        self._starting = True
        starting_owner = object()
        self._starting_owner = starting_owner
        session: Session | None = None
        if self._start_task is asyncio.current_task():
            route = (msg.get("context") or {}).get("keyboard_route") if isinstance(msg.get("context"), dict) else None
            cold_route = isinstance(route, dict) and route.get("model") != self.stt.model_id
            self._start_wait_deadline = time.monotonic() + ((600.0 + _STT_LOAD_S) if cold_route else _STT_LOAD_S)
        # A dictation owns the machine: lift the batch-job Darwin-background
        # demotion right now, before any model work queues behind it.
        self._refresh_batch_priority()
        # Background note generation yields immediately; its cleanup worker
        # sees this event between output tokens, then the note job retries the
        # same chunk after dictation releases the model.
        self._meeting_notes_preempt.set()
        try:
            if self.session is not None:
                log.warning("start while session %s active — discarding it", self.session.id)
                await self._abort_session("superseded by new start")
            # A timed-out cleanup may be reaping or warming a replacement.
            # Finish/cancel that optional recovery before live STT starts, then
            # hold future warm-up until finalize/abort releases the machine.
            await self._defer_cleanup_recovery()
            # A warm-up that outlived its final would hold the cleanup worker
            # into this dictation's first cleanup: stop it and wait for it.
            for warming in list(self._warming_sessions):
                await self._settle_cleanup_warmup(warming)
            # A dictation owns the machine: stop any pending idle mining right now,
            # AND preempt an in-flight mining generation on the cleanup thread
            # (task cancellation alone can't reach the executor).
            if self._miner_task is not None:
                self._miner_task.cancel()
            self._mine_cancel.set()
            session_id = str(msg.get("session") or uuid.uuid4())
            context = msg.get("context") or {}
            if not isinstance(context, dict):
                context = {}
            session = Session(session_id, context, owner=self.writer)
            self._starting_session = session
            await self._bind_keyboard_route(session)
            if self._start_task is None and self.config.save_audio:
                session.spool = self.audio.begin_active(session_id)
            if self._start_task is asyncio.current_task():
                self._start_wait_deadline = time.monotonic() + _STT_LOAD_S
            started = await self._stt_call(self._begin_session_backend, session)
            if not started:
                return False
            if self._start_spool is not None:
                session.spool = self._start_spool
                self._start_spool = None
            session.feeder = asyncio.create_task(self._feed_loop(session))
            self.session = session
            if getattr(session, "route_event", None) is not None:
                await self._send(session.route_event)
        finally:
            if session is not None and self.session is not session:
                session.admission_cancel.set()
                await self._rollback_admission(session)
                if session.spool is not None:
                    self.audio.discard_active(session.spool)
                    session.spool = None
            if self._starting_owner is starting_owner:
                self._starting_owner = None
                self._starting_session = None
                self._starting = False
                if self._start_task is asyncio.current_task():
                    self._start_wait_deadline = None
                if self.session is None:
                    self._resume_cleanup_recovery()
                    self._recovery_paused = False
                    self._start_next_recovery()
        log.info(
            "session %s started (bundle_id=%s app=%s mode=%s)",
            session_id,
            context.get("bundle_id"),
            context.get("app_name"),
            context.get("mode"),
        )
        return False

    def _session_stt(self, session: Session) -> STTBackend:
        return getattr(session, "backend", None) or self.stt

    def _session_config(self, session: Session) -> Config:
        return getattr(session, "config_snapshot", None) or self.config

    def _begin_session_backend(self, session: Session) -> bool:
        """One STT-executor transaction, after any batch decode has finished."""
        if session.admission_cancel.is_set():
            return False
        backend = self._session_stt(session)
        previous = self._backend_session_owners.get(id(backend))
        if previous is not None and previous.admission_cancel.is_set():
            self._finish_session_backend(previous, rollback=True, reset=True)
        fields = ("language", "initial_prompt", "hotwords", "windowed_finalize", "preview_enabled")
        session.previous_backend_settings = {key: getattr(backend, key) for key in fields if hasattr(backend, key)}
        session.backend_released = False
        self._backend_session_owners[id(backend)] = session
        try:
            if hasattr(backend, "language"):
                backend.language = self._session_config(session).language
            if hasattr(backend, "windowed_finalize"):
                backend.windowed_finalize = True
            backend.initial_prompt = session.admission_glossary
            if hasattr(backend, "set_vocabulary"):
                config = self._session_config(session)
                ctx = session.context
                backend.set_vocabulary(self._session_hotwords(
                    config,
                    formatting.resolve_mode(config, ctx.get("bundle_id"), ctx.get("mode"),
                                            session.start_entities),
                    session.start_entities))
            if hasattr(backend, "preview_enabled"):
                backend.preview_enabled = (session.context.get("stream_typing") is True
                                           or session.context.get("preview_only") is True)
            backend.start_session()
        except BaseException:
            self._finish_session_backend(session, rollback=True, reset=True)
            raise
        if session.admission_cancel.is_set():
            self._finish_session_backend(session, rollback=True, reset=True)
            return False
        return True

    def _finish_session_backend(self, session: Session, rollback: bool = False, reset: bool = False) -> None:
        """STT-executor-only restoration, guarded against a newer admission."""
        backend = self._session_stt(session)
        if self._backend_session_owners.get(id(backend)) is not session:
            session.backend_released = True
            return
        try:
            if reset:
                with contextlib.suppress(Exception):
                    backend.reset()
            for key, value in getattr(session, "previous_backend_settings", {}).items():
                setattr(backend, key, value)
            if not rollback:
                # These flags belong only to a live take, even if a backend
                # exposes them lazily after admission. Never leave batch
                # decode in the live-window or optional-preview mode.
                if hasattr(backend, "windowed_finalize"):
                    backend.windowed_finalize = False
                if hasattr(backend, "preview_enabled"):
                    backend.preview_enabled = False
                if backend is self.stt and hasattr(backend, "language"):
                    backend.language = self.config.language
        finally:
            self._backend_session_owners.pop(id(backend), None)
            session.backend_released = True

    async def _rollback_admission(self, session: Session) -> None:
        # Cancelled awaits do not cancel executor work. Join a guarded rollback.
        task = asyncio.create_task(self._stt_call(self._finish_session_backend, session, True, True))
        while not task.done():
            try:
                await asyncio.shield(task)
            except asyncio.CancelledError:
                continue
        task.result()

    async def _bind_keyboard_route(self, session: Session) -> None:
        from copy import copy, deepcopy
        session.backend = self.stt
        language = self.config.language
        route = session.context.get("keyboard_route")
        fallback = None
        if self.config.data.get("follow_keyboard_language") is True and isinstance(route, dict):
            requested_language = route.get("language")
            requested_model = route.get("model")
            source = route.get("input_source")
            valid = (isinstance(source, str) and 0 < len(source) <= 512
                     and isinstance(requested_language, str)
                     and 0 < len(requested_language) <= 32
                     and all(c.isascii() and (c.isalpha() or c in "-_") for c in requested_language)
                     and isinstance(requested_model, str) and 0 < len(requested_model) <= 512)
            if valid:
                language = requested_language.split("-")[0].split("_")[0].lower()
                if requested_model != self.stt.model_id:
                    cached = self._keyboard_backend
                    path = await asyncio.to_thread(models.cached_model_path, requested_model)
                    if path is None:
                        fallback = "The keyboard's speech model is not installed. Using your selected model."
                    else:
                        try:
                            if cached is None or cached.model_id != requested_model:
                                candidate = create_backend(requested_model, language)
                                try:
                                    await self._load_stt_local(candidate, path, installed_only=True)
                                except BaseException:
                                    await self._close_stt_backend(candidate)
                                    raise
                                self._keyboard_backend = candidate
                                if cached is not None:
                                    await self._close_stt_backend(cached)
                                cached = candidate
                            session.backend = cached
                        except Exception:
                            fallback = "The keyboard's speech model could not load. Using your selected model."
                            log.warning("keyboard speech model could not load", exc_info=True)
                if fallback is not None:
                    language = self.config.language
                session.route_event = {"event": "session_route", "session": session.id,
                                       "model": session.backend.model_id, "language": language,
                                       **({"fallback": fallback} if fallback else {})}
            else:
                session.route_event = {"event": "session_route", "session": session.id,
                                       "model": self.stt.model_id, "language": language,
                                       "fallback": "The keyboard language rule is invalid. Using your selected model."}
        session.admission_glossary = self._glossary(
            session.start_entities,
            formatting.resolve_mode(self.config, session.context.get("bundle_id"),
                                    session.context.get("mode"), session.start_entities))
        snapshot = copy(self.config)
        snapshot.data = deepcopy(self.config.data)
        snapshot.data["language"] = language
        snapshot.modes = deepcopy(self.config.modes)
        session.config_snapshot = snapshot

    async def _watch_idle_memory(self) -> None:
        while not self.shutdown.is_set():
            await asyncio.sleep(5)
            try:
                await self._idle_memory_step()
            except Exception:
                log.debug("idle memory cleanup skipped", exc_info=True)

    async def _idle_memory_step(self) -> None:
        if (self.config.memory_policy != "save_memory" or not self._cleanup_model_is_idle()
                or self._adopting or self._stt_pending or self._cleanup_load_lock.locked()):
            self._idle_since = None
            return
        cleanup = self.cleanup
        if cleanup is None or not getattr(cleanup, "loaded", False):
            self._idle_since = None
            return
        now = self._clock()
        if self._idle_since is None:
            self._idle_since = now
            return
        if now - self._idle_since < self.config.cleanup_idle_minutes * 60:
            return
        hibernate = getattr(cleanup, "hibernate", None)
        if callable(hibernate) and self._cleanup_model_is_idle():
            await hibernate()
        self._idle_since = None

    @staticmethod
    def _cleanup_stall_s() -> float:
        # A seam may retry once without context. Count both queue waits,
        # hard watchdog graces, response grace, and warm-up before one piece.
        attempt = (QUEUE_TIMEOUT_S + TIMEOUT_CEILING_MS / 1000.0
                   + HARD_TIMEOUT_GRACE_S + CLEANUP_RESPONSE_GRACE_S)
        return max(STALL_FLOOR_S, CLEANUP_WARMUP_WAIT_S + 2 * attempt + STALL_MARGIN_S)

    @staticmethod
    def _cleanup_load_stall_s() -> float:
        # A cold worker may time out during load and retry before the first
        # bounded cleanup call. Announce that complete path before it starts.
        return CleanupProcess.load_bound_s() + Engine._cleanup_stall_s()

    @staticmethod
    def _recovery_stall_s() -> float:
        return max(STALL_FLOOR_S, PIECE_RECOVERY_WAIT_MAX_S + STALL_MARGIN_S)

    @staticmethod
    def _stt_stall_s(samples: int) -> float:
        # One heavy call owns this much audio; slow hardware gets the full
        # margin regardless of previews or speechless spans before it.
        step_s = max(0, samples) / SAMPLE_RATE
        return max(STALL_FLOOR_S, _STALL_REALTIME_MARGIN * step_s)

    def _next_stt_samples(self, session: Session) -> int:
        # The backend owns the authoritative span for its next heavy call.
        if session.current_feed_samples:
            return session.current_feed_samples
        if session.stt_processed_samples < session.samples:
            return self._session_stt(session).pending_decode_samples()
        return self._session_stt(session).finalize_decode_samples()

    async def _emit_partial(self, session: Session, partial: str | None) -> None:
        """Send one current-session partial, shared by stream and preview lanes."""
        state = getattr(self._session_stt(session), "last_preview_state", None)
        confirmed = state.confirmed.strip() if state is not None else None
        tentative = state.tentative.strip() if state is not None else ""
        raw = (" ".join(part for part in (confirmed, tentative) if part)
               if state is not None else (partial or "").strip())
        if not raw or (raw, confirmed, tentative) == (
            session.last_raw_partial, session.preview_confirmed, session.preview_tentative
        ):
            return
        if confirmed is not None and session.preview_confirmed is not None:
            previous = session.preview_confirmed.split()
            current = confirmed.split()
            key = lambda word: word.casefold().strip(".,!?;:")
            if [key(word) for word in current[:len(previous)]] != [key(word) for word in previous]:
                self._cancel_live_cleanup(session)
        session.last_raw_partial = raw
        session.preview_confirmed = confirmed
        session.preview_tentative = tentative
        await self._emit_projected_partial(session)
        self._start_live_cleanup(session)

    async def _emit_projected_partial(self, session: Session) -> None:
        """Publish cleaned confirmed words and the immediately visible draft."""
        if not session._partials_enabled or session.cancelled or self.session is not session:
            return
        cleaned: list[str] = []
        for task in session.chunk_tasks:
            if (not task.done() or task.cancelled() or task.exception() is not None
                    or not isinstance(task.result(), _ChunkResult)):
                break
            cleaned.append(task.result().text)
        confirmed = _project_partial(
            session.last_raw_partial, session.chunk_raws, cleaned,
            confirmed=session.preview_confirmed,
            live_cleaned_raw_words=session.live_cleaned_raw_words,
            live_cleaned_text=session.live_cleaned_text,
        )
        tentative = session.preview_tentative
        text = " ".join(part for part in (confirmed, tentative) if part)
        state = (text, confirmed, tentative)
        if not text or state == session.last_partial_state:
            return
        session.last_partial = text
        session.last_partial_state = state
        await self._send({"event": "partial", "session": session.id, "text": text,
                          "confirmed": confirmed, "tentative": tentative})

    def _native_stream_request(self, session: Session, raw: str):
        """Resolve student controls without rewriting the model's raw input."""
        config = self._session_config(session)
        ctx = session.context
        mode = formatting.resolve_mode(config, ctx.get("bundle_id"), ctx.get("mode"),
                                       session.start_entities)
        category = formatting.category_for_bundle(ctx.get("bundle_id"))
        use_llm = config.cleanup_enabled and mode.formatting != "off" and mode.steps is None
        prompt = session.stream_prompt or formatting.build_system_prompt(
            mode, config, ctx.get("app_name"), category, session.start_entities)
        # Live display text must follow the same script intent as the final.
        romanize = use_llm and config.romanize_output and formatting.is_mostly_non_latin(raw)
        gate = formatting.GateResult(
            mode, category, use_llm, "llm" if use_llm else "formatting_off", raw, prompt,
            config.replacements_for(mode),
            romanize=romanize, rewrite=formatting.allows_rewrite(mode),
            examples=tuple(mode.examples) if mode.formatting != "off" else (),
        )
        context = build_native_context(
            gate, config, raw, app_name=ctx.get("app_name"), entities=session.start_entities)
        return gate, context

    @staticmethod
    def _cancel_live_cleanup(session: Session) -> None:
        session.live_clean_cancel.set()
        session.live_clean_generation += 1
        if session.live_clean_task is not None:
            session.live_clean_task.cancel()
        session.live_cleaned_raw_words = 0
        session.live_cleaned_text = ""

    def _start_live_cleanup(self, session: Session) -> None:
        cleanup = self.cleanup
        if (self.session is not session or session.cancelled or not session._partials_enabled
                or session.preview_confirmed is None or session.streaming_disabled
                or not self._session_config(session).streaming_cleanup
                or not isinstance(cleanup, NativeCleanupRouter)
                or not cleanup.native_enabled or not cleanup.loaded
                or (session.live_clean_task is not None and not session.live_clean_task.done())
                or any(not task.done() for task in session.chunk_tasks)):
            return
        committed = sum(len(chunk.split()) for chunk in session.chunk_raws)
        words = session.preview_confirmed.split()[committed + session.live_cleaned_raw_words:]
        if not words:
            return
        boundaries = [i + 1 for i, word in enumerate(words) if word.endswith((".", "?", "!"))]
        if len(words) >= 3 and words[-1].endswith((".", "?", "!")):
            count = len(words)
        elif len(words) >= 12:
            count = boundaries[-1] if boundaries else len(words)
        else:
            return
        raw = " ".join(words[:count])
        gate, context = self._native_stream_request(session, raw)
        # Transliteration fails the display path's divergence guard; the
        # final pass romanizes the whole text instead.
        if context is None or gate.romanize:
            return
        cancel = threading.Event()
        session.live_clean_cancel = cancel
        generation = session.live_clean_generation
        offset = session.live_cleaned_raw_words
        session.live_clean_task = asyncio.create_task(self._run_live_cleanup(
            session, raw, count, offset, gate.system_prompt or STATIC_SYSTEM_PROMPT,
            context, cancel, generation))

    async def _run_live_cleanup(self, session: Session, raw: str, count: int, offset: int,
                                prompt: str, context: dict, cancel: threading.Event,
                                generation: int) -> None:
        current = asyncio.current_task()
        applied = False
        request = asyncio.create_task(self.cleanup.cleanup_dictation(
            raw, prompt, context, timeout_ms=2500, cancel_event=cancel,
            allowed_terms=context["vocabulary"], copy_draft=not context.get("romanize"),
        ))
        try:
            # Task cancellation must not tear down the native worker and make
            # finalization reload it. Its bounded request observes our own
            # cancellation event; stop never waits for this display task.
            result = await asyncio.shield(request)
            if (result.applied and not cancel.is_set() and self.session is session
                    and not session.cancelled and generation == session.live_clean_generation):
                session.live_cleaned_raw_words = offset + count
                session.live_cleaned_text = _join_chunks([session.live_cleaned_text, result.text])
                applied = True
                await self._emit_projected_partial(session)
        except asyncio.CancelledError:
            cancel.set()
            # Keep ownership until cooperative cancellation releases the
            # router lock, even if stop and segment commit both cancel us.
            while not request.done():
                try:
                    await asyncio.shield(request)
                except asyncio.CancelledError:
                    cancel.set()
                except Exception:
                    break
            with contextlib.suppress(asyncio.CancelledError, Exception):
                request.result()
        except Exception:
            log.exception("live cleanup failed; raw preview remains available")
        finally:
            if session.live_clean_task is current:
                session.live_clean_task = None
            if applied or generation != session.live_clean_generation:
                self._start_live_cleanup(session)

    async def _feed_one(self, session: Session, chunk: np.ndarray) -> None:
        if session.cancelled:  # aborted: drain frames without touching STT
            return
        # Announce the exact next feed span before a quiet boundary triggers
        # a potentially long decode; stop can arrive during that same call.
        session.current_feed_samples = self._session_stt(session).pending_decode_samples() + len(chunk)
        if self._finalizing_session is session:
            await self._send({
                "event": "finalize_progress", "session": session.id,
                "stage": "stt", "completed": session.stt_processed_samples,
                "total": session.samples,
                "stall_after_s": self._stt_stall_s(session.current_feed_samples),
            })
        try:
            started = time.perf_counter()
            partial = await self._stt_call(self._session_stt(session).feed_chunk, chunk)
            session.stt_time_s += time.perf_counter() - started
            session.stt_processed_samples += len(chunk)
            session.stt_decoded_samples = max(
                session.stt_decoded_samples, self._session_stt(session).decoded_samples())
        except Exception:
            log.exception("feed_chunk failed")
            return
        finally:
            session.current_feed_samples = 0
        if self._finalizing_session is session:
            await self._send({
                "event": "finalize_progress", "session": session.id,
                "stage": "stt", "completed": session.stt_processed_samples,
                "total": session.samples,
                "stall_after_s": self._stt_stall_s(
                    self._next_stt_samples(session)),
            })
        # Segment streaming: clean freshly-decoded segments WHILE the user
        # speaks. Any failure only costs the streaming fast path; finalization
        # falls back to whole-text cleanup.
        try:
            for seg in self._session_stt(session).take_new_segments():
                self._on_new_segment(session, seg)
        except Exception:
            log.exception("segment scheduling failed")
            session.streaming_disabled = True
        await self._emit_partial(session, partial)

    async def _feed_loop(self, session: Session) -> None:
        while True:
            chunk = await session.queue.get()
            if chunk is None:
                return
            await self._feed_one(session, chunk)

            # A preview can hold the model thread briefly. Once it releases,
            # catch the backend up to the newest accepted PCM before asking it
            # for another display snapshot. This prevents an obsolete-preview
            # queue on slower devices while socket ingestion remains immediate.
            stop = False
            while True:
                try:
                    queued = session.queue.get_nowait()
                except asyncio.QueueEmpty:
                    break
                if queued is None:
                    stop = True
                    break
                await self._feed_one(session, queued)
            if stop:
                return
            await self._start_preview_if_ready(session)

    async def _start_preview_if_ready(self, session: Session) -> None:
        if session.cancelled or self.session is not session:
            return
        task = session.preview_task
        if task is not None and not task.done():
            return
        take = getattr(self._session_stt(session), "take_preview_request", None)
        decode = getattr(self._session_stt(session), "decode_preview", None)
        if not callable(take) or not callable(decode):
            return
        try:
            request = await self._stt_call(take)
        except Exception:  # optional preview surface must not affect recording
            log.exception("taking preview request failed")
            return
        if request is None or session.cancelled or self.session is not session:
            return
        session.preview_task = asyncio.create_task(
            self._run_preview(session, decode, request)
        )

    async def _run_preview(
        self,
        session: Session,
        decode: Callable[[Any], str | None],
        request: Any,
    ) -> None:
        current = asyncio.current_task()
        try:
            partial = await self._stt_call(decode, request)
            await self._emit_partial(session, partial)
        except asyncio.CancelledError:
            raise
        except Exception:  # noqa: BLE001 — optional preview never kills STT
            log.exception("preview task failed — final transcription remains available")
        finally:
            if session.preview_task is current:
                session.preview_task = None
            # A feed queued behind this decode may have coalesced a newer
            # request. Start it only after the old task fully emitted and only
            # while the same live session still owns the backend.
            if (
                not session.cancelled
                and self.session is session
                and session.queue.empty()
            ):
                await self._start_preview_if_ready(session)

    async def _drain_preview(self, session: Session) -> None:
        task = session.preview_task
        if task is not None:
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task
        session.preview_task = None
        discard = getattr(self._session_stt(session), "discard_preview_request", None)
        if callable(discard):
            with contextlib.suppress(Exception):
                await self._stt_call(discard)

    async def _on_audio(self, payload: bytes, already_archived: bool = False) -> None:
        session = self.session
        if session is None or session.cancelled:
            log.debug("audio frame while idle — dropped (%d bytes)", len(payload))
            return
        try:
            chunk = pcm_from_payload(payload)
        except ValueError as exc:
            await self._error(f"bad audio frame: {exc}", session.id)
            return
        # Accept at most the configured duration. AudioCapture separately
        # caps app-side PCM when socket backpressure delays this reader.
        remaining = max(0, int(self.config.max_recording_s * SAMPLE_RATE) - session.samples)
        chunk = chunk[:remaining]
        if not len(chunk):
            await self._auto_finalize_at_limit(session)
            return
        session.samples += len(chunk)
        # Archive under main's retention policy, then admit the frame without
        # waiting for STT so stop, cancel, and ping stay readable.
        if (session.spool is not None and not already_archived
                and not session.spool.append(chunk)):
            session.spool.close()
            session.spool = None
        session.queue.put_nowait(chunk)
        if session.samples >= self.config.max_recording_s * SAMPLE_RATE:
            await self._auto_finalize_at_limit(session)

    async def _auto_finalize_at_limit(self, session: Session) -> None:
        if self.session is not session:
            return
        limit_s = self.config.max_recording_s
        # Max-duration guard: auto-finalize as if `stop` was received, so a
        # stuck/locked recording can't accumulate audio without bound. Tell the
        # app BEFORE model work so it can stop the microphone and freeze the
        # timer instead of streaming frames the engine must discard.
        log.warning(
            "session %s hit max recording duration (%.0fs) — auto-finalizing",
            session.id,
            limit_s,
        )
        self.session = None
        await self._send({
            "event": "recording_auto_stopped",
            "session": session.id,
            "duration_s": session.samples / SAMPLE_RATE,
            "limit_s": limit_s,
        })
        self._begin_finalize(session, auto_stopped=True)

    async def _drain_feeder(self, session: Session) -> None:
        # Stop is a lossless fence: the sentinel waits behind every accepted
        # frame, including frames queued while Whisper decoded a segment.
        session.queue.put_nowait(None)
        if session.feeder is not None:
            with contextlib.suppress(asyncio.CancelledError):
                await session.feeder

    async def _decode_windows(
        self, session: Session, chunks: list[np.ndarray], prefix: str = "",
    ) -> str:
        """Decode detached live PCM one quiet-boundary window at a time."""
        ends: list[int] = []
        for chunk in chunks:
            ends.append((ends[-1] if ends else 0) + len(chunk))

        def read_span(start: int, end: int) -> np.ndarray:
            # Copy only the planner's search span or one decode window. The
            # original chunks remain the sole duration-sized audio buffer.
            pcm = np.empty(end - start, dtype=np.float32)
            index = bisect_right(ends, start)
            cursor = start
            while cursor < end:
                chunk_start = ends[index - 1] if index else 0
                take = min(end - cursor, ends[index] - cursor)
                offset = cursor - chunk_start
                pcm[cursor - start:cursor - start + take] = \
                    chunks[index][offset:offset + take]
                cursor += take
                index += 1
            return pcm

        ranges = batch_ranges(ends[-1] if ends else 0, read_span)
        parts: list[str] = []
        for index, (start, end) in enumerate(ranges):
            if session.cancelled:
                break
            try:
                pcm = read_span(start, end)
                for attempt in range(2):
                    try:
                        started = time.perf_counter()
                        text = await self._stt_call(transcribe_clip, self._session_stt(session), pcm)
                        session.stt_time_s += time.perf_counter() - started
                        break
                    except Exception:
                        if attempt == 0:
                            log.exception("window %d decode failed; retrying", index + 1)
                            # A failed heavy call consumed its old watchdog
                            # allowance. The retry gets a fresh full bound.
                            await self._send({
                                "event": "finalize_progress", "session": session.id,
                                "stage": "stt_retry", "completed": index,
                                "total": len(ranges),
                                "stall_after_s": self._stt_stall_s(end - start),
                            })
                            continue
                        log.exception("window %d decode failed twice; keeping gap", index + 1)
                        session.failed_window_count += 1
                        session.failed_window_s += (end - start) / SAMPLE_RATE
                        text = ""
                session.stt_decoded_samples += end - start
                if text.strip():
                    parts.append(text.strip())
                    await self._send({
                        "event": "transcript", "session": session.id,
                        "raw": " ".join(([prefix] if prefix else []) + parts),
                        "ms": int(session.stt_time_s * 1000),
                    })
            finally:
                next_samples = (ranges[index + 1][1] - ranges[index + 1][0]
                                if index + 1 < len(ranges) else 0)
                await self._send({
                    "event": "finalize_progress", "session": session.id,
                    "stage": "stt_window", "completed": index + 1,
                    "total": len(ranges),
                    "stall_after_s": (self._stt_stall_s(next_samples)
                                      if next_samples else self._cleanup_stall_s()),
                })
        tail = " ".join(parts)
        self._session_stt(session).segments_used_for_final = bool(prefix)
        self._session_stt(session).final_tail = tail if prefix else ""
        return " ".join(([prefix] if prefix else []) + parts)

    async def _abort_session(
        self, why: str, disposition: SpoolDisposition = SpoolDisposition.preserve,
        detached: asyncio.Event | None = None,
    ) -> None:
        session = self.session
        if session is None:
            return
        self.session = None
        self._cancel_live_cleanup(session)
        session.cancelled = True
        # Stop optional previews immediately when cancellation detaches the
        # take. Decoder settings are restored later on their owning executor.
        backend = self._session_stt(session)
        if hasattr(backend, "preview_enabled"):
            backend.preview_enabled = False
        spool = session.spool
        session.spool = None
        if spool is not None:
            if disposition is SpoolDisposition.discard:
                self.audio.discard_active(spool)
            else:
                spool.close()
        if detached is not None:
            detached.set()
        await self._cancel_chunk_tasks_and_wait(session)
        await self._drain_feeder(session)
        await self._drain_preview(session)
        await self._stt_call(self._finish_session_backend, session, False, True)
        outcome = "discarded" if disposition is SpoolDisposition.discard else "interrupted"
        log.info("session %s %s (%s)", session.id, outcome, why)
        self._resume_cleanup_recovery()
        # The engine is idle again after an abort too — without this, a
        # cancelled dictation left mining dead until the next FINALIZED one
        # (review finding).
        self._recovery_paused = False
        self._schedule_mining()
        self._start_next_recovery()

    @staticmethod
    def _cancel_chunk_tasks(session: Session) -> None:
        Engine._cancel_live_cleanup(session)
        for task in session.chunk_tasks:
            Engine._cancel_chunk_task(session, task)

    @staticmethod
    async def _cancel_chunk_tasks_and_wait(session: Session) -> None:
        """Cooperatively cancel chunks before any authoritative fallback.

        CleanupProcess keeps its operation lock until the child acknowledges
        cancellation (or is replaced). Starting whole-text cleanup before that
        handoff can otherwise time out in the queue and discard LLM quality.
        """
        tasks = list(session.chunk_tasks)
        Engine._cancel_chunk_tasks(session)
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    @staticmethod
    def _cancel_chunk_task(session: Session, task: asyncio.Task[_ChunkResult]) -> None:
        event = session.chunk_cancel_events.get(task)
        if event is not None:
            event.set()
        task.cancel()

    async def _cmd_cancel(self, msg: dict[str, Any]) -> None:
        session = self.session
        requested = msg.get("session")
        if session is not None and requested != session.id:
            log.debug("ignored cancel for %r while %r is active", requested, session.id)
            return
        if session is not None and self._cancelling_session:
            log.debug("ignored duplicate cancel for %r", requested)
            return
        # A late cancel for an acknowledged final cannot touch another
        # dictation while it owns finalization.
        if self._finalizing_session is not None \
                and requested != self._finalizing_session_id:
            log.debug("ignored cancel for %r while %r finalizes",
                      requested, self._finalizing_session_id)
            return
        if session is None and requested != self._finalizing_session_id \
                and requested not in self._pending_final_sessions:
            log.debug("ignored cancel for unknown session %r", requested)
            return
        if session is None:
            if msg.get("session") == self._finalizing_session_id:
                finalizing = self._finalizing_session
                if finalizing is None:
                    await self._error("cancel: finalizing session is unavailable")
                    return
                # Set the cancellation fence and delete the active spool on
                # this turn. Confirmation follows from a separate task after
                # the finalizer unwinds; socket control remains readable.
                finalizing.cancelled = True
                finalizing.finalize_cancel.set()
                if finalizing.spool is not None:
                    self.audio.discard_active(finalizing.spool)
                    finalizing.spool = None
                task = asyncio.create_task(self._finish_final_cancel(
                    finalizing, self._finalize_task))
                self._cancel_confirm_tasks.add(task)
                task.add_done_callback(self._cancel_confirm_tasks.discard)
                return
            requested = msg.get("session")
            if requested in self._pending_final_sessions:
                await self._discard_final_audio(str(requested))
                await self._send({"event": "cancelled", "session": requested})
                return
            await self._error("cancel: no active session", msg.get("session"))
            return
        self._cancel_live_cleanup(session)
        self._cancelling_session = True
        detached = asyncio.Event()

        async def settle() -> None:
            try:
                await self._abort_session(
                    "cancel", SpoolDisposition.discard, detached)
            finally:
                self._cancelling_session = False
                # A hard cleanup timeout can poison the worker. Retire it
                # after the old session releases its model operations.
                self._restart_if_cleanup_unhealthy()

        self._cancel_active_task = asyncio.create_task(settle())

        def consume_abort(done: asyncio.Task[None]) -> None:
            if self._cancel_active_task is done:
                self._cancel_active_task = None
            try:
                done.result()
            except asyncio.CancelledError:
                return
            except Exception:
                log.exception("cancelled session cleanup failed")

        self._cancel_active_task.add_done_callback(consume_abort)
        task = asyncio.create_task(self._finish_active_cancel(session.id, detached))
        self._cancel_confirm_tasks.add(task)
        task.add_done_callback(self._cancel_confirm_tasks.discard)

    async def _finish_active_cancel(self, session: str, detached: asyncio.Event) -> None:
        await detached.wait()
        await self._send({"event": "cancelled", "session": session})
        self._restart_if_cleanup_unhealthy()

    async def _finish_final_cancel(
        self, session: Session, task: asyncio.Task[None] | None,
    ) -> None:
        await self._cancel_finalizing(session)
        if task is not None:
            with contextlib.suppress(asyncio.CancelledError):
                await asyncio.shield(task)
        await self._send({"event": "cancelled", "session": session.id})

    async def _await_cancelled_finalize(self) -> None:
        """Let a cancelled finalize unwind before refusing a new start.

        The app sends `start` as soon as it sees `cancelled`, which can beat
        the finalize task to its first check of the cancel. Waiting here keeps
        a cancel from ever reading as "busy finalizing".
        """
        session = self._finalizing_session
        if not self._finalizing or session is None or not session.cancelled:
            return

        deadline = time.monotonic() + FINALIZE_CANCEL_UNWIND_S
        while self._finalizing and time.monotonic() < deadline:
            await asyncio.sleep(FINALIZE_CANCEL_POLL_S)

    async def _cancel_finalizing(
        self, session: Session,
        disposition: SpoolDisposition = SpoolDisposition.discard,
    ) -> None:
        """Cancel one exact finalization under its audio disposition."""
        session.cancelled = True
        session.finalize_cancel.set()
        self._cancel_chunk_tasks(session)
        if session.feeder is not None:
            session.feeder.cancel()
        while not session.queue.empty():
            session.queue.get_nowait()
        spool = session.spool
        session.spool = None
        if spool is not None:
            if disposition is SpoolDisposition.preserve:
                spool.close()
            else:
                self.audio.discard_active(spool)

        if disposition is SpoolDisposition.discard:
            await self._discard_final_audio(session.id)

    async def _discard_final_audio(self, session: str) -> None:
        """Delete a cancelled final's active spool and completed archive."""
        archive = self._final_archives.get(session)
        if archive is not None:
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await archive
        await asyncio.to_thread(self.audio.ack_interrupted, session)
        archived = self.audio.path_for(self.audio.name_for(session))
        if archived is not None:
            with contextlib.suppress(OSError):
                archived.unlink()
        self._pending_final_sessions.discard(session)
        self._final_archives.pop(session, None)

    async def _cmd_interrupt(self, msg: dict[str, Any]) -> None:
        """Preserve drained audio for a graceful app termination, then ack."""
        session = self.session
        requested = msg.get("session")
        if session is None:
            await self._error("interrupt: no active session", requested)
            return
        if requested != session.id:
            await self._error("interrupt: session does not match active recording", requested)
            return
        await self._abort_session("app termination")
        await self._send({
            "event": "interrupted",
            "session": session.id,
            "duration_s": session.samples / SAMPLE_RATE,
        })

    async def _cmd_ack_interrupted(self, msg: dict[str, Any]) -> None:
        """Delete only recovery evidence this engine offered to the app."""
        session = msg.get("session")
        if not isinstance(session, str) or not session:
            await self._error("ack_interrupted: missing 'session'")
            return
        if session not in self._recoverable_sessions:
            await self._error("ack_interrupted: session is not recoverable", session)
            return
        removed = await asyncio.to_thread(self.audio.ack_interrupted, session)
        if not removed:
            await self._error("ack_interrupted: spool could not be removed", session)
            return
        self._recoverable_sessions.discard(session)
        self._pending_final_sessions.discard(session)
        self._final_archives.pop(session, None)
        await self._send({"event": "interrupted_ack", "session": session})

    async def _cmd_ack_final(self, msg: dict[str, Any]) -> None:
        """Delete a final's recovery spool only after History is durable."""
        session = msg.get("session")
        if not isinstance(session, str) or not session:
            await self._error("ack_final: missing 'session'")
            return
        if session not in self._pending_final_sessions:
            log.info("duplicate or stale final acknowledgement for %s", session)
            return
        if session in self._final_ack_tasks:
            return
        # Keep the reader free while archiving and unlinking run in one owned task.
        task = asyncio.create_task(self._finish_final_ack(session))
        self._final_ack_tasks[session] = task
        task.add_done_callback(lambda done: self._final_ack_tasks.pop(session, None)
                               if self._final_ack_tasks.get(session) is done else None)

    async def _finish_final_ack(self, session: str) -> None:
        archive = self._final_archives.get(session)
        if archive is None or not await archive:
            log.warning(
                "final archive not durable; retaining recovery spool for %s",
                session,
            )
            return
        if not await asyncio.to_thread(self.audio.ack_interrupted, session):
            log.warning("could not remove acknowledged final spool %s", session)
            return
        self._pending_final_sessions.discard(session)
        self._final_archives.pop(session, None)

    async def _cmd_stop(self, msg: dict[str, Any]) -> None:
        session = self.session
        if session is None:
            if msg.get("session") == self._finalizing_session_id:
                log.info(
                    "stop ignored for already-finalizing session %s",
                    self._finalizing_session_id,
                )
                return
            await self._error("stop: no active session", msg.get("session"))
            return
        # The app attaches richer screen-context entities (nearby AX text,
        # gathered in the background while speaking) to `stop`; merge them so
        # cleanup sees on-screen names it couldn't get from the title alone.
        stop_entities = msg.get("entities")
        if isinstance(stop_entities, list):
            # Keep only well-formed dict items so a malformed client frame can't
            # crash finalize (which would drop the transcript).
            clean = [e for e in stop_entities if isinstance(e, dict)]
            if clean:
                if not any(e.get("type") == "site" for e in clean):
                    # The stop list is spelling data; the site found at start
                    # still decides a website rule.
                    clean += [e for e in session.context.get("entities") or []
                              if isinstance(e, dict) and e.get("type") == "site"]
                session.context["entities"] = formatting.context_entities(session.context, clean)
        # A mode picked on the HUD while recording replaces the start-time
        # mode. Chunks already cleaned under the old mode are dropped: the
        # whole take is cleaned once in the mode that was asked for.
        stop_mode = msg.get("mode")
        if (isinstance(stop_mode, str) and stop_mode.strip()
                and self._session_config(session).mode_by_name(stop_mode) is not None
                and stop_mode.strip().casefold() != str(session.context.get("mode") or "").casefold()):
            session.context["mode"] = stop_mode.strip()
            session.streaming_disabled = True
            self._cancel_chunk_tasks(session)
        self.session = None
        self._begin_finalize(session)

    def _begin_finalize(self, session: Session, auto_stopped: bool = False) -> None:
        """Publish finalizing state before returning control to the socket reader."""
        self._cancel_live_cleanup(session)
        self._finalizing = True
        self._finalizing_session_id = session.id
        self._finalizing_session = session
        task = asyncio.create_task(self._finalize_session(session, auto_stopped))
        self._finalize_task = task

        def consume_result(done: asyncio.Task[None]) -> None:
            if self._finalize_task is done:
                self._finalize_task = None
            with contextlib.suppress(asyncio.CancelledError):
                done.exception()

        task.add_done_callback(consume_result)

    async def _finalize_session(self, session: Session, auto_stopped: bool = False) -> None:
        try:
            await self._finalize_session_inner(session, auto_stopped)
        finally:
            # A final that skipped the model (short or cancelled) no longer
            # needs the warm-up; free the worker for the next request.
            session.cleanup_warmup_cancel.set()
            if session.spool is not None:
                if session.cancelled:
                    self.audio.discard_active(session.spool)
                else:
                    session.spool.close()
                session.spool = None
            if not session.backend_released:
                await self._stt_call(self._finish_session_backend, session)
            if self._finalizing_session is session:
                self._finalizing = False
                self._finalizing_session_id = None
                self._finalizing_session = None
            promoted = self._promote_next_pending_segment()
            if not promoted:
                self._resume_cleanup_recovery()
                self._recovery_paused = False
                self._schedule_mining()
                self._start_next_recovery()
            if session.cancelled:
                self._restart_if_cleanup_unhealthy()
            # After `_finalizing` clears, so the next start is never refused
            # while this waits.
            await self._settle_cleanup_warmup(session)

    def _new_pending_segment(
        self, session_id: str, context: dict[str, Any]
    ) -> dict[str, Any]:
        spool = self.audio.begin_active(session_id) if self.config.save_audio else None
        return {
            "session": session_id,
            "context": copy.deepcopy(context),
            "audio": [],
            "samples": 0,
            "spool": spool,
            "stop_msg": None,
        }

    def _discard_pending_segments(self) -> None:
        for seg in self._pending_segments:
            if seg["spool"] is not None:
                self.audio.discard_active(seg["spool"])
                seg["spool"] = None
        self._pending_segments.clear()

    async def _cancel_pending_segment(self, requested: Any) -> bool:
        if not isinstance(requested, str) or not requested:
            return False
        for idx, seg in enumerate(self._pending_segments):
            if seg["session"] == requested:
                removed = self._pending_segments.pop(idx)
                if removed["spool"] is not None:
                    self.audio.discard_active(removed["spool"])
                    removed["spool"] = None
                await self._send({"event": "cancelled", "session": requested})
                return True
        return False

    async def _cmd_split(self, msg: dict[str, Any]) -> None:
        """Finalize the current segment while seamlessly continuing capture into
        `next_session` without closing the microphone or dropping audio frames."""
        req_session = msg.get("session")
        next_session = msg.get("next_session")
        if (not isinstance(req_session, str) or not req_session
                or not isinstance(next_session, str) or not next_session
                or req_session == next_session):
            await self._error("split: invalid session ids", req_session if isinstance(req_session, str) else None)
            return

        stop_msg: dict[str, Any] = {"cmd": "stop", "session": req_session}
        if isinstance(msg.get("entities"), list):
            stop_msg["entities"] = msg["entities"]

        # Case 1: splitting the currently open tail segment queued behind an
        # in-flight finalization (rapid multi-message Space taps).
        if (self._pending_segments
                and self._pending_segments[-1]["session"] == req_session
                and self._pending_segments[-1]["stop_msg"] is None):
            tail = self._pending_segments[-1]
            tail["stop_msg"] = stop_msg
            self._pending_segments.append(
                self._new_pending_segment(next_session, tail["context"])
            )
            return

        # Case 2: splitting a session whose `_start_and_drain` is still admitting.
        if (not self._pending_segments
                and self._start_task is not None
                and self._start_session_id == req_session
                and self._start_stop is None):
            self._start_stop = stop_msg
            self._pending_segments.append(
                self._new_pending_segment(next_session, self._start_context)
            )
            return

        # Case 3: splitting the live active session.
        if (not self._pending_segments
                and self.session is not None
                and self.session.id == req_session):
            base_context = copy.deepcopy(self.session.context)
            self._pending_segments.append(
                self._new_pending_segment(next_session, base_context)
            )
            await self._cmd_stop(stop_msg)
            return

        await self._error("split: no active session", req_session)

    def _promote_next_pending_segment(self) -> bool:
        """Synchronously hand off the next queued segment to `_start_and_drain`
        with zero await gap so incoming PCM frames never drop during promotion."""
        if (not self._pending_segments
                or self.shutdown.is_set()
                or self.writer is None
                or self._start_task is not None
                or self.session is not None):
            return False
        seg = self._pending_segments.pop(0)
        self._start_session_id = seg["session"]
        self._start_context = seg["context"]
        self._start_audio = seg["audio"]
        self._start_audio_samples = seg["samples"]
        self._start_spool = seg["spool"]
        self._start_stop = seg["stop_msg"]
        start_msg = {
            "cmd": "start",
            "session": seg["session"],
            "context": seg["context"],
        }
        self._start_task = asyncio.create_task(self._start_and_drain(start_msg))
        return True

    async def _finalize_session_inner(self, session: Session, auto_stopped: bool = False) -> None:
        t_stop = time.perf_counter()
        await self._send({
            "event": "finalize_started", "session": session.id,
            "stall_after_s": self._stt_stall_s(self._next_stt_samples(session)),
        })
        await self._drain_feeder(session)
        await self._drain_preview(session)
        if session.cancelled:
            await self._stt_call(self._session_stt(session).reset)
            return
        self._start_cleanup_warmup(session)
        try:
            started = time.perf_counter()
            raw = await self._stt_call(self._session_stt(session).finalize)
            if getattr(self._session_stt(session), "needs_windowed_fallback", False):
                prefix, chunks = await self._stt_call(self._session_stt(session).take_fallback_chunks)
                await self._send({
                    "event": "finalize_progress", "session": session.id,
                    "stage": "stt", "completed": session.stt_decoded_samples,
                    "total": session.samples,
                    "stall_after_s": self._stt_stall_s(
                        min(sum(map(len, chunks)), int(WINDOWED_FINALIZE_S * SAMPLE_RATE))),
                })
                raw = await self._decode_windows(session, chunks, prefix)
            else:
                session.stt_time_s += time.perf_counter() - started
                await self._send({
                    "event": "finalize_progress", "session": session.id,
                    "stage": "stt", "completed": session.samples,
                    "total": session.samples,
                    "stall_after_s": (self._cleanup_load_stall_s()
                                      if self.cleanup is not None
                                      and not self.cleanup.loaded
                                      else self._cleanup_stall_s()),
                })
        except Exception as exc:
            log.exception("finalize failed")
            await self._cancel_chunk_tasks_and_wait(session)
            await self._stt_call(self._session_stt(session).reset)
            await self._error(f"transcription failed: {exc}", session.id)
            return
        if session.cancelled:
            return
        stt_ms = int((time.perf_counter() - t_stop) * 1000)
        await self._send({"event": "transcript", "session": session.id, "raw": raw, "ms": stt_ms})
        # A worker that failed during recording stays deferred until after
        # `final` is sent. Replacement warm-up takes seconds on real hardware;
        # waiting for it here created 7–10 s stop-to-final tails. The formatting
        # pipeline below already preserves every word through its deterministic
        # fallback when cleanup is unavailable.

        # Stage 2: formatting pipeline. Long whisper dictations whose segments
        # were already cleaned during recording assemble from those chunks
        # (only the tail is cleaned now → flat stop→final latency); anything
        # else — and ANY streaming failure — runs the classic whole-text path,
        # so a transcript is never lost to the new pipeline.
        format_started = time.perf_counter()
        ctx = session.context
        result: tuple[str, str, int, bool, str] | None = None
        if session.chunk_tasks:
            try:
                result = await self._streaming_result(session, raw)
            except Exception:  # noqa: BLE001 — the fallback below always runs
                log.exception("streaming finalize failed — falling back to whole-text cleanup")
                result = None
        if result is None:
            await self._cancel_chunk_tasks_and_wait(session)
            result = await self._apply_formatting(
                raw,
                bundle_id=ctx.get("bundle_id"),
                app_name=ctx.get("app_name"),
                explicit_mode=ctx.get("mode"),
                entities=ctx.get("entities"),
                cancel_event=session.finalize_cancel,
                session=session,
                config_snapshot=self._session_config(session),
            )
        text, mode_name, cleanup_ms, cleanup_applied, reason = result
        cleanup_wall_ms = int((time.perf_counter() - format_started) * 1000)
        # Finish executor-owned session settings before publishing the terminal
        # event. Once the client receives final, the finally block must release
        # foreground ownership and resume deferred recovery without another
        # executor await in between. The session snapshot still owns cleanup
        # and history language independently from this restored batch backend.
        await self._stt_call(self._finish_session_backend, session)
        if session.cancelled:
            return

        # Stage 3: archive the audio clip in the BACKGROUND — the clip name is
        # deterministic, so `final` never waits on FLAC encode + disk I/O
        # (review finding: archive writes sat on the stop→final path).
        audio_name = self._archive_audio_bg(session)
        if session.cancelled:
            await self._cancel_finalizing(session)
            return

        # Sample after formatting: a worker can be healthy after STT and then
        # hard-timeout in the authoritative whole-text or final-tail request.
        cleanup_recovery_pending = bool(
            self.cleanup is not None and not self.cleanup.loaded
        )
        total_ms = int((time.perf_counter() - t_stop) * 1000)
        final_evt: dict[str, Any] = {
            "event": "final",
            "session": session.id,
            "text": text,
            "raw": raw,
            "mode": mode_name,
            "cleanup_ms": cleanup_ms,
            "cleanup_wall_ms": cleanup_wall_ms,
            "cleanup_applied": cleanup_applied,
            "cleanup_recovery_pending": cleanup_recovery_pending,
            # Failed-worker finalization never waits for model warm-up. This
            # engine-wire/log metric is intentionally not persisted by Swift;
            # history continues to verify the contract through its residual.
            "cleanup_recovery_wait_ms": 0,
            "total_ms": total_ms,
            "failed_window_count": session.failed_window_count,
            "failed_window_s": session.failed_window_s,
        }
        if audio_name:
            final_evt["audio"] = audio_name
        if auto_stopped:
            final_evt["auto_stopped"] = True
        if session.context_used:
            final_evt["context_used"] = list(session.context_used)
        await self._send(final_evt)
        log.info(
            "session %s done: stt_ms=%d mode=%s reason=%s cleanup_ms=%d "
            "cleanup_wall_ms=%d cleanup_applied=%s recovery_pending=%s "
            "recovery_wait_ms=0 total_ms=%d samples=%d audio=%s",
            session.id,
            stt_ms,
            mode_name,
            reason,
            cleanup_ms,
            cleanup_wall_ms,
            cleanup_applied,
            cleanup_recovery_pending,
            total_ms,
            session.samples,
            audio_name or "-",
        )
        self._restart_if_cleanup_unhealthy()
        # The engine is idle again — (re)arm the idle vocabulary miner.
        self._schedule_mining()

    # ---------------- streaming segment cleanup (smartness-v2 §2) ----------------

    def _on_new_segment(self, session: Session, seg_raw: str) -> None:
        """Schedule cleanup for one freshly-decoded raw segment (or merge it
        into the previous chunk when it opens with a retraction)."""
        self._cancel_live_cleanup(session)
        seg_raw = seg_raw.strip()
        if not seg_raw or session.cancelled or session.streaming_disabled:
            return
        # Session-level gates: if any fails, segments stay preview-only (HUD
        # partials) and finalize runs the whole-text pipeline unchanged.
        if not (
            self._session_config(session).streaming_cleanup
            and self.cleanup is not None
            and self.cleanup.loaded
            and not formatting.is_mostly_non_latin(seg_raw)
        ):
            session.streaming_disabled = True
            self._cancel_chunk_tasks(session)
            return
        # One gate per SESSION, from the first segment: streaming cleanup is
        # for the LLM path only. A non-LLM gate (Raw mode, formatting off with
        # short text) keeps segments preview-only — running deterministic
        # gates per chunk applied end-of-utterance transforms mid-text at
        # every seam (review finding), so those sessions take the classic
        # whole-text path at stop instead.
        if session.stream_prompt is None:
            ctx = session.context
            if isinstance(self.cleanup, NativeCleanupRouter) and self.cleanup.native_enabled:
                gate, _ = self._native_stream_request(session, seg_raw)
            else:
                gate = formatting.run_gate(
                    seg_raw,
                    self._session_config(session),
                    bundle_id=ctx.get("bundle_id"),
                    app_name=ctx.get("app_name"),
                    explicit_mode=ctx.get("mode"),
                    entities=session.start_entities,
                )
            if not gate.use_llm and gate.reason == "formatting_off":
                # This is a segment of an already-long recording, not a short
                # standalone utterance. Probe the session mode's long-text path
                # so a short first segment does not disable streaming for the
                # remaining dictation. `formatting_off` matters for the built-in
                # Terminal mode: its <12-word command-safe path becomes smart
                # cleanup once the complete utterance reaches 12 words. Raw and
                # custom formatting-off modes remain off when probed.
                long_gate = formatting.run_gate(
                    formatting.LLM_PATH_PROBE,
                    self._session_config(session),
                    bundle_id=ctx.get("bundle_id"),
                    app_name=ctx.get("app_name"),
                    explicit_mode=ctx.get("mode"),
                    entities=session.start_entities,
                )
                if long_gate.use_llm:
                    gate = long_gate
            # A mode that rewords or carries examples, and a writing backend
            # outside the engine, clean the whole take once at stop.
            if (not gate.use_llm or gate.rewrite or gate.examples
                    or self._session_config(session).cleanup_backend != "local"):
                session.streaming_disabled = True
                self._cancel_chunk_tasks(session)
                return
            session.stream_replacements = dict(gate.replacements)
            session.stream_prompt = gate.system_prompt or STATIC_SYSTEM_PROMPT
            session.stream_allowed_terms = self._allowed_terms(gate.mode, session.start_entities)
            session.stream_prefix_candidates = (
                formatting.build_prefill_prompt_candidates(
                    self._session_config(session),
                    bundle_id=ctx.get("bundle_id"),
                    app_name=ctx.get("app_name"),
                    explicit_mode=ctx.get("mode"),
                    entities=session.start_entities,
                )
            )
        # Cross-boundary self-correction: a segment that BEGINS with a
        # retraction marker ("no wait…", "scratch that…") refers back across
        # the boundary — never clean it alone. Merge with the previous raw
        # segment and re-clean the pair as ONE chunk, replacing the previous
        # result. The marker decides SCOPE only; the LLM does the edit.
        head = " ".join(seg_raw.split()[:RETRACTION_HEAD_WORDS])
        if session.chunk_raws and _RETRACTION_RE.search(head):
            replaced_task = session.chunk_tasks[-1]
            self._cancel_chunk_task(session, replaced_task)
            merged = session.chunk_raws[-1] + " " + seg_raw
            session.chunk_raws[-1] = merged
            prev = session.chunk_tasks[-2] if len(session.chunk_tasks) >= 2 else None
            session.chunk_tasks[-1] = self._new_chunk_task(
                session,
                merged,
                prev,
                replaced_task=replaced_task,
            )
            return
        prev = session.chunk_tasks[-1] if session.chunk_tasks else None
        session.chunk_raws.append(seg_raw)
        session.chunk_tasks.append(self._new_chunk_task(session, seg_raw, prev))

    def _new_chunk_task(
        self,
        session: Session,
        seg_raw: str,
        prev_task: asyncio.Task[_ChunkResult] | None,
        *,
        replaced_task: asyncio.Task[_ChunkResult] | None = None,
    ) -> asyncio.Task[_ChunkResult]:
        cancel_event = threading.Event()
        task = asyncio.create_task(
            self._clean_chunk_task(
                session,
                seg_raw,
                prev_task,
                cancel_event,
                replaced_task=replaced_task,
            )
        )
        session.chunk_cancel_events[task] = cancel_event
        task.add_done_callback(
            lambda completed: self._chunk_cleanup_completed(session, completed)
        )
        return task

    def _chunk_cleanup_completed(
        self,
        session: Session,
        task: asyncio.Task[_ChunkResult],
    ) -> None:
        # Ordinary dictation keeps the cleaned chunk for finalize, but has no
        # draft consumer needing a separate projection task after completion.
        if (not session._partials_enabled or session.cancelled or self.session is not session
                or task.cancelled() or task.exception() is not None):
            return
        # The callback runs on the engine event loop. Re-projecting uses only
        # tasks still present in the session's contiguous chunk list, so a
        # cancelled task replaced by a cross-boundary correction cannot leak
        # stale text back into the draft.
        asyncio.create_task(self._emit_projected_partial(session))
        self._start_live_cleanup(session)

    async def _clean_chunk_task(
        self,
        session: Session,
        seg_raw: str,
        prev_task: asyncio.Task[_ChunkResult] | None,
        cancel_event: threading.Event,
        *,
        replaced_task: asyncio.Task[_ChunkResult] | None = None,
    ) -> _ChunkResult:
        """Chunk cleanup that first waits for its predecessor (for the seam
        context). Waits via asyncio.wait so a cancelled/failed predecessor only
        costs us the context line, while OUR own cancellation still propagates."""
        if replaced_task is not None:
            # Do not admit a merged retraction while the request it replaces
            # still owns CleanupProcess's single operation lock.
            await asyncio.gather(replaced_task, return_exceptions=True)
        prev_text: str | None = None
        if prev_task is not None:
            await asyncio.wait([prev_task])
            if not prev_task.cancelled() and prev_task.exception() is None:
                prev_text = prev_task.result().text
        return await self._clean_chunk_text(session, seg_raw, prev_text, cancel_event)

    async def _clean_chunk_text(
        self,
        session: Session | _CleanupContext,
        seg_raw: str,
        prev_text: str | None,
        cancel_event: threading.Event | None = None,
        *,
        romanize: bool = False,
        queue_timeout_s: float | None = None,
        timeout_ms: int | None = None,
        input_stage: _InputStage = _InputStage.raw,
    ) -> _ChunkResult:
        """Clean one streaming chunk or bounded whole-text piece.

        Replacements and mode postprocessing run once after assembly. A failed
        call keeps this chunk's raw words through deterministic cleanup.
        """
        def fallback() -> str:
            if input_stage is _InputStage.gated:
                return formatting.normalize_spoken_punctuation(
                    formatting.decode_breaks(seg_raw))
            return self._deterministic_cleanup(seg_raw)

        def pre_replaced(text: str) -> str:
            # Dictionary replacements before the model, as run_gate does for a
            # whole take. A gated piece already carries them.
            rules = getattr(session, "stream_replacements", None)
            if not rules or romanize or input_stage is _InputStage.gated:
                return text
            return formatting.apply_replacements(text, rules)

        try:
            system_prompt = session.stream_prompt
            cleanup = self.cleanup
            if system_prompt is None or cleanup is None:
                return _ChunkResult(fallback(), 0)
            if (isinstance(cleanup, NativeCleanupRouter)
                    and cleanup.native_enabled and not romanize):
                # The student only knows its trained JSON contract; the generic
                # prompt below makes it drop content and obey dictated text.
                live = isinstance(session, Session)
                native_context = (self._native_stream_request(session, seg_raw)[1]
                                  if live else session.native_context)
                if native_context is not None:
                    result = await cleanup.cleanup_dictation(
                        pre_replaced(seg_raw), system_prompt, native_context,
                        timeout_ms=timeout_ms, cancel_event=cancel_event,
                        allowed_terms=session.stream_allowed_terms, copy_draft=True,
                    )
                    if result.applied:
                        return _ChunkResult(result.text, result.ms, applied=True)
                    return _ChunkResult(seg_raw if live else fallback(), result.ms)
            piece = timeout_ms is not None
            if prev_text:
                # Context follows the stable prefix. Bounded pieces need more
                # context to carry corrections, list numbers and email tone.
                context_words = PIECE_CONTEXT_WORDS if piece else CHUNK_CONTEXT_WORDS
                tail_words = " ".join(prev_text.split()[-context_words:])
                if piece and len(prev_text.split()) == 1:
                    tail_words = prev_text[-context_words:]
                system_prompt += (
                    "\n\nPrevious text (context only, do NOT repeat it): «" + tail_words + "»."
                )
                # Continue numbering only when the previous output ends on
                # a numbered item. Separate lists must be free to start at 1.
                last_line = prev_text.rstrip().splitlines()[-1]
                list_open = _NUMBERED_ITEM_RE.match(last_line) is not None
                if list_open:
                    system_prompt += (
                        " If it ends in a numbered list, continue with the next number; "
                        "never restart at 1."
                    )
                if piece:
                    numbered = list(_NUMBERED_ITEM_RE.finditer(prev_text))
                    if list_open and numbered:
                        system_prompt += f" Last list item number: {numbered[-1].group(1)}."
                    system_prompt += (
                        " Continue the same message without repeating its "
                        "greeting or sign-off. Preserve its tone."
                    )
            # Same deterministic prep the whole-text gate gives the model
            # (formatting.run_gate): spoken break commands become real line
            # breaks before the LLM ever sees the chunk.
            seg_input = (
                seg_raw if romanize or input_stage is _InputStage.gated else
                pre_replaced(formatting.apply_spoken_commands(seg_raw))
            )
            if not seg_input.strip():
                # A chunk that was ONLY a break command must keep its break.
                return _ChunkResult(seg_input, 0)
            cleanup_input = (
                seg_input if romanize or input_stage is _InputStage.gated
                else formatting.encode_breaks(seg_input)
            )
            kwargs: dict[str, Any] = {
                "cancel_event": cancel_event,
                "prefix_candidates": session.stream_prefix_candidates,
            }
            rewrite = getattr(session, "stream_rewrite", False)
            if romanize or rewrite:
                kwargs["check_ratio"] = False
            else:
                kwargs["allowed_terms"] = session.stream_allowed_terms
                kwargs["copy_draft"] = True
            if getattr(session, "stream_examples", None) and not romanize:
                kwargs["examples"] = session.stream_examples
            if timeout_ms is not None:
                kwargs["timeout_ms"] = timeout_ms
            if queue_timeout_s is not None:
                kwargs["queue_timeout_s"] = queue_timeout_s
            result = await cleanup.cleanup(cleanup_input, system_prompt, **kwargs)
            elapsed_ms = result.ms
            if (piece and prev_text and not result.applied
                    and result.reason in SEAM_RETRY_REASONS
                    and (cancel_event is None or not cancel_event.is_set())):
                # A model that copied context can hit its output ceiling.
                # Retry only this piece with the stable mode prompt; the
                # surrounding pieces retain their original cleanup.
                result = await cleanup.cleanup(
                    cleanup_input, session.stream_prompt, **kwargs)
                elapsed_ms += result.ms
            if result.applied and rewrite and formatting.rewrite_guard(cleanup_input, result.text):
                return _ChunkResult(fallback(), elapsed_ms)
            if result.applied:
                return _ChunkResult(result.text, elapsed_ms, applied=True)
            return _ChunkResult(fallback(), elapsed_ms)
        except Exception:  # noqa: BLE001 — one bad chunk must not sink the session
            log.exception("chunk cleanup failed — deterministic fallback for this chunk")
            return _ChunkResult(fallback(), 0)

    async def _clean_piece_sequence(
        self,
        raw: str,
        context: Session | _CleanupContext,
        *,
        cancel_event: threading.Event | None = None,
        romanize: bool = False,
        queue_timeout_s: float | None = None,
        progress_session: Session | None = None,
        previous_text: str | None = None,
        input_stage: _InputStage = _InputStage.raw,
    ) -> _ChunkResult:
        """Reuse streaming's per-chunk cleanup and seam prompt in raw order."""
        pieces = _split_cleanup_pieces(raw)
        cleaned: list[str] = []
        elapsed_ms = 0
        applied_count = 0
        for index, piece in enumerate(pieces):
            if cancel_event is not None and cancel_event.is_set():
                # Explicit cancellation discards this partial result; stop
                # model work without formatting pieces the caller will drop.
                break
            previous = cleaned[-1] if cleaned else previous_text
            if _cleanup_units(piece) > CLEANUP_SINGLE_CALL_UNITS \
                    and _UNBREAKABLE_RE.match(piece):
                # A single protected token can exceed any prompt budget.
                # Preserve it verbatim; splitting an address loses content.
                result = _ChunkResult(piece, 0)
                cleaned.append(result.text)
                if progress_session is not None:
                    await self._send({
                        "event": "finalize_progress", "session": progress_session.id,
                        "stage": "cleanup", "completed": index + 1,
                        "total": len(pieces),
                        "stall_after_s": self._cleanup_stall_s(),
                    })
                continue
            piece_timeout_ms = None
            if len(pieces) > 1 or _cleanup_units(piece) > CLEANUP_SINGLE_CALL_UNITS:
                # Spend the reserved half of the per-call budget on variance
                # between modes/devices. Use the same script-aware units as
                # splitting; space-joined CJK is not a few short words.
                base = (ROMANIZE_TIMEOUT_MS if romanize else
                        TIMEOUT_MS + CLEANUP_PIECE_RESERVE_MS)
                piece_timeout_ms = min(
                    base + max(0, _cleanup_units(piece) - BASE_WORDS) * MS_PER_WORD,
                    TIMEOUT_CEILING_MS,
                )
            result = await self._clean_chunk_text(
                context, piece, previous, cancel_event,
                romanize=romanize, queue_timeout_s=queue_timeout_s,
                timeout_ms=piece_timeout_ms,
                input_stage=input_stage,
            )
            if cancel_event is not None and cancel_event.is_set() and not result.applied:
                break
            # Normalize the prompt's protected break marker before envelope
            # and list matching; final postprocess accepts real newlines.
            cleaned.append(_continue_numbering(
                formatting.decode_breaks(result.text), cleaned))
            elapsed_ms += result.ms
            applied_count += result.applied
            # The piece has finished even when it failed. Announce recovery's
            # separate bound before waiting for a replacement worker.
            needs_recovery = (index < len(pieces) - 1 and not result.applied
                              and self.cleanup is not None
                              and not getattr(self.cleanup, "loaded", True))
            if progress_session is not None:
                await self._send({
                    "event": "finalize_progress", "session": progress_session.id,
                    "stage": "cleanup", "completed": index + 1,
                    "total": len(pieces),
                    "stall_after_s": (self._recovery_stall_s() if needs_recovery
                                      else self._cleanup_stall_s()),
                })
            # A retired worker cannot serve the next piece until its bounded
            # replacement completes. Lift dictation's recovery deferral here.
            if needs_recovery:
                self._resume_cleanup_recovery()
                latest_deadline = time.monotonic() + PIECE_RECOVERY_WAIT_MAX_S
                deadline = min(
                    self._recovery_deadline(self.cleanup) or latest_deadline,
                    latest_deadline,
                )
                while not self.cleanup.loaded \
                        and time.monotonic() < deadline \
                        and not getattr(self.cleanup, "unhealthy", False) \
                        and (cancel_event is None or not cancel_event.is_set()):
                    await asyncio.sleep(PIECE_RECOVERY_POLL_S)
                    proxy_deadline = self._recovery_deadline(self.cleanup)
                    if proxy_deadline:
                        deadline = min(max(deadline, proxy_deadline), latest_deadline)
                if progress_session is not None:
                    await self._send({
                        "event": "finalize_progress", "session": progress_session.id,
                        "stage": "recovery", "completed": index + 1,
                        "total": len(pieces),
                        "stall_after_s": self._cleanup_stall_s(),
                    })
                queue_timeout_s = None
        # The source seam determines whether a space belongs between pieces.
        # Splitting inside one CJK token has no separator; adjacent STT tokens do.
        joined = ""
        source_end = 0
        for piece, result in zip(pieces, cleaned):
            source_start = raw.find(piece, source_end)
            separator = raw[source_end:source_start] if source_start >= 0 else " "
            if joined and _LIST_ITEM_START_RE.match(result.lstrip("\n")):
                joined += "\n"
            elif joined and separator:
                joined += " " if "\n" not in separator else "\n"
            joined += result
            source_end = source_start + len(piece) if source_start >= 0 else source_end
        partial = 0 < applied_count < len(pieces)
        return _ChunkResult(joined, elapsed_ms, applied_count == len(pieces), partial)

    async def _clean_bounded_tail(
        self, session: Session, raw: str, previous: str | None,
        cancel_event: threading.Event | None = None,
    ) -> _ChunkResult:
        """Keep either final-tail seam within the same per-call budget."""
        if _cleanup_units(raw) <= CLEANUP_SINGLE_CALL_UNITS:
            return await self._clean_chunk_text(session, raw, previous, cancel_event)
        native_context = None
        if isinstance(self.cleanup, NativeCleanupRouter) and self.cleanup.native_enabled:
            native_context = self._native_stream_request(session, raw)[1]
            if native_context is not None and native_context["romanize"]:
                native_context = None  # romanize skips the divergence guard; one call only
        context = _CleanupContext(
            session.stream_prompt or STATIC_SYSTEM_PROMPT,
            session.stream_allowed_terms,
            session.stream_prefix_candidates,
            native_context,
            stream_replacements=getattr(session, "stream_replacements", None),
        )
        return await self._clean_piece_sequence(
            raw, context, cancel_event=cancel_event,
            progress_session=session, previous_text=previous)

    async def _streaming_result(self, session: Session, raw: str) -> tuple[str, str, int, bool, str] | None:
        """Assemble the final text from the per-segment cleanups. Returns the
        `_apply_formatting`-shaped tuple, or None → caller falls back to the
        whole-text pipeline (never lose a transcript to the fast path)."""
        backend = self._session_stt(session)
        if not getattr(backend, "segments_used_for_final", False):
            return None  # finalize re-decoded the whole clip; chunks were preview-only
        if session.streaming_disabled or not session.chunk_tasks:
            return None
        if len(session.chunk_tasks) != len(session.chunk_raws):
            return None
        tail = str(getattr(backend, "final_tail", "") or "").strip()
        # Integrity check: the chunks we cleaned plus the tail must reconstruct
        # the stitched raw exactly, or the assembly would drop/duplicate words.
        expected = " ".join(session.chunk_raws + ([tail] if tail else []))
        if expected != raw.strip():
            log.warning("streaming stitch mismatch — falling back to whole-text cleanup")
            return None
        ctx = session.context
        # The final tail is not visible to `_on_new_segment`. A Latin opening
        # can therefore start streaming cleanup even when a long non-Latin tail
        # makes the COMPLETE utterance a romanization/native-script case. Use
        # one whole-text multilingual pass so language and list cues cannot be
        # split across two writing systems at the final seam.
        gate = formatting.run_gate(
            raw,
            self._session_config(session),
            bundle_id=ctx.get("bundle_id"),
            app_name=ctx.get("app_name"),
            explicit_mode=ctx.get("mode"),
            entities=ctx.get("entities"),
        )
        if gate.romanize or formatting.is_mostly_non_latin(raw):
            log.info("full transcript requires non-Latin handling — falling back to whole-text cleanup")
            return None
        session.context_used = gate.context_used
        tail_head = " ".join(tail.split()[:RETRACTION_HEAD_WORDS])
        tail_retracts = bool(
            tail
            and session.chunk_raws
            and _RETRACTION_RE.search(tail_head)
        )

        # If only the last chunk is unfinished at stop, replace that pending
        # cleanup plus the tail with one authoritative merged cleanup. This
        # removes a serial generation while preserving every raw word and gives
        # the model the full final seam (including a possible retraction).
        # Earlier chunks must already be valid; otherwise retain the normal
        # bounded wait and whole-text fallback.
        priority_last: asyncio.Task[_ChunkResult] | None = None
        earlier_tasks = session.chunk_tasks[:-1]
        earlier_ready = all(
            task.done()
            and not task.cancelled()
            and task.exception() is None
            and isinstance(task.result(), _ChunkResult)
            for task in earlier_tasks
        )
        last_task = session.chunk_tasks[-1]
        if tail and not last_task.done() and earlier_ready:
            priority_last = last_task
            self._cancel_chunk_task(session, last_task)
            # Cancellation owns the operation lock until the worker
            # acknowledges or is retired. Complete that handoff before the
            # merged request is admitted.
            await asyncio.gather(last_task, return_exceptions=True)
            if not last_task.cancelled():
                log.warning("priority final-tail cancellation was suppressed — falling back")
                return None
            prev_text = (
                earlier_tasks[-1].result().text
                if earlier_tasks
                else None
            )
            merged = session.chunk_raws[-1] + " " + tail
            priority_cancel = threading.Event()
            multi_call = _cleanup_units(merged) > CLEANUP_SINGLE_CALL_UNITS
            priority_task = asyncio.create_task(self._clean_bounded_tail(
                session, merged, prev_text, priority_cancel))
            log.info("final tail replaced one unfinished chunk cleanup")
            # The old 1.5-second gather limit is for a nearly-finished chunk,
            # not this brand-new authoritative generation. Give the merged
            # request its own production queue + hard-watchdog budget.
            priority_timeout_s = (
                len(_split_cleanup_pieces(merged)) * (
                    TIMEOUT_CEILING_MS / 1000.0 + HARD_TIMEOUT_GRACE_S
                    + QUEUE_TIMEOUT_S + CLEANUP_RESPONSE_GRACE_S)
                if multi_call else
                adaptive_timeout_ms(merged) / 1000.0
                + HARD_TIMEOUT_GRACE_S + QUEUE_TIMEOUT_S + 0.25
            )
            try:
                _done, priority_pending = await asyncio.wait(
                    [priority_task],
                    timeout=priority_timeout_s,
                )
                if priority_pending:
                    priority_cancel.set()
                    priority_task.cancel()
                    await asyncio.gather(priority_task, return_exceptions=True)
                    log.warning("priority final-tail cleanup timed out — falling back")
                    return None
                if priority_task.cancelled() or priority_task.exception() is not None:
                    log.warning("priority final-tail cleanup failed — falling back")
                    return None
                merged_result = priority_task.result()
                if not isinstance(merged_result, _ChunkResult) or not merged_result.applied:
                    log.warning("priority final-tail cleanup was not applied — falling back")
                    return None
                earlier_results = [task.result() for task in earlier_tasks]
                cleaned = [result.text for result in earlier_results]
                cleaned.append(merged_result.text)
                applied_any = True
                tail_ms = merged_result.ms
                tail = ""
            finally:
                # A server cancellation/disconnect must not orphan the local
                # priority task outside the session's normal bookkeeping.
                if not priority_task.done():
                    priority_cancel.set()
                    priority_task.cancel()
                    await asyncio.gather(priority_task, return_exceptions=True)
        else:
            # A pause before stop can close the last segment just before
            # stop: the tail is empty and that segment's cleanup has only just
            # started. Like the merged tail above, it is a fresh generation,
            # so it gets the same budget instead of the 1.5 s gather, which
            # would cancel it and clean the whole text again.
            gather_timeout_s = STREAM_GATHER_TIMEOUT_S
            waited_on_last = not tail and not last_task.done() and earlier_ready
            if waited_on_last:
                gather_timeout_s = (
                    adaptive_timeout_ms(session.chunk_raws[-1]) / 1000.0
                    + HARD_TIMEOUT_GRACE_S
                    + QUEUE_TIMEOUT_S
                    + 0.25
                )
                log.info("empty final tail — waiting on the last chunk cleanup")
            # A timeout must cooperatively cancel unfinished worker requests
            # before whole-text fallback. Bare wait_for(gather()) left native
            # generation alive and made the fallback miss its queue deadline.
            _done, pending = await asyncio.wait(
                list(session.chunk_tasks),
                timeout=gather_timeout_s,
            )
            if pending:
                for task in pending:
                    self._cancel_chunk_task(session, task)
                await asyncio.gather(*pending, return_exceptions=True)
                log.warning("streaming chunk task did not complete — falling back")
                return None
            if any(
                task.cancelled() or task.exception() is not None
                for task in session.chunk_tasks
            ):
                log.warning("streaming chunk task failed — falling back")
                return None
            results = [task.result() for task in session.chunk_tasks]
            if any(not isinstance(result, _ChunkResult) for result in results):
                log.warning("streaming chunk task did not complete — falling back")
                return None
            # As on the merged-tail path: a waited-for chunk that fell back to
            # deterministic cleanup sends the whole text to the LLM instead.
            if waited_on_last and not results[-1].applied:
                log.warning("empty final tail cleanup was not applied — falling back")
                return None
            cleaned = [result.text for result in results]
            applied_any = any(result.applied for result in results)
            tail_ms = 0

        if priority_last is not None and not priority_last.cancelled():
            # Defensive: the task was synchronously cancelled above. Never
            # assemble both its output and the merged replacement.
            log.warning("streaming chunk task did not complete — falling back")
            return None

        if tail:
            if tail_retracts:
                # A retraction spoken in the final seconds refers back across
                # the LAST seam — the most common place for corrections
                # (review finding). Same merge rule the live segments use:
                # re-clean (last raw chunk + tail) as ONE chunk now, replacing
                # the last cleaned chunk. Costs one generation at stop; the
                # LLM does the edit, the marker only picked the scope.
                merged = session.chunk_raws[-1] + " " + tail
                prev_text = cleaned[-2] if len(cleaned) >= 2 else None
                merged_result = await self._clean_bounded_tail(
                    session, merged, prev_text)
                cleaned[-1] = merged_result.text
                tail_ms = merged_result.ms
                applied_any = applied_any or merged_result.applied
            else:
                tail_result = await self._clean_bounded_tail(
                    session, tail, cleaned[-1] if cleaned else None)
                cleaned.append(tail_result.text)
                tail_ms = tail_result.ms
                applied_any = applied_any or tail_result.applied
        if _numbering_restarts(cleaned):
            log.warning("streaming list numbering was invalid — falling back to whole-text cleanup")
            return None
        assembled = _join_chunks(cleaned)
        if not assembled.strip():
            return None
        # Gate over the FULL raw text — for its GateResult fields only
        # (replacements/category/chat rules, now with stop-time entities).
        # Its use_llm is deliberately ignored: no second LLM pass here.
        text = formatting.postprocess(assembled, gate)
        # applied reflects whether the LLM actually cleaned ANY chunk — a
        # session where every chunk fell back deterministic must not report
        # itself as LLM-cleaned to the app/history (review finding).
        return text, gate.mode.name, tail_ms, applied_any, "streaming"

    async def _cmd_warm(self, msg: dict[str, Any]) -> None:
        """V-02: non-blocking key-down prewarm (capped at 1/s, zero decode).

        Wakes a hibernated cleanup worker and warms the session-stable prompt
        prefix while the user starts speaking. Accidental taps are bounded by
        the 1 s rate limit and single in-flight task guard.
        """
        now = time.monotonic()
        if (
            self._prewarm_task is not None
            and not self._prewarm_task.done()
        ):
            await self._send({"event": "warmed", "started": False, "reason": "in_flight"})
            return
        if self._last_prewarm_at > 0.0 and (now - self._last_prewarm_at) < 1.0:
            await self._send({"event": "warmed", "started": False, "reason": "rate_limited"})
            return
        if (
            self.session is not None
            or self._starting
            or self._finalizing
            or self._adopting
        ):
            await self._send({"event": "warmed", "started": False, "reason": "busy"})
            return
        if not getattr(self.config, "cleanup_enabled", True):
            await self._send({"event": "warmed", "started": False, "reason": "cleanup_disabled"})
            return
        if self.config.cleanup_backend == "ollama":
            # Key down: have the kept-alive connection (and a local Ollama
            # model's weights) ready before the words arrive.
            self._spawn_remote_job(self.remote.warm("ollama", self.config.cleanup_ollama_model))

        cleanup = self.cleanup
        if cleanup is None or getattr(cleanup, "unhealthy", False):
            await self._send({"event": "warmed", "started": False, "reason": "unavailable"})
            return

        hibernated = bool(getattr(cleanup, "_hibernated", False)) and not cleanup.loaded
        prepare = getattr(cleanup, "prepare_prefix", None)
        if not hibernated and (not cleanup.loaded or not callable(prepare)):
            await self._send({"event": "warmed", "started": False, "reason": "not_ready"})
            return

        ctx = msg.get("context") if isinstance(msg.get("context"), dict) else {}
        candidates = formatting.build_prefill_prompt_candidates(
            self.config,
            bundle_id=ctx.get("bundle_id"),
            app_name=ctx.get("app_name"),
            explicit_mode=ctx.get("mode"),
        )
        if not hibernated and not candidates:
            await self._send({"event": "warmed", "started": False, "reason": "no_prompt"})
            return

        self._last_prewarm_at = now
        self._cancel_action_cleanup()
        cancel = threading.Event()
        self._prewarm_cancel = cancel

        async def _run_prewarm() -> None:
            try:
                if hibernated:
                    ensure = getattr(cleanup, "ensure_loaded", None)
                    if callable(ensure):
                        await ensure(cancel_event=cancel)
                if cancel.is_set() or not cleanup.loaded:
                    return
                if candidates and callable(prepare):
                    await prepare(candidates, cancel_event=cancel)
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001 — prewarm is strictly best-effort
                log.debug("key-down prewarm failed", exc_info=True)

        self._prewarm_task = asyncio.create_task(_run_prewarm())
        await self._send({"event": "warmed", "started": True, "reason": "ok"})

    def _start_cleanup_warmup(self, session: Session) -> None:
        """Warm the cleanup model's prompt prefix while STT finalizes.

        After a minute idle the first cleanup forward pass costs ~600 ms more,
        and an app or vocabulary change adds a ~600-token prompt extension.
        Both used to run after STT, on the stop-to-final path:

            before:  stop ─► STT finalize ─► [cold + extend] cleanup ─► final
            after:   stop ─► STT finalize ─┬─► cleanup ─► final
                     └──► prepare_prefix ──┘

        Streaming sessions skip it: their chunk cleanups already warmed the
        model and are still using the worker. The warm-up is an optimization,
        so a failure to start it is logged and finalize goes on to STT.
        """
        try:
            cleanup = self.cleanup
            prepare = getattr(cleanup, "prepare_prefix", None)
            if (
                cleanup is None
                or not cleanup.loaded
                or getattr(cleanup, "unhealthy", False)
                or not callable(prepare)
                or session.chunk_tasks
            ):
                return

            # Romanization runs its own short prompt, which this warm-up does
            # not prepare. A non-Latin preview predicts that final. A short
            # preview predicts nothing: the rest of the audio can add words.
            ctx = session.context
            preview = session.last_raw_partial
            if preview and self._session_config(session).romanize_output and formatting.run_gate(
                preview,
                self._session_config(session),
                bundle_id=ctx.get("bundle_id"),
                app_name=ctx.get("app_name"),
                explicit_mode=ctx.get("mode"),
                entities=ctx.get("entities"),
            ).romanize:
                return

            # Same candidates _apply_formatting will pass for this session; []
            # when the mode never reaches the model (Raw, formatting off).
            candidates = formatting.build_prefill_prompt_candidates(
                self._session_config(session),
                bundle_id=ctx.get("bundle_id"),
                app_name=ctx.get("app_name"),
                explicit_mode=ctx.get("mode"),
                entities=ctx.get("entities"),
            )
            if not candidates:
                return

            cancel = session.cleanup_warmup_cancel

            async def run() -> None:
                try:
                    await prepare(candidates, cancel_event=cancel)
                except asyncio.CancelledError:
                    raise
                except Exception:  # noqa: BLE001 — the warm-up is an optimization
                    log.exception("session %s cleanup warm-up failed", session.id)

            task = asyncio.create_task(run())
            session.cleanup_warmup = task
            self._warming_sessions.add(session)
            task.add_done_callback(lambda _done: self._warming_sessions.discard(session))
        except Exception:  # noqa: BLE001 — the warm-up is an optimization
            log.exception("session %s cleanup warm-up did not start", session.id)

    async def _finish_cleanup_warmup(
        self,
        session: Session | None,
        budget_s: float,
        wait_s: float,
    ) -> float | None:
        """Let the stop-time warm-up free the worker before cleanup queues on it.

        The warm-up gets `wait_s` to finish, since it extends the prompt cache
        this cleanup reads, and is then cancelled. Cleanup keeps waiting for
        it up to its own budget, so a warm-up that ignores the cancel but
        progresses only delays cleanup. One that outlives the budget is wedged.

            stop ─► warm-up ───────────────┬─► cleanup ─► final
                    ├─ wait_s ─┤ cancel    │
                    ├──────── budget_s ────┴─► (past it) raw + retire

        Returns cleanup's queue timeout: 0.0 for a wedged warm-up, so cleanup
        returns raw and retires the worker once, else None (the default).
        Returns at once when the final is cancelled.
        """
        task = session.cleanup_warmup if session is not None else None
        if session is None or task is None or task.done():
            return None

        started = time.monotonic()
        await self._wait_for_warmup(session, task, started + min(wait_s, budget_s))
        if not task.done() and not session.finalize_cancel.is_set():
            session.cleanup_warmup_cancel.set()
            if wait_s > 0:
                log.warning("cleanup warm-up still running after %.1fs — cancelled", wait_s)
            await self._wait_for_warmup(session, task, started + budget_s)
        if task.done() or session.finalize_cancel.is_set():
            return None

        log.error("cleanup warm-up still running after the %.1fs cleanup budget", budget_s)
        return 0.0

    @staticmethod
    async def _wait_for_warmup(
        session: Session,
        task: asyncio.Task[Any],
        deadline: float,
    ) -> None:
        """Wait for a warm-up until the monotonic `deadline` or the final's cancel."""
        while not task.done() and not session.finalize_cancel.is_set():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            await asyncio.wait({task}, timeout=min(remaining, FINALIZE_CANCEL_POLL_S))

    async def _settle_cleanup_warmup(self, session: Session) -> None:
        """Cancel a session's stop-time warm-up and wait for it to stop.

        Bounded by CLEANUP_WARMUP_SETTLE_S. A warm-up still running after that
        is wedged; the next cleanup's queue timeout or the warm-up's own
        watchdog retires its worker.
        """
        session.cleanup_warmup_cancel.set()
        task = session.cleanup_warmup
        if task is None or task.done():
            return

        done, _ = await asyncio.wait({task}, timeout=CLEANUP_WARMUP_SETTLE_S)
        if not done:
            log.warning("session %s cleanup warm-up still running %.1fs after cancel",
                        session.id, CLEANUP_WARMUP_SETTLE_S)

    async def _apply_formatting(
        self,
        raw: str,
        bundle_id: str | None,
        app_name: str | None,
        explicit_mode: str | None,
        entities: list[dict[str, str]] | None = None,
        cancel_event: threading.Event | None = None,
        session: Session | None = None,
        config_snapshot: Config | None = None,
    ) -> tuple[str, str, int, bool, str]:
        """Run the gate + optional LLM cleanup. Returns
        (text, mode_name, cleanup_ms, cleanup_applied, reason). Shared by live
        finalize and history reprocessing; `session` is the live dictation,
        whose stop-time warm-up the cleanup waits for."""
        self._idle_since = None
        config = config_snapshot or self.config
        gate = formatting.run_gate(
            raw,
            config,
            bundle_id=bundle_id,
            app_name=app_name,
            explicit_mode=explicit_mode,
            entities=entities,
        )
        allowed_terms = formatting.cleanup_vocabulary(config, gate.mode, entities)
        if session is not None:
            session.context_used = gate.context_used if gate.use_llm else ()
        if not raw.strip():
            return "", gate.mode.name, 0, False, "empty_transcript"
        if gate.use_llm and not gate.romanize and config.cleanup_backend != "local":
            remote = await self._remote_formatting(gate, config, allowed_terms, cancel_event, session)
            if remote is not None:
                return remote
        native_context = None
        router = self.cleanup if isinstance(self.cleanup, NativeCleanupRouter) else None
        if (router is not None and router.native_enabled and not router.native_error
                and _cleanup_units(gate.text) <= CLEANUP_SINGLE_CALL_UNITS):
            native_context = build_native_context(
                gate, config, raw, app_name=app_name, entities=entities)
        desired_loaded = bool(self.cleanup and self.cleanup.loaded)
        load_needed = (session is not None and gate.use_llm
                       and self.cleanup is not None and not desired_loaded)
        if load_needed:
            await self._send({
                "event": "finalize_progress", "session": session.id,
                "stage": "cleanup_load", "completed": 0, "total": 1,
                "stall_after_s": self._cleanup_load_stall_s(),
            })
        cleanup_ready = False
        if gate.use_llm:
            if native_context is not None:
                cleanup_ready = await router.ensure_native_loaded(cancel_event)
                if not cleanup_ready:
                    native_context = None
            if native_context is None:
                cleanup_ready = await self._ensure_cleanup_loaded(cancel_event)
        if load_needed and cleanup_ready:
            await self._send({
                "event": "finalize_progress", "session": session.id,
                "stage": "cleanup_load", "completed": 1, "total": 1,
                "stall_after_s": self._cleanup_stall_s(),
            })
        if gate.use_llm and self.cleanup is not None and cleanup_ready:
            prefix_candidates = formatting.build_prefill_prompt_candidates(
                config,
                bundle_id=bundle_id,
                app_name=app_name,
                explicit_mode=explicit_mode,
                entities=entities,
                romanize=gate.romanize,
            )
            # The one-call path below is unchanged for short dictations. Long
            # text uses streaming's cleanup call and one final postprocess.
            source = gate.text if gate.romanize else formatting.encode_breaks(gate.text)
            long_text = _cleanup_units(gate.text) > CLEANUP_SINGLE_CALL_UNITS
            if (len(gate.text) <= NATIVE_SINGLE_CALL_CHARS
                    and _SCRIPT_CHAR_RE.search(gate.text)):
                # Main sends a short native-script take through one prompt;
                # character-based splitting is only for long recordings.
                long_text = False
            # Romanization cannot use the warm-up's prompt, so it cancels the
            # warm-up at once. The budget is the cleanup's own hard wall.
            timeout_ms = ROMANIZE_TIMEOUT_MS if gate.romanize else adaptive_timeout_ms(source)
            queue_timeout_s = await self._finish_cleanup_warmup(
                session,
                budget_s=timeout_ms / 1000.0 + HARD_TIMEOUT_GRACE_S,
                wait_s=0.0 if gate.romanize else CLEANUP_WARMUP_WAIT_S,
            )
            if long_text:
                piece_context = None
                if (router is not None and router.native_enabled and not router.native_error
                        and not gate.romanize):
                    piece_context = build_native_context(
                        gate, config, raw, app_name=app_name, entities=entities)
                context = _CleanupContext(
                    gate.system_prompt or STATIC_SYSTEM_PROMPT,
                    allowed_terms,
                    prefix_candidates,
                    piece_context,
                    stream_rewrite=gate.rewrite,
                    stream_examples=gate.examples,
                )
                result = await self._clean_piece_sequence(
                    source, context,
                    cancel_event=cancel_event,
                    romanize=gate.romanize,
                    queue_timeout_s=queue_timeout_s,
                    progress_session=session,
                    input_stage=_InputStage.gated,
                )
                text = formatting.postprocess(result.text, gate)
                reason = (
                    "chunked" if result.applied else
                    "partial_cleanup" if result.partial else "cleanup_unavailable"
                )
                return text, gate.mode.name, result.ms, result.applied, reason
            # The model gets gate.text, NOT raw: the gate already converted
            # spoken break commands ("now a new line") into real line breaks
            # (fillers only when a mode recipe opts in; the model owns them
            # otherwise). Passing raw here (the original bug) showed
            # the model the literal words, which it dutifully kept as content.
            if gate.romanize:
                # Transliteration: skip the length-ratio guard and allow longer.
                kwargs = dict(timeout_ms=timeout_ms, check_ratio=False, cancel_event=cancel_event,
                              prefix_candidates=prefix_candidates,
                              queue_timeout_s=queue_timeout_s)
                if native_context is not None:
                    # The student is trained on romanize; its JSON flag carries it.
                    result = await router.cleanup_dictation(
                        gate.text, gate.system_prompt or STATIC_SYSTEM_PROMPT,
                        native_context, **kwargs)
                else:
                    result = await self.cleanup.cleanup(
                        gate.text, gate.system_prompt or STATIC_SYSTEM_PROMPT, **kwargs)
            else:
                kwargs = dict(timeout_ms=timeout_ms, cancel_event=cancel_event,
                    allowed_terms=allowed_terms, prefix_candidates=prefix_candidates,
                    copy_draft=not gate.rewrite, queue_timeout_s=queue_timeout_s)
                if gate.rewrite:
                    # Formal tone and user examples ask for changed wording:
                    # the copy guard would reject it, so a length check runs
                    # on the result below instead.
                    kwargs["check_ratio"] = False
                if gate.examples:
                    kwargs["examples"] = gate.examples
                if native_context is not None:
                    result = await router.cleanup_dictation(
                        formatting.encode_breaks(gate.text), gate.system_prompt or STATIC_SYSTEM_PROMPT,
                        native_context, **kwargs)
                else:
                    result = await self.cleanup.cleanup(
                        formatting.encode_breaks(gate.text), gate.system_prompt or STATIC_SYSTEM_PROMPT,
                        **kwargs)
            if session is not None:
                # A one-piece dictation uses the unchanged model call above;
                # its completion still advances the same app stall detector.
                await self._send({
                    "event": "finalize_progress", "session": session.id,
                    "stage": "cleanup", "completed": 1, "total": 1,
                    "stall_after_s": STALL_FLOOR_S,
                })
            rejected = (formatting.rewrite_guard(gate.text, result.text)
                        if result.applied and gate.rewrite and not gate.romanize else None)
            if rejected:
                log.warning("rewrite guard tripped (%s) — deterministic cleanup", rejected)
                text = formatting.postprocess(self._deterministic_cleanup(raw), gate)
                return text, gate.mode.name, result.ms, False, rejected
            if result.applied:
                text = formatting.postprocess(result.text, gate)
            else:
                text = formatting.postprocess(self._deterministic_cleanup(raw), gate)
            return text, gate.mode.name, result.ms, result.applied, result.reason or "llm"
        if gate.use_llm:
            # Cleanup LLM not ready (still warming after launch) or disabled: run
            # the same deterministic fallback so spoken punctuation ("full stop")
            # never leaks as literal text while the model loads.
            text = formatting.postprocess(self._deterministic_cleanup(raw), gate)
            return text, gate.mode.name, 0, False, "cleanup_unavailable"
        return gate.text, gate.mode.name, 0, False, gate.reason

    async def _remote_formatting(
        self, gate: Any, config: Config, allowed_terms: list[str],
        cancel_event: threading.Event | None, session: Session | None,
    ) -> tuple[str, str, int, bool, str] | None:
        """One cleanup on the configured Ollama or CLI backend.

        Returns None on any failure — not installed, timeout, network error,
        an answer instead of a transcript — and the caller cleans locally as
        if no backend were set. The same output guard as local cleanup runs
        here: a remote model is no more trusted to transcribe than ours.
        """
        backend = config.cleanup_backend
        target = config.cleanup_ollama_model if backend == "ollama" else config.cleanup_cli
        if backend == "cli" and not target:
            return None
        source = formatting.encode_breaks(gate.text)
        timeout_s = remote_timeout_s(backend, source)
        if session is not None:
            # The app's stall watchdog must outlast this attempt plus the
            # local cleanup that follows a failed one.
            await self._send({
                "event": "finalize_progress", "session": session.id,
                "stage": "cleanup", "completed": 0, "total": 1,
                "stall_after_s": timeout_s + self._cleanup_stall_s(),
            })
        result = await self.remote.run(
            backend, target, gate.system_prompt or STATIC_SYSTEM_PROMPT, source,
            gate.examples, timeout_s=timeout_s, cancel_event=cancel_event)
        reason = result.reason
        if result.ok:
            reason = (formatting.rewrite_guard(source, result.text) if gate.rewrite
                      else check_divergence(source, result.text, allowed_terms))
        if reason:
            log.warning("%s cleanup not used (%s) after %dms — cleaning locally",
                        backend, reason, result.ms)
            return None
        if session is not None:
            await self._send({
                "event": "finalize_progress", "session": session.id,
                "stage": "cleanup", "completed": 1, "total": 1,
                "stall_after_s": STALL_FLOOR_S,
            })
        return (formatting.postprocess(result.text, gate), gate.mode.name,
                result.ms, True, backend)

    async def _cmd_test_dictionary(self, msg: dict[str, Any]) -> None:
        """Model-free: what the Dictionary does to a sentence in a mode."""
        text = msg.get("text")
        mode = msg.get("mode")
        if not isinstance(text, str) or len(text) > text_formatting.MAX_TEXT_CHARS:
            await self._send({"event": "dictionary_tested", "id": msg.get("id"),
                              "error": "Enter some text to test."})
            return
        report = formatting.test_dictionary(
            self.config, text, mode if isinstance(mode, str) else None)
        await self._send({"event": "dictionary_tested", "id": msg.get("id"), **report})

    async def _cmd_detect_cleanup_backends(self, msg: dict[str, Any]) -> None:
        async def run() -> None:
            found = await self.remote.detect()
            await self._send({"event": "cleanup_backends", "id": msg.get("id"), **found})
        self._spawn_remote_job(run())

    async def _cmd_benchmark_cleanup(self, msg: dict[str, Any]) -> None:
        """Time one sample on a named backend without changing settings."""
        backend = msg.get("backend") if msg.get("backend") in VALID_BACKENDS else self.config.cleanup_backend
        model = msg.get("model") if isinstance(msg.get("model"), str) else ""
        if not model:
            model = (self.config.cleanup_ollama_model if backend == "ollama"
                     else self.config.cleanup_cli if backend == "cli" else self.config.cleanup_model)
        sample = msg.get("text") if isinstance(msg.get("text"), str) and msg["text"].strip() else BENCHMARK_SAMPLE
        sample = sample.strip()[:2_000]
        reply: dict[str, Any] = {"event": "cleanup_benchmark", "id": msg.get("id"),
                                 "backend": backend, "model": model, "ok": False,
                                 "ms": 0, "text": "", "error": None}

        async def run() -> None:
            try:
                if backend == "local":
                    busy = (self._adopting or self.session is not None or self._starting
                            or self._finalizing or self._reprocessing or self._editing
                            or self._planning or self._action_session is not None)
                    if busy or self.cleanup is None or not await self._ensure_cleanup_loaded(None):
                        reply["error"] = ("Velora is busy. Try again in a moment." if busy
                                          else "The writing model is not ready.")
                    else:
                        started = time.perf_counter()
                        result = await self.cleanup.cleanup(
                            sample, STATIC_SYSTEM_PROMPT, copy_draft=True)
                        reply.update(ok=result.applied, text=result.text,
                                     ms=int((time.perf_counter() - started) * 1000),
                                     error=None if result.applied else (result.reason or "failed"))
                else:
                    target = model
                    if backend == "ollama":
                        # A fixed sample sentence: the recommended model may
                        # be a cloud one. Name it so the run cannot re-pick.
                        target, _cloud = await self.remote.ollama_model(model, allow_cloud=True)
                        target = target or ""
                        reply["model"] = target
                    result = await self.remote.run(
                        backend, target, STATIC_SYSTEM_PROMPT, sample,
                        timeout_s=remote_timeout_s(backend, sample))
                    reply.update(ok=result.ok, text=result.text if result.ok else "",
                                 ms=result.ms, error=None if result.ok else result.reason)
            except Exception as exc:  # noqa: BLE001 — a benchmark must not raise
                log.exception("cleanup benchmark failed")
                reply["error"] = str(exc)
            await self._send(reply)
        self._spawn_remote_job(run())

    def _spawn_remote_job(self, coroutine: Any) -> None:
        """Backend probes can take seconds; never hold the socket reader."""
        task = asyncio.create_task(coroutine)
        self._remote_jobs.add(task)
        task.add_done_callback(self._remote_jobs.discard)

    @staticmethod
    def _deterministic_cleanup(raw: str) -> str:
        """Best-effort no-LLM cleanup shared by every fallback path: scrub
        fillers, apply spoken newline commands, and normalize dictated
        punctuation (guarded against noun usage)."""
        return formatting.normalize_spoken_punctuation(
            formatting.apply_spoken_commands(formatting.scrub_fillers(raw)))

    def _allowed_terms(self, mode: Any, entities: list[dict[str, Any]] | None = None) -> list[str]:
        """Exact spellings the active cleanup prompt is allowed to introduce:
        personal vocabulary, the resolved mode's vocabulary, and the same
        screen terms the prompt and native student receive."""
        return formatting.cleanup_vocabulary(self.config, mode, entities)

    # ---------------- STT glossary + idle vocab mining (smartness-v2 §4) ----------------

    def _glossary(self, entities: list[dict[str, Any]] | None = None,
                  mode: Any = None) -> str | None:
        """The whisper initial_prompt for the current config + screen context.
        Screen terms pass the cleanup prompt's bounded, injection-screened
        sanitizer, so nearby free text and instruction-shaped values stay out.
        Words scoped to the session's mode count as the user's own."""
        return build_glossary_prompt(
            list(dict.fromkeys(self.config.user_vocabulary + self.config.mode_vocabulary(mode))),
            self.config.learned_vocabulary,
            self.config.auto_vocabulary,
            formatting.context_terms(entities, _STT_CONTEXT_TYPES),
        )

    @staticmethod
    def _session_hotwords(config: Config, mode: Any = None,
                          entities: list[dict[str, Any]] | None = None) -> list[str]:
        """Qwen3-ASR hotwords, most trusted first; the backend dedups and caps
        at 24, so lower-priority learned and auto-mined terms fill what's left."""
        return (config.user_vocabulary + config.mode_vocabulary(mode)
                + formatting.context_terms(entities, _STT_CONTEXT_TYPES)
                + config.learned_vocabulary + config.auto_vocabulary)

    def _meeting_glossary(self) -> str | None:
        """Conservative prompt for long-form meeting transcription.

        Explicit vocabulary and corrections are durable user signals.
        Auto-mined terms are guesses derived from prior STT output; repeating
        them across hundreds of meeting chunks amplified bad spellings and
        triggered costly prompt-free retries in real runs.
        """
        return build_glossary_prompt(
            self.config.user_vocabulary,
            self.config.learned_vocabulary,
            [],
            [],
        )

    def _schedule_mining(self, delay: float = MINE_IDLE_S) -> None:
        """(Re)arm the idle miner: cancel any pending run and wait again from
        now. Called after every final and once after startup model load."""
        if self.shutdown.is_set():
            return
        self._start_next_recovery()
        if self._miner_task is not None and not self._miner_task.done():
            self._miner_task.cancel()
        self._miner_task = asyncio.create_task(self._mine_when_idle(delay))

    async def _cancel_idle_mining(self) -> None:
        """Preempt mining and wait until its Darwin demotion is restored.

        Cancelling the task without awaiting it leaves a small race where a
        user-visible meeting starts while the miner's `_batch_jobs` lease is
        still active. The meeting would then inherit background scheduling —
        exactly the latency regression this boundary is meant to prevent.
        """
        task = self._miner_task
        if task is None:
            return
        self._mine_cancel.set()
        task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await task
        if self._miner_task is task:
            self._miner_task = None

    async def _mine_when_idle(self, delay: float) -> None:
        """Run mining steps across idle windows. Every iteration re-checks that
        the engine is truly idle; a starting session cancels this task outright
        (see _cmd_start). Failures are logged and dropped — background work
        must never affect dictation."""
        try:
            while True:
                await asyncio.sleep(delay)
                delay = MINE_IDLE_S
                pressure = await asyncio.to_thread(_memory_pressure_level)
                if (
                    self.shutdown.is_set()
                    or self.session is not None
                    or self._starting
                    or self._finalizing
                    or self._reprocessing
                    or self._editing
                    or self._transcribing
                    or self._meeting_notes_running
                    or self._planning
                    or self._action_session is not None
                    or not (self.cleanup is not None and self.cleanup.loaded)
                    or not self.config.vocab_mining
                    or not self.config.cleanup_enabled
                ):
                    return
                # Keep the history cursor untouched while memory is pressured.
                # Optional mining must not page in the shared model or trigger
                # a timeout/reload just before the next dictation needs it.
                if pressure >= _MEMORY_PRESSURE_WARNING:
                    continue
                if self._miner is None:
                    self._miner = VocabMiner(self.config.home, self._mine_generate)
                # Idle mining is the definition of interruptible batch work —
                # run it demoted so an "idle" machine stays cool and quiet.
                self._begin_batch_job(lower_priority=True)
                try:
                    more = await self._miner.step()
                finally:
                    self._end_batch_job(lower_priority=True)
                if self._miner.last_step_new_terms:
                    # Make the new terms live (cleanup vocab + next glossary).
                    # Counts only — never term values — in the log.
                    self.config.reload()
                    log.info("vocab mining added %d terms", self._miner.last_step_new_terms)
                    await self._send({
                        "event": "vocabulary_promoted",
                        "count": self._miner.last_step_new_terms,
                    })
                if not more:
                    return
        except Exception:  # noqa: BLE001 — idle work must never break the engine
            log.exception("vocab mining failed")

    async def _mine_generate(self, system_prompt: str, user_text: str) -> str:
        """Generation hook for the miner: reuse the cleanup engine with a short
        budget. check_ratio=False because extraction is not a cleanup (the
        miner validates every line deterministically anyway); a not-applied
        result returns "" so echoed input is never parsed as terms.

        Preemption: `_cmd_start` sets `_mine_cancel`, and the generation loop
        yields within one token — a dictation's cleanup never waits multiple
        seconds behind background mining (review finding)."""
        engine = self.cleanup
        if engine is None or not engine.loaded:
            return ""
        self._mine_cancel.clear()
        result = await engine.cleanup(
            user_text, system_prompt, timeout_ms=4000, check_ratio=False,
            cancel_event=self._mine_cancel,
        )
        self._restart_if_cleanup_unhealthy()
        return result.text if result.applied else ""

    def _archive_audio_bg(self, session: Session) -> str | None:
        """Kick off archiving the session's PCM without blocking the caller.
        Returns the deterministic clip name the write will produce (None when
        archiving is off/empty). The active spool remains until the app acks
        its durable History row, so a failed write or app crash is recoverable."""
        spool = session.spool
        session.spool = None
        if spool is None:
            return None
        spool.close()

        async def _write() -> bool:
            recovered = await asyncio.to_thread(
                self.audio.recover_interrupted, (session.id,)
            )
            saved = any(item.session == session.id for item in recovered)
            if saved:
                # Prune is an O(clips) stat sweep — also off the hot path.
                await self._prune_audio_bg()
            return saved

        task = asyncio.create_task(_write())
        self._pending_final_sessions.add(session.id)
        self._final_archives[session.id] = task
        self._archive_tasks.add(task)
        task.add_done_callback(self._archive_tasks.discard)
        return self.audio.name_for(session.id)

    async def _prune_audio_bg(self) -> None:
        with contextlib.suppress(Exception):
            await asyncio.to_thread(
                self.audio.prune, self.config.audio_retention_days, self.config.audio_max_bytes
            )

    # ---------------- misc commands ----------------

    async def _cmd_status(self) -> None:
        await self._send(
            {
                "event": "status",
                "stt_ready": self.stt_ready.is_set(),
                "state": "recording" if self.session is not None else "idle",
                "stt_model": self.stt.model_id,
                "cleanup_model": self.config.cleanup_model,
                "recommended_cleanup_model": models.recommended_cleanup_model(),
                "language_scope": self.config.language_scope,
                "recommended_stt_model": models.recommended_stt_model(
                    self.config.language_scope),
                "cleanup_enabled": self.config.cleanup_enabled,
                "cleanup_loaded": bool(self.cleanup and self.cleanup.loaded),
                "active_cleanup_model": (getattr(self.cleanup, "effective_model_id", self.cleanup.model_id)
                                         if self.cleanup is not None else None),
                "save_audio": self.config.save_audio,
                "audio_retention_days": self.config.audio_retention_days,
                "language": self.config.language,
                "romanize_output": self.config.romanize_output,
                "models": models.registry_payload(),
                "version": __version__,
            }
        )

    async def _cmd_remove_model(self, msg: dict[str, Any]) -> None:
        model = msg.get("model")
        protected = {self.stt.model_id, self.config.stt_model, self.config.cleanup_model}
        if self._keyboard_backend is not None:
            protected.add(self._keyboard_backend.model_id)
        if self._reprocess_backend is not None:
            protected.add(self._reprocess_backend.model_id)
        protected.update(self._model_targets.values())
        error = None
        if not isinstance(model, str) or models.lookup(model) is None:
            error = "Only Velora-managed model copies can be removed."
        elif (model in protected or not self._cleanup_model_is_idle()
              or self._stt_pending or self._adopting
              or any(not job.done() for job in self._model_jobs.values())):
            error = "Model files are in use. Wait for current work and choose another model."
        else:
            try:
                await self._downloads.remove(model)
                await self._publish_downloads(force=True)
            except (OSError, ValueError, DownloadError):
                error = "Model files could not be removed. Another process may be using them."
        await self._send({
            "event": "status", "removed_model": model if error is None else None,
            "storage_error": error,
        })

    async def _cmd_set_model(self, msg: dict[str, Any], *, wait: bool = True) -> None:
        model = msg.get("model")
        request_id = msg.get("request_id")
        valid_model = isinstance(model, str) and bool(model)
        info = models.lookup(model) if valid_model else None
        kind = msg.get("kind") or (info.kind if info else "stt")
        valid_kind = kind in ("stt", "cleanup")
        if request_id is not None and (not isinstance(request_id, str) or not request_id
                                      or len(request_id) > _MODEL_REQUEST_ID_MAX):
            await self._set_model_error(model if valid_model else None,
                kind if valid_kind else None, None, "set_model: invalid 'request_id'")
            return
        if not valid_model:
            await self._set_model_error(None, kind if valid_kind else None, request_id,
                                        "set_model: missing 'model'")
            return
        if not valid_kind:
            await self._set_model_error(model, None, request_id, "set_model: unknown kind")
            return
        if (self.session is not None or self._reprocessing or self._transcribing
                or self._meeting_notes_running or self._editing or self._planning
                or self._action_session is not None):
            await self._set_model_error(model, kind, request_id,
                "set_model: busy (dictation, transcription, edit, or action in progress)")
            return
        if self.shutdown.is_set():
            await self._set_model_error(model, kind, request_id, SET_MODEL_SHUTTING_DOWN)
            return
        # Duplicate same-target requests share a job, not their reply identity.
        # Repeated IDs are deduplicated; excess distinct IDs are rejected before
        # queuing, so a stalled acquisition cannot retain unbounded metadata.
        previous = self._model_jobs.get((model, kind))
        if (self._model_targets.get(kind) == model
                and self._model_origins.get(kind) is _ModelJobOrigin.selection
                and previous is not None and not previous.done()):
            replies = self._model_notifications.get((kind, self._model_generation[kind]))
            requests = replies.requests if replies is not None else []
            if request_id not in requests and len(requests) >= _MODEL_REQUESTS_MAX:
                await self._set_model_error(model, kind, request_id,
                    "set_model: too many pending selection requests")
                return
        task = self._queue_model_job(model, kind, client_generation=self._client_gen)
        replies = self._model_notifications.setdefault((kind, self._model_generation[kind]),
            _ModelReplies([], self._client_gen, self.writer))
        if request_id not in replies.requests:
            replies.requests.append(request_id)
        if wait:
            try:
                error = await asyncio.shield(task)
            except asyncio.CancelledError:
                task.cancel()
                while not task.done():
                    with contextlib.suppress(asyncio.CancelledError):
                        await asyncio.wait({task})
                raise
            if isinstance(error, Exception):
                raise error

    def _save_model_choice(self, key: str, model_id: str) -> None:
        """Save `model_id` as the config's `key`.

        A save that fails, on a full disk say, leaves the in-memory config
        as it was, so it never names a model the switch did not put in place.
        """
        previous = self.config.data.get(key)
        self.config.data[key] = model_id
        try:
            self.config.save(keys={key})
        except Exception:
            self.config.data[key] = previous
            raise

    async def _close_replaced(self, old: CleanupProcess) -> None:
        """Close the cleanup engine a switch replaced.

        A failure here is logged, never replied: the switch it follows is
        saved, and the close has reaped the old worker either way. A cancel
        is logged too, and raised.
        """
        close = asyncio.create_task(old.aclose())
        try:
            await asyncio.shield(close)
        except asyncio.CancelledError:
            while not close.done():
                with contextlib.suppress(asyncio.CancelledError):
                    await asyncio.wait({close})
            if not close.cancelled():
                close.exception()
            log.warning("replaced cleanup engine close cancelled")
            raise
        except Exception:
            log.exception("replaced cleanup engine close failed")

    async def _stt_for_reprocess(self, model_id: str, language: str) -> STTBackend:
        """Return a loaded backend for `model_id`: the live one if it matches,
        else a cached/freshly-loaded reprocessing backend."""
        if model_id == self.stt.model_id:
            if hasattr(self.stt, "language"):
                self.stt.language = language
            return self.stt
        cached = self._reprocess_backend
        if cached is not None and cached.model_id == model_id:
            if hasattr(cached, "language"):
                cached.language = language
            return cached
        result = None
        if not fake_stt_enabled():
            result = await self._downloads.ensure(model_id, "stt")
            await self._downloads.mark_loading(model_id, "stt", result.attempt)
            await self._publish_downloads()
        backend = None
        try:
            # Construction and loading both belong to auxiliary adoption;
            # either failure must leave the verified item out of loading.
            backend = create_backend(model_id, language)
            await self._load_stt_local(backend, result.path if result else None)
        except BaseException:
            if result is not None:
                await self._downloads.mark_failed(model_id, "stt", result.attempt, {
                    "category": "loading", "code": "model_load_failed",
                    "message": "Reprocessing model could not be loaded.", "retryable": False})
                await self._publish_downloads()
            if backend is not None:
                await self._close_stt_backend(backend)
            raise
        old = self._reprocess_backend
        self._reprocess_backend = backend
        if result is not None:
            # Auxiliary ready does not replace the primary serving model.
            await self._downloads.mark_aux_ready(model_id, "stt", result.attempt)
            await self._publish_downloads()
        if old is not None:
            await self._close_stt_backend(old)
        return backend

    # ---------------- saved-text formatting and mode previews ----------------

    async def _text_format_failed(self, request_id: Any, error: str, code: str) -> None:
        await self._send({"event": "text_format_failed", "request_id": request_id,
                          "error": error, "code": code})

    async def _cmd_format_text(self, msg: dict[str, Any]) -> None:
        try:
            raw, snapshot, mode = text_formatting.preview_input(msg, self.config)
        except ValueError as exc:
            await self._text_format_failed(msg.get("request_id"), str(exc), "invalid_arguments")
            return
        if (self._adopting or self.session is not None or self._starting or self._finalizing
                or self._reprocessing or self._transcribing or self._meeting_notes_running
                or self._editing or self._planning or self._action_session is not None):
            await self._text_format_failed(msg["request_id"],
                                           "Velora is busy. Try the preview again shortly.", "busy")
            return
        if self._miner_task is not None:
            self._miner_task.cancel()
        self._mine_cancel.set()
        self._cancel_action_cleanup()
        # Reuse editing's arbitration and preemption: the dictation hotkey
        # cancels a preview between tokens and continues to own the foreground.
        self._editing = True
        self._edit_cancel.clear()
        self._format_request_id = msg["request_id"]
        self._format_task = asyncio.create_task(
            self._run_format_text(dict(msg), raw, snapshot, mode, self._client_gen))

    async def _run_format_text(
        self, msg: dict[str, Any], raw: str, snapshot: Config, mode: str | None,
        client_generation: int,
    ) -> None:
        request_id = msg["request_id"]
        try:
            text, mode_name, cleanup_ms, applied, reason = await self._apply_formatting(
                raw, bundle_id=msg.get("bundle_id"), app_name=msg.get("app_name"),
                explicit_mode=mode, cancel_event=self._edit_cancel, config_snapshot=snapshot)
            if client_generation != self._client_gen:
                return
            if self._edit_cancel.is_set() or self.shutdown.is_set():
                await self._text_format_failed(request_id, "Preview cancelled.", "cancelled")
                return
            await self._send({
                "event": "text_formatted", "request_id": request_id, "raw": raw,
                "text": text, "mode": mode_name, "cleanup_ms": cleanup_ms,
                "cleanup_applied": applied, "reason": reason,
            })
            self._restart_if_cleanup_unhealthy()
        except asyncio.CancelledError:
            self._edit_cancel.set()
            raise
        except Exception:
            log.exception("text formatting failed")
            if client_generation == self._client_gen:
                await self._text_format_failed(request_id, "Could not format this text. Try again.", "failed")
        finally:
            if self._format_request_id == request_id:
                self._format_request_id = None
                self._format_task = None
                self._editing = False
            self._schedule_mining()

    # ---------------- safe voice edit ----------------

    async def _cmd_edit_text(self, msg: dict[str, Any]) -> None:
        """Transform selected text per a spoken instruction (Safe Voice Edit).

        Interactive — the user is waiting on the paste — so it refuses
        rather than queues when the model is owned by something else. Scope
        safety is structural (the app can only replace the selection it
        sent); content safety is the benchmarked prompt contract plus the
        deterministic instruction-echo backstop, and `applied: false` always
        returns the original text so a failed edit pastes nothing new.
        """
        async def fail(error: str, code: str = "failed") -> None:
            await self._send({
                "event": "edit_failed", "id": msg.get("id"),
                "code": code, "error": error,
            })

        if self.session is not None or self._starting or self._finalizing:
            await fail("edit: busy (dictation in progress)", "busy")
            return
        if (self._reprocessing or self._transcribing
                or self._meeting_notes_running or self._editing):
            await fail("edit: busy (another job in progress)", "busy")
            return
        text = msg.get("text")
        instruction = msg.get("instruction")
        if not isinstance(text, str) or not text.strip():
            await fail("edit: missing 'text'", "invalid_arguments")
            return
        if not isinstance(instruction, str) or not instruction.strip():
            await fail("edit: missing 'instruction'", "invalid_arguments")
            return
        if len(text) > editing.MAX_TEXT_CHARS:
            await fail(f"edit: selection over {editing.MAX_TEXT_CHARS} characters",
                       "too_large")
            return
        if len(instruction) > editing.MAX_INSTRUCTION_CHARS:
            await fail("edit: instruction too long", "too_large")
            return
        # Idle vocab mining shares the single-thread cleanup executor and can
        # hold it for seconds. Without preempting it (as _cmd_start does), an
        # edit queues behind a mining step, blows its own from-submission
        # deadline, and would falsely mark the engine unhealthy → needless
        # restart. Cancel mining now; the miner reschedules after the edit.
        if self._miner_task is not None:
            self._miner_task.cancel()
        self._mine_cancel.set()
        self._cancel_action_cleanup()
        self._editing = True
        self._edit_cancel.clear()
        asyncio.create_task(self._run_edit_text(dict(msg), text, instruction))

    async def _run_edit_text(self, msg: dict[str, Any], text: str, instruction: str) -> None:
        try:
            # A pressure-hibernated model may take seconds to restore. Keep
            # that wait in this worker task so ping/edit_cancel stay live on
            # the socket dispatcher, and make the load itself cancellable.
            if self.cleanup is not None and not getattr(self.cleanup, "loaded", True):
                await self._send({"event": "edit_phase", "id": msg.get("id"),
                                  "phase": "loading",
                                  "stall_after_s": CleanupProcess.load_bound_s() + STALL_MARGIN_S})
            if self.cleanup is None or not await self._ensure_cleanup_loaded(
                    self._edit_cancel):
                code = "cancelled" if self._edit_cancel.is_set() else "cleanup_unavailable"
                error = ("edit: cancelled" if code == "cancelled"
                         else "edit: writing model unavailable")
                await self._send({
                    "event": "edit_failed", "id": msg.get("id"),
                    "code": code, "error": error,
                })
                return
            t0 = time.perf_counter()
            # A dedicated budget scaled to selection size — the default
            # adaptive timeout tops out at 6 s (tuned for dictation cleanup),
            # so a long selection would always "time out" mid-rewrite.
            timeout_ms = min(
                editing.MAX_EDIT_TIMEOUT_MS,
                max(editing.MIN_EDIT_TIMEOUT_MS,
                    len(text) * editing.EDIT_TIMEOUT_MS_PER_CHAR),
            )
            # Reset the app watchdog after cold load, before bounded inference.
            await self._send({"event": "edit_phase", "id": msg.get("id"),
                              "phase": "inference",
                              "stall_after_s": timeout_ms / 1000 + HARD_TIMEOUT_GRACE_S
                              + QUEUE_TIMEOUT_S + STALL_MARGIN_S})
            # Explicit vocabulary and learned corrections only, as for the
            # meeting glossary: auto-mined terms are guesses from prior STT
            # output, and an edit rewrites typed text the user already spelled.
            vocabulary = list(dict.fromkeys(
                self.config.user_vocabulary + self.config.learned_vocabulary))
            result = await self.cleanup.cleanup(
                text,
                editing.build_edit_prompt(instruction, vocabulary=vocabulary),
                timeout_ms=timeout_ms,
                check_ratio=False, cancel_event=self._edit_cancel)
            edited_core = result.text.strip()
            out = editing.restore_boundary_whitespace(text, edited_core)
            applied = bool(result.applied)
            reason = result.reason or ""
            if applied and not edited_core:
                applied, out, reason = False, text, "empty_output"
            elif applied and out == text:
                applied, out, reason = False, text, "no_change"
            elif applied and editing.instruction_echoed(text, instruction, out):
                # The one benchmarked failure mode (out-of-scope command
                # echoed into the document) — keep the selection unchanged.
                applied, out, reason = False, text, "instruction_echo"
            elif applied and len(out) > max(4 * len(text), len(text) + 2_000):
                applied, out, reason = False, text, "runaway_growth"
            if not applied and reason in editing.TIMEOUT_REASONS:
                await self._send({
                    "event": "edit_failed", "id": msg.get("id"),
                    "code": "cleanup_timeout",
                    "error": "edit: writing model timed out",
                })
                self._restart_if_cleanup_unhealthy()
                log.warning("edit_text timed out: %d chars reason=%s",
                            len(text), reason)
                return
            evt: dict[str, Any] = {
                "event": "edited",
                "text": out if applied else text,
                "applied": applied,
                "ms": int((time.perf_counter() - t0) * 1000),
            }
            if reason:
                evt["reason"] = reason
            if msg.get("id") is not None:
                evt["id"] = msg.get("id")
            await self._send(evt)
            self._restart_if_cleanup_unhealthy()
            log.info("edit_text: %d chars, applied=%s reason=%s ms=%d",
                     len(text), applied, reason or "-", evt["ms"])
        except Exception as exc:  # noqa: BLE001 — the app is waiting on an answer
            log.exception("edit_text failed")
            await self._send({
                "event": "edit_failed", "id": msg.get("id"),
                "code": "failed", "error": f"edit failed: {exc}",
            })
        finally:
            self._editing = False
            self._schedule_mining()

    def _drop_action_session(self, requested: Any) -> bool:
        """Forget the live action session (loop finished, cancelled, or the
        app gave up). A mismatched id is ignored so a stale `action_end` from
        a previous action cannot kill its successor's session. The return value
        also prevents that stale request from clearing the successor's KV
        prefix."""
        if self._action_session is None:
            return True
        if requested is not None and requested != self._action_id:
            return False
        self._action_session = None
        self._action_id = None
        self._action_terminal = False
        return True

    def _mark_action_terminal(self, requested: Any) -> bool:
        """Retain an ended loop until its exact owner sends action_end."""
        if self._action_session is None or requested != self._action_id:
            return False
        self._action_terminal = True
        return True

    async def _release_action_memory(self) -> None:
        """Best-effort removal of session-only planner KV state.

        The cleanup worker's model weights and dictation prefix remain warm.
        A busy worker means cancellation is still unwinding; the app always
        follows with `action_end`, which retries after the loop has stopped.
        """
        release = getattr(self.cleanup, "release_action_memory", None)
        if not callable(release):
            return
        try:
            await release()
        except Exception:  # noqa: BLE001 — hygiene must never fail a task
            log.debug("action memory release failed", exc_info=True)

    def _cancel_action_cleanup(self) -> None:
        task = self._action_cleanup_task
        self._action_cleanup_task = None
        if (task is not None and task is not asyncio.current_task()
                and not task.done()):
            task.cancel()

    def _cleanup_model_is_idle(self) -> bool:
        return self._idle_but_for_notes() and not self._meeting_notes_running

    def _idle_but_for_notes(self) -> bool:
        return not (
            self.shutdown.is_set()
            or self.session is not None
            or self._starting
            or self._finalizing
            or self._reprocessing
            or self._transcribing
            or self._editing
            or self._planning
            or self._action_session is not None
        )

    def _schedule_action_cleanup(self) -> None:
        """Release Action KV now, then hibernate only after verified idle.

        The task is deliberately detached from command dispatch. Both worker
        methods are best-effort, and every new foreground cleanup-model user
        cancels the task before starting.
        """
        self._cancel_action_cleanup()

        async def clean_when_idle() -> None:
            try:
                await self._release_action_memory()
                await asyncio.sleep(ACTION_HIBERNATE_IDLE_S)
                if self._cleanup_model_is_idle():
                    await self._hibernate_cleanup_if_pressured()
            except asyncio.CancelledError:
                raise
            finally:
                if self._action_cleanup_task is asyncio.current_task():
                    self._action_cleanup_task = None

        self._action_cleanup_task = asyncio.create_task(clean_when_idle())

    async def _ensure_cleanup_loaded(
        self,
        cancel_event: threading.Event | None = None,
    ) -> bool:
        self._cancel_action_cleanup()
        cleanup = self.cleanup
        if cleanup is None:
            return False
        if isinstance(cleanup, NativeCleanupRouter):
            try:
                return bool(await cleanup.ensure_loaded(cancel_event=cancel_event))
            except Exception:
                log.exception("selected writing model could not be restored")
                return False
        if getattr(cleanup, "loaded", True):
            return True
        ensure = getattr(cleanup, "ensure_loaded", None)
        if not callable(ensure):
            return False
        try:
            return bool(await ensure(cancel_event=cancel_event))
        except Exception:  # noqa: BLE001 — callers retain their normal fallback
            log.exception("writing model failed to leave hibernation")
            return False

    async def _hibernate_cleanup_if_pressured(self) -> None:
        cleanup = self.cleanup
        hibernate = getattr(cleanup, "hibernate", None)
        if not callable(hibernate):
            return
        pressure = await asyncio.to_thread(_memory_pressure_level)
        if self.config.memory_policy == "keep_ready" and self.config.cleanup_enabled:
            return
        if pressure < 2 and self.config.cleanup_enabled:
            return
        try:
            if await hibernate():
                log.info(
                    "writing model hibernated after action memory_pressure=%d",
                    pressure,
                )
        except Exception:  # noqa: BLE001 — memory hygiene cannot fail the action
            log.debug("writing model hibernation skipped", exc_info=True)

    async def _action_busy_reason(
        self, session: actions.ActionSession | None = None, *, check_cleanup: bool = True,
    ) -> tuple[str, str] | None:
        if self.session is not None or self._starting or self._finalizing:
            return ("action: busy (dictation in progress)", "busy")
        if (self._reprocessing or self._transcribing
                or self._meeting_notes_running or self._editing or self._planning):
            return ("action: busy (another job in progress)", "busy")
        if check_cleanup and self.cleanup is None and not (session is not None and (
            session.context.brain_backend != "local"
            or actions.needs_app_presentation(session)
            or actions.turn_is_observed_toggle_done({"done": True}, session)
            or action_skills.reply_for(session) is not None
        )):
            return ("action: writing model unavailable", "cleanup_unavailable")
        return None

    async def _wait_for_action_model_recovery(self) -> bool:
        """Wait once for CleanupProcess's bounded child replacement.

        Model infrastructure failure is not a bad action plan. Keeping this
        wait inside the current planning turn prevents the app from issuing a
        burst of fresh observations that exhausts the session's rejection cap
        while the same worker is still warming.
        """
        deadline = self._clock() + ACTION_MODEL_RECOVERY_WAIT_S
        wait_limit = self._clock() + ACTION_MODEL_RECOVERY_WAIT_MAX_S
        while not self._action_cancel.is_set() and not self.shutdown.is_set():
            cleanup = self.cleanup
            if cleanup is None:
                return False
            if getattr(cleanup, "loaded", True):
                return True
            if getattr(cleanup, "unhealthy", False):
                return False
            # A crash-loop backoff or a retired worker's exit delays the
            # replacement: wait until it is due, unless that outlasts the turn.
            recovery_deadline = self._recovery_deadline(cleanup)
            # A conservative retired-exit forecast can exceed the allowed
            # wait even when exit happens promptly. Cap actual elapsed waiting
            # once per request; progress never resets this absolute deadline.
            deadline = min(wait_limit, max(deadline, recovery_deadline))
            if self._clock() >= deadline:
                return False
            await asyncio.sleep(0.05)
        return False

    @staticmethod
    def _recovery_deadline(cleanup: object) -> float:
        """Monotonic time by which `cleanup`'s delayed replacement should have
        loaded (see CleanupProcess.recovery_deadline); 0 when none is delayed."""
        return getattr(cleanup, "recovery_deadline", None) or 0.0

    async def _cmd_action_start(self, msg: dict[str, Any]) -> None:
        """Action Mode, turn 1: open an observe→decide→act session.

        The transcript arrives RAW — cleanup would rewrite the very words that
        identify a person or an app. Safety lives in `actions.ActionSession`
        (budgets that span turns, the locked `sends` bit) plus the same
        `validate_plan` gate per batch, all re-checked independently by the
        app before anything touches the machine.
        """
        async def fail(error: str, code: str = "failed") -> None:
            await self._send({
                "event": "action_failed", "id": msg.get("id"),
                "code": code, "error": error,
            })

        transcript = msg.get("transcript")
        if not isinstance(transcript, str) or not transcript.strip():
            await fail("action: missing 'transcript'", "invalid_arguments")
            return
        if len(transcript) > actions.MAX_TRANSCRIPT_CHARS:
            await fail(
                f"action: command over {actions.MAX_TRANSCRIPT_CHARS} characters",
                "too_large")
            return
        context = actions.ActionContext.from_dict(msg.get("context"))
        context.transcript = transcript
        session = actions.ActionSession(
            transcript, context, require_target_verifier=True)
        busy = await self._action_busy_reason(session)
        if busy is not None:
            await fail(*busy)
            return
        self._cancel_action_cleanup()
        # A new action unconditionally replaces any live session: the only way
        # a session is still here is that the app abandoned it (crash, kill
        # mid-loop), and wedging Action Mode until an engine restart would be
        # a worse failure than dropping a loop nobody is driving.
        if self._action_session is not None:
            log.info("action_start: replacing an abandoned session %s", self._action_id)
            self._drop_action_session(self._action_id)
            await self._release_action_memory()
        self._action_session = session
        self._action_id = msg.get("id")
        self._action_terminal = False
        if self._miner_task is not None:
            self._miner_task.cancel()
        self._mine_cancel.set()
        self._planning = True
        self._action_cancel.clear()
        asyncio.create_task(self._run_action_turn(dict(msg), session,
                                                  session.first_message()))

    async def _cmd_action_observe(self, msg: dict[str, Any]) -> None:
        """Action Mode, turns 2+: the app reports what actually happened and
        what the screen says now; the session decides the next steps."""
        async def fail(error: str, code: str = "failed") -> None:
            await self._send({
                "event": "action_failed", "id": msg.get("id"),
                "code": code, "error": error,
            })

        session = self._action_session
        if session is None or msg.get("id") != self._action_id:
            await fail("action: no session with that id", "no_session")
            return
        busy = await self._action_busy_reason(session, check_cleanup=False)
        if busy is not None:
            await fail(*busy)
            return
        if self._action_terminal or session.finished:
            await fail("action: session already finished", "no_session")
            return
        if session.turns_used >= actions.MAX_TURNS:
            self._mark_action_terminal(self._action_id)
            await fail(f"action: ran out of turns (max {actions.MAX_TURNS})",
                       "turn_limit")
            return
        self._cancel_action_cleanup()
        observation = msg.get("observation")
        if not isinstance(observation, dict):
            await fail("action: missing 'observation'", "invalid_arguments")
            return
        message = session.observation_message(observation)
        busy = await self._action_busy_reason(session)
        if busy is not None:
            await fail(*busy)
            return
        # The app may spend tens of seconds carrying out a batch. Prevent the
        # idle miner from owning the one cleanup worker when the next
        # interactive planning turn arrives.
        if self._miner_task is not None:
            self._miner_task.cancel()
        self._mine_cancel.set()
        self._planning = True
        self._action_cancel.clear()
        asyncio.create_task(self._run_action_turn(
            dict(msg), session, message))

    async def _run_action_turn(self, msg: dict[str, Any],
                               session: actions.ActionSession,
                               message: str) -> None:
        """One model call → one validated turn. Shared by start and observe;
        `message` is the user-role text (command or observation)."""
        planning_released = False
        recovery_wait_attempted = False

        async def send_after_planning(payload: dict[str, Any]) -> None:
            """Publish only after a next turn is allowed through the busy gate.

            The socket write can yield. Marking planning idle first prevents a
            fast action_observe from being rejected, while the local flag keeps
            this turn's finally block from clearing a successor's planning bit.
            """
            nonlocal planning_released
            self._planning = False
            planning_released = True
            await self._send(payload)

        async def wait_for_model_recovery_once() -> bool:
            nonlocal recovery_wait_attempted
            if recovery_wait_attempted:
                return False
            recovery_wait_attempted = True
            return await self._wait_for_action_model_recovery()

        try:
            t0 = time.perf_counter()
            turn: dict[str, Any] | None = None
            last_error = ""
            model_unavailable_error = ""
            had_plan_error = False
            if (not self._action_cancel.is_set()
                    and actions.needs_app_presentation(session)):
                parsed = {"sends": False, "steps": [], "done": True}
                turn = session.accept_reply(json.dumps(
                    parsed, ensure_ascii=False, separators=(",", ":")))
            if self._action_cancel.is_set():
                self._drop_action_session(msg.get("id"))
                self._schedule_action_cleanup()
                await send_after_planning({
                    "event": "action_failed", "id": msg.get("id"),
                    "code": "cancelled", "error": "action: cancelled",
                })
                return
            # The switch the command names already shows the asked-for state
            # on this fresh observation: ends without a model call.
            if (turn is None
                    and actions.turn_is_observed_toggle_done(
                        {"done": True}, session)):
                log.info("action named switch already shows the requested "
                         "state; done without a model call")
                turn = session.accept_reply(
                    '{"sends":false,"steps":[],"done":true}')

            if turn is None:
                try:
                    skill = action_skills.reply_for(session)
                    if skill is not None:
                        turn = session.accept_reply(json.dumps(skill, ensure_ascii=False))
                except Exception:  # A refused skill leaves the controller its turn.
                    log.exception("action skill failed; controller runs")
            controller_attempts = [0, 1] if turn is None else []
            for attempt in controller_attempts:
                authoritative_ui_refusal = False
                # The repair carries the actual rejection: "not valid JSON"
                # teaches nothing when the JSON was fine and a rule was broken.
                prompt = session.system_prompt()
                attempt_message = message
                if attempt != 0 and last_error:
                    attempt_message += "\n" + actions.turn_repair_note(last_error)
                cold_prefix = session.controller_calls == 0
                turn_timeout_ms = (actions.FIRST_TURN_TIMEOUT_MS
                                   if cold_prefix
                                   else actions.PLAN_TIMEOUT_MS)
                brain = session.context.brain_backend
                result = None
                if brain != "local":
                    cli_result = await action_brain.plan_with_cli_brain(
                        brain, attempt_message, prompt,
                        timeout_ms=turn_timeout_ms,
                        cancel_event=self._action_cancel,
                    )
                    if cli_result.applied or self._action_cancel.is_set():
                        result = cli_result
                    else:
                        log.info(
                            "action brain %s unavailable (%s); falling back to local MLX",
                            brain, cli_result.reason)
                if result is None and (self.cleanup is None or (
                    getattr(self.cleanup, "hibernated", False)
                    and not await self._ensure_cleanup_loaded(self._action_cancel)
                )):
                    result = CleanupResult(message, False, 0, "not_loaded")
                if result is None:
                    result = await self.cleanup.cleanup(
                        attempt_message, prompt,
                        # The cold-start budget covers the session's FIRST
                        # controller call only; the repair uses the warm prefix.
                        # Without this the worst case (2×35s) outran the app's
                        # backstop and a healthy engine got cancelled
                        # mid-answer (review finding).
                        timeout_ms=turn_timeout_ms,
                        check_ratio=False,
                        cancel_event=self._action_cancel,
                        max_tokens=actions.PLAN_MAX_TOKENS,
                        # Every turn of a session shares the same system prompt;
                        # two synthetic user messages make their common token
                        # prefix exactly that prompt, so turn 2+ skips its ~2k
                        # tokens of prefill (~1.5s per turn on a 4B).
                        prefix_candidates=[(prompt, "a"), (prompt, "b")],
                        cache_scope="action",
                        max_input_tokens=actions.ACTION_MAX_INPUT_TOKENS,
                    )
                # Count only calls a worker ran. A plain `timeout` still
                # counts: its worker prefilled the prompt, and a second
                # cold budget would bring back the 2 x 35 s worst case.
                if result.reason not in _NOT_RUN_REASONS:
                    session.controller_calls += 1
                if self._action_cancel.is_set():
                    self._drop_action_session(msg.get("id"))
                    # action_cancel/action_end may have arrived while the
                    # cleanup process lock was held. It is free after the await
                    # above, so this is the authoritative retry.
                    self._schedule_action_cleanup()
                    await send_after_planning({
                        "event": "action_failed", "id": msg.get("id"),
                        "code": "cancelled", "error": "action: cancelled",
                    })
                    return
                if not result.applied:
                    if result.reason == "context_limit":
                        raise _ActionContextTooLarge(self._action_context_limit_message(result))
                    model_unavailable_error = (
                        f"model unavailable ({result.reason or 'no output'})")
                    # A call no worker ran rejected no reply: the next attempt
                    # gets the plain prompt, not a repair note about nothing.
                    if result.reason not in _NOT_RUN_REASONS:
                        last_error = model_unavailable_error
                    if attempt == 0:
                        await wait_for_model_recovery_once()
                    continue
                try:
                    reply_text = result.text
                    parsed = actions.parse_turn(reply_text)
                    settled = actions.settle_named_toggle(parsed, session)
                    if settled is not parsed:
                        log.info("action turn on the named switch resolved "
                                 "to %s", json.dumps(settled.get("steps"),
                                                     ensure_ascii=False))
                        parsed = settled
                        reply_text = json.dumps(
                            parsed, ensure_ascii=False, separators=(",", ":"))
                    bounded = actions.bound_observation_turn(parsed)
                    if bounded is not parsed:
                        parsed = bounded
                        reply_text = json.dumps(
                            parsed, ensure_ascii=False, separators=(",", ":"))
                    # Fast single-pass controller for ordinary UI navigation,
                    # clicks, toggles, menus, and non-send completion: skip the
                    # uncached UI-Action Reviewer and Goal Verifier LLM calls
                    # (saving 2-3 uncached prefills per turn). Retain the
                    # independent Target Verifier strictly for external sends
                    # and recipient-addressed content.
                    if actions.turn_requires_target_verifier(parsed, session):
                        authoritative_ui_refusal = True
                        verifier_prompt = actions.build_target_verifier_prompt()
                        verifier_message = actions.target_verifier_message(
                            session.transcript,
                            str(parsed.get("goal") or session.goal),
                            parsed.get("steps") or [], session.current_ui_snapshot)
                        if self.cleanup is None or (
                            getattr(self.cleanup, "hibernated", False)
                            and not await self._ensure_cleanup_loaded(self._action_cancel)
                        ):
                            raise _ActionModelUnavailable("target verifier unavailable (not_loaded)")
                        verdict = await self.cleanup.cleanup(
                            verifier_message, verifier_prompt,
                            timeout_ms=actions.VERIFIER_TIMEOUT_MS,
                            check_ratio=False,
                            cancel_event=self._action_cancel,
                            max_tokens=180,
                            cache_scope=None,
                            max_input_tokens=actions.ACTION_MAX_INPUT_TOKENS,
                        )
                        if self._action_cancel.is_set():
                            self._drop_action_session(msg.get("id"))
                            self._schedule_action_cleanup()
                            await send_after_planning({
                                "event": "action_failed", "id": msg.get("id"),
                                "code": "cancelled", "error": "action: cancelled",
                            })
                            return
                        if not verdict.applied:
                            if verdict.reason == "context_limit":
                                raise _ActionContextTooLarge(self._action_context_limit_message(verdict))
                            raise _ActionModelUnavailable(
                                "target verifier unavailable ("
                                + str(verdict.reason or "no output") + ")")
                        evidence = actions.parse_target_verdict(
                            verdict.text, session.current_ui_snapshot,
                            session.transcript)
                        token = uuid.uuid4().hex
                        session.state.allowed_ui_attestation = token
                        parsed = actions.attach_target_attestation(
                            parsed, evidence, token)
                        reply_text = json.dumps(
                            parsed, ensure_ascii=False, separators=(",", ":"))
                    turn = session.accept_reply(reply_text)
                    break
                except _ActionModelUnavailable as exc:
                    session.state.allowed_ui_attestation = None
                    last_error = str(exc)
                    model_unavailable_error = last_error
                    if attempt == 0:
                        await wait_for_model_recovery_once()
                except actions.PlanError as exc:
                    session.state.allowed_ui_attestation = None
                    had_plan_error = True
                    last_error = str(exc)
                    repeats = session.note_rejected_reply(result.text)
                    if repeats >= 2:
                        last_error = (
                            f"{exc}; model repeated an unchanged rejected plan; "
                            "inspect the fresh UI and choose a different action")
                    # The reply excerpt is the difference between diagnosing a
                    # systematic model spelling and guessing at it. Local log,
                    # same sensitivity as the goal lines already logged.
                    log.warning("action turn attempt %d rejected: %s — reply: %s",
                                attempt + 1, exc,
                                " ".join(result.text.split())[:220])
                    if authoritative_ui_refusal or repeats >= 2:
                        break

            ms = int((time.perf_counter() - t0) * 1000)
            if turn is None:
                if model_unavailable_error and not had_plan_error:
                    self._mark_action_terminal(msg.get("id"))
                    await send_after_planning({
                        "event": "action_failed", "id": msg.get("id"),
                        "code": "planner_unavailable",
                        "error": "the local action model did not recover: "
                                 + model_unavailable_error,
                        "ms": ms,
                    })
                    return
                # The session survives a rejected turn: no turn was consumed
                # (accept_reply raises before counting), and the app may ask
                # again with a fresh observation — which beats the inline
                # repair when the model is stuck on a shape. Bounded by its
                # own cap so a stuck model cannot be asked forever.
                session.rejections += 1
                if session.rejections >= 2:
                    self._mark_action_terminal(msg.get("id"))
                await send_after_planning({
                    "event": "action_failed", "id": msg.get("id"),
                    "code": "plan_invalid",
                    "error": f"could not plan that action: {last_error}",
                    "ms": ms,
                })
                return
            if "fail" in turn:
                self._mark_action_terminal(msg.get("id"))
                await send_after_planning({
                    "event": "action_failed", "id": msg.get("id"),
                    "code": "unsupported", "error": turn["fail"], "ms": ms,
                })
                return
            evt: dict[str, Any] = {
                "event": "action_turn", "turn": session.turns_used,
                "sends": bool(session.sends), "goal": session.goal,
                "steps": turn["steps"], "done": turn["done"], "ms": ms,
            }
            # A no-step done the named switch's state backs: the app re-reads
            # that exact element live before it reports anything.
            if turn["done"] and not turn["steps"]:
                observed = actions.observed_toggle(session)
                if observed is not None:
                    evt["observed"] = observed
            if msg.get("id") is not None:
                evt["id"] = msg.get("id")
            self._restart_if_cleanup_unhealthy()
            log.info("action turn %d: %d steps sends=%s done=%s ms=%d",
                     session.turns_used, len(turn["steps"]), session.sends,
                     turn["done"], ms)
            await send_after_planning(evt)
        except _ActionContextTooLarge as exc:
            self._mark_action_terminal(msg.get("id"))
            self._schedule_action_cleanup()
            if not planning_released:
                await send_after_planning({
                    "event": "action_failed", "id": msg.get("id"),
                    "code": "context_limit", "error": str(exc),
                })
        except Exception as exc:  # noqa: BLE001 — the app is waiting on an answer
            log.exception("action turn failed")
            self._mark_action_terminal(msg.get("id"))
            if not planning_released:
                await send_after_planning({
                    "event": "action_failed", "id": msg.get("id"),
                    "code": "failed", "error": f"action planning failed: {exc}",
                })
        finally:
            if not planning_released:
                self._planning = False
            self._schedule_mining()

    def _action_context_limit_message(self, result) -> str:
        active_ctx = getattr(self.cleanup, "max_context_tokens", None)
        limit = (min(actions.ACTION_MAX_INPUT_TOKENS, active_ctx)
                 if type(active_ctx) is int else actions.ACTION_MAX_INPUT_TOKENS)
        if result.input_tokens > 0:
            return f"screen context needs {result.input_tokens} tokens; the safe local limit is {limit}"
        return f"screen context exceeds the safe local limit ({limit} tokens)"



    async def _cmd_reprocess(self, msg: dict[str, Any]) -> None:
        msg = dict(msg)
        request_id = None
        try:
            if isinstance(msg.get("request_id"), str):
                request_id = str(uuid.UUID(msg["request_id"]))
        except ValueError:
            pass
        if request_id is not None:
            msg["request_id"] = request_id
        try:
            await self._admit_reprocess(msg)
        finally:
            if (request_id is not None and self._reprocess_request_id != request_id
                    and not any(queued.get("request_id") == request_id for queued, _ in self._recovery_queue)):
                await self._send({"event": "reprocess_activity", "request_id": request_id, "active": False})

    async def _admit_reprocess(self, msg: dict[str, Any]) -> None:
        """Re-transcribe a saved audio clip, optionally with a different model,
        mode, or language. Validates synchronously, then runs the (possibly
        slow) transcription off the dispatch loop so live control frames stay
        responsive. Emits a `reprocessed` event echoing the caller's id."""
        name = msg.get("audio")
        if not name or not isinstance(name, str):
            await self._reprocess_failed(
                msg, "reprocess: missing 'audio'", "invalid_arguments")
            return
        if msg.get("stt_model") in models.REMOVED_STT_MODELS:
            await self._reprocess_failed(
                msg, "reprocess: that speech model is no longer offered", "invalid_arguments")
            return
        recovery = msg.get("recovery") is True
        if recovery and (
            self.session is not None
            or self._starting
            or self._finalizing
            or self._reprocessing
            or self._transcribing
            or self._meeting_notes_running
            or self._editing
        ):
            self._enqueue_recovery(msg, name)
            return
        if self.session is not None:
            await self._reprocess_failed(
                msg, "reprocess: busy (dictation in progress)", "busy")
            return
        if (self._finalizing or self._reprocessing or self._transcribing
                or self._meeting_notes_running or self._editing):
            await self._reprocess_failed(
                msg, "reprocess: busy (another job in progress)", "busy")
            return
        self._start_reprocess(msg, name, recovery=recovery)

    def _enqueue_recovery(self, msg: dict[str, Any], name: str) -> None:
        """Retain one queued request per crash spool until its History result."""
        if self._reprocess_recovery and self._reprocess_audio == name:
            return
        if any(audio == name for _queued, audio in self._recovery_queue):
            return
        self._recovery_queue.append((dict(msg), name))
        if isinstance(msg.get("request_id"), str):
            self._reprocess_leases[msg["request_id"]] = name

    def _start_reprocess(
        self, msg: dict[str, Any], name: str, *, recovery: bool,
    ) -> None:
        msg = dict(msg)
        self._reprocessing = True
        self._reprocess_recovery = recovery
        self._reprocess_audio = name
        self._reprocess_id = msg.get("id")
        self._reprocess_request_id = msg.get("request_id")
        if isinstance(msg.get("request_id"), str):
            self._reprocess_leases[msg["request_id"]] = name
        self._reprocess_preempt.clear()
        self._reprocess_window_bound_s = None
        if isinstance(msg.get("request_id"), str):
            asyncio.create_task(self._send({"event": "reprocess_activity", "request_id": msg["request_id"],
                                           "audio": name, "active": True}))
        task = asyncio.create_task(self._run_reprocess(dict(msg), name))
        self._reprocess_task = task

    def _start_next_recovery(self) -> None:
        if (
            self._recovery_paused
            or self._reprocessing
            or self.session is not None
            or self._starting
            or self._finalizing
            or self._transcribing
            or self._meeting_notes_running
            or self._editing
            or not self._recovery_queue
        ):
            return
        msg, name = self._recovery_queue.pop(0)
        self._start_reprocess(msg, name, recovery=msg.get("recovery") is True)

    async def _run_reprocess(self, msg: dict[str, Any], name: str) -> None:
        model_id = str(msg.get("stt_model") or self.stt.model_id)
        language = str(msg.get("language") or self.config.language)
        # Restore the live backend's language afterwards: _stt_for_reprocess may
        # borrow the live backend and set its language for this call.
        saved_language = getattr(self.stt, "language", None)
        try:
            try:
                clip = self.audio.open_clip(name)
            except (FileNotFoundError, ValueError, OSError) as exc:
                await self._reprocess_failed(
                    msg, f"reprocess: audio unavailable: {exc}", "invalid_file")
                return
            t0 = time.perf_counter()
            try:
                with clip:
                    backend = await self._stt_for_reprocess(model_id, language)
                    # Reprocess biases from the LIVE config vocab, same as a fresh
                    # session (there is no screen context for an archived clip).
                    prompt = self._glossary()
                    vocabulary = self._session_hotwords(self.config)
                    # Plan from small seam probes, then decode only one span
                    # at a time. A live start waits for the active span and
                    # restarts this recovery from its durable clip later.
                    ranges = await asyncio.to_thread(
                        batch_ranges, clip.sample_count, clip.read_span)
                    parts: list[str] = []
                    for start, end in ranges:
                        if self._reprocess_preempt.is_set():
                            self._recovery_queue.insert(0, (dict(msg), name))
                            return
                        pcm = await asyncio.to_thread(clip.read_span, start, end)
                        self._reprocess_window_bound_s = self._stt_stall_s(end - start)
                        try:
                            piece = await self._stt_call(
                                self._transcribe_file_piece, backend, pcm,
                                prompt, language, vocabulary)
                        finally:
                            self._reprocess_window_bound_s = None
                        if piece.strip():
                            parts.append(piece.strip())
                    raw = " ".join(parts)
            except Exception as exc:  # noqa: BLE001
                log.exception("reprocess transcription failed")
                await self._reprocess_failed(msg, f"reprocess failed: {exc}")
                return
            if self._reprocess_preempt.is_set():
                self._recovery_queue.insert(0, (dict(msg), name))
                return
            stt_ms = int((time.perf_counter() - t0) * 1000)
            format_started = time.perf_counter()
            self._reprocess_window_bound_s = self._cleanup_load_stall_s()
            try:
                text, mode_name, cleanup_ms, cleanup_applied, _reason = await self._apply_formatting(
                    raw,
                    bundle_id=msg.get("bundle_id"),
                    app_name=msg.get("app_name"),
                    explicit_mode=msg.get("mode"),
                    cancel_event=self._reprocess_preempt,
                )
            finally:
                self._reprocess_window_bound_s = None
            if self._reprocess_preempt.is_set():
                self._recovery_queue.insert(0, (dict(msg), name))
                return
            cleanup_wall_ms = int((time.perf_counter() - format_started) * 1000)
            evt: dict[str, Any] = {
                "event": "reprocessed",
                "audio": name,
                "raw": raw,
                "text": text,
                "mode": mode_name,
                "stt_model": model_id,
                "stt_ms": stt_ms,
                "cleanup_ms": cleanup_ms,
                "cleanup_wall_ms": cleanup_wall_ms,
                "cleanup_applied": cleanup_applied,
            }
            if msg.get("id") is not None:
                evt["id"] = msg.get("id")
            await self._send(evt)
            self._restart_if_cleanup_unhealthy()
            log.info(
                "reprocess %s with %s: stt_ms=%d cleanup_ms=%d cleanup_wall_ms=%d mode=%s",
                name,
                model_id,
                stt_ms,
                cleanup_ms,
                cleanup_wall_ms,
                mode_name,
            )
        except Exception as exc:  # noqa: BLE001 — always complete the row request
            log.exception("reprocess failed")
            await self._reprocess_failed(msg, f"reprocess failed: {exc}")
        finally:
            self._reprocess_window_bound_s = None
            if saved_language is not None and hasattr(self.stt, "language"):
                self.stt.language = saved_language
            current = asyncio.current_task()
            if self._reprocess_task is current:
                self._reprocess_task = None
            self._reprocessing = False
            self._reprocess_recovery = False
            self._reprocess_audio = None
            self._reprocess_id = None
            self._reprocess_request_id = None
            with contextlib.suppress(RuntimeError):  # executor gone at shutdown
                await self._stt_call(self._release_stt_memory)
            if (isinstance(msg.get("request_id"), str)
                    and not any(queued.get("request_id") == msg["request_id"] for queued, _ in self._recovery_queue)):
                self._reprocess_leases.pop(msg["request_id"], None)
                await self._send({"event": "reprocess_activity", "request_id": msg["request_id"], "active": False})
            # Idle again — without this, a reprocess that landed during the
            # mining delay window left mining dead until the next dictation
            # (review finding).
            self._schedule_mining()
            self._start_next_recovery()

    # ---------------- file transcription ----------------

    async def _cmd_transcribe_file(self, msg: dict[str, Any]) -> None:
        """Transcribe an audio file (voice memo, meeting recording) in the
        background. Decodes in ~60s silence-aligned chunks with progress
        events; a live dictation always wins — the job pauses between chunks
        whenever a session is active."""
        path = msg.get("path")
        if not path or not isinstance(path, str):
            await self._error("transcribe_file: missing 'path'")
            return
        requested_mode = msg.get("mode")
        if requested_mode is not None and (
            not isinstance(requested_mode, str)
            or not requested_mode.strip()
            or len(requested_mode) > MAX_MODE_NAME_CHARS
        ):
            await self._send({"event": "transcribe_failed", "id": msg.get("id"),
                              "error": "invalid formatting mode"})
            return
        if (self._reprocessing or self._transcribing
                or self._meeting_notes_running or self._editing):
            await self._send({"event": "transcribe_failed", "id": msg.get("id"),
                              "error": "another transcription is already running"})
            return
        self._transcribing = True
        self._transcribe_cancel = False
        self._transcribe_preempt.clear()
        self._file_transcribe_job_id = msg.get("id")
        asyncio.create_task(self._run_transcribe_file(dict(msg)))
        # Immediate ack so the app can distinguish "job accepted, decoding"
        # from "command was dropped" (engine restarting) and un-stick its UI.
        await self._send({"event": "transcribe_accepted", "id": msg.get("id")})

    @staticmethod
    def _transcribe_file_piece(backend: STTBackend, chunk: Any, prompt: str | None, language: str,
                               vocabulary: list[str] | None = None) -> str:
        """Keep file hints and language inside the serialized decode operation."""
        old_prompt = getattr(backend, "initial_prompt", None)
        old_language = getattr(backend, "language", None)
        old_hotwords = getattr(backend, "hotwords", None)
        try:
            backend.initial_prompt = prompt
            if hasattr(backend, "set_vocabulary"):
                backend.set_vocabulary(vocabulary or [])
            if hasattr(backend, "language"):
                backend.language = language
            return transcribe_clip(backend, chunk)
        finally:
            backend.initial_prompt = old_prompt
            if hasattr(backend, "language"):
                backend.language = old_language
            if old_hotwords is not None:
                backend.hotwords = old_hotwords

    async def _run_transcribe_file(self, msg: dict[str, Any]) -> None:
        path = str(msg.get("path"))
        job_id = msg.get("id")

        async def fail(error: str) -> None:
            await self._send({"event": "transcribe_failed", "id": job_id, "error": error})

        try:
            private_context = msg.get("personal_context") is not False
            snapshot = (None if private_context else text_formatting.configuration_snapshot(
                self.config, personal_context=False))
            if (snapshot is not None and isinstance(msg.get("mode"), str)
                    and snapshot.mode_by_name(msg["mode"]) is None):
                await fail("That formatting mode is unavailable for supplied-only file transcription. Choose a built-in mode.")
                return
            try:
                pcm = await asyncio.to_thread(load_media, path)
            except ValueError as exc:
                await fail(str(exc))
                return
            if self.shutdown.is_set():
                await fail("engine shutting down")
                return
            if self._transcribe_cancel:  # cancelled during a slow decode
                await fail("cancelled")
                return
            duration_s = len(pcm) / SAMPLE_RATE
            if duration_s < 0.2:
                await fail("no audio in file")
                return
            chunks = split_for_batch(pcm)
            await self._send({
                "event": "transcribe_started", "id": job_id,
                "duration_s": round(duration_s, 1), "chunks": len(chunks),
            })
            t0 = time.perf_counter()
            texts: list[str] = []
            for i, chunk in enumerate(chunks):
                # Dictation priority: never touch the shared STT backend while
                # a live session owns it. (Within a chunk, _stt_call serializes
                # on the one executor thread, so a decode already in flight
                # just delays the session's first decode by a few seconds.)
                while (
                    self.session is not None or self._finalizing or self._starting
                ) and not self._transcribe_cancel:
                    if self.shutdown.is_set():
                        await fail("engine shutting down")
                        return
                    await asyncio.sleep(0.5)
                if self._transcribe_cancel:
                    await fail("cancelled")
                    return
                # Re-set per chunk: a dictation in between overwrites the prompt.
                prompt = self._glossary() if private_context else None
                language = snapshot.language if snapshot is not None else self.config.language
                vocabulary = self._session_hotwords(self.config) if private_context else []
                piece = await self._stt_call(self._transcribe_file_piece, self.stt, chunk, prompt, language, vocabulary)
                if self.shutdown.is_set():
                    await fail("engine shutting down")
                    return
                # A cancel that landed while the chunk was decoding must win:
                # the user said stop — never emit a result after that (review
                # finding; the decode itself is seconds, not worth preempting).
                if self._transcribe_cancel:
                    await fail("cancelled")
                    return
                if piece and piece.strip():
                    texts.append(piece.strip())
                await self._send({
                    "event": "transcribe_progress", "id": job_id,
                    "fraction": round((i + 1) / len(chunks), 3),
                })
            raw = " ".join(texts).strip()
            mode_name: str | None = None
            cleanup_ms = 0
            cleanup_applied = False
            text = raw
            if isinstance(msg.get("mode"), str):
                formatted: list[str] = []
                for raw_piece in chunk_transcript(raw, max_chars=12_000):
                    while True:
                        while (
                            self.session is not None or self._finalizing or self._starting
                        ) and not self._transcribe_cancel:
                            if self.shutdown.is_set():
                                await fail("engine shutting down")
                                return
                            await asyncio.sleep(0.25)
                        if self._transcribe_cancel:
                            await fail("cancelled")
                            return
                        self._transcribe_preempt.clear()
                        part, part_mode, part_ms, part_applied, _reason = (
                            await self._apply_formatting(
                                raw_piece,
                                bundle_id=None,
                                app_name="Local file",
                                explicit_mode=msg["mode"],
                                cancel_event=self._transcribe_preempt,
                                **({"config_snapshot": snapshot} if snapshot is not None else {}),
                            )
                        )
                        if self.shutdown.is_set():
                            await fail("engine shutting down")
                            return
                        if self._transcribe_cancel:
                            await fail("cancelled")
                            return
                        if self._transcribe_preempt.is_set():
                            # Foreground dictation interrupted generation. The
                            # partial result is not authoritative; retry this
                            # same bounded piece after the foreground releases.
                            await asyncio.sleep(0.25)
                            continue
                        formatted.append(part)
                        mode_name = part_mode
                        cleanup_ms += part_ms
                        cleanup_applied = cleanup_applied or part_applied
                        break
                text = _join_chunks(formatted)
            if self.shutdown.is_set():
                await fail("engine shutting down")
                return
            if self._transcribe_cancel:
                await fail("cancelled")
                return
            await self._send({
                "event": "transcribed", "id": job_id, "path": path, "text": text,
                "mode": mode_name,
                "duration_s": round(duration_s, 1),
                "stt_ms": int((time.perf_counter() - t0) * 1000),
                "stt_model": self.stt.model_id,
                "cleanup_ms": cleanup_ms,
                "cleanup_applied": cleanup_applied,
            })
            log.info(
                "transcribe_file done: %.0fs audio, %d chunks, %dms",
                duration_s, len(chunks), int((time.perf_counter() - t0) * 1000),
            )
        except Exception as exc:  # noqa: BLE001 — job must never crash the engine
            log.exception("transcribe_file failed")
            await fail(f"transcription failed: {exc}")
        finally:
            self._transcribing = False
            self._transcribe_cancel = False
            self._transcribe_preempt.clear()
            self._file_transcribe_job_id = None
            with contextlib.suppress(RuntimeError):  # executor gone at shutdown
                await self._stt_call(self._release_stt_memory)
            self._schedule_mining()

    # ---------------- resumable meeting transcription + notes ----------------

    async def _subtitle_await(self, operation):
        """Cancellation retains audio until the actual reader/decoder settles."""
        task = asyncio.ensure_future(operation)
        try:
            return await asyncio.shield(task)
        except asyncio.CancelledError:
            self._subtitle_cancel.set()
            with contextlib.suppress(Exception):
                await task
            raise

    async def _cmd_meeting_subtitles(self, msg: dict[str, Any]) -> None:
        from .meeting_subtitles import SUPPORTED_MODELS, SubtitleError, validate_track
        job_id = msg.get("id")
        meeting_id = msg.get("meeting_id")
        # Release a pre-registered app lease on EVERY admission rejection.
        async def reject(error: str, code: str = "invalid_arguments") -> None:
            await self._send({"event": "meeting_subtitles_failed", "id": job_id,
                "meeting_id": meeting_id, "error": error, "code": code})
            if isinstance(job_id, str) and job_id not in self._reprocess_leases:
                await self._send({"event": "reprocess_activity", "request_id": job_id, "active": False})
        try:
            if not isinstance(job_id, str): raise ValueError()
            uuid.UUID(job_id)
            if not isinstance(meeting_id, str): raise ValueError()
            uuid.UUID(meeting_id)
            revision = msg.get("revision")
            if not isinstance(revision, int) or isinstance(revision, bool) or revision < 0: raise ValueError()
            tracks = msg.get("tracks")
            if not isinstance(tracks, list) or not 1 <= len(tracks) <= 2: raise ValueError()
            seen: set[str] = set()
            for track in tracks:
                if not isinstance(track, dict) or track.get("speaker") not in {"me", "them", "recording"}: raise ValueError()
                if not isinstance(track.get("path"), str): raise ValueError()
                source = validate_track(track["path"], meeting_id=meeting_id, root=velora_home() / "meetings")
                expected = "me" if source.name == "me.caf" else "them"
                if track["speaker"] not in ({"me"} if expected == "me" else {"them", "recording"}): raise ValueError()
                if expected in seen: raise ValueError()
                seen.add(expected)
            if any(t["speaker"] == "recording" for t in tracks) and len(tracks) != 1: raise ValueError()
        except (ValueError, SubtitleError):
            await reject("The finalized meeting audio is unavailable or the subtitle request is invalid.")
            return
        if (self._adopting or not self.stt_ready.is_set() or self._stt_quarantined
                or self._reprocessing or self._transcribing or self._meeting_notes_running
                or self._editing or self._planning):
            await reject("The speech engine is busy. Try again when the current job finishes.", "busy")
            return
        if (self.stt.model_id not in SUPPORTED_MODELS
                or not callable(getattr(self.stt, "transcribe_timed", None))):
            await reject("Subtitles currently require the installed full Whisper Turbo speech model. Select it in Models, or export a timed transcript.", "unsupported_model")
            return
        # Reserve synchronously before any await; all admission checks share
        # _transcribing, so another file/meeting job cannot enter this gap.
        self._transcribing = True
        self._subtitle_cancel = threading.Event()
        self._subtitle_job_id = job_id
        self._reprocess_leases[job_id] = "meeting:" + meeting_id
        self._subtitle_task = asyncio.create_task(self._run_meeting_subtitles(dict(msg)))
        await self._send({"event": "reprocess_activity", "request_id": job_id,
            "audio": "meeting:" + meeting_id, "active": True})
        await self._send({"event": "meeting_subtitles_progress", "id": job_id,
            "meeting_id": meeting_id, "fraction": 0.0})

    async def _run_meeting_subtitles(self, msg: dict[str, Any]) -> None:
        from .meeting_subtitles import SubtitleError, build_cues, source_fingerprint, validate_track, validate_words, MAX_CUES
        job_id, meeting_id = msg["id"], msg["meeting_id"]
        cancelled = lambda: self._subtitle_cancel.is_set() or self.shutdown.is_set()
        fingerprints: list[tuple[Path, str]] = []
        cues: list[dict[str, Any]] = []
        pcm: MeetingAudio | None = None
        completed = None
        failure = None
        # Snapshot language; subtitle ASR is source-language, never translation
        # of a stored transcript. No cleanup/writing model is involved.
        language = self.config.language
        self._begin_batch_job(lower_priority=False)
        try:
            await self._cancel_idle_mining()
            for track_index, track in enumerate(msg["tracks"]):
                if cancelled(): raise SubtitleError("cancelled")
                path = validate_track(track["path"], meeting_id=meeting_id, root=velora_home() / "meetings")
                fingerprint = await self._subtitle_await(asyncio.to_thread(source_fingerprint, path, cancel=cancelled))
                fingerprints.append((path, fingerprint))
                pcm = await self._subtitle_await(asyncio.to_thread(load_meeting_media, str(path),
                    meeting_root=velora_home() / "meetings", cancel=cancelled))
                start = 0
                total = len(pcm)
                while start < total:
                    while self.session is not None or self._starting or self._finalizing:
                        if cancelled(): raise SubtitleError("cancelled")
                        await asyncio.sleep(.1)
                    if cancelled(): raise SubtitleError("cancelled")
                    self._refresh_batch_priority()
                    # Bounded <30 s windows keep DTW memory and hotkey wait
                    # finite. Prefer a low-energy seam in the last 8 s.
                    end = min(start + 28 * SAMPLE_RATE, total)
                    audio = await self._subtitle_await(asyncio.to_thread(pcm.read, start, end, cancel=cancelled))
                    if end < total:
                        from .media import quietest_cut
                        cut = quietest_cut(len(audio), lambda a, b: audio[a:b], 8., SAMPLE_RATE)
                        audio = audio[:cut]
                        end = start + cut
                    if cancelled(): raise SubtitleError("cancelled")
                    if len(audio) and float(np.max(np.abs(audio))) > MEETING_SILENT_TRACK_MAX_PEAK and speech_window_fraction(audio) > 0:
                        # File read yielded the event loop: a dictation may
                        # have started meanwhile. Recheck ON the owning STT
                        # thread before touching its shared backend.
                        def decode():
                            if self.session is not None or self._starting or self._finalizing or cancelled():
                                return None
                            return self.stt.transcribe_timed(audio, language)
                        result = await self._subtitle_await(self._stt_call(decode))
                        if result is None:
                            if cancelled(): raise SubtitleError("cancelled")
                            continue
                        if cancelled(): raise SubtitleError("cancelled")
                        words = validate_words(result, duration_s=len(audio) / SAMPLE_RATE, offset_s=start / SAMPLE_RATE)
                        cues.extend(build_cues(words, speaker=track["speaker"]))
                        if len(cues) > MAX_CUES: raise SubtitleError("too many subtitle cues")
                    start = end
                    await self._send({"event": "meeting_subtitles_progress", "id": job_id,
                        "meeting_id": meeting_id,
                        "fraction": (track_index + start / max(1, total)) / len(msg["tracks"])})
                await self._subtitle_await(asyncio.to_thread(pcm.close))
                pcm = None
            for path, fingerprint in fingerprints:
                validate_track(str(path), meeting_id=meeting_id, root=velora_home() / "meetings")
                latest = await self._subtitle_await(asyncio.to_thread(source_fingerprint, path, cancel=cancelled))
                if latest != fingerprint: raise SubtitleError("The meeting audio changed. Generate subtitles again.")
            if cancelled(): raise SubtitleError("cancelled")
            cues.sort(key=lambda cue: (cue["start_ms"], cue["speaker"], cue["end_ms"]))
            completed = {"event": "meeting_subtitles_ready", "id": job_id,
                "meeting_id": meeting_id, "revision": msg["revision"],
                "model": self.stt.model_id, "cues": cues,
                "fingerprints": [{"path": str(path), "value": value} for path, value in fingerprints]}
        except asyncio.CancelledError:
            failure = {"error": "Subtitle generation cancelled.", "code": "cancelled"}
        except Exception as exc:
            log.warning("meeting subtitles failed: %s", exc)
            failure = {"error": "Subtitle generation cancelled." if cancelled() else str(exc),
                       "code": "cancelled" if cancelled() else "failed"}
        finally:
            if pcm is not None:
                with contextlib.suppress(Exception):
                    await asyncio.to_thread(pcm.close)
            # Clear DTW/decoder scratch on its owning executor only while
            # no foreground session is using the shared model.
            if self.session is None and not self._starting and not self._finalizing:
                with contextlib.suppress(Exception):
                    await self._stt_call(lambda: self._release_stt_memory()
                        if self.session is None and not self._starting and not self._finalizing else None)
            self._end_batch_job(lower_priority=False)
            self._transcribing = False
            self._subtitle_job_id = None
            self._subtitle_task = None
            # The authoritative completion releases the lease, even if its
            # sheet disappeared or the client reconnected during decoding.
            self._reprocess_leases.pop(job_id, None)
            await self._send({"event": "reprocess_activity", "request_id": job_id, "active": False})
            if completed is not None and not cancelled():
                await self._send(completed)
            else:
                await self._send({"event": "meeting_subtitles_failed", "id": job_id,
                    "meeting_id": meeting_id, **(failure or {"error": "Subtitle generation cancelled.", "code": "cancelled"})})
            self._schedule_mining()

    async def _cmd_meeting_transcribe(self, msg: dict[str, Any]) -> None:
        path = msg.get("path")
        meeting_id = msg.get("meeting_id")
        speaker = msg.get("speaker")
        start_chunk = msg.get("start_chunk", 0)

        async def reject(error: str) -> None:
            # MeetingProcessor settles a track only on an event carrying its
            # job id; a bare `error` event would leave that track waiting.
            await self._send({
                "event": "meeting_transcribe_failed", "id": msg.get("id"),
                "meeting_id": meeting_id if isinstance(meeting_id, str) else "",
                "speaker": speaker, "code": "invalid_arguments", "error": error,
            })

        if not isinstance(path, str) or not path:
            await reject("meeting_transcribe: missing 'path'")
            return
        if not isinstance(meeting_id, str) or not meeting_id or len(meeting_id) > 128:
            await reject("meeting_transcribe: invalid 'meeting_id'")
            return
        if speaker not in ("me", "them"):
            await reject("meeting_transcribe: speaker must be 'me' or 'them'")
            return
        if not isinstance(start_chunk, int) or isinstance(start_chunk, bool) or start_chunk < 0:
            await reject("meeting_transcribe: invalid 'start_chunk'")
            return
        if (self._reprocessing or self._transcribing
                or self._meeting_notes_running or self._editing):
            await self._send({
                "event": "meeting_transcribe_failed", "id": msg.get("id"),
                "meeting_id": meeting_id, "speaker": speaker,
                "code": "busy",
                "error": "another background job is already running",
            })
            return
        await self._cancel_idle_mining()
        self._transcribing = True
        self._meeting_transcribe_cancel = False
        self._meeting_convert_cancel = threading.Event()
        self._meeting_transcribe_job_id = msg.get("id")
        asyncio.create_task(self._run_meeting_transcribe(dict(msg)))
        await self._send({
            "event": "meeting_transcribe_accepted", "id": msg.get("id"),
            "meeting_id": meeting_id, "speaker": speaker,
        })

    def _meeting_plan_path(self, meeting_id: str, speaker: str) -> Path:
        safe = "".join(c for c in f"{meeting_id}.{speaker}" if c.isalnum() or c in "._-")
        return velora_home() / _MEETING_PLANS_PATH / f"{safe}.json"

    @staticmethod
    def _load_meeting_plan(path: Path, total_samples: int) -> list[tuple[int, int, str]] | None:
        """The chunk plan committed by this track's FIRST run, or None.

        Chunk indexes are the crash-resume cursor, so a resume must transcribe
        the exact plan the committed segments came from — recomputing could
        differ (diarization toggled, model download now failing) and silently
        skip or duplicate audio. The cache also makes resume independent of
        the diarization backend entirely: spans are just sample ranges.
        """
        try:
            data = json.loads(path.read_text())
            if data.get("version") != MEETING_PLAN_VERSION:
                return None
            spans = [
                (int(a), int(b), str(label))
                for a, b, label in data["spans"]
            ]
        except (OSError, ValueError, KeyError, TypeError):
            return None
        if not spans:
            return None
        ok = all(
            0 <= a < b <= total_samples and label
            for a, b, label in spans
        )
        return spans if ok else None

    @staticmethod
    def _save_meeting_plan(path: Path, spans: list[tuple[int, int, str]]) -> None:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps({
                "version": MEETING_PLAN_VERSION,
                "spans": spans,
            }))
            tmp.replace(path)
            # Opportunistic prune: plans are tiny, but deleted meetings leave
            # orphans behind — drop anything older than a week.
            cutoff = time.time() - 7 * 86_400
            for old in path.parent.glob("*.json"):
                try:
                    if old.stat().st_mtime < cutoff:
                        old.unlink()
                except OSError:
                    continue
        except OSError:
            log.warning("meeting plan cache write failed", exc_info=True)

    async def _diarize_spans(
        self, pcm: MeetingAudio, meeting_id: str,
        *, cancelled: Callable[[], bool],
    ) -> list[tuple[int, int, str]] | None:
        """Diarized transcription plan for a system-audio track, or None.

        None means "use the classic single-speaker path" — backend missing,
        model download failed, or diarization errored. Audio-only clustering
        has no participant identity to validate against, so every result uses
        its useful speech regions but keeps the honest, stable "Them" label.
        """
        def check_cancel() -> None:
            if cancelled():
                raise TransientMediaError("meeting audio cancelled")

        try:
            check_cancel()
            if not diarization.available():
                log.info("diarization: sherpa-onnx not importable — skipping")
                return None
            duration_s = len(pcm) / SAMPLE_RATE
            if duration_s > _DIARIZATION_MAX_TRACK_S:
                log.info(
                    "diarization: %s skipping CPU plan for %.0fs long track",
                    meeting_id,
                    duration_s,
                )
                return None
            # Diarization remains a short-track feature. Materialize at most
            # its 30-minute allowance through bounded reads; long tracks stay
            # entirely slice-backed and never enter this branch.
            def read_short_track() -> np.ndarray:
                audio = np.empty(len(pcm), dtype=np.float32)
                block = MEETING_SLICE_S * SAMPLE_RATE
                for start in range(0, len(pcm), block):
                    check_cancel()
                    end = min(start + block, len(pcm))
                    audio[start:end] = pcm.read(
                        start, end, cancel=cancelled)
                    check_cancel()
                return audio

            pcm_data = await asyncio.to_thread(read_short_track)
            check_cancel()
            active_fraction = await asyncio.to_thread(
                speech_window_fraction, pcm_data
            )
            check_cancel()
            if (
                active_fraction == 0
                or active_fraction >= _DIARIZATION_DENSE_ACTIVITY_FRACTION
            ):
                log.info(
                    "diarization: %s skipping CPU plan for %.0f%% active track",
                    meeting_id,
                    active_fraction * 100,
                )
                return None
            # Always runs the pinned-hash verification: existence alone must
            # not bless a file truncated by a mid-download kill. The download
            # and the diarize() call are each seconds+; check cancel around
            # them so cancelling a long meeting bites promptly.
            await asyncio.to_thread(diarization.ensure_models)
            check_cancel()
            turns = await asyncio.to_thread(diarization.diarize, pcm_data)
            check_cancel()
            speakers = {t.speaker for t in turns}
            speaker_count = len(speakers)
            if speaker_count == 0:
                return None
            spans = diarization.plain_speaker_plan(
                turns, total_samples=len(pcm_data))
            log.info(
                "diarization: %s detected %d audio cluster(s); using %d "
                "speech-region chunks with stable Them labels",
                meeting_id, speaker_count, len(spans))
            return spans or None
        except TransientMediaError:
            raise
        except Exception:  # noqa: BLE001 — genuine diarization errors fall back
            log.exception("diarization failed — falling back to single speaker")
            return None

    async def _run_meeting_transcribe(self, msg: dict[str, Any]) -> None:
        path = str(msg["path"])
        meeting_id = str(msg["meeting_id"])
        speaker = str(msg["speaker"])
        job_id = msg.get("id")
        start_chunk = int(msg.get("start_chunk", 0))
        track_started = time.perf_counter()
        pcm: MeetingAudio | None = None
        completed: dict[str, Any] | None = None
        failure: dict[str, Any] | None = None
        convert_cancel = self._meeting_convert_cancel
        plan_path = self._meeting_plan_path(meeting_id, speaker)
        failure_path = plan_path.with_suffix(MEETING_FAILURE_SUFFIX)
        cancelled = lambda: convert_cancel.is_set() or self.shutdown.is_set()

        async def fail(error: str, code: str = "failed") -> None:
            nonlocal failure
            failure = {
                "event": "meeting_transcribe_failed", "id": job_id,
                "meeting_id": meeting_id, "speaker": speaker,
                "code": code, "error": error,
            }

        # The user explicitly asked for notes and is waiting for the result.
        # Foreground dictation still preempts between chunks, but Darwin
        # background priority made this 2.5-6.5x slower in an exact replay.
        self._begin_batch_job(lower_priority=False)
        try:
            try:
                load_started = time.perf_counter()
                loading = asyncio.create_task(asyncio.to_thread(
                    load_meeting_media, path,
                    meeting_root=velora_home() / "meetings",
                    cancel=cancelled, failure_path=failure_path,
                ))
                try:
                    pcm = await asyncio.shield(loading)
                except asyncio.CancelledError:
                    convert_cancel.set()
                    with contextlib.suppress(Exception):
                        pcm = await loading
                    raise
                load_ms = int((time.perf_counter() - load_started) * 1000)
            except TransientMediaError as exc:
                log.warning(
                    "meeting audio could not be read %s/%s: %s",
                    meeting_id, speaker, exc,
                )
                await fail(str(exc), MEETING_AUDIO_LOAD_FAILED)
                return
            except MeetingTrackTooShort as exc:
                await fail(str(exc), MEETING_TRACK_TOO_SHORT)
                return
            except ValueError as exc:
                log.warning(
                    "meeting transcription rejected %s/%s: %s",
                    meeting_id, speaker, exc,
                )
                await fail(str(exc), MEETING_UNSUPPORTED_AUDIO)
                return
            if cancelled():
                return
            duration_s = len(pcm) / SAMPLE_RATE
            if duration_s < MEETING_MIN_TRACK_S:
                await fail("audio is too short to transcribe", MEETING_TRACK_TOO_SHORT)
                return
            # Scan bounded reads; even an hours-long track never becomes one
            # Float32 allocation just to classify digital silence.
            peak = await asyncio.to_thread(pcm.peak, cancel=cancelled)
            silent = peak <= MEETING_SILENT_TRACK_MAX_PEAK
            if silent:
                # Whisper turns digital silence into "Thank you." lines that
                # would land in the transcript and the notes. A silent track
                # gets no STT and no segments; the app drops any lines an
                # older build committed for it.
                await self._send({
                    "event": "meeting_transcribe_started", "id": job_id,
                    "meeting_id": meeting_id, "speaker": speaker,
                    "duration_s": round(duration_s, 1), "chunks": 0,
                    "start_chunk": 0, "restarted": False,
                })
                completed = {
                    "event": "meeting_transcribed", "id": job_id,
                    "meeting_id": meeting_id, "speaker": speaker,
                    "duration_s": round(duration_s, 1), "chunks": 0,
                    "silent": True,
                }
                log.info(
                    "meeting transcription skipped %s/%s: %.0fs digitally "
                    "silent audio, peak=%.6f load=%dms",
                    meeting_id, speaker, duration_s, peak, load_ms,
                )
                return
            # The remote/system track may carry several people. Audio-only
            # clustering supplies speech regions, but without participant
            # metadata it cannot assign trustworthy identities. Keep every
            # remote chunk labeled "them"; the mic track is "me" by
            # construction and is never diarized.
            #
            # The chunk plan is committed to a cache file on first computation
            # and a resume (start_chunk > 0) must run the CACHED plan: the
            # committed chunk indexes came from it, and recomputing under a
            # flipped diarization toggle or a failing model download would
            # silently skip or duplicate audio. No cached plan on resume →
            # restart from zero and tell the app to drop its stale rows.
            plan_started = time.perf_counter()
            restarted = False
            spans: list[tuple[int, int, str]] | None = None
            if start_chunk > 0:
                spans = self._load_meeting_plan(plan_path, len(pcm))
                if spans is None:
                    log.warning(
                        "meeting %s/%s: resume at chunk %d without a cached "
                        "plan — restarting the track", meeting_id, speaker,
                        start_chunk)
                    restarted = True
                    start_chunk = 0
            if spans is None:
                if speaker == "them" and self.config.meeting_diarization:
                    spans = await self._diarize_spans(
                        pcm, meeting_id, cancelled=cancelled)
                if spans is None:
                    windows = await asyncio.to_thread(
                        plan_meeting_slices, pcm, SAMPLE_RATE, cancel=cancelled)
                    spans = [(a, b, speaker) for a, b in windows]
                self._save_meeting_plan(plan_path, spans)
            plan_ms = int((time.perf_counter() - plan_started) * 1000)
            await self._send({
                "event": "meeting_transcribe_started", "id": job_id,
                "meeting_id": meeting_id, "speaker": speaker,
                "duration_s": round(duration_s, 1), "chunks": len(spans),
                "start_chunk": min(start_chunk, len(spans)),
                "restarted": restarted,
            })
            decode_ms = 0
            nonempty_chunks = 0
            processed_chunks = 0
            for index in range(start_chunk, len(spans)):
                while (
                    self.session is not None or self._finalizing or self._starting
                ) and not self._meeting_transcribe_cancel:
                    if self.shutdown.is_set():
                        return
                    await asyncio.sleep(0.25)
                if self._meeting_transcribe_cancel:
                    return
                # Re-demote after a dictation released the machine (the wait
                # loop above), and pick up a respawned cleanup child.
                self._refresh_batch_priority()
                sample_a, sample_b, chunk_speaker = spans[index]
                prompt = self._meeting_glossary()
                # Same durable-signal rule as _meeting_glossary: no auto-mined terms.
                vocabulary = self.config.user_vocabulary + self.config.learned_vocabulary
                decode_started = time.perf_counter()
                audio = await asyncio.to_thread(
                    pcm.read, sample_a, sample_b, cancel=cancelled)
                text = await self._stt_call(
                    self._transcribe_file_piece, self.stt, audio,
                    prompt, self.config.language, vocabulary)
                decode_ms += int((time.perf_counter() - decode_started) * 1000)
                cleaned_text = (text or "").strip()
                nonempty_chunks += bool(cleaned_text)
                processed_chunks += 1
                if cancelled():
                    return
                await self._send({
                    "event": "meeting_segment", "id": job_id,
                    "meeting_id": meeting_id, "speaker": chunk_speaker,
                    "chunk_index": index,
                    "start_ms": int(sample_a * 1000 / SAMPLE_RATE),
                    "end_ms": int(sample_b * 1000 / SAMPLE_RATE),
                    "text": cleaned_text,
                })
                await self._send({
                    "event": "meeting_transcribe_progress", "id": job_id,
                    "meeting_id": meeting_id, "speaker": speaker,
                    "fraction": round((index + 1) / len(spans), 3),
                })
            if cancelled():
                return
            # The plan file deliberately OUTLIVES completion: a crash between
            # transcribe-done and notes-done re-enqueues this track with
            # start_chunk == len(spans), and only the cached plan proves that
            # cursor means "already finished" rather than "plan changed".
            # The 7-day prune in _save_meeting_plan retires it.
            completed = {
                "event": "meeting_transcribed", "id": job_id,
                "meeting_id": meeting_id, "speaker": speaker,
                "duration_s": round(duration_s, 1), "chunks": len(spans),
                "silent": silent,
            }
            log.info(
                "meeting transcription done %s/%s: %.0fs audio, "
                "%d/%d chunks processed this attempt, %d nonempty this attempt, "
                "peak=%.6f silent=%s load=%dms plan=%dms decode=%dms wall=%dms",
                meeting_id, speaker, duration_s, processed_chunks, len(spans),
                nonempty_chunks, peak, silent, load_ms, plan_ms, decode_ms,
                int((time.perf_counter() - track_started) * 1000),
            )
        except TransientMediaError as exc:
            log.warning("meeting audio became unreadable %s/%s: %s", meeting_id, speaker, exc)
            await fail(str(exc), MEETING_AUDIO_LOAD_FAILED)
        except Exception as exc:  # noqa: BLE001
            log.exception("meeting transcription failed")
            await fail(f"transcription failed: {exc}")
        finally:
            convert_cancel.set()
            if self.shutdown.is_set():
                completed = None
                await fail("engine shutting down", "engine_shutdown")
            elif self._meeting_transcribe_cancel:
                completed = None
                await fail("cancelled", "cancelled")
            self._transcribing = False
            self._meeting_transcribe_cancel = False
            self._meeting_transcribe_job_id = None
            self._end_batch_job(lower_priority=False)
            if completed is not None:
                await self._send(completed)
            if failure is not None:
                await self._send(failure)
            if pcm is not None:
                # A wedged local-disk read holds its executor thread and the
                # reader lock; Python cannot interrupt that syscall here.
                with contextlib.suppress(Exception):
                    await asyncio.to_thread(pcm.close)
            if not self._transcribing:
                with contextlib.suppress(RuntimeError):  # executor gone at shutdown
                    await self._stt_call(
                        lambda: None if self._transcribing
                        else self._release_stt_memory())
                self._schedule_mining()

    async def _cmd_meeting_notes(self, msg: dict[str, Any]) -> None:
        meeting_id = msg.get("meeting_id")
        transcript = msg.get("transcript")

        async def reject(error: str) -> None:
            # Name the job so the app can settle it (see meeting_transcribe).
            await self._send({
                "event": "meeting_notes_failed", "id": msg.get("id"),
                "meeting_id": meeting_id if isinstance(meeting_id, str) else "",
                "code": "invalid_arguments", "error": error,
            })

        if not isinstance(meeting_id, str) or not meeting_id or len(meeting_id) > 128:
            await reject("meeting_notes: invalid 'meeting_id'")
            return
        if not isinstance(transcript, str) or not transcript.strip():
            await reject("meeting_notes: missing 'transcript'")
            return
        if len(transcript) > 2_000_000:
            await self._send({
                "event": "meeting_notes_failed", "id": msg.get("id"),
                "meeting_id": meeting_id, "code": "invalid_arguments",
                "error": "transcript is too large",
            })
            return
        prompt = msg.get("prompt")
        if prompt is not None and not isinstance(prompt, str):
            await self._send({
                "event": "meeting_notes_failed", "id": msg.get("id"),
                "meeting_id": meeting_id, "code": "invalid_arguments",
                "error": "custom notes prompt must be a string",
            })
            return
        if (self._reprocessing or self._transcribing
                or self._meeting_notes_running or self._editing):
            await self._send({
                "event": "meeting_notes_failed", "id": msg.get("id"),
                "meeting_id": meeting_id, "code": "busy",
                "error": "another background job is already running",
            })
            return
        await self._cancel_idle_mining()
        self._meeting_notes_running = True
        self._meeting_notes_cancel = False
        self._meeting_notes_preempt.clear()
        self._meeting_notes_job_id = msg.get("id")
        asyncio.create_task(self._run_meeting_notes(dict(msg)))
        await self._send({
            "event": "meeting_notes_accepted", "id": msg.get("id"),
            "meeting_id": meeting_id,
        })

    async def _notes_cleanup(self, deadline: float) -> CleanupProcess | None:
        # Speech-ready can precede verified writing construction. Wait only for
        # pending startup/adoption, not a failed acquisition or a new retry:
        # speech ready -> verification -> offline proxy -> existing load wait.
        while not self._meeting_notes_cancel and not self.shutdown.is_set():
            cleanup = self.cleanup or self._cleanup_loading
            if cleanup is not None:
                return cleanup
            if (self.setup_complete or not self.config.cleanup_enabled
                    or fake_stt_enabled() or self._clock() >= deadline):
                return None
            model = self._model_targets.get("cleanup", self.config.cleanup_model)
            item = next((item for item in self._downloads.snapshot()["downloads"]
                         if item["kind"] == "cleanup" and item["model"] == model), None)
            if item is not None and item["state"] == "failed":
                return None
            job = self._model_jobs.get((model, "cleanup"))
            if job is not None and job.done():
                return None
            await asyncio.sleep(_DOWNLOAD_POLL_S)
        return None

    async def _run_meeting_notes(self, msg: dict[str, Any]) -> None:
        meeting_id = str(msg["meeting_id"])
        transcript = str(msg["transcript"])
        job_id = msg.get("id")
        passages = prepare_passages(msg.get("passages"))
        if passages:
            transcript = "\n".join(f"[@{p['key']}] {p['text']}" for p in passages)
        # The schema clause is appended outside the editable guidance so a
        # custom prompt can change tone and focus but never break the JSON
        # contract parse_notes_json() enforces.
        schema_clause = (
            "Return JSON only with exact keys summary (string), decisions (array of "
            "strings), and action_items (array of strings). Use an empty array when "
            "the transcript contains no explicit decision or action item."
        )

        def default_guidance(source: str) -> str:
            return (
                f"Create faithful meeting notes from this {source}. "
                "Do not invent owners, deadlines, decisions, or facts. "
                "Me and Them are audio channels, not verified identities. If a legacy "
                "transcript contains Speaker-number labels, treat those the same way. "
                "Never guess who a speaker is."
                " Preserve tentative suggestions and unresolved points as such. "
                "The word should alone does not establish a decision or commitment."
            )

        # Truncate rather than reject: Swift counts the same Unicode scalars,
        # but a completed meeting must never fail over prompt length skew.
        custom_guidance = str(msg.get("prompt") or "").strip()[:8_000]
        guidance = custom_guidance or default_guidance("transcript chunk")
        map_schema = schema_clause if not passages else (
            "Return JSON only with exact keys summary (string), decisions (array of strings), "
            "action_items (array of strings), and chapters (array). Use empty arrays when "
            "the transcript has no explicit decision, action item, or clear topic."
        )
        map_prompt = (
            f"{guidance} Keep this partial summary to 1-2 concise sentences and each "
            f"notes array to at most 4 concise items.\n\n{map_schema}"
        )
        if passages:
            map_prompt += (
                " Propose up to two meaningful "
                "topic chapters for this chunk, based on changes in subject, never fixed time intervals. "
                "Each chapter has exact keys title (short descriptive string), start_key and end_key "
                "(the exact @block keys, without @, enclosing its contiguous transcript range). "
                "Do not split a block, repeat a range, infer speaker identities, or invent a chapter "
                "if there is no clear topic. Only cite keys that appear in this chunk."
            )
        reduce_prompt = (
            "Merge these partial meeting notes without inventing facts or duplicates. "
            + (
                f"Follow these notes instructions where they apply: {custom_guidance}\n\n"
                if custom_guidance
                else ""
            )
            + "Combine items that say the same thing. Return at most "
            + f"{MAX_NOTE_ITEMS} decisions and {MAX_NOTE_ITEMS} action items: choose "
            + "those with a named owner, a deadline, or the most consequence from "
            + "anywhere in the meeting, including its end, and leave out vague or "
            + "tentative ones. An item's position in the list says nothing about "
            + "its importance. Keep the summary to 3-6 concise sentences. "
            + schema_clause
        )
        # One call over the whole meeting: the reducer's sizing, plus whole-
        # meeting chapters when passages carry citable keys.
        single_prompt = (
            f"{custom_guidance or default_guidance('meeting transcript')} "
            "Keep the summary to 3-6 concise sentences. List every explicit decision "
            "and action item from the whole meeting, including its closing minutes, "
            f"with each array at most {MAX_NOTE_ITEMS} concise items.\n\n{map_schema}"
        )
        if passages:
            single_prompt += (
                " Propose up to 15 meaningful topic chapters that follow the meeting in "
                "order, based on changes in subject, never fixed time intervals. Each "
                "chapter has exact keys title (short descriptive string), start_key and "
                "end_key (the exact @block keys, without @, enclosing its contiguous "
                "transcript range). Chapters must not overlap. Do not split a block, "
                "infer speaker identities, or invent a chapter if there is no clear topic."
            )
        # Middle sections of a long meeting reach the model as digests, so the
        # prompt asks for what notes must be able to cite later: decisions,
        # owners, deadlines, and open questions, each as stated.
        condense_prompt = (
            "Compress this middle section of a meeting transcript into a compact "
            "factual digest. Keep every explicit decision, action item, owner, "
            "deadline, number, and open question as it was stated, and keep "
            "tentative suggestions tentative. Do not invent owners, deadlines, "
            "decisions, or facts. Me and Them are audio channels, not verified "
            "identities, so never name who a speaker is. Reply with plain prose "
            "only: no JSON, no headings, at most 120 words."
        )

        async def fail(error: str, code: str = "failed") -> None:
            await self._send({
                "event": "meeting_notes_failed", "id": job_id,
                "meeting_id": meeting_id, "code": code, "error": error,
            })

        async def generate_text(
            user_text: str, prompt: str, max_tokens: int,
            timeout_ms: int = MEETING_NOTES_TIMEOUT_MS,
        ) -> tuple[str | None, str | None, _NotesFailure | None]:
            """Raw model text for free-form work (middle-section digests).

            The notes schema is enforced by ``generate`` below; a digest is
            prose, so it must not be parsed as notes.
            """
            # Callers check cancel and shutdown right after every call, so
            # those returns carry no failure kind.
            while not self._meeting_notes_cancel:
                if self.shutdown.is_set():
                    return None, "engine shutting down", None
                while self.session is not None or self._starting or self._finalizing:
                    await asyncio.sleep(0.25)
                    if self._meeting_notes_cancel or self.shutdown.is_set():
                        return None, "cancelled", None
                self._meeting_notes_preempt.clear()
                # Dictation just released the machine (wait loop above), or a
                # cleanup child respawned — recompute who gets demoted.
                self._refresh_batch_priority()
                model_ready_deadline = self._clock() + MEETING_NOTES_MODEL_READY_WAIT_S
                cleanup = await self._notes_cleanup(model_ready_deadline)
                if self._meeting_notes_cancel or self.shutdown.is_set():
                    return None, "cancelled", None
                if cleanup is None:
                    return (
                        None, "the local notes model is unavailable",
                        _NotesFailure.model)
                if cleanup is self.cleanup:
                    await self._ensure_cleanup_loaded()
                while not cleanup.loaded:
                    if (
                        self._meeting_notes_cancel
                        or self.shutdown.is_set()
                    ):
                        return None, "cancelled", None
                    # A crash-loop backoff or a retired worker's exit delays
                    # the replacement: the notes wait until it is due.
                    model_ready_deadline = max(
                        model_ready_deadline, self._recovery_deadline(cleanup))
                    if cleanup.unhealthy or self._clock() >= model_ready_deadline:
                        return (
                            None, "the local notes model is unavailable",
                            _NotesFailure.model)
                    if self.session is not None or self._starting or self._finalizing:
                        break
                    await asyncio.sleep(0.1)
                    replacement = self.cleanup or self._cleanup_loading
                    if replacement is None:
                        return (
                            None, "the local notes model is unavailable",
                            _NotesFailure.model)
                    cleanup = replacement
                if self.session is not None or self._starting or self._finalizing:
                    continue
                result = await cleanup.cleanup(
                    user_text, prompt,
                    timeout_ms=timeout_ms,
                    max_tokens=max_tokens,
                    check_ratio=False,
                    cancel_event=self._meeting_notes_preempt,
                )
                if self._meeting_notes_cancel or self.shutdown.is_set():
                    return None, "cancelled", None
                if self._meeting_notes_preempt.is_set():
                    # A dictation interrupted generation. Retry this exact map
                    # chunk once the foreground session has finished.
                    await asyncio.sleep(0.25)
                    continue
                if not result.applied:
                    reason = str(getattr(result, "reason", None) or "no output")
                    if (
                        reason == "llm_recovering"
                        and not cleanup.unhealthy
                        and self._clock() < self._recovery_deadline(cleanup)
                    ):
                        # The worker was replaced while this call waited its
                        # turn (a dictation's hard timeout, say) and its
                        # replacement is due. Wait for it above rather than
                        # restart the engine; once it is overdue the model is
                        # lost, as below. The pause keeps a proxy that still
                        # reports loaded from spinning this loop.
                        await asyncio.sleep(0.1)
                        continue
                    if reason in MEETING_NOTES_MODEL_GONE_REASONS:
                        failure = _NotesFailure.model
                    elif reason in MEETING_NOTES_SECTION_TIMEOUT_REASONS:
                        failure = _NotesFailure.section_timeout
                    elif reason in MEETING_NOTES_SECTION_RETRY_REASONS:
                        failure = _NotesFailure.section_retryable
                    else:
                        failure = _NotesFailure.section
                    return (
                        None,
                        f"local notes generation failed ({reason})",
                        failure,
                    )
                return result.text, None, None
            return None, "cancelled", None

        async def generate(
            user_text: str, prompt: str, max_tokens: int,
            timeout_ms: int = MEETING_NOTES_TIMEOUT_MS,
        ) -> tuple[dict[str, Any] | None, str | None, _NotesFailure | None]:
            text, error, failure = await generate_text(
                user_text, prompt, max_tokens, timeout_ms)
            if text is None:
                return None, error, failure
            parsed = parse_notes_json(text)
            if parsed is None:
                return (
                    None,
                    "the local notes model returned malformed notes",
                    _NotesFailure.section_retryable,
                )
            if "chapters" in parsed:
                parsed["chapters"] = chapters_in_chunk(parsed["chapters"], user_text)
            return parsed, None, None

        async def model_lost(error: str) -> None:
            # The model is gone, so sections summarized so far are a
            # fragment, not the meeting's notes. An unkillable Metal call
            # cannot be repaired inside this process: keep the app's durable
            # notes-only job active and restart the sidecar; MeetingProcessor
            # requeues that exact transcript on reconnect. Sending
            # meeting_notes_failed first would turn the row back to
            # ready+attention and lose the automatic resume the restart is
            # meant to provide.
            if self._restart_if_cleanup_unhealthy(include_recovering=True):
                log.warning(
                    "meeting notes retaining %s for engine-restart recovery",
                    meeting_id,
                )
                return
            # Not recovering either: a restart would not bring it back. Fail
            # for Retry Notes.
            log.warning("meeting notes failed for %s: %s", meeting_id, error)
            await fail(error + "; retry to generate notes", "generation_failed")

        async def stopped() -> bool:
            if self.shutdown.is_set():
                await fail("engine shutting down", "engine_shutdown")
                return True
            if self._meeting_notes_cancel:
                await fail("cancelled", "cancelled")
                return True
            return False

        async def reduce_notes(parts: list[dict[str, Any]]) -> dict[str, Any] | None:
            """Merge section notes with the model; None once stopped.

            One reducer call reads at most MAX_MERGED_NOTE_ITEMS per array,
            so a long meeting reduces consecutive groups, then their results.
            No item is cut before a model has seen it. A failed call keeps its
            group's deterministic merge: every item in it already passed the
            strict schema.
            """
            level = parts
            while len(level) > 1:
                groups = group_notes_for_reduce(level)
                if len(groups) == len(level):
                    # No two neighbours fit one call: earlier reducers kept
                    # long lists or failed. One last call reads everything so
                    # the model, not list order, picks what the notes keep.
                    groups = [level]
                next_level: list[dict[str, Any]] = []
                for group in groups:
                    if len(group) == 1:
                        next_level.append(group[0])
                        continue
                    merged_group = merge_notes(group)
                    reduced, reduce_error, _ = await generate(
                        json.dumps(merged_group, ensure_ascii=False),
                        reduce_prompt,
                        MEETING_NOTES_REDUCE_MAX_TOKENS,
                    )
                    if await stopped():
                        return None
                    if reduced is None:
                        log.warning(
                            "meeting notes merge failed for %s: %s", meeting_id,
                            reduce_error or "local notes merge failed")
                        next_level.append(merged_group)
                    else:
                        reduced.pop("chapters", None)
                        next_level.append(reduced)
                level = next_level
            return level[0] if len(level) == 1 else merge_notes(level)

        def single_pass_budget() -> int:
            """UTF-8 bytes one notes call may read whole on the active model."""
            budget = MEETING_NOTES_SINGLE_PASS_MAX_BYTES
            context = getattr(self.cleanup, "max_context_tokens", None)
            if type(context) is int:
                # Leave room for the prompt and the whole answer; ~3 bytes per
                # token keeps non-Latin scripts inside the window too.
                output = MEETING_NOTES_REDUCE_MAX_TOKENS + 512
                budget = min(budget, (context - output - 1_024) * 3)
            return max(0, budget)

        self._begin_batch_job(lower_priority=False)
        try:
            if len(transcript.encode("utf-8")) <= single_pass_budget():
                single_max_tokens = MEETING_NOTES_REDUCE_MAX_TOKENS + (512 if passages else 0)
                notes, single_error, failure = await generate(
                    transcript, single_prompt, single_max_tokens,
                    MEETING_NOTES_SINGLE_PASS_TIMEOUT_MS)
                if await stopped():
                    return
                if notes is not None:
                    chapters = validate_chapters(notes.pop("chapters", []), passages)
                    if msg.get("remote_audio_silent") is True:
                        notes["summary"] = with_omission_note(
                            notes["summary"], REMOTE_AUDIO_SILENT_NOTE)
                    await self._send({
                        "event": "meeting_notes_ready", "id": job_id,
                        "meeting_id": meeting_id, **notes,
                        "partial": False, "chapters": chapters,
                    })
                    self._restart_if_cleanup_unhealthy()
                    return
                if failure is _NotesFailure.model:
                    await model_lost(single_error or "local notes generation failed")
                    return
                # Malformed JSON, the output limit, or a deadline on the one
                # long call: the chunked path below still produces the notes.
                log.warning(
                    "meeting notes single pass failed for %s (%s); using sections",
                    meeting_id, single_error)
            middle_note: str | None = None
            # Passages carry chapter keys the model has to cite verbatim, so
            # that path never condenses its middle.
            if not passages:
                plan = split_head_middle_tail(
                    transcript, MEETING_NOTES_CONDENSE_ABOVE_CHARS,
                    middle_chunk_chars=MEETING_NOTES_CHUNK_CHARS)
                if plan.truncated:
                    digests: list[str | None] = []
                    failures = 0
                    for middle_chunk in plan.middle_chunks:
                        if self.shutdown.is_set():
                            await fail("engine shutting down", "engine_shutdown")
                            return
                        if self._meeting_notes_cancel:
                            await fail("cancelled", "cancelled")
                            return
                        if failures >= MEETING_NOTES_MAX_CONDENSE_FAILURES:
                            # The remaining sections stay uncondensed and are
                            # reported in the summary note below.
                            digests.append(None)
                            continue
                        digest, middle_error, middle_failure = await generate_text(
                            middle_chunk, condense_prompt,
                            MEETING_NOTES_CONDENSE_MAX_TOKENS)
                        if self.shutdown.is_set():
                            await fail("engine shutting down", "engine_shutdown")
                            return
                        if self._meeting_notes_cancel:
                            await fail("cancelled", "cancelled")
                            return
                        digests.append(digest)
                        if digest is not None:
                            failures = 0
                            continue
                        failures += 1
                        log.warning(
                            "meeting notes could not condense section %d/%d of %s: %s",
                            len(digests), len(plan.middle_chunks), meeting_id,
                            middle_error or "empty digest",
                        )
                        if middle_failure is _NotesFailure.model:
                            # Every later section would fail the same way; the
                            # map stage below reports the lost model.
                            digests.extend(
                                [None] * (len(plan.middle_chunks) - len(digests)))
                            break
                    condensed = compose_condensed_transcript(plan, digests)
                    transcript = condensed.text
                    middle_note = condensed.note
                    if condensed.omitted_spans:
                        log.warning(
                            "meeting notes for %s omit %d middle section(s)",
                            meeting_id, len(condensed.omitted_spans),
                        )
            chunks = chunk_transcript(
                transcript, max_chars=MEETING_NOTES_CHUNK_CHARS)
            partials: list[dict[str, Any]] = []
            # Sections left out of the notes, in whole or in part; any of
            # them makes the result partial.
            skipped_chunks = 0
            consecutive_failures = 0
            last_chunk_error: str | None = None
            for index, chunk in enumerate(chunks):
                if self.shutdown.is_set():
                    await fail("engine shutting down", "engine_shutdown")
                    return
                if self._meeting_notes_cancel:
                    await fail("cancelled", "cancelled")
                    return
                # Past a streak of sections that timed out, each section
                # gets one attempt: a slow model must not cost a timeout
                # plus a split retry for every remaining section.
                split_retry = (
                    consecutive_failures < MEETING_NOTES_MAX_CONSECUTIVE_FAILURES)
                notes, generation_error, failure = await generate(
                    chunk, map_prompt, MEETING_NOTES_MAP_MAX_TOKENS + (256 if passages else 0))
                # The first attempt decides the streak. A timeout counts
                # even when the split retry below recovers the section: that
                # timeout was already paid. An output-limit, malformed or
                # content failure cost one fast attempt and leaves the
                # streak as it was.
                if notes is not None:
                    consecutive_failures = 0
                elif failure is _NotesFailure.section_timeout:
                    consecutive_failures += 1
                if self.shutdown.is_set():
                    await fail("engine shutting down", "engine_shutdown")
                    return
                if self._meeting_notes_cancel:
                    await fail("cancelled", "cancelled")
                    return
                recovered: list[dict[str, Any]] = []
                piece_failed = False
                if (
                    notes is None
                    and failure in (
                        _NotesFailure.section_timeout,
                        _NotesFailure.section_retryable)
                    and split_retry
                ):
                    retry_chunks = chunk_transcript(
                        chunk, max_chars=MEETING_NOTES_RETRY_CHUNK_CHARS)
                    if len(retry_chunks) == 1:
                        # A short tail cannot be split further, but one bounded
                        # retry still recovers transient timeout/parse failures.
                        retry_chunks = [chunk]
                    if retry_chunks:
                        log.warning(
                            "meeting notes retrying chunk %d/%d as %d bounded piece(s)",
                            index + 1, len(chunks), len(retry_chunks),
                        )
                        for retry_chunk in retry_chunks:
                            retry_notes, retry_error, retry_failure = await generate(
                                retry_chunk,
                                map_prompt,
                                MEETING_NOTES_MAP_MAX_TOKENS + (256 if passages else 0),
                            )
                            if retry_notes is None:
                                # Pieces recovered before this one are real
                                # notes; the section just stays incomplete.
                                generation_error = retry_error or generation_error
                                failure = retry_failure
                                piece_failed = True
                                break
                            recovered.append(retry_notes)
                # A cancellation or app shutdown can arrive while a retry is
                # waiting for the replacement model. Do not reinterpret that
                # explicit stop as another recovery failure.
                if self.shutdown.is_set():
                    await fail("engine shutting down", "engine_shutdown")
                    return
                if self._meeting_notes_cancel:
                    await fail("cancelled", "cancelled")
                    return
                partials.extend(recovered)
                if notes is not None:
                    partials.append(notes)
                if notes is None and (not recovered or piece_failed):
                    error = generation_error or "local notes generation failed"
                    if failure is _NotesFailure.model:
                        await model_lost(error)
                        return
                    # Only this section failed: it stays (partly)
                    # unsummarized, every other section's notes are kept,
                    # and the result is partial.
                    skipped_chunks += 1
                    last_chunk_error = error
                    log.warning(
                        "meeting notes skipped chunk %d/%d for %s: %s",
                        index + 1, len(chunks), meeting_id, error,
                    )
                    continue
                await self._send({
                    "event": "meeting_notes_progress", "id": job_id,
                    "meeting_id": meeting_id,
                    "fraction": round((index + 1) / max(1, len(chunks) + 1), 3),
                })
            if not partials:
                # Every section failed: there are no notes to keep.
                error = last_chunk_error or "local notes generation failed"
                log.warning("meeting notes failed for %s: %s", meeting_id, error)
                await fail(error + "; retry to generate notes", "generation_failed")
                return
            # Chapters come from the map sections; reducers merge notes only.
            chapters = validate_chapters(
                [chapter for part in partials for chapter in part.pop("chapters", [])],
                passages)
            merged = await reduce_notes(partials)
            if merged is None or await stopped():
                return
            # Notes are appended after the reducer, so no later model call can
            # drop the sentences that keep the summary honest.
            for note in (middle_note,
                         REMOTE_AUDIO_SILENT_NOTE if msg.get("remote_audio_silent") is True
                         else None):
                if note:
                    merged = {
                        **merged,
                        "summary": with_omission_note(
                            str(merged.get("summary") or ""), note),
                    }
            await self._send({
                "event": "meeting_notes_ready", "id": job_id,
                "meeting_id": meeting_id, **merged,
                "partial": skipped_chunks > 0 or middle_note is not None,
                "chapters": chapters,
            })
            self._restart_if_cleanup_unhealthy()
        except Exception as exc:  # noqa: BLE001
            log.exception("meeting note generation failed")
            await fail(f"note generation failed: {exc}")
        finally:
            self._meeting_notes_running = False
            self._meeting_notes_cancel = False
            self._meeting_notes_preempt.clear()
            self._meeting_notes_job_id = None
            self._end_batch_job(lower_priority=False)
            # Notes generate inside the cleanup child — the parent-side cache
            # clear cannot reach that allocator, so ask the child directly.
            release = getattr(self.cleanup, "release_cache", None)
            if callable(release):
                try:
                    await release()
                except Exception:  # noqa: BLE001 — hygiene must never fail the job
                    log.debug("cleanup cache release failed", exc_info=True)
            self._schedule_mining()


# ---------------- entrypoint ----------------


async def _amain(args: argparse.Namespace) -> None:
    # A prior converter kill can leave only its partial output named. Sweep
    # those files before any retry allocates another copy.
    try:
        sweep_meeting_temp()
        sweep_meeting_failures(velora_home() / _MEETING_PLANS_PATH)
    except OSError:
        log.warning("meeting temp sweep failed", exc_info=True)
    config = Config()
    socket_path = Path(args.socket) if args.socket else config.socket_path
    engine = Engine(config, parent_pid=args.parent_pid)

    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, engine.shutdown.set)

    await engine.serve(socket_path)


def main() -> None:
    parser = argparse.ArgumentParser(prog="velora-engine", description="Velora inference engine")
    parser.add_argument("--socket", default=None, help="unix socket path (default: $VELORA_HOME/engine.sock)")
    parser.add_argument("--parent-pid", type=int, default=None, help="exit when this pid dies and the client is gone")
    parser.add_argument("--log-level", default="INFO")
    args = parser.parse_args()

    logging.basicConfig(
        stream=sys.stderr,
        level=getattr(logging, args.log_level.upper(), logging.INFO),
        format="%(asctime)s %(levelname).1s %(name)s %(message)s",
        datefmt="%H:%M:%S",
    )
    try:
        asyncio.run(_amain(args))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
