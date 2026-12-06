//! The runner's inputs: commands from the interface and its own timers.

use std::path::Path;
use std::time::Duration;

use tokio::time::Instant;

use super::Command;
use super::state::Runner;
use crate::config::Profile;
use crate::fsutil::now_epoch;
use crate::names;
use crate::status::{Event, SyncStatus};

impl Runner {
    pub async fn on_command(&mut self, command: Command) {
        match command {
            Command::SyncNow { resync } => self.request(resync, true),
            Command::LocalChange => {
                if self.running.is_none() && Instant::now() >= self.local_quiet_until {
                    let debounce = Duration::from_secs_f64(self.profile.debounce_seconds.max(0.5));
                    self.local_change_at = Some(Instant::now() + debounce);
                }
            }
            Command::Pause { until_epoch } => self.pause(until_epoch),
            Command::Resume => self.resume(),
            Command::RetrySkipped { paths } => self.retry_skipped(paths).await,
            Command::ForgetMissingSkipped => {
                let root = Path::new(&self.profile.local_path).to_path_buf();
                self.skipped.retain(|e| e.exists_locally(&root));
                self.save_skipped();
                self.publish();
            }
            Command::UpdateProfile(new) => self.update_profile(*new),
            // The loop handles Stop before dispatching here.
            Command::Stop(_) => {}
        }
    }

    pub(super) fn pause(&mut self, until_epoch: Option<f64>) {
        self.profile.paused = true;
        self.profile.pause_until_epoch = until_epoch.unwrap_or(0.0);
        self.resume_at =
            until_epoch.map(|t| Instant::now() + Duration::from_secs_f64((t - now_epoch()).max(1.0)));
        self.pending = None;
        self.emit(Event::ProfileChanged(self.profile.clone()));
        match &self.running {
            Some(running) => running.cancel.cancel(),
            None => self.set_status(SyncStatus::Paused),
        }
    }

    pub(super) fn resume(&mut self) {
        self.profile.paused = false;
        self.profile.pause_until_epoch = 0.0;
        self.resume_at = None;
        self.emit(Event::ProfileChanged(self.profile.clone()));
        if self.status == SyncStatus::Paused {
            self.set_status(SyncStatus::Idle);
        }
        // Resuming is a person's act: a cool-off from before the pause must
        // not swallow it.
        self.request(false, true);
    }

    async fn retry_skipped(&mut self, paths: Option<Vec<String>>) {
        match paths {
            Some(paths) => self.skipped.retain(|e| !paths.contains(&e.path)),
            None => self.skipped.clear(),
        }
        self.save_skipped();
        // A name can only come back if what broke it is fixed: repair again.
        let root = Path::new(&self.profile.local_path).to_path_buf();
        let _ = tokio::task::spawn_blocking(move || names::normalize_tree(&root)).await;
        self.publish();
        self.request(true, true);
    }

    fn update_profile(&mut self, mut new: Profile) {
        new.paused = self.profile.paused;
        new.pause_until_epoch = self.profile.pause_until_epoch;
        new.last_sync_epoch = self.profile.last_sync_epoch;
        new.id = self.profile.id.clone();
        let old = std::mem::replace(&mut self.profile, new);
        if old.sync_interval_seconds != self.profile.sync_interval_seconds {
            self.next_periodic = Instant::now() + interval_of(&self.profile);
        }
        self.emit(Event::ProfileChanged(self.profile.clone()));
        self.publish();
        if old.exclude_folders != self.profile.exclude_folders
            || old.exclude_names != self.profile.exclude_names
        {
            self.request(false, false);
        }
    }

    pub fn next_wake(&self) -> Option<Instant> {
        [
            Some(self.next_periodic),
            self.first_sync_at,
            self.retry_at,
            self.resume_at,
            self.followup.map(|(t, _)| t),
            self.local_change_at,
        ]
        .into_iter()
        .flatten()
        .min()
    }

    pub async fn on_timer(&mut self) {
        let now = Instant::now();
        let due = |t: Option<Instant>| t.is_some_and(|t| t <= now);
        if due(self.resume_at) {
            tracing::info!(profile = %self.profile.id, "timed pause ended");
            self.resume();
        }
        if let Some((_, resync)) = self.followup.filter(|(t, _)| *t <= now) {
            self.followup = None;
            self.start_run(resync);
        }
        if due(self.retry_at) {
            // This wake-up IS the cool-off expiring.
            self.retry_at = None;
            self.next_auto_after = None;
            tracing::info!(profile = %self.profile.id, "cool-off over; retrying");
            self.request(self.needs_resync, false);
        }
        if due(self.first_sync_at) {
            self.first_sync_at = None;
            self.request(false, false);
        }
        if due(self.local_change_at) {
            self.local_change_at = None;
            tracing::info!(profile = %self.profile.id, "local change; syncing");
            self.request(false, false);
        }
        if self.next_periodic <= now {
            self.next_periodic = now + interval_of(&self.profile);
            self.request(false, false);
        }
    }
}

pub(super) fn interval_of(profile: &Profile) -> Duration {
    Duration::from_secs(profile.sync_interval_seconds.max(60) as u64)
}
