//! Why a run failed, in terms a person can act on, and how long to wait
//! before trying again on our own.
//!
//! Matching rclone's messages happens here and nowhere else. The predicates
//! look only at error-level messages (never at stats lines), and status codes
//! are matched with digit boundaries: v1 once read `Listed 83507` as an HTTP
//! 507 and chased a quota problem that did not exist.

use std::time::Duration;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SyncFailure {
    /// DNS or socket failure: asleep or off the network.
    Offline,
    /// The cloud rejected one or more names.
    InvalidNames,
    /// The provider returned errors while listing or transferring.
    RemoteApi(String),
    /// Another rclone holds the bisync lock.
    LockedByAnother,
    /// bisync needs a full re-check of both sides.
    BaselineLost,
    /// No output for too long; Markha stopped it.
    TimedOut,
    /// The rclone program is missing.
    RcloneMissing,
    /// The local folder is gone after it had synced before (an unplugged
    /// drive, a deleted folder). Recreating it empty would read as "the user
    /// deleted everything", so Markha stops instead.
    LocalFolderMissing,
    Other(String),
}

impl SyncFailure {
    /// One sentence for the person looking at the menu bar.
    pub fn user_message(&self) -> String {
        match self {
            SyncFailure::Offline => "Can't reach the cloud. Check the internet connection.".into(),
            SyncFailure::InvalidNames => "The cloud rejected some file names.".into(),
            SyncFailure::RemoteApi(m) => format!("The cloud returned errors ({m})."),
            SyncFailure::LockedByAnother => "Another sync of this folder is already running.".into(),
            SyncFailure::BaselineLost => "Markha needs to re-check both sides.".into(),
            SyncFailure::TimedOut => "The cloud stopped responding.".into(),
            SyncFailure::RcloneMissing => "The sync tool is missing. Reinstall Markha.".into(),
            SyncFailure::LocalFolderMissing => {
                "The synced folder on this computer is missing. Reconnect the drive or choose the folder again.".into()
            }
            SyncFailure::Other(m) => m.clone(),
        }
    }

    /// Identity for "is this the same failure as last time". Every path that
    /// counts failures must use this one function: v1 once compared two
    /// spellings of the same failure and the back-off never escalated.
    pub fn signature(&self) -> String {
        format!("{self:?}")
    }
}

/// 5 min, 15 min, 45 min, then 2 h. A full `--resync` re-lists the whole
/// remote, so retrying a broken profile every few minutes only burns the
/// provider's rate limits.
pub fn cool_off(consecutive_failures: u32) -> Duration {
    let minutes = match consecutive_failures {
        0 | 1 => 5,
        2 => 15,
        3 => 45,
        _ => 120,
    };
    Duration::from_secs(minutes * 60)
}

/// How many times a transient provider error is retried right away (with a
/// growing delay) before falling back to the cool-off.
pub const MAX_TRANSIENT_RETRIES: u32 = 3;

/// How many name-repair passes in a row may re-run sync immediately.
pub const MAX_INVALID_NAME_RETRIES: u32 = 2;

/// The error text of one run, lowercased once.
pub struct ErrorText(String);

impl ErrorText {
    pub fn new(messages: &str) -> ErrorText {
        ErrorText(messages.to_lowercase())
    }

    fn has(&self, needle: &str) -> bool {
        self.0.contains(needle)
    }

    pub fn is_offline(&self) -> bool {
        ["no such host", "dial tcp", "network is unreachable", "no route to host", "connection refused"]
            .iter()
            .any(|m| self.has(m))
    }

    pub fn is_lock_contention(&self, exit_code: i32) -> bool {
        exit_code == 1 && self.has("prior lock file")
    }

    pub fn is_invalid_names(&self) -> bool {
        self.has(INVALID_NAME_MARKER)
    }

    pub fn is_filters_changed(&self) -> bool {
        self.has("filters file") && self.has("resync")
    }

    pub fn is_transient(&self) -> bool {
        self.has("march failed")
            || self.has("error reading source directory")
            || self.has("error reading destination directory")
    }

    /// bisync's own verdict that only a re-check can continue. With
    /// `--resilient` it says "retryable without --resync" otherwise.
    pub fn demands_resync(&self) -> bool {
        self.has("must run --resync")
    }

    pub fn is_baseline_lost(&self, exit_code: i32) -> bool {
        (exit_code == 2 || exit_code == 7)
            && (self.has("cannot find prior")
                || self.has("must run --resync")
                || self.has("path1 listing")
                || self.has("path2 listing"))
    }
}

/// rclone's message when the cloud refuses an object name.
pub const INVALID_NAME_MARKER: &str = "invalid characters in object name";

/// A short, quotable reason from the provider's error messages, newest first:
/// `error 400` from Mail.ru's folder API, or an HTTP status.
pub fn api_error_summary(error_lines: &[String]) -> Option<String> {
    for line in error_lines.iter().rev() {
        if let Some(i) = line.find("file error ") {
            let code: String = line[i + 11..].chars().take_while(char::is_ascii_digit).collect();
            if !code.is_empty() {
                return Some(format!("error {code}"));
            }
        }
        for code in ["429", "403", "500", "502", "503", "507"] {
            if contains_number(line, code) {
                return Some(format!("HTTP {code}"));
            }
        }
    }
    None
}

/// `code` appears in `line` as a whole number, not inside a longer one.
fn contains_number(line: &str, code: &str) -> bool {
    let bytes = line.as_bytes();
    line.match_indices(code).any(|(i, _)| {
        let before = i.checked_sub(1).map(|j| bytes[j]);
        let after = bytes.get(i + code.len()).copied();
        !before.is_some_and(|b| b.is_ascii_digit()) && !after.is_some_and(|b| b.is_ascii_digit())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cool_off_escalates_and_caps() {
        let mins: Vec<u64> = (1..=6).map(|n| cool_off(n).as_secs() / 60).collect();
        assert_eq!(mins, vec![5, 15, 45, 120, 120, 120]);
    }

    #[test]
    fn signature_is_stable_per_failure() {
        let a = SyncFailure::RemoteApi("error 400".into());
        assert_eq!(a.signature(), SyncFailure::RemoteApi("error 400".into()).signature());
        assert_ne!(a.signature(), SyncFailure::RemoteApi("HTTP 429".into()).signature());
    }

    #[test]
    fn status_codes_need_digit_boundaries() {
        assert_eq!(api_error_summary(&["Listed 83507 Checks: 8507".into()]), None);
        assert_eq!(api_error_summary(&["got 507 Insufficient Storage".into()]), Some("HTTP 507".into()));
        assert_eq!(
            api_error_summary(&["error reading destination directory: file error 400 ()".into()]),
            Some("error 400".into())
        );
    }

    #[test]
    fn classification_predicates() {
        let t =
            ErrorText::new("Bisync critical error: march failed: Post ...: dial tcp: lookup cloud.mail.ru");
        assert!(t.is_offline() && t.is_transient());
        let t = ErrorText::new("Bisync aborted. Must run --resync to recover.");
        assert!(t.is_baseline_lost(7) && !t.is_baseline_lost(1));
        assert!(ErrorText::new("prior lock file found").is_lock_contention(1));
        assert!(ErrorText::new("Failed to copy: Invalid characters in object name").is_invalid_names());
    }
}
