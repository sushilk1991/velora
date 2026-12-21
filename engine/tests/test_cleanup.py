"""Cleanup-model prompt preparation, cache reuse, and deadline behavior."""

from __future__ import annotations

from typing import Any
import asyncio
import contextlib
import importlib
import threading
import time
from types import SimpleNamespace

import mlx.core as mx
import mlx_lm
import pytest

import velora_engine.cleanup as cleanup_mod
from velora_engine.cleanup import (
    CleanupEngine,
    CleanupResult,
    COPY_DRAFT_PASS_TOKENS,
    _PrefixCancelled,
    _copy_draft,
    _restore_prompt_cache,
    _snapshot_prompt_cache,
)


class CharacterTokenizer:
    """Deterministic tokenizer whose token boundaries are visible in tests."""

    @staticmethod
    def apply_chat_template(messages, **_kwargs):
        system = messages[0]["content"]
        user = messages[1]["content"]
        return [ord(c) for c in f"<system>{system}</system><user>{user}"]

    @staticmethod
    def encode(text):
        return [ord(c) for c in text]


class FakeCache:
    def __init__(self, state: Any = None, meta_state: Any = "fake"):
        self._state = [] if state is None else state
        self._meta_state = meta_state

    @property
    def state(self):
        return self._state

    @state.setter
    def state(self, value):
        self._state = value

    @property
    def meta_state(self):
        return self._meta_state

    @meta_state.setter
    def meta_state(self, value):
        self._meta_state = value

    @classmethod
    def from_state(cls, state, meta_state):
        return cls(state, meta_state)


class RecordingCleanup(CleanupEngine):
    def __init__(self):
        super().__init__("fake")
        self._tokenizer = CharacterTokenizer()
        self._model = object()
        self.loaded = True
        self.prefilled: list[int] = []
        self.extended: list[list[int]] = []
        self.cache_creations = 0

    def _make_prompt_cache(self):
        self.cache_creations += 1
        return [FakeCache()]

    def _prefill_tokens_locked(self, tokens, cancel_event=None):
        self.prefilled = list(tokens)
        return [FakeCache([list(tokens)], "prepared")]

    def _prefill_into_cache_locked(self, cache, tokens, cancel_event=None):
        if cancel_event is not None and cancel_event.is_set():
            raise _PrefixCancelled
        self.extended.append(list(tokens))
        if not cache[0].state:
            cache[0].state = [[]]
        cache[0].state[0].extend(tokens)
        return cache


class WarmStepCleanup(RecordingCleanup):
    """Counts the one-token warm-up forward instead of running a model."""

    def __init__(self):
        super().__init__()
        self.warm_steps: list[int] = []

    def _warm_step_locked(self, tokens, snapshot):
        self.warm_steps.append(len(tokens))


@pytest.fixture
def make_engine():
    """Build cleanup engines that are closed when the test ends."""
    engines = []

    def make(kind=RecordingCleanup, *args, **kwargs):
        engines.append(kind(*args, **kwargs))
        return engines[-1]

    yield make
    for engine in engines:
        engine.close()


@pytest.fixture
def engine(make_engine):
    return make_engine()


def generates(monkeypatch, *steps, before=lambda: None):
    """Make mlx_lm generate `steps`: each a text, or a callable run first."""

    def generate(*_args, **_kwargs):
        before()
        count = 0
        for step in steps:
            if callable(step):
                step()
                continue
            count += 1
            yield SimpleNamespace(text=step, token=count, generation_tokens=count)

    monkeypatch.setattr(mlx_lm, "stream_generate", generate)


def never_generates(monkeypatch, why):
    def generate(*_args, **_kwargs):
        raise AssertionError(why)
        yield

    monkeypatch.setattr(mlx_lm, "stream_generate", generate)


async def test_prepare_prefix_caches_only_exact_common_prompt_tokens(engine):
    result = await engine.prepare_prefix([
        ("stable instructions", "alpha transcript"),
        ("stable instructions plus volatile entity", "zulu transcript"),
    ])
    first = engine._prompt_tokens("stable instructions", "alpha transcript")
    second = engine._prompt_tokens(
        "stable instructions plus volatile entity", "zulu transcript"
    )
    expected = []
    for left, right in zip(first, second):
        if left != right:
            break
        expected.append(left)
    assert result.applied is True
    assert result.tokens == len(expected)
    assert engine.prefilled == expected


@pytest.mark.parametrize("unhealthy, reason", [
    (False, "insufficient_candidates"),  # one candidate would cache its transcript
    (True, "llm_unhealthy"),  # refused without queueing
])
async def test_prepare_prefix_refuses_without_prefilling(engine, unhealthy, reason):
    engine.unhealthy = unhealthy
    result = await engine.prepare_prefix([("stable", "private transcript")])

    assert result.applied is False
    assert result.reason == reason
    assert engine.prefilled == []
    assert engine._prepared_cache is None


async def test_prepare_prefix_extends_the_warm_snapshot_instead_of_the_whole_prompt(make_engine):
    # Stop-time preparation for a new app/mode must cost only the delta after
    # the static snapshot (~600 tokens), not the whole ~3k-token prompt.
    engine = make_engine(WarmStepCleanup)
    engine._warm("stable instructions")
    static_tokens = list(engine._prepared_tokens)
    system = "stable instructions\n\nFormatting strength: FULL."
    engine.prefilled = []

    result = await engine.prepare_prefix([
        (system, "alpha"),
        (system + "\n\nScreen context", "zulu"),
    ])

    assert result.applied is True
    assert result.tokens == len(engine._prepared_tokens)
    assert engine.prefilled == []
    assert engine.extended == [engine._prepared_tokens[len(static_tokens):]]
    assert engine._fallback_prepared_tokens == static_tokens
    assert engine.warm_steps == []


async def test_prepare_prefix_of_installed_prefix_only_warms_the_model(make_engine):
    # An idle writing model pays ~600 ms to page its weights back in on the
    # first forward. Re-preparing a prefix that is already installed must run
    # one warm-up step over it and never re-prefill it.
    engine = make_engine(WarmStepCleanup)
    candidates = [
        ("stable instructions", "alpha"),
        ("stable instructions plus entity", "zulu"),
    ]
    first = await engine.prepare_prefix(candidates)
    prepared = list(engine._prepared_tokens)
    engine.prefilled = []

    second = await engine.prepare_prefix(candidates)

    assert second.applied is True
    assert second.tokens == first.tokens == len(prepared)
    assert engine.prefilled == []
    assert engine.extended == []
    assert engine.warm_steps == [len(prepared)]
    assert engine._prepared_tokens == prepared


async def test_cancelled_prefix_preparation_keeps_last_completed_snapshot(engine):
    engine._prepared_tokens = [1, 2, 3]
    engine._prepared_cache = _snapshot_prompt_cache([FakeCache([[1, 2, 3]])])
    cancel = threading.Event()
    cancel.set()

    result = await engine.prepare_prefix(
        [("new stable prompt", "transcript")], cancel_event=cancel
    )

    assert result.applied is False
    assert result.reason == "cancelled"
    _cache, common, hit = engine._cache_for_tokens([1, 2, 3, 4])
    assert (common, hit) == (3, True)


async def test_prepared_prefix_is_forked_for_every_matching_request(engine):
    await engine.prepare_prefix([
        ("stable", "alpha"),
        ("stable plus dynamic", "zulu"),
    ])
    prepared = list(engine._prepared_tokens)
    full = prepared + [91, 92, 93]

    first_cache, first_common, first_hit = engine._cache_for_tokens(full)
    first_cache[0].state[0].append(999)
    second_cache, second_common, second_hit = engine._cache_for_tokens(full)

    assert (first_common, first_hit) == (len(prepared), True)
    assert (second_common, second_hit) == (len(prepared), True)
    assert first_cache is not second_cache
    assert second_cache[0].state == [prepared]


def test_prompt_cache_snapshot_copies_containers_not_model_arrays():
    model_array = object()
    original = [FakeCache([[model_array]], {"offsets": [3]})]
    snapshot = _snapshot_prompt_cache(original)
    original[0].state[0].append("mutation")
    original[0].meta_state["offsets"].append(4)

    restored = _restore_prompt_cache(snapshot)
    assert restored[0].state == [[model_array]]
    assert restored[0].state[0][0] is model_array
    assert restored[0].meta_state == {"offsets": [3]}


def test_prepared_prefix_mismatch_uses_fresh_cache(engine):
    engine._prepared_tokens = [1, 2, 3]
    engine._prepared_cache = _snapshot_prompt_cache([FakeCache([[1, 2, 3]])])
    cache, common, hit = engine._cache_for_tokens([1, 9, 3, 4])
    assert common == 0
    assert hit is False
    assert engine.cache_creations == 1
    assert cache[0].state == []


def test_copy_draft_continues_the_transcript_after_the_output_tail():
    source = [ord(c) for c in "we should ship it today"]
    output = [ord(c) for c in "We should sh"]

    # " sh" first appears in " should"; the cursor says output is past it.
    draft, start = _copy_draft(source, output, cursor=len("we should"), limit=11)

    assert "".join(map(chr, draft)) == "ip it today"
    assert start == len("we should sh")
    # A one-token tail matches too often by chance to draft from.
    assert _copy_draft(source, [ord("Q"), ord("w")], cursor=0, limit=11) == ([], 0)


EOS = 0
# "uh" is dropped and "," inserted mid-draft: two rejected drafts.
RAW = "we should uh ship it today okay"
TARGET = "We should ship it today, okay."


class DraftTokenizer(CharacterTokenizer):
    eos_token_ids = {EOS}

    @staticmethod
    def decode(tokens):
        return "".join(chr(t) for t in tokens)


class GreedyOracle:
    """Fake model whose greedy output is ``target``, then EOS.

    It reads the whole fed history from the cache, the way a recurrent layer
    carries it: a rejected draft left in the cache derails every later token.
    """

    vocab = 128

    def __init__(self, target: str):
        self.target = [ord(c) for c in target] + [EOS]
        self.prompt: list[int] = []
        self.forwards = 0
        self.pass_sizes: list[int] = []

    def next_token(self, history: list[int]) -> int:
        output = history[len(self.prompt):]
        if output != self.target[:len(output)] or len(output) >= len(self.target):
            return ord("?")
        return self.target[len(output)]

    def __call__(self, inputs, cache):
        self.forwards += 1
        self.pass_sizes.append(inputs.shape[1])
        if not cache[0].state:
            cache[0].state = [[]]
        history = cache[0].state[0]
        rows = []
        for token in inputs[0].tolist():
            history.append(token)
            row = [0.0] * self.vocab
            row[self.next_token(history)] = 1.0
            rows.append(row)
        return mx.array([rows])


@pytest.fixture
def oracle_cleanup(make_engine, monkeypatch):
    """RecordingCleanup on a GreedyOracle that turns `raw` into `target` under
    the "rules" prompt; stock generation steps one token."""

    def make(raw=RAW, target=TARGET, tokenizer=DraftTokenizer):
        engine = make_engine()
        engine._tokenizer = tokenizer()
        oracle = GreedyOracle(target)
        engine._model = oracle
        oracle.prompt = engine._prompt_tokens("rules", raw)
        # Copy-draft runs only on benched models; treat the fake as one.
        monkeypatch.setattr(cleanup_mod, "COPY_DRAFT_MODELS", frozenset({engine.model_id}))

        def one_token_at_a_time(model, _tokenizer, prompt, max_tokens, prompt_cache, **_kwargs):
            engine._prefill_into_cache_locked(prompt_cache, list(prompt[:-1]))
            pending = list(prompt[-1:])
            for count in range(1, max_tokens + 1):
                token = int(mx.argmax(model(mx.array([pending]), prompt_cache)[0, -1]).item())
                if token == EOS:
                    return
                yield SimpleNamespace(text=chr(token), token=token, generation_tokens=count)
                pending = [token]

        monkeypatch.setattr(mlx_lm, "stream_generate", one_token_at_a_time)
        return engine, oracle

    return make


@contextlib.contextmanager
def recorded_generation_context(monkeypatch):
    """Swap mlx_lm's wired_limit and generation stream for recorders.

    Yields (stream, wired): the stream to expect model calls on, and the
    wired-limit events in order: ("enter", streams) then ("exit", None).
    """
    # `mlx_lm.generate` as an attribute is the generate() function.
    generate_mod = importlib.import_module("mlx_lm.generate")
    stream = mx.new_stream(mx.default_device())
    wired: list[tuple[str, Any]] = []

    @contextlib.contextmanager
    def recording_wired_limit(_model, streams=None):
        wired.append(("enter", streams))
        try:
            yield
        finally:
            wired.append(("exit", None))

    monkeypatch.setattr(generate_mod, "generation_stream", stream)
    monkeypatch.setattr(generate_mod, "wired_limit", recording_wired_limit)
    yield stream, wired


def _observed_model(oracle, on_forward):
    """The oracle as a model callable that runs ``on_forward(n)`` first."""

    def model(inputs, cache):
        on_forward(oracle.forwards + 1)
        return oracle(inputs, cache)

    return model


def test_dictation_cleanup_verifies_transcript_drafts_in_bulk(oracle_cleanup):
    engine, oracle = oracle_cleanup()

    result = engine._run(RAW, "rules", timeout_ms=1_000, copy_draft=True)

    assert result.applied is True
    assert result.text == TARGET
    # Stock greedy decoding needs one forward per output token plus EOS;
    # drafts cut that by at least a third, in passes no longer than the
    # cheap size (the first pass is the transcript's last prompt token).
    assert oracle.forwards <= (len(TARGET) + 1) * 2 // 3
    assert max(oracle.pass_sizes) <= COPY_DRAFT_PASS_TOKENS


@pytest.mark.parametrize("kwargs, benched", [
    ({"check_ratio": False}, True),  # a transformation
    ({"check_ratio": True}, True),  # dictation: check_ratio does not imply drafts
    ({"copy_draft": True}, False),  # requested on a model that was never benched
])
def test_one_token_decoding_unless_copy_draft_is_requested_on_a_benched_model(
    oracle_cleanup, monkeypatch, kwargs, benched,
):
    engine, oracle = oracle_cleanup()
    if not benched:
        monkeypatch.setattr(cleanup_mod, "COPY_DRAFT_MODELS", frozenset())

    result = engine._run(RAW, "rules", timeout_ms=1_000, **kwargs)

    assert result.text == TARGET
    assert oracle.forwards == len(TARGET) + 1


SYSTEM = "stable instructions\n\nFormatting strength: FULL."


def clean_extending_the_warm_prefix(engine, monkeypatch):
    """Clean under a runtime prompt that extends the warm static one, and
    check that the model saw exactly that prompt, cached part included."""
    observed: list[int] = []

    def generate(*_args, prompt, prompt_cache, **_kwargs):
        observed.extend(prompt_cache[0].state[0])
        observed.extend(prompt)
        yield SimpleNamespace(text="fixed", token=1, generation_tokens=1)

    monkeypatch.setattr(mlx_lm, "stream_generate", generate)
    result = engine._run(
        "raw transcript",
        SYSTEM,
        timeout_ms=100,
        check_ratio=False,
        prefix_candidates=[(SYSTEM, "alpha transcript"), (SYSTEM, "zulu transcript")],
    )
    assert result.applied is True
    assert result.text == "fixed"
    assert observed == engine._prompt_tokens(SYSTEM, "raw transcript")


def test_runtime_prefix_extension_preserves_exact_prompt_and_static_fallback(
    engine, monkeypatch,
):
    engine._warm("stable instructions")
    static_tokens = list(engine._prepared_tokens)

    clean_extending_the_warm_prefix(engine, monkeypatch)

    assert len(engine._prepared_tokens) > len(static_tokens)
    assert engine._fallback_prepared_tokens == static_tokens
    assert engine.extended == [
        engine._prepared_tokens[len(static_tokens):]
    ]

    # Another mode's runtime prompt still reuses the whole static warm cache.
    other_mode = engine._prompt_tokens(
        "stable instructions\n\nRomanize output.",
        "raw transcript",
    )
    _cache, common, hit = engine._cache_for_tokens(other_mode)
    assert hit is True
    assert common == len(static_tokens)
    assert common > len("<system>stable instructions")


@pytest.mark.parametrize("failing", ["prefill", "snapshot"])
def test_failed_runtime_prefix_extension_keeps_the_clean_static_pair(
    engine, monkeypatch, failing,
):
    engine._warm("stable instructions")
    static_tokens = list(engine._prepared_tokens)
    static_snapshot = engine._prepared_cache

    def partial_then_fail(cache, tokens, cancel_event=None):
        cache[0].state[0].extend(tokens[:3])
        raise RuntimeError("prefill failed")

    def snapshot_fails(_cache):
        raise RuntimeError("snapshot failed")

    if failing == "prefill":
        monkeypatch.setattr(engine, "_prefill_into_cache_locked", partial_then_fail)
    else:
        monkeypatch.setattr(cleanup_mod, "_snapshot_prompt_cache", snapshot_fails)

    clean_extending_the_warm_prefix(engine, monkeypatch)

    assert engine._prepared_tokens == static_tokens
    assert engine._prepared_cache is static_snapshot


def test_action_prefix_is_session_scoped_and_cleanup_prefix_survives(engine, monkeypatch):
    engine._warm("stable dictation instructions")
    dictation_tokens = list(engine._prepared_tokens)
    dictation_snapshot = engine._prepared_cache
    action_system = "independent action agent protocol"
    clear_calls = []
    generates(monkeypatch, "fixed")
    monkeypatch.setattr(mx, "clear_cache", lambda: clear_calls.append(1))

    result = engine._run(
        "open Slack",
        action_system,
        timeout_ms=100,
        check_ratio=False,
        prefix_candidates=[(action_system, "alpha action"), (action_system, "zulu action")],
        cache_scope="action",
    )

    assert result.applied is True
    assert engine._action_prepared_tokens
    assert engine._action_prepared_cache is not None
    assert engine._prepared_tokens == dictation_tokens
    assert engine._prepared_cache is dictation_snapshot

    action_request = engine._action_prepared_tokens + [999]
    _cache, common, hit = engine._cache_for_tokens(action_request)
    assert (common, hit) == (0, False)
    _cache, common, hit = engine._cache_for_tokens(
        action_request, cache_scope="action"
    )
    assert (common, hit) == (len(engine._action_prepared_tokens), True)

    stable_action_tokens = list(engine._action_prepared_tokens)
    stable_action_snapshot = engine._action_prepared_cache
    engine._install_prepared_prefix(
        stable_action_tokens + [1, 2, 3],
        [FakeCache([[1, 2, 3]])],
        cache_scope="action",
    )
    assert engine._action_prepared_tokens == stable_action_tokens
    assert engine._action_prepared_cache is stable_action_snapshot

    engine._release_action_memory()

    assert engine._action_prepared_tokens == []
    assert engine._action_prepared_cache is None
    assert engine._prepared_tokens == dictation_tokens
    assert engine._prepared_cache is dictation_snapshot
    assert clear_calls == [1]


def test_unrelated_prefix_cannot_evict_the_smaller_warm_base(engine):
    engine._warm("stable dictation instructions")
    base_tokens = list(engine._prepared_tokens)
    base_snapshot = engine._prepared_cache
    unrelated = engine._prompt_tokens(
        "independent verifier with a much longer changing UI tree", "a")
    engine._install_prepared_prefix(
        unrelated,
        [FakeCache([list(unrelated)], "verifier")],
    )

    assert engine._prepared_tokens == unrelated
    assert engine._fallback_prepared_tokens == base_tokens
    assert engine._fallback_prepared_cache is base_snapshot

    even_larger = unrelated + list(range(100))
    engine._install_prepared_prefix(
        even_larger,
        [FakeCache([list(even_larger)], "larger")],
    )
    assert engine._fallback_prepared_tokens == base_tokens
    assert engine._fallback_prepared_cache is base_snapshot


def test_soft_deadline_starts_after_first_output_token(engine, monkeypatch):
    engine._cache_for_tokens = (
        lambda _tokens, cache_scope=None: ([FakeCache()], 7, True)
    )
    # A prefill longer than the 10ms output budget, then a prompt token.
    generates(monkeypatch, "fixed", before=lambda: time.sleep(0.03))

    result = engine._run("raw", "system", timeout_ms=10, check_ratio=False)

    assert result.applied is True
    assert result.text == "fixed"
    assert result.reason is None
    assert result.ttft_ms >= 20
    assert result.input_tokens == len(engine._prompt_tokens("system", "raw"))


def test_soft_deadline_still_bounds_slow_output(engine, monkeypatch):
    engine._cache_for_tokens = (
        lambda _tokens, cache_scope=None: ([FakeCache()], 0, False)
    )
    generates(monkeypatch, "fixed", lambda: time.sleep(0.03), " too late")

    result = engine._run("raw", "system", timeout_ms=10, check_ratio=False)

    assert result.applied is False
    assert result.text == "raw"
    assert result.reason == "timeout"


def test_cooperative_cancel_is_not_reported_as_quality_timeout(engine, monkeypatch):
    event = threading.Event()
    event.set()
    never_generates(monkeypatch, "cancelled cleanup should not enter generation")

    result = engine._run(
        "raw", "system", timeout_ms=10, check_ratio=False, cancel_event=event
    )

    assert result.applied is False
    assert result.reason == "cancelled"


@pytest.mark.parametrize("cancel_at", [0, 256, 1024])
def test_prefill_cancel_is_safe(engine, monkeypatch, cancel_at):
    cancel = threading.Event()
    completed = []
    caches = []
    released = []

    def prefill(*_args, **kwargs):
        caches.append(kwargs["prompt_cache"])
        progress = kwargs.get("prompt_progress_callback", lambda *_: None)
        for processed in [0, 256, 1024]:
            if processed == cancel_at:
                cancel.set()
            progress(processed, 1024)
            completed.append(processed)
        yield SimpleNamespace(text="raw", token=1, generation_tokens=1)

    monkeypatch.setattr(mlx_lm, "stream_generate", prefill)
    monkeypatch.setattr(mx, "clear_cache", lambda: released.append(list(caches[-1])))
    engine._warm("system")
    snapshot = engine._prepared_cache
    # check_ratio=False keeps stream_generate's own prefill; dictation's
    # copy-draft prefill is covered by the test below.
    result = engine._run(
        "raw", "system", timeout_ms=100, check_ratio=False, cancel_event=cancel,
    )

    assert result.reason == "cancelled"
    assert completed == [step for step in [0, 256, 1024] if step < cancel_at]
    assert result.text == "raw"
    assert result.applied is False
    assert engine.loaded is True
    assert engine.unhealthy is False
    assert engine._prepared_cache is snapshot
    assert released == [[]]

    # A later uncancelled request must use the same warm model normally.
    final = engine._run("raw", "system", timeout_ms=100, check_ratio=False)
    assert final.text == "raw"
    assert final.applied is True


def test_copy_draft_prefill_cancel_keeps_the_warm_snapshot(oracle_cleanup):
    engine, oracle = oracle_cleanup()
    cancel = threading.Event()
    prefill = engine._prefill_into_cache_locked

    def cancelled_mid_prefill(cache, tokens, cancel_event=None):
        cancel.set()
        return prefill(cache, tokens, cancel_event)

    engine._prefill_into_cache_locked = cancelled_mid_prefill
    engine._warm("rules")
    snapshot = engine._prepared_cache
    result = engine._run(
        RAW, "rules", timeout_ms=1_000, cancel_event=cancel, copy_draft=True)

    assert result.reason == "cancelled"
    assert result.applied is False
    assert oracle.forwards == 0
    assert engine._prepared_cache is snapshot


def test_copy_draft_runs_inside_wired_limit_on_the_generation_stream(
    oracle_cleanup, monkeypatch,
):
    """Copy-draft sets up the GPU the way stream_generate does."""
    engine, oracle = oracle_cleanup()
    seen: list[tuple[bool, bool]] = []
    with recorded_generation_context(monkeypatch) as (stream, wired):
        engine._model = _observed_model(oracle, lambda _n: seen.append((
            wired[-1:] == [("enter", [stream])],
            mx.default_stream(mx.default_device()) == stream,
        )))
        result = engine._run(RAW, "rules", timeout_ms=1_000, copy_draft=True)

    assert result.text == TARGET
    assert seen and all(inside and on_stream for inside, on_stream in seen)
    assert wired == [("enter", [stream]), ("exit", None)]


def test_cancelled_stock_generation_is_closed_before_its_cache_is_cleared(engine, monkeypatch):
    engine._tokenizer = DraftTokenizer()
    caches: list[list[Any]] = []

    def make_prompt_cache():
        caches.append([FakeCache()])
        return caches[-1]

    engine._make_prompt_cache = make_prompt_cache
    cancel = threading.Event()
    closed_with: list[int] = []

    def generate(_model, _tokenizer, prompt, max_tokens, prompt_cache, **_kwargs):
        try:
            for count in range(1, max_tokens + 1):
                if count == 2:
                    cancel.set()
                yield SimpleNamespace(text="a", token=ord("a"), generation_tokens=count)
        finally:
            closed_with.append(len(prompt_cache))

    monkeypatch.setattr(mlx_lm, "stream_generate", generate)
    result = engine._run(
        "we should ship it today", "rules", timeout_ms=1_000, cancel_event=cancel)

    assert result.reason == "cancelled"
    # Closed while its cache still existed, then the cache was dropped.
    assert closed_with == [1]
    assert caches[-1] == []


def test_copy_draft_cancelled_between_passes_stops_and_closes(oracle_cleanup, monkeypatch):
    engine, oracle = oracle_cleanup()
    cancel = threading.Event()
    with recorded_generation_context(monkeypatch) as (_stream, wired):
        # Cancel lands after pass 1 computed its tokens, before pass 2.
        def cancel_after_first_pass(n):
            if n == 2:
                raise AssertionError("a pass ran after the cancel")

        model = _observed_model(oracle, cancel_after_first_pass)

        def first_pass_then_cancel(inputs, cache):
            logits = model(inputs, cache)
            cancel.set()
            return logits

        engine._model = first_pass_then_cancel
        engine._warm("rules")
        snapshot = engine._prepared_cache
        result = engine._run(
            RAW, "rules", timeout_ms=1_000, cancel_event=cancel, copy_draft=True)

        assert result.reason == "cancelled"
        assert result.applied is False
        assert oracle.forwards == 1
        assert wired[-1] == ("exit", None)
        assert engine._prepared_cache is snapshot


def test_copy_draft_timeout_mid_pass_returns_raw_and_closes(oracle_cleanup, monkeypatch):
    engine, oracle = oracle_cleanup()
    with recorded_generation_context(monkeypatch) as (_stream, wired):
        # Every pass after the first outlasts the whole output budget, so the
        # first token of pass 2 times out with the rest of that pass unread.
        engine._model = _observed_model(
            oracle, lambda n: time.sleep(0.05) if n > 1 else None)
        result = engine._run(RAW, "rules", timeout_ms=10, copy_draft=True)

    assert result.reason == "timeout"
    assert result.applied is False
    assert result.text == RAW
    assert 0 < result.output_tokens < len(TARGET)
    assert wired == [("enter", [wired[0][1][0]]), ("exit", None)]


class EndOfTurnTokenizer(DraftTokenizer):
    """Chat template with an end-of-turn EOS right after the user text, as
    Qwen's <|im_end|>: a draft copied past the transcript's end carries it."""

    @staticmethod
    def apply_chat_template(messages, **_kwargs):
        system = messages[0]["content"]
        user = messages[1]["content"]
        return (
            [ord(c) for c in f"<system>{system}</system><user>{user}"]
            + [EOS]
            + [ord(c) for c in "<bot>"]
        )


def test_copy_draft_stops_at_an_eos_drafted_from_the_prompt(oracle_cleanup):
    raw = "we should ship it today"
    engine, oracle = oracle_cleanup(raw, raw, tokenizer=EndOfTurnTokenizer)

    result = engine._run(raw, "rules", timeout_ms=1_000, copy_draft=True)

    assert result.applied is True
    assert result.text == raw
    assert result.output_tokens == len(raw)
    assert oracle.forwards < len(raw)


class HFCharacterTokenizer:
    """The Hugging Face surface mlx_lm's TokenizerWrapper reads."""

    eos_token_id = EOS
    bos_token = None
    chat_template = None
    clean_up_tokenization_spaces = False
    apply_chat_template = staticmethod(CharacterTokenizer.apply_chat_template)

    @staticmethod
    def get_vocab():
        return {}

    @staticmethod
    def encode(text, add_special_tokens=False):
        return [ord(c) for c in text]

    @staticmethod
    def decode(tokens):
        return "".join(chr(t) for t in tokens if t != EOS)


CEILING_RAW = "we should ship it today"
CEILING_TARGET = "We should ship it today."


@pytest.mark.parametrize("copy_draft", [False, True], ids=["stock", "copy_draft"])
@pytest.mark.parametrize(
    ("max_tokens", "reason"),
    [(len(CEILING_TARGET) + 1, None), (len(CEILING_TARGET), "length")],
    ids=["eos_is_the_last_allowed_token", "ceiling_before_eos"],
)
def test_eos_at_the_token_ceiling_counts_the_same_in_both_decoders(
    engine, monkeypatch, copy_draft, max_tokens, reason
):
    """Real mlx_lm stream_generate: its closing step carries the EOS token.

    EOS is never output, so an answer whose EOS is the last allowed token is
    complete, and one cut off at the ceiling is "length", in either decoder.
    """
    from mlx_lm.tokenizer_utils import TokenizerWrapper

    engine._tokenizer = TokenizerWrapper(HFCharacterTokenizer(), eos_token_ids=[EOS])
    oracle = GreedyOracle(CEILING_TARGET)
    engine._model = oracle
    monkeypatch.setattr(cleanup_mod, "COPY_DRAFT_MODELS", frozenset({engine.model_id}))
    oracle.prompt = engine._prompt_tokens("rules", CEILING_RAW)

    result = engine._run(
        CEILING_RAW, "rules", timeout_ms=1_000,
        copy_draft=copy_draft, max_tokens_override=max_tokens)

    assert result.reason == reason
    assert result.applied is (reason is None)
    assert result.text == (CEILING_TARGET if reason is None else CEILING_RAW)
    assert result.output_tokens == len(CEILING_TARGET)


def test_input_token_ceiling_refuses_before_mlx_prefill(engine, monkeypatch):
    never_generates(monkeypatch, "oversize prompt must be rejected before MLX generation")

    result = engine._run(
        "large screen", "controller rules", timeout_ms=100,
        check_ratio=False, max_input_tokens=8,
    )

    assert result.applied is False
    assert result.reason == "context_limit"
    assert result.input_tokens > 8
    assert engine.cache_creations == 0


async def test_cancelled_worker_releases_single_executor_for_final_cleanup(engine, monkeypatch):
    started = threading.Event()
    cancel = threading.Event()
    call_lock = threading.Lock()
    call_count = 0

    def streaming(*_args, **_kwargs):
        nonlocal call_count
        with call_lock:
            index = call_count
            call_count += 1
        if index == 0:
            started.set()
            while True:
                time.sleep(0.01)
                yield SimpleNamespace(text="", token=1, generation_tokens=1)
        else:
            yield SimpleNamespace(text="fixed", token=2, generation_tokens=1)

    monkeypatch.setattr(mlx_lm, "stream_generate", streaming)
    obsolete = asyncio.create_task(engine.cleanup(
        "obsolete", "system", timeout_ms=500, check_ratio=False,
        cancel_event=cancel,
    ))
    assert await asyncio.to_thread(started.wait, 0.5)
    cancel.set()
    cancelled = await asyncio.wait_for(obsolete, 0.5)
    assert cancelled.reason == "cancelled"

    final = await asyncio.wait_for(
        engine.cleanup("raw", "system", timeout_ms=100, check_ratio=False),
        0.5,
    )
    assert final.applied is True
    assert final.text == "fixed"


@contextlib.contextmanager
def busy_executor(engine):
    """Hold the engine's one worker thread busy; yields the event that frees it."""
    started = threading.Event()
    release = threading.Event()

    def block_worker():
        started.set()
        release.wait(0.5)

    blocker = engine._executor.submit(block_worker)
    assert started.wait(0.2)
    try:
        yield release
    finally:
        release.set()
        blocker.result(timeout=0.5)


async def test_hard_watchdog_starts_when_generation_enters_worker(engine, monkeypatch):
    monkeypatch.setattr(cleanup_mod, "QUEUE_TIMEOUT_S", 0.2)
    monkeypatch.setattr(cleanup_mod, "HARD_TIMEOUT_GRACE_S", 0.01)
    monkeypatch.setattr(
        engine,
        "_run",
        lambda *_args, **_kwargs: CleanupResult("fixed", True, 1),
    )
    with busy_executor(engine) as release:
        task = asyncio.create_task(engine.cleanup(
            "raw", "system", timeout_ms=10, check_ratio=False
        ))
        # This exceeds the runtime watchdog, but the generation has not begun.
        await asyncio.sleep(0.03)
        release.set()
        result = await asyncio.wait_for(task, 0.3)

    assert result.applied is True
    assert result.text == "fixed"
    assert engine.unhealthy is False


async def test_queue_timeout_retires_unavailable_worker_without_running_followup(
    engine, monkeypatch,
):
    calls = []
    monkeypatch.setattr(cleanup_mod, "QUEUE_TIMEOUT_S", 0.02)
    monkeypatch.setattr(
        engine,
        "_run",
        lambda raw, *_args, **_kwargs: calls.append(raw),
    )
    with busy_executor(engine):
        result = await engine.cleanup(
            "must not run", "system", timeout_ms=10, check_ratio=False
        )

        assert result.reason == "timeout_queue"
        assert engine.unhealthy is True
        assert calls == []


async def test_hard_watchdog_bounds_a_wedged_generation_and_rejects_followups(
    engine, monkeypatch,
):
    calls = []

    def wedged(raw, *_args, **_kwargs):
        calls.append(raw)
        time.sleep(0.2)
        return None

    monkeypatch.setattr(cleanup_mod, "HARD_TIMEOUT_GRACE_S", 0.02)
    monkeypatch.setattr(engine, "_run", wedged)
    started = time.perf_counter()
    first = await engine.cleanup("first", "system", timeout_ms=10, check_ratio=False)
    first_s = time.perf_counter() - started
    started = time.perf_counter()
    followup = await engine.cleanup(
        "must not queue", "system", timeout_ms=10, check_ratio=False
    )

    assert first.reason == "timeout_hard"
    assert first_s < 0.15  # the watchdog, not the 0.2 s wedge
    assert engine.unhealthy is True
    # Poisoned: a follow-up is refused at once instead of queueing behind it.
    assert followup.reason == "llm_unhealthy"
    assert time.perf_counter() - started < 0.05
    assert calls == ["first"]


@pytest.fixture
def offline_loaders(monkeypatch):
    """Fail on acquisition, including MLX's hidden missing-path fallback."""
    import mlx_lm.utils as utils
    import mlx_lm.tokenizer_utils as tokenizer_utils
    import huggingface_hub
    import socket
    from velora_engine import models

    def forbidden(*args, **kwargs):
        pytest.fail("offline cleanup attempted acquisition")

    monkeypatch.setattr(models, "ensure_downloaded", forbidden)
    monkeypatch.setattr(mlx_lm, "load", forbidden)
    monkeypatch.setattr(utils, "_download", forbidden)
    monkeypatch.setattr(huggingface_hub, "snapshot_download", forbidden)
    monkeypatch.setattr(huggingface_hub, "hf_hub_download", forbidden)
    monkeypatch.setattr(utils, "snapshot_download", forbidden)
    monkeypatch.setattr(socket.socket, "connect", forbidden)
    monkeypatch.setattr(socket, "create_connection", forbidden)
    return utils, tokenizer_utils


@pytest.mark.parametrize("model_id, expected_limit", [
    ("mlx-community/Qwen3.5-4B-MLX-8bit", 512 * 1024 * 1024),
    ("mlx-community/Qwen3.5-4B-MLX-4bit", None),
])
def test_allocator_budget_precedes_loading(
    make_engine, monkeypatch, tmp_path, model_id, expected_limit,
):
    """Cap tested worker allocations before weights or warm-up can allocate."""
    events = []
    model, tokenizer = object(), object()
    monkeypatch.setattr(mx, "set_cache_limit", lambda limit: events.append(("limit", limit)))
    engine = make_engine(CleanupEngine, model_id, local_model_path=tmp_path)
    monkeypatch.setattr(engine, "_load_local_model", lambda _path: (
        events.append(("load", None)) or (model, tokenizer)))
    monkeypatch.setattr(engine, "_warm", lambda prompt: events.append(("warm", prompt)))

    engine.load("prefix")

    expected = [] if expected_limit is None else [("limit", expected_limit)]
    assert events == expected + [("load", None), ("warm", "prefix")]
    assert engine.loaded
    assert engine._model is model and engine._tokenizer is tokenizer


@pytest.mark.parametrize("model_id", [
    "mlx-community/Qwen3.5-4B-MLX-8bit", "logical/other-model",
])
def test_load_local_source(make_engine, offline_loaders, monkeypatch, tmp_path, model_id):
    """Offline loading preserves identity, EOS configuration and warm-up."""
    utils, tokenizer_utils = offline_loaders
    calls = []
    model, tokenizer = object(), CharacterTokenizer()
    monkeypatch.setattr(utils, "load_model", lambda path: (
        calls.append(("model", path)) or (model, {"eos_token_id": [7, 8]})))
    monkeypatch.setattr(tokenizer_utils, "load", lambda path, config, eos_token_ids: (
        calls.append(("tokenizer", path, config, eos_token_ids)) or tokenizer))
    engine = make_engine(CleanupEngine, model_id, local_model_path=tmp_path)
    monkeypatch.setattr(engine, "_warm", lambda prompt: calls.append(("warm", prompt)))

    engine.load("warm prompt")

    assert engine.model_id == model_id
    assert engine.loaded
    assert engine._model is model and engine._tokenizer is tokenizer
    assert calls == [
        ("model", tmp_path),
        ("tokenizer", tmp_path, {"local_files_only": True, "trust_remote_code": False}, [7, 8]),
        ("warm", "warm prompt"),
    ]

    # Copy-draft eligibility follows the logical identity, not the path.
    def generate(*args, **kwargs):
        assert kwargs["copy_draft"] is (model_id in cleanup_mod.COPY_DRAFT_MODELS)
        return cleanup_mod._GenerationResult(
            text="raw", status="ok", ttft_ms=0, decode_ms=0,
            prefix_tokens=0, input_tokens=3, output_tokens=3, cache_hit=False,
            mlx_active_bytes=0, mlx_peak_bytes=0, mlx_cache_bytes=0,
        )
    monkeypatch.setattr(engine, "_generate_locked", generate)
    assert engine._run("raw", "system", 1000, copy_draft=True).applied


@pytest.mark.parametrize("source_kind", ["missing", "file", "incomplete", "disappeared"])
def test_local_source_failure(make_engine, offline_loaders, monkeypatch, tmp_path, source_kind):
    """Bad or removed sources fail locally, never becoming repository IDs."""
    utils, _ = offline_loaders
    source = tmp_path / "source"
    if source_kind == "file":
        source.touch()
    if source_kind in {"incomplete", "disappeared"}:
        source.mkdir()
    if source_kind == "disappeared":
        def remove_source(path):
            path.rmdir()
            return object(), {}
        monkeypatch.setattr(utils, "load_model", remove_source)
    engine = make_engine(CleanupEngine, "logical/model", local_model_path=source)

    with pytest.raises(RuntimeError) as error:
        engine.load()

    assert str(source) in str(error.value)
    assert "logical/model" in str(error.value)
    assert "offline" in str(error.value).lower()
    assert not engine.loaded
    assert engine.model_id == "logical/model"


def test_legacy_load_acquires(make_engine, monkeypatch, tmp_path):
    """Callers without an explicit source retain the existing acquisition API."""
    from velora_engine import models

    calls = []
    monkeypatch.setattr(models, "ensure_downloaded", lambda model_id: (
        calls.append(model_id) or str(tmp_path)))
    monkeypatch.setattr(mlx_lm, "load", lambda path: (
        calls.append(path) or (object(), CharacterTokenizer())))
    engine = make_engine(CleanupEngine, "logical/model")

    engine.load()

    assert calls == ["logical/model", str(tmp_path)]
    assert engine.loaded


def test_local_tokenizer_reload(make_engine, offline_loaders, monkeypatch, tmp_path):
    """A real tiny tokenizer loads locally; a removed source invalidates reload."""
    from tokenizers import Tokenizer
    from tokenizers.models import WordLevel
    from transformers import PreTrainedTokenizerFast

    utils, _ = offline_loaders
    tokenizer = PreTrainedTokenizerFast(
        tokenizer_object=Tokenizer(WordLevel({"[UNK]": 0, "raw": 1}, unk_token="[UNK]")),
        unk_token="[UNK]",
    )
    source = tmp_path / "tokenizer"
    tokenizer.save_pretrained(source)
    monkeypatch.setattr(utils, "load_model", lambda path: (object(), {"eos_token_id": 0}))
    engine = make_engine(CleanupEngine, "logical/model", local_model_path=source)

    engine.load()

    assert engine.loaded
    assert engine._tokenizer.encode("raw") == [1]
    for path in source.iterdir():
        path.unlink()
    source.rmdir()
    with pytest.raises(RuntimeError, match="Offline cleanup load failed"):
        engine.load()
    assert not engine.loaded
