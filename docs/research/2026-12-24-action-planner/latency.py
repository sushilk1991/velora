"""Old vs new Action Mode planning loop, same model, same simulated Mac.

    git archive 0d21720 engine/src | tar -x -C /tmp/velora-old
    PYTHONPATH=/tmp/velora-old/engine/src engine/.venv/bin/python latency.py old
    PYTHONPATH=engine/src                 engine/.venv/bin/python latency.py new

Add `local` to use the on-device LFM3 Fast that ships with Velora instead of
Ollama (`VELORA_NATIVE_BINARY_DIR` points at the app's Resources/native folder).

Read-only: the Mac is a Python object and every name on it is invented, so
nothing is opened, typed or sent. Only the time spent waiting on the planner is
measured. Both arms assume every step works first time. The old arm follows
`_run_action_turn` at 0d21720: controller call, one repair, the target-verifier
call before sends, then a fresh observation until the model says done.
"""

import asyncio
import json
import statistics
import sys
import threading
import time
import urllib.request
from concurrent.futures import ThreadPoolExecutor

HOST = "http://127.0.0.1:11434"
MODEL = "deepseek-v4.1-flash:1214-cloud"
REPS = 1 if "-v" in sys.argv else 2 if "local" in sys.argv else 3
NATIVE = {"button": "AXButton", "textarea": "AXTextArea", "textfield": "AXTextField", "text": "AXStaticText"}
BUNDLES = {"Slack": "com.tinyspeck.slackmacgap", "Safari": "com.apple.Safari", "Notes": "com.apple.Notes"}


class Mac:
    def __init__(self, app, chat="Priya Sharma"):
        self.app, self.chat = app, chat
        self.draft, self.sent, self.url, self.note = "", [], "https://example.com/", ""
        self.switcher = None
        self.snapshots = 0

    def controls(self):
        if self.app == "Slack":
            rows = [("button", name, False) for name in
                    ("Home", "DMs", "Activity", "#general", "#releases", "Priya Sharma", "Sam Ortiz", "Lena Fox")]
            rows += [("text", f"{self.chat}: are we still on for four?", False)]
            rows += [("text", f"You: {text}", False) for who, text in self.sent if who == self.chat]
            if self.switcher is not None:
                return rows + [("textfield", "Search channels and people", True)]
            return rows + [("textarea", f"Message {self.chat}", True), ("button", "Send now", False)]
        if self.app == "Notes":
            return [("button", "New Note", False), ("text", "All iCloud", False), ("textarea", "Note Body", True)]
        page = [("text", "Example page", False)]
        if self.url != "https://example.com/":
            page = [("text", f"Results for {self.url.split('=')[-1]}", False)] + [
                ("button", f"Result {n}", False) for n in range(1, 6)]
        return [("button", "Back", False), ("button", "Reload", False),
                ("textfield", "Address and Search", False)] + page

    def window(self):
        page = "Example page" if self.url == "https://example.com/" else "Search results"
        return {"Slack": f"{self.chat} (DM) - Acme - Slack", "Notes": "Notes"}.get(self.app, page)

    def old_state(self, ran):
        self.snapshots += 1
        elements = [{"index": 0, "depth": 0, "role": "AXWindow", "label": self.window(),
                     "frame": {"x": 0, "y": 0, "w": 900, "h": 700}}]
        controls = self.controls()
        # Sidebar, content and composer are separate groups, as in a real app:
        # the old planner treats lined-up siblings as navigation, not evidence.
        groups = {name: len(controls) + 1 + n for n, name in enumerate(("Sidebar", "Content", "Composer"))}
        for name, index in groups.items():
            x = 0 if name == "Sidebar" else 240
            elements.append({"index": index, "parent_index": 0, "depth": 1, "role": "AXGroup", "label": name,
                             "frame": {"x": x, "y": 600 if name == "Composer" else 0, "w": 230, "h": 500}})
        for i, (role, label, focused) in enumerate(controls, 1):
            group = "Composer" if role in ("textarea", "textfield") or label == "Send now" else (
                "Sidebar" if role == "button" else "Content")
            wide = role in ("textarea", "textfield")
            item = {"index": i, "parent_index": groups[group], "depth": 2, "role": NATIVE[role], "label": label,
                    "frame": {"x": 10 if group == "Sidebar" else 250, "y": 30 * i,
                              "w": 600 if wide else 200, "h": 60 if wide else 24}}
            if role == "button":
                item["actions"] = ["AXPress"]
            elif role != "text":
                item["actions"] = ["AXFocus"]
            if focused:
                item["focused"] = True
            if self.app == "Slack" and label == self.chat:
                item["selected"] = True
            elements.append(item)
        focus = next(((r, l) for r, l, f in self.controls() if f), ("", ""))
        return {"frontmost_app": self.app, "frontmost_bundle": BUNDLES[self.app], "window_title": self.window(),
                "frontmost_window": self.window(), "page_url": self.url if self.app == "Safari" else "",
                "focused_role": NATIVE.get(focus[0], ""), "focused_label": focus[1], "executed": ran,
                "running_apps": ["Slack", "Safari", "Notes", "Finder"], "known_apps": ["Slack", "Safari", "Notes"],
                "default_browser": "Safari",
                "ui_snapshot": {"id": f"s{self.snapshots}", "source": "native", "complete": True,
                                "app_name": self.app, "bundle_id": BUNDLES[self.app],
                                "window_title": self.window(), "window_id": 7, "elements": elements}}

    def new_screen(self):
        lines = [f'@e{i} {role} "{label}"' + (" focused" if focused else "")
                 + (" selected" if self.app == "Slack" and label == self.chat else "")
                 for i, (role, label, focused) in enumerate(self.controls(), 1)]
        return {"app": self.app, "window": self.window(), "tree": "\n".join(lines),
                "url": self.url if self.app == "Safari" else ""}

    def refuses(self, step):
        """What the app says when a step names something it cannot type into."""
        if step.get("do") != "type_text" or not step.get("ref"):
            return ""
        role = self.controls()[int(step["ref"][2:]) - 1][0]
        return "" if role.startswith("text") and role != "text" else (
            f"{step['ref']} is a {role}, not a text field. If it opens the right place, write "
            f'{{"do":"press","ref":"{step["ref"]}"}} and stop to see the new SCREEN')

    def run(self, step):
        verb = step.get("do")
        if verb == "open_app":
            self.app = step["app"]
        elif verb == "open_url":
            self.app, self.url = "Safari", step["url"]
        elif verb == "note":
            self.note = f"{step.get('title', '')} {step.get('body', '')}"
        elif verb in ("press", "press_ui", "press_element"):
            label = step.get("label") or ""
            if step.get("ref"):
                label = self.controls()[int(step["ref"][2:]) - 1][1]
            if self.app == "Slack" and label == "Send now":
                self.send()
            elif self.app == "Slack" and label in ("Priya Sharma", "Sam Ortiz", "Lena Fox"):
                self.chat, self.switcher = label, None
        elif verb in ("type_text", "paste_text", "search_text", "replace_text"):
            if self.switcher is not None:
                self.switcher = step["text"]
            elif self.app == "Notes":
                self.note += " " + step["text"]
            else:
                self.draft = step["text"]
        elif verb == "key":
            if step["key"] == "k" and self.app == "Slack":
                self.switcher = ""
            elif step["key"] == "return" and self.switcher is not None:
                self.chat = "Sam Ortiz" if "sam" in self.switcher.lower() else self.chat
                self.switcher = None
            elif step["key"] == "return" and self.app == "Slack":
                self.send()
            elif step["key"] == "return" and self.app == "Notes":
                self.note += "\n"

    def send(self):
        if self.draft:
            self.sent.append((self.chat, self.draft))
        self.draft = ""


TASKS = {
    "reply": ("reply saying I'm five minutes late", lambda: Mac("Slack"),
              lambda m: any(w == "Priya Sharma" and "minutes late" in t for w, t in m.sent)),
    "message": ("message Sam Ortiz on Slack that the build is green", lambda: Mac("Safari"),
                lambda m: any(w == "Sam Ortiz" and "green" in t for w, t in m.sent)),
    "web": ("search Google for standing desks", lambda: Mac("Safari"),
            lambda m: "google" in m.url and "standing" in m.url),
    "github": ("search GitHub for swift argument parser", lambda: Mac("Safari"),
            lambda m: "github" in m.url and "swift" in m.url),
    "note": ("make a note called groceries with milk and eggs", lambda: Mac("Safari"),
             lambda m: all(w in m.note.lower() for w in ("groceries", "milk", "eggs"))),
}


LOCAL = "local" in sys.argv


class OnDevice:
    """The shipped worker, on its own event loop so both arms can call it."""

    def __init__(self):
        from velora_engine.native_runtime import NativeRuntime, discover_package
        self.loop = asyncio.new_event_loop()
        threading.Thread(target=self.loop.run_forever, daemon=True).start()
        self.runtime = NativeRuntime(discover_package())

    def ask(self, system, user, tokens):
        reply = asyncio.run_coroutine_threadsafe(self.runtime.generate(
            system, user, max_tokens=tokens, deadline_ms=35_000), self.loop).result()
        return trace(reply.get("text") or f"({reply.get('status')})")

    def close(self):
        asyncio.run_coroutine_threadsafe(self.runtime.aclose(), self.loop).result()


def ask(system, user, tokens):
    if LOCAL:
        return DEVICE.ask(system, user, tokens)
    body = {"model": MODEL, "stream": False, "think": False, "options": {"temperature": 0, "num_predict": tokens},
            "messages": [{"role": "system", "content": system}, {"role": "user", "content": user}]}
    request = urllib.request.Request(HOST + "/api/chat", json.dumps(body).encode(), {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=40) as reply:
        return trace(json.load(reply)["message"]["content"])


def trace(text):
    if "-v" in sys.argv:
        print("   ", text.replace("\n", " | ")[:400], file=sys.stderr)
    return text


def old(command, mac):
    from velora_engine import actions
    context = actions.ActionContext.from_dict({"transcript": command, **mac.old_state([])})
    session = actions.ActionSession(command, context, require_target_verifier=True)
    message, ran, calls, first, start = session.first_message(), [], 0, None, time.perf_counter()
    for _ in range(actions.MAX_TURNS):
        turn, error = None, ""
        for _attempt in range(2):
            raw = ask(session.system_prompt(), message + (f"\n{actions.turn_repair_note(error)}" if error else ""),
                      actions.PLAN_MAX_TOKENS)
            calls += 1
            try:
                parsed = actions.bound_observation_turn(actions.parse_turn(raw))
                if actions.turn_requires_target_verifier(parsed, session):
                    calls += 1
                    verdict = ask(actions.build_target_verifier_prompt(), actions.target_verifier_message(
                        session.transcript, str(parsed.get("goal") or session.goal), parsed.get("steps") or [],
                        session.current_ui_snapshot), 180)
                    evidence = actions.parse_target_verdict(verdict, session.current_ui_snapshot, session.transcript)
                    token = f"t{calls}"
                    session.state.allowed_ui_attestation = token
                    parsed = actions.attach_target_attestation(parsed, evidence, token)
                turn = session.accept_reply(json.dumps(parsed, ensure_ascii=False))
                break
            except actions.PlanError as problem:
                session.state.allowed_ui_attestation = None
                error = str(problem)
        if turn is None:
            return calls, first, time.perf_counter() - start, f"rejected: {error[:70]}"
        if turn.get("fail"):
            return calls, first, time.perf_counter() - start, f"gave up: {turn['fail'][:70]}"
        if turn["steps"] and first is None:
            first = time.perf_counter() - start
        for step in turn["steps"]:
            mac.run(step)
            ran.append(" ".join(str(v) for k, v in step.items() if k in ("do", "app", "text", "key", "url", "label")))
        if turn["done"]:
            return calls, first, time.perf_counter() - start, ""
        message = session.observation_message(mac.old_state(ran))
    return calls, first, time.perf_counter() - start, "out of turns"


def new(command, mac):
    from velora_engine import action_brain, actions

    async def on_device(session):  # not streamed, like the engine's local path
        yield ask(session.system_prompt, session.flat_message(actions.LOCAL_BUDGET), actions.PLAN_MAX_TOKENS)

    async def go():
        context = actions.ActionContext.from_dict({
            "brain_backend": "ollama", "ollama_host": HOST, "ollama_model": MODEL, "default_browser": "Safari",
            "running_apps": ["Slack", "Safari", "Notes", "Finder"], "screen": mac.new_screen()})
        session = actions.ActionSession(command, context)
        calls, first, start = 0, None, time.perf_counter()
        for _ in range(8):
            calls += 1
            reader, ran, missed = actions.StepStream(), [], ""
            async for chunk in (on_device(session) if LOCAL else action_brain.stream(session, threading.Event())):
                for step in reader.feed(chunk):
                    first = first or time.perf_counter() - start
                    missed = mac.refuses(step)
                    if missed:
                        break
                    mac.run(step)
                    ran.append(json.dumps(step))
                if reader.closed or missed:
                    break
            if not missed and (reader.done or reader.failure):
                return calls, first, time.perf_counter() - start, reader.failure
            session.record_reply(trace(reader.text))
            session.observe({"ran": ran, "failed": missed, "screen": mac.new_screen()})
        return calls, first, time.perf_counter() - start, "out of turns"
    return asyncio.run(go())


def main(arm):
    ask("Reply with OK.", "ready?", 5)  # neither arm pays for a cold connection
    loop = {"old": old, "new": new}[arm]

    def one(job):
        name = job[1]
        command, make, reached = TASKS[name]
        mac = make()
        calls, first, total, problem = loop(command, mac)
        return name, calls, first, total, problem or ("" if reached(mac) else "wrong result")
    with ThreadPoolExecutor(1 if LOCAL or "-v" in sys.argv else 2) as pool:
        rows = list(pool.map(one, [(rep, name) for rep in range(REPS) for name in TASKS]))
    for name in TASKS:
        mine = [row for row in rows if row[0] == name]
        firsts = [row[2] for row in mine if row[2] is not None]
        print(json.dumps({
            "arm": arm, "model": "LFM3 Fast" if LOCAL else MODEL, "task": name, "calls": [row[1] for row in mine],
            "first_step_s": round(statistics.median(firsts), 2) if firsts else None,
            "done_s": round(statistics.median(row[3] for row in mine), 2),
            "all_done_s": [round(row[3], 2) for row in mine], "problems": [row[4] for row in mine if row[4]]}))


DEVICE = OnDevice() if LOCAL else None
main(sys.argv[1])
if DEVICE:
    DEVICE.close()
