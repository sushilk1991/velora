"""Optional Ollama and CLI writing backends, and the fall back to local."""

# ruff: noqa: F811 — imported pytest fixture shares its argument name

import asyncio
import json
import stat
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from test_server import AUDIO, connect, engine  # noqa: F401
from velora_engine import remote_cleanup
from velora_engine.cleanup import CleanupResult
from velora_engine.remote_cleanup import (
    OllamaClient, RemoteCleanup, RemoteResult, cli_command, is_cloud_model,
    recommended_ollama_model, remote_timeout_s,
)

LONG = ("um so i was thinking we should uh ship the the update on friday "
        "and then tell priya about what changed in it")
CLEAN = "So I was thinking we should ship the update on Friday and then tell Priya about what changed in it."

TAGS = {"models": [
    {"name": "qwen3.5:4b", "size": 3_400_000_000},
    {"name": "glm-5.3-flash:cloud", "size": 380, "remote_host": "https://ollama.com:443"},
    {"name": "deepseek-v4.1-flash:1214-cloud", "size": 400, "remote_host": "https://ollama.com:443"},
    {"name": "nomic-embed-text:latest", "size": 270_000_000, "capabilities": ["embedding"]},
]}


class FakeOllama:
    """A real HTTP/1.1 server standing in for Ollama on a free local port."""

    def __init__(self):
        self.requests: list[tuple[str, dict | None]] = []
        self.connections = 0
        self.reply = CLEAN
        self.delay_s = 0.0
        self.released = threading.Event()
        self.reject_think = False
        outer = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def setup(self):
                outer.connections += 1
                super().setup()

            def log_message(self, *args):
                pass

            def _send(self, status, payload):
                body = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                outer.requests.append((self.path, None))
                self._send(200, TAGS if self.path == "/api/tags" else {"version": "0"})

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                outer.requests.append((self.path, body))
                if outer.reject_think and "think" in body:
                    return self._send(400, {"error": "model does not support think"})
                outer.released.wait(outer.delay_s)
                self._send(200, {"message": {"role": "assistant", "content": outer.reply}, "done": True})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def chats(self):
        return [body for path, body in self.requests if path == "/api/chat"]

    def close(self):
        def stop():
            self.server.shutdown()
            self.server.server_close()

        # shutdown() waits out serve_forever's 0.5 s poll. Polling faster made
        # test_a_slow_model_times_out lose its race more often on a loaded
        # machine, so the wait runs off the test's thread instead.
        threading.Thread(target=stop, daemon=True).start()


@pytest.fixture
def ollama():
    server = FakeOllama()
    yield server
    server.close()


@pytest.fixture
def remote(ollama):
    remote = RemoteCleanup()
    remote.ollama = OllamaClient(port=ollama.port)
    yield remote
    remote.close()


# ---- detection ----

@pytest.mark.parametrize("entry, cloud", [
    ({"name": "glm-5.3-flash:cloud"}, True),
    ({"name": "deepseek-v4.1-flash:1214-cloud"}, True),
    ({"name": "anything:latest", "remote_host": "https://ollama.com:443"}, True),
    ({"name": "qwen3.5:4b"}, False),
    ({"name": "cloudy-model:latest"}, False),
])
def test_cloud_models_are_told_apart_from_local_ones(entry, cloud):
    assert is_cloud_model(entry) is cloud


async def test_detect_lists_writing_models_and_marks_cloud(remote, monkeypatch):
    monkeypatch.setattr(remote_cleanup, "detect_clis", lambda: [{"name": "pi", "path": "/x/pi"}])
    found = await remote.detect()
    assert found["ollama"]["available"] is True
    assert [(m["name"], m["cloud"]) for m in found["ollama"]["models"]] == [
        ("qwen3.5:4b", False), ("glm-5.3-flash:cloud", True),
        ("deepseek-v4.1-flash:1214-cloud", True)]            # the embedding model is left out
    assert found["ollama"]["recommended"] == "deepseek-v4.1-flash:1214-cloud"
    assert found["clis"] == [{"name": "pi", "path": "/x/pi"}]


def test_recommended_model_prefers_the_known_fast_cloud_model():
    def pick(*names):
        return recommended_ollama_model(
            [{"name": name, "cloud": is_cloud_model({"name": name})} for name in names])

    assert pick("qwen3.5:4b", "glm-5.3-flash:cloud", "deepseek-v4.1-flash:1214-cloud") == (
        "deepseek-v4.1-flash:1214-cloud")
    assert pick("qwen3.5:4b", "kimi-k2.5:cloud") == "kimi-k2.5:cloud"    # any cloud before local
    assert pick("qwen3.5:4b") == "qwen3.5:4b"
    assert pick() is None


async def test_detect_without_ollama_reports_unavailable(monkeypatch):
    remote = RemoteCleanup()
    remote.ollama = OllamaClient(port=1)   # nothing listens here
    monkeypatch.setattr(remote_cleanup, "detect_clis", lambda: [])
    found = await remote.detect()
    assert found == {"ollama": {"available": False, "models": [], "recommended": None}, "clis": []}


def test_cli_detection_finds_only_installed_tools(tmp_path, monkeypatch):
    for name in ("claude", "gemini"):
        tool = tmp_path / name
        tool.write_text("#!/bin/sh\n")
        tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
    monkeypatch.setattr(remote_cleanup, "_search_path", lambda: str(tmp_path))
    assert remote_cleanup.detect_clis() == [
        {"name": "claude", "path": str(tmp_path / "claude")},
        {"name": "gemini", "path": str(tmp_path / "gemini")}]


# ---- Ollama requests ----

async def test_ollama_request_is_non_streaming_no_thinking_and_kept_alive(remote, ollama):
    result = await remote.run("ollama", "glm-5.3-flash:cloud", "SYSTEM", LONG,
                              (("a b", "A b."),), timeout_s=5)
    assert result == RemoteResult(CLEAN, True, result.ms) and result.ms >= 0
    body = ollama.chats()[0]
    assert body["model"] == "glm-5.3-flash:cloud"
    assert (body["stream"], body["think"], body["keep_alive"]) == (False, False, "10m")
    assert body["options"]["temperature"] == 0
    assert 64 < body["options"]["num_predict"] <= 64 + len(LONG)
    assert [m["role"] for m in body["messages"]] == ["system", "user", "assistant", "user"]
    assert body["messages"][0]["content"] == "SYSTEM" and body["messages"][-1]["content"] == LONG


async def test_one_connection_serves_every_request(remote, ollama):
    await remote.detect()
    for _ in range(3):
        assert (await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=5)).ok
    assert ollama.connections == 1


async def test_an_unset_model_never_picks_a_cloud_model_for_a_dictation(remote, ollama):
    # Words go to a cloud model only when the user chose it by name.
    assert (await remote.run("ollama", "", "S", LONG, timeout_s=5)).ok
    assert ollama.chats()[0]["model"] == "qwen3.5:4b"
    assert await remote.ollama_model("") == ("qwen3.5:4b", False)
    assert await remote.ollama_model("", allow_cloud=True) == ("deepseek-v4.1-flash:1214-cloud", True)
    assert await remote.ollama_model("glm-5.3-flash:cloud") == ("glm-5.3-flash:cloud", True)
    remote._models = [m for m in remote._models if m["cloud"]]      # only cloud models pulled
    result = await remote.run("ollama", "", "S", LONG, timeout_s=5)
    assert (result.ok, result.reason) == (False, "ollama_no_model")  # → cleaned on this Mac


async def test_a_model_without_think_support_is_retried_without_it(remote, ollama):
    ollama.reject_think = True
    result = await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=5)
    assert result.ok and result.text == CLEAN
    assert ["think" in body for body in ollama.chats()] == [True, False]


async def test_a_wrapped_reply_is_unwrapped(remote, ollama):
    ollama.reply = "```\n" + CLEAN + "\n```"
    assert (await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=5)).text == CLEAN


# ---- failures never raise ----

async def test_a_slow_model_times_out(remote, ollama):
    ollama.delay_s = 2.0
    started = time.perf_counter()
    result = await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=0.2)
    assert (result.ok, result.reason, result.text) == (False, "timeout", LONG)
    assert time.perf_counter() - started < 1.5
    # The next request opens a fresh connection and works.
    ollama.delay_s = 0.0
    assert (await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=5)).ok


async def test_a_cancelled_take_stops_waiting(remote, ollama):
    ollama.delay_s = 2.0
    cancel = threading.Event()
    asyncio.get_running_loop().call_later(0.1, cancel.set)
    result = await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=5, cancel_event=cancel)
    assert (result.ok, result.reason) == (False, "cancelled")
    # The abandoned client thread reads until the server answers, and the
    # loop's close joins it: answer now, not after the 2 s delay.
    ollama.released.set()


async def test_ollama_not_running_fails_quietly():
    remote = RemoteCleanup()
    remote.ollama = OllamaClient(port=1)
    result = await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=2)
    assert result.ok is False and result.text == LONG and result.reason.startswith("error:")
    result = await remote.run("ollama", "", "S", LONG, timeout_s=2)
    assert (result.ok, result.reason) == (False, "ollama_no_model")


async def test_an_empty_reply_is_a_failure(remote, ollama):
    ollama.reply = "   "
    result = await remote.run("ollama", "qwen3.5:4b", "S", LONG, timeout_s=5)
    assert (result.ok, result.reason) == (False, "empty_output")


def test_timeouts_grow_with_length_inside_their_bounds():
    assert remote_timeout_s("ollama", "x" * 10) == pytest.approx(3.0, abs=0.1)
    assert remote_timeout_s("ollama", "x" * 100_000) == 12.0
    assert remote_timeout_s("cli", "x" * 10) == pytest.approx(12.0, abs=0.1)
    assert remote_timeout_s("cli", "x" * 100_000) == 30.0


# ---- CLIs ----

def test_cli_commands_are_non_interactive_and_tool_free():
    argv, stdin = cli_command("claude", "/b/claude", "SYS", "words", "/t/out")
    assert argv[:7] == ["/b/claude", "-p", "--model", "haiku", "--no-session-persistence", "--tools", ""]
    assert argv[-2:] == ["--system-prompt", "SYS"] and stdin == "words"
    assert "--strict-mcp-config" in argv and argv[argv.index("--setting-sources") + 1] == ""
    assert "--strict-mcp-config" not in cli_command("claude", "/b/claude", "S", "w", "/o", basic=True)[0]
    argv, stdin = cli_command("pi", "/b/pi", "SYS", "- words", "/t/out")
    assert argv[:3] == ["/b/pi", "-p", "--no-extensions"] and "--no-tools" in argv
    assert argv[-2:] == ["--", "- words"] and stdin is None     # a leading dash is not a flag
    argv, stdin = cli_command("codex", "/b/codex", "SYS", "words", "/t/out")
    assert argv[:2] == ["/b/codex", "exec"] and ["-o", "/t/out"] == argv[-3:-1] and argv[-1] == "-"
    assert "read-only" in argv and stdin.startswith("SYS") and stdin.endswith("words")
    argv, stdin = cli_command("gemini", "/b/gemini", "SYS", "words", "/t/out")
    assert argv[:2] == ["/b/gemini", "-p"] and argv[2].endswith("words") and stdin is None
    with pytest.raises(ValueError):
        cli_command("rm", "/bin/rm", "SYS", "words", "/t/out")


def fake_cli(tmp_path, monkeypatch, name, script):
    tool = tmp_path / name
    tool.write_text("#!/bin/sh\n" + script)
    tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
    monkeypatch.setattr(remote_cleanup, "_search_path", lambda: f"{tmp_path}:/usr/bin:/bin")
    return tool


async def test_a_cli_cleans_from_stdin_in_an_empty_directory(tmp_path, monkeypatch):
    fake_cli(tmp_path, monkeypatch, "claude",
             'pwd > "%s/cwd"; ls -A | wc -l > "%s/files"; cat > "%s/stdin"; echo "%s"\n'
             % (tmp_path, tmp_path, tmp_path, CLEAN))
    remote = RemoteCleanup()
    result = await remote.run("cli", "claude", "SYS", LONG, timeout_s=10)
    assert result.ok and result.text == CLEAN
    assert (tmp_path / "stdin").read_text() == LONG
    assert "velora-cli-" in (tmp_path / "cwd").read_text()         # not the user's project
    assert (tmp_path / "files").read_text().strip() == "0"


async def test_an_older_claude_that_rejects_the_fast_flags_is_run_without_them(tmp_path, monkeypatch):
    fake_cli(tmp_path, monkeypatch, "claude",
             'echo run >> "%s/runs"\n'
             'for arg in "$@"; do if [ "$arg" = "--strict-mcp-config" ]; then\n'
             '  echo "error: unknown option \'--strict-mcp-config\'" >&2; exit 1; fi; done\n'
             'cat > /dev/null; echo "%s"\n' % (tmp_path, CLEAN))
    remote = RemoteCleanup()
    assert (await remote.run("cli", "claude", "SYS", LONG, timeout_s=10)).text == CLEAN
    assert (await remote.run("cli", "claude", "SYS", LONG, timeout_s=10)).text == CLEAN
    assert (tmp_path / "runs").read_text().count("run") == 3     # two tries, then remembered


async def test_codex_reply_is_read_from_its_output_file(tmp_path, monkeypatch):
    # codex prints progress on stdout; only the last message file is the reply.
    fake_cli(tmp_path, monkeypatch, "codex",
             'echo "thinking…"; while [ $# -gt 0 ]; do if [ "$1" = "-o" ]; then out="$2"; fi; shift; done\n'
             'cat > /dev/null; printf "%s" "' + CLEAN + '" > "$out"\n')
    result = await RemoteCleanup().run("cli", "codex", "SYS", LONG, timeout_s=10)
    assert result.ok and result.text == CLEAN


async def test_a_hung_cli_is_killed_at_the_timeout(tmp_path, monkeypatch):
    fake_cli(tmp_path, monkeypatch, "gemini", 'echo $$ > "%s/pid"; sleep 30\n' % tmp_path)
    started = time.perf_counter()
    result = await RemoteCleanup().run("cli", "gemini", "SYS", LONG, timeout_s=0.4)
    assert (result.ok, result.reason, result.text) == (False, "timeout", LONG)
    assert time.perf_counter() - started < 3


async def test_a_failing_or_missing_cli_fails_quietly(tmp_path, monkeypatch):
    fake_cli(tmp_path, monkeypatch, "pi", 'echo "not logged in" >&2; exit 3\n')
    remote = RemoteCleanup()
    result = await remote.run("cli", "pi", "SYS", LONG, timeout_s=5)
    assert result.ok is False and result.reason == "error:RuntimeError" and result.text == LONG
    result = await remote.run("cli", "claude", "SYS", LONG, timeout_s=5)
    assert (result.ok, result.reason) == (False, "cli_not_found")
    assert (await remote.run("nope", "x", "SYS", LONG, timeout_s=5)).reason == "unknown_backend"


# ---- the engine: a backend can only ever help ----

class LocalCleanup:
    loaded = True

    def __init__(self):
        self.calls = []

    async def cleanup(self, raw, prompt, **kwargs):
        self.calls.append(raw)
        return CleanupResult("Local: " + raw, True, 9)


def stub_remote(eng, result, calls=None):
    async def run(backend, target, system, user, examples=(), **kwargs):
        if calls is not None:
            calls.append((backend, target, system, user, kwargs))
        return result(user) if callable(result) else result
    eng.remote.run = run


async def test_local_is_the_default_and_never_calls_a_backend(engine):
    eng, _ = engine
    assert eng.config.cleanup_backend == "local"
    calls = []
    stub_remote(eng, RemoteResult(CLEAN, True, 5), calls)
    eng.cleanup = LocalCleanup()
    text, _, _, applied, reason = await eng._apply_formatting(LONG, None, None, None)
    assert calls == [] and applied and text.startswith("Local:") and reason != "ollama"


async def test_ollama_output_is_used_and_still_gets_the_dictionary(engine):
    eng, _ = engine
    eng.config.data.update(cleanup_backend="ollama", cleanup_ollama_model="glm-5.3-flash:cloud",
                           replacements={"priya": "Priya K"})
    calls = []
    stub_remote(eng, RemoteResult(CLEAN, True, 420), calls)
    eng.cleanup = LocalCleanup()
    text, mode, ms, applied, reason = await eng._apply_formatting(LONG, None, None, None)
    assert (applied, reason, ms, mode) == (True, "ollama", 420, "Default")
    assert "Priya K" in text and eng.cleanup.calls == []
    backend, target, system, user, kwargs = calls[0]
    assert (backend, target) == ("ollama", "glm-5.3-flash:cloud")
    assert "Priya K" in user                          # replacements ran before the model
    assert kwargs["timeout_s"] == remote_timeout_s("ollama", user)


@pytest.mark.parametrize("failure", [
    RemoteResult(LONG, False, 3000, "timeout"),
    RemoteResult(LONG, False, 2, "error:ConnectionError"),
    RemoteResult(LONG, False, 1, "ollama_no_model"),
    # An answer instead of a transcript: the same guard as local cleanup refuses it.
    RemoteResult("Sure! Shipping on Friday sounds great. Here are five tips for a smooth launch.",
                 True, 300),
])
async def test_any_backend_failure_falls_back_to_local_cleanup(engine, failure):
    eng, _ = engine
    eng.config.data.update(cleanup_backend="ollama", cleanup_ollama_model="glm-5.3-flash:cloud")
    stub_remote(eng, failure)
    eng.cleanup = LocalCleanup()
    text, _, _, applied, reason = await eng._apply_formatting(LONG, None, None, None)
    assert applied and text.startswith("Local:") and reason != "ollama"
    assert len(eng.cleanup.calls) == 1


async def test_cli_backend_needs_a_chosen_cli(engine):
    eng, _ = engine
    calls = []
    stub_remote(eng, RemoteResult(CLEAN, True, 900), calls)
    eng.cleanup = LocalCleanup()
    eng.config.data.update(cleanup_backend="cli", cleanup_cli="")
    text, *_ = await eng._apply_formatting(LONG, None, None, None)
    assert calls == [] and text.startswith("Local:")
    eng.config.data["cleanup_cli"] = "claude"
    text, _, _, applied, reason = await eng._apply_formatting(LONG, None, None, None)
    assert (applied, reason) == (True, "cli") and calls[0][:2] == ("cli", "claude")


async def test_a_backend_is_not_asked_when_no_model_is_needed(engine):
    eng, _ = engine
    eng.config.data.update(cleanup_backend="ollama", cleanup_ollama_model="x")
    calls = []
    stub_remote(eng, RemoteResult(CLEAN, True, 5), calls)
    text, *_ = await eng._apply_formatting("hello there", None, None, "Raw")
    assert calls == [] and text == "hello there"


def test_an_unknown_backend_in_config_means_local(home):
    from velora_engine.config import Config
    config = Config(home)
    for value in ("openai", "", None, 3):
        config.data["cleanup_backend"] = value
        assert config.cleanup_backend == "local"
    config.data["cleanup_cli"] = "rm"
    assert config.cleanup_cli == ""


async def test_a_dictation_survives_a_dead_backend_end_to_end(engine, monkeypatch):
    eng, sock = engine
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", LONG)
    eng.config.data.update(cleanup_backend="ollama", cleanup_ollama_model="qwen3.5:4b")
    eng.remote.ollama = OllamaClient(port=1)
    eng.cleanup = LocalCleanup()
    client = await connect(sock)
    await client.recv_event("ready")
    await client.send_json({"cmd": "start", "session": "r1", "context": {"mode": "Default"}})
    await client.send_audio(AUDIO)
    await client.send_json({"cmd": "stop", "session": "r1"})
    final = await client.recv_event("final")
    assert final["text"].startswith("Local:") and final["cleanup_applied"] is True
    client.close()


# ---- commands ----

async def test_detect_command(engine, monkeypatch):
    eng, sock = engine

    async def detect():
        return {"ollama": {"available": True, "models": [{"name": "m:cloud", "cloud": True, "size": 1}],
                           "recommended": "m:cloud"}, "clis": [{"name": "pi", "path": "/x/pi"}]}
    eng.remote.detect = detect
    client = await connect(sock)
    await client.recv_event("ready")
    await client.send_json({"cmd": "detect_cleanup_backends", "id": "d1"})
    reply = await client.recv_event("cleanup_backends")
    assert reply["id"] == "d1" and reply["ollama"]["recommended"] == "m:cloud"
    assert reply["clis"] == [{"name": "pi", "path": "/x/pi"}]
    client.close()


async def test_benchmark_command_times_a_backend_without_changing_settings(engine):
    eng, sock = engine
    calls = []
    stub_remote(eng, RemoteResult("So I was thinking.", True, 640), calls)

    async def ollama_model(configured, allow_cloud=False):
        assert allow_cloud
        return configured or "picked:cloud", True
    eng.remote.ollama_model = ollama_model
    eng.cleanup = LocalCleanup()
    client = await connect(sock)
    await client.recv_event("ready")

    await client.send_json({"cmd": "benchmark_cleanup", "id": "b1", "backend": "ollama", "model": ""})
    reply = await client.recv_event("cleanup_benchmark")
    assert (reply["id"], reply["backend"], reply["model"]) == ("b1", "ollama", "picked:cloud")
    assert (reply["ok"], reply["ms"], reply["text"], reply["error"]) == (True, 640, "So I was thinking.", None)
    assert calls[0][3] == remote_cleanup.BENCHMARK_SAMPLE and calls[0][1] == "picked:cloud"

    await client.send_json({"cmd": "benchmark_cleanup", "id": "b2", "backend": "local"})
    reply = await client.recv_event("cleanup_benchmark")
    assert reply["backend"] == "local" and reply["ok"] is True
    assert reply["text"].startswith("Local:") and reply["ms"] >= 0

    stub_remote(eng, RemoteResult("", False, 12000, "timeout"))
    await client.send_json({"cmd": "benchmark_cleanup", "id": "b3", "backend": "cli", "model": "claude",
                            "text": "my own sample"})
    reply = await client.recv_event("cleanup_benchmark")
    assert (reply["ok"], reply["error"], reply["text"], reply["ms"]) == (False, "timeout", "", 12000)
    assert eng.config.cleanup_backend == "local"
    client.close()


@pytest.mark.parametrize("phrase", ["10x", "check again", "हाँ", "检查"])
def test_cleanup_rejects_new_loops_even_in_rewrite_mode(phrase):
    from velora_engine.cleanup import check_divergence
    from velora_engine.formatting import rewrite_guard

    # The model reused an allowed word in place of the second half of a
    # long take. Both the vocabulary and the total length still looked fine.
    source = f"We want {phrase}. " + LONG
    loop = f"We want {phrase}, " + ", ".join([phrase] * 9) + "."
    for guard in (check_divergence, rewrite_guard):
        assert guard(source, loop) == "repetition"
        assert guard(loop, loop) is None
        for genuine in ("very very good", "10x 10x", "100, 100", "go now, go now"):
            assert guard(genuine, genuine) is None


async def test_ollama_loop_retries_from_the_whole_source(engine):
    eng, _ = engine
    eng.config.data.update(cleanup_backend="ollama", cleanup_ollama_model="local-test")
    prefix = "We want a 10x speedup and we should test the change with actual recordings. "
    source = prefix + "Please preserve the rest of this take including the final instruction."
    bad = prefix + ", ".join(["10x"] * 15) + "."
    stub_remote(eng, RemoteResult(bad, True, 420))
    eng.cleanup = LocalCleanup()
    text, _, _, applied, reason = await eng._apply_formatting(source, None, None, "Agent")
    assert reason != "ollama" and applied
    assert eng.cleanup.calls == [source]
    assert text.count("10x") == 1 and text.endswith("final instruction.")
