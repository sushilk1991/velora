"""Admission is serialized with batch STT; supplied-only files have no personal hints."""

import asyncio
import threading

from test_runtime_preferences import WHISPER, keyboard_client, start_routed
from test_server import cancel, engine, ready_client, wait_for  # noqa: F401
from test_transcribe_file import _write_wav
from velora_engine import models, server
from velora_engine.config import Mode


async def test_keyboard_admission_does_not_change_language_of_running_decode(engine):
    eng, client = await keyboard_client(engine)
    eng.stt.language = "en"
    entered, release = threading.Event(), threading.Event()
    languages = []

    def batch_decode():
        languages.append(eng.stt.language)
        entered.set()
        release.wait(3)
        languages.append(eng.stt.language)

    decode = asyncio.create_task(eng._stt_call(batch_decode))
    try:
        assert await asyncio.to_thread(entered.wait, 1)
        await start_routed(client, "serialized-language", "hi", eng.stt.model_id)
        await wait_for(lambda: eng._starting, timeout_s=1.0)
        await asyncio.sleep(.02)
        assert eng.stt.language == "en"
        release.set()
        await decode
        await client.recv_event("session_route")
        assert languages == ["en", "en"]
        assert eng._session_stt(eng.session).language == "hi"
        await cancel(client, "serialized-language")
    finally:
        release.set()
        await decode


async def test_failed_admission_restores_the_backend_language(engine, monkeypatch):
    eng, client = await keyboard_client(engine)
    eng.stt.language = "en"
    eng.stt.initial_prompt = "existing batch hints"

    def fails():
        assert eng.stt.language == "hi"
        raise RuntimeError("cannot begin the take")

    monkeypatch.setattr(eng.stt, "start_session", fails)
    await start_routed(client, "failed-language", "hi", eng.stt.model_id)
    await client.recv_event("error")
    await wait_for(lambda: eng._start_task is None, timeout_s=1.0)
    assert eng.stt.language == "en"
    assert eng.stt.initial_prompt == "existing batch hints"
    assert eng.session is None


async def test_cancelled_admission_restores_language_before_the_next_take(engine, monkeypatch):
    eng, client = await keyboard_client(engine)
    eng.config.data["language"] = "en"
    eng.stt.language = "en"
    entered, release = threading.Event(), threading.Event()
    begin = eng.stt.start_session
    calls = 0

    def blocked_begin():
        nonlocal calls
        calls += 1
        if calls == 1:
            entered.set()
            release.wait(3)
        begin()

    monkeypatch.setattr(eng.stt, "start_session", blocked_begin)
    try:
        await start_routed(client, "cancelled-language", "hi", eng.stt.model_id)
        assert await asyncio.to_thread(entered.wait, 1)
        await cancel(client, "cancelled-language", timeout=1)
        await start_routed(client, "next-language", "es", eng.stt.model_id)
        release.set()
        route = await client.recv_event("session_route")
        assert route["session"] == "next-language" and eng.stt.language == "es"
        await cancel(client, "next-language")
        await wait_for(lambda: eng._cancel_active_task is None and not eng._starting,
                       timeout_s=1.0)
        assert eng.stt.language == "en"
    finally:
        release.set()


async def test_cold_keyboard_load_announces_stop_wait_bound(engine, monkeypatch, tmp_path):
    eng, client = await keyboard_client(engine)
    entered, release = asyncio.Event(), asyncio.Event()
    monkeypatch.setattr(models, "cached_model_path", lambda _: str(tmp_path))

    async def load(backend, path, **kwargs):
        entered.set()
        await release.wait()

    monkeypatch.setattr(eng, "_load_stt_local", load)
    try:
        await start_routed(client, "cold-language", "es", WHISPER)
        await asyncio.wait_for(entered.wait(), 1)
        assert eng._start_wait_deadline is not None
        await client.send_json({"cmd": "stop", "session": "cold-language"})
        progress = await client.recv_event("finalize_started", timeout=1)
        assert progress["session"] == "cold-language" and progress["stall_after_s"] > 50
        release.set()
        assert (await client.recv_event("final"))["session"] == "cold-language"
    finally:
        release.set()


async def test_agent_file_formatting_cannot_read_personal_dictionary(engine, monkeypatch, tmp_path):
    eng, sock = engine
    clip = tmp_path / "supplied.wav"
    _write_wav(clip)
    eng.config.data.update(vocabulary=["SecretProduct"], replacements={"project": "PRIVATE-VALUE"})
    eng.config._learned_vocab = ["LearnedSecret"]
    eng.config._learned_soft = {"project": "SoftSecret"}
    prompts = []

    def transcribe(backend, chunk):
        prompts.append(backend.initial_prompt)
        return "project"

    monkeypatch.setattr(server, "transcribe_clip", transcribe)
    client = await ready_client(sock)
    await client.send_json({"cmd": "transcribe_file", "path": str(clip), "id": "supplied",
                            "mode": "Default", "personal_context": False})
    result = await client.recv_event("transcribed")
    assert prompts == [None]
    assert "PRIVATE-VALUE" not in result["text"] and "Secret" not in result["text"]


async def test_agent_file_rejects_saved_custom_mode(engine, tmp_path):
    eng, sock = engine
    clip = tmp_path / "supplied.wav"
    _write_wav(clip)
    eng.config.modes["private"] = Mode(name="Private", formatting="off", prompt="Private instructions")
    client = await ready_client(sock)
    await client.send_json({"cmd": "transcribe_file", "path": str(clip), "id": "private-mode",
                            "mode": "Private", "personal_context": False})
    result = await client.recv_event("transcribe_failed")
    assert result["id"] == "private-mode" and "mode" in result["error"].lower()
