//! The dictation state machine: intents in, outputs out.
//!
//! ```text
//!          start           stop            words          cleaned
//!   Idle ───────▶ Listening ─────▶ Finalizing ─────▶ Cleaning ─────▶ Inserting
//!                     │                 │  └─ no words, Raw mode ────────▲ │
//!                     │                 └─ decoder failed ──▶ Error        │ ack_final
//!                     └── cancel (from any phase) ──▶ Idle ◀───────────────┘
//! ```
//!
//! Pure and deterministic: no clock, thread or socket. The caller passes the
//! time and performs the outputs in order. Work that finishes after its take
//! was cancelled carries a dead `TakeId` and is ignored, so a race between
//! Escape and a result always resolves to Escape.

use crate::cleanup::Reply;
use crate::protocol::SAMPLE_RATE;
use serde_json::{Map, Value, json};
use std::time::Duration;

pub type Context = Map<String, Value>;

/// Identifies one recording. Session ids come from the app and may repeat;
/// these never do.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct TakeId(pub u64);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Idle,
    Listening,
    Finalizing,
    Cleaning,
    /// `final` is out and the app is inserting it.
    Inserting,
    /// The take failed. The next `start` clears it.
    Error,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Intent {
    Start { session: String, context: Context },
    Audio(Vec<f32>),
    /// Finish this take and keep recording into the next one.
    Split { session: String, next: String },
    Stop { session: String, mode: Option<String> },
    Cancel { session: String },
    /// The app is quitting: end the take without a final.
    Interrupt { session: String },
    AckFinal { session: String },
    Disconnected,
    Partial { take: TakeId, text: String },
    Transcribed { take: TakeId, result: Result<String, String> },
    /// `None` when cleanup did not run or its answer was refused.
    Cleaned { take: TakeId, result: Option<Reply> },
}

#[derive(Debug, Clone, PartialEq)]
pub enum Output {
    /// An event for the app, in wire form.
    Send(Value),
    BeginStt { take: TakeId, context: Context },
    FeedStt { take: TakeId, pcm: Vec<f32> },
    FinishStt { take: TakeId, timeout: Duration },
    Clean { take: TakeId, raw: String, mode: String },
    /// Drop whatever work this take still has.
    Abort { take: TakeId },
}

#[derive(Debug)]
struct Take {
    id: TakeId,
    session: String,
    context: Context,
    phase: Phase,
    samples: usize,
    partial: String,
    raw: String,
    stopped_at: Duration,
    transcribed_at: Duration,
    auto_stopped: bool,
}

impl Take {
    fn seconds(&self) -> f64 {
        self.samples as f64 / f64::from(SAMPLE_RATE)
    }

    /// A slow decoder gets four times real time, and never less than this.
    fn stt_timeout(&self) -> Duration {
        Duration::from_secs_f64((4.0 * self.seconds()).max(15.0))
    }

    fn mode(&self) -> &str {
        self.context.get("mode").and_then(Value::as_str).unwrap_or("Default")
    }

    /// The app asks for live words per take; others stay quiet.
    fn wants_partials(&self) -> bool {
        ["stream_typing", "preview_only"].iter().any(|key| self.context.get(*key) == Some(&json!(true)))
    }

    fn working(&self) -> bool {
        matches!(self.phase, Phase::Listening | Phase::Finalizing | Phase::Cleaning)
    }
}

/// How long the app should wait past our own limits before calling us stuck.
const STALL_MARGIN_S: f64 = 5.0;
/// Cleanup's ceiling: 6 s of generation, 2 s of grace, then the raw words.
const CLEANUP_STALL_S: f64 = 20.0;

#[derive(Debug)]
pub struct Dictation {
    /// Oldest first. Only the last can be listening; after a split, earlier
    /// ones finish behind it.
    takes: Vec<Take>,
    next_id: u64,
    max_samples: usize,
}

impl Dictation {
    pub fn new(max_recording: Duration) -> Self {
        let max_samples = (max_recording.as_secs_f64() * f64::from(SAMPLE_RATE)) as usize;
        Dictation { takes: Vec::new(), next_id: 0, max_samples }
    }

    /// The newest take's phase: what the user is looking at.
    pub fn phase(&self) -> Phase {
        self.takes.last().map_or(Phase::Idle, |take| take.phase)
    }

    pub fn handle(&mut self, intent: Intent, now: Duration) -> Vec<Output> {
        let mut out = Vec::new();
        match intent {
            Intent::Start { session, context } => self.start(session, context, &mut out),
            Intent::Audio(pcm) => self.audio(pcm, now, &mut out),
            Intent::Split { session, next } => self.split(session, next, now, &mut out),
            Intent::Stop { session, mode } => self.stop(session, mode, now, &mut out),
            Intent::Cancel { session } => {
                if self.remove(&session, &mut out).is_some() {
                    out.push(Output::Send(json!({"event": "cancelled", "session": session})));
                }
            }
            Intent::Interrupt { session } => match self.remove_listening(&session, &mut out) {
                Some(take) => out.push(Output::Send(json!({
                    "event": "interrupted", "session": session, "duration_s": take.seconds(),
                }))),
                None => out.push(error("interrupt: no active session", Some(&session))),
            },
            Intent::AckFinal { session } => {
                self.takes.retain(|take| take.phase != Phase::Inserting || take.session != session);
            }
            Intent::Disconnected => {
                for take in self.takes.drain(..).filter(Take::working) {
                    out.push(Output::Abort { take: take.id });
                }
            }
            Intent::Partial { take, text } => self.partial(take, text, &mut out),
            Intent::Transcribed { take, result } => self.transcribed(take, result, now, &mut out),
            Intent::Cleaned { take, result } => self.cleaned(take, result, now, &mut out),
        }
        out
    }

    fn start(&mut self, session: String, context: Context, out: &mut Vec<Output>) {
        if session.is_empty() {
            out.push(error("start: missing 'session'", None));
            return;
        }
        if self.takes.iter().any(|take| matches!(take.phase, Phase::Finalizing | Phase::Cleaning)) {
            out.push(error("busy finalizing the previous dictation", Some(&session)));
            return;
        }

        // A take still listening is replaced; finished ones are history.
        for take in self.takes.drain(..).filter(Take::working) {
            out.push(Output::Abort { take: take.id });
        }
        self.begin(session, context, out);
    }

    fn begin(&mut self, session: String, context: Context, out: &mut Vec<Output>) {
        self.next_id += 1;
        let id = TakeId(self.next_id);
        out.push(Output::BeginStt { take: id, context: context.clone() });
        self.takes.push(Take {
            id, session, context,
            phase: Phase::Listening,
            samples: 0,
            partial: String::new(),
            raw: String::new(),
            stopped_at: Duration::ZERO,
            transcribed_at: Duration::ZERO,
            auto_stopped: false,
        });
    }

    fn audio(&mut self, mut pcm: Vec<f32>, now: Duration, out: &mut Vec<Output>) {
        let limit = self.max_samples;
        let Some(take) = self.takes.last_mut().filter(|take| take.phase == Phase::Listening) else {
            return; // The microphone's last buffers land after stop or Escape.
        };
        pcm.truncate(limit - take.samples);
        take.samples += pcm.len();
        if !pcm.is_empty() {
            out.push(Output::FeedStt { take: take.id, pcm });
        }
        if take.samples < limit {
            return;
        }

        take.auto_stopped = true;
        out.push(Output::Send(json!({
            "event": "recording_auto_stopped", "session": take.session,
            "duration_s": take.seconds(), "limit_s": limit as f64 / f64::from(SAMPLE_RATE),
        })));
        self.finalize(now, out);
    }

    fn split(&mut self, session: String, next: String, now: Duration, out: &mut Vec<Output>) {
        if next.is_empty() || session == next {
            out.push(error("split: invalid session ids", Some(&session)));
            return;
        }
        let Some(context) = self.listening(&session).map(|take| take.context.clone()) else {
            out.push(error("split: no active session", Some(&session)));
            return;
        };
        self.finalize(now, out);
        self.begin(next, context, out);
    }

    fn stop(&mut self, session: String, mode: Option<String>, now: Duration, out: &mut Vec<Output>) {
        let Some(take) = self.listening(&session) else {
            // The length limit may have stopped it already.
            if !self.takes.iter().any(|take| take.session == session) {
                out.push(error("stop: no active session", Some(&session)));
            }
            return;
        };
        if let Some(mode) = mode {
            take.context.insert("mode".into(), json!(mode));
        }
        self.finalize(now, out);
    }

    /// Moves the listening take to `Finalizing`.
    fn finalize(&mut self, now: Duration, out: &mut Vec<Output>) {
        let Some(take) = self.takes.last_mut() else { return };
        take.phase = Phase::Finalizing;
        take.stopped_at = now;
        let (id, session, timeout) = (take.id, take.session.clone(), take.stt_timeout());

        // One decoder serves every take in turn, so this one waits for all.
        let wait: f64 = self.takes.iter()
            .filter(|take| take.phase == Phase::Finalizing)
            .map(|take| take.stt_timeout().as_secs_f64())
            .sum();
        out.push(Output::Send(json!({
            "event": "finalize_started", "session": session, "stall_after_s": wait + STALL_MARGIN_S,
        })));
        out.push(Output::FinishStt { take: id, timeout });
    }

    fn partial(&mut self, id: TakeId, text: String, out: &mut Vec<Output>) {
        let Some(take) = self.find(id, Phase::Listening) else { return };
        let text = text.trim();
        if text.is_empty() || text == take.partial || !take.wants_partials() {
            return;
        }
        take.partial = text.to_owned();
        out.push(Output::Send(json!({
            "event": "partial", "session": take.session,
            "text": text, "confirmed": text, "tentative": "",
        })));
    }

    fn transcribed(
        &mut self, id: TakeId, result: Result<String, String>, now: Duration, out: &mut Vec<Output>,
    ) {
        let Some(take) = self.find(id, Phase::Finalizing) else { return };
        let raw = match result {
            Ok(raw) => raw.trim().to_owned(),
            Err(message) => {
                take.phase = Phase::Error;
                out.push(error(&format!("transcription failed: {message}"), Some(&take.session)));
                return;
            }
        };

        take.transcribed_at = now;
        take.raw = raw.clone();
        out.push(Output::Send(json!({
            "event": "finalize_progress", "session": take.session, "stage": "stt",
            "completed": take.samples, "total": take.samples, "stall_after_s": CLEANUP_STALL_S,
        })));
        out.push(Output::Send(json!({
            "event": "transcript", "session": take.session, "raw": raw,
            "ms": millis(now.saturating_sub(take.stopped_at)),
        })));

        take.phase = Phase::Cleaning;
        if raw.is_empty() || take.mode().eq_ignore_ascii_case("raw") {
            self.cleaned(id, None, now, out);
        } else {
            out.push(Output::Clean { take: id, raw, mode: take.mode().to_owned() });
        }
    }

    fn cleaned(&mut self, id: TakeId, result: Option<Reply>, now: Duration, out: &mut Vec<Output>) {
        let Some(take) = self.find(id, Phase::Cleaning) else { return };
        take.phase = Phase::Inserting;
        let applied = result.is_some();
        let Reply { text, model_ms } =
            result.unwrap_or_else(|| Reply { text: take.raw.clone(), model_ms: 0 });
        let mut event = json!({
            "event": "final", "session": take.session,
            "text": text, "raw": take.raw, "mode": take.mode(),
            "cleanup_ms": model_ms,
            "cleanup_wall_ms": millis(now.saturating_sub(take.transcribed_at)),
            "cleanup_applied": applied,
            "total_ms": millis(now.saturating_sub(take.stopped_at)),
            "failed_window_count": 0, "failed_window_s": 0.0,
        });
        if take.auto_stopped {
            event["auto_stopped"] = json!(true);
        }
        out.push(Output::Send(event));
    }

    fn find(&mut self, id: TakeId, phase: Phase) -> Option<&mut Take> {
        self.takes.iter_mut().find(|take| take.id == id && take.phase == phase)
    }

    fn listening(&mut self, session: &str) -> Option<&mut Take> {
        self.takes.last_mut().filter(|take| take.phase == Phase::Listening && take.session == session)
    }

    fn remove_listening(&mut self, session: &str, out: &mut Vec<Output>) -> Option<Take> {
        self.listening(session)?;
        self.remove(session, out)
    }

    fn remove(&mut self, session: &str, out: &mut Vec<Output>) -> Option<Take> {
        let index = self.takes.iter()
            .rposition(|take| take.session == session && take.phase != Phase::Error)?;
        let take = self.takes.remove(index);
        if take.working() {
            out.push(Output::Abort { take: take.id });
        }
        Some(take)
    }
}

pub fn error(message: &str, session: Option<&str>) -> Output {
    let mut event = json!({"event": "error", "message": message});
    if let Some(session) = session.filter(|session| !session.is_empty()) {
        event["session"] = json!(session);
    }
    Output::Send(event)
}

fn millis(duration: Duration) -> u64 {
    duration.as_millis() as u64
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Rig {
        machine: Dictation,
        now: Duration,
    }

    impl Rig {
        fn new() -> Self {
            Rig { machine: Dictation::new(Duration::from_secs(10)), now: Duration::ZERO }
        }

        fn at(&mut self, ms: u64) -> &mut Self {
            self.now = Duration::from_millis(ms);
            self
        }

        fn send(&mut self, intent: Intent) -> Vec<Output> {
            self.machine.handle(intent, self.now)
        }

        fn start(&mut self, session: &str, context: Value) -> TakeId {
            let context = context.as_object().unwrap().clone();
            let out = self.send(Intent::Start { session: session.into(), context });
            let Some(Output::BeginStt { take, .. }) = out.last() else { panic!("not started: {out:?}") };
            *take
        }

        fn stop(&mut self, session: &str) -> Vec<Output> {
            self.send(Intent::Stop { session: session.into(), mode: None })
        }

        fn cancel(&mut self, session: &str) -> Vec<Output> {
            self.send(Intent::Cancel { session: session.into() })
        }

        fn words(&mut self, take: TakeId, words: &str) -> Vec<Output> {
            self.send(Intent::Transcribed { take, result: Ok(words.into()) })
        }

        fn clean(&mut self, take: TakeId, text: &str) -> Vec<Output> {
            self.send(Intent::Cleaned { take, result: Some(Reply { text: text.into(), model_ms: 40 }) })
        }
    }

    fn events(out: &[Output]) -> Vec<&str> {
        out.iter().filter_map(|output| match output {
            Output::Send(event) => event["event"].as_str(),
            _ => None,
        }).collect()
    }

    fn event(out: &[Output], name: &str) -> Value {
        out.iter().find_map(|output| match output {
            Output::Send(event) if event["event"] == name => Some(event.clone()),
            _ => None,
        }).unwrap_or_else(|| panic!("no {name} in {out:?}"))
    }

    #[test]
    fn a_take_runs_from_start_to_ack() {
        let mut rig = Rig::new();
        assert_eq!(rig.machine.phase(), Phase::Idle);
        let take = rig.start("s", json!({}));
        assert_eq!(rig.machine.phase(), Phase::Listening);
        let out = rig.send(Intent::Audio(vec![0.1; 1600]));
        assert_eq!(out, [Output::FeedStt { take, pcm: vec![0.1; 1600] }]);

        let out = rig.at(1_000).stop("s");
        assert_eq!(event(&out, "finalize_started")["stall_after_s"], 20.0);
        assert_eq!(out[1], Output::FinishStt { take, timeout: Duration::from_secs(15) });
        assert_eq!(rig.machine.phase(), Phase::Finalizing);

        let out = rig.at(1_400).words(take, " hello wrld ");
        assert_eq!(events(&out), ["finalize_progress", "transcript"]);
        assert_eq!(event(&out, "transcript")["ms"], 400);
        assert_eq!(out[2], Output::Clean { take, raw: "hello wrld".into(), mode: "Default".into() });
        assert_eq!(rig.machine.phase(), Phase::Cleaning);

        let out = rig.at(1_500).clean(take, "Hello world.");
        assert_eq!(event(&out, "final"), json!({
            "event": "final", "session": "s", "text": "Hello world.", "raw": "hello wrld",
            "mode": "Default", "cleanup_ms": 40, "cleanup_wall_ms": 100, "cleanup_applied": true,
            "total_ms": 500, "failed_window_count": 0, "failed_window_s": 0.0,
        }));
        assert_eq!(rig.machine.phase(), Phase::Inserting);
        assert!(rig.send(Intent::AckFinal { session: "s".into() }).is_empty());
        assert_eq!(rig.machine.phase(), Phase::Idle);
    }

    #[test]
    fn escape_wins_from_every_phase_and_late_results_are_dropped() {
        for phase in [Phase::Listening, Phase::Finalizing, Phase::Cleaning, Phase::Inserting] {
            let mut rig = Rig::new();
            let take = rig.start("s", json!({}));
            if phase != Phase::Listening { rig.stop("s"); }
            if matches!(phase, Phase::Cleaning | Phase::Inserting) { rig.words(take, "hi"); }
            if phase == Phase::Inserting { rig.clean(take, "Hi."); }
            assert_eq!(rig.machine.phase(), phase);

            let out = rig.cancel("s");
            assert_eq!(events(&out), ["cancelled"], "{phase:?}");
            assert_eq!(out.contains(&Output::Abort { take }), phase != Phase::Inserting, "{phase:?}");
            assert_eq!(rig.machine.phase(), Phase::Idle);
            assert!(rig.words(take, "late").is_empty() && rig.clean(take, "late").is_empty());
            assert!(rig.send(Intent::Partial { take, text: "late".into() }).is_empty());
            assert!(rig.cancel("s").is_empty(), "a second Escape has nothing to cancel");
        }
    }

    #[test]
    fn a_cancelled_takes_result_cannot_reach_the_next_take_with_its_session_id() {
        let mut rig = Rig::new();
        let old = rig.start("s", json!({}));
        rig.stop("s");
        rig.cancel("s");
        let new = rig.start("s", json!({}));
        rig.stop("s");
        assert_ne!(old, new);
        assert!(rig.words(old, "old words").is_empty());
        assert_eq!(event(&rig.words(new, "new words"), "transcript")["raw"], "new words");
    }

    #[test]
    fn start_is_refused_while_words_are_pending_and_replaces_a_live_take() {
        let mut rig = Rig::new();
        let first = rig.start("a", json!({}));
        let second = rig.start("b", json!({}));
        assert!(rig.words(first, "a").is_empty());
        rig.stop("b");
        let refused = rig.send(Intent::Start { session: "c".into(), context: Context::new() });
        assert_eq!(event(&refused, "error")["session"], "c");
        assert_eq!(events(&rig.words(second, "b")), ["finalize_progress", "transcript"]);
    }

    #[test]
    fn nothing_to_clean_goes_straight_to_final() {
        for (context, words) in [(json!({}), "  "), (json!({"mode": "Raw"}), "as spoken")] {
            let mut rig = Rig::new();
            let take = rig.start("s", context);
            rig.stop("s");
            let out = rig.words(take, words);
            assert_eq!(events(&out), ["finalize_progress", "transcript", "final"]);
            assert_eq!(event(&out, "final")["text"], words.trim());
            assert_eq!(event(&out, "final")["cleanup_applied"], false);
        }
    }

    #[test]
    fn failed_cleanup_keeps_every_spoken_word() {
        let mut rig = Rig::new();
        let take = rig.start("s", json!({}));
        rig.stop("s");
        rig.words(take, "as spoken");
        let done = event(&rig.send(Intent::Cleaned { take, result: None }), "final");
        assert_eq!((&done["text"], &done["cleanup_applied"]), (&json!("as spoken"), &json!(false)));
    }

    #[test]
    fn a_failed_decode_reports_once_and_the_next_take_works() {
        let mut rig = Rig::new();
        let take = rig.start("s", json!({}));
        rig.stop("s");
        let out = rig.send(Intent::Transcribed { take, result: Err("boom".into()) });
        assert_eq!(out, [error("transcription failed: boom", Some("s"))]);
        assert_eq!(rig.machine.phase(), Phase::Error);
        assert!(rig.cancel("s").is_empty());
        rig.start("t", json!({}));
        assert_eq!(rig.machine.phase(), Phase::Listening);
    }

    #[test]
    fn a_mode_picked_while_recording_replaces_the_first() {
        let mut rig = Rig::new();
        let take = rig.start("s", json!({"mode": "Email"}));
        rig.send(Intent::Stop { session: "s".into(), mode: Some("Agent".into()) });
        let out = rig.words(take, "hi");
        assert!(matches!(&out[2], Output::Clean { mode, .. } if mode == "Agent"));
    }

    #[test]
    fn live_words_go_only_to_takes_that_asked_and_only_when_they_change() {
        let mut rig = Rig::new();
        let quiet = rig.start("a", json!({"stream_typing": "true"}));
        assert!(rig.send(Intent::Partial { take: quiet, text: "hi".into() }).is_empty());
        let live = rig.start("b", json!({"preview_only": true}));
        let partial = |text: &str| Intent::Partial { take: live, text: text.into() };
        assert_eq!(event(&rig.send(partial("hi")), "partial")["text"], "hi");
        assert!(rig.send(partial(" hi ")).is_empty());
        rig.stop("b");
        assert!(rig.send(partial("hi there")).is_empty(), "no draft after stop");
    }

    #[test]
    fn the_length_limit_stops_the_take_once() {
        let mut rig = Rig::new();
        let take = rig.start("s", json!({}));
        let out = rig.send(Intent::Audio(vec![0.0; 160_001]));
        assert!(matches!(&out[0], Output::FeedStt { pcm, .. } if pcm.len() == 160_000));
        assert_eq!(events(&out), ["recording_auto_stopped", "finalize_started"]);
        assert!(rig.send(Intent::Audio(vec![0.0; 160])).is_empty());
        assert!(rig.stop("s").is_empty(), "the app's own stop arrives late and is harmless");
        rig.words(take, "hi");
        assert_eq!(event(&rig.clean(take, "Hi."), "final")["auto_stopped"], true);
    }

    #[test]
    fn split_keeps_recording_while_the_first_message_finishes() {
        let mut rig = Rig::new();
        let first = rig.start("a", json!({"mode": "Chat"}));
        let out = rig.send(Intent::Split { session: "a".into(), next: "b".into() });
        let Some(Output::BeginStt { take: second, context }) = out.last() else { panic!("{out:?}") };
        let second = *second;
        assert_eq!(context["mode"], "Chat");
        assert_eq!(rig.machine.phase(), Phase::Listening);
        assert_eq!(rig.send(Intent::Audio(vec![0.0; 16])), [Output::FeedStt { take: second, pcm: vec![0.0; 16] }]);

        // The second message waits behind the first, and the app is told so.
        assert_eq!(event(&rig.stop("b"), "finalize_started")["stall_after_s"], 35.0);
        rig.words(first, "one");
        assert_eq!(event(&rig.clean(first, "One."), "final")["session"], "a");
        rig.words(second, "two");
        assert_eq!(event(&rig.clean(second, "Two."), "final")["session"], "b");

        assert_eq!(events(&rig.send(Intent::Split { session: "b".into(), next: "c".into() })), ["error"]);
    }

    #[test]
    fn cancelling_one_half_of_a_split_leaves_the_other() {
        let mut rig = Rig::new();
        let first = rig.start("a", json!({}));
        rig.send(Intent::Split { session: "a".into(), next: "b".into() });
        assert_eq!(events(&rig.cancel("b")), ["cancelled"]);
        assert_eq!(events(&rig.words(first, "one")), ["finalize_progress", "transcript"]);
    }

    #[test]
    fn interrupt_ends_a_live_take_and_disconnect_ends_all() {
        let mut rig = Rig::new();
        let take = rig.start("s", json!({}));
        rig.send(Intent::Audio(vec![0.0; 8_000]));
        let out = rig.send(Intent::Interrupt { session: "s".into() });
        assert_eq!(out[0], Output::Abort { take });
        assert_eq!(event(&out, "interrupted")["duration_s"], 0.5);
        assert_eq!(events(&rig.send(Intent::Interrupt { session: "s".into() })), ["error"]);

        let first = rig.start("a", json!({}));
        let out = rig.send(Intent::Split { session: "a".into(), next: "b".into() });
        let Some(Output::BeginStt { take: second, .. }) = out.last() else { panic!("{out:?}") };
        let aborted = [Output::Abort { take: first }, Output::Abort { take: *second }];
        assert_eq!(rig.send(Intent::Disconnected), aborted);
        assert_eq!(rig.machine.phase(), Phase::Idle);
    }

    #[test]
    fn mismatched_sessions_never_touch_the_live_take() {
        let mut rig = Rig::new();
        rig.start("s", json!({}));
        assert_eq!(events(&rig.stop("other")), ["error"]);
        assert!(rig.cancel("other").is_empty());
        assert_eq!(rig.machine.phase(), Phase::Listening);
    }
}
