# Velora

<div align="center">

**Private voice typing for Mac — free, open source, and fully on-device.**

[![GitHub stars](https://img.shields.io/github/stars/sushilk1991/velora)](https://github.com/sushilk1991/velora/stargazers)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![macOS](https://img.shields.io/badge/macOS-14+-brightgreen)]()
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-only-lightgrey)]()
[![Offline](https://img.shields.io/badge/100%25-offline-informational)]()
[![Platform](https://img.shields.io/badge/Mac-app-brightgreen)]()

</div>

Hold a key, speak, and release. Velora turns your speech into polished text in
the app you are already using — then can carry out spoken commands for you.

**The pitch:** a **free, MIT, on-device** alternative to paid dictation tools
like Superwhisper and Wispr Flow. No subscription, no account, no cloud. Your
audio and transcripts never leave your Mac.

Speech recognition and writing cleanup run on your Mac. Your audio,
transcripts, and history are not sent to a transcription service.

> ⭐ **Like Velora?** Star the repo — it tells me this matters and helps others
> find a private, offline dictation option. Thanks!

## Why Velora

| | Velora | Superwhisper / Wispr Flow |
|---|---|---|
| **Price** | Free (MIT) | Paid subscription |
| **On-device** | ✅ fully offline | Mostly cloud or hybrid |
| **Agentic actions** | ✅ "message Priya on Slack I'm late" | ❌ dictation only |
| **Account / telemetry** | None | Often required |
| **Audio leaves Mac** | Never | Sometimes |

Most dictation apps just type what you say. Velora can also **do things**: select
text and describe a change, or hold ⌃⇧A and ask Velora to open an app and carry
out a task. It works a few steps at a time, reads what's actually on screen, and
adjusts — then stops rather than guess when the window it expects isn't there.

## What Velora does

- **Dictates anywhere.** Use the default Right Option shortcut in messages,
  email, notes, documents, and other text fields.
- **Keeps your meaning.** Velora removes filler, adds punctuation, follows
  spoken line breaks, and preserves the original transcript in History.
- **Lets you choose delivery.** Paste and keep the result, restore your previous
  clipboard after a successful paste, or copy only. Blocked insertion keeps the
  result available to paste yourself.
- **Adapts to your work.** Formatting changes with the app, and a Personal
  Dictionary teaches Velora names and terms you use often.
- **Edits selected text.** Select text, describe the change, and undo normally
  if the result is not right. Common editing presets are in the menubar.
- **Makes corrections reusable.** Fix a History result, compare it with As Heard,
  remember a spelling explicitly, or reformat stored text after audio expires.
  Modes includes examples, a playground, and recipe import/export.
- **Carries out spoken actions.** Hold ⌃⇧A and say what you want done — "search
  YouTube for the match highlights", "message Priya on Slack that I'm running
  late" — and Velora opens the app and does it, looking again and adjusting when
  a step misses. Before it sends, deletes or buys anything it shows you exactly
  what, and waits for Return. Say "draft" and it stops with the message written
  but unsent. Planning happens on your Mac unless you pick Ollama, Claude, Codex
  or Pi in Settings.
- **Remembers meetings—with permission.** After you confirm, Velora records
  microphone and computer audio, then creates a local transcript and notes.
  Import an existing recording, seek from transcript/search results, check off
  actions, and export Markdown, text, or coarse timed SRT/VTT transcripts.
  Notes can include chapters with playback links. Ask about one meeting to find
  exact supporting excerpts, and keep personal notes through regeneration.
  It captures audio only, never the screen.

Settings also offers optional provisional dictation words, keyboard-language
routes to installed speech models, and writing-model idle memory choices.
The writing-model choice applies to dictation cleanup, editing, recipes,
meeting notes, and action planning. LFM3 Fast (1.1 GB) is the default on every
Mac. A failed request keeps your original text or reports an error instead of
switching models. Speech recognition has its own separate model choice.
Dictionary can expand explicitly saved phrases into literal snippets.
Modes also supports website assignments and optional ordered steps for cleanup
without a writing model. Invalid edits retain the last valid configuration.

General settings offers English and Spanish interface choices, with
English fallback for untranslated text, plus Classic, Soft and Chime sounds.
Advanced includes separate transcript/audio retention controls with a cleanup
preview. Transcript text stays forever by default.

The local CLI, MCP tools, and Mac Shortcuts actions use the running app's
permission checks. Enable local integrations in Advanced, then choose separate
grants for history, meetings, vocabulary, formatting, files, actions, and delivery.
Microphone requests still need visible approval each time.

While you dictate, Velora muffles whatever is playing and fades it back when you
stop. Settings also offers Lower, Pause, Mute, and Keep Playing. Muffling needs
macOS 14.2; without it, Velora lowers the volume.

## Use it from the terminal

Turn on "Allow local CLI and agents" in Settings > Advanced and install the
command-line tool there.

```sh
velora transcribe interview.m4a
velora search "pricing page" --limit 5
velora meetings export ID --format srt
velora mcp                              # MCP server for coding agents
```

`velora --help` lists the rest. Reading meetings, changing the dictionary, and
running actions are separate permissions that start switched off.

## The iPhone app is alpha — do not rely on it

The Mac app is the Velora product. This repository also contains an
[iPhone companion](ios/README.md) that uses on-device speech recognition and
copies the result to the clipboard.

> **The iPhone app is alpha and is not stable at all.** Expect crashes, broken
> or half-finished behaviour, and changes that break without warning between
> commits. It is not on the App Store, there is no TestFlight build, and it
> receives far less testing than the Mac app. Build it only if you are
> comfortable running unfinished software from source, and do not depend on it
> for anything that matters.

## Install on Mac

Velora requires an Apple Silicon Mac running macOS 14 or later.

With Homebrew:

```sh
brew install --cask sushilk1991/tap/velora
```

Or download the signed Mac app from
[GitHub Releases](https://github.com/sushilk1991/velora/releases/latest).

On first launch, Velora asks for microphone, input-monitoring, and accessibility
permissions, then downloads the files needed for on-device transcription. The
first setup can take several minutes and requires an internet connection.
Dictation works locally after setup.

## Build from source

You need the macOS Command Line Tools and
[uv](https://docs.astral.sh/uv/). Xcode is not required for the Mac app.

```sh
git clone https://github.com/sushilk1991/velora.git
cd velora
make app
open build/Velora.app
```

Run the app bundle rather than the bare executable. macOS attaches microphone,
input-monitoring, and accessibility permissions to the app identity.

Mac Shortcuts metadata is checked in so normal builds still need only Command
Line Tools. Changing `Sources/Velora/Shortcuts/VeloraIntents.swift` requires a
current Swift build and Apple's Xcode metadata extractor to regenerate the
catalog with `scripts/app-intents-metadata.py --refresh --const-values` followed
by the build's `VeloraIntents.swiftconstvalues` path. Packaging checks the source
and catalog hashes before copying the four actions into the app.

## Privacy

- Dictation, cleanup, meeting processing, and history stay on the device.
- You can choose Ollama, Claude, Codex, or another tool for cleanup or Action
  Mode planning. If that model runs in the cloud, it gets your dictated text
  with the app name, on-screen names, and dictionary terms, or your command and
  the text on screen. Audio is never sent.
- Velora has no account, telemetry, advertising, or cloud transcription.
- Meeting recording always requires confirmation and shows a persistent
  recording indicator.
- Spelling hints come from text already on screen: Accessibility text near
  the cursor, then the active window, then local Apple Vision text recognition
  if you grant optional Screen Recording. The reads happen by default and have
  no in-app off switch; revoking Accessibility stops the screen-text reads,
  while revoking Screen Recording drops only the text recognition.
  Screenshots and hints are never saved.
- Model downloads and app updates use the internet. Update checks can be
  disabled.
- Personal Dictionary sync uses your iCloud Drive whenever it is signed in;
  it syncs confirmed terms, not audio or transcripts, and has no Velora
  server.
- Local automation is off by default and does not open a network port.

## Development and tests

```sh
make test             # Mac, engine, site, and release-script checks
make test-coverage    # Python branch coverage gate
make perf-test        # 100,000-row local-history performance check
make test-live-audio  # real mic and computer-audio checks; needs permissions
make test-ios         # iPhone unit tests; needs Xcode and a simulator
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup, architecture
notes, and the manual checks required for permission-gated macOS behavior.

Velora is actively developed and pre-1.0. Bug reports and focused pull requests
are welcome.

## License

[MIT](LICENSE)
