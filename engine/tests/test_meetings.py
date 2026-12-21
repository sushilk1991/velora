"""Resumable meeting transcription and preemptible structured notes."""

# The imported pytest fixture intentionally shares its name with test parameters.
# ruff: noqa: F811

import asyncio
import contextlib
import inspect
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import numpy as np
import pytest
import soundfile as sf

from test_server import AUDIO, connect, engine, local_transfers  # noqa: F401 — fixture reuse

from velora_engine import diarization, media, models
from velora_engine import server as server_mod
from velora_engine.cleanup import CleanupResult
from velora_engine.config import Config
from velora_engine.diarization import Turn
from velora_engine.media import MeetingAudio, SAMPLE_RATE
from velora_engine.meeting_notes import (
    MAX_MERGED_NOTE_ITEMS,
    MAX_NOTE_ITEMS,
    REMOTE_AUDIO_SILENT_NOTE,
    chunk_transcript,
    group_notes_for_reduce,
    merge_notes,
    parse_notes_json,
)
from velora_engine.server import Engine

_REAL_CONVERT_MEETING = media._convert_meeting
_MAP_TOKENS = server_mod.MEETING_NOTES_MAP_MAX_TOKENS
_REDUCE_TOKENS = server_mod.MEETING_NOTES_REDUCE_MAX_TOKENS


# ---- fixtures and audio helpers ----


@pytest.fixture
def chunked_notes(monkeypatch):
    """Force the section map/reduce path; a short transcript otherwise fits
    the single whole-meeting notes call."""
    monkeypatch.setattr(server_mod, "MEETING_NOTES_SINGLE_PASS_MAX_BYTES", 0)


def _fixture_track(pcm: np.ndarray, directory: Path) -> MeetingAudio:
    """Return the same converted-file type that production meeting jobs own."""
    path = directory / f"converted-{os.urandom(8).hex()}.caf"
    sf.write(str(path), pcm, SAMPLE_RATE, format="CAF", subtype="PCM_16")
    return MeetingAudio(path)


def _steady_track(directory: Path) -> MeetingAudio:
    return _fixture_track(np.full(2 * SAMPLE_RATE, 0.2, dtype=np.float32), directory)


@pytest.fixture(autouse=True)
def convert_protocol_caf(monkeypatch, tmp_path):
    """Exercise real meeting validation and reads with a local CAF converter."""

    def convert(src, _duration, *, cancel, timeout_s=None):
        if cancel():
            raise media.TransientMediaError("meeting audio cancelled")
        pcm, rate = sf.read(str(src), dtype="float32")
        assert rate == SAMPLE_RATE
        return _fixture_track(pcm, tmp_path)

    monkeypatch.setattr(media, "_convert_meeting", convert)


def _write_caf(path, seconds: float = 2.0) -> Path:
    """Write a Velora-owned 16 kHz track under the test meeting root."""
    root = Path(os.environ["VELORA_HOME"]) / "meetings"
    root.mkdir(parents=True, exist_ok=True)
    source = root / Path(path).with_suffix(".caf").name
    t = np.arange(int(seconds * SAMPLE_RATE)) / SAMPLE_RATE
    pcm16 = (0.2 * np.sin(2 * np.pi * 330 * t) * 32767.0).astype("<i2")
    sf.write(str(source), pcm16, SAMPLE_RATE, format="CAF", subtype="PCM_16")
    return source


# ---- wire helpers (the other meeting test files import the public ones) ----


async def open_client(sock):
    """Connect and consume the `ready` snapshot."""
    client = await connect(sock)
    await client.recv_event("ready")
    return client


async def events_until(client, *names, timeout: float = 5.0) -> list[dict]:
    """Every `meeting_*` event up to and including the first one in `names`."""
    events: list[dict] = []
    while not events or events[-1]["event"] not in names:
        event = await client.recv(timeout)
        assert event["event"] != "error", event
        if event["event"].startswith("meeting_"):
            events.append(event)
    return events


def _kinds(events: list[dict]) -> list[str]:
    return [event["event"] for event in events]


def _named(events: list[dict], name: str) -> list[dict]:
    return [event for event in events if event["event"] == name]


_TRACK_DONE = ["meeting_transcribe_accepted", "meeting_transcribe_started",
               "meeting_segment", "meeting_transcribe_progress", "meeting_transcribed"]
_TRACK_FAILED = ["meeting_transcribe_accepted", "meeting_transcribe_failed"]


def _track_job(job, path, speaker="me", start_chunk=0, meeting=None) -> dict:
    return {"path": str(path), "id": job, "meeting_id": meeting or job,
            "speaker": speaker, "start_chunk": start_chunk}


async def _transcribe(client, job, path, *, timeout: float = 5.0, **fields) -> list[dict]:
    """Send one track job; return its events, the terminal one last."""
    await client.send_json({"cmd": "meeting_transcribe", **_track_job(job, path, **fields)})
    return await events_until(
        client, "meeting_transcribed", "meeting_transcribe_failed", timeout=timeout)


async def _run_track(eng, job, *, speaker="me", path="/synthetic/track.caf") -> list[dict]:
    """Run one track job in-process; return every payload it sent."""
    eng._send = AsyncMock()
    await eng._run_meeting_transcribe(_track_job(job, path, speaker))
    return [call.args[0] for call in eng._send.await_args_list]


def _loads(monkeypatch, track) -> None:
    monkeypatch.setattr(server_mod, "load_meeting_media", lambda *_a, **_k: track)


# ---- notes helpers ----


def notes_reply(summary: str, decisions=(), actions=(), **extra) -> SimpleNamespace:
    return SimpleNamespace(applied=True, text=json.dumps({
        "summary": summary, "decisions": list(decisions),
        "action_items": list(actions), **extra,
    }))


def notes_failure(reason: str) -> SimpleNamespace:
    return SimpleNamespace(applied=False, text="", reason=reason)


class NotesModel:
    """A loaded cleanup model answered by `answer(call)`, sync or async.

    Each call is recorded with `raw`, `prompt`, `kwargs`, its 1-based `n`, and
    `reducing`: it asked for the reducer's token ceiling (in the chunked path
    that is exactly the reduce calls).
    """

    loaded = True
    unhealthy = False

    def __init__(self, answer, **attrs):
        self.answer = answer
        self.calls: list[SimpleNamespace] = []
        vars(self).update(attrs)

    async def cleanup(self, raw, system_prompt, **kwargs):
        call = SimpleNamespace(
            raw=raw, prompt=system_prompt, kwargs=kwargs, n=len(self.calls) + 1,
            reducing=kwargs.get("max_tokens") == _REDUCE_TOKENS)
        self.calls.append(call)
        result = self.answer(call)
        return await result if inspect.isawaitable(result) else result


async def request_notes(client, transcript, *, job="notes", **fields) -> list[dict]:
    """Send one notes job for meeting "m"; return its events, the terminal one last."""
    await client.send_json({"cmd": "meeting_notes", "id": job, "meeting_id": "m",
                            "transcript": transcript, **fields})
    return await events_until(client, "meeting_notes_ready", "meeting_notes_failed")


async def notes_ready(client, transcript, **fields) -> dict:
    events = await request_notes(client, transcript, **fields)
    assert events[0]["event"] == "meeting_notes_accepted", events[0]
    assert events[-1]["event"] == "meeting_notes_ready", events[-1]
    return events[-1]


async def notes_failed(client, transcript, **fields) -> dict:
    events = await request_notes(client, transcript, **fields)
    assert events[0]["event"] == "meeting_notes_accepted", events[0]
    assert events[-1]["event"] == "meeting_notes_failed", events[-1]
    return events[-1]


async def _run_notes(eng, transcript) -> list[dict]:
    """Run one notes job in-process; return every payload it sent."""
    eng._send = AsyncMock()
    eng._meeting_notes_running = True
    await eng._run_meeting_notes({"id": "notes", "meeting_id": "m", "transcript": transcript})
    return [call.args[0] for call in eng._send.await_args_list]


def _sections(letters: str) -> str:
    """One 3,000-character line per letter: each is its own map section."""
    return "\n".join(letter * 3_000 for letter in letters)


def _section_reply(call) -> SimpleNamespace:
    return notes_reply(f"Section {call.raw[:1]}.")


def _passages(count: int) -> list[dict]:
    return [{"key": f"me:{index}", "text": f"Line {index} of the meeting.",
             "start_ms": index * 1_000, "end_ms": index * 1_000 + 900}
            for index in range(count)]


def _section_passages(letters: str) -> list[dict]:
    """One ~3,000-character passage per letter: each is its own map section."""
    return [{"key": f"me:{index}", "text": letter * 2_990,
             "start_ms": index * 60_000, "end_ms": index * 60_000 + 59_000}
            for index, letter in enumerate(letters)]


def _section_letter(raw: str) -> str:
    return raw.split("] ", 1)[1][:1]


# ---- transcription ----


async def test_meeting_transcribe_emits_durable_segment_cursor(engine, monkeypatch):
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "my meeting update")
    eng, sock = engine
    clip = _write_caf("me.wav")
    client = await open_client(sock)

    events = await _transcribe(client, "job", clip, meeting="meeting-1")
    assert _kinds(events) == _TRACK_DONE
    assert events[0]["id"] == "job"
    assert events[1]["chunks"] == 1
    assert events[2] == {
        "event": "meeting_segment", "id": "job", "meeting_id": "meeting-1", "speaker": "me",
        "chunk_index": 0, "start_ms": 0, "end_ms": 2000, "text": "my meeting update",
    }
    assert events[-1]["meeting_id"] == "meeting-1"
    assert events[-1]["silent"] is False
    assert not eng._transcribing

    # Relaunch recovery can ask for chunk 1. The engine decodes metadata but
    # emits no duplicate segment before completing the already-finished track.
    events = await _transcribe(client, "resume", clip, meeting="meeting-1", start_chunk=1)
    assert _kinds(events) == [
        "meeting_transcribe_accepted", "meeting_transcribe_started", "meeting_transcribed"]
    assert events[1]["start_chunk"] == 1
    assert events[-1]["id"] == "resume"


async def test_meeting_transcribe_uses_app_owned_source_limit(engine, tmp_path, monkeypatch):
    seen = {}

    def fake_load(path, *, meeting_root, cancel=None, failure_path=None, **_kwargs):
        seen.update(path=path, meeting_root=meeting_root)
        return _fixture_track(np.tile(AUDIO, 3), tmp_path)

    monkeypatch.setattr(server_mod, "load_meeting_media", fake_load)
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "meeting words")
    eng, sock = engine

    events = await _transcribe(await open_client(sock), "large", "/app-owned/meeting.caf")

    assert _kinds(events) == _TRACK_DONE
    assert seen == {"path": "/app-owned/meeting.caf",
                    "meeting_root": eng.config.home / "meetings"}


@pytest.mark.parametrize("max_track_s,logged", [
    pytest.param(None, "skipping CPU plan for 43% active track", id="dense"),
    pytest.param(5, "skipping CPU plan for 10s long track", id="long-before-activity-scan"),
])
async def test_remote_track_skips_diarization_it_cannot_afford(
    engine, monkeypatch, caplog, max_track_s, logged
):
    """A dense track, and a long one before its activity is even scanned,
    never load the diarization models."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "meeting words")
    monkeypatch.setattr(diarization, "available", lambda: True)
    monkeypatch.setattr(diarization, "ensure_models",
                        lambda: pytest.fail("track must skip diarization models"))
    if max_track_s is None:
        monkeypatch.setattr(server_mod, "speech_window_fraction", lambda _pcm: 0.43)
    else:
        monkeypatch.setattr(server_mod, "_DIARIZATION_MAX_TRACK_S", max_track_s)
        monkeypatch.setattr(server_mod, "speech_window_fraction",
                            lambda _pcm: pytest.fail("long track must skip the activity scan"))
    caplog.set_level("INFO", logger="velora.server")
    _eng, sock = engine

    events = await _transcribe(await open_client(sock), "skip",
                               _write_caf("them.wav", seconds=10.0), speaker="them")

    assert _kinds(events) == _TRACK_DONE
    assert any(f"diarization: skip {logged}" in record.message for record in caplog.records)


@pytest.mark.parametrize("seconds,turns", [
    pytest.param(10.0, [Turn(0.0, 4.0, "s1"), Turn(4.6, 9.5, "s2")], id="two-clusters"),
    pytest.param(2.0, [Turn(0.0, 2.0, "s1")], id="one-speaker"),
    pytest.param(10.0, [Turn(i * 2.0, i * 2.0 + 1.5, f"s{i + 1}") for i in range(5)],
                 id="five-plausible-clusters"),
    pytest.param(12.0, [Turn(float(i), i + 0.8, f"s{i + 1}") for i in range(12)],
                 id="cluster-explosion"),
    pytest.param(2.0, RuntimeError("onnx exploded"), id="diarizer-raises"),
])
async def test_diarized_remote_track_stays_one_them_chunk(engine, monkeypatch, seconds, turns):
    """Audio clusters shape chunking but cannot establish identity, however
    many there are; a diarizer crash still transcribes the track."""

    def diarize(_pcm):
        if isinstance(turns, Exception):
            raise turns
        return turns

    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "diarized words")
    monkeypatch.setattr(diarization, "available", lambda: True)
    monkeypatch.setattr(diarization, "ensure_models", lambda: None)
    monkeypatch.setattr(server_mod, "speech_window_fraction", lambda _pcm: 0.4)
    monkeypatch.setattr(diarization, "diarize", diarize)
    _eng, sock = engine

    events = await _transcribe(await open_client(sock), "them",
                               _write_caf("them.wav", seconds), speaker="them")

    assert _kinds(events) == _TRACK_DONE
    _accepted, started, segment, _progress, done = events
    assert started["chunks"] == done["chunks"] == 1
    assert started["speaker"] == segment["speaker"] == "them"
    assert (segment["chunk_index"], segment["start_ms"]) == (0, 0)
    assert segment["end_ms"] >= seconds * 1000 - 500
    assert segment["text"] == "diarized words"


async def test_meeting_glossary_excludes_auto_mined_terms(engine) -> None:
    eng, _sock = engine
    eng.config.data["vocabulary"] = ["Velora"]
    eng.config._learned_vocab = ["Sushil"]
    eng.config._auto_vocab = ["random-hallucination"]
    prompt = eng._meeting_glossary()
    assert prompt is not None
    assert "Velora" in prompt and "Sushil" in prompt
    assert "random-hallucination" not in prompt


async def test_old_meeting_plan_version_is_rejected(engine, tmp_path) -> None:
    eng, _sock = engine
    plan = tmp_path / "old-plan.json"
    plan.write_text(json.dumps({"version": 2, "spans": [[0, 16_000, "s1"]]}))
    assert eng._load_meeting_plan(plan, 32_000) is None


async def test_v3_plan_resumes_exactly(engine, tmp_path, monkeypatch):
    """A mid-track v3 cursor decodes each remaining sample range once."""
    eng, sock = engine
    clip = _write_caf("resume-v3.caf", seconds=6)
    converted = tmp_path / "v3-converted.caf"
    sf.write(str(converted), sf.read(str(clip), dtype="float32")[0], SAMPLE_RATE,
             format="CAF", subtype="PCM_16")
    expected_pcm, _rate = sf.read(str(converted), dtype="float32")
    track = MeetingAudio(converted)
    real_read = track.read
    reads, decoded = [], []

    def read(start, end, *, cancel=None):
        reads.append((start, end, threading.current_thread()))
        return real_read(start, end, cancel=cancel)

    def decode(_stt, chunk):
        decoded.append(chunk.copy())
        return f"chunk-{len(decoded)}"

    monkeypatch.setattr(track, "read", read)
    _loads(monkeypatch, track)
    monkeypatch.setattr(server_mod, "transcribe_clip", decode)
    spans = [(0, 2 * SAMPLE_RATE), (2 * SAMPLE_RATE, 4 * SAMPLE_RATE),
             (4 * SAMPLE_RATE, 6 * SAMPLE_RATE)]
    plan = eng._meeting_plan_path("resume-v3", "me")
    plan.parent.mkdir(parents=True, exist_ok=True)
    plan.write_text(json.dumps({"version": 3, "spans": [[a, b, "me"] for a, b in spans]}))
    client = await open_client(sock)

    events = await _transcribe(client, "resume-v3", clip, start_chunk=1)

    (started,) = _named(events, "meeting_transcribe_started")
    assert started["restarted"] is False
    assert started["start_chunk"] == 1
    assert [event["chunk_index"] for event in _named(events, "meeting_segment")] == [1, 2]
    assert events[-1]["chunks"] == len(spans)
    assert [(start, end) for start, end, _thread in reads[-2:]] == spans[1:]
    assert all(thread is not threading.main_thread() for _s, _e, thread in reads[-2:])
    assert len(decoded) == 2
    for chunk, (start, end) in zip(decoded, spans[1:], strict=True):
        assert np.array_equal(chunk, expected_pcm[start:end])
    client.close()


async def test_cancel_stops_conversion(engine, monkeypatch):
    """The existing cancel command reaches a converter running in a worker."""
    _eng, sock = engine
    clip = _write_caf("cancel-convert.caf")
    started = threading.Event()
    stopped = threading.Event()

    def stalled_convert(_source, _duration, *, cancel):
        started.set()
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            if cancel():
                stopped.set()
                raise media.TransientMediaError("meeting audio conversion cancelled")
            time.sleep(0.01)
        raise AssertionError("cancel did not reach converter")

    monkeypatch.setattr(media, "_convert_meeting", stalled_convert)
    client = await open_client(sock)
    await client.send_json({
        "cmd": "meeting_transcribe", **_track_job("convert-cancel", clip)})
    await client.recv_event("meeting_transcribe_accepted")
    assert await asyncio.to_thread(started.wait, 2)
    await client.send_json({"cmd": "meeting_transcribe_cancel", "id": "convert-cancel"})
    failed = await client.recv_event("meeting_transcribe_failed", timeout=3)
    assert failed["code"] == "cancelled"
    assert stopped.is_set()
    client.close()


async def test_meeting_resume_without_cached_plan_restarts_track(engine, monkeypatch, caplog):
    """A resume cursor whose chunk plan is gone (crash before the cache was
    written, or an upgraded install) must restart from zero and say so:
    a silent `meeting_transcribed` with nothing would truncate the transcript."""
    caplog.set_level("INFO", logger="velora.server")
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "recovered words")
    _eng, sock = engine
    clip = _write_caf("them.wav")
    client = await open_client(sock)

    # Loading and planning a restarted remote track can exceed the generic
    # five-second protocol timeout under branch-coverage instrumentation.
    events = await _transcribe(client, "r1", clip, meeting="lost-plan", speaker="them",
                               start_chunk=5, timeout=15)
    assert _kinds(events) == _TRACK_DONE
    assert (events[1]["restarted"], events[1]["start_chunk"]) == (True, 0)
    assert (events[2]["chunk_index"], events[2]["text"]) == (0, "recovered words")

    # Now the plan is cached: a legit resume past the end completes quietly.
    events = await _transcribe(client, "r2", clip, meeting="lost-plan", speaker="them",
                               start_chunk=1)
    assert _kinds(events) == [
        "meeting_transcribe_accepted", "meeting_transcribe_started", "meeting_transcribed"]
    assert (events[1]["restarted"], events[1]["start_chunk"]) == (False, 1)
    assert events[-1]["id"] == "r2"
    assert any(
        "meeting transcription done lost-plan/them" in record.message
        and "0/1 chunks processed this attempt" in record.message
        for record in caplog.records
    )


async def test_meeting_transcribe_rejects_invalid_channel(engine):
    """An argument error names the job: MeetingProcessor only settles work on
    an id-matched event, so a bare `error` left the track waiting forever."""
    _eng, sock = engine
    (failed,) = await _transcribe(await open_client(sock), "bad-channel",
                                  _write_caf("clip.wav"), meeting="m", speaker="Alice")
    assert failed["event"] == "meeting_transcribe_failed"
    assert (failed["id"], failed["meeting_id"]) == ("bad-channel", "m")
    assert failed["code"] == "invalid_arguments"
    assert "speaker must be 'me' or 'them'" in failed["error"]


async def test_meeting_transcribe_names_unusable_audio(engine, tmp_path, monkeypatch):
    """The app skips a track only when its file can never be transcribed.
    Every other failure is transient and retries the whole job, so a
    rejected or empty file needs its own code."""
    _eng, sock = engine
    client = await open_client(sock)
    for outcome, code, error in (
        (ValueError("unsupported meeting audio format"), "unsupported_audio", "unsupported"),
        # Could not be read this time (converter timeout, full disk, still
        # being written): retried by the app, never skipped.
        (server_mod.TransientMediaError("meeting audio conversion timed out"),
         "audio_load_failed", "timed out"),
        # A blip of audio is valid but holds no speech; it has its own issue.
        (np.zeros(SAMPLE_RATE // 10, dtype=np.float32), "too_short", "short"),
    ):
        def load(path, *, meeting_root, cancel=None, failure_path=None, **_kwargs):
            if isinstance(outcome, Exception):
                raise outcome
            return _fixture_track(outcome, tmp_path)

        monkeypatch.setattr(server_mod, "load_meeting_media", load)
        events = await _transcribe(client, code, tmp_path / "them.caf", speaker="them")
        assert _kinds(events) == _TRACK_FAILED
        assert events[-1]["code"] == code
        assert error in events[-1]["error"]


# Exact zeros, and ±1 LSB dither: both within one 16-bit step, the line
# the app's silent-mic alert also draws (MeetingPCMLevel.isSilent).
@pytest.mark.parametrize("frame_pair", [b"\x00\x00" * 2, b"\x01\x00\xff\xff"],
                         ids=["exact-zeros", "one-lsb-dither"])
async def test_meeting_transcribed_flags_digitally_silent_track(engine, monkeypatch, frame_pair):
    """A microphone that delivers exact zeros (lid-closed built-in mic, a
    muted interface) must be flagged so the app can say that side was never
    heard. Whisper hallucinates "Thank you." on digital silence, so the fake
    returns text too: a silent track must never reach STT or emit lines."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "Thank you.")
    root = Path(os.environ["VELORA_HOME"]) / "meetings"
    root.mkdir(parents=True, exist_ok=True)
    silent = root / "me.caf"
    sf.write(str(silent), np.frombuffer(frame_pair * SAMPLE_RATE, dtype="<i2"),
             SAMPLE_RATE, format="CAF", subtype="PCM_16")
    _eng, sock = engine

    events = await _transcribe(await open_client(sock), "silent", silent)

    assert "meeting_segment" not in _kinds(events)
    assert events[-1]["event"] == "meeting_transcribed"
    assert events[-1]["silent"] is True


async def test_meeting_busy_failures_have_stable_codes(engine):
    eng, sock = engine
    client = await open_client(sock)
    eng._reprocessing = True
    (failed,) = await _transcribe(client, "busy-track", _write_caf("clip.wav"))
    assert (failed["event"], failed["code"]) == ("meeting_transcribe_failed", "busy")
    eng._reprocessing = False

    eng._transcribing = True
    (failed,) = await request_notes(client, "[00:00] Me: update")
    assert (failed["event"], failed["code"]) == ("meeting_notes_failed", "busy")
    eng._transcribing = False


# ---- cleanup-model startup and shutdown lifecycle ----


class _StartupCleanup:
    """A cleanup worker whose load and close each wait for the test."""

    unhealthy = False
    model_id = "test/startup-lifecycle"

    def __init__(self, *, loaded: bool = False, load_fails: bool = False):
        self.loaded, self.load_fails = loaded, load_fails
        self.load_started, self.allow_load = asyncio.Event(), asyncio.Event()
        self.close_started, self.allow_close = asyncio.Event(), asyncio.Event()
        self.close_calls = self.calls = 0

    async def load_async(self, _prompt):
        self.load_started.set()
        await self.allow_load.wait()
        if self.load_fails:
            raise RuntimeError("fixture load failure")
        self.loaded = True

    async def aclose(self):
        self.close_calls += 1
        self.close_started.set()
        await self.allow_close.wait()

    async def cleanup(self, raw, system_prompt, **kwargs):
        self.calls += 1
        return notes_reply("Recovered after model warm-up.")


def _startup_engine(home, monkeypatch, cleanup) -> Engine:
    """An engine whose configured cleanup model loads through `cleanup`."""
    config = Config(home)
    config.data.update({
        "cleanup_enabled": True, "cleanup_model": cleanup.model_id, "save_audio": False})
    config.save()
    eng = Engine(config, parent_pid=None, hard_exit=Mock())
    eng._stt_call = AsyncMock(return_value=None)
    monkeypatch.setattr(server_mod, "fake_stt_enabled", lambda: False)
    monkeypatch.setattr(models, "is_cached", lambda _model_id: True)

    def construct(model_id, *, local_model_path):
        # Lifecycle doubles must accept and verify the coordinator's local source.
        assert (model_id, local_model_path) == (cleanup.model_id, str(home))
        return cleanup

    monkeypatch.setattr(eng, "_new_cleanup_process", construct)
    return eng


@contextlib.asynccontextmanager
async def _serving(eng, *doubles):
    """Serve on a short socket path; on exit release `doubles` and shut down."""
    sock_dir = Path(tempfile.mkdtemp(prefix="velora-meeting-"))
    task = asyncio.create_task(eng.serve(sock_dir / "e.sock"))
    try:
        yield sock_dir / "e.sock", task
    finally:
        for double in doubles:
            double.allow_load.set()
            double.allow_close.set()
        eng.shutdown.set()
        with contextlib.suppress(asyncio.CancelledError):
            await asyncio.wait_for(task, 5)
        shutil.rmtree(sock_dir, ignore_errors=True)


async def test_meeting_notes_wait_for_real_cleanup_startup_lifecycle(home, monkeypatch):
    cleanup = _StartupCleanup()
    cleanup.allow_close.set()
    eng = _startup_engine(home, monkeypatch, cleanup)
    eng._prune_superseded_models = AsyncMock(return_value=None)
    async with _serving(eng, cleanup) as (sock, _task):
        for _ in range(100):
            if sock.exists():
                break
            await asyncio.sleep(0.01)
        client = await open_client(sock)
        await asyncio.wait_for(cleanup.load_started.wait(), 2)
        assert eng.cleanup is None
        assert eng._cleanup_loading is cleanup

        await client.send_json({
            "cmd": "meeting_notes", "id": "startup-notes", "meeting_id": "m-startup",
            "transcript": "[00:00] Me: Resume these saved notes on launch.",
        })
        await client.recv_event("meeting_notes_accepted")
        await asyncio.sleep(0.15)
        assert cleanup.calls == 0

        cleanup.allow_load.set()
        ready = await client.recv_event("meeting_notes_ready")
        assert ready["summary"] == "Recovered after model warm-up."
        assert cleanup.calls == 1
        assert eng.cleanup is cleanup
        assert eng._cleanup_loading is None
        assert not eng._meeting_notes_running
        client.close()
        await client.writer.wait_closed()


async def test_cleanup_startup_replacement_and_failure_close_only_their_worker(
    home, monkeypatch
):
    superseded = _StartupCleanup()
    superseded.allow_close.set()
    eng = _startup_engine(home, monkeypatch, superseded)
    eng._prune_superseded_models = AsyncMock(return_value=None)
    load = asyncio.create_task(eng._load_models())
    await superseded.load_started.wait()
    replacement = _StartupCleanup(loaded=True)
    eng.cleanup = replacement
    superseded.allow_load.set()
    await load
    assert eng.cleanup is replacement
    assert eng._cleanup_loading is None
    assert (superseded.close_calls, replacement.close_calls) == (1, 0)

    failed = _StartupCleanup(load_fails=True)
    failed.allow_load.set()
    failed.allow_close.set()
    failed_eng = _startup_engine(home, monkeypatch, failed)
    failed_eng._prune_superseded_models = AsyncMock(return_value=None)
    await failed_eng._load_models()
    assert failed_eng.cleanup is None
    assert failed_eng._cleanup_loading is None
    assert failed_eng.setup_complete is True
    assert failed.close_calls == 1


async def test_serve_waits_for_loading_cleanup_to_close_on_shutdown(home, monkeypatch):
    cleanup = _StartupCleanup()  # its load never finishes
    eng = _startup_engine(home, monkeypatch, cleanup)
    async with _serving(eng, cleanup) as (_sock, task):
        await asyncio.wait_for(cleanup.load_started.wait(), 2)
        assert eng._cleanup_loading is cleanup
        eng.shutdown.set()
        await asyncio.wait_for(cleanup.close_started.wait(), 2)
        await asyncio.sleep(0.05)
        assert not task.done(), "serve returned before the loading worker was reaped"
        cleanup.allow_close.set()
        await asyncio.wait_for(task, 2)
        assert cleanup.close_calls == 1
        assert eng.cleanup is None
        assert eng._cleanup_loading is None


async def test_replaced_startup_cleanup_closes_once_when_shutdown_interrupts_close(
    home, monkeypatch
):
    startup = _StartupCleanup()
    replacement = _StartupCleanup(loaded=True)
    replacement.allow_close.set()
    eng = _startup_engine(home, monkeypatch, startup)
    async with _serving(eng, startup) as (_sock, task):
        await asyncio.wait_for(startup.load_started.wait(), 2)
        eng.cleanup = replacement
        startup.allow_load.set()
        await asyncio.wait_for(startup.close_started.wait(), 2)

        eng.shutdown.set()
        await asyncio.sleep(0.05)
        assert startup.close_calls == 1
        assert not task.done(), "serve returned before the one startup close completed"

        startup.allow_close.set()
        await asyncio.wait_for(task, 2)
        assert (startup.close_calls, replacement.close_calls) == (1, 1)
        assert eng.cleanup is None
        assert eng._cleanup_loading is None


# ---- notes: one whole-meeting call ----


async def test_meeting_notes_return_strict_structured_output(engine):
    """A meeting that fits the single-pass budget is one whole-meeting call
    with the reducer's output ceiling and the long deadline."""
    eng, sock = engine
    eng.cleanup = model = NotesModel(lambda _call: notes_reply(
        "The launch was approved.", ["Ship Friday"], ["Me: run release QA"]))

    ready = await notes_ready(
        await open_client(sock),
        "[00:00] Them: The launch is approved. [00:03] Me: I will run QA.")

    (call,) = model.calls
    assert call.kwargs == {
        "check_ratio": False, "cancel_event": eng._meeting_notes_preempt,
        "timeout_ms": server_mod.MEETING_NOTES_SINGLE_PASS_TIMEOUT_MS,
        "max_tokens": _REDUCE_TOKENS,
    }
    assert ready["summary"] == "The launch was approved."
    assert ready["decisions"] == ["Ship Friday"]
    assert ready["action_items"] == ["Me: run release QA"]
    assert ready["partial"] is False


async def test_meeting_notes_single_pass_reads_the_whole_meeting_with_chapters(engine):
    """A meeting inside the single-pass budget is one call over every
    passage. It returns up to 20 items per array and whole-meeting chapters
    validated against the real passages."""
    eng, sock = engine
    eng.cleanup = model = NotesModel(lambda _call: notes_reply(
        "Whole meeting.", [f"D{i}" for i in range(12)], [f"A{i}" for i in range(15)],
        chapters=[
            {"title": "Opening", "start_key": "me:0", "end_key": "me:29"},
            {"title": "Closing", "start_key": "me:30", "end_key": "me:59"},
            {"title": "Invented", "start_key": "me:900", "end_key": "me:901"},
        ]))

    ready = await notes_ready(await open_client(sock), "unused when passages are present",
                              passages=_passages(60))

    (call,) = model.calls
    assert call.raw.startswith("[@me:0] Line 0")
    assert call.raw.endswith("[@me:59] Line 59 of the meeting.")
    assert call.kwargs["timeout_ms"] == server_mod.MEETING_NOTES_SINGLE_PASS_TIMEOUT_MS
    assert call.kwargs["max_tokens"] == _REDUCE_TOKENS + 512
    assert "from this meeting transcript" in call.prompt and "topic chapters" in call.prompt
    assert ready["decisions"] == [f"D{i}" for i in range(12)]
    assert ready["action_items"] == [f"A{i}" for i in range(15)]
    assert [chapter["title"] for chapter in ready["chapters"]] == ["Opening", "Closing"]
    assert ready["chapters"][0]["startText"] == "Line 0 of the meeting."
    assert ready["partial"] is False
    assert not eng._meeting_notes_running


async def test_meeting_notes_malformed_single_pass_falls_back_to_sections(engine):
    """Malformed JSON from the one long call (LFM3 does this) costs one call;
    the chunked path still delivers complete notes."""
    eng, sock = engine

    def answer(call):
        if call.n == 1:
            return SimpleNamespace(applied=True, text='{"summary": "cut", "decisions": [')
        if call.reducing:
            return notes_reply("Merged.", ["Ship"], ["Run QA", "Deploy"])
        return notes_reply(f"Section {call.n}.", [], [f"Item {call.n}"])

    eng.cleanup = model = NotesModel(answer)
    ready = await notes_ready(await open_client(sock), _sections("AB"))

    assert [call.kwargs["max_tokens"] for call in model.calls] == [
        _REDUCE_TOKENS, _MAP_TOKENS, _MAP_TOKENS, _REDUCE_TOKENS]
    assert ready["summary"] == "Merged."
    assert ready["partial"] is False


@pytest.mark.parametrize("reason,calls", [
    pytest.param(None, 0, id="no-cleanup-model"),
    pytest.param("timeout_hard", 5, id="every-attempt-times-out"),
    # A lost model fails every section the same way: no chunked retry.
    pytest.param("llm_not_loaded", 1, id="lost-model-never-maps-sections"),
])
async def test_meeting_notes_without_a_usable_answer_fail_and_never_report_ready(
    engine, reason, calls
):
    eng, sock = engine
    eng.cleanup = model = NotesModel(lambda _call: notes_failure(reason)) if reason else None

    events = await request_notes(await open_client(sock), _sections("AB"))

    assert _kinds(events) == ["meeting_notes_accepted", "meeting_notes_failed"]
    assert events[-1]["code"] == "generation_failed"
    assert (reason or "model") in events[-1]["error"].lower()
    assert len(model.calls if model else ()) == calls
    assert not eng._meeting_notes_running


async def test_meeting_notes_past_the_single_pass_budget_map_sections(engine, monkeypatch):
    """Above the byte budget, and on a model whose context cannot hold the
    whole meeting, the first call is already a bounded section."""
    eng, sock = engine
    eng.cleanup = model = NotesModel(
        lambda call: notes_reply("Merged." if call.reducing else "Section."))
    client = await open_client(sock)
    for max_bytes, context_tokens in (
        (5_000, 32_768),
        # A small-context model shrinks the budget below the byte ceiling.
        (56_000, 4_096),
    ):
        monkeypatch.setattr(server_mod, "MEETING_NOTES_SINGLE_PASS_MAX_BYTES", max_bytes)
        model.max_context_tokens = context_tokens
        model.calls.clear()
        await notes_ready(client, _sections("AB"))
        assert len(model.calls[0].raw) <= server_mod.MEETING_NOTES_CHUNK_CHARS


async def test_meeting_notes_note_a_silent_remote_track(engine):
    """Notes from one side of a call say so, after the model wrote them."""
    eng, sock = engine
    eng.cleanup = NotesModel(lambda _call: notes_reply("I walked through the roadmap."))
    client = await open_client(sock)
    for flag, expected in ((True, True), (False, False), ("yes", False)):
        ready = await notes_ready(client, "[00:00] Me: I walked through the roadmap.",
                                  remote_audio_silent=flag)
        assert ready["summary"].startswith("I walked through the roadmap.")
        assert ready["summary"].endswith(REMOTE_AUDIO_SILENT_NOTE) is expected


@pytest.mark.parametrize("prompt,opening", [
    pytest.param(None, "Create faithful meeting notes", id="default-when-absent"),
    pytest.param("Write terse, bullet-first notes aimed at a founder.",
                 "Write terse, bullet-first notes", id="custom-leads"),
    # A completed meeting must never fail over prompt length: Swift bounds by
    # unicode scalars, and any skew (emoji, combining marks) is truncated here.
    pytest.param("x" * 9_000, "x" * 8_000 + " Keep the summary to 3-6", id="oversized-truncated"),
])
async def test_meeting_notes_prompt_keeps_schema_clause(engine, prompt, opening):
    """Guidance leads the prompt; the non-editable JSON schema clause rides
    along so parsing cannot be broken from Settings."""
    eng, sock = engine
    eng.cleanup = model = NotesModel(lambda _call: notes_reply("Styled notes"))

    ready = await notes_ready(
        await open_client(sock), "[00:00] Me: Keep the roadmap focused on retention.",
        **({} if prompt is None else {"prompt": prompt}))

    assert ready["summary"] == "Styled notes"
    assert model.calls[0].prompt.startswith(opening)
    assert "Return JSON only with exact keys summary" in model.calls[0].prompt


@pytest.mark.parametrize("transcript,fields,error", [
    ("   ", {}, "transcript"),
    ("[00:00] Me: hi.", {"prompt": 42}, "prompt must be a string"),
])
async def test_meeting_notes_invalid_arguments_name_the_job(engine, transcript, fields, error):
    eng, sock = engine
    (failed,) = await request_notes(await open_client(sock), transcript, **fields)
    assert failed["event"] == "meeting_notes_failed"
    assert (failed["id"], failed["meeting_id"]) == ("notes", "m")
    assert failed["code"] == "invalid_arguments"
    assert error in failed["error"]
    assert not eng._meeting_notes_running


# ---- notes: section map/reduce ----


_WHOLE_SECTION = server_mod.MEETING_NOTES_RETRY_CHUNK_CHARS  # a split half is not longer


@pytest.mark.parametrize("letters,failure,calls,reduced,partial", [
    # A section that times out says nothing about the next one. B-D each get
    # a split retry; E, past the streak, gets one attempt; F is still read.
    pytest.param("ABCDEF", lambda raw, _seen: "timeout_hard" if raw[0] in "BCDE" else None,
                 "ABBCCDDEFr", "AF", True, id="streak-caps-cost-not-coverage"),
    # A section answered with unusable content costs no timeout: B-D get no
    # split retry and build no streak, so E's one timeout still gets its split.
    pytest.param("ABCDEF", lambda raw, seen: (
        "empty_output" if raw[0] in "BCD"
        else "timeout_hard" if raw[0] == "E" and "E" not in seen else None),
                 "ABCDEEEFr", "AEF", True, id="content-failures-keep-the-split-retry"),
    # A first attempt that timed out was paid for even when its split
    # recovers: A-C count, so D gets one attempt. Resetting there gave every
    # section of a slow meeting a timeout plus a split.
    pytest.param("ABCD", lambda raw, _seen: "timeout_hard" if len(raw) > _WHOLE_SECTION else None,
                 "AAABBBCCCDr", "ABC", True, id="recovered-timeouts-still-count"),
    # A detailed custom prompt can push every full section past the map token
    # cap while its halves fit. That costs no timeout either (0.24.2): every
    # section keeps its split retry and the notes are not partial.
    pytest.param("ABCDE", lambda raw, _seen: "length" if len(raw) > _WHOLE_SECTION else None,
                 "AAABBBCCCDDDEEEr", "ABCDE", False, id="output-limit-keeps-every-split-retry"),
])
async def test_meeting_notes_section_failures_follow_the_streak_rule(
    engine, chunked_notes, letters, failure, calls, reduced, partial
):
    """One failed section keeps every other section's notes and makes them
    partial. Only timeouts build the streak; past
    MEETING_NOTES_MAX_CONSECUTIVE_FAILURES a section gets no split retry."""
    assert server_mod.MEETING_NOTES_MAX_CONSECUTIVE_FAILURES == 3
    eng, sock = engine
    seen: list[str] = []

    def answer(call):
        if call.reducing:
            seen.append("r")
            return notes_reply("Reduced.")
        reason = failure(call.raw, seen)
        seen.append(call.raw[0])
        return notes_failure(reason) if reason else _section_reply(call)

    eng.cleanup = model = NotesModel(answer)
    ready = await notes_ready(await open_client(sock), _sections(letters))

    assert "".join(seen) == calls
    reduce_input = json.loads(model.calls[-1].raw)["summary"]
    assert {letter for letter in letters if f"Section {letter}." in reduce_input} == set(reduced)
    assert ready["summary"] == "Reduced."
    assert ready["partial"] is partial
    assert not eng._meeting_notes_running


@pytest.mark.parametrize("size,outcomes,sizes,summary,partial", [
    pytest.param(3_999, "FOOR", [3_999, 2_000, 1_999], "Reduced.", False,
                 id="both-halves-recover"),
    # A piece that fails after another succeeded must not throw that one away.
    pytest.param(3_999, "FOF", [3_999, 2_000, 1_999], "Section x.", True,
                 id="later-half-fails-keeps-the-first"),
    pytest.param(1_500, "FO", [1_500, 1_500], "Section x.", False,
                 id="short-tail-retried-once-whole"),
])
async def test_meeting_notes_retry_a_failed_section_as_smaller_pieces(
    engine, chunked_notes, size, outcomes, sizes, summary, partial
):
    """`outcomes` scripts the calls in order: F times out, O answers, R is
    the reduce over more than one recovered piece."""
    eng, sock = engine

    def answer(call):
        if outcomes[call.n - 1] == "F":
            return notes_failure("timeout_hard")
        return notes_reply("Reduced.") if call.reducing else _section_reply(call)

    eng.cleanup = model = NotesModel(answer)
    events = await request_notes(await open_client(sock), "x" * size)

    assert [call.kwargs["max_tokens"] for call in model.calls] == [
        _REDUCE_TOKENS if outcome == "R" else _MAP_TOKENS for outcome in outcomes]
    assert [len(call.raw) for call in model.calls if not call.reducing] == sizes
    assert ("meeting_notes_progress" in _kinds(events)) is not partial
    assert events[-1]["event"] == "meeting_notes_ready"
    assert events[-1]["summary"] == summary
    assert events[-1]["partial"] is partial


@pytest.mark.parametrize("reason,restarts", [
    # The worker died and is recovering: restart the engine and let the app
    # requeue the whole notes job, as with no sections done.
    ("llm_recovering", True),
    # Not loaded and not recovering: a restart cannot bring it back either.
    # Fail the job for Retry Notes.
    ("llm_not_loaded", False),
])
async def test_meeting_notes_never_ship_the_sections_before_a_lost_model(
    engine, chunked_notes, reason, restarts
):
    """A model that goes away mid-meeting fails every later section too, so
    the sections before it are a fragment, not the meeting's notes."""
    eng, _sock = engine

    def answer(call):
        if call.raw.startswith("A"):
            return _section_reply(call)
        model.recovering = restarts
        return notes_failure(reason)

    eng.cleanup = model = NotesModel(answer)
    sent = await _run_notes(eng, _sections("ABC"))

    assert [call.raw[:1] for call in model.calls] == ["A", "B"]
    assert eng.shutdown.is_set() is restarts
    assert "meeting_notes_ready" not in _kinds(sent)
    failures = _named(sent, "meeting_notes_failed")
    assert len(failures) == (not restarts)
    for failed in failures:
        assert failed["code"] == "generation_failed"
        assert reason in failed["error"]
    assert not eng._meeting_notes_running


@pytest.mark.parametrize("flag", ["unhealthy", "recovering"])
async def test_meeting_notes_dead_worker_restarts_without_failure_event(
    engine, monkeypatch, flag
):
    """A `meeting_notes_failed` here would lose the automatic resume the
    restart exists to provide."""
    eng, _sock = engine
    monkeypatch.setattr(server_mod, "MEETING_NOTES_MODEL_READY_WAIT_S", 0.0)

    def answer(_call):
        model.loaded = False
        setattr(model, flag, True)
        return notes_failure("timeout_hard")

    eng.cleanup = model = NotesModel(answer)
    sent = await _run_notes(eng, "x" * 3_999)

    assert len(model.calls) == 1
    assert eng.shutdown.is_set()
    assert "meeting_notes_failed" not in _kinds(sent)
    assert not eng._meeting_notes_running


async def test_meeting_notes_multi_chunk_reduce_failure_keeps_valid_map_notes(
    engine, chunked_notes
):
    eng, sock = engine

    def answer(call):
        if call.n == 1:
            return notes_reply("First section.", ["Ship Friday"],
                               ["Run QA", "A2", "A3", "A4", "A5"])
        if call.n == 2:
            return notes_reply("Second section.", ["ship friday"],
                               ["Deploy", "A7", "A8", "A9", "A10"])
        return notes_failure("timeout_hard")

    eng.cleanup = model = NotesModel(answer)
    ready = await notes_ready(await open_client(sock), "x" * 4_001)

    first, second, reduce = model.calls
    assert max(len(first.raw), len(second.raw)) <= 4_000
    assert [call.kwargs["max_tokens"] for call in model.calls] == [
        _MAP_TOKENS, _MAP_TOKENS, _REDUCE_TOKENS]
    reduce_input = json.loads(reduce.raw)
    assert set(reduce_input) == {"summary", "decisions", "action_items"}
    # Nothing is cut before the reducer reads it: the old merge kept the
    # first 8 in section order and lost the meeting's end.
    assert len(reduce_input["action_items"]) == 10
    assert ready["summary"] == "First section. Second section."
    assert ready["decisions"] == ["Ship Friday"]
    assert ready["action_items"] == [
        "Run QA", "A2", "A3", "A4", "A5", "Deploy", "A7", "A8", "A9", "A10"]


_FIFTEEN = "ABCDEFGHIJKLMNO"
_FIFTEEN_ACTIONS = [f"{letter}{n} action" for letter in _FIFTEEN for n in range(4)]


@pytest.mark.parametrize("reducer,final_input", [
    # Regression (60-min stress test): 15 sections each found distinct
    # actions; the old merge kept the first 8 in section order, so 14/15 found
    # actions became 1/15 delivered. This faithful reducer keeps the last 20
    # it reads, so an early cut that lost the closing items fails the test.
    pytest.param(lambda items: items[-20:], 40, id="closing-items-survive"),
    # Regression (60-min Qwen3.5-4B run): asked for at most 20, the reducer
    # returned all 40 it read. The parser cut each reply to its first 20, so
    # the closing actions vanished between levels; then two full-length
    # replies could not share a call and were just concatenated.
    pytest.param(lambda items: items, 60, id="reducer-that-keeps-everything"),
    # A failed reducer keeps its group's merge: every item already passed
    # the strict schema.
    pytest.param(None, 60, id="every-reducer-fails"),
])
async def test_meeting_notes_long_map_reduce_loses_no_section_item(
    engine, chunked_notes, reducer, final_input
):
    """Every section's items reach a reducer; past one reducer's ceiling of
    40 the groups are reduced again, and the last call has the final say."""
    eng, sock = engine

    def answer(call):
        if call.reducing:
            if reducer is None:
                return notes_failure("timeout")
            merged = json.loads(call.raw)
            return notes_reply("Reduced.", reducer(merged["decisions"]),
                               reducer(merged["action_items"]))
        section, key = _section_letter(call.raw), call.raw[2:call.raw.index("]")]
        return notes_reply(
            f"Section {section}.", [f"Decide {section}"],
            [f"{section}{n} action" for n in range(4)],
            chapters=[{"title": section, "start_key": key, "end_key": key}])

    eng.cleanup = model = NotesModel(answer)
    ready = await notes_ready(await open_client(sock), "unused",
                              passages=_section_passages(_FIFTEEN))

    # 60 actions: two first-level groups of <= 40, then one final reduce.
    reducer_inputs = [json.loads(call.raw) for call in model.calls if call.reducing]
    assert [len(item["action_items"]) for item in reducer_inputs] == [40, 20, final_input]
    assert (reducer_inputs[0]["action_items"] + reducer_inputs[1]["action_items"]
            == _FIFTEEN_ACTIONS)
    assert reducer_inputs[-1]["action_items"] == _FIFTEEN_ACTIONS[-final_input:]
    assert not any("chapters" in item for item in reducer_inputs)
    assert ready["action_items"] == (
        _FIFTEEN_ACTIONS if final_input == 60 else _FIFTEEN_ACTIONS[-20:])
    assert "Decide O" in ready["decisions"]
    # Every section's chapter survives: they never pass through a reducer.
    assert [chapter["title"] for chapter in ready["chapters"]] == list(_FIFTEEN)
    assert ready["partial"] is False


# ---- notes: cancel, preemption, shutdown ----


async def test_meeting_notes_cancel_during_recovery_wait_does_not_restart(engine):
    eng, sock = engine
    retry_wait_started = asyncio.Event()

    class RecoveringModel(NotesModel):
        down = recovering = False

        @property
        def loaded(self):
            if self.down:
                retry_wait_started.set()
            return not self.down

    def answer(_call):
        model.down = model.recovering = True
        return notes_failure("timeout_hard")

    eng.cleanup = model = RecoveringModel(answer)
    client = await open_client(sock)
    await client.send_json({"cmd": "meeting_notes", "id": "cancel-recovery",
                            "meeting_id": "m", "transcript": "x" * 3_999})
    await client.recv_event("meeting_notes_accepted")
    await asyncio.wait_for(retry_wait_started.wait(), timeout=2)
    await client.send_json({"cmd": "meeting_notes_cancel", "id": "cancel-recovery"})
    failed = await client.recv_event("meeting_notes_failed")

    assert failed["code"] == "cancelled"
    assert len(model.calls) == 1
    assert not eng.shutdown.is_set()
    assert not eng._meeting_notes_running


async def test_meeting_notes_cancel_during_reduce_never_emits_ready(engine, chunked_notes):
    eng, sock = engine
    reduce_started = asyncio.Event()

    async def answer(call):
        if call.n <= 2:
            return notes_reply(f"Section {call.n}.")
        reduce_started.set()
        while not call.kwargs["cancel_event"].is_set():
            await asyncio.sleep(0.01)
        return notes_failure("cancelled")

    eng.cleanup = model = NotesModel(answer)
    client = await open_client(sock)
    await client.send_json({"cmd": "meeting_notes", "id": "cancel-reduce",
                            "meeting_id": "m", "transcript": "x" * 4_001})
    await client.recv_event("meeting_notes_accepted")
    await asyncio.wait_for(reduce_started.wait(), timeout=2)
    await client.send_json({"cmd": "meeting_notes_cancel", "id": "cancel-reduce"})
    events = await events_until(client, "meeting_notes_ready", "meeting_notes_failed")

    assert (events[-1]["event"], events[-1]["code"]) == ("meeting_notes_failed", "cancelled")
    assert len(model.calls) == 3
    assert not eng._meeting_notes_running


async def test_live_dictation_preempts_and_then_resumes_meeting_notes(engine, monkeypatch):
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "foreground dictation")
    eng, sock = engine
    generation_started = asyncio.Event()

    async def answer(call):
        if call.n == 1:
            generation_started.set()
            while not call.kwargs["cancel_event"].is_set():
                await asyncio.sleep(0.01)
            return CleanupResult(call.raw, False, 0, "cancelled")
        if call.raw == "foreground dictation":
            return CleanupResult(call.raw, True, 1)
        return CleanupResult(
            '{"summary":"Resumed notes","decisions":[],"action_items":[]}', True, 1)

    eng.cleanup = model = NotesModel(answer)
    client = await open_client(sock)
    await client.send_json({
        "cmd": "meeting_notes", "id": "preempt", "meeting_id": "m3",
        "transcript": "[00:00] Me: background notes should yield.",
    })
    await client.recv_event("meeting_notes_accepted")
    await asyncio.wait_for(generation_started.wait(), timeout=2)

    await client.send_json({"cmd": "start", "session": "live", "context": {}})
    await client.send_audio(AUDIO)
    await client.send_json({"cmd": "stop", "session": "live"})
    final = await client.recv_event("final", timeout=10)
    assert final["session"] == "live"

    ready = await client.recv_event("meeting_notes_ready", timeout=10)
    assert ready["summary"] == "Resumed notes"
    assert len(model.calls) >= 3


def test_meeting_note_helpers_bound_and_validate_generation():
    chunks = chunk_transcript("first\n" + "x" * 25_000, max_chars=12_000)
    assert len(chunks) == 4
    assert all(len(chunk) <= 12_000 for chunk in chunks)
    parsed = parse_notes_json(
        '```json\n{"summary":"S","decisions":["D"],"action_items":["A"]}\n```'
    )
    assert parsed == {"summary": "S", "decisions": ["D"], "action_items": ["A"]}
    assert parse_notes_json("not json") is None
    assert parse_notes_json(
        '{"summary":42,"decisions":"D","action_items":[],"extra":"x"}'
    ) is None
    merged = merge_notes([
        {"summary": "One", "decisions": ["Ship"], "action_items": ["Test"]},
        {"summary": "Two", "decisions": ["ship"], "action_items": ["Test", "Deploy"]},
    ])
    assert merged["summary"] == "One Two"
    assert merged["decisions"] == ["Ship"]
    assert merged["action_items"] == ["Test", "Deploy"]
    sections = [{"summary": f"S{i}", "decisions": [f"D{i}"],
                 "action_items": [f"A{i}-{n}" for n in range(4)]} for i in range(15)]
    merged = merge_notes(sections)
    assert len(merged["action_items"]) == 60 and merged["action_items"][-1] == "A14-3"
    groups = group_notes_for_reduce(sections)
    assert [len(group) for group in groups] == [10, 5]
    assert [part for group in groups for part in group] == sections
    assert all(len(merge_notes(group)["action_items"]) <= MAX_MERGED_NOTE_ITEMS
               for group in groups)
    long_summaries = [{"summary": "s" * 3_000, "decisions": [], "action_items": []}] * 3
    assert [len(group) for group in group_notes_for_reduce(long_summaries)] == [2, 1]
    # A response that keeps more items than the prompts' 20 is believed, never
    # cut by position: the cut would land on the meeting's closing items.
    assert MAX_NOTE_ITEMS == 20
    parsed = parse_notes_json(json.dumps({
        "summary": "S", "decisions": [f"D{i}" for i in range(30)],
        "action_items": [f"A{i}" for i in range(90)]}))
    assert parsed is not None and parsed["decisions"][-1] == "D29"
    assert parsed["action_items"][-1] == "A89"


async def test_engine_shutdown_emits_terminal_meeting_failures(engine, tmp_path, monkeypatch):
    eng, sock = engine
    clip = _write_caf("shutdown.wav")
    client = await open_client(sock)
    cancel_observed = threading.Event()

    def cancelled_convert(_src, _duration, *, cancel):
        if cancel():
            cancel_observed.set()
            raise media.TransientMediaError("meeting audio cancelled")
        return _fixture_track(np.tile(AUDIO, 3), tmp_path)

    monkeypatch.setattr(media, "_convert_meeting", cancelled_convert)
    eng._send = AsyncMock()
    eng.shutdown.set()
    eng._transcribing = True
    eng._meeting_transcribe_job_id = "shutdown-track"
    await eng._run_meeting_transcribe(_track_job("shutdown-track", clip, meeting="m-shutdown"))
    eng._meeting_notes_running = True
    eng._meeting_notes_job_id = "shutdown-notes"
    await eng._run_meeting_notes({
        "id": "shutdown-notes", "meeting_id": "m-shutdown",
        "transcript": "[00:00] Me: shutdown test",
    })

    assert [call.args[0] for call in eng._send.await_args_list] == [
        {
            "event": "meeting_transcribe_failed", "id": "shutdown-track",
            "meeting_id": "m-shutdown", "speaker": "me",
            "code": "engine_shutdown", "error": "engine shutting down",
        },
        {
            "event": "meeting_notes_failed", "id": "shutdown-notes",
            "meeting_id": "m-shutdown", "code": "engine_shutdown",
            "error": "engine shutting down",
        },
    ]
    assert not eng._transcribing
    assert not eng._meeting_notes_running
    assert cancel_observed.is_set()
    # Left open, the client holds the already-stopping server for the engine
    # fixture's whole five-second teardown budget.
    client.close()


async def test_cancelled_client_handler_releases_the_connection(engine):
    """Process exit cancels a handler that is still reading (the shutdown
    test above used to reach this only by stalling its teardown); its cleanup
    must still drop the dead client."""
    eng, sock = engine
    client = await open_client(sock)
    assert eng.writer is not None
    handler = next(task for task in asyncio.all_tasks()
                   if task.get_coro().__qualname__.endswith("Engine._on_client"))
    handler.cancel()
    await asyncio.gather(handler, return_exceptions=True)
    assert eng.writer is None
    client.close()


# ---- transcription: job release, stop races, retries ----


async def test_terminal_releases_job(engine, monkeypatch):
    """The next meeting can start at the terminal event without busy or eviction."""
    eng, _sock = engine
    clip = _write_caf("release-before-event.caf")
    ended = Mock(wraps=eng._end_batch_job)
    release = Mock(wraps=eng._release_stt_memory)
    monkeypatch.setattr(eng, "_end_batch_job", ended)
    monkeypatch.setattr(eng, "_release_stt_memory", release)
    eng._transcribing = True
    eng._meeting_transcribe_job_id = "first"

    async def send(payload):
        if payload["event"] != "meeting_transcribed":
            return
        assert not eng._transcribing
        assert eng._meeting_transcribe_job_id is None
        assert not eng._meeting_transcribe_cancel
        ended.assert_called_once_with(lower_priority=False)
        eng._transcribing = True

    monkeypatch.setattr(eng, "_send", send)
    await eng._run_meeting_transcribe(_track_job("first", clip))
    release.assert_not_called()
    eng._transcribing = False


async def test_wedged_close_frees_job(engine, monkeypatch, tmp_path):
    """A blocked reader close cannot keep the next track busy."""
    eng, _sock = engine
    track = _steady_track(tmp_path)
    _loads(monkeypatch, track)
    delivered = asyncio.Event()
    release = threading.Event()
    real_close = track.close

    def close():
        release.wait(3)
        real_close()

    async def send(payload):
        if payload["event"] == "meeting_transcribed":
            assert not eng._transcribing
            assert eng._meeting_transcribe_job_id is None
            delivered.set()

    monkeypatch.setattr(track, "close", close)
    monkeypatch.setattr(eng, "_send", send)
    eng._transcribing = True
    eng._meeting_transcribe_job_id = "wedged"
    task = asyncio.create_task(
        eng._run_meeting_transcribe(_track_job("wedged", "/synthetic/track.caf")))
    try:
        await asyncio.wait_for(delivered.wait(), 1)
    finally:
        release.set()
        await task


@pytest.mark.parametrize("stop,code", [
    ("cancel", "cancelled"), ("shutdown", "engine_shutdown"),
])
async def test_stop_wins_load_race(engine, monkeypatch, stop, code):
    """A decoder verdict returned after stop cannot skip the source."""
    eng, _sock = engine

    def reject(*_args, **_kwargs):
        if stop == "shutdown":
            eng.shutdown.set()
        else:
            eng._meeting_transcribe_cancel = True
        raise ValueError("input rejected")

    monkeypatch.setattr(server_mod, "load_meeting_media", reject)
    events = await _run_track(eng, "race", path="/synthetic/bad.caf")
    assert events[-1]["code"] == code


@pytest.mark.parametrize("stop_at", ["models", "diarize"])
async def test_shutdown_stops_diarize(engine, tmp_path, monkeypatch, stop_at):
    """A shutdown during model work or diarization ends the job."""
    eng, _sock = engine
    _loads(monkeypatch, _steady_track(tmp_path))
    monkeypatch.setattr(diarization, "available", lambda: True)
    monkeypatch.setattr(server_mod, "speech_window_fraction", lambda _a: 0.3)
    monkeypatch.setattr(diarization, "ensure_models",
                        eng.shutdown.set if stop_at == "models" else lambda: None)
    calls = []

    def diarize(_audio):
        calls.append(True)
        if stop_at == "models":
            pytest.fail("diarization ran after shutdown")
        eng.shutdown.set()
        return []

    monkeypatch.setattr(diarization, "diarize", diarize)
    events = await _run_track(eng, "stop", speaker="them")
    assert events[-1]["code"] == "engine_shutdown"
    assert len(calls) == (stop_at == "diarize")
    assert not eng._meeting_plan_path("stop", "them").exists()


async def test_diarization_read_retries(engine, tmp_path, monkeypatch):
    """A read fault never pins a plan without diarization."""
    eng, _sock = engine
    track = _steady_track(tmp_path)
    monkeypatch.setattr(track, "peak", lambda *, cancel: 0.2)

    def fail_read(_start, _end, *, cancel):
        raise media.TransientMediaError("read fault")

    monkeypatch.setattr(track, "read", fail_read)
    _loads(monkeypatch, track)
    monkeypatch.setattr(diarization, "available", lambda: True)
    events = await _run_track(eng, "read", speaker="them")
    assert events[-1]["code"] == server_mod.MEETING_AUDIO_LOAD_FAILED
    assert not eng._meeting_plan_path("read", "them").exists()


async def test_shutdown_mid_slice_read(engine, tmp_path, monkeypatch):
    """A server read stopped by shutdown ends as engine_shutdown."""
    eng, _sock = engine
    track = _steady_track(tmp_path)
    original = track.read
    reads = 0

    def read(start, end, *, cancel):
        nonlocal reads
        reads += 1
        if reads > 1:
            eng.shutdown.set()
            raise media.TransientMediaError("read stopped")
        return original(start, end, cancel=cancel)

    monkeypatch.setattr(track, "read", read)
    _loads(monkeypatch, track)
    events = await _run_track(eng, "slice")
    assert reads > 1
    assert events[-1]["code"] == "engine_shutdown"


async def test_skip_then_manual_retry(engine, monkeypatch):
    """A permanent skip consumes its strike so Retry starts fresh."""
    eng, sock = engine
    clip = _write_caf("manual-retry.caf")
    monkeypatch.setattr(media, "_convert_meeting", lambda *_a, **_k: (_ for _ in ()).throw(
        media._CoreAudioFailure("afconvert", 1, "Error: Couldn't open input file ('typ?')")))
    client = await open_client(sock)
    failure_path = eng._meeting_plan_path("manual-retry", "me").with_suffix(
        media.MEETING_FAILURE_SUFFIX)

    for attempt, code in enumerate((server_mod.MEETING_AUDIO_LOAD_FAILED,
                                    server_mod.MEETING_UNSUPPORTED_AUDIO,
                                    server_mod.MEETING_AUDIO_LOAD_FAILED)):
        events = await _transcribe(client, f"retry-{attempt}", clip, meeting="manual-retry")
        assert _kinds(events) == _TRACK_FAILED
        assert events[-1]["code"] == code
        assert failure_path.exists() is (attempt != 1)
    client.close()


@pytest.mark.skipif(shutil.which("afconvert") is None or shutil.which("afinfo") is None,
                    reason="Core Audio tools missing")
@pytest.mark.parametrize("empty,codes", [
    (False, (server_mod.MEETING_AUDIO_LOAD_FAILED, server_mod.MEETING_UNSUPPORTED_AUDIO)),
    (True, (server_mod.MEETING_TRACK_TOO_SHORT,)),
], ids=["truncated-m4a-two-strikes", "zero-frame-m4a"])
async def test_corrupt_them_keeps_notes(engine, monkeypatch, empty, codes):
    """A bad legacy track is skipped while the good mic track makes notes."""
    eng, sock = engine
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "The release is approved")
    me = _write_caf("me-for-notes.caf")
    them = me.parent / "them.m4a"
    source = me
    if empty:
        source = me.parent / "zero.wav"
        sf.write(str(source), np.empty(0, dtype=np.float32), 48_000)
    subprocess.run(["afconvert", "-f", "m4af", "-d", "aac", str(source), str(them)],
                   check=True, capture_output=True, timeout=30)
    if not empty:
        raw = them.read_bytes()
        them.write_bytes(raw[:raw.index(b"moov") - 4])
    originals = [(path.read_bytes(), path.stat().st_mtime_ns) for path in (them, me)]
    eng.cleanup = NotesModel(
        lambda _call: notes_reply("The release is approved.", ["Release approved"]))
    failure_path = eng._meeting_plan_path("two-track", "them").with_suffix(
        media.MEETING_FAILURE_SUFFIX)
    client = await open_client(sock)

    for attempt, code in enumerate(codes):
        events = await _transcribe(client, f"them-{attempt}", them,
                                   meeting="two-track", speaker="them")
        assert _kinds(events) == _TRACK_FAILED
        assert events[-1]["code"] == code
        if empty:
            assert not failure_path.exists()

    events = await _transcribe(client, "me", me, meeting="two-track")
    assert _kinds(events) == _TRACK_DONE
    assert events[2]["text"] == "The release is approved"

    ready = await notes_ready(client, f"[00:00] Me: {events[2]['text']}")
    assert ready["summary"] == "The release is approved."
    assert [(path.read_bytes(), path.stat().st_mtime_ns) for path in (them, me)] == originals
    client.close()


@pytest.mark.skipif(shutil.which("afconvert") is None, reason="afconvert missing")
async def test_restart_sweeps_converter(home, fake_stt, tmp_path,
                                        meeting_temp_root, monkeypatch):
    """SIGKILL during the real converter leaves a sweepable partial file."""
    clip = _write_caf("restart-conversion.caf")
    marker = tmp_path / "converter-started"
    child = r"""
import asyncio
import os
from pathlib import Path
import subprocess
import time
from types import SimpleNamespace
from velora_engine import media
from velora_engine.config import Config
from velora_engine.server import Engine

media._meeting_temp_root = lambda: Path(os.environ["TEST_TEMP_ROOT"])
media.shutil.disk_usage = lambda _path: SimpleNamespace(free=10**12)
marker = Path(os.environ["TEST_MARKER"])
class Process:
    returncode = None
    def __init__(self, args, **_kwargs):
        self.args = args
        output = Path(args[-1])
        output.write_bytes(b"partial converter output")
        marker.write_text(str(output))
    def communicate(self, timeout=None):
        time.sleep(0.02)
        raise subprocess.TimeoutExpired(self.args, timeout)
    def kill(self):
        pass
original_popen = subprocess.Popen
def popen(args, **kwargs):
    if args[0] == "afconvert":
        return Process(args, **kwargs)
    return original_popen(args, **kwargs)
media.subprocess.Popen = popen
async def send(_payload):
    pass
async def run():
    eng = Engine(Config())
    eng._send = send
    await eng._run_meeting_transcribe({
        "path": os.environ["TEST_CLIP"], "id": "restart",
        "meeting_id": "restart", "speaker": "me", "start_chunk": 0,
    })
asyncio.run(run())
"""
    env = {**os.environ, "TEST_TEMP_ROOT": str(meeting_temp_root),
           "TEST_MARKER": str(marker), "TEST_CLIP": str(clip),
           "VELORA_FAKE_STT": "1"}
    process = subprocess.Popen([sys.executable, "-c", child], env=env)
    try:
        async with asyncio.timeout(20):
            while not marker.exists():
                await asyncio.sleep(0.01)
        orphan = Path(marker.read_text())
        assert orphan.exists()
    finally:
        process.kill()
        await asyncio.to_thread(process.wait, 5)

    restarted = Engine(Config(), hard_exit=Mock())
    restarted._send = AsyncMock()
    monkeypatch.setattr(media, "_convert_meeting", _REAL_CONVERT_MEETING)
    msg = {"path": str(clip), "id": "retry", "meeting_id": "restart",
           "speaker": "me", "start_chunk": 0}

    async def serve(_socket_path):
        assert not orphan.exists()
        await restarted._run_meeting_transcribe(msg)

    monkeypatch.setattr(restarted, "serve", serve)
    monkeypatch.setattr(server_mod, "Engine", lambda _config, parent_pid: restarted)
    monkeypatch.setattr(asyncio.get_running_loop(), "add_signal_handler",
                        lambda *_args: None)
    await server_mod._amain(SimpleNamespace(socket=None, parent_pid=None))
    events = [call.args[0]["event"] for call in restarted._send.await_args_list]
    assert events[-1] == "meeting_transcribed"
    assert list((meeting_temp_root / media._MEETING_TEMP_DIR).iterdir()) == []
    assert list((home / "cache" / "meeting-plans").glob("*.failure*")) == []
