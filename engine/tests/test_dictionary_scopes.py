"""The Dictionary end to end: global and per-mode words and replacements,
before the model, after the model, and on every path that skips the model."""

# ruff: noqa: F811 — imported pytest fixture shares its argument name

import pytest

from test_server import AUDIO, connect, engine  # noqa: F401
from velora_engine import formatting
from velora_engine.cleanup import CleanupResult
from velora_engine.config import Config
from velora_engine.formatting import apply_replacements, postprocess, protect_spellings, run_gate

LONG = ("so i was thinking that we should open cloud code tomorrow morning "
        "and then check what changed in the valora repo before the standup")


@pytest.fixture
def config(home):
    config = Config(home)
    config.data["replacements"] = {"cloud code": "Claude Code", "valora": "Velora"}
    config.data["vocabulary"] = ["Velora"]
    config.data["mode_vocabulary"] = {"agent": ["Rex", "Orca"]}
    config.data["mode_replacements"] = {"agent": {"racks": "Rex", "cloud code": "Claude Code CLI"}}
    return config


# ---- matching ----

RULES = {"cloud code": "Claude Code", "valora": "Velora", "npm": "npm", "new york": "NYC"}


@pytest.mark.parametrize("heard, written", [
    ("open cloud code now", "open Claude Code now"),
    ("open Cloud Code now", "open Claude Code now"),            # any casing
    ("open CLOUD CODE now", "open Claude Code now"),
    ("open cloud-code now", "open Claude Code now"),            # hyphen as heard
    ("open cloud  code now", "open Claude Code now"),           # doubled space
    ("cloud code, please", "Claude Code, please"),              # punctuation after
    ("(cloud code)", "(Claude Code)"),
    ("valora's build", "Velora's build"),                       # possessive
    ("cloud coder and valorant", "cloud coder and valorant"),   # whole words only
    ("subcloud code", "subcloud code"),
    ("I use NPM daily", "I use npm daily"),                     # written form wins over caps
    ("Npm is fine", "Npm is fine"),                             # sentence start keeps its capital
    ("fly to new york", "fly to NYC"),
])
def test_replacements_match_whole_words_in_any_casing(heard, written):
    assert apply_replacements(heard, RULES) == written


def test_the_longest_rule_wins_an_overlap():
    rules = {"cloud": "Cloud", "cloud code": "Claude Code", "cloud code cli": "Claude Code CLI"}
    assert apply_replacements("run cloud code cli then cloud code then cloud", rules) == (
        "run Claude Code CLI then Claude Code then Cloud")


def test_a_replacement_is_not_reapplied_to_its_own_output():
    assert apply_replacements("ping a b", {"a": "b", "b": "c"}) == "ping b c"


def test_protect_spellings_restores_only_what_a_rule_wrote():
    assert protect_spellings("Open Claude code and claude Code.", ("Claude Code",)) == (
        "Open Claude Code and Claude Code.")
    # A lowercase written form is not a casing to protect: sentence case stands.
    assert protect_spellings("Npm is fine.", ("npm",)) == "Npm is fine."
    # Nothing fired, nothing touched.
    assert protect_spellings("the cloud code", ()) == "the cloud code"


# ---- scopes ----

def test_mode_scope_applies_only_in_that_mode(config):
    default = config.mode_by_name("Default")
    agent = config.mode_by_name("Agent")
    assert config.replacements_for(default) == {"cloud code": "Claude Code", "valora": "Velora"}
    assert config.replacements_for(agent) == {
        "valora": "Velora", "racks": "Rex", "cloud code": "Claude Code CLI"}  # mode rule wins
    assert config.replacements_for(None) == config.replacements_for(default)
    assert "Rex" not in config.vocabulary_for(default)
    assert config.vocabulary_for(agent)[:3] == ["Velora", "Rex", "Orca"]
    assert config.replacement_scopes(agent) == {
        "valora": "global", "racks": "agent", "cloud code": "agent"}


def test_scope_keys_ignore_case_and_bad_data_is_ignored(config):
    config.data["mode_replacements"] = {"agent": ["not", "a", "table"], "note": {"x": 3}}
    config.data["mode_vocabulary"] = {"agent": "Rex"}
    agent = config.mode_by_name("AGENT")
    assert config.replacements_for(agent) == {"cloud code": "Claude Code", "valora": "Velora"}
    assert config.mode_vocabulary(agent) == []
    assert config.mode_replacements(config.mode_by_name("Note")) == {}


def test_a_mode_files_own_pairs_still_apply(config):
    config.modes["note"].replacements = {"standup": "stand-up"}
    config.modes["note"].vocabulary = ["Priya"]
    note = config.mode_by_name("Note")
    assert config.replacements_for(note)["standup"] == "stand-up"
    assert "Priya" in config.vocabulary_for(note)


# ---- before the model ----

def test_the_model_reads_the_corrected_words(config):
    gate = run_gate(LONG, config, explicit_mode="Default")
    assert gate.use_llm is True
    assert "Claude Code" in gate.text and "Velora" in gate.text
    assert "cloud code" not in gate.text and "valora" not in gate.text
    assert set(gate.fired) == {("cloud code", "Claude Code"), ("valora", "Velora")}


def test_the_active_modes_rule_is_the_one_applied_before_the_model(config):
    gate = run_gate(LONG + " and ask racks", config, explicit_mode="Agent")
    assert "Claude Code CLI" in gate.text and gate.text.endswith("ask Rex")
    assert "Rex" not in run_gate(LONG + " and ask racks", config, explicit_mode="Default").text


def test_scoped_vocabulary_reaches_the_cleanup_prompt_only_in_its_mode(config):
    assert "Orca" in run_gate(LONG, config, explicit_mode="Agent").system_prompt
    assert "Orca" not in run_gate(LONG, config, explicit_mode="Default").system_prompt
    assert "Orca" in formatting.cleanup_vocabulary(config, config.mode_by_name("Agent"), None)


# ---- after the model ----

def test_a_model_that_undoes_the_spelling_is_corrected(config):
    gate = run_gate(LONG, config, explicit_mode="Default")
    drifted = "So I was thinking we should open Claude code tomorrow and check the valora repo."
    assert postprocess(drifted, gate) == (
        "So I was thinking we should open Claude Code tomorrow and check the Velora repo.")


# ---- paths with no model ----

def test_replacements_apply_when_cleanup_is_turned_off(config):
    config.data["cleanup_enabled"] = False
    gate = run_gate("open cloud code in valora", config, explicit_mode="Default")
    assert gate.use_llm is False
    assert gate.text == "open Claude Code in Velora"


def test_replacements_apply_in_a_mode_with_cleanup_off(config):
    assert run_gate("open cloud code", config, explicit_mode="Raw").text == "open Claude Code"


COMMANDS = ("git status", "cd valora", "open valora", "npm run valora --watch", "valora",
            "pytest valora", "ollama run cloud code", "adb shell valora", "git commit valora")


@pytest.mark.parametrize("bundle", ["com.googlecode.iterm2", "com.apple.Terminal", "com.superlogical.rex"])
@pytest.mark.parametrize("cleanup_enabled", [True, False])
def test_a_command_line_in_a_terminal_is_never_rewritten(config, bundle, cleanup_enabled):
    # Terminal mode and Agent-in-a-terminal alike, with cleanup on or off:
    # no allowlist of commands decides this, the terminal does.
    config.data["cleanup_enabled"] = cleanup_enabled
    config.data["replacements"].update({"git": "GIT", "cloud": "Claude"})
    for command in COMMANDS:
        gate = run_gate(command, config, bundle_id=bundle)
        assert gate.use_llm is False and gate.text == command, (bundle, command)
        assert postprocess(gate.text, gate).rstrip(".") == command or not cleanup_enabled


def test_prose_in_a_terminal_still_gets_replacements(config):
    prose = "please open cloud code and fix the valora build"
    gate = run_gate(prose, config, bundle_id="com.googlecode.iterm2")
    assert gate.use_llm is True and gate.reason == "smart_terminal"
    assert gate.text == "please open Claude Code and fix the Velora build"
    config.data["cleanup_enabled"] = False
    assert run_gate(prose, config, bundle_id="com.googlecode.iterm2").text == (
        "please open Claude Code and fix the Velora build")


@pytest.mark.parametrize("rules, heard, wanted", [
    ({"ana": "Ana Smith"}, "ask ana about the plan", "ask Ana Smith about the plan"),
    ({"claude": "Claude Code"}, "open claude now", "open Claude Code now"),
    ({"c++": "C++ lang"}, "i write c++ daily", "i write C++ lang daily"),
    ({"a": "b", "b": "c"}, "ping a b", "ping b c"),                       # no chaining
    ({"ana": "Ana Smith"}, "ask ana smith about it", "ask Ana Smith about it"),
])
def test_rules_apply_once_across_the_before_and_after_passes(config, rules, heard, wanted):
    config.data["replacements"] = rules
    config.data["mode_replacements"] = {}
    filler = " and then we should all talk about what happens next week in the office"
    gate = run_gate(heard + filler, config, explicit_mode="Default")
    assert gate.use_llm is True and gate.text == wanted + filler
    # A model that copies its input must not have the rules fire on it again.
    assert postprocess(gate.text, gate) == wanted + filler + "."
    # The model-free path (cleanup off) is one pass too.
    config.data["cleanup_enabled"] = False
    off = run_gate(heard, config, explicit_mode="Default")
    assert postprocess(off.text, off).rstrip(".") == wanted


def test_deterministic_fallback_still_applies_replacements(config):
    # The model failed or was refused: the raw words go through the
    # model-free cleanup and still come out corrected.
    gate = run_gate(LONG, config, explicit_mode="Default")
    assert "Claude Code" in postprocess(LONG, gate) and "Velora" in postprocess(LONG, gate)


# ---- the live tester ----

def test_test_dictionary_reports_before_after_and_scopes(config):
    report = formatting.test_dictionary(config, "ask racks to open cloud code in valora", "Agent")
    assert report["before"] == "ask racks to open cloud code in valora"
    assert report["after"] == "ask Rex to open Claude Code CLI in Velora"
    assert report["mode"] == "Agent"
    assert {(rule["heard"], rule["written"], rule["scope"]) for rule in report["rules"]} == {
        ("racks", "Rex", "agent"), ("cloud code", "Claude Code CLI", "agent"),
        ("valora", "Velora", "global")}
    assert "Orca" in report["vocabulary"]

    everywhere = formatting.test_dictionary(config, "ask racks to open cloud code", None)
    assert everywhere["after"] == "ask racks to open Claude Code" and everywhere["mode"] is None


# ---- speech recognition ----

def test_scoped_words_bias_every_speech_model(engine):
    eng, _ = engine
    eng.config.data["vocabulary"] = ["Velora"]
    eng.config.data["mode_vocabulary"] = {"agent": ["Rex", "Orca"]}
    agent, default = eng.config.mode_by_name("Agent"), eng.config.mode_by_name("Default")
    # Qwen3-ASR hotwords.
    assert {"Velora", "Rex", "Orca"} <= set(eng._session_hotwords(eng.config, agent, None))
    assert "Rex" not in eng._session_hotwords(eng.config, default, None)
    # Whisper and Parakeet glossary prompt.
    assert "Rex" in eng._glossary(None, agent) and "Orca" in eng._glossary(None, agent)
    assert "Rex" not in (eng._glossary(None, default) or "")


# ---- over the socket ----

class EchoCleanup:
    """A model that copies its input and lower-cases one protected name."""
    loaded = True

    def __init__(self):
        self.calls = []

    async def cleanup(self, raw, prompt, **kwargs):
        self.calls.append((raw, prompt, kwargs))
        return CleanupResult(raw.replace("Claude Code", "Claude code") + ".", True, 5)


@pytest.mark.parametrize("stt_model", [
    "mlx-community/Qwen3-ASR-1.7B-8bit", "mlx-community/parakeet-tdt-0.6b-v3",
    "mlx-community/whisper-large-v3-turbo",
])
async def test_a_dictation_is_corrected_before_and_after_the_model(engine, monkeypatch, stt_model):
    eng, sock = engine
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", LONG)
    eng.config.data.update(stt_model=stt_model,
                           replacements={"cloud code": "Claude Code", "valora": "Velora"})
    eng.cleanup = EchoCleanup()
    client = await connect(sock)
    await client.recv_event("ready")
    await client.send_json({"cmd": "start", "session": "d1", "context": {"mode": "Default"}})
    await client.send_audio(AUDIO)
    await client.send_json({"cmd": "stop", "session": "d1"})
    final = await client.recv_event("final")
    assert "Claude Code" in final["text"] and "Velora" in final["text"]
    assert "cloud code" not in final["text"].lower().replace("claude code", "")
    assert eng.cleanup.calls and "Claude Code" in eng.cleanup.calls[-1][0]   # before the model
    client.close()


async def test_test_dictionary_command(engine):
    eng, sock = engine
    eng.config.data["replacements"] = {"valora": "Velora"}
    eng.config.data["mode_replacements"] = {"agent": {"racks": "Rex"}}
    client = await connect(sock)
    await client.recv_event("ready")
    await client.send_json({"cmd": "test_dictionary", "id": "t1",
                            "text": "racks builds valora", "mode": "Agent"})
    reply = await client.recv_event("dictionary_tested")
    assert reply["id"] == "t1" and reply["after"] == "Rex builds Velora"
    assert [rule["scope"] for rule in reply["rules"]] == ["agent", "global"]
    await client.send_json({"cmd": "test_dictionary", "id": "t2", "text": "racks builds valora"})
    assert (await client.recv_event("dictionary_tested"))["after"] == "racks builds Velora"
    client.close()


async def test_test_mode_previews_an_unsaved_mode(engine):
    _, sock = engine
    client = await connect(sock)
    await client.recv_event("ready")
    await client.send_json({
        "cmd": "test_mode", "request_id": "m1", "text": "hello work",
        "inline_mode": {"name": "Draft", "formatting": "off", "tone": "formal",
                        "examples": [{"input": "a", "output": "b"}],
                        "replacements": {"work": "Velora"}},
    })
    reply = await client.recv_event("text_formatted")
    assert reply["request_id"] == "m1" and reply["text"] == "hello Velora" and reply["mode"] == "Draft"
    client.close()


async def test_a_mode_picked_while_recording_is_the_mode_used(engine, monkeypatch):
    eng, sock = engine
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", "open cloud code")
    eng.config.data["replacements"] = {"cloud code": "Claude Code"}
    client = await connect(sock)
    await client.recv_event("ready")
    await client.send_json({"cmd": "start", "session": "o1", "context": {"mode": "Default"}})
    await client.send_audio(AUDIO)
    await client.send_json({"cmd": "stop", "session": "o1", "mode": "Raw"})
    final = await client.recv_event("final")
    assert final["mode"] == "Raw" and final["text"] == "open Claude Code"
    # An unknown name leaves the start-time mode in place.
    await client.send_json({"cmd": "start", "session": "o2", "context": {"mode": "Raw"}})
    await client.send_audio(AUDIO)
    await client.send_json({"cmd": "stop", "session": "o2", "mode": "No such mode"})
    assert (await client.recv_event("final"))["mode"] == "Raw"
    client.close()


async def test_final_reports_the_context_the_mode_used(engine, monkeypatch):
    eng, sock = engine
    monkeypatch.setenv("VELORA_FAKE_STT_TEXT", LONG)
    eng.cleanup = EchoCleanup()
    eng.config.modes["default"].context_clipboard = True
    client = await connect(sock)
    await client.recv_event("ready")
    await client.send_json({"cmd": "start", "session": "c1", "context": {
        "mode": "Default", "app_name": "Notes", "clipboard": "INV-2231", "selection": "unused"}})
    await client.send_audio(AUDIO)
    await client.send_json({"cmd": "stop", "session": "c1"})
    final = await client.recv_event("final")
    assert final["context_used"] == ["app", "clipboard"]
    assert "INV-2231" in eng.cleanup.calls[-1][1] and "unused" not in eng.cleanup.calls[-1][1]
    client.close()
