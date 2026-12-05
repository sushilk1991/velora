"""Tests for Action Mode's pluggable ActionBrain backends."""

from __future__ import annotations

import json
import pytest

from test_actions import FakePlanner, send_start
from test_server import connect, engine  # noqa: F401 — fixture reuse
from velora_engine import action_brain


def test_build_cli_command_shapes():
    for backend in ("claude", "codex", "pi"):
        argv = action_brain.build_cli_command(backend, f"/usr/local/bin/{backend}", "SYS", "USER")
        assert argv[0] == f"/usr/local/bin/{backend}"
        assert any("SYS" in arg and "USER" in arg for arg in argv)


async def test_missing_cli_binary_returns_not_found(monkeypatch):
    monkeypatch.setattr(action_brain, "resolve_cli_binary", lambda _b: None)
    reply = await action_brain.plan_with_cli_brain("claude", "open safari", "rules")
    assert reply.applied is False
    assert reply.reason == "cli_not_found:claude"


async def test_opt_in_cli_brain_routes_turn_through_validator(engine, monkeypatch):
    eng, sock = engine
    eng.cleanup = FakePlanner('{"goal":"fallback","sends":false,"steps":[{"do":"open_app","app":"Finder"}],"done":true}')

    async def fake_cli(backend, message, prompt, *, timeout_ms=35000, cancel_event=None):
        assert backend == "claude"
        return action_brain.BrainReply(
            text=json.dumps({
                "goal": "Open Notes",
                "sends": False,
                "steps": [{"do": "open_app", "app": "Notes"}],
                "done": True,
            }),
            applied=True,
        )

    monkeypatch.setattr(action_brain, "plan_with_cli_brain", fake_cli)
    client = await connect(sock)
    await client.recv_event("ready")
    await send_start(
        client,
        transcript="open Notes for my meeting",
        context={
            "frontmost_app": "Finder",
            "running_apps": ["Finder", "Notes"],
            "brain_backend": "claude",
        },
    )
    event = await client.recv_event("action_turn")
    assert event["steps"] == [{"do": "open_app", "app": "Notes"}]
    assert event["done"] is True
    assert eng.cleanup.calls == []


async def test_unavailable_cli_brain_falls_back_to_local_mlx(engine, monkeypatch):
    eng, sock = engine
    eng.cleanup = FakePlanner('{"goal":"Open Notes","sends":false,"steps":[{"do":"open_app","app":"Notes"}],"done":true}')

    async def missing_cli(backend, message, prompt, *, timeout_ms=35000, cancel_event=None):
        return action_brain.BrainReply(text="", applied=False, reason="cli_not_found:codex")

    monkeypatch.setattr(action_brain, "plan_with_cli_brain", missing_cli)
    client = await connect(sock)
    await client.recv_event("ready")
    await send_start(
        client,
        transcript="open Notes for my meeting",
        context={
            "frontmost_app": "Finder",
            "running_apps": ["Finder", "Notes"],
            "brain_backend": "codex",
        },
    )
    event = await client.recv_event("action_turn")
    assert event["steps"] == [{"do": "open_app", "app": "Notes"}]
    assert len(eng.cleanup.calls) == 1
