"""Built-in mode refresh migration.

`_ensure_builtin_modes` never overwrites an installed mode file, so improved
built-in prompts/app lists would otherwise reach only fresh installs. The
refresh migration closes that gap with a hard rule: an installed file is
rewritten ONLY when it is byte-for-byte semantically equal to a revision this
repo previously shipped — any user edit, however small, blocks the refresh
forever for that file.
"""

import importlib.resources
import json
import pathlib

from velora_engine import config as config_mod
from velora_engine.config import Config, Mode
from velora_engine.formatting import resolve_mode


def _packaged(name: str) -> dict:
    res = importlib.resources.files("velora_engine") / "modes_builtin" / name
    return json.loads(res.read_text())


def _refresh(cfg: Config, name: str, installed: str, rev: int | None) -> str:
    """Install `installed` as a mode file, run the refresh from marker `rev`
    (None leaves the marker alone), and return what is on disk afterwards."""
    path = cfg.modes_dir / name
    path.write_text(installed)
    if rev is not None:
        cfg.data["builtin_modes_rev"] = rev
    cfg._refresh_builtin_modes()
    return path.read_text()


# The exact note.json v1 shipped from the first release through c4044b0.
OLD_NOTE = {
    "name": "Note",
    "prompt": (
        "The user is dictating a note. Markdown is allowed. Use a bulleted "
        "list ONLY when the speech clearly enumerates items (e.g. 'first... "
        "second...', 'one... two...'); otherwise keep prose. Paragraph breaks "
        "on topic shifts."
    ),
    "formatting": "full",
    "apps": ["com.apple.Notes", "md.obsidian", "notion.id", "net.shinyfrog.bear",
             "com.lukilabs.lukiapp"],
    "vocabulary": [],
    "replacements": {},
}


def test_a_pristine_previous_revision_is_refreshed_and_a_customized_one_never_is(home):
    cfg = Config()
    old_email = config_mod._BUILTIN_MODE_SUPERSEDED["email.json"][0]
    assert "best regards, Sushil" in old_email["prompt"]
    for name, old, rev in (("note.json", OLD_NOTE, 0), ("email.json", old_email, 2)):
        assert json.loads(_refresh(cfg, name, json.dumps(old, indent=2), rev)) == _packaged(name)
        edited = dict(old, prompt=old["prompt"] + " Always use emoji.")
        assert json.loads(_refresh(cfg, name, json.dumps(edited, indent=2), rev)) == edited


def test_marker_prevents_a_second_pass(home):
    cfg = Config()
    assert int(cfg.data.get("builtin_modes_rev") or 0) >= config_mod._BUILTIN_MODES_REV
    assert json.loads(_refresh(cfg, "note.json", json.dumps(OLD_NOTE), None)) == OLD_NOTE


def test_corrupt_mode_file_is_skipped_not_crashed(home):
    assert _refresh(Config(), "note.json", "{not json", 0) == "{not json"


def test_fresh_install_lands_on_current_revision(home):
    """First run installs the current files and stamps the marker, so the
    refresh never rewrites anything on a brand-new home."""
    cfg = Config()
    for res in (importlib.resources.files("velora_engine") / "modes_builtin").iterdir():
        if res.name.endswith(".json"):
            installed = json.loads((cfg.modes_dir / res.name).read_text())
            assert installed == json.loads(res.read_text())
    assert int(cfg.data.get("builtin_modes_rev") or 0) >= config_mod._BUILTIN_MODES_REV


def test_every_superseded_revision_parses_and_differs_from_current():
    """The history table itself must stay valid: every entry is a loadable
    mode, and none equals the current packaged file (the table would lie)."""
    for name, revisions in config_mod._BUILTIN_MODE_SUPERSEDED.items():
        current = _packaged(name)
        for old in revisions:
            assert old != current, f"{name}: superseded entry equals current"
            assert Mode.from_dict(old).name, f"{name}: superseded entry missing name"


def test_deliberate_unbind_is_not_recaptured_by_the_fallback(home, monkeypatch):
    """Removing an app from a built-in mode file means 'give me Default
    there' — the category fallback must not silently re-capture it."""
    cfg = Config()
    term = json.loads((cfg.modes_dir / "terminal.json").read_text())
    term["apps"].remove("com.googlecode.iterm2")
    (cfg.modes_dir / "terminal.json").write_text(json.dumps(term))
    cfg.reload()
    assert "com.googlecode.iterm2" in cfg.unbound_builtin_apps
    assert resolve_mode(cfg, "com.googlecode.iterm2", None).name == "Default"
    # Apps still claimed resolve normally, and a pristine install unbinds none.
    assert resolve_mode(cfg, "com.apple.Terminal", None).name == "Agent"
    assert resolve_mode(cfg, "com.github.wez.wezterm", None).name == "Terminal"
    monkeypatch.setenv("VELORA_HOME", str(home / "fresh"))
    assert Config().unbound_builtin_apps == frozenset()


def test_install_leaves_a_file_that_lands_after_the_check(home, fake_stt, monkeypatch):
    """Velora renames its own mode file into place at any moment, so one
    can land between the install's existence check and its write. The
    install creates exclusively and leaves that file byte for byte."""
    cfg = Config()
    code = cfg.modes_dir / "code.json"
    mine = b'{"name": "Code", "prompt": "mine"}\n'
    code.write_bytes(mine)
    real_exists = pathlib.Path.exists
    monkeypatch.setattr(
        pathlib.Path, "exists",
        lambda self, *args, **kwargs: False if self == code else real_exists(self, *args, **kwargs))
    cfg._ensure_builtin_modes()
    assert code.read_bytes() == mine
