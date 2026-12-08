"""One cancellable process performs metadata, HTTP streaming and verification."""
from __future__ import annotations

import errno
import fcntl
import json
import os
import shutil
import ssl
import sys
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from functools import lru_cache
from dataclasses import asdict
from pathlib import Path
from http import HTTPStatus

from .download_cache import _Cache, _File, _Manifest, _ManifestError, _REVISION_RE, _file_valid

_METADATA_S = 60
_READ_S = 60
_STREAM_CHUNK = 64 * 1024
_PROGRESS_S = 0.1
_RANGE_REQUEST_LIMIT = 2
_AUTH_STATUS = {HTTPStatus.UNAUTHORIZED, HTTPStatus.FORBIDDEN}
_RETRY_STATUS = {
    HTTPStatus.REQUEST_TIMEOUT, HTTPStatus.TOO_MANY_REQUESTS,
    HTTPStatus.INTERNAL_SERVER_ERROR, HTTPStatus.BAD_GATEWAY,
    HTTPStatus.SERVICE_UNAVAILABLE, HTTPStatus.GATEWAY_TIMEOUT,
}
_DISK_ERRNOS = {errno.ENOSPC, errno.EDQUOT, errno.EACCES, errno.EROFS, errno.EIO}
# Default Python-urllib agents are throttled or rejected by some CDNs.
_USER_AGENT = "Velora"


@lru_cache(maxsize=1)
def _ssl_context() -> ssl.SSLContext:
    # Some Python builds ship OpenSSL without a reachable CA bundle; certifi
    # keeps verification on rather than failing every HTTPS download.
    paths = ssl.get_default_verify_paths()
    if (os.environ.get("SSL_CERT_FILE") or os.environ.get("SSL_CERT_DIR")
            or (paths.cafile and os.path.exists(paths.cafile))):
        return ssl.create_default_context()
    try:
        import certifi
    except ImportError:
        return ssl.create_default_context()
    return ssl.create_default_context(cafile=certifi.where())


def _classify(error: Exception) -> dict:
    # Messages are deliberately fixed: exception text can contain tokens/signed URLs.
    category, code, message, retryable = "network", "network_error", "Connection interrupted. Retry the download.", True
    status = getattr(getattr(error, "response", None), "status_code", None)
    if isinstance(error, urllib.error.HTTPError):
        status = error.code
    if status in _AUTH_STATUS:
        category, code, message, retryable = "auth", "access_denied", "Model access denied. Check Hugging Face access.", False
    elif status is not None and status not in _RETRY_STATUS:
        category, code, message, retryable = "network", "http_error", "Model request rejected. Retry or check model availability.", False
    elif isinstance(error, BlockingIOError):
        category, code, message, retryable = "cache", "download_locked", "Another process owns this model download. Retry after it exits.", False
    elif isinstance(error, OSError) and error.errno in _DISK_ERRNOS:
        category, code, message, retryable = "disk", "disk_error", "Cannot write model files. Check free space and cache permissions.", False
    elif isinstance(error, _ManifestError):
        category, code, message, retryable = "verification", "manifest_invalid", "Download metadata is damaged. Reconnect and retry to rebuild it; model files are preserved.", False
    elif isinstance(error, ValueError):
        category, code, message, retryable = "verification", "cache_integrity", "Model files are missing or corrupt. Reconnect and retry to repair.", False
    return {"category": category, "code": code, "message": message, "retryable": retryable}


def _progress(cache, spec, emit, *, state="downloading", resume="none"):
    emit({"event": "progress", "state": state, "revision": spec.revision,
          "bytes_received": cache._bytes(spec), "bytes_total": sum(f.size for f in spec.files),
          "resume": resume})


def _etag_value(etag: str) -> str:
    if not etag or etag.startswith("W/") or any(char in etag for char in '\r\n"'):
        return ""
    return '"' + etag + '"'


def _range_valid(response, offset: int, file: _File, etag: str) -> bool:
    # Accept only exact inclusive offsets/total and a matching strong identity.
    expected = f"bytes {offset}-{file.size - 1}/{file.size}"
    return (response.status == HTTPStatus.PARTIAL_CONTENT
            and response.headers.get("Content-Range") == expected
            and response.headers.get("ETag") == _etag_value(etag)
            and response.headers.get("Content-Encoding", "identity") == "identity"
            and response.headers.get("Content-Length") == str(file.size - offset))


def _promote(cache, spec, file, emit, resume):
    part = cache._partial(spec, file)
    if not part.exists() or part.stat().st_size != file.size:
        raise ConnectionError("incomplete body")
    _progress(cache, spec, emit, state="verifying", resume=resume)
    if not _file_valid(part, file):
        cache._discard(spec, file)
        raise ValueError("file verification failed")
    complete = cache._complete(spec, file)
    complete.parent.mkdir(parents=True, exist_ok=True)
    part.replace(complete)
    cache._identity_path(spec, file).unlink(missing_ok=True)
    _progress(cache, spec, emit, state="verifying", resume=resume)


def _transfer_file(cache, spec, file, url, etag, emit):
    part = cache._partial(spec, file)
    complete = cache._complete(spec, file)
    # Corrupt owned completions must not mask partial-byte progress during repair.
    if complete.exists() and not _file_valid(complete, file):
        complete.unlink()
    part.parent.mkdir(parents=True, exist_ok=True)
    offset = part.stat().st_size if part.exists() else 0
    resume = "none"
    if offset and (offset > file.size or not _etag_value(etag)
                   or not cache._same_identity(spec, file, etag)):
        cache._discard(spec, file)
        offset, resume = 0, "file_restarted"
    if offset:
        resume = "partial"
    cache._save_identity(spec, file, etag)
    # Retained bytes are real, but partial resume is not established until the
    # Range response has passed identity/offset checks (or a full partial hashes).
    _progress(cache, spec, emit, resume=resume if not offset else "none")
    # A fully received partial still needs hashing, but no HTTP request or 416.
    if offset == file.size and part.exists():
        _promote(cache, spec, file, emit, resume)
        return

    # At most one safe fallback GET, not a hidden retry budget. A rejected Range
    # discards only this owned partial, then downloads the file from byte zero.
    for _ in range(_RANGE_REQUEST_LIMIT):
        headers = {"Accept-Encoding": "identity", "User-Agent": _USER_AGENT}
        if offset:
            headers.update({"Range": f"bytes={offset}-", "If-Range": _etag_value(etag)})
        request = urllib.request.Request(url, headers=headers)
        try:
            response = urllib.request.urlopen(request, timeout=_READ_S, context=_ssl_context())
        except urllib.error.HTTPError as error:
            if error.code != HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE or not offset:
                raise
            error.close()
            cache._discard(spec, file)
            offset, resume = 0, "file_restarted"
            cache._save_identity(spec, file, etag)
            _progress(cache, spec, emit, resume=resume)
            continue
        with response:
            if offset and not _range_valid(response, offset, file, etag):
                cache._discard(spec, file)
                offset, resume = 0, "file_restarted"
                cache._save_identity(spec, file, etag)
                _progress(cache, spec, emit, resume=resume)
                continue
            if not offset and (response.status != HTTPStatus.OK
                               or response.headers.get("Content-Encoding", "identity") != "identity"):
                raise ValueError("invalid full response")
            _progress(cache, spec, emit, resume=resume)
            # read1 exposes short body fragments immediately; a blocked read is
            # bounded by the parent's byte-stall watchdog, not worker heartbeats.
            last_progress = time.monotonic()
            with part.open("ab" if offset else "wb", buffering=0) as handle:
                while True:
                    chunk = response.read1(_STREAM_CHUNK)
                    if not chunk:
                        break
                    if handle.tell() + len(chunk) > file.size:
                        raise ValueError("body exceeds manifest size")
                    view = memoryview(chunk)
                    while view:
                        written = handle.write(view)
                        if not written:
                            raise OSError(errno.EIO, "partial file write failed")
                        view = view[written:]
                    # Each update scans the manifest's files and crosses a
                    # process boundary. Pace bytes, but never phase changes.
                    now = time.monotonic()
                    if now - last_progress >= _PROGRESS_S:
                        _progress(cache, spec, emit, resume=resume)
                        last_progress = now
                # Persist data before atomic promotion; relaunch still rehashes it.
                handle.flush()
                os.fsync(handle.fileno())
            break
    _promote(cache, spec, file, emit, resume)


def _resolve_manifest(model: str, revision: str | None) -> _Manifest:
    from huggingface_hub import HfApi
    from .models import (_SINGLE_FILE_MODELS, _SINGLE_FILE_REVISIONS,
                         _SINGLE_FILE_SHA256, hub_repo, bark_spec)

    pinned = bark_spec(model)
    if pinned is not None:
        return _Manifest(model, pinned.revision, tuple(
            _File(file.path, file.size, file.sha256, "sha256") for file in pinned.files))

    # Public Hub API provides immutable commit and both Git and LFS digests.
    revision = _SINGLE_FILE_REVISIONS.get(model, revision)
    info = HfApi().model_info(hub_repo(model), revision=revision, files_metadata=True, timeout=_METADATA_S)
    files = []
    selected = _SINGLE_FILE_MODELS.get(model)
    for sibling in info.siblings:
        if selected and sibling.rfilename != selected:
            continue
        if sibling.size is None:
            raise ValueError("missing file size")
        digest = sibling.lfs.sha256 if sibling.lfs else sibling.blob_id
        algorithm = "sha256" if sibling.lfs else "git-sha1"
        expected = _SINGLE_FILE_SHA256.get(model)
        if expected is not None and (algorithm != "sha256" or digest != expected):
            raise ValueError("pinned artifact digest mismatch")
        files.append(_File(sibling.rfilename, sibling.size, digest, algorithm))
    return _Manifest(model, info.sha, tuple(files))


def _import_hub(cache, spec, emit):
    from huggingface_hub import hf_hub_download, snapshot_download
    from huggingface_hub.errors import LocalEntryNotFoundError
    from .models import _SINGLE_FILE_MODELS, hub_repo

    # Import verified completed legacy files, without deleting/replacing Hub state.
    try:
        filename = _SINGLE_FILE_MODELS.get(spec.model)
        if filename:
            source = Path(hf_hub_download(hub_repo(spec.model), filename, revision=spec.revision, local_files_only=True)).parent
        else:
            source = Path(snapshot_download(hub_repo(spec.model), revision=spec.revision, local_files_only=True))
    except LocalEntryNotFoundError:
        return
    for file in spec.files:
        complete = cache._complete(spec, file)
        if _file_valid(complete, file) or not _file_valid(source / file.name, file):
            continue
        complete.parent.mkdir(parents=True, exist_ok=True)
        temp = cache._guard(complete.with_name(complete.name + ".import"))
        shutil.copyfile(source / file.name, temp)
        if not _file_valid(temp, file):
            temp.unlink()
            raise ValueError("import verification failed")
        temp.replace(complete)
        _progress(cache, spec, emit, state="verifying", resume="completed_files")


def _local_bytes(path: Path) -> int:
    seen = set()
    total = 0
    paths = [path] if path.is_file() else path.rglob("*")
    for entry in paths:
        if not entry.is_file():
            continue
        stat = entry.stat()
        identity = (stat.st_dev, stat.st_ino)
        if identity in seen:
            continue
        seen.add(identity)
        total += stat.st_size
    return total


class _PinnedFile:
    """One pinned artifact at a fixed Velora-owned path.

    Implements the cache surface _transfer_file/_promote use, so a direct
    HTTPS asset gets the same resume, identity and SHA-before-promotion rules.
    """

    def __init__(self, path: Path):
        if path.is_symlink() or path.parent.is_symlink():
            raise ValueError("symlink in owned model path")
        self._path = path

    @contextmanager
    def _lock(self):
        self._path.parent.mkdir(parents=True, exist_ok=True)
        with (self._path.parent / ".download.lock").open("a+b") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                yield
            finally:
                fcntl.flock(handle, fcntl.LOCK_UN)

    def _complete(self, spec, file) -> Path:
        return self._path

    def _partial(self, spec, file) -> Path:
        return self._path.with_name(self._path.name + ".part")

    def _identity_path(self, spec, file) -> Path:
        return self._path.with_name(self._path.name + ".part.identity.json")

    def _identity(self, spec, file, etag) -> dict:
        return {"revision": spec.revision, "file": asdict(file), "etag": etag}

    def _save_identity(self, spec, file, etag) -> None:
        path = self._identity_path(spec, file)
        temp = path.with_name(path.name + ".tmp")
        temp.write_text(json.dumps(self._identity(spec, file, etag), sort_keys=True))
        os.replace(temp, path)

    def _same_identity(self, spec, file, etag) -> bool:
        try:
            return json.loads(self._identity_path(spec, file).read_text()) == self._identity(spec, file, etag)
        except (OSError, ValueError):
            return False

    def _bytes(self, spec) -> int:
        file = spec.files[0]
        for path in (self._complete(spec, file), self._partial(spec, file)):
            try:
                return min(path.stat().st_size, file.size)
            except FileNotFoundError:
                continue
        return 0

    def _discard(self, spec, file) -> None:
        self._partial(spec, file).unlink(missing_ok=True)
        self._identity_path(spec, file).unlink(missing_ok=True)


def _strong_etag(header: str | None) -> str:
    # _transfer_file takes the bare value; weak or missing ETags disable resume.
    if header and len(header) > 2 and header[0] == header[-1] == '"':
        return header[1:-1]
    return ""


def _run_native_lfm3(model: str, restart: bool, emit):
    from .models import NATIVE_LFM3_URL, native_model_path
    from .native_runtime import MODEL_BYTES, MODEL_SHA256, native_model_dir

    file = _File("model.gguf", MODEL_BYTES, MODEL_SHA256, "sha256")
    spec = _Manifest(model, None, (file,))
    target = _PinnedFile(native_model_dir() / file.name)
    with target._lock():
        if restart:
            target._discard(spec, file)
        emit({"event": "phase", "state": "verifying"})
        # Already-verified weights (downloaded, or a legacy trial kit's
        # identical file) are used as-is, never fetched again.
        existing = native_model_path()
        if existing is not None:
            emit({"event": "progress", "state": "verifying", "revision": None,
                  "bytes_received": file.size, "bytes_total": file.size, "resume": "completed_files"})
            return existing, None
        # The pinned size is known before any redirect resolves; publish it so
        # a slow release redirect never reads as "total unknown".
        _progress(target, spec, emit, state="downloading")
        emit({"event": "phase", "state": "metadata"})
        # A 1-byte ranged GET, not HEAD: Python 3.12 urllib follows a HEAD
        # redirect as a full GET. The asset's total size must match the pin.
        request = urllib.request.Request(NATIVE_LFM3_URL, headers={
            "Accept-Encoding": "identity", "Range": "bytes=0-0", "User-Agent": _USER_AGENT})
        with urllib.request.urlopen(request, timeout=_METADATA_S, context=_ssl_context()) as response:
            if response.status == HTTPStatus.PARTIAL_CONTENT:
                total = response.headers.get("Content-Range", "").rpartition("/")[2]
            else:
                total = response.headers.get("Content-Length")
            if total != str(file.size):
                raise ValueError("metadata identity changed")
            etag = _strong_etag(response.headers.get("ETag"))
        # Each request re-resolves the release redirect; signed locations expire.
        _transfer_file(target, spec, file, NATIVE_LFM3_URL, etag, emit)
        _progress(target, spec, emit, state="verifying")
        return str(target._complete(spec, file)), None


def _run(model: str, root: Path, restart: bool, emit):
    from huggingface_hub import get_hf_file_metadata, hf_hub_url
    from .models import NATIVE_LFM3_MODEL, _legacy_cached, _SINGLE_FILE_REVISIONS, hub_repo

    if model == NATIVE_LFM3_MODEL:
        return _run_native_lfm3(model, restart, emit)

    # Explicit user paths retain their existing loading semantics, not Hub trust.
    local = Path(model).expanduser()
    if local.exists():
        emit({"event": "progress", "state": "verifying", "revision": None,
              "bytes_received": _local_bytes(local), "bytes_total": None, "resume": "none"})
        return str(local.resolve()), None
    cache = _Cache(root, model)
    with cache._lock():
        manifest_error = None
        try:
            saved = cache._manifest()
        except _ManifestError as error:
            manifest_error, saved = error, None
            cache._quarantine(error)
        if restart and saved is not None:
            cache._restart()
        if saved:
            _progress(cache, saved, emit, state="verifying")
            cached = cache._cached()
            if cached:
                _progress(cache, saved, emit, state="verifying", resume="completed_files")
                return cached[0], saved.revision
        # Existing installed models remain offline-usable after backend-required
        # artifact checks. Their legacy check is not whole-repository verification.
        emit({"event": "phase", "state": "verifying"})
        damaged = cache._has_corruption(saved) if saved is not None else False
        try:
            legacy = _legacy_cached(model)
        except ValueError:
            damaged, legacy = True, None
        if legacy:
            path = Path(legacy)
            # Only a known immutable commit is a revision. Legacy/custom cache
            # adapters with another directory name must publish null, not that name.
            revision = _SINGLE_FILE_REVISIONS.get(model)
            if revision is None and _REVISION_RE.fullmatch(path.name):
                revision = path.name
            emit({"event": "progress", "state": "verifying", "revision": revision,
                  "bytes_received": _local_bytes(path), "bytes_total": None, "resume": "completed_files"})
            return legacy, revision
        emit({"event": "phase", "state": "metadata"})
        try:
            revision = saved.revision if saved else None
            if manifest_error is not None:
                revision = manifest_error.revision
            spec = _resolve_manifest(model, revision)
        except Exception as error:
            # Corrupt installed artifacts plus unavailable metadata must not appear
            # as a usable offline model or an unexplained connection failure.
            if _classify(error)["category"] == "network":
                if manifest_error is not None:
                    raise manifest_error from None
                if damaged:
                    raise ValueError("cached model integrity failed; reconnect to repair") from None
            raise
        cache._save_manifest(spec)
        if restart and saved is None:
            # Rebuilt metadata establishes the only names safe for partial removal.
            cache._restart()
        _progress(cache, spec, emit, state="verifying")
        _import_hub(cache, spec, emit)
        for file in spec.files:
            _progress(cache, spec, emit, state="verifying")
            if _file_valid(cache._complete(spec, file), file):
                _progress(cache, spec, emit, resume="completed_files")
                continue
            emit({"event": "phase", "state": "metadata"})
            url = hf_hub_url(hub_repo(model), file.name, revision=spec.revision)
            metadata = get_hf_file_metadata(url, timeout=_METADATA_S)
            if metadata.commit_hash != spec.revision or metadata.size != file.size:
                raise ValueError("metadata identity changed")
            # Resolve on every attempt; expiring locations never enter persisted state.
            _transfer_file(cache, spec, file, metadata.location, metadata.etag or "", emit)
        _progress(cache, spec, emit, state="verifying")
        cached = cache._cached()
        if not cached:
            raise ValueError("snapshot verification failed")
        return cached[0], spec.revision


def _main():
    def emit(value):
        print(json.dumps(value), flush=True)

    # stdout is the private JSON protocol; stderr is never persisted or sent to UI.
    try:
        model, root, restart = sys.argv[1:]
        path, revision = _run(model, Path(root), restart == "restart", emit)
        emit({"event": "result", "path": path, "revision": revision})
    except Exception as error:
        emit({"event": "error", "error": _classify(error)})
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(_main())
