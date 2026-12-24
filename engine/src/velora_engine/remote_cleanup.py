"""Optional writing backends outside the engine: Ollama and agent CLIs.

Local cleanup stays the default and the fallback. A backend here is opt-in
(`cleanup_backend`), and every failure — not installed, timeout, network
error, refused output — returns `ok=False` so the caller cleans on the Mac
instead. A dictation never fails because of a backend.

An Ollama tag served from ollama.com (`remote_host` in `/api/tags`, or a
`cloud` tag suffix) and every CLI send the transcript off this Mac.
"""

from __future__ import annotations

import asyncio
import contextlib
import glob
import http.client
import json
import logging
import os
import shutil
import signal
import tempfile
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .config import CLEANUP_CLIS

log = logging.getLogger("velora.remote_cleanup")

OLLAMA_HOST = "127.0.0.1"
OLLAMA_PORT = 11434
OLLAMA_KEEP_ALIVE = "10m"
DETECT_TIMEOUT_S = 0.6
# Fast writing models to suggest first when the user has pulled them.
PREFERRED_OLLAMA_MODELS = (
    "deepseek-v4.1-flash:1214-cloud",
    "deepseek-v4.1-flash:1017-cloud",
    "deepseek-v4.1-flash:cloud",
    "glm-5.3-flash:cloud",
)
OLLAMA_TIMEOUT_S = (3.0, 12.0)  # floor, ceiling
CLI_TIMEOUT_S = (12.0, 30.0)
BENCHMARK_SAMPLE = (
    "um so i was thinking we should uh ship the the update on friday "
    "no wait monday and tell priya about it"
)


@dataclass(frozen=True)
class RemoteResult:
    text: str
    ok: bool
    ms: int
    reason: str = ""


def is_cloud_model(entry: dict[str, Any]) -> bool:
    """True when Ollama runs this tag on ollama.com, not on this Mac."""
    name = str(entry.get("name") or entry.get("model") or "")
    tag = name.rsplit(":", 1)[-1] if ":" in name else ""
    return bool(entry.get("remote_host")) or tag == "cloud" or tag.endswith("-cloud")


def recommended_ollama_model(models: list[dict[str, Any]]) -> str | None:
    """The model to preselect: a known fast cloud model, else the first
    cloud model, else the first local one."""
    names = [model["name"] for model in models]
    for preferred in PREFERRED_OLLAMA_MODELS:
        if preferred in names:
            return preferred
    cloud = [model["name"] for model in models if model["cloud"]]
    return (cloud or names or [None])[0]


def remote_timeout_s(backend: str, text: str) -> float:
    floor, ceiling = CLI_TIMEOUT_S if backend == "cli" else OLLAMA_TIMEOUT_S
    return min(ceiling, floor + len(text) / 400.0)


def _search_path() -> str:
    """PATH for finding and running CLIs. The app starts the engine with a
    bare PATH, so add the places Homebrew, npm, bun and the installers use."""
    home = Path.home()
    extra = [
        home / ".local/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin"),
        home / ".bun/bin", home / ".npm-global/bin", home / ".cargo/bin", home / "bin",
        home / ".claude/local",
    ]
    extra += [Path(path) for path in sorted(
        glob.glob(str(home / ".nvm/versions/node/*/bin")), reverse=True)]
    seen: dict[str, None] = {}
    for part in os.environ.get("PATH", "").split(os.pathsep) + [str(path) for path in extra]:
        if part:
            seen.setdefault(part)
    return os.pathsep.join(seen)


def detect_clis() -> list[dict[str, str]]:
    path = _search_path()
    found = []
    for name in CLEANUP_CLIS:
        location = shutil.which(name, path=path)
        if location:
            found.append({"name": name, "path": location})
    return found


def _cli_prompt(system: str, examples: list[tuple[str, str]] | tuple) -> str:
    parts = [system]
    if examples:
        parts.append("Examples:\n" + "\n\n".join(
            f"Input: {spoken}\nOutput: {wanted}" for spoken, wanted in examples))
    parts.append("Reply with the cleaned text only: no preamble, no quotes, no explanation.")
    return "\n\n".join(parts)


# Skipping the user's MCP servers, skills and settings files took one cleanup
# from 11 s to 2.5 s here, and kept personal instructions out of the reply.
# Older claude builds reject these flags; `basic` leaves them out.
_CLAUDE_ISOLATION = ("--strict-mcp-config", "--disable-slash-commands", "--setting-sources", "")


def cli_command(name: str, path: str, system: str, user: str,
                output_file: str, *, basic: bool = False) -> tuple[list[str], str | None]:
    """Fast non-interactive invocation: no tools, no session, no project
    files. Returns (argv, stdin text or None)."""
    if name == "claude":
        return ([path, "-p", "--model", "haiku", "--no-session-persistence", "--tools", "",
                 *(() if basic else _CLAUDE_ISOLATION), "--system-prompt", system], user)
    if name == "pi":
        return ([path, "-p", "--no-extensions", "--no-skills", "--no-context-files",
                 "--no-prompt-templates", "--no-session", "--no-tools", "--thinking", "off",
                 "--system-prompt", system, "--", user], None)
    combined = f"{system}\n\nTranscript:\n{user}"
    if name == "codex":
        return ([path, "exec", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only",
                 "--color", "never", "-o", output_file, "-"], combined)
    if name == "gemini":
        return ([path, "-p", combined, "-o", "text"], None)
    raise ValueError(f"unknown cleanup CLI: {name}")


class _UnknownFlag(RuntimeError):
    """An older CLI build rejected a flag; run again without the extras."""


class OllamaClient:
    """One kept-alive HTTP connection to the local Ollama server."""

    def __init__(self, host: str = OLLAMA_HOST, port: int = OLLAMA_PORT) -> None:
        self.host = host
        self.port = port
        self._conn: http.client.HTTPConnection | None = None
        self._lock = threading.Lock()

    def close(self) -> None:
        """Safe from any thread: also unblocks a request waiting on the socket."""
        conn, self._conn = self._conn, None
        if conn is not None:
            try:
                if conn.sock is not None:
                    conn.sock.close()
                conn.close()
            except Exception:  # noqa: BLE001
                pass

    def _request(self, method: str, path: str, body: dict[str, Any] | None,
                 timeout_s: float) -> tuple[int, bytes]:
        payload = json.dumps(body).encode("utf-8") if body is not None else None
        headers = {"Content-Type": "application/json", "Connection": "keep-alive"}
        with self._lock:
            for attempt in (0, 1):
                if self._conn is None:
                    self._conn = http.client.HTTPConnection(self.host, self.port, timeout=timeout_s)
                conn = self._conn
                try:
                    if conn.sock is not None:
                        conn.sock.settimeout(timeout_s)
                    conn.request(method, path, body=payload, headers=headers)
                    response = conn.getresponse()
                    return response.status, response.read()
                except (http.client.HTTPException, ConnectionError, BrokenPipeError) as exc:
                    # A kept-alive socket the server already closed: one fresh try.
                    self.close()
                    if attempt:
                        raise ConnectionError(str(exc)) from exc
                except Exception:
                    self.close()
                    raise
        raise ConnectionError("ollama request failed")

    def tags(self, timeout_s: float = DETECT_TIMEOUT_S) -> list[dict[str, Any]]:
        status, body = self._request("GET", "/api/tags", None, timeout_s)
        if status != 200:
            raise ConnectionError(f"ollama /api/tags returned {status}")
        models = json.loads(body).get("models") or []
        out = []
        for entry in models:
            if not isinstance(entry, dict):
                continue
            name = entry.get("name") or entry.get("model")
            capabilities = entry.get("capabilities")
            if isinstance(capabilities, list) and "completion" not in capabilities:
                continue  # an embedding model cannot write
            if isinstance(name, str) and name:
                out.append({"name": name, "cloud": is_cloud_model(entry),
                            "size": int(entry.get("size") or 0)})
        return out

    def chat(self, model: str, system: str, user: str,
             examples: list[tuple[str, str]] | tuple = (), *, timeout_s: float) -> str:
        messages = [{"role": "system", "content": system}]
        for spoken, wanted in examples:
            messages.append({"role": "user", "content": spoken})
            messages.append({"role": "assistant", "content": wanted})
        messages.append({"role": "user", "content": user})
        body: dict[str, Any] = {
            "model": model, "messages": messages, "stream": False, "think": False,
            "keep_alive": OLLAMA_KEEP_ALIVE,
            # Cleanup copies most of its input: a tight ceiling bounds a
            # model that starts answering instead.
            "options": {"temperature": 0, "num_predict": min(4096, 64 + len(user) // 2)},
        }
        status, raw = self._request("POST", "/api/chat", body, timeout_s)
        if status == 400 and b"think" in raw.lower():
            body.pop("think")
            status, raw = self._request("POST", "/api/chat", body, timeout_s)
        if status != 200:
            raise ConnectionError(f"ollama /api/chat returned {status}: {raw[:200]!r}")
        reply = json.loads(raw)
        text = (reply.get("message") or {}).get("content")
        if not isinstance(text, str):
            raise ValueError("ollama reply had no message content")
        return text

    def warm(self, model: str | None, cloud: bool) -> None:
        """Open the connection; load a local model's weights (cloud has none)."""
        if model and not cloud:
            self._request("POST", "/api/generate",
                          {"model": model, "keep_alive": OLLAMA_KEEP_ALIVE}, 20.0)
        else:
            self._request("GET", "/api/version", None, DETECT_TIMEOUT_S)


def _strip_wrapping(text: str) -> str:
    """Models wrap a reply in quotes or a code fence more often than users dictate one."""
    out = text.strip()
    if out.startswith("```") and out.endswith("```") and out.count("```") == 2:
        out = out[3:-3].strip()
        first, _, rest = out.partition("\n")
        if rest and first.strip().isalpha():
            out = rest.strip()
    return out


class RemoteCleanup:
    """Runs one cleanup on Ollama or a CLI, bounded by a wall-clock timeout."""

    def __init__(self) -> None:
        self.ollama = OllamaClient()
        self._models: list[dict[str, Any]] | None = None
        self._clis: dict[str, str] | None = None
        self._basic_clis: set[str] = set()  # CLIs that rejected the fast flags

    def close(self) -> None:
        self.ollama.close()

    # ---- detection ----
    async def detect(self) -> dict[str, Any]:
        loop = asyncio.get_running_loop()
        try:
            models = await loop.run_in_executor(None, self.ollama.tags)
            available = True
        except Exception as exc:  # noqa: BLE001 — not installed or not running
            log.debug("ollama not available: %s", exc)
            models, available = [], False
        clis = await loop.run_in_executor(None, detect_clis)
        self._models = models
        self._clis = {cli["name"]: cli["path"] for cli in clis}
        return {
            "ollama": {"available": available, "models": models,
                       "recommended": recommended_ollama_model(models)},
            "clis": clis,
        }

    async def ollama_model(self, configured: str, *, allow_cloud: bool = False
                           ) -> tuple[str | None, bool]:
        """(model to call, whether it is a cloud model).

        With no model saved, a dictation only ever picks a model that runs
        on this Mac: words leave the machine for a cloud model the user
        chose by name, never for one picked on their behalf. `allow_cloud`
        is for the speed test, which sends a fixed sample sentence.
        """
        if self._models is None:
            await self.detect()
        models = self._models or []
        name = configured or (
            recommended_ollama_model(models) if allow_cloud
            else next((model["name"] for model in models if not model["cloud"]), None))
        cloud = next((model["cloud"] for model in models if model["name"] == name),
                     is_cloud_model({"name": name or ""}))
        return name, cloud

    async def cli_path(self, name: str) -> str | None:
        if self._clis is None:
            await self.detect()
        return (self._clis or {}).get(name)

    # ---- running ----
    async def warm(self, backend: str, model: str) -> None:
        if backend != "ollama":
            return
        try:
            name, cloud = await self.ollama_model(model)
            await asyncio.get_running_loop().run_in_executor(None, self.ollama.warm, name, cloud)
        except Exception as exc:  # noqa: BLE001 — warm-up is best effort
            log.debug("ollama warm-up failed: %s", exc)

    async def run(
        self, backend: str, target: str, system: str, user: str,
        examples: list[tuple[str, str]] | tuple = (), *,
        timeout_s: float, cancel_event: threading.Event | None = None,
    ) -> RemoteResult:
        """Never raises. `target` is the Ollama tag or the CLI name."""
        started = time.perf_counter()

        def done(text: str, ok: bool, reason: str = "") -> RemoteResult:
            return RemoteResult(text, ok, int((time.perf_counter() - started) * 1000), reason)

        try:
            if backend == "ollama":
                model, _cloud = await self.ollama_model(target)
                if not model:
                    return done(user, False, "ollama_no_model")
                work = asyncio.ensure_future(asyncio.get_running_loop().run_in_executor(
                    None, lambda: self.ollama.chat(model, system, user, examples, timeout_s=timeout_s)))
                abort = self.ollama.close
            elif backend == "cli":
                path = await self.cli_path(target)
                if not path:
                    return done(user, False, "cli_not_found")
                work = asyncio.ensure_future(self._run_cli(target, path, system, user, examples))
                abort = work.cancel
            else:
                return done(user, False, "unknown_backend")
            deadline = started + timeout_s
            while not work.done():
                remaining = deadline - time.perf_counter()
                if remaining <= 0 or (cancel_event is not None and cancel_event.is_set()):
                    abort()
                    work.cancel()
                    await asyncio.gather(work, return_exceptions=True)
                    return done(user, False, "cancelled" if remaining > 0 else "timeout")
                await asyncio.wait({work}, timeout=min(remaining, 0.05))
            text = _strip_wrapping(work.result())
            if not text:
                return done(user, False, "empty_output")
            return done(text, True)
        except asyncio.CancelledError:
            raise
        except TimeoutError:  # the client's own socket limit beat the deadline above
            return done(user, False, "timeout")
        except Exception as exc:  # noqa: BLE001 — every failure means "clean locally"
            log.warning("%s cleanup failed: %s", backend, exc)
            return done(user, False, f"error:{type(exc).__name__}")

    async def _run_cli(self, name: str, path: str, system: str, user: str,
                       examples: list[tuple[str, str]] | tuple) -> str:
        try:
            return await self._run_cli_once(name, path, system, user, examples)
        except _UnknownFlag:
            self._basic_clis.add(name)
            return await self._run_cli_once(name, path, system, user, examples)

    async def _run_cli_once(self, name: str, path: str, system: str, user: str,
                            examples: list[tuple[str, str]] | tuple) -> str:
        # An empty working directory: no project instructions, nothing to read.
        with tempfile.TemporaryDirectory(prefix="velora-cli-") as workdir:
            output_file = os.path.join(workdir, "reply.txt")
            basic = name in self._basic_clis
            argv, stdin_text = cli_command(name, path, _cli_prompt(system, examples), user,
                                           output_file, basic=basic)
            env = {**os.environ, "PATH": _search_path(), "NO_COLOR": "1"}
            process = await asyncio.create_subprocess_exec(
                *argv, cwd=workdir, env=env,
                stdin=asyncio.subprocess.PIPE if stdin_text is not None else asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                # Its own process group: a timeout must also end the helpers a
                # CLI starts, or they hold the pipes open and the wait hangs.
                start_new_session=True,
            )
            try:
                stdout, stderr = await process.communicate(
                    stdin_text.encode("utf-8") if stdin_text is not None else None)
            except asyncio.CancelledError:
                with contextlib.suppress(ProcessLookupError, PermissionError):
                    os.killpg(process.pid, signal.SIGKILL)
                with contextlib.suppress(Exception):
                    await asyncio.wait_for(process.wait(), 2.0)
                raise
            if process.returncode != 0:
                detail = stderr.decode("utf-8", "replace")[-200:]
                if not basic and name == "claude" and "unknown option" in detail.lower():
                    raise _UnknownFlag(detail)
                raise RuntimeError(f"{name} exited {process.returncode}: {detail}")
            if os.path.exists(output_file):
                return Path(output_file).read_text()
            return stdout.decode("utf-8", "replace")
