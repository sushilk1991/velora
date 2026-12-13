"""Continuous Send-while-recording (`split`) integration tests over a real unix socket."""

import asyncio
import contextlib
import json
import shutil
import tempfile
from pathlib import Path
from unittest.mock import Mock

import numpy as np
import pytest

import velora_engine.server as server_mod
from velora_engine import protocol
from velora_engine.config import Config
from velora_engine.downloads import DownloadCoordinator, DownloadResult
from velora_engine.server import Engine


class Client:
    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.reader = reader
        self.writer = writer

    async def send_json(self, obj: dict) -> None:
        self.writer.write(protocol.encode_json(obj))
        await self.writer.drain()

    async def send_audio(self, samples: np.ndarray) -> None:
        self.writer.write(
            protocol.encode_frame(protocol.FRAME_AUDIO, samples.astype("<f4").tobytes())
        )
        await self.writer.drain()

    async def recv_event(self, name: str, timeout: float = 5.0) -> dict:
        while True:
            frame_type, payload = await asyncio.wait_for(
                protocol.read_frame(self.reader), timeout
            )
            assert frame_type == protocol.FRAME_JSON
            evt = json.loads(payload)
            if evt.get("event") == "download_status":
                continue
            if evt.get("event") == name:
                return evt
            if evt.get("event") == "error":
                raise AssertionError(f"unexpected error event: {evt}")

    def close(self) -> None:
        self.writer.close()


@pytest.fixture(autouse=True)
def local_transfers(monkeypatch, home):
    async def once(self, entry, restart):
        return DownloadResult(str(home), None, entry.item["attempt"])

    monkeypatch.setattr(DownloadCoordinator, "_once", once)
    monkeypatch.setattr(
        server_mod,
        "DownloadCoordinator",
        lambda: DownloadCoordinator(cache_root=home / "downloads"),
    )
    monkeypatch.setattr(server_mod.models, "is_cached", lambda model: True)
    monkeypatch.setattr(
        Config, "_auto_cleanup_model", lambda _self: "mlx-community/Qwen3.5-4B-MLX-8bit"
    )


@pytest.fixture
async def split_engine(home, fake_stt):
    config = Config()
    config.data["cleanup_enabled"] = False
    eng = Engine(config, parent_pid=None, hard_exit=Mock())
    sock_dir = Path(tempfile.mkdtemp(prefix="velora-split-"))
    sock = sock_dir / "e.sock"
    task = asyncio.create_task(eng.serve(sock))
    for _ in range(100):
        if sock.exists():
            break
        await asyncio.sleep(0.02)
    reader, writer = await asyncio.open_unix_connection(str(sock))
    client = Client(reader, writer)
    await client.recv_event("ready")
    yield eng, client
    client.close()
    eng.shutdown.set()
    with contextlib.suppress(asyncio.CancelledError):
        await asyncio.wait_for(task, timeout=3.0)
    shutil.rmtree(sock_dir, ignore_errors=True)


def _tone(seconds: float = 0.25) -> np.ndarray:
    t = np.arange(int(16_000 * seconds), dtype=np.float32) / 16_000.0
    return 0.2 * np.sin(2 * np.pi * 440.0 * t)


async def test_split_finalizes_first_segment_and_continues_recording(split_engine):
    _eng, client = split_engine
    ctx = {"bundle_id": "net.whatsapp.WhatsApp", "app_name": "WhatsApp"}
    await client.send_json({"cmd": "start", "session": "s1", "context": ctx})
    await client.send_audio(_tone(0.25))
    await client.send_json({"cmd": "split", "session": "s1", "next_session": "s2"})
    # Keep streaming audio for message 2 immediately without waiting for s1's final.
    await client.send_audio(_tone(0.30))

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
    await client.send_audio(_tone(0.20))
    await client.send_json({"cmd": "split", "session": "m1", "next_session": "m2"})
    await client.send_audio(_tone(0.20))
    await client.send_json({"cmd": "split", "session": "m2", "next_session": "m3"})
    await client.send_audio(_tone(0.20))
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
    await client.send_audio(_tone(0.20))
    await client.send_json({"cmd": "split", "session": "c1", "next_session": "c2"})
    await client.send_json({"cmd": "stop", "session": "c2"})

    f1 = await client.recv_event("final")
    f2 = await client.recv_event("final")
    assert f1["session"] == "c1" and f1["text"].strip() != ""
    assert f2["session"] == "c2" and f2["text"].strip() == ""
    assert observed_samples == [3200, 0]

    # Cancelling a queued continuation segment discards it cleanly.
    await client.send_json({"cmd": "start", "session": "d1", "context": {}})
    await client.send_audio(_tone(0.20))
    await client.send_json({"cmd": "split", "session": "d1", "next_session": "d2"})
    await client.send_json({"cmd": "cancel", "session": "d2"})

    events = [await client.recv_event("cancelled"), await client.recv_event("final")]
    sessions = {e["event"]: e["session"] for e in events}
    assert sessions["cancelled"] == "d2"
    assert sessions["final"] == "d1"
