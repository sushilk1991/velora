"""The native student request fields and their eligibility rules."""
from __future__ import annotations

from functools import lru_cache
import importlib.resources
import json
import unicodedata

from . import formatting


# The student is trained on English, Spanish and Hindi, written in Latin or
# Devanagari; anything else stays on the standard model.
_TRAINED_LANGUAGES = frozenset({"en", "english", "es", "spanish", "hi", "hindi"})
_TRAINED_SCRIPTS = ("LATIN ", "DEVANAGARI ")


@lru_cache(maxsize=1)
def _stock_modes() -> dict:
    directory = importlib.resources.files("velora_engine").joinpath("modes_builtin")
    rows = [json.loads(path.read_text()) for path in directory.iterdir() if path.name.endswith(".json")]
    return {row["name"].casefold(): row for row in rows}


def build_native_context(gate, config, raw: str, *, app_name=None, entities=None):
    """Return the student controls, or None for standard routing.

    Trained languages, romanize, and screen context stay on the student;
    screen terms reach it as vocabulary.
    """
    if not gate.use_llm:
        return None
    # The student contract has no instruction to preserve the production
    # formatter's protected break markers. Keep explicit layout on standard.
    if "\n" in gate.text or formatting.BREAK_MARK in gate.text:
        return None
    language = config.language.casefold()
    if language != "auto" and language.split("-")[0] not in _TRAINED_LANGUAGES:
        return None
    if any(char.isalpha() and not unicodedata.name(char, "").startswith(_TRAINED_SCRIPTS)
           for char in raw):
        return None
    if any(marker in raw.casefold() for marker in ("<|", "<think>", "</think>")):
        return None
    stock = _stock_modes().get(gate.mode.name.casefold())
    if stock is None or gate.mode.prompt != stock["prompt"] or gate.mode.formatting != stock["formatting"]:
        return None
    # The student was trained on the stock prose modes as they shipped. Tone,
    # switches, examples and reference text are instructions it never saw,
    # and Agent is a mode it never saw: those stay on the standard model.
    mode = gate.mode
    if (mode.kind == "agent" or mode.tone != "neutral" or mode.options or mode.examples
            or gate.rewrite or {"selection", "clipboard"} & set(gate.context_used)):
        return None
    instructions = [formatting._STRENGTH_INSTRUCTIONS.get(
        gate.mode.formatting, formatting._STRENGTH_INSTRUCTIONS["full"])]
    if not config.auto_punctuation:
        instructions.append("Do not add terminal punctuation the speaker did not dictate.")
    if gate.reason == "smart_terminal":
        instructions.append(formatting.SMART_TERMINAL_PROMPT)
    contextual = []
    formatting._append_contextual_prompt_parts(
        contextual, gate.mode, config, app_name, gate.category, None)
    instructions.extend(part for part in contextual if not part.startswith("Vocabulary —"))
    context = {
        "mode": gate.mode.name.lower(), "language": config.language,
        "romanize": bool(gate.romanize), "instructions": "\n\n".join(instructions),
        "vocabulary": formatting.cleanup_vocabulary(config, gate.mode, entities),
    }
    if any(marker in json.dumps(context, ensure_ascii=False).casefold()
           for marker in ("<|", "<think>", "</think>")):
        return None
    return context
