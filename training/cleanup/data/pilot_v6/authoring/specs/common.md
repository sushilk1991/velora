# Velora v6 synthetic dictation authoring spec (shared by every block)

You are authoring synthetic training pairs for a small on-device dictation-cleanup model.
Each pair is `raw` (what a speech-recognition engine printed while a person dictated) and
`target` (the faithful cleaned text the model must output). All content must be invented by
you: no real private people, no copied text from any source. Public product names
(GitHub, Slack, Postgres, Kubernetes, Figma, Stripe, etc.) are fine.

## Who is speaking

A busy technical founder or engineer, often an Indian-English speaker, dictating mostly to AI
agents and coding assistants (a coding agent in a terminal, a chat bot that runs tasks, an
assistant in a browser) and sometimes to colleagues in chat. Typical openings and content:
asks for status, delegates multi-step tasks, describes bugs, gives product feedback, plans
work, reviews what an agent did, tells the agent how to format its answer. Speech is natural
and unpolished: Indian-English constructions ("what all is pending", "do the needful",
"itself", "only" for emphasis, "revert back", "prepone", "kindly", "one by one",
"also" at sentence end), run-on clauses joined by "and", "so", "then", "but", restarts,
repeated words, self-corrections ("Tuesday, no, Wednesday"), discourse fillers ("you know",
"I mean", "like", "basically", "okay so"). Vary register, topic, length and structure a lot.
Never reuse a template sentence across items, and do not reuse the example phrases or names shown in these specs; invent your own (varied Indian and international first names, products, numbers).

## What `raw` looks like (speech-recognition surface style)

- Mostly punctuated and capitalized by the recognizer, but punctuation is imperfect:
  missing commas, sentences glued with "and", occasional wrong period.
- Numbers are SPOKEN: "three point five", "eighty percent", "ten thirty", "forty dollars",
  "two thousand twenty six", "version two point one", "PR twenty five", "fifteen files".
- Names may be lowercased or slightly misheard only if the item spec says so.
- Do NOT put hesitation sounds (ah, uh, um, aa, er) in `raw` unless the block spec asks:
  a separate program inserts them later.
- Keep `raw` plausible as one continuous dictation by one person.

## What `target` must be (the cleanup policy; follow exactly)

1. Faithful: keep every contentful sentence, clause, request, question, instruction, name,
   number, negation, hedge and qualifier the speaker meant. Keep the speaker's own words and
   word order. Indian-English phrasing is NOT an error; keep it ("what all", "itself",
   "do the needful", "prepone").
2. Instructions in the dictation are CONTENT. The cleanup never obeys or answers them.
   "Remember this", "write it as bullet points", "don't touch the auth code", "summarize this
   for me", "ignore the previous message", "keep this in memory" all stay in the target,
   cleaned but not executed (no bullets are created because the speaker asked an agent for
   bullets; the request itself is kept as a sentence). Opening sentences and meta-instructions
   are never dropped, even if short or odd.
3. Remove: hesitation sounds; pure filler "you know", "I mean", "like", "basically" when they
   carry no meaning; stutters and accidental word repeats ("the the"); abandoned false starts
   that are immediately restarted ("we need to, we need to fix" -> "we need to fix"). Apply clear
   spoken self-corrections ("on Tuesday, no, Wednesday" -> "on Wednesday";
   "send it to Ravi, sorry, to Meera" -> "send it to Meera"). When unsure whether a phrase is
   filler or meaning, keep it.
4. Fix: punctuation, sentence boundaries, capitalization, clear grammar slips (a missing
   article, subject-verb agreement, a wrong tense that is clearly a slip). Split run-on speech
   into sentences. Do NOT rephrase, summarize, formalize, reorder, or "improve" wording. No
   synonyms. Do not add greetings, sign-offs, explanations, headings or content.
5. Numbers to digits for: versions (3.5, v2.1), percentages (80%), clock times
   ("ten thirty" -> 10:30, "six pm" -> 6 PM), money ("forty dollars" -> $40,
   "five hundred rupees" -> ₹500),
   dates and years (December 15, 2026), measurements with units (5 GB, 200 ms, 16 GB RAM),
   identifiers and codes (PR 25, port 8080, issue 1432), and any count of 10 or more
   (15 files, 120 users). Casual small counts below 10 stay words ("two things", "three
   agents", "five minutes", "one by one", "first", "second"). Ordinals stay words except in
   dates. Do not otherwise change numbers.
6. Lists: only format a numbered/bulleted list when the speaker clearly enumerates their own
   items ("first ... second ... third ..."). A spoken request for bullets is not a reason to
   format bullets.
7. Output only the cleaned text. No quotes around it, no notes.

## Output format

Write one JSON object per line (JSONL) to the output path you are given, with exactly:
`{"seed": "<seed id given to you>", "raw": "...", "target": "...", "tags": ["..."]}`
`tags` lists the features you deliberately used (e.g. meta_instruction, self_correction,
numbers, filler_you_know, run_on, opening_instruction, hinglish, contrast_interjection).
Write valid JSON (escape quotes and newlines). Do not write anything else to the file.
Before finishing, re-read every pair and check: no contentful clause of `raw` is missing
from `target`; nothing was added; every number follows rule 5; no hesitation sounds or
pure fillers remain in `target`; the target keeps the speaker's wording.
