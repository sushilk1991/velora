"""Modes v2: the mode-file fields added in 0.44 and their upgrade path."""

import json

import pytest

from velora_engine import formatting
from velora_engine.config import (
    Config, Mode, _BUILTIN_MODES_REV, normalize_site_rule, site_rule_matches,
)
from velora_engine.formatting import resolve_mode, run_gate
from velora_engine.native_contract import build_native_context

LONG = ("so i was thinking that we should really ship the new update on friday "
        "and then tell the whole team about what changed in it")


@pytest.fixture
def config(home):
    return Config(home)


# ---- schema ----

def test_a_mode_file_from_before_v2_loads_unchanged():
    old = {"name": "Standup", "prompt": "Bullets.", "formatting": "light",
           "apps": ["com.tinyspeck.slackmacgap"], "sites": ["gmail"],
           "vocabulary": ["Velora"], "replacements": {"valora": "Velora"}}
    mode = Mode.from_dict(old)
    assert (mode.kind, mode.tone, mode.options, mode.examples) == ("custom", "neutral", {}, [])
    assert (mode.context_active_app, mode.context_selection, mode.context_clipboard) == (True, False, False)
    assert (mode.shortcut, mode.auto_send, mode.icon) == (None, False, None)
    assert mode.sites == ["gmail"] and mode.replacements == {"valora": "Velora"}


def test_built_in_names_get_their_kind_without_a_kind_field():
    kinds = {name: Mode.from_dict({"name": name}).kind
             for name in ("Default", "Message", "Email", "Note", "Code", "Terminal", "Raw", "Mine")}
    assert kinds == {"Default": "default", "Message": "message", "Email": "email", "Note": "note",
                     "Code": "code", "Terminal": "code", "Raw": "raw", "Mine": "custom"}


def test_v2_fields_round_trip():
    mode = Mode.from_dict({
        "name": "Prompts", "kind": "agent", "icon": "sparkles", "tone": "formal",
        "options": {"instruction": True, "exact_identifiers": False},
        "examples": [{"input": "fix the the bug", "output": "Fix the bug."}],
        "context_active_app": False, "context_selection": True, "context_clipboard": True,
        "shortcut": "ctrl+1", "auto_send": True,
        "sites": ["https://www.Claude.ai/", "github.com/pulls?q=x"],
    })
    assert mode.kind == "agent" and mode.tone == "formal" and mode.icon == "sparkles"
    assert mode.option("instruction") and not mode.option("exact_identifiers")
    assert mode.examples == [("fix the the bug", "Fix the bug.")]
    assert (mode.context_active_app, mode.context_selection, mode.context_clipboard) == (False, True, True)
    assert mode.shortcut == "ctrl+1" and mode.auto_send is True
    assert mode.sites == ["claude.ai", "github.com/pulls"]


# ---- website rules ----

@pytest.mark.parametrize("raw, rule", [
    ("https://www.Claude.ai/", "claude.ai"), ("X.com", "x.com"),
    ("http://github.com/pulls?state=open#top", "github.com/pulls"),
    ("gmail", "gmail"), ("  figma  ", "figma"),
])
def test_site_rules_are_normalized(raw, rule):
    assert normalize_site_rule(raw) == rule


@pytest.mark.parametrize("rule, slug, url, expected", [
    ("claude.ai", None, "https://claude.ai/chat/1", True),
    ("x.com", None, "https://www.netflix.com/browse", False),   # not a substring match
    ("x.com", None, "https://mobile.x.com/home", True),         # subdomain
    ("github.com/pulls", None, "https://github.com/pulls/assigned", True),
    ("github.com/pulls", None, "https://github.com/issues", False),
    ("figma", None, "https://www.figma.com/file/1", True),       # bare word in the host
    ("gmail", "gmail", None, True),                              # legacy slug, no URL
    ("gmail", "docs", "https://docs.google.com/document", False),
    ("claude.ai", None, None, False),
])
def test_site_rule_matching(rule, slug, url, expected):
    assert site_rule_matches(rule, slug, url) is expected


def test_the_most_specific_site_rule_wins_and_sites_beat_apps(config):
    config.modes["pulls"] = Mode.from_dict({"name": "Pulls", "sites": ["github.com/pulls"]})
    config.modes["hub"] = Mode.from_dict({"name": "Hub", "sites": ["github.com"]})
    config.modes["browser"] = Mode.from_dict({"name": "Browser", "apps": ["com.google.Chrome"]})

    def mode(url):
        return resolve_mode(config, "com.google.Chrome", None, [{"type": "url", "value": url}]).name

    assert mode("https://github.com/pulls/review-requested") == "Pulls"
    assert mode("https://github.com/sushil/repo") == "Hub"
    assert mode("https://example.com") == "Browser"
    # An explicit pick still beats every rule.
    assert resolve_mode(config, "com.google.Chrome", "Note",
                        [{"type": "url", "value": "https://github.com/pulls"}]).name == "Note"


def test_start_context_url_reaches_the_gate(config):
    entities = formatting.context_entities({"url": "https://claude.ai/new", "entities": []})
    gate = run_gate(LONG, config, bundle_id="com.google.Chrome", entities=entities)
    assert gate.mode.name == "Agent"


# ---- built-in Agent mode and the upgrade ----

def test_fresh_install_has_agent_bound_to_agent_apps_and_sites(config):
    agent = config.mode_by_name("Agent")
    assert agent.kind == "agent" and agent.formatting == "full"
    for bundle in ("com.superlogical.rex", "com.stablyai.orca", "com.mitchellh.ghostty",
                   "com.apple.Terminal", "com.google.antigravity", "dev.zed.Zed"):
        assert resolve_mode(config, bundle, None).name == "Agent", bundle
    for url in ("https://claude.ai/new", "https://chatgpt.com/c/1"):
        assert resolve_mode(config, "com.apple.Safari", None,
                            [{"type": "url", "value": url}]).name == "Agent"
    assert json.loads(config.config_path.read_text())["builtin_modes_rev"] == _BUILTIN_MODES_REV


def test_upgrade_moves_apps_out_of_untouched_built_ins_only(home):
    config = Config(home)
    modes = config.modes_dir
    # Put the install back to what 0.43 shipped: no Agent, Terminal and Code
    # still holding the apps, the revision marker one behind.
    (modes / "agent.json").unlink()
    from velora_engine.config import _BUILTIN_MODE_SUPERSEDED
    (modes / "terminal.json").write_text(json.dumps(_BUILTIN_MODE_SUPERSEDED["terminal.json"][-1]))
    custom_code = dict(_BUILTIN_MODE_SUPERSEDED["code.json"][-1], prompt="My own code prompt.")
    (modes / "code.json").write_text(json.dumps(custom_code))
    data = json.loads(config.config_path.read_text())
    data["builtin_modes_rev"] = _BUILTIN_MODES_REV - 1
    config.config_path.write_text(json.dumps(data))

    upgraded = Config(home)

    # The untouched Terminal file was refreshed, so Agent takes its apps.
    assert resolve_mode(upgraded, "com.mitchellh.ghostty", None).name == "Agent"
    assert resolve_mode(upgraded, "com.apple.Terminal", None).name == "Agent"
    # The customized Code file is the user's: it keeps Zed, and Agent's copy
    # of that claim is dropped rather than left to fight it.
    assert upgraded.mode_by_name("Code").prompt == "My own code prompt."
    assert resolve_mode(upgraded, "dev.zed.Zed", None).name == "Code"
    assert "dev.zed.Zed" not in upgraded.mode_by_name("Agent").apps


def test_a_user_mode_keeps_an_app_that_agent_would_claim(home):
    config = Config(home)
    (config.modes_dir / "agent.json").unlink()
    (config.modes_dir / "rex-notes.json").write_text(json.dumps(
        {"name": "Rex notes", "apps": ["com.superlogical.rex"], "sites": ["claude.ai"]}))
    upgraded = Config(home)
    assert resolve_mode(upgraded, "com.superlogical.rex", None).name == "Rex notes"
    agent = upgraded.mode_by_name("Agent")
    assert "com.superlogical.rex" not in agent.apps and "claude.ai" not in agent.sites


# ---- prompt: tone, switches, examples, context ----

def test_tone_and_switches_reach_the_prompt(config):
    plain = run_gate(LONG, config, explicit_mode="Default").system_prompt
    config.modes["default"].tone = "formal"
    config.modes["default"].options = {"literal_symbols": True}
    styled = run_gate(LONG, config, explicit_mode="Default").system_prompt
    assert styled != plain
    for text in formatting._style_parts(config.modes["default"]):  # noqa: SLF001
        assert text in styled and text not in plain


def test_examples_ride_as_prior_turns_and_allow_rewording(config):
    gate = run_gate(LONG, config, explicit_mode="Default")
    assert gate.examples == () and gate.rewrite is False
    config.modes["default"].examples = [("hey can you send it", "Could you please send it?")]
    gate = run_gate(LONG, config, explicit_mode="Default")
    assert gate.examples == (("hey can you send it", "Could you please send it?"),)
    assert gate.rewrite is True


def test_a_mode_with_cleanup_off_ignores_tone_and_examples(config):
    config.modes["raw"].tone = "formal"
    config.modes["raw"].examples = [("a", "b")]
    gate = run_gate(LONG, config, explicit_mode="Raw")
    assert gate.use_llm is False and gate.rewrite is False and gate.text == LONG


def test_selection_and_clipboard_are_included_only_when_the_mode_asks(config):
    entities = formatting.context_entities({
        "selection": "The Q3 launch slipped to November.", "clipboard": "INV-2231", "entities": []})
    off = run_gate(LONG, config, explicit_mode="Default", app_name="Notes", entities=entities)
    assert "INV-2231" not in off.system_prompt and "Q3 launch" not in off.system_prompt
    assert off.context_used == ("app",)

    config.modes["default"].context_selection = True
    config.modes["default"].context_clipboard = True
    on = run_gate(LONG, config, explicit_mode="Default", app_name="Notes", entities=entities)
    assert "INV-2231" in on.system_prompt and "Q3 launch slipped" in on.system_prompt
    assert on.context_used == ("app", "selection", "clipboard")

    config.modes["default"].context_active_app = False
    hidden = run_gate(LONG, config, explicit_mode="Default", app_name="Notes", entities=entities)
    assert hidden.context_used == ("selection", "clipboard")
    assert "Notes" not in hidden.system_prompt.replace("INV-2231", "")


def test_reference_text_is_bounded(config):
    config.modes["default"].context_clipboard = True
    entities = formatting.context_entities({"clipboard": "x" * 50_000, "entities": []})
    gate = run_gate(LONG, config, explicit_mode="Default", entities=entities)
    assert "x" * formatting.MAX_REFERENCE_CHARS in gate.system_prompt
    assert "x" * (formatting.MAX_REFERENCE_CHARS + 1) not in gate.system_prompt


@pytest.mark.parametrize("source, output, tripped", [
    ("please send the report to the team by friday", "Please send the report to the team by Friday.", False),
    ("please send the report to the team by friday", "Sure! " + "Here is a much longer answer. " * 6, True),
    ("please send the report to the team by friday and copy priya", "Report.", True),
    ("ok", "Okay, that works for me and the team.", False),   # too short to judge
])
def test_rewrite_guard_bounds_length(source, output, tripped):
    assert bool(formatting.rewrite_guard(source, output)) is tripped


# ---- Agent in a terminal keeps the command contract ----

def test_agent_in_a_terminal_leaves_a_short_command_alone(config):
    gate = run_gate("git rebase dash dash interactive", config, bundle_id="com.mitchellh.ghostty")
    assert gate.mode.name == "Agent" and gate.use_llm is False
    assert gate.text == "git rebase dash dash interactive"


def test_agent_in_a_terminal_cleans_prose_with_command_safety(config):
    gate = run_gate(LONG, config, bundle_id="com.superlogical.rex")
    assert gate.mode.name == "Agent" and gate.use_llm is True
    assert gate.reason == "smart_terminal"
    assert formatting.SMART_TERMINAL_PROMPT in gate.system_prompt


def test_agent_in_a_chat_app_is_ordinary_cleanup(config):
    gate = run_gate(LONG, config, bundle_id="com.anthropic.claudefordesktop")
    assert gate.mode.name == "Agent" and gate.use_llm is True and gate.reason == "llm"
    assert gate.rewrite is False  # keeps the speaker's words: the copy guard stays on


def test_agent_in_a_code_editor_keeps_a_short_line_free_of_a_trailing_period(config):
    # Zed moved from Code to Agent: a dictated command must not gain a period.
    gate = run_gate("git status", config, bundle_id="dev.zed.Zed")
    assert gate.mode.name == "Agent" and gate.category == "code"
    assert formatting.postprocess("git status.", gate) == "git status"
    assert formatting.postprocess("make test now", gate) == "make test now"
    prompt = run_gate(LONG, config, bundle_id="dev.zed.Zed")
    assert formatting.postprocess(LONG, prompt).endswith(".")       # a prompt is prose
    chat = run_gate("thanks that works", config, bundle_id="com.anthropic.claudefordesktop")
    assert formatting.postprocess("Thanks, that works", chat) == "Thanks, that works."


# ---- the on-device student only sees what it was trained on ----

def test_native_student_declines_v2_features(config):
    def eligible(**changes):
        mode = config.modes["default"]
        for key, value in changes.items():
            setattr(mode, key, value)
        gate = run_gate(LONG, config, explicit_mode="Default", app_name="Notes",
                        entities=formatting.context_entities({"clipboard": "INV-1", "entities": []}))
        result = build_native_context(gate, config, LONG, app_name="Notes", entities=[])
        for key in changes:
            setattr(mode, key, getattr(Mode(name="x"), key))
        return result is not None

    assert eligible()
    assert not eligible(tone="formal")
    assert not eligible(options={"literal_symbols": True})
    assert not eligible(examples=[("a b c", "A, b, c.")])
    assert not eligible(context_clipboard=True)
    agent = run_gate(LONG, config, bundle_id="com.anthropic.claudefordesktop")
    assert build_native_context(agent, config, LONG, app_name="Claude", entities=[]) is None
