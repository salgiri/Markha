//! One supervised rclone process.

use std::collections::{HashSet, VecDeque};
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, Command};
use tokio::time::{Instant, timeout};
use tokio_util::sync::CancellationToken;

use super::log::{FileError, LogEvent, Stats, Transfer, parse_line};

/// Most error messages kept per run: enough to classify, bounded for a
/// multi-hour run that fails on every file.
const MAX_ERROR_LINES: usize = 2_000;
/// Most transfers kept per run (the newest win), for the activity history.
const MAX_TRANSFERS: usize = 2_000;

#[derive(Clone, Debug, PartialEq)]
pub enum Ended {
    /// rclone exited by itself with this code (-1 when killed by a signal).
    Exited(i32),
    /// We stopped it on request (pause, quit, removal). Not a failure.
    Cancelled,
    /// It printed nothing for too long and we stopped it.
    TimedOut,
    FailedToStart(String),
}

#[derive(Clone, Debug, PartialEq)]
pub struct RunOutcome {
    pub ended: Ended,
    /// One entry per path, first message wins, in order of appearance.
    pub file_errors: Vec<FileError>,
    /// Every error, notice and critical message, redacted.
    pub error_lines: Vec<String>,
    pub transfers: Vec<Transfer>,
    pub last_stats: Option<Stats>,
}

impl RunOutcome {
    pub fn exit_code(&self) -> Option<i32> {
        match self.ended {
            Ended::Exited(code) => Some(code),
            _ => None,
        }
    }

    pub fn error_text(&self) -> String {
        self.error_lines.join("\n")
    }

    fn new(ended: Ended) -> RunOutcome {
        RunOutcome {
            ended,
            file_errors: Vec::new(),
            error_lines: Vec::new(),
            transfers: Vec::new(),
            last_stats: None,
        }
    }
}

/// Run rclone with `args` until it exits, `cancel` fires, or it stays silent
/// for `inactivity`. `on_stats` sees every progress update.
pub async fn run(
    rclone: &Path,
    args: &[String],
    cancel: CancellationToken,
    inactivity: Duration,
    mut on_stats: impl FnMut(&Stats) + Send,
) -> RunOutcome {
    if cancel.is_cancelled() {
        return RunOutcome::new(Ended::Cancelled);
    }
    let mut child = match Command::new(rclone)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(c) => c,
        Err(e) => return RunOutcome::new(Ended::FailedToStart(e.to_string())),
    };
    let Some(stderr) = child.stderr.take() else {
        terminate(&mut child).await;
        return RunOutcome::new(Ended::FailedToStart("no stderr pipe".into()));
    };

    let mut reader = BufReader::new(stderr);
    let mut buf = Vec::with_capacity(4096);
    let mut acc = Accumulator::default();
    let mut deadline = Instant::now() + inactivity;

    let ended = loop {
        tokio::select! {
            biased;
            _ = cancel.cancelled() => {
                terminate(&mut child).await;
                break Ended::Cancelled;
            }
            _ = tokio::time::sleep_until(deadline) => {
                tracing::error!(seconds = inactivity.as_secs(), "rclone silent too long; stopping it");
                terminate(&mut child).await;
                break Ended::TimedOut;
            }
            read = reader.read_until(b'\n', &mut buf) => {
                match read {
                    Ok(0) | Err(_) => {
                        let code = child.wait().await.ok().and_then(|s| s.code()).unwrap_or(-1);
                        break Ended::Exited(code);
                    }
                    Ok(_) => {
                        deadline = Instant::now() + inactivity;
                        let line = String::from_utf8_lossy(&buf).into_owned();
                        buf.clear();
                        if let Some(event) = parse_line(&line) {
                            if let LogEvent::Stats(s) = &event {
                                on_stats(s);
                            }
                            acc.add(event);
                        }
                    }
                }
            }
        }
    };
    acc.finish(ended)
}

#[derive(Default)]
struct Accumulator {
    file_errors: Vec<FileError>,
    seen_paths: HashSet<String>,
    error_lines: Vec<String>,
    transfers: VecDeque<Transfer>,
    last_stats: Option<Stats>,
}

impl Accumulator {
    fn add(&mut self, event: LogEvent) {
        match event {
            LogEvent::FileError(e) => {
                tracing::warn!(path = %e.path, message = %e.message, "rclone file error");
                self.push_error(format!("{}: {}", e.path, e.message));
                if self.seen_paths.insert(e.path.clone()) {
                    self.file_errors.push(e);
                }
            }
            LogEvent::Transfer(t) => {
                tracing::debug!(path = %t.path, action = %t.action, "rclone transfer");
                if self.transfers.len() == MAX_TRANSFERS {
                    self.transfers.pop_front();
                }
                self.transfers.push_back(t);
            }
            LogEvent::Stats(s) => self.last_stats = Some(s),
            LogEvent::Message { level, text } => {
                if matches!(level.as_str(), "error" | "notice" | "critical" | "raw") {
                    tracing::info!(%level, %text, "rclone");
                    self.push_error(text);
                } else {
                    tracing::debug!(%level, %text, "rclone");
                }
            }
        }
    }

    fn push_error(&mut self, line: String) {
        if self.error_lines.len() < MAX_ERROR_LINES {
            self.error_lines.push(line);
        }
    }

    fn finish(self, ended: Ended) -> RunOutcome {
        RunOutcome {
            ended,
            file_errors: self.file_errors,
            error_lines: self.error_lines,
            transfers: self.transfers.into(),
            last_stats: self.last_stats,
        }
    }
}

/// SIGTERM, up to 5 s to exit cleanly (rclone releases its lock and writes
/// listings), then SIGKILL.
async fn terminate(child: &mut Child) {
    #[cfg(unix)]
    if let Some(pid) = child.id() {
        crate::sys::send_sigterm(pid);
        if timeout(Duration::from_secs(5), child.wait()).await.is_ok() {
            return;
        }
        tracing::warn!(pid, "rclone ignored SIGTERM; killing it");
    }
    let _ = child.start_kill();
    let _ = timeout(Duration::from_secs(2), child.wait()).await;
}
