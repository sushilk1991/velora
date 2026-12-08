# Velora — Cross-Platform & Native Core Roadmap

Status: Phase 0 in progress (macOS). **Phases 2–3 (Linux, Windows) are deferred until explicitly kicked off.** Nothing below commits the macOS app to a schedule beyond Phase 0.

Source: Track 7 audit, 2026-12-08 (Apple M5 Max, Metal). Measurements are marked *measured*; derived numbers are marked *estimate*.

## Goal

Run all inference through portable native code (ggml) and shrink the engine from a ~1.2 GB Python/uv/MLX venv to a small native daemon. Then reuse that daemon as the shared core for Linux and Windows clients. The wire contract stays the existing `engine.sock` JSON protocol (`docs/ARCHITECTURE.md`), so the Swift app does not change when the engine underneath does.

## Target architecture

```
┌──────────── platform UI client ────────────┐
│ macOS: Velora.app (Swift)                   │
│ Linux: GTK4 + layer-shell HUD, Tauri/Slint  │
│ Windows: WinUI 3 / Tauri / Slint            │
└──────────────────┬──────────────────────────┘
                   │ engine.sock JSON protocol (Unix socket / named pipe)
┌──────────────────┴──────── velora-core (Rust) ─────────────────────────┐
│ audio capture (cpal) · VAD · session state · dictation state machine    │
│ model download + SHA verification · history (SQLite) · IPC (interprocess)│
└──────────┬─────────────────────────────────────────────┬────────────────┘
           │ supervised child process                    │ supervised child process
┌──────────┴─────────────────────────┐   ┌───────────────┴────────────────────────┐
│ STT worker: transcribe.cpp 0.6.0   │   │ LLM worker: velora-cleanup-native      │
│ Cohere Transcribe 2 / Nano,        │   │ (llama.cpp) — LFM3-v4 cleanup + actions│
│ Qwen3-ASR, Parakeet, Whisper, VAD  │   │                                        │
└────────────────────────────────────┘   └────────────────────────────────────────┘
```

### Decisions

- **Harness: thin Rust over the ggml C APIs.** Rust has the cross-platform glue: `cpal`, `interprocess`, `evdev`, `wayland-client`, `windows-rs`, `arboard`. Handy (Rust/Tauri) and voxtype (Rust) already ship this stack in production. The kernels are ggml either way.
- **Rejected: Zig.** No maintained bindings, pre-1.0 language churn, no ecosystem advantage.
- **Rejected: pure-Rust inference (Candle, ort).** Neither has Qwen3-ASR, Cohere v2 or LFM3 implementations. ONNX would add a second runtime for no model we need.
- **Keep `native/cleanup/worker.cpp` as-is.** It is tested (64-fixture parity plus protocol suite). The core supervises it as a child process.
- **Two worker processes, not one binary.** transcribe.cpp pins `ggml@2ca3266` plus 6 patches (`threadpool-oversubscription`, `backend-reg-filter`, `metal-mapped-buffer-null`, `vulkan-keep-physical-devices`, …). llama.cpp `4b77dee` vendors its own ggml. Linking both statically into one process gives duplicate `ggml_*` symbols and two Metal/Vulkan device contexts. Separate processes cost ~5 MB of duplicated ggml. Revisit building llama.cpp against transcribe.cpp's patched ggml (`LLAMA_USE_SYSTEM_GGML`) only if size matters more than pin-sync work on every LFM upgrade.

### Binary sizes

| Component | Size | Basis |
| --- | ---: | --- |
| `velora-cleanup-native` (Metal) | 14.5 MB (12.6 MB stripped, 4.0 MB gzip; 5.3 MB is the embedded metallib) | measured |
| transcribe.cpp 0.6.0 native libs, macOS arm64 | 9.4 MB (2.8 MB wheel) | measured |
| transcribe.cpp 0.6.0, Linux x86_64 | 67.2 MB total: Vulkan backend 43.7 MB, one CPU variant 0.9–1.8 MB (14 variants, loaded at runtime), libtranscribe 3.1 MB | measured |
| transcribe.cpp 0.6.0, Windows x64 | 56.8 MB total: Vulkan 43.4 MB, transcribe.dll 2.6 MB | measured |
| Today's install | 215 MB `.app` plus ~1.2 GB venv (torch 418 MB, mlx 261 MB) | measured |
| Native core + workers, macOS Metal | ~15–20 MB | estimate |
| Native core + workers, CPU-only (Linux/Windows) | ~5–8 MB | estimate |
| Vulkan backend | +44 MB | measured component |
| CUDA backend | likely 100 MB+; ship as an optional download (ggml dynamic backend loading) | not measured |

The idea that the cleanup worker is "~3 MB" is wrong; it measures 14.5 MB, as the table shows. A 5–20 MB native install is realistic for Metal or CPU-only builds, but not once Vulkan or CUDA are bundled.

### Model formats

All target models already have GGUF builds. Cohere Transcribe 2 and Nano are at `handy-computer/cohere-transcribe-2.0{,-nano}-gguf`, and Qwen3-ASR 0.6B/1.7B at `handy-computer/Qwen3-ASR-*-gguf`; both need transcribe.cpp ≥ 0.6. Parakeet, Whisper, Silero VAD and Sortformer also run on transcribe.cpp. LFM3 already ships as a GGUF and runs on llama.cpp.

## STT model policy

Measured on the owner set (47 English clips, 1,231 words):

| Model | Runtime | WER | p50 |
| --- | --- | ---: | ---: |
| Cohere Nano Q4_K_M, clean | transcribe.cpp, Metal | 2.60% | 45 ms cold / 36 ms warm |
| Cohere Nano 4-bit, clean | MLX | 2.52% | 32 ms |
| Qwen3-ASR 1.7B 4-bit | MLX | 4.06% | 151 ms |
| Qwen3-ASR 1.7B 5-bit | MLX | 3.17% | 159 ms |
| Cohere Nano Q8_0, clean, CPU only | transcribe.cpp | 2.60% | 167 ms |

- **English scope → Cohere Nano, `clean` style.** Nano beats Qwen 4-bit by 0.6–2.55 pp (paired bootstrap, 95% CI). It ties Qwen 5-bit, at a quarter of the latency.
- **Multilingual scope → Qwen3-ASR.** Cohere covers 14 languages (en es fr de it pt el nl pl zh ja ko vi ar) and has **no Hindi/Hinglish**: Devanagari speech came out as romanized gibberish or Arabic script. It also has **no hotwords or context prompt**, and **no native streaming**.
- **Verbatim style is not used for dictation.** Its 10% WER is entirely the uh/um fillers our references omit. With fillers stripped it matches `clean`.
- **The 2B model is not used for dictation.** It is no more accurate on English (3.33%), 2.3× slower, and needs 2.6–4.2 GB.

## Phases

### Phase 0 — Cohere Nano on macOS (this release)

- Upgrade `transcribe-cpp` 0.1.3 → 0.6.0. The existing Whisper GGUF adapter is unchanged.
- Register `handy-computer/cohere-transcribe-2.0-nano-gguf:Q4_K_M`, pinned by revision and SHA-256, on backend `transcribe-cpp-cohere`.
- `TranscribeCppCohereBackend` behavior:
  - `clean` style, Cohere's 14 language hints, auto-LID otherwise.
  - Shared audio-level speech trim (no decode of room tone or the stop-key click).
  - 0.25 s preview cadence, no Whisper prompt-echo heuristics, no hotwords.
- The English scope recommends Nano on every Mac; the multilingual scope keeps Qwen3-ASR.
- Remaining before calling it done:
  - A wider English set.
  - Spanish clips.
  - Latin-script Hinglish clips.
  - An A/B on clean-mode dropping discourse words ("you know", "like").

### Phase 1 — `velora-core` Rust daemon (macOS first)

- A Rust binary that owns:
  - mic capture (`cpal`)
  - VAD (Silero via transcribe.cpp)
  - STT sessions (transcribe.cpp worker)
  - cleanup and actions (supervises `worker.cpp`)
  - model download and SHA verification
  - history (SQLite)
- It speaks the existing `engine.sock` protocol. `interprocess` provides a Unix socket on macOS and Linux and a named pipe on Windows.
- Move the dictation state machine (`DictationController`, 5,126 LOC today) and `StreamTypingSession`'s diff logic out of Swift and into the core, behind an "intents in, events out" contract. This is the biggest porting liability. Without it, that logic gets written three times.
- Retire the Python venv and the bundled `uv` once parity holds. Python remains a dev/eval harness only.
- Exit criteria:
  - Owner-bench WER matches MLX within noise.
  - Cold start under 1 s.
  - p50 within 10% of MLX.
  - `make test` green.

### Phase 2 — Linux / Omarchy (Arch + Hyprland/Wayland) — deferred

| Layer | Approach |
| --- | --- |
| Mic | PipeWire (`pipewire-rs`) or `cpal` |
| Meetings | PipeWire sink monitor port, or a per-app stream node. No permission prompt on Hyprland. |
| Hold-to-talk | Hyprland `bind` + `bindr` (key release) → `velora record start/stop`, as Omarchy's voxtype does. Fallbacks: `xdg-desktop-portal` GlobalShortcuts, then `evdev` (needs the `input` group). KDE has no key-release binds, so use toggle mode there. |
| Insertion | `wtype` (virtual-keyboard-v1; wlroots/Hyprland, not GNOME) → `dotool`/`ydotool` → `wl-copy` + Shift+Insert. Wayland has no read-back of the inserted text. |
| Context | `hyprctl -j activewindow` first. AT-SPI2 and `grim` + on-device OCR are best-effort. |
| Action mode | Ship without it, or reduced: Wayland has no reliable cross-app element actions. |
| UI | GTK4 + `gtk4-layer-shell` HUD that never steals focus; Tauri or Slint settings. |
| Packaging | AUR `-bin`: CPU-only core (~10 MB), with optional Vulkan/CUDA backend modules. |

Omarchy already ships voxtype, which does basic hold-to-talk dictation, and Handy runs transcribe.cpp 0.6.0 cross-platform. Velora's differentiators on Linux are LLM cleanup modes, meetings and context, not basic dictation.

### Phase 3 — Windows — deferred

| Layer | Approach |
| --- | --- |
| Mic / meetings | WASAPI shared mode. Per-process loopback (`AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK`, Win10 2004+) is the closest analogue to macOS process taps. |
| Hotkey | `SetWindowsHookEx(WH_KEYBOARD_LL)` for hold and bare modifiers; `RegisterHotKey` only for combos |
| Insertion | `SendInput` with `KEYEVENTF_UNICODE`; UI Automation `ValuePattern`/`TextPattern` for read-back |
| Context / actions | UI Automation, Windows.Graphics.Capture, `Windows.Media.Ocr` (closest to macOS parity) |
| UI | WinUI 3, Tauri or Slint; topmost no-activate HUD (`WS_EX_NOACTIVATE`) |
| Backends | CPU + Vulkan by default, CUDA as an optional download |
| Release | Code signing (EV / Azure Trusted Signing) and SmartScreen reputation are a real schedule item |

## Risks and unknowns

- **Small, single-speaker bench.** 1,231 English words from one speaker. Spanish, noisy or far-field audio, and live streaming with Nano are untested.
- **Size estimates.** The combined-daemon sizes are derived from measured parts; no combined binary has been built. CUDA size is unmeasured.
- **Memory comparisons.** GGUF weights are mmapped, so process footprint undercounts resident weights. Compare GGUF file size against MLX peak, not footprint against footprint.
- **Ecosystem age.** transcribe.cpp 0.6.0 and mlx-audio's `cohere_asr_v2` were released 2026-12-07. Keep exact pins and watch for fixes.
- **Unverified Linux details.** Hyprland GlobalShortcuts portal behavior and `bindr` with bare modifiers come from voxtype and Handy docs. Neither has been tested on a Linux box.
