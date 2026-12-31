//! The real binary over a real Unix socket, spoken to as the app does.

use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::thread::sleep;
use std::time::{Duration, Instant};
use velora_core::protocol::{Frame, read_frame, write_audio, write_json};

const HELLO: &str = "cat >/dev/null; echo hello world";

/// A private directory; short, because socket paths are limited to 104 bytes.
struct Dir(PathBuf);

impl Dir {
    fn new() -> Self {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let name = format!("velora-core-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed));
        let path = PathBuf::from("/tmp").join(name);
        std::fs::create_dir(&path).unwrap();
        Dir(path)
    }

    fn socket(&self) -> PathBuf {
        self.0.join("engine.sock")
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct Daemon {
    child: Child,
    dir: Dir,
}

impl Daemon {
    fn start(args: &[&str]) -> Self {
        Daemon::start_in(Dir::new(), args)
    }

    fn start_in(dir: Dir, args: &[&str]) -> Self {
        let child = command(&dir, args).spawn().unwrap();
        Daemon { child, dir }
    }

    fn with_cleanup(stt: &str) -> Self {
        // The worker's fixed arguments follow the script and its start mode.
        let worker = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_worker.sh");
        let daemon = Daemon::start(&[
            "--stt-command", stt, "--cleanup-worker", worker,
            "--cleanup-model", "ready", "--cleanup-sha256", "",
        ]);
        let mut app = daemon.connect();
        let deadline = Instant::now() + Duration::from_secs(5);
        while app.ask(json!({"cmd": "status"}), "status")["cleanup_loaded"] != true {
            assert!(Instant::now() < deadline, "the cleanup worker is ready");
            sleep(Duration::from_millis(5));
        }
        daemon
    }

    fn open(&self) -> UnixStream {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match UnixStream::connect(self.dir.socket()) {
                Ok(stream) => {
                    stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                    return stream;
                }
                Err(error) => assert!(Instant::now() < deadline, "{error}"),
            }
            sleep(Duration::from_millis(5));
        }
    }

    /// Connects once the previous client's slot is free.
    fn connect(&self) -> App {
        loop {
            let mut app = App(self.open());
            if app.next()["event"] == "download_status" {
                return app;
            }
            sleep(Duration::from_millis(5));
        }
    }

    fn signal(&self, signal: i32) {
        unsafe { libc::kill(self.child.id() as i32, signal) };
    }

    fn exit(&mut self) -> ExitStatus {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(status) = self.child.try_wait().unwrap() {
                return status;
            }
            assert!(Instant::now() < deadline, "the daemon exits");
            sleep(Duration::from_millis(5));
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn command(dir: &Dir, args: &[&str]) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_velora-core"));
    command.arg("--socket").arg(dir.socket()).args(args).stderr(Stdio::null());
    command
}

struct App(UnixStream);

impl App {
    fn send(&mut self, value: Value) {
        write_json(&mut self.0, &value).unwrap();
    }

    fn speak(&mut self, session: &str, context: Value) {
        self.send(json!({"cmd": "start", "session": session, "context": context}));
        write_audio(&mut self.0, &[0.1; 1_600]).unwrap();
    }

    fn next(&mut self) -> Value {
        match read_frame(&mut self.0) {
            Ok(Frame::Json(payload)) => serde_json::from_slice(&payload).unwrap(),
            other => panic!("expected an event, got {other:?}"),
        }
    }

    /// Reads up to the event `name`; returns it and the names before it.
    fn until(&mut self, name: &str) -> (Value, Vec<String>) {
        let mut seen = Vec::new();
        loop {
            let event = self.next();
            if event["event"] == name {
                return (event, seen);
            }
            seen.push(event["event"].as_str().unwrap().to_owned());
        }
    }

    fn ask(&mut self, value: Value, reply: &str) -> Value {
        self.send(value);
        self.until(reply).0
    }

    fn closed(&mut self) -> bool {
        read_frame(&mut self.0).is_err()
    }
}

#[test]
fn a_dictation_is_transcribed_and_cleaned() {
    let daemon = Daemon::with_cleanup(HELLO);
    let mut app = daemon.connect();
    let ready = app.next();
    assert_eq!((&ready["event"], &ready["stt_model"]), (&json!("ready"), &json!("command")));
    assert_eq!((&ready["setup_complete"], &ready["reprocess_jobs"]), (&json!(true), &json!([])));

    app.speak("s1", json!({"app_name": "Notes", "mode": null}));
    assert_eq!(app.ask(json!({"cmd": "status"}), "status")["state"], "recording");
    app.send(json!({"cmd": "stop", "session": "s1", "entities": []}));
    let (done, before) = app.until("final");
    assert_eq!(before, ["finalize_started", "finalize_progress", "transcript"]);
    assert_eq!((&done["session"], &done["raw"]), (&json!("s1"), &json!("hello world")));
    assert_eq!((&done["text"], &done["cleanup_applied"]), (&json!("hello world."), &json!(true)));
    assert_eq!(app.ask(json!({"cmd": "status"}), "status")["state"], "idle");
}

#[test]
fn every_cleanup_failure_still_delivers_the_words() {
    for words in ["please crash", "please babble", "please fail", "please stop short", "please rewrite"] {
        let daemon = Daemon::with_cleanup(&format!("cat >/dev/null; echo {words}"));
        let mut app = daemon.connect();
        app.speak("s", json!({}));
        app.send(json!({"cmd": "stop", "session": "s"}));
        let done = app.until("final").0;
        assert_eq!((&done["text"], &done["cleanup_applied"]), (&json!(words), &json!(false)));
    }
}

#[test]
fn escape_during_decoding_or_cleanup_ends_the_take_and_frees_the_engine() {
    // Decoding: the command would run for a minute.
    let daemon = Daemon::start(&["--stt-command", "sleep 60"]);
    let mut app = daemon.connect();
    let started = Instant::now();
    for session in ["a", "b", "b"] {
        app.speak(session, json!({}));
        app.ask(json!({"cmd": "stop", "session": session}), "finalize_started");
        assert_eq!(app.ask(json!({"cmd": "cancel", "session": session}), "cancelled")["session"], session);
    }
    assert!(started.elapsed() < Duration::from_secs(3));

    // Cleanup: the worker is busy until cancelled, then serves again.
    let daemon = Daemon::with_cleanup("cat >/dev/null; echo please wait");
    let mut app = daemon.connect();
    for session in ["c", "d"] {
        app.speak(session, json!({}));
        app.ask(json!({"cmd": "stop", "session": session}), "transcript");
        let (_, before) = {
            app.send(json!({"cmd": "cancel", "session": session}));
            app.until("cancelled")
        };
        assert!(before.is_empty(), "no final slips out before the cancel: {before:?}");
    }
    app.send(json!({"cmd": "cancel", "session": "d"}));
    assert_eq!(app.next_after_ping(), [] as [String; 0], "a second Escape is silent");
}

impl App {
    /// Names of the events that arrive before the answer to a ping.
    fn next_after_ping(&mut self) -> Vec<String> {
        self.send(json!({"cmd": "ping"}));
        self.until("pong").1
    }
}

#[test]
fn space_send_finishes_one_message_while_the_next_records() {
    let daemon = Daemon::start(&["--stt-command", "wc -c | tr -d ' '"]);
    let mut app = daemon.connect();
    app.speak("a", json!({}));
    app.send(json!({"cmd": "split", "session": "a", "next_session": "b"}));
    write_audio(&mut app.0, &[0.1; 800]).unwrap();
    let first = app.until("final").0;
    app.send(json!({"cmd": "stop", "session": "b"}));
    let second = app.until("final").0;
    assert_eq!((&first["session"], &first["text"]), (&json!("a"), &json!("6400")));
    assert_eq!((&second["session"], &second["text"]), (&json!("b"), &json!("3200")), "each got its own audio");
}

#[test]
fn one_client_owns_the_engine_until_it_leaves() {
    let daemon = Daemon::start(&["--stt-command", HELLO]);
    let mut app = daemon.connect();
    app.speak("s", json!({}));
    let mut stray = App(daemon.open());
    assert_eq!(stray.next()["fatal"], true);
    assert!(stray.closed());
    app.send(json!({"cmd": "stop", "session": "s"}));
    assert_eq!(app.until("final").0["text"], "hello world");

    // A client that leaves mid-take must not leave the engine busy.
    app.speak("gone", json!({}));
    drop(app);
    let mut next = daemon.connect();
    assert_eq!(next.until("ready").0["event"], "ready");
    assert_eq!(next.ask(json!({"cmd": "status"}), "status")["state"], "idle");
    next.speak("t", json!({}));
    next.send(json!({"cmd": "stop", "session": "t"}));
    assert_eq!(next.until("final").0["session"], "t");
}

#[test]
fn bad_input_is_reported_and_only_lost_framing_ends_the_connection() {
    let daemon = Daemon::start(&["--stt-command", HELLO]);
    let mut app = daemon.connect();
    app.next();
    use std::io::Write;
    app.0.write_all(b"\x03\x00\x00\x00\x01{]").unwrap();
    assert!(app.next()["message"].as_str().unwrap().starts_with("malformed control frame"));
    app.0.write_all(b"\x04\x00\x00\x00\x02abc").unwrap();
    assert!(app.next()["message"].as_str().unwrap().starts_with("bad audio frame"));
    app.0.write_all(b"\x01\x00\x00\x00\x07").unwrap();
    assert_eq!(app.next()["message"], "unknown frame type 0x07");

    app.send(json!({"cmd": "edit_text", "id": "e1", "text": "x", "instruction": "y"}));
    let refused = app.next();
    assert_eq!((&refused["event"], &refused["id"]), (&json!("edit_failed"), &json!("e1")));
    app.send(json!({"cmd": "nonsense"}));
    assert_eq!(app.next()["event"], "error");
    assert_eq!(app.ask(json!({"cmd": "reload_config"}), "config_reloaded")["event"], "config_reloaded");

    app.0.write_all(&[0, 0, 0, 0]).unwrap();
    assert_eq!(app.next()["fatal"], true);
    assert!(app.closed());
    daemon.connect();
}

#[test]
fn without_a_speech_backend_the_engine_answers_but_is_never_ready() {
    let daemon = Daemon::start(&[]);
    let mut app = daemon.connect();
    assert!(app.next_after_ping().is_empty(), "no ready event");
    let refused = app.ask(json!({"cmd": "start", "session": "s"}), "error");
    assert_eq!((&refused["message"], &refused["session"]), (&json!("speech model is not ready"), &json!("s")));
    assert_eq!(app.ask(json!({"cmd": "status"}), "status")["stt_ready"], false);
}

#[test]
fn the_socket_is_private_and_removed_on_either_signal() {
    for signal in [libc::SIGTERM, libc::SIGINT] {
        let mut daemon = Daemon::with_cleanup(HELLO);
        let socket = daemon.dir.socket();
        assert_eq!(std::fs::metadata(&socket).unwrap().permissions().mode() & 0o777, 0o600);
        let mut app = daemon.connect();
        app.next();
        app.speak("s", json!({}));
        daemon.signal(signal);
        assert!(daemon.exit().success());
        assert!(!socket.exists());
        assert!(app.closed());
    }
}

#[test]
fn quitting_mid_decode_leaves_no_speech_command_behind() {
    let dir = Dir::new();
    let pid_file = dir.0.join("pid");
    let stt = format!("echo $$ > {}; exec sleep 60", pid_file.display());
    let mut daemon = Daemon::start_in(dir, &["--stt-command", &stt]);
    let mut app = daemon.connect();
    app.speak("s", json!({}));
    app.send(json!({"cmd": "stop", "session": "s"}));
    let deadline = Instant::now() + Duration::from_secs(5);
    let pid: i32 = loop {
        if let Ok(pid) = std::fs::read_to_string(&pid_file).unwrap_or_default().trim().parse() {
            break pid;
        }
        assert!(Instant::now() < deadline, "the command starts");
        sleep(Duration::from_millis(5));
    };
    daemon.signal(libc::SIGTERM);
    assert!(daemon.exit().success());
    let running = unsafe { libc::kill(pid, 0) == 0 };
    if running {
        unsafe { libc::kill(pid, libc::SIGKILL) };
    }
    assert!(!running, "the speech command outlived the engine");
}

#[test]
fn a_dead_engines_socket_is_replaced_and_a_live_ones_is_not() {
    let mut crashed = Daemon::start(&[]);
    crashed.connect();
    crashed.signal(libc::SIGKILL);
    crashed.exit();
    let dir = std::mem::replace(&mut crashed.dir, Dir::new());
    assert!(dir.socket().exists(), "a killed engine leaves its socket");
    let daemon = Daemon::start_in(dir, &[]);
    daemon.connect();

    assert!(!command(&daemon.dir, &[]).status().unwrap().success(), "a second engine refuses to start");
    daemon.connect();

    let dir = Dir::new();
    std::fs::write(dir.socket(), "notes").unwrap();
    assert!(!command(&dir, &[]).status().unwrap().success());
    assert_eq!(std::fs::read_to_string(dir.socket()).unwrap(), "notes", "a file is never deleted");
}

#[test]
fn an_exiting_engine_leaves_its_replacements_socket() {
    let mut old = Daemon::start(&[]);
    old.connect();
    std::fs::remove_file(old.dir.socket()).unwrap();
    let _replacement = UnixListener::bind(old.dir.socket()).unwrap();
    old.signal(libc::SIGTERM);
    assert!(old.exit().success());
    assert!(old.dir.socket().exists());
}

#[test]
fn the_engine_outlives_its_parent_only_while_a_client_is_connected() {
    let mut parent = Command::new("/bin/cat").stdin(Stdio::piped()).spawn().unwrap();
    let mut daemon = Daemon::start(&["--parent-pid", &parent.id().to_string()]);
    let mut app = daemon.connect();
    parent.kill().unwrap();
    parent.wait().unwrap();
    sleep(Duration::from_millis(2_300));
    assert!(app.next_after_ping().is_empty(), "still serving the connected app");
    drop(app);
    assert!(daemon.exit().success());
}
