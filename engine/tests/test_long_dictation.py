"""Long dictation keeps one complete result with bounded work."""

# ruff: noqa: F811 — imported pytest fixture shares its argument name

import asyncio
import contextlib
import os
import re
import shutil
import sys
import tempfile
import threading
import time
from pathlib import Path
from unittest.mock import AsyncMock

import numpy as np
import pytest

from test_server import AUDIO, connect, engine  # noqa: F401 — isolated fake-STT fixture
from test_server_streaming import SEG1, SEG2
from velora_engine.cleanup import CleanupResult, TIMEOUT_CEILING_MS, adaptive_timeout_ms
from velora_engine.server import (
    CLEANUP_PIECE_WORDS, CLEANUP_SINGLE_CALL_UNITS, PIECE_RECOVERY_WAIT_MAX_S, Engine, Session,
    _cleanup_units, _split_cleanup_pieces,
)
from velora_engine import formatting, protocol, stt
from velora_engine.cleanup_process import CleanupProcess
from test_cleanup_process import fixture_command
import velora_engine.cleanup_process as process
import velora_engine.server as server_mod


@contextlib.asynccontextmanager
async def ready_client(sock, *releases):
    """A connected client past `ready`. Leaving sets `releases`, then closes it."""
    client = await connect(sock)
    await client.recv_event("ready")
    try:
        yield client
    finally:
        for release in releases:
            release.set()
        client.close()


async def send(client, cmd, session=None, **fields):
    message = {"cmd": cmd, **fields}
    if session is not None:
        message["session"] = session
    if cmd == "start":
        message["context"] = {}
    await client.send_json(message)


async def ping(client, timeout=5.0):
    await send(client, "ping")
    return await client.recv_event("pong", timeout=timeout)


async def dictate(client, session, chunks=1):
    await send(client, "start", session)
    for _ in range(chunks):
        await client.send_audio(AUDIO)
    await send(client, "stop", session)


async def settle_start(eng):
    if eng._start_task is not None:
        await asyncio.wait_for(eng._start_task, 2)


def hold(monkeypatch, owner, name):
    """Make `owner.name` set `entered`, then block until `release` is set."""
    entered, release = threading.Event(), threading.Event()
    original = getattr(owner, name)

    def held(*args, **kwargs):
        entered.set()
        release.wait()
        return original(*args, **kwargs)

    monkeypatch.setattr(owner, name, held)
    return entered, release


async def reached(event, timeout=2):
    """Wait for a threading.Event without blocking the loop."""
    return await asyncio.wait_for(asyncio.to_thread(event.wait), timeout)


def sent(eng, **match):
    """Events the engine sent through a mocked `_send`, filtered by fields."""
    events = [call.args[0] for call in eng._send.await_args_list]
    return [event for event in events
            if all(event.get(key) == value for key, value in match.items())]


async def test_stale_cancel_keeps_live(engine, caplog):
    eng, sock = engine
    async with ready_client(sock) as client:
        await send(client, "start", "active")
        await client.send_audio(AUDIO)
        with caplog.at_level("DEBUG", logger="velora.server"):
            await send(client, "cancel", "older")
            await ping(client)
        await settle_start(eng)
        assert "ignored cancel for 'older' while 'active' is active" in caplog.text
        assert eng.session is not None and eng.session.id == "active"
        assert not eng.session.cancelled
        await send(client, "cancel", "active")
        await client.recv_event("cancelled")


async def test_stale_cancel_keeps_final(engine, monkeypatch):
    eng, sock = engine
    entered, release = hold(monkeypatch, eng.stt, "finalize")
    async with ready_client(sock, release) as client:
        await dictate(client, "finalizing")
        await reached(entered)
        await send(client, "cancel", "older")
        await ping(client)
        assert eng._finalizing_session is not None
        assert not eng._finalizing_session.cancelled
        release.set()
        assert (await client.recv_event("final"))["session"] == "finalizing"


async def test_cancel_wedge_deletes(engine, monkeypatch):
    eng, sock = engine
    eng.config.data["save_audio"] = True
    entered, release = hold(monkeypatch, eng.stt, "finalize")
    deleted = asyncio.Event()
    discard = eng.audio.discard_active

    def discard_and_signal(spool):
        discard(spool)
        deleted.set()

    monkeypatch.setattr(eng.audio, "discard_active", discard_and_signal)
    async with ready_client(sock, release) as client:
        await dictate(client, "esc-wedge")
        await reached(entered)
        spool = eng.audio.active_dir / "esc-wedge.pcm16.part"
        assert spool.exists()
        await send(client, "cancel", "esc-wedge")
        await asyncio.wait_for(deleted.wait(), 2)
        assert not spool.exists()
        assert eng._finalizing
        await send(client, "start", "after-esc")
        await ping(client)
        assert eng._start_session_id == "after-esc"
        release.set()
        assert (await client.recv_event("cancelled"))["session"] == "esc-wedge"
        client.close()
        await client.writer.wait_closed()
        async with ready_client(sock) as next_client:
            await ping(next_client)
            assert not eng.audio.pending_interrupted()


async def test_cancel_cold_load(engine, monkeypatch):
    eng, sock = engine
    entered = asyncio.Event()
    release = asyncio.Event()

    async def held_load(cancel_event=None):
        entered.set()
        if cancel_event is None:
            await release.wait()
        else:
            await asyncio.to_thread(cancel_event.wait)
        return False

    monkeypatch.setattr(eng, "_ensure_cleanup_loaded", held_load)
    async with ready_client(sock, release) as client:
        await dictate(client, "cold-load")
        await asyncio.wait_for(entered.wait(), 2)
        await send(client, "cancel", "cold-load")
        assert (await client.recv_event("cancelled", timeout=2))["session"] == "cold-load"
        await ping(client, timeout=1)


async def test_reconnect_one_final(engine, monkeypatch):
    eng, sock = engine
    eng.config.data["save_audio"] = True
    entered, release = hold(monkeypatch, eng.stt, "finalize")
    disconnected = asyncio.Event()
    cleanup = eng._client_cleanup

    async def signal_cleanup(writer):
        await cleanup(writer)
        disconnected.set()

    monkeypatch.setattr(eng, "_client_cleanup", signal_cleanup)
    async with ready_client(sock, release) as first:
        await dictate(first, "one-final")
        await reached(entered)
        first.close()
        await first.writer.wait_closed()
        await asyncio.wait_for(disconnected.wait(), 2)
        async with ready_client(sock) as second:
            if eng._interrupted_tasks:
                await asyncio.gather(*eng._interrupted_tasks)
            await ping(second)
            assert "one-final" not in eng._recoverable_sessions
            release.set()
            assert (await second.recv_event("final"))["session"] == "one-final"


async def test_sigkill_recovery_one_row(home):
    socket_dir = Path(tempfile.mkdtemp(prefix="velora-proc-"))
    socket_path = socket_dir / "e.sock"
    env = os.environ.copy()
    env["VELORA_HOME"] = str(home)
    env["VELORA_FAKE_STT"] = "1"
    script = """
import asyncio
import sys
import threading
from pathlib import Path
from velora_engine.config import Config
from velora_engine.server import Engine

async def run():
    config = Config()
    config.data["cleanup_enabled"] = False
    engine = Engine(config, parent_pid=None)
    if sys.argv[2] == "hold":
        engine.stt.finalize = lambda: threading.Event().wait()
    task = asyncio.create_task(engine.serve(Path(sys.argv[1])))
    await engine.stt_ready.wait()
    print("LISTENING", flush=True)
    await task

asyncio.run(run())
"""

    async def launch(mode):
        proc = await asyncio.create_subprocess_exec(
            sys.executable, "-c", script, str(socket_path), mode,
            env=env, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL)
        assert proc.stdout is not None
        assert await asyncio.wait_for(proc.stdout.readline(), 10) == b"LISTENING\n"
        return proc

    first = None
    second = None
    try:
        first = await launch("hold")
        async with ready_client(socket_path) as client:
            await dictate(client, "killed-final")
            assert (await client.recv_event("finalize_started"))["session"] == "killed-final"
            first.kill()
            assert await asyncio.wait_for(first.wait(), 5) == -9

        second = await launch("recover")
        async with ready_client(socket_path) as next_client:
            recovered = await next_client.recv_event("interrupted_dictation")
            assert recovered["session"] == "killed-final"
            await send(next_client, "reprocess", audio=recovered["audio"], id=81, recovery=True)
            result = await next_client.recv_event("reprocessed")
            assert result["id"] == 81
            assert result["raw"]
            await send(next_client, "ack_interrupted", "killed-final")
            assert (await next_client.recv_event("interrupted_ack"))["session"] == "killed-final"
            await send(next_client, "ping")
            assert (await next_client.recv())["event"] == "pong"
            with pytest.raises(asyncio.TimeoutError):
                await next_client.recv(timeout=0.05)
    finally:
        for proc in (first, second):
            if proc is not None and proc.returncode is None:
                proc.kill()
                await asyncio.wait_for(proc.wait(), 5)
        shutil.rmtree(socket_dir)


def test_whisper_span_bound(engine, monkeypatch):
    eng, _ = engine
    backend = stt.WhisperBackend("test-model")
    monkeypatch.setattr(backend, "_decode", lambda *args, **kwargs: "words")
    backend.start_session()
    for _ in range(20):
        backend.feed_chunk(np.zeros(stt.SAMPLE_RATE, dtype=np.float32))
    assert backend.finalize_decode_samples() == 0
    for _ in range(20):
        backend.feed_chunk(np.ones(stt.SAMPLE_RATE, dtype=np.float32) * 0.1)
        request = backend.take_preview_request()
        if request is not None:
            backend.decode_preview(request)
    assert backend.finalize_decode_samples() == 40 * stt.SAMPLE_RATE
    assert eng._stt_stall_s(backend.finalize_decode_samples()) == 160


def test_parakeet_span_bound(engine):
    eng, _ = engine
    backend = stt.ParakeetBackend("test-model")
    backend.start_session()
    for _ in range(100):
        backend.feed_chunk(np.ones(stt.SAMPLE_RATE, dtype=np.float32) * 0.1)
    assert backend.pending_decode_samples() == 100 * stt.SAMPLE_RATE
    assert eng._stt_stall_s(backend.pending_decode_samples()) == 400


def test_parakeet_continuous_cap():
    backend = stt.ParakeetBackend("test-model")
    backend._model = object()
    backend._transcribe = lambda pcm: f"segment {len(pcm)}"
    backend.start_session()
    backend._model = object()
    for _ in range(100):
        backend.feed_chunk(np.ones(stt.SAMPLE_RATE, dtype=np.float32) * 0.1)
    assert 75 * stt.SAMPLE_RATE <= backend.decoded_samples() <= 90 * stt.SAMPLE_RATE
    assert backend.pending_decode_samples() < stt.PARAKEET_SPAN_CAP_S * stt.SAMPLE_RATE
    assert len(backend._segments) == 1


async def test_max_over_hour(engine):
    eng, sock = engine
    eng.config.data["max_recording_s"] = 86_400
    async with ready_client(sock) as client:
        await send(client, "start", "day-limit")
        await client.send_audio(AUDIO)
        await ping(client)
        await settle_start(eng)
        assert eng.config.max_recording_s == 86_400
        assert eng.session is not None and eng.session.samples == len(AUDIO)
        await send(client, "cancel", "day-limit")
        await client.recv_event("cancelled")


HALF_SECOND = protocol.encode_frame(protocol.FRAME_AUDIO, np.ones(8000, dtype="<f4").tobytes())


async def test_socket_backlog_control(engine, monkeypatch):
    """With the decoder held, 610 queued frames are all admitted and control
    commands behind them still answer."""
    eng, sock = engine
    eng.config.data["save_audio"] = False
    eng.config.data["max_recording_s"] = 3600
    entered = threading.Event()
    release = threading.Event()
    feed = eng.stt.feed_chunk
    seen = [0]

    def slow_feed(chunk):
        entered.set()
        release.wait()
        seen[0] += 1
        feed(chunk)
        return None

    monkeypatch.setattr(eng.stt, "feed_chunk", slow_feed)
    async with ready_client(sock, release) as client:
        await send(client, "start", "backlog")
        client.writer.write(HALF_SECOND)
        await reached(entered)
        client.writer.write(HALF_SECOND * 609)
        client.writer.write(protocol.encode_json({"cmd": "ping"}))
        client.writer.write(protocol.encode_json({"cmd": "stop", "session": "backlog"}))
        await client.recv_event("pong", timeout=2)
        started = await client.recv_event("finalize_started", timeout=2)
        assert started["session"] == "backlog"
        assert started["stall_after_s"] >= 20
        assert eng._finalizing_session.samples == 610 * 8000
        release.set()
        assert (await client.recv_event("final", timeout=10))["session"] == "backlog"
        assert seen[0] == 610


async def test_socket_backlog_escape(engine, monkeypatch):
    eng, sock = engine
    eng.config.data["save_audio"] = False
    entered, release = hold(monkeypatch, eng.stt, "feed_chunk")
    async with ready_client(sock, release) as client:
        await send(client, "start", "escape")
        client.writer.write(HALF_SECOND)
        await reached(entered)
        client.writer.write(HALF_SECOND * 609)
        client.writer.write(protocol.encode_json({"cmd": "cancel", "session": "escape"}))
        cancelled = await client.recv_event("cancelled", timeout=2)
        assert cancelled["session"] == "escape"
        assert eng.session is None


@pytest.mark.parametrize("retain", [True, False])
async def test_freeze_restarts_recovery(engine, monkeypatch, retain):
    monkeypatch.setenv(
        "VELORA_FAKE_STT_SEGMENTS", "first words|second words|third words")
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "final tail")
    eng, sock = engine
    eng.config.data["save_audio"] = retain
    entered, release = hold(monkeypatch, eng.stt, "finalize")
    replacement = None
    replaced_task = None
    try:
        async with ready_client(sock, release) as client:
            await dictate(client, "tail-freeze", chunks=6)
            await reached(entered)
            assert eng.stt._emitted_segments == [
                "first words", "second words", "third words"]
            spool = eng.audio.active_dir / "tail-freeze.pcm16.part"
            assert spool.exists() is retain
            client.close()
            await client.writer.wait_closed()
            # A replacement engine sees the same spool state that survives a
            # supervised process exit. Its socket is independent of the wedge.
            replacement = Engine(eng.config, parent_pid=None)
            next_sock = sock.with_name("r.sock")
            listening = asyncio.Event()
            start_server = asyncio.start_unix_server

            async def signal_listening(*args, **kwargs):
                server = await start_server(*args, **kwargs)
                listening.set()
                return server

            monkeypatch.setattr(asyncio, "start_unix_server", signal_listening)
            replaced_task = asyncio.create_task(replacement.serve(next_sock))
            await asyncio.wait_for(listening.wait(), 2)
            async with ready_client(next_sock) as next_client:
                if retain:
                    recovered = await next_client.recv_event("interrupted_dictation")
                    assert recovered["session"] == "tail-freeze"
                    assert recovered["duration_s"] > 0
                    await send(next_client, "reprocess", audio=recovered["audio"],
                               id=81, recovery=True)
                    assert (await next_client.recv_event("reprocessed"))["id"] == 81
                else:
                    assert not replacement.audio.pending_interrupted()
                await dictate(next_client, "after-freeze")
                assert (await next_client.recv_event("final"))["session"] == "after-freeze"
    finally:
        if replacement is not None and replaced_task is not None:
            replacement.shutdown.set()
            await asyncio.wait_for(replaced_task, 5)


def words(count: int) -> str:
    return " ".join(f"word{index:04d}" for index in range(count))


@pytest.mark.parametrize("raw", [
    " ".join(["这是一个需要完整保留的长段落" * 20] * 30),
    " ".join(["中文" + "a" * 100] * 30),
], ids=["cjk", "mixed cjk and latin"])
def test_unspaced_scripts_split_into_bounded_pieces(raw):
    pieces = _split_cleanup_pieces(raw)
    assert _cleanup_units(raw) > CLEANUP_SINGLE_CALL_UNITS
    assert len(pieces) > 30
    assert max(map(_cleanup_units, pieces)) <= CLEANUP_PIECE_WORDS
    assert "".join(pieces).replace(" ", "") == raw.replace(" ", "")


def test_protected_token_intact():
    for token in [
        "https://example.com/" + "日本語" * 80,
        "/Users/example/" + "资料" * 80,
        "name@" + "例子" * 80 + ".com",
        "a" * 200,
    ]:
        assert _split_cleanup_pieces(token) == [token]


def opens_a_piece(text):
    return lambda pieces: any(piece.startswith(text) for piece in pieces)


def within_a_piece(text):
    return lambda pieces: any(text in piece for piece in pieces)


FULL = CLEANUP_PIECE_WORDS
# A seam falls at a sentence end and never between a retraction and the words
# it retracts: (raw, what the pieces must show).
SEAMS = {
    "sentence end": (
        words(59) + " end. " + words(100), lambda pieces: pieces[0].endswith("end.")),
    "retraction opens its piece": (
        words(FULL - 8) + ". target sentence scratch that " + words(40),
        opens_a_piece("target sentence scratch that")),
    "retracted sentence stays with its retraction": (
        words(FULL - 9) + ". Send it Friday. Scratch that, Monday. " + words(40),
        opens_a_piece("Send it Friday. Scratch that, Monday.")),
    "retraction after the first sentence": (
        words(FULL - 8) + " target phrase. Scratch that, Monday. " + words(40),
        lambda pieces: len(pieces[0].split()) > 1
        and within_a_piece("target phrase. Scratch that, Monday.")(pieces)),
    "run-on retraction": (
        words(FULL - 8) + " target phrase scratch that Monday " + words(40),
        within_a_piece("target phrase scratch that Monday")),
    "scratch all": (
        " ".join(f"old{index:04d}" for index in range(FULL - 10))
        + ". keep this sentence scratch all " + words(30),
        lambda pieces: pieces[0].startswith("old0000") and pieces[0].endswith("old0064.")
        and pieces[1].startswith("keep this sentence scratch all")),
    "second retraction": (
        "scratch that " + words(FULL - 12) + ". another sentence scratch all " + words(30),
        lambda pieces: pieces[1].startswith("another sentence scratch all")),
}


@pytest.mark.parametrize("raw, shows", SEAMS.values(), ids=SEAMS.keys())
def test_piece_seam(raw, shows):
    pieces = _split_cleanup_pieces(raw)
    assert shows(pieces), pieces
    assert max(map(_cleanup_units, pieces)) <= CLEANUP_PIECE_WORDS
    assert " ".join(pieces).split() == raw.split()


def assert_words_once(text: str, count: int) -> None:
    assert re.findall(r"word\d{4}", text) == [
        f"word{index:04d}" for index in range(count)
    ]


class BudgetCleanup:
    """A cleanup model that times out past `limit` words and otherwise answers
    `<raw>`; `reply(self, raw, prompt, result)` may replace the answer."""

    loaded = True

    def __init__(self, limit: int = CLEANUP_PIECE_WORDS, reply=None):
        self.limit = limit
        self.reply = reply
        self.calls = []

    async def cleanup(self, raw, prompt, **kwargs):
        self.calls.append((raw, prompt, kwargs))
        if len(raw.split()) > self.limit:
            result = CleanupResult(raw, False, 0, "timeout")
        else:
            result = CleanupResult(f"<{raw}>", True, 7)
        return self.reply(self, raw, prompt, result) if self.reply else result


async def cleaned(engine, cleanup, raw, mode=None, **kwargs):
    """Format `raw` with `cleanup` as the model: (text, _, _, applied, reason)."""
    eng, _ = engine
    eng.cleanup = cleanup
    return await eng._apply_formatting(raw, None, None, mode, **kwargs)


async def test_long_cleanup_pieces(engine, monkeypatch):
    cleanup = BudgetCleanup()
    postprocess = formatting.postprocess
    replace = formatting.apply_replacements
    calls = []
    replacements = []

    def once(text, gate):
        calls.append(text)
        return postprocess(text, gate)

    def replace_once(text, rules, *settled):
        replacements.append(text)
        return replace(text, rules, *settled)

    monkeypatch.setattr(formatting, "postprocess", once)
    monkeypatch.setattr(formatting, "apply_replacements", replace_once)
    text, _, _, applied, reason = await cleaned(engine, cleanup, words(650))
    assert applied
    assert reason == "chunked"
    assert len(cleanup.calls) > 1
    assert all(len(call[0].split()) <= cleanup.limit for call in cleanup.calls)
    assert_words_once(text, 650)
    assert all("Previous text" in call[1] for call in cleanup.calls[1:])
    assert len(calls) == 1
    assert len(replacements) == 1


async def test_piece_gate_preserves_fillers_for_model(engine, monkeypatch):
    cleanup = BudgetCleanup()
    scrub = formatting.scrub_fillers
    calls = []

    def count_scrub(text):
        calls.append(text)
        return scrub(text)

    monkeypatch.setattr(formatting, "scrub_fillers", count_scrub)
    await cleaned(engine, cleanup, "UM, " + words(250))
    assert calls == []  # no linguistic pre-pass before the model
    assert cleanup.calls[0][0].startswith("UM, ")


@pytest.mark.parametrize("count, limit", [(30, CLEANUP_PIECE_WORDS), (120, 130)],
                         ids=["short", "over a piece, under the single-call budget"])
async def test_single_call_keeps_the_gate_prompt(engine, count, limit):
    cleanup = BudgetCleanup(limit=limit)
    raw = words(count)
    text, _, _, applied, reason = await cleaned(engine, cleanup, raw)
    gate = formatting.run_gate(raw, engine[0].config)
    assert applied and reason != "chunked"
    assert [(call[0], call[1]) for call in cleanup.calls] == [(raw, gate.system_prompt)]
    assert_words_once(text, count)


async def test_hour_cleanup_bounded(engine):
    cleanup = BudgetCleanup()
    text, _, _, applied, _ = await cleaned(engine, cleanup, words(9000))
    assert applied
    assert len(cleanup.calls) == 9000 // CLEANUP_PIECE_WORDS
    assert_words_once(text, 9000)


async def test_email_pieces_share_the_prompt_and_keep_their_text(engine):
    """Every piece gets the Email prompt; later ones are told not to repeat the
    greeting, and what the model wrote anyway is not regex-stripped."""
    cleanup = BudgetCleanup(reply=lambda _c, _raw, _prompt, result: CleanupResult(
        f"Dear Team,\n{result.text}\nBest regards,\nAlex", result.applied, result.ms))
    count = CLEANUP_PIECE_WORDS * 2 + 25
    gate = formatting.run_gate(words(count), engine[0].config, explicit_mode="Email")
    text, _, _, applied, _ = await cleaned(engine, cleanup, words(count), "Email")
    assert applied
    assert len(cleanup.calls) == 3
    assert cleanup.calls[0][1] == gate.system_prompt
    assert all(call[1].startswith(gate.system_prompt) for call in cleanup.calls)
    assert all("repeating its greeting or sign-off" in call[1]
               for call in cleanup.calls[1:])
    assert text.count("Dear Team,") == text.count("Best regards,") == text.count("Alex") == 3
    assert_words_once(text, count)


async def test_cancel_between_pieces(engine):
    cancel = threading.Event()
    cleanup = BudgetCleanup(reply=lambda _c, _raw, _prompt, result: cancel.set() or result)
    await cleaned(engine, cleanup, words(650), cancel_event=cancel)
    assert len(cleanup.calls) == 1


async def test_piece_head_retraction(engine):
    cleanup = BudgetCleanup()
    first = " ".join(f"first{index:04d}" for index in range(65))
    await cleaned(engine, cleanup, first + ". target phrase no wait " + words(90))
    assert any(call[0].startswith("target phrase no wait") for call in cleanup.calls)
    assert all(_cleanup_units(call[0]) <= CLEANUP_PIECE_WORDS for call in cleanup.calls)


@pytest.mark.parametrize("reply, numbers, continues", [
    # One list running across the seam is renumbered and the model told so.
    (lambda _c, raw, _result: f"1. {raw}", ["1", "2"], True),
    (lambda _c, _raw, result: f"1. {result.text}⏎", ["1", "2"], True),
    # Two complete lists stay two lists.
    (lambda c, _raw, result: ("1. Milk⏎2. Eggs⏎" if len(c.calls) == 1
                              else "1. Call Bob⏎2. Email Ann⏎") + result.text,
     ["1", "2", "1", "2"], False),
], ids=["list across the seam", "list item ending in a break", "separate lists"])
async def test_list_numbering_across_pieces(engine, reply, numbers, continues):
    cleanup = BudgetCleanup(reply=lambda c, raw, _prompt, result: CleanupResult(
        reply(c, raw, result), result.applied, result.ms))
    text, _, _, applied, _ = await cleaned(engine, cleanup, words(150))
    assert applied
    assert re.findall(r"(?m)^(\d+)\. ", text) == numbers
    assert ("never restart at 1" in cleanup.calls[1][1]) is continues


async def test_failed_piece_keeps_words(engine):
    eng, _ = engine
    cleanup = BudgetCleanup(reply=lambda c, raw, _prompt, result: (
        CleanupResult(raw, False, 7, "timeout") if len(c.calls) == 2 else result))
    eng._send = AsyncMock()
    count = CLEANUP_PIECE_WORDS * 3 - 1
    text, _, _, applied, reason = await cleaned(
        engine, cleanup, words(count), session=Session("failed-piece", {}))
    assert not applied
    assert reason == "partial_cleanup"
    assert len(cleanup.calls) == 3
    assert text.count("<") == 2
    assert_words_once(text, count)
    # Progress counts every piece, the failed one included.
    assert [event["completed"] for event in sent(eng)] == [1, 2, 3]
    assert all(event["event"] == "finalize_progress" for event in sent(eng))


async def test_all_pieces_unavailable(engine):
    cleanup = BudgetCleanup(
        reply=lambda _c, raw, _prompt, _result: CleanupResult(raw, False, 7, "timeout"))
    text, _, _, applied, reason = await cleaned(
        engine, cleanup, words(CLEANUP_PIECE_WORDS * 2))
    assert not applied
    assert reason == "cleanup_unavailable"
    assert_words_once(text, CLEANUP_PIECE_WORDS * 2)


async def test_retry_without_context(engine):
    cleanup = BudgetCleanup(reply=lambda _c, raw, prompt, result: (
        CleanupResult(raw, False, 7, "length") if "Previous text" in prompt else result))
    text, _, _, applied, _ = await cleaned(engine, cleanup, words(150))
    assert applied
    assert len(cleanup.calls) == 3
    assert "Previous text" in cleanup.calls[1][1]
    assert "Previous text" not in cleanup.calls[2][1]
    assert text.count("<") == 2


async def test_stt_before_cleanup(engine, monkeypatch):
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", words(30))
    eng, sock = engine
    eng.cleanup = BudgetCleanup()
    async with ready_client(sock) as client:
        await dictate(client, "stt-progress")
        events = []
        while not events or events[-1]["event"] != "final":
            events.append(await client.recv())
        stages = [event["stage"] for event in events
                  if event["event"] == "finalize_progress"]
        assert stages[0] == "stt" and stages[-1] == "cleanup"
        assert events[-1]["cleanup_applied"]


async def test_priority_tail_bounded(engine, monkeypatch):
    monkeypatch.setenv("VELORA_FAKE_STT_SEGMENTS", f"{SEG1}|{SEG2}")
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", words(550))
    eng, sock = engine

    class PendingLast(BudgetCleanup):
        started = asyncio.Event()

        async def cleanup(self, raw, prompt, **kwargs):
            if raw == SEG2:
                self.started.set()
                await asyncio.Event().wait()
            return await super().cleanup(raw, prompt, **kwargs)

    cleanup = PendingLast()
    eng.cleanup = cleanup
    async with ready_client(sock) as client:
        await send(client, "start", "long-tail")
        for _ in range(4):
            await client.send_audio(AUDIO)
        await asyncio.wait_for(cleanup.started.wait(), 2)
        await send(client, "stop", "long-tail")
        final = await client.recv_event("final", timeout=10)
        assert final["cleanup_applied"]
        assert all(_cleanup_units(raw) <= cleanup.limit
                   for raw, _, _ in cleanup.calls)
        assert sum(raw == SEG1 for raw, _, _ in cleanup.calls) == 1
        assert SEG1 in final["text"]
        assert SEG2 in final["text"]
        assert all(f"word{index:04d}" in final["text"] for index in range(550))


async def test_stream_tail_with_a_retraction_is_bounded(engine, monkeypatch):
    monkeypatch.setenv("VELORA_FAKE_STT_SEGMENTS", f"{SEG1}|{SEG2}")
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "scratch that " + words(550))
    eng, sock = engine
    cleanup = BudgetCleanup()
    eng.cleanup = cleanup
    async with ready_client(sock) as client:
        await dictate(client, "stream-tail", chunks=4)
        final = await client.recv_event("final", timeout=10)
        assert final["text"]
        assert all(_cleanup_units(raw) <= CLEANUP_PIECE_WORDS
                   for raw, _, _ in cleanup.calls)
        assert all(f"word{index:04d}" in final["text"] for index in range(550))


async def test_priority_merge_pieces(engine):
    eng, _ = engine
    cleanup = BudgetCleanup()
    eng.cleanup = cleanup
    eng._send = AsyncMock()
    session = Session("priority-pieces", {})
    session.stream_prompt = "Original prompt"
    session.chunk_raws = [words(100)]
    pending = asyncio.create_task(asyncio.Event().wait())
    session.chunk_tasks = [pending]
    tail = " ".join(f"tail{index:04d}" for index in range(250))
    eng.stt.segments_used_for_final = True
    eng.stt.final_tail = tail
    raw = session.chunk_raws[0] + " " + tail
    result = await eng._streaming_result(session, raw)
    assert result is not None and result[3]
    assert len(cleanup.calls) > 1
    assert all(_cleanup_units(call[0]) <= CLEANUP_PIECE_WORDS
               for call in cleanup.calls)


async def test_romanize_pieces_bounded(engine):
    engine[0].config.data["romanize_output"] = True
    cleanup = BudgetCleanup(reply=lambda _c, raw, _prompt, _result: CleanupResult(
        raw.replace("शब्द", "shabd"), True, 7))
    raw = " ".join(["यह शब्द यहाँ है"] * 85) + "\n" + " ".join(["यह शब्द यहाँ है"] * 85)
    text, _, _, applied, _ = await cleaned(engine, cleanup, raw)
    assert applied
    assert len(cleanup.calls) > 1
    assert all("Romanize" in call[1] or "romanize" in call[1]
               for call in cleanup.calls)
    assert all("⏎" not in call[0] for call in cleanup.calls)
    assert all(call[2]["timeout_ms"] >= 4000 for call in cleanup.calls)
    assert text.count("shabd") == 170
    assert "शब्द" not in text
    assert "\n" in text


async def test_native_pieces_bounded(engine):
    engine[0].config.data["romanize_output"] = False
    cleanup = BudgetCleanup(reply=lambda c, raw, _prompt, _result: (
        CleanupResult(raw, False, 0, "timeout") if len(raw) > c.limit
        else CleanupResult(raw, True, 7)))
    raw = "这是一个需要完整保留的长段落。" * 80
    text, _, _, applied, _ = await cleaned(engine, cleanup, raw)
    assert applied
    assert len(cleanup.calls) > 1
    assert all(len(call[0]) <= cleanup.limit for call in cleanup.calls)
    assert text == raw


async def test_native_chars_preserved(engine):
    engine[0].config.data["romanize_output"] = False
    cleanup = BudgetCleanup(reply=lambda c, raw, _prompt, _result: CleanupResult(
        raw, _cleanup_units(raw) <= c.limit, 7))
    raw = " ".join(["这是完整的段落" * 45] * 20)
    text, _, _, applied, _ = await cleaned(engine, cleanup, raw)
    assert applied
    assert len(cleanup.calls) > 20
    assert all(_cleanup_units(call[0]) <= cleanup.limit for call in cleanup.calls)
    assert all(
        call[2]["timeout_ms"] == TIMEOUT_CEILING_MS
        for call in cleanup.calls if _cleanup_units(call[0]) == CLEANUP_PIECE_WORDS
    )
    assert text.replace(" ", "") == raw.replace(" ", "")


@pytest.mark.parametrize("live", [True, False], ids=["live session", "reprocess"])
async def test_native_text_just_over_the_budget_is_one_call(engine, live):
    engine[0].config.data["romanize_output"] = False
    cleanup = BudgetCleanup(limit=1000)
    raw = "中" * (CLEANUP_SINGLE_CALL_UNITS + 5)
    kwargs = {}
    if live:
        kwargs["session"] = Session("short-native", {})
        kwargs["session"].samples = 5 * 16_000
    _, _, _, applied, reason = await cleaned(engine, cleanup, raw, **kwargs)
    assert applied and reason != "chunked"
    assert len(cleanup.calls) == 1
    assert cleanup.calls[0][2]["timeout_ms"] == adaptive_timeout_ms(raw)


@pytest.mark.parametrize("recovery", [True, False])
async def test_recovery_yields_to_start(engine, monkeypatch, recovery):
    eng, sock = engine
    eng.config.data["cleanup_enabled"] = False
    audio = eng.audio.save("windowed-recovery", np.ones(12 * 16_000, dtype=np.float32) * 0.1)
    assert audio is not None
    monkeypatch.setattr(eng.audio, "load", lambda _name: (_ for _ in ()).throw(
        AssertionError("whole clip loaded")))
    monkeypatch.setattr(server_mod, "batch_ranges", lambda count, read_span: [
        (start, min(start + 16_000, count)) for start in range(0, count, 16_000)
    ])
    entered = threading.Event()
    release = threading.Event()
    calls = 0

    def decode(_backend, pcm):
        nonlocal calls
        assert len(pcm) <= 16_000
        calls += 1
        if calls == 1:
            entered.set()
            assert release.wait(5)
        return f"part{calls}"

    monkeypatch.setattr(server_mod, "transcribe_clip", decode)
    async with ready_client(sock, release) as client:
        await send(client, "reprocess", audio=audio, id=71, recovery=recovery)
        await reached(entered)
        await send(client, "start", "live")
        assert await asyncio.to_thread(eng._reprocess_preempt.wait, 2)
        release.set()
        await send(client, "ping")
        recovered = None
        while True:
            event = await client.recv()
            if event["event"] == "reprocessed":
                recovered = event
            if event["event"] == "pong":
                break
        await client.send_audio(AUDIO)
        await send(client, "cancel", "live")
        cancelled = False
        while not cancelled or recovered is None:
            try:
                event = await client.recv(timeout=2)
            except asyncio.TimeoutError:
                pytest.fail(
                    f"recovery stalled: queue={eng._recovery_queue!r} "
                    f"running={eng._reprocessing} paused={eng._recovery_paused} "
                    f"session={eng.session!r} cancelled={cancelled} "
                    f"starting={eng._starting} finalizing={eng._finalizing} "
                    f"cancelling={eng._cancelling_session} "
                    f"active={eng._cancel_active_task!r} "
                    f"transcribing={eng._transcribing} editing={eng._editing}")
            if event["event"] == "cancelled":
                cancelled = event["session"] == "live"
            if event["event"] == "reprocessed":
                recovered = event
        assert cancelled
        assert recovered["id"] == 71
        assert recovered["raw"].count("part") == 12


def hold_recovery_decode(monkeypatch):
    """A recovery decode that never returns until released."""
    monkeypatch.setattr(server_mod, "transcribe_clip", lambda _backend, _pcm: "recovered")
    return hold(monkeypatch, server_mod, "transcribe_clip")


async def test_wedged_recovery_controls(engine, monkeypatch):
    eng, sock = engine
    audio = eng.audio.save("wedged-recovery", AUDIO)
    assert audio is not None
    entered, release = hold_recovery_decode(monkeypatch)
    async with ready_client(sock, release) as client:
        await send(client, "reprocess", audio=audio, id=72, recovery=True)
        assert await reached(entered)
        await send(client, "start", "live")
        await ping(client, timeout=1)
        await send(client, "cancel", "live")
        assert (await client.recv_event("cancelled", timeout=1))["session"] == "live"


async def test_recovery_bound_busy(engine, monkeypatch):
    eng, sock = engine
    audio = eng.audio.save("bound-recovery", AUDIO)
    assert audio is not None
    monkeypatch.setattr(eng, "_stt_stall_s", lambda _samples: 0.02)
    entered, release = hold_recovery_decode(monkeypatch)
    async with ready_client(sock, release) as client:
        await send(client, "reprocess", audio=audio, id=73, recovery=True)
        assert await reached(entered)
        await dictate(client, "live")
        started = None
        while True:
            busy = await client.recv(timeout=1)
            if busy.get("event") == "finalize_started":
                started = busy
            if busy.get("event") == "error":
                break
        assert started is not None and started["stall_after_s"] > 0.02
        assert busy["message"] == "busy recovering"
        assert busy["recovering_id"] == 73
        assert (eng.audio.active_dir / "live.pcm16.part").is_file()
        await ping(client, timeout=1)


async def test_stop_after_window(engine, monkeypatch):
    eng, sock = engine
    audio = eng.audio.save("release-wait", AUDIO)
    assert audio is not None
    cleanup_entered = asyncio.Event()
    cleanup_release = asyncio.Event()

    async def held_cleanup(*args, **kwargs):
        cleanup_entered.set()
        await cleanup_release.wait()
        return "recovered", None, 0, False, ""

    monkeypatch.setattr(eng, "_apply_formatting", held_cleanup)
    monkeypatch.setattr(eng, "_release_stt_memory", lambda: None)
    release_entered, release_done = hold(monkeypatch, eng, "_release_stt_memory")
    async with ready_client(sock, cleanup_release, release_done) as client:
        await send(client, "reprocess", audio=audio, id=74, recovery=True)
        await asyncio.wait_for(cleanup_entered.wait(), 2)
        await send(client, "start", "live")
        assert await asyncio.wait_for(
            asyncio.to_thread(eng._reprocess_preempt.wait), 2)
        cleanup_release.set()
        assert await reached(release_entered)
        assert eng._reprocess_window_bound_s is None
        assert eng._start_wait_deadline is not None
        remaining = eng._start_wait_deadline - time.monotonic()
        await send(client, "stop", "live")
        started = await client.recv_event("finalize_started", timeout=1)
        assert started["stall_after_s"] > remaining


async def test_deferred_owns_state(engine, monkeypatch):
    eng, sock = engine
    eng.config.data["save_audio"] = True
    entered = asyncio.Event()
    release_a = asyncio.Event()
    release_b = asyncio.Event()
    original = eng._cmd_start

    async def held_start(msg):
        if msg["session"] == "a":
            entered.set()
            try:
                await release_a.wait()
            except asyncio.CancelledError:
                await release_a.wait()
                raise
        if msg["session"] == "b":
            await release_b.wait()
        await original(msg)

    monkeypatch.setattr(eng, "_cmd_start", held_start)
    async with ready_client(sock, release_a, release_b) as client:
        # One buffered burst lets B claim shared state before A unwinds.
        await send(client, "start", "a")
        await asyncio.wait_for(entered.wait(), 2)
        start_a = eng._start_task
        client.writer.write(protocol.encode_json({"cmd": "cancel", "session": "a"}))
        client.writer.write(protocol.encode_json({"cmd": "start", "session": "b", "context": {}}))
        await client.writer.drain()
        assert (await client.recv_event("cancelled"))["session"] == "a"
        await client.send_audio(AUDIO)
        await send(client, "stop", "b")
        await ping(client)
        spool = eng.audio.active_dir / "b.pcm16.part"
        assert spool.is_file() and spool.stat().st_size == len(AUDIO) * 2
        assert eng._start_stop is not None
        release_a.set()
        assert start_a is not None
        with pytest.raises(asyncio.CancelledError):
            await asyncio.wait_for(start_a, 2)
        assert spool.is_file() and eng._start_stop is not None
        release_b.set()
        final = await client.recv_event("final")
        assert final["session"] == "b" and not final.get("auto_stopped", False)


async def test_deferred_frame_cap(engine):
    eng, _ = engine
    eng.config.data["max_recording_s"] = 0.05
    eng._start_session_id = "capped"
    eng._start_spool = eng.audio.begin_active("capped")
    gate = asyncio.Event()
    eng._start_task = asyncio.create_task(gate.wait())
    try:
        await eng._dispatch(protocol.FRAME_AUDIO, AUDIO.tobytes())
        assert eng._start_audio_samples == 800
        assert len(eng._start_audio[0]) == 800 * 4
        assert eng._start_spool is not None
        assert eng._start_spool.path.stat().st_size == 800 * 2
    finally:
        gate.set()
        await eng._start_task
        eng._start_task = None
        if eng._start_spool is not None:
            eng.audio.discard_active(eng._start_spool)


async def test_cancel_unwind_survives(engine, monkeypatch):
    eng, sock = engine
    entered, release = hold(monkeypatch, eng.stt, "reset")
    resumed = asyncio.Event()
    b_entered = asyncio.Event()
    original_resume = eng._resume_cleanup_recovery
    original_start = eng._cmd_start

    def resume():
        original_resume()
        resumed.set()

    async def observe_start(msg):
        if msg["session"] == "b":
            b_entered.set()
        await original_start(msg)

    monkeypatch.setattr(eng, "_resume_cleanup_recovery", resume)
    monkeypatch.setattr(eng, "_cmd_start", observe_start)
    async with ready_client(sock, release) as client:
        await send(client, "start", "a")
        await client.send_audio(AUDIO)
        await ping(client)
        await settle_start(eng)
        eng.stt.windowed_finalize = True
        await send(client, "cancel", "a")
        await reached(entered)
        await send(client, "start", "b")
        await asyncio.wait_for(b_entered.wait(), 2)
        await send(client, "cancel", "b")
        release.set()
        await asyncio.wait_for(resumed.wait(), 2)
        assert not eng.stt.windowed_finalize
        assert eng._cancel_active_task is None or eng._cancel_active_task.done()


async def test_duplicate_cancel(engine, monkeypatch):
    eng, sock = engine
    entered = asyncio.Event()
    release = asyncio.Event()
    original = eng._abort_session

    async def held_abort(*args, **kwargs):
        entered.set()
        await release.wait()
        await original(*args, **kwargs)

    monkeypatch.setattr(eng, "_abort_session", held_abort)
    async with ready_client(sock, release) as client:
        await send(client, "start", "live")
        await client.send_audio(AUDIO)
        await ping(client)
        await settle_start(eng)
        client.writer.write(protocol.encode_json({"cmd": "cancel", "session": "live"}))
        client.writer.write(protocol.encode_json({"cmd": "cancel", "session": "live"}))
        await client.writer.drain()
        await asyncio.wait_for(entered.wait(), 2)
        await ping(client)
        assert len(eng._cancel_confirm_tasks) == 1
        active = eng._cancel_active_task
        assert active is not None
        release.set()
        assert (await client.recv_event("cancelled"))["session"] == "live"
        await asyncio.wait_for(active, 2)
        await send(client, "ping")
        assert (await client.recv())["event"] == "pong"
        assert not eng._cancel_confirm_tasks


async def test_model_load_refuses_start(engine, monkeypatch):
    eng, sock = engine
    eng.config.data["save_audio"] = True
    audio = eng.audio.save("held-load", AUDIO)
    assert audio is not None
    entered = asyncio.Event()
    release = asyncio.Event()
    original = eng._stt_for_reprocess

    async def held_model(model_id, language):
        entered.set()
        await release.wait()
        return await original(model_id, language)

    monkeypatch.setattr(eng, "_stt_for_reprocess", held_model)
    async with ready_client(sock, release) as client:
        await send(client, "reprocess", audio=audio, id=92)
        await asyncio.wait_for(entered.wait(), 2)
        await send(client, "start", "live")
        await client.send_audio(AUDIO)
        busy = await client.recv(timeout=1)
        assert busy["message"] == "busy reprocessing a clip — try again in a moment"
        await settle_start(eng)
        assert not list(eng.audio.active_dir.glob("*.pcm16.part"))
        release.set()
        assert (await client.recv_event("reprocessed"))["id"] == 92
        client.close()
        await client.writer.wait_closed()
        reconnected = await connect(sock)
        ready = await reconnected.recv_event("ready")
        if not ready["setup_complete"]:
            await reconnected.recv_event("setup_complete")
        await reconnected.send_json({"cmd": "ping"})
        assert (await reconnected.recv())["event"] == "pong"
        reconnected.close()


def window_fallback(eng, monkeypatch, chunk, count):
    """Leave `eng.stt` with `count` undecoded one-second chunks to window."""
    eng.stt.needs_windowed_fallback = True
    monkeypatch.setattr(eng.stt, "finalize", lambda: "")
    monkeypatch.setattr(eng.stt, "take_fallback_chunks",
                        lambda: ("", [chunk] * count), raising=False)
    monkeypatch.setattr(server_mod, "batch_ranges", lambda _count, _read: [
        (index * len(chunk), (index + 1) * len(chunk)) for index in range(count)])


async def test_reprocess_during_final(engine, monkeypatch):
    eng, _ = engine
    eng.config.data["cleanup_enabled"] = False
    audio = eng.audio.save("other-clip", np.tile(AUDIO, 20))
    assert audio is not None
    chunk = np.ones(16_000, dtype=np.float32) * 0.1
    session = Session("live", {})
    session.samples = 2 * len(chunk)
    eng._send = AsyncMock()
    window_fallback(eng, monkeypatch, chunk, 2)
    entered = threading.Event()
    release = threading.Event()
    calls = 0

    def decode(_backend, _pcm):
        nonlocal calls
        calls += 1
        if calls == 1:
            entered.set()
            release.wait()
        return f"part{calls}"

    monkeypatch.setattr(server_mod, "transcribe_clip", decode)
    eng._begin_finalize(session)
    final_task = eng._finalize_task
    assert final_task is not None
    try:
        assert await reached(entered)
        await eng._cmd_reprocess({"audio": audio, "id": 93})
        refused = sent(eng, event="reprocess_failed")
        assert len(refused) == 1
        assert refused[0]["error"] == "reprocess: busy (another job in progress)"
    finally:
        release.set()
        await asyncio.wait_for(final_task, 2)
        if eng._reprocess_task is not None:
            await asyncio.wait_for(eng._reprocess_task, 2)
    assert sent(eng, event="final")[0]["raw"] == "part1 part2"
    assert calls == 2


class RecoveringCleanup(BudgetCleanup):
    """A worker that fails once (`fail` returns that result), unloads, and
    reloads 10 ms after the engine asks it to resume recovery."""

    recovery_deadline = 0.0

    def __init__(self, fail):
        super().__init__()
        self.fail = fail

    async def cleanup(self, raw, prompt, **kwargs):
        self.calls.append((raw, prompt, kwargs))
        if not self.loaded:
            return CleanupResult(raw, False, 0, "llm_not_loaded")
        failure = self.fail(self, raw, kwargs)
        if failure:
            self.loaded = False
            return failure
        return CleanupResult(f"<{raw}>", True, 7)

    def resume_recovery(self):
        asyncio.get_running_loop().call_later(0.01, setattr, self, "loaded", True)


async def test_worker_piece_recovery(engine):
    eng, _ = engine
    cleanup = RecoveringCleanup(lambda c, raw, _kwargs: (
        CleanupResult(raw, False, 7, "timeout_hard") if len(c.calls) == 2 else None))
    eng._send = AsyncMock()
    eng._cleanup_recovery_deferred = True
    count = CLEANUP_PIECE_WORDS * 3 - 1
    text, _, _, applied, reason = await cleaned(
        engine, cleanup, words(count), session=Session("recovery", {}))
    assert not applied
    assert reason == "partial_cleanup"
    assert len(cleanup.calls) == 3
    assert text.count("<") == 2
    assert_words_once(text, count)
    events = sent(eng)
    failed = next(index for index, event in enumerate(events)
                  if event.get("stage") == "cleanup" and event.get("completed") == 2)
    recovered = next(index for index, event in enumerate(events)
                     if event.get("stage") == "recovery")
    assert failed < recovered
    assert events[failed]["stall_after_s"] >= PIECE_RECOVERY_WAIT_MAX_S


async def test_cleanup_load_bound(engine, monkeypatch):
    eng, _ = engine
    monkeypatch.setattr(process, "LOAD_TIMEOUT_S", 1.0)
    cleanup = CleanupProcess("fake", worker_command=fixture_command())
    eng.cleanup = cleanup
    try:
        await cleanup.load_async("warm prompt")
        assert await cleanup.hibernate()
        request = cleanup._request
        attempts = [0]

        async def one_timeout(operation, **payload):
            if operation == "load":
                attempts[0] += 1
                if attempts[0] == 1:
                    await asyncio.Event().wait()
            return await request(operation, **payload)

        monkeypatch.setattr(cleanup, "_request", one_timeout)
        eng._send = AsyncMock()
        await cleaned(engine, cleanup, words(30), session=Session("load-bound", {}))
        load = sent(eng, stage="cleanup_load")[0]
        attempts_expected = process.RECOVERY_ATTEMPTS
        reap_expected = 2 * process.EXIT_WAIT_S + process.KILL_REAP_TIMEOUT_S
        backoff_expected = process.RECOVERY_BACKOFF_S * sum(range(1, attempts_expected))
        expected = (
            process.RETIRED_EXIT_TIMEOUT_S
            + attempts_expected * (process.LOAD_TIMEOUT_S + reap_expected)
            + backoff_expected + eng._cleanup_stall_s()
        )
        assert load["stall_after_s"] == pytest.approx(expected)
        assert attempts[0] == 2
    finally:
        await cleanup.aclose()


async def test_warmup_one_piece(engine):
    eng, _ = engine
    eng._send = AsyncMock()
    eng._finish_cleanup_warmup = AsyncMock(return_value=0.0)
    cleanup = RecoveringCleanup(lambda _c, raw, kwargs: (
        CleanupResult(raw, False, 0, "timeout_queue")
        if kwargs.get("queue_timeout_s") == 0.0 else None))
    eng._cleanup_recovery_deferred = True
    text, _, _, applied, reason = await cleaned(
        engine, cleanup, words(220), session=Session("warmup", {}))
    assert not applied and reason == "partial_cleanup"
    assert [call[2].get("queue_timeout_s") for call in cleanup.calls] == [0.0, None, None]
    assert text.count("<") == 2
    assert_words_once(text, 220)


async def test_fallback_windows(engine, monkeypatch):
    eng, _ = engine
    session = Session("window-fallback", {})
    session.samples = 180 * 16_000
    eng._send = AsyncMock()
    decodes = []

    async def decode(_fn, _backend, pcm):
        decodes.append(len(pcm))
        return f"part{len(decodes)}"

    monkeypatch.setattr(eng, "_stt_call", decode)
    text = await eng._decode_windows(session, [np.zeros(16_000, dtype=np.float32)] * 180)
    assert len(decodes) > 1
    assert len(sent(eng, stage="stt_window")) == len(decodes)
    assert max(decodes) <= 90 * 16_000
    assert sum(decodes) == session.samples
    assert text.split() == [f"part{index}" for index in range(1, len(decodes) + 1)]


async def test_failed_window_keeps_rest(engine, monkeypatch):
    eng, _ = engine
    eng.config.data["cleanup_enabled"] = False
    session = Session("gap-final", {})
    chunk = np.ones(16_000, dtype=np.float32) * 0.1
    session.samples = 3 * len(chunk)
    eng._send = AsyncMock()
    window_fallback(eng, monkeypatch, chunk, 3)
    calls = 0

    async def decode(fn, *args):
        nonlocal calls
        if fn is server_mod.transcribe_clip:
            calls += 1
            if calls in (2, 3):
                raise RuntimeError("window failed")
            return f"part{calls}"
        return fn(*args)

    monkeypatch.setattr(eng, "_stt_call", decode)
    await eng._finalize_session_inner(session)
    finals = sent(eng, event="final")
    assert len(finals) == 1
    assert finals[0]["raw"] == "part1 part4"
    assert "part1" in finals[0]["text"].lower()
    assert "part4" in finals[0]["text"].lower()
    assert finals[0]["failed_window_count"] == 1
    assert finals[0]["failed_window_s"] == pytest.approx(1)
    assert [event["completed"] for event in sent(eng, stage="stt_window")] == [1, 2, 3]


async def test_retry_rearms_window(engine, monkeypatch):
    eng, _ = engine
    session = Session("retry-window", {})
    eng._send = AsyncMock()
    retry_started = asyncio.Event()
    retry_release = asyncio.Event()
    calls = 0
    span = 0

    async def decode(_fn, _backend, pcm):
        nonlocal calls, span
        calls += 1
        span = len(pcm)
        if calls == 1:
            raise RuntimeError("first attempt failed")
        retry_started.set()
        await retry_release.wait()
        return "healthy retry"

    monkeypatch.setattr(eng, "_stt_call", decode)
    task = asyncio.create_task(eng._decode_windows(
        session, [np.ones(16_000, dtype=np.float32)] * 100))
    try:
        await asyncio.wait_for(retry_started.wait(), 2)
        assert any(event["stall_after_s"] == eng._stt_stall_s(span)
                   for event in sent(eng, stage="stt_retry"))
    finally:
        retry_release.set()
        await task


async def test_cancel_stops_windows(engine, monkeypatch):
    eng, _ = engine
    session = Session("cancel-windows", {})
    eng._send = AsyncMock()
    calls = [0]

    async def decode(_fn, _backend, _pcm):
        calls[0] += 1
        session.cancelled = True
        return "first window"

    monkeypatch.setattr(eng, "_stt_call", decode)
    await eng._decode_windows(session, [np.ones(16_000, dtype=np.float32)] * 360)
    assert calls[0] == 1


@pytest.mark.parametrize("backend_name", ["WhisperBackend", "ParakeetBackend"])
@pytest.mark.parametrize("committed_s", [0, 10], ids=["whole", "tail"])
def test_backend_defers_a_long_undecoded_span(backend_name, committed_s):
    """Past the window size, finalize hands the undecoded audio (and what was
    already committed) to the windowed fallback instead of decoding it whole."""
    backend = getattr(stt, backend_name)("test-model")
    backend.windowed_finalize = True
    tail = np.ones(91 * stt.SAMPLE_RATE, dtype=np.float32)
    backend._chunks = [tail]
    if committed_s:
        backend._chunks.insert(0, np.ones(committed_s * stt.SAMPLE_RATE, dtype=np.float32))
        backend._decoded_samples = committed_s * stt.SAMPLE_RATE
        backend._segments = ["first words"]
    backend._samples = (committed_s + 91) * stt.SAMPLE_RATE
    if backend_name == "WhisperBackend":
        backend._session_had_speech = True
    assert backend.finalize() == ""
    assert backend.needs_windowed_fallback
    prefix, chunks = backend.take_fallback_chunks()
    assert prefix == ("first words" if committed_s else "")
    assert sum(map(len, chunks)) == len(tail)
    assert not backend._chunks


async def test_auto_final_keeps_frame(engine):
    eng, sock = engine
    eng.config.data["max_recording_s"] = 0.01
    eng.config.data["save_audio"] = False
    async with ready_client(sock) as client:
        await send(client, "start", "limit")
        await client.send_audio(AUDIO)
        stopped = await client.recv_event("recording_auto_stopped")
        final = await client.recv_event("final")
        assert stopped["session"] == "limit"
        assert stopped["duration_s"] == 0.01
        assert final["session"] == "limit" and final["auto_stopped"]
