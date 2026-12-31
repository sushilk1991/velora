//! The daemon: one loop that turns socket frames and worker results into
//! intents, and performs what the state machine answers.

use crate::cleanup::{Reply, Supervisor, WorkerConfig};
use crate::dictation::{Dictation, Intent, Output, Phase, TakeId, error};
use crate::prompt;
use crate::protocol::{self, Command, Frame, ReadError};
use crate::stt::{CancelToken, Heard, Job, Runner, SttBackend};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{self, BufReader};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// An app that stopped reading is gone; do not wait on it for longer.
const WRITE_TIMEOUT: Duration = Duration::from_secs(2);
const PARENT_POLL: Duration = Duration::from_secs(2);

pub struct Config {
    pub socket: PathBuf,
    /// Exit once this process is gone and no client is connected.
    pub parent_pid: Option<i32>,
    /// Without one the daemon answers, but never reports `ready`.
    pub stt: Option<Box<dyn SttBackend>>,
    /// The worker, and the name the app sees for its model.
    pub cleanup: Option<(WorkerConfig, String)>,
    pub max_recording: Duration,
}

pub enum Input {
    Connected(UnixStream),
    Frame { client: u64, frame: Frame },
    Disconnected { client: u64, desync: Option<String> },
    Heard(Heard),
    Cleaned { take: TakeId, result: Option<Reply> },
    ParentGone,
    Shutdown,
}

struct Client {
    id: u64,
    stream: UnixStream,
}

pub struct Server {
    socket: PathBuf,
    /// Exclusive lock held for the daemon's lifetime so two startups cannot
    /// race on stale-socket cleanup.
    _socket_lock: File,
    /// Device and inode of the socket we made, so shutdown never removes a
    /// replacement engine's.
    identity: (u64, u64),
    inbox: Receiver<Input>,
    inputs: Sender<Input>,
    client: Option<Client>,
    clients_seen: u64,
    parent_gone: bool,
    dictation: Dictation,
    /// Takes the decoder still owes an answer.
    decoding: HashMap<TakeId, CancelToken>,
    stt: Option<(Runner, String)>,
    cleanup: Option<(Supervisor, String)>,
    started: Instant,
    engine_id: String,
    download_sequence: u64,
}

impl Server {
    /// Claims the socket, then starts the workers and begins accepting.
    pub fn bind(config: Config) -> io::Result<Server> {
        let (listener, socket_lock) = listen(&config.socket)?;
        let metadata = std::fs::symlink_metadata(&config.socket)?;
        let (inputs, inbox) = channel();

        let accepted = inputs.clone();
        thread::spawn(move || {
            for stream in listener.incoming() {
                match stream {
                    Ok(stream) => {
                        if accepted.send(Input::Connected(stream)).is_err() {
                            return;
                        }
                    }
                    // Out of descriptors, say: wait instead of spinning.
                    Err(_) => thread::sleep(Duration::from_millis(100)),
                }
            }
        });
        if let Some(pid) = config.parent_pid {
            let inputs = inputs.clone();
            thread::spawn(move || {
                while alive(pid) {
                    thread::sleep(PARENT_POLL);
                }
                let _ = inputs.send(Input::ParentGone);
            });
        }
        let stt = config.stt.map(|backend| {
            let model = backend.model_id().to_owned();
            let inputs = inputs.clone();
            let runner = Runner::spawn(backend, move |heard| {
                let _ = inputs.send(Input::Heard(heard));
            });
            (runner, model)
        });

        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        Ok(Server {
            socket: config.socket,
            _socket_lock: socket_lock,
            identity: (metadata.dev(), metadata.ino()),
            inbox,
            inputs,
            client: None,
            clients_seen: 0,
            parent_gone: false,
            dictation: Dictation::new(config.max_recording),
            decoding: HashMap::new(),
            stt,
            cleanup: config.cleanup.map(|(worker, model)| (Supervisor::spawn(worker), model)),
            started: Instant::now(),
            engine_id: format!("{}-{}", std::process::id(), now.as_nanos()),
            download_sequence: 0,
        })
    }

    /// Lets signal handlers and tests reach the loop.
    pub fn inputs(&self) -> Sender<Input> {
        self.inputs.clone()
    }

    /// Serves until `Input::Shutdown`, or until the app is gone for good.
    pub fn run(mut self) {
        while let Ok(input) = self.inbox.recv() {
            match input {
                Input::Connected(stream) => self.connect(stream),
                Input::Frame { client, frame } if self.is_current(client) => self.frame(frame),
                Input::Disconnected { client, desync } if self.is_current(client) => {
                    if let Some(message) = desync {
                        self.send(&json!({"event": "error", "message": message, "fatal": true}));
                    }
                    self.disconnect();
                }
                Input::Frame { .. } | Input::Disconnected { .. } => {} // from a client already dropped
                Input::Heard(Heard::Partial { take, text }) => self.step(Intent::Partial { take, text }),
                Input::Heard(Heard::Finished { take, result }) => {
                    self.decoding.remove(&take);
                    self.step(Intent::Transcribed { take, result });
                }
                Input::Cleaned { take, result } => self.step(Intent::Cleaned { take, result }),
                Input::ParentGone => self.parent_gone = true,
                Input::Shutdown => break,
            }
            if self.parent_gone && self.client.is_none() {
                eprintln!("velora-core: the app is gone; exiting");
                break;
            }
        }
        self.disconnect();
        let ours = std::fs::symlink_metadata(&self.socket)
            .is_ok_and(|metadata| (metadata.dev(), metadata.ino()) == self.identity);
        if ours {
            let _ = std::fs::remove_file(&self.socket);
        }
        // Dropping `self` ends the decoder and the cleanup worker.
    }

    fn is_current(&self, client: u64) -> bool {
        self.client.as_ref().is_some_and(|current| current.id == client)
    }

    // MARK: Connections

    /// The app owns the one connection. A stray local client is turned away
    /// and can never displace a dictation.
    fn connect(&mut self, mut stream: UnixStream) {
        let _ = stream.set_write_timeout(Some(WRITE_TIMEOUT));
        if self.client.is_some() {
            let _ = protocol::write_json(&mut stream, &json!({
                "event": "error", "message": "Engine already has an active client", "fatal": true,
            }));
            return;
        }
        let Ok(reader) = stream.try_clone() else { return };

        self.clients_seen += 1;
        let id = self.clients_seen;
        self.client = Some(Client { id, stream });
        let inputs = self.inputs.clone();
        thread::spawn(move || {
            let mut reader = BufReader::new(reader);
            let desync = loop {
                match protocol::read_frame(&mut reader) {
                    Ok(frame) => {
                        if inputs.send(Input::Frame { client: id, frame }).is_err() {
                            return;
                        }
                    }
                    Err(ReadError::Closed) => break None,
                    Err(ReadError::Desync(message)) => break Some(message),
                }
            };
            let _ = inputs.send(Input::Disconnected { client: id, desync });
        });

        self.send_downloads();
        let Some((_, model)) = &self.stt else {
            eprintln!("velora-core: no speech backend configured; dictation stays unavailable");
            return;
        };
        self.send(&json!({
            "event": "ready", "stt_model": model, "cleanup_model": self.cleanup_model(),
            "version": env!("CARGO_PKG_VERSION"), "setup_complete": true, "reprocess_jobs": [],
        }));
    }

    fn disconnect(&mut self) {
        if let Some(client) = self.client.take() {
            let _ = client.stream.shutdown(std::net::Shutdown::Both);
            self.step(Intent::Disconnected);
        }
    }

    fn send(&mut self, event: &Value) {
        let Some(client) = &mut self.client else { return };
        if protocol::write_json(&mut client.stream, event).is_err() {
            // A partial frame may be out, so the stream is useless now. The
            // reader thread sees the shutdown and reports the disconnect.
            let _ = client.stream.shutdown(std::net::Shutdown::Both);
        }
    }

    // MARK: Commands

    fn frame(&mut self, frame: Frame) {
        match frame {
            Frame::Audio(payload) => match protocol::pcm_samples(&payload) {
                Ok(pcm) => self.step(Intent::Audio(pcm)),
                Err(message) => self.fail(&format!("bad audio frame: {message}")),
            },
            Frame::Json(payload) => match Command::parse(&payload) {
                Ok(command) => self.command(command),
                Err(message) => self.fail(&message),
            },
            Frame::Unknown(kind) => self.fail(&format!("unknown frame type 0x{kind:02x}")),
        }
    }

    fn command(&mut self, command: Command) {
        match command {
            Command::Start { session, .. } if self.stt.is_none() => {
                self.perform(vec![error("speech model is not ready", Some(&session))]);
            }
            Command::Start { session, context } => self.step(Intent::Start { session, context }),
            Command::Split { session, next } => self.step(Intent::Split { session, next }),
            Command::Stop { session, mode } => self.step(Intent::Stop { session, mode }),
            Command::Cancel { session } => self.step(Intent::Cancel { session }),
            Command::Interrupt { session } => self.step(Intent::Interrupt { session }),
            Command::AckFinal { session } => self.step(Intent::AckFinal { session }),
            Command::Ping => {
                let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
                self.send(&json!({"event": "pong", "ts": now.as_secs_f64()}));
            }
            Command::Warm => {
                let reason = if self.cleanup.is_some() { "no_prompt" } else { "cleanup_disabled" };
                self.send(&json!({"event": "warmed", "started": false, "reason": reason}));
            }
            Command::Status => self.send_status(),
            Command::ReloadConfig => self.send(&json!({"event": "config_reloaded"})),
            Command::DownloadStatus => self.send_downloads(),
            Command::Unsupported { name, message } => {
                if let Some(event) = refusal(&name, &message) {
                    self.send(&event);
                }
            }
        }
    }

    fn fail(&mut self, message: &str) {
        self.perform(vec![error(message, None)]);
    }

    fn send_status(&mut self) {
        let recording = self.dictation.phase() == Phase::Listening;
        self.send(&json!({
            "event": "status",
            "stt_ready": self.stt.is_some(),
            "state": if recording { "recording" } else { "idle" },
            "stt_model": self.stt.as_ref().map(|(_, model)| model),
            "cleanup_model": self.cleanup_model(),
            "cleanup_enabled": self.cleanup.is_some(),
            "cleanup_loaded": self.cleanup.as_ref().is_some_and(|(worker, _)| worker.is_ready()),
            "active_cleanup_model": self.cleanup_model(),
            "save_audio": false,
            "models": [],
            "version": env!("CARGO_PKG_VERSION"),
        }));
    }

    /// Phase 1 downloads nothing; an empty list is the honest snapshot.
    fn send_downloads(&mut self) {
        self.download_sequence += 1;
        self.send(&json!({
            "event": "download_status", "schema": 1, "engine_id": self.engine_id,
            "sequence": self.download_sequence, "snapshot": true, "downloads": [],
        }));
    }

    fn cleanup_model(&self) -> Option<&str> {
        self.cleanup.as_ref().map(|(_, model)| model.as_str())
    }

    // MARK: Dictation

    fn step(&mut self, intent: Intent) {
        let outputs = self.dictation.handle(intent, self.started.elapsed());
        self.perform(outputs);
    }

    fn perform(&mut self, outputs: Vec<Output>) {
        for output in outputs {
            match output {
                Output::Send(event) => self.send(&event),
                Output::BeginStt { take, context } => {
                    let cancel = CancelToken::default();
                    self.decoding.insert(take, cancel.clone());
                    self.hear(Job::Begin { cancel, context });
                }
                Output::FeedStt { take, pcm } => {
                    if let Some(cancel) = self.decoding.get(&take).cloned() {
                        self.hear(Job::Feed { take, cancel, pcm });
                    }
                }
                Output::FinishStt { take, timeout } => {
                    if let Some(cancel) = self.decoding.get(&take).cloned() {
                        self.hear(Job::Finish { take, cancel, timeout });
                    }
                }
                Output::Clean { take, raw, mode } => self.clean(take, raw, &mode),
                Output::Abort { take } => {
                    if let Some(cancel) = self.decoding.remove(&take) {
                        cancel.cancel();
                    }
                    if let Some((worker, _)) = &self.cleanup {
                        worker.cancel(take.0);
                    }
                }
            }
        }
    }

    fn hear(&self, job: Job) {
        if let Some((runner, _)) = &self.stt {
            runner.send(job);
        }
    }

    /// Every path answers with `Input::Cleaned`; `None` keeps the raw words.
    fn clean(&self, take: TakeId, raw: String, mode: &str) {
        let inputs = self.inputs.clone();
        let (Some((worker, _)), Some(request)) = (&self.cleanup, prompt::request(&raw, mode)) else {
            let _ = inputs.send(Input::Cleaned { take, result: None });
            return;
        };
        worker.submit(take.0, request, move |result| {
            let refused = match &result {
                Ok(reply) => prompt::reject(&raw, &reply.text).map(str::to_owned),
                Err(failure) => Some(format!("{failure:?}")),
            };
            if let Some(reason) = &refused {
                eprintln!("velora-core: take {} keeps its raw words: {reason}", take.0);
            }
            let result = result.ok().filter(|_| refused.is_none());
            let _ = inputs.send(Input::Cleaned { take, result });
        });
    }
}

/// Phase 1 does not run these jobs. Their callers wait on a correlated
/// failure, so answer in the form each one listens for. Commands that only
/// cancel or acknowledge such a job need no answer.
fn refusal(command: &str, message: &Map<String, Value>) -> Option<Value> {
    let event = match command {
        "transcribe_file" => "transcribe_failed",
        "edit_text" => "edit_failed",
        "action_start" | "action_observe" => "action_failed",
        "format_text" | "test_mode" => "text_format_failed",
        "reprocess" => "reprocess_failed",
        "meeting_transcribe" => "meeting_transcribe_failed",
        "meeting_subtitles" => "meeting_subtitles_failed",
        "meeting_notes" => "meeting_notes_failed",
        "edit_cancel" | "action_cancel" | "action_end" | "format_text_cancel" | "transcribe_cancel"
        | "meeting_transcribe_cancel" | "meeting_subtitles_cancel" | "meeting_notes_cancel" => return None,
        _ => return Some(json!({"event": "error", "message": format!("unknown command: {command:?}")})),
    };
    let mut reply = json!({
        "event": event, "error": "velora-core does not support this yet", "code": "unsupported",
    });
    for key in ["id", "request_id", "meeting_id", "speaker", "audio"] {
        if let Some(value) = message.get(key) {
            reply[key] = value.clone();
        }
    }
    Some(reply)
}

/// Binds `path`, owner-only. Holds an exclusive sibling `.lock` file so two
/// startups cannot race on stale-socket removal, replaces the socket a dead
/// engine left behind, and refuses a path that still answers or is not a socket.
fn listen(path: &Path) -> io::Result<(UnixListener, File)> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut lock_os = path.as_os_str().to_os_string();
    lock_os.push(".lock");
    let lock_path = PathBuf::from(lock_os);
    let lock_file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(&lock_path)?;
    // SAFETY: `lock_file` holds an open file descriptor for this flock call.
    let rc = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        let err = io::Error::last_os_error();
        if err.kind() == io::ErrorKind::WouldBlock {
            return Err(io::Error::new(io::ErrorKind::AddrInUse, "another engine holds this socket"));
        }
        return Err(err);
    }

    if let Ok(metadata) = std::fs::symlink_metadata(path) {
        if !metadata.file_type().is_socket() {
            return Err(io::Error::new(io::ErrorKind::AlreadyExists, "the socket path is not a socket"));
        }
        if UnixStream::connect(path).is_ok() {
            return Err(io::Error::new(io::ErrorKind::AddrInUse, "another engine is serving this socket"));
        }
        std::fs::remove_file(path)?;
    }

    // The umask closes the gap between bind and chmod, when the socket would
    // otherwise be open to other users.
    // SAFETY: `umask` takes and returns plain integers.
    let previous = unsafe { libc::umask(0o177) };
    let listener = UnixListener::bind(path);
    unsafe { libc::umask(previous) };
    let listener = listener?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    Ok((listener, lock_file))
}

fn alive(pid: i32) -> bool {
    // SAFETY: signal 0 only checks that the process exists.
    unsafe { libc::kill(pid, 0) == 0 || io::Error::last_os_error().raw_os_error() == Some(libc::EPERM) }
}
