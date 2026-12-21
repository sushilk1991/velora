import asyncio

import pytest

from fixtures.reap_probes import process_gone
from test_cleanup_process import fixture_command
from velora_engine.cleanup_process import CleanupProcess


@pytest.fixture
async def proxy():
    """Build proxies on the fake worker; each is closed when the test ends."""
    made = []

    def make(*flags):
        made.append(CleanupProcess("fake", worker_command=[*fixture_command(), *flags]))
        return made[-1]

    yield make
    for cleanup in made:
        await cleanup.aclose()


async def test_empty_proxy_can_be_parked_and_explicitly_loaded(proxy):
    cleanup = proxy()
    assert await cleanup.park_for_backend_switch()
    assert cleanup.hibernated and cleanup.pid is None and not cleanup.recovering
    assert cleanup.recovery_deadline is None
    assert await cleanup.ensure_loaded()
    assert (await cleanup.cleanup("send the draft", "prompt")).applied


async def test_parking_reaps_real_child_before_success(proxy):
    cleanup = proxy()
    await cleanup.load_async()
    pid = cleanup.pid
    assert await cleanup.park_for_backend_switch()
    assert cleanup.pid is None and not cleanup.loaded and cleanup.hibernated
    assert process_gone(pid), "park returned with an old model process alive"
    cleanup.resume_recovery()
    await asyncio.sleep(.05)
    assert cleanup.pid is None, "parked standard model must not auto-respawn"


async def test_parking_refuses_foreground_load_or_operation(proxy):
    cleanup = proxy("--load-delay", "0.15")
    loading = asyncio.create_task(cleanup.load_async())
    while cleanup.pid is None:
        await asyncio.sleep(.005)
    assert not await cleanup.park_for_backend_switch()
    await loading
    async with cleanup._operation_lock:
        assert not await cleanup.park_for_backend_switch()
        assert cleanup.loaded
