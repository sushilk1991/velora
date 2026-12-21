"""Chapters cite real transcript blocks; no synthetic word timestamps."""

# The imported engine fixture shares its name with test arguments.
# ruff: noqa: F811

import asyncio
from types import SimpleNamespace

from test_meetings import NotesModel, notes_failed, notes_ready, notes_reply, open_client
from test_server import engine  # noqa: F401

from velora_engine.meeting_intelligence import chapters_in_chunk, prepare_passages, validate_chapters
from velora_engine.meeting_notes import parse_notes_json, merge_notes


def passages():
    return [
        {"key": "me:0", "text": "The launch budget is approved.", "start_ms": 0, "end_ms": 60000},
        {"key": "them:0", "text": "We will prepare the launch plan.", "start_ms": 1000, "end_ms": 61000},
        {"key": "me:1", "text": "Now the onboarding issue: simplify the welcome screen.", "start_ms": 60000, "end_ms": 120000},
    ]


def test_chapters_keep_actual_block_ranges_and_source_text():
    result = validate_chapters([
        {"title": "Launch budget and plan", "start_key": "me:0", "end_key": "them:0"},
        {"title": "Simplify onboarding", "start_key": "me:1", "end_key": "me:1"},
    ], passages())
    assert [c["title"] for c in result] == ["Launch budget and plan", "Simplify onboarding"]
    assert result[0]["startText"] == "The launch budget is approved."
    assert result[0]["endText"] == "We will prepare the launch plan."
    assert result[1]["startKey"] == "me:1"


def test_model_may_copy_displayed_at_marker_without_losing_valid_chapters():
    proposals = [
        {"title": "Launch", "start_key": "@me:0", "end_key": "@them:0"},
        {"title": "Unknown", "start_key": "@missing", "end_key": "@missing"},
    ]
    visible = chapters_in_chunk(proposals, "[@me:0] Launch\n[@them:0] Plan")
    result = validate_chapters(visible, passages())
    assert len(result) == 1
    assert result[0]["startKey"] == "me:0" and result[0]["endKey"] == "them:0"


def test_chapters_reject_unknown_reversed_duplicate_and_overlapping_sources():
    candidates = [
        {"title": "Invented", "start_key": "missing", "end_key": "me:1"},
        {"title": "Reversed", "start_key": "me:1", "end_key": "me:0"},
        {"title": "Launch", "start_key": "me:0", "end_key": "them:0"},
        {"title": "Duplicate checkpoint", "start_key": "me:0", "end_key": "them:0"},
        {"title": "Overlapping", "start_key": "them:0", "end_key": "me:1"},
    ]
    assert len(validate_chapters(candidates, passages())) == 1


def test_invalid_passages_cannot_create_chapters():
    assert prepare_passages([{"key": "me:0", "text": "", "start_ms": 0, "end_ms": 1}]) == []
    assert prepare_passages(passages() + [passages()[0]]) == []
    assert validate_chapters([], passages()) == []
    assert validate_chapters([{"title": "Anything", "start_key": "me:0", "end_key": "me:0"}], []) == []


def test_optional_chapters_survive_map_merge_but_legacy_notes_keep_contract():
    legacy = '{"summary":"S","decisions":[],"action_items":[]}'
    assert parse_notes_json(legacy) == {"summary": "S", "decisions": [], "action_items": []}
    value = parse_notes_json(legacy[:-1] + ',"chapters":[{"title":"Launch", "start_key":"me:0", "end_key":"them:0"}]}')
    assert value and merge_notes([value])["chapters"] == value["chapters"]
    assert parse_notes_json(legacy[:-1] + ',"chapters":"bad"}') is None


def test_untrusted_chapter_keys_and_titles_are_ignored():
    assert validate_chapters([
        {"title": "Bad", "start_key": ["me:0"], "end_key": "me:0"},
        {"title": "Bad", "start_key": "me:0", "end_key": {}},
        {"title": "x" * 161, "start_key": "me:0", "end_key": "me:0"},
    ], passages()) == []
    assert prepare_passages([dict(passages()[0], key="../../outside")]) == []


def test_adjacent_same_topics_merge_without_duplicate_checkpoint_chapters():
    result = validate_chapters([
        {"title": "Launch", "start_key": "me:0", "end_key": "me:0"},
        {"title": "launch", "start_key": "them:0", "end_key": "them:0"},
    ], passages())
    assert len(result) == 1 and result[0]["endKey"] == "them:0"


def test_model_chapters_must_cite_only_the_chunk_it_saw():
    assert chapters_in_chunk([
        {"title": "Launch", "start_key": "me:0", "end_key": "me:0"},
        {"title": "Unseen real block", "start_key": "me:0", "end_key": "me:1"},
        {"title": "Malformed", "start_key": [], "end_key": {}},
    ], "[@me:0] A launch discussion") == [
        {"title": "Launch", "start_key": "me:0", "end_key": "me:0"}]


# ---- over the wire, on the isolated engine fixture ----

_LAUNCH = {"title": "Launch", "start_key": "me:0", "end_key": "them:0"}


async def test_cancelled_chapter_generation_has_no_ready_result(engine):
    eng, sock = engine
    entered, release = asyncio.Event(), asyncio.Event()

    async def answer(_call):
        entered.set()
        await release.wait()
        return notes_reply("S", chapters=[_LAUNCH])

    eng.cleanup = NotesModel(answer)
    client = await open_client(sock)
    await client.send_json({"cmd": "meeting_notes", "id": "cancel-chapters", "meeting_id": "m",
                            "transcript": "A real meeting.", "passages": passages()})
    await client.recv_event("meeting_notes_accepted")
    await asyncio.wait_for(entered.wait(), timeout=2)
    await client.send_json({"cmd": "meeting_notes_cancel", "id": "cancel-chapters"})
    # The command must be processed before the in-flight model returns.
    for _ in range(100):
        if eng._meeting_notes_cancel:
            break
        await asyncio.sleep(0.01)
    assert eng._meeting_notes_cancel
    release.set()
    failed = await client.recv_event("meeting_notes_failed")
    assert failed["code"] == "cancelled"
    assert not eng._meeting_notes_running


async def test_foreground_preemption_retries_same_chapter_context(engine):
    eng, sock = engine

    def answer(call):
        if call.n == 1:
            eng._meeting_notes_preempt.set()
        return notes_reply("Launch approved", chapters=[_LAUNCH])

    eng.cleanup = model = NotesModel(answer)
    ready = await notes_ready(await open_client(sock), "A real meeting.", passages=passages())
    assert len(model.calls) == 2 and model.calls[0].raw == model.calls[1].raw
    assert len(ready["chapters"]) == 1
    assert not eng._meeting_notes_running


async def test_chapter_schema_error_still_reports_notes_failure(engine):
    eng, sock = engine
    eng.cleanup = NotesModel(lambda _call: SimpleNamespace(
        applied=True, text='{"summary":42,"chapters":[]}'))
    failed = await notes_failed(await open_client(sock), "A real meeting.", passages=passages())
    assert failed["code"] == "generation_failed"
    assert not eng._meeting_notes_running
