"""Coordinator attempts, authoritative progress and subprocess lifetime."""
import asyncio
import hashlib
import json
import os
import signal
import sys

import pytest

from velora_engine import downloads
from velora_engine.download_cache import _Cache, _File, _Manifest
from velora_engine.downloads import DownloadCoordinator, DownloadError

LOAD_FAILED = {"category": "loading", "code": "load_failed",
               "message": "Load failed.", "retryable": False}
ITEM_KEYS = {
    "model", "kind", "revision", "attempt", "state", "bytes_received", "bytes_total",
    "retry_index", "retry_at", "error", "resume", "retry_allowed", "restart_allowed", "active_model"}


@pytest.fixture
async def coordinator(tmp_path):
    item = DownloadCoordinator(cache_root=tmp_path)
    yield item
    await item.close()


def set_worker(monkeypatch, code):
    monkeypatch.setattr(DownloadCoordinator, "_command", lambda self, *_: [sys.executable, "-u", "-c", code])


def emit(**event):
    """A worker statement that prints one protocol event."""
    return f"print({json.dumps(event)!r},flush=True)"


def progress(state, received=9, resume="none"):
    return emit(event="progress", state=state, bytes_received=received, bytes_total=9,
                revision="abc", resume=resume)


def failing(category, retryable):
    return emit(event="error", error={"category": category, "code": "worker_error",
                                      "message": "Transfer failed.", "retryable": retryable})


SUCCESS = progress("verifying") + "; " + emit(event="result", path="/cache/model", revision="abc")


async def wait_state(coordinator, state):
    for _ in range(200):
        snapshot = coordinator.snapshot()
        if snapshot["downloads"] and snapshot["downloads"][0]["state"] == state:
            return snapshot["downloads"][0]
        await asyncio.sleep(.01)
    raise AssertionError(coordinator.snapshot())


async def worker_pid(pid_file):
    for _ in range(200):
        if pid_file.exists() and pid_file.read_text():
            return int(pid_file.read_text())
        await asyncio.sleep(.01)
    raise AssertionError("worker never started")


async def adopt(coordinator, model, kind="stt", *, to="ready"):
    """Acquire `model`, then walk it to loading, ready, aux_ready or failed."""
    result = await coordinator.ensure(model, kind)
    await coordinator.mark_loading(model, kind, result.attempt)
    if to == "ready":
        await coordinator.mark_ready(model, kind, result.attempt)
    elif to == "aux_ready":
        await coordinator.mark_aux_ready(model, kind, result.attempt)
    elif to == "failed":
        await coordinator.mark_failed(model, kind, result.attempt, LOAD_FAILED)
    return result


def owned_model(root, payload=b"abc", *, complete=True):
    """An owned manifest for example/model, its verified weights on disk if `complete`."""
    file = _File("weights.bin", len(payload), hashlib.sha256(payload).hexdigest(), "sha256")
    spec = _Manifest("example/model", "a" * 40, (file,))
    cache = _Cache(root, spec.model)
    with cache._lock():
        cache._save_manifest(spec)
        if complete:
            path = cache._complete(spec, file)
            path.parent.mkdir(parents=True)
            path.write_bytes(payload)
    return cache, spec, file


async def test_ensure_and_adoption(monkeypatch, coordinator):
    set_worker(monkeypatch, SUCCESS)
    first, second = await asyncio.gather(coordinator.ensure("example/model", "stt"), coordinator.ensure("example/model", "stt"))
    assert first == second
    assert first.path == "/cache/model"
    # The wire snapshot has exactly these fields and is detached from live state.
    snapshot = coordinator.snapshot()
    assert set(snapshot) == {"schema", "engine_id", "sequence", "snapshot", "downloads"}
    assert snapshot["schema"] == 1 and snapshot["snapshot"] is True
    assert isinstance(snapshot["sequence"], int)
    item = snapshot["downloads"][0]
    assert set(item) == ITEM_KEYS
    assert item["state"] == "verifying" and item["active_model"] is None
    assert item["retry_at"] is None and item["error"] is None
    assert item["bytes_received"] == item["bytes_total"] == 9
    item["state"] = "failed"
    assert coordinator.snapshot()["downloads"][0]["state"] == "verifying"
    await coordinator.mark_loading("example/model", "stt", first.attempt)
    await coordinator.mark_ready("example/model", "stt", first.attempt)
    item = coordinator.snapshot()["downloads"][0]
    assert set(item) == ITEM_KEYS
    assert item["state"] == "ready" and item["active_model"] == "example/model"


async def test_stale_attempt_rejected(monkeypatch, coordinator):
    set_worker(monkeypatch, SUCCESS)
    result = await coordinator.ensure("example/model", "stt")
    with pytest.raises(DownloadError) as failure:
        await coordinator.retry("example/model", "stt", "obsolete")
    assert failure.value.code == "stale_download_attempt"
    assert failure.value.snapshot["downloads"][0]["attempt"] == result.attempt


@pytest.mark.parametrize("deadline,code,worker", [
    # Heartbeats prove the worker is alive; only bytes feed the stall watchdog.
    ("_BYTE_STALL_S", "byte_stall", progress("downloading", received=0)
     + "\nwhile True:\n " + emit(event="heartbeat") + "; time.sleep(.01)"),
    ("_VERIFY_S", "verification_timeout", progress("verifying") + "; time.sleep(60)"),
    ("_METADATA_S", "metadata_timeout", "time.sleep(60)"),
], ids=["byte_stall", "verification", "metadata"])
async def test_watchdog_deadline_reaps(monkeypatch, coordinator, deadline, code, worker):
    spawn, children = asyncio.create_subprocess_exec, []

    async def recording(*args, **kwargs):
        children.append(await spawn(*args, **kwargs))
        return children[-1]

    monkeypatch.setattr(asyncio, "create_subprocess_exec", recording)
    set_worker(monkeypatch, "import time\n" + worker)
    monkeypatch.setattr(downloads, deadline, .08)
    monkeypatch.setattr(downloads, "_BACKOFF_S", ())
    with pytest.raises(DownloadError) as failure:
        await coordinator.ensure("example/model", "stt")
    assert failure.value.code == code
    with pytest.raises(ProcessLookupError):
        os.kill(children[0].pid, 0)
    assert coordinator._entries[("example/model", "stt")].process is None
    assert coordinator.snapshot()["downloads"][0]["state"] == "failed"


async def test_retry_now_coalesces(monkeypatch, coordinator):
    set_worker(monkeypatch, failing("network", retryable=True))
    monkeypatch.setattr(downloads, "_BACKOFF_S", (20,))
    pending = asyncio.create_task(coordinator.ensure("example/model", "stt"))
    old = await wait_state(coordinator, "retry_wait")
    set_worker(monkeypatch, SUCCESS)
    await coordinator.retry("example/model", "stt", old["attempt"])
    new = coordinator.snapshot()["downloads"][0]
    assert new["attempt"] != old["attempt"]
    # Duplicate acceptance for the new attempt must not replace its job.
    await coordinator.retry("example/model", "stt", new["attempt"])
    assert coordinator.snapshot()["downloads"][0]["attempt"] == new["attempt"]
    result = await coordinator.ensure("example/model", "stt")
    assert result.attempt == new["attempt"]
    await asyncio.gather(pending, return_exceptions=True)


async def test_close_kills_and_reaps(monkeypatch, tmp_path, coordinator):
    pid_file = tmp_path / "pid"
    set_worker(monkeypatch, f'import os,time,signal; signal.signal(signal.SIGTERM,signal.SIG_IGN); open({str(pid_file)!r},"w").write(str(os.getpid())); time.sleep(60)')
    monkeypatch.setattr(downloads, "_REAP_S", .05)
    pending = asyncio.create_task(coordinator.ensure("example/model", "stt"))
    pid = await worker_pid(pid_file)
    await coordinator.close()
    await asyncio.gather(pending, return_exceptions=True)
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)


@pytest.mark.parametrize("category", ["auth", "disk"])
async def test_auth_disk_no_backoff(monkeypatch, tmp_path, coordinator, category):
    counter = tmp_path / "counter"
    set_worker(monkeypatch, f'open({str(counter)!r},"a").write("x"); ' + failing(category, retryable=False))
    with pytest.raises(DownloadError) as failure:
        await coordinator.ensure("example/model", "stt")
    # Asking again re-raises the recorded failure; only retry() transfers again.
    with pytest.raises(DownloadError) as again:
        await coordinator.ensure("example/model", "stt")
    assert again.value is failure.value
    assert counter.read_text() == "x"
    assert coordinator.snapshot()["downloads"][0]["retry_index"] == 0


async def test_aux_ready_keeps_primary(monkeypatch, coordinator):
    # Auxiliary adoption completes B without replacing the serving primary A.
    set_worker(monkeypatch, SUCCESS)
    kind = "cleanup"
    primary = await adopt(coordinator, "example/primary", kind)
    await adopt(coordinator, "example/auxiliary", kind, to="aux_ready")
    snapshot = coordinator.snapshot()
    items = snapshot["downloads"]
    assert [item["state"] for item in items] == ["ready", "ready"]
    assert all(item["active_model"] == "example/primary" for item in items)
    assert items[1]["error"] is None and items[1]["retry_at"] is None
    assert items[1]["retry_allowed"] is False and items[1]["restart_allowed"] is False
    assert coordinator.snapshot() == snapshot
    items[1]["active_model"] = "example/auxiliary"
    assert coordinator.snapshot()["downloads"][1]["active_model"] == "example/primary"

    # Later primary switches update every entry, including a reused primary.
    await adopt(coordinator, "example/latest", kind)
    assert all(item["active_model"] == "example/latest"
               for item in coordinator.snapshot()["downloads"])
    await coordinator.mark_loading("example/primary", kind, primary.attempt)
    await coordinator.mark_ready("example/primary", kind, primary.attempt)
    await coordinator.ensure("example/next", kind)
    assert all(item["active_model"] == "example/primary"
               for item in coordinator.snapshot()["downloads"])


async def test_aux_fail_keeps_primary(monkeypatch, coordinator):
    # Failed live adoption leaves A serving and B recoverable, not loading.
    set_worker(monkeypatch, SUCCESS)
    await adopt(coordinator, "example/primary")
    await adopt(coordinator, "example/auxiliary", to="failed")
    items = coordinator.snapshot()["downloads"]
    assert all(item["active_model"] == "example/primary" for item in items)
    assert items[1]["state"] == "failed" and items[1]["error"] == LOAD_FAILED
    assert items[1]["retry_allowed"] is True


async def test_aux_ready_no_primary(monkeypatch, coordinator):
    # Auxiliary readiness cannot invent a primary that has not been adopted.
    set_worker(monkeypatch, SUCCESS)
    primary = await adopt(coordinator, "example/primary", to="loading")
    await adopt(coordinator, "example/auxiliary", to="aux_ready")
    snapshot = coordinator.snapshot()
    assert [item["state"] for item in snapshot["downloads"]] == ["loading", "ready"]
    assert all(item["active_model"] is None and set(item) == ITEM_KEYS
               for item in snapshot["downloads"])
    assert coordinator.snapshot() == snapshot
    await coordinator.mark_ready("example/primary", "stt", primary.attempt)
    assert all(item["active_model"] == "example/primary"
               for item in coordinator.snapshot()["downloads"])


@pytest.mark.parametrize("state", ["queued", "verifying", "failed"])
async def test_aux_requires_loading(monkeypatch, coordinator, state):
    # Cache acquisition alone, or a failed adoption, cannot report live readiness.
    set_worker(monkeypatch, SUCCESS)
    if state == "queued":
        attempt = coordinator._new_entry("example/auxiliary", "stt").item["attempt"]
    elif state == "verifying":
        attempt = (await coordinator.ensure("example/auxiliary", "stt")).attempt
    else:
        attempt = (await adopt(coordinator, "example/auxiliary", to="failed")).attempt
    snapshot = coordinator.snapshot()
    with pytest.raises(DownloadError) as failure:
        await coordinator.mark_aux_ready("example/auxiliary", "stt", attempt)
    assert failure.value.code == "model_not_loading"
    assert coordinator.snapshot() == snapshot


@pytest.mark.parametrize("action", ["loading", "ready", "failed"])
async def test_aux_stale_rejected(monkeypatch, coordinator, action):
    # Replaced attempts cannot finish or fail the current live auxiliary load.
    set_worker(monkeypatch, SUCCESS)
    old = await coordinator.ensure("example/auxiliary", "stt")
    await coordinator.mark_failed("example/auxiliary", "stt", old.attempt, LOAD_FAILED)
    await coordinator.retry("example/auxiliary", "stt", old.attempt)
    current = await adopt(coordinator, "example/auxiliary", to="loading")
    snapshot = coordinator.snapshot()
    with pytest.raises(DownloadError) as failure:
        if action == "loading":
            await coordinator.mark_loading("example/auxiliary", "stt", old.attempt)
        elif action == "ready":
            await coordinator.mark_aux_ready("example/auxiliary", "stt", old.attempt)
        else:
            await coordinator.mark_failed("example/auxiliary", "stt", old.attempt, LOAD_FAILED)
    assert failure.value.code == "stale_download_attempt"
    assert failure.value.snapshot == snapshot
    assert coordinator.snapshot() == snapshot
    await coordinator.mark_aux_ready("example/auxiliary", "stt", current.attempt)
    assert coordinator.snapshot()["downloads"][0]["state"] == "ready"


async def test_kind_conflict_rejected(monkeypatch, coordinator):
    set_worker(monkeypatch, SUCCESS)
    await coordinator.ensure("example/model", "stt")
    with pytest.raises(DownloadError) as failure:
        await coordinator.ensure("example/model", "cleanup")
    assert failure.value.code == "invalid_download_kind"


async def test_cancel_during_spawn(monkeypatch, coordinator):
    set_worker(monkeypatch, 'import time; time.sleep(60)')
    original = asyncio.create_subprocess_exec
    spawned = asyncio.Event()
    children = []

    async def delayed_spawn(*args, **kwargs):
        process = await original(*args, **kwargs)
        children.append(process)
        spawned.set()
        await asyncio.sleep(.05)
        return process

    monkeypatch.setattr(asyncio, "create_subprocess_exec", delayed_spawn)
    pending = asyncio.create_task(coordinator.ensure("example/model", "stt"))
    await spawned.wait()
    try:
        await coordinator.close()
        await asyncio.gather(pending, return_exceptions=True)
        with pytest.raises(ProcessLookupError):
            os.kill(children[0].pid, 0)
    finally:
        # Keep the red run itself from leaking the child it proves was unowned.
        if children[0].returncode is None:
            children[0].kill()
        await children[0].wait()


async def test_real_worker_lock(tmp_path, monkeypatch, coordinator):
    monkeypatch.setenv("HF_HUB_OFFLINE", "1")
    cache, spec, file = owned_model(tmp_path)
    with cache._lock():
        with pytest.raises(DownloadError) as failure:
            await coordinator.ensure(spec.model, "stt")
        assert failure.value.code == "download_locked"
        assert coordinator._entries[(spec.model, "stt")].process is None
        old = coordinator.snapshot()["downloads"][0]
    await coordinator.retry(spec.model, "stt", old["attempt"])
    assert (await coordinator.ensure(spec.model, "stt")).path == str(cache._complete(spec, file).parent)


async def test_real_worker_cache_then_restart(tmp_path, monkeypatch, coordinator):
    monkeypatch.setenv("HF_HUB_OFFLINE", "1")
    cache, spec, file = owned_model(tmp_path)
    path = cache._complete(spec, file)
    partial = cache._partial(spec, file)
    partial.parent.mkdir(parents=True)
    partial.write_bytes(b"a")
    unknown = partial.parent / "foreign.part"
    unknown.write_bytes(b"keep")
    # The real worker serves verified owned files offline and reports them whole.
    result = await coordinator.ensure(spec.model, "stt")
    assert result.path == str(path.parent)
    item = coordinator.snapshot()["downloads"][0]
    assert item["bytes_received"] == item["bytes_total"] == 3
    assert item["resume"] == "completed_files"
    assert coordinator._entries[(spec.model, "stt")].process is None
    # A restart drops only this model's known partial.
    await coordinator.mark_failed(spec.model, "stt", result.attempt, LOAD_FAILED)
    await coordinator.retry(spec.model, "stt", result.attempt, restart=True)
    next_result = await coordinator.ensure(spec.model, "stt")
    assert next_result.attempt != result.attempt
    assert path.read_bytes() == b"abc"
    assert not partial.exists()
    assert unknown.read_bytes() == b"keep"
    assert coordinator._entries[(spec.model, "stt")].process is None


async def test_url_not_published(coordinator):
    with pytest.raises(ValueError):
        await coordinator.ensure("https://cdn.example/model?token=secret", "stt")
    assert coordinator.snapshot()["downloads"] == []


@pytest.mark.parametrize("resume", ["partial", "file_restarted", "completed_files"])
async def test_resume_survives_verify(monkeypatch, coordinator, resume):
    set_worker(monkeypatch, progress("downloading", resume=resume) + "; " + SUCCESS)
    await coordinator.ensure("example/model", "stt")
    assert coordinator.snapshot()["downloads"][0]["resume"] == resume


@pytest.mark.parametrize("action", ["close", "fail"])
async def test_stop_during_reap(monkeypatch, tmp_path, coordinator, action):
    # Synchronize with the actual SIGTERM grace interval, not an estimated delay.
    grace = asyncio.Event()
    original_killpg = os.killpg

    def capture_term(pid, sig):
        original_killpg(pid, sig)
        if sig == signal.SIGTERM:
            grace.set()

    monkeypatch.setattr(os, "killpg", capture_term)
    monkeypatch.setattr(downloads, "_BYTE_STALL_S", .05)
    monkeypatch.setattr(downloads, "_REAP_S", .15)
    monkeypatch.setattr(downloads, "_BACKOFF_S", ())
    code = f'''import signal,time,json
from pathlib import Path
from velora_engine.download_cache import _Cache
signal.signal(signal.SIGTERM,signal.SIG_IGN)
with _Cache(Path({str(tmp_path)!r}),"example/model")._lock():
 print(json.dumps({{"event":"progress","state":"downloading","bytes_received":0,"bytes_total":9,"revision":None,"resume":"none"}}),flush=True)
 time.sleep(60)
'''
    set_worker(monkeypatch, code)
    pending = asyncio.create_task(coordinator.ensure("example/model", "stt"))
    await asyncio.wait_for(grace.wait(), 5)
    entry = coordinator._entries[("example/model", "stt")]
    process = entry.process
    try:
        if action == "close":
            await coordinator.close()
        else:
            await coordinator.mark_failed("example/model", "stt", entry.item["attempt"], LOAD_FAILED)
        await asyncio.gather(pending, return_exceptions=True)
        with pytest.raises(ProcessLookupError):
            os.kill(process.pid, 0)
        assert entry.process is None
        with _Cache(tmp_path, "example/model")._lock():
            pass
    finally:
        # The expected red run must not leave its proven orphan behind.
        if process.returncode is None:
            process.kill()
        await process.wait()


async def test_partial_offline_budget(monkeypatch, tmp_path, coordinator):
    # One transfer plus three backoff retries, then a failure the user can retry;
    # the resumable partial survives every offline attempt.
    cache, spec, file = owned_model(tmp_path, b"abcdefghi", complete=False)
    with cache._lock():
        partial = cache._partial(spec, file)
        partial.parent.mkdir(parents=True)
        partial.write_bytes(b"abc")
        cache._save_identity(spec, file, "stable")
    counter = tmp_path / "counter"
    code = f'''import json
from pathlib import Path
from velora_engine import models,download_worker
Path({str(counter)!r}).open("a").write("x")
models._legacy_cached=lambda _: None
def offline(*_):
 raise ConnectionError("offline")
download_worker._resolve_manifest=offline
try:
 download_worker._run("example/model",Path({str(tmp_path)!r}),False,lambda event: print(json.dumps(event),flush=True))
except Exception as error:
 print(json.dumps({{"event":"error","error":download_worker._classify(error)}}),flush=True)
'''
    set_worker(monkeypatch, code)
    monkeypatch.setattr(downloads, "_BACKOFF_S", (.01, .01, .01))
    with pytest.raises(DownloadError) as failure:
        await coordinator.ensure(spec.model, "stt")
    assert failure.value.error["category"] == "network"
    assert failure.value.error["retryable"] is True
    assert counter.read_text() == "xxxx"
    item = coordinator.snapshot()["downloads"][0]
    assert item["retry_index"] == 3 and item["retry_allowed"] is True
    assert partial.read_bytes() == b"abc"


async def test_supersede_stops_worker(monkeypatch, tmp_path, coordinator):
    pid_file = tmp_path / "pid"
    set_worker(monkeypatch, f'import os,time; open({str(pid_file)!r},"w").write(str(os.getpid())); time.sleep(60)')
    pending = asyncio.create_task(coordinator.ensure("example/model", "stt"))
    pid = await worker_pid(pid_file)
    await coordinator.supersede_inflight("example/active", "stt")
    # The waiter learns why the shared transfer stopped, not a bare cancel.
    with pytest.raises(DownloadError) as failure:
        await pending
    assert failure.value.code == "model_selection_superseded"
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)
    item = coordinator.snapshot()["downloads"][0]
    assert item["state"] == "failed" and item["retry_allowed"] is True
    assert item["error"]["code"] == "model_selection_superseded"
