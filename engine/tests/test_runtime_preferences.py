"""Keyboard routing never changes manual selection or acquires a missing model."""

import asyncio

import pytest

from test_server import cancel, engine, ready_client  # noqa: F401
from velora_engine import models
from velora_engine.config import Config
from velora_engine.server import Engine

WHISPER = "mlx-community/whisper-large-v3-mlx"


async def keyboard_client(engine):
    """Connect to an engine that follows the keyboard language."""
    eng, sock = engine
    eng.config.data["follow_keyboard_language"] = True
    return eng, await ready_client(sock)


async def start_routed(client, session: str, language: str, model: str) -> None:
    """Start `session` with the keyboard asking for `language` on `model`."""
    await client.send_json({"cmd": "start", "session": session, "context": {
        "keyboard_route": {"input_source": "test.source", "language": language, "model": model}}})


async def test_keyboard_route_is_bound_to_session_not_manual_model(engine):
    eng, client = await keyboard_client(engine)
    original = eng.stt
    await start_routed(client, "keyboard-language", "hi", original.model_id)
    route = await client.recv_event("session_route")
    assert route["language"] == "hi"
    assert eng.stt is original and eng.config.language != "hi"
    assert eng._session_stt(eng.session).language == "hi"
    eng.config.data["language"] = "fr"
    assert eng._session_config(eng.session).language == "hi"
    await cancel(client, "keyboard-language")
    if eng._cancel_active_task is not None:
        await asyncio.shield(eng._cancel_active_task)
    assert original.language != "hi"


async def test_missing_keyboard_model_falls_back_without_acquisition(engine, monkeypatch):
    eng, client = await keyboard_client(engine)
    monkeypatch.setattr("velora_engine.models.cached_model_path", lambda _: None)
    await start_routed(client, "missing-route", "hi", WHISPER)
    route = await client.recv_event("session_route")
    assert route["model"] == eng.stt.model_id
    assert route["fallback"] == "The keyboard's speech model is not installed. Using your selected model."
    assert eng.config.stt_model == eng.stt.model_id
    assert eng._keyboard_backend is None


async def test_alternate_keyboard_backend_is_used_for_audio_and_released_from_session(engine, monkeypatch, tmp_path):
    eng, client = await keyboard_client(engine)
    manual = eng.stt
    selected = eng.config.stt_model
    monkeypatch.setattr(models, "cached_model_path", lambda _: str(tmp_path))
    await start_routed(client, "alternate", "es", WHISPER)
    event = await client.recv_event("session_route")
    assert event["model"] == WHISPER and "fallback" not in event
    bound = eng._session_stt(eng.session)
    assert bound is eng._keyboard_backend and bound is not manual
    assert eng.stt is manual and eng.config.stt_model == selected
    await client.send_json({"cmd": "stop", "session": "alternate"})
    await client.recv_event("final")
    assert eng.stt is manual and eng.config.stt_model == selected
    assert manual.sessions == 0 and bound.sessions == 1


def test_installed_only_resolution_cannot_start_download(monkeypatch):
    """A keyboard route may not acquire missing model files."""
    monkeypatch.setattr(models, "_owned_cached", lambda _: None)
    monkeypatch.setattr(models, "_legacy_cached", lambda _: None)
    with models.installed_only(), pytest.raises(FileNotFoundError):
        models.ensure_downloaded("missing/local-model")


async def test_save_memory_waits_for_continuous_idle(engine):
    eng, _ = engine
    calls = []

    class Cleanup:
        loaded = True
        async def hibernate(self):
            calls.append("hibernate")
            self.loaded = False
            return True

    async def step_at(now: float) -> None:
        eng._clock = lambda: now
        await eng._idle_memory_step()

    old = eng.cleanup
    try:
        eng.cleanup = Cleanup()
        eng.config.data.update(memory_policy="save_memory", cleanup_idle_minutes=1)
        await step_at(10)
        await step_at(69)
        assert not calls
        eng._editing = True
        await step_at(100)
        eng._editing = False
        await step_at(100)
        await step_at(161)
        assert calls == ["hibernate"]
        await step_at(161)
        assert calls == ["hibernate"]
    finally:
        eng.cleanup = old


async def test_default_and_keep_ready_do_not_timed_unload(engine):
    eng, _ = engine
    assert eng.config.memory_policy == "automatic"
    eng.config.data.update(memory_policy="keep_ready", cleanup_idle_minutes=1)
    eng._idle_since = 0
    eng._clock = lambda: 10_000
    await eng._idle_memory_step()
    assert eng._idle_since is None


async def test_idle_memory_watcher_survives_a_failed_step_and_stops_at_shutdown(
    home, fake_stt, monkeypatch
):
    eng = Engine(Config(), parent_pid=None)
    steps = 0

    async def step() -> None:
        nonlocal steps
        steps += 1
        if steps == 1:
            raise RuntimeError("idle memory step failed")
        if steps == 3:
            eng.shutdown.set()

    sleep = asyncio.sleep
    monkeypatch.setattr(eng, "_idle_memory_step", step)
    monkeypatch.setattr(asyncio, "sleep", lambda _seconds: sleep(0))  # the 5 s timer
    await asyncio.wait_for(eng._watch_idle_memory(), 2)
    assert steps == 3


def test_invalid_memory_settings_retain_safe_defaults(config):
    config.data.update(memory_policy="unknown", cleanup_idle_minutes=float("nan"))
    assert config.memory_policy == "automatic" and config.cleanup_idle_minutes == 5
