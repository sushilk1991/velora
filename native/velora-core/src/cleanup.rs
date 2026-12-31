//! Owns the `velora-cleanup-native` child process.
//!
//! It speaks the stdio JSON-lines protocol of `native/cleanup/worker.cpp`:
//!
//! ```text
//! → {"op":"generate","id":"1","system":…,"user":…,"draft_text":…,"max_tokens":96,"deadline_ms":1500}
//! → {"op":"cancel","id":"1"}   {"op":"shutdown"}
//! ← {"event":"ready","protocol":1,…}        once, after the model loads
//! ← {"event":"result","id":"1","status":"eos","text":…}
//! ← {"event":"error","id":"1","error":…}    {"event":"fatal","error":…}
//! ```
//!
//! One actor thread owns the child, so there are no locks and no polling: it
//! sleeps until a message or the nearest deadline. A caller always gets one
//! reply, and never waits for a model to reload: while the worker is down the
//! answer is an immediate `Unavailable` and the raw words are used.

use crate::prompt;
use serde_json::{Value, json};
use std::collections::VecDeque;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const MAX_LINE: u64 = 1024 * 1024;
const PROTOCOL: u64 = 1;
/// A worker that keeps dying is broken, not unlucky.
const MAX_FAILURES: u32 = 5;
const MAX_BACKOFF: Duration = Duration::from_secs(30);

#[derive(Debug, Clone)]
pub struct WorkerConfig {
    pub program: PathBuf,
    pub args: Vec<String>,
    /// Hashing and loading the model must finish within this.
    pub startup: Duration,
    /// Past a request's own deadline or a cancel, how long until SIGKILL.
    pub grace: Duration,
    /// First restart delay; doubles with each failure in a row.
    pub backoff: Duration,
}

impl WorkerConfig {
    /// The launch the shipped engine uses (native/cleanup/README.md).
    pub fn production(program: PathBuf, model: &str, sha256: &str) -> Self {
        let args = [
            model, sha256, "99", "32768", "8192",
            "--research-long-context", "--bounded-swa", "--max-output-tokens=8192", "--prefill-batch=512",
            "--copy-draft", "--draft-max=8", "--prefix-cache",
        ];
        WorkerConfig {
            program,
            args: args.map(String::from).to_vec(),
            startup: Duration::from_secs(120),
            grace: Duration::from_secs(2),
            backoff: Duration::from_millis(500),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Request {
    pub system: String,
    pub user: String,
    pub draft_text: String,
    pub max_tokens: usize,
    pub timeout: Duration,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Reply {
    pub text: String,
    pub model_ms: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Failure {
    Cancelled,
    /// No worker is ready: still loading, restarting, or given up on.
    Unavailable,
    /// The worker died or hung with this request.
    WorkerLost(String),
    /// The worker answered, but not with finished text (`deadline`, `length`,
    /// `context_limit`, or its own error message).
    Unfinished(String),
}

type Callback = Box<dyn FnOnce(Result<Reply, Failure>) + Send>;

enum Message {
    Submit(Job),
    Cancel(u64),
    Line { generation: u64, value: Value },
    Lost { generation: u64, reason: String },
    Shutdown,
}

struct Job {
    id: u64,
    request: Request,
    deadline: Instant,
    reply: Callback,
}

/// Handle to the worker. Dropping it ends the child process.
pub struct Supervisor {
    messages: Sender<Message>,
    ready: Arc<AtomicBool>,
    actor: Option<JoinHandle<()>>,
}

impl Supervisor {
    pub fn spawn(config: WorkerConfig) -> Self {
        let (messages, inbox) = channel();
        let ready = Arc::new(AtomicBool::new(false));
        let mut actor = Actor {
            config,
            messages: messages.clone(),
            ready: ready.clone(),
            worker: None,
            generation: 0,
            failures: 0,
            restart_at: None,
            running: None,
            waiting: VecDeque::new(),
        };
        let actor = thread::spawn(move || actor.run(&inbox));
        Supervisor { messages, ready, actor: Some(actor) }
    }

    pub fn is_ready(&self) -> bool {
        self.ready.load(Ordering::Acquire)
    }

    /// Runs `reply` exactly once, on the supervisor's thread. `id` must be
    /// unique for the life of the supervisor.
    pub fn submit(&self, id: u64, request: Request, reply: impl FnOnce(Result<Reply, Failure>) + Send + 'static) {
        let deadline = Instant::now() + request.timeout;
        let _ = self.messages.send(Message::Submit(Job { id, request, deadline, reply: Box::new(reply) }));
    }

    pub fn cancel(&self, id: u64) {
        let _ = self.messages.send(Message::Cancel(id));
    }
}

impl Drop for Supervisor {
    fn drop(&mut self) {
        let _ = self.messages.send(Message::Shutdown);
        if let Some(actor) = self.actor.take() {
            let _ = actor.join();
        }
    }
}

struct Worker {
    child: Child,
    /// Feeds a thread that writes stdin, so a worker that stops reading can
    /// never block the actor and its deadlines.
    lines: Sender<Value>,
    /// Set until the worker reports ready.
    ready_by: Option<Instant>,
}

struct Running {
    id: u64,
    kill_at: Instant,
    /// Taken once the caller was answered; the worker may still be busy.
    reply: Option<Callback>,
}

struct Actor {
    config: WorkerConfig,
    messages: Sender<Message>,
    ready: Arc<AtomicBool>,
    worker: Option<Worker>,
    generation: u64,
    failures: u32,
    restart_at: Option<Instant>,
    running: Option<Running>,
    /// Only fills while the worker winds down a cancelled request, or when a
    /// split take finishes behind another.
    waiting: VecDeque<Job>,
}

impl Actor {
    fn run(&mut self, inbox: &Receiver<Message>) {
        self.start();
        loop {
            self.dispatch();
            let message = match self.next_deadline() {
                Some(at) => inbox.recv_timeout(at.saturating_duration_since(Instant::now())),
                None => inbox.recv().map_err(|_| RecvTimeoutError::Disconnected),
            };
            match message {
                Ok(Message::Submit(job)) if self.is_ready() => self.waiting.push_back(job),
                Ok(Message::Submit(job)) => (job.reply)(Err(Failure::Unavailable)),
                Ok(Message::Cancel(id)) => self.cancel(id),
                Ok(Message::Line { generation, value }) if generation == self.generation => self.receive(&value),
                Ok(Message::Lost { generation, reason }) if generation == self.generation => self.lose(&reason),
                Ok(Message::Line { .. } | Message::Lost { .. }) => {} // from a worker already replaced
                Err(RecvTimeoutError::Timeout) => {}
                Ok(Message::Shutdown) | Err(RecvTimeoutError::Disconnected) => break,
            }
            self.expire(Instant::now());
        }
        self.shut_down();
    }

    fn is_ready(&self) -> bool {
        self.worker.as_ref().is_some_and(|worker| worker.ready_by.is_none())
    }

    fn start(&mut self) {
        self.restart_at = None;
        self.generation += 1;
        let generation = self.generation;
        let spawned = Command::new(&self.config.program)
            .args(&self.config.args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .process_group(0)
            .spawn();
        let mut child = match spawned {
            Ok(child) => child,
            Err(error) => return self.lose(&format!("spawn failed: {error}")),
        };

        let (Some(mut stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
            unreachable!("both pipes were requested");
        };
        let (lines, outbox) = channel::<Value>();
        thread::spawn(move || {
            // Ends when the actor drops `lines` or the worker is gone;
            // closing stdin also tells the worker to exit.
            for value in outbox {
                if writeln!(stdin, "{value}").and_then(|()| stdin.flush()).is_err() {
                    break;
                }
            }
        });
        let messages = self.messages.clone();
        thread::spawn(move || {
            let mut stdout = BufReader::new(stdout);
            let reason = loop {
                match read_line(&mut stdout) {
                    Ok(value) => {
                        if messages.send(Message::Line { generation, value }).is_err() {
                            return;
                        }
                    }
                    Err(reason) => break reason,
                }
            };
            let _ = messages.send(Message::Lost { generation, reason });
        });
        self.worker = Some(Worker { child, lines, ready_by: Some(Instant::now() + self.config.startup) });
    }

    fn dispatch(&mut self) {
        if self.running.is_some() {
            return;
        }
        let Some(worker) = &self.worker else { return };
        let Some(job) = self.waiting.pop_front() else { return };
        // `expire` already dropped jobs past their deadline.
        let left = job.deadline.saturating_duration_since(Instant::now()).max(Duration::from_millis(1));
        let _ = worker.lines.send(json!({
            "op": "generate", "id": job.id.to_string(),
            "system": job.request.system, "user": job.request.user, "draft_text": job.request.draft_text,
            "max_tokens": job.request.max_tokens, "deadline_ms": left.as_millis() as u64,
        }));
        self.running =
            Some(Running { id: job.id, kill_at: job.deadline + self.config.grace, reply: Some(job.reply) });
    }

    fn cancel(&mut self, id: u64) {
        if let Some(index) = self.waiting.iter().position(|job| job.id == id) {
            if let Some(job) = self.waiting.remove(index) {
                (job.reply)(Err(Failure::Cancelled));
            }
            return;
        }
        let Some(running) = self.running.as_mut().filter(|running| running.id == id) else { return };
        let Some(reply) = running.reply.take() else { return };
        running.kill_at = running.kill_at.min(Instant::now() + self.config.grace);
        if let Some(worker) = &self.worker {
            let _ = worker.lines.send(json!({"op": "cancel", "id": id.to_string()}));
        }
        reply(Err(Failure::Cancelled));
    }

    fn receive(&mut self, value: &Value) {
        if self.worker.is_none() {
            return;
        }
        let text = |key: &str| value[key].as_str().unwrap_or_default();
        match text("event") {
            "ready" if value["protocol"] == PROTOCOL => {
                if let Some(worker) = &mut self.worker {
                    worker.ready_by = None;
                }
                self.ready.store(true, Ordering::Release);
                eprintln!("velora-core: cleanup worker ready (pid {})", value["pid"]);
            }
            "ready" => self.lose(&format!("unsupported worker protocol {}", value["protocol"])),
            "fatal" => self.lose(&format!("worker reported: {}", text("error"))),
            "result" => {
                let result = match text("status") {
                    "eos" => Ok(Reply {
                        text: prompt::restore(text("text")),
                        model_ms: value["elapsed_ms"].as_f64().unwrap_or(0.0) as u64,
                    }),
                    status => Err(Failure::Unfinished(status.to_owned())),
                };
                self.settle(value, result);
            }
            "error" => self.settle(value, Err(Failure::Unfinished(text("error").to_owned()))),
            _ => {} // cancel_ack, pong
        }
    }

    /// Ends the running request. The worker leaves the id out of errors for
    /// frames it could not read; only one request runs, so that one is meant.
    fn settle(&mut self, value: &Value, result: Result<Reply, Failure>) {
        let ours = |running: &Running| value["id"].as_str().is_none_or(|id| id == running.id.to_string());
        if !self.running.as_ref().is_some_and(ours) {
            return;
        }
        self.failures = 0;
        if let Some(reply) = self.running.take().and_then(|running| running.reply) {
            reply(result);
        }
    }

    /// The worker is gone or no longer trusted: kill what is left, answer
    /// everyone, and plan the restart.
    fn lose(&mut self, reason: &str) {
        // Advance generation first so any delayed EOF or ready line from the
        // worker we are tearing down cannot double-count this failure.
        self.generation = self.generation.wrapping_add(1);
        self.ready.store(false, Ordering::Release);
        if let Some(mut worker) = self.worker.take() {
            kill_group(&mut worker.child);
        }
        self.failures += 1;
        if self.failures < MAX_FAILURES {
            let delay = self.config.backoff.saturating_mul(1 << (self.failures - 1)).min(MAX_BACKOFF);
            self.restart_at = Some(Instant::now() + delay);
            eprintln!("velora-core: cleanup worker lost ({reason}); restarting in {delay:?}");
        } else {
            eprintln!("velora-core: cleanup worker lost ({reason}); giving up after {MAX_FAILURES} failures");
        }

        if let Some(reply) = self.running.take().and_then(|running| running.reply) {
            reply(Err(Failure::WorkerLost(reason.to_owned())));
        }
        for job in self.waiting.drain(..) {
            (job.reply)(Err(Failure::Unavailable));
        }
    }

    fn next_deadline(&self) -> Option<Instant> {
        let ready_by = self.worker.as_ref().and_then(|worker| worker.ready_by);
        let kill_at = self.running.as_ref().map(|running| running.kill_at);
        let waiting = self.waiting.iter().map(|job| job.deadline).min();
        [ready_by, kill_at, waiting, self.restart_at].into_iter().flatten().min()
    }

    fn expire(&mut self, now: Instant) {
        if self.worker.as_ref().and_then(|worker| worker.ready_by).is_some_and(|at| at <= now) {
            self.lose("not ready in time");
        }
        if self.running.as_ref().is_some_and(|running| running.kill_at <= now) {
            self.lose("request deadline passed without an answer");
        }
        while let Some(index) = self.waiting.iter().position(|job| job.deadline <= now) {
            if let Some(job) = self.waiting.remove(index) {
                (job.reply)(Err(Failure::Unfinished("deadline".into())));
            }
        }
        if self.restart_at.is_some_and(|at| at <= now) {
            self.start();
        }
    }

    fn shut_down(&mut self) {
        self.ready.store(false, Ordering::Release);
        if let Some(reply) = self.running.take().and_then(|running| running.reply) {
            reply(Err(Failure::Cancelled));
        }
        for job in self.waiting.drain(..) {
            (job.reply)(Err(Failure::Cancelled));
        }
        let Some(Worker { mut child, lines, .. }) = self.worker.take() else { return };
        let _ = lines.send(json!({"op": "shutdown"}));
        drop(lines);
        // The app kills an engine two seconds after SIGTERM; leave in one.
        let give_up = Instant::now() + Duration::from_secs(1);
        while Instant::now() < give_up && matches!(child.try_wait(), Ok(None)) {
            thread::sleep(Duration::from_millis(5));
        }
        if matches!(child.try_wait(), Ok(None)) {
            kill_group(&mut child);
        }
    }
}

fn read_line(reader: &mut impl BufRead) -> Result<Value, String> {
    let mut line = Vec::new();
    let read = reader.by_ref().take(MAX_LINE + 1).read_until(b'\n', &mut line);
    match read {
        Err(error) => Err(format!("stdout failed: {error}")),
        Ok(_) if line.last() == Some(&b'\n') => {
            serde_json::from_slice(&line).map_err(|error| format!("invalid worker output: {error}"))
        }
        Ok(count) if count as u64 > MAX_LINE => Err("worker line exceeds 1 MiB".into()),
        Ok(_) => Err("exited".into()),
    }
}

/// SIGKILLs a child started in its own process group, with any children of
/// its own, and reaps it. The child must not have been waited for yet: until
/// then its pid, and so the group id, cannot belong to anyone else.
pub(crate) fn kill_group(child: &mut Child) {
    // SAFETY: `killpg` takes plain integers.
    unsafe { libc::killpg(child.id() as libc::pid_t, libc::SIGKILL) };
    let _ = child.wait();
}
