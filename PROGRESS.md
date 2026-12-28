# Smaller model study — 2026-11-18

- Decision: retain production Qwen3.5-4B-MLX-8bit. Five candidate cycles all
  regressed quality; baseline 26/27, best candidate general 2B8 19/27.
- Evidence: docs/research/2026-11-18-model-replacement/README.md contains the
  comparison, exact commands, raw logs and all 27 side-by-side public cases.
- Verified: 2,438 native engine tests (3 skips), 4,293 Swift selftest checks,
  all macOS script gates; final adapter changes pass 71 focused remote checks.
- Scope: benchmark tools, a gated-source benchmark helper and research only.
  Production model/config/runtime unchanged. No owner history/audio read.
- User steering: installed Velora and all four descendants stopped on SIGTERM;
  app remains closed. New temporary 2B8 download removed; existing caches retained.
- Limits: candidates rejected before A-B-B-A/sustained-load qualification.
  Initial host-contaminated baseline and incomplete specialist adapters are
  retained as discarded diagnostics. No replacement or release is claimed.

# Progress

## Speed and audio reliability audit (2026-12-20)

- Scope: backlog items V-01, V-02, V-17, V-18, V-19 and V-20. All six had
  already landed (`463e671`, `dc91936`, `97bd933`, `9303cab`); this round
  audited them against the backlog and fixed what the audit found.
- Fixed: a microphone that disappeared mid-take cancelled the session and
  discarded the take. Capture now moves an ordinary dictation down the
  ladder; with no other device it is transcribed from what was captured, and
  a spoken command in that cut-off take is reported, not run. Voice Edit,
  Action, auto-send and external takes still cancel, and a meeting is never
  moved: its file keeps the first device's format.
- Fixed in review: a replacement that left during the swap to it recorded
  silence (the swap's end now re-reads the device list), and device
  notifications read the session reference while teardown released it.
- Fixed: a notice shown during a take hid the recorder HUD when it expired.
- Changed: the ladder's last step takes a wired microphone before Bluetooth.
- Verified: the old loss behaviour fails 4 new controller checks, and removing
  the review guards fails 5 more. Final tree: 23,885 Swift checks, 2,147
  engine tests, all script gates, `make test` 0.
- Unverified: real hardware. No headset, USB unplug or lid-closed take was
  exercised; the manual rows are in `docs/TESTING.md` section B.
- Removed (2026-12-27): the Silero VAD, whose model nothing ever downloaded.
  On 324 recorded takes it trimmed a median 0.6 s more than the level-based
  trim, took a median 112 ms at stop to do it, and dropped 6 takes whole.
- Open: `warm` wakes the cleanup worker only; speech models stay resident from
  startup. A mid-take stall with no device notification is not detected.

## Release 0.32.2 (2026-11-13)

- Published: patch release [0.32.2](https://github.com/sushilk1991/velora/releases/tag/v0.32.2)
  after release PR #50. Tag and build 472 use source `4b65c7b`.
- Fixed: the restart fixture waits for its delivered startup readiness.
  Pending startup events reproduced CI's failure in 3/3 trials; the fixed
  fixture passed 100 trials (800 checks).
- Fixed: cancelling a file job waiting for a replacement engine completes
  locally, releases its slot, and ignores late readiness. The regression
  failed both during the wait and before its queued notification arrived.
  Normal cancellation still waits for the engine acknowledgement; late
  failures from cancelled jobs cannot affect a new job. All 4,273 Swift
  checks passed locally. Final CI passed 4,289 Swift checks, 2,415 engine
  tests (3 skips), all script gates, and the distribution build.
- Verified: Developer ID signature, iCloud provisioning, notarization,
  stapling, Gatekeeper, stripped binary, CLI/MCP, and fresh bundled-engine
  bootstrap. Private symbols are archived outside the repository.
- Verified: GitHub's latest release serves the exact DMG, SHA-256
  `2ab86932256547a826df0417737dbb834d98d215f0c583589ac3513a94148a4a`.
  Homebrew tap commit `615d0d9` publishes the same version and checksum.
- Verified: `brew update` and `brew fetch --cask sushilk1991/tap/velora`
  passed. The downloaded DMG's size and SHA-256 match the signed local DMG.
- Unverified: live microphone/insertion and meeting UI.

## Small-code audit (2026-11-13)

- Scope: isolated lifecycle simplifications and repeated work; no model,
  installed-app, private-data, or release changes.
- Done: vocabulary mining gathers correction spellings and wrong sides in
  one pass; removed its duplicate correction-file reader.
- Done: live drafts derive abandonment from its typed reason, removing a
  second stored flag and its contradictory combinations.
- Done: download workers pace byte-only updates at 10 Hz; phase transitions
  and final verification remain immediate.
- Done: entering supervisor readiness resets crash backoff, whichever
  authoritative readiness message arrived first.
- Done: requested engine exits bypass crash backoff/degradation, preserving
  the file retry; stale process exits are fenced by process identity.
- Done: removed the unused one-case system-audio presentation enum and the
  assertion that only compared its constant with its sole case.
- Done: suggestion acceptance, dismissal, and call-end dismissal share the
  existing watch teardown, including scope and microphone-evidence reset.
- Verified: 80 miner tests pass before and after. A synthetic batch reads
  `learned.json` once instead of twice with identical terms/candidates.
  Baseline `make test`: 4,259 Swift checks, 2,414 engine tests (3 skips),
  plus site, plugin, signing, publishing, bootstrap, and update checks.
  Draft-state change: all 4,259 Swift checks pass, including existing
  provisional-write, ownership-loss, and cancellation checks.
  Download change: pacing regression failed before the fix; 157 download,
  recovery, and server-download tests pass. Synthetic 8 MiB/16-file A-B-B-A:
  132 -> 4 events, 160.6 ms -> 11.7/11.4 ms, identical SHA-256 and final bytes.
  These are local transfer-overhead measurements, not network throughput.
  Readiness regressions failed through both download/status messages before
  the fix; all 4,263 Swift checks passed for that change.
  A real owned dummy child's requested exit failed three file-retry checks
  before the fix. All 4,268 Swift checks passed, including retry, stale
  exit, and clean/SIGTERM/SIGKILL restart-policy cases.
  Dead-type removal compiles; no references remain.
  Full gate: 4,267 Swift checks, 2,415 engine tests (3 skips), all script
  checks pass. Distribution configuration builds with the harness excluded;
  its stripped executable passes the distribution validator.
- Review: no correctness findings. Strengthened the stale-exit fixture with
  a live replacement, removed redundant assertions, and refreshed comments.
  Weakening the identity guard fails exactly the stale-exit regression;
  the correct guard passes all 4,265 final Swift checks. The process fixture
  waits for both exit observation and replacement rather than callback order.
- Remaining verification: live microphone/insertion and meeting UI flows
  were not exercised. No further small changes selected for this audit.

## Updater and release notes (2026-11-03)

### Done

- Bare binaries no longer check for app updates. `make run` builds and runs
  the signed app, with its icon, current version, permissions, and updater.
- Packaging re-signs stripped bytes before the metadata probe executes them.
- AGENTS.md, CLAUDE.md, and release guidance require short, user-facing
  changelogs. Rewrote the 0.30.0 and 0.30.1 notes.

### Verified

- Both regressions failed before their fixes: bare-binary update eligibility
  and the invalid signature after stripping.
- `make test`: 3,899 Swift checks, 1,860 engine tests, and all script checks.
- The signed app passes selftest, including the real Install Update action.
  A disposable copy downloads, verifies, and stages the live 0.30.1 DMG.
- Homebrew upgraded `/Applications/Velora.app` to 0.30.1. The old bare
  process quit gracefully; the installed app is running with its engine ready.
- Native Settings reports "This is the latest version." Developer ID,
  Gatekeeper, local agent access, and restart readiness checks pass.

### Next

- Native update/relaunch awaits a newer release. The installed 0.30.1 app
  is current and running; this upgrade used Homebrew.

## Cleanup latency and model studies (2026-10-29/30)

### Done

- Latency study (#32): no speed lever passes; keep MLX, the shipped models
  and mlx 0.31.2. Report: `docs/research/2026-10-29-cleanup-latency-roofline.md`.
  Opt-in tracing: `VELORA_TRACE_CLEANUP=1` logs numeric engine spans; the
  app emits `StopToFinal` signposts (subsystem `com.velora`, category
  `Latency`). Neither logs transcript text.
- Model study: keep Qwen3.5-4B-MLX-8bit for cleanup and Action Mode, and
  Qwen3.5-2B-MLX-4bit for the Compact tier. 14 existing alternatives and a
  public-only LoRA fail the frozen bar on owner gold and EdAcc accents.
  Report: `docs/research/2026-10-29-cleanup-model-decision.md`.

### Verified

- Both studies pass `make test` and CI on their PRs. #32 passed on its
  third CI run; the first two each timed out in a different test
  (`test_long_dictation.py::test_cancel_wedge_deletes`,
  `test_server_downloads.py::test_cleanup_source_removed[recovery]`).
  Both pass locally; treat them as CI timing flakes to fix.
- No owner transcript text is in either report or its data files.

### Next

- A list-bypass content guard (fall back to the gate text when cleanup
  drops an aligned content word) passed offline: 4B harms 91→83/303 on
  owner takes and 164→86/593 on EdAcc, term fixes unchanged. The owner
  deferred building it on 2026-10-30. Do not build it unprompted. Before
  any dogfood it needs native latency/RAM checks.
- Correction capture observes 1.2% of takes. Fix its coverage before using
  edit rate as a dogfood metric.
- Unverified: native mic-to-insertion latency under low load, 8 GB Mac
  tiers, broad accent coverage (Common Voice access is gated).
