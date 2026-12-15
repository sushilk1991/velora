# Anchor inputs: synthetic meeting transcripts (no targets)

Write realistic meeting transcripts (550–1,100 words) as recognized speech, one utterance per
line, each line starting with "Me:" or "Them:" (the two audio channels). Topics: product
planning, bug triage, hiring sync, client call, design review, sprint retro, vendor negotiation,
investor prep, marketing plan, support escalation. Include some explicit decisions, some action
items with owners and deadlines, tentative suggestions, unresolved questions, small talk, filler
words and interruptions. Use invented names and companies.
Output JSONL lines: {"seed": "<seed id>", "transcript": "Me: ...\nThem: ...\n..."}
