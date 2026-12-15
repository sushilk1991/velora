# Block D: isolated live-streaming pieces (4–45 words)

While a person dictates, the app cleans the recognizer output piece by piece. Each piece is
cleaned ALONE, without the rest of the dictation, and the cleaned pieces are joined with
spaces. A piece can begin mid-sentence and/or end mid-thought. Write `raw` as ONE such piece.
Seeds tell you the shape: starts_mid (begins mid-sentence, e.g. "and then the migration
script which"), ends_mid (stops mid-thought, e.g. "so can you check whether the"),
whole_instruction (the piece is a short meta-instruction like "Remember this." or "Write it as
bullet points for me." or "And don't push anything yet."), opening (the first piece of a
dictation: a framing sentence like "Okay so listen carefully, this is important."), or
complete (one or two complete sentences).

Target rules for pieces (in addition to the common policy):
- Keep EVERY word-level clause including the first and the last, even if incomplete, short,
  or instruction-like. Never complete a cut-off sentence and never drop a dangling fragment.
- Do not add terminal punctuation that `raw` does not have at the end; keep the end
  punctuation `raw` has. If `raw` starts lowercase mid-sentence, keep it lowercase.
- Inside the piece, fix punctuation/capitalization/fillers/numbers as usual.
Do not include ah/uh/um sounds.
