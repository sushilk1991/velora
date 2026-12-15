"""Runtime, action boundaries and display-only native preview regressions."""
import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from test_actions import HibernatedPlanner, _structured_send_ui, send_start, turn
from test_native_cleanup import backends, router  # noqa: F401
from test_server import connect, engine  # noqa: F401
from velora_engine import action_brain, actions, formatting, native_runtime
from velora_engine import server as server_mod
from velora_engine.preview_agreement import PreviewState
from velora_engine.server import Engine, Session, _project_partial


def test_native_utf8_limits_and_runtime_constants():
    assert (native_runtime.CONTEXT_TOKENS, native_runtime.MAX_OUTPUT_TOKENS,
            native_runtime.PREFILL_BATCH_TOKENS) == (32768, 8192, 512)
    native_runtime.validate_request("é" * 32768, "é" * 131072, 8192, 2500, "x" * 131072)
    for system, user, draft in (("é" * 32769, "u", ""),
                                ("s", "é" * 131073, ""),
                                ("s", "u", "x" * 131073)):
        with pytest.raises(ValueError):
            native_runtime.validate_request(system, user, 8192, 2500, draft)


async def test_native_context_limit_retains_exact_tokenizer_count(backends):
    cleanup = router(backends)
    await cleanup.load_async()
    backends[1].response = {"event": "result", "status": "context_limit",
                            "prompt_token_count": 17011}
    result = await cleanup.cleanup("raw", "system")
    assert result.reason == "context_limit" and result.input_tokens == 17011
    assert cleanup.max_context_tokens == 32768
    backends[1].ready = {"context_tokens": 8192}
    assert cleanup.max_context_tokens == 8192
    cleanup.native_enabled = False
    assert cleanup.max_context_tokens is None
    await cleanup.aclose()


@pytest.mark.parametrize("verb", ["type_text", "paste_text", "search_text"])
def test_foreground_native_text_uses_bare_contract(verb):
    snapshot = _structured_send_ui()
    snapshot["window_id"] = None
    context = actions.ActionContext.from_dict({"ui_snapshot": snapshot})
    session = actions.ActionSession("write hello", context)
    assert actions.native_input_lines(session.current_ui_snapshot) == []
    accepted = session.accept_reply(turn([
        {"do": "wait_frontmost", "app": "WhatsApp"},
        {"do": verb, "text": "hello"},
    ], sends=False))
    assert accepted["steps"][-1] == {"do": verb, "text": "hello"}
    snapshot["window_id"] = 91
    session = actions.ActionSession("write hello", actions.ActionContext.from_dict({"ui_snapshot": snapshot}))
    assert actions.native_input_lines(session.current_ui_snapshot)
    with pytest.raises(actions.PlanError, match="index"):
        session.accept_reply(turn([
            {"do": "wait_frontmost", "app": "WhatsApp"}, {"do": verb, "text": "hello"},
        ], sends=False))


@pytest.mark.parametrize("url", ["javascript:alert(1)", "file:///etc/passwd",
    "https://user:secret@example.com", "https://example.com/?q=SYNTHETIC_SECRET_7Q9P"])
def test_new_tab_has_open_url_fence(url):
    for verb in ("open_url", "browser_control"):
        step = ({"do": verb, "url": url} if verb == "open_url" else
                {"do": verb, "action": "new_tab", "target": url})
        state = actions.SessionState(url_token_pool=actions.url_token_pool("search cats"))
        with pytest.raises(actions.PlanError):
            actions.validate_plan({"sends": False, "steps": [step]}, state)


def test_new_tab_spoken_url_and_static_target_verifier():
    state = actions.SessionState(url_token_pool=actions.url_token_pool("search cats"))
    url = "https://example.com/?q=cats"
    plan = actions.validate_plan({"sends": False, "steps": [
        {"do": "browser_control", "action": "new_tab", "target": url}]}, state)
    assert plan["steps"][0]["target"] == url
    prompt = actions.build_target_verifier_prompt()
    snapshot = actions.normalize_ui_snapshot(_structured_send_ui())
    message = actions.target_verifier_message("send hello", "send hello", [], snapshot)
    assert "snap-1" not in prompt and "snap-1" in message
    session = actions.ActionSession("write hello", actions.ActionContext.from_dict({"ui_snapshot": snapshot}))
    observation = session.observation_message({"ui_snapshot": snapshot, "screen_names": ["Shivangi"]})
    assert "STRUCTURED UI" in observation and "labels visible" not in observation


@pytest.mark.parametrize("absent", [False, True])
async def test_zero_llm_skill_never_wakes_model(engine, absent):
    eng, sock = engine
    planner = HibernatedPlanner()
    eng.cleanup = None if absent else planner
    client = await connect(sock)
    await client.recv_event("ready")
    await send_start(client, transcript="what time is it")
    event = await client.recv_event("action_turn")
    assert event["steps"] == [{"do": "answer", "info": "time"}]
    assert not planner.load_started.is_set() and not planner.calls
    client.close()


@pytest.mark.parametrize("absent", [False, True])
async def test_cli_brain_never_wakes_local_model(engine, monkeypatch, absent):
    eng, sock = engine
    planner = HibernatedPlanner()
    eng.cleanup = None if absent else planner
    cli = AsyncMock(return_value=action_brain.BrainReply(
        text=turn([{"do": "open_app", "app": "Notes"}], sends=False, done=True), applied=True))
    monkeypatch.setattr(action_brain, "plan_with_cli_brain", cli)
    client = await connect(sock)
    await client.recv_event("ready")
    await send_start(client, transcript="open Notes for my meeting", context={
        "running_apps": ["Notes"], "brain_backend": "claude"})
    event = await client.recv_event("action_turn")
    assert event["steps"] == [{"do": "open_app", "app": "Notes"}]
    assert cli.await_count == 1 and not planner.load_started.is_set() and not planner.calls
    client.close()


@pytest.mark.parametrize("tokens,ctx", [(0, 16384), (17011, 16384), (0, None)])
def test_context_error_never_reports_zero_tokens(tokens, ctx):
    engine = Engine.__new__(Engine)
    engine.cleanup = SimpleNamespace(max_context_tokens=ctx)
    message = engine._action_context_limit_message(SimpleNamespace(input_tokens=tokens))
    assert (f"needs {tokens} tokens" in message) if tokens else ("exceeds" in message)
    assert str(min(actions.ACTION_MAX_INPUT_TOKENS, ctx or actions.ACTION_MAX_INPUT_TOKENS)) in message


@pytest.fixture
async def live(engine, backends, monkeypatch):
    eng, _ = engine
    eng.config.data.update({"streaming_cleanup": True, "cleanup_enabled": True, "language": "en"})
    eng.cleanup = router(backends)
    await eng.cleanup.load_async()
    session = Session("live", {"stream_typing": True})
    eng.session = session
    send = AsyncMock()
    monkeypatch.setattr(eng, "_send", send)
    yield eng, session, backends[1], send
    eng._cancel_live_cleanup(session)
    if session.live_clean_task:
        await asyncio.gather(session.live_clean_task, return_exceptions=True)
    eng.session = None


async def emit(eng, session, confirmed, tentative=""):
    eng.stt.last_preview_state = PreviewState(confirmed, tentative)
    await eng._emit_partial(session, confirmed)


async def settle_live(session):
    async with asyncio.timeout(1):
        while session.live_clean_task is not None:
            await asyncio.sleep(0)


async def test_structured_preview_emits_tentative_arrival_and_promotion(live):
    eng, session, runtime, send = live
    await emit(eng, session, "hello", "brave")
    await emit(eng, session, "hello", "brave world")
    await emit(eng, session, "hello brave", "world")
    await emit(eng, session, "hello brave", "world")
    events = [call.args[0] for call in send.call_args_list]
    assert [(event["text"], event["confirmed"], event["tentative"]) for event in events] == [
        ("hello brave", "hello", "brave"), ("hello brave world", "hello", "brave world"),
        ("hello brave world", "hello brave", "world")]
    assert not runtime.calls


@pytest.mark.parametrize("raw", ["um hello world.", "one two three four five six seven eight nine ten eleven twelve"])
async def test_live_student_cleanup_preserves_source_and_reemits(live, monkeypatch, raw):
    eng, session, runtime, send = live
    runtime.response["text"] = raw.replace("um ", "").capitalize()
    monkeypatch.setattr(formatting, "scrub_fillers", Mock(side_effect=AssertionError("pre-pass")))
    monkeypatch.setattr(formatting, "apply_spoken_commands", Mock(side_effect=AssertionError("pre-pass")))
    await emit(eng, session, raw, "still speaking")
    await settle_live(session)
    assert len(runtime.calls) == 1
    assert json.loads(runtime.calls[0][1])["transcript"] == raw
    assert runtime.calls[0][2]["deadline_ms"] == 2500
    assert runtime.calls[0][2]["draft_text"] == raw
    assert session.live_cleaned_raw_words == len(raw.split())
    assert not session.chunk_raws and not session.chunk_tasks
    event = send.call_args.args[0]
    assert event["confirmed"] == runtime.response["text"] and event["tentative"] == "still speaking"


async def test_live_cleanup_coalesces_and_is_one_inflight(live):
    eng, session, runtime, send = live
    runtime.block = asyncio.Event()
    runtime.response["text"] = "Hello world."
    await emit(eng, session, "um hello world.", "a")
    await runtime.started.wait()
    await emit(eng, session, "um hello world. another full sentence.", "b")
    assert len(runtime.calls) == 1
    runtime.block.set()
    await settle_live(session)
    assert len(runtime.calls) == 2
    assert json.loads(runtime.calls[1][1])["transcript"] == "another full sentence."
    assert session.live_cleaned_raw_words == 6


async def test_live_cleanup_skips_formatting_off(live):
    eng, session, runtime, _ = live
    session.context["mode"] = "Raw"
    await emit(eng, session, "one two three.")
    assert session.live_clean_task is None and not runtime.calls


async def test_chunk_student_uses_raw_without_qwen_prepass(live, monkeypatch):
    eng, session, runtime, _ = live
    session.stream_prompt = "Qwen stream prompt"
    runtime.response["text"] = "Hello world."
    monkeypatch.setattr(formatting, "scrub_fillers", Mock(side_effect=AssertionError("pre-pass")))
    result = await eng._clean_chunk_text(session, "um hello world.", "Prior context.")
    assert result.applied and result.text == "Hello world."
    assert json.loads(runtime.calls[0][1])["transcript"] == "um hello world."
    assert runtime.calls[0][0] != session.stream_prompt
    # Copy drafts keep output identical and cut decode passes; chunks need them too.
    assert runtime.calls[0][2]["draft_text"] == "um hello world."


@pytest.mark.parametrize("boundary", ["stop", "cancel", "segment"])
async def test_live_cleanup_cancelled_at_boundaries(live, monkeypatch, boundary):
    eng, session, runtime, send = live
    runtime.block = asyncio.Event()
    await emit(eng, session, "um hello world.")
    await runtime.started.wait()
    task, cancel = session.live_clean_task, session.live_clean_cancel
    events_before = send.call_count
    if boundary == "stop":
        monkeypatch.setattr(eng, "_finalize_session", AsyncMock())
        await asyncio.wait_for(eng._cmd_stop({"session": session.id}), .1)
    elif boundary == "cancel":
        monkeypatch.setattr(eng, "_abort_session", AsyncMock())
        await asyncio.wait_for(eng._cmd_cancel({"session": session.id}), .1)
    else:
        session.streaming_disabled = True
        eng._on_new_segment(session, "Committed source words.")
    assert cancel.is_set() and task.cancelling()
    runtime.block.set()
    await asyncio.gather(task, return_exceptions=True)
    assert session.live_cleaned_raw_words == 0 and session.live_cleaned_text == ""
    assert send.call_count == events_before and not session.chunk_raws
    assert runtime.loaded and "native.close" not in runtime.events


def test_structured_projection_survives_punctuation_changes():
    assert _project_partial("", ["hello world."], ["Hello, world!"],
        confirmed="Hello world next thought", live_cleaned_raw_words=1,
        live_cleaned_text="Next.") == "Hello, world! Next. thought"


async def test_live_cleanup_refuses_stale_result_after_confirmed_rewrite(live):
    eng, session, runtime, _ = live
    runtime.block = asyncio.Event()
    await emit(eng, session, "um hello world.")
    await runtime.started.wait()
    cancel = session.live_clean_cancel
    await emit(eng, session, "a different hypothesis")
    assert cancel.is_set()
    runtime.block.set()
    await settle_live(session)
    assert session.live_cleaned_raw_words == 0 and session.last_partial == "a different hypothesis"


async def test_native_whole_text_fallback_uses_student_even_with_chunks(live):
    eng, session, runtime, _ = live
    session.chunk_raws = ["old segment"]
    task = asyncio.create_task(asyncio.sleep(0))
    session.chunk_tasks = [task]
    raw = "one two three four five six seven eight nine ten eleven twelve thirteen"
    runtime.response["text"] = raw
    await eng._apply_formatting(raw, None, None, None, session=session)
    assert len(runtime.calls) == 1
    assert json.loads(runtime.calls[0][1])["transcript"] == raw
    await task


def _echo_student(runtime, monkeypatch):
    """Reply with each piece's transcript; a non-JSON (generic) request fails."""
    async def generate(system, user, **kwargs):
        runtime.calls.append((system, user, kwargs))
        return {**runtime.response, "text": json.loads(user)["transcript"]}
    monkeypatch.setattr(runtime, "generate", generate)


def _assert_student_pieces(runtime, raw):
    assert len(runtime.calls) > 1
    pieces = [json.loads(user)["transcript"] for _, user, _ in runtime.calls]
    assert " ".join(pieces).split() == raw.split()
    assert all(kwargs["draft_text"] == piece for (_, _, kwargs), piece in zip(runtime.calls, pieces))


async def test_long_whole_text_pieces_use_student_contract(live, monkeypatch):
    # Long non-streamed takes are split into pieces; each piece must reach the
    # student in its trained JSON contract, never the generic stream prompt.
    eng, session, runtime, _ = live
    monkeypatch.setattr(server_mod, "CLEANUP_SINGLE_CALL_UNITS", 4)
    monkeypatch.setattr(server_mod, "CLEANUP_PIECE_WORDS", 5)
    raw = "please keep this first sentence and also keep this second sentence intact"
    _echo_student(runtime, monkeypatch)
    _, _, _, applied, reason = await eng._apply_formatting(raw, None, None, None, session=session)
    assert applied and reason == "chunked"
    _assert_student_pieces(runtime, raw)


async def test_long_streaming_tail_pieces_use_student_contract(live, monkeypatch):
    eng, session, runtime, _ = live
    monkeypatch.setattr(server_mod, "CLEANUP_SINGLE_CALL_UNITS", 4)
    monkeypatch.setattr(server_mod, "CLEANUP_PIECE_WORDS", 5)
    session.stream_prompt = "Qwen stream prompt"
    raw = "the final tail runs long enough to need several bounded pieces here"
    _echo_student(runtime, monkeypatch)
    result = await eng._clean_bounded_tail(session, raw, None)
    assert result.applied
    _assert_student_pieces(runtime, raw)
