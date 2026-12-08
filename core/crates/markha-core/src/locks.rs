//! bisync's working files: lock files and partial listings.
//!
//! There is deliberately no "force" anywhere here. A lock whose process is
//! alive is never removed, even if its lease looks expired: deleting live locks
//! is how two Markha instances destroyed a baseline in August 2026.

use std::path::Path;

use serde::Deserialize;

#[derive(Deserialize)]
struct LockFile {
    #[serde(rename = "PID", default)]
    pid: String,
    #[serde(rename = "TimeExpires", default)]
    time_expires: String,
}

/// Remove lock files whose owner is gone. Returns how many were removed.
pub fn sweep_dead_locks(workdir: &Path) -> usize {
    let Ok(entries) = std::fs::read_dir(workdir) else { return 0 };
    let mut removed = 0;
    for entry in entries.filter_map(Result::ok) {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("lck") || !is_stale(&path) {
            continue;
        }
        match std::fs::remove_file(&path) {
            Ok(()) => {
                removed += 1;
                tracing::warn!(lock = %path.display(), "removed stale bisync lock");
            }
            Err(e) => tracing::error!(lock = %path.display(), error = %e, "could not remove stale lock"),
        }
    }
    removed
}

fn is_stale(path: &Path) -> bool {
    let Ok(bytes) = std::fs::read(path) else { return false };
    if bytes.is_empty() {
        return true;
    }
    let Ok(lock) = serde_json::from_slice::<LockFile>(&bytes) else { return true };
    if lock.pid.is_empty() || lock.pid == "0" {
        return true;
    }
    if let Ok(pid) = lock.pid.trim().parse::<u32>() {
        return !crate::sys::process_exists(pid);
    }
    // No usable PID: fall back to the lease.
    if lock.time_expires.starts_with("0001-") {
        return true;
    }
    chrono::DateTime::parse_from_rfc3339(&lock.time_expires).map(|t| t < chrono::Utc::now()).unwrap_or(false)
}

/// rclone names session files after both paths and joins the two sides with
/// `..`: `/Users/me/My Cloud` → `Users_me_My_Cloud..`. Verified against the
/// live workdir and a scratch run with a space in the path; Windows naming is
/// unverified.
pub fn session_prefix(local_path: &str) -> String {
    let name = canonical(local_path);
    if name.is_empty() {
        return String::new();
    }
    format!("{name}..")
}

/// rclone's `bilib.CanonicalPath`: separators trimmed from both ends, then
/// whitespace, slashes, `:`, `?` and `*` each replaced by `_`.
pub fn canonical(path: &str) -> String {
    path.trim_matches(['/', '\\'])
        .chars()
        .map(|c| if c.is_whitespace() || matches!(c, '/' | '\\' | ':' | '?' | '*') { '_' } else { c })
        .collect()
}

/// Whether bisync has listings for this folder's session. Without them a
/// plain run refuses to start, so the first sync of a new cloud is a re-check.
pub fn has_listings(workdir: &Path, local_path: &str) -> bool {
    let prefix = session_prefix(local_path);
    if prefix.is_empty() {
        return false;
    }
    std::fs::read_dir(workdir)
        .map(|entries| {
            entries.filter_map(Result::ok).any(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                name.starts_with(&prefix) && name.ends_with(".path1.lst")
            })
        })
        .unwrap_or(false)
}

/// Delete this profile's half-written `.lst-new` files after a run we killed:
/// left in place, they guarantee the next run demands a full `--resync`.
/// Scoped to this profile's session, since the workdir is shared.
pub fn discard_partial_listings(workdir: &Path, local_path: &str) -> usize {
    let prefix = session_prefix(local_path);
    if prefix.is_empty() {
        return 0;
    }
    let Ok(entries) = std::fs::read_dir(workdir) else { return 0 };
    let mut removed = 0;
    for entry in entries.filter_map(Result::ok) {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with(&prefix)
            && name.ends_with(".lst-new")
            && std::fs::remove_file(entry.path()).is_ok()
        {
            tracing::info!(file = %name, "discarded partial listing");
            removed += 1;
        }
    }
    removed
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lock(dir: &Path, name: &str, body: &str) {
        std::fs::write(dir.join(name), body).expect("write lock");
    }

    #[test]
    fn only_dead_locks_are_swept() {
        let dir = tempfile::tempdir().expect("tempdir");
        let me = std::process::id();
        lock(dir.path(), "live.lck", &format!(r#"{{"PID":"{me}","TimeExpires":"2000-01-01T00:00:00Z"}}"#));
        lock(dir.path(), "empty.lck", "");
        lock(dir.path(), "zero.lck", r#"{"PID":"0"}"#);
        lock(dir.path(), "dead.lck", r#"{"PID":"999999"}"#);
        lock(dir.path(), "other.txt", "");
        assert_eq!(sweep_dead_locks(dir.path()), 3);
        assert!(dir.path().join("live.lck").exists(), "a live PID is never touched, even past its lease");
        assert!(dir.path().join("other.txt").exists());
    }

    #[test]
    fn session_names_follow_rclone() {
        assert_eq!(session_prefix("/Users/me/Cloud"), "Users_me_Cloud..");
        assert_eq!(session_prefix("/Users/me/My Cloud/"), "Users_me_My_Cloud..");
        assert_eq!(canonical(":local:/tmp/re mote"), "_local__tmp_re_mote");
        assert_eq!(canonical("mail:/"), "mail_");
        assert_eq!(session_prefix("/"), "");
    }

    #[test]
    fn partial_listings_are_scoped_to_the_session() {
        let dir = tempfile::tempdir().expect("tempdir");
        for name in [
            "Users_me_Cloud..m_.path1.lst-new",
            "Users_me_Cloud..m_.path1.lst",
            "Users_me_Cloud2..m_.path1.lst-new",
        ] {
            std::fs::write(dir.path().join(name), "x").expect("write");
        }
        assert_eq!(discard_partial_listings(dir.path(), "/Users/me/Cloud"), 1);
        assert!(dir.path().join("Users_me_Cloud2..m_.path1.lst-new").exists());
        assert!(dir.path().join("Users_me_Cloud..m_.path1.lst").exists());
    }
}
