# Action Mode v2: verification

Branch `agent/action-mode-kestrel-deepseek`, compared with `0d21720`.

Action Mode now makes one streamed plan per task, runs each step as it arrives,
and asks before anything irreversible. The old one planned a turn, had other
model calls check it, ran it, looked again, and repeated.

| | Before | After |
|---|---:|---:|
| Model calls to gate or verify | 1 per send, plus a "done" turn after most tasks | 0 |
| Copies of the safety rules | 2 (Python and Swift) | 1 (Swift) |
| `Sources/Velora/Actions/` | 14,383 lines | 11,398 lines |
| Engine action code | 4,940 lines | 694 lines |
| Planners | local, claude, codex, pi | those plus Ollama / DeepSeek |

**Not verified:** nothing was driven on a real app. The scenarios below run
against a simulated Mac, and the latency test uses a real model with a simulated
Mac. See [Not covered](#not-covered).

## 1. What was removed, and why

| Removed | Where | Why |
|---|---|---|
| Target Verifier (extra model call before every send) | `actions.py`, `server.py` | It refused "reply saying I'm five minutes late" every time, because the command names nobody. The user now sees the exact message and presses Return. |
| Goal and UI-action reviewers, attestation tokens, `verify_ui` / `verify_state` | `actions.py`, `ActionPlan.swift` | Local post-checks answer the same question for free. In the simulation the forced state proof also ended tasks early (see section 4). |
| Python plan validator, a mirror of the Swift one | `actions.py` (4,019 to 418 lines) | Two copies of the same rules had to be kept in step, and every mismatch showed up as a refused plan. |
| Swift plan validator | `ActionPlan.swift` (2,281 lines) | Replaced by `ActionStep.decode`, which checks shape only. Danger is judged once, on the real control. |
| Word fence on search URLs | `actions.py` | Refused a GitHub search for `&type=repositories` because the user never said "type". Now only a link carrying text read off the screen asks. |
| Required `wait_frontmost` / `verify_context` before typing | both validators | The executor checks the front app before each step, so the model need not write it. |
| `sends` declared on turn one and locked | both validators | It judged the model's description of the plan. The gate judges the control being pressed. |
| Regex skills (`action_skills.py`, 528 lines) | engine | A second planner with its own phrase lists. Only whole trivial commands ("open Safari", "mute") still skip the model, in 73 lines. |
| Shell AST tiers (`shell_safety.py`, 252 lines) | engine | Moved next to the shell, as `ActionShellPolicy`. |
| Batch cut at the first press, 250 ms and 750 ms fixed settles | both | They forced a model turn per click. Waits now end as soon as the change shows. |
| Label word lists for menus, toggles and presses (three lists) | both | One list in `ActionSafetyGate`. |

## 2. What came from Kestrel

| Idea | Here |
|---|---|
| One plan stream per task | `StepStream` finds each complete step in the stream; the app runs it while the rest is written |
| Look again only on a miss | `ActionLoop` starts a new turn only after a miss or a read |
| Text diffs of the screen | `ActionUIRefs`: stable `@e12` refs, and later turns carry only changed lines |
| Local gate, no scoring call | `ActionSafetyGate` + `ActionShellPolicy`: allow, hold, deny |
| Local verification | a post-check per step; a last press that changed nothing is "unverified" |
| Spoken intents without a model | `ActionIntents` |

Not ported: screenshot tiles. Velora reads Accessibility text only, so Action
Mode needs no Screen Recording permission and sends no pictures.

## 3. Tests

`swift build` and `make test` on the final code, 2026-12-24. Progress dots, log
noise and one compiler warning that was there before are left out:

```
$ swift build            (incremental)
Build complete! (5.08 secs)                        exit 0

$ make -j6 test          (the same suites, side by side)
selftest OK — 7369 checks
1642 passed, 24 skipped, 2 warnings in 143.78s (0:02:23)
site checks OK — 33 local references, 16 subpages
Ran 38 tests in 0.524s
OK
signing config tests OK
publish-release checks OK
engine bootstrap checks OK
Ran 14 tests in 2.780s
OK                                                 exit 0
```

Before the change, `make test` also exited 0. The shipping build,
which leaves the tests out (`-DVELORA_DISTRIBUTION`), compiles too.

New Swift tests: 48 multi-step scenarios on a simulated Mac
(`ActionScenarioSelftest.swift`) and tables for the decoder, gate, shell policy
and refs (`ActionContractSelftest.swift`). None opens an app or uses the network.

| Asked for | Scenarios |
|---|---|
| Browser navigation | 7, 8, 9, 11 |
| Ref press and stale-ref recovery | 18, 19 |
| Streaming dispatch | 37 (the first step is done before the second is written) |
| Ollama / DeepSeek NDJSON | `test_action_brain.py`, against a local fake server |
| Gate on Send, Delete, `rm` with no model call | 1, 2, 3, 10, 14, 17, 27, 28, 29 |
| Instant Esc | 34, 35, 36, 45 |
| Follow-up memory | 38 |
| Ways around the gate | 31, 39 to 44, 46 to 48 |
| Everyday tasks | reply 1, Slack message 4, draft 5, Linear 7, PDF to note 12, rename 13, calendar 15, repo tests 16 |

The scenarios found bugs in the new code, all fixed. Among them: "Copy link"
reported as unverified, Return in Apple Notes asking to send, and scroll and
window steps hitting the user's own window during background work.

The HUD question and the new Settings rows were rendered and looked at. The
renders missed one bug: in the running app a long question was cut
to one pill's height (61 of 111 points drawn). A test now draws the live HUD, and
it fails with the old code.

### Independent review

A read-only reviewer that had not written the code looked for ways around the
gate. Each of its five rounds found something, and all of it is fixed. Every fix
has a test except the tmux session check, which needs a live tmux. The last three
fixes (the accented quote, ⌥A and "Run Selected Text") were not reviewed again.

| Found | Now |
|---|---|
| "Typing into" a button pressed it, with no question | Refused; the planner is told to press it instead |
| Shell tricks: comments, `$@`, `tmux ls \; …`, `~/library`, wildcards, `printf`, `pytest --junitxml <file>` | A command runs unasked only if its program, subcommand and every option are on a list of harmless ones |
| `git status` can run code from a downloaded folder's settings | Anything that runs a folder's code asks in Downloads, `/tmp` and other volumes |
| Terminal lines: ⌃J, commands typed in pieces, ↑, split panes, ⌘Return | Return in a terminal always asks. Three attempts at tracking the line each left a way around, so the tracking was deleted. |
| Links to `google.attacker.com`, or carrying an email address or code from the screen | Exact search sites only; copied numbers, addresses and phrases ask |
| "Message #search-infra" taken for a search box | The word has to lead the field's name |
| Return sent behind the user's window was judged before the window came up | The window comes forward first, then the gate looks |
| Moving a file into `LaunchAgents`, or opening an executable without an extension | Both ask |
| A long message, command or prompt was cut off in the question | Shown whole, refused, or marked with how much is missing |
| An agent prompt could land in an unrelated tmux session | Needs a matching session that is not at a shell prompt |
| A meeting pill could cover a question that Return still answered | Nothing replaces a waiting question |
| Esc while the screen was being read was lost | Kept, and nothing goes to the model |
| An accent placed on a quote mark hid a second command | A line with such characters asks |
| ⌥A in zsh, or "Run Selected Text" in an editor, ran typed text | Both ask, and so does anything that says Run or Execute |
| "Git: Push" typed into a command palette ran unasked (found while fixing the others) | Judged by its words, like a button |

### Second review (Codex)

A review by another vendor's model found four more ways around the gate. The tests
for them were written first and failed on the old code (36 checks), then passed.

| Found | Now | Test |
|---|---|---|
| A control that went stale was found again by name and pressed without a second look, so "Archive" could become "Delete" | The gate judges whatever is found, for presses, switches and fields. A yes carries over only if the question is the same. | 46 |
| Return in a browser's address bar was always allowed, so a typed link skipped the link rule | The text in the bar is judged as a link. That includes text typed in pieces or pasted, and a bar that cannot be read asks. | 47 |
| One word under 20 letters could leave in a link (`?q=ProjectNightingale`) | Any word of six letters or more from the screen asks, unless the user said it or it is common in links. Split, percent-encoded and host-name spellings count. | link table |
| Return pressed twice was judged once, so the second could answer a dialog the first opened | Each press is looked at, judged and asked about by itself. Only arrows, Tab and paging repeat freely. | 48 |

What is left:

- The link rule stays a heuristic. A word under six letters, or cleverly encoded
  text, can still leave in a link.
- Words typed into a page's own search box still go to that page unasked.
- Asking is now more common. A link with one uncommon word that is on screen, and
  that the user did not say, asks first.
- A dialog that takes longer to open than the look between two presses can still
  get the second one, as with two separate Return steps.

## 4. Latency

Both planning loops with the same model on the same simulated Mac. Only time
waiting on the planner is counted, median of the runs. Every name and message is
invented; nothing was opened, typed or sent.

**DeepSeek through Ollama** (`deepseek-v4.1-flash:1214-cloud`, 3 runs)

| Command | Before: calls, time | Finished? | After: calls, time | Finished? |
|---|---:|---|---:|---|
| "reply saying I'm five minutes late" | 4, 5.9 s | refused | 1, 1.6 s | yes |
| "message Sam Ortiz on Slack that the build is green" | 5, 5.2 s | wrong result | 1–2, 1.5 s | yes |
| "search Google for standing desks" | 1, 0.8 s | yes | 1, 1.8 s | yes |
| "search GitHub for swift argument parser" | 2, 2.0 s | refused | 1, 1.0 s | yes |
| "make a note called groceries with milk and eggs" | 3, 2.9 s | wrong result | 1, 1.4 s | yes |

**On-device LFM3 Fast**, the default planner (2 runs)

| Command | Before: calls, time | Finished? | After: calls, time | Finished? |
|---|---:|---|---:|---|
| "reply saying I'm five minutes late" | 3, 4.8 s | refused | 3, 1.1 s | yes |
| "message Sam Ortiz on Slack that the build is green" | 5, 7.7 s | wrong result | 8, 2.8 s | gave up |
| "search Google for standing desks" | 1, 0.5 s | yes | 2, 0.7 s | yes |
| "search GitHub for swift argument parser" | 1, 0.5 s | yes | 2, 0.6 s | yes |
| "make a note called groceries with milk and eggs" | 4, 3.0 s | yes | 2, 0.5 s | yes |

What it shows:

- Tasks that took three to five calls now take one or two with DeepSeek.
- **A single call is not faster.** The Google search is one call in both, and was
  slower here after the change. Single DeepSeek calls ranged from 0.7 to 2.1 s.
- Times next to "refused" or "wrong result" are times to a failure, not a finish.
  In this simulation the old loop refused "reply" and the GitHub search, typed
  the Slack message without pressing Return, and saved the note without its body.
- The on-device model finishes four of the five. It cannot message someone whose
  chat is not open: it tries to type into the person's button, is refused each
  time, and stops with nothing sent. The old loop did not finish that task either.
- The on-device model writes one step per reply, so a web search costs it two
  short calls instead of one.
- Instant commands ("open Safari", "mute") use no model in either version.

Reproduce with `docs/research/2026-12-24-action-planner/latency.py`; raw numbers
are in `results.jsonl` beside it.

## Not covered

- No real app was driven. Slack, Linear, Notes and Finder steps are tested against
  fakes; the native commands are checked as text, not run.
- Five tasks are a smoke test, not a score. The Qwen writing models were not tried.
- `claude`, `codex` and `pi` streaming is tested with fake processes only.
- New Settings text is English only.
