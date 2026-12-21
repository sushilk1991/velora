from __future__ import annotations

import asyncio
import contextlib
import inspect
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time
from collections.abc import Callable
from pathlib import Path

import pytest
import velora_engine.cleanup_process as cleanup_process_mod
from fixtures.fake_cleanup_worker import PID_DIR_ENV, kill_leaked, kill_workers
from fixtures.reap_probes import (
    ReapLog,
    exited_or_retired,
    hold_reaps,
    process_gone,
    record_reaps,
    retired_pids,
    snapshot_at_end,
)
from velora_engine import actions
from velora_engine.cleanup import CleanupResult
from velora_engine.cleanup_ipc import (
    CLEANUP_IPC_STREAM_LIMIT_BYTES,
    encode_cleanup_ipc_message,
    pack_prefix_candidates,
    unpack_prefix_candidates,
)
from velora_engine.cleanup_process import CleanupProcess
from velora_engine.cleanup_worker import Worker

# SIGTERM wait + SIGKILL wait (0.5 s each) plus slack for a loaded machine.
CALLER_WAIT_MAX_S = 2.0
# A hang detector, not a latency bound: a reap alone waits EXIT_WAIT_S +
# KILL_REAP_TIMEOUT_S, and a loaded machine stretches both.
CLOSE_HANG_S = 10.0
# How long a test holds a reap once its closes have started: a close that
# does not wait for the reap returns within a few loop turns, with no I/O
# between.
CLOSE_HOLD_S = 0.2


def fixture_command() -> list[str]:
    return [
        sys.executable,
        str(Path(__file__).parent / "fixtures" / "fake_cleanup_worker.py"),
    ]


async def wait_until(condition, failure: str, timeout_s: float = 10.0) -> None:
    """Poll `condition`; raise AssertionError(failure) after `timeout_s`, so a
    wait that a later change breaks fails instead of hanging the suite."""
    for _ in range(int(timeout_s * 100)):
        if condition():
            return
        await asyncio.sleep(0.01)
    raise AssertionError(failure)


async def wait_until_loaded(cleanup: CleanupProcess, timeout_s: float = 2.0) -> None:
    await wait_until(
        lambda: cleanup.loaded, "replacement cleanup worker did not become ready", timeout_s)


async def wait_until_wedged(loads: Path, timeout_s: float = 10.0) -> None:
    """Wait until a `--wedge-second-load` worker is inside its wedged load."""
    await wait_until(
        lambda: loads.exists() and loads.read_text() == "2",
        "the second load never wedged", timeout_s)


def record_spawns(monkeypatch) -> tuple[list[int], list[int]]:
    """Record every worker spawn.

    Returns (spawned, alive_at_spawn): the pids in spawn order, and each
    earlier pid that was still alive when a later worker spawned.
    """
    spawned: list[int] = []
    alive_at_spawn: list[int] = []
    create = asyncio.create_subprocess_exec

    async def recording_create(*args, **kwargs):
        alive_at_spawn.extend(pid for pid in spawned if not process_gone(pid))
        process = await create(*args, **kwargs)
        spawned.append(process.pid)
        return process

    monkeypatch.setattr(asyncio, "create_subprocess_exec", recording_create)
    return spawned, alive_at_spawn


def deliver_sigkill_late(monkeypatch, delay_s: float) -> None:
    """Make every SIGKILL land `delay_s` late, as for a worker inside a
    kernel call. A timer thread delivers it, so it still fires after the
    test's event loop has closed and no wedged fixture outlives the run."""
    killed: set[int] = set()

    def late_kill(process: asyncio.subprocess.Process) -> None:
        if process.pid in killed:
            return
        killed.add(process.pid)

        def kill() -> None:
            # returncode stays None until the pid is reaped, so it is still ours.
            if process.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    os.kill(process.pid, signal.SIGKILL)

        threading.Timer(delay_s, kill).start()

    monkeypatch.setattr(asyncio.subprocess.Process, "kill", late_kill)


def hold_sigkill(monkeypatch) -> Callable[..., None]:
    """Hold every SIGKILL until the test delivers it, as for a worker inside
    a kernel call, so "still alive" is the test's decision and not a timer's.

    Returns release(*pids): it delivers those workers' SIGKILLs, or with no
    pids every held one, and from then on SIGKILLs land at once. A reap's
    wait after a held SIGKILL is dead time, so it is cut from 0.5 s to 0.1 s.
    """
    monkeypatch.setattr(cleanup_process_mod, "KILL_REAP_TIMEOUT_S", 0.1)
    held: dict[int, asyncio.subprocess.Process] = {}
    passing = False

    def kill_now(process: asyncio.subprocess.Process) -> None:
        # returncode stays None until the pid is reaped, so it is still ours.
        if process.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                os.kill(process.pid, signal.SIGKILL)

    def held_kill(process: asyncio.subprocess.Process) -> None:
        if passing:
            kill_now(process)
        else:
            held[process.pid] = process

    def release(*pids: int) -> None:
        nonlocal passing
        passing = passing or not pids
        for pid in pids or list(held):
            kill_now(held.pop(pid))

    monkeypatch.setattr(asyncio.subprocess.Process, "kill", held_kill)
    return release


class Workers:
    """One test's proxies on the fake worker. Every spawn is recorded, and
    teardown closes each proxy and SIGKILLs any worker still running."""

    def __init__(self, monkeypatch, markers: Path) -> None:
        self.spawned, self.alive_at_spawn = record_spawns(monkeypatch)
        self.markers = markers
        self.proxies: list[CleanupProcess] = []
        self.hung: list[asyncio.Task] = []

    def command(self, *flags) -> tuple[str, ...]:
        return (*fixture_command(), "--hang-marker-dir", str(self.markers), *map(str, flags))

    def proxy(self, *flags, **options) -> CleanupProcess:
        cleanup = CleanupProcess("fake", worker_command=self.command(*flags), **options)
        self.proxies.append(cleanup)
        return cleanup

    async def loaded(self, *flags, **options) -> CleanupProcess:
        cleanup = self.proxy(*flags, **options)
        await cleanup.load_async("warm prompt")
        return cleanup

    async def wedge(self, cleanup: CleanupProcess, timeout_ms: int = 60_000) -> asyncio.Task:
        """Wedge `cleanup`'s worker in a cleanup that never returns: it
        ignores SIGTERM and its socket, so only SIGKILL ends it. Returns the
        hung call, which ends once the worker is stopped."""
        pid = cleanup.pid
        hung = asyncio.create_task(cleanup.cleanup("__hang__", "system", timeout_ms=timeout_ms))
        self.hung.append(hung)
        await wait_until(
            lambda: (self.markers / str(pid)).exists(), "the worker never wedged")
        return hung


@pytest.fixture
async def workers(monkeypatch, tmp_path):
    markers = tmp_path / "wedged"
    markers.mkdir()
    made = Workers(monkeypatch, markers)
    try:
        yield made
        closes = [asyncio.ensure_future(cleanup.aclose()) for cleanup in made.proxies]
        if closes or made.hung:
            # Bounded: a failed test may still hold a lock that a close needs.
            _, pending = await asyncio.wait([*closes, *made.hung], timeout=CLOSE_HANG_S)
            assert not pending, f"teardown still waits after {CLOSE_HANG_S:.0f} s"
        for close in closes:
            close.result()
    finally:
        kill_workers(pid for pid in made.spawned if not process_gone(pid))


@pytest.fixture
def fast_sigterm(monkeypatch) -> None:
    """Cut the reap's wait after SIGTERM from 0.5 s to 0.1 s. A wedged
    fixture worker ignores SIGTERM, so the wait is dead time in a test that
    does not measure it; the reap's order is unchanged."""
    monkeypatch.setattr(cleanup_process_mod, "EXIT_WAIT_S", 0.1)


# Keep the production budget's proportion while real children serve IPC:
# 20 s -> 1 s (too short), 30 s -> 1.5 s (cold load), 45 s -> 2.25 s.
_LOAD_TIME_SCALE = 0.05
_COLD_LOAD_DELAY_S = 30.0 * _LOAD_TIME_SCALE
_LOAD_TEST_WAIT_S = 5.0
# A stuck load never answers, so its budget needs no proportion: only room
# for the worker to start and wedge.
_STUCK_LOAD_BUDGET_S = 0.6


@pytest.fixture
def _scaled_load_budget(monkeypatch: pytest.MonkeyPatch) -> float:
    """Scale only the load wait; spawning, IPC, cancellation and reaps stay real."""
    budget = cleanup_process_mod.LOAD_TIMEOUT_S * _LOAD_TIME_SCALE
    monkeypatch.setattr(cleanup_process_mod, "LOAD_TIMEOUT_S", budget)
    return budget


async def test_cold_load_full_budget(workers, _scaled_load_budget: float) -> None:
    """A progressing 30s-equivalent load survives the former 20s cutoff, here
    on a hibernated reload's threading-cancel wait; the plain wait is
    test_cold_replacement_ready's."""
    cleanup = await workers.loaded()
    assert await cleanup.hibernate() is True
    cleanup._worker_command = workers.command("--load-delay", _COLD_LOAD_DELAY_S)

    assert await cleanup.ensure_loaded(cancel_event=threading.Event()) is True

    assert cleanup.loaded and not cleanup.recovering
    assert cleanup.recovery_deadline is None
    assert (await cleanup.cleanup("cold load finished", "system")).text == (
        "COLD LOAD FINISHED"
    )


async def test_stuck_load_reaped(workers, monkeypatch, fast_sigterm) -> None:
    """A native-style load stuck past its budget is killed and reaped."""
    monkeypatch.setattr(cleanup_process_mod, "LOAD_TIMEOUT_S", _STUCK_LOAD_BUDGET_S)
    cleanup = workers.proxy("--hang-every-load")
    loading = asyncio.create_task(cleanup.load_async("warm prompt"))
    # Do not manufacture TimeoutError by cancelling at the test's guard.
    done, _ = await asyncio.wait(
        {loading}, timeout=_STUCK_LOAD_BUDGET_S + CALLER_WAIT_MAX_S)
    assert loading in done, "stuck load exceeded its timeout and reap budget"
    with pytest.raises(TimeoutError):
        loading.result()

    assert len(workers.spawned) == 1
    assert process_gone(workers.spawned[0])
    assert cleanup.pid is None and not cleanup.loaded
    assert not cleanup.recovering
    assert cleanup.recovery_deadline is None


async def test_stuck_recovery_terminal(workers, monkeypatch, fast_sigterm) -> None:
    """Replacement loads that all time out escalate only after their children exit."""
    escalated = asyncio.Event()
    cleanup = await workers.loaded(on_unhealthy=escalated.set)
    monkeypatch.setattr(cleanup_process_mod, "LOAD_TIMEOUT_S", _STUCK_LOAD_BUDGET_S)
    monkeypatch.setattr(cleanup_process_mod, "RECOVERY_BACKOFF_S", 0.01)
    cleanup._worker_command = workers.command("--hang-every-load")
    await cleanup.cleanup("__crash__", "system")
    attempts = cleanup_process_mod.RECOVERY_ATTEMPTS
    # Each timeout must finish its reap before another child can spawn.
    await asyncio.wait_for(
        escalated.wait(),
        timeout=attempts * (_STUCK_LOAD_BUDGET_S + CALLER_WAIT_MAX_S) + _LOAD_TEST_WAIT_S,
    )

    assert cleanup.unhealthy and not cleanup.loaded
    assert cleanup.pid is None
    assert len(workers.spawned) == 1 + attempts
    assert all(process_gone(pid) for pid in workers.spawned)
    assert workers.alive_at_spawn == []
    assert cleanup.recovery_deadline is None
    assert (await cleanup.cleanup("raw fallback", "system")).applied is False


async def test_cold_replacement_ready(workers, _scaled_load_budget: float) -> None:
    """A replacement loading right after a first loss reports a deadline that
    covers its real cold load.

    Before: recovery_deadline was None once the backoff had passed, so meeting
    notes that met the load took the model for lost and restarted the engine.
    """
    cleanup = await workers.loaded()
    cleanup._worker_command = workers.command("--load-delay", _COLD_LOAD_DELAY_S)
    await cleanup.cleanup("__crash__", "system")
    await wait_until(
        lambda: cleanup.recovering and cleanup.pid is not None,
        "replacement load never started", timeout_s=_LOAD_TEST_WAIT_S,
    )
    assert not cleanup.loaded
    deadline = cleanup.recovery_deadline
    assert deadline is not None
    assert _COLD_LOAD_DELAY_S < deadline - time.monotonic() <= _scaled_load_budget
    await wait_until_loaded(cleanup, timeout_s=_LOAD_TEST_WAIT_S)

    assert time.monotonic() < deadline
    assert len(workers.spawned) == 2
    assert workers.alive_at_spawn == []
    assert process_gone(workers.spawned[0])
    assert cleanup.recovery_deadline is None
    assert (await cleanup.cleanup("after cold recovery", "system")).text == (
        "AFTER COLD RECOVERY"
    )
    await cleanup.aclose()
    assert all(process_gone(pid) for pid in workers.spawned)


async def test_cold_recovery_interrupts(workers, tmp_path: Path) -> None:
    """Dictation and shutdown interrupt cold recovery without waiting its budget."""
    spawned = workers.spawned
    cleanup = await workers.loaded()
    load_gate = tmp_path / "load-release"

    async def _wait_at_gate() -> None:
        """The worker's pid marker proves it is serving the real load request."""
        await wait_until(
            lambda: cleanup.pid is not None and (tmp_path / str(cleanup.pid)).exists(),
            "replacement load never reached its gate", timeout_s=_LOAD_TEST_WAIT_S,
        )

    cleanup._worker_command = workers.command("--load-gate", load_gate)
    await cleanup.cleanup("__crash__", "system")
    await _wait_at_gate()
    # The worker cannot finish before interruption, even if pytest is late.
    assert len(spawned) == 2 and cleanup.recovering
    await asyncio.wait_for(cleanup.defer_recovery(), timeout=CALLER_WAIT_MAX_S)
    assert cleanup.pid is None and not cleanup.loaded
    assert cleanup._recovery_deferrals == 1 and not cleanup.unhealthy
    assert all(process_gone(pid) for pid in spawned)

    # Release only the resumed load, then gate the next one for shutdown.
    cleanup.resume_recovery()
    await _wait_at_gate()
    load_gate.touch()
    await wait_until_loaded(cleanup, timeout_s=_LOAD_TEST_WAIT_S)
    assert (await cleanup.cleanup("recovered", "system")).applied is True
    load_gate.unlink()
    await cleanup.cleanup("__crash__", "system")
    await _wait_at_gate()
    await asyncio.wait_for(cleanup.aclose(), timeout=CALLER_WAIT_MAX_S)

    assert cleanup.pid is None and not cleanup.loaded
    assert cleanup._recovery_task is None
    assert cleanup.recovery_deadline is None
    assert len(spawned) == 4
    assert workers.alive_at_spawn == []
    assert all(process_gone(pid) for pid in spawned)


async def test_cleanup_process_round_trip_and_prefix(workers) -> None:
    cleanup = await workers.loaded()
    pid = cleanup.pid
    result = await cleanup.cleanup("hello", "system")
    assert result.text == "HELLO"
    assert result.applied is True
    assert result.ms == 7
    assert 0 <= result.wall_ms < 1_000
    assert result.cache_hit is True
    # Legacy worker payloads omit spans; the parent adds its own bounds.
    assert result._latency_ns["parent_queue_ns"] >= 0
    assert result._latency_ns["parent_socket_rtt_ns"] >= 0
    assert result._work_counts == {}

    limited = await cleanup.cleanup(
        "__limits__", "system", max_input_tokens=16_384)
    assert limited.text == "16384"
    assert (await cleanup.cleanup("__copy_draft__", "system")).text == "False"
    drafted = await cleanup.cleanup("__copy_draft__", "system", copy_draft=True)
    assert drafted.text == "True"
    # An Action Mode screen is one line above asyncio's 64 KiB default limit.
    screen = "screen evidence " + ("x" * 80_000)
    assert (await cleanup.cleanup(screen, "controller rules")).text == screen.upper()

    prefix = await cleanup.prepare_prefix([("system", "alpha"), ("system", "zulu")])
    assert prefix.applied is True
    assert prefix.tokens == 12
    memory = await cleanup.memory_metrics(reset_peak=True)
    assert memory.active_bytes == 500_000_000
    assert memory.peak_bytes == 750_000_000
    assert memory.cache_bytes == 25_000_000
    await cleanup.release_action_memory()

    assert cleanup.loaded and cleanup.pid == pid
    await cleanup.aclose()
    assert cleanup.pid is None and process_gone(pid)


async def test_cleanup_queue_timeout_can_be_set_per_request(workers) -> None:
    """A request can outwait the default queue timeout for a busy worker."""
    cleanup = await workers.loaded("--prefix-delay", "0.3", queue_timeout_s=0.05)
    pid = cleanup.pid
    prefix = asyncio.create_task(
        cleanup.prepare_prefix([("system", "alpha"), ("system", "zulu")]))
    while not cleanup._operation_lock.locked():  # noqa: SLF001
        await asyncio.sleep(0.005)

    result = await cleanup.cleanup("hello", "system", queue_timeout_s=2.0)

    assert (result.text, result.applied) == ("HELLO", True)
    assert (await prefix).applied is True
    assert cleanup.loaded and cleanup.pid == pid


async def test_hibernated_cleanup_worker_reloads_lazily_on_next_request(workers) -> None:
    cleanup = await workers.loaded()
    original_pid = cleanup.pid

    assert await cleanup.hibernate() is True
    assert cleanup.loaded is False
    assert cleanup.pid is None

    result = await cleanup.cleanup("hello again", "system")

    assert result.text == "HELLO AGAIN"
    assert result.applied is True
    assert cleanup.loaded is True
    assert cleanup.pid is not None and cleanup.pid != original_pid


async def test_hibernated_reload_retries_one_transient_load_failure(workers, tmp_path) -> None:
    marker = tmp_path / "fail-next-hibernated-load"
    cleanup = await workers.loaded("--fail-next-replacement", marker)
    assert await cleanup.hibernate() is True

    assert await cleanup.ensure_loaded() is True

    assert marker.read_text() == "failed"
    assert cleanup.loaded is True
    assert cleanup.unhealthy is False


async def test_inflight_hibernated_reload_honors_threading_cancel(workers) -> None:
    cleanup = await workers.loaded()
    assert await cleanup.hibernate() is True
    entered = asyncio.Event()
    blocked = asyncio.Event()
    original_request = cleanup._request

    async def gated_request(operation: str, **payload):
        if operation == "load":
            entered.set()
            await blocked.wait()
        return await original_request(operation, **payload)

    cleanup._request = gated_request  # type: ignore[method-assign]
    cancelled = threading.Event()
    reload_task = asyncio.create_task(
        cleanup.ensure_loaded(cancel_event=cancelled))
    await asyncio.wait_for(entered.wait(), timeout=1)

    cancelled.set()

    assert await asyncio.wait_for(reload_task, timeout=0.5) is False
    assert cleanup.loaded is False
    assert cleanup.hibernated is True
    assert cleanup.pid is None


async def test_precancelled_cleanup_does_not_reload_a_hibernated_worker(workers) -> None:
    cleanup = await workers.loaded()
    assert await cleanup.hibernate() is True
    cancelled = threading.Event()
    cancelled.set()

    result = await cleanup.cleanup(
        "do not reload", "system", cancel_event=cancelled)

    assert result.applied is False
    assert result.reason == "cancelled"
    assert cleanup.hibernated is True
    assert cleanup.loaded is False
    assert cleanup.pid is None


async def test_aclose_cannot_race_a_hibernated_reload(workers) -> None:
    cleanup = await workers.loaded()
    assert await cleanup.hibernate() is True
    entered = asyncio.Event()
    release = asyncio.Event()
    original_spawn = cleanup._spawn

    async def gated_spawn() -> None:
        entered.set()
        await release.wait()
        await original_spawn()

    cleanup._spawn = gated_spawn  # type: ignore[method-assign]
    reload_task = asyncio.create_task(cleanup.ensure_loaded())
    await asyncio.wait_for(entered.wait(), timeout=1)
    close_task = asyncio.create_task(cleanup.aclose())
    await asyncio.sleep(0)
    release.set()

    assert await reload_task is False
    await close_task
    assert cleanup.loaded is False
    assert cleanup.pid is None


async def test_cancelled_hibernate_finishes_reap_before_reload(workers) -> None:
    cleanup = await workers.loaded()
    entered = asyncio.Event()
    release = asyncio.Event()
    original_stop = cleanup._stop_worker
    first = True

    async def gated_stop() -> None:
        nonlocal first
        if first:
            first = False
            entered.set()
            await release.wait()
        await original_stop()

    cleanup._stop_worker = gated_stop  # type: ignore[method-assign]
    hibernate_task = asyncio.create_task(cleanup.hibernate())
    await asyncio.wait_for(entered.wait(), timeout=1)
    hibernate_task.cancel()
    reload_task = asyncio.create_task(cleanup.ensure_loaded())
    await asyncio.sleep(0.02)

    assert reload_task.done() is False
    release.set()
    with pytest.raises(asyncio.CancelledError):
        await hibernate_task
    assert await asyncio.wait_for(reload_task, timeout=1) is True
    assert cleanup.loaded is True


def test_cleanup_ipc_worst_case_ax_prompt_is_bounded_without_prefix_duplication() -> None:
    snapshot = actions.normalize_ui_snapshot({
        "id": "worst-case",
        "complete": True,
        "elements": [
            {
                "index": index,
                "role": "😀" * 40,
                "label": "😀" * 180,
                "actions": ["😀" * 40] * 12,
            }
            for index in range(500)
        ],
    })
    prompt = actions.build_target_verifier_prompt(snapshot)
    candidates = [(prompt, "a"), (prompt, "b")]
    wire_candidates, shared_prefixes = pack_prefix_candidates(prompt, candidates)
    encoded = encode_cleanup_ipc_message({
        "id": "probe",
        "op": "cleanup",
        "raw": "verify the target of one proposed UI press",
        "system_prompt": prompt,
        "prefix_candidates": wire_candidates,
        "shared_prompt_prefixes": shared_prefixes,
    })

    assert wire_candidates is None
    assert unpack_prefix_candidates(
        prompt, wire_candidates, shared_prefixes) == candidates
    assert len(encoded) < CLEANUP_IPC_STREAM_LIMIT_BYTES


def test_cleanup_ipc_refuses_oversize_message_before_socket_write() -> None:
    with pytest.raises(ValueError, match="exceeds"):
        encode_cleanup_ipc_message({
            "raw": "x" * CLEANUP_IPC_STREAM_LIMIT_BYTES,
        })


async def test_production_worker_model_free_probe() -> None:
    cleanup = CleanupProcess("probe")
    await cleanup.probe_async()
    assert cleanup.pid is None
    assert cleanup.loaded is False


async def test_unloaded_process_returns_raw_without_spawning(workers) -> None:
    cleanup = workers.proxy()
    result = await cleanup.cleanup("hello", "system")
    prefix = await cleanup.prepare_prefix([("system", "hello")])

    assert result.text == "hello"
    assert result.reason == "llm_not_loaded"
    assert prefix.reason == "llm_not_loaded"
    assert cleanup.pid is None


@pytest.mark.parametrize("raw, reason", [
    ("__crash__", "error:.*"),  # the worker exits mid-call
    ("__malformed__", "error:invalid cleanup worker response"),  # not JSON on the socket
    ("__child_timeout__", "timeout_hard"),  # the child's own watchdog answered
])
async def test_failed_worker_returns_raw_fast_and_is_replaced(workers, raw, reason) -> None:
    cleanup = await workers.loaded()
    original_pid = cleanup.pid
    started = time.monotonic()

    result = await cleanup.cleanup(raw, "system", timeout_ms=5_000)

    assert time.monotonic() - started < 1.5  # not the call's 5 s deadline
    assert (result.text, result.applied) == (raw, False)
    assert re.fullmatch(reason, result.reason)
    assert cleanup.loaded is False
    await wait_until_loaded(cleanup)
    assert cleanup.pid != original_pid
    assert (await cleanup.cleanup("after", "system")).text == "AFTER"


async def test_child_watchdog_has_time_to_serialize_boundary_result(workers) -> None:
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    started = time.monotonic()
    result = await cleanup.cleanup(
        "__child_timeout_boundary__", "system", timeout_ms=50)
    elapsed = time.monotonic() - started

    # The fake child responds after the former 100ms parent boundary. Its
    # distinct ms value proves the response arrived over IPC instead of
    # the parent manufacturing its own timeout fallback.
    assert result.reason == "timeout_hard"
    assert result.ms == 12
    assert 0.11 <= elapsed < 0.30


async def test_hard_deadline_returns_raw_before_the_reap_and_replaces_only_the_worker(
    workers,
) -> None:
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05, queue_timeout_s=0.05)
    original_pid = cleanup.pid
    started = time.monotonic()
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    elapsed = time.monotonic() - started

    # The fixture ignores SIGTERM, so synchronous replacement pays the
    # 0.5-second terminate grace before SIGKILL. The chosen raw fallback
    # must return without that reap delay.
    assert elapsed < 0.35
    assert result.text == "__hang__"
    assert result.applied is False
    assert result.reason == "timeout_hard"
    assert result.ms == 50
    assert 80 <= result.wall_ms < 1_000
    assert cleanup.unhealthy is False
    immediate = await cleanup.cleanup("must not reach old worker", "system")
    assert immediate.text == "must not reach old worker"
    assert immediate.reason in {"llm_recovering", "llm_not_loaded"}

    await wait_until_loaded(cleanup)
    assert cleanup.pid != original_pid
    assert process_gone(original_pid)
    assert (await cleanup.cleanup("after", "system")).text == "AFTER"


async def test_recovery_retries_one_failed_replacement_load(
    workers, tmp_path, fast_sigterm,
) -> None:
    marker = tmp_path / "fail-next-replacement"
    cleanup = await workers.loaded(
        "--fail-next-replacement", marker, hard_timeout_grace_s=0.05)
    original_pid = cleanup.pid
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)

    assert result.reason == "timeout_hard"
    await wait_until_loaded(cleanup)
    assert marker.read_text() == "failed"
    assert cleanup.pid != original_pid
    assert cleanup.unhealthy is False
    assert (await cleanup.cleanup("after retry", "system")).text == "AFTER RETRY"


async def test_replacement_waits_for_a_worker_outliving_the_reap_wait(
    workers, monkeypatch, fast_sigterm,
) -> None:
    """A worker still alive after the reap's SIGKILL wait is retired, and no
    replacement loads while it still holds its weights.

    Before: the reap gave up and marked cleanup unhealthy, so dictation stayed
    raw until the app restarted; later, recovery spawned the replacement while
    the old worker lived: two copies of the model at once.
    """
    release_kill = hold_sigkill(monkeypatch)
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    wedged_pid = cleanup.pid
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    assert result.reason == "timeout_hard"
    await wait_until(
        lambda: wedged_pid in retired_pids(), "the reap never retired the worker")

    release_kill()
    await wait_until_loaded(cleanup)
    assert len(workers.spawned) == 2
    assert workers.alive_at_spawn == []
    assert process_gone(wedged_pid)
    assert cleanup.unhealthy is False
    result = await cleanup.cleanup("next dictation", "system")
    assert (result.text, result.applied) == ("NEXT DICTATION", True)


async def test_cancelled_wedged_chunk_returns_before_the_worker_exits(
    workers, monkeypatch, fast_sigterm,
) -> None:
    """Cancelling a wedged chunk returns after one reap, however long the
    worker takes to exit; the replacement still waits for that exit.

    Before: the cancel waited for the exit, up to 5.5 s, on the streaming path.
    """
    release_kill = hold_sigkill(monkeypatch)
    cleanup = await workers.loaded(cancel_grace_s=0.05)
    wedged_pid = cleanup.pid
    chunk = await workers.wedge(cleanup)

    chunk.cancel()
    done, _ = await asyncio.wait({chunk}, timeout=CALLER_WAIT_MAX_S)
    assert chunk in done, f"the cancel still waits after {CALLER_WAIT_MAX_S:.0f} s"
    assert not process_gone(wedged_pid)

    release_kill()
    await wait_until_loaded(cleanup, timeout_s=_LOAD_TEST_WAIT_S)
    assert process_gone(wedged_pid)
    assert len(workers.spawned) == 2
    assert workers.alive_at_spawn == []
    assert (await cleanup.cleanup("after", "system")).text == "AFTER"


async def test_defer_during_a_wedged_reload_returns_before_the_worker_exits(
    workers, monkeypatch, tmp_path, fast_sigterm,
) -> None:
    """A dictation start that interrupts a wedged replacement load waits out
    one reap, not the worker's exit.

    Before: `defer_recovery` waited for the exit, up to 5.5 s, before the
    dictation could start.
    """
    release_kill = hold_sigkill(monkeypatch)
    spawned = workers.spawned
    cleanup = await workers.loaded("--wedge-second-load", tmp_path / "loads")
    # The crash is the first quick loss, so the reload starts at once.
    await cleanup.cleanup("__crash__", "system")
    await wait_until_wedged(tmp_path / "loads")
    assert len(spawned) == 2

    deferring = asyncio.create_task(cleanup.defer_recovery())
    done, _ = await asyncio.wait({deferring}, timeout=CALLER_WAIT_MAX_S)
    assert deferring in done, f"the defer still waits after {CALLER_WAIT_MAX_S:.0f} s"
    deferring.result()
    assert not process_gone(spawned[1])

    # Dictations that interrupt the wait for that exit load nothing, so
    # they do not count toward the deferral escalation.
    for _ in range(cleanup_process_mod.MAX_RECOVERY_DEFERRALS):
        cleanup.resume_recovery()
        await asyncio.sleep(0.05)
        await cleanup.defer_recovery()
    assert cleanup.unhealthy is False

    cleanup.resume_recovery()
    release_kill()
    await wait_until_loaded(cleanup, timeout_s=_LOAD_TEST_WAIT_S)
    assert process_gone(spawned[1])
    assert len(spawned) == 3
    assert workers.alive_at_spawn == []


class ContendedLock(asyncio.Lock):
    """An asyncio.Lock that tells a test once a caller waits for it."""

    def __init__(self) -> None:
        super().__init__()
        self.contended = asyncio.Event()

    async def acquire(self) -> bool:
        if self.locked():
            self.contended.set()
        return await super().acquire()


async def check_cancelled_close(
    closing: asyncio.Task, pids: list[int], reaps: ReapLog,
) -> set[int]:
    """Check that a cancelled aclose() finished every reap before the cancel
    reached its caller.

    It checks what a reap guarantees, not how fast it runs. A worker that
    outlives SIGKILL by KILL_REAP_TIMEOUT_S is retired, not waited for, and
    a loaded machine can make a healthy worker look like one. Returns the
    pids that were retired, not exited, when the cancel reached the caller.
    """
    at_cancel: dict[str, object] = {}

    def snapshot(_task: asyncio.Task) -> None:
        at_cancel["reaps running"] = reaps.running
        at_cancel["settled"] = all(exited_or_retired(pid) for pid in pids)
        at_cancel["retired"] = retired_pids() & set(pids)

    closing.add_done_callback(snapshot)
    done, _ = await asyncio.wait({closing}, timeout=CLOSE_HANG_S)
    assert closing in done, f"aclose() still running {CLOSE_HANG_S:.0f} s after its cancel"
    assert closing.cancelled()
    assert at_cancel["reaps running"] == 0
    assert at_cancel["settled"]
    assert reaps.cut_short == 0
    return at_cancel["retired"]


@pytest.mark.parametrize("cancel_lands", [
    "in_recovery_reap", "in_own_reap", "as_worker_outlives_sigkill", "at_load_lock",
])
async def test_cancelled_aclose_reaps_the_worker_then_propagates(
    workers, monkeypatch, tmp_path, cancel_lands,
) -> None:
    """A cancel of aclose() reaches the caller only once the worker is reaped,
    wherever it lands. What each row did before its fix:

    in_recovery_reap  aclose() swallowed the cancel while it waited for a
                      recovery, then forwarded it into that recovery's reap.
    in_own_reap       the reap SIGKILLed and raised without waiting for the exit.
    at_load_lock      the cancel ended the lock wait; the worker was never stopped.

    A worker that outlives SIGKILL is retired, not waited for, by design: the
    retired registry holds every later spawn until it is gone.
    """
    reaps = record_reaps(monkeypatch)
    release_kill = (
        hold_sigkill(monkeypatch) if cancel_lands == "as_worker_outlives_sigkill" else None)
    if cancel_lands == "in_recovery_reap":
        cleanup = await workers.loaded("--wedge-second-load", tmp_path / "loads")
        await cleanup.cleanup("__crash__", "system")
        await wait_until_wedged(tmp_path / "loads")
    else:
        cleanup = await workers.loaded()
        await workers.wedge(cleanup)
    pid = cleanup.pid
    if cancel_lands == "at_load_lock":
        lock = cleanup._load_lock = ContendedLock()
        await lock.acquire()  # a load or hibernate in flight

    closing = asyncio.create_task(cleanup.aclose())
    if cancel_lands == "at_load_lock":
        await asyncio.wait_for(lock.contended.wait(), CLOSE_HANG_S)
        closing.cancel()
        lock.release()
    else:
        # _stop_worker clears the pid, then SIGTERMs in the same step; the
        # worker ignores SIGTERM, so that reap takes EXIT_WAIT_S.
        await wait_until(lambda: cleanup.pid is None, "the reap never began")
        closing.cancel()
    retired = await check_cancelled_close(closing, workers.spawned, reaps)

    if release_kill is not None:
        assert retired == {pid}
        release_kill()
    await wait_until(
        lambda: all(process_gone(pid) for pid in workers.spawned),
        "a reaped worker never exited",
        timeout_s=CLOSE_HANG_S,
    )


async def test_aclose_after_its_caller_was_cancelled_finishes(
    workers, tmp_path, fast_sigterm,
) -> None:
    """aclose() in a `finally` that a cancel entered, as serve()'s is,
    returns normally, so the rest of that `finally` runs.

    A regression guard; no release shipped this bug. A draft of the aclose()
    cancel fix raised whenever its task had a cancel pending, which counted
    the cancel that entered the `finally`, and serve() skipped closing its
    other engines.
    """
    spawned = workers.spawned
    cleanup = await workers.loaded("--wedge-second-load", tmp_path / "loads")
    serving_started = asyncio.Event()
    finished: list[str] = []

    async def serve_like() -> None:
        try:
            serving_started.set()
            await asyncio.Event().wait()
        finally:
            await cleanup.aclose()
            finished.append("rest of finally")

    await cleanup.cleanup("__crash__", "system")
    await wait_until_wedged(tmp_path / "loads")

    serving = asyncio.create_task(serve_like())
    await serving_started.wait()
    serving.cancel()
    await asyncio.wait({serving}, timeout=CLOSE_HANG_S)

    assert finished == ["rest of finally"]
    assert serving.cancelled()
    assert all(exited_or_retired(pid) for pid in spawned)
    await wait_until(
        lambda: all(process_gone(pid) for pid in spawned),
        "a reaped worker never exited",
        timeout_s=CLOSE_HANG_S,
    )


async def test_a_cancelled_stop_still_fails_the_calls_waiting_on_it(
    workers, monkeypatch,
) -> None:
    """A worker stop that a cancel cuts short still fails the calls waiting
    on that worker, so they return at once, not at their own deadline.

    Before: the cancel skipped the loop that fails them, and the reader that
    would have failed them was already cancelled.
    """
    reaping = asyncio.Event()
    reap = CleanupProcess._reap

    async def signalled_reap(self, process):
        reaping.set()
        await reap(self, process)

    monkeypatch.setattr(CleanupProcess, "_reap", signalled_reap)
    cleanup = await workers.loaded()
    hung = await workers.wedge(cleanup)

    stopping = asyncio.create_task(cleanup._stop_worker())
    # The worker ignores SIGTERM, so the reap waits EXIT_WAIT_S for it:
    # the cancel lands inside that wait.
    await asyncio.wait_for(reaping.wait(), CLOSE_HANG_S)
    stopping.cancel()
    # The call's own deadline is 60 s away.
    done, _ = await asyncio.wait({hung, stopping}, timeout=CLOSE_HANG_S)

    assert stopping in done and stopping.cancelled()
    assert hung in done
    assert hung.result().reason.startswith("error:")


def fail_close_before_reap(cleanup: CleanupProcess) -> None:
    """Make `cleanup`'s close fail before it reaps the worker: the recovery
    that close waits on has failed."""

    async def failed_recovery() -> None:
        raise RuntimeError("recovery failed")

    cleanup._recovery_task = asyncio.create_task(failed_recovery())


@pytest.mark.parametrize("failed", ["recovery", "replacement"])
async def test_a_close_that_fails_still_reaps_the_worker(workers, failed) -> None:
    """aclose() whose recovery or replacement has failed still cancels a
    pending recovery and reaps the worker, and then raises that failure.

    Before: the failure skipped the reap, so the worker outlived its proxy,
    and skipped the recovery, which could spawn a worker after aclose().
    """
    cleanup = await workers.loaded()
    pid = cleanup.pid
    if failed == "recovery":
        fail_close_before_reap(cleanup)
    else:
        async def failed_replacement() -> None:
            raise RuntimeError("replacement failed")

        cleanup._replacement_task = asyncio.create_task(failed_replacement())
        # A recovery still waiting out its respawn backoff.
        cleanup._recovery_task = asyncio.create_task(asyncio.sleep(3600))
    recovery = cleanup._recovery_task

    with pytest.raises(RuntimeError, match=f"{failed} failed"):
        await cleanup.aclose()
    if failed == "replacement":
        assert recovery.cancelled()
    assert exited_or_retired(pid)


async def test_closes_share_one_reap(workers, monkeypatch, fast_sigterm) -> None:
    """Two closes that overlap a replacement's reap both return only once
    that reap has finished, so no close can end with the worker detached.

    Before: each close ran its own teardown. The second found the worker
    detached and the replacement taken by the first, and returned while the
    reap still ran, so a new proxy could spawn beside the old worker.
    """
    release = hold_reaps(monkeypatch)
    reaps = record_reaps(monkeypatch)
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    pid = cleanup.pid
    # A hard timeout reaps the wedged worker in a replacement task.
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    assert result.reason == "timeout_hard"
    await wait_until(lambda: reaps.running == 1, "the replacement never began its reap")

    closes = [asyncio.create_task(cleanup.aclose()) for _ in range(2)]
    at_end = [snapshot_at_end(close, pid, reaps) for close in closes]
    await asyncio.sleep(CLOSE_HOLD_S)
    release.set()
    done, _ = await asyncio.wait(closes, timeout=CLOSE_HANG_S)

    assert done == set(closes), f"a close still waits after {CLOSE_HANG_S:.0f} s"
    await asyncio.gather(*closes)
    assert at_end == [{"reaps running": 0, "settled": True}] * 2
    assert process_gone(pid)


async def test_cancelled_teardown_reaps(workers, monkeypatch) -> None:
    """A cancel of the teardown that closes share, as the loop's shutdown
    sends, ends it only after it reaps the worker; the closes, which were
    not cancelled, return normally and only after that reap.

    Before: a cancel that landed while the teardown waited for the load lock
    skipped the stop, and both closes raised it with the worker alive.
    """
    reaps = record_reaps(monkeypatch)
    cleanup = await workers.loaded()
    lock = cleanup._load_lock = ContendedLock()
    pid = cleanup.pid
    await lock.acquire()  # a hibernated worker's reload in flight

    closes = [asyncio.create_task(cleanup.aclose()) for _ in range(2)]
    await asyncio.wait_for(lock.contended.wait(), CLOSE_HANG_S)
    shared = cleanup._teardown_task
    at_end = [snapshot_at_end(task, pid, reaps) for task in (shared, *closes)]
    shared.cancel()
    lock.release()
    done, _ = await asyncio.wait(closes, timeout=CLOSE_HANG_S)

    assert done == set(closes), f"a close still waits after {CLOSE_HANG_S:.0f} s"
    assert await asyncio.gather(*closes, return_exceptions=True) == [None, None]
    assert shared.cancelled()
    assert at_end == [{"reaps running": 0, "settled": True}] * 3


async def test_teardown_fail_logs_once(monkeypatch, caplog) -> None:
    """A teardown failure hidden from two cancelled closes is logged once, as
    a warning: each caller gets its cancel, so the log is the only trace.

    Before: each cancelled close logged the same failure.
    """
    stopping = asyncio.Event()

    async def stop_failing(self) -> None:
        stopping.set()
        await asyncio.sleep(0.2)  # reaping the worker
        raise RuntimeError("reap failed")

    monkeypatch.setattr(CleanupProcess, "_stop_worker", stop_failing)
    cleanup = CleanupProcess("fake", worker_command=fixture_command())
    closes = [asyncio.create_task(cleanup.aclose()) for _ in range(2)]
    await asyncio.wait_for(stopping.wait(), CLOSE_HANG_S)
    for close in closes:
        close.cancel()
    results = await asyncio.gather(*closes, return_exceptions=True)

    assert [type(result) for result in results] == [asyncio.CancelledError] * 2
    assert [
        record.levelname for record in caplog.records
        if record.exc_info is not None and str(record.exc_info[1]) == "reap failed"
    ] == ["WARNING"]


async def test_unstarted_teardown_reaps(workers, monkeypatch) -> None:
    """A close cancelled together with its teardown, before that teardown
    has run a step, still reaps the worker before it raises the cancel.

    Before: a cancelled close raised once the teardown ended, and a teardown
    cancelled before its first step had reaped nothing, so the worker
    outlived the close.
    """
    reaps = record_reaps(monkeypatch)
    cleanup = await workers.loaded()
    pid = cleanup.pid
    closing = asyncio.create_task(cleanup.aclose())
    await asyncio.sleep(0)  # the close starts its teardown
    shared = cleanup._teardown_task
    assert inspect.getcoroutinestate(shared.get_coro()) == inspect.CORO_CREATED
    at_end = snapshot_at_end(closing, pid, reaps)
    # As asyncio.run's shutdown cancels every task at once.
    shared.cancel()
    closing.cancel()
    done, _ = await asyncio.wait({closing}, timeout=CLOSE_HANG_S)

    assert closing in done, f"the close still waits after {CLOSE_HANG_S:.0f} s"
    assert closing.cancelled()
    assert at_end == {"reaps running": 0, "settled": True}


async def test_teardown_cancel_is_held(workers, monkeypatch, fast_sigterm) -> None:
    """A cancel of the teardown while it waits on a replacement's reap
    neither cuts that reap short nor ends the teardown early: it is raised
    once the worker is reaped, and the close, not cancelled, returns.

    Before: the teardown forwarded the cancel into the replacement, which
    cut its reap short, and then swallowed it.
    """
    release = hold_reaps(monkeypatch)
    reaps = record_reaps(monkeypatch)
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    pid = cleanup.pid
    # A hard timeout reaps the wedged worker in a replacement task.
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    assert result.reason == "timeout_hard"
    await wait_until(lambda: reaps.running == 1, "the replacement never began its reap")

    closing = asyncio.create_task(cleanup.aclose())
    await wait_until(
        lambda: cleanup._teardown_task is not None and cleanup._replacement_task is None,
        "the teardown never took the replacement")
    shared = cleanup._teardown_task
    at_end = snapshot_at_end(shared, pid, reaps)
    shared.cancel()  # as the loop's shutdown sends
    await asyncio.sleep(CLOSE_HOLD_S)
    release.set()
    done, _ = await asyncio.wait({closing}, timeout=CLOSE_HANG_S)

    assert closing in done, f"the close still waits after {CLOSE_HANG_S:.0f} s"
    closing.result()
    assert shared.cancelled()
    assert reaps.cut_short == 0
    assert at_end == {"reaps running": 0, "settled": True}


async def test_hidden_fail_is_logged(workers, caplog) -> None:
    """A replacement failure that a cancel of the teardown hides from the
    close is logged, once, and the worker is still reaped.

    Before: the cancel, raised once the stop had run, replaced the failure,
    and nothing logged it.
    """
    cleanup = await workers.loaded()
    lock = cleanup._load_lock = ContendedLock()
    pid = cleanup.pid

    async def failed_replacement() -> None:
        raise RuntimeError("replacement failed")

    cleanup._replacement_task = asyncio.create_task(failed_replacement())
    await lock.acquire()  # a hibernated worker's reload in flight
    closing = asyncio.create_task(cleanup.aclose())
    await asyncio.wait_for(lock.contended.wait(), CLOSE_HANG_S)
    cleanup._teardown_task.cancel()  # as the loop's shutdown sends
    lock.release()
    done, _ = await asyncio.wait({closing}, timeout=CLOSE_HANG_S)

    assert closing in done, f"the close still waits after {CLOSE_HANG_S:.0f} s"
    closing.result()
    assert exited_or_retired(pid)
    assert len([
        record for record in caplog.records
        if record.exc_info is not None
        and str(record.exc_info[1]) == "replacement failed"
    ]) == 1


async def test_no_replace_once_closing(workers, fast_sigterm) -> None:
    """A hard timeout after a close has begun starts no replacement: the
    close's teardown reaps that worker itself.

    Before: it started one, which detached the worker, so the teardown's
    stop found none and the close could return while that reap still ran.
    """
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    lock = cleanup._load_lock = ContendedLock()
    pid = cleanup.pid
    hung = asyncio.create_task(cleanup.cleanup("__hang__", "system", timeout_ms=50))
    await wait_until(lambda: cleanup._pending, "the call never reached the worker")
    await lock.acquire()  # holds the teardown until the timeout has fired

    closing = asyncio.create_task(cleanup.aclose())
    await asyncio.wait_for(lock.contended.wait(), CLOSE_HANG_S)
    result = await asyncio.wait_for(hung, CLOSE_HANG_S)
    assert result.reason == "timeout_hard"
    assert cleanup._replacement_task is None
    lock.release()
    done, _ = await asyncio.wait({closing}, timeout=CLOSE_HANG_S)

    assert closing in done, f"the close still waits after {CLOSE_HANG_S:.0f} s"
    closing.result()
    assert exited_or_retired(pid)


async def test_worker_alive_past_the_exit_bound_escalates_instead_of_loading(
    workers, monkeypatch, caplog, fast_sigterm,
) -> None:
    """A retired worker still alive at RETIRED_EXIT_TIMEOUT_S is stuck in the
    kernel: cleanup escalates to an engine restart rather than load a second
    copy of the model beside it."""
    hold_sigkill(monkeypatch)
    monkeypatch.setattr(cleanup_process_mod, "RETIRED_EXIT_TIMEOUT_S", 0.3)
    escalated = asyncio.Event()
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05, on_unhealthy=escalated.set)
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    assert result.reason == "timeout_hard"

    await asyncio.wait_for(escalated.wait(), CALLER_WAIT_MAX_S + 1)
    assert cleanup.unhealthy is True
    assert len(workers.spawned) == 1
    assert workers.alive_at_spawn == []
    # One bound, not one per recovery attempt.
    assert caplog.text.count("waiting for retired cleanup worker") == 1


async def test_retired_exit_bound_runs_from_retirement_across_deferrals(
    workers, monkeypatch, tmp_path, fast_sigterm,
) -> None:
    """Dictations that keep interrupting the wait for a retired worker do not
    restart its bound: cleanup escalates RETIRED_EXIT_TIMEOUT_S after the
    worker was retired.

    Before: each resumed recovery waited a fresh bound, so a user who
    dictated at least once per bound kept cleanup raw with no escalation.
    """
    hold_sigkill(monkeypatch)
    monkeypatch.setattr(cleanup_process_mod, "RETIRED_EXIT_TIMEOUT_S", 0.8)
    cleanup = await workers.loaded("--wedge-second-load", tmp_path / "loads")
    await cleanup.cleanup("__crash__", "system")  # its reload wedges
    await wait_until_wedged(tmp_path / "loads")
    await cleanup.defer_recovery()  # retires the wedged worker
    retired_at = time.monotonic()

    # A dictation every 0.25 s, each shorter than the bound.
    while time.monotonic() - retired_at < 1.6 and not cleanup.unhealthy:
        cleanup.resume_recovery()
        await asyncio.sleep(0.25)
        await cleanup.defer_recovery()

    assert cleanup.unhealthy is True
    assert not process_gone(workers.spawned[1])  # escalated before it exited
    assert len(workers.spawned) == 2


async def retire_worker(workers: Workers, cleanup: CleanupProcess) -> int:
    """Wedge `cleanup`'s worker and cancel into it, so its reap retires it
    while the test holds its SIGKILL."""
    pid = cleanup.pid
    chunk = await workers.wedge(cleanup)
    chunk.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await chunk
    assert pid in retired_pids()
    return pid


async def test_spawn_waits_for_every_retired_worker_of_any_proxy(
    workers, monkeypatch, fast_sigterm,
) -> None:
    """A load waits for a worker another proxy retired, and for one retired
    while it already waits, until each has exited.

    Before: each proxy kept its own registry, so the retry, set_model or a
    restarted load built a fresh proxy and loaded beside the retired worker.
    Later, the wait watched only the workers retired when it began, so the
    load spawned beside the later one as soon as the first exited.
    """
    release_kill = hold_sigkill(monkeypatch)
    first = await workers.loaded(cancel_grace_s=0.05)
    third = await workers.loaded(cancel_grace_s=0.05)
    workers.alive_at_spawn.clear()  # `third` spawned beside `first`, by design
    first_pid = await retire_worker(workers, first)
    await first.aclose()

    # Built after the retirement, as set_model and the retry build theirs.
    second = workers.proxy()
    loading = asyncio.create_task(second.load_async("warm prompt"))
    await wait_until(
        lambda: second._respawn_waiting,
        "the second load never waited for the retired worker",
    )
    third_pid = await retire_worker(workers, third)  # while `second` waits on `first`'s
    await third.aclose()
    release_kill(first_pid)
    await wait_until(lambda: first_pid not in retired_pids(), "the first worker never exited")
    await asyncio.sleep(0.05)
    assert not loading.done() and len(workers.spawned) == 2

    release_kill(third_pid)
    await asyncio.wait_for(loading, timeout=CLOSE_HANG_S)
    assert workers.alive_at_spawn == []
    assert len(workers.spawned) == 3


async def test_recovery_waits_for_the_worker_it_stops_itself(
    workers, monkeypatch, fast_sigterm,
) -> None:
    """A recovery that starts while its own worker still runs (a failed call
    schedules one without stopping the worker) reaps that worker first and
    waits for it like any retired worker.

    Before: the wait ran before the spawn stopped the worker, so a worker
    that outlived SIGKILL was retired after the check, and the replacement
    spawned beside it.
    """
    release_kill = hold_sigkill(monkeypatch)
    cleanup = await workers.loaded()
    pid = cleanup.pid
    chunk = await workers.wedge(cleanup)

    cleanup._schedule_recovery("call_failed")
    await wait_until(lambda: pid in retired_pids(), "the recovery never retired its worker")
    release_kill()
    await wait_until_loaded(cleanup, timeout_s=_LOAD_TEST_WAIT_S)

    assert workers.alive_at_spawn == []
    assert len(workers.spawned) == 2
    assert (await chunk).applied is False


async def test_hard_timeout_loop_is_respawned_with_backoff(
    workers, monkeypatch, fast_sigterm,
) -> None:
    """Workers lost to hard timeouts right after loading extend the crash-loop
    streak as crashes do, so the second loss waits out a backoff.

    Before: only the response reader counted losses, and a replacement
    retires its worker without it, so hard timeouts reloaded back to back.
    """
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 1.5)
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    assert result.reason == "timeout_hard"
    await wait_until_loaded(cleanup)  # loss 1 respawns at once
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    assert result.reason == "timeout_hard"

    await asyncio.sleep(0.7)  # past the reap, inside the 1.5 s backoff
    assert len(workers.spawned) == 2
    assert cleanup.recovery_deadline is not None
    await wait_until_loaded(cleanup, timeout_s=5)
    assert len(workers.spawned) == 3


async def test_loss_after_a_healthy_run_respawns_at_once(workers, monkeypatch) -> None:
    """Crashes spaced past RESPAWN_STREAK_RESET_S are not a crash loop."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_STREAK_RESET_S", 0.1)
    cleanup = await workers.loaded()
    for _ in range(3):
        await asyncio.sleep(0.15)
        crashed = await cleanup.cleanup("__crash__", "system")
        assert crashed.applied is False
        await wait_until_loaded(cleanup)
    assert (await cleanup.cleanup("after", "system")).text == "AFTER"


def backoff_left_s(cleanup: CleanupProcess) -> float:
    """Seconds until the crash-loop backoff lets a respawn start."""
    return max(0.0, cleanup._respawn_not_before - time.monotonic())


async def test_a_worker_that_served_resets_the_crash_streak(workers, monkeypatch) -> None:
    """A loss after the worker served a cleanup respawns at once, however many
    such losses came before. Losses with no success between still back off.

    Before: every quick loss grew the streak, so eight timeouts spread over a
    busy afternoon reached the 300 s cap, and every later loss left
    dictation raw for five minutes.
    """
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 30.0)
    cleanup = await workers.loaded()
    for _ in range(3):
        assert (await cleanup.cleanup("hello", "system")).applied
        await cleanup.cleanup("__crash__", "system")
        assert backoff_left_s(cleanup) == 0.0
        await wait_until_loaded(cleanup, timeout_s=10.0)

    # The last loss above had no success after it, so this one backs off.
    await cleanup.cleanup("__crash__", "system")
    assert backoff_left_s(cleanup) > 20.0


async def test_deferred_recovery_still_counts_a_quick_crash(workers, monkeypatch) -> None:
    """A crash right after ready extends the streak even when a long dictation
    defers recovery past RESPAWN_STREAK_RESET_S.

    Before: the streak was judged when recovery ran, so the deferral turned a
    quick crash into a healthy run and the respawn skipped its backoff.
    """
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_STREAK_RESET_S", 0.5)
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 2.0)
    cleanup = await workers.loaded()
    await cleanup.cleanup("__crash__", "system")  # loss 1 respawns at once
    await wait_until_loaded(cleanup)

    await cleanup.defer_recovery()  # a dictation starts
    await cleanup.cleanup("__crash__", "system")  # loss 2, just after ready
    await asyncio.sleep(0.7)  # the dictation outlasts the reset window
    cleanup.resume_recovery()
    await asyncio.sleep(0.3)
    assert len(workers.spawned) == 2  # still inside loss 2's 2 s backoff

    await wait_until_loaded(cleanup, timeout_s=5)
    assert len(workers.spawned) == 3


def test_respawn_backoff_saturates_past_a_1024_streak() -> None:
    """5 s x 2**1024 overflows a float; a long crash loop stays at the cap."""
    cap = cleanup_process_mod.RESPAWN_BACKOFF_MAX_S
    assert cleanup_process_mod._respawn_delay_s(1_500) == cap
    assert cleanup_process_mod.respawn_backoff_s(1_500) == cap
    assert cleanup_process_mod.respawn_backoff_s(0) == cleanup_process_mod.RESPAWN_BACKOFF_S


async def test_respawn_backoff_reports_recovering_until_its_deadline(
    workers, monkeypatch,
) -> None:
    """Workers that die right after loading are respawned once at once, then
    only after a backoff. Callers can tell that backoff from a lost model:
    the proxy reports recovering and when the replacement may load."""
    monkeypatch.setattr(cleanup_process_mod, "RESPAWN_BACKOFF_S", 1.0)
    cleanup = await workers.loaded("--exit-after-load")
    # The first loss reloads immediately; assert during the second loss's
    # backoff, not a transient load deadline that clears once ready.
    await wait_until(
        lambda: cleanup._respawn_streak == 2 and cleanup._respawn_waiting,
        "second worker loss did not enter respawn backoff",
    )
    deadline = cleanup.recovery_deadline
    assert deadline is not None
    # The backoff, then the replacement's load.
    load_s = cleanup_process_mod.LOAD_TIMEOUT_S
    assert load_s < deadline - time.monotonic() <= 1.0 + load_s
    assert len(workers.spawned) == 2
    assert cleanup.recovering is True
    assert cleanup.loaded is False
    assert cleanup.unhealthy is False
    result = await cleanup.cleanup("during backoff", "system")
    assert result.reason == "llm_recovering"


async def test_dictation_during_respawn_backoff_does_not_escalate(workers) -> None:
    """Deferring a recovery that is only waiting out its backoff is not a
    stuck warm-up, however many dictations arrive meanwhile."""
    cleanup = await workers.loaded("--exit-after-load")
    for _ in range(200):
        if time.monotonic() < cleanup._respawn_not_before:
            break
        await asyncio.sleep(0.01)
    assert cleanup._respawn_streak == 2

    for _ in range(cleanup_process_mod.MAX_RECOVERY_DEFERRALS + 1):
        await cleanup.defer_recovery()
        cleanup.resume_recovery()
        await asyncio.sleep(0.01)
    assert cleanup.unhealthy is False


async def test_queue_timeout_returns_raw_before_reaping_the_wedged_owner(workers) -> None:
    cleanup = await workers.loaded(hard_timeout_grace_s=5.0, queue_timeout_s=0.05)
    blocked = await workers.wedge(cleanup, timeout_ms=5_000)
    started = time.monotonic()
    queued = await cleanup.cleanup("queued", "system", timeout_ms=500)
    elapsed = time.monotonic() - started

    # Reaping the owner, which ignores SIGTERM, takes 0.5 s.
    assert elapsed < 0.35
    assert queued.text == "queued"
    assert queued.reason == "timeout_queue"
    assert cleanup.loaded is False
    assert (await blocked).reason.startswith("error:")
    await wait_until_loaded(cleanup)
    assert (await cleanup.cleanup("after queue", "system")).text == "AFTER QUEUE"


async def test_pre_admitted_call_rechecks_generation_after_lock(workers) -> None:
    cleanup = await workers.loaded(queue_timeout_s=1.0)
    await cleanup._operation_lock.acquire()
    queued = asyncio.create_task(cleanup.cleanup("queued", "system"))
    await asyncio.sleep(0.02)
    cleanup._schedule_replacement("test_generation_fence")
    cleanup._operation_lock.release()

    result = await queued
    assert result.text == "queued"
    assert result.reason in {"llm_recovering", "llm_not_loaded"}
    await wait_until_loaded(cleanup)
    assert (await cleanup.cleanup("after", "system")).text == "AFTER"


async def test_replacement_warmup_waits_for_dictation_idle(workers, fast_sigterm) -> None:
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    pid = cleanup.pid
    await cleanup.defer_recovery()
    result = await cleanup.cleanup("__hang__", "system", timeout_ms=50)
    assert result.reason == "timeout_hard"

    # Once the detached reap has finished, recovery remains deferred, so no
    # replacement child/model load overlaps dictation.
    await wait_until(lambda: process_gone(pid), "the detached reap never finished")
    await asyncio.sleep(0.1)
    assert cleanup.loaded is False
    assert cleanup.pid is None
    assert cleanup._deferred_recovery_reason == "timeout_hard"

    cleanup.resume_recovery()
    await wait_until_loaded(cleanup)
    assert (await cleanup.cleanup("after idle", "system")).text == "AFTER IDLE"


async def test_repeated_dictation_deferrals_escalate_stuck_recovery() -> None:
    escalated = asyncio.Event()
    cleanup = CleanupProcess("fake", on_unhealthy=escalated.set)
    blocker = asyncio.Event()

    async def blocked_load() -> None:
        cleanup.recovering = True
        try:
            await blocker.wait()
        finally:
            cleanup.recovering = False

    cleanup._start_and_load = blocked_load  # type: ignore[method-assign]
    try:
        cleanup._schedule_recovery("initial")
        for attempt in range(3):
            for _ in range(100):
                if cleanup.recovering:
                    break
                await asyncio.sleep(0.001)
            assert cleanup.recovering is True
            await cleanup.defer_recovery()
            if attempt < 2:
                assert cleanup.unhealthy is False
                cleanup.resume_recovery()

        await asyncio.wait_for(escalated.wait(), 1)
        assert cleanup.unhealthy is True
        assert cleanup.loaded is False
    finally:
        blocker.set()
        await cleanup.aclose()


@pytest.mark.parametrize("call", ["cleanup", "prepare_prefix"])
async def test_threading_cancel_reaches_worker_without_replacing_it(workers, call) -> None:
    cleanup = await workers.loaded(hard_timeout_grace_s=0.5)
    original_pid = cleanup.pid
    cancel = threading.Event()
    if call == "cleanup":
        request = cleanup.cleanup("__cancel__", "system", timeout_ms=500, cancel_event=cancel)
    else:
        request = cleanup.prepare_prefix(
            [("__cancel__", "alpha"), ("__cancel__", "zulu")], cancel_event=cancel)
    task = asyncio.create_task(request)
    await asyncio.sleep(0.05)
    cancel.set()

    assert (await task).reason == "cancelled"
    assert cleanup.pid == original_pid
    assert cleanup.loaded is True


async def test_repeated_task_cancel_cannot_interrupt_worker_handoff(
    monkeypatch,
) -> None:
    class Writer:
        def is_closing(self):
            return False

        def write(self, _data):
            pass

        async def drain(self):
            pass

    cleanup = CleanupProcess("fake", cancel_grace_s=0.02)
    cleanup.loaded = True
    cleanup._writer = Writer()
    entered_cancel = asyncio.Event()
    release_cancel = asyncio.Event()
    replaced: list[str] = []

    async def slow_cancel(_request_id):
        entered_cancel.set()
        await release_cancel.wait()

    async def replace(reason):
        replaced.append(reason)

    monkeypatch.setattr(cleanup, "_send_cancel", slow_cancel)
    monkeypatch.setattr(cleanup, "_replace_worker", replace)

    owner = asyncio.create_task(
        cleanup.cleanup("first", "system", timeout_ms=10_000)
    )
    while not cleanup._pending:
        await asyncio.sleep(0)
    owner.cancel()
    await entered_cancel.wait()
    owner.cancel()
    await asyncio.sleep(0.01)

    assert owner.done() is False
    assert cleanup._operation_lock.locked() is True

    release_cancel.set()
    with pytest.raises(asyncio.CancelledError):
        await owner

    assert cleanup._operation_lock.locked() is False
    assert replaced == ["cancel_unresponsive"]


async def test_prefix_hard_timeout_replaces_worker(workers, monkeypatch, fast_sigterm) -> None:
    monkeypatch.setattr(cleanup_process_mod, "PREFIX_TIMEOUT_S", 0.05)
    cleanup = await workers.loaded(hard_timeout_grace_s=0.05)
    original_pid = cleanup.pid
    result = await cleanup.prepare_prefix(
        [("__hang__", "alpha"), ("__hang__", "zulu")]
    )

    assert result.reason == "timeout_hard"
    assert 80 <= result.ms < 1_000
    await wait_until_loaded(cleanup)
    assert cleanup.pid != original_pid


async def test_cancelled_wedged_prefix_replaces_worker(workers, fast_sigterm) -> None:
    cleanup = await workers.loaded(cancel_grace_s=0.05)
    original_pid = cleanup.pid
    task = asyncio.create_task(
        cleanup.prepare_prefix(
            [("__hang__", "alpha"), ("__hang__", "zulu")]
        )
    )
    await asyncio.sleep(0.05)
    task.cancel()

    with pytest.raises(asyncio.CancelledError):
        await task
    await wait_until_loaded(cleanup)
    assert cleanup.pid != original_pid
    assert (await cleanup.cleanup("after prefix", "system")).text == "AFTER PREFIX"


async def test_parent_shutdown_during_stall_reaps_worker(workers, fast_sigterm) -> None:
    cleanup = await workers.loaded()
    pid = cleanup.pid
    task = await workers.wedge(cleanup, timeout_ms=5_000)

    await cleanup.aclose()

    assert (await task).reason.startswith("error:")
    assert process_gone(pid), "stalled cleanup child survived parent shutdown"


async def serve_requests(messages: list[dict], engine, served: Callable[[], bool]) -> None:
    """Run a production Worker on `engine` over buffered `messages` until `served()`."""

    class Sink:
        def write(self, _data: bytes) -> None:
            pass

        async def drain(self) -> None:
            pass

    reader = asyncio.StreamReader()
    for message in messages:
        reader.feed_data(encode_cleanup_ipc_message(message))
    worker = Worker("unused", reader, Sink())
    worker.engine.close()
    worker.engine = engine
    serving = asyncio.create_task(worker.serve())
    try:
        for _ in range(100):
            if served():
                break
            await asyncio.sleep(0.01)
    finally:
        serving.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await serving


async def test_worker_keeps_a_cancel_read_with_its_request() -> None:
    """A cancel line buffered right behind its request is read before the
    request's task first runs. It must still reach that request."""
    seen: list[bool] = []

    class RecordingEngine:
        async def cleanup(self, raw, system_prompt, *, cancel_event, **_kwargs):
            seen.append(cancel_event.is_set())
            return CleanupResult(raw, False, 0, "cancelled")

    await serve_requests([
        {"id": "r1", "op": "cleanup", "raw": "s", "system_prompt": "system", "timeout_ms": 1000},
        {"op": "cancel", "target": "r1"},
    ], RecordingEngine(), lambda: seen)

    assert seen == [True]


async def test_worker_passes_copy_draft_to_the_engine() -> None:
    seen: list[bool] = []

    class RecordingEngine:
        async def cleanup(self, raw, _prompt, *, copy_draft=False, **_kwargs):
            seen.append(copy_draft)
            return CleanupResult(raw, True, 1)

    request = {"op": "cleanup", "raw": "hi", "system_prompt": "s", "timeout_ms": 1_000}
    await serve_requests([
        {"id": "r1", "copy_draft": True, **request},
        {"id": "r2", **request},
    ], RecordingEngine(), lambda: len(seen) == 2)

    assert seen == [True, False]


def spawn_fixture_worker(*flags: str) -> tuple[subprocess.Popen, socket.socket]:
    """Start the fake worker without a proxy; returns it and our socket end."""
    ours, theirs = socket.socketpair()
    worker = subprocess.Popen(
        [*fixture_command(), "--fd", str(theirs.fileno()), "--model", "fake",
         *flags],
        pass_fds=(theirs.fileno(),),
    )
    theirs.close()
    return worker, ours


# Two loads: the second wedges a `--wedge-second-load` worker.
TWO_LOADS = b'{"id":"1","op":"load"}\n{"id":"2","op":"load"}\n'


def process_state(pid: int) -> str:
    """The ps state letters, e.g. "S" sleeping or "R" running."""
    return subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)],
        capture_output=True, text=True, check=False,
    ).stdout.strip()


async def test_wedged_fixture_worker_sleeps_instead_of_spinning(tmp_path) -> None:
    """A wedged fake worker blocks, so one a test leaks costs no CPU.

    Before: wedges spun on `while True: pass`; four leaked workers each held
    a core and pushed the load average past 240.
    """
    loads = tmp_path / "loads"
    worker, ours = spawn_fixture_worker("--wedge-second-load", str(loads))
    try:
        ours.sendall(TWO_LOADS)
        await wait_until_wedged(loads)

        states = []
        for _ in range(5):
            states.append(process_state(worker.pid))
            await asyncio.sleep(0.1)
        assert sum(state.startswith("R") for state in states) <= 1, states
    finally:
        worker.kill()
        worker.wait()
        ours.close()


# Runs the fake worker from argv, wedges it, prints its pid, then waits for
# stdin to close; killing this parent orphans the wedged worker.
ORPHANING_PARENT = """
import socket, subprocess, sys
ours, theirs = socket.socketpair()
worker = subprocess.Popen(
    [*sys.argv[1:], "--fd", str(theirs.fileno()), "--model", "fake"],
    pass_fds=(theirs.fileno(),),
)
ours.sendall(b'{"id":"1","op":"load"}\\n{"id":"2","op":"load"}\\n')
print(worker.pid, flush=True)
sys.stdin.read()
"""


async def test_orphaned_fixture_worker_exits_on_its_own(tmp_path) -> None:
    """A wedged fake worker whose parent died exits without being killed.

    Before: a pytest run that died with a worker wedged left it running,
    ignoring SIGTERM, until someone SIGKILLed it by hand.
    """
    loads = tmp_path / "loads"
    parent = subprocess.Popen(
        [sys.executable, "-c", ORPHANING_PARENT, *fixture_command(),
         "--wedge-second-load", str(loads)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
    )
    assert parent.stdout is not None
    worker_pid = int(parent.stdout.readline())
    try:
        await wait_until_wedged(loads)
        parent.kill()
        parent.wait()

        for _ in range(500):
            if process_gone(worker_pid):
                break
            await asyncio.sleep(0.01)
        assert process_gone(worker_pid)
    finally:
        parent.kill()
        parent.wait()
        with contextlib.suppress(ProcessLookupError):
            os.kill(worker_pid, signal.SIGKILL)


async def test_fixture_worker_exits_at_its_lifetime_cap(tmp_path) -> None:
    """A wedged fake worker that its live parent leaked exits at its cap.

    Before: it ran for as long as the pytest process that leaked it.
    """
    lifetime_s = 2.0
    loads = tmp_path / "loads"
    started = time.monotonic()
    worker, ours = spawn_fixture_worker(
        "--wedge-second-load", str(loads), "--max-lifetime", str(lifetime_s))
    try:
        ours.sendall(TWO_LOADS)
        await wait_until_wedged(loads, timeout_s=lifetime_s)

        # Wedged means SIGTERM is ignored and the socket is never read, so
        # only the cap can end it here.
        worker.wait(timeout=lifetime_s + 5.0)
        assert time.monotonic() - started >= lifetime_s
    finally:
        worker.kill()
        worker.wait()
        ours.close()


async def test_session_cleanup_kills_only_leaked_fixture_workers(
    tmp_path, monkeypatch,
) -> None:
    """The session cleanup SIGKILLs a worker a test leaked, and spares a
    process that has since taken a registered pid."""
    pid_dir = tmp_path / "pids"
    pid_dir.mkdir()
    loads = tmp_path / "loads"
    monkeypatch.setenv(PID_DIR_ENV, str(pid_dir))
    worker, ours = spawn_fixture_worker("--wedge-second-load", str(loads))
    bystander = subprocess.Popen(["sleep", "30"])
    (pid_dir / str(bystander.pid)).touch()
    try:
        ours.sendall(TWO_LOADS)
        await wait_until_wedged(loads)
        assert (pid_dir / str(worker.pid)).exists()

        assert kill_leaked(pid_dir) == [worker.pid]
        assert worker.wait(timeout=5.0) == -signal.SIGKILL
        assert bystander.poll() is None
    finally:
        for process in (worker, bystander):
            process.kill()
            process.wait()
        ours.close()


def local_worker_command(record: Path) -> list[str]:
    """Exercise production CLI/IPC and engine loading without native weights."""
    return [sys.executable, str(Path(__file__).parent / "fixtures" /
                               "offline_cleanup_worker.py"), str(record)]


# A startup load that succeeds is the first load of both `False` rows.
@pytest.mark.parametrize("entrypoint, missing", [
    ("startup", True),
    ("recovery", False), ("recovery", True),
    ("hibernate", False), ("hibernate", True),
])
async def test_process_local_source(monkeypatch, tmp_path: Path, entrypoint, missing):
    """Every load uses one source; missing sources fail and leave no live child."""
    spawned, alive_at_spawn = record_spawns(monkeypatch)
    monkeypatch.setattr(cleanup_process_mod, "RECOVERY_BACKOFF_S", 0.01)
    # Each attempt spawns a real worker importing mlx_lm (~1 s warm), and a
    # retry meets the same missing source: test_stuck_recovery_terminal and
    # the transient-failure tests cover the retries themselves.
    monkeypatch.setattr(cleanup_process_mod, "RECOVERY_ATTEMPTS", 1)
    source = tmp_path / "verified-model"
    source.mkdir()
    (source / "config.json").write_text('{"eos_token_id": 7}')
    record = tmp_path / "loads.jsonl"
    model_id = "mlx-community/Qwen3.5-4B-MLX-8bit"
    # A cwd change after construction must not redirect any child load.
    monkeypatch.chdir(tmp_path)
    cleanup = CleanupProcess(model_id, local_model_path=Path(source.name),
                             worker_command=local_worker_command(record))
    monkeypatch.chdir(tmp_path.parent)
    try:
        if entrypoint != "startup":
            await cleanup.load_async("warm prompt")
        if entrypoint == "hibernate":
            assert await cleanup.hibernate()
        if missing:
            (source / "config.json").unlink()
            source.rmdir()
        if entrypoint == "startup":
            with pytest.raises(RuntimeError) as error:
                await cleanup.load_async("warm prompt")
            assert str(source) in str(error.value)
            assert model_id in str(error.value)
            assert "offline" in str(error.value).lower()
        elif entrypoint == "hibernate":
            assert await cleanup.ensure_loaded() is not missing
        else:
            cleanup._process.kill()
            # Several times slower on CI, so bound by production's load budget.
            load_s = cleanup_process_mod.LOAD_TIMEOUT_S
            if missing:
                await wait_until(lambda: cleanup.unhealthy,
                                 "local recovery did not give up", timeout_s=load_s)
            else:
                await wait_until(lambda: len(spawned) == 2 and cleanup.loaded,
                                 "local replacement never loaded", timeout_s=load_s)
        assert cleanup.model_id == model_id
        assert cleanup.loaded is not missing
        if missing:
            assert cleanup.pid is None
            assert all(process_gone(pid) for pid in spawned)
        else:
            rows = [json.loads(row) for row in record.read_text().splitlines()]
            assert rows == [item for _ in range(2) for item in [
                {"model_id": model_id, "source": str(source)},
                {"prompt": "warm prompt"},
            ]]
        assert alive_at_spawn == []
    finally:
        await cleanup.aclose()
        assert cleanup.pid is None
        assert all(process_gone(pid) for pid in spawned)
