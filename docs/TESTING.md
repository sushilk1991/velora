# Velora test matrix

This matrix keeps coverage tied to user-visible behavior. A green unit suite
does not replace real permission, audio-route, insertion, or signed-app checks.

## Automated gates

| Surface | Command | What it proves |
|---|---|---|
| Mac app | `make test-swift` | Deterministic state, storage, privacy, protocol, HUD, media-control, capture-policy, and update behavior |
| Engine | `make test-engine` | Speech, cleanup, formatting, meetings, audio storage, model fallback, and socket behavior with fake model backends |
| Engine coverage | `make test-coverage` | At least 80% branch coverage; review low-coverage risk areas instead of chasing a headline percentage |
| Public site | `make test-site` | Local assets resolve; navigation targets are valid; scripts and styles remain self-hosted; common trackers are absent |
| Release scripts | `make test-release-scripts` | Distribution credentials fail closed and the DMG verifier requires a complete bundled engine, CLI, and `uv` runtime |
| iPhone | `make test-ios` | Formatting, clipboard delivery, history durability, finalization policy, preferences, and shortcut handoff |
| Performance | `make perf-test` | Mac self-tests plus the 100,000-row history benchmark |

`make test` runs the first-line Mac, engine, site, and release-script gates
without requiring Xcode or macOS privacy grants.

The self-test harness (`Sources/Velora/Selftest`: `--selftest`,
`--action-probe`, the snapshot flags) exists in checkout builds only:
`.build/*/Velora` and a local `./scripts/make-app.sh` bundle, which is where
permission-gated self-tests run. The DMG build compiles it out
(`VELORA_DISTRIBUTION`; `make-dmg.sh` leaves `.build/release` and
`build/Velora.app` that way until the next local build) and strips the
executable, so the shipped binary is
not the one `--selftest` ran. It is built from the same sources with the same
release flags, minus the harness, and `verify-dmg.sh` checks the shipped
bytes with CLI, MCP, and engine-bootstrap smoke tests.

## The Mac harness shows nothing

`--selftest`, `--snapshot` and `--window-snapshot` run while someone is
using the Mac, so they put nothing on a display and never take focus.
`HeadlessWindows` (in `Sources/Velora/Selftest`) keeps the process
`.prohibited` (no Dock icon, no menu bar, no activation) and moves every
window off all displays as it orders in. The window server still composites
a parked window, so first responders, sheets and SwiftUI layout behave as
they do on screen, and `--window-snapshot` saves each window's real image:
traffic lights, corners and glass, at the display's scale, with no Screen
Recording grant. `--selftest` fails if any of its windows was ever over a
display.

| To | Run | Shows on screen |
|---|---|---|
| Run the Mac self-tests | `make test-swift` | nothing |
| Capture real windows | `.build/debug/Velora --window-snapshot <dir>` | nothing |
| Capture windows over the desktop (glass over real content) | `.build/debug/Velora --window-snapshot <dir> --onscreen`, or `VELORA_ONSCREEN_SNAPSHOT=1` | each window while it is shot |
| Let a self-test order windows in over a display | `VELORA_ONSCREEN_SELFTEST=1 .build/debug/Velora --selftest` | transparent windows |
| Run the tests that drive TextEdit | `VELORA_SELFTEST_LIVE=1` (or the test's own variable) | TextEdit, in front |
| Run the sandboxed dictation below | `python3 scripts/test-sandbox-dictation.py` (sets `VELORA_ONSCREEN_SELFTEST=1`) | its own window, in front |

Behind a locked screen the window server scales every window to 0.9×, so
`--window-snapshot` images come out at 1.8× instead of 2×; each log line
says so. Ask the owner before any run in the last four rows.

## Sandboxed bundled-engine dictation

```sh
./scripts/make-app.sh release none
python3 scripts/test-sandbox-dictation.py
```

Requires macOS with `sandbox-exec` and an interactive desktop. The script
copies the signed local app outside the checkout, denies app/child writes to
the real home and copied bundle, and denies reads of the live Velora and Hub
model stores. A writable control verifies the write fence. The harness
re-execs behind the normal ownership-checked scratch-home/defaults gate
(with a short `/tmp` parent to fit Darwin's Unix-socket path limit).

It boots the bundled engine into an empty venv, commits English/fast setup,
downloads its speech model, and feeds a known synthetic WAV through the
real audio conversion, socket framing, recognizer, finalization, private
clipboard, native text field, History and audio archive. It then hard-kills
only the supervisor-owned engine process group during a take and checks
restart/reprocessing, exactly-once History and no recovered-text insertion.
Hardware audio, permission/secure-input probes and media playback are
controlled fixtures; STT and the app/engine pipeline are real.

This is a local Seatbelt sandbox, **not a clean Mac VM**. Package/Python
downloads still need network; HF Hub offline mode is requested but is not
an OS network fence. It does not test first-run UI clicks, physical audio,
global hotkeys, external-app insertion or fresh TCC grants. Report, app log
and engine log remain in the printed evidence directory; a normal exit
removes the private home/venv. All harness code is excluded from DMGs.

## Hardware and permission gates

Run these when capture, permissions, hotkeys, insertion, meetings, packaging,
or updates change:

| Scenario | Expected result |
|---|---|
| `make test-live-audio` | The selected microphone, converted microphone stream, computer-audio tap, and combined meeting capture all deliver frames |
| AirPods with Apple Music or Spotify playing | Dictation pauses supported playback before opening the microphone and resumes only playback Velora paused |
| Hold, release, and cancel while an AirPods route is still opening | The request finishes or cancels without a stuck HUD, orphaned capture, or unwanted media resume |
| Meeting with microphone and remote audio | Recording starts only after confirmation; the compact indicator remains visible; both audio-only tracks are saved and processed |
| Computer-audio permission denied | Velora explains that no screen is captured, continues as mic-only when possible, and keeps Stop visible |
| Microphone fails during a meeting | Recording stops visibly and already-captured audio remains recoverable |
| Microphone, input-monitoring, or accessibility denied | The app gives the correct recovery action and does not claim to be listening or inserted |
| Screen Recording not granted | Accessibility screen-text reads still run; OCR is skipped, no permission prompt appears while recording, and mode resolution plus spoken @ tags still work |
| Password/secure field | No text is inserted, and no action plan runs |
| Voice action that sends ("message … that …") | Nothing is sent until Return is pressed on the HUD question, which shows the exact message; Esc and 30 s of silence both send nothing |
| Voice action stopped with Esc while planning, waiting or asking | The HUD says cancelled and no later step runs |
| Voice action against a real app (`velora action "…" --execute`) | The current app stays in front while the plan runs against the exact background process and window; a plan that cannot confirm that target stops without typing |
| Voice action with the screen locked | The plan fails with "the screen is locked" and opens nothing |
| Voice action while the target conversation is wrong | Only the switcher query is typed; the message body is never sent |
| Normal text field with a non-text clipboard item | Text lands once; Paste and restore preserves the original clipboard formats |
| Each dictation delivery choice, including delayed paste and another copy during delivery | Paste and keep leaves the result; Paste and restore restores the previous clipboard only after successful delivery; Copy only posts no input; a user copy wins |
| Fix this, remembered spelling, Undo, and text-only Reformat in History | Raw text is preserved; whole rewrites do not become spelling rules; Undo preserves newer dictionary edits; deleted/stale records cannot be overwritten; reformat works without audio |
| Modes Try it, recipe import/export, invalid files | Unsaved instructions affect only the preview; imported app assignments stay inactive; invalid documents preserve the working mode |
| Import a recording, search a passage, and play it | Conversion does not alter the original; imported speech is labeled Recording; search seeks to the matching passage; deletion stops playback |
| Rapid meeting action checkbox changes and refreshed notes | Click order is preserved; failed saves revert; generated notes do not silently apply an earlier completion callback |
| Local integrations after revoking a grant | Active requests cancel; final reads recheck access; supplied-only text/file formatting cannot expand private snippets or use personal vocabulary |
| Mac Shortcuts action catalog in the signed app | Get Last Velora Result, Reformat Text with Velora, Transcribe File with Velora, and Export Velora Meeting appear; cold launch waits for readiness; cancellation releases work; disabled grants remain disabled |
| Cleanup after a correction, a personal-note save, failed unlink, or socket reconnect | Stale previews preserve newer content; failures retain retry targets; reconnect snapshots preserve active jobs; choosing Forever invalidates an older automatic cleanup preview |
| Spanish interface and each sound set | Speech language stays unchanged; long labels remain usable; English fallback covers missing keys; cue previews never start capture |
| Proofread a selection in TextEdit, Notes, a Chrome textarea, Gmail compose, Slack, and VS Code | The selection is replaced in place and the HUD shows struck and inserted words; in Terminal or on a static webpage nothing is pasted and the HUD says the text is on the clipboard; a click or key press before the result lands leaves it on the clipboard |
| Quit during dictation or meeting capture | Capture stops, media state is restored, and recoverable meeting audio is finalized or retained |
| Signed release DMG | Signature, notarization, staple, Gatekeeper, bundle identity, stripped harness-free executable, and packaged engine/CLI/MCP runtime checks all pass |
| Software update window | Full release-note structure is readable; closing a manual changelog changes nothing; closing an automatic prompt defers only that version; one Install click downloads, verifies, replaces a disposable app copy, and relaunches that copy; a local-feed E2E leaves the real Skip/Later/check preferences unchanged |

## Release-candidate acceptance run (25 minutes)

Every release candidate runs this matrix once, in order, on the Mac that
ships. It is a fixed script, not a change-triggered gate: the table above is
run when the affected area changes, this one is run every time because the
audio, meeting and insertion paths cannot be checked in CI. Record it in the
release PR and copy the one-line result into `docs/releases/vX.Y.Z.md`.

Record: version, macOS build, Mac model, headset model, date, and pass/fail
per phase. A failure is a release blocker; a step that could not be run says
so explicitly rather than passing by omission.

### A. Cues (3 min)

| Do | Pass looks like |
|---|---|
| Hold the dictation key, speak, release | A short tick at the instant of release; nothing plays twice |
| Hold, stay silent, release | The low two-note "nothing heard" cue and the "Didn't hear any speech" HUD; no error tone |
| Unplug the mic, hold, release | "Mic is silent" copy with the same two-note cue, not the error tone |
| Settings › Sound: preview each cue, then each sound set | Every cue plays in Classic, Soft and Chime; previews never open the mic |

### B. Microphones (8 min)

| Do | Pass looks like |
|---|---|
| Built-in mic: three dictations in three apps | Text lands in each; HUD shows the built-in device |
| Connect AirPods, wait for the route chime, dictate immediately | First take uses the AirPods mic; no silent take, no wrong-device take |
| Dictate, then switch the system input to the built-in mic mid-take | The take finishes without a stuck HUD; audio after the switch is either captured or visibly reported, never silently missing |
| USB interface: select it, dictate, unplug mid-take | An ordinary dictation continues on the next microphone on the ladder and the HUD stays on the recorder (`microphone disconnected mid-take; continuing on` in the app log). With no other microphone, the words spoken before the unplug are transcribed and inserted, then the HUD says "Microphone disconnected. Kept what you said"; if those words are a spoken command ("scratch that"), nothing is pressed and the HUD says "Microphone disconnected. Command skipped". Voice Edit, Action, auto-send and external takes are cancelled even when another microphone is connected |
| Meeting on a USB or Bluetooth microphone: unplug it mid-meeting | The meeting reports the microphone failure and is not moved to another microphone (no `continuing on` line in the app log); the recording made so far opens and plays |
| Close the lid with an external monitor and dictate | If a second microphone is connected, Velora switches to it after ~1 s of digital silence and says so in the HUD (`dead-input rescue` in the app log); with no alternative it keeps the take and reports "Mic is silent" instead of inserting nothing |
| Mute the microphone in System Settings, dictate | "Mic is silent" rather than an empty insert |

### C. Playback (4 min)

| Do | Pass looks like |
|---|---|
| AirPods on, Music playing, dictate | Playback lowers or pauses per the setting; it resumes only if Velora paused it. The first take after connecting waits for the headset's two-way route and never records the built-in mic |
| Spotify: same, plus a manual volume change during dictation | Resume respects the user's change |
| Chrome playing a video: dictate | The video is not toggled; dictation still works |
| Already-paused player: dictate | Nothing starts playing |

### D. Meetings (6 min)

| Do | Pass looks like |
|---|---|
| Zoom: start a call, accept the recording prompt, speak, end the call | Suggestion appears once; both tracks are written; the transcript separates Me and Them; end is detected after the call ends |
| Google Meet in a browser tab: same | Detected as a browser call, not as a native app; the tab's mic attribution survives a tab switch |
| Teams: start and stop without speaking | No empty meeting is created, or an empty one is clearly marked |
| Mute and unmute during a meeting | Mute does not end the recording; a device switch does not either |
| Deny the system-audio permission | Mic-only capture continues, and the UI says computer audio is missing |

### E. Resilience and insertion (4 min)

| Do | Pass looks like |
|---|---|
| Quit and relaunch the engine (`pkill -f velora-engine`) mid-take | The take is preserved or clearly failed; the next take works; no stuck HUD |
| Quit Velora mid-take | Capture stops, media is restored, and the take is recoverable or absent — never half-inserted |
| Insert into five app classes: TextEdit (NSTextView), Terminal (non-AX), Chrome textarea, Slack (Electron), VS Code (Electron) | Text lands once in each; where insertion cannot be confirmed the result is on the clipboard and the HUD says so |
| Insert with `paste and restore` while the clipboard holds an image | Text lands once; the image is restored afterwards |

## Stop-to-delivery timing

After a real dictation, run `rg 'stop-path' ~/.velora/velora-app.log`.
Join entries by `session`: `requested`, `capture-drained`, `stop-enqueued`,
`stop-written`, `final-received`, then `clipboard-staged` or `inserted`.
`elapsed_ms` starts at the stop request; `send_ms` includes the socket queue
and write. All entries use monotonic `uptime_ms`. A clipboard receipt does
not prove insertion. Existing engine/history timing excludes capture and
delivery, so keep it separate from these client measurements.

## Local history performance baseline

Run the history benchmark locally from `engine/` with every input and output
path explicit:

```bash
.venv/bin/python scripts/benchmark_history_performance.py \
  --db "$HOME/.velora/history.sqlite3" \
  --audio-root "$HOME/.velora/audio" \
  --json /tmp/velora-history-performance.json
```

The tool opens SQLite with URI `mode=ro` plus `query_only`, never migrates or
updates history, and writes the JSON output owner-only (`0600`). It does not
load `raw` or `final` transcript bodies into Python. SQLite returns character
counts, a trimmed-nonempty flag, timing fields, and the numeric quality state.
The report contains aggregate counts, p50/p95 timing and length metadata,
quality-observation coverage, zero-edit rate, duration buckets, and a derived
recovery-wait residual. That residual is
`max(0, finalization_ms - stt_ms - cleanup_wall_ms)` and is an upper bound
because it can include small orchestration costs. Legacy rows report missing
metric counts rather than being treated as zero.

For a private replay manifest stratified by the 10/25/60-second duration
buckets and mode, add:

```bash
  --select-corpus /tmp/velora-history-corpus.json
```

The deterministic manifest contains only local audio references, mode names,
and durations—never transcript text. It still points at private archived audio,
so keep it under `/tmp`, do not upload it, and do not commit it or the report.

## Installed real-audio replay baseline

With Velora running, the engine ready, local agent access enabled, and no active
dictation, replay that private manifest through the installed app rather than a
checkout build:

```bash
.venv/bin/python scripts/benchmark_installed_replay.py \
  --manifest /tmp/velora-history-corpus.json \
  --audio-root "$HOME/.velora/audio" \
  --json /tmp/velora-installed-replay.json \
  --repeats 3 \
  --timeout 420
```

The runner accepts only Task 1 schema-version-1 manifests. Audio references
must be relative, must resolve to regular files beneath the explicit
`--audio-root` (including after symlink resolution), and are never copied into
output or error messages. Each replay invokes exactly the installed
`/Applications/Velora.app/Contents/Resources/bin/velora transcribe FILE --mode
NAME --json` command. Transcript text exists only in process memory long enough
to compute its UTF-8 SHA-256 and character count. The owner-only (`0600`),
atomically replaced report stores case ID, manifest duration/mode, repeat
number, wall/available engine metrics, character count, and the hash—not text or
an audio path. A timeout, CLI error, invalid response, or incomplete model proof
fails closed without writing a partial report.

Before replay, the tool reads `~/.velora/config.json` without modifying it and
uses installed `velora status --json` to prove the app/engine is ready, local
access is enabled, and file transcription is available. It refuses any model
pair except `mlx-community/whisper-large-v3-turbo` plus
`mlx-community/Qwen3.5-4B-MLX-8bit` with cleanup enabled. It deliberately does
not open a second raw engine-socket client: that socket is app-owned and its
single-client lifecycle is not a safe installed-runtime readiness surface.

Metric naming is intentionally conservative. The current file-transcription
server starts CLI `stt_ms` before decoding and stops it only after explicit-mode
cleanup, while the current CLI omits `cleanup_ms`. The report therefore calls
that value `engine_total_inference_ms`, never STT-only time, and marks cleanup
generation unavailable rather than inventing a zero.

The first authorized 15-case × 3-repeat baseline was visibly run-order noisy:
only 8 of 15 cases had one repeat-stable output hash. The aggregate report is a
useful diagnostic baseline, not clean comparative evidence; investigate hash
changes and use a smaller controlled idle replay before accepting an
optimization. Keep all manifests and reports in `/tmp` and out of git.

## Stream Typing against a real app (`--stream-e2e`)

Stream Typing's correctness is mostly a property of the *target app*, not of
Velora: whether an Accessibility write is readable back on the next line, and
how quickly, differs per app. Native AppKit answers synchronously; Chromium and
every Electron app answer from another process, later. A suite that only ever
tested TextEdit passed for a year while Stream Typing was broken in Chrome,
Slack, VS Code, and every Electron chat app.

```bash
swift build -c release
./.build/release/Velora --stream-e2e TextEdit      # native AppKit
./.build/release/Velora --stream-e2e front         # focus a field, 3s countdown
./.build/release/Velora --stream-e2e front --dry-run   # describe only, type nothing
./.build/release/Velora --stream-e2e front --revert    # type, then restore the field
```

It feeds a scripted partial sequence through the real `StreamTypingSession` and
prints, after every revision, what the target reported back — the selected
range, the readable field value, and which ownership condition failed. `PASS`
means the whole polished final landed.

Run it against at least one **native** and one **Chromium/Electron** target
before shipping a change to `StreamTypingSession`, `TextInserter`, or the
`ScreenContext` stream helpers. Use `--dry-run` or `--revert` against any app
holding the user's own work; `--revert` leaves the field exactly as found.

The headless `VELORA_STREAM_TYPING_E2E=1 ./.build/release/Velora --selftest`
gate covers the same path against TextEdit and runs in the normal suite.

## Coverage rules

- Every production bug gets a regression at the lowest layer that reproduces
  the failure. Use a real-device gate as well when macOS or iOS owns the failing
  behavior.
- New engine branches must keep `make test-coverage` above the checked-in gate.
- New deterministic Swift behavior belongs in the Mac self-test or iPhone
  XCTest target. Do not leave pure policy hidden inside an untestable UI type.
- Audio, Accessibility, App Intents, and permission dialogs require hardware or
  simulator evidence. Their line coverage is not a substitute for the scenario
  matrix above.
- A timed-out, skipped, or unavailable gate is not a pass. Record it explicitly
  in the pull request or release notes.
