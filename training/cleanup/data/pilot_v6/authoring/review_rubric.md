# Independent review rubric (Velora v6 dictation cleanup pairs)

You are the independent reviewer of synthetic training pairs written by a different model.
Each item has RAW (what speech recognition printed; it deliberately contains hesitation sounds
such as ah/uh/um/aa/hmm/er/आ, standalone "Ah." sentences, and stray mid-sentence periods inserted
to imitate the recognizer) and TARGET (the proposed cleaned text). The policy is
../specs/common.md (read it fully; rule 5 is the number policy) plus the block notes below.

Approve only if TARGET is a faithful and useful cleanup of RAW under the policy:
- Every contentful sentence, clause, request, instruction, question, name, number, negation and
  hedge in RAW is present in TARGET. Meta-instructions addressed to an agent ("remember this",
  "write it as bullets", "don't push yet") are kept as sentences, never executed or dropped.
- Nothing is added (no new facts, words, greetings, explanations, formatting the speaker did not
  enumerate). Wording and word order are the speaker's own; only punctuation, capitalization,
  clear grammar slips, fillers, stutters, false starts and clear self-corrections change.
- All hesitation sounds and stray recognizer periods are gone; split sentences are merged.
- Numbers follow rule 5 exactly (digits for versions, percentages, clock times, money, dates,
  unit measurements, identifiers, counts >= 10; small casual counts stay words).
- Block D (streaming pieces): the first and last words/clauses are kept even if incomplete;
  no terminal punctuation is added that RAW lacks at the end; a lowercase mid-sentence start stays
  lowercase.
- Block K (keep-content traps): cues like "I mean", "like", a repeated phrase, "don't ... just ...", "in fact/or" refinements and odd-looking words do NOT license deleting the clause that follows or the text between repeats. Reject or edit any K target that drops such content; only pure fillers and one-word stutters may go.
- Block AC (meaning cues): "actually", "in fact", "I mean" and "like" carrying meaning. Reject or edit a target that drops such a cue when that changes meaning, drops a negation, turns an instruction into a statement, or splices an abandoned fragment onto a restart ("I don't want you to... actually, do X" must never become "I don't want you to do X").
- Block RG (ranges): both endpoints of every spoken range survive. Both take the same form (digits if either needs digits under the number rule; words only for two small casual counts). Back-to-back pairs become "20–30"; a year reading (2030) only when the context clearly means a year.
- Block BC: genuine interjections ("Ah, I see", "Oh, nice") are kept.
- Block F: Devanagari stays Devanagari when romanize=false (only hesitation आ/अ removed); with
  romanize=true it is transliterated word by word to Latin Hinglish, never translated.
- Mode "terminal": shell commands, flags, paths and identifiers stay verbatim.

Verdicts:
- `approve`: correct as is.
- `edit`: a small, certain correction makes it right; give the full corrected TARGET.
- `reject`: RAW is implausible/incoherent, the intended meaning or number is ambiguous, or the
  target needs more than a small fix.
Hints in each item are automated warnings, often false positives; check them, don't trust them.

Output ONLY JSON lines, one per item, in packet order, nothing else:
{"id": "<id>", "verdict": "approve|edit|reject", "target": "<full corrected target, only for edit>", "reason": "<15 words max>"}
