//! When to notify, decided once for every platform.
//!
//! A banner goes out when a cloud enters a problem state and when it recovers.
//! The same problem does not repeat for six hours: one banner should not be
//! the only warning if sync stays broken for weeks, and neither should a banner
//! every retry.

use std::collections::HashMap;
use std::time::{Duration, Instant};

use crate::status::{Notification, NotificationKind, SyncStatus};

const REPEAT_AFTER: Duration = Duration::from_secs(6 * 3600);

pub struct NotifyPolicy {
    profile_id: String,
    previous: SyncStatus,
    had_problem: bool,
    posted: HashMap<String, Instant>,
}

impl NotifyPolicy {
    pub fn new(profile_id: &str) -> NotifyPolicy {
        NotifyPolicy {
            profile_id: profile_id.to_string(),
            previous: SyncStatus::Idle,
            had_problem: false,
            posted: HashMap::new(),
        }
    }

    /// Feed every status change; returns the notification to show, if any.
    pub fn on_status(&mut self, status: &SyncStatus, cloud_name: &str) -> Option<Notification> {
        if *status == self.previous {
            return None;
        }
        self.previous = status.clone();
        let (kind, key, title, body) = match status {
            SyncStatus::Error(m) => {
                self.had_problem = true;
                (
                    NotificationKind::Error,
                    format!("error:{m}"),
                    format!("{cloud_name} stopped syncing"),
                    m.clone(),
                )
            }
            SyncStatus::NeedsResync => {
                self.had_problem = true;
                (
                    NotificationKind::NeedsResync,
                    "needs-resync".into(),
                    format!("{cloud_name} needs a full check"),
                    "Markha will compare both sides again. This can take a while on a large cloud.".into(),
                )
            }
            SyncStatus::Blocked(n) => {
                self.had_problem = true;
                let files = if *n == 1 { "1 file".to_string() } else { format!("{n} files") };
                (
                    NotificationKind::FilesSkipped,
                    format!("blocked:{n}"),
                    format!("{cloud_name}: {files} not synced"),
                    "The cloud refused these names. Open Markha to see which and why.".into(),
                )
            }
            SyncStatus::Idle => {
                let recovered = self.had_problem;
                self.had_problem = false;
                self.posted.clear();
                if !recovered {
                    return None;
                }
                (
                    NotificationKind::Recovered,
                    "recovered".into(),
                    format!("{cloud_name} is syncing again"),
                    "Everything is up to date.".into(),
                )
            }
            SyncStatus::Syncing | SyncStatus::Paused => return None,
        };
        if kind != NotificationKind::Recovered
            && self.posted.get(&key).is_some_and(|t| t.elapsed() < REPEAT_AFTER)
        {
            return None;
        }
        self.posted.insert(key.clone(), Instant::now());
        Some(Notification { profile_id: self.profile_id.clone(), key, title, body, kind })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notifies_on_problem_then_on_recovery_only() {
        let mut p = NotifyPolicy::new("a");
        assert!(p.on_status(&SyncStatus::Syncing, "Work").is_none());
        assert!(p.on_status(&SyncStatus::Idle, "Work").is_none(), "no recovery without a problem");
        let n = p.on_status(&SyncStatus::Error("Can't reach the cloud.".into()), "Work").expect("error");
        assert_eq!(n.kind, NotificationKind::Error);
        assert!(p.on_status(&SyncStatus::Syncing, "Work").is_none());
        assert!(
            p.on_status(&SyncStatus::Error("Can't reach the cloud.".into()), "Work").is_none(),
            "the same problem does not repeat within six hours"
        );
        let r = p.on_status(&SyncStatus::Idle, "Work").expect("recovered");
        assert_eq!(r.kind, NotificationKind::Recovered);
        assert!(p.on_status(&SyncStatus::Error("Can't reach the cloud.".into()), "Work").is_some());
    }
}
