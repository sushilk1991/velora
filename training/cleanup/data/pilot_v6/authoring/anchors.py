"""Self-replay anchors: synthetic Action Mode / voice-edit / meeting-notes requests rendered with
the production prompt builders; the shipped v4 GGUF answers them (native_gen.py); only answers that
pass the production validators become explicit system_prompt/user_content training rows.

usage:
  anchors.py inputs AUTHOR_OUT_DIR IN.jsonl            # build native_gen input rows
  anchors.py rows IN.jsonl V4_OUT.jsonl ROWS.jsonl     # validate v4 answers -> candidate rows
"""
import hashlib, json, random, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[5] / "engine" / "src"))
from velora_engine import actions, editing, meeting_notes  # noqa: E402

BROWSERS = ["Safari", "Google Chrome", "Arc", "Firefox"]
POOL = ["Kubernetes", "Postgres", "Figma", "Notion", "Linear", "Vercel", "Supabase", "TypeScript", "Grafana",
        "Zephyrine", "Okonkwo", "Marisol", "Quillfeather", "Tavishi", "Brightline", "Nordhaven", "Valencia"]


def notes_prompt():
    # Mirrors server._run_meeting_notes single_prompt for a transcript without passages.
    guidance = ("Create faithful meeting notes from this meeting transcript. "
                "Do not invent owners, deadlines, decisions, or facts. "
                "Me and Them are audio channels, not verified identities. If a legacy "
                "transcript contains Speaker-number labels, treat those the same way. "
                "Never guess who a speaker is."
                " Preserve tentative suggestions and unresolved points as such. "
                "The word should alone does not establish a decision or commitment.")
    schema = ("Return JSON only with exact keys summary (string), decisions (array of "
              "strings), and action_items (array of strings). Use an empty array when "
              "the transcript contains no explicit decision or action item.")
    return (f"{guidance} Keep the summary to 3-6 concise sentences. List every explicit decision "
            "and action item from the whole meeting, including its closing minutes, "
            f"with each array at most {meeting_notes.MAX_NOTE_ITEMS} concise items.\n\n{schema}")


def session_for(item):
    ctx = actions.ActionContext(transcript=item["command"], frontmost_app=item.get("frontmost_app", ""),
                                running_apps=list(item.get("running_apps", []))[:12],
                                frontmost_window=item.get("window_title", ""),
                                default_browser=item["_browser"])
    return actions.ActionSession(item["command"], ctx)


def inputs(out_dir, dest):
    rows = []
    for f in sorted(Path(out_dir).glob("X[AEM]*_*.jsonl")):
        for line in open(f):
            try:
                it = json.loads(line)
            except json.JSONDecodeError:
                continue
            rng = random.Random(hashlib.sha256(("anchor:" + it["seed"]).encode()).hexdigest())
            if f.name.startswith("XA") and it.get("command"):
                it["_browser"] = rng.choice(BROWSERS)
                s = session_for(it)
                rows.append(dict(id="v6x-" + it["seed"], kind="action", system=s.system_prompt(), user=s.first_message(),
                                 draft="", max_tokens=actions.PLAN_MAX_TOKENS, item=it))
            elif f.name.startswith("XE") and it.get("passage") and it.get("instruction"):
                vocab = rng.sample(POOL, rng.choice([0, 0, 3, 6]))
                rows.append(dict(id="v6x-" + it["seed"], kind="edit", system=editing.build_edit_prompt(it["instruction"], vocabulary=vocab),
                                 user=it["passage"], draft="", item=it))
            elif f.name.startswith("XM") and it.get("transcript"):
                rows.append(dict(id="v6x-" + it["seed"], kind="notes", system=notes_prompt(), user=it["transcript"],
                                 draft="", max_tokens=2048, item=it))
    with open(dest, "w") as fh:
        for r in rows:
            fh.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(len(rows), {k: sum(r["kind"] == k for r in rows) for k in ("action", "edit", "notes")})


def to_rows(src, gen, dest):
    ins = {json.loads(l)["id"]: json.loads(l) for l in open(src)}
    kept, why = [], {}
    for line in open(gen):
        g = json.loads(line)
        r = ins[g["id"]]
        text = (g.get("text") or "").strip()
        ok = g.get("status") in ("eos", "ok") and bool(text)
        if ok and r["kind"] == "action":
            try:
                res = session_for(r["item"]).accept_reply(text)
                ok = "fail" not in res
            except Exception:
                ok = False
        elif ok and r["kind"] == "edit":
            # v6c: an edit answer that hands back the passage unchanged teaches copying; drop it.
            ok = (not editing.instruction_echoed(r["user"], r["item"]["instruction"], text)
                  and " ".join(text.split()) != " ".join(r["user"].split()))
        elif ok and r["kind"] == "notes":
            ok = meeting_notes.parse_notes_json(text) is not None
        why[(r["kind"], ok)] = why.get((r["kind"], ok), 0) + 1
        if ok:
            kept.append(dict(id=r["id"], system_prompt=r["system"], user_content=r["user"], target=text,
                             scenario_group=r["id"], block="X" + r["kind"][0].upper(), visibility="public",
                             source=dict(name="velora-v6-synthetic", revision="20261215", license="CC0-1.0"),
                             teacher=dict(name="claude-sonnet-5-5 inputs; answers by shipped velora/lfm3-q4_k_m v4 (sha256 1b3716520b13) self-replay", revision="2026-12-15"),
                             quality_review=dict(status="approved", reviewer=f"production validator ({r['kind']})")))
    with open(dest, "w") as fh:
        for k in kept:
            fh.write(json.dumps(k, ensure_ascii=False) + "\n")
    print(len(kept), sorted(why.items()))


if __name__ == "__main__":
    if sys.argv[1] == "inputs":
        inputs(sys.argv[2], sys.argv[3])
    else:
        to_rows(sys.argv[2], sys.argv[3], sys.argv[4])
