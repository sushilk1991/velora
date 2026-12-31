# velora-core

A Rust daemon that speaks the app's `engine.sock` protocol. Phase 1 of the
native engine: it is not wired into the app, which still launches the Python
engine.

```
cargo test
cargo run --release -- --socket /tmp/velora.sock \
  --stt-command '<reads a take, prints its text>' \
  --cleanup-worker <velora-cleanup-native> --cleanup-model <model.gguf> --cleanup-sha256 <sha256>
```

`src/lib.rs` maps the modules, `src/main.rs` lists the flags, and
`docs/ARCHITECTURE.md` has the wire protocol.

## Not here yet

- **Speech model.** `SttBackend` is the seam and `CommandStt` the only backend.
  Without `--stt-command` the daemon never reports `ready`.
- **Microphone, voice activity detection, model downloads, history.**
- **Audio archive and recovery.** An interrupted take keeps no audio.
- **User settings.** `config.json`, modes, the dictionary and app context are
  not read.
- **Edit, action, meeting, reprocess and file jobs.** Each is refused with a
  failure event carrying its own id.
- **Cleanup warm-up.** The first cleanup after launch is the slowest.
