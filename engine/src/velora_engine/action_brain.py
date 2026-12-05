"""Pluggable Action Mode planner backends.

Velora's default Action Mode planner is 100% on-device via the local MLX
cleanup worker (``backend == "local"``). Power users who already have a local
coding/assistant CLI installed (``claude``, ``codex``, or ``pi``) can
explicitly opt into using it as the Action Mode planner in Settings.

Every backend returns the exact same ``BrainReply`` duck-type that
``server._run_action_turn`` consumes — every proposed turn still passes through
``ActionSession.accept_reply`` -> ``validate_plan`` and Swift's independent
``ActionPlan.decode`` safety gate.
"""

from __future__ import annotations

import asyncio
from dataclasses import dataclass
import logging
import os
import shutil
import threading

log = logging.getLogger("velora_engine")

SUPPORTED_BACKENDS = frozenset(("local", "claude", "codex", "pi"))
_DEFAULT_CLI_PATHS = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
    os.path.expanduser("~/.local/bin"),
    os.path.expanduser("~/.bun/bin"),
)


@dataclass
class BrainReply:
    text: str
    applied: bool = True
    reason: str = ""


def resolve_cli_binary(backend: str) -> str | None:
    if backend not in ("claude", "codex", "pi"):
        return None
    found = shutil.which(backend)
    if found:
        return found
    for directory in _DEFAULT_CLI_PATHS:
        candidate = os.path.join(directory, backend)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def build_cli_command(backend: str, binary: str, prompt: str, message: str) -> list[str]:
    """Build the non-interactive argv for one supported local CLI brain."""
    combined = (
        f"{prompt}\n\n"
        f"USER MESSAGE:\n{message}\n\n"
        "Respond with ONLY the single JSON object and nothing else."
    )
    if backend == "claude":
        return [
            binary, "-p", combined,
            "--output-format", "text",
            "--no-session-persistence",
        ]
    if backend == "codex":
        return [binary, "exec", "--skip-git-repo-check", combined]
    if backend == "pi":
        return [binary, "-p", combined]
    raise ValueError(f"unsupported CLI brain backend: {backend}")


async def plan_with_cli_brain(
    backend: str,
    message: str,
    prompt: str,
    *,
    timeout_ms: int = 35_000,
    cancel_event: threading.Event | None = None,
) -> BrainReply:
    """Invoke an opt-in local CLI brain (`claude`, `codex`, or `pi`) as one turn."""
    binary = resolve_cli_binary(backend)
    if binary is None:
        return BrainReply(
            text="",
            applied=False,
            reason=f"cli_not_found:{backend}",
        )

    argv = build_cli_command(backend, binary, prompt, message)
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        log.warning("action brain %s failed to spawn: %s", backend, exc)
        return BrainReply(text="", applied=False, reason="spawn_failed")

    timeout_s = max(5.0, timeout_ms / 1000.0)
    comm_task = asyncio.create_task(proc.communicate())
    try:
        elapsed = 0.0
        poll_interval = 0.1
        while not comm_task.done():
            if cancel_event is not None and cancel_event.is_set():
                proc.kill()
                comm_task.cancel()
                return BrainReply(text="", applied=False, reason="cancelled")
            if elapsed >= timeout_s:
                proc.kill()
                comm_task.cancel()
                return BrainReply(text="", applied=False, reason="timeout")
            done, _ = await asyncio.wait({comm_task}, timeout=poll_interval)
            if done:
                break
            elapsed += poll_interval
        stdout, stderr = await comm_task
    except asyncio.CancelledError:
        try:
            proc.kill()
        except ProcessLookupError:
            pass
        raise
    except Exception as exc:  # noqa: BLE001
        log.warning("action brain %s error: %s", backend, exc)
        try:
            proc.kill()
        except ProcessLookupError:
            pass
        return BrainReply(text="", applied=False, reason="failed")

    text = stdout.decode("utf-8", errors="replace").strip()
    if proc.returncode != 0 or not text:
        err = stderr.decode("utf-8", errors="replace").strip()[:160]
        log.info("action brain %s exited %s: %s", backend, proc.returncode, err)
        return BrainReply(text="", applied=False, reason="cli_failed")
    return BrainReply(text=text, applied=True, reason="")
