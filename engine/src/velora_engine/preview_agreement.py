"""LocalAgreement stability gate for Stream Typing previews.

Consecutive previews re-decode a growing open span, so their trailing words
are volatile: the newest word is routinely rewritten by the next decode.
Showing every raw preview makes the draft visibly flicker. LocalAgreement
(confirmed = the longest common prefix of two consecutive hypotheses) only
promotes a word once two windows agree on it:

    preview 1   "hello brave world"     confirmed ""
    preview 2   "hello brave word"      confirmed "hello brave"
    preview 3   "hello brave word now"  confirmed "hello brave word"

Words match case- and punctuation-insensitively, but the confirmed text
carries the *latest* surface form, so a later "Hello," replaces "hello"
without un-confirming the word. Confirmed words never shrink or change
identity within a span (that monotonicity is the anti-flicker guarantee);
a rewrite cannot retract the confirmed prefix. Two rewritten windows may
advance its tail using nearby confirmed words as anchors; a segment commit
resets the span.

`update` is the pure gate. `display_update` is the Stream Typing display
policy built on it, with two deliberate passthroughs (see its docstring):
a span's first preview shows in full so a lone preview still appears, and
a preview sharing no prefix word with its predecessor restarts the span
instead of blanking the draft.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Protocol, Sequence


@dataclass(frozen=True)
class PreviewState:
    confirmed: str
    tentative: str

    @property
    def full_text(self) -> str:
        return " ".join(part for part in (self.confirmed, self.tentative) if part)

_EDGE_JUNK = re.compile(r"^[\W_]+|[\W_]+$", re.UNICODE)


def _word_key(word: str) -> str:
    """Match key for one word: casefolded, edge punctuation stripped.

    Internal punctuation survives ("don't", "well-known"). A token that is
    pure punctuation keys on itself, so "," and "." never agree.
    """
    return _EDGE_JUNK.sub("", word.casefold()) or word.casefold()


class StreamingLocalAgreement:
    """Two-window LocalAgreement over word sequences, per open span."""

    def __init__(self) -> None:
        self._prev_words: list[str] | None = None
        self._prev_keys: list[str] = []
        self._confirmed_words: list[str] = []
        self._confirmed_keys: list[str] = []
        self._latest_words: list[str] = []
        self._latest_tail_start = 0
        # Prefix length shared by the last two windows; None until a pair
        # has been compared. display_update uses 0 to spot a full rewrite.
        self._last_common_words: int | None = None

    # -- state views ---------------------------------------------------------

    @property
    def confirmed_text(self) -> str:
        """Words two consecutive windows agreed on, latest surface form."""
        return " ".join(self._confirmed_words)

    @property
    def latest_text(self) -> str:
        """The most recent raw hypothesis, whitespace-normalized."""
        return " ".join(self._latest_words)

    @property
    def tentative_text(self) -> str:
        """Latest words past the confirmed prefix (not yet agreed)."""
        return " ".join(self._latest_words[self._latest_tail_start:])

    @property
    def has_previous(self) -> bool:
        """Whether any window has been seen since the last reset."""
        return self._prev_words is not None

    # -- gate ------------------------------------------------------------------

    def reset(self) -> None:
        self._prev_words = None
        self._prev_keys = []
        self._confirmed_words = []
        self._confirmed_keys = []
        self._latest_words = []
        self._latest_tail_start = 0
        self._last_common_words = None

    def update(self, text: str | None) -> str:
        """Feed one preview hypothesis; return the confirmed prefix.

        Empty/whitespace input is not a window: it neither confirms nor
        replaces the previous hypothesis, and the current confirmed text
        comes back unchanged. A first window confirms nothing.
        """
        words = (text or "").split()
        if not words:
            return self.confirmed_text
        keys = [_word_key(word) for word in words]
        self._latest_words = words

        if self._prev_words is None:
            self._prev_words, self._prev_keys = words, keys
            self._last_common_words = None
            return self.confirmed_text

        common = 0
        for old_key, new_key in zip(self._prev_keys, keys, strict=False):
            if old_key != new_key:
                break
            common += 1
        self._last_common_words = common
        count = len(self._confirmed_words)
        previous_intact = self._prev_keys[:count] == self._confirmed_keys
        current_intact = keys[:count] == self._confirmed_keys
        previous_tail = self._tail_start(self._prev_keys)
        current_tail = self._tail_start(keys)
        if previous_intact and current_intact and common > count:
            self._confirmed_words = words[:common]
            self._confirmed_keys = keys[:common]
            current_tail = common
        elif current_intact:
            # Same confirmed words, possibly re-cased or re-punctuated by the
            # newer decode: take its surface form without moving the gate.
            self._confirmed_words = words[:count]
        elif not previous_intact and previous_tail is not None and current_tail is not None:
            # Both rewritten windows must agree beyond the same confirmed
            # anchor. Preserve already shown words even when an earlier
            # contraction changed the new hypothesis's word positions.
            advance = 0
            for old, new in zip(self._prev_keys[previous_tail:], keys[current_tail:]):
                if old != new:
                    break
                advance += 1
            self._confirmed_words.extend(words[current_tail:current_tail + advance])
            self._confirmed_keys.extend(keys[current_tail:current_tail + advance])
            current_tail += advance
        self._latest_tail_start = current_tail if current_tail is not None else len(words)
        self._prev_words, self._prev_keys = words, keys
        # else: the new window contradicts confirmed words. Keep them —
        # retracting shown text is exactly the flicker this gate prevents.
        return self.confirmed_text

    def _tail_start(self, keys: list[str]) -> int | None:
        count = len(self._confirmed_keys)
        if keys[:count] == self._confirmed_keys:
            return count
        for size in (2, 1):
            if count < size:
                continue
            expected = count - size
            candidates = range(max(0, expected - 3), min(len(keys) - size, expected + 3) + 1)
            matches = [i for i in candidates if keys[i:i + size] == self._confirmed_keys[-size:]]
            if matches:
                return min(matches, key=lambda i: abs(i - expected)) + size
        return None

    def state_update(self, text: str | None) -> PreviewState:
        self.update(text)
        return PreviewState(self.confirmed_text, self.tentative_text)

    def display_update(self, text: str | None) -> str:
        """Feed one preview; return what Stream Typing may show for the span.

        Normally the confirmed prefix (volatile tail held). Passthroughs:

        - First window of a span: shown in full. Nothing precedes it, so it
          cannot flicker yet, and a take that stops after one preview (the
          pre-existing single-`decode_preview` contract) still shows text.
          The cost is one possible retraction when window two disagrees.
        - Zero shared prefix with the previous window: the hypothesis was
          rewritten from word one — corrected first word, or the capped
          preview window slid to newer audio. Restart agreement on the new
          text and show it in full rather than leaving stale words up (or
          blanking the draft) until two rewritten windows happen to agree.

        Empty input returns the current confirmed text ("" before any
        agreement), never stale raw words.
        """
        words = (text or "").split()
        if not words:
            return self.update(text)
        first = not self.has_previous
        stable = self.update(text)
        if first:
            return " ".join(words)
        if self._last_common_words == 0:
            self.reset()
            self.update(text)
            return " ".join(words)
        return stable


class TimedToken(Protocol):
    text: str
    start: float
    end: float


class TimedLocalAgreement:
    """Two-pass agreement in absolute audio time, independent of window shifts.

    Token text retains Parakeet's spacing (including subword pieces). Only
    the bounded previous window is compared; confirmed tokens survive slides.
    """

    def __init__(self) -> None:
        self.last_committed_end_s = 0.0
        self._confirmed: list[TimedToken] = []
        self._previous: list[TimedToken] = []

    def reset(self) -> None:
        self.last_committed_end_s = 0.0
        self._confirmed = []
        self._previous = []

    @staticmethod
    def _matches(a: TimedToken, b: TimedToken) -> bool:
        return (_word_key(a.text) == _word_key(b.text)
                and abs(a.start - b.start) <= 0.6
                and abs(a.end - b.end) <= 0.6)

    def state_update(self, tokens: Sequence[TimedToken], window_end_s: float) -> PreviewState:
        current = list(tokens)
        tail_start = 0
        if self._confirmed:
            # Prefer an observed overlap anchor to an end-time cutoff: token
            # boundaries can drift between passes around the committed edge.
            anchors = [i for i, token in enumerate(current)
                       if self._matches(self._confirmed[-1], token)]
            if anchors:
                tail_start = min(anchors, key=lambda i: abs(
                    current[i].start - self._confirmed[-1].start)) + 1
            else:
                tail_start = next((i for i, token in enumerate(current)
                                   if token.start >= self.last_committed_end_s), len(current))
        tail = current[tail_start:]
        agreed = 0
        if tail:
            candidates = [i for i, old in enumerate(self._previous)
                          if self._matches(old, tail[0])]
            if candidates:
                start = min(candidates, key=lambda i: abs(self._previous[i].start - tail[0].start))
                for old, new in zip(self._previous[start:], tail):
                    if new.end > window_end_s - 0.25 or not self._matches(old, new):
                        break
                    self._confirmed.append(new)
                    self.last_committed_end_s = max(self.last_committed_end_s, new.end)
                    agreed += 1
        self._previous = current
        return PreviewState(
            "".join(token.text for token in self._confirmed).strip(),
            "".join(token.text for token in tail[agreed:]).strip(),
        )
