"""Continuous Send-while-recording (`split`) integration tests over a real unix socket."""

import asyncio
import threading
from unittest.mock import Mock

import numpy as np
import pytest

from test_server import Client, local_transfers, ready_client, serving  # noqa: F401 — fixture reuse
from velora_engine.config import Config
from velora_engine.server import Engine


@pytest.fixture
async def split_engine(home, fake_stt):
    config = Config()
    config.data["cleanup_enabled"] = False
    eng = Engine(config, parent_pid=None, hard_exit=Mock())
    async with serving(eng) as (task, sock):
        client = await ready_client(sock)
        yield eng, client
        client.close()
        eng.shutdown.set()
        await asyncio.wait_for(task, timeout=3.0)


async def tone(client: Client, seconds: float = 0.2) -> None:
    t = np.arange(int(16_000 * seconds), dtype=np.float32) / 16_000.0
    await client.send_audio(0.2 * np.sin(2 * np.pi * 440.0 * t))


async def split(client: Client, session: str, next_session: str) -> None:
    await client.send_json({"cmd": "split", "session": session, "next_session": next_session})


async def test_split_finalizes_first_segment_and_continues_recording(split_engine):
    _eng, client = split_engine
    ctx = {"bundle_id": "net.whatsapp.WhatsApp", "app_name": "WhatsApp"}
    await client.send_json({"cmd": "start", "session": "s1", "context": ctx})
    await tone(client, 0.25)
    await split(client, "s1", "s2")
    # Keep streaming audio for message 2 immediately without waiting for s1's final.
    await tone(client, 0.30)

    final1 = await client.recv_event("final")
    assert final1["session"] == "s1"
    assert final1["text"].strip() != ""

    await client.send_json({"cmd": "stop", "session": "s2"})
    final2 = await client.recv_event("final")
    assert final2["session"] == "s2"
    assert final2["text"].strip() != ""


async def test_rapid_multi_split_preserves_fifo_order_and_audio(split_engine):
    _eng, client = split_engine
    await client.send_json({"cmd": "start", "session": "m1", "context": {"app_name": "Slack"}})
    await tone(client)
    await split(client, "m1", "m2")
    await tone(client)
    await split(client, "m2", "m3")
    await tone(client)
    await client.send_json({"cmd": "stop", "session": "m3"})

    finals = [await client.recv_event("final") for _ in range(3)]
    assert [f["session"] for f in finals] == ["m1", "m2", "m3"]
    assert all(f["text"].strip() != "" for f in finals)


async def test_split_followed_by_empty_stop_and_cancel(split_engine):
    eng, client = split_engine
    observed_samples: list[int] = []
    orig_finalize = eng.stt.finalize

    def tracked_finalize():
        observed_samples.append(eng.stt.samples)
        return "" if eng.stt.samples == 0 else orig_finalize()

    eng.stt.finalize = tracked_finalize

    await client.send_json({"cmd": "start", "session": "c1", "context": {}})
    await tone(client)
    await split(client, "c1", "c2")
    await client.send_json({"cmd": "stop", "session": "c2"})

    f1 = await client.recv_event("final")
    f2 = await client.recv_event("final")
    assert f1["session"] == "c1" and f1["text"].strip() != ""
    assert f2["session"] == "c2" and f2["text"].strip() == ""
    assert observed_samples == [3200, 0]

    # Cancelling a queued continuation segment discards it cleanly.
    await client.send_json({"cmd": "start", "session": "d1", "context": {}})
    await tone(client)
    await split(client, "d1", "d2")
    await client.send_json({"cmd": "cancel", "session": "d2"})

    events = [await client.recv_event("cancelled"), await client.recv_event("final")]
    sessions = {e["event"]: e["session"] for e in events}
    assert sessions["cancelled"] == "d2"
    assert sessions["final"] == "d1"


def gate(eng: Engine, name: str) -> threading.Event:
    """Hold one backend call on the STT thread until the event is set."""
    release, call = threading.Event(), getattr(eng.stt, name)

    def held(*args, **kwargs):
        release.wait(5)
        return call(*args, **kwargs)

    setattr(eng.stt, name, held)
    return release


def spool_samples(eng: Engine, session: str) -> int:
    path = eng.audio.active_dir / f"{session}.pcm16.part"
    return path.stat().st_size // 2 if path.is_file() else -1


async def test_interrupt_while_starting_keeps_audio(split_engine):
    eng, client = split_engine
    release = gate(eng, "start_session")
    try:
        await client.send_json({"cmd": "start", "session": "q1", "context": {}})
        await tone(client)
        await client.send_json({"cmd": "interrupt", "session": "q1"})
        assert await client.recv_event("interrupted", timeout=2) == {
            "event": "interrupted", "session": "q1", "duration_s": pytest.approx(0.2)}
        assert spool_samples(eng, "q1") == 3200
    finally:
        release.set()

    # The abandoned start must not take the next dictation down with it.
    await client.send_json({"cmd": "start", "session": "q2", "context": {}})
    await tone(client)
    await client.send_json({"cmd": "stop", "session": "q2"})
    final = await client.recv_event("final")
    assert final["session"] == "q2" and final["text"].strip()
    assert spool_samples(eng, "q1") == 3200


async def test_interrupt_keeps_a_queued_message(split_engine):
    eng, client = split_engine
    release = gate(eng, "finalize")
    try:
        await client.send_json({"cmd": "start", "session": "w1", "context": {}})
        await tone(client)
        await split(client, "w1", "w2")
        await tone(client)
        await client.send_json({"cmd": "interrupt", "session": "w2"})
        assert await client.recv_event("interrupted", timeout=2) == {
            "event": "interrupted", "session": "w2", "duration_s": pytest.approx(0.2)}
    finally:
        release.set()
    assert (await client.recv_event("final"))["session"] == "w1"
    assert spool_samples(eng, "w2") == 3200


async def test_disconnect_keeps_queued_messages(split_engine):
    eng, client = split_engine
    release = gate(eng, "finalize")
    try:
        await client.send_json({"cmd": "start", "session": "x1", "context": {}})
        await tone(client)
        await split(client, "x1", "x2")
        await tone(client)
        await split(client, "x2", "x3")
        await tone(client)
        await client.send_json({"cmd": "ping"})
        await client.recv_event("pong")
        client.close()
        for _ in range(100):
            if eng.writer is None and not eng._pending_segments:
                break
            await asyncio.sleep(0.01)
        assert [spool_samples(eng, s) for s in ("x2", "x3")] == [3200, 3200]
    finally:
        release.set()
