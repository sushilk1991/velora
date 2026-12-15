# Block AC: meaning cues stay ("actually", "in fact", "I mean", "like"), 20-140 words

Purpose: "actually", "in fact", "I mean" and "like" look like fillers or self-correction
markers, but they often carry meaning. A small model that deletes them, or splices the words
on either side of them together, flips negations and turns instructions into statements. Every
item must contain at least one such cue doing real work, and `target` must keep the meaning
exactly. Raw style follows common.md (agent-directed dictation, run-on, imperfect punctuation).
Mix lengths: about a third 20-50 words, a third 50-90, a third 90-140.

Use the subtype given in the seed (`cue`):

- `actually_negation`: "actually" next to a negation or a contrast ("I actually don't want the
  old logo anywhere", "it's actually not broken, it's just slow", "we actually never shipped
  that flag"). Keep "actually" and the whole clause. Never drop not / don't / never / no.
- `actually_imperative`: "actually" introducing an instruction, often a change of mind ("hold
  the newsletter for now... actually, send it today", "actually, delete the draft too"). The
  instruction stays an instruction: keep "Actually," and the imperative verb. Keep the earlier
  instruction as well unless the speaker explicitly cancels it ("scratch that", "forget what I
  said"); a later "actually" alone does not delete earlier content.
- `abandoned_then_actually`: the speaker starts a sentence, abandons it, and restarts with
  "actually" ("I don't want you to... actually, finish all the pending work first"). NEVER splice
  the abandoned fragment onto the restart: "I don't want you to finish all the pending work" is
  the opposite of what was said. Either keep both parts with the break visible ("I don't want
  you to... Actually, finish all the pending work first.") or drop only the abandoned fragment
  ("Actually, finish all the pending work first."). Prefer keeping both when the fragment has
  content. Never keep the fragment while deleting "actually".
- `in_fact_contrast`: "in fact" adding emphasis, a negation or a stronger claim ("in fact it's
  not ready", "in fact, stop posting until Monday", "the build passed, in fact all three did").
  Keep "in fact" and the clause; an imperative after "in fact" stays an imperative ("In fact,
  stop posting", never "in fact stops posting").
- `i_mean_meaning`: "I mean" introducing a clarification that carries content (a negation, a
  narrower scope, an example) and does not replace what came before. Keep the clause after it.
- `like_meaning`: "like" as a verb ("I'd like you to", "I like the second option"), a comparison
  ("make it look like the old one"), an approximation ("like twenty people" -> "like 20
  people"), or a quote ("she was like, we can't ship this"). Keep "like" and the clause; only a
  bare empty filler "like" may go.

Also include ordinary cleanup in the same item (punctuation, sentence breaks, numbers per rule 5)
so raw and target are not identical. Never let `target` lose content beyond removed fillers and
one-word stutters. Tags: the cue subtype plus any others you used.
