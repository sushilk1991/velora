# Anchor inputs: typed passages + spoken edit instructions (no targets)

Write short typed passages a user selects in an app (an email paragraph, a Slack message, a
note, a doc paragraph, a tweet draft, a commit message, a support reply; 10–120 words; some with
grammar or spelling mistakes, some fine) and one spoken edit instruction for each: fix grammar,
fix spelling, make it more formal, make it friendlier, shorten it, make it bullet points,
translate into Spanish / French / German / Hindi, fix the capitalization, make it sound more
confident, remove the jargon, turn it into a question, etc. Vary phrasing of instructions
("can you make this more polite", "translate this to Hindi please").
Output JSONL lines: {"seed": "<seed id>", "passage": "...", "instruction": "..."}
