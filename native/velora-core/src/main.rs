use std::path::PathBuf;
use std::process::ExitCode;
use std::thread;
use std::time::Duration;
use velora_core::cleanup::WorkerConfig;
use velora_core::server::{Config, Input, Server};
use velora_core::stt::{CommandStt, SttBackend};

const USAGE: &str = "\
usage: velora-core [options]
  --socket PATH            default: $VELORA_HOME/engine.sock, else ~/.velora/engine.sock
  --parent-pid PID         exit when this process is gone and no client is connected
  --stt-command COMMAND    shell command: 16 kHz mono Float32 LE on stdin, words on stdout
  --stt-model NAME         the model name the app shows (default: command)
  --cleanup-worker PATH    velora-cleanup-native binary
  --cleanup-model PATH     its GGUF weights
  --cleanup-sha256 HEX     the weights' SHA-256
  --max-recording-s SECS   default: 3600";

fn main() -> ExitCode {
    let signals = block_signals();
    let config = match parse(std::env::args().skip(1)) {
        Ok(Some(config)) => config,
        Ok(None) => {
            println!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        Err(message) => {
            eprintln!("velora-core: {message}\n{USAGE}");
            return ExitCode::from(2);
        }
    };

    let socket = config.socket.clone();
    let server = match Server::bind(config) {
        Ok(server) => server,
        Err(error) => {
            eprintln!("velora-core: {}: {error}", socket.display());
            return ExitCode::FAILURE;
        }
    };
    let inputs = server.inputs();
    thread::spawn(move || {
        let mut signal = 0;
        // SAFETY: both pointers are to live, initialized values.
        unsafe { libc::sigwait(&signals, &mut signal) };
        let _ = inputs.send(Input::Shutdown);
    });
    eprintln!("velora-core: listening on {}", socket.display());
    server.run();
    ExitCode::SUCCESS
}

/// Holds SIGINT and SIGTERM for the `sigwait` thread. Runs before any thread
/// starts, since threads inherit the mask.
fn block_signals() -> libc::sigset_t {
    // SAFETY: `sigemptyset` initializes the set before anything reads it.
    unsafe {
        let mut signals = std::mem::zeroed();
        libc::sigemptyset(&mut signals);
        libc::sigaddset(&mut signals, libc::SIGINT);
        libc::sigaddset(&mut signals, libc::SIGTERM);
        libc::pthread_sigmask(libc::SIG_BLOCK, &signals, std::ptr::null_mut());
        signals
    }
}

/// `None` asks for the usage text.
fn parse(mut args: impl Iterator<Item = String>) -> Result<Option<Config>, String> {
    let (mut socket, mut parent_pid, mut max_recording) = (None, None, 3_600.0);
    let (mut stt_command, mut stt_model) = (None, "command".to_owned());
    let (mut worker, mut model, mut sha256) = (None, None, None);

    while let Some(flag) = args.next() {
        if flag == "--help" || flag == "-h" {
            return Ok(None);
        }
        let mut value = || args.next().ok_or(format!("{flag} needs a value"));
        match flag.as_str() {
            "--socket" => socket = Some(PathBuf::from(value()?)),
            "--parent-pid" => parent_pid = Some(number(&flag, &value()?)?),
            "--stt-command" => stt_command = Some(value()?),
            "--stt-model" => stt_model = value()?,
            "--cleanup-worker" => worker = Some(PathBuf::from(value()?)),
            "--cleanup-model" => model = Some(value()?),
            "--cleanup-sha256" => sha256 = Some(value()?),
            "--max-recording-s" => max_recording = number::<f64>(&flag, &value()?)?,
            _ => return Err(format!("unknown option {flag}")),
        }
    }

    if !(1.0..=86_400.0).contains(&max_recording) {
        return Err("--max-recording-s must be between 1 and 86400".into());
    }
    let cleanup = match (worker, model, sha256) {
        (Some(worker), Some(model), Some(sha256)) => {
            let name = PathBuf::from(&model).file_stem().unwrap_or_default().to_string_lossy().into_owned();
            Some((WorkerConfig::production(worker, &model, &sha256), name))
        }
        (None, None, None) => None,
        _ => return Err("--cleanup-worker, --cleanup-model and --cleanup-sha256 go together".into()),
    };
    Ok(Some(Config {
        socket: socket.or_else(default_socket).ok_or("set --socket: there is no home directory")?,
        parent_pid,
        stt: stt_command
            .map(|command| Box::new(CommandStt::new(command, stt_model)) as Box<dyn SttBackend>),
        cleanup,
        max_recording: Duration::from_secs_f64(max_recording),
    }))
}

fn number<T: std::str::FromStr>(flag: &str, value: &str) -> Result<T, String> {
    value.parse().map_err(|_| format!("{flag}: {value:?} is not a number"))
}

fn default_socket() -> Option<PathBuf> {
    let home = std::env::var_os("VELORA_HOME").map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".velora")))?;
    Some(home.join("engine.sock"))
}
