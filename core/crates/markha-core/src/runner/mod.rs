//! One cloud's runtime: an actor that owns the profile, its skipped files and
//! its sync state machine, and runs at most one rclone at a time.
//!
//! The interface talks to it only through [`Command`]s and reads it only
//! through [`Snapshot`]s, so there is no shared mutable state to lock. The
//! compiler enforces what v1 needed a page of locking rules for.

mod commands;
mod recovery;
mod state;
mod task;

use std::time::Duration;

use tokio::sync::{mpsc, oneshot, watch};
use tokio::time::Instant;

use crate::config::Profile;
use crate::env::Env;
use crate::rclone::{RunOutcome, Stats};
use crate::status::{Event, Snapshot};

use state::Runner;

/// What the interface can ask of a cloud.
#[derive(Debug)]
pub enum Command {
    /// A person asked to sync now: ignores the failure cool-off and grants a
    /// fresh retry budget. `resync` rebuilds both listings.
    SyncNow {
        resync: bool,
    },
    /// The folder watcher saw a local change. Automatic, so subject to the
    /// cool-off, and debounced here.
    LocalChange,
    /// Pause until a time (Unix seconds), or until resumed.
    Pause {
        until_epoch: Option<f64>,
    },
    Resume,
    /// Put skipped files back in play (`None` = all of them) and re-check.
    RetrySkipped {
        paths: Option<Vec<String>>,
    },
    /// Drop skipped entries whose file no longer exists.
    ForgetMissingSkipped,
    /// New settings from the interface. Runtime fields (pause state, last
    /// sync time) stay as the runner has them.
    UpdateProfile(Box<Profile>),
    /// Stop for good: cancel any run and refuse new ones.
    Stop(oneshot::Sender<()>),
}

/// Durations the state machine waits for. Tests shrink them.
#[derive(Clone, Debug)]
pub struct Timing {
    /// Delay before the first sync after start, when one is due.
    pub startup_delay: Duration,
    /// Silence after which a run counts as wedged.
    pub inactivity: Duration,
    /// Transient provider errors retry after `step × attempt`.
    pub transient_step: Duration,
    /// Wait after the n-th consecutive failure before trying on our own.
    pub cool_off: fn(u32) -> Duration,
    /// How long `Stop` waits for a running rclone.
    pub stop_deadline: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Timing {
            startup_delay: Duration::from_secs(2),
            inactivity: Duration::from_secs(15 * 60),
            transient_step: Duration::from_secs(20),
            cool_off: crate::failure::cool_off,
            stop_deadline: Duration::from_secs(12),
        }
    }
}

/// The interface's handle on one runner. Cheap to clone.
#[derive(Clone)]
pub struct RunnerHandle {
    pub id: String,
    tx: mpsc::UnboundedSender<Command>,
    snapshot: watch::Receiver<Snapshot>,
}

impl RunnerHandle {
    /// Returns false when the runner has stopped.
    pub fn send(&self, command: Command) -> bool {
        self.tx.send(command).is_ok()
    }

    pub fn snapshot(&self) -> Snapshot {
        self.snapshot.borrow().clone()
    }

    /// Changes as they happen, for an interface that redraws on change.
    pub fn subscribe(&self) -> watch::Receiver<Snapshot> {
        self.snapshot.clone()
    }

    /// Stop and wait until no rclone of this cloud is running.
    pub async fn stop(&self) {
        let (tx, rx) = oneshot::channel();
        if self.tx.send(Command::Stop(tx)).is_ok() {
            let _ = rx.await;
        }
    }
}

/// Start a runner on the current tokio runtime.
pub fn spawn(
    profile: Profile,
    env: Env,
    events: mpsc::UnboundedSender<Event>,
    timing: Timing,
) -> RunnerHandle {
    let (tx, rx) = mpsc::unbounded_channel();
    let runner = Runner::new(profile, env, events, timing);
    let snapshot = runner.subscribe();
    let id = runner.profile_id();
    tokio::spawn(run_loop(runner, rx));
    RunnerHandle { id, tx, snapshot }
}

/// What woke the loop.
enum Wake {
    Command(Option<Command>),
    Stats(Stats),
    Finished(RunOutcome),
    Timer,
}

async fn run_loop(mut runner: Runner, mut rx: mpsc::UnboundedReceiver<Command>) {
    runner.start().await;
    loop {
        let deadline = runner.next_wake();
        let wake = tokio::select! {
            command = rx.recv() => Wake::Command(command),
            wake = state::watch_run(runner.running_mut()) => wake,
            _ = sleep_until_opt(deadline) => Wake::Timer,
        };
        match wake {
            Wake::Command(None) => {
                runner.shutdown().await;
                return;
            }
            Wake::Command(Some(Command::Stop(reply))) => {
                runner.shutdown().await;
                let _ = reply.send(());
                return;
            }
            Wake::Command(Some(command)) => runner.on_command(command).await,
            Wake::Stats(stats) => runner.on_stats(stats),
            Wake::Finished(outcome) => runner.on_run_finished(outcome).await,
            Wake::Timer => runner.on_timer().await,
        }
    }
}

async fn sleep_until_opt(deadline: Option<Instant>) {
    match deadline {
        Some(d) => tokio::time::sleep_until(d).await,
        None => std::future::pending().await,
    }
}

#[cfg(test)]
mod tests;
