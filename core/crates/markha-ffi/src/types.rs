//! The values the interface sees, shaped for Swift and C#. Converted from the
//! core's types so the core itself carries no binding attributes.

use markha_core::rclone::Transfer;
use markha_core::skipped::{SkipReason, SkippedFile};
use markha_core::status::{Notification, NotificationKind, Snapshot, SyncStatus};

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum CloudState {
    Idle,
    Syncing,
    /// `message` is written for the user.
    Error {
        message: String,
    },
    /// Markha is about to compare both sides in full.
    NeedsRecheck,
    /// Everything synced except `count` files held out.
    FilesSkipped {
        count: u32,
    },
    Paused,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CloudProgress {
    /// A full comparison of both sides (slower than a normal sync).
    pub recheck: bool,
    pub bytes: u64,
    pub total_bytes: u64,
    pub files_done: u64,
    pub files_total: u64,
    /// Objects listed so far, the only progress while comparing.
    pub listed: u64,
    pub bytes_per_second: f64,
    pub seconds_left: Option<f64>,
    /// Files transferring right now.
    pub current_files: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum SkipKind {
    NameRejected,
    TransferFailed,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SkippedItem {
    pub path: String,
    pub kind: SkipKind,
    pub detail: String,
    /// Held out of sync until the user retries it.
    pub held_out: bool,
    pub first_seen_epoch: f64,
    pub last_seen_epoch: f64,
}

/// What the user can change about a cloud.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CloudSettings {
    pub name: String,
    pub local_path: String,
    pub sync_interval_seconds: i64,
    pub exclude_folders: Vec<String>,
    pub exclude_names: Vec<String>,
    /// 0 is unlimited.
    pub bandwidth_kbps: i64,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Cloud {
    pub id: String,
    pub provider: String,
    /// `remote:path` in rclone's syntax; for logs and support, not for people.
    pub remote: String,
    /// The folder inside the cloud this one syncs, `/` for all of it.
    pub remote_path: String,
    pub settings: CloudSettings,
    pub state: CloudState,
    pub progress: Option<CloudProgress>,
    pub skipped: Vec<SkippedItem>,
    pub paused: bool,
    /// When a timed pause ends; absent when paused until resumed.
    pub pause_until_epoch: Option<f64>,
    pub last_sync_epoch: Option<f64>,
    /// While cooling off after a failure: when Markha retries by itself.
    pub next_retry_epoch: Option<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum AlertKind {
    Error,
    NeedsRecheck,
    FilesSkipped,
    Recovered,
    /// Files deleted here came back in a full check; Markha trashed them again.
    DeletionsKept,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct CloudAlert {
    pub cloud_id: String,
    /// Stable for one problem: replace a shown banner instead of stacking.
    pub key: String,
    pub title: String,
    pub body: String,
    pub kind: AlertKind,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct FileChange {
    pub path: String,
    /// rclone's phrase, e.g. `Copied (new)`, `Deleted`.
    pub action: String,
    pub kind: ChangeKind,
    pub size: Option<u64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ChangeKind {
    Added,
    Updated,
    Deleted,
    Moved,
    Copied,
    Other,
}

impl From<markha_core::rclone::ChangeKind> for ChangeKind {
    fn from(k: markha_core::rclone::ChangeKind) -> ChangeKind {
        use markha_core::rclone::ChangeKind as K;
        match k {
            K::Added => ChangeKind::Added,
            K::Updated => ChangeKind::Updated,
            K::Deleted => ChangeKind::Deleted,
            K::Moved => ChangeKind::Moved,
            K::Copied => ChangeKind::Copied,
            K::Other => ChangeKind::Other,
        }
    }
}

impl From<Snapshot> for Cloud {
    fn from(s: Snapshot) -> Cloud {
        let p = s.profile;
        let positive = |v: f64| (v > 0.0).then_some(v);
        Cloud {
            id: p.id.clone(),
            provider: p.provider_id().to_string(),
            remote: p.remote(),
            remote_path: p.remote_path.clone(),
            settings: CloudSettings {
                name: p.name.clone(),
                local_path: p.local_path.clone(),
                sync_interval_seconds: p.sync_interval_seconds,
                exclude_folders: p.exclude_folders.clone(),
                exclude_names: p.exclude_names.clone(),
                bandwidth_kbps: p.bwlimit_kbps,
            },
            state: s.status.into(),
            progress: s.progress.map(|pr| CloudProgress {
                recheck: pr.resync,
                bytes: pr.stats.bytes,
                total_bytes: pr.stats.total_bytes,
                files_done: pr.stats.transfers,
                files_total: pr.stats.total_transfers,
                listed: pr.stats.listed,
                bytes_per_second: pr.stats.speed,
                seconds_left: pr.stats.eta,
                current_files: pr.stats.transferring.into_iter().map(|t| t.name).collect(),
            }),
            skipped: s.skipped.into_iter().map(SkippedItem::from).collect(),
            paused: p.paused,
            pause_until_epoch: positive(p.pause_until_epoch),
            last_sync_epoch: positive(p.last_sync_epoch),
            next_retry_epoch: s.next_retry_epoch,
        }
    }
}

impl From<SyncStatus> for CloudState {
    fn from(s: SyncStatus) -> CloudState {
        match s {
            SyncStatus::Idle => CloudState::Idle,
            SyncStatus::Syncing => CloudState::Syncing,
            SyncStatus::Error(message) => CloudState::Error { message },
            SyncStatus::NeedsResync => CloudState::NeedsRecheck,
            SyncStatus::Blocked(n) => {
                CloudState::FilesSkipped { count: u32::try_from(n).unwrap_or(u32::MAX) }
            }
            SyncStatus::Paused => CloudState::Paused,
        }
    }
}

impl From<SkippedFile> for SkippedItem {
    fn from(f: SkippedFile) -> SkippedItem {
        SkippedItem {
            kind: match f.reason {
                SkipReason::InvalidName => SkipKind::NameRejected,
                SkipReason::TransferFailed => SkipKind::TransferFailed,
                SkipReason::Unknown => SkipKind::Unknown,
            },
            path: f.path,
            detail: f.detail,
            held_out: f.excluded,
            first_seen_epoch: f.first_seen_epoch,
            last_seen_epoch: f.last_seen_epoch,
        }
    }
}

impl From<Notification> for CloudAlert {
    fn from(n: Notification) -> CloudAlert {
        CloudAlert {
            cloud_id: n.profile_id,
            key: n.key,
            title: n.title,
            body: n.body,
            kind: match n.kind {
                NotificationKind::Error => AlertKind::Error,
                NotificationKind::NeedsResync => AlertKind::NeedsRecheck,
                NotificationKind::FilesSkipped => AlertKind::FilesSkipped,
                NotificationKind::Recovered => AlertKind::Recovered,
                NotificationKind::DeletionsKept => AlertKind::DeletionsKept,
            },
        }
    }
}

impl From<Transfer> for FileChange {
    fn from(t: Transfer) -> FileChange {
        let kind = t.kind().into();
        FileChange { path: t.path, action: t.action, kind, size: t.size }
    }
}
