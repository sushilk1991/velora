"""Checks for repeated model output, independent of language and vocabulary."""

import re

# Compare whole words or short phrases, ignoring case, breaks and separators.
# Keep combining marks in the words (e.g. Hindi vowels).
_SEPARATORS = re.compile(r"[\s,.;:!?…、。，！？।⏎]+")
_RUN = re.compile(r"(?<!\S)(\S+(?: \S+){0,11}?)(?: \1){7,}(?!\S)")


def introduced_repetition(source: str, output: str) -> bool:
    """Reject eight or more consecutive copies unless dictated that way."""
    words = _SEPARATORS.sub(" ", output.casefold())
    original = None
    for run in _RUN.finditer(words):
        if original is None:
            original = f" {_SEPARATORS.sub(' ', source.casefold())} "
        if f" {run[0]} " not in original:
            return True
    return False


def loop_cut(tokens: list[int]) -> int | None:
    """Keep two copies of a degenerate suffix. See also decoder.mm.

    Require both eight complete cycles and 24 tokens of evidence. A word
    can take several BPE tokens, especially a number or a non-Latin word.
    """
    n = len(tokens)
    if n < 24:
        return None
    for width in range(1, min(16, n // 8) + 1):
        if tokens[-1] != tokens[-1 - width]:
            continue
        start = n - width * max(8, (24 + width - 1) // width)
        if start >= 0 and tokens[start:-width] == tokens[start + width:]:
            # Older native libraries can return the entire budget at once.
            while start >= width and tokens[start - width:start] == tokens[-width:]:
                start -= width
            return start + 2 * width
    return None
