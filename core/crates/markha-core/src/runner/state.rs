//! The runner's state and its reactions to commands, timers and finished runs.

use std::path::Path;
use std::time::Duration;

use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

use super::commands::interval_of;
use super::task::RunTask;
use super::{Timing, Wake};
use crate::config::Profile;
use crate::env::{Env, is_executable};
use crate::failure::SyncFailure;
use crate::fsutil::now_epoch;
use crate::notify::NotifyPolicy;
use crate::rclone::{Ended, RunOutcome, Stats};
use crate::skipped::{self, SkippedFile};
use crate::status::{Event, Progress, Snapshot, SyncStatus};
use crate::{deletions, locks};

pub(super) struct Running {
    pub(super) cancel: CancellationToken,
    pub resync: bool,
    join: JoinHandle<RunOutcome>,
    stats: mpsc::UnboundedReceiver<Stats>,
}

/// A request that arrived while a run was in progress.
#[derive(Clone, Copy)]
pub(super) struct Pending {
    resync: bool,
    user: bool,
}

pub(super) struct Runner {
    pub env: Env,
    pub profile: Profile,
    pub timing: Timing,
    pub(super) events: mpsc::UnboundedSender<Event>,
    pub(super) snap: watch::Sender<Snapshot>,
    pub status: SyncStatus,
    pub(super) progress: Option<Progress>,
    pub skipped: Vec<SkippedFile>,
    pub(super) notify: NotifyPolicy,

    // Recovery state. Every counter is bounded and reset by a clean run or a
    // person's action.
    pub needs_resync: bool,
    pub invalid_name_retries: u32,
    pub transient_retries: u32,
    pub filters_resync_attempted: bool,
    pub lock_retry_used: bool,
    pub consecutive_failures: u32,
    pub last_failure_signature: String,
    /// Automatic triggers are dropped until then (the cool-off).
    pub next_auto_after: Option<Instant>,

    pub(super) pending: Option<Pending>,
    pub(super) running: Option<Running>,
    pub(super) stopped: bool,

    // Timers.
    pub(super) next_periodic: Instant,
    pub(super) first_sync_at: Option<Instant>,
    pub retry_at: Option<Instant>,
    pub(super) resume_at: Option<Instant>,
    /// An immediate follow-up run decided by recovery: (when, resync).
    pub followup: Option<(Instant, bool)>,
    pub(super) local_change_at: Option<Instant>,
    /// Watcher events before this are our own writes landing.
    pub(super) local_quiet_until: Instant,
}

impl Runner {
    pub fn new(profile: Profile, env: Env, events: mpsc::UnboundedSender<Event>, timing: Timing) -> Runner {
        let now = Instant::now();
        let snapshot = Snapshot {
            profile: profile.clone(),
            status: SyncStatus::Idle,
            progress: None,
            skipped: Vec::new(),
            next_retry_epoch: None,
        };
        let (snap, _) = watch::channel(snapshot);
        Runner {
            notify: NotifyPolicy::new(&profile.id),
            next_periodic: now + interval_of(&profile),
            env,
            profile,
            timing,
            events,
            snap,
            status: SyncStatus::Idle,
            progress: None,
            skipped: Vec::new(),
            needs_resync: false,
            invalid_name_retries: 0,
            transient_retries: 0,
            filters_resync_attempted: false,
            lock_retry_used: false,
            consecutive_failures: 0,
            last_failure_signature: String::new(),
            next_auto_after: None,
            pending: None,
            running: None,
            stopped: false,
            first_sync_at: None,
            retry_at: None,
            resume_at: None,
            followup: None,
            local_change_at: None,
            local_quiet_until: now,
        }
    }

    pub fn subscribe(&self) -> watch::Receiver<Snapshot> {
        self.snap.subscribe()
    }

    pub fn profile_id(&self) -> String {
        self.profile.id.clone()
    }

    pub fn running_mut(&mut self) -> Option<&mut Running> {
        self.running.as_mut()
    }

    // MARK: lifecycle

    pub async fn start(&mut self) {
        let legacy = self.profile.legacy_quarantine_path(&self.env);
        let skipped_path = self.profile.skipped_path(&self.env);
        if let Err(e) = skipped::migrate_legacy(&legacy, &skipped_path) {
            tracing::error!(error = %e, "could not migrate quarantine.txt");
        }
        self.skipped = skipped::load(&skipped_path);
        // Files held out before a restart are still held out: say so from the start.
        let held = skipped::quarantined(&self.skipped).len();
        let status = match (self.profile.paused, held) {
            (true, _) => SyncStatus::Paused,
            (false, 0) => SyncStatus::Idle,
            (false, n) => SyncStatus::Blocked(n),
        };
        self.set_status(status);

        let now_e = now_epoch();
        if self.profile.paused && self.profile.pause_until_epoch > 0.0 {
            let remaining = self.profile.pause_until_epoch - now_e;
            if remaining <= 0.0 {
                self.resume();
            } else {
                self.resume_at = Some(Instant::now() + Duration::from_secs_f64(remaining));
            }
        }
        // A recent sync makes an immediate full re-list pointless after a
        // quick restart; an old one means sync right away.
        let interval = interval_of(&self.profile).as_secs_f64();
        let since_last = now_e - self.profile.last_sync_epoch;
        let startup = self.timing.startup_delay.as_secs_f64();
        let first = if self.profile.last_sync_epoch > 0.0 && since_last < interval {
            (interval - since_last).max(startup)
        } else {
            startup
        };
        if self.running.is_none() {
            self.first_sync_at = Some(Instant::now() + Duration::from_secs_f64(first));
        }
        tracing::info!(profile = %self.profile.id, first_sync_in = first as u64, "runner started");
    }

    pub async fn shutdown(&mut self) {
        self.stopped = true;
        self.pending = None;
        if let Some(mut running) = self.running.take() {
            running.cancel.cancel();
            if tokio::time::timeout(self.timing.stop_deadline, &mut running.join).await.is_err() {
                tracing::error!(profile = %self.profile.id, "rclone did not stop in time");
                running.join.abort();
            }
            locks::discard_partial_listings(&self.env.bisync_workdir, &self.profile.local_path);
        }
        tracing::info!(profile = %self.profile.id, "runner stopped");
    }

    // MARK: requests

    /// The single entry point for "please sync". `user` requests bypass the
    /// cool-off and reset the retry budgets; automatic ones respect both.
    pub fn request(&mut self, resync: bool, user: bool) {
        if self.stopped {
            return;
        }
        if user {
            self.transient_retries = 0;
            self.invalid_name_retries = 0;
            self.consecutive_failures = 0;
            self.filters_resync_attempted = false;
            self.lock_retry_used = false;
            self.next_auto_after = None;
            self.retry_at = None;
        } else {
            if self.next_auto_after.is_some_and(|t| t > Instant::now()) {
                tracing::info!(profile = %self.profile.id, "automatic request dropped: cooling off");
                return;
            }
            // A local change must never start a full re-baseline; the
            // scheduled recovery run picks the change up anyway.
            if self.needs_resync && !resync {
                tracing::info!(profile = %self.profile.id, "automatic request dropped: re-check pending");
                return;
            }
        }
        if self.running.is_some() {
            let prev = self.pending.unwrap_or(Pending { resync: false, user: false });
            self.pending = Some(Pending { resync: prev.resync || resync, user: prev.user || user });
            return;
        }
        self.start_run(resync);
    }

    /// Launch a run now. Callers have already applied the request gating.
    pub fn start_run(&mut self, resync: bool) {
        if self.stopped || self.running.is_some() {
            return;
        }
        if self.profile.paused {
            self.set_status(SyncStatus::Paused);
            return;
        }
        locks::sweep_dead_locks(&self.env.bisync_workdir);

        let local = Path::new(&self.profile.local_path);
        if !local.is_dir() {
            if self.profile.last_sync_epoch > 0.0 {
                self.fail(SyncFailure::LocalFolderMissing);
                return;
            }
            if let Err(e) = std::fs::create_dir_all(local) {
                self.fail(SyncFailure::Other(format!("Can't create the folder: {e}")));
                return;
            }
        }
        if self.env.rclone.components().count() > 1 && !is_executable(&self.env.rclone) {
            self.fail(SyncFailure::RcloneMissing);
            return;
        }

        // A cloud that never synced has no listings, and a plain bisync refuses
        // to start without them. Limited to never-synced clouds so a naming
        // mismatch in has_listings can never turn every run into a re-check.
        let first_run = self.profile.last_sync_epoch == 0.0
            && !locks::has_listings(&self.env.bisync_workdir, &self.profile.local_path);
        let resync = resync || self.needs_resync || first_run;
        let cancel = CancellationToken::new();
        let (stats_tx, stats_rx) = mpsc::unbounded_channel();
        let task = RunTask {
            env: self.env.clone(),
            profile: self.profile.clone(),
            quarantined: skipped::quarantined(&self.skipped),
            resync,
            inactivity: self.timing.inactivity,
        };
        let join = tokio::spawn(task.run(cancel.clone(), stats_tx));
        self.running = Some(Running { cancel, resync, join, stats: stats_rx });
        self.progress = Some(Progress { resync, stats: Stats::default() });
        self.set_status(SyncStatus::Syncing);
    }

    // MARK: runs

    pub fn on_stats(&mut self, stats: Stats) {
        if let Some(p) = &mut self.progress {
            p.stats = stats;
            self.publish();
        }
    }

    pub async fn on_run_finished(&mut self, outcome: RunOutcome) {
        let was_resync = self.running.take().map(|r| r.resync).unwrap_or(false);
        self.progress = None;
        let debounce = Duration::from_secs_f64(self.profile.debounce_seconds.max(0.5));
        self.local_quiet_until = Instant::now() + debounce;
        self.local_change_at = None;
        if self.stopped {
            return;
        }
        let ok = outcome.exit_code() == Some(0);
        let transfers = outcome.transfers.clone();
        match &outcome.ended {
            Ended::Cancelled => {
                locks::discard_partial_listings(&self.env.bisync_workdir, &self.profile.local_path);
                tracing::info!(profile = %self.profile.id, "sync cancelled");
                let status = if self.profile.paused { SyncStatus::Paused } else { SyncStatus::Idle };
                self.set_status(status);
            }
            Ended::TimedOut => {
                locks::discard_partial_listings(&self.env.bisync_workdir, &self.profile.local_path);
                self.fail(SyncFailure::TimedOut);
            }
            Ended::FailedToStart(m) => self.fail(SyncFailure::Other(format!("Couldn't start the sync: {m}"))),
            Ended::Exited(0) => {
                self.succeed();
                if was_resync {
                    self.keep_deletions().await;
                }
            }
            Ended::Exited(code) => {
                let code = *code;
                self.record_file_failures(&outcome);
                self.handle_failure(code, &outcome, was_resync).await;
            }
        }
        self.emit(Event::RunFinished { profile_id: self.profile.id.clone(), ok, transfers });
        if let Some(p) = self.pending.take() {
            let cooling = self.next_auto_after.is_some_and(|t| t > Instant::now());
            if self.followup.is_none() && (p.user || !cooling) {
                self.start_run(p.resync);
            }
        }
    }

    fn succeed(&mut self) {
        self.needs_resync = false;
        self.invalid_name_retries = 0;
        self.transient_retries = 0;
        self.filters_resync_attempted = false;
        self.lock_retry_used = false;
        self.consecutive_failures = 0;
        self.next_auto_after = None;
        self.retry_at = None;
        self.last_failure_signature.clear();
        self.profile.last_sync_epoch = now_epoch();
        self.emit(Event::ProfileChanged(self.profile.clone()));
        // Nothing failed this run, so earlier one-off failures are history.
        // Held-out files stay listed.
        if self.skipped.iter().any(|e| !e.excluded) {
            self.skipped.retain(|e| e.excluded);
            self.save_skipped();
        }
        let held = skipped::quarantined(&self.skipped).len();
        tracing::info!(profile = %self.profile.id, held, "sync ok");
        // Only after a clean run may the interface say "everything else is
        // up to date".
        self.set_status(if held > 0 { SyncStatus::Blocked(held) } else { SyncStatus::Idle });
    }

    /// A re-check brings back what was deleted here since the last sync; send
    /// it to the Trash again and sync right away, so the cloud deletes it too.
    async fn keep_deletions(&mut self) {
        let (env, profile) = (self.env.clone(), self.profile.clone());
        let returned =
            match tokio::task::spawn_blocking(move || deletions::trash_returned(&env, &profile)).await {
                Ok(r) => r,
                Err(e) => return tracing::error!(error = %e, "keeping deletions crashed"),
            };
        if let Some(n) = deletions::notification(&self.profile, &returned) {
            self.emit(Event::Notify(n));
            self.follow_up(false);
        }
    }

    /// The single exit for every failure: count it, schedule the cool-off and
    /// an explicit retry, and publish a status the user can read.
    pub fn fail(&mut self, reason: SyncFailure) {
        let signature = reason.signature();
        if self.last_failure_signature != signature {
            self.consecutive_failures = 0;
            self.last_failure_signature = signature;
        }
        self.consecutive_failures += 1;
        let wait = (self.timing.cool_off)(self.consecutive_failures);
        let until = Instant::now() + wait;
        self.next_auto_after = Some(until);
        self.retry_at = Some(until);
        self.followup = None;
        tracing::error!(profile = %self.profile.id, ?reason, retry_in_min = wait.as_secs() / 60, "sync failed");
        let status = match reason {
            SyncFailure::BaselineLost => SyncStatus::NeedsResync,
            other => SyncStatus::Error(other.user_message()),
        };
        self.set_status(status);
    }

    // MARK: publishing

    pub fn set_status(&mut self, status: SyncStatus) {
        if let Some(n) = self.notify.on_status(&status, &self.profile.name) {
            self.emit(Event::Notify(n));
        }
        self.status = status;
        self.publish();
    }

    pub fn publish(&self) {
        let next_retry_epoch =
            self.retry_at.map(|t| now_epoch() + t.saturating_duration_since(Instant::now()).as_secs_f64());
        self.snap.send_replace(Snapshot {
            profile: self.profile.clone(),
            status: self.status.clone(),
            progress: self.progress.clone(),
            skipped: self.skipped.clone(),
            next_retry_epoch,
        });
    }

    pub fn emit(&self, event: Event) {
        let _ = self.events.send(event);
    }

    pub fn save_skipped(&self) {
        if let Err(e) = skipped::save(&self.profile.skipped_path(&self.env), &self.skipped) {
            tracing::error!(error = %e, "could not save skipped.json");
        }
    }
}

/// Wait for the running task's next progress update or its end. Pends forever
/// when nothing runs, so it can sit in a `select!`.
pub(super) async fn watch_run(running: Option<&mut Running>) -> Wake {
    let Some(r) = running else { return std::future::pending().await };
    tokio::select! {
        biased;
        stats = r.stats.recv() => match stats {
            Some(s) => Wake::Stats(s),
            None => Wake::Finished(join_outcome(&mut r.join).await),
        },
        out = &mut r.join => Wake::Finished(flatten(out)),
    }
}

async fn join_outcome(join: &mut JoinHandle<RunOutcome>) -> RunOutcome {
    flatten(join.await)
}

fn flatten(result: Result<RunOutcome, tokio::task::JoinError>) -> RunOutcome {
    result.unwrap_or_else(|e| RunOutcome {
        ended: Ended::FailedToStart(format!("the run crashed: {e}")),
        file_errors: Vec::new(),
        error_lines: Vec::new(),
        transfers: Vec::new(),
        last_stats: None,
    })
}
