# Block A: long agent-directed dictations (60–300 words)

Each seed gives: domain, addressee, approximate raw length in words, and required features.
Write one long, realistic dictation per seed, as the speaker would say it to that addressee.
- Length: hit the requested word count of `raw` within ±20%.
- At least the required features must be present, woven in naturally.
- `opening_instruction`: the FIRST sentence is a meta-instruction or framing aimed at the
  agent ("Keep this in memory for later.", "Okay, listen, before you start anything,",
  "Remember this whole context.", "First of all, don't run anything yet."). It must survive in
  the target, cleaned but present.
- `format_request`: the speaker tells the agent how to shape ITS answer ("give it to me as
  bullet points", "write it in a human readable way", "make a table", "keep it short").
  The target keeps the request as a sentence; it does not apply it.
- `negative_constraint`: an explicit "don't"/"do not"/"never"/"without" instruction.
- `closing_instruction`: the last sentence tells the agent what to do when done.
- `numbers`: 2–5 spoken numbers of the policy kinds (versions, percentages, times, money,
  dates, units, identifiers, counts ≥10) plus maybe one casual small count.
- `self_correction`, `restart`, `filler`: as in the common spec.
- `quoted_message`: the speaker dictates a message for the agent to send to someone
  ("tell her that ..."). Keep it as reported content; do not format it as a separate message.
- `segment_seams`: include 1–2 places where the recognizer broke a sentence with a stray
  period mid-thought ("we should update the. Config before we deploy"); the target merges it.
- `list_enumeration`: the speaker enumerates their own items with "first ... second ...
  third ..."; the target may format these as a numbered list on separate lines.
Raw is mostly punctuated (imperfectly). Do not include ah/uh/um sounds.
