"""Pinned local native cleanup package and bounded asynchronous process owner.

Only the small worker and supervisor are hashed here. The pinned worker hashes
the model from its open descriptor on every load. No research code is imported.

Two layouts are accepted. A full package (legacy experimental kit) carries the
worker, supervisor and model under one manifest. A split package pairs a
worker directory (the app's signed Resources/native, or VELORA_NATIVE_BINARY_DIR)
with separately downloaded weights in ~/.velora/models/lfm3/.
"""

from __future__ import annotations

import asyncio
import contextlib
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
from .config import velora_home
import signal
import stat
import subprocess
import sys
import time
from typing import Any


MODEL_SHA256 = "1b3716520b13517485335da2aefbaeebe5d047173ab12f5b191e129e680eb1fa"
MODEL_BYTES = 1099627136
BINARY_SHA256 = "008496168db829a1108ec36245f57a2bd7abb39ce1d9a04ebfc7e3459f820554"
SUPERVISOR_SHA256 = "eafa9b9308a5cc81a0964a1ec92b6e760c2053690a0e7862ca54f9095ff77415"
LLAMA_COMMIT = "4b77dee0524c64b8471869232e2958bd9589607d"
# Bounded SWA keeps the sliding-window layers at window+ubatch cells, so only
# the full-attention layers scale with context: 32K measured the same ~2.0 GB
# physical footprint as the previous 16K full-SWA worker.
CONTEXT_TOKENS = 32768
PREFILL_BATCH_TOKENS = 512
DRAFT_TOKENS = 8
# Generation stops at EOS, so a higher ceiling costs nothing on short takes.
MAX_OUTPUT_TOKENS = 8192
MAX_SYSTEM_BYTES = 65536
MAX_USER_BYTES = 262144
MAX_DRAFT_BYTES = 131072
MAX_FRAME = 1024 * 1024
MAX_MANIFEST_BYTES = 64 * 1024
LOAD_TIMEOUT_S = 120.0
WRITE_TIMEOUT_S = 1.0
SPAWN_TIMEOUT_S = 5.0
HARD_GRACE_S = 2.0
RESPONSE_GRACE_S = .5
CANCEL_GRACE_S = 2.0
SHUTDOWN_GRACE_S = 3.5
TERMINATE_GRACE_S = 1.0
KILL_GRACE_S = 1.0
POLL_S = .025


def validate_request(system, user, max_tokens, deadline_ms, draft_text) -> None:
    for key, value, limit, empty in (
        ("system", system, MAX_SYSTEM_BYTES, False), ("user", user, MAX_USER_BYTES, False),
        ("draft_text", draft_text, MAX_DRAFT_BYTES, True),
    ):
        if not isinstance(value, str) or (not empty and not value) or len(value.encode("utf-8")) > limit:
            raise ValueError("invalid native request field: " + key)
    if type(max_tokens) is not int or not 1 <= max_tokens <= MAX_OUTPUT_TOKENS:
        raise ValueError("invalid native max_tokens")
    if type(deadline_ms) is not int or not 1 <= deadline_ms <= 120000:
        raise ValueError("invalid native deadline_ms")


def _json_object(data: bytes) -> dict[str, Any]:
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise ValueError("duplicate JSON key")
            result[key] = value
        return result

    def invalid_constant(_value):
        raise ValueError("nonfinite JSON number")

    value = json.loads(data, object_pairs_hook=pairs, parse_constant=invalid_constant)
    if not isinstance(value, dict):
        raise ValueError("JSON object required")
    return value


def _regular(path: Path, maximum: int) -> os.stat_result:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= maximum:
        raise ValueError("invalid native package file: " + path.name)
    return info


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as stream:
        before = os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode) or not 0 < before.st_size <= 64 * 1024 * 1024:
            raise ValueError("invalid native executable size")
        for block in iter(lambda: stream.read(64 * 1024), b""):
            digest.update(block)
        after = os.fstat(stream.fileno())
        if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (
            after.st_size, after.st_mtime_ns, after.st_ctime_ns
        ):
            raise ValueError("native executable changed during verification")
    return digest.hexdigest()


@dataclass(frozen=True)
class NativePackage:
    root: Path
    # Split layout only: weights live outside the worker directory.
    model: Path | None = None

    @property
    def model_path(self) -> Path:
        return self.model if self.model is not None else self.root / "model.gguf"

    @property
    def binary_path(self) -> Path:
        return self.root / "velora-cleanup-native"

    @property
    def supervisor_path(self) -> Path:
        return self.root / "supervise.py"

    def _validate(self) -> None:
        if self.model is not None:
            self._validate_split()
            return
        try:
            if self.root.is_symlink() or self.root.parent.is_symlink() or not self.root.is_dir():
                raise ValueError("native package directory must be local and fixed")
            manifest_path = self.root / "manifest.json"
            _regular(manifest_path, MAX_MANIFEST_BYTES)
            descriptor = os.open(manifest_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(descriptor, "rb") as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode):
                    raise ValueError("native manifest must be a regular file")
                data = stream.read(MAX_MANIFEST_BYTES + 1)
            if len(data) > MAX_MANIFEST_BYTES:
                raise ValueError("native manifest exceeds size bound")
            manifest = _json_object(data)
            expected = {
                "schema": 1, "checkpoint": "G", "model_sha256": MODEL_SHA256,
                "binary_sha256": BINARY_SHA256, "supervisor_sha256": SUPERVISOR_SHA256,
            }
            for key, value in expected.items():
                if type(manifest.get(key)) is not type(value) or manifest[key] != value:
                    raise ValueError("native manifest identity mismatch: " + key)
            model = _regular(self.model_path, 8 * 1024**3)
            size = manifest.get("model_bytes")
            if type(size) is not int or size != model.st_size:
                raise ValueError("native model size mismatch")
            _regular(self.binary_path, 64 * 1024 * 1024)
            _regular(self.supervisor_path, 256 * 1024)
            if not os.access(self.binary_path, os.X_OK):
                raise ValueError("native worker is not executable")
        except (OSError, UnicodeError, RecursionError) as exc:
            raise ValueError("invalid native package") from exc

    def _signed_manifest(self) -> dict[str, Any] | None:
        """Packaging record for a worker re-signed inside the app bundle.

        Code signing rewrites the binary, so make-app.sh records the signed
        bytes' SHA beside the pinned build SHA it verified before signing.
        """
        path = self.root / "manifest.json"
        if not path.exists() and not path.is_symlink():
            return None
        _regular(path, MAX_MANIFEST_BYTES)
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            data = stream.read(MAX_MANIFEST_BYTES + 1)
        if len(data) > MAX_MANIFEST_BYTES:
            raise ValueError("native manifest exceeds size bound")
        manifest = _json_object(data)
        signed = manifest.get("signed_binary_sha256")
        if (type(manifest.get("schema")) is not int or manifest["schema"] != 1
                or manifest.get("binary_sha256") != BINARY_SHA256
                or manifest.get("supervisor_sha256") != SUPERVISOR_SHA256
                or not isinstance(signed, str) or len(signed) != 64
                or signed.strip("0123456789abcdef")):
            raise ValueError("native worker manifest identity mismatch")
        return manifest

    def _validate_split(self) -> None:
        try:
            if self.root.is_symlink() or not self.root.is_dir():
                raise ValueError("native worker directory must be local and fixed")
            if _regular(self.model_path, 8 * 1024**3).st_size != MODEL_BYTES:
                raise ValueError("native model size mismatch")
            _regular(self.binary_path, 64 * 1024 * 1024)
            _regular(self.supervisor_path, 256 * 1024)
            if not os.access(self.binary_path, os.X_OK):
                raise ValueError("native worker is not executable")
            self._signed_manifest()
        except (OSError, UnicodeError, RecursionError) as exc:
            raise ValueError("invalid native package") from exc

    def verify(self) -> None:
        self._validate()
        binary_expected = {BINARY_SHA256}
        if self.model is not None:
            manifest = self._signed_manifest()
            if manifest is not None:
                binary_expected = {manifest["signed_binary_sha256"]}
        if _sha256(self.binary_path) not in binary_expected:
            raise ValueError("native package SHA256 mismatch: " + self.binary_path.name)
        if _sha256(self.supervisor_path) != SUPERVISOR_SHA256:
            raise ValueError("native package SHA256 mismatch: " + self.supervisor_path.name)


def native_model_dir(home: Path | str | None = None) -> Path:
    """Velora-owned destination for the downloaded production weights."""
    return (Path(home) if home is not None else velora_home()) / "models" / "lfm3"


def native_model_candidates(home: Path | str | None = None) -> list[Path]:
    """Downloaded weights first, then a legacy trial kit's identical weights."""
    base = Path(home) if home is not None else velora_home()
    return [native_model_dir(base) / "model.gguf",
            base / "experimental" / "lfm3-native-v1" / "model.gguf"]


def native_worker_dirs() -> list[Path]:
    """Explicit override, then the app bundle's Resources/native.

    The app exports its bundled Resources/Models directory; the signed native
    worker ships beside it in Resources/native.
    """
    dirs = []
    explicit = os.environ.get("VELORA_NATIVE_BINARY_DIR")
    if explicit:
        dirs.append(Path(explicit).expanduser().resolve())
    bundled_models = os.environ.get("VELORA_BUNDLED_MODELS_DIR")
    if bundled_models:
        dirs.append(Path(bundled_models).expanduser().resolve().parent / "native")
    return dirs


def discover_package(home: Path | str | None = None) -> NativePackage | None:
    """Stat-only discovery; never hashes (status calls this on the event loop)."""
    base = Path(home) if home is not None else velora_home()
    package = NativePackage(base / "experimental" / "lfm3-native-v1")
    try:
        package._validate()
        return package
    except (OSError, ValueError):
        pass
    for model in native_model_candidates(base):
        for directory in native_worker_dirs():
            package = NativePackage(directory, model)
            try:
                package._validate()
                return package
            except (OSError, ValueError):
                continue
    return None


def _process_table() -> dict[int, tuple[int, int, str]]:
    """Inspect ownership without importing platform/process dependencies."""
    result = subprocess.run(
        ["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat="],
        capture_output=True, timeout=.5, check=True,
    )
    if len(result.stdout) > MAX_FRAME:
        raise RuntimeError("native process inventory exceeded bound")
    table = {}
    for line in result.stdout.splitlines():
        pid, parent, group, state = line.split(maxsplit=3)
        table[int(pid)] = (int(parent), int(group), state.decode("ascii"))
    return table


class NativeRuntime:
    """One in-flight operation, with close able to interrupt that operation.

    The supervisor is our child; its independently grouped GPU worker is its
    child. Normal shutdown lets the supervisor reap it. Escalation kills the
    worker group before killing the supervisor and verifies neither can run.
    A failed reap keeps ownership and prevents a new lifetime from starting.
    """

    def __init__(self, package: NativePackage):
        self.package = package
        self.ready: dict[str, Any] = {}
        self.unhealthy = False
        self.pid: int | None = None
        self._loaded = False
        self._process: asyncio.subprocess.Process | None = None
        self._spawn_task: asyncio.Task | None = None
        self._workers: set[int] = set()
        self._messages: asyncio.Queue | None = None
        self._reader_task: asyncio.Task | None = None
        self._stop_task: asyncio.Task | None = None
        self._background_stop: asyncio.Task | None = None
        self._lock = asyncio.Lock()
        self._epoch = 0
        self._counter = 0
        self._cancelled_ids: set[str] = set()

    @property
    def loaded(self) -> bool:
        return self._loaded and self._process is not None and self._process.returncode is None

    @staticmethod
    def _notify(queue: asyncio.Queue, value: Any) -> None:
        # Terminal failure replaces queued data; no stale EOS can escape.
        while not queue.empty():
            queue.get_nowait()
        queue.put_nowait(value)

    async def _read_output(self, process, queue) -> None:
        try:
            while True:
                line = await process.stdout.readline()
                if not line or not line.endswith(b"\n"):
                    raise RuntimeError("native supervisor output EOF")
                if len(line) > MAX_FRAME + 1:
                    raise RuntimeError("native response frame exceeded 1 MiB")
                value = _json_object(line)
                if not isinstance(value.get("event"), str):
                    raise ValueError("native response event must be a string")
                if "id" in value and (not isinstance(value["id"], str) or not 1 <= len(value["id"]) <= 128):
                    raise ValueError("native response id must be a bounded string")
                if value.get("event") in {"fatal", "supervisor_failure"}:
                    raise RuntimeError("native process reported failure")
                queue.put_nowait(value)
        except asyncio.CancelledError:
            raise
        except (OSError, ValueError, RuntimeError, RecursionError, asyncio.QueueFull) as exc:
            self._notify(queue, RuntimeError("native transport failed: " + type(exc).__name__))
            if self._process is process and not (self._stop_task and not self._stop_task.done()):
                self.unhealthy = True
                self._background_stop = asyncio.create_task(self._retire_background(process))

    async def _retire_background(self, process) -> None:
        if self._process is process:
            with contextlib.suppress(RuntimeError):
                await self._retire()

    async def _receive(self, deadline: float, cancel_event=None) -> dict:
        while True:
            if cancel_event is not None and cancel_event.is_set():
                raise asyncio.CancelledError
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("native receive deadline")
            try:
                value = await asyncio.wait_for(self._messages.get(), min(POLL_S, remaining))
            except TimeoutError:
                continue
            if isinstance(value, Exception):
                # Other waiters must observe the same terminal failure.
                self._notify(self._messages, value)
                raise value
            return value

    async def _write(self, process, value: dict, deadline: float) -> None:
        data = (json.dumps(value, ensure_ascii=False, allow_nan=False) + "\n").encode("utf-8")
        if len(data) > MAX_FRAME + 1:
            raise ValueError("native request frame exceeded 1 MiB")
        remaining = min(WRITE_TIMEOUT_S, deadline - time.monotonic())
        if remaining <= 0:
            raise TimeoutError("native write deadline")
        process.stdin.write(data)
        await asyncio.wait_for(process.stdin.drain(), remaining)

    async def _remember_workers(self, process) -> dict[int, tuple[int, int, str]]:
        table = await asyncio.to_thread(_process_table)
        descendants = {process.pid}
        for _ in range(4):
            descendants.update(pid for pid, (parent, _group, _state) in table.items() if parent in descendants)
        self._workers.update(
            pid for pid in descendants - {process.pid}
            if table[pid][1] == pid
        )
        return table

    async def _check_ready(self, value: dict, process) -> None:
        expected = {
            "event": "ready", "protocol": 1, "model_sha256": MODEL_SHA256,
            "llama_commit": LLAMA_COMMIT, "architecture": "lfm3",
            "context_tokens": CONTEXT_TOKENS, "copy_draft": True,
            "copy_draft_max": DRAFT_TOKENS, "prefix_reuse": True,
            "prefill_batch_tokens": PREFILL_BATCH_TOKENS, "max_output_tokens": MAX_OUTPUT_TOKENS,
            "batch_tokens": PREFILL_BATCH_TOKENS, "ubatch_tokens": PREFILL_BATCH_TOKENS, "swa_full": False,
            "max_rss_mb": 8192,
            "student_prefix_cache": False, "research_long_context": True,
            "recurrent_rollback": False, "recurrent_snapshots": 0,
            "bounded_swa": True, "backend_token_only": False,
            "sampling": "upstream_cpu_greedy", "trace_runtime": False,
        }
        for key, expected_value in expected.items():
            if type(value.get(key)) is not type(expected_value) or value[key] != expected_value:
                raise RuntimeError("native ready mismatch: " + key)
        pid = value.get("pid")
        if type(pid) is not int or pid <= 1 or pid in {os.getpid(), process.pid}:
            raise RuntimeError("native ready mismatch: pid")
        table = await self._remember_workers(process)
        if pid not in self._workers or table[pid][0] != process.pid or table[pid][2].startswith("Z"):
            raise RuntimeError("native ready worker ownership mismatch")
        self.pid = pid

    async def load(self, cancel_event=None) -> dict:
        async with self._lock:
            return await self._load_locked(cancel_event)

    async def _load_locked(self, cancel_event=None) -> dict:
        if self._stop_task is not None:
            await self._wait_stop(self._stop_task)
        if self.loaded:
            return self.ready
        if cancel_event is not None and cancel_event.is_set():
            raise asyncio.CancelledError
        if self._process is not None:
            await self._retire()
        epoch = self._epoch
        try:
            await asyncio.to_thread(self.package.verify)
            if epoch != self._epoch or (cancel_event is not None and cancel_event.is_set()):
                raise asyncio.CancelledError
            command = [
                sys.executable, str(self.package.supervisor_path),
                str(self.package.binary_path), str(self.package.model_path), MODEL_SHA256,
                "--research-long-context", "--context", str(CONTEXT_TOKENS), "--max-rss-mb", "8192",
                "--bounded-swa", "--copy-draft", "--draft-max", str(DRAFT_TOKENS), "--prefix-cache",
                "--prefill-batch", str(PREFILL_BATCH_TOKENS), "--max-output-tokens", str(MAX_OUTPUT_TOKENS),
                "--startup-deadline-ms", str(max(1, min(120000, int(LOAD_TIMEOUT_S * 1000)))),
                "--hard-grace-ms", str(max(0, min(10000, int(HARD_GRACE_S * 1000)))),
            ]
            # Shield spawn so cancellation cannot lose a child between fork and
            # receiving its Process handle. Finish acquiring it before teardown.
            self._spawn_task = asyncio.create_task(asyncio.create_subprocess_exec(
                *command, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL, start_new_session=True, limit=MAX_FRAME + 1,
            ))
            process = await asyncio.wait_for(asyncio.shield(self._spawn_task), SPAWN_TIMEOUT_S)
            self._process = process
            if epoch != self._epoch:
                raise RuntimeError("native load was closed")
            self._messages = asyncio.Queue(maxsize=4)
            self._reader_task = asyncio.create_task(self._read_output(process, self._messages))
            ready = await self._receive(time.monotonic() + LOAD_TIMEOUT_S + RESPONSE_GRACE_S, cancel_event)
            await self._check_ready(ready, process)
            if epoch != self._epoch:
                raise RuntimeError("native load was closed")
            self.ready = ready
            self._loaded = True
            self.unhealthy = False
            return ready
        except BaseException as exc:
            self.unhealthy = not isinstance(exc, asyncio.CancelledError)
            await self._retire()
            raise

    async def generate(self, system, user, *, max_tokens, deadline_ms, draft_text="", cancel_event=None) -> dict:
        validate_request(system, user, max_tokens, deadline_ms, draft_text)
        if cancel_event is not None and cancel_event.is_set():
            return {"event": "result", "status": "cancelled", "text": "", "partial_text": ""}
        async with self._lock:
            self._counter += 1
            identity = "native-" + str(self._counter)
            try:
                if self.unhealthy:
                    return {"event": "error", "status": "native_unhealthy", "text": "", "partial_text": ""}
                await self._load_locked(cancel_event)
                process = self._process
                end = time.monotonic() + deadline_ms / 1000 + HARD_GRACE_S + RESPONSE_GRACE_S
                await self._write(process, {
                    "op": "generate", "id": identity, "system": system, "user": user,
                    "max_tokens": max_tokens, "deadline_ms": deadline_ms, "draft_text": draft_text,
                }, end)
                cancelled = False
                while True:
                    if cancel_event is not None and cancel_event.is_set() and not cancelled:
                        cancelled = True
                        end = min(end, time.monotonic() + CANCEL_GRACE_S + RESPONSE_GRACE_S)
                        if len(self._cancelled_ids) >= 8:
                            raise RuntimeError("native cancellation acknowledgements missing")
                        self._cancelled_ids.add(identity)
                        await self._write(process, {"op": "cancel", "id": identity}, end)
                    try:
                        response = await self._receive(min(end, time.monotonic() + POLL_S))
                    except TimeoutError:
                        if time.monotonic() < end:
                            continue
                        raise
                    event = response.get("event")
                    if event == "cancel_ack" and response.get("id") in self._cancelled_ids:
                        self._cancelled_ids.discard(response["id"])
                        continue
                    if response.get("id") != identity:
                        raise RuntimeError("native response identity mismatch")
                    if event not in {"result", "error"}:
                        raise RuntimeError("unexpected native response event")
                    if event == "result" and not isinstance(response.get("status"), str):
                        raise RuntimeError("native result status missing")
                    if event == "error":
                        response.setdefault("status", "native_request_error")
                    if cancelled or (cancel_event is not None and cancel_event.is_set()):
                        response["status"] = "cancelled"
                    if response.get("status") != "eos" or event != "result":
                        response["text"] = ""
                    elif not isinstance(response.get("text"), str):
                        raise RuntimeError("native result text missing")
                    response["partial_text"] = ""
                    return response
            except asyncio.CancelledError:
                await self._retire()
                raise
            except (OSError, ValueError, RuntimeError, TimeoutError) as exc:
                self.unhealthy = True
                await self._retire()
                return {"event": "error", "id": identity, "status": "native_transport_failure",
                        "error_type": type(exc).__name__, "text": "", "partial_text": ""}

    async def _wait_stop(self, task) -> None:
        cancelled = False
        while not task.done():
            try:
                await asyncio.shield(task)
            except asyncio.CancelledError:
                cancelled = True
        task.result()
        if cancelled:
            raise asyncio.CancelledError

    async def _retire(self) -> None:
        if self._stop_task is None or self._stop_task.done():
            self._epoch += 1
            self._loaded = False
            self.ready = {}
            if self._messages is not None:
                self._notify(self._messages, RuntimeError("native runtime closed"))
            self._stop_task = asyncio.create_task(self._stop(self._process))
        await self._wait_stop(self._stop_task)

    async def aclose(self) -> None:
        await self._retire()

    async def _stop(self, process) -> None:
        if process is None and self._spawn_task is not None:
            try:
                process = await asyncio.wait_for(asyncio.shield(self._spawn_task), SPAWN_TIMEOUT_S)
                self._process = process
            except TimeoutError as exc:
                self.unhealthy = True
                raise RuntimeError("native spawn did not settle; ownership retained") from exc
            except Exception:
                # A failed create_subprocess_exec owns no child handle.
                self._spawn_task = None
                return
        if process is None:
            return
        if self._reader_task is not None:
            self._reader_task.cancel()
            await asyncio.gather(self._reader_task, return_exceptions=True)

        async def drain():
            while await process.stdout.read(65536):
                pass

        draining = asyncio.create_task(drain())

        async def wait_for_exit(seconds):
            end = time.monotonic() + seconds
            while True:
                table = await self._remember_workers(process)
                running = [pid for pid in self._workers if pid in table and not table[pid][2].startswith("Z")]
                if process.returncode is not None and not running:
                    await asyncio.wait_for(process.wait(), max(.01, end - time.monotonic()))
                    return True
                if time.monotonic() >= end:
                    return False
                await asyncio.sleep(POLL_S)

        async def send_group(pid, signum):
            table = await asyncio.to_thread(_process_table)
            entry = table.get(pid)
            if entry is None or entry[2].startswith("Z"):
                return
            if entry[1] != pid:
                raise RuntimeError("native process group identity changed; ownership retained")
            with contextlib.suppress(ProcessLookupError):
                os.killpg(pid, signum)

        try:
            await self._remember_workers(process)
            if process.returncode is None:
                with contextlib.suppress(OSError, RuntimeError, TimeoutError):
                    await self._write(process, {"op": "shutdown"}, time.monotonic() + WRITE_TIMEOUT_S)
            done = await wait_for_exit(SHUTDOWN_GRACE_S)
            if not done:
                await send_group(process.pid, signal.SIGTERM)
                for pid in self._workers:
                    await send_group(pid, signal.SIGTERM)
                done = await wait_for_exit(TERMINATE_GRACE_S)
            if not done:
                # Give the owner a chance to reap its child before its own KILL.
                for pid in self._workers:
                    await send_group(pid, signal.SIGKILL)
                done = await wait_for_exit(KILL_GRACE_S)
            if not done:
                await send_group(process.pid, signal.SIGKILL)
                done = await wait_for_exit(KILL_GRACE_S)
            if not done:
                self.unhealthy = True
                raise RuntimeError("native processes did not exit; ownership retained")
            self._process = None
            self._spawn_task = None
            self._workers.clear()
            self._cancelled_ids.clear()
            self.pid = None
            self._reader_task = None
        except (OSError, subprocess.SubprocessError) as exc:
            self.unhealthy = True
            raise RuntimeError("could not verify native process exit; ownership retained") from exc
        finally:
            if process.stdin is not None:
                process.stdin.close()
            draining.cancel()
            await asyncio.gather(draining, return_exceptions=True)
