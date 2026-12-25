"""Action Mode's remote brains: Ollama's NDJSON stream and the agent CLIs.

A loopback HTTP server stands in for Ollama and shell scripts for the CLIs, so
nothing here needs a model, an account or the network.
"""

# ruff: noqa: F811

import asyncio
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest
from test_actions import (OPEN_SLACK, SCREEN, SEARCH, FakePlanner, plan, read_turn,
                          send_observe, start)
from test_server import engine  # noqa: F401 — fixture reuse

from velora_engine import action_brain, actions

MODEL = "deepseek-v4.1-flash:1214-cloud"


class FakeOllama:
    """`/api/chat` that plays back scripted replies, one per request.

    A reply is an int status, or a list of items: a str is one content chunk,
    a dict one raw NDJSON line, and an Event is waited on before going on.
    """

    def __init__(self, *replies):
        self.replies = list(replies)
        self.requests: list[dict] = []
        self.headers: list[dict] = []
        self.hung_up = threading.Event()
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.requests.append({"path": self.path, **body})
                fake.headers.append(dict(self.headers))
                reply = fake.replies.pop(0)
                if isinstance(reply, tuple):
                    self.send_response(reply[0])
                    self.end_headers()
                    self.wfile.write(json.dumps({"error": reply[1]}).encode())
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/x-ndjson")
                self.end_headers()
                try:
                    for item in reply:
                        if isinstance(item, threading.Event):
                            while not item.wait(0.01):
                                self.wfile.write(b"\n")
                            continue
                        line = item if isinstance(item, dict) else {
                            "message": {"role": "assistant", "content": item}, "done": False}
                        self.wfile.write(json.dumps(line).encode() + b"\n")
                        self.wfile.flush()
                    self.wfile.write(b'{"message":{"content":""},"done":true}\n')
                except OSError:
                    fake.hung_up.set()

            def log_message(self, *_args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True).start()
        self.host = f"http://127.0.0.1:{self.server.server_port}"

    def close(self):
        self.server.shutdown()
        self.server.server_close()


@pytest.fixture
def ollama():
    running = []

    def make(*replies):
        running.append(FakeOllama(*replies))
        return running[-1]

    yield make
    for fake in running:
        fake.close()


def context(host, **over):
    return {"brain_backend": "ollama", "ollama_host": host, "ollama_model": MODEL,
            "screen": SCREEN, **over}


async def collect(session, cancel=None):
    return "".join([chunk async for chunk in
                    action_brain.stream(session, cancel or threading.Event())])


def session_for(host, **over):
    return actions.ActionSession("open Slack",
                                 actions.ActionContext.from_dict(context(host, **over)))


# ---- Ollama -----------------------------------------------------------------------

async def test_the_first_step_is_sent_while_the_plan_is_still_being_written(engine, ollama):
    gate = threading.Event()
    text = plan(OPEN_SLACK, SEARCH)
    cut = text.index("\n") + 5
    fake = ollama([*text[:cut], gate, text[cut:]])
    _eng, client = await start(engine, None, context=context(fake.host))
    first = await client.recv_event("action_step")
    assert first["step"] == OPEN_SLACK and first["index"] == 1
    assert not gate.is_set()
    gate.set()
    assert (await client.recv_event("action_step"))["step"] == SEARCH
    event = await client.recv_event("action_turn")
    assert event["done"] is True and event["brain"] == "ollama"
    assert event["first_step_ms"] <= event["ms"]


async def test_the_request_streams_without_thinking(ollama):
    fake = ollama([plan(OPEN_SLACK)])
    assert await collect(session_for(fake.host)) == plan(OPEN_SLACK)
    request = fake.requests[0]
    assert request["path"] == "/api/chat" and request["model"] == MODEL
    assert request["stream"] is True and request["think"] is False
    assert request["messages"][0]["role"] == "system"
    assert "num_ctx" not in request["options"], "a cloud model has its own window"


async def test_a_local_ollama_model_gets_a_window_that_fits_the_screen(ollama):
    fake = ollama([plan()])
    await collect(session_for(fake.host, ollama_model="qwen3.5:4b"))
    assert fake.requests[0]["options"]["num_ctx"] == action_brain.LOCAL_OLLAMA_CONTEXT


async def test_a_model_that_rejects_the_think_switch_is_asked_without_it(ollama):
    fake = ollama((400, '"glm" does not support thinking'), [plan(OPEN_SLACK)])
    assert await collect(session_for(fake.host)) == plan(OPEN_SLACK)
    assert ["think" in request for request in fake.requests] == [True, False]


async def test_reasoning_in_its_own_field_is_not_plan_text(ollama):
    fake = ollama([{"message": {"content": "", "thinking": plan(SEARCH)}}, plan(OPEN_SLACK)])
    assert await collect(session_for(fake.host)) == plan(OPEN_SLACK)


@pytest.mark.parametrize("reply,reason", [
    ((404, "model not found"), "ollama pull"),
    ((401, "unauthorized"), "ollama signin"),
    ((429, "slow down"), "usage limit"),
    ((500, "boom"), "Ollama answered 500 boom"),
    ([{"error": "upstream died"}], "upstream died"),
])
async def test_ollama_failures_say_what_to_do(ollama, reply, reason):
    with pytest.raises(action_brain.BrainError, match=reason):
        await collect(session_for(ollama(reply).host))


async def test_the_api_key_never_travels_in_the_clear(ollama, monkeypatch):
    monkeypatch.setenv("OLLAMA_API_KEY", "secret-key")
    fake = ollama([plan()])
    await collect(session_for(fake.host))
    assert "secret-key" not in json.dumps(fake.headers)
    assert action_brain._headers("https://ollama.com")["Authorization"] == "Bearer secret-key"


async def test_later_turns_continue_the_same_conversation(engine, ollama):
    fake = ollama([plan(OPEN_SLACK, done=None)], [plan(SEARCH)])
    _eng, client = await start(engine, None, context=context(fake.host))
    await read_turn(client)
    await send_observe(client, observation={
        "ran": ["open_app Slack"], "screen": {**SCREEN, "tree_diff": '+ @e9 button "Go"'}})
    steps, event = await read_turn(client)
    assert steps == [SEARCH] and event["turn"] == 2
    first, second = (request["messages"] for request in fake.requests)
    assert second[:2] == first
    assert second[2] == {"role": "assistant", "content": plan(OPEN_SLACK, done=None)}
    assert '+ @e9 button "Go"' in second[3]["content"]
    assert "textarea" not in second[3]["content"], "only what changed is sent again"


async def test_no_ollama_falls_back_to_the_on_device_model_for_the_whole_task(engine, ollama):
    fake = ollama()
    host = fake.host
    fake.close()
    eng, client = await start(
        engine, FakePlanner(plan(OPEN_SLACK, done=None), plan(SEARCH)), context=context(host))
    steps, event = await read_turn(client)
    assert steps == [OPEN_SLACK] and event["brain"] == "local"
    assert "not running" in event["notice"]
    await send_observe(client)
    steps, event = await read_turn(client)
    assert steps == [SEARCH] and event["notice"] == ""
    assert len(eng.cleanup.calls) == 2


async def test_no_brain_at_all_says_why(engine, ollama):
    fake = ollama((404, "model not found"))
    _eng, client = await start(engine, None, context=context(fake.host))
    event = await client.recv_event("action_failed")
    assert event["code"] == "planner_unavailable" and "ollama pull" in event["error"]


async def test_a_stream_that_dies_halfway_keeps_its_steps_and_looks_again(engine, ollama):
    fake = ollama([plan(OPEN_SLACK, done=None), {"error": "upstream died"}])
    eng, client = await start(engine, FakePlanner(plan(SEARCH)), context=context(fake.host))
    steps, event = await read_turn(client)
    assert steps == [OPEN_SLACK] and event["done"] is False
    assert "upstream died" in event["notice"]
    assert eng.cleanup.calls == [], "the same turn never plans twice"


async def test_cancel_ends_a_stream_at_once(engine, ollama):
    never = threading.Event()
    fake = ollama([plan(OPEN_SLACK, done=None), never])
    eng, client = await start(engine, None, context=context(fake.host))
    await client.recv_event("action_step")
    began = time.monotonic()
    await client.send_json({"cmd": "action_cancel", "id": "a1"})
    event = await client.recv_event("action_failed")
    assert event["code"] == "cancelled"
    assert time.monotonic() - began < 0.5
    assert await asyncio.to_thread(fake.hung_up.wait, 2), "the request itself must stop"
    assert eng._action_session is None and eng._planning is False


async def test_a_failed_step_replaces_the_plan_still_streaming(engine, ollama):
    never = threading.Event()
    fake = ollama([plan(OPEN_SLACK, done=None), never], [plan(SEARCH)])
    _eng, client = await start(engine, None, context=context(fake.host))
    await client.recv_event("action_step")
    await send_observe(client, observation={
        "ran": [], "failed": "open_app Slack: not installed", "screen": SCREEN})
    old = await client.recv_event("action_failed")
    assert (old["code"], old["turn"]) == ("cancelled", 1)
    steps, event = await read_turn(client)
    assert steps == [SEARCH] and event["turn"] == 2
    assert "FAILED: open_app Slack: not installed" in fake.requests[1]["messages"][-1]["content"]


# ---- agent CLIs ----------------------------------------------------------------------

def claude_events(text):
    return [json.dumps({"type": "system", "subtype": "init"})] + [
        json.dumps({"type": "stream_event", "event": {
            "type": "content_block_delta", "delta": {"type": "text_delta", "text": part}}})
        for part in (text[:9], text[9:])] + [json.dumps({"type": "result", "result": text})]


def pi_events(text):
    return [json.dumps({"type": "message_update", "assistantMessageEvent": event}) for event in (
        {"type": "thinking_delta", "delta": plan(SEARCH)},
        {"type": "text_delta", "delta": text[:9]}, {"type": "text_delta", "delta": text[9:]})]


@pytest.fixture
def cli(tmp_path, monkeypatch):
    def install(name, script):
        path = tmp_path / name
        path.write_text("#!/bin/sh\n" + script)
        path.chmod(0o755)
        monkeypatch.setattr(action_brain, "detect_clis",
                            lambda: [{"name": name, "path": str(path)}])
        return actions.ActionSession("open Slack", actions.ActionContext.from_dict(
            {"brain_backend": name, "screen": SCREEN}))
    return install


@pytest.mark.parametrize("name,events", [("claude", claude_events), ("pi", pi_events)])
async def test_a_cli_event_stream_yields_only_reply_text(cli, tmp_path, name, events):
    out = tmp_path / "events.jsonl"
    out.write_text("\n".join(events(plan(OPEN_SLACK))) + "\n")
    session = cli(name, f'echo "$@" > {tmp_path}/argv; cat {out}\n')
    assert await collect(session) == plan(OPEN_SLACK)
    argv = (tmp_path / "argv").read_text()
    assert ("stream-json" if name == "claude" else "--mode json") in argv


async def test_codex_answers_through_its_output_file(cli, tmp_path):
    (tmp_path / "reply").write_text(plan(OPEN_SLACK))
    session = cli("codex", f'''cat > {tmp_path}/stdin
while [ $# -gt 1 ]; do [ "$1" = "-o" ] && cp {tmp_path}/reply "$2"; shift; done
''')
    assert await collect(session) == plan(OPEN_SLACK)
    assert "COMMAND: open Slack" in (tmp_path / "stdin").read_text()


@pytest.mark.parametrize("name", ["claude", "codex", "pi"])
def test_a_cli_brain_gets_no_tools_of_its_own(name):
    argv, _stdin = action_brain.cli_command(name, name, "SYS", "USER", "/tmp/out")
    text = " ".join(action_brain._stream_argv(name, argv))
    assert {"claude": "--strict-mcp-config", "codex": "--sandbox read-only",
            "pi": "--no-tools"}[name] in text


async def test_a_silent_cli_is_an_error_and_a_missing_one_says_so(cli, monkeypatch):
    with pytest.raises(action_brain.BrainError, match="no answer .exit 3"):
        await collect(cli("claude", "exit 3\n"))
    monkeypatch.setattr(action_brain, "detect_clis", list)
    with pytest.raises(action_brain.BrainError, match="not installed"):
        await collect(actions.ActionSession(
            "x", actions.ActionContext.from_dict({"brain_backend": "pi"})))


async def test_cancel_kills_the_cli_and_what_it_started(cli, tmp_path):
    session = cli("claude", f"(sleep 1; touch {tmp_path}/survived) & sleep 30\n")
    cancel = threading.Event()
    asyncio.get_running_loop().call_later(0.1, cancel.set)
    began = time.monotonic()
    assert await collect(session, cancel) == ""
    assert time.monotonic() - began < 0.8
    await asyncio.sleep(1.1)
    assert not (tmp_path / "survived").exists()
