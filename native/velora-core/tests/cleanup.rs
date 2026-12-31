//! The cleanup supervisor against a fake worker that crashes, hangs and
//! babbles on request.

use std::path::Path;
use std::sync::mpsc::{Receiver, channel};
use std::thread::sleep;
use std::time::{Duration, Instant};
use velora_core::cleanup::{Failure, Reply, Request, Supervisor, WorkerConfig};

type Answer = Result<Reply, Failure>;

fn config(args: &[&str]) -> WorkerConfig {
    let script = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_worker.sh");
    WorkerConfig {
        program: "/bin/sh".into(),
        args: [script].iter().chain(args).map(|arg| (*arg).to_owned()).collect(),
        startup: Duration::from_secs(5),
        grace: Duration::from_millis(150),
        backoff: Duration::from_millis(20),
    }
}

fn ready(config: WorkerConfig) -> Supervisor {
    let supervisor = Supervisor::spawn(config);
    wait_ready(&supervisor);
    supervisor
}

fn wait_ready(supervisor: &Supervisor) {
    eventually("the worker is ready", || supervisor.is_ready());
}

fn eventually(what: &str, done: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !done() {
        assert!(Instant::now() < deadline, "timed out: {what}");
        sleep(Duration::from_millis(5));
    }
}

fn submit(supervisor: &Supervisor, id: u64, words: &str, timeout_ms: u64) -> Receiver<Answer> {
    let (done, answer) = channel();
    let request = Request {
        system: "s".into(),
        user: "u".into(),
        draft_text: words.into(),
        max_tokens: 96,
        timeout: Duration::from_millis(timeout_ms),
    };
    supervisor.submit(id, request, move |result| done.send(result).unwrap());
    answer
}

fn answer(pending: &Receiver<Answer>) -> Answer {
    pending.recv_timeout(Duration::from_secs(5)).expect("every request is answered")
}

fn ask(supervisor: &Supervisor, id: u64, words: &str) -> Answer {
    answer(&submit(supervisor, id, words, 2_000))
}

fn process_exists(pid: u64) -> bool {
    unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
}

#[test]
fn one_worker_serves_requests_in_turn_and_exits_cleanly() {
    let marker = std::env::temp_dir().join(format!("velora-core-clean-{}", std::process::id()));
    let _ = std::fs::remove_file(&marker);
    let supervisor = ready(config(&["ready", marker.to_str().unwrap()]));
    let first = submit(&supervisor, 1, "hello", 2_000);
    let second = submit(&supervisor, 2, "again", 2_000);
    let first = answer(&first).unwrap();
    assert_eq!(first.text, "hello.", "an answer with another id is not ours");
    assert_eq!(answer(&second).unwrap().model_ms, first.model_ms, "the same process answered");

    drop(supervisor);
    assert!(Path::new(&marker).exists(), "the worker was asked to shut down");
    assert!(!process_exists(first.model_ms));
    std::fs::remove_file(marker).unwrap();
}

#[test]
fn a_crash_loses_one_request_and_the_next_worker_serves() {
    let supervisor = ready(config(&["ready"]));
    let before = ask(&supervisor, 1, "one").unwrap().model_ms;
    assert!(matches!(ask(&supervisor, 2, "please crash"), Err(Failure::WorkerLost(_))));
    assert_eq!(ask(&supervisor, 3, "too soon"), Err(Failure::Unavailable), "nobody waits for a reload");
    wait_ready(&supervisor);
    assert_ne!(ask(&supervisor, 4, "two").unwrap().model_ms, before);
}

#[test]
fn a_worker_that_dies_while_idle_is_replaced() {
    let supervisor = ready(config(&["ready"]));
    let pid = ask(&supervisor, 1, "one").unwrap().model_ms;
    unsafe { libc::kill(pid as libc::pid_t, libc::SIGKILL) };
    eventually("the loss is noticed", || !supervisor.is_ready());
    wait_ready(&supervisor);
    assert_ne!(ask(&supervisor, 2, "two").unwrap().model_ms, pid);
}

#[test]
fn a_hung_worker_is_killed_after_its_deadline() {
    let supervisor = ready(config(&["ready"]));
    let pid = ask(&supervisor, 1, "one").unwrap().model_ms;
    let started = Instant::now();
    let hung = answer(&submit(&supervisor, 2, "please hang", 100));
    assert!(matches!(hung, Err(Failure::WorkerLost(_))), "{hung:?}");
    let waited = started.elapsed();
    assert!((Duration::from_millis(240)..Duration::from_secs(2)).contains(&waited), "{waited:?}");
    assert!(!process_exists(pid), "a worker that ignores SIGTERM is still gone");
    wait_ready(&supervisor);
    assert!(ask(&supervisor, 3, "two").is_ok());
}

#[test]
fn cancel_answers_at_once_and_keeps_a_worker_that_yields() {
    let supervisor = ready(config(&["ready"]));
    let pid = ask(&supervisor, 1, "one").unwrap().model_ms;
    let busy = submit(&supervisor, 2, "please wait", 5_000);
    let queued = submit(&supervisor, 3, "never sent", 5_000);
    let next = submit(&supervisor, 4, "next", 5_000);
    supervisor.cancel(3);
    assert_eq!(answer(&queued), Err(Failure::Cancelled));
    supervisor.cancel(2);
    supervisor.cancel(2);
    assert_eq!(answer(&busy), Err(Failure::Cancelled));
    let next = answer(&next).unwrap();
    assert_eq!((next.text.as_str(), next.model_ms), ("next.", pid), "same worker, right answer");
    supervisor.cancel(4);
    assert!(ask(&supervisor, 5, "late cancels are harmless").is_ok());
}

#[test]
fn cancel_replaces_a_worker_that_does_not_yield() {
    let supervisor = ready(config(&["ready"]));
    let pid = ask(&supervisor, 1, "one").unwrap().model_ms;
    let busy = submit(&supervisor, 2, "please hang", 60_000);
    supervisor.cancel(2);
    assert_eq!(answer(&busy), Err(Failure::Cancelled));
    eventually("the grace runs out", || !process_exists(pid));
    wait_ready(&supervisor);
    assert!(ask(&supervisor, 3, "two").is_ok());
}

#[test]
fn a_waiting_request_keeps_its_own_deadline() {
    let supervisor = ready(config(&["ready"]));
    let busy = submit(&supervisor, 1, "please wait", 5_000);
    let waiting = submit(&supervisor, 2, "impatient", 50);
    assert_eq!(answer(&waiting), Err(Failure::Unfinished("deadline".into())));
    supervisor.cancel(1);
    assert_eq!(answer(&busy), Err(Failure::Cancelled));
}

#[test]
fn refusals_are_not_crashes_and_garbage_is() {
    let supervisor = ready(config(&["ready"]));
    let pid = ask(&supervisor, 1, "one").unwrap().model_ms;
    assert_eq!(ask(&supervisor, 2, "please fail"), Err(Failure::Unfinished("invalid user".into())));
    assert_eq!(ask(&supervisor, 3, "please stop short"), Err(Failure::Unfinished("length".into())));
    assert_eq!(ask(&supervisor, 4, "two").unwrap().model_ms, pid);
    assert!(matches!(ask(&supervisor, 5, "please babble"), Err(Failure::WorkerLost(_))));
}

#[test]
fn a_worker_that_cannot_start_never_blocks_a_request() {
    let mut slow = config(&["never-ready"]);
    slow.startup = Duration::from_millis(50);
    let mut missing = config(&[]);
    missing.program = "/nonexistent/worker".into();
    for config in [slow, missing, config(&["fatal"]), config(&["wrong-protocol"])] {
        let supervisor = Supervisor::spawn(config);
        for id in 0..20 {
            assert_eq!(ask(&supervisor, id, "hello"), Err(Failure::Unavailable));
            sleep(Duration::from_millis(5));
        }
        assert!(!supervisor.is_ready());
    }
}

#[test]
fn dropping_the_supervisor_answers_and_kills_a_busy_worker() {
    let supervisor = ready(config(&["ready"]));
    let pid = ask(&supervisor, 1, "one").unwrap().model_ms;
    let busy = submit(&supervisor, 2, "please hang", 60_000);
    drop(supervisor);
    assert_eq!(answer(&busy), Err(Failure::Cancelled));
    assert!(!process_exists(pid));
}
