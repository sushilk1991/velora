# Velora — Architecture

Two processes, one product:

```
┌──────────────────────────── Velora.app (Swift, SwiftPM) ────────────────────────────┐
│ menubar/hotkeys · mic/HUD/insertion · settings/onboarding · consent alerts          │
│ history/intelligence (SQLite) · meeting detector/capture/store · engine supervisor  │
└────────────────────┬──────────────────────────────────────┬───────────────────────────┘
                     │ ~/.velora/engine.sock                │ ~/.velora/control.sock
                     │ framed JSON + raw PCM                │ owner-only newline JSON
┌────────────────────┴────────── velora-engine ─────────┐   ┌┴─────────────────────────┐
│ STT + conservative cleanup · modes · model lifecycle  │   │ installed CLI / MCP stdio│
│ meeting-track transcription · local notes generation  │   │ narrow, default-off API  │
└───────────────────────────────────────────────────────┘   └──────────────────────────┘
```

## Why this shape

- **MLX is required** → Python is where MLX STT/LLM APIs are mature (`parakeet-mlx`, `mlx-whisper`, `mlx-lm`). Pure-Swift MLX STT is not production-ready (swift-parakeet-mlx archived). Research: docs/research/stack-research.md.
- **Native feel is required** → the user-facing surface (menubar, HUD, hotkeys, insertion, settings) is 100% Swift/AppKit/SwiftUI. Python is an invisible inference server.
- **No Xcode project required** → SwiftPM executable + hand-rolled `.app` bundle. Development uses a stable local identity; release builds require Developer ID signing, hardened runtime, notarization, and stapling. The stable bundle id is `com.sushil.velora`; a one-time migration copies missing `velora.*` preferences from the legacy `com.velora.app` domain.
- **Agents should not become a second trust boundary** → the CLI/MCP process never opens the engine socket directly. It asks the running app through a separate owner-only broker, which enforces the preference gate, response projection, single-use microphone consent, and foreground-work arbitration.
- **Meeting capture must remain visible and recoverable** → detection only proposes a recording; the app owns explicit consent, a persistent recording indicator, disk-spooled tracks, retention/deletion, and resumable post-processing.

## Settings persistence and portability

`~/.velora/settings.json` is the typed source of truth for portable app preferences and every known portable engine setting. It has a format identifier and schema version and is written atomically with mode `0600`. On first launch after this change, `AppConfig` migrates the old portable `UserDefaults` values plus default-mode/cleanup flags, streaming cleanup, recording limit, and audio retention/cap into the file. Machine identity, security gates, onboarding/sidebar state, Calendar opt-in, microphone UID, launch-at-login state, and update timestamps remain in the macOS preferences domain and can never enter the portable document.

The engine still owns `~/.velora/config.json`. The app projects speech/language and portable engine settings into it while preserving the machine-selected cleanup model, dictionary keys, and unknown keys. Swift and Python hold the same `config.json.lock` across each read/mutate/atomic-write transaction; Python model changes patch only their owned key, so the two processes cannot lose one another's changes. App writes fail closed when an existing engine config is unreadable, preserving it for recovery. App launch re-projects the engine subset so an installed settings file takes effect.

Settings › Advanced exports that same versioned, portable-by-construction document. Import validates the complete file and rejects malformed values or newer schema versions before writing; a downgraded app also refuses to import over a preserved newer canonical file. During commit, an owner-only `settings.import-backup.json` remains beside the canonical file until engine projection succeeds. Projection failure restores the prior bytes exactly. The app then applies hotkey, HUD, appearance, meeting, and speech-model effects without replaying dozens of persistence observers or starting an updater download. A changed speech model and tighter dictation/meeting audio limits are disclosed before confirmation. Machine-local state remains on the destination Mac. History, recordings, dictionary state, the cleanup model, macOS permissions, and `modes/*.json` have separate lifecycles and are not settings-transfer payloads.

## Process lifecycle

1. App launch → engine supervisor starts `uv run velora-engine` (working dir `engine/`), waits for the `ready` handshake (engine preloads the STT model, then warms the cleanup model and a generic immutable prompt prefix in the background).
2. Crash/hang → supervisor restarts engine with backoff; HUD shows error state if a dictation was in flight; app remains usable (menubar shows degraded state while restarting).
3. App quit → engine terminated (it also self-exits if socket closes / parent pid dies).
4. Idle unload (optional setting): engine drops LLM weights after N min idle to free memory.

Socket retry polling runs only while disconnected; EOF or a completed engine
replacement re-arms it. Child stdout/stderr retain up to 5 MB in `engine.log`
and 5 MB in `engine.log.1`, including the final bytes at process exit.

## Foreground audio coexistence

Opening a Bluetooth headset microphone makes macOS switch that headset from
high-quality output to its lower-bandwidth two-way voice route. A microphone
explicitly selected in Settings is opened directly, independently of the
output route; choosing the Mac's built-in microphone avoids that Bluetooth
route change entirely.

For foreground dictation, `MediaPlaybackCoordinator` also pauses playback when
Core Audio reports exactly one unambiguous supported player (Music or Spotify)
actively producing output. It verifies that the same process stopped before it
owns any resume obligation, then restores playback shortly after microphone
capture ends. Already-paused, active browser/call, multi-player, quit, manually
resumed, and permission-denied cases never receive a matching toggle. This uses
the existing Accessibility grant and the system media key, not Apple Events or
private MediaRemote APIs. Meeting capture does not use this policy.

Opt-in "Quiet other audio while recording" (Dictation › Input, default off)
complements the pause with `OutputDuckingController`: it lowers the default
output device's virtual main volume to a third while recording and restores
the previous level on that same device at every release point (stop, cancel,
failure, termination). Manual volume changes are respected. Muted or silent
outputs are never touched, and devices without
a macOS-controlled volume (some displays) fail the capability probe and skip.
Duck and restore are idempotent, so overlapping session lifecycles can never
wedge the volume; restores are unconditional, so toggling the setting
mid-recording cannot leave a ducked level behind.

## Wire protocol (unix socket, length-prefixed frames)

The Swift app owns the engine's single active control connection. Additional
local clients receive a fatal protocol error and are closed; they cannot
displace an in-flight app dictation. A reconnect is accepted after the owner
disconnects.

Frame = `u32 length (LE) | u8 type | payload`.

Types:
- `0x01 JSON` — control, newline-free JSON object.
- `0x02 AUDIO` — raw PCM chunk: 16kHz mono Float32 LE.

Startup events are split: `ready` means the speech model can accept
dictation; legacy `setup_complete` reports that startup preparation ended,
even if writing-model acquisition failed. Use authoritative download snapshots
to determine each model's readiness.
Onboarding's guided first try and Finish need only speech readiness. A failed
writing model leaves dictation available and shows its own recovery controls.
The app uses `download_status` for model acquisition and adoption.

`ready.reprocess_jobs` is an authoritative list of active and queued History
reprocess leases (`request_id`, `audio`). App requests include a UUID
`request_id` and receive `reprocess_activity` changes. A job settles only after
the STT executor has released its work; a preempted job keeps its lease while
queued. This state belongs to the app, not the lifetime of a History pane.
Socket reconnects can preserve an engine job, so Ready alone cannot clear its
recording protection. Clients that omit `request_id` retain the older event
sequence.

Storage cleanup compares record revisions and file identities against a
preview before applying changes. Default transcript policies retain text
indefinitely. A private `cleanup-pending.json` records only owned recording
basenames/meeting UUIDs and deletion association, so failed unlinks can be
reviewed and retried after rows have gone. Pending record-associated cleanup
requires the row to remain absent. Meeting orphan removal rechecks row absence
under the store's write transaction and never follows directory/track links.
Trial feedback removal has a recovery receipt so a refused History commit
restores related correction text and provenance.

### Model acquisition and recovery

The server accepts `ping`, `status`, `download_status`, model selection and
recovery before speech is ready. Capture requests fail with a preparation
error until speech adoption. Changing a model retains the serving model and
saved choice until verified replacement weights load successfully.

```
app -> engine  {"cmd":"download_status"}
engine -> app  {"event":"download_status","schema":1,"engine_id":"boot-id",
                 "sequence":3,"snapshot":true,"downloads":[
                   {"model":"repo/model","kind":"stt","revision":null,
                    "attempt":"attempt-id","state":"downloading",
                    "bytes_received":4096,"bytes_total":null,"retry_index":0,
                    "retry_at":null,"error":null,"resume":"none",
                    "retry_allowed":false,"restart_allowed":false,
                    "active_model":null}]}
app -> engine  {"cmd":"retry_download","model":"repo/model","kind":"stt",
                 "attempt":"attempt-id"}
app -> engine  {"cmd":"restart_download","model":"repo/model","kind":"stt",
                 "attempt":"attempt-id"}
```

Snapshots contain the full list, scoped to an engine boot. Clients reject
older sequences and accept equal authoritative snapshots after reconnect.
States are `queued`, `downloading`, `verifying`, `loading`, `retry_wait`,
`ready` and `failed`. `ready` requires successful adoption, not just downloaded
bytes. Auxiliary readiness does not replace the primary `active_model`.
`error` is null or `{category,code,message,retryable}`; `retry_at` is a Unix
retry deadline or null. Unknown byte totals remain null.

Transient transfer failures retry after 2, 5 and 15 seconds. Recovery requires
the exact model/kind/attempt. The coordinator cancels and reaps the previous
worker before starting another; stale attempts return the current snapshot.
Restart discards only owned incomplete files. Verified completed files and
usable legacy caches survive. Partial file continuation requires matching
revision/file identity and validated Range responses; otherwise that file
restarts. `resume` reports `none`, `completed_files`, `partial` or
`file_restarted`. Installed STT and cleanup load verified local paths without
Hub access; cleanup subprocess respawn retains that source.

Settings and onboarding share the supervisor's snapshots. Recovery actions
stay disabled until a reply snapshot. The wire has no recovery-command
correlation: an unrelated equal-sequence read can reenable controls before the
decision completes. Engine serialization still prevents competing workers.
Settings groups source weights and derived caches per model, with APFS/shared
storage caveats. `remove_model` is engine-coordinated: serving/configured,
pending, and cached reprocess models are protected; inference and acquisition
must be idle. The coordinator fences reacquisition until removal's disk work
really finishes, even after cancellation. Writer locks survive deletion.
Only marked Velora-owned copies are removed, never shared Hub files, signed
bundle resources, or imported external model files.

Selection accepts an optional nonempty `request_id` of at most 128 characters.
`model_set` echoes it; selection errors include `command:"set_model"`, model,
kind and validated nullable request ID. At most 64 distinct request entries
share a generation. Identical IDs deduplicate; distinct coalesced IDs settle
with the same established outcome. Superseded identified requests receive
`model_selection_superseded`; legacy supersession stays silent. Clients settle
only matching replies or new authoritative adoption, never cached serving
state. Disconnected model-changing imports reject before any settings writes.

A generation's terminal outcome is immutable. Its shielded reply drain has
one two-second transport budget and advances its cursor before writing, so
cancellation cannot replay a potentially delivered frame or change acceptance
to rejection. Timeout fences only the captured still-current writer without
waiting on `wait_closed()`. Reconnect uses new generations and authoritative
state; old unsent IDs are not replayed. Model adoption survives transport loss.

Voice Edit emits `edit_phase` with its request `id`, `phase` (`loading` or
`inference`) and `stall_after_s`. The app rearms the matching edit watchdog
from receipt of each phase. Cleanup worker loading allows 45 seconds; cold
recovery and inference have separate bounds. Cancelling an await does not
stop a running inference thread: executor work stays quarantined until it
finishes and owned cleanup subprocesses are reaped. Action recovery retains
its absolute 90-second budget; notes startup waits within its existing shared
15-second readiness budget.

Control flow for one dictation:
```
app → engine  {"cmd":"start","session":"uuid","context":{"bundle_id":"com.tinyspeck.slackmacgap",
               "app_name":"Slack","mode":null,             # mode:null = auto-resolve
               "entities":[{"type":"file","value":"authCheck.ts"},   # cheap window title/URL
                           {"type":"person","value":"Priya"},{"type":"site","value":"gmail"}]}}
app → engine  AUDIO frames (streamed live during recording, ~100ms chunks)
app → engine  {"cmd":"stop","session":"uuid",             # only already-ready context
               "entities":[{"type":"glossary","value":"authCheck.ts"}]}
engine → app  {"event":"partial","session":"...","text":"..."}       # only context.stream_typing:true
engine → app  {"event":"transcript","session":"...","raw":"...","ms":412}
engine → app  {"event":"final","session":"...","text":"...","raw":"...","mode":"chat",
               "cleanup_ms":389,"cleanup_wall_ms":402,"cleanup_applied":true,
               "total_ms":811,
               "audio":"uuid.ogg"}   # audio present when archived (.ogg/.flac/.wav)
```
Other commands: `cancel`, `ping`, `status`, `reload_config` (modes/vocab changed), `set_model`, `reprocess`.

## Modes v2, Dictionary scopes and cleanup backends (0.44)

### Mode file (`~/.velora/modes/*.json`)

Every field after `formatting` is optional; a file without the new fields
behaves exactly as it did before 0.44. Validation lives in
`config.validate_mode_fields` (engine) and `ModeRecipeDocument` (app), which
must agree.

| Field | Type | Default | Meaning |
|---|---|---|---|
| `name`, `prompt`, `formatting` | text, text, `off\|light\|full` | — | Unchanged. The UI calls `formatting` "Cleanup". |
| `apps` | [bundle id] | [] | An app belongs to one mode. |
| `sites` | [text] | [] | Any domain or URL substring (`claude.ai`, `github.com/pulls`), lowercased without scheme or `www.`. The 26 legacy slugs (`gmail`, `slack`, …) still match the detected site slug. A site rule beats the browser's app rule. |
| `kind` | `default\|message\|email\|note\|code\|agent\|raw\|custom` | from the name, else `custom` | Icon, template and the Agent/Code gates. |
| `icon` | SF Symbol name | by kind | Display only. |
| `tone` | `casual\|neutral\|formal` | `neutral` | One prompt sentence; `neutral` adds nothing. Ignored when `formatting` is `off`. |
| `options` | `{instruction, exact_identifiers, literal_symbols}` bools | all false | Code/Agent switches; one prompt sentence each. |
| `examples` | `[{input, output}]`, ≤ 8 | [] | Few-shot pairs sent to the writing model as prior turns. |
| `context_active_app` | bool | true | App line and on-screen spellings in the prompt. |
| `context_selection` | bool | false | Selected text as reference data. |
| `context_clipboard` | bool | false | Clipboard text as reference data; the app sends it only when it was copied within 3 s before recording. |
| `shortcut` | hotkey text | none | Starts a recording in this mode (app only). |
| `auto_send` | bool | false | Press Return after insert (app only). |
| `vocabulary`, `replacements`, `steps` | as before | — | Still honoured. The app moves `vocabulary`/`replacements` into Dictionary entries scoped to the mode. |

Mode for one dictation, first match wins: explicit mode (per-mode shortcut or
HUD pick, `context.mode` / `stop.mode`) → site rule → app rule → category
fallback → Default.

### Dictionary scopes

`config.json` carries the global manual dictionary in `vocabulary` and
`replacements`, and the mode-scoped one in `mode_vocabulary`
(`{"agent": ["Rex"]}`) and `mode_replacements`
(`{"agent": {"cloud code": "Claude Code"}}`), keyed by lowercased mode name.
The active set for a dictation is global + that mode's scope + the mode
file's own fields; on a conflicting heard phrase the mode-scoped rule wins.

Replacements are case-insensitive whole-phrase matches and run twice: before
the writing model sees the transcript (so it reads "Claude Code", not "cloud
code") and after it (so a spelling it reverted or recased is restored). They
also run on every model-free path: cleanup off, Raw, formatting-off modes and
short terminal text (command lines with shell syntax stay byte-for-byte).
Vocabulary reaches STT as Qwen3-ASR hotwords and the Whisper/Parakeet glossary
prompt, and the writing model as allowed spellings.

### Dictation context additions

`start.context` may add `url` (page URL without query, for site rules),
`selection` and `clipboard` (text, ≤ 2,000 characters each). The engine uses
`selection`/`clipboard` only when the resolved mode enables that context.
`stop` may add `mode` to override the mode chosen at start (HUD switch while
recording). `final` adds `context_used: ["app","selection","clipboard"]`.

### Cleanup backends

`cleanup_backend` is `local` (default, on the Mac), `ollama`, or `cli`;
`cleanup_ollama_model` names an Ollama tag and `cleanup_cli` one of `claude`,
`codex`, `pi`, `gemini`. Ollama is called on a kept-alive connection to
`http://127.0.0.1:11434/api/chat` (`stream:false`, `think:false`,
`keep_alive:"10m"`, tight `num_predict`). A tag with a `remote_host` or a
`cloud` suffix is Ollama Cloud: the transcript leaves the Mac, and Settings
says so. Any timeout, error or rejected output falls back silently to local
cleanup, so a dictation never fails on the backend. The local writing model
stays loaded for that fallback. `warm` (hotkey down) also opens the Ollama
connection.

### New commands

```
app -> engine  {"cmd":"test_dictionary","id":"1","text":"open cloud code in valora","mode":"Agent"}
engine -> app  {"event":"dictionary_tested","id":"1","before":"…","after":"open Claude Code in Velora",
                 "mode":"Agent","rules":[{"heard":"cloud code","written":"Claude Code","scope":"agent"},
                                          {"heard":"valora","written":"Velora","scope":"global"}],
                 "vocabulary":["Rex","Velora"]}
app -> engine  {"cmd":"test_mode","request_id":"2","text":"…","mode":"Agent"}      # or "inline_mode":{…}
engine -> app  {"event":"text_formatted","request_id":"2",…}                        # same reply as format_text
app -> engine  {"cmd":"detect_cleanup_backends","id":"3"}
engine -> app  {"event":"cleanup_backends","id":"3",
                 "ollama":{"available":true,"recommended":"glm-5.3-flash:cloud",
                           "models":[{"name":"glm-5.3-flash:cloud","cloud":true,"size":317}]},
                 "clis":[{"name":"claude","path":"/usr/local/bin/claude"}]}
app -> engine  {"cmd":"benchmark_cleanup","id":"4","backend":"ollama","model":"glm-5.3-flash:cloud"}
engine -> app  {"event":"cleanup_benchmark","id":"4","backend":"ollama","model":"glm-5.3-flash:cloud",
                 "ok":true,"ms":691,"text":"…cleaned sample…","error":null}
```

`test_dictionary` is model-free and instant. `benchmark_cleanup` runs one
fixed sample through the named backend (or the saved one) without changing
settings; `text` may supply a different sample. `recommended` is the model to
preselect: a known fast cloud model when pulled, else the first cloud model,
else the first local one. Embedding-only models are left out of `models`.
With `cleanup_backend` `ollama` and no `cleanup_ollama_model` saved, a
dictation uses the first local model or cleans on the Mac: a cloud model is
used only when it was chosen by name.

## Action Mode

Hold the Action hotkey (⌃⇧A by default), speak a command, and Velora carries it
out: opens the app, navigates, types. The command is transcribed in **Raw** mode
— cleanup would rewrite the names that identify a person or an app — and drives
an **observe→decide→act loop**: the model proposes a short batch of steps, the
app executes them for real, reads what the screen actually says, and reports
back; the model decides the next batch from what it sees. A failed checkpoint is
an observation, not a dead end — v1's one-shot plans died on every app whose
behaviour differed from a hardcoded recipe.

```
app → engine  {"cmd":"action_start","id":"uuid","transcript":"message Priya on Slack that I'm late",
               "context":{"frontmost_app":"Sublime Text","frontmost_bundle":"com.sublimetext.4",
                          "frontmost_window":"notes.md","running_apps":["Slack","Google Chrome"],
                          "selection":"","screen_names":["Priya Menon","#standup"],
                          "ui_snapshot":{"id":"…","complete":true,"elements":[…]}}}
engine → app  {"event":"action_turn","id":"uuid","turn":1,"sends":true,"goal":"…",
               "steps":[…],"done":false,"ms":1580}
app → engine  {"cmd":"action_observe","id":"uuid",
               "observation":{"frontmost_app":"Slack","window_title":"…",
                              "focused_label":"Query","focused_role":"AXTextField",
                              "selection":"…","screen_names":[…],
                              "ui_snapshot":{"id":"…","complete":true,"elements":[…]},
                              "executed":["open_app Slack","key cmd+k"],
                              "failed_step":"verify_context [Priya]: no match in '…'"}}
engine → app  {"event":"action_turn","id":"uuid","turn":2,"steps":[…],"done":false}
…
app → engine  {"cmd":"action_end","id":"uuid"}       # loop finished either way
engine → app  {"event":"action_failed","id":"uuid","code":"plan_invalid|planner_unavailable|unsupported|turn_limit|…"}
```

The controller is the same on-device Qwen that cleans dictation, prompted for
JSON (`actions.py`), with one repair retry for an ordinary malformed proposal.
An authoritative refusal caused by a missing/incomplete UI tree skips both the
impossible verifier call and the same-snapshot repair. The app permits only one
fresh-screen retry for `plan_invalid`, so a static inaccessible surface cannot
turn into a sustained inference loop. It shares the model with
dictation under the same preemption contract as Safe Voice Edit. A proposed UI
press is checked by a separate narrow model call against the same fresh tree,
except for one policy-complete navigation shape: a non-send turn may press one
exact repeated-collection member whose AXPress action is present, whose label
is non-committing, and whose label is named by the spoken command. That bounded
row press needs no second model to rediscover that a sidebar/list/search result
is navigation; unique controls, mixed/content-changing turns, and ambiguous
labels still go through the reviewer. After that exact collection press, the
fresh screen goes directly to the completion verifier. If unique active content
does not yet prove the spoken goal, control falls back to the normal controller;
the optimization cannot declare failure or success by itself. The reviewer approves navigation,
rejects the selected control, or proves the requested screen is already active
and replaces the press with an exact read-only verification. A
controller-authored bare `done`, or a reviewer that rejects a redundant header
press in prose, goes to one independent completion verifier. It may mark only
the entire non-send command complete and must cite an exact active element that
the app re-reads; it grants no action capability. Verifier evidence is bound by
the server to the immutable tree supplied for that specific call, so the model
cites only index, role, and label instead of echoing a random snapshot UUID.
When a turn would deliver text to another person,
another narrow model call sees the current structured UI and proposed action
shape (not the message body). It must cite the exact focused editable whose own
app-authored label names the recipient; a header or selected row is not enough.
The app re-reads that same AX object before typing and again before Return. The
pipeline is explicit and framework-neutral:
controller → target verifier (for delivery) → validator → executor → fresh
observation. The
spoken command remains the immutable task identity throughout; a controller
summary cannot replace it.

The controller receives the complete **semantic** tree
because repeated rows and results are valid navigation controls. The immutable
snapshot still retains every bounded AX node and frame for collection
classification, indexed execution, and runtime rechecks; the model projection
omits coordinates and unlabeled inert leaves while preserving useful nodes and
their ancestor chains. The target verifier receives a narrower
projection that also omits structurally repeated destinations: they are
categorically inadmissible evidence and otherwise compete with the unique active
header or content container the verifier must cite. The parser independently
rejects any repeated-collection citation, so projection is a model focus and
latency optimization rather than the safety boundary.

An accepted indexed AXPress also gets a 250 ms executor-level settle before
the next observation. AX reports that the action was accepted before many apps
publish the replacement hierarchy; without this capability-level settle, the
agent can receive the old tree and spend another model turn repeating the same
navigation. An exact editable AXTextField/AXTextArea/AXComboBox is also a generic
focus capability: the app sets AXFocused, verifies that exact object owns focus,
and observes again before any text. This contains no app, layout, or coordinate
rule. A final 750 ms bounded focus poll covers asynchronous Electron AX updates
without weakening the editable-target requirement.

Every executing action drives the same persistent HUD progress capsule whether
it starts from the voice hotkey or the local CLI/agent bridge. Reading,
planning, verification, execution, and recovery remain visible until a final
success, cancellation, approval request, or concrete failure replaces them;
dry-run planning stays silent. This keeps an external agent from controlling
apps behind an idle collapsed pill.

The loop is bounded: 8 accepted turns, one fresh retry after a rejected plan,
one session at a time, and the engine's
`ActionSession` owns the budgets so no turn can reset them. The Accessibility
observation is a bounded projection of the focused window's tree: hierarchy,
roles, authored labels, geometry, supported actions, generic selected/focused
state, and stable per-snapshot indices. Editable values are excluded so text
the action just typed cannot confirm its own target. Every string is defanged
(chat-template control markers neutralized, line structure collapsed) before
it reaches the prompt. Capture walks at most 800 nodes in 2 seconds (the
prompt's real guard is ACTION_MAX_INPUT_TOKENS); there is no per-node child
cap, and depth 128 is only a pathology guard beside the visited-element
check, so deep Electron composers and long lists such as System Settings'
Wi-Fi networks stay complete when the window fits the budget. Only
executable AXFocus and AXPress capabilities enter the model projection;
ubiquitous passive AXShowMenu/AXScrollToVisible advertisements do not inflate
it. Non-finite AX
geometry is omitted at capture and payload
projection; an invalid control frame that survives those guards fails locally
instead of silently turning into a planner timeout.

The full chat-template input for every Action model call is capped at 16,384
tokens before MLX prefill begins. Normal 800-node trees become much smaller after
semantic projection; a pathological screen that still exceeds the cap fails
closed without allocating a huge Metal working set. The Action controller runs
single-pass per turn (retaining its stable rules prefix in a session-scoped KV
cache), without extra speculative reviewer or non-send goal-verifier LLM calls.
An independent one-shot Target Verifier (`cache_scope=None`) runs strictly for
recipient-addressed sends so external delivery targets remain verified against
live AX elements without polluting the dictation prefix cache. `action_end`
drops the controller snapshot and clears unused MLX buffers. When Darwin reports
warning or critical memory pressure it also reaps the weight-owning cleanup
sidecar after an eight-second idle grace; a new action or dictation cancels that
pending reap. The next dictation, edit, meeting-note, or Action request lazily
reloads the same pinned model and warm dictation prefix. Loading is bounded,
retryable, cancellable, and runs outside the control-frame dispatcher, so ping
and cancellation remain responsive. Under normal pressure the ordinary dictation
prefix stays resident for latency.

The private model-worker transport uses a guarded 4 MiB ceiling in both
directions. Python's 64 KiB default cannot carry the worst-case bounded AX
prompt (or a fallback response that echoes it). A common system prompt used by
reusable prefix-cache candidates is transmitted once and reconstructed in the
child rather than duplicated on the wire; changing target-verifier trees are
not prefix candidates. The upstream 800-node AX snapshot remains the actual
data bound. Either side rejects an over-limit message before socket I/O, and a
malformed response retires the child on a bounded wall.

A controller or target-verifier timeout is infrastructure failure, not a
rejected plan. If the isolated cleanup child is replacing itself, the current
turn waits up to 12 seconds for the new child and retries once. If it still
cannot answer, the engine returns `planner_unavailable` without spending the
session's plan-rejection budget; it never spins fresh observations against a
model that is still warming.

**Step vocabulary** (bounded by design — no raw coordinates): `open_app`,
`open_url`, `wait_frontmost`, `verify_context`, `press_ui`, `set_ui`,
`menu_item`, `find_ui`, `search_text`, `type_text`, `paste_text`,
`replace_text`, `key`, `pause`, `media_control`, `verify_state`,
`play_first_video`, direct native macOS hands (`system_control`,
`window_control`, `scroll`, `clipboard`, `browser_control`, `find_files`,
`answer`), plus opt-in power-user hands (`run_command`, `coding_agent` —
disabled by default until the user enables **Shell & coding agent access** in
Settings > Action Mode, with `shell_safety.py` AST risk tiering blocking
catastrophic/pipe-to-shell commands and escalating mutations to `sends=true`);
`verify_ui` is inserted only from Target Verifier evidence on send actions.
Zero-LLM instant skills (`action_skills.py`) resolve common system controls,
window tiling/listing, browser tab/page/bookmark/download controls, Spotlight
searches, media commands, live info queries, and web navigation in milliseconds
without invoking the local LLM. Context snapshots include a cached
`SystemProfile` (`~/.velora/cache/system-profile.json`, live default apps,
installed CLIs/coding agents, recent project directories) and a 5-minute
rolling memory of the last 3 completed commands (`ActionRecentMemory`). The
planner runs 100% on-device MLX by default (`action_brain.py`), with an
optional opt-in Settings selector for local CLI brains (`claude`, `codex`,
`pi`) that still route every proposed turn through the exact same Python +
Swift safety validators. `press_ui` names an exact element from the current
snapshot and is refused if the snapshot, app, role, label, or required
capability changed. It refuses truly destructive, financial, or externally
committing controls (send/delete/pay/purchase/sign out/quit…) while allowing
ordinary reversible UI controls. Every indexed action ends its batch and
requires a fresh observation before continuing. `press_element` is a
label-addressed legacy fallback only when no structured snapshot exists. There
is no app-to-role navigation table.

The semantic verbs (contract and probe evidence:
`docs/plans/2026-11-02-action-mode-semantic-actions.md`):

- `set_ui` puts an exact element into a state Swift listed in its `set`
  (`on`/`off`/`selected`/`expanded`/`collapsed`) and succeeds only when the
  app reads that state back. It is idempotent, so "turn on" an on switch does
  nothing. Native list rows usually have no AXPress but a settable
  AXSelected, so selecting a row is how sidebars are navigated; selection and
  disclosure carry no label denylist, while on/off keeps the press denylist
  minus setting words (`// toggle_exempt:`). A switch, slider or pop-up
  with no name of its own is named by the one short text in the run directly
  before it in its row, and by nothing when there are two (System Settings'
  Wi-Fi switch is `wifi-power` otherwise). When an explicit on/off command
  names a switch that is not on screen yet, pressing the System Settings
  sidebar row whose whole label is that target is navigation and skips the
  calibrated press check. In the foreground, once an observation shows
  exactly that switch in the requested state the engine ends the action
  with no model call (turn 1 too) and sends `observed` {snapshot, index,
  label, state}; Swift reports it completed only after re-reading that exact
  element live (`ActionHost.observedToggle`). A planner turn that only
  repeats that switch becomes that bare done, and on a partial tree a press
  of it while in the other state becomes `find_ui` for its label.
- `menu_item` names a menu-bar path. Swift resolves it live from the app's
  AXMenuBar (prewarmed per pid+bundle while the user speaks) and presses the
  leaf without opening a menu. It refuses destructive/committing leaves via
  the press denylist and blocks quit (`⌘Q`), while allowing standard editing
  and view menu commands. A press the app rejects after resolution ends the
  action rather than being retried, since it may already have run.
- `find_ui` re-walks the observed window for labels containing the text and
  returns the matches with their ancestors, for windows whose tree the
  800-node walk truncates. A find-scoped tree authorizes navigation and
  `verify_state` only: never indexed text, `verify_ui`, or target evidence.

**The safety gate is implemented twice**, in `velora_engine/actions.py` and again
in `Sources/Velora/Actions/ActionPlan.swift`. That is deliberate: the engine
guards what the model may propose, the app guards what the machine will do, and
only the app holds the Accessibility grant. Its rules:

- URL schemes are allow-listed to web, messaging, and non-scripting native app
  deeplinks (`https`, `http`, `slack`, `mailto`, `tel`, `facetime`, `sms`,
  `spotify`, `x-apple.systempreferences`, `notion`, `linear`, `discord`,
  `zoommtg`, `tg`, `whatsapp`, `notes`, `reminders`, `calshow`). `file:`,
  `javascript:`, `data:`, and scripting-bridge schemes (`shortcuts:`,
  `obsidian:`, `raycast:`, `vscode:`, `cursor:`) remain blocked.
- No `type_text` or `key` step may run before a `wait_frontmost` or
  `verify_context` step, so typed text can never land in whatever window happened
  to be in front.
- `type_text` stays single-line (no newlines), while `paste_text` and
  `replace_text` support multi-line text (`\n`) via concealed multi-type
  `NSPasteboard` save/restore (`org.nspasteboard.ConcealedType` + race-safe
  `changeCount` check).
- For every delivery action, message content itself is refused until the
  separate target-verifier call cites an exact active-recipient element. This
  applies even to an app Velora has never seen. A matching label is identity
  only: repeated peer collections—sidebars, search results, switchers, grids,
  and tab strips—remain pressable navigation but can never prove the active
  target, even when selected or focused. The verifier must instead cite unique
  target-bound content outside that collection, and the app re-reads its exact
  identity before typing. An unmodified Return that would commit the typed text
  requires the same check again after typing and before Return.
- `verify_context` requires ALL its terms, matched whole-word, each at least
  three characters and never the target app's own name — "Slack" appears in
  every Slack window title and would prove nothing.
- Every budget is capped and **spans the whole action, not one turn** (48
  steps, 4 000 typed characters, 16 turns; pauses are capped per batch). Text
  typed in turn N stays "unverified" into turn N+1 — the flag carries, and it
  is recomputed from what actually *executed*, so a verify_context that failed
  at runtime never counts as having verified anything.
- `sends` marks an action that delivers something to another person. It is
  declared on the first turn and locked — a later turn can never upgrade a
  draft into a send. A first turn that omits the field is treated as sending.
- A model that repeats the same rejected plan or the same recoverable runtime
  failure is stopped instead of consuming the remaining turn budget.

At execution time (`ActionExecutor`) each step re-checks reality: the frontmost
app must still be the one focus was established on, secure input must be absent,
the screen must not be locked, and `verify_context` brackets its screen reads
with frontmost checks so a focus change mid-check cannot let the plan verify one
window and type into another. Verification reads only app-authored strings —
window title, element description/placeholder, the highlighted row's label —
never a field's value, which would just be the plan's own typed text confirming
itself. Any failure stops the plan where it stands rather
than continuing blind.

The structured tree is the navigation source of truth. The controller reasons
from the same hierarchy/action contract in WhatsApp, a browser, or an app it has
never seen; no per-app layout recipe participates.

**Background execution (optional) with foreground fallback.** When the user has
the open-source [Cua Driver](https://cua.ai/cua-driver) installed and background
actions enabled, `BackgroundRoutingActionHost` can deliver an action to a
background window — the user keeps cursor, focus, and keyboard while the action
runs "over there". Routing is decided once per action at `open_app` when the
target is a *different* app than the one the user is in, the plan cannot deliver
content, the target is not a browser, and the driver daemon is healthy. When
background execution is disabled or `cua-driver` is unavailable, `open_app` and
`open_url` fall back cleanly to the foreground `SystemActionHost` instead of
refusing cross-app commands.

Web content is refused at the element level rather than by app category: any
text element under an `AXWebArea` is never a background target, because
Electron and embedded web views echo-confirm AX writes the DOM never saw —
the same reason the driver itself marks those writes unverifiable. Typing
addresses the target window's own text element by snapshot token (the
driver's default target, the pid's focused element, can live in a different
window of the same app) and counts as delivered only when the driver confirms
by value readback, or that same element's value changes to include the
insertion. An ambiguous window, an ambiguous element, or a truncated
accessibility tree refuses instead of guessing. `set_ui` and `menu_item` take
the same mutation lease and focus-preservation check as a press, and
`find_ui` re-observes only the routed window. A background `menu_item` runs
only while the routed window is its app's AXMainWindow, since a menu acts on
the main window. The planner, the validator,
and every budget above are unchanged: the driver is an actuator, never an
authority. Mechanism notes, the live-verified driver behavior, and its
security posture live in
`docs/research/2026-08-23-cua-driver-background-actions.md`.

## Local control protocol (CLI and MCP)

The installed `Resources/bin/velora` executable is a symlink to the app binary. Only that exact bundle-relative `Resources/bin/velora` location (or an explicit `--cli`) selects headless one-shot/MCP mode rather than AppKit; merely renaming a copy of the app binary does not. It connects to `~/.velora/control.sock`; the running app remains the authority for every request.

- AF_UNIX only: no TCP listener and no remote access.
- `~/.velora` is forced to mode `0700`; the socket is `0600`; `getpeereid` must equal the app's effective UID.
- One newline-delimited JSON request (maximum 1 MiB) and one bounded response per connection. The client keeps the connection open until that response; a full disconnect cancels only that request's in-flight action. Eight client workers cap concurrent work without blocking the accept loop.
- App shutdown closes the listener and every accepted client, revokes pending microphone consent, and locally completes active listen/file jobs before engine teardown. An approval response can never reopen capture after the lifecycle gate closes.
- `status` works while access is disabled so clients can explain how to opt in. `recent`, `search`, `stats`, `transcribe`, `listen`, and `action` require **Allow local CLI and agents**.
- History/search responses are projected to an explicit schema. They omit raw transcript, bundle id, audio/session paths, screen context, contacts, quality-learning state, and internal identifiers.
- `transcribe` returns cleaned text to that client only: it does not touch clipboard, write a sidecar, display the dictation HUD, or paste into an app.
- `listen` requires a visible approval for each call. It captures no AX screen context and never pastes. Cancellation or failure completes the external request and cannot fall through into the normal insertion path.
- `action` plans by default and returns the plan as text; carrying it out requires an explicit `execute: true`, and a plan marked `sends` requires a second, separate `allow_send: true`. Execution additionally requires Accessibility, no secure input, and an unlocked screen. The voice hotkey supplies both consents itself — holding a dedicated key and speaking the command is the instruction.
- MCP uses protocol version `2025-06-18` over stdin/stdout and exposes the same six allow-listed operations; it does not widen the broker's authority.

The control socket is deliberately separate from `engine.sock`. The engine socket carries PCM and privileged model controls for one app-owned connection; exposing it would bypass the app's policy and lifecycle checks.

## Private Meeting Memory

`MeetingDetector` polls local call-app/window metadata for Zoom, Teams, Slack Huddles, and browser-hosted Google Meet. Calendar matching is independent and opt-in. Detection only emits a candidate; `MeetingCoordinator` must show an explicit consent alert before capture starts, and a compact persistent HUD plus the menu-bar surface stay visibly in the recording state.

Capture preserves provenance instead of inventing diarization:

1. A directly selected `AVCaptureDevice` writes the microphone track (`Me`) as linear PCM in a CAF container. This keeps the chosen microphone independent of an AirPods/default output route. CAF can extend its audio-data chunk to end-of-file, so frames already flushed remain readable after a hard process termination.
2. An audio-only Core Audio process tap writes computer audio (`Them`) as a separate crash-resilient CAF track. It never requests display or window frames. Capture is not declared healthy until both requested tracks deliver frames, and microphone frames count only when a sample is louder than one 16-bit step of full scale in any accepted PCM layout (the same silence line the engine uses). A microphone that delivers only silence (a closed MacBook lid, a muted interface) starts the meeting degraded after 5 s and clears the flag at its first sound; a microphone whose writes or stream fail during startup fails the start instead. Only a microphone that never delivered sound gets the error sound and HUD warning, once per meeting; zeros after real sound only mark the meeting. Both are logged with the device, format and lid state. If computer audio fails, the persistent HUD says `Mic only` and keeps Stop available, and the audio recorded before the failure is kept.
3. `MeetingStore` writes a recording row before capture begins, then keeps metadata/transcripts/notes in a separate owner-only `~/.velora/meetings` tree and SQLite/FTS database. Audio paths are validated as private-root-relative before use. Graceful app quit revokes pending consent and finalizes active capture; after a crash, audio that reached disk is preserved as a recoverable failed meeting while empty preparations are removed. Interrupted processing resumes automatically, but a permanently failed recording requires an explicit retry and repeated engine restarts are capped.
4. `MeetingProcessor` transcribes each speaker track in bounded time chunks, checkpoints completed chunks, and resumes interrupted work. A track the app cannot open, or the engine rejects as `unsupported_audio` (format or decode), is skipped and recorded as a track issue. A file the engine could not read this time (`audio_load_failed`: converter timeout, full disk, a file that changed or vanished while it was read) is retried three times, at least 30 s apart, then fails the job; it is never skipped. Any other engine failure fails the job for Retry. A track of digital silence skips speech recognition and is labelled `silent`; one under 0.2 s is labelled `too_short`. The meeting fails only when no track yields speech. It then runs a chunked map/reduce notes pass for summary, decisions, and action items and keeps the notes (flagged partial) when some sections fail; after three sections in a row whose first attempt timed out (even if a split retry recovered them), each later section gets one attempt with no split retry; an output-limit or malformed first attempt costs no timeout and does not count. When the notes model itself goes away the engine restarts and the app requeues the job, so a fragment never ships as final notes. Notes that failed get one automatic retry, claimed in SQLite before it is queued (at most three per engine start), never repeated, and never applied to a cancelled job. Notes SQLite refuses to save are written again after 1 s, then generated once more.
5. Foreground dictation preempts meeting post-processing. Capture itself is disk-spooled; post-processing decodes one source track at a time.

The UI fetches meeting metadata in pages and loads a full transcript only for the selected meeting. Users can search, retry processing, play/export local tracks, or delete a meeting and its audio.

**Context Glossary.** One asynchronous capture starts with dictation, pinned to the active process/window. If activation precedes the same process's on-screen window, the background reader polls for up to one second, returning as soon as that window appears. Cancellation, secure input, lost Accessibility permission, or leaving the process ends the wait; a timeout is logged as a refusal. Accessibility text near the cursor has priority; fewer than three useful terms triggers active-window AX fallback, then local Apple Vision OCR if still sparse and Screen Recording is granted. The Context layer owns AX, exact-window ScreenCaptureKit capture, and Vision; screenshots never enter Python and are released after recognition. No vision model is loaded. A deterministic extractor ranks/deduplicates at most 24 spelling candidates, 40 characters each, 600 total. Existing validated file/person/channel and site signals retain explicit tagging and final browser-mode refinement. The cleanup prompt receives only bounded untrusted spelling data, never window prose or instructions.

`start` still carries the cheap focused-window title/URL entities it always did (~5 ms, capped at 0.25 s): the engine biases Whisper toward the on-screen names before a word is spoken, and a browser session resolves to its site mode while Stream Typing is live. The stop-time glossary adds spelling candidates; it does not replace those signals, which keep a reserved share of the term budget.

Stop consumes only a completed glossary; it never waits. Stop, cancel, errors, and new sessions invalidate late readers. Secure input, denied AX permission, a different WindowServer window, and a changed focused window fail closed; a window the user merely moved or resized does not. External listening and Action recording remain excluded. Context is neither logged nor stored in history/dictionary state or shared model-prefix caches. Screen context has no in-app off switch; old opt-outs are ignored. Accessibility reads continue without Screen Recording permission, which gates only the local OCR fallback. The optional Screen Recording grant is requested only through Settings > Dictation > Allow Local Screen Text Recognition. Pin-stage refusals always log their reason code, and the wait when the reader polled; `VELORA_CONTEXT_DIAGNOSTICS=1` adds the remaining stage and refusal metadata (counts and reasons, never screen text). Details and paired validation: `docs/plans/2026-09-16-context-glossary-design.md`.

**Audio archive + reprocess.** When `save_audio` is on (default), each session's
raw PCM is written to `~/.velora/audio/<session>.ogg` — Ogg Opus at 16 kHz mono
via libsndfile, ~3× smaller than FLAC and ~9× smaller than 16-bit WAV for
speech; 0600. FLAC is written instead when libsndfile has no Opus encoder and a
stdlib WAV when libsndfile is missing, and clips in every container (`.ogg`,
`.flac`, `.wav`) from earlier releases stay readable, seekable for reprocess
windows, and prunable. The live dictation spool stays raw PCM
(`.active/<session>.pcm16.part`) so a crash never loses audio to an encoder. The
`final` event then carries `audio` (the clip basename), which the app stores in
history. Retention runs on engine start and after each save: clips older than
`audio_retention_days` (default 180) are deleted, then a total-size cap
(`audio_max_mb`, default 4096) evicts oldest-first.
Reprocessing re-transcribes a saved clip, optionally with a different model:
```
app → engine  {"cmd":"reprocess","audio":"uuid.ogg","id":42,
               "stt_model":"mlx-community/whisper-large-v3-turbo","mode":null,"language":"hi"}
engine → app  {"event":"reprocessed","id":42,"audio":"uuid.ogg","raw":"...","text":"...",
               "mode":"Default","stt_model":"...","stt_ms":1830,"cleanup_ms":0,
               "cleanup_wall_ms":4,"cleanup_applied":false}
```
A model different from the live one is loaded once and cached across reprocess calls.

**STT models.** The default is chosen by the dictation **language scope** —
the question onboarding asks (English only, or English and other languages).
"English" uses Cohere Transcribe 2 Nano (0.34 GB); "multilingual" uses
Qwen3-ASR, the 1.7B tier at 16 GB RAM or more and the 0.6B tier below.
First-run acquisition waits until this language answer is committed.
The engine reports its recommendation in status; Swift mirrors the table
for pre-engine onboarding. The picker also offers Qwen3-ASR Max Accuracy,
Whisper Turbo (MLX and transcribe.cpp Q8), and Parakeet v3 (8-bit and full).
Existing ggml/GGUF files can be used in place: no copy, mutation, or deletion
of the user's file. Parakeet caches derive locally (int4 below 12 GB RAM, int8
below 24 GB) and reload-validate before reuse; low-RAM cache failures never
silently allocate full-precision weights. A saved choice the picker no longer
offers (`models.REMOVED_STT_MODELS`) moves to the recommendation on config
load, so the startup download job fetches it like a first run.

**Qwen3-ASR decode.** The 1.7B 4-bit model generates its tokens on a native
Metal decoder (`native/metal_qwen3`, loaded by `qwen3_metal.py` from the app's
`Resources/native`), up to 16 per GPU command buffer without waiting for the
host. MLX encodes the audio, on an FP16 tower converted in place at load. The
native decoder holds its own copy of the decoder weights (about 0.95 GB more
process memory than MLX decoding, measured).

The prompt is prefilled natively on an M4, where that is 2 to 5 times faster
than MLX, and by MLX on every other GPU: an M5 Pro runs MLX's matrices on its
neural accelerators in half the native time, and M1 to M3 are unmeasured
(`native_prefill_is_faster`). Native prefill holds back the prompt's last token
and decodes it as the first step; stock `generate()` runs it alone too, and one
pass over all of them can round a near-tied token the other way. The MLX
prefill hands its KV to the native decoder and keeps the hotword part of the
prompt between decodes, cut back to the prefix when a session ends.

The other Qwen3-ASR models, a bundle without the library, and a native failure
at run time all prefill and decode on MLX; a failure moves that backend to MLX
until it is reloaded. Clips longer than 150 s take mlx-audio's token stream.
`VELORA_QWEN3_METAL=0` restores stock decoding for A/B runs.

Every path stops on a sustained token cycle: a period of 1 to 16 tokens, at
least eight copies and 24 tokens (`repetition.py`, and `repeating` in
`decoder.mm`). A looping window of 4 s or more is split once at the quietest
point near its middle and both halves are decoded afresh; what still loops
keeps two copies. Cleanup output that introduces eight or more consecutive
copies of a phrase the speaker did not dictate is rejected.

"Add smart writing" during setup is optional (off by default below 12 GB).
Settings › Dictation › Fast dictation uses the existing `cleanup_enabled`
preference: no generative rewrite or transliteration, no startup writing-model
acquisition, and an idle loaded writer is hibernated. Explicit dictionary
replacements still apply. Advanced writing features need a writing model.
Cleanup uses
the same meaning-preserving prompt for Latin and non-Latin transcripts, retains
the input language and script, and applies list/structure cues semantically.
Opt-in `romanize_output` instead transliterates non-Latin text into the Latin
alphabet (Hindi → natural Hinglish; the words are kept, not translated). The
length-ratio divergence guard is disabled for that pass since transliteration
changes length.

**Latency budget:** ordinary dictation does not run display-only preview decodes or render provisional transcript text. The separate Stream Typing shortcut opts into a coalesced preview lane. Exact Accessibility/plugin targets receive a replaceable in-field draft; known opaque terminal inputs receive a revisable HUD transcript and one final insertion, never blind Backspaces. The authoritative decode on `stop` covers every audio sample. Cleanup owns one immutable static prompt-cache snapshot and forks it for chunk/final generation. The writing model runs in a persistent child process: its adaptive soft deadline begins at the first output token, while the responsive speech-engine parent enforces a true wall deadline around stalled prefill or native generation. A hard stall kills and warm-restarts only the writing worker. If cleanup exceeds its budget, is cancelled, or fails, the engine emits `final` with `cleanup_applied:false` carrying the raw transcript. Raw and measured stop-to-final time are retained in history.

**Streaming segment pipeline (whisper, smartness-v2):** preview-only mechanics remain available to explicit diagnostic fixtures but are disabled in production. The backend commits a segment when ≥10s of un-decoded audio meets a ≥0.7s pause (energy VAD; hard cap 25s), and the server starts that segment's LLM cleanup while the user is speaking. Superseded chunk work receives cooperative cancellation. On `stop`, dictations ≤45s re-decode the whole clip and clean once; longer ones stitch committed segments and decode/clean the tail. Any failure falls back to the whole-text path, so the fast path cannot lose transcript content. Config: `streaming_cleanup` (default true).

**Parakeet segments:** the same pause rule, but past 25s a segment closes at the first 0.2s of quiet rather than mid-speech; audio with no quiet at all (steady room noise) is never cut and decodes whole at stop. At any length, `stop` decodes only the un-decoded tail and stitches the committed segments; the whole clip is decoded instead when nothing was committed, a segment decode failed, or the tail decoded empty over speech. A speech span that decodes empty stays pending and is retried 3s later, the wait doubling per consecutive empty decode up to 48s. Spans over 120s decode in windows that share 15s of audio. Each seam joins on the longest run of ≥3 tokens that agree in text and within 1.5s; among equally long runs, the one with the smallest timing error wins. With no such run, the seam is cut at the widest gap between words. With Stream Typing, previews decode the last 25s of the open span about every 0.5s, backing off with decode time, and never change segment state.

**Writing-model ownership:** selection is app-wide. The native router uses the
selected backend for dictation, edits, recipe previews, meeting notes, and
generative action plans. Native startup and retry do not acquire the saved MLX
model. Generic tasks use their supplied system prompt through the same native
runtime; qualified dictation requests can retain the trained student prompt.
An invalid request or unavailable native backend returns an error or original
text without activating the saved backend. Only an explicit model change may
retire one backend and load the other. Native option logits are unavailable;
typed decision callers retain their validated generative path on that same
backend. Context and output limits remain 4,096 and 512 tokens respectively.

## Smart formatting policy (the "smart as Wispr Flow" part)

Two stages, both local:

1. **Deterministic gate (no LLM):** decides *if* and *how much* AI touches the text.
   - mode resolution: explicit user mode > per-app rule from mode files > category
     fallback (`CATEGORY_BY_BUNDLE` → built-in Message/Email/Note/Code/Terminal,
     so apps added after first run still resolve on frozen installs) > default.
   - browsers refine by web app: the page URL host (AX `AXDocument`/`AXURL`,
     https-only) or the trailing title segment picks a site slug (Gmail → Email,
     Notion → Note, Slack web → Message…) — only while the resolved mode is
     still Default, never over an explicit or user-bound mode. The HUD chip
     mirrors the same refinement.
   - Raw stays formatting-off. Terminal input below 12 words stays model-free and command-safe (explicit new-line controls still work).
   - very short utterances (< ~6 words) → punctuation-only, never restructured.
2. **LLM pass (Qwen3.5-4B MLX 8-bit on quality-tier Macs):** one prompt assembled from mode instructions, formatting strength, vocabulary hints, and app context. Code mode uses a conservative technical prompt; longer Terminal prose uses its terminal-aware prompt. Stable instructions and vocabulary precede volatile entities so the engine can prefill and snapshot the shared prefix. Strict rules are baked in: *transcribe-don't-answer*, preserve meaning, add no content, fix clear agreement/tense/speech artifacts, punctuate complete thoughts, apply self-corrections, and structure lists only when speech enumerates. Output is text only.
   - Anti-over-editing guard: if LLM output diverges too far from raw (length-ratio/similarity heuristic), fall back to raw. Principle #4 of the spec.

Mode files: `~/.velora/modes/*.json` — `{name, prompt, formatting: off|light|full, apps: [bundle ids], vocabulary: [...], replacements: {...}}`. Built-ins copied on first run; user-editable. Shipped built-in improvements reach existing installs through `_refresh_builtin_modes`: an installed file is rewritten only when it equals a previously shipped revision (`_BUILTIN_MODE_SUPERSEDED`), so any user edit permanently owns the file.

## Swift app modules (Sources/Velora/)

| Module | Responsibility |
|---|---|
| `App/` | main, AppDelegate, activation policy, engine supervisor |
| `Capture/` | Direct AVCapture microphone source, 16kHz mono Float32 conversion, RMS levels for HUD |
| `Hotkey/` | CGEventTap (hold + double-tap detection), Esc-cancel monitor, secure-input detection (`IsSecureEventInputEnabled`) |
| `Context/` | NSWorkspace frontmost app tracking, AX focused-element probe (secure field check), Context Glossary readers (near-cursor/window AX text, exact-window capture + Apple Vision OCR, term extraction) |
| `HUD/` | NSPanel host + SwiftUI capsule (state machine per design brief), Canvas waveform |
| `Insert/` | persist final transcript on pasteboard → temporary boundary-adjusted ⌘V → restore final transcript; CGEvent unicode typing fallback; per-app overrides |
| `EngineClient/` | socket client, framing, request/event routing |
| `Settings/` | SwiftUI settings tabs + onboarding flow, permission checks |
| `History/` | SQLite (raw SQL, no deps) store + menubar recents |
| `Actions/` | Action Mode: plan validation (mirror of the engine gate), step executor with per-step focus re-verification, macOS host (NSWorkspace/AX/CGEvent), app-name matching |
| `Control/` | owner-only local broker, CLI, MCP stdio server, response projection |
| `Meetings/` | candidate detection, explicit-consent orchestration, two-track capture, private store, resumable processing |
| `Config/` | app config + mode file loading/watching |

Concurrency: Swift 5 language mode (`.swiftLanguageMode(.v5)`) to avoid strict-concurrency friction with AVAudio/CGEventTap (spike finding); audio tap → lock-free level publishing to main actor.

## Engine modules (engine/src/velora_engine/)

| Module | Responsibility |
|---|---|
| `server.py` | asyncio unix-socket server, framing, session state machine |
| `stt.py` | mlx-whisper, parakeet-mlx and whisper.cpp (transcribe-cpp) backends behind one interface; both decode pause-bounded segments during recording and serve Stream Typing previews (see Streaming segment pipeline) |
| `qwen3_metal.py` | Qwen3-ASR native Metal decoder (ctypes), checkpoint check, packed FP16 audio tower |
| `cleanup.py` | mlx-lm load/generate, immutable prefix snapshot/fork, cancellation, TTFT-aware deadline, divergence guard |
| `formatting.py` | deterministic gate, mode resolution, prompt assembly, replacements |
| `models.py` | HF download/verify, model registry (user-selectable), language-scope + RAM-tied defaults |
| `quant_cache.py` | locally derived int8/int4 parakeet caches: build → reload-validate → atomic publish under a lock |
| `model_storage.py` | writer-locked removal of inactive Velora-owned model copies |
| `config.py` | modes/vocab loading shared with app via ~/.velora/ |
| `media.py` | audio decode and exact-coverage meeting chunk planning |
| `meeting_notes.py` | schema-checked chunk/map-reduce meeting summaries, decisions, and actions |
| `actions.py` | Action Mode planner prompt, plan parsing, and the safety validator |

## Permissions (TCC)

| Permission | Needed for | When requested |
|---|---|---|
| Microphone | capture | onboarding step 3 (NSMicrophoneUsageDescription in bundle Info.plist) |
| Accessibility | CGEventTap hotkeys + ⌘V posting + AX context | onboarding step 5, live-polled |
| Input Monitoring | reliable global hotkey event delivery | onboarding alongside Accessibility |
| Screen Recording (optional) | local Apple Vision fallback for dictation spelling | explicit Screen Text Recognition button in Settings > Dictation |
| System Audio Recording | remote meeting track via an audio-only Core Audio process tap | first explicitly confirmed meeting recording |
| Calendar Full Access (optional) | match nearby events to call-app candidates | only when the Calendar meeting toggle is enabled |

Spike finding: grants must be earned by the signed .app bundle (stable ad-hoc identity), not the bare binary; bare-binary tests mislead due to responsible-process attribution.

## Software updates

`UpdateChecker` reads the latest GitHub release, including its complete release
body and publication date. Automatic discoveries, manual checks, the menubar,
and Settings all converge on one native release window, and every surface
reads installer state through the shared `UpdateCopy` vocabulary. A daily
check opens the window at most once a day per version and never for a version
the user chose to **Skip**; closing the window decides nothing. Skip is
machine-local and scoped to the exact version, so a newer release is never
hidden by an older decision; it is the only choice that also excludes a
version from background staging, launch adoption, and quit-time install. With
"Download and install updates automatically" on, a discovery stages silently
and the menubar and Settings offer **Restart to Update** instead of a prompt.
The menubar's Check for Updates runs through Settings › General so its result
lands in that pane's status line. Settings exposes a bounded machine-local
cache of the latest fetched notes and the public release history. A cached
update remains actionable during the daily-check interval only when its DMG
metadata still points to an allowed GitHub host; the normal size, signature,
identity, version, and Gatekeeper checks remain mandatory. Remote Markdown
links are inert inside Velora, with the separately validated GitHub
release-page button as the only navigation action.

An explicit **Install Update** is one decision: `UpdateInstaller` downloads,
mounts, stages, verifies, swaps, and relaunches without a second Install or
Discard prompt. The existing security boundary remains mandatory: exact asset
size and version, strict code-signature validation, pinned team and bundle
identifiers, Gatekeeper/notarization assessment, and a detached swap helper
that re-verifies the staged bytes after the current process exits. Automatic
installation may stage a verified release in the background and apply it on
quit; clicking Install while that work is in flight upgrades the same attempt
to install and relaunch as soon as verification completes. The relaunch waits
for dictation, voice editing, file transcription, or meeting capture/finalize
to become idle, and rechecks that gate after the final signature pass.

## Repo layout

```
Velora/
├── Package.swift            # SwiftPM app
├── Sources/Velora/...
├── engine/                  # uv project (pyproject.toml)
│   ├── src/velora_engine/...
│   └── tests/               # engine pytest + protocol/meeting integration tests
├── Resources/               # Info.plist, sounds, icon
├── scripts/                 # make-app.sh, make-sounds.sh, engine-smoke.py
├── docs/                    # SPEC, ARCHITECTURE, research/
├── Makefile                 # build / run / test / app / sounds
```

## Testing strategy

- Engine unit/integration tests (`make test`): formatting, protocol framing, cancellation and shutdown terminal events, STT/cleanup fallbacks, media chunk coverage, meeting-note schemas, and real socket flows.
- App: the executable's `--selftest` path covers config/migrations, history/Intelligence SQL and privacy invariants, control protocol projection/limits/socket ownership, MCP framing/tools, meeting detection/store/recovery, and state-machine regressions without requiring TCC.
- Performance: `make perf-test` seeds 100,000 history rows and times the production `HistoryStore.insights()` plus first-page query. Meeting media tests include a sparse one-hour track and exact chunk coverage.
- Package: both debug and release binaries run self-tests; the built `.app` is exercised through its installed CLI, live app broker, file transcription, and MCP stdio path.
- Release: Developer ID identity/team, hardened runtime, timestamp, embedded provisioning entitlements, notarization ticket, DMG signature, and Gatekeeper acceptance are verified before install/smoke testing.
- Manual TCC/UI gates: real hotkey insertion, per-request agent consent, meeting system-audio capture, and Settings/Intelligence/Meetings visual inspection run from the signed app in an unlocked console session.
