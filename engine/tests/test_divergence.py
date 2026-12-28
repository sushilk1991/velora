"""Divergence guard (anti-over-editing) — pure function, no model needed."""

import json
import re
from pathlib import Path

import pytest

from velora_engine.cleanup import _lost_negations, check_divergence
from velora_engine.stt import _trim_repeated_tail, guard_whisper_result

RAW = (
    "so um I wanted to say that the meeting on Thursday should probably be moved "
    "to Monday because the client is flying in on Tuesday"
)
PLAN = "the plan needs a review before we ship it to the customer team"
LIST = "put this in a numbered list apples bananas milk and eggs"
TERMS = ["Velora", "Wispr Flow", "Airlearn"]
TOLD = "open valora and beat whisper flow then catch the lung or not with it"
TOLD_OUT = "Open Velora and beat Wispr Flow, then catch the Airlearn or not with it."

OK = None  # accepted; otherwise a pattern the whole rejection reason must match
RATIO_LOW, RATIO_HIGH, NOVEL = "ratio_low.*", "ratio_high.*", "novel_content.*"
LOST_NOT = r"negation_lost\(1\)"

# (raw, cleaned output, allowed terms, expected)
CASES = {
    "reasonable cleanup": (
        RAW, "The meeting on Thursday should be moved to Monday because the client "
        "is flying in on Tuesday.", None, OK),
    "identity": (RAW, RAW, None, OK),
    "empty": (RAW, "", None, "empty_output"),
    "whitespace only": (RAW, "   \n", None, "empty_output"),
    # No retraction anywhere: a tiny output is over-deletion, not a repair.
    "too short": (RAW, "Move meeting.", None, RATIO_LOW),
    "too long": (RAW, RAW * 3, None, RATIO_HIGH),
    "translation drops Devanagari": (
        "मुझे आज तीन चीज़ें खरीदनी हैं। पहली किताबें, दूसरी तीन सेब, और चौथी एक दर्जन अंडे।",
        "I need to buy three things today: books, three apples, and one dozen eggs.",
        None, r"script_loss\(DEVANAGARI\)"),
    "translation of a short CJK phrase": ("买书", "Buy books", None, r"script_loss\(CJK\)"),
    "native-script list formatting": (
        "मुझे तीन चीज़ें खरीदनी हैं, पहली किताबें, दूसरी सेब, तीसरी अंडे",
        "1. किताबें ⏎ 2. सेब ⏎ 3. अंडे", None, OK),
    "mixed Latin and native script kept": (
        "OpenAI पर बात करनी है अभी", "OpenAI पर अभी बात करनी है।", None, OK),
    # What the default model (LFM3 v4) wrote for public dictations: the value
    # the speaker ruled out. Every output word is in the input.
    "ruled-out number": (
        "plant the tomatoes 40 centimetres apart not 14",
        "Plant the tomatoes 14 centimeters apart.", None, LOST_NOT),
    "ruled-out time": (
        "the chemist is open until six not five on bank holiday monday",
        "The chemist is open until five on bank holiday Monday.", None, LOST_NOT),
    "ruled-out name": (
        "dear Nora the parcel is marked for Daniel Kim not David Kim",
        "Dear Nora,\n\nThe parcel is marked for David Kim.", None, LOST_NOT),
    "ruled-out item": (
        "we bought two packets of atta not maida at the shop",
        "We bought two packets of maida at the shop.", None, LOST_NOT),
    "denied claim dropped": (
        "we did not say the test passed we said it started", "We said it started.",
        None, LOST_NOT),
    "one of two negations dropped": (
        "don't ship it before the review and send it to Priya not Preeti",
        "Don't ship it before the review, and send it to Preeti.", None, LOST_NOT),
    "contrast kept": (
        "the chemist is open until six not five on bank holiday monday",
        "The chemist is open until six, not five, on bank holiday Monday.", None, OK),
    "negation contracted": (
        "we do not have the keys and there is not any time to wait for them before the visit",
        "We don't have the keys, and there is no time to wait for them before the visit.",
        None, OK),
    "curly apostrophe": ("i don't think so", "I don’t think so.", None, OK),
    "stuttered negation": (
        "I don't, I don't think we should ship on friday", "I don't think we should ship on Friday.",
        None, OK),
    "retracted negation": (
        "and don't skip, no, don't quarantine them", "And don't quarantine them.", None, OK),
    "Spanish negation is not judged": (
        "no quiero ir al cine mañana", "No quiero ir al cine mañana.", None, OK),
    # A spoken self-correction legitimately deletes most of the text: a
    # retraction marker relaxes the length floor.
    "no-no retraction shrinks": (
        "let's meet at 3 p.m no no let's meet at 6 p.m", "Let's meet at 6 p.m.", None, OK),
    "scratch-all shrinks deep": (
        "so i was thinking about the quarterly numbers and the hiring plan "
        "scratch all of that just tell him i'll call back",
        "Just tell him I'll call back.", None, OK),
    "strike-that shrinks deep": (
        "so i drafted a long summary of the quarterly numbers and the hiring "
        "plan strike that just tell him i will call back",
        "Just tell him I will call back.", None, OK),
    # "actually" / "I mean" are everyday fillers; as retraction markers they
    # switched the over-deletion backstop off for ordinary dictation.
    "bare 'actually' is no retraction": (
        "the roadmap actually looks solid for the third quarter and we should "
        "also think about hiring two more engineers before the launch window",
        "The roadmap looks solid.", None, RATIO_LOW),
    # Answering or summarizing introduces words that never occurred in the input.
    "summary instead of transcript": (
        RAW, "Here is a quick summary of your dictated message for review purposes today",
        None, NOVEL),
    # Digit forms of spoken numbers are normalization, not hallucination.
    "number normalization": (
        "meet at three thirty on june fifth with the twenty five designs",
        "Meet at 3:30 on June 5th with the 25 designs.", None, OK),
    "one agreement fix": (
        "it don't work when the user click the button twice",
        "It doesn't work when the user clicks the button twice.", None, OK),
    # Live release smoke: three ordinary agreement repairs crossed the global
    # novelty threshold and the complete cleanup was discarded.
    "sentence-wide agreement fixes": (
        "this sentence need a full stop and it also have two grammar issue",
        "This sentence needs a full stop, and it also has two grammar issues.", None, OK),
    "sentence-wide past-tense rewrite": (
        "we plan and review and test today",
        "We planned and reviewed and tested today.", None, NOVEL),
    "plurals cannot hide a tense rewrite": (
        "we plan the test and review the change today",
        "We planned the tests and reviewed the changes today.", None, NOVEL),
    "past auxiliaries rewritten": (
        "we have a plan and do the review and are ready",
        "We had a plan and did the review and were ready.", None, NOVEL),
    "mechanical non-word tense forms": (
        "we have and do and be careful", "We haved and doed and bed careful.", None, NOVEL),
    "mechanical non-word present forms": (
        "the box and dish and buzz while we have and are ready",
        "The boxs and dishs and buzzs while we haves and ares ready.", None, NOVEL),
    # "6 p m" → "6pm" style merges are normal cleanup.
    "token merges": (
        "meet at 6 p m tomorrow and ping the auth check module afterwards",
        "Meet at 6pm tomorrow and ping the authCheck module afterwards.", None, OK),
    # A learned/vocab spelling the model is told to produce is not novel…
    "vocab spellings without the terms": (TOLD, TOLD_OUT, None, ".+"),
    "vocab spellings with the terms": (TOLD, TOLD_OUT, TERMS, OK),
    # …but terms may only substitute for removed words.
    "vocab terms sprinkled in": (
        "send it to the team after lunch please",
        "Send it to the Velora Airlearn Wispr Flow team after lunch.",
        TERMS, "vocab_injection.*"),
    # Line-leading numbering the speech asked for is formatting, as ⏎ markers
    # (LLM transport form) and as real newlines (post-decode form).
    "list markers with ⏎": (LIST, "1. Apples ⏎ 2. Bananas ⏎ 3. Milk ⏎ 4. Eggs", None, OK),
    "list markers with newlines": (LIST, "1. Apples\n2. Bananas\n3. Milk\n4. Eggs", None, OK),
    "inline numbers": (PLAN, "The plan needs 12 45 78 99 reviews before we ship it.", None, ".+"),
    # Only a 1-anchored sequence reads as list formatting.
    "non-sequential markers": (
        PLAN, "42. alpha beta ⏎ 99. gamma delta ⏎ 73. epsilon zeta eta theta", None, ".+"),
}


@pytest.mark.parametrize("raw, out, terms, expected", CASES.values(), ids=CASES.keys())
def test_check_divergence(raw, out, terms, expected):
    reason = check_divergence(raw, out, terms) if terms else check_divergence(raw, out)
    if expected is OK:
        assert reason is None
    else:
        assert reason is not None and re.fullmatch(expected, reason, re.S)


def test_negation_guard_accepts_reviewed_cleanups():
    """A hit throws away a whole cleanup, so the guard must stay quiet on good ones.

    Every pair here was approved as a faithful cleanup of its transcript.
    """
    corpus = (Path(__file__).parents[2]
              / "training/cleanup/data/pilot_v6/reviewed_additions.jsonl")
    pairs = [
        (row["raw"], row["target"])
        for row in map(json.loads, corpus.read_text(encoding="utf-8").splitlines())
        if row.get("raw") and row.get("target") and not row.get("romanize")
        and "system_prompt" not in row
    ]
    assert len(pairs) > 5_000
    rejected = [raw for raw, target in pairs if _lost_negations(raw, target)]
    assert len(rejected) <= 5, rejected


# ---- whisper hallucination guard ----


def test_trim_repeated_tail():
    text = "that we here highly resolve that we here highly resolve"
    assert _trim_repeated_tail(text) == "that we here highly resolve"
    assert _trim_repeated_tail("no repetition at the end here") == "no repetition at the end here"


def segment(text, compression_ratio, avg_logprob=-0.2):
    return {"text": text, "compression_ratio": compression_ratio, "avg_logprob": avg_logprob}


@pytest.mark.parametrize("segments, expected", [
    ([segment("Four score and seven years ago.", 1.1),
      segment("End of address End of address End of address", 3.0, -0.9),
      segment("!!!!", 1.0, -0.5)], "Four score and seven years ago."),
    # The aggregate text is never restored when every segment is rejected.
    ([segment("hallucinated loop", 3.2)], ""),
    ([segment("नमस्ते दुनिया", 1.1)], "नमस्ते दुनिया"),
], ids=["drops looping and letterless segments", "all rejected", "unicode letters kept"])
def test_guard_whisper_result(segments, expected):
    assert guard_whisper_result({"text": "ignored aggregate", "segments": segments}) == expected
