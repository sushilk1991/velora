"""Server integration tests over a real unix socket with the fake STT backend
(VELORA_FAKE_STT=1): the wire protocol, dictation start/stop/cancel, and the
cleanup model's load retry, warm-up and worker-reaping races."""

import asyncio
import contextlib
import json
import logging
import shutil
import socket
import tempfile
import threading
import time
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import numpy as np
import pytest

from fixtures.fake_cleanup_worker import kill_workers
from fixtures.reap_probes import (
    ReapLog,
    exited_or_retired,
    hold_reaps,
    process_gone,
    record_reaps,
    snapshot_at_end,
)
from test_cleanup_process import (
    deliver_sigkill_late,
    fail_close_before_reap,
    fixture_command,
    record_spawns,
)

import velora_engine.cleanup_process as cleanup_process_mod
import velora_engine.server as server_mod
from velora_engine.cleanup import CleanupResult
from velora_engine.cleanup_process import CleanupProcess
from velora_engine import formatting, protocol
from velora_engine.config import Config
from velora_engine.server import Engine
from velora_engine.downloads import DownloadCoordinator, DownloadResult


class Client:
    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.reader = reader
        self.writer = writer

    async def send_json(self, obj: dict) -> None:
        self.writer.write(protocol.encode_json(obj))
        await self.writer.drain()

    async def send_audio(self, samples: np.ndarray) -> None:
        self.writer.write(protocol.encode_frame(protocol.FRAME_AUDIO, samples.astype("<f4").tobytes()))
        await self.writer.drain()

    async def recv(self, timeout: float = 5.0) -> dict:
        while True:
            frame_type, payload = await asyncio.wait_for(protocol.read_frame(self.reader), timeout)
            assert frame_type == protocol.FRAME_JSON
            event = json.loads(payload)
            # Recovery snapshots are covered by test_server_downloads; these
            # older flow assertions retain their existing event expectations.
            if event.get("event") == "download_status":
                continue
            return event

    async def recv_event(self, name: str, timeout: float = 5.0) -> dict:
        """Read events until `name` arrives (skipping partials etc.)."""
        while True:
            evt = await self.recv(timeout)
            if evt.get("event") == name:
                return evt
            if evt.get("event") == "error":
                raise AssertionError(f"unexpected error event: {evt}")

    def close(self) -> None:
        self.writer.close()


# These harnesses drive the standard MLX process fixture. LFM3 Fast, the
# fresh-config default, needs the native worker and has its own tests.
STANDARD_CLEANUP_MODEL = "mlx-community/Qwen3.5-4B-MLX-8bit"
AUDIO = (np.sin(np.linspace(0, 100, 1600)) * 0.1).astype(np.float32)  # one 100ms chunk
FAKE_TEXT = "hello world this is a fake transcript"  # FakeBackend's default final
NOTES_APP = {"bundle_id": "com.apple.Notes", "app_name": "Notes"}
NOTES_CONTEXT = {**NOTES_APP, "entities": [{"type": "nearby", "value": "cursor text"}]}
SET_FAKE_NEW = {"cmd": "set_model", "kind": "cleanup", "model": "fake-new"}
# How long serve() may take to return after shutdown before a test fails.
SERVE_SHUTDOWN_MAX_S = 5.0
# A hang detector for a retry stop, not a latency bound: the stop waits out
# a reap, EXIT_WAIT_S + KILL_REAP_TIMEOUT_S, which a loaded machine stretches.
STOP_HANG_S = 10.0
# How long a test holds a reap after a second cancel: the retry reacts to it
# within a few loop turns with no I/O between, so an early end shows by then.
SECOND_CANCEL_HOLD_S = 0.2


def pin_standard_cleanup_default(monkeypatch) -> None:
    monkeypatch.setattr(Config, "_auto_cleanup_model", lambda _self: STANDARD_CLEANUP_MODEL)


@pytest.fixture(autouse=True)
def local_transfers(monkeypatch, home):
    # Existing tests isolate backend loads, not transport. Preserve that seam
    # with a verified local result; real coordinator framing has its own suite.
    async def once(self, entry, restart):
        return DownloadResult(str(home), None, entry.item["attempt"])

    monkeypatch.setattr(DownloadCoordinator, "_once", once)
    monkeypatch.setattr(server_mod, "DownloadCoordinator",
                        lambda: DownloadCoordinator(cache_root=home / "downloads"))
    monkeypatch.setattr(server_mod.models, "is_cached", lambda model: True)
    pin_standard_cleanup_default(monkeypatch)


@contextlib.asynccontextmanager
async def serving(eng: Engine):
    """Serve `eng`; yields (serve() task, socket path). The caller shuts down.

    AF_UNIX paths are length-limited (~104 bytes on macOS) and pytest's
    tmp_path is too deep, so the socket lives in a short scratch dir.
    """
    sock_dir = Path(tempfile.mkdtemp(prefix="velora-t-"))
    sock = sock_dir / "e.sock"
    task = asyncio.create_task(eng.serve(sock))
    try:
        for _ in range(100):
            if sock.exists():
                break
            await asyncio.sleep(0.01)
        yield task, sock
    finally:
        shutil.rmtree(sock_dir, ignore_errors=True)


@pytest.fixture
async def engine(home, fake_stt, request, monkeypatch):
    if hasattr(request, "param"):
        monkeypatch.setattr(server_mod.models, "physical_ram_gb", lambda: request.param)
    pin_standard_cleanup_default(monkeypatch)
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    async with serving(eng) as (task, sock):
        yield eng, sock
        eng.shutdown.set()
        await asyncio.wait_for(task, 5)


async def connect(sock) -> Client:
    reader, writer = await asyncio.open_unix_connection(str(sock))
    return Client(reader, writer)


async def ready_client(sock, *, setup: bool = False) -> Client:
    """Connect and read `ready`; with `setup`, also wait out first-run setup."""
    client = await connect(sock)
    ready = await client.recv_event("ready")
    if setup and not ready["setup_complete"]:
        await client.recv_event("setup_complete")
    return client


async def attach_client(eng: Engine) -> Client:
    """Connect a client to a bare `eng` over a real socket, as serve() does
    for the app, so a test reads what `eng` sends."""
    ours, theirs = socket.socketpair()
    _reader, eng.writer = await asyncio.open_unix_connection(sock=ours)
    return Client(*await asyncio.open_unix_connection(sock=theirs))


async def start(client: Client, session: str, context: dict | None = None, *, chunks: int = 1) -> None:
    """Start `session` and send `chunks` 100 ms audio frames."""
    await client.send_json({"cmd": "start", "session": session, "context": context or {}})
    for _ in range(chunks):
        await client.send_audio(AUDIO)


async def speak(client: Client, session: str, context: dict | None = None, *, chunks: int = 1) -> None:
    """Dictate `session` from start to stop without reading its events."""
    await start(client, session, context, chunks=chunks)
    await client.send_json({"cmd": "stop", "session": session})


async def dictate(client: Client, session: str, context: dict | None = None, *,
                  chunks: int = 1, timeout: float = 5.0) -> dict:
    """Dictate `session` and return its `final`."""
    await speak(client, session, context, chunks=chunks)
    return await client.recv_event("final", timeout)


async def cancel(client: Client, session: str, timeout: float = 5.0) -> dict:
    await client.send_json({"cmd": "cancel", "session": session})
    cancelled = await client.recv_event("cancelled", timeout)
    assert cancelled["session"] == session
    return cancelled


async def ping(client: Client, *, next_event: bool = False, timeout: float = 5.0) -> None:
    """Ping and read the pong; with `next_event`, nothing may precede it."""
    await client.send_json({"cmd": "ping"})
    if next_event:
        assert (await client.recv(timeout))["event"] == "pong"
    else:
        await client.recv_event("pong", timeout)


async def wait_for(condition, timeout_s: float = 5.0) -> None:
    for _ in range(int(timeout_s * 100)):
        if condition():
            return
        await asyncio.sleep(0.01)
    raise AssertionError("condition not reached")


async def assert_ends(task: asyncio.Task, within_s: float = STOP_HANG_S) -> None:
    """Fail if `task` still runs after `within_s`. asyncio.wait, not wait_for:
    a task that swallows wait_for's cancel and returns would pass at the timeout."""
    done, _ = await asyncio.wait({task}, timeout=within_s)
    assert task in done, f"{task.get_coro().__qualname__} still running after {within_s:.0f} s"


async def events_until_eof(client: Client) -> list[dict]:
    """Every event the engine sends `client` until it closes the connection."""
    events: list[dict] = []
    while True:
        try:
            events.append(await client.recv(timeout=STOP_HANG_S))
        except asyncio.IncompleteReadError:
            return events


async def restart_exit(eng: Engine) -> None:
    """Wait for the engine's scheduled restart to reach its hard exit, then check it.

    The restart gives pending audio archive writes up to
    CLEANUP_RESTART_ARCHIVE_GRACE_S before its CLEANUP_RESTART_GRACE_S, so a
    fixed sleep of that grace raced a dictation's archive write under load.
    """
    await asyncio.wait_for(
        eng._cleanup_restart_task,
        server_mod.CLEANUP_RESTART_ARCHIVE_GRACE_S
        + server_mod.CLEANUP_RESTART_GRACE_S + 1.0,
    )
    eng._hard_exit.assert_called_once_with(server_mod.CLEANUP_RESTART_EXIT_CODE)


async def load_fixture_cleanup(eng: Engine, *worker_flags: str, **options) -> CleanupProcess:
    """Load the fixture worker and make it the engine's cleanup."""
    cleanup = CleanupProcess(
        "fake", worker_command=[*fixture_command(), *worker_flags], **options)
    await cleanup.load_async("warm prompt")
    eng.cleanup = cleanup
    return cleanup


def retry_failures(caplog, message: str) -> list[logging.LogRecord]:
    """The log records that carry a failure with `message`."""
    return [
        record for record in caplog.records
        if record.exc_info is not None and str(record.exc_info[1]) == message
    ]


def test_config_patch_save_preserves_newer_unrelated_writer_values(home):
    config = Config(home)
    config.data["stt_model"] = "example/new-stt"

    # Mirror the app committing a preference after this Config instance loaded.
    on_disk = json.loads(config.config_path.read_text())
    on_disk["language"] = "hi"
    on_disk["future_app_key"] = {"keep": True}
    config.config_path.write_text(json.dumps(on_disk))

    config.save(keys={"stt_model"})

    projected = json.loads(config.config_path.read_text())
    assert projected["stt_model"] == "example/new-stt"
    assert projected["language"] == "hi"
    assert projected["future_app_key"] == {"keep": True}


async def test_setup_complete_follows_ready(engine):
    """Every connection, a reconnect included, gets `ready` and at most one
    `setup_complete`: onboarding's signal that each first-run model is ready."""
    _eng, sock = engine
    for _ in range(2):
        client = await ready_client(sock, setup=True)
        await ping(client, next_event=True)  # no duplicate completion queued
        client.close()
        await client.writer.wait_closed()


async def test_second_pre_ready_client_cannot_displace_setup_owner(home, fake_stt):
    """A diagnostic connection cannot steal startup events from the app, which
    gets ready(setup_complete=False) and then exactly one setup_complete."""
    eng = Engine(Config(), parent_pid=None)
    allow_ready = asyncio.Event()
    finish_setup = asyncio.Event()

    async def delayed_model_setup():
        await allow_ready.wait()
        eng.stt_ready.set()
        await finish_setup.wait()
        eng.setup_complete = True
        await eng._send_setup_complete_if_ready()

    eng._load_models = delayed_model_setup
    async with serving(eng) as (task, sock):
        first = await connect(sock)
        second = await connect(sock)
        try:
            assert await second.recv() == {
                "event": "error",
                "message": "Engine already has an active client",
                "fatal": True,
            }
            await wait_for(lambda: eng._client_gen == 1, timeout_s=1.0)

            allow_ready.set()
            ready = await first.recv()
            assert ready["event"] == "ready"
            assert ready["setup_complete"] is False

            finish_setup.set()
            assert (await first.recv())["event"] == "setup_complete"
            await ping(first, next_event=True)  # exactly one completion event
        finally:
            first.close()
            second.close()
            eng.shutdown.set()
            await asyncio.wait_for(task, 5)


async def test_startup_falls_back_to_mlx_when_transcribe_cpp_cannot_load(
    home, monkeypatch
):
    from velora_engine import models
    from velora_engine.stt import TranscribeCppWhisperBackend, WhisperBackend

    monkeypatch.delenv("VELORA_FAKE_STT", raising=False)
    config = Config()
    config.data.update({
        "stt_model": models.TRANSCRIBE_CPP_Q8_MODEL,
        "cleanup_enabled": False,
    })
    config.save()
    monkeypatch.setattr(models, "is_cached", lambda _model_id: True)
    monkeypatch.setattr(
        TranscribeCppWhisperBackend,
        "load",
        lambda self: (_ for _ in ()).throw(RuntimeError("native load failed")),
    )

    def load_fallback_after_app_config_write(_backend):
        # Model setup can take minutes. Mirror the app updating an unrelated
        # setting directly on disk while the fallback is loading.
        latest = Config(home)
        latest.data["language"] = "hi"
        latest.save()

    monkeypatch.setattr(WhisperBackend, "load", load_fallback_after_app_config_write)
    eng = Engine(config, parent_pid=None)

    await eng._load_models()

    assert eng.stt_ready.is_set()
    assert eng.shutdown.is_set() is False
    # The native Whisper adapter retains its format-compatible MLX fallback;
    # this is independent of the default model for a fresh install.
    assert eng.stt.model_id == TranscribeCppWhisperBackend.fallback_model_id
    assert Config(home).stt_model == TranscribeCppWhisperBackend.fallback_model_id
    assert Config(home).language == "hi"
    assert eng.config.language == "hi"
    assert eng.stt.language == "hi"


@pytest.mark.parametrize(
    "engine,expected_model",
    [(8.0, "mlx-community/Qwen3-ASR-0.6B-8bit"),
     (36.0, "mlx-community/Qwen3-ASR-1.7B-4bit")],
    indirect=["engine"],
)
async def test_full_dictation_flow(engine, expected_model):
    eng, sock = engine
    client = await connect(sock)
    ready = await client.recv()
    assert ready["event"] == "ready"
    assert ready["stt_model"] == expected_model
    assert eng.stt.model_id == expected_model

    await speak(client, "s1", {**NOTES_APP, "mode": None}, chunks=10)  # ~1s of audio

    transcript = await client.recv_event("transcript")
    assert transcript["session"] == "s1"
    assert transcript["raw"] == FAKE_TEXT
    assert isinstance(transcript["ms"], int)

    final = await client.recv_event("final")
    assert final["session"] == "s1"
    assert final["mode"] == "Note"
    assert final["raw"] == FAKE_TEXT
    # Fake mode has no LLM: keep every word and apply the deterministic final
    # punctuation contract.
    assert final["cleanup_applied"] is False
    assert final["text"] == FAKE_TEXT + "."
    assert isinstance(final["cleanup_ms"], int)
    assert isinstance(final["cleanup_wall_ms"], int)
    assert isinstance(final["total_ms"], int)
    assert final["total_ms"] >= transcript["ms"]
    assert "auto_stopped" not in final  # only present on max-duration auto-stop
    # socket must be private to the user
    assert (sock.stat().st_mode & 0o777) == 0o600
    client.close()


async def test_stream_typing_enables_preview_only_for_its_session(engine):
    eng, sock = engine
    # The fake backend has no preview lane by default; add the same public flag
    # Whisper exposes so this protocol gate stays deterministic and model-free.
    eng.stt.preview_enabled = False
    client = await ready_client(sock)

    await start(client, "stream-preview", {"stream_typing": True}, chunks=0)
    await wait_for(lambda: eng.session is not None, timeout_s=1.0)
    assert eng.stt.preview_enabled is True
    await cancel(client, "stream-preview")
    assert eng.stt.preview_enabled is False

    await start(client, "ordinary-no-preview", chunks=0)
    await wait_for(lambda: eng.session is not None
                   and eng.session.id == "ordinary-no-preview", timeout_s=1.0)
    assert eng.stt.preview_enabled is False
    await cancel(client, "ordinary-no-preview")
    client.close()


async def test_hard_wedged_cleanup_sends_raw_final_then_restarts_engine(engine):
    eng, sock = engine

    class PoisoningCleanup:
        loaded = True
        model_id = "fake-poisoned"
        unhealthy = False

        async def cleanup(self, raw, _prompt, **_kwargs):
            self.unhealthy = True
            return CleanupResult(raw, False, 12, "timeout_hard")

    eng.cleanup = PoisoningCleanup()
    client = await ready_client(sock)

    final = await dictate(client, "poisoned", NOTES_APP)

    assert final["text"] == final["raw"] + "."
    assert final["cleanup_applied"] is False
    assert eng.shutdown.is_set()
    await restart_exit(eng)
    client.close()


async def test_killed_cleanup_child_returns_raw_and_engine_serves_next_dictation(
    engine, monkeypatch
):
    eng, sock = engine
    cleanup = await load_fixture_cleanup(eng, hard_timeout_grace_s=0.05)
    client = await ready_client(sock)

    stalled_raw = (
        "this __hang__ cleanup request has enough words to use the writing model"
    )
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", stalled_raw)
    with monkeypatch.context() as budget:
        # Wait 0.3 s for the wedged child, not the 1.5 s this text would get.
        budget.setattr(server_mod, "adaptive_timeout_ms", lambda _text: 300)
        final = await dictate(client, "child-stall", NOTES_APP)

    assert final["raw"] == stalled_raw
    assert final["cleanup_applied"] is False
    assert final["cleanup_ms"] == 300
    assert final["cleanup_wall_ms"] >= 300
    assert final["cleanup_recovery_pending"] is True
    assert final["cleanup_recovery_wait_ms"] == 0
    assert not eng.shutdown.is_set()

    await ping(client)
    await wait_for(lambda: cleanup.loaded)

    monkeypatch.setenv(
        "VELORA_FAKE_STT_TEXT",
        "the replacement writing worker completes this second dictation correctly",
    )
    recovered = await dictate(client, "after-child-stall", NOTES_APP)
    assert recovered["session"] == "after-child-stall"
    assert recovered["cleanup_applied"] is True
    assert not eng.shutdown.is_set()
    client.close()


# ---- the writing model's startup load, its retry, and set_model beside them ----


@contextlib.asynccontextmanager
async def serve_with_startup_worker(
    monkeypatch, *worker_flags: str, is_cached=lambda _model_id: True,
    retry_idle_s: float = 0.0, load_then_swap: bool = False,
):
    """Serve an engine whose startup cleanup load runs the fixture worker.

    Yields (engine, socket, workers, spawned): every CleanupProcess the engine
    built, with the monotonic time it was built, in order; and the pid of
    every worker spawned, in order. A retry attempt waits `retry_idle_s` of
    idle. `load_then_swap` allows set_model's designed overlap: its model
    loads beside the adopted one, which it then replaces.
    """
    workers: list[tuple[float, CleanupProcess]] = []
    spawned, alive_at_spawn = record_spawns(monkeypatch)
    monkeypatch.setattr(server_mod, "CLEANUP_RETRY_IDLE_S", retry_idle_s)

    def new_cleanup(model_id: str, **kwargs) -> CleanupProcess:
        cleanup = CleanupProcess(
            model_id, worker_command=[*fixture_command(), *worker_flags], **kwargs)
        workers.append((time.monotonic(), cleanup))
        return cleanup

    monkeypatch.setattr(server_mod, "CleanupProcess", new_cleanup)
    monkeypatch.setattr(server_mod, "fake_stt_enabled", lambda: False)
    monkeypatch.setattr(server_mod.models, "is_cached", is_cached)
    # Adoption prunes superseded models from the real Hugging Face cache.
    monkeypatch.setattr(server_mod.models, "remove_from_cache", lambda _model_id: 0)
    pin_standard_cleanup_default(monkeypatch)
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    async with serving(eng) as (task, sock):
        try:
            yield eng, sock, workers, spawned
        finally:
            eng.shutdown.set()
            try:
                # asyncio.wait, not wait_for: serve() can swallow wait_for's
                # cancel and return, so a retry that hung shutdown passed at
                # the timeout.
                done, _ = await asyncio.wait({task}, timeout=SERVE_SHUTDOWN_MAX_S)
                hung = task not in done
                if hung:
                    task.cancel()
                    done, _ = await asyncio.wait({task}, timeout=SERVE_SHUTDOWN_MAX_S)
                assert not hung, (
                    f"serve() still running {SERVE_SHUTDOWN_MAX_S:.0f} s after shutdown"
                    + ("" if task in done else ", and after a cancel"))
                task.result()
                # The startup retry, hung or not, ended with serve().
                retry = eng._cleanup_retry_task
                assert retry is None or retry.done()
                # Shutdown stops the retry and reaps every worker, including
                # one a retry was loading; none is built after it.
                built = len(workers)
                await asyncio.sleep(0.3)
                assert len(workers) == built
                assert all(process_gone(pid) for pid in spawned)
                # No worker, and so no model load, ever ran beside another.
                if not load_then_swap:
                    assert alive_at_spawn == []
            finally:
                # A failed check above leaves no worker that ignores SIGTERM
                # running into later tests.
                kill_workers(pid for pid in spawned if not process_gone(pid))


def at_the_retrys_cache_check(action):
    """An `is_cached` that returns `action()` when the retry checks the cleanup
    model's cache: that model's second check, the first being startup's."""
    cleanup_model = Config().cleanup_model
    checks = 0

    def is_cached(model_id: str) -> bool:
        nonlocal checks
        if model_id != cleanup_model:
            return True
        checks += 1
        return action() if checks == 2 else True

    return is_cached


def fail_first_load(tmp_path: Path, load_delay_s: float = 0.0) -> tuple[str, ...]:
    """Worker flags: the startup load fails at once; every later load takes
    `load_delay_s`, long enough for a test to act while the retry loads."""
    flags = ("--fail-first-load", str(tmp_path / "failed"))
    return (*flags, "--load-delay", str(load_delay_s)) if load_delay_s else flags


def hung_retry_flags(monkeypatch, marker_dir: Path) -> tuple[str, ...]:
    """Worker flags for a startup retry whose load hangs.

    The startup load fails at once. Every later load never returns, touches
    marker_dir/<pid>, and leaves a worker only SIGKILL ends: each reap of it
    waits out EXIT_WAIT_S, shortened here because no test times that wait.
    """
    monkeypatch.setattr(cleanup_process_mod, "EXIT_WAIT_S", 0.1)
    return (
        "--fail-first-load", str(marker_dir / "startup-load-failed"),
        "--hang-every-load", "--hang-marker-dir", str(marker_dir),
    )


async def wait_for_hung_retry_load(spawned: list[int], marker_dir: Path) -> None:
    """Return once the retry's worker holds its load and only SIGKILL ends it.

    A stop from then on ends the load through `_reap`. Waiting for the spawn
    alone raced: a stop before the worker's socket connected killed it inside
    `_spawn`, which never calls `_reap`. This spans two cold worker starts,
    the backoff and the load read, all slower on a loaded machine.
    """
    await wait_for(
        lambda: len(spawned) == 2 and (marker_dir / str(spawned[1])).exists(),
        timeout_s=15.0,
    )


async def abandon_load_with_slow_reap(eng: Engine, monkeypatch) -> None:
    """Start foreground work so the retry abandons its load, and hold that
    abandon open after its worker is reaped, as a worker slow to exit does, so
    the caller's next step lands inside it."""
    reaped = asyncio.Event()
    reap = CleanupProcess._reap

    async def slow_reap(self, process):
        await reap(self, process)
        reaped.set()
        await asyncio.sleep(0.5)

    monkeypatch.setattr(CleanupProcess, "_reap", slow_reap)
    eng._starting = True
    await asyncio.wait_for(reaped.wait(), STOP_HANG_S)


async def test_timed_out_startup_cleanup_load_is_retried(
    home, fake_stt, monkeypatch, tmp_path
):
    """A startup load that times out is reaped and retried; before, the
    one-shot load left dictation raw until the app restarted."""
    # The retried worker must spawn and load within this, even on a busy machine.
    monkeypatch.setattr(cleanup_process_mod, "LOAD_TIMEOUT_S", 1.0)
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    monkeypatch.setenv(
        "VELORA_FAKE_STT_TEXT",
        "the retried writing worker cleans up this dictation once it loads",
    )
    async with serve_with_startup_worker(
        monkeypatch, "--hang-first-load", str(tmp_path / "hung")
    ) as (eng, sock, workers, spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(lambda: eng.cleanup is not None, timeout_s=10.0)

        assert eng.cleanup.loaded
        assert len(workers) == 2
        assert process_gone(spawned[0])  # the timed-out worker was reaped
        final = await dictate(client, "after-retry", timeout=2.0)
        assert final["cleanup_applied"] is True
        client.close()


async def test_failing_startup_cleanup_load_backs_off(home, fake_stt, monkeypatch):
    """A model that never loads is retried on the capped backoff, not in a loop."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_MAX_S", 0.2)
    async with serve_with_startup_worker(
        monkeypatch, "--fail-every-load"
    ) as (eng, _sock, workers, spawned):
        await wait_for(lambda: len(workers) >= 4, timeout_s=10.0)

        assert eng.cleanup is None
        assert not eng.shutdown.is_set()
        assert eng.setup_complete
        built = [at for at, _ in workers]
        gaps = [later - earlier for earlier, later in zip(built, built[1:])]
        assert len(gaps) >= 3
        for retry, gap in enumerate(gaps):
            assert gap >= min(0.05 * 2 ** retry, 0.2)
        assert all(process_gone(pid) for pid in spawned[:3])


async def test_cleanup_retry_rechecks_for_a_dictation_after_the_cache_check(
    home, fake_stt, monkeypatch
):
    """A retry never loads during a dictation, even one that starts while the
    retry checks the model cache: its final stays raw and prompt, and the held
    load runs once it ends."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    retry_checking = threading.Event()

    def slow_check() -> bool:
        retry_checking.set()
        time.sleep(0.3)
        return True

    async with serve_with_startup_worker(
        monkeypatch, "--fail-every-load", is_cached=at_the_retrys_cache_check(slow_check),
    ) as (eng, sock, workers, spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(retry_checking.is_set)
        built = len(spawned)
        await start(client, "held")
        await wait_for(lambda: eng.session is not None
                       and eng.session.stt_processed_samples == len(AUDIO))
        await asyncio.sleep(0.5)
        assert len(spawned) == built

        await client.send_json({"cmd": "stop", "session": "held"})
        final = await client.recv_event("final", timeout=2.0)
        assert final["cleanup_applied"] is False
        assert final["text"] == final["raw"] + "."
        await wait_for(lambda: len(spawned) > built)
        client.close()


async def test_set_model_during_a_cleanup_retry_load_loads_one_model_at_a_time(
    home, fake_stt, monkeypatch, tmp_path
):
    """set_model stops a retry mid-load before loading its own model; before,
    both loaded at once, two copies of the weights in memory."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path, 0.8)
    ) as (eng, sock, workers, spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(lambda: len(spawned) == 2)  # the retry is loading
        retry_pid = spawned[1]

        await client.send_json(SET_FAKE_NEW)
        changed = await client.recv_event("model_set", timeout=5.0)

        assert changed["model"] == "fake-new"
        assert eng.cleanup is not None and eng.cleanup.model_id == "fake-new"
        assert eng.cleanup.loaded
        assert len(spawned) == 3
        assert process_gone(retry_pid)
        assert eng._cleanup_retry_task is not None and eng._cleanup_retry_task.done()
        client.close()


async def test_failed_set_model_restarts_the_stopped_cleanup_retry(
    home, fake_stt, monkeypatch
):
    """The retry that set_model stopped runs again when set_model's own load
    fails, so dictation does not stay raw until the next launch."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, "--fail-every-load"
    ) as (eng, sock, workers, spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(lambda: eng._cleanup_retry_task is not None)
        first_retry = eng._cleanup_retry_task

        await client.send_json(SET_FAKE_NEW)
        error = await client.recv_event("error", timeout=5.0)

        assert "set_model" in error["message"]
        assert first_retry.done()
        assert eng.cleanup is None
        restarted = eng._cleanup_retry_task
        assert restarted is not None and restarted is not first_retry
        assert not restarted.done()
        built = len(spawned)
        await wait_for(lambda: len(spawned) > built)  # the restarted retry loads
        client.close()


async def test_dictation_start_abandons_a_cleanup_retry_load(
    home, fake_stt, monkeypatch, tmp_path
):
    """A retry load in flight when a dictation starts is abandoned at once and
    runs again after it; the dictation stays raw. Before, the load finished
    during the dictation, competing for the GPU."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    monkeypatch.setenv(
        "VELORA_FAKE_STT_TEXT",
        "a dictation that starts while the writing model is loading stays raw",
    )
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path, 0.8)
    ) as (eng, sock, workers, spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(lambda: len(spawned) == 2)  # the retry is loading
        retry_pid = spawned[1]

        await start(client, "mid-load")
        await wait_for(lambda: eng.session is not None
                       and eng.session.stt_processed_samples == len(AUDIO))
        await wait_for(lambda: process_gone(retry_pid), timeout_s=1.0)
        assert eng.cleanup is None
        assert len(spawned) == 2

        await client.send_json({"cmd": "stop", "session": "mid-load"})
        final = await client.recv_event("final", timeout=2.0)
        assert final["cleanup_applied"] is False
        await wait_for(lambda: eng.cleanup is not None and eng.cleanup.loaded)
        final = await dictate(client, "after-load", timeout=2.0)
        assert final["cleanup_applied"] is True
        client.close()


async def test_cleanup_retry_waits_for_batch_jobs(home, fake_stt, monkeypatch):
    """Background batch work (the vocabulary miner) holds a retry load too."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, "--fail-every-load"
    ) as (eng, _sock, workers, spawned):
        await wait_for(lambda: eng._cleanup_retry_task is not None)
        eng._begin_batch_job(lower_priority=True)
        await asyncio.sleep(0.8)
        assert len(spawned) == 1

        eng._end_batch_job(lower_priority=True)
        await wait_for(lambda: len(spawned) > 1)


async def test_cleanup_retry_loads_the_model_config_names_after_a_switch(
    home, fake_stt, monkeypatch, tmp_path
):
    """A retry whose load finishes for a model config no longer names tries
    again with the new one; before, it closed the engine and stopped for good."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path, 0.5)
    ) as (eng, _sock, workers, spawned):
        await wait_for(lambda: len(spawned) == 2)  # the retry is loading
        eng.config.data["cleanup_model"] = "fake-other"

        await wait_for(lambda: eng.cleanup is not None)
        assert eng.cleanup.model_id == "fake-other"
        assert eng.cleanup.loaded


async def check_retry_outlives_its_reap(
    eng: Engine, pid: int, reaps: ReapLog, release: asyncio.Event,
) -> None:
    """Stop the retry as set_model does; while that stop reaps worker `pid`,
    cancel the retry again, as shutdown does. Check the retry ended only once
    the reap had, and that the stop waited for it.

        set_model stop ─▶ cancel ─▶ reap held ────────── released ─▶ reap ends
        shutdown ─────────────────────────▶ cancel                  retry ends
    """
    retry = eng._cleanup_retry_task
    at_end = snapshot_at_end(retry, pid, reaps)
    stopping = asyncio.create_task(eng._stop_cleanup_retry())
    try:
        await wait_for(lambda: reaps.running == 1, timeout_s=STOP_HANG_S)
        retry.cancel()
        await asyncio.sleep(SECOND_CANCEL_HOLD_S)
    finally:
        release.set()
    await assert_ends(stopping)
    assert at_end == {"reaps running": 0, "settled": True}
    assert reaps.cut_short == 0


async def test_a_retry_stopped_twice_ends_after_its_loads_reap(
    home, fake_stt, monkeypatch, tmp_path
):
    """A retry that shutdown stops while set_model's stop reaps its loading
    worker ends only once that reap has. Before, the second cancel ended the
    retry mid-reap and a replacement could load beside the worker."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, *hung_retry_flags(monkeypatch, tmp_path)
    ) as (eng, _sock, _workers, spawned):
        await wait_for_hung_retry_load(spawned, tmp_path)
        release = hold_reaps(monkeypatch)
        reaps = record_reaps(monkeypatch)

        await check_retry_outlives_its_reap(eng, spawned[1], reaps, release)


async def test_a_retry_stopped_twice_ends_after_its_close_reaps(
    home, fake_stt, monkeypatch, tmp_path
):
    """The same when the first stop lands as the retry's load completes, so
    the retry's own close reaps the loaded worker. Before, that close ran
    under a shield, which let the second cancel end the retry mid-reap."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    load = CleanupProcess.load_async

    async def load_then_hold(self, warm_system_prompt=None):
        # The worker has loaded; the retry has not yet seen the result.
        await load(self, warm_system_prompt)
        await asyncio.sleep(3600)

    monkeypatch.setattr(CleanupProcess, "load_async", load_then_hold)
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path)
    ) as (eng, _sock, workers, spawned):
        await wait_for(
            lambda: len(workers) == 2 and workers[1][1].loaded, timeout_s=15.0)
        release = hold_reaps(monkeypatch)
        reaps = record_reaps(monkeypatch)

        await check_retry_outlives_its_reap(eng, spawned[1], reaps, release)


async def test_shutdown_while_a_retry_abandons_its_load_stops_the_retry(
    home, fake_stt, monkeypatch, tmp_path
):
    """Shutdown stops a retry that is still abandoning its load for foreground
    work. Before, the abandon swallowed serve()'s cancel; the retry then
    waited for idle forever and serve() never returned."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, *hung_retry_flags(monkeypatch, tmp_path)
    ) as (eng, _sock, workers, spawned):
        await wait_for_hung_retry_load(spawned, tmp_path)
        await abandon_load_with_slow_reap(eng, monkeypatch)
        eng.shutdown.set()
        await wait_for(lambda: eng._cleanup_retry_task.done(), timeout_s=STOP_HANG_S)


async def test_shutdown_during_a_hung_cleanup_retry_load_reaps_the_worker(
    home, fake_stt, monkeypatch, tmp_path
):
    """Shutdown stops a retry whose load never returns, and its worker, which
    ignores SIGTERM, is gone once serve() returns."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, *hung_retry_flags(monkeypatch, tmp_path)
    ) as (eng, _sock, workers, spawned):
        # Shut down only once the retry's worker ignores SIGTERM, or SIGTERM
        # alone reaps it and the SIGKILL path goes untested.
        await wait_for_hung_retry_load(spawned, tmp_path)
        assert eng._cleanup_loading is not None
        # The teardown's bound on serve() is well inside the hung load's own
        # timeout, so serve() returning within it means shutdown reaped the
        # worker rather than wait the load out.
        assert SERVE_SHUTDOWN_MAX_S < cleanup_process_mod.LOAD_TIMEOUT_S
        eng.shutdown.set()
    # The teardown waited 0.3 s for stray respawns and found every pid gone.


async def test_stopping_a_retry_that_abandons_its_load_ends_it(
    home, fake_stt, monkeypatch, tmp_path
):
    """set_model's stop ends a retry that is still abandoning its load for
    foreground work, and set_model then loads. Before, the abandon swallowed
    the stop's cancel, so set_model waited out the foreground work."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, *hung_retry_flags(monkeypatch, tmp_path)
    ) as (eng, sock, workers, spawned):
        client = await ready_client(sock, setup=True)
        await wait_for_hung_retry_load(spawned, tmp_path)
        await abandon_load_with_slow_reap(eng, monkeypatch)
        retry = eng._cleanup_retry_task

        # Only the retry's loads hang: set_model's worker loads.
        monkeypatch.setattr(
            server_mod, "CleanupProcess",
            lambda model_id, **kwargs: CleanupProcess(
                model_id, worker_command=fixture_command(), **kwargs))
        await client.send_json(SET_FAKE_NEW)
        await wait_for(lambda: retry.done(), timeout_s=STOP_HANG_S)
        # Adoption now rechecks foreground ownership after transfer/reaping.
        assert eng.cleanup is None
        eng._starting = False
        await client.recv_event("model_set", timeout=STOP_HANG_S)

        assert retry.done()
        assert eng.cleanup is not None and eng.cleanup.model_id == "fake-new"
        client.close()


async def test_a_retry_stopped_while_abandoning_its_load_ends_after_the_reap(
    home, fake_stt, monkeypatch, tmp_path
):
    """set_model's stop of a retry that is abandoning its load lets that
    load's reap run to its end. Before, the stop cancelled the load a second
    time: an early SIGKILL and a CRITICAL log on a routine stop."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, *hung_retry_flags(monkeypatch, tmp_path)
    ) as (eng, _sock, _workers, spawned):
        await wait_for_hung_retry_load(spawned, tmp_path)
        release = hold_reaps(monkeypatch)
        reaps = record_reaps(monkeypatch)
        at_end = snapshot_at_end(eng._cleanup_retry_task, spawned[1], reaps)

        eng._starting = True  # foreground work: the retry abandons its load
        try:
            await wait_for(lambda: reaps.running == 1, timeout_s=STOP_HANG_S)
            stopping = asyncio.create_task(eng._stop_cleanup_retry())
            await asyncio.sleep(SECOND_CANCEL_HOLD_S)
        finally:
            release.set()
        await assert_ends(stopping)
        assert at_end == {"reaps running": 0, "settled": True}
        assert reaps.cut_short == 0


async def test_a_load_failing_as_it_is_abandoned_is_a_failed_retry(
    home, fake_stt, monkeypatch, caplog
):
    """A retry load that fails while foreground work abandons it counts as a
    failed attempt, which backs off, not as a pause, which does not."""
    caplog.set_level(logging.INFO, logger="velora.server")
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.3)
    async with serve_with_startup_worker(
        monkeypatch, "--fail-every-load"
    ) as (eng, _sock, workers, spawned):
        await wait_for(lambda: eng._cleanup_retry_task is not None)
        loading = asyncio.Event()

        async def load_failing_on_cancel(self, warm_system_prompt=None):
            # A load whose own teardown fails, as a reap that errors would.
            loading.set()
            try:
                await asyncio.sleep(3600)
            except asyncio.CancelledError:
                raise RuntimeError("load failed while abandoned") from None

        monkeypatch.setattr(CleanupProcess, "load_async", load_failing_on_cancel)
        await asyncio.wait_for(loading.wait(), 2.0)
        eng._starting = True

        # Attempt 1 failed through the abandon, not through a real load that
        # ran before the patch: the error it logged is the abandon's.
        await wait_for(lambda: any(
            record.getMessage().startswith("writing model retry 1 failed")
            for record in retry_failures(caplog, "load failed while abandoned")
        ))
        assert "paused for foreground work" not in caplog.text


async def test_set_model_during_the_startup_load_keeps_a_working_cleanup(
    home, fake_stt, monkeypatch
):
    """set_model waits for the startup load, which is adopted; when set_model's
    own model then fails to load, the startup model keeps serving. Before,
    both loaded side by side and dictation stayed raw until the next launch."""
    async with serve_with_startup_worker(
        monkeypatch, "--load-delay", "0.8", "--fail-load-for", "fake-new",
        load_then_swap=True,
    ) as (eng, sock, _workers, spawned):
        client = await ready_client(sock)
        await wait_for(lambda: len(spawned) == 1)  # the startup load runs
        # Whether the startup engine was adopted when each later worker spawned.
        adopted_at_spawn: list[bool] = []
        spawn = CleanupProcess._spawn

        async def recording_spawn(self) -> None:
            adopted_at_spawn.append(eng.cleanup is not None)
            await spawn(self)

        monkeypatch.setattr(CleanupProcess, "_spawn", recording_spawn)
        # The recovery contract commits the pick only after live adoption.
        await client.send_json(SET_FAKE_NEW)
        error = await client.recv_event("error", timeout=5.0)

        assert "set_model" in error["message"]
        await wait_for(lambda: eng.cleanup is not None and eng.cleanup.loaded)
        # set_model loaded only after the startup load ended, never beside it.
        assert adopted_at_spawn == [True]
        client.close()


async def test_startup_load_skips_a_model_set_model_already_installed(
    home, fake_stt, monkeypatch
):
    """A set_model that takes the load lock before the startup load installs
    its model; the startup load then loads nothing beside it."""
    startup_model = Config().cleanup_model
    startup_checking = threading.Event()

    def slow_startup_cache_check(model_id: str) -> bool:
        if model_id == startup_model and not startup_checking.is_set():
            startup_checking.set()
            time.sleep(0.8)  # set_model takes the lock meanwhile
        return True

    async with serve_with_startup_worker(
        monkeypatch, is_cached=slow_startup_cache_check,
    ) as (eng, sock, _workers, spawned):
        client = await ready_client(sock)
        await wait_for(startup_checking.is_set)
        await client.send_json(SET_FAKE_NEW)
        await client.recv_event("model_set", timeout=5.0)
        await wait_for(lambda: eng.setup_complete)

        assert eng.cleanup is not None and eng.cleanup.model_id == "fake-new"
        assert len(spawned) == 1
        client.close()


async def test_failed_set_model_starts_a_retry_when_none_runs(
    home, fake_stt, monkeypatch, tmp_path
):
    """A set_model whose load fails with no engine left starts the retry even
    when none was running for it to stop; before, only a retry it had stopped
    ran again."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    startup_model = Config().cleanup_model
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path), "--fail-load-for", "fake-new",
        is_cached=at_the_retrys_cache_check(lambda: False),  # not cached: the retry stops
    ) as (eng, sock, _workers, _spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(
            lambda: eng._cleanup_retry_task is not None and eng._cleanup_retry_task.done())
        assert eng.cleanup is None

        await client.send_json(SET_FAKE_NEW)
        await client.recv_event("error", timeout=5.0)

        await wait_for(lambda: eng.cleanup is not None and eng.cleanup.loaded)
        assert eng.cleanup.model_id == startup_model
        client.close()


async def test_cleanup_retry_runs_once_at_a_time(home, monkeypatch):
    """A second start while a retry runs keeps the running one, which
    set_model can then stop."""
    monkeypatch.setattr(server_mod, "respawn_backoff_s", lambda _step: 3600.0)
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    eng._start_cleanup_retry()
    running = eng._cleanup_retry_task

    eng._start_cleanup_retry()

    assert eng._cleanup_retry_task is running
    await eng._stop_cleanup_retry()
    assert running.done()


async def test_meeting_notes_do_not_cancel_a_cleanup_retry_load(
    home, fake_stt, monkeypatch, tmp_path
):
    """Notes that start during a retry load wait for it, as for the startup
    load. Before, the retry abandoned its load for them, and the notes then
    failed with no model to wait for."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path, 0.8)
    ) as (eng, _sock, _workers, spawned):
        await wait_for(lambda: len(spawned) == 2)  # the retry is loading
        retry_pid = spawned[1]
        eng._meeting_notes_running = True

        await wait_for(lambda: eng.cleanup is not None and eng.cleanup.loaded)
        assert eng.cleanup.pid == retry_pid
        eng._meeting_notes_running = False


async def test_cleanup_retry_waits_for_continuous_idle(
    home, fake_stt, monkeypatch, tmp_path
):
    """Gaps between dictations shorter than a load start no retry load.
    Before, each gap spawned a worker that the next dictation abandoned, so a
    burst of dictations churned workers and never restored cleanup."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path, 0.8), retry_idle_s=1.0,
    ) as (eng, _sock, _workers, spawned):
        # Dictations 0.3 s long, 0.5 s apart: every gap is shorter than
        # both the load and the idle requirement.
        for _ in range(3):
            eng._editing = True
            await asyncio.sleep(0.3)
            eng._editing = False
            await asyncio.sleep(0.5)
        assert len(spawned) == 1  # the failed startup load only

        await wait_for(lambda: eng.cleanup is not None and eng.cleanup.loaded)
        assert len(spawned) == 2


# ---- stopping the retry, shutdown, and set_model's commit order ----


class SlowRetry:
    """Stands in for the retry: once cancelled it "reaps its worker" for
    `reap_s`, then ends cancelled, or raises `error` when given."""

    def __init__(self, reap_s: float = 0.2, error: Exception | None = None) -> None:
        self.reap_s, self.error = reap_s, error
        self.started, self.reaping = asyncio.Event(), asyncio.Event()
        self.reaped = False

    async def __call__(self) -> None:
        try:
            self.started.set()
            await asyncio.sleep(3600)
        except asyncio.CancelledError:
            self.reaping.set()
            await asyncio.sleep(self.reap_s)
            self.reaped = True
            if self.error is not None:
                raise self.error from None
            raise


async def start_slow_retry(eng: Engine, monkeypatch, **options) -> SlowRetry:
    """Run a SlowRetry as `eng`'s cleanup retry and wait until it has started."""
    retry = SlowRetry(**options)
    monkeypatch.setattr(eng, "_retry_cleanup_load", retry)
    eng._start_cleanup_retry()
    await asyncio.wait_for(retry.started.wait(), STOP_HANG_S)
    return retry


@contextlib.asynccontextmanager
async def serve_without_models(monkeypatch):
    """Serve an engine that loads no model, to test serve()'s own shutdown.

    Yields (engine, serve() task, socket path).
    """
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())

    async def load_nothing() -> None:
        return None

    monkeypatch.setattr(eng, "_load_models", load_nothing)
    async with serving(eng) as (task, sock):
        try:
            await wait_for(sock.exists)
            yield eng, task, sock
        finally:
            eng.shutdown.set()
            await asyncio.wait({task}, timeout=SERVE_SHUTDOWN_MAX_S)


@pytest.mark.parametrize("fails", [False, True], ids=["retry reaps", "retry fails"])
async def test_stop_cleanup_retry_keeps_the_callers_cancellation(
    home, monkeypatch, caplog, fails
):
    """Cancelling set_model while it stops the retry cancels set_model, once
    the retry has reaped its worker; a retry failure that cancel hides is
    logged, its only trace. Before, the stop swallowed its caller's cancel,
    then carried it into the retry's reap and cut it short."""
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    retry = await start_slow_retry(
        eng, monkeypatch, error=RuntimeError("reap failed") if fails else None)
    stopping = asyncio.create_task(eng._stop_cleanup_retry())
    await asyncio.sleep(0.05)
    stopping.cancel()

    with pytest.raises(asyncio.CancelledError):
        await stopping
    assert retry.reaped
    logged = [record.levelname for record in retry_failures(caplog, "reap failed")]
    assert logged == (["WARNING"] if fails else [])


async def test_stop_cleanup_retry_after_its_caller_was_cancelled_returns(home):
    """Stopping the retry in a `finally` that a cancel entered returns once
    the retry ends, so the rest of that `finally` runs. Before, it re-raised
    the retry's own cancel whenever its task had a cancel pending."""
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    eng._cleanup_retry_task = asyncio.create_task(asyncio.sleep(3600))
    caller_started = asyncio.Event()
    finished: list[str] = []

    async def caller() -> None:
        try:
            caller_started.set()
            await asyncio.Event().wait()
        finally:
            await eng._stop_cleanup_retry()
            finished.append("rest of finally")

    calling = asyncio.create_task(caller())
    await caller_started.wait()
    calling.cancel()
    await asyncio.wait({calling}, timeout=SERVE_SHUTDOWN_MAX_S)

    assert finished == ["rest of finally"]
    assert calling.cancelled()
    assert eng._cleanup_retry_task.cancelled()


async def test_cancelled_shutdown_waits_for_the_retry_then_runs_the_rest(
    home, monkeypatch, caplog
):
    """serve() cancelled while shutdown stops the retry lets the retry reap
    its worker, runs the rest of shutdown, and then ends cancelled. Before,
    the cancel cut the reap short and serve() returned as if uncancelled."""
    caplog.set_level(logging.INFO, logger="velora.server")
    async with serve_without_models(monkeypatch) as (eng, serve_task, sock):
        retry = await start_slow_retry(eng, monkeypatch)
        eng.shutdown.set()
        await asyncio.wait_for(retry.reaping.wait(), STOP_HANG_S)
        serve_task.cancel()
        await assert_ends(serve_task)

        assert serve_task.cancelled()
        assert retry.reaped
        assert not sock.exists()  # the rest of shutdown ran
        assert "engine shut down" in caplog.text


async def test_a_failed_retry_is_logged_and_shutdown_runs_to_its_end(
    home, monkeypatch, caplog
):
    """A retry that ends in an error is logged as it ends, and shutdown then
    runs to its end. Before, nothing read the error until shutdown awaited the
    retry, which raised it out of serve()'s shutdown and skipped the rest."""
    async def failing_retry() -> None:
        raise RuntimeError("retry failed")

    async with serve_without_models(monkeypatch) as (eng, serve_task, sock):
        monkeypatch.setattr(eng, "_retry_cleanup_load", failing_retry)
        eng._start_cleanup_retry()
        await wait_for(lambda: len(retry_failures(caplog, "retry failed")) == 1)

        eng.shutdown.set()
        await assert_ends(serve_task, SERVE_SHUTDOWN_MAX_S)
        serve_task.result()
        assert not sock.exists()  # the rest of shutdown ran
        assert len(retry_failures(caplog, "retry failed")) == 1


@pytest.mark.parametrize("fake_enabled", [False, True],
                         ids=["with a transfer result", "fake STT, no transfer"])
async def test_set_model_cancelled_while_stopping_the_retry_restarts_it(
    home, monkeypatch, fake_enabled
):
    """set_model cancelled while it stops the retry starts the retry again,
    with or without a transfer result. Before, the stop ran outside the
    restart guard and cleanup stayed absent until the next launch."""
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    monkeypatch.setattr(server_mod, "fake_stt_enabled", lambda: fake_enabled)
    retry = await start_slow_retry(eng, monkeypatch)
    stopped = eng._cleanup_retry_task
    setting = asyncio.create_task(eng._cmd_set_model(dict(SET_FAKE_NEW)))
    try:
        await asyncio.wait_for(retry.reaping.wait(), STOP_HANG_S)
        setting.cancel()
        await assert_ends(setting)

        assert setting.cancelled()
        assert stopped.done()
        assert eng.cleanup is None
        restarted = eng._cleanup_retry_task
        assert restarted is not stopped and not restarted.done()
    finally:
        await eng._stop_cleanup_retry()


async def test_set_model_after_a_failed_retry_logs_it_once_and_loads(
    home, fake_stt, monkeypatch, caplog, tmp_path
):
    """A retry that failed before set_model stops it leaves one log record,
    and set_model still loads its model. Before, the stop never read the
    retry's error, which left no trace until shutdown raised it."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)

    def unreadable() -> bool:
        raise OSError("cache unreadable")

    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path),
        is_cached=at_the_retrys_cache_check(unreadable),
    ) as (eng, sock, _workers, _spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(
            lambda: eng._cleanup_retry_task is not None and eng._cleanup_retry_task.done())

        await client.send_json(SET_FAKE_NEW)
        await client.recv_event("model_set", timeout=STOP_HANG_S)

        assert len(retry_failures(caplog, "cache unreadable")) == 1
        assert eng.cleanup is not None and eng.cleanup.model_id == "fake-new"
        client.close()


async def test_set_model_loads_once_a_retry_whose_close_failed_reaped_its_worker(
    home, fake_stt, monkeypatch, caplog, tmp_path
):
    """set_model stops a retry whose close fails before its reap, and loads
    only once the retry's worker has exited or been retired. Before, the
    failure skipped the reap and set_model loaded beside the live worker."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 0.05)
    load = CleanupProcess.load_async
    retry_pids: list[int] = []
    settled_at_load: list[bool] = []

    async def load_as_retry_or_set_model(self, warm_system_prompt=None):
        if retry_pids:
            # set_model's load: the retry's worker must be settled by now.
            settled_at_load.append(exited_or_retired(retry_pids[0]))
            await load(self, warm_system_prompt)
            return
        # Startup's load fails here. The retry's loads, its close is set to
        # fail, and the retry has not yet seen the result.
        await load(self, warm_system_prompt)
        retry_pids.append(self.pid)
        fail_close_before_reap(self)
        await asyncio.sleep(3600)

    monkeypatch.setattr(CleanupProcess, "load_async", load_as_retry_or_set_model)
    async with serve_with_startup_worker(
        monkeypatch, *fail_first_load(tmp_path),
    ) as (eng, sock, _workers, _spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(lambda: retry_pids, timeout_s=15.0)

        await client.send_json(SET_FAKE_NEW)
        await client.recv_event("model_set", timeout=STOP_HANG_S)

        assert settled_at_load == [True]
        assert len(retry_failures(caplog, "recovery failed")) == 1
        assert eng.cleanup is not None and eng.cleanup.model_id == "fake-new"
        client.close()


async def test_set_model_after_shutdown_began_builds_no_worker(home, monkeypatch):
    """set_model whose retry stop ends after shutdown began builds no worker:
    serve()'s close sweep may have run already, and nothing would close it."""
    built: list[str] = []
    monkeypatch.setattr(
        server_mod, "CleanupProcess", lambda model_id, **_kwargs: built.append(model_id))
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    retry = await start_slow_retry(eng, monkeypatch)
    setting = asyncio.create_task(eng._cmd_set_model(dict(SET_FAKE_NEW)))
    await asyncio.wait_for(retry.reaping.wait(), STOP_HANG_S)
    eng.shutdown.set()
    await assert_ends(setting)

    setting.result()
    assert built == []
    assert eng._cleanup_retry_task.done()  # shutdown: no restart either


async def test_set_model_load_shutdown(home, monkeypatch):
    """set_model whose load ends after shutdown began closes the worker it
    loaded rather than publish it: serve()'s close sweep may have run during
    the load, and the worker would outlive shutdown."""
    monkeypatch.setattr(server_mod, "fake_stt_enabled", lambda: False)
    spawned, _ = record_spawns(monkeypatch)
    monkeypatch.setattr(
        server_mod, "CleanupProcess",
        lambda model_id, **kwargs: CleanupProcess(
            model_id, worker_command=fixture_command(), **kwargs))
    loaded = asyncio.Event()
    release = asyncio.Event()
    load = CleanupProcess.load_async

    async def load_then_hold(self, warm_system_prompt=None):
        await load(self, warm_system_prompt)
        loaded.set()
        await release.wait()

    monkeypatch.setattr(CleanupProcess, "load_async", load_then_hold)
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    client = await attach_client(eng)
    setting = asyncio.create_task(eng._cmd_set_model(dict(SET_FAKE_NEW)))
    try:
        await asyncio.wait_for(loaded.wait(), STOP_HANG_S)
        eng.shutdown.set()
        release.set()
        await assert_ends(setting)

        setting.result()
        eng.writer.close()
        assert await events_until_eof(client) == [
            {"event": "error", "message": server_mod.SET_MODEL_SHUTTING_DOWN,
             "command": "set_model", "model": "fake-new", "kind": "cleanup",
             "request_id": None}]
        assert eng.config.cleanup_model != "fake-new"
        assert Config().cleanup_model != "fake-new"  # as saved
        assert eng.cleanup is None
        assert len(spawned) == 1 and exited_or_retired(spawned[0])
    finally:
        client.close()
        kill_workers(pid for pid in spawned if not process_gone(pid))


@pytest.mark.parametrize("cancelled", [False, True],
                         ids=["a close fails", "serve() is cancelled mid-close"])
async def test_shutdown_sweep_closes_both_cleanup_engines(home, monkeypatch, caplog, cancelled):
    """A cleanup close that fails, or a cancel of serve() while one reaps,
    still closes the other engine and runs shutdown to its end (a failure is
    logged; a cancelled serve() ends cancelled). Before, either left the
    loading engine's worker open and skipped the rest of shutdown."""
    caplog.set_level(logging.INFO, logger="velora.server")
    closing = asyncio.Event()
    closed: list[str] = []

    async def close_serving() -> None:
        closed.append("serving")
        closing.set()
        if not cancelled:
            raise RuntimeError("close failed")
        # Reaping. A cancel ends it by raising, as aclose() raises one once
        # its reap is done.
        await asyncio.sleep(3600)

    async def close_loading() -> None:
        closed.append("loading")

    async with serve_without_models(monkeypatch) as (eng, serve_task, _sock):
        eng.cleanup = SimpleNamespace(aclose=close_serving)
        eng._cleanup_loading = SimpleNamespace(aclose=close_loading)
        eng.shutdown.set()
        await asyncio.wait_for(closing.wait(), STOP_HANG_S)
        if cancelled:
            serve_task.cancel()
        await assert_ends(serve_task, SERVE_SHUTDOWN_MAX_S)

        assert serve_task.cancelled() is cancelled
        if not cancelled:
            serve_task.result()
        assert closed == ["serving", "loading"]
        assert "engine shut down" in caplog.text
        assert bool(retry_failures(caplog, "close failed")) is not cancelled


def _fail_model_saves(monkeypatch, config: Config, key: str) -> None:
    """Make `config` fail every save containing `key`, as set_model saves its
    choice, the way a full disk does."""
    save = config.save

    def save_unless_the_model(*, keys: set[str] | None = None) -> None:
        if keys is None or key in keys:
            raise OSError("disk full")
        save(keys=keys)

    monkeypatch.setattr(config, "save", save_unless_the_model)


async def set_model_replies(client: Client, reply: str) -> list[str]:
    """Send set_model and return every model_set/error it gets, in order.
    Adoption is detached from dispatch, so keep the client until `reply`."""
    await client.send_json(SET_FAKE_NEW)
    events = [await client.recv_event(reply)]
    client.writer.write_eof()
    events += await events_until_eof(client)
    return [evt["event"] for evt in events if evt["event"] in {"model_set", "error"}]


async def test_set_model_commits_first(home, fake_stt, monkeypatch, caplog):
    """set_model whose old engine then fails to close still replies that the
    switch succeeded, with the new model saved and serving; the failure is
    only logged, and that close has still reaped the old worker."""
    async with serve_with_startup_worker(
        monkeypatch, load_then_swap=True,
    ) as (eng, sock, _workers, _spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(lambda: eng.cleanup is not None and eng.cleanup.loaded)
        old_pid = eng.cleanup.pid
        fail_close_before_reap(eng.cleanup)

        assert await set_model_replies(client, "model_set") == ["model_set"]
        assert Config().cleanup_model == "fake-new"  # as saved
        assert eng.cleanup is not None and eng.cleanup.model_id == "fake-new"
        assert eng.cleanup.loaded
        assert exited_or_retired(old_pid)
        assert len(retry_failures(caplog, "recovery failed")) == 1
        client.close()


async def test_set_model_save_fails(home, fake_stt, monkeypatch):
    """set_model whose config save fails replies with an error and changes
    nothing live: the old engine keeps serving, the config still names the
    old model, and the new engine's worker is reaped."""
    async with serve_with_startup_worker(
        monkeypatch, load_then_swap=True,
    ) as (eng, sock, _workers, spawned):
        client = await ready_client(sock, setup=True)
        await wait_for(lambda: eng.cleanup is not None and eng.cleanup.loaded)
        old = eng.cleanup
        old_model = eng.config.cleanup_model
        _fail_model_saves(monkeypatch, eng.config, "cleanup_model")

        assert await set_model_replies(client, "error") == ["error"]
        assert eng.cleanup is old and old.loaded
        assert not process_gone(old.pid)
        assert eng.config.cleanup_model == old_model
        assert Config().cleanup_model == old_model  # as saved
        assert len(spawned) == 2 and exited_or_retired(spawned[1])
        client.close()


async def test_stt_save_fails(home, fake_stt, monkeypatch):
    """An STT switch whose config save fails raises, and changes nothing
    live: the old backend keeps serving and the new one is closed."""
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    old = eng.stt
    old_model = eng.config.stt_model
    closed: list[str] = []
    monkeypatch.setattr(
        server_mod, "create_backend",
        lambda model_id, _language: SimpleNamespace(
            model_id=model_id, load=lambda: None,
            close=lambda: closed.append(model_id)))
    _fail_model_saves(monkeypatch, eng.config, "stt_model")

    with pytest.raises(OSError, match="disk full"):
        await eng._cmd_set_model({"cmd": "set_model", "kind": "stt", "model": "fake-stt-new"})

    assert eng.stt is old
    assert closed == ["fake-stt-new"]
    assert eng.config.stt_model == old_model
    assert Config().stt_model == old_model  # as saved


async def test_shutdown_after_publish(home, fake_stt, monkeypatch):
    """set_model whose new engine shutdown's sweep takes while the old one
    closes sends no model_set for an engine the sweep has closed."""
    closing_old = asyncio.Event()
    release_old = asyncio.Event()
    closed: list[str] = []

    async def old_slow_to_close() -> None:
        closing_old.set()
        await release_old.wait()  # reaping the old worker
        closed.append("old")

    async def close_new() -> None:
        closed.append("new")

    monkeypatch.setattr(
        server_mod, "CleanupProcess",
        lambda model_id, **_kwargs: SimpleNamespace(model_id=model_id, aclose=close_new))
    async with serve_without_models(monkeypatch) as (eng, serve_task, _sock):
        eng.cleanup = SimpleNamespace(model_id="fake-old", aclose=old_slow_to_close)
        client = await attach_client(eng)
        setting = asyncio.create_task(eng._cmd_set_model(dict(SET_FAKE_NEW)))
        try:
            await asyncio.wait_for(closing_old.wait(), STOP_HANG_S)
            eng.shutdown.set()
            await asyncio.sleep(0.05)
            assert not serve_task.done()  # Shutdown owns the outstanding reap.
            release_old.set()
            await asyncio.wait_for(serve_task, SERVE_SHUTDOWN_MAX_S)
            with pytest.raises(asyncio.CancelledError):
                await setting
            eng.writer.close()

            assert await events_until_eof(client) == []  # No late model_set.
            assert closed == ["old", "new"]
            assert eng.cleanup is None
        finally:
            release_old.set()
            client.close()


# ---- Action Mode and meeting notes wait for a recovering model ----


def frozen_clock(eng: Engine, now: float = 100.0) -> list[float]:
    """Drive `eng`'s monotonic clock by hand: set `clock[0]` to move it."""
    clock = [now]
    eng._clock = lambda: clock[0]
    return clock


async def test_action_model_wait_covers_a_delayed_recovery(home, monkeypatch):
    """A recovery due after ACTION_MODEL_RECOVERY_WAIT_S (a crash-loop
    backoff, a retired worker's exit) is still a recovery: Action Mode waits
    for the replacement instead of failing."""
    monkeypatch.setattr(server_mod, "ACTION_MODEL_RECOVERY_WAIT_S", 1.0)
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    clock = frozen_clock(eng)
    cleanup = SimpleNamespace(
        loaded=False, unhealthy=False, recovering=True,
        recovery_deadline=clock[0] + 10.0)
    eng.cleanup = cleanup
    waiting = asyncio.create_task(eng._wait_for_action_model_recovery())
    await asyncio.sleep(0.1)

    clock[0] += 5.0  # past the ordinary wait, inside the recovery
    await asyncio.sleep(0.1)
    assert not waiting.done()
    cleanup.loaded = True
    assert await asyncio.wait_for(waiting, 1.0) is True


async def test_action_caps_wait_when_forecast_exceeds_budget(
    home, monkeypatch
):
    monkeypatch.setattr(server_mod, "ACTION_MODEL_RECOVERY_WAIT_S", 0.05)
    monkeypatch.setattr(server_mod, "ACTION_MODEL_RECOVERY_WAIT_MAX_S", 0.3)
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    clock = frozen_clock(eng)
    eng.cleanup = SimpleNamespace(
        loaded=False, unhealthy=False, recovering=True,
        recovery_deadline=clock[0] + 1.0)

    waiting = asyncio.create_task(eng._wait_for_action_model_recovery())
    await asyncio.sleep(0.05)
    assert not waiting.done()  # Forecast alone does not reject a recoverable model.
    clock[0] += 0.3
    assert await asyncio.wait_for(waiting, 1.0) is False


async def test_action_waits_out_a_retired_worker_exit(home, monkeypatch):
    """Action Mode waits for a replacement held back by a retired worker's
    exit. Before, only a crash-loop backoff extended the wait, so the turn
    failed at ACTION_MODEL_RECOVERY_WAIT_S with the replacement still due."""
    # The worker dies EXIT_WAIT_S + 1.2 s after its hard timeout and is retired
    # KILL_REAP_TIMEOUT_S before that: the replacement is due well past the wait.
    deliver_sigkill_late(monkeypatch, 1.2)
    monkeypatch.setattr(server_mod, "ACTION_MODEL_RECOVERY_WAIT_S", 0.2)
    eng = Engine(Config(), parent_pid=None, hard_exit=Mock())
    cleanup = await load_fixture_cleanup(eng, hard_timeout_grace_s=0.05)
    try:
        result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
        assert result.reason == "timeout_hard"
        await wait_for(lambda: bool(cleanup_process_mod._retired_workers))

        assert await eng._wait_for_action_model_recovery() is True
        assert cleanup.loaded
    finally:
        await cleanup.aclose()


class RecoveringNotesCleanup:
    """Notes model whose replacement is due at `recovery_deadline`."""

    unhealthy = False
    recovering = True

    def __init__(self, *, loaded: bool, recovery_deadline: float | None):
        self.loaded = loaded
        self.recovery_deadline = recovery_deadline
        self.calls = 0

    async def cleanup(self, raw, system_prompt, **kwargs):
        self.calls += 1
        return SimpleNamespace(
            applied=True,
            text=json.dumps({
                "summary": "Notes after the recovery.",
                "decisions": [],
                "action_items": [],
            }),
        )

    async def still_recovering(self, raw, system_prompt, **kwargs):
        self.calls += 1
        return SimpleNamespace(applied=False, reason="llm_recovering", text=raw)


async def run_notes(
    eng: Engine,
    meeting_id: str,
    transcript: str = "[00:00] Me: Summarize this after the recovery.",
) -> list[dict]:
    eng._send = AsyncMock()
    eng._meeting_notes_running = True
    await eng._run_meeting_notes({
        "id": f"{meeting_id}-notes", "meeting_id": meeting_id,
        "transcript": transcript,
    })
    return [call.args[0] for call in eng._send.await_args_list]


def notes_ready(sent: list[dict]) -> bool:
    return any(item.get("event") == "meeting_notes_ready" for item in sent)


async def test_meeting_notes_wait_out_a_delayed_recovery(engine, monkeypatch):
    """Notes wait for a replacement due after their own model wait (a
    crash-loop backoff, a retired worker's exit) instead of restarting the
    engine when that wait runs out."""
    eng, _sock = engine
    monkeypatch.setattr(server_mod, "MEETING_NOTES_MODEL_READY_WAIT_S", 0.2)
    cleanup = RecoveringNotesCleanup(
        loaded=False, recovery_deadline=time.monotonic() + 1.0)
    eng.cleanup = cleanup
    asyncio.get_running_loop().call_later(0.6, setattr, cleanup, "loaded", True)

    sent = await run_notes(eng, "m-delayed")

    assert cleanup.calls == 1
    assert not eng.shutdown.is_set()
    assert notes_ready(sent)


async def test_meeting_notes_wait_out_a_recovery_that_starts_mid_call(
    engine, monkeypatch
):
    """A notes call that finds its worker just replaced (a dictation's hard
    timeout, while the call waited its turn) waits for the replacement.
    Before, the notes took it for a lost model and restarted the engine."""
    eng, _sock = engine
    monkeypatch.setattr(server_mod, "MEETING_NOTES_MODEL_READY_WAIT_S", 0.2)
    cleanup = RecoveringNotesCleanup(loaded=True, recovery_deadline=None)
    succeed = cleanup.cleanup

    async def replaced_on_first_call(raw, system_prompt, **kwargs):
        if cleanup.calls:
            return await succeed(raw, system_prompt, **kwargs)
        cleanup.loaded = False
        cleanup.recovery_deadline = time.monotonic() + 1.0
        asyncio.get_running_loop().call_later(0.4, setattr, cleanup, "loaded", True)
        return await cleanup.still_recovering(raw, system_prompt)

    cleanup.cleanup = replaced_on_first_call
    eng.cleanup = cleanup

    sent = await run_notes(eng, "m-mid-call")

    assert cleanup.calls == 2
    assert not eng.shutdown.is_set()
    assert notes_ready(sent)


async def test_meeting_notes_wait_for_a_replacement_loading_after_a_loss(
    engine, monkeypatch
):
    """Notes that meet a replacement still loading after a first worker loss
    (no backoff, no retired worker) wait for it. Before, the real proxy
    reported no recovery_deadline during that load, so the notes gave up
    after their own model wait and restarted the engine."""
    eng, _sock = engine
    monkeypatch.setattr(server_mod, "MEETING_NOTES_MODEL_READY_WAIT_S", 0.2)
    # Every load, the replacement's too, outlasts the notes' own model wait.
    cleanup = await load_fixture_cleanup(eng, "--load-delay", "0.5")
    try:
        await cleanup.cleanup("__crash__", "system")

        sent = await asyncio.wait_for(
            run_notes(eng, "m-reload", transcript="[00:00] Me: __notes__"),
            timeout=15.0,
        )

        assert not eng.shutdown.is_set()
        assert notes_ready(sent)
    finally:
        await cleanup.aclose()


async def test_meeting_notes_stop_retrying_an_overdue_recovery(engine):
    """A model that still answers llm_recovering once its replacement is
    overdue is lost: the notes restart the engine instead of retrying.
    Before, a model stuck recovering was retried with no deadline."""
    eng, _sock = engine
    clock = frozen_clock(eng)
    cleanup = RecoveringNotesCleanup(loaded=True, recovery_deadline=clock[0] + 5.0)

    async def still_recovering(raw, system_prompt, **kwargs):
        clock[0] += 1.0
        return await cleanup.still_recovering(raw, system_prompt)

    cleanup.cleanup = still_recovering
    eng.cleanup = cleanup

    sent = await asyncio.wait_for(run_notes(eng, "m-overdue"), timeout=10.0)

    assert cleanup.calls == 5  # one per clock second until the deadline
    assert eng.shutdown.is_set()
    assert not notes_ready(sent)


async def test_meeting_notes_pace_retries_while_a_recovery_is_due(engine):
    """Retries while a replacement is due pause between calls instead of
    spinning on a proxy that still reports loaded."""
    eng, _sock = engine
    cleanup = RecoveringNotesCleanup(
        loaded=True, recovery_deadline=time.monotonic() + 0.5)
    cleanup.cleanup = cleanup.still_recovering
    eng.cleanup = cleanup

    await asyncio.wait_for(run_notes(eng, "m-paced"), timeout=10.0)

    assert cleanup.calls <= 6  # 0.5 s at no more than one call per 0.1 s


# ---- partials and the stop-time cleanup warm-up ----


async def test_partials_emitted(engine):
    eng, sock = engine
    client = await ready_client(sock)
    await start(client, "s2", {"stream_typing": True})
    partial = await client.recv_event("partial")
    assert partial["session"] == "s2"
    assert "samples" in partial["text"]
    await cancel(client, "s2")
    client.close()


@pytest.fixture
def literal_final(home):
    """A real model-free final while its mode's speculative prefix warms."""
    (home / "snippets.json").write_text(json.dumps({
        "version": 1, "snippets": [{"trigger": "sounds good", "text": "Sounds good."}]}))


class WarmupCleanup:
    """Fake cleanup worker whose prefix warm-up blocks until released.

    ``release`` ends the warm-up; its ``cancel_event`` ends it too, unless
    ``stubborn``. Calls land in ``calls`` in order, so tests can check what
    waited for what. ``task`` is the warm-up task.
    """

    loaded = True
    model_id = "fake-warmup"
    unhealthy = False
    stubborn = False
    task = None

    def __init__(self):
        self.calls = []
        self.started = threading.Event()
        self.release = threading.Event()
        self.cancel_event = None

    async def prepare_prefix(self, candidates, cancel_event=None):
        self.calls.append(("prepare", candidates))
        self.cancel_event = cancel_event
        self.task = asyncio.current_task()
        self.started.set()

        def wait_for_release_or_cancel():
            while not (self.release.is_set() or cancel_event.is_set()):
                self.release.wait(0.01)

        if self.stubborn:
            await asyncio.to_thread(self.release.wait, 5.0)
        else:
            await asyncio.to_thread(wait_for_release_or_cancel)
        self.calls.append(("prepared", cancel_event.is_set()))

    async def cleanup(self, raw, _prompt, **kwargs):
        self.calls.append(("cleanup", kwargs.get("prefix_candidates")))
        if kwargs["cancel_event"].is_set():
            return CleanupResult(raw, False, 0, "cancelled")
        return CleanupResult("Hello world, this is a fake transcript.", True, 3)

    def call_names(self) -> list[str]:
        return [call[0] for call in self.calls]


class StubbornWarmupCleanup(WarmupCleanup):
    """Warm-up that ignores its cancel event and runs until released."""

    stubborn = True

    async def aclose(self):
        self.calls.append(("aclose", self.task is not None and self.task.done()))


async def warmup_client(engine, cleanup=None) -> tuple[Engine, Client, WarmupCleanup]:
    """Connect to `engine` with a WarmupCleanup (or `cleanup`) as its model."""
    eng, sock = engine
    eng.cleanup = cleanup or WarmupCleanup()
    return eng, await ready_client(sock), eng.cleanup


def notes_prefix_candidates(config):
    return formatting.build_prefill_prompt_candidates(
        config,
        bundle_id=NOTES_CONTEXT["bundle_id"],
        app_name=NOTES_CONTEXT["app_name"],
        explicit_mode=None,
        entities=NOTES_CONTEXT["entities"],
    )


async def test_recording_never_runs_cleanup_prefill_against_live_stt(engine):
    eng, client, cleanup = await warmup_client(engine)
    cleanup.release.set()  # nothing here waits on the warm-up
    await start(client, "no-prefill-race", NOTES_CONTEXT)
    await wait_for(lambda: eng.session is not None
                   and eng.session.stt_processed_samples == len(AUDIO))
    assert eng.session.last_raw_partial
    assert cleanup.calls == []

    await client.send_json({"cmd": "stop", "session": "no-prefill-race"})
    final = await client.recv_event("final")

    assert final["text"] == "Hello world, this is a fake transcript."
    assert final["cleanup_applied"] is True
    # The only preparation is the stop-time warm-up, which starts after the
    # live stream has ended.
    assert cleanup.call_names().count("prepare") == 1
    assert cleanup.unhealthy is False
    assert not eng.shutdown.is_set()
    client.close()


async def test_stop_warms_cleanup_beside_stt_finalize(engine, monkeypatch):
    """The cleanup warm-up overlaps STT finalize, and cleanup waits for it.

    stop ─► STT finalize ───────────────► cleanup ─► final
       └──► prepare_prefix (warm-up) ───┘
    """
    eng, client, cleanup = await warmup_client(engine)

    # STT finalize holds until the warm-up has started, then lets the warm-up
    # run past it: cleanup must still wait for the warm-up to finish.
    finalize = eng.stt.finalize
    overlapped = []

    def finalize_beside_warmup():
        overlapped.append(cleanup.started.wait(timeout=1.0))
        threading.Timer(0.2, cleanup.release.set).start()
        return finalize()

    monkeypatch.setattr(eng.stt, "finalize", finalize_beside_warmup)
    final = await dictate(client, "warm", NOTES_CONTEXT)

    expected = notes_prefix_candidates(eng.config)
    assert expected
    assert overlapped == [True]
    assert cleanup.calls == [
        ("prepare", expected),
        ("prepared", False),
        ("cleanup", expected),
    ]
    assert final["cleanup_applied"] is True
    client.close()


async def test_stalled_cleanup_warmup_is_cancelled_before_cleanup(engine, monkeypatch):
    """A warm-up past its wait budget is cancelled; the final is not held."""
    monkeypatch.setattr(server_mod, "CLEANUP_WARMUP_WAIT_S", 0.05)
    _eng, client, cleanup = await warmup_client(engine)

    final = await dictate(client, "stall", NOTES_CONTEXT, timeout=2.0)

    assert final["cleanup_applied"] is True
    assert cleanup.cancel_event is not None and cleanup.cancel_event.is_set()
    assert cleanup.call_names() == ["prepare", "prepared", "cleanup"]
    client.close()


async def test_short_prose_final_uses_cleanup_after_warmup(engine, monkeypatch):
    """Two words that are no snippet still go to the model, once it is warm."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "sounds good")
    _eng, client, cleanup = await warmup_client(engine)
    await speak(client, "short-model", NOTES_CONTEXT)
    await asyncio.to_thread(cleanup.started.wait, 1.0)
    cleanup.release.set()
    final = await client.recv_event("final")
    assert final["cleanup_applied"] is True
    assert cleanup.call_names() == ["prepare", "prepared", "cleanup"]
    client.close()


async def test_snippet_final_does_not_wait_for_cleanup_warmup(engine, monkeypatch, literal_final):
    """A final that skips the model is not held, and its warm-up is cancelled."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "sounds good")
    eng, client, cleanup = await warmup_client(engine)

    final = await dictate(client, "short", NOTES_CONTEXT, timeout=1.0)

    assert final["cleanup_applied"] is False
    assert cleanup.started.is_set()
    await wait_for(lambda: ("prepared", True) in cleanup.calls, timeout_s=1.0)
    assert cleanup.calls == [("prepare", notes_prefix_candidates(eng.config)), ("prepared", True)]
    client.close()


async def test_slow_cleanup_warmup_delays_cleanup_without_a_replacement(
    engine, monkeypatch
):
    """A warm-up that ignores cancel but finishes only delays cleanup.

    The old waits (0.1 s, cancel, 0.1 s, then the 0.1 s queue timeout here)
    gave up on a 0.6 s warm-up: raw text, and a healthy worker replaced.
    """
    eng, sock = engine
    monkeypatch.setattr(server_mod, "CLEANUP_WARMUP_WAIT_S", 0.1)
    cleanup = await load_fixture_cleanup(eng, "--prefix-delay", "0.6", queue_timeout_s=0.1)
    pid = cleanup.pid
    client = await ready_client(sock)

    final = await dictate(client, "slow", NOTES_CONTEXT)

    assert final["cleanup_applied"] is True
    assert cleanup.loaded and cleanup.pid == pid
    client.close()


async def test_wedged_cleanup_warmup_gives_raw_after_the_budget_and_one_replacement(
    engine, monkeypatch, caplog
):
    """Only a warm-up that outlives the cleanup's whole budget costs the final.

    The cleanup waits its own budget (1.5 s timeout + 0.1 s grace here), then
    returns raw at once, not after the worker's 2 s queue timeout, and retires
    the worker once. The retirement fails the wedged warm-up's request, so its
    own watchdog never retires a second worker.
    """
    eng, sock = engine
    monkeypatch.setattr(server_mod, "CLEANUP_WARMUP_WAIT_S", 0.1)
    monkeypatch.setattr(server_mod, "HARD_TIMEOUT_GRACE_S", 0.1)
    cleanup = await load_fixture_cleanup(eng, "--hang-prefix", queue_timeout_s=2.0)
    pid = cleanup.pid
    client = await ready_client(sock)

    final = await dictate(client, "wedged", NOTES_CONTEXT)

    budget_ms = server_mod.adaptive_timeout_ms(final["raw"]) + 100
    assert final["cleanup_applied"] is False
    assert budget_ms - 20 <= final["cleanup_wall_ms"] < budget_ms + 1000
    await wait_for(lambda: cleanup.loaded and cleanup.pid not in (None, pid))
    replacements = [
        record.getMessage()
        for record in caplog.records
        if record.getMessage().startswith("replacing cleanup worker")
    ]
    assert replacements == ["replacing cleanup worker asynchronously reason=timeout_queue"]
    client.close()


async def test_cancel_during_the_warmup_wait_lets_the_next_start_through(
    engine, monkeypatch, literal_final
):
    """Cancelling a final that waits on the warm-up frees the engine at once.
    The wait held the finalize for up to 4 s, so the next start got "busy
    finalizing the previous dictation"."""
    _eng, client, cleanup = await warmup_client(engine)

    await speak(client, "first", NOTES_CONTEXT)
    # The transcript goes out just before formatting waits on the warm-up.
    await client.recv_event("transcript")
    await cancel(client, "first", timeout=1.0)

    # The next final skips the model, so it does not wait on its own warm-up.
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "sounds good")
    final = await dictate(client, "next", NOTES_CONTEXT, timeout=1.0)

    assert final["session"] == "next"
    await wait_for(lambda: cleanup.calls.count(("prepared", True)) == 2, timeout_s=1.0)
    client.close()


async def test_next_start_waits_for_a_warmup_that_outlived_its_final(
    engine, monkeypatch, literal_final
):
    """A new dictation starts with the cleanup worker free: the snippet final
    skips the model and cancels its warm-up, which ignores the cancel, and the
    next start waits for it rather than record beside it."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "sounds good")
    eng, client, cleanup = await warmup_client(engine, StubbornWarmupCleanup())
    start_session = eng.stt.start_session
    warmup_running_at_start = []

    def record_start():
        warmup_running_at_start.append(
            cleanup.task is not None and not cleanup.task.done())
        start_session()

    monkeypatch.setattr(eng.stt, "start_session", record_start)

    await dictate(client, "short", NOTES_CONTEXT, timeout=1.0)
    threading.Timer(0.2, cleanup.release.set).start()
    await dictate(client, "next", timeout=2.0)

    assert warmup_running_at_start == [False, False]
    client.close()


async def test_shutdown_waits_for_a_running_cleanup_warmup(engine, monkeypatch, literal_final):
    """Shutdown cancels a running warm-up and waits for it before closing."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "sounds good")
    eng, client, cleanup = await warmup_client(engine, StubbornWarmupCleanup())

    await dictate(client, "short", NOTES_CONTEXT, timeout=1.0)
    client.close()
    threading.Timer(0.2, cleanup.release.set).start()
    eng.shutdown.set()
    await wait_for(lambda: cleanup.calls[-1][0] == "aclose", timeout_s=3.0)

    assert cleanup.calls[-2:] == [("prepared", True), ("aclose", True)]


async def test_failed_cleanup_warmup_start_still_delivers_the_final(
    engine, monkeypatch
):
    """The warm-up is an optimization: its failure never costs the final."""
    build = formatting.build_prefill_prompt_candidates
    builds = []

    def fail_first_build(*args, **kwargs):
        builds.append(args)
        if len(builds) == 1:
            raise RuntimeError("injected warm-up failure")
        return build(*args, **kwargs)

    monkeypatch.setattr(formatting, "build_prefill_prompt_candidates", fail_first_build)
    _eng, client, cleanup = await warmup_client(engine)

    final = await dictate(client, "s", NOTES_CONTEXT, timeout=2.0)

    assert final["cleanup_applied"] is True
    assert cleanup.call_names() == ["cleanup"]
    client.close()


HINDI_TRANSCRIPT = "नमस्ते दुनिया यह एक छोटा परीक्षण है"


async def test_romanize_final_does_not_wait_for_the_cleanup_warmup(
    engine, monkeypatch
):
    """Romanization uses its own prompt, so the warm-up is cancelled at once.
    The Latin preview could not predict the romanize final, which used to
    wait CLEANUP_WARMUP_WAIT_S for a warm-up it cannot use."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", HINDI_TRANSCRIPT)
    eng, client, cleanup = await warmup_client(engine)
    eng.config.data["romanize_output"] = True

    final = await dictate(client, "hi", NOTES_CONTEXT, timeout=1.0)

    assert final["cleanup_applied"] is True
    await wait_for(lambda: ("prepared", True) in cleanup.calls, timeout_s=1.0)
    assert sorted(cleanup.call_names()) == ["cleanup", "prepare", "prepared"]
    client.close()


async def test_romanize_preview_starts_no_cleanup_warmup(engine, monkeypatch):
    """A non-Latin preview under romanize predicts a final the warm-up can't serve."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", HINDI_TRANSCRIPT)
    eng, client, cleanup = await warmup_client(engine)
    eng.config.data["romanize_output"] = True
    monkeypatch.setattr(eng.stt, "feed_chunk", lambda _chunk: HINDI_TRANSCRIPT)

    final = await dictate(client, "hi", NOTES_CONTEXT, timeout=1.0)

    assert final["cleanup_applied"] is True
    assert cleanup.call_names() == ["cleanup"]
    client.close()


# ---- cancel, final acknowledgement and audio recovery ----


async def test_cancel_discards(engine):
    eng, sock = engine
    client = await ready_client(sock)
    await start(client, "s3")
    await cancel(client, "s3")

    # no transcript/final should arrive; a ping must be answered next
    await ping(client, next_event=True)

    # engine is idle again: a fresh session works end to end
    final = await dictate(client, "s4", {"bundle_id": "com.googlecode.iterm2"})
    assert final["session"] == "s4"
    assert final["mode"] == "Terminal"
    client.close()


async def test_cancel_final_audio(engine, monkeypatch):
    eng, sock = engine
    formatting_started = asyncio.Event()
    release_formatting = asyncio.Event()
    spool_deleted = asyncio.Event()
    discard = eng.audio.discard_active

    def discard_and_signal(spool):
        discard(spool)
        spool_deleted.set()

    monkeypatch.setattr(eng.audio, "discard_active", discard_and_signal)

    async def delayed_formatting(*_args, **_kwargs):
        formatting_started.set()
        await release_formatting.wait()
        return "cancel me", "Default", 0, False, "test"

    monkeypatch.setattr(eng, "_apply_formatting", delayed_formatting)
    client = await ready_client(sock)
    try:
        await speak(client, "cancel-finalizing")
        await asyncio.wait_for(formatting_started.wait(), 2)

        await client.send_json({"cmd": "cancel", "session": "cancel-finalizing"})
        spool = eng.audio.active_dir / "cancel-finalizing.pcm16.part"
        await asyncio.wait_for(spool_deleted.wait(), 2)
        assert not spool.exists()
        assert not (eng.config.audio_dir / eng.audio.name_for("cancel-finalizing")).exists()

        release_formatting.set()
        cancelled = await client.recv_event("cancelled", timeout=2)
        assert cancelled["session"] == "cancel-finalizing"
        await ping(client)
    finally:
        release_formatting.set()
        client.close()


async def test_final_ack_reader_free(engine, monkeypatch):
    eng, sock = engine
    client = await ready_client(sock)
    final = await dictate(client, "durable-final")
    assert final["session"] == "durable-final"

    archive = eng._final_archives["durable-final"]
    assert await asyncio.wait_for(archive, 2) is True
    spool = eng.audio.active_dir / "durable-final.pcm16.part"
    assert spool.is_file()

    held = asyncio.get_running_loop().create_future()
    eng._final_archives["durable-final"] = held
    removed = 0
    unlink = eng.audio.ack_interrupted

    def remove(session):
        nonlocal removed
        removed += 1
        return unlink(session)

    monkeypatch.setattr(eng.audio, "ack_interrupted", remove)
    try:
        await client.send_json({"cmd": "ack_final", "session": "durable-final"})
        await client.send_json({"cmd": "ack_final", "session": "durable-final"})
        await ping(client, timeout=1)
        await start(client, "live", chunks=0)
        await cancel(client, "live", timeout=1)
        ack = eng._final_ack_tasks["durable-final"]
        held.set_result(True)
        await asyncio.wait_for(ack, 2)
        assert removed == 1 and not spool.exists()
    finally:
        if not held.done():
            held.set_result(False)
        client.close()


async def test_automatic_recoveries_run_serially(engine, monkeypatch):
    eng, sock = engine
    first_started = threading.Event()
    release_first = threading.Event()
    calls = 0

    def delayed_first(*_args):
        nonlocal calls
        calls += 1
        if calls == 1:
            first_started.set()
            assert release_first.wait(2)
        return f"recovered {calls}"

    monkeypatch.setattr(server_mod, "transcribe_clip", delayed_first)
    first_audio = eng.audio.save("recovery-one", AUDIO)
    second_audio = eng.audio.save("recovery-two", AUDIO)
    assert first_audio is not None and second_audio is not None
    client = await ready_client(sock)
    try:
        await client.send_json({
            "cmd": "reprocess", "audio": first_audio, "id": 51, "recovery": True})
        await wait_for(first_started.is_set, timeout_s=1.0)
        await client.send_json({
            "cmd": "reprocess", "audio": second_audio, "id": 52, "recovery": True})
        release_first.set()

        recovered = {
            (await client.recv_event("reprocessed"))["id"],
            (await client.recv_event("reprocessed"))["id"],
        }
        assert recovered == {51, 52}
        assert calls == 2
    finally:
        release_first.set()
        client.close()


async def test_cancel_after_final_before_history_ack_discards_audio(engine):
    eng, sock = engine
    client = await ready_client(sock)
    await dictate(client, "cancel-after-final")
    assert await eng._final_archives["cancel-after-final"] is True

    await cancel(client, "cancel-after-final")
    assert not (eng.audio.active_dir / "cancel-after-final.pcm16.part").exists()
    assert not (eng.config.audio_dir / eng.audio.name_for("cancel-after-final")).exists()
    client.close()


async def test_failed_final_archive_keeps_recovery_spool(engine, monkeypatch):
    eng, sock = engine
    monkeypatch.setattr(eng.audio, "recover_interrupted", lambda _sessions: [])
    client = await ready_client(sock)
    await dictate(client, "archive-failed")
    assert await eng._final_archives["archive-failed"] is False

    await client.send_json({"cmd": "ack_final", "session": "archive-failed"})
    await ping(client)
    assert (eng.audio.active_dir / "archive-failed.pcm16.part").is_file()
    client.close()


# ---- an unhealthy cleanup worker restarts the engine ----


async def test_cancel_sends_confirmation_then_restarts_unhealthy_cleanup(engine):
    eng, sock = engine
    cleanup = SimpleNamespace(loaded=True, model_id="fake-unhealthy", unhealthy=False)
    eng.cleanup = cleanup
    client = await ready_client(sock)
    await start(client, "cancel-poisoned")
    await ping(client)
    assert eng._start_task is not None
    await asyncio.wait_for(eng._start_task, 2)
    cleanup.unhealthy = True

    await cancel(client, "cancel-poisoned")
    await asyncio.wait_for(eng.shutdown.wait(), 2)
    await restart_exit(eng)
    client.close()


async def test_detached_reap_failure_restarts_engine_without_another_request(
    engine,
    monkeypatch,
):
    eng, _sock = engine
    cleanup = CleanupProcess(
        "fake",
        on_unhealthy=eng._queue_cleanup_unhealthy_restart,
    )
    eng.cleanup = cleanup

    async def delayed_failed_reap():
        await asyncio.sleep(0.02)
        cleanup.loaded = False
        cleanup._mark_unhealthy()

    monkeypatch.setattr(cleanup, "_stop_worker", delayed_failed_reap)
    cleanup._schedule_replacement("test_failed_reap")

    await wait_for(eng.shutdown.is_set, timeout_s=1.0)
    assert cleanup.unhealthy is True
    await restart_exit(eng)
    await cleanup.aclose()


async def test_unhealthy_notification_waits_for_active_dictation_fallback(engine):
    eng, sock = engine
    cleanup = CleanupProcess(
        "fake",
        on_unhealthy=eng._queue_cleanup_unhealthy_restart,
    )
    eng.cleanup = cleanup
    client = await ready_client(sock)

    await start(client, "defer-unhealthy")
    await wait_for(lambda: eng.session is not None, timeout_s=1.0)
    cleanup._mark_unhealthy()
    await asyncio.sleep(server_mod.CLEANUP_RESTART_GRACE_S + 0.02)
    assert not eng.shutdown.is_set()
    eng._hard_exit.assert_not_called()

    await cancel(client, "defer-unhealthy")
    assert eng.shutdown.is_set()
    await restart_exit(eng)

    client.close()
    await cleanup.aclose()


async def test_cleanup_restart_waits_for_pending_audio_archive(engine):
    eng, _sock = engine
    release = asyncio.Event()
    eng.cleanup = SimpleNamespace(unhealthy=True)

    archive = asyncio.create_task(release.wait())
    eng._archive_tasks.add(archive)
    archive.add_done_callback(eng._archive_tasks.discard)

    assert eng._restart_if_cleanup_unhealthy() is True
    await asyncio.sleep(server_mod.CLEANUP_RESTART_GRACE_S + 0.01)
    eng._hard_exit.assert_not_called()

    release.set()
    await archive
    await restart_exit(eng)


async def test_cleanup_restart_keeps_loop_independent_exit_backstop(engine, monkeypatch):
    eng, _sock = engine
    eng.cleanup = SimpleNamespace(unhealthy=True)
    monkeypatch.setattr(server_mod, "CLEANUP_RESTART_GRACE_S", 0.01)
    monkeypatch.setattr(server_mod, "CLEANUP_RESTART_ARCHIVE_GRACE_S", 0.01)

    assert eng._restart_if_cleanup_unhealthy() is True
    assert eng._cleanup_restart_task is not None
    eng._cleanup_restart_task.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await eng._cleanup_restart_task
    # The backstop is a daemon thread, so wait for it to finish rather than
    # sleeping a fixed interval that thread scheduling can overrun.
    timer = eng._cleanup_restart_timer
    assert timer is not None
    await asyncio.to_thread(timer.join, 5)
    assert not timer.is_alive()

    eng._hard_exit.assert_called_once_with(server_mod.CLEANUP_RESTART_EXIT_CODE)


# ---- wire protocol, session ownership and config ----


async def test_malformed_frames_get_error_not_crash(engine):
    eng, sock = engine
    client = await ready_client(sock)
    hostile = {
        "bad JSON payload": protocol.encode_frame(protocol.FRAME_JSON, b"{not json"),
        "unknown frame type": protocol.encode_frame(0x7F, b"\x00\x01"),
        "unknown command": protocol.encode_json({"cmd": "warp_drive"}),
        "stop with no session": protocol.encode_json({"cmd": "stop", "session": "nope"}),
    }
    for what, frame in hostile.items():
        client.writer.write(frame)
        await client.writer.drain()
        assert (await client.recv())["event"] == "error", what

    await ping(client, next_event=True)  # engine still healthy
    client.close()


async def test_shutdown_rejects_new_sessions_on_an_existing_connection(engine):
    eng, sock = engine
    client = await ready_client(sock)

    eng.shutdown.set()
    await start(client, "doomed", chunks=0)

    evt = await client.recv()
    assert evt["event"] == "error"
    assert evt["session"] == "doomed"
    assert "shutting down" in evt["message"]
    assert eng.session is None
    client.close()


def test_engine_starts_on_the_recommendation_when_the_saved_speech_model_was_removed(home, fake_stt):
    """Startup acquires `self.stt.model_id` through the same download job as a
    first run, so a migrated user simply downloads the new default."""
    home.mkdir(parents=True, exist_ok=True)
    (home / "config.json").write_text(json.dumps({
        "stt_model": "ConwayResearch/Underdog-Bark-3.0", "language_scope": "english"}))
    eng = Engine(Config(), parent_pid=None)
    assert eng.stt.model_id == server_mod.models.COHERE_NANO_MODEL


async def test_reprocess_refuses_a_removed_speech_model(engine):
    eng, sock = engine
    client = await ready_client(sock)
    audio = eng.audio.save("removed-model", AUDIO)
    await client.send_json({"cmd": "reprocess", "audio": audio, "id": 7,
                            "stt_model": "ConwayResearch/Underdog-Bark-3.0"})
    failed = await client.recv_event("reprocess_failed")
    assert failed["id"] == 7 and failed["code"] == "invalid_arguments"
    assert eng._reprocess_backend is None
    client.close()


async def test_status_and_reload_config_propagates_language(engine, home):
    eng, sock = engine
    assert eng.config.language == "auto"
    client = await ready_client(sock)
    await client.send_json({"cmd": "status"})
    status = await client.recv_event("status")
    assert status["state"] == "idle"
    assert any(m["id"] == "mlx-community/parakeet-tdt-0.6b-v3" for m in status["models"])

    (home / "config.json").write_text(json.dumps({"language": "de"}))
    await client.send_json({"cmd": "reload_config"})
    assert (await client.recv())["event"] == "config_reloaded"
    assert eng.config.language == "de"
    assert eng.stt.language == "de"  # FakeBackend mirrors the whisper attribute
    client.close()


class FakeWriter:
    """Stands in for an asyncio.StreamWriter in ownership unit tests."""

    def __init__(self) -> None:
        self.closed = False

    def write(self, data: bytes) -> None:
        pass

    async def drain(self) -> None:
        pass

    def close(self) -> None:
        self.closed = True


async def test_displaced_client_cleanup_keeps_new_session(home, fake_stt):
    """A displaced old handler's cleanup must not abort the new client's session."""
    eng = Engine(Config(), parent_pid=None)
    eng.stt_ready.set()
    w_old, w_new = FakeWriter(), FakeWriter()

    eng.writer = w_old
    await eng._cmd_start({"session": "s-old", "context": {}})
    assert eng.session is not None and eng.session.owner is w_old

    # new client connects and starts its own session
    eng.writer = w_new
    await eng._cmd_start({"session": "s-new", "context": {}})
    assert eng.session.id == "s-new" and eng.session.owner is w_new

    # old handler's finally runs late: must NOT discard the new session
    await eng._client_cleanup(w_old)
    assert eng.session is not None and eng.session.id == "s-new"
    assert w_old.closed

    # the owning connection's cleanup does abort it
    await eng._client_cleanup(w_new)
    assert eng.session is None


async def test_second_client_cannot_displace_active_session(engine):
    """An extra local client is rejected while the app's dictation completes."""
    eng, sock = engine
    a = await ready_client(sock)
    await start(a, "s1")
    await wait_for(lambda: eng.session is not None, timeout_s=2.0)

    b = await connect(sock)
    assert await b.recv() == {
        "event": "error",
        "message": "Engine already has an active client",
        "fatal": True,
    }
    assert eng.session is not None and eng.session.id == "s1"

    await a.send_json({"cmd": "stop", "session": "s1"})
    final = await a.recv_event("final")
    assert final["session"] == "s1"
    a.close()
    b.close()


# ---- live preview and the audio queue ----


def install_blocking_preview(eng, monkeypatch):
    """Give FakeBackend Whisper's request/decode surface with a held decode."""
    pending = []
    decode_started = threading.Event()
    release_decode = threading.Event()
    stats = {"active": 0, "max_active": 0, "calls": 0}
    lock = threading.Lock()

    def feed_chunk(chunk):
        eng.stt.samples += len(chunk)
        pending[:] = [f"preview-{eng.stt.samples}"]  # coalesce to latest
        return None

    def take_preview_request():
        return pending.pop() if pending else None

    def decode_preview(_request):
        with lock:
            stats["active"] += 1
            stats["calls"] += 1
            stats["max_active"] = max(stats["max_active"], stats["active"])
        decode_started.set()
        release_decode.wait(5)
        with lock:
            stats["active"] -= 1
        return "early words"

    monkeypatch.setattr(eng.stt, "feed_chunk", feed_chunk)
    monkeypatch.setattr(eng.stt, "take_preview_request", take_preview_request, raising=False)
    monkeypatch.setattr(eng.stt, "decode_preview", decode_preview, raising=False)
    monkeypatch.setattr(eng.stt, "discard_preview_request", pending.clear, raising=False)
    return decode_started, release_decode, stats


async def test_preview_decode_does_not_block_socket_ingest(engine, monkeypatch):
    eng, sock = engine
    decode_started, release_decode, stats = install_blocking_preview(eng, monkeypatch)
    client = await ready_client(sock)
    try:
        await start(client, "preview-live", {"stream_typing": True})
        assert await asyncio.to_thread(decode_started.wait, 2)

        # Preview owns the single model thread, but socket dispatch must still
        # accept the next frame and answer control traffic immediately.
        await client.send_audio(AUDIO)
        await ping(client)
        assert eng.session is not None
        assert eng.session.samples == len(AUDIO) * 2
        assert eng.stt.samples == len(AUDIO)  # second feed waits, ingest does not

        release_decode.set()
        partial = await client.recv_event("partial")
        assert partial["text"] == "early words"
        await client.send_json({"cmd": "stop", "session": "preview-live"})
        final = await client.recv_event("final")
        assert final["text"] == FAKE_TEXT + "."
        assert stats["max_active"] == 1
    finally:
        release_decode.set()
        client.close()


async def test_stop_discards_inflight_preview_result_before_final(engine, monkeypatch):
    eng, sock = engine
    decode_started, release_decode, _stats = install_blocking_preview(eng, monkeypatch)
    client = await ready_client(sock)
    try:
        await start(client, "preview-stop")
        assert await asyncio.to_thread(decode_started.wait, 2)
        await client.send_json({"cmd": "stop", "session": "preview-stop"})
        await wait_for(lambda: eng.session is None, timeout_s=1.0)

        release_decode.set()
        events = []
        while not events or events[-1].get("event") != "final":
            events.append(await client.recv())

        names = [event.get("event") for event in events]
        assert "partial" not in names
        assert names.index("transcript") < names.index("final")
        assert events[-1]["text"] == FAKE_TEXT + "."
    finally:
        release_decode.set()
        client.close()


async def test_full_queue_keeps_audio(engine, monkeypatch):
    eng, sock = engine
    feed_started = threading.Event()
    release = threading.Event()
    frames_seen = [0]

    def stuck_feed(chunk):  # simulate STT far below realtime
        feed_started.set()
        release.wait(10)
        frames_seen[0] += 1
        return None

    monkeypatch.setattr(eng.stt, "feed_chunk", stuck_feed)
    client = await ready_client(sock)
    try:
        # The command reader accepts every frame while STT is blocked.
        # Ping fences those writes without releasing the decoder.
        await start(client, "s-of")
        assert await asyncio.to_thread(feed_started.wait, 2)
        session = eng.session
        assert session is not None
        for _ in range(4):
            await client.send_audio(AUDIO)
        await ping(client, timeout=2)
        assert eng.session is session and not session.cancelled
        assert session.samples == AUDIO.size * 5

        release.set()
        for _ in range(7):
            await client.send_audio(AUDIO)
        await client.send_json({"cmd": "stop", "session": "s-of"})
        assert (await client.recv_event("final"))["session"] == "s-of"
        assert frames_seen[0] == 12
        spool = eng.config.audio_dir / ".active" / "s-of.pcm16.part"
        assert spool.stat().st_size == AUDIO.size * 2 * frames_seen[0]
    finally:
        release.set()
        client.close()


async def test_auto_stop_at_max_duration(engine):
    eng, sock = engine
    eng.config.data["max_recording_s"] = 0.05  # 800 samples at 16 kHz
    client = await ready_client(sock)
    await start(client, "s-cap")  # 1600 samples > cap → auto-finalize, no stop sent

    auto_stop = await client.recv_event("recording_auto_stopped")
    assert auto_stop["session"] == "s-cap"
    assert auto_stop["limit_s"] == 0.05
    assert auto_stop["duration_s"] == 0.05
    transcript = await client.recv_event("transcript")
    assert transcript["session"] == "s-cap"
    final = await client.recv_event("final")
    assert final["session"] == "s-cap"
    assert final["auto_stopped"] is True
    assert final["text"] == FAKE_TEXT + "."
    assert eng.session is None
    client.close()


def test_whisper_language_mapping(monkeypatch):
    monkeypatch.delenv("VELORA_FAKE_STT", raising=False)
    from velora_engine.models import TRANSCRIBE_CPP_Q8_MODEL
    from velora_engine.stt import (
        TranscribeCppWhisperBackend,
        WhisperBackend,
        create_backend,
        whisper_language,
    )

    for unset in ("auto", "AUTO", "", None):
        assert whisper_language(unset) is None
    assert whisper_language(" de ") == "de"

    backend = create_backend("mlx-community/whisper-large-v3-turbo", "de")
    assert isinstance(backend, WhisperBackend)
    assert backend.language == "de"
    # parakeet is English-only: language is ignored (no attribute consumed)
    parakeet = create_backend("mlx-community/parakeet-tdt-0.6b-v2", "de")
    assert not isinstance(parakeet, WhisperBackend)

    accelerated = create_backend(TRANSCRIBE_CPP_Q8_MODEL, "hi")
    assert isinstance(accelerated, TranscribeCppWhisperBackend)
    assert accelerated.language == "hi"


def test_velora_home_created_private(config):
    assert (config.home.stat().st_mode & 0o777) == 0o700


# ---- what reaches the cleanup model ----


class CapturingCleanup:
    """A loaded cleanup model that echoes its input and records (raw, prompt)."""

    loaded = True
    model_id = "fake-capture"

    def __init__(self):
        self.seen = []

    async def cleanup(self, raw, prompt, **_kwargs):
        self.seen.append((raw, prompt))
        return CleanupResult(raw, True, 1)


async def test_screen_context_entities_reach_cleanup_without_regex_tags(engine, monkeypatch):
    """Screen spelling hints reach the model; its output is not tag-rewritten."""
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "please fix the bug in tag authCheck now")
    eng, sock = engine
    eng.cleanup = CapturingCleanup()
    client = await ready_client(sock)

    final = await dictate(client, "sc1", {
        "bundle_id": "com.todesktop.230313mzl4w4u92",  # Cursor → Code
        "app_name": "Cursor", "mode": None,
        "entities": [{"type": "file", "value": "authCheck.ts"}],
    }, chunks=6)

    assert final["session"] == "sc1"
    raw, prompt = eng.cleanup.seen[0]
    assert "authCheck.ts" in prompt
    assert "tag authCheck" in raw
    assert final["text"] == "please fix the bug in tag authCheck now"
    client.close()


async def test_apply_formatting_passes_converted_text_to_llm(engine):
    # The original regression: _apply_formatting sent RAW text to the model,
    # so spoken break commands survived as literal words. The model must get
    # gate.text with breaks encoded as the ⏎ transport marker.
    eng, _sock = engine
    eng.cleanup = CapturingCleanup()
    text, _mode, _ms, applied, _reason = await eng._apply_formatting(
        "point one is speed. now a new line. point two is privacy and it matters",
        bundle_id="com.apple.Notes",
        app_name="Notes",
        explicit_mode=None,
    )
    sent, _prompt = eng.cleanup.seen[0]
    assert "new line" not in sent.lower()
    assert "⏎" in sent
    assert applied and "\n" in text


# ---- the native LFM3 cleanup model ----


class _NativeRuntimeFake:
    """Stands in for the GPU worker; echoes the transcript as clean text."""

    def __init__(self, package):
        self.package = package
        self.loaded = False
        self.unhealthy = False
        self.pid = None
        self.ready = {}
        self.calls = []

    async def load(self, cancel_event=None):
        self.loaded = True
        return {}

    async def generate(self, system, user, **kwargs):
        self.calls.append((system, user, kwargs))
        try:
            text = json.loads(user)["transcript"]
        except (ValueError, KeyError, TypeError):
            text = user
        return {"event": "result", "status": "eos", "text": text,
                "elapsed_ms": 1, "prompt_tokens": [1], "output_tokens": [2]}

    async def aclose(self):
        self.loaded = False


@pytest.fixture
def native_lfm3(monkeypatch):
    from velora_engine import native_cleanup

    package = SimpleNamespace()
    monkeypatch.setattr(server_mod, "discover_package", lambda home: package)
    monkeypatch.setattr(native_cleanup, "NativeRuntime", _NativeRuntimeFake)
    return package


async def test_selecting_lfm3_fast_downloads_and_adopts_native(
        engine, native_lfm3, monkeypatch):
    """Switching to LFM3 reaps the old MLX worker before the ack and serves
    through the native router; switching back retires native."""
    from velora_engine.native_cleanup import NativeCleanupRouter

    eng, sock = engine
    lfm3 = server_mod.models.NATIVE_LFM3_MODEL

    def new_cleanup(model_id: str, **kwargs) -> CleanupProcess:
        return CleanupProcess(model_id, worker_command=fixture_command(), **kwargs)

    old = new_cleanup("fake-old")
    await old.load_async("warm prompt")
    old_pid = old.pid
    eng.cleanup = old
    monkeypatch.setattr(server_mod, "CleanupProcess", new_cleanup)
    monkeypatch.setattr(server_mod, "fake_stt_enabled", lambda: False)
    ensured = []
    ensure = eng._downloads.ensure

    async def recorded(model_id, kind):
        ensured.append((model_id, kind))
        return await ensure(model_id, kind)

    monkeypatch.setattr(eng._downloads, "ensure", recorded)
    client = await ready_client(sock)
    await client.send_json({"cmd": "set_model", "kind": "cleanup", "model": lfm3})
    assert (await client.recv_event("model_set"))["model"] == lfm3
    assert ensured == [(lfm3, "cleanup")]  # its pinned GGUF uses the coordinator
    router = eng.cleanup
    assert isinstance(router, NativeCleanupRouter)
    assert router.native_enabled and router.loaded and router.model_id == lfm3
    assert process_gone(old_pid)
    saved = Config(eng.config.home)
    assert saved.cleanup_model == lfm3
    raw = "Please send the revised report tomorrow morning."
    text, _mode, _ms, applied, _reason = await eng._apply_formatting(raw, None, "TextEdit", "Default")
    assert applied and text == raw and router.runtime.calls
    # Choosing an MLX model returns to standard cleanup and retires native.
    await client.send_json(SET_FAKE_NEW)
    assert (await client.recv_event("model_set"))["model"] == "fake-new"
    assert isinstance(eng.cleanup, CleanupProcess) and eng.cleanup.loaded
    assert not router.runtime.loaded
    client.close()


async def test_new_cleanup_process_treats_lfm3_as_native_by_identity(engine, monkeypatch):
    from velora_engine.native_cleanup import NativeCleanupRouter

    eng, _sock = engine
    lfm3 = server_mod.models.NATIVE_LFM3_MODEL
    monkeypatch.setattr(server_mod, "discover_package", lambda home: None)
    with pytest.raises(RuntimeError, match="unavailable"):
        eng._new_cleanup_process(lfm3)
    assert isinstance(eng._new_cleanup_process("fake-quality"), CleanupProcess)
    monkeypatch.setattr(server_mod, "discover_package", lambda home: SimpleNamespace())
    owner = eng._new_cleanup_process(lfm3)
    assert isinstance(owner, NativeCleanupRouter) and owner.native_enabled
    await owner.aclose()
