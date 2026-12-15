"""Render the exact production student request for a synthetic transcript.

Uses the engine source (run_gate -> build_native_context -> _student_user) with a
synthetic Config in a throwaway VELORA_HOME. No owner files are read.
"""
from __future__ import annotations

import json
import os
import sys
import tempfile
from pathlib import Path

ENGINE_SRC = Path(os.environ.get("VELORA_ENGINE_SRC", str(Path(__file__).resolve().parents[5] / "engine" / "src")))
sys.path.insert(0, str(ENGINE_SRC))
_HOME = Path(tempfile.mkdtemp(prefix="velora-v6-ctx-"))
os.environ["VELORA_HOME"] = str(_HOME)
os.environ.setdefault("VELORA_FAKE_STT", "1")

from velora_engine.config import Config  # noqa: E402
from velora_engine import formatting  # noqa: E402
from velora_engine.native_contract import build_native_context  # noqa: E402
from velora_engine.native_cleanup import SYSTEM_PROMPT, _student_user  # noqa: E402

_CONFIG = Config(home=_HOME)

# Public app identities only (bundle id, display name). Unknown bundles resolve to
# the default mode with "an application" context, like most desktop agent apps.
APPS = {
    "terminal": [("com.mitchellh.ghostty", "Ghostty"), ("com.googlecode.iterm2", "iTerm2"),
                 ("dev.warp.Warp-Stable", "Warp"), ("com.apple.Terminal", "Terminal"),
                 ("net.kovidgoyal.kitty", "kitty"), ("com.github.wez.wezterm", "WezTerm")],
    "code": [("com.todesktop.230313mzl4w4u92", "Cursor"), ("com.microsoft.VSCode", "Code"),
             ("dev.zed.Zed", "Zed"), ("com.exafunction.windsurf", "Windsurf")],
    "chat": [("com.tinyspeck.slackmacgap", "Slack"), ("ru.keepcoder.Telegram", "Telegram"),
             ("net.whatsapp.WhatsApp", "WhatsApp"), ("com.hnc.Discord", "Discord")],
    "browser": [("com.google.Chrome", "Google Chrome"), ("com.apple.Safari", "Safari"),
                ("company.thebrowser.Browser", "Arc"), ("company.thebrowser.dia", "Dia")],
    "notes": [("com.apple.Notes", "Notes"), ("md.obsidian", "Obsidian"), ("notion.id", "Notion")],
    "email": [("com.apple.mail", "Mail"), ("com.readdle.SparkDesktop", "Spark")],
    "app": [("com.openai.chat", "ChatGPT"), ("com.anthropic.claudefordesktop", "Claude"),
            ("com.linear", "Linear"), ("com.raycast.macos", "Raycast"),
            ("app.conductor.desktop", "Conductor"), ("dev.agentdeck.app", "AgentDeck"),
            ("com.taskpilot.mac", "TaskPilot"), ("io.devboard.app", "Devboard")],
}


def render(raw: str, *, bundle_id: str | None, app_name: str | None, language: str = "auto",
           vocabulary: list[str] | None = None, soft: dict[str, str] | None = None,
           romanize_output: bool = False, auto_punctuation: bool = True):
    """Return (transcript_sent, context, user_content) or None when production
    would not use the student contract for this input."""
    cfg = _CONFIG
    cfg.data["language"] = language
    cfg.data["vocabulary"] = list(vocabulary or [])
    cfg.data["romanize_output"] = bool(romanize_output)
    cfg.data["auto_punctuation"] = bool(auto_punctuation)
    cfg._learned_vocab = []
    cfg._auto_vocab = []
    cfg._learned_soft = dict(soft or {})
    gate = formatting.run_gate(raw, cfg, bundle_id=bundle_id, app_name=app_name, explicit_mode=None)
    if not gate.use_llm:
        return None
    ctx = build_native_context(gate, cfg, raw, app_name=app_name, entities=None)
    if ctx is None:
        return None
    sent = gate.text if gate.romanize else formatting.encode_breaks(gate.text)
    return sent, ctx, _student_user(ctx, sent), gate.reason


def system_prompt() -> str:
    return SYSTEM_PROMPT


if __name__ == "__main__":
    out = render("so can you update the readme and then ah run the tests once and tell me what all failed",
                 bundle_id="com.mitchellh.ghostty", app_name="Ghostty",
                 vocabulary=["Kubernetes", "Supabase"], soft={"jason": "JSON"})
    print(json.dumps(out, ensure_ascii=False, indent=1))
