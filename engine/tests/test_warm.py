"""Unit tests for V-02 non-blocking key-down prewarm (`cmd == 'warm'`)."""

import asyncio
from unittest.mock import AsyncMock

from velora_engine.config import Config
from velora_engine.server import Engine


class _FakeWarmCleanup:
    def __init__(self, *, loaded: bool) -> None:
        self.loaded = loaded
        self._hibernated = not loaded
        self.unhealthy = False
        self.ensure_calls = 0
        self.prepare_calls: list[list[tuple[str, str]]] = []
        self.done = asyncio.Event()

    async def ensure_loaded(self, cancel_event=None) -> bool:
        self.ensure_calls += 1
        self.loaded = True
        self._hibernated = False
        return True

    async def prepare_prefix(self, candidates, cancel_event=None):
        self.prepare_calls.append(list(candidates))
        self.done.set()


async def warm(home, *, loaded: bool, context: dict | None = None):
    """Send `warm` to an engine whose cleanup is hibernated unless `loaded`,
    wait for the warm-up, and return (engine, cleanup, the reply)."""
    eng = Engine(Config(home))
    eng.cleanup = _FakeWarmCleanup(loaded=loaded)
    eng._send = AsyncMock()
    await eng._cmd_warm({"cmd": "warm", "context": context or {}})
    reply = eng._send.await_args.args[0]
    await asyncio.wait_for(eng.cleanup.done.wait(), timeout=2.0)
    return eng, eng.cleanup, reply


async def test_warm_wakes_hibernated_cleanup_and_prepares_prefix(home):
    _eng, fake, reply = await warm(home, loaded=False, context={
        "bundle_id": "com.tinyspeck.slackmacgap", "app_name": "Slack"})
    assert reply == {"event": "warmed", "started": True, "reason": "ok"}
    assert fake.ensure_calls == 1
    assert len(fake.prepare_calls) == 1
    assert len(fake.prepare_calls[0]) == 2


async def test_warm_rate_limits_to_once_per_second_and_skips_when_busy(home):
    eng, _fake, reply = await warm(home, loaded=True)
    assert reply["started"] is True
    if eng._prewarm_task is not None:
        await eng._prewarm_task

    # Immediate second warm within 1 s is rate-limited.
    await eng._cmd_warm({"cmd": "warm", "context": {}})
    assert eng._send.await_args.args[0] == {
        "event": "warmed", "started": False, "reason": "rate_limited"}

    # Reset rate-limit clock and verify busy session skips warm.
    eng._last_prewarm_at = 0.0
    eng._starting = True
    await eng._cmd_warm({"cmd": "warm", "context": {}})
    assert eng._send.await_args.args[0] == {"event": "warmed", "started": False, "reason": "busy"}
