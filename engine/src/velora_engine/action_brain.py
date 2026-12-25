"""Action Mode brains outside the engine: Ollama and the agent CLIs.

`stream` yields the brain's text as it is written, so `actions.StepStream` can
hand over the first step while the rest of the plan is still arriving. The
on-device model stays the default and the fallback; it runs in the cleanup
worker, not here.

An Ollama `-cloud` model and every CLI send the command and the screen text off
this Mac, so each is opt-in (Settings, Action planner).
"""

from __future__ import annotations

import asyncio
import contextlib
import http.client
import json
import logging
import os
import signal
import socket
import tempfile
import threading
from collections.abc import AsyncIterator
from pathlib import Path
from urllib.parse import urlsplit

from . import actions
from .remote_cleanup import OLLAMA_KEEP_ALIVE, _search_path, cli_command, detect_clis, is_cloud_model

log = logging.getLogger("velora_engine")

CONNECT_TIMEOUT_S = 3.0
# A local model may have to load first; a cloud one answers in about a second.
FIRST_TOKEN_TIMEOUT_S = 45.0
NEXT_TOKEN_TIMEOUT_S = 20.0
CLI_TIMEOUT_S = 60.0
MAX_REPLY_TOKENS = 2_048
# Ollama's default window is 4k tokens, less than one screen.
LOCAL_OLLAMA_CONTEXT = 16_384
_STREAM_LINE_LIMIT = 4 * 1024 * 1024
_POLL_S = 0.05


class BrainError(Exception):
    """Why a brain could not answer, in words the user can act on."""


async def stream(session: actions.ActionSession,
                 cancel: threading.Event) -> AsyncIterator[str]:
    """The session's brain, as text chunks. Ends early when `cancel` is set."""
    if session.brain == "ollama":
        source = _ollama(session.context.ollama_host, session.context.ollama_model,
                         session.chat_messages(), cancel)
    else:
        source = _cli(session.brain, session.system_prompt,
                      session.flat_message(actions.REMOTE_BUDGET), cancel)
    async with contextlib.aclosing(source):
        async for chunk in source:
            yield chunk


# ---- Ollama ------------------------------------------------------------------

def _connection(host: str) -> http.client.HTTPConnection:
    if not actions.valid_ollama_host(host):
        raise BrainError(f"the Ollama host is not a web address: {host[:80]}")
    parts = urlsplit(host)
    kind = http.client.HTTPSConnection if parts.scheme.lower() == "https" \
        else http.client.HTTPConnection
    return kind(parts.hostname or "", parts.port, timeout=CONNECT_TIMEOUT_S)


def _headers(host: str) -> dict[str, str]:
    headers = {"Content-Type": "application/json"}
    # A signed-in local daemon needs no key. One is only ever sent encrypted.
    key = os.environ.get("OLLAMA_API_KEY", "").strip()
    if key and host.lower().startswith("https://"):
        headers["Authorization"] = f"Bearer {key}"
    return headers


def _request_body(model: str, messages: list[dict[str, str]]) -> dict:
    options: dict[str, object] = {"temperature": 0, "num_predict": MAX_REPLY_TOKENS}
    if not is_cloud_model({"name": model}):
        options["num_ctx"] = LOCAL_OLLAMA_CONTEXT
    return {"model": model, "messages": messages, "stream": True,
            # Thinking first would hold back the first step.
            "think": False, "keep_alive": OLLAMA_KEEP_ALIVE, "options": options}


def _http_error(status: int, body: bytes, model: str) -> BrainError:
    try:
        detail = str(json.loads(body).get("error") or "")
    except (ValueError, AttributeError):
        detail = ""
    if status in (401, 403):
        return BrainError("Ollama is not signed in. Run `ollama signin`")
    if status == 404:
        return BrainError(f"Ollama does not have {model}. Run `ollama pull {model}`")
    if status == 429:
        return BrainError("the Ollama usage limit was reached")
    return BrainError(f"Ollama answered {status} {detail[:160]}".strip())


def content_of(line: bytes) -> str:
    """The text in one NDJSON line; raises on a mid-stream error."""
    try:
        value = json.loads(line)
    except ValueError:
        return ""
    if not isinstance(value, dict):
        return ""
    if value.get("error"):
        raise BrainError(f"Ollama stopped: {str(value['error'])[:160]}")
    content = (value.get("message") or {}).get("content")
    return content if isinstance(content, str) else ""


async def _ollama(host: str, model: str, messages: list[dict[str, str]],
                  cancel: threading.Event) -> AsyncIterator[str]:
    loop = asyncio.get_running_loop()
    queue: asyncio.Queue[str | BaseException | None] = asyncio.Queue()
    connection = _connection(host)
    live: list[socket.socket] = []

    def put(item: str | BaseException | None) -> None:
        with contextlib.suppress(RuntimeError):  # the loop is closing
            loop.call_soon_threadsafe(queue.put_nowait, item)

    def read() -> None:
        try:
            body = _request_body(model, messages)
            while True:
                try:
                    connection.connect()
                except OSError as exc:
                    raise BrainError(f"Ollama is not running at {host}") from exc
                sock = connection.sock
                live[:] = [sock]
                sock.settimeout(FIRST_TOKEN_TIMEOUT_S)
                connection.request("POST", "/api/chat", json.dumps(body), _headers(host))
                response = connection.getresponse()
                if response.status == 200:
                    break
                error = response.read(4_096)
                connection.close()
                # Some models reject the switch instead of ignoring it.
                if response.status == 400 and b"think" in error.lower() and "think" in body:
                    del body["think"]
                    continue
                raise _http_error(response.status, error, model)
            for line in iter(response.readline, b""):
                sock.settimeout(NEXT_TOKEN_TIMEOUT_S)
                text = content_of(line)
                if text:
                    put(text)
            put(None)
        except TimeoutError:
            put(BrainError("Ollama took too long to answer"))
        except BrainError as exc:
            put(exc)
        except Exception as exc:  # noqa: BLE001 — a dropped socket is one more reason
            put(BrainError(f"the Ollama connection failed ({type(exc).__name__})"))
        finally:
            connection.close()

    reader = loop.run_in_executor(None, read)
    try:
        while not cancel.is_set():
            try:
                item = await asyncio.wait_for(queue.get(), _POLL_S)
            except TimeoutError:
                continue
            if item is None:
                return
            if isinstance(item, BaseException):
                raise item
            yield item
    finally:
        # Unblocks a reader waiting on the socket; closing alone would not.
        for sock in live:
            with contextlib.suppress(OSError):
                sock.shutdown(socket.SHUT_RDWR)
        with contextlib.suppress(Exception):
            await reader


# ---- agent CLIs ----------------------------------------------------------------

def _stream_argv(name: str, argv: list[str]) -> list[str]:
    """The cleanup invocation (no tools, no session, no project files), asking
    for token events where the CLI has them. Codex only prints whole messages."""
    if name == "claude":
        return [*argv[:2], "--output-format", "stream-json",
                "--include-partial-messages", "--verbose", *argv[2:]]
    if name == "pi":
        return [*argv[:2], "--mode", "json", *argv[2:]]
    return argv


def cli_delta(name: str, line: bytes) -> str:
    """The reply text in one line of a CLI's event stream."""
    try:
        event = json.loads(line)
    except ValueError:
        return ""
    if not isinstance(event, dict):
        return ""
    if name == "claude":
        delta = (event.get("event") or {}).get("delta") or {}
        return str(delta.get("text") or "") if delta.get("type") == "text_delta" else ""
    message = event.get("assistantMessageEvent") or {}
    return str(message.get("delta") or "") if message.get("type") == "text_delta" else ""


async def _cli(name: str, system: str, message: str,
               cancel: threading.Event) -> AsyncIterator[str]:
    loop = asyncio.get_running_loop()
    found = await loop.run_in_executor(None, detect_clis)
    path = next((cli["path"] for cli in found if cli["name"] == name), None)
    if path is None:
        raise BrainError(f"the {name} command is not installed")

    # An empty working directory: no project instructions, nothing to read.
    with tempfile.TemporaryDirectory(prefix="velora-brain-") as workdir:
        output_file = os.path.join(workdir, "reply.txt")
        argv, stdin_text = cli_command(name, path, system, message, output_file)
        streams = name in ("claude", "pi")
        process = await asyncio.create_subprocess_exec(
            *_stream_argv(name, argv), cwd=workdir,
            env={**os.environ, "PATH": _search_path(), "NO_COLOR": "1"},
            stdin=asyncio.subprocess.PIPE if stdin_text is not None
            else asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            limit=_STREAM_LINE_LIMIT,
            # Its own group: a cancel must also end the helpers a CLI starts.
            start_new_session=True)
        try:
            if stdin_text is not None:
                process.stdin.write(stdin_text.encode("utf-8"))
                with contextlib.suppress(ConnectionError):
                    await process.stdin.drain()
                process.stdin.close()
            deadline = loop.time() + CLI_TIMEOUT_S
            wrote = False
            pending: asyncio.Future | None = None
            while not cancel.is_set():
                if loop.time() > deadline:
                    raise BrainError(f"{name} took too long to answer")
                pending = pending or asyncio.ensure_future(process.stdout.readline())
                done, _ = await asyncio.wait({pending}, timeout=_POLL_S)
                if not done:
                    continue
                line, pending = pending.result(), None
                if not line:
                    break
                text = cli_delta(name, line) if streams else ""
                if text:
                    wrote = True
                    yield text
            if cancel.is_set():
                return
            code = await process.wait()
            if not streams and os.path.exists(output_file):
                text = Path(output_file).read_text(encoding="utf-8", errors="replace")
                wrote = bool(text.strip())
                yield text
            if not wrote:
                raise BrainError(f"{name} gave no answer (exit {code})")
        finally:
            if process.returncode is None:
                with contextlib.suppress(ProcessLookupError, PermissionError):
                    os.killpg(process.pid, signal.SIGKILL)
                with contextlib.suppress(Exception):
                    await asyncio.wait_for(process.wait(), 2.0)
