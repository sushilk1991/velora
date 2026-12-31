//! Velora's native engine daemon. See `README.md` for what Phase 1 covers.
//!
//! ```text
//! app ⇄ engine.sock ⇄ server ──intents──▶ dictation (pure) ──outputs──▶ server
//!                        │                                                │
//!                        ├─▶ stt runner ──▶ SttBackend                    │
//!                        └─▶ cleanup supervisor ──▶ velora-cleanup-native ┘
//! ```

pub mod cleanup;
pub mod dictation;
pub mod prompt;
pub mod protocol;
pub mod server;
pub mod stream;
pub mod stt;
