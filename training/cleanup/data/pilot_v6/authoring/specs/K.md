# Block K: keep the content (precision contrast), 25-160 words

Purpose: teach the model that words which LOOK like fillers, restarts or self-corrections are
often carrying meaning. A small model trained on self-correction examples starts deleting whole
clauses after "I mean", after "like", between two repeats of a phrase, or after "don't". Every
item in this block must contain such a trap, and the `target` must keep ALL of the content. Only
pure hesitations, true one-word stutters ("the the") and clearly empty fillers may be removed;
every clause after the cue stays. Raw style: long-ish agent-directed dictation, run-on, imperfect
punctuation, like the rest of the data (common.md). Mix lengths: about a third 25-60 words,
a third 60-110, a third 110-160.

Use the subtype given in the seed (`trap`):

- `i_mean_adds`: "I mean" introduces extra information, a constraint, a negation, or a reason
  that does NOT replace what came before ("post it on Friday, I mean don't post everything
  together, split it into three"). Target removes at most the words "I mean" (or keeps them if
  they read naturally) and KEEPS the full clause after it and the clause before it.
- `like_clause`: "like" used as hedge or "for example" before a contentful clause or list
  ("like the login page is slow and the search also times out"). Target drops only the bare
  filler "like" if it is pure filler, never the clause.
- `distant_repeat`: the same phrase occurs twice with real content between the two occurrences
  ("maybe show a small demo ... make sure nothing personal is visible ... and maybe create a
  small video"). This is NOT a restart: keep everything between and both occurrences.
  Mix in one short real stutter elsewhere in the item ("click on it, click on it") where only
  the duplicate is removed and the rest of that sentence is kept.
- `dont_then_do`: a negative instruction followed by a positive one, both meant ("don't show
  anything private, just send the message with a screenshot"; "no, we don't need the old
  build, keep the new one"). Keep both. "no" used as an answer or a negation is content.
- `refine_not_replace`: "in fact", "actually", "or rather", "or maybe", "or you know" adding
  an option or a refinement where BOTH alternatives remain meaningful ("D1 is fine, in fact
  D0 also works"; "sort by views per hour or total views"). Keep both alternatives.
- `odd_words`: the dictation contains words that look garbled or unusual (an invented product
  name, a misheard-looking term, a code name, a half-English phrase). Keep them exactly; never
  drop a word because it looks strange.

Also include ordinary cleanup in the same item (punctuation, sentence splits, a hesitation-free
raw; numbers per rule 5) so the item is not trivially identical. Never let `target` be shorter
than raw by more than the removed fillers and stutters. Tags: the trap name plus any others.
