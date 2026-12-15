# Relabel task: apply the number policy to existing targets (no other change)

Each seed item has an existing reviewed pair (`raw`, `target`). The targets were written under
an older policy that kept spoken numbers as words. Produce the new target by applying ONLY rule
5 of specs/common.md (numbers to digits) to the existing target. Change nothing else: keep every
other character, word, punctuation mark, casing and line break exactly as in the existing
target. Casual small counts below 10, "one by one", "one of", ordinals outside dates, and number
words that are not quantities stay as words. If nothing in the target falls under rule 5, return
the target unchanged. Use `raw` only to resolve what the speaker meant.

Output one JSONL line per seed, in order, to the given output path:
`{"seed": "<id>", "target": "<new target>", "changed": true|false, "tags": ["relabel_numbers"]}`
