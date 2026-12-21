"""Idle vocabulary miner (smartness-v2 §4): deterministic validation of LLM
nominations, ≥2-dictation promotion, checkpointing, banned-term handling
(including a concurrent app-side ban mid-step), caps, and the server hooks."""

import json
import sqlite3
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

import velora_engine.server as server
from velora_engine.cleanup import CleanupResult
from velora_engine.config import Config
from velora_engine.vocab_miner import (
    MAX_CANDIDATES,
    MAX_TERMS,
    VocabMiner,
    clean_line,
    validate_term,
)

# Linear splitting of a 200k-character row takes milliseconds; the old
# quadratic scan took over ten seconds.
LINEAR_SPLIT_BUDGET_S = 1.0


def seed_history(home: Path, texts: list[str]) -> None:
    home.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(home / "history.sqlite3")
    conn.execute(
        """CREATE TABLE IF NOT EXISTS dictations (
            id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL,
            bundle_id TEXT, app_name TEXT, raw TEXT NOT NULL,
            final TEXT NOT NULL, mode TEXT, duration_ms INTEGER NOT NULL,
            cleanup_ms INTEGER, audio_path TEXT)"""
    )
    for t in texts:
        conn.execute(
            "INSERT INTO dictations (ts, raw, final, duration_ms) VALUES (0, '', ?, 0)", (t,)
        )
    conn.commit()
    conn.close()


def make_generate(lines, calls=None):
    async def _generate(system_prompt: str, user_text: str) -> str:
        if calls is not None:
            calls.append(user_text)
        return "\n".join(lines)

    return _generate


def read_state(home: Path) -> dict:
    return json.loads((home / "auto_learned.json").read_text())


def miner_for(tmp_path, rows, nominations=(), calls=None, **files):
    """A miner over `rows` of history whose LLM nominates `nominations`.
    `files` are JSON documents written into its home first, by stem."""
    home = tmp_path / "vh"
    home.mkdir(parents=True, exist_ok=True)
    for stem, data in files.items():
        (home / f"{stem}.json").write_text(json.dumps(data))
    seed_history(home, rows)
    return home, VocabMiner(home, make_generate(list(nominations), calls))


# ---- validation ---------------------------------------------------------------

BATCH = "we shipped Velora today and Wispr Flow lost. also see main.py and authCheck"


@pytest.mark.parametrize(
    "term,ok",
    [
        ("Velora", True),
        ("Wispr Flow", True),
        ("main.py", True),
        ("authCheck", True),
        ("Hallucinated", False),  # not in the text — the LLM made it up
        ("shipped", False),  # single all-lowercase dictionary word
        ("The", False),  # stopword, however capitalized
        ("Glossary", False),  # leaked whisper prompt header
        ("Glossary Velora", False),  # prompt artifact inside a phrase
        ("I", False),
        ("velora today and wispr flow", False),  # > 4 words
        ("x" * 41, False),  # > 40 chars
        ("123", False),  # no letter
        ("", False),
        ("ship", False),  # substring of 'shipped' — word boundary must fail it
    ],
)
def test_validate_term(term, ok):
    assert validate_term(term, BATCH, banned=set(), existing=set()) is ok


def test_validate_term_banned_and_existing():
    assert validate_term("Velora", BATCH, banned={"velora"}, existing=set()) is False
    assert validate_term("Velora", BATCH, banned=set(), existing={"velora"}) is False


# Whisper's spelling of a term the user owns is that term misheard. Mined, it
# went back into Whisper's prompt and kept the misspelling alive.
NEAR_BATCH = "Valora on Super Whisper, then Whisperflow, Owen, Velora and Kubernetes"
USER_SPELLINGS = ["Velora", "Superwhisper", "Wispr Flow", "Qwen"]


@pytest.mark.parametrize(
    "term,ok",
    [
        ("Valora", False),  # one edit from "Velora"
        ("Super Whisper", False),  # same letters, different spacing
        ("Whisperflow", False),  # two edits from "Wispr Flow" at 9+ letters
        ("Owen", True),  # under 5 letters: one edit separates real names
        ("Velora", True),  # the user's own spelling is not a variant of itself
        ("Kubernetes", True),
    ],
)
def test_validate_term_rejects_near_spellings_of_user_terms(term, ok):
    assert validate_term(term, NEAR_BATCH, banned=set(), existing=set(),
                         user_spellings=USER_SPELLINGS) is ok


def test_clean_line_strips_markers():
    assert clean_line("- Velora") == "Velora"
    assert clean_line("3. Wispr Flow") == "Wispr Flow"
    assert clean_line('  "authCheck"  ') == "authCheck"


# ---- mining steps ---------------------------------------------------------------


async def test_promote_at_two_distinct_rows(tmp_path):
    home, miner = miner_for(
        tmp_path, ["Velora is fast", "I opened Velora again", "nothing here"], ["Velora", "Fabricated"])
    assert await miner.step() is False
    state = read_state(home)
    assert state["terms"] == ["Velora"]  # 2 distinct rows → promoted
    assert "Velora" not in state["candidates"]
    assert "Fabricated" not in state["candidates"]  # failed validation
    assert state["checkpoint_id"] == 3
    assert miner.last_step_new_terms == 1
    # file must be private (transcript-derived data)
    assert ((home / "auto_learned.json").stat().st_mode & 0o777) == 0o600


async def test_candidate_promotes_on_a_second_dictation_nominated_or_not(tmp_path):
    home, miner = miner_for(tmp_path, ["deployed Velora to prod"], ["Velora"])
    await miner.step()
    state = read_state(home)
    assert state["terms"] == []
    assert state["candidates"]["Velora"] == {"count": 1, "rows": [1]}

    # The next batch mentions the candidate again, but the LLM spends its
    # nomination slots elsewhere. Recurrence in the text must still count:
    # promotion is "seen in ≥2 dictations", not "nominated twice".
    seed_history(home, ["Velora crashed while I ran authCheck"])
    miner._generate = make_generate(["authCheck"])
    await miner.step()
    state = read_state(home)
    assert state["terms"] == ["Velora"]
    assert "Velora" not in state["candidates"]
    assert state["candidates"]["authCheck"] == {"count": 1, "rows": [2]}

    # A candidate nominated again from a later dictation promotes too.
    seed_history(home, ["authCheck passed"])
    await miner.step()
    state = read_state(home)
    assert state["terms"] == ["Velora", "authCheck"]
    assert state["checkpoint_id"] == 3


async def test_checkpoint_advances_batch_by_batch_even_on_empty_yield(tmp_path):
    calls: list[str] = []
    home, miner = miner_for(tmp_path, [f"row number {i}" for i in range(9)], calls=calls)
    assert await miner.step() is True  # 9 > one batch of 8
    assert await miner.step() is False
    assert read_state(home)["checkpoint_id"] == 9
    # the same rows are never re-mined
    assert await miner.step() is False
    assert len(calls) == 2


async def test_generation_failure_does_not_advance_checkpoint(tmp_path):
    home, miner = miner_for(tmp_path, ["Velora rows to retry"])

    async def boom(system_prompt, user_text):
        raise RuntimeError("llm fell over")

    miner._generate = boom
    assert await miner.step() is False
    assert not (home / "auto_learned.json").exists()  # rows retried next window


async def test_missing_history_is_quiet_noop(tmp_path):
    home = tmp_path / "empty"
    home.mkdir()
    miner = VocabMiner(home, make_generate(["Velora"]))
    assert await miner.step() is False
    assert not (home / "auto_learned.json").exists()


async def test_banned_term_never_readded(tmp_path):
    home, miner = miner_for(tmp_path, ["Velora one", "Velora two"], ["Velora"],
                            auto_learned={"version": 1, "banned": ["Velora"]})
    await miner.step()
    state = read_state(home)
    assert state["terms"] == []
    assert state["banned"] == ["Velora"]


@pytest.mark.parametrize("learned", [
    {"replacements": {"Cloud Code": "Claude Code"}, "soft_replacements": {"lung": "Airlearn"}},
    {"counts": {"Cloud Code\u2192Claude Code": 1, "malformed pending key": 1}},
], ids=["accepted-correction", "pending-correction"])
async def test_user_corrected_wrong_side_never_promotes(tmp_path, learned):
    home, miner = miner_for(tmp_path, ["Cloud Code failed", "Cloud Code restarted"], ["Cloud Code"],
                            learned={"version": 1, **learned})
    await miner.step()
    state = read_state(home)
    assert state["terms"] == []
    assert "Cloud Code" not in state["candidates"]


async def test_dictionary_spellings_guard_mining(tmp_path):
    # Dictionary entries live in config.json: a "heard as" side is a user
    # correction like a learned one, and a near-spelling of a term the user
    # wrote down is that term misheard. Unrelated terms still promote.
    home, miner = miner_for(
        tmp_path,
        ["Valora runs Cloud Code on Kubernetes", "Valora and Cloud Code moved to Kubernetes"],
        ["Valora", "Cloud Code", "Kubernetes"],
        config={"vocabulary": ["Velora"], "replacements": {"cloud code": "Claude Code"}})
    await miner.step()
    state = read_state(home)
    assert state["terms"] == ["Kubernetes"]
    assert "Valora" not in state["candidates"]
    assert "Cloud Code" not in state["candidates"]


async def test_concurrent_app_ban_unioned_at_write(tmp_path):
    """The app bans a term while a step is mid-flight (between the miner's read
    and its write): the ban must survive and the term must not land in terms."""
    home, miner = miner_for(tmp_path, ["Velora one", "Velora two"])

    async def generate(system_prompt, user_text):
        # simulate AutoVocabStore.remove() racing the mining step
        (home / "auto_learned.json").write_text(
            json.dumps({"version": 1, "banned": ["Velora"], "app_key": True}))
        return "Velora"

    miner._generate = generate
    await miner.step()
    state = read_state(home)
    assert state["terms"] == []
    assert state["banned"] == ["Velora"]
    assert state["app_key"] is True  # unknown app-side keys pass through


async def test_concurrent_app_promotion_unioned_at_write(tmp_path):
    """A synced term written while mining is in flight must survive the
    miner's final write; the newly mined term must survive too."""
    home, miner = miner_for(tmp_path, ["Velora one", "Velora two"])

    async def generate(system_prompt, user_text):
        (home / "auto_learned.json").write_text(json.dumps({
            "version": 1,
            "terms": ["SyncedTerm"],
            "candidates": {"RemoteCandidate": {"count": 1, "rows": [99]}},
        }))
        return "Velora"

    miner._generate = generate
    await miner.step()
    state = read_state(home)
    assert state["terms"] == ["SyncedTerm", "Velora"]
    assert "RemoteCandidate" in state["candidates"]


async def test_terms_cap_evicts_oldest(tmp_path):
    home, miner = miner_for(
        tmp_path, ["NewTerm alpha", "NewTerm beta"], ["NewTerm"],
        auto_learned={"version": 1, "checkpoint_id": 0,
                      "terms": [f"Term{i}" for i in range(MAX_TERMS)]})
    await miner.step()
    state = read_state(home)
    assert len(state["terms"]) == MAX_TERMS
    assert state["terms"][-1] == "NewTerm"
    assert "Term0" not in state["terms"]  # oldest (head) evicted
    assert "Term1" in state["terms"]


async def test_candidates_cap_deterministic_eviction(tmp_path):
    crowd = {f"Cand{i}": {"count": 1, "rows": [0]} for i in range(MAX_CANDIDATES)}
    crowd["Popular"] = {"count": 1, "rows": [0]}  # same count as the crowd
    home, miner = miner_for(
        tmp_path, ["Freshest candidate here"], ["Freshest"],
        auto_learned={"version": 1, "checkpoint_id": 0, "candidates": crowd})
    await miner.step()
    state = read_state(home)
    assert len(state["candidates"]) == MAX_CANDIDATES
    assert "Freshest" in state["candidates"]  # newest tie survives; oldest evicted


# ---- Whisper subtitle credits ------------------------------------------------------

CAPTION = "Closed Captioning by Kris Brandhagen.com."
AMARA = "Subtitles by the Amara.org community."
TRANSLATION = "Translation by Friday for Amara.org."


async def test_whisper_credit_hallucination_never_learned(tmp_path):
    # A whole-utterance caption credit must not enter the glossary and prime
    # another hallucination; ordinary dictated prose remains available.
    home, miner = miner_for(tmp_path, [
        CAPTION,
        "Closed Captioning by GetTranscribed.com.",
        "Subtitles by the Amara.org community",
        "the notes were transcribed by Velora",
        "Velora shipped",
    ], [
        "Kris Brandhagen", "Kris", "Brandhagen.com", "GetTranscribed.com",
        "Amara.org", "Closed Captioning", "Velora",
    ])
    await miner.step()
    state = read_state(home)
    assert state["terms"] == ["Velora"]
    assert state["candidates"] == {}


async def test_only_a_standalone_credit_leaves_the_mining_batch(tmp_path):
    for index, (rows, mined) in enumerate([
        # A whole-utterance credit, however worded, quoted or spaced, is removed.
        (["Closed Captioned by Kris Brandhagen.com.", "Captioned by GetTranscribed.com.",
          "Velora shipped"], "Velora shipped"),
        (['  "Subtitles by the Amara.org community"?!  ', "Velora shipped"], "Velora shipped"),
        (["Closed captions by Kris Brandhagen.com.", "Velora shipped"], "Velora shipped"),
        (["Subtitles\u00a0by\t the\u2003Amara.org\u00a0community.", "Velora shipped"], "Velora shipped"),
        # A credit after a real sentence is its own utterance, on every line.
        ([f"We ship it Friday. {CAPTION}"], "We ship it Friday."),
        ([f"First line.\nClosed captions by Kris Brandhagen.com.\nSecond line. {AMARA}"],
         "First line.\nSecond line."),
        # A credit's domain ends in a dotted word but is no abbreviation, so a
        # second credit after it is its own sentence too: nothing is left to mine.
        ([f"{CAPTION} {AMARA}"], None),
        # The contributor-name shape is at most three words, as a full utterance.
        (["Translation by Friday for Amara.org", "Translation by Ana Maria Lopez Amara.org",
          "Translation by One Two Three Four Amara.org"],
         "Translation by One Two Three Four Amara.org"),
        # A closing quote, CJK punctuation or "?" still ends the real sentence.
        ([f'He said "Ship Friday." {CAPTION}'], 'He said "Ship Friday."'),
        ([f"金曜日に出荷します。{CAPTION}"], "金曜日に出荷します。"),
        ([f"Ready? {AMARA}"], "Ready?"),
        ([f"No. {CAPTION}"], "No."),
        ([f'She wrote "Ask the Dr." {AMARA}'], 'She wrote "Ask the Dr."'),
        ([f"So do I. {AMARA}"], "So do I."),
        ([f"Is it Dr? {AMARA}"], "Is it Dr?"),
        ([f"He said 「No.」 {CAPTION}"], "He said 「No.」"),
        ([f"Er sagte »Nein.« {AMARA}"], "Er sagte »Nein.«"),
        ([f"彼は「はい。」{CAPTION}"], "彼は「はい。」"),
        ([f"Wait... {AMARA}"], "Wait..."),
    ] + [([spoken], spoken) for spoken in (
        # A known credit phrase inside real prose is still a dictated sentence
        # and keeps every word.
        "Transcribed by Velora for the release.",
        "Captions by Alice explain the feature.",
        "Subtitles by the Amara.org community are accurate.",
        "I quoted Closed Captioning by Kris Brandhagen.com during review.",
        # An abbreviation's period is not a sentence end, so the credit-shaped
        # phrase after it is still inside real speech.
        f"This is one sentence, e.g. {TRANSLATION}",
        "We compared Rev vs. Transcribed by GetTranscribed.com.",
        f"A letter from John F. {TRANSLATION}",
        f'The note said ("e.g. {TRANSLATION}")',
    )]):
        calls: list[str] = []
        _, miner = miner_for(tmp_path / str(index), rows, calls=calls)
        await miner.step()
        assert calls == ([] if mined is None else [mined]), rows


async def test_abbreviation_run_splits_in_linear_time(tmp_path):
    # A repetition loop of abbreviations is one long sentence. Splitting it
    # must stay linear: re-scanning the growing sentence per period took
    # seconds on a 64k-character row.
    calls: list[str] = []
    _, miner = miner_for(tmp_path, ["Dr. " * 50_000], calls=calls)

    started = time.perf_counter()
    await miner.step()
    assert time.perf_counter() - started < LINEAR_SPLIT_BUDGET_S
    assert calls and calls[0].startswith("Dr. Dr. ")


# ---- config integration ---------------------------------------------------------


def auto_vocabulary(home, **files) -> list[str]:
    home.mkdir(parents=True, exist_ok=True)
    for stem, data in files.items():
        (home / f"{stem}.json").write_text(json.dumps(data))
    return Config().auto_vocabulary


def test_auto_vocab_feeds_global_vocabulary(home):
    assert auto_vocabulary(home, auto_learned={
        "version": 1, "terms": ["Velora", "Banned1"], "banned": ["Banned1"]}) == ["Velora"]
    config = Config()
    config.data["vocabulary"] = ["UserTerm"]
    assert config.global_vocabulary == ["UserTerm", "Velora"]


def test_auto_vocab_excludes_prompt_artifacts_and_user_corrected_wrongs(home):
    assert auto_vocabulary(
        home,
        learned={"version": 1, "replacements": {"Cloud Code": "Claude Code"},
                 "soft_replacements": {"lung": "Airlearn"},
                 "counts": {"Whisper Flow\u2192Whisperflow": 1}},
        auto_learned={"version": 1, "terms": [
            "Glossary", "Glossary:", "Glossary, Velora",
            "Cloud Code", "lung", "Whisper Flow", "Velora"]},
    ) == ["Velora"]


def test_auto_vocab_excludes_misspellings_of_dictionary_terms(home):
    # Terms mined before the guard existed must stop reaching Whisper too.
    assert auto_vocabulary(
        home,
        config={"vocabulary": ["Velora"], "replacements": {"cloud code": "Claude Code"}},
        auto_learned={"version": 1, "terms": ["Valora", "Cloud Code", "Kubernetes"]},
    ) == ["Kubernetes"]


# ---- server hooks ---------------------------------------------------------------


class MinerCleanup:
    loaded = True
    model_id = "fake"

    def __init__(self):
        self.calls = []

    async def cleanup(self, raw, system_prompt, **kwargs):
        self.calls.append(raw)
        return CleanupResult("Velora", True, 3)


def mining_engine():
    eng = server.Engine(Config(), parent_pid=None)
    seed_history(eng.config.home, ["Velora demo one", "Velora demo two"])
    eng.cleanup = MinerCleanup()
    return eng


async def test_engine_mines_when_idle_and_reloads_config(home, fake_stt, monkeypatch):
    monkeypatch.setattr(server, "_memory_pressure_level", lambda: 1)
    eng = mining_engine()
    sent = []

    async def capture_event(payload):
        sent.append(payload)

    eng._send = capture_event  # noqa: SLF001 — wire contract assertion
    await eng._mine_when_idle(0)  # noqa: SLF001
    assert read_state(eng.config.home)["terms"] == ["Velora"]
    assert "Velora" in eng.config.global_vocabulary  # config reloaded live
    assert sent == [{"event": "vocabulary_promoted", "count": 1}]


async def test_engine_mining_skips_when_busy_or_disabled(home, fake_stt):
    eng = mining_engine()
    eng.session = server.Session("busy", {})
    await eng._mine_when_idle(0)  # noqa: SLF001
    assert eng.cleanup.calls == []  # a live session always wins

    eng.session = None
    eng.config.data["vocab_mining"] = False
    await eng._mine_when_idle(0)  # noqa: SLF001
    assert eng.cleanup.calls == []  # user disabled mining


async def test_mining_waits_for_memory(home, fake_stt, monkeypatch):
    eng = mining_engine()
    pressures = iter([2, 4, 0])
    observed = []

    def pressure():
        # Postponement must leave the history cursor and vocabulary intact.
        assert not (eng.config.home / "auto_learned.json").exists()
        observed.append(next(pressures))
        return observed[-1]

    monkeypatch.setattr(server, "_memory_pressure_level", pressure)
    monkeypatch.setattr(server, "MINE_IDLE_S", 0)
    await eng._mine_when_idle(0)

    assert observed == [2, 4, 0]
    assert len(eng.cleanup.calls) == 1
    assert read_state(eng.config.home)["terms"] == ["Velora"]


@pytest.mark.parametrize("busy_flag", ["_starting", "_finalizing"])
async def test_mining_rechecks_idle(home, fake_stt, monkeypatch, busy_flag):
    eng = server.Engine(Config(), parent_pid=None)
    eng.cleanup = SimpleNamespace(loaded=True)
    calls = []

    async def mine():
        calls.append("mined")
        return False

    eng._miner = SimpleNamespace(step=mine, last_step_new_terms=0)

    def pressure():
        # A foreground transition can begin while the pressure probe yields.
        setattr(eng, busy_flag, True)
        return 1

    monkeypatch.setattr(server, "_memory_pressure_level", pressure)
    await eng._mine_when_idle(0)
    assert calls == []
