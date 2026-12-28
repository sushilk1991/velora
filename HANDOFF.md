# Handoff: feat/velora-oss-polish

Based on v0.48.0 (`39479b8`). Not pushed. No version bump, no paid features.

## What changed

| Area | Before | After |
|---|---|---|
| `velora --version` through a link on PATH | hung (killed at 4 s) | 13–18 ms; 60–80 ms with the Mac busy |
| `velora status` through the same link | hung | 25 ms |
| Cleanups that lose a spoken "not" | 10 of 1,152 public test dictations got past the guard; 7 of them wrote the value you ruled out | none of those 10 get past |
| Good cleanups the guard wrongly rejects | – | 7 of 8,676 (0.08%) |
| Neural voice detector | 301 lines that never ran for anyone | removed |

**CLI.** Settings › Advanced › Install links `velora` onto PATH. macOS reports the
link's path, not the bundle's, so the binary didn't recognise itself as the
command and started the menubar app. It now follows the link. The first run of a
newly built binary takes 0.6–0.8 s while macOS verifies it. `bump-version.sh` now
also updates `Resources/Info.plist`, which was stuck at 0.23.1.

**Dropped "not".** LFM3 turned "open until six not five" into "open until five".
`check_divergence` now rejects a cleanup that loses a spoken negation, and Velora
falls back to your words with the fillers removed. It costs about 70 µs. The
model still makes the mistake; retraining is the real fix.

**Voice detector.** Nothing ever downloaded the Silero model. On 324 recorded
takes it cut a median 0.6 s more audio, added a median 112 ms after key-up, and
dropped 6 takes whole. The level-based trim that everyone already uses stays.

**What a cloud cleanup model receives.** Cleanup runs on the Mac by default. If
you pick a cloud model, Settings said it gets "your dictated text". It also gets
the app name, up to 24 short names from the screen, dictionary terms, and your
selection or clipboard if a mode uses them. Settings, the site and the README now
say so, though only the privacy page mentions the selection and clipboard case.
What is sent has not changed.

**Site and README.** Corrected claims the source contradicts: Whisper as the
default, music pausing, "no cloud round-trip, ever", no shell access, FLAC
archives. New page: `site/features/cli.html`. The competitor table still says
September 2026 because the competitors were not rechecked.

## Left out on purpose

- **V-08, number prepass.** 0.38 removed these rules in favour of the model.
- **V-05, stop-to-final p50/p95.** Already exists: `engine/scripts/latency_gate.py`
  and the Stats pane.
- **`server.py` and `DictationController.swift`.** Not profiled or changed, so
  there is no dictation latency gain to claim from this branch.

## Decide

Should cloud cleanup stop receiving on-screen names? Dropping them is more
private and will misspell more names. This branch only discloses it.

## Next

1. Review and merge, then cut a release. The CLI fix reaches people only then.
2. After that release, add
   `binary "#{appdir}/Velora.app/Contents/Resources/bin/velora"` to the Homebrew
   cask, so `velora` works right after install. Adding it sooner ships the hang.
3. Feed the "X, not Y" cases in `engine/tests/test_divergence.py` into the next
   LFM3 training round. One test output also invented a "Hi Priya," greeting.

## Checks

- `swift build`: exit 0. `--selftest`: OK, 7,375 checks.
- Engine tests, split into parallel parts: 1,707 passed, 39 skipped.
- Site, Sublime plugin, App Intents, signing, publish, bootstrap and update
  lifecycle checks: exit 0.
- An earlier run failed 2 tests in `test_native_runtime.py`. `native_runtime.py`
  gives `ps` 0.5 s to answer, and the Mac's load average was over 100. The file
  passed three times alone and again in the final run. This branch doesn't touch
  it, but the same limit applies in the shipped app.
- Codex review: one finding, the cloud disclosure above. Fixed.
- Not checked: the release app bundle, or a live dictation through the new build.

Screenshots, before and after: `~/Code/scratch/overnight-2026-12-27/shots/velora/`.
