//! Speech recognition behind one trait, so a decoder can be plugged in
//! without touching the protocol or the state machine.
//!
//! Phase 1 ships `CommandStt`, which runs any program that reads PCM on stdin
//! and prints the words. The transcribe.cpp worker is the next backend.

use crate::cleanup::kill_group;
use crate::dictation::{Context, TakeId};
use crate::protocol::pcm_bytes;
use std::io::{Read, Write};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{RecvTimeoutError, Sender, channel};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

/// Set when the user gives up on a take. A decode checks it as it goes.
#[derive(Debug, Clone, Default)]
pub struct CancelToken(Arc<AtomicBool>);

impl CancelToken {
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }

    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::Acquire)
    }
}

/// One decoder, driven from one thread, one take at a time.
pub trait SttBackend: Send + 'static {
    fn model_id(&self) -> &str;

    /// Starts a take and forgets any earlier one, finished or not.
    fn begin(&mut self, context: &Context);

    /// Takes 16 kHz mono samples as they are recorded. Returns the words so
    /// far when they changed and the backend can tell.
    fn feed(&mut self, pcm: &[f32]) -> Option<String>;

    /// Returns the take's words. Must give up soon after `cancel` is set and
    /// by `timeout`.
    fn finish(&mut self, cancel: &CancelToken, timeout: Duration) -> Result<String, String>;
}

pub enum Job {
    Begin { cancel: CancelToken, context: Context },
    Feed { take: TakeId, cancel: CancelToken, pcm: Vec<f32> },
    Finish { take: TakeId, cancel: CancelToken, timeout: Duration },
}

pub enum Heard {
    Partial { take: TakeId, text: String },
    Finished { take: TakeId, result: Result<String, String> },
}

/// The backend on its own thread. Jobs queue, so audio for a take that starts
/// while another decodes simply waits its turn.
pub struct Runner {
    jobs: Option<Sender<Job>>,
    thread: Option<JoinHandle<()>>,
}

impl Runner {
    pub fn spawn(mut backend: Box<dyn SttBackend>, heard: impl Fn(Heard) + Send + 'static) -> Self {
        let (jobs, inbox) = channel();
        let thread = thread::spawn(move || {
            for job in inbox {
                match job {
                    Job::Begin { cancel, .. } | Job::Feed { cancel, .. } | Job::Finish { cancel, .. }
                        if cancel.is_cancelled() => {}
                    Job::Begin { context, .. } => backend.begin(&context),
                    Job::Feed { take, pcm, .. } => {
                        if let Some(text) = backend.feed(&pcm) {
                            heard(Heard::Partial { take, text });
                        }
                    }
                    Job::Finish { take, cancel, timeout } => {
                        let result = backend.finish(&cancel, timeout);
                        heard(Heard::Finished { take, result });
                    }
                }
            }
        });
        Runner { jobs: Some(jobs), thread: Some(thread) }
    }

    pub fn send(&self, job: Job) {
        if let Some(jobs) = &self.jobs {
            let _ = jobs.send(job);
        }
    }
}

/// Waits for the backend, so nothing it started outlives the daemon. Cancel
/// the takes first; a decode notices within moments.
impl Drop for Runner {
    fn drop(&mut self) {
        self.jobs = None;
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

/// Runs a shell command per take: 16 kHz mono Float32 LE on stdin, the words
/// on stdout, exit 0.
pub struct CommandStt {
    command: String,
    model_id: String,
    pcm: Vec<f32>,
}

impl CommandStt {
    pub fn new(command: String, model_id: String) -> Self {
        CommandStt { command, model_id, pcm: Vec::new() }
    }
}

impl SttBackend for CommandStt {
    fn model_id(&self) -> &str {
        &self.model_id
    }

    fn begin(&mut self, _context: &Context) {
        self.pcm.clear();
    }

    fn feed(&mut self, pcm: &[f32]) -> Option<String> {
        self.pcm.extend_from_slice(pcm);
        None
    }

    fn finish(&mut self, cancel: &CancelToken, timeout: Duration) -> Result<String, String> {
        let pcm = std::mem::take(&mut self.pcm);
        if pcm.is_empty() {
            return Ok(String::new());
        }
        let mut child = Command::new("/bin/sh")
            .args(["-c", &self.command])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .process_group(0)
            .spawn()
            .map_err(|error| format!("could not start the speech command: {error}"))?;
        let (Some(mut stdin), Some(mut stdout)) = (child.stdin.take(), child.stdout.take()) else {
            unreachable!("both pipes were requested");
        };
        // A command may stop reading early; its exit status is the verdict.
        thread::spawn(move || stdin.write_all(&pcm_bytes(&pcm)));
        let (done, output) = channel();
        thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = done.send(stdout.read_to_end(&mut bytes).map(|_| bytes));
        });

        let deadline = Instant::now() + timeout;
        let bytes = loop {
            match output.recv_timeout(Duration::from_millis(20)) {
                Ok(Ok(bytes)) => break bytes,
                Err(RecvTimeoutError::Timeout) if cancel.is_cancelled() => {
                    kill_group(&mut child);
                    return Err("cancelled".into());
                }
                Err(RecvTimeoutError::Timeout) if Instant::now() < deadline => {}
                Err(RecvTimeoutError::Timeout) => {
                    kill_group(&mut child);
                    return Err(format!("the speech command took longer than {timeout:?}"));
                }
                Ok(Err(_)) | Err(RecvTimeoutError::Disconnected) => {
                    kill_group(&mut child);
                    return Err("the speech command's output could not be read".into());
                }
            }
        };

        // Its output is closed, so it is done or about to be.
        let status = child.wait().map_err(|error| error.to_string())?;
        if !status.success() {
            return Err(format!("the speech command failed ({status})"));
        }
        String::from_utf8(bytes).map_err(|_| "the speech command printed invalid UTF-8".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode(command: &str, samples: usize, cancel: &CancelToken, timeout: Duration) -> Result<String, String> {
        let mut stt = CommandStt::new(command.into(), "test".into());
        stt.feed(&[9.0; 8]);
        stt.begin(&Context::new());
        stt.feed(&vec![0.0; samples]);
        stt.finish(cancel, timeout)
    }

    #[test]
    fn a_command_gets_the_takes_pcm_and_its_output_is_the_words() {
        let token = CancelToken::default();
        let long = Duration::from_secs(10);
        // 40,000 samples overflow a pipe buffer, so writing must not block.
        assert_eq!(decode("wc -c | tr -d ' \\n'", 40_000, &token, long), Ok("160000".into()));
        assert_eq!(decode("echo unheard", 0, &token, long), Ok(String::new()));
        assert_eq!(decode("echo early", 40_000, &token, long), Ok("early\n".into()));
        assert!(decode("cat >/dev/null; exit 3", 4, &token, long).unwrap_err().contains("exit status: 3"));
        assert!(decode("printf '\\377'", 4, &token, long).is_err());
    }

    #[test]
    fn a_stuck_command_ends_on_timeout_and_on_cancel() {
        let started = Instant::now();
        let token = CancelToken::default();
        assert!(decode("sleep 30", 4, &token, Duration::from_millis(80)).unwrap_err().contains("longer than"));
        token.cancel();
        assert_eq!(decode("sleep 30", 4, &token, Duration::from_secs(30)), Err("cancelled".into()));
        assert!(started.elapsed() < Duration::from_secs(5));
    }
}
