"""Config + mode files shared with the Swift app via ~/.velora/.

- ~/.velora/config.json  — active models, cleanup on/off, default mode.
- ~/.velora/modes/*.json — mode files (built-ins written on first run, user-editable).

`VELORA_HOME` env var overrides ~/.velora (used by tests).
"""

from __future__ import annotations

import importlib.resources
import fcntl
import json
import logging
import os
import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .models import NATIVE_LFM3_MODEL, REMOVED_STT_MODELS, SUPERSEDED_STT_MODELS

log = logging.getLogger("velora.config")

DEFAULT_STT_MODEL = "mlx-community/Qwen3-ASR-1.7B-4bit"
# LFM3 Fast (native Q4_K_M): ~2 GB RAM and several times faster than the
# Qwen3.5-4B MLX models, which stay selectable as Max Accuracy options.
# Only new configs take this default; a saved cleanup_model is never rewritten.
DEFAULT_CLEANUP_MODEL = NATIVE_LFM3_MODEL

DEFAULT_CONFIG: dict[str, Any] = {
    "stt_model": DEFAULT_STT_MODEL,
    # Dictation language scope picked at onboarding: "multilingual" (the
    # historical default) or "english". Drives the recommended STT model;
    # see models.recommended_stt_model.
    "language_scope": "multilingual",
    "cleanup_model": DEFAULT_CLEANUP_MODEL,
    "cleanup_enabled": True,
    "remove_hesitations": False,
    "follow_keyboard_language": False,
    "keyboard_routes": {},
    "memory_policy": "automatic",
    "cleanup_idle_minutes": 5,
    "default_mode": "Default",
    "vocabulary": [],
    "replacements": {},
    "language": "auto",
    "auto_punctuation": True,
    # Romanize non-English (Devanagari/CJK/…) output into the Latin alphabet —
    # e.g. Hindi speech → natural Hinglish in English letters, not Devanagari.
    # Off by default; opt-in. Uses the multilingual cleanup LLM.
    "romanize_output": False,
    # Long prose dictated into a terminal (Claude Code, codex chats) gets LLM
    # cleanup instead of verbatim passthrough; short commands stay verbatim.
    "smart_terminal": True,
    # Clean whisper segments with the LLM DURING recording (smartness-v2 §2) so
    # long dictations stop blowing the cleanup budget; off → finalization runs
    # the whole-text cleanup without rendering provisional transcript text.
    "streaming_cleanup": True,
    # Idle vocabulary miner: the cleanup LLM extracts proper nouns/jargon from
    # recent dictation history while nothing else is happening, growing
    # ~/.velora/auto_learned.json (all local; smartness-v2 §4).
    "vocab_mining": True,
    "max_recording_s": 3600,
    # Audio archive: keep a clip of each dictation so it can be re-transcribed
    # later with a better model (history → reprocess). On by default (a core
    # feature); user-toggleable. Retained 6 months, total capped at 4 GB, and
    # stored 0600 under ~/.velora/audio — as private as the transcripts.
    "save_audio": True,
    "audio_retention_days": 180,
    "audio_max_mb": 4096,
    # Speech-region detection for meeting system audio (sherpa-onnx, ~46 MB of
    # ONNX models downloaded on first use, all local). Audio-only clusters have
    # no trustworthy identity, so transcript labels remain stable Me/Them.
    "meeting_diarization": True,
}

DEFAULT_MAX_RECORDING_S = 3600.0

VALID_FORMATTING = ("off", "light", "full")


def velora_home() -> Path:
    return Path(os.environ.get("VELORA_HOME", str(Path.home() / ".velora")))


_DICT_WORDS: frozenset[str] | None = None


def _is_dictionary_word(word: str) -> bool:
    """True when `word` is a real English word per the system word list
    (/usr/share/dict/words, present on every macOS). Used to demote legacy
    hard replacements whose wrong side is a real word — those must never be
    deterministic rewrites. Missing word list (CI/Linux) → False: the Swift
    app's spellchecker-based migration is the primary line anyway."""
    global _DICT_WORDS
    if _DICT_WORDS is None:
        try:
            _DICT_WORDS = frozenset(
                Path("/usr/share/dict/words").read_text().lower().split()
            )
        except OSError:
            _DICT_WORDS = frozenset()
    return word.lower() in _DICT_WORDS


# These slugs mirror the browser host/title evidence in ScreenContext.swift.
SITE_SLUGS = frozenset("gmail outlook proton fastmail superhuman hey zoho yahoo gdocs notion obsidian linear keep evernote onenote coda craft confluence slack discord whatsapp messenger telegram teams gchat instagram".split())
PROCESSING_STEPS = ("spoken_commands", "fillers", "punctuation", "replacements")
MAX_MODE_NAME_CHARS = 240


def normalize_site_slug(value: Any) -> str | None:
    """Accept only a recognized text slug from untrusted screen context."""
    if not isinstance(value, str):
        return None
    slug = value.strip().casefold()
    return slug if slug in SITE_SLUGS else None


def _mode_text(value: Any, maximum: int, label: str, *, nonempty: bool = False) -> str:
    # JSON Schema counts Unicode code points; Swift uses unicodeScalars.count.
    if (not isinstance(value, str) or len(value) > maximum
            or any(0xD800 <= ord(char) <= 0xDFFF for char in value)
            or (nonempty and not value.strip())):
        raise ValueError(f"{label} must be text{' with a nonempty value' if nonempty else ''}, at most {maximum} characters.")
    return value


def validate_mode_fields(value: Any) -> dict[str, Any]:
    """One allowlist and Unicode limits for disk, preview, and shared recipes."""
    if not isinstance(value, dict):
        raise ValueError("The mode must be a JSON object.")
    if set(value) - {"name", "prompt", "formatting", "apps", "sites", "steps", "vocabulary", "replacements"}:
        raise ValueError("The mode contains unsupported fields.")
    _mode_text(value.get("name"), MAX_MODE_NAME_CHARS, "Name", nonempty=True)
    _mode_text(value.get("prompt", ""), 12_000, "Instructions")
    if value.get("formatting", "full") not in VALID_FORMATTING:
        raise ValueError("Formatting must be off, light, or full.")
    for key, maximum in (("apps", 256), ("vocabulary", 200)):
        items = value.get(key, [])
        if not isinstance(items, list) or len(items) > 256:
            raise ValueError(f"{key.capitalize()} must contain at most 256 text entries.")
        for item in items:
            _mode_text(item, maximum, key.capitalize())
    replacements = value.get("replacements", {})
    if not isinstance(replacements, dict) or len(replacements) > 256:
        raise ValueError("Replacements must contain at most 256 text pairs.")
    for key, item in replacements.items():
        _mode_text(key, 200, "Replacement phrase", nonempty=True)
        _mode_text(item, 4_000, "Replacement text")
    sites = value.get("sites", [])
    if (not isinstance(sites, list) or any(not isinstance(site, str) or site not in SITE_SLUGS for site in sites)
            or len(sites) != len(set(sites))):
        raise ValueError("Sites must be a unique list of recognized site names.")
    if "steps" in value:
        steps = value["steps"]
        if (not isinstance(steps, list) or any(not isinstance(step, str) or step not in PROCESSING_STEPS for step in steps)
                or len(steps) != len(set(steps))):
            raise ValueError("Processing steps must be a unique ordered list of supported text rules.")
        if value.get("formatting", "full") == "off" or value["name"].strip().casefold() in {"raw", "code", "terminal"}:
            raise ValueError("Custom steps require light or full formatting in a prose mode. Raw, Code, and Terminal use their standard processing.")
    return value


@dataclass
class Mode:
    name: str
    prompt: str = ""
    formatting: str = "full"  # off | light | full
    apps: list[str] = field(default_factory=list)
    vocabulary: list[str] = field(default_factory=list)
    replacements: dict[str, str] = field(default_factory=dict)
    sites: list[str] = field(default_factory=list)
    # None preserves the existing formatter. An explicit list is model-free;
    # [] preserves recognizer text, apart from the established outer trim.
    steps: list[str] | None = None

    @classmethod
    def from_dict(cls, d: dict[str, Any]) -> "Mode":
        validate_mode_fields(d)
        apps: list[str] = []
        seen_apps: set[str] = set()
        for value in d.get("apps", []):
            identifier = value.strip()
            key = identifier.casefold()
            if not identifier or key in seen_apps:
                continue
            seen_apps.add(key)
            apps.append(identifier)
        return cls(
            name=d["name"].strip(), prompt=d.get("prompt", ""),
            formatting=d.get("formatting", "full"), apps=apps,
            vocabulary=list(d.get("vocabulary", [])),
            replacements=dict(d.get("replacements", {})),
            sites=list(d.get("sites", [])),
            steps=list(d["steps"]) if "steps" in d else None,
        )


# ---- built-in mode refresh history -----------------------------------------
#
# `_ensure_builtin_modes` never overwrites an installed mode file, so improved
# built-in prompts/app lists reach only fresh installs. `_refresh_builtin_modes`
# closes that gap under a hard rule: an installed file is rewritten ONLY when
# it parses semantically equal to a revision this repo previously shipped —
# any user edit, however small, blocks the refresh for that file forever.
#
# When a packaged built-in changes, add its OLD content here and bump
# _BUILTIN_MODES_REV.

_BUILTIN_MODES_REV = 3

_BUILTIN_MODE_SUPERSEDED: dict[str, tuple[dict[str, Any], ...]] = {
    "email.json": (
        {'name': 'Email',
         'prompt': 'The user is dictating an email. Use a professional but natural tone and keep the '
                   "user's wording. Structure the body into short paragraphs separated by blank lines "
                   "where the speech shifts topic. If the user dictates a greeting ('hi Priya', 'dear "
                   "team'), put it on its own line before the body. If they dictate a sign-off ('best "
                   "regards, Sushil'), put the sign-off on its own line at the end with the name on the "
                   'line below it. Never invent a greeting, sign-off, name, or subject the user did not '
                   'say. When the user enumerates several distinct points, requests, or questions, format '
                   'them as a short list.',
         'formatting': 'full',
         'apps': ['com.apple.mail',
                  'com.microsoft.Outlook',
                  'com.readdle.SparkDesktop',
                  'com.readdle.smartemail-Mac',
                  'com.mimestream.Mimestream'],
         'vocabulary': [],
         'replacements': {}},
        {
            "name": "Email",
            "prompt": (
                "The user is dictating an email. Use professional but natural "
                "tone. Structure into short paragraphs where the speech shifts "
                "topic. Keep any greeting or sign-off the user actually "
                "dictated; never invent one."
            ),
            "formatting": "full",
            "apps": [
                "com.apple.mail",
                "com.microsoft.Outlook",
                "com.readdle.SparkDesktop",
                "com.readdle.smartemail-Mac",
            ],
            "vocabulary": [],
            "replacements": {},
        },
    ),
    "message.json": (
        {
            "name": "Message",
            "prompt": (
                "The user is dictating a casual chat message. Keep it terse and "
                "conversational. Do not add greetings or sign-offs. Do not end a "
                "single short sentence with a period. Lowercase-style informality "
                "in the original should be preserved; do not make it formal."
            ),
            "formatting": "light",
            "apps": [
                "com.tinyspeck.slackmacgap",
                "com.apple.MobileSMS",
                "com.hnc.Discord",
                "ru.keepcoder.Telegram",
                "net.whatsapp.WhatsApp",
            ],
            "vocabulary": [],
            "replacements": {},
        },
    ),
    "note.json": (
        # v1 (first release through the Code/Terminal split).
        {
            "name": "Note",
            "prompt": (
                "The user is dictating a note. Markdown is allowed. Use a "
                "bulleted list ONLY when the speech clearly enumerates items "
                "(e.g. 'first... second...', 'one... two...'); otherwise keep "
                "prose. Paragraph breaks on topic shifts."
            ),
            "formatting": "full",
            "apps": [
                "com.apple.Notes",
                "md.obsidian",
                "notion.id",
                "net.shinyfrog.bear",
                "com.lukilabs.lukiapp",
            ],
            "vocabulary": [],
            "replacements": {},
        },
        # v2 (numbered-list guidance, original five apps).
        {
            "name": "Note",
            "prompt": (
                "The user is dictating a note. Markdown is allowed. Use a "
                "numbered list for ordered steps, priorities, or items "
                "explicitly counted with ordinals such as 'first... second... "
                "third...'. Use bullets only for a requested bullet list or a "
                "simple unsequenced collection. If the speaker explicitly asks "
                "for bare separate lines, do not add bullets or numbering. "
                "Otherwise keep prose. Add paragraph breaks on topic shifts."
            ),
            "formatting": "full",
            "apps": [
                "com.apple.Notes",
                "md.obsidian",
                "notion.id",
                "net.shinyfrog.bear",
                "com.lukilabs.lukiapp",
            ],
            "vocabulary": [],
            "replacements": {},
        },
    ),
    "code.json": (
        # v1 (pre-split: formatting off, terminals folded in) — also covered by
        # `_migrate_stale_builtins`, kept here so the ordering never matters.
        {
            "name": "Code",
            "prompt": "",
            "formatting": "off",
            "apps": [
                "com.microsoft.VSCode",
                "com.todesktop.230313mzl4w4u92",
                "com.apple.Terminal",
                "com.googlecode.iterm2",
                "com.mitchellh.ghostty",
                "dev.warp.Warp-Stable",
                "dev.zed.Zed",
            ],
            "vocabulary": [],
            "replacements": {},
        },
        # v2 (post-split, three editors).
        {
            "name": "Code",
            "prompt": (
                "The speaker is dictating into a code editor or terminal. Keep "
                "code VERBATIM: do not capitalize identifiers, keywords, "
                "commands, or flags, and never add a trailing period (it breaks "
                "shell commands). Preserve casing, symbols, and operators "
                "exactly. Convert a spoken symbol only when unmistakably "
                "intended — 'dash m' → '-m', an extension like 'main dot py' → "
                "'main.py'. Fix only obvious duplicate words and hesitation "
                "fillers. When unsure, output exactly what was said."
            ),
            "formatting": "light",
            "apps": [
                "com.microsoft.VSCode",
                "com.todesktop.230313mzl4w4u92",
                "dev.zed.Zed",
            ],
            "vocabulary": [],
            "replacements": {},
        },
    ),
    "terminal.json": (
        {
            "name": "Terminal",
            "prompt": "",
            "formatting": "off",
            "apps": [
                "com.apple.Terminal",
                "com.googlecode.iterm2",
                "com.mitchellh.ghostty",
                "dev.warp.Warp-Stable",
                "org.alacritty",
                "net.kovidgoyal.kitty",
                "com.cmuxterm.app",
            ],
            "vocabulary": [],
            "replacements": {},
        },
    ),
}


class Config:
    """Engine configuration; call reload() when the app sends reload_config."""

    def __init__(self, home: Path | None = None) -> None:
        self.home = home or velora_home()
        self.data: dict[str, Any] = dict(DEFAULT_CONFIG)
        self.modes: dict[str, Mode] = {}
        self._mode_files: dict[Path, Mode] = {}
        self._learned_vocab: list[str] = []
        self._learned_replacements: dict[str, str] = {}
        self._auto_vocab: list[str] = []
        self._config_corrupt = False
        self.reload()

    # ---- paths ----
    @property
    def config_path(self) -> Path:
        return self.home / "config.json"

    @property
    def modes_dir(self) -> Path:
        return self.home / "modes"

    @property
    def audio_dir(self) -> Path:
        return self.home / "audio"

    @property
    def socket_path(self) -> Path:
        return self.home / "engine.sock"

    # ---- properties ----
    @property
    def stt_model(self) -> str:
        model = str(self.data.get("stt_model") or self._auto_stt_model())
        return SUPERSEDED_STT_MODELS.get(model, model)

    @property
    def language_scope(self) -> str:
        """Dictation scope: "multilingual" (default) or "english"."""
        scope = str(self.data.get("language_scope") or "multilingual").strip().lower()
        return scope if scope in ("english", "multilingual") else "multilingual"

    @property
    def cleanup_model(self) -> str:
        return str(self.data.get("cleanup_model") or DEFAULT_CLEANUP_MODEL)

    @property
    def cleanup_enabled(self) -> bool:
        return bool(self.data.get("cleanup_enabled", True))

    @property
    def memory_policy(self) -> str:
        value = self.data.get("memory_policy", "automatic")
        return value if value in ("automatic", "keep_ready", "save_memory") else "automatic"

    @property
    def cleanup_idle_minutes(self) -> float:
        value = self.data.get("cleanup_idle_minutes", 5)
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            return 5.0
        return min(120.0, max(1.0, float(value))) if math.isfinite(value) else 5.0

    @property
    def default_mode_name(self) -> str:
        return str(self.data.get("default_mode") or "Default")

    @property
    def language(self) -> str:
        """Dictation language ("auto" = autodetect for multilingual backends)."""
        return str(self.data.get("language") or "auto").strip() or "auto"

    @property
    def auto_punctuation(self) -> bool:
        return bool(self.data.get("auto_punctuation", True))

    @property
    def romanize_output(self) -> bool:
        """Write non-Latin output in the Latin alphabet (Hindi → Hinglish)."""
        return bool(self.data.get("romanize_output", False))

    @property
    def smart_terminal(self) -> bool:
        """LLM-clean long prose dictated into a terminal (AI-chat aware)."""
        return bool(self.data.get("smart_terminal", True))

    @property
    def streaming_cleanup(self) -> bool:
        """Clean whisper segments concurrently during recording."""
        return bool(self.data.get("streaming_cleanup", True))

    @property
    def vocab_mining(self) -> bool:
        """Mine proper nouns/jargon from history while the engine is idle."""
        return bool(self.data.get("vocab_mining", True))

    @property
    def max_recording_s(self) -> float:
        """Max recording duration before the engine auto-finalizes a session."""
        try:
            value = float(self.data.get("max_recording_s", DEFAULT_MAX_RECORDING_S))
        except (TypeError, ValueError):
            return DEFAULT_MAX_RECORDING_S
        return value if value > 0 else DEFAULT_MAX_RECORDING_S

    @property
    def meeting_diarization(self) -> bool:
        """Use local clustering to find meeting system-audio speech regions."""
        return bool(self.data.get("meeting_diarization", True))

    @property
    def save_audio(self) -> bool:
        return bool(self.data.get("save_audio", True))

    @property
    def audio_retention_days(self) -> float:
        try:
            value = float(self.data.get("audio_retention_days", 180))
        except (TypeError, ValueError):
            return 180.0
        return value if value > 0 else 180.0

    @property
    def audio_max_bytes(self) -> int:
        try:
            mb = float(self.data.get("audio_max_mb", 4096))
        except (TypeError, ValueError):
            mb = 4096.0
        return int(mb * 1024 * 1024) if mb > 0 else 0

    @property
    def user_vocabulary(self) -> list[str]:
        """Vocabulary the user configured explicitly (config.json)."""
        return [str(v) for v in self.data.get("vocabulary", []) or []]

    @property
    def learned_vocabulary(self) -> list[str]:
        """Vocabulary the app learned from the user's edits (learned.json)."""
        return list(self._learned_vocab)

    @property
    def auto_vocabulary(self) -> list[str]:
        """Terms the idle miner extracted (auto_learned.json, minus banned)."""
        return list(self._auto_vocab)

    @property
    def global_vocabulary(self) -> list[str]:
        # User-configured vocab + terms the app learned from corrections +
        # idle-mined terms. Dedup keeps the first (user wins over learned wins
        # over auto-mined).
        base = self.user_vocabulary
        seen: set[str] = set()
        out: list[str] = []
        for v in base + self._learned_vocab + self._auto_vocab:
            if v and v not in seen:
                seen.add(v)
                out.append(v)
        return out

    @property
    def global_replacements(self) -> dict[str, str]:
        # Learned corrections first, then user config on top (user always wins).
        merged = dict(self._learned_replacements)
        merged.update({str(k): str(v) for k, v in (self.data.get("replacements") or {}).items()})
        return merged

    @property
    def soft_corrections(self) -> dict[str, str]:
        """Context-gated learned corrections (real-word wrongs): surfaced to
        the cleanup LLM as hints, never applied deterministically."""
        return dict(self._learned_soft)

    # ---- lifecycle ----
    def reload(self) -> None:
        # 0700: ~/.velora holds transcripts (history.sqlite3), config, and the
        # engine socket — keep it private to the user.
        self.home.mkdir(mode=0o700, parents=True, exist_ok=True)
        try:
            os.chmod(self.home, 0o700)
        except OSError as exc:  # pragma: no cover — permissions best-effort
            log.warning("could not chmod %s to 0700: %s", self.home, exc)
        self._load_or_create_config()
        self._load_learned()
        self._load_auto_vocab()
        self._ensure_builtin_modes()
        self._migrate_stale_builtins()
        self._refresh_builtin_modes()
        self._migrate_superseded_cleanup_model()
        self._migrate_retired_settings()
        self._load_modes()

    def _load_learned(self) -> None:
        """Load ~/.velora/learned.json — vocab/replacements the app taught the
        engine from the user's post-dictation edits. Kept separate from
        config.json so the app's config writes never clobber it and it survives
        a corrupt user config.

        `soft_replacements` are corrections whose WRONG side is a real word
        ("lung" misheard for "Airlearn") — never applied deterministically;
        they ride into the cleanup prompt as context-gated hints instead."""
        self._learned_vocab: list[str] = []
        self._learned_replacements: dict[str, str] = {}
        self._learned_soft: dict[str, str] = {}
        self._learned_pending_wrong: set[str] = set()
        path = self.home / "learned.json"
        if not path.exists():
            return
        try:
            data = json.loads(path.read_text())
            self._learned_vocab = [str(v) for v in data.get("vocabulary", []) or []]
            self._learned_replacements = {
                str(k): str(v) for k, v in (data.get("replacements") or {}).items()
            }
            self._learned_soft = {
                str(k): str(v) for k, v in (data.get("soft_replacements") or {}).items()
            }
            for key in (data.get("counts") or {}):
                wrong, separator, right = str(key).partition("\u2192")
                if separator and wrong and right:
                    self._learned_pending_wrong.add(wrong.lower())
            # Defense in depth (review finding): the Swift app demotes
            # real-word wrongs to soft on ITS load, but a standalone engine or
            # a restored pre-0.3.4 learned.json could still carry
            # {"lung": "Airlearn"} as a hard rule — which would deterministically
            # corrupt every genuine "lung". Demote such keys here too.
            risky = [k for k in self._learned_replacements if _is_dictionary_word(k)]
            for key in risky:
                self._learned_soft.setdefault(key, self._learned_replacements.pop(key))
            if risky:
                log.info("demoted %d real-word learned replacement(s) to context-gated", len(risky))
        except Exception as exc:  # noqa: BLE001 — never let a bad file kill reload
            log.warning("learned.json unreadable (%s); ignoring", exc)

    def _load_auto_vocab(self) -> None:
        """Load ~/.velora/auto_learned.json — terms the ENGINE's idle miner
        extracted from dictation history (vocab_miner.py owns the writes; the
        app deletes terms by moving them to `banned`). Banned terms are dropped
        here too so a mid-cycle app deletion takes effect on the next reload."""
        from .vocab_miner import contains_prompt_artifact, is_near_spelling

        self._auto_vocab = []
        path = self.home / "auto_learned.json"
        if not path.exists():
            return
        try:
            data = json.loads(path.read_text())
            banned = {str(b).lower() for b in data.get("banned", []) or []}
            # Auto-mined terms originate in STT output, so they are weaker
            # evidence than explicit user corrections. Never feed a spelling
            # the user already corrected back into Whisper/cleanup, and never
            # promote the glossary prompt's own leaked header.
            excluded = banned
            excluded.update(str(k).lower() for k in self._learned_replacements)
            excluded.update(str(k).lower() for k in self._learned_soft)
            excluded.update(self._learned_pending_wrong)
            # Dictionary replacements are the same kind of evidence, and a
            # near-spelling of a term the user owns is that term misheard
            # ("Valora" beside "Velora"), mined before the miner checked.
            manual = {str(k): str(v) for k, v in (self.data.get("replacements") or {}).items()}
            excluded.update(k.lower() for k in manual)
            spellings = [str(v) for v in self.data.get("vocabulary") or []]
            spellings += self._learned_vocab + list(manual.values())
            spellings += list(self._learned_replacements.values()) + list(self._learned_soft.values())
            self._auto_vocab = [
                str(t)
                for t in data.get("terms", []) or []
                if str(t).lower() not in excluded
                and not contains_prompt_artifact(str(t))
                and not is_near_spelling(str(t), spellings)
            ]
        except Exception as exc:  # noqa: BLE001 — never let a bad file kill reload
            log.warning("auto_learned.json unreadable (%s); ignoring", exc)

    def save(self, *, keys: set[str] | None = None) -> None:
        """Persist config under the same advisory lock used by the Swift app.

        Production mutations pass their owned keys so a long model load cannot
        overwrite unrelated app preferences from stale in-memory state. A full
        save remains available for first-file creation and isolated tests.
        """
        self.home.mkdir(parents=True, exist_ok=True)
        lock_path = self.config_path.with_name(self.config_path.name + ".lock")
        with lock_path.open("a+") as lock_file:
            os.chmod(lock_path, 0o600)
            fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)
            try:
                payload = dict(self.data)
                if keys is not None and self.config_path.exists():
                    on_disk = json.loads(self.config_path.read_text())
                    if not isinstance(on_disk, dict):
                        raise ValueError("config.json is not an object")
                    payload = on_disk
                    for key in keys:
                        if key in self.data:
                            payload[key] = self.data[key]
                        else:
                            payload.pop(key, None)

                # Atomic sibling replace prevents a crash from truncating JSON;
                # the interprocess lock prevents lost read/modify/write updates.
                tmp = self.config_path.with_name(self.config_path.name + ".tmp")
                tmp.write_text(json.dumps(payload, indent=2) + "\n")
                os.chmod(tmp, 0o600)
                tmp.replace(self.config_path)
                self.data = {**DEFAULT_CONFIG, **payload}
            finally:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)

    def _load_or_create_config(self) -> None:
        self._config_corrupt = False
        if self.config_path.exists():
            try:
                on_disk = json.loads(self.config_path.read_text())
                if not isinstance(on_disk, dict):
                    raise ValueError("config.json is not an object")
                self._validate_config(on_disk)
                self.data = {**DEFAULT_CONFIG, **on_disk}
                # The app writes config.json (its own keys: stt_model, language,
                # …) BEFORE the engine's first start, so "first run" almost always
                # hits this branch with no cleanup_model yet. Apply the RAM-based
                # recommendation here too, once, when the app hasn't chosen one.
                if "cleanup_model" not in on_disk:
                    self.data["cleanup_model"] = self._auto_cleanup_model()
                    self.save(keys={"cleanup_model"})
                # A standalone engine (no app projection yet) gets the
                # scope+RAM-appropriate STT default; the app's config write
                # normally carries an explicit choice already.
                if "stt_model" not in on_disk:
                    self.data["stt_model"] = self._auto_stt_model()
                    self.save(keys={"stt_model"})
                return
            except Exception as exc:  # noqa: BLE001 — corrupt config must not kill the engine
                log.warning("config.json unreadable (%s); retaining last valid configuration", exc)
                # Leave the on-disk file untouched so the user can recover it —
                # flag so the mode migration below doesn't save over it.
                self._config_corrupt = True
                return
        self.data = dict(DEFAULT_CONFIG)
        self.data["cleanup_model"] = self._auto_cleanup_model()
        self.data["stt_model"] = self._auto_stt_model()
        self.save()
        log.info("wrote default config to %s (cleanup=%s, stt=%s)", self.config_path, self.data["cleanup_model"], self.data["stt_model"])

    @staticmethod
    def _validate_config(data: dict[str, Any]) -> None:
        # Unknown app-owned preferences survive. Known engine controls must
        # retain their types: bool("false") would silently enable a feature.
        for key, default in DEFAULT_CONFIG.items():
            if key not in data:
                continue
            value = data[key]
            if isinstance(default, bool):
                valid = isinstance(value, bool)
            elif isinstance(default, str):
                valid = isinstance(value, str)
            elif isinstance(default, (int, float)):
                valid = isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
            elif isinstance(default, list):
                valid = isinstance(value, list) and all(isinstance(item, str) for item in value)
            else:
                valid = isinstance(value, dict)
            if not valid:
                raise ValueError(f"Invalid {key} in config.json")
        if "replacements" in data and any(not isinstance(k, str) or not isinstance(v, str)
                                          for k, v in data["replacements"].items()):
            raise ValueError("Invalid replacements in config.json")
        if "builtin_modes_rev" in data and (type(data["builtin_modes_rev"]) is not int
                                            or data["builtin_modes_rev"] < 0):
            raise ValueError("Invalid builtin_modes_rev in config.json")

    def _auto_cleanup_model(self) -> str:
        """RAM-fitted cleanup model, falling back to the static default if
        hardware detection ever fails — never block startup on it."""
        try:
            from .models import recommended_cleanup_model

            return recommended_cleanup_model()
        except Exception as exc:  # noqa: BLE001
            log.warning("cleanup-model auto-select failed (%s); using default", exc)
            return DEFAULT_CLEANUP_MODEL

    def _auto_stt_model(self) -> str:
        """Scope+RAM-fitted STT model for first runs; never blocks startup."""
        try:
            from .models import recommended_stt_model

            return recommended_stt_model(self.language_scope)
        except Exception as exc:  # noqa: BLE001
            log.warning("stt-model auto-select failed (%s); using default", exc)
            return DEFAULT_STT_MODEL

    def _ensure_builtin_modes(self) -> None:
        """Write built-in mode files on first run (never overwrite user edits)."""
        self.modes_dir.mkdir(parents=True, exist_ok=True)
        pkg = importlib.resources.files("velora_engine") / "modes_builtin"
        for res in pkg.iterdir():
            if not res.name.endswith(".json"):
                continue
            dest = self.modes_dir / res.name
            # Create exclusively: Velora renames its own mode file into
            # place at any moment, and a check-then-write would truncate it.
            try:
                with dest.open("x") as out:
                    out.write(res.read_text())
            except FileExistsError:
                continue
            log.info("installed built-in mode %s", dest.name)

    # The exact `apps` list the old default Code mode shipped with. Migration
    # only fires when the on-disk file matches this set (plus empty prompt/vocab/
    # replacements) — so any user customization, even just an edited app list,
    # blocks the rewrite.
    _OLD_CODE_APPS = frozenset({
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.apple.Terminal",
        "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "dev.zed.Zed",
    })

    def _refresh_builtin_modes(self) -> None:
        """Upgrade installed built-in mode files the user never customized.

        A file is rewritten only when its parsed content equals either the
        current packaged file (no-op) or one of the revisions previously
        shipped (`_BUILTIN_MODE_SUPERSEDED`). Anything else is a user edit and
        is permanently theirs. Guarded by an integer revision marker so the
        directory is scanned once per shipped revision, and a user who
        deliberately restores an old shape afterwards is never reverted."""
        if self._config_corrupt:
            return
        if int(self.data.get("builtin_modes_rev") or 0) >= _BUILTIN_MODES_REV:
            return
        pkg = importlib.resources.files("velora_engine") / "modes_builtin"
        for res in pkg.iterdir():
            if not res.name.endswith(".json"):
                continue
            dest = self.modes_dir / res.name
            if not dest.exists():
                continue  # _ensure_builtin_modes installs missing files
            try:
                on_disk = json.loads(dest.read_text())
                current = json.loads(res.read_text())
            except Exception:  # noqa: BLE001 — a bad file is handled by _load_modes
                continue
            if on_disk == current:
                continue
            if any(on_disk == old
                   for old in _BUILTIN_MODE_SUPERSEDED.get(res.name, ())):
                dest.write_text(res.read_text())
                log.info("refreshed built-in mode %s to the current revision",
                         res.name)
        self.data["builtin_modes_rev"] = _BUILTIN_MODES_REV
        self.save(keys={"builtin_modes_rev"})

    def _migrate_superseded_cleanup_model(self) -> None:
        """One-time move off a writing model an older build shipped as a
        RAM-tier default.

        Only the exact ids in `models.SUPERSEDED_CLEANUP_MODELS` are rewritten,
        and only to their same-size-class replacement, so someone who chose a
        small model for speed or disk keeps a small one. Guarded by a config
        marker so a user who deliberately re-selects the old model afterwards
        is never overridden again — the same contract as the mode migration
        above. The engine's normal startup path then downloads the replacement
        with the usual progress UI.
        """
        # Never write over a config we couldn't parse: the marker save would
        # clobber the file the user can still hand-recover.
        if self._config_corrupt or self.data.get("cleanup_model_gen35_migrated"):
            return
        keys = {"cleanup_model_gen35_migrated"}
        try:
            from .models import SUPERSEDED_CLEANUP_MODELS

            replacement = SUPERSEDED_CLEANUP_MODELS.get(str(self.data.get("cleanup_model")))
        except Exception as exc:  # noqa: BLE001 — never block startup on the registry
            log.warning("writing-model migration skipped (%s)", exc)
            return
        if replacement:
            log.info("migrating writing model %s -> %s",
                     self.data.get("cleanup_model"), replacement)
            self.data["cleanup_model"] = replacement
            keys.add("cleanup_model")
        self.data["cleanup_model_gen35_migrated"] = True
        self.save(keys=keys)

    def _migrate_retired_settings(self) -> None:
        """Drop settings whose feature was removed, keeping the user's choice.

        `experimental_native_cleanup` opted into the LFM3 trial; LFM3 is now an
        ordinary writing model, so an opted-in user keeps it as `cleanup_model`.
        A speech model the catalog dropped moves to the scope-and-RAM
        recommendation; the normal startup path then downloads it.
        """
        if self._config_corrupt:
            return
        keys: set[str] = set()
        if "experimental_native_cleanup" in self.data:
            if self.data.pop("experimental_native_cleanup") is True:
                self.data["cleanup_model"] = NATIVE_LFM3_MODEL
                keys.add("cleanup_model")
            keys.add("experimental_native_cleanup")
        if self.data.get("stt_model") in REMOVED_STT_MODELS:
            self.data["stt_model"] = self._auto_stt_model()
            keys.add("stt_model")
        if keys:
            self.save(keys=keys)

    def _migrate_stale_builtins(self) -> None:
        """One-time upgrade fixup: earlier versions shipped Code mode as
        `formatting:"off"` with an empty prompt and the terminal bundle ids
        folded in. That file is never overwritten by `_ensure_builtin_modes`, so
        upgraders keep a Code mode with no AI instruction that also steals
        terminals from the new Terminal mode. Rewrite it to the current built-in —
        but ONLY when it's still the exact old default (name, off, blank prompt,
        empty vocab/replacements, and the old app set), so ANY user edit is
        preserved. Runs once (guarded by a config marker) so a user who
        deliberately restores the old shape isn't reverted on every start."""
        # Never write over a config we couldn't parse (marker save would clobber
        # the user's hand-recoverable file); also skip if already migrated.
        if self._config_corrupt or self.data.get("builtin_split_migrated"):
            return
        code_path = self.modes_dir / "code.json"
        if code_path.exists():
            try:
                data = json.loads(code_path.read_text())
            except Exception:  # noqa: BLE001 — a bad file is handled by _load_modes
                data = None
            if isinstance(data, dict) and self._is_old_default_code(data):
                pkg = importlib.resources.files("velora_engine") / "modes_builtin" / "code.json"
                code_path.write_text(pkg.read_text())
                log.info("migrated stale built-in code.json to the Code/Terminal split")
        self.data["builtin_split_migrated"] = True
        self.save(keys={"builtin_split_migrated"})

    @classmethod
    def _is_old_default_code(cls, data: dict[str, Any]) -> bool:
        return (
            str(data.get("name", "")).lower() == "code"
            and data.get("formatting") == "off"
            and not str(data.get("prompt", "")).strip()
            and not (data.get("vocabulary") or [])
            and not (data.get("replacements") or {})
            and not (data.get("sites") or [])
            and "steps" not in data
            and set(data.get("apps") or []) == cls._OLD_CODE_APPS
        )

    def _load_modes(self) -> None:
        files: dict[Path, Mode] = {}
        modes: dict[str, Mode] = {}
        for path in sorted(self.modes_dir.glob("*.json")):
            try:
                mode = Mode.from_dict(json.loads(path.read_text()))
            except Exception as exc:  # noqa: BLE001 — partial external edits are recoverable
                mode = self._mode_files.get(path)
                log.warning("bad mode file %s: %s; %s", path.name, exc,
                            "retaining last valid mode" if mode else "skipping")
            if mode is None:
                continue
            files[path] = mode
            key = mode.name.lower()
            if key in modes:
                log.warning("duplicate mode name %s in %s; first filename wins", mode.name, path.name)
                continue
            modes[key] = mode
        # Files that disappeared are deliberate deletions, not malformed edits.
        self._mode_files = files
        self.modes = modes
        log.info("loaded %d modes: %s", len(self.modes), ", ".join(m.name for m in self.modes.values()))
        self.unbound_builtin_apps = self._compute_unbound_builtin_apps()

    def _compute_unbound_builtin_apps(self) -> frozenset[str]:
        """Bundle ids a packaged built-in claims that the user's installed
        copy of that mode does NOT — a deliberate unbind (review finding:
        removing iTerm from Terminal mode used to mean Default, and the
        category fallback silently re-captured it). The fallback in
        `resolve_mode` skips these. Pristine installs are unaffected: the
        refresh migration keeps their files equal to the packaged ones. For a
        user-customized mode file this is deliberately conservative — apps
        added to that built-in in later releases stay on Default too, because
        the user has taken ownership of that mode's app list."""
        unbound: set[str] = set()
        try:
            pkg = importlib.resources.files("velora_engine") / "modes_builtin"
            for res in pkg.iterdir():
                if not res.name.endswith(".json"):
                    continue
                try:
                    packaged = Mode.from_dict(json.loads(res.read_text()))
                except Exception:  # noqa: BLE001 — never block startup
                    continue
                installed = self.mode_by_name(packaged.name)
                if installed is None:
                    continue
                installed_apps = {app.casefold() for app in installed.apps}
                unbound.update(
                    app.casefold() for app in packaged.apps
                    if app.casefold() not in installed_apps)
        except Exception:  # noqa: BLE001 — never block startup
            return frozenset()
        return frozenset(unbound)

    # ---- lookup ----
    def mode_by_name(self, name: str | None) -> Mode | None:
        if not name:
            return None
        return self.modes.get(name.strip().lower())

    def default_mode(self) -> Mode:
        return self.mode_by_name(self.default_mode_name) or Mode(name="Default")

    def mode_for_bundle(self, bundle_id: str | None) -> Mode | None:
        if not bundle_id:
            return None
        key = bundle_id.strip().casefold()
        if not key:
            return None
        for mode in self.modes.values():
            if any(app.casefold() == key for app in mode.apps):
                return mode
        return None

    def mode_for_site(self, site: str | None) -> Mode | None:
        site = normalize_site_slug(site)
        if site is None:
            return None
        return next((mode for mode in self.modes.values() if site in mode.sites), None)
