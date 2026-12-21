"""Recovery server contracts over framed sockets and controlled local loaders."""
import asyncio
import json
import shutil
import sys
import tempfile
import threading
from pathlib import Path
from types import MethodType, SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from velora_engine import protocol
from velora_engine.cleanup_process import LOAD_TIMEOUT_S, CleanupProcess
from velora_engine.config import Config
from velora_engine.downloads import DownloadCoordinator, DownloadError, DownloadResult
from velora_engine.server import Engine
from velora_engine.stt import FakeBackend
import velora_engine.server as server

DISK_FULL = {"category": "disk", "code": "disk_full",
             "message": "Free disk space.", "retryable": False}


@pytest.fixture
async def recovery(home, monkeypatch, tmp_path):
    coordinator = DownloadCoordinator(cache_root=tmp_path)
    transfer = asyncio.Event()
    failures = set()
    calls = []

    async def once(entry, restart):
        model = entry.item["model"]
        calls.append((model, restart))
        await transfer.wait()
        if model in failures:
            raise DownloadError(dict(DISK_FULL))
        return DownloadResult(str(tmp_path), "a" * 40, entry.item["attempt"])

    monkeypatch.setattr(coordinator, "_once", once)
    monkeypatch.setattr(server, "DownloadCoordinator", lambda: coordinator)
    monkeypatch.setattr(server, "fake_stt_enabled", lambda: False)
    monkeypatch.setattr(server.models, "is_cached", lambda model: True)
    monkeypatch.setattr(server.models, "remove_from_cache", lambda model: 0)
    backends = []

    def backend(model, language):
        item = FakeBackend(model, language)
        item.load = Mock()
        item.close = Mock()
        backends.append(item)
        return item

    monkeypatch.setattr(server, "create_backend", backend)
    config = Config()
    config.data.update(cleanup_enabled=False, save_audio=False)
    config.save()
    engine = Engine(config, hard_exit=Mock())
    yield SimpleNamespace(engine=engine, coordinator=coordinator, transfer=transfer,
                         failures=failures, calls=calls, backends=backends)
    engine.shutdown.set()
    await coordinator.close()
    for job in engine._model_jobs.values():
        job.cancel()
    await asyncio.gather(*engine._model_jobs.values(), return_exceptions=True)
    engine._stt_executor.shutdown(wait=True)


class _Client:
    def __init__(self, reader, writer):
        self.reader, self.writer = reader, writer

    async def send(self, **msg):
        self.writer.write(protocol.encode_json(msg))
        await self.writer.drain()

    async def recv(self, timeout=1):
        kind, payload = await asyncio.wait_for(protocol.read_frame(self.reader), timeout)
        assert kind == protocol.FRAME_JSON
        return json.loads(payload)

    async def event(self, name, timeout=1):
        while True:
            event = await self.recv(timeout)
            if event["event"] == name:
                return event

    async def ping(self):
        """Fence: the engine has dispatched every command sent before this."""
        await self.send(cmd="ping")
        await self.event("pong")

    async def reply(self, timeout=1):
        """The next frame that is not a download snapshot."""
        while True:
            event = await self.recv(timeout)
            if event["event"] != "download_status":
                return event

    async def selection(self, request_id):
        """The model_set or error that answers `request_id`."""
        while True:
            event = await self.recv()
            if event["event"] in ("model_set", "error") and event.get("request_id") == request_id:
                return event

    async def failed(self):
        """The snapshot in which the first listed download has failed."""
        while True:
            snapshot = await self.event("download_status")
            if snapshot["downloads"] and snapshot["downloads"][0]["state"] == "failed":
                return snapshot


@pytest.fixture
async def socket_engine(recovery):
    root = Path(tempfile.mkdtemp(prefix="velora-r-"))
    sock = root / "e.sock"
    task = asyncio.create_task(recovery.engine.serve(sock))
    while not sock.exists():
        await asyncio.sleep(.001)
    yield sock
    recovery.engine.shutdown.set()
    await asyncio.wait_for(task, 3)
    shutil.rmtree(root)


@pytest.fixture
def connect(socket_engine):
    """Open clients on the engine socket; every one is closed at teardown.

    Teardown is synchronous on purpose: the event loop must not turn between a
    test's last statement and the close, or late engine work would settle first.
    """
    clients = []

    async def open_client():
        clients.append(_Client(*await asyncio.open_unix_connection(str(socket_engine))))
        return clients[-1]

    yield open_client
    for client in clients:
        client.writer.close()


@pytest.fixture
async def client(recovery, connect):
    """A client of an engine whose speech model is ready; `.ready` is that event."""
    recovery.transfer.set()
    item = await connect()
    item.ready = await item.event("ready")
    return item


@pytest.fixture
def slow_loads(recovery, monkeypatch):
    """Call to block backend loads, of one model or all, until `finish` is set."""
    entered, finish = threading.Event(), threading.Event()
    factory = server.create_backend

    def install(only=None):
        def slow(model, language):
            backend = factory(model, language)
            if only in (None, model):
                backend.load.side_effect = lambda: (entered.set(), finish.wait(2))
            return backend

        monkeypatch.setattr(server, "create_backend", slow)
        return entered, finish

    yield install
    finish.set()


async def _until(condition, timeout=None):
    async with asyncio.timeout(timeout):
        while not condition():
            await asyncio.sleep(.001)


async def _disconnect(recovery, client, timeout=None):
    client.writer.close()
    await client.writer.wait_closed()
    await _until(lambda: recovery.engine.writer is None, timeout)


def _selection_loaders(monkeypatch, kind, failure=None):
    """Record each primary load's model, for either kind; `failure` names the
    stage, construct or load, that raises instead."""
    loads = []

    def loaded(model):
        if failure == "load":
            raise RuntimeError("private load failure")
        loads.append(model)

    if kind == "cleanup":
        def cleanup(model, **kwargs):
            if failure == "construct":
                raise RuntimeError("private constructor failure")
            return SimpleNamespace(model_id=model, loaded=True, aclose=AsyncMock(),
                                   load_async=AsyncMock(side_effect=lambda prompt: loaded(model)))
        monkeypatch.setattr(server, "CleanupProcess", cleanup)
    else:
        factory = server.create_backend

        def speech(model, language):
            if failure == "construct":
                raise RuntimeError("private constructor failure")
            backend = factory(model, language)
            backend.load.side_effect = lambda: loaded(model)
            return backend
        monkeypatch.setattr(server, "create_backend", speech)
    return loads


def _pause_after_reply(recovery, monkeypatch, request_id):
    """Hold the engine's reply drain once `request_id`'s frame is sent, until `release`."""
    send = recovery.engine._send
    replying, release = asyncio.Event(), asyncio.Event()

    async def delayed(event):
        await send(event)
        if event.get("request_id") == request_id:
            replying.set()
            await release.wait()

    monkeypatch.setattr(recovery.engine, "_send", delayed)
    return replying, release


async def test_pre_ready_responsive(recovery, connect):
    client = await connect()
    assert (await client.recv())["event"] == "download_status"
    await client.ping()
    await client.send(cmd="status")
    assert (await client.event("status"))["stt_ready"] is False
    await client.send(cmd="start", session="early")
    assert "speech" in (await client.event("error"))["message"]
    await client.send(cmd="cancel", session="early")
    await client.ping()
    recovery.transfer.set()
    await client.event("ready")


async def test_startup_failure_recovers_once(recovery, connect):
    # A failed startup download leaves the engine serving, and duplicate
    # recovery commands for that attempt start one replacement transfer.
    model = recovery.engine.stt.model_id
    recovery.failures.add(model)
    recovery.transfer.set()
    client = await connect()
    item = (await client.failed())["downloads"][0]
    assert not recovery.engine.shutdown.is_set()
    recovery.failures.clear()
    await client.send(cmd="restart_download", model=model, kind="stt", attempt=item["attempt"])
    await client.send(cmd="retry_download", model=model, kind="stt", attempt=item["attempt"])
    await client.event("ready")
    assert recovery.engine.stt_ready.is_set()
    assert recovery.calls == [(model, False), (model, True)]


async def test_stale_retry_snapshot(recovery, client):
    await client.send(cmd="retry_download", model=recovery.engine.stt.model_id,
                      kind="stt", attempt="stale")
    error = await client.event("error")
    assert error["error"]["code"] == "stale_download_attempt"
    assert (await client.event("download_status"))["snapshot"] is True
    await client.ping()


async def test_cold_edit_phases_and_budget(recovery, monkeypatch):
    # A cold edit announces loading, then inference, each with its own stall
    # budget: forty-five seconds loading plus sixteen seconds inference must not
    # share the app's old forty-five-second whole-operation deadline.
    now, events = [0.0], []
    monkeypatch.setattr(server.time, "perf_counter", lambda: now[0])

    async def send(event):
        events.append((now[0], event))

    async def load(**kwargs):
        assert events[-1][1]["phase"] == "loading"
        now[0] += 44.9
        return True

    async def infer(*args, **kwargs):
        assert events[-1][1]["phase"] == "inference"
        assert kwargs["timeout_ms"] == 16_000
        now[0] += 16.0
        return SimpleNamespace(text="Changed", applied=True, reason="")

    recovery.engine._send = send
    recovery.engine.cleanup = SimpleNamespace(loaded=False, ensure_loaded=load, cleanup=infer)
    await recovery.engine._run_edit_text({"id": "cold-edit"}, "a" * 2000, "Shorten")
    phases = [(stamp, event) for stamp, event in events if event["event"] == "edit_phase"]
    assert [event["phase"] for _, event in phases] == ["loading", "inference"]
    assert all(set(event) == {"event", "id", "phase", "stall_after_s"} for _, event in phases)
    assert phases[0][1]["stall_after_s"] >= LOAD_TIMEOUT_S
    assert phases[1][1]["stall_after_s"] < phases[0][1]["stall_after_s"]
    assert phases[1][0] + phases[1][1]["stall_after_s"] > now[0]
    assert now[0] > 45
    assert events[-1][1]["event"] == "edited"


@pytest.mark.parametrize("case", ["recovers", "deadline", "cancelled"])
async def test_action_model_recovery_wait(recovery, monkeypatch, case):
    engine = recovery.engine
    now = [100.0]
    engine._clock = lambda: now[0]
    # The forecast (205) is past the cap (100 + ACTION_MODEL_RECOVERY_WAIT_MAX_S).
    cleanup = engine.cleanup = SimpleNamespace(loaded=False, unhealthy=False,
                                               recovery_deadline=205.0)
    sleeps = []

    async def sleep(delay):
        sleeps.append(delay)
        now[0] += 1
        if case == "recovers":
            cleanup.loaded = True
        elif case == "deadline":
            cleanup.recovery_deadline += 1  # Progress cannot extend total wait.
        else:
            engine._action_cancel.set()

    monkeypatch.setattr(server.asyncio, "sleep", sleep)
    assert await engine._wait_for_action_model_recovery() is (case == "recovers")
    if case == "deadline":
        assert now[0] == 100 + server.ACTION_MODEL_RECOVERY_WAIT_MAX_S
    else:
        assert len(sleeps) == 1


@pytest.mark.parametrize("outcome", ["ready", "failed"])
async def test_reconnect_snapshot(recovery, connect, outcome):
    # A reconnecting app is sent the authoritative snapshot first: a ready model
    # then announces ready, a failed one is still actionable.
    if outcome == "failed":
        recovery.failures.add(recovery.engine.stt.model_id)
    recovery.transfer.set()
    first = await connect()
    if outcome == "ready":
        assert (await first.recv())["event"] == "download_status"
        await first.event("ready")
    else:
        snapshot = await first.failed()
    await _disconnect(recovery, first)
    second = await connect()
    reconnect = await second.recv()
    assert reconnect["event"] == "download_status"
    assert reconnect["engine_id"] == recovery.coordinator.snapshot()["engine_id"]
    assert reconnect["downloads"][0]["state"] == outcome
    if outcome == "ready":
        assert (await second.recv())["event"] == "ready"
    else:
        assert reconnect["downloads"] == snapshot["downloads"]
        assert reconnect["downloads"][0]["retry_allowed"]
        await second.ping()


async def test_idle_download_no_copy(recovery, monkeypatch):
    # Repeated publication without a mutation must reuse the sent sequence,
    # avoiding detached snapshot allocation even while a model is listed.
    coordinator = recovery.coordinator
    coordinator._new_entry("example/model", "stt")
    engine = recovery.engine
    engine._send = AsyncMock()
    await engine._publish_downloads()
    snapshot = Mock(wraps=coordinator.snapshot)
    monkeypatch.setattr(coordinator, "snapshot", snapshot)

    for _ in range(10):
        await engine._publish_downloads()

    snapshot.assert_not_called()
    assert engine._send.call_count == 1


async def test_download_watch_idle(recovery, monkeypatch):
    # Watch once, then remain blocked until a mutation; background download
    # monitoring must not wake ten times each second on an idle engine.
    engine = recovery.engine
    engine._send = AsyncMock()
    publish = AsyncMock(wraps=engine._publish_downloads)
    monkeypatch.setattr(engine, "_publish_downloads", publish)
    watch = asyncio.create_task(engine._watch_downloads())
    try:
        await asyncio.sleep(.25)
        assert publish.call_count == 1
    finally:
        watch.cancel()
        await asyncio.gather(watch, return_exceptions=True)


async def test_download_watch_mutations(recovery, monkeypatch):
    # A new entry and a later state change must wake the watch immediately,
    # including a mutation that arrives while its previous send is blocked.
    engine = recovery.engine
    snapshots = []
    sending, release, ready = asyncio.Event(), asyncio.Event(), asyncio.Event()

    async def send(event):
        snapshots.append(event)
        if event["downloads"] and event["downloads"][0]["state"] == "queued":
            sending.set()
            await release.wait()
        if event["downloads"] and event["downloads"][0]["state"] == "failed":
            ready.set()

    monkeypatch.setattr(engine, "_send", send)
    watch = asyncio.create_task(engine._watch_downloads())
    try:
        await asyncio.sleep(0)
        entry = recovery.coordinator._new_entry("example/model", "stt")
        await asyncio.wait_for(sending.wait(), 1)
        await recovery.coordinator.mark_failed(
            "example/model", "stt", entry.item["attempt"], DISK_FULL)
        release.set()
        await asyncio.wait_for(ready.wait(), 1)
        assert [event["sequence"] for event in snapshots] == [0, 1, 2]
    finally:
        release.set()
        watch.cancel()
        await asyncio.gather(watch, return_exceptions=True)


async def test_download_watch_paces_bytes(recovery, monkeypatch):
    # A fast link reports bytes on every network read: a real 1.6 GB speech
    # download sent the app ~2,500 full snapshots a second, and the Models
    # pane froze on "Connecting to the model engine…". Byte-only progress
    # publishes at most once per interval and still ends on the latest
    # bytes; a state change wakes the paced watch at once.
    interval = .5
    monkeypatch.setattr(server, "_DOWNLOAD_PROGRESS_S", interval)
    engine = recovery.engine
    coordinator = recovery.coordinator
    snapshots = []

    async def send(event):
        snapshots.append(event)

    monkeypatch.setattr(engine, "_send", send)
    entry = coordinator._new_entry("example/model", "stt")
    coordinator._update(entry, state="downloading")
    watch = asyncio.create_task(engine._watch_downloads())
    try:
        await asyncio.sleep(0)
        for received in range(1, 1001):
            coordinator._update(entry, state="downloading",
                                bytes_received=received, bytes_total=2000)
            await asyncio.sleep(0)

        # Every byte count was a mutation; at most a few full snapshots leave.
        async def latest_bytes():
            while not snapshots or snapshots[-1]["downloads"][0]["bytes_received"] != 1000:
                await asyncio.sleep(.01)

        await asyncio.wait_for(latest_bytes(), interval * 4)
        assert len(snapshots) <= 3

        # The watch is pacing after that publish; a failure must not wait it out.
        published = len(snapshots)
        await coordinator.mark_failed("example/model", "stt", entry.item["attempt"], DISK_FULL)

        async def failed():
            while len(snapshots) == published:
                await asyncio.sleep(.01)

        await asyncio.wait_for(failed(), interval / 2)
        assert snapshots[-1]["downloads"][0]["state"] == "failed"
    finally:
        watch.cancel()
        await asyncio.gather(watch, return_exceptions=True)


@pytest.mark.parametrize("failure", ["load", "save", "cache"])
async def test_switch_failure_retains(recovery, monkeypatch, failure):
    engine = recovery.engine
    recovery.transfer.set()
    await engine._queue_model_job(engine.stt.model_id, "stt")
    old, old_model = engine.stt, engine.config.stt_model
    if failure == "load":
        factory = server.create_backend

        def broken(model, language):
            item = factory(model, language)
            item.load.side_effect = RuntimeError("secret signed url")
            return item

        monkeypatch.setattr(server, "create_backend", broken)
    elif failure == "save":
        monkeypatch.setattr(engine.config, "save", Mock(side_effect=OSError("full disk")))
    else:
        monkeypatch.setattr(server.models, "is_cached", lambda model: False)
    await engine._queue_model_job("example/new", "stt")
    assert engine.stt is old
    assert engine.config.stt_model == old_model
    assert Config().stt_model == old_model
    item = recovery.coordinator.snapshot()["downloads"][-1]
    assert item["state"] == "failed"
    assert item["active_model"] == old_model
    assert "secret" not in json.dumps(item)
    if failure == "cache":
        assert len(recovery.backends) == 2  # No backend load can fetch behind coordinator.


async def test_duplicate_jobs(recovery):
    recovery.transfer.set()
    engine = recovery.engine
    task = engine._queue_model_job("example/new", "stt")
    assert engine._queue_model_job("example/new", "stt") is task
    await task
    item = recovery.coordinator.snapshot()["downloads"][0]
    await engine._cmd_download_retry({"cmd": "retry_download", "model": "example/new",
                                      "kind": "stt", "attempt": item["attempt"]})
    await asyncio.sleep(.01)
    assert recovery.calls == [("example/new", False)]
    assert len(recovery.backends) == 2


async def test_switch_keeps_old_model_until_idle(recovery, connect):
    # A switch neither blocks the socket nor replaces the serving model early:
    # a dictation starts during the transfer and keeps the old model to its end.
    recovery.transfer.set()
    client = await connect()
    await client.event("ready")
    old = recovery.engine.stt
    recovery.transfer.clear()
    await client.send(cmd="set_model", model="example/new", kind="stt")
    await client.send(cmd="start", session="old-model", context={})
    await _until(lambda: recovery.engine.session is not None)
    recovery.transfer.set()
    await asyncio.sleep(.03)
    assert recovery.engine.stt is old  # Ready bytes cannot interrupt the session.
    await client.send(cmd="cancel", session="old-model")
    await client.event("cancelled")
    await client.event("model_set")
    assert recovery.engine.stt.model_id == "example/new"
    assert recovery.engine.config.stt_model == "example/new"
    # The backend sees a verified path only during load, not on the wire.
    assert recovery.backends[-1].model_id == "example/new"


async def test_stt_timeout_quarantine(recovery, monkeypatch, slow_loads):
    engine = recovery.engine
    recovery.transfer.set()
    entered, settle = slow_loads()
    monkeypatch.setattr(server, "_STT_LOAD_S", .02)
    task = engine._queue_model_job(engine.stt.model_id, "stt")
    await _until(entered.is_set)
    await _until(lambda: recovery.coordinator.snapshot()["downloads"][0]["state"] == "failed")
    assert not engine.stt_ready.is_set()
    item = recovery.coordinator.snapshot()["downloads"][0]
    await engine._cmd_download_retry({"cmd": "retry_download", "model": item["model"],
                                      "kind": "stt", "attempt": item["attempt"]})
    assert recovery.coordinator.snapshot()["downloads"][0]["attempt"] == item["attempt"]
    assert len(recovery.calls) == 1
    settle.set()
    await task
    assert not engine.stt_ready.is_set()  # A late successful load is never adopted.
    assert not engine._stt_pending


async def test_local_identity_load(recovery, monkeypatch):
    engine = recovery.engine
    recovery.transfer.set()
    observed = []
    logical = engine.stt.model_id
    factory = server.create_backend

    def checked(model, language):
        backend = factory(model, language)
        backend.load.side_effect = lambda: observed.append(backend.model_id)
        return backend

    monkeypatch.setattr(server, "create_backend", checked)
    await engine._queue_model_job(logical, "stt")
    assert observed == [str(recovery.coordinator._root)]  # Verified result path.
    assert engine.stt.model_id == logical
    assert engine.config.stt_model == logical


async def test_optional_writing_failure(recovery, connect):
    engine = recovery.engine
    engine.config.data["cleanup_enabled"] = True
    engine.config.save()
    recovery.failures.add(engine.config.cleanup_model)
    recovery.transfer.set()
    client = await connect()
    await client.event("ready")
    await client.event("setup_complete")
    snapshot = recovery.coordinator.snapshot()
    assert engine.stt_ready.is_set()
    assert snapshot["downloads"][-1]["state"] == "failed"
    assert engine.cleanup is None
    assert engine._cleanup_retry_task is None  # Disk failure needs an explicit action.


async def test_generation_recheck(recovery, slow_loads):
    engine = recovery.engine
    recovery.transfer.set()
    await engine._queue_model_job(engine.stt.model_id, "stt")
    entered, settle = slow_loads(only="example/first")
    first = engine._queue_model_job("example/first", "stt")
    await _until(entered.is_set)
    second = engine._queue_model_job("example/second", "stt")
    settle.set()
    await asyncio.gather(first, second)
    assert engine.stt.model_id == "example/second"
    items = recovery.coordinator.snapshot()["downloads"]
    assert items[1]["state"] == "failed"
    assert items[2]["state"] == "ready"
    assert recovery.backends[2].close.call_count == 1


async def test_shutdown_reaps_transfer(recovery, monkeypatch, socket_engine):
    coordinator = recovery.coordinator
    monkeypatch.setattr(coordinator, "_once", MethodType(DownloadCoordinator._once, coordinator))
    monkeypatch.setattr(coordinator, "_command", lambda entry, restart: [
        sys.executable, "-u", "-c", "import time; time.sleep(600)"])
    recovery.transfer.set()
    recovery.engine._queue_model_job("example/worker", "stt")
    await _until(lambda: ("example/worker", "stt") in coordinator._entries)
    entry = coordinator._entries[("example/worker", "stt")]
    await _until(lambda: entry.process is not None)
    process = entry.process
    recovery.engine.shutdown.set()
    await _until(lambda: coordinator._closed)
    await _until(lambda: process.returncode is not None)


async def test_retry_reap_keeps_reader_live(recovery, monkeypatch, connect):
    # The socket stays responsive while a retry waits on the old worker's reap;
    # the retry then recovers the failed startup download.
    model = recovery.engine.stt.model_id
    recovery.failures.add(model)
    recovery.transfer.set()
    client = await connect()
    item = (await client.failed())["downloads"][0]
    began, finish = asyncio.Event(), asyncio.Event()
    retry = recovery.coordinator.retry

    async def slow(*args, **kwargs):
        began.set()
        await finish.wait()
        return await retry(*args, **kwargs)

    monkeypatch.setattr(recovery.coordinator, "retry", slow)
    recovery.failures.clear()
    await client.send(cmd="retry_download", model=model, kind="stt", attempt=item["attempt"])
    await began.wait()
    await client.ping()
    await client.send(cmd="download_status")
    await client.event("download_status")
    finish.set()
    await client.event("ready")
    assert recovery.calls == [(model, False), (model, False)]


async def test_edit_loading_cancel_phase(recovery):
    events = []
    engine = recovery.engine
    engine._send = AsyncMock(side_effect=events.append)

    async def cancel(**kwargs):
        kwargs["cancel_event"].set()
        return False

    engine.cleanup = SimpleNamespace(loaded=False, ensure_loaded=cancel)
    await engine._run_edit_text({"id": "cancel-edit"}, "Original", "Shorten")
    assert [event["event"] for event in events] == ["edit_phase", "edit_failed"]
    assert events[-1]["code"] == "cancelled"


async def test_pre_ready_identity(recovery, connect, slow_loads):
    logical = recovery.engine.stt.model_id
    entered, finish = slow_loads()
    # Current startup path also uses the already-constructed backend.
    recovery.engine.stt.load.side_effect = lambda: (entered.set(), finish.wait(2))
    recovery.transfer.set()
    client = await connect()
    await _until(entered.is_set)
    await client.send(cmd="status")
    assert (await client.event("status"))["stt_model"] == logical
    finish.set()


async def test_shutdown_stt_settle(recovery, socket_engine, slow_loads):
    entered, finish = slow_loads()
    recovery.transfer.set()
    await _until(entered.is_set)
    recovery.engine.shutdown.set()
    await asyncio.sleep(.03)
    assert recovery.engine._stt_pending  # Shutdown cannot claim thread cancellation.
    finish.set()
    await _until(lambda: not recovery.engine._stt_pending)
    assert not recovery.engine.stt_ready.is_set()


async def test_explicit_local_model(recovery, monkeypatch, tmp_path):
    # Explicit paths retain the existing trust rule; a Hub-only cache probe
    # cannot reject a coordinator-accepted local model.
    monkeypatch.setattr(server.models, "is_cached", lambda model: False)
    recovery.transfer.set()
    local = tmp_path / "local-model"
    local.mkdir()
    await recovery.engine._queue_model_job(str(local), "stt")
    assert recovery.engine.stt_ready.is_set()
    assert recovery.engine.stt.model_id == str(local)


# Either failure leaves the old writing model serving; either command recovers.
@pytest.mark.parametrize("failure,command", [("transfer", "retry_download"),
                                             ("load", "restart_download")])
async def test_cleanup_switch_recovery(recovery, monkeypatch, command, failure):
    engine = recovery.engine
    engine.config.data.update(cleanup_enabled=True, cleanup_model="example/cleanup-a")
    engine.config.save()
    old = SimpleNamespace(model_id="example/cleanup-a", loaded=True,
                          load_async=AsyncMock(), aclose=AsyncMock())
    attempts = []

    def candidate(model, **kwargs):
        if model == old.model_id:
            return old

        async def load(prompt):
            if failure == "load" and len(attempts) == 1:
                raise RuntimeError("first load failed")

        item = SimpleNamespace(model_id=model, loaded=True,
                               load_async=load, aclose=AsyncMock())
        attempts.append(item)
        return item

    monkeypatch.setattr(engine, "_new_cleanup_process", candidate)
    recovery.transfer.set()
    await engine._cmd_set_model({"model": old.model_id, "kind": "cleanup"})
    if failure == "transfer":
        recovery.failures.add("example/cleanup-b")
    error = DownloadError if failure == "transfer" else RuntimeError
    with pytest.raises(error):
        await engine._cmd_set_model({"model": "example/cleanup-b", "kind": "cleanup"})
    assert engine.cleanup is old
    assert engine.config.cleanup_model == "example/cleanup-a"
    item = recovery.coordinator.snapshot()["downloads"][-1]
    assert item["active_model"] == old.model_id
    recovery.failures.clear()
    await engine._cmd_download_retry({"cmd": command, "model": item["model"],
                                      "kind": "cleanup", "attempt": item["attempt"]})
    await engine._model_jobs[(item["model"], "cleanup")]
    assert engine.cleanup is attempts[-1]
    assert engine.config.cleanup_model == "example/cleanup-b"
    item = recovery.coordinator.snapshot()["downloads"][-1]
    assert item["state"] == "ready"
    assert item["active_model"] == "example/cleanup-b"
    old.aclose.assert_awaited_once()
    assert recovery.calls == [("example/cleanup-a", False), ("example/cleanup-b", False),
                              ("example/cleanup-b", command == "restart_download")]


async def test_same_model_latest_selection(recovery, slow_loads):
    # A, B, then A again without request IDs while A loads: one transfer of A,
    # one bare model_set, and no error for the superseded selections.
    engine = recovery.engine
    events = []
    engine._send = AsyncMock(side_effect=events.append)
    entered, finish = slow_loads(only="example/a")
    recovery.transfer.set()
    for index, model in enumerate(("example/a", "example/b", "example/a")):
        await engine._cmd_set_model({"model": model, "kind": "stt"}, wait=False)
        if index == 0:
            await _until(entered.is_set)
        await asyncio.sleep(.001)
    finish.set()
    await asyncio.gather(*engine._adoption_jobs)
    assert engine.stt.model_id == "example/a"
    assert engine.config.stt_model == "example/a"
    assert [event for event in events if event["event"] == "model_set"] == [
        {"event": "model_set", "model": "example/a", "kind": "stt"}]
    assert not [event for event in events if event["event"] == "error"]
    assert recovery.calls.count(("example/a", False)) == 1
    assert recovery.coordinator.snapshot()["downloads"][0]["state"] == "ready"


@pytest.mark.parametrize("command,event", [
    ("meeting_transcribe", "meeting_transcribe_failed"),
    ("meeting_notes", "meeting_notes_failed"),
    ("transcribe_file", "transcribe_failed"),
    ("reprocess", "reprocess_failed"),
    ("edit_text", "edit_failed"),
    ("action_start", "action_failed"),
    ("action_observe", "action_failed"),
    ("start", "error"),
])
async def test_adoption_terminal_events(recovery, client, slow_loads, command, event):
    if not client.ready["setup_complete"]:
        await client.event("setup_complete")
    entered, finish = slow_loads()
    await client.send(cmd="set_model", model="example/switch", kind="stt")
    await _until(entered.is_set)
    await client.send(cmd=command, id="busy-job", meeting_id="meeting-1",
                      speaker="them", session="busy-session")
    rejected = await client.reply()
    assert rejected["event"] == event
    if command == "start":
        assert rejected["session"] == "busy-session"
    else:
        assert rejected["id"] == "busy-job"
        assert "busy" in rejected["error"]
    if command != "start" and command != "transcribe_file":
        assert rejected["code"] == "busy"
    if command.startswith("meeting_"):
        assert rejected["meeting_id"] == "meeting-1"
    if command == "meeting_transcribe":
        assert rejected["speaker"] == "them"
    await client.ping()
    finish.set()


@pytest.mark.parametrize("pending", [False, True])
async def test_pre_ready_cleanup_selection(recovery, connect, monkeypatch, pending):
    engine = recovery.engine
    engine.config.data.update(cleanup_enabled=True, cleanup_model="example/cleanup-a")
    engine.config.save()
    selected = SimpleNamespace(model_id="example/cleanup-b", loaded=True,
                               load_async=AsyncMock(), aclose=AsyncMock())
    factory = Mock(return_value=selected)
    monkeypatch.setattr(engine, "_new_cleanup_process", factory)
    cleanup_transfer = asyncio.Event()
    if not pending:
        cleanup_transfer.set()
    once = recovery.coordinator._once

    async def gated(entry, restart):
        if entry.item["kind"] == "cleanup":
            await cleanup_transfer.wait()
            return DownloadResult(str(recovery.coordinator._root), None, entry.item["attempt"])
        return await once(entry, restart)

    monkeypatch.setattr(recovery.coordinator, "_once", gated)
    client = await connect()
    await client.send(cmd="set_model", model="example/cleanup-b", kind="cleanup")
    accepted = {"event": "model_set", "model": "example/cleanup-b", "kind": "cleanup"}
    if not pending:
        assert await client.event("model_set") == accepted
    else:
        await _until(lambda: ("example/cleanup-b", "cleanup") in recovery.coordinator._entries)
    recovery.transfer.set()
    await client.event("ready")
    cleanup_transfer.set()
    if pending:
        assert await client.event("model_set") == accepted
    await _until(lambda: engine.setup_complete)
    assert engine.cleanup is selected
    assert engine.config.cleanup_model == "example/cleanup-b"
    factory.assert_called_once_with("example/cleanup-b",
                                    local_model_path=str(recovery.coordinator._root))
    selected.load_async.assert_awaited_once()
    selected.aclose.assert_not_awaited()
    items = [item for item in recovery.coordinator.snapshot()["downloads"] if item["kind"] == "cleanup"]
    assert [(item["model"], item["state"]) for item in items] == [("example/cleanup-b", "ready")]


@pytest.fixture
def cleanup_sources(recovery, monkeypatch):
    # Capture the production constructor seam, keeping loads small and local.
    workers = []

    def construct(model, **kwargs):
        item = SimpleNamespace(model_id=model, loaded=True, kwargs=kwargs,
                               load_async=AsyncMock(), aclose=AsyncMock())
        workers.append(item)
        return item

    monkeypatch.setattr(server, "CleanupProcess", construct)
    recovery.engine.config.data.update(cleanup_enabled=True, cleanup_model="example/cleanup-a")
    recovery.engine.config.save()
    return workers


async def test_cleanup_verified_startup(recovery, cleanup_sources, connect, monkeypatch):
    # STT ready -> cleanup transfer pending -> verified source -> proxy -> ready.
    gate = asyncio.Event()
    once = recovery.coordinator._once

    async def gated(entry, restart):
        if entry.item["kind"] == "cleanup":
            await gate.wait()
        return await once(entry, restart)

    monkeypatch.setattr(recovery.coordinator, "_once", gated)
    recovery.transfer.set()
    client = await connect()
    await client.event("ready")
    assert cleanup_sources == []  # No unverified ID-only placeholder.
    gate.set()
    await client.event("setup_complete")
    assert len(cleanup_sources) == 1
    worker = cleanup_sources[0]
    assert worker.kwargs["local_model_path"] == str(recovery.coordinator._root)
    assert worker.model_id == recovery.engine.config.cleanup_model
    snapshot = recovery.coordinator.snapshot()
    assert snapshot["downloads"][-1]["active_model"] == worker.model_id


async def test_cleanup_verified_retry(recovery, cleanup_sources, monkeypatch):
    # Background retry must use the same verified source as explicit selection:
    # for a model not yet listed, and again for one whose download is ready.
    # The two-second idle wait is not under test: keep one poll of it.
    monkeypatch.setattr(server, "CLEANUP_RETRY_IDLE_S", .02)
    monkeypatch.setattr(server, "CLEANUP_RETRY_IDLE_POLL_S", .01)
    recovery.transfer.set()
    for loads in (1, 2):
        recovery.engine.cleanup = None
        assert await recovery.engine._retry_cleanup_attempt(1)
        assert len(cleanup_sources) == loads
        assert cleanup_sources[-1].kwargs["local_model_path"] == str(recovery.coordinator._root)
        assert recovery.engine.cleanup is cleanup_sources[-1]


@pytest.mark.parametrize("failure", [None, "load", "construct"])
async def test_aux_adoption_snapshot(recovery, client, connect, monkeypatch, failure):
    # Auxiliary adoption publishes ready/failed without replacing the primary.
    engine = recovery.engine
    primary = engine.stt
    _selection_loaders(monkeypatch, "stt", failure)
    if failure:
        with pytest.raises(RuntimeError):
            await engine._stt_for_reprocess("example/aux", "en")
    else:
        backend = await engine._stt_for_reprocess("example/aux", "en")
        assert engine._reprocess_backend is backend
        assert backend.model_id == "example/aux"
    snapshot = await client.event("download_status")
    while snapshot["downloads"][-1]["state"] not in ("ready", "failed"):
        snapshot = await client.event("download_status")
    assert snapshot["downloads"][-1]["state"] == ("failed" if failure else "ready")
    assert all(item["active_model"] == primary.model_id for item in snapshot["downloads"])
    assert engine.stt is primary
    assert engine.config.stt_model == primary.model_id
    if failure:
        assert engine._reprocess_backend is None
    await _disconnect(recovery, client)
    client = await connect()
    reconnect = await client.recv()
    assert reconnect["downloads"] == snapshot["downloads"]
    await client.ping()


async def test_cleanup_source_removed(recovery, monkeypatch, tmp_path, connect, capfd):
    # Server -> production proxy/CLI/worker -> local loader; acquisition trips fail.
    # Each load spawns a real worker that imports mlx_lm (~1.8 s warm, several
    # times that on a CI runner), so waits use production's load budget.
    # CleanupProcess's own hibernate and crash-recovery reloads of a missing
    # source are covered by test_cleanup_process.py::test_process_local_source.
    source = tmp_path / "verified-model"
    source.mkdir()
    (source / "config.json").write_text('{"eos_token_id": 7}')
    record = tmp_path / "loads.jsonl"
    workers = []
    cache_checks = []

    async def once(entry, restart):
        return DownloadResult(str(source), None, entry.item["attempt"])

    def construct(model, **kwargs):
        worker = CleanupProcess(model, worker_command=[
            sys.executable, str(Path(__file__).parent / "fixtures" / "offline_cleanup_worker.py"),
            str(record)], **kwargs)
        workers.append(worker)
        return worker

    def cached(model):
        cache_checks.append(model)
        return True

    monkeypatch.setattr(recovery.coordinator, "_once", once)
    monkeypatch.setattr(server, "CleanupProcess", construct)
    monkeypatch.setattr(server.models, "is_cached", cached)
    monkeypatch.setattr(recovery.engine, "_queue_cleanup_unhealthy_restart", Mock())
    recovery.engine.config.data.update(cleanup_enabled=True, cleanup_model="example/cleanup-a")
    recovery.engine.config.save()
    recovery.transfer.set()
    client = await connect()
    try:
        await client.event("ready")
        await client.event("setup_complete", timeout=LOAD_TIMEOUT_S)
        primary = recovery.engine.cleanup
        assert primary is not None
        assert json.loads(record.read_text().splitlines()[0]) == {
            "model_id": "example/cleanup-a", "source": str(source)}
        (source / "config.json").unlink()
        source.rmdir()
        await client.send(cmd="set_model", model="example/cleanup-b", kind="cleanup")
        await client.event("error", timeout=LOAD_TIMEOUT_S)
        item = recovery.coordinator.snapshot()["downloads"][-1]
        assert item["state"] == "failed"
        assert item["error"]["code"] == "model_load_failed"
        assert item["active_model"] == primary.model_id
        assert "example/cleanup-b" in cache_checks  # Disappeared after a positive cache check.
        assert recovery.engine.cleanup is primary
        # No missing-source load reached the model double or any acquisition helper.
        assert len(record.read_text().splitlines()) == 2
        stderr = capfd.readouterr().err
        assert "offline cleanup attempted acquisition" not in stderr
        assert "Offline cleanup load failed for" in stderr
        assert "Reacquire the model" in stderr
        await client.ping()
    finally:
        for worker in workers:
            await worker.aclose()


@pytest.mark.parametrize("outcome", ["ready", "failed", "cancelled", "timeout"])
async def test_notes_before_verified_proxy(
    recovery, cleanup_sources, connect, monkeypatch, outcome,
):
    # Submit after speech-ready, while verification has not produced a proxy.
    entered, release = asyncio.Event(), asyncio.Event()
    once = recovery.coordinator._once

    async def verifying(entry, restart):
        if entry.item["kind"] == "cleanup":
            recovery.coordinator._update(entry, state="verifying")
            entered.set()
            await release.wait()
        return await once(entry, restart)

    monkeypatch.setattr(recovery.coordinator, "_once", verifying)
    if outcome == "timeout":
        monkeypatch.setattr(server, "MEETING_NOTES_MODEL_READY_WAIT_S", .15)
    if outcome == "failed":
        recovery.failures.add("example/cleanup-a")
    original = server.CleanupProcess

    def notes_model(model, **kwargs):
        proxy = original(model, **kwargs)
        proxy.cleanup = AsyncMock(return_value=SimpleNamespace(
            applied=True, text=json.dumps({"summary": "Recovered notes.",
                                           "decisions": [], "action_items": []})))
        return proxy

    monkeypatch.setattr(server, "CleanupProcess", notes_model)
    recovery.transfer.set()
    client = await connect()
    await client.event("ready")
    await asyncio.wait_for(entered.wait(), 1)
    assert cleanup_sources == []
    await client.send(cmd="meeting_notes", id="pending-notes", meeting_id="m-pending",
                      transcript="[00:00] Me: Resume these saved notes.")
    await client.event("meeting_notes_accepted")
    # A ping fences the reader; a short bounded absence check lets the notes
    # task run and catches the original premature generation_failed event.
    await client.ping()
    with pytest.raises(TimeoutError):
        await client.event("meeting_notes_failed", timeout=.04)
    assert recovery.engine._meeting_notes_running
    if outcome in ("ready", "failed"):
        release.set()
    elif outcome == "cancelled":
        await client.send(cmd="meeting_notes_cancel", id="pending-notes")
    terminal = await client.event("meeting_notes_ready" if outcome == "ready"
                                  else "meeting_notes_failed")
    assert terminal["id"] == "pending-notes"
    assert terminal["meeting_id"] == "m-pending"
    if outcome == "ready":
        assert terminal["summary"] == "Recovered notes."
        cleanup_sources[0].cleanup.assert_awaited_once()
    else:
        assert terminal["code"] == ("cancelled" if outcome == "cancelled"
                                    else "generation_failed")
        assert cleanup_sources == []
    assert not recovery.engine._meeting_notes_running
    assert recovery.engine._meeting_notes_job_id is None
    await client.ping()
    release.set()


async def test_identified_busy_selection(recovery, client):
    recovery.engine._editing = True
    await client.send(cmd="set_model", model="example/selected", kind="cleanup",
                      request_id="busy-selection")
    error = await client.event("error")
    assert {key: error[key] for key in ("command", "model", "kind", "request_id")} == {
        "command": "set_model", "model": "example/selected", "kind": "cleanup",
        "request_id": "busy-selection"}
    await client.ping()
    recovery.engine._editing = False


@pytest.mark.parametrize("phase", ["transfer", "loading"])
async def test_identified_latest_selection(recovery, client, slow_loads, phase):
    recovery.transfer.clear()
    entered, settle = threading.Event(), threading.Event()
    if phase == "loading":
        entered, settle = slow_loads(only="example/a")
        recovery.transfer.set()
    for model, request in (("example/a", "old-a"), ("example/b", "old-b"),
                           ("example/a", "latest-a")):
        await client.send(cmd="set_model", model=model, kind="stt", request_id=request)
        await client.ping()
        if phase == "loading" and request == "old-a":
            await _until(entered.is_set, 1)
    settle.set()
    recovery.transfer.set()
    replies = []
    while len(replies) < 3:
        event = await client.recv()
        if event["event"] in ("error", "model_set"):
            replies.append(event)
    assert [event["request_id"] for event in replies if event["event"] == "model_set"] == ["latest-a"]
    errors = {event["request_id"]: event for event in replies if event["event"] == "error"}
    assert set(errors) == {"old-a", "old-b"}
    assert all(event["error"]["code"] == "model_selection_superseded" for event in errors.values())
    assert errors["old-a"]["model"] == "example/a"
    assert errors["old-b"]["model"] == "example/b"
    assert recovery.calls.count(("example/a", False)) == 1
    assert recovery.engine.stt.model_id == "example/a"


@pytest.mark.parametrize("kind", ["stt", "cleanup"])
@pytest.mark.parametrize("failure", ["transfer", "construct", "load", "config", "cache"])
async def test_identified_selection_failure(recovery, client, monkeypatch, kind, failure):
    engine = recovery.engine
    primary = engine.stt if kind == "stt" else engine.cleanup
    target = "example/rejected"
    if failure == "transfer":
        recovery.failures.add(target)
    elif failure == "config":
        monkeypatch.setattr(engine.config, "save", Mock(side_effect=OSError("disk full")))
    elif failure == "cache":
        monkeypatch.setattr(server.models, "is_cached", lambda model: False)
    _selection_loaders(monkeypatch, kind, failure)
    await client.send(cmd="set_model", model=target, kind=kind, request_id="failed-selection")
    error = await client.event("error")
    assert {key: error[key] for key in ("command", "model", "kind", "request_id")} == {
        "command": "set_model", "model": target, "kind": kind,
        "request_id": "failed-selection"}
    assert "private" not in json.dumps(error)
    assert (engine.stt if kind == "stt" else engine.cleanup) is primary
    assert engine._model_notifications == {}
    await client.ping()


async def test_identified_duplicate_ids(recovery, client, monkeypatch):
    # Distinct IDs coalesce, identical IDs reply once, and retention is bounded.
    monkeypatch.setattr(server, "_MODEL_REQUESTS_MAX", 3)
    recovery.transfer.clear()
    target = "example/coalesced"
    for request in ("first", "first", "second", None, "excess"):
        await client.send(cmd="set_model", model=target, kind="stt", request_id=request)
    error = await client.event("error")
    assert error["request_id"] == "excess"
    assert error["model"] == target and error["command"] == "set_model"
    assert "too many" in error["message"]
    recovery.transfer.set()
    replies = [await client.event("model_set") for _ in range(3)]
    assert {event.get("request_id") for event in replies} == {"first", "second", None}
    assert next(event for event in replies if "request_id" not in event) == {
        "event": "model_set", "model": target, "kind": "stt"}
    await client.send(cmd="ping")
    assert (await client.reply())["event"] == "pong"  # No extra duplicate acknowledgment queued.
    assert recovery.calls.count((target, False)) == 1
    assert recovery.engine._model_notifications == {}


@pytest.mark.parametrize("fields,echoed", [
    # An unusable request_id is never echoed back, whatever JSON it was.
    ({"request_id": ""}, None),
    ({"request_id": 1}, None),
    ({"request_id": []}, None),
    ({"request_id": {"secret": "object"}}, None),
    ({"request_id": "x" * 129}, None),
    # A bad model or kind is still attributed to its valid request_id.
    ({"request_id": "valid-id", "model": []}, "valid-id"),
    ({"request_id": "valid-id", "kind": ["invalid"]}, "valid-id"),
], ids=["id-empty", "id-number", "id-list", "id-object", "id-too-long", "model", "kind"])
async def test_selection_invalid_fields(recovery, client, fields, echoed):
    await client.send(**{"cmd": "set_model", "model": "example/rejected", "kind": "stt", **fields})
    error = await client.event("error")
    assert error["command"] == "set_model" and error["request_id"] == echoed
    if echoed is None:
        assert "invalid 'request_id'" in error["message"]
    assert "secret" not in json.dumps(error)
    assert ("example/rejected", "stt") not in recovery.engine._model_jobs
    assert not recovery.engine._model_notifications


async def test_selection_disconnect_ids(recovery, client, connect):
    recovery.transfer.clear()
    await client.send(cmd="set_model", model="example/pending", kind="stt", request_id="old-client")
    await client.ping()
    assert recovery.engine._model_notifications
    await _disconnect(recovery, client)
    assert recovery.engine._model_notifications == {}
    client = await connect()
    await client.event("ready")
    recovery.transfer.set()
    await recovery.engine._model_jobs[("example/pending", "stt")]
    await client.send(cmd="ping")
    assert (await client.reply())["event"] == "pong"  # Reconnect cannot inherit an old request ID.


async def test_selection_cancel_before_acquire(recovery, client):
    # A replacement A waits on its first job; cancellation must settle its IDs
    # without cancelling the shared predecessor's acquisition.
    recovery.transfer.clear()
    for model, request in (("example/a", "old-a"), ("example/b", "old-b"),
                           ("example/a", "cancelled-a")):
        await client.send(cmd="set_model", model=model, kind="stt", request_id=request)
        await client.ping()
    task = recovery.engine._model_jobs[("example/a", "stt")]
    task.cancel()
    error = await client.event("error")
    assert error["request_id"] == "cancelled-a"
    assert error["error"]["code"] == "model_selection_cancelled"
    assert ("stt", recovery.engine._model_generation["stt"]) not in recovery.engine._model_notifications
    recovery.transfer.set()
    await asyncio.gather(*recovery.engine._adoption_jobs, return_exceptions=True)
    assert recovery.calls.count(("example/a", False)) == 1


@pytest.mark.parametrize("outcome", ["accepted", "failed"])
@pytest.mark.parametrize("stop", ["none", "cancel", "repeated", "shutdown"])
async def test_selection_reply_drain(recovery, client, monkeypatch, outcome, stop):
    # Pause after the first terminal frame, then admit that ID again and a new
    # one. Admission during the drain must neither lose the new ID nor re-reply
    # the old; a cancel or shutdown then must not replay first or change the
    # already established result.
    target = "example/draining"
    primary = recovery.engine.stt
    if outcome == "failed":
        recovery.failures.add(target)
    replying, release = _pause_after_reply(recovery, monkeypatch, "first")
    await client.send(cmd="set_model", model=target, kind="stt", request_id="first")
    first = await client.event("model_set" if outcome == "accepted" else "error")
    await asyncio.wait_for(replying.wait(), 1)
    for request in ("first", "second"):
        await client.send(cmd="set_model", model=target, kind="stt", request_id=request)
    await client.ping()
    task = recovery.engine._model_jobs[(target, "stt")]
    if stop == "shutdown":
        recovery.engine.shutdown.set()
    elif stop != "none":
        task.cancel()
    if stop == "repeated":
        for _ in range(3):
            await asyncio.sleep(.01)
            task.cancel()
    release.set()
    assert await client.reply() == {**first, "request_id": "second"}
    await asyncio.wait_for(asyncio.gather(task, return_exceptions=True), 1)
    assert recovery.engine._model_notifications == {}
    assert recovery.calls.count((target, False)) == 1
    if stop != "shutdown":
        if outcome == "accepted":
            assert recovery.engine.stt.model_id == target
        else:
            assert recovery.engine.stt is primary
        await client.send(cmd="ping")
        assert (await client.recv())["event"] == "pong"  # No duplicate first reply.


@pytest.mark.parametrize("outcome", ["accepted", "failed"])
@pytest.mark.parametrize("stop", ["repeated", "shutdown"])
async def test_selection_blocked_transport(recovery, client, monkeypatch, outcome, stop):
    # Block the real captured writer after write(), including wait_closed.
    # Repeated cancellation/shutdown must end within the fixed transport bound,
    # shortened here so each case does not wait out the production two seconds.
    monkeypatch.setattr(server, "_MODEL_REPLY_DRAIN_S", .5)
    engine = recovery.engine
    target = "example/blocked"
    primary = engine.stt
    if outcome == "failed":
        recovery.failures.add(target)
    writer = engine.writer
    blocked = asyncio.Event()

    async def stall():
        blocked.set()
        await asyncio.Event().wait()

    send = engine._send

    async def terminal_send(event):
        if event.get("request_id") == "first":
            monkeypatch.setattr(writer, "drain", stall)
        await send(event)

    monkeypatch.setattr(engine, "_send", terminal_send)
    monkeypatch.setattr(writer, "wait_closed", stall)
    await client.send(cmd="set_model", model=target, kind="stt", request_id="first")
    first = await client.event("model_set" if outcome == "accepted" else "error")
    assert first["request_id"] == "first"
    await asyncio.wait_for(blocked.wait(), 1)
    await client.send(cmd="set_model", model=target, kind="stt", request_id="second")
    await _until(lambda: any(len(item.requests) == 2
                             for item in engine._model_notifications.values()), 1)
    task = engine._model_jobs[(target, "stt")]
    if stop == "shutdown":
        engine.shutdown.set()
    else:
        for _ in range(3):
            task.cancel()
            await asyncio.sleep(.01)
    await asyncio.wait_for(asyncio.gather(task, return_exceptions=True),
                           server._MODEL_REPLY_DRAIN_S + 1)
    assert engine._model_notifications == {}
    assert writer.is_closing()
    if stop != "shutdown":
        if outcome == "accepted":
            assert engine.stt.model_id == target
        else:
            assert engine.stt is primary
    # The first possibly-written frame is never replayed; second cannot be
    # written after the connection is fenced. EOF is transport failure, not
    # a different model outcome attributed to either request.
    while True:
        try:
            event = await client.recv()
        except asyncio.IncompleteReadError:
            break
        assert event["event"] == "download_status"


@pytest.mark.parametrize("stop", ["cancel", "shutdown"])
async def test_selection_drain_reconnect(recovery, client, connect, monkeypatch, stop):
    # A new client can arrive before the old writer's timeout. Its same-target
    # request gets a new generation, not the old drain's cursor or cancellation.
    # The drain bound is shortened so the test does not wait out two seconds.
    monkeypatch.setattr(server, "_MODEL_REPLY_DRAIN_S", .5)
    engine = recovery.engine
    target = "example/reconnected"
    replying, _never_released = _pause_after_reply(recovery, monkeypatch, "old-first")
    await client.send(cmd="set_model", model=target, kind="stt", request_id="old-first")
    await client.event("model_set")
    await asyncio.wait_for(replying.wait(), 1)
    await client.send(cmd="set_model", model=target, kind="stt", request_id="old-second")
    await client.ping()
    old_task = engine._model_jobs[(target, "stt")]
    old_generation = engine._model_generation["stt"]
    await _disconnect(recovery, client, 1)
    client = await connect()
    await client.event("ready")
    new_writer = engine.writer
    await client.send(cmd="set_model", model=target, kind="stt", request_id="new-client")
    await client.ping()
    assert engine._model_generation["stt"] > old_generation
    if stop == "shutdown":
        engine.shutdown.set()
    else:
        for _ in range(3):
            old_task.cancel()
            await asyncio.sleep(.01)
    terminal = await client.reply(timeout=server._MODEL_REPLY_DRAIN_S + 1)
    assert terminal["request_id"] == "new-client"
    assert terminal["event"] == ("error" if stop == "shutdown" else "model_set")
    await asyncio.wait_for(asyncio.gather(old_task, return_exceptions=True),
                           server._MODEL_REPLY_DRAIN_S + 1)
    assert not new_writer.is_closing()
    assert engine._model_notifications == {}
    if stop == "cancel":
        assert engine.stt.model_id == target
        await client.send(cmd="ping")
        assert (await client.recv())["event"] == "pong"


@pytest.mark.parametrize("kind", ["stt", "cleanup"])
async def test_reselect_active_cancels_switch(recovery, client, monkeypatch, kind):
    loads = _selection_loaders(monkeypatch, kind)
    engine = recovery.engine
    await client.send(cmd="set_model", model="example/a", kind=kind, request_id="a")
    assert (await client.selection("a"))["event"] == "model_set"
    active = engine.stt if kind == "stt" else engine.cleanup
    assert loads == ["example/a"]

    recovery.transfer.clear()
    await client.send(cmd="set_model", model="example/b", kind=kind, request_id="b")
    await _until(lambda: any(item["model"] == "example/b" and item["state"] == "downloading"
                             for item in recovery.coordinator.snapshot()["downloads"]), 1)
    transfer = recovery.coordinator._entries[("example/b", kind)].task

    # Cancel: the client re-selects the serving model.
    await client.send(cmd="set_model", model="example/a", kind=kind, request_id="keep")
    replies = {}
    while len(replies) < 2:
        event = await client.recv()
        if event["event"] in ("model_set", "error") and event.get("request_id"):
            replies[event["request_id"]] = event
    assert replies["keep"]["event"] == "model_set"
    assert replies["b"]["error"]["code"] == "model_selection_superseded"
    assert transfer.cancelled()
    assert (engine.stt if kind == "stt" else engine.cleanup) is active
    assert loads == ["example/a"]  # no reload of the live model
    item = next(item for item in recovery.coordinator.snapshot()["downloads"]
                if item["model"] == "example/b")
    assert item["state"] == "failed" and item["error"]["code"] == "model_selection_superseded"

    # Choosing the cancelled model again starts a fresh transfer.
    recovery.transfer.set()
    await client.send(cmd="set_model", model="example/b", kind=kind, request_id="b-again")
    assert (await client.selection("b-again"))["event"] == "model_set"
    assert (engine.stt if kind == "stt" else engine.cleanup).model_id == "example/b"
    assert recovery.calls.count(("example/b", False)) == 2
    assert loads == ["example/a", "example/b"]


async def test_selection_download_error_then_retry(recovery, client):
    target = "example/rejected"
    recovery.failures.add(target)
    await client.send(cmd="set_model", model=target, kind="stt", request_id="first")
    error = await client.selection("first")
    assert error["event"] == "error"
    assert error["message"] == "set_model: Free disk space."
    assert error["error"] == DISK_FULL
    # A failed model is not bricked: choosing it again retries.
    recovery.failures.clear()
    await client.send(cmd="set_model", model=target, kind="stt", request_id="again")
    assert (await client.selection("again"))["event"] == "model_set"
    assert recovery.engine.stt.model_id == target
    assert recovery.calls.count((target, False)) == 2
