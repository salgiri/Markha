//! What a runner reports to the interface.

use crate::config::Profile;
use crate::rclone::{Stats, Transfer};
use crate::skipped::SkippedFile;

#[derive(Clone, Debug, PartialEq)]
pub enum SyncStatus {
    Idle,
    Syncing,
    /// A run failed; the message is written for the user.
    Error(String),
    /// bisync must rebuild its listings; Markha schedules it.
    NeedsResync,
    /// Everything synced except this many files held out of sync.
    Blocked(usize),
    Paused,
}

impl SyncStatus {
    pub fn is_problem(&self) -> bool {
        matches!(self, SyncStatus::Error(_) | SyncStatus::NeedsResync | SyncStatus::Blocked(_))
    }
}

/// Live progress of the current run.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Progress {
    pub resync: bool,
    pub stats: Stats,
}

/// Everything the interface shows for one cloud, as one value.
#[derive(Clone, Debug, PartialEq)]
pub struct Snapshot {
    pub profile: Profile,
    pub status: SyncStatus,
    pub progress: Option<Progress>,
    pub skipped: Vec<SkippedFile>,
    /// While cooling off after a failure: when Markha tries again by itself
    /// (Unix seconds).
    pub next_retry_epoch: Option<f64>,
}

/// Something the app should act on.
#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    /// The profile changed (pause, last sync time): persist `config.json`.
    ProfileChanged(Profile),
    /// Show a system notification.
    Notify(Notification),
    /// A run finished; `transfers` feeds the activity history.
    RunFinished { profile_id: String, ok: bool, transfers: Vec<Transfer> },
}

#[derive(Clone, Debug, PartialEq)]
pub struct Notification {
    pub profile_id: String,
    /// Stable within one problem, so the platform can replace instead of
    /// stacking banners.
    pub key: String,
    pub title: String,
    pub body: String,
    pub kind: NotificationKind,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotificationKind {
    Error,
    NeedsResync,
    FilesSkipped,
    Recovered,
    /// Files deleted here came back in a full check and went to the Trash again.
    DeletionsKept,
}
