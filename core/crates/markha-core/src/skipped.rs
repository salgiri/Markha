//! Files the sync could not carry across, and why.
//!
//! An entry with `excluded == true` is also written into the filters file, so
//! bisync stops tripping over it: the UI calls these "skipped". Entries with
//! `excluded == false` are one run's failures, kept so the user can see what
//! failed; a clean run clears them.
//!
//! Only the profile's runner mutates the list, so there is no lock here: the
//! actor owns the file.

use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::fsutil::{now_epoch, write_atomic};

/// Hard cap so one pathological run cannot grow the file without bound.
/// Only transient entries are ever dropped to meet it.
pub const MAX_ENTRIES: usize = 500;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SkipReason {
    /// The cloud rejected the name (Mail.ru and decomposed Unicode).
    InvalidName,
    /// The transfer itself failed (server error, permissions, size).
    TransferFailed,
    /// No recognisable cause, or a reason written by a newer version.
    #[serde(other)]
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", from = "RawSkipped")]
pub struct SkippedFile {
    /// Path relative to the profile's local folder.
    pub path: String,
    pub reason: SkipReason,
    /// rclone's message, redacted, for the details line.
    pub detail: String,
    pub excluded: bool,
    pub first_seen_epoch: f64,
    pub last_seen_epoch: f64,
}

/// Every field optional, so an old or half-written record never fails the
/// whole list.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawSkipped {
    path: Option<String>,
    reason: Option<SkipReason>,
    detail: Option<String>,
    excluded: Option<bool>,
    first_seen_epoch: Option<f64>,
    last_seen_epoch: Option<f64>,
}

impl From<RawSkipped> for SkippedFile {
    fn from(r: RawSkipped) -> Self {
        let first = r.first_seen_epoch.unwrap_or_else(now_epoch);
        SkippedFile {
            path: r.path.unwrap_or_default(),
            reason: r.reason.unwrap_or(SkipReason::Unknown),
            detail: r.detail.unwrap_or_default(),
            excluded: r.excluded.unwrap_or(true),
            first_seen_epoch: first,
            last_seen_epoch: r.last_seen_epoch.unwrap_or(first),
        }
    }
}

impl SkippedFile {
    pub fn new(path: &str, reason: SkipReason, detail: &str, excluded: bool) -> SkippedFile {
        let now = now_epoch();
        SkippedFile {
            path: path.to_string(),
            reason,
            detail: detail.to_string(),
            excluded,
            first_seen_epoch: now,
            last_seen_epoch: now,
        }
    }

    pub fn exists_locally(&self, root: &Path) -> bool {
        root.join(&self.path).symlink_metadata().is_ok()
    }
}

/// Read the list. A missing or unreadable file is an empty list.
pub fn load(path: &Path) -> Vec<SkippedFile> {
    std::fs::read(path)
        .ok()
        .and_then(|b| serde_json::from_slice::<Vec<SkippedFile>>(&b).ok())
        .map(|list| list.into_iter().filter(|e| !e.path.is_empty()).collect())
        .unwrap_or_default()
}

/// Write the list (capped). An empty list removes the file.
pub fn save(path: &Path, entries: &[SkippedFile]) -> std::io::Result<()> {
    let trimmed = cap(entries);
    if trimmed.is_empty() {
        return match std::fs::remove_file(path) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        };
    }
    let json = serde_json::to_vec_pretty(&trimmed).map_err(std::io::Error::other)?;
    write_atomic(path, &json)
}

/// Drop the oldest transient records over the cap. Excluded entries ARE the
/// filters file: dropping one would put a poison file back in the sync.
fn cap(entries: &[SkippedFile]) -> Vec<SkippedFile> {
    if entries.len() <= MAX_ENTRIES {
        return entries.to_vec();
    }
    let held = entries.iter().filter(|e| e.excluded).count();
    let room = MAX_ENTRIES.saturating_sub(held);
    let transient = entries.iter().filter(|e| !e.excluded).count();
    let mut skip_transient = transient.saturating_sub(room);
    entries
        .iter()
        .filter(|e| {
            if e.excluded {
                return true;
            }
            if skip_transient > 0 {
                skip_transient -= 1;
                return false;
            }
            true
        })
        .cloned()
        .collect()
}

/// Merge new records into `list`. A path already present is refreshed
/// (reason, detail, last seen) but keeps its first-seen time, and an excluded
/// entry is never demoted to a transient one. Returns the entries that are new
/// OR newly held out, so the caller can tell "something changed" from "saw it
/// again". (A file is usually recorded as a one-off failure first and held out
/// a moment later; v1 counted only brand-new paths and so missed that step.)
pub fn merge(list: &mut Vec<SkippedFile>, incoming: Vec<SkippedFile>) -> Vec<SkippedFile> {
    let mut fresh = Vec::new();
    for mut entry in incoming.into_iter().filter(|e| !e.path.is_empty()) {
        if let Some(existing) = list.iter_mut().find(|e| e.path == entry.path) {
            let promoted = entry.excluded && !existing.excluded;
            entry.first_seen_epoch = existing.first_seen_epoch;
            entry.excluded |= existing.excluded;
            *existing = entry.clone();
            if promoted {
                fresh.push(entry);
            }
        } else {
            fresh.push(entry.clone());
            list.push(entry);
        }
    }
    fresh
}

/// The paths held out of sync, in stored order (the filters file is built from
/// these, so order matters for byte stability).
pub fn quarantined(list: &[SkippedFile]) -> Vec<String> {
    list.iter().filter(|e| e.excluded).map(|e| e.path.clone()).collect()
}

/// One-shot upgrade of v1's paths-only `quarantine.txt`, keeping entry order
/// so the regenerated filters file stays byte-identical.
pub fn migrate_legacy(legacy: &Path, skipped: &Path) -> std::io::Result<usize> {
    let Ok(text) = std::fs::read_to_string(legacy) else { return Ok(0) };
    let stamp = std::fs::metadata(legacy)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs_f64())
        .unwrap_or_else(now_epoch);
    let mut list = load(skipped);
    let mut added = 0;
    for path in text.lines().map(str::trim).filter(|l| !l.is_empty()) {
        if list.iter().any(|e| e.path == path) {
            continue;
        }
        list.push(SkippedFile {
            path: path.to_string(),
            reason: SkipReason::InvalidName,
            detail: "Held out by an earlier version of Markha: the cloud rejected this name.".into(),
            excluded: true,
            first_seen_epoch: stamp,
            last_seen_epoch: stamp,
        });
        added += 1;
    }
    save(skipped, &list)?;
    std::fs::remove_file(legacy)?;
    Ok(added)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(path: &str, excluded: bool) -> SkippedFile {
        SkippedFile::new(path, SkipReason::TransferFailed, "x", excluded)
    }

    #[test]
    fn decodes_v1_records_and_unknown_reasons() {
        let json = r#"[{"path":"a.pdf","reason":"invalidName","detail":"d","excluded":true,
                        "firstSeenEpoch":10,"lastSeenEpoch":20},
                       {"path":"b","reason":"somethingNew"},
                       {"reason":"transferFailed"}]"#;
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("skipped.json");
        std::fs::write(&path, json).expect("write");
        let list = load(&path);
        assert_eq!(list.len(), 2, "the record without a path is dropped");
        assert_eq!(list[0].reason, SkipReason::InvalidName);
        assert_eq!(list[0].first_seen_epoch, 10.0);
        assert_eq!(list[1].reason, SkipReason::Unknown);
        assert!(list[1].excluded, "a record that does not say is treated as held out");
    }

    #[test]
    fn merge_refreshes_without_demoting() {
        let mut list = vec![entry("a", true)];
        list[0].first_seen_epoch = 1.0;
        let fresh = merge(&mut list, vec![entry("a", false), entry("b", false)]);
        assert_eq!(fresh.len(), 1);
        assert_eq!(fresh[0].path, "b");
        assert!(list[0].excluded);
        assert_eq!(list[0].first_seen_epoch, 1.0);
        let promoted = merge(&mut list, vec![entry("b", true)]);
        assert_eq!(promoted.len(), 1, "a one-off failure now held out counts as a change");
        assert!(merge(&mut list, vec![entry("b", true)]).is_empty(), "held again is no change");
    }

    #[test]
    fn cap_never_drops_held_entries() {
        let mut list: Vec<SkippedFile> = (0..10).map(|i| entry(&format!("held{i}"), true)).collect();
        list.extend((0..MAX_ENTRIES).map(|i| entry(&format!("t{i}"), false)));
        let capped = cap(&list);
        assert_eq!(capped.len(), MAX_ENTRIES);
        assert_eq!(capped.iter().filter(|e| e.excluded).count(), 10);
        assert_eq!(capped.last().map(|e| e.path.as_str()), Some("t499"), "newest transient kept");
    }

    #[test]
    fn empty_list_removes_the_file_and_legacy_migrates_in_order() {
        let dir = tempfile::tempdir().expect("tempdir");
        let skipped = dir.path().join("skipped.json");
        let legacy = dir.path().join("quarantine.txt");
        std::fs::write(&legacy, "b/x\n\n a/y \n").expect("write");
        assert_eq!(migrate_legacy(&legacy, &skipped).expect("migrate"), 2);
        assert!(!legacy.exists());
        assert_eq!(quarantined(&load(&skipped)), vec!["b/x", "a/y"]);
        save(&skipped, &[]).expect("save");
        assert!(!skipped.exists());
    }
}
