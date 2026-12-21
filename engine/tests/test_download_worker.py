"""Real HTTP body/range fixtures at the owned transfer boundary."""
import errno
import hashlib
import io
import os
import ssl
import sys
import threading
import time
import urllib.request
from contextlib import contextmanager
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import URLError

import certifi
import huggingface_hub
import pytest

from velora_engine import download_worker, downloads, models, native_runtime
from velora_engine.download_cache import _Cache, _File, _Manifest
from velora_engine.download_worker import _classify, _run, _transfer_file
from velora_engine.downloads import DownloadCoordinator, DownloadError

_PAYLOAD = b"abcdefghi"


class _Quiet(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass


@contextmanager
def serving(handler):
    """Serve `handler` on a loopback port for the block; yields its base URL."""
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    # The default half-second poll would add that much to every shutdown().
    thread = threading.Thread(target=server.serve_forever, args=(.01,), daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_port}"
    finally:
        server.shutdown()
        thread.join()
        server.server_close()


@pytest.fixture
def transport():
    state = {"mode": "valid", "requests": []}

    class Handler(_Quiet):
        def do_GET(self):
            state["requests"].append(dict(self.headers))
            mode = state["mode"]
            offset = int(self.headers.get("Range", "bytes=0-")[6:-1])
            if mode in ("auth", "416"):
                self.send_response(HTTPStatus.UNAUTHORIZED if mode == "auth" else HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                self.end_headers()
                return
            partial = offset and mode != "ignored"
            self.send_response(HTTPStatus.PARTIAL_CONTENT if partial else HTTPStatus.OK)
            self.send_header("ETag", '"changed"' if mode == "changed" else '"stable"')
            body = _PAYLOAD[offset:] if partial else _PAYLOAD
            if partial:
                start = offset + 1 if mode == "invalid" else offset
                self.send_header("Content-Range", f"bytes {start}-8/9")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if mode == "interrupted":
                self.wfile.write(body[:3])
                self.wfile.flush()
                self.close_connection = True
                return
            self.wfile.write(body)

    with serving(Handler) as base:
        yield base + "/weights", state


def setup_file(tmp_path, partial=None, identity="stable"):
    """A saved one-file manifest; `partial` pre-writes resumable bytes under `identity`."""
    cache = _Cache(tmp_path, "example/model")
    file = _File("weights.bin", len(_PAYLOAD), hashlib.sha256(_PAYLOAD).hexdigest(), "sha256")
    spec = _Manifest("example/model", "a" * 40, (file,))
    cache._save_manifest(spec)
    if partial is not None:
        part = cache._partial(spec, file)
        part.parent.mkdir(parents=True)
        part.write_bytes(partial)
        if identity is not None:
            cache._save_identity(spec, file, identity)
    return cache, spec, file


def _unavailable(*_):
    raise ConnectionError("offline")


def go_offline(monkeypatch):
    """No legacy Hub cache and no reachable Hub."""
    monkeypatch.setattr(models, "_legacy_cached", lambda _: None)
    monkeypatch.setattr(download_worker, "_resolve_manifest", _unavailable)


def test_transfer_paces_bytes_but_publishes_verification(tmp_path, monkeypatch):
    payload = b"x" * (50 * 1024)
    cache = _Cache(tmp_path, "example/model")
    file = _File("weights.bin", len(payload), hashlib.sha256(payload).hexdigest(), "sha256")
    spec = _Manifest("example/model", "a" * 40, (file,))
    cache._save_manifest(spec)
    clock = 0.0

    class Response(io.BytesIO):
        status = HTTPStatus.OK
        headers = {}

        def read1(self, size):
            nonlocal clock
            clock += 0.02
            return super().read1(min(size, 1024))

    monkeypatch.setattr(time, "monotonic", lambda: clock)
    monkeypatch.setattr(download_worker.urllib.request, "urlopen", lambda *a, **kw: Response(payload))
    events = []
    _transfer_file(cache, spec, file, "http://fixture/weights", "stable",
                   lambda event: events.append((clock, event)))

    updates = [(at, event) for at, event in events
               if event["state"] == "downloading" and event["bytes_received"] > 0]
    assert updates, "long transfers must still publish intermediate byte progress"
    assert all(later[0] - earlier[0] >= 0.1 - 1e-9
               for earlier, later in zip(updates, updates[1:]))
    assert [event["state"] for _, event in events[-2:]] == ["verifying", "verifying"]
    assert all(event["bytes_received"] == len(payload) for _, event in events[-2:])
    assert cache._complete(spec, file).read_bytes() == payload


def test_body_resume_relaunch(tmp_path, transport, monkeypatch):
    url, state = transport
    cache, spec, file = setup_file(tmp_path)
    state["mode"] = "interrupted"
    with pytest.raises(Exception):
        _transfer_file(cache, spec, file, url, "stable", lambda _: None)
    assert cache._partial(spec, file).read_bytes() == _PAYLOAD[:3]
    state["mode"] = "valid"
    events = []
    urlopen = urllib.request.urlopen

    def before_get(*args, **kwargs):
        # Resume is claimed only once the server has answered the range request.
        assert all(event["resume"] != "partial" for event in events)
        return urlopen(*args, **kwargs)

    monkeypatch.setattr(urllib.request, "urlopen", before_get)
    # New cache instance represents an engine/worker relaunch.
    cache = _Cache(tmp_path, "example/model")
    _transfer_file(cache, spec, file, url, "stable", events.append)
    assert cache._complete(spec, file).read_bytes() == _PAYLOAD
    assert state["requests"][-1]["Range"] == "bytes=3-"
    assert state["requests"][-1]["If-Range"] == '"stable"'
    assert events[-1]["bytes_received"] == len(_PAYLOAD)
    assert any(event["resume"] == "partial" for event in events)


@pytest.mark.parametrize("mode", ["ignored", "invalid", "changed", "416"])
def test_unsafe_range_restart(tmp_path, transport, mode):
    url, state = transport
    cache, spec, file = setup_file(tmp_path, partial=_PAYLOAD[:3])
    part = cache._partial(spec, file)
    state["mode"] = mode
    events = []
    if mode == "416":
        with pytest.raises(Exception):
            _transfer_file(cache, spec, file, url, "stable", events.append)
        assert not part.exists() or part.stat().st_size == 0
    else:
        _transfer_file(cache, spec, file, url, "stable", events.append)
        assert cache._complete(spec, file).read_bytes() == _PAYLOAD
    assert any(event["resume"] == "file_restarted" for event in events)
    assert max(event["bytes_received"] for event in events) <= len(_PAYLOAD)


def test_identity_restart(tmp_path, transport):
    url, state = transport
    cache, spec, file = setup_file(tmp_path, partial=b"bad", identity="old-identity")
    events = []
    _transfer_file(cache, spec, file, url, "stable", events.append)
    assert "Range" not in state["requests"][0]
    assert any(event["resume"] == "file_restarted" for event in events)


def test_auth_disk_no_retry(tmp_path, transport):
    url, state = transport
    cache, spec, file = setup_file(tmp_path)
    state["mode"] = "auth"
    with pytest.raises(Exception) as failure:
        _transfer_file(cache, spec, file, url, "stable", lambda _: None)
    assert _classify(failure.value)["category"] == "auth"
    assert _classify(failure.value)["retryable"] is False
    disk = _classify(OSError(errno.ENOSPC, "disk full"))
    assert disk["category"] == "disk"
    assert disk["retryable"] is False


def test_corrupt_not_promoted(tmp_path, transport):
    url, _ = transport
    cache, spec, file = setup_file(tmp_path)
    bad = _File(file.name, file.size, "0" * 64, "sha256")
    with pytest.raises(ValueError, match="verification"):
        _transfer_file(cache, spec, bad, url, "stable", lambda _: None)
    assert not cache._complete(spec, bad).exists()


def test_disk_write_preserves(tmp_path, transport, monkeypatch):
    url, _ = transport
    cache, spec, file = setup_file(tmp_path)
    original = Path.open

    def disk_full(path, mode="r", *args, **kwargs):
        if path.suffix == ".part" and mode in ("wb", "ab"):
            raise OSError(errno.ENOSPC, "full")
        return original(path, mode, *args, **kwargs)

    monkeypatch.setattr(Path, "open", disk_full)
    with pytest.raises(OSError) as failure:
        _transfer_file(cache, spec, file, url, "stable", lambda _: None)
    assert _classify(failure.value)["category"] == "disk"
    assert not cache._complete(spec, file).exists()
    assert cache._manifest() == spec


async def test_socket_stall_reaped(tmp_path, monkeypatch):
    # A real socket stays open after valid headers; the child cannot make bytes.
    # Parent watchdog must kill it even though its HTTP read remains alive.
    class StallHandler(_Quiet):
        def do_GET(self):
            self.send_response(HTTPStatus.OK)
            self.send_header("Content-Length", "9")
            self.end_headers()
            self.wfile.flush()
            time.sleep(1)

    pid_file = tmp_path / "pid"
    monkeypatch.setattr(downloads, "_BYTE_STALL_S", .1)
    monkeypatch.setattr(downloads, "_BACKOFF_S", ())
    with serving(StallHandler) as base:
        code = f'''import os,json
from pathlib import Path
from velora_engine.download_cache import _Cache,_File,_Manifest
from velora_engine.download_worker import _transfer_file
Path({str(pid_file)!r}).write_text(str(os.getpid()))
cache=_Cache(Path({str(tmp_path)!r}),"example/model")
f=_File("weights.bin",9,{hashlib.sha256(_PAYLOAD).hexdigest()!r},"sha256")
s=_Manifest("example/model",{"a" * 40!r},(f,))
with cache._lock():
 cache._save_manifest(s)
 _transfer_file(cache,s,f,"{base}/weights","stable",lambda event: print(json.dumps(event),flush=True))
'''
        monkeypatch.setattr(DownloadCoordinator, "_command", lambda self, *_: [sys.executable, "-u", "-c", code])
        coordinator = DownloadCoordinator(cache_root=tmp_path)
        try:
            with pytest.raises(DownloadError) as failure:
                await coordinator.ensure("example/model", "stt")
            assert failure.value.code == "byte_stall"
            with pytest.raises(ProcessLookupError):
                os.kill(int(pid_file.read_text()), 0)
        finally:
            await coordinator.close()


def test_offline_corrupt_error(tmp_path, monkeypatch):
    legacy = tmp_path / "legacy"
    legacy.mkdir()
    (legacy / "config.json").write_text('{}')
    monkeypatch.setattr(huggingface_hub, "snapshot_download", lambda **_: str(legacy))
    monkeypatch.setattr(download_worker, "_resolve_manifest", _unavailable)
    with pytest.raises(Exception) as failure:
        _run("mlx-community/whisper-large-v3-turbo", tmp_path / "owned", False, lambda _: None)
    assert _classify(failure.value)["code"] == "cache_integrity"


def test_error_hides_url():
    error = URLError("https://cdn.example/file?token=secret")
    assert "secret" not in str(_classify(error))
    assert "https" not in str(_classify(error))


def test_full_partial_promoted(tmp_path, transport):
    url, state = transport
    cache, spec, file = setup_file(tmp_path, partial=_PAYLOAD)
    state["mode"] = "416"
    _transfer_file(cache, spec, file, url, "stable", lambda _: None)
    assert cache._complete(spec, file).read_bytes() == _PAYLOAD
    assert not state["requests"]


def test_partial_not_completed(tmp_path, monkeypatch):
    cache, spec, file = setup_file(tmp_path, partial=_PAYLOAD[:3], identity=None)
    go_offline(monkeypatch)
    events = []
    with pytest.raises(ConnectionError) as failure:
        _run(spec.model, tmp_path, False, events.append)
    assert _classify(failure.value)["retryable"] is True
    assert all(event.get("resume") != "completed_files" for event in events)


# Either broken document is repaired the same way; a restart also drops the partial.
@pytest.mark.parametrize("document,restart", [("current", True), ("manifest", False)])
def test_manifest_repair_scoped(tmp_path, monkeypatch, document, restart):
    cache, spec, file = setup_file(tmp_path, partial=_PAYLOAD[:3], identity=None)
    complete = cache._complete(spec, file)
    complete.parent.mkdir(parents=True)
    complete.write_bytes(_PAYLOAD)
    part = cache._partial(spec, file)
    foreign = part.parent / "foreign.part"
    foreign.write_bytes(b"keep")
    path = cache._base / "current.json"
    if document == "manifest":
        path = cache._base / "manifests" / (spec.revision + ".json")
    path.write_text("broken json")
    go_offline(monkeypatch)
    with pytest.raises(Exception) as failure:
        _run(spec.model, tmp_path, restart, lambda _: None)
    error = _classify(failure.value)
    assert error["code"] == "manifest_invalid"
    assert error["category"] == "verification"
    assert "retry" in error["message"].lower()
    assert complete.read_bytes() == _PAYLOAD
    assert part.read_bytes() == _PAYLOAD[:3]
    assert foreign.read_bytes() == b"keep"
    quarantined = list((cache._base / "quarantine").glob("*.json"))
    assert quarantined
    assert any(path.read_text() == "broken json" for path in quarantined)
    # A fresh worker/cache instance must retain the precise repair error offline.
    with pytest.raises(Exception) as again:
        _run(spec.model, tmp_path, restart, lambda _: None)
    assert _classify(again.value)["code"] == "manifest_invalid"
    assert len(list((cache._base / "quarantine").glob("*.json"))) == len(quarantined)
    monkeypatch.setattr(download_worker, "_resolve_manifest", lambda *_: spec)
    monkeypatch.setattr(download_worker, "_import_hub", lambda *_: None)
    result, revision = _run(spec.model, tmp_path, restart, lambda _: None)
    assert result == str(complete.parent) and revision == spec.revision
    assert cache._manifest() == spec
    assert not (cache._base / "repair.json").exists()
    assert complete.read_bytes() == _PAYLOAD
    assert foreign.read_bytes() == b"keep"
    assert part.exists() is not restart


def test_orphan_manifest_repair(tmp_path, monkeypatch):
    cache, spec, file = setup_file(tmp_path)
    complete = cache._complete(spec, file)
    complete.parent.mkdir(parents=True)
    complete.write_bytes(_PAYLOAD)
    (cache._base / "current.json").unlink()
    path = cache._base / "manifests" / (spec.revision + ".json")
    path.write_text("broken json")
    monkeypatch.setattr(models, "_legacy_cached", lambda _: None)
    monkeypatch.setattr(download_worker, "_resolve_manifest", lambda *_: spec)
    monkeypatch.setattr(download_worker, "_import_hub", lambda *_: None)
    result, _ = _run(spec.model, tmp_path, False, lambda _: None)
    assert result == str(complete.parent)
    assert list((cache._base / "quarantine").glob("*.json"))
    assert complete.read_bytes() == _PAYLOAD


def test_owned_corrupt_offline(tmp_path, monkeypatch):
    cache, spec, file = setup_file(tmp_path)
    complete = cache._complete(spec, file)
    complete.parent.mkdir(parents=True)
    complete.write_bytes(b"corrupt!")
    go_offline(monkeypatch)
    with pytest.raises(ValueError) as failure:
        _run(spec.model, tmp_path, False, lambda _: None)
    error = _classify(failure.value)
    assert error["code"] == "cache_integrity"
    assert error["retryable"] is False


def test_legacy_revision_nullable(tmp_path, monkeypatch):
    legacy = tmp_path / "legacy"
    legacy.mkdir()
    (legacy / "weights.bin").write_bytes(b"abc")
    monkeypatch.setattr(models, "_legacy_cached", lambda _: str(legacy))
    events = []
    result, revision = _run("custom/whisper-model", tmp_path / "owned", False, events.append)
    assert result == str(legacy)
    assert revision is None
    progress = next(event for event in events if event["event"] == "progress")
    assert progress["revision"] is None
    assert progress["bytes_received"] == 3
    assert progress["bytes_total"] is None


_LFM3 = b"lfm3-weights-" * 1000


@pytest.fixture
def lfm3_release(tmp_path, monkeypatch):
    """GitHub-like release: 302 to a strong-ETag asset honoring Range/If-Range."""
    state = {"mode": "valid", "gets": [], "probes": 0}

    class Handler(_Quiet):
        def do_GET(self):
            if self.path != "/asset":
                self.send_response(HTTPStatus.FOUND)
                self.send_header("Location", "/asset")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            body = bytearray(_LFM3)
            if state["mode"] == "corrupt":
                body[0] ^= 1
            total = len(body) + (1 if state["mode"] == "wrong_size" else 0)
            first, _, last = self.headers.get("Range", "bytes=0-")[6:].partition("-")
            start, end = int(first), int(last) if last else len(body) - 1
            if (start, end) == (0, 0):
                state["probes"] += 1
            else:
                state["gets"].append(dict(self.headers))
            ranged = "Range" in self.headers
            self.send_response(HTTPStatus.PARTIAL_CONTENT if ranged else HTTPStatus.OK)
            self.send_header("ETag", '"0xSTRONG"')
            if ranged:
                self.send_header("Content-Range", f"bytes {start}-{end}/{total}")
            self.send_header("Content-Length", str(end + 1 - start))
            self.end_headers()
            if state["mode"] == "interrupted" and end > 0:
                self.wfile.write(bytes(body[start:start + 4000]))
                self.wfile.flush()
                self.close_connection = True
                return
            self.wfile.write(bytes(body[start:end + 1]))

    home = tmp_path / "home"
    monkeypatch.setenv("VELORA_HOME", str(home))
    monkeypatch.setattr(native_runtime, "MODEL_BYTES", len(_LFM3))
    monkeypatch.setattr(native_runtime, "MODEL_SHA256", hashlib.sha256(_LFM3).hexdigest())
    with serving(Handler) as base:
        monkeypatch.setattr(models, "NATIVE_LFM3_URL", base + "/release")
        yield home, state


def test_lfm3_pinned_download_resumes_and_verifies(lfm3_release):
    home, state = lfm3_release
    target = home / "models" / "lfm3" / "model.gguf"
    assert not models.is_cached(models.NATIVE_LFM3_MODEL)
    state["mode"] = "interrupted"
    seen = []
    with pytest.raises(ConnectionError):
        _run(models.NATIVE_LFM3_MODEL, home, False,
             lambda event: seen.append((event, state["probes"])))
    # The pinned total is published before the release redirect resolves.
    first, probes = next((event, probes) for event, probes in seen if event["event"] == "progress")
    assert probes == 0
    assert first["state"] == "downloading" and first["bytes_total"] == len(_LFM3)
    assert state["gets"][-1]["User-Agent"] == "Velora"
    assert not target.exists() and target.with_name("model.gguf.part").stat().st_size == 4000
    state["mode"] = "valid"
    events = []
    path, revision = _run(models.NATIVE_LFM3_MODEL, home, False, events.append)
    assert (path, revision) == (str(target), None)
    assert target.read_bytes() == _LFM3
    assert state["gets"][-1]["Range"] == "bytes=4000-" and state["gets"][-1]["If-Range"] == '"0xSTRONG"'
    assert any(e.get("resume") == "partial" for e in events)
    assert events[-1]["bytes_received"] == events[-1]["bytes_total"] == len(_LFM3)
    assert not target.with_name("model.gguf.part").exists()
    assert models.is_cached(models.NATIVE_LFM3_MODEL)
    assert models.ensure_downloaded(models.NATIVE_LFM3_MODEL) == str(target)
    gets = len(state["gets"])
    assert _run(models.NATIVE_LFM3_MODEL, home, False, lambda _: None)[0] == str(target)
    assert len(state["gets"]) == gets  # verified weights are never fetched again


@pytest.mark.parametrize("mode", ["corrupt", "wrong_size"])
def test_lfm3_download_never_promotes_unverified_bytes(lfm3_release, mode):
    home, state = lfm3_release
    state["mode"] = mode
    with pytest.raises(ValueError):
        _run(models.NATIVE_LFM3_MODEL, home, False, lambda _: None)
    assert not (home / "models" / "lfm3" / "model.gguf").exists()
    assert state["probes"] == 1 and len(state["gets"]) == (0 if mode == "wrong_size" else 1)
    assert _classify(ValueError())["category"] == "verification"


def test_lfm3_reuses_verified_trial_weights_offline(lfm3_release):
    home, state = lfm3_release
    legacy = home / "experimental" / "lfm3-native-v1" / "model.gguf"
    legacy.parent.mkdir(parents=True)
    legacy.write_bytes(_LFM3)
    assert models.is_cached(models.NATIVE_LFM3_MODEL)
    assert _run(models.NATIVE_LFM3_MODEL, home, False, lambda _: None)[0] == str(legacy)
    assert state["probes"] == 0 and state["gets"] == []
    # Same size, wrong bytes: not reused, and installed-only resolution refuses.
    legacy.write_bytes(bytes(reversed(_LFM3)))
    assert not models.is_cached(models.NATIVE_LFM3_MODEL)
    with models.installed_only(), pytest.raises(FileNotFoundError):
        models.ensure_downloaded(models.NATIVE_LFM3_MODEL)


def test_ssl_context_falls_back_to_certifi(monkeypatch):
    monkeypatch.delenv("SSL_CERT_FILE", raising=False)
    monkeypatch.delenv("SSL_CERT_DIR", raising=False)
    paths = ssl.get_default_verify_paths()._replace(cafile=None)
    monkeypatch.setattr(ssl, "get_default_verify_paths", lambda: paths)
    calls = []
    monkeypatch.setattr(ssl, "create_default_context", lambda **kw: calls.append(kw) or kw)
    download_worker._ssl_context.cache_clear()
    try:
        assert download_worker._ssl_context() == {"cafile": certifi.where()}
    finally:
        download_worker._ssl_context.cache_clear()
