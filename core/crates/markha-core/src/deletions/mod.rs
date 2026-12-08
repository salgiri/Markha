//! Files deleted on this computer stay deleted through a full re-check.
//!
//! A re-check (`--resync`) merges both sides: whatever one side lacks is copied
//! from the other. A file deleted here since the last sync is still in the
//! cloud, so a re-check brings it back (the owner's report, December 2026).
//! Before every re-check Markha notes which files of the last good sync are
//! gone from this computer; once the re-check succeeds, those that came back
//! unchanged go to the Trash again, and the next sync deletes them in the
//! cloud. A file changed in the cloud since the last sync is kept, as a normal
//! sync would keep it.

mod listing;
#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, BTreeSet};
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use serde::{Deserialize, Serialize};

pub use listing::{FileRecord, Listing};

use crate::config::Profile;
use crate::env::Env;
use crate::fsutil::write_atomic;
use crate::status::{Notification, NotificationKind};

/// More than half of the last sync gone at once looks like a wiped or
/// half-mounted folder, not a person tidying up (bisync draws the same line
/// for its own deletes), so nothing more is noted.
const MOST: f64 = 0.5;
/// The listing must describe the last good sync: its header is written
/// moments before Markha records the sync time.
const SAME_SYNC_WITHIN_S: f64 = 15.0 * 60.0;
/// Clouds round times (Mail.ru keeps whole seconds).
const TIME_TOLERANCE_NS: i64 = 2_000_000_000;

/// What `deleted-here.json` holds.
#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct DeletedHere {
    /// The last good sync these are measured against (its listing's header).
    pub since: String,
    pub files: BTreeMap<String, FileRecord>,
    pub folders: BTreeSet<String>,
}

/// Before a re-check: note the files of the last good sync that are gone from
/// this computer, together with those noted before an earlier attempt at the
/// same re-check (that attempt may have brought some back already). Returns
/// how many files are noted.
pub fn note_before_recheck(env: &Env, profile: &Profile) -> usize {
    let store = profile.deleted_here_path(env);
    let Some(listing) = last_good_listing(env, profile) else {
        let _ = std::fs::remove_file(&store);
        return 0;
    };
    let mut noted = load(&store)
        .filter(|d| d.since == listing.taken)
        .unwrap_or_else(|| DeletedHere { since: listing.taken.clone(), ..DeletedHere::default() });
    let root = Path::new(&profile.local_path);
    let gone_files: Vec<(&String, &FileRecord)> =
        listing.files.iter().filter(|(p, _)| is_gone(&root.join(p))).collect();
    if gone_files.len() as f64 > listing.files.len() as f64 * MOST {
        tracing::warn!(
            profile = %profile.id,
            gone = gone_files.len(),
            of = listing.files.len(),
            "most of the folder is gone; not noting deletions"
        );
        return noted.files.len();
    }
    noted.files.extend(gone_files.into_iter().map(|(p, r)| (p.clone(), *r)));
    noted.folders.extend(listing.folders.iter().filter(|f| is_gone(&root.join(f))).cloned());
    if noted.files.is_empty() && noted.folders.is_empty() {
        let _ = std::fs::remove_file(&store);
        return 0;
    }
    let saved = serde_json::to_vec_pretty(&noted)
        .map_err(std::io::Error::other)
        .and_then(|b| write_atomic(&store, &b));
    if let Err(e) = saved {
        tracing::error!(profile = %profile.id, error = %e, "could not save the files deleted here");
    }
    tracing::info!(profile = %profile.id, files = noted.files.len(), "noted files deleted here before a full check");
    noted.files.len()
}

/// What happened to the noted files after a successful re-check.
#[derive(Debug, Default, PartialEq)]
pub struct Returned {
    /// Came back unchanged; moved to the Trash again.
    pub trashed: Vec<String>,
    /// Came back changed in the cloud since; kept.
    pub kept: Vec<String>,
    /// Came back, but could not be moved to the Trash.
    pub failed: Vec<String>,
}

/// After a successful re-check: send what came back to the Trash again.
/// Forgets the noted files either way.
pub fn trash_returned(env: &Env, profile: &Profile) -> Returned {
    let store = profile.deleted_here_path(env);
    let Some(noted) = load(&store) else { return Returned::default() };
    let root = Path::new(&profile.local_path);
    let mut out = Returned::default();
    for (path, record) in &noted.files {
        let full = root.join(path);
        let Ok(meta) = std::fs::symlink_metadata(&full) else { continue };
        if !meta.is_file() || !unchanged(&meta, record) {
            out.kept.push(path.clone());
            continue;
        }
        match move_to_trash(&full, env.trash_dir.as_deref()) {
            Ok(()) => out.trashed.push(path.clone()),
            Err(e) => {
                tracing::error!(profile = %profile.id, path, error = %e, "could not move to the Trash");
                out.failed.push(path.clone());
            }
        }
    }
    // Folders that came back hold nothing now: deepest first, so a parent
    // empties once its children have gone.
    let mut folders: Vec<&String> = noted.folders.iter().collect();
    folders.sort_by_key(|f| std::cmp::Reverse(f.matches('/').count()));
    for folder in folders {
        let full = root.join(folder);
        if is_empty_folder(&full)
            && let Err(e) = move_to_trash(&full, env.trash_dir.as_deref())
        {
            tracing::error!(profile = %profile.id, folder, error = %e, "could not move a folder to the Trash");
        }
    }
    let _ = std::fs::remove_file(&store);
    if !out.trashed.is_empty() || !out.kept.is_empty() {
        tracing::warn!(
            profile = %profile.id,
            trashed = out.trashed.len(),
            kept = out.kept.len(),
            failed = out.failed.len(),
            first = ?out.trashed.iter().take(20).collect::<Vec<_>>(),
            "files deleted here came back in a full check"
        );
    }
    out
}

/// One banner when files came back, saying what Markha did about them.
pub fn notification(profile: &Profile, returned: &Returned) -> Option<Notification> {
    let n = returned.trashed.len();
    if n == 0 {
        return None;
    }
    let files = if n == 1 { "1 file".to_string() } else { format!("{n} files") };
    let mut body = format!(
        "A full check brought back {files} you had deleted on this computer. Markha moved them to the Trash again."
    );
    match returned.kept.len() {
        0 => {}
        1 => body.push_str(" One had changed in the cloud since, so it stays."),
        k => body.push_str(&format!(" {k} had changed in the cloud since, so they stay.")),
    }
    Some(Notification {
        profile_id: profile.id.clone(),
        key: "deletions-kept".into(),
        title: format!("{}: deleted files stayed deleted", profile.name),
        body,
        kind: NotificationKind::DeletionsKept,
    })
}

/// The last good listing of this computer's side, if it describes the last
/// good sync. An older one could name files the person never deleted.
fn last_good_listing(env: &Env, profile: &Profile) -> Option<Listing> {
    let path = listing::last_good(&env.bisync_workdir, &profile.local_path, &profile.remote())?;
    let listing = listing::parse(&std::fs::read_to_string(&path).ok()?)?;
    if (listing.taken_epoch - profile.last_sync_epoch).abs() > SAME_SYNC_WITHIN_S {
        tracing::info!(profile = %profile.id, listing = %listing.taken, "last listing is not the last sync's; nothing noted");
        return None;
    }
    Some(listing)
}

fn load(store: &Path) -> Option<DeletedHere> {
    serde_json::from_slice(&std::fs::read(store).ok()?).ok()
}

/// Gone for sure: anything other than "not found" (no permission, say) is
/// not a deletion.
fn is_gone(path: &Path) -> bool {
    matches!(std::fs::symlink_metadata(path), Err(e) if e.kind() == ErrorKind::NotFound)
}

fn unchanged(meta: &std::fs::Metadata, record: &FileRecord) -> bool {
    let modified_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .and_then(|d| i64::try_from(d.as_nanos()).ok());
    meta.len() == record.size
        && modified_ns.is_some_and(|m| (m - record.modified_ns).abs() <= TIME_TOLERANCE_NS)
}

/// Empty apart from Finder's `.DS_Store`.
fn is_empty_folder(path: &Path) -> bool {
    std::fs::read_dir(path)
        .map(|mut entries| entries.all(|e| e.is_ok_and(|e| e.file_name() == ".DS_Store")))
        .unwrap_or(false)
}

fn move_to_trash(path: &Path, trash_dir: Option<&Path>) -> std::io::Result<()> {
    let Some(dir) = trash_dir else { return system_trash(path) };
    std::fs::create_dir_all(dir)?;
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "item".into());
    let mut target: PathBuf = dir.join(&name);
    let mut n = 2;
    while target.exists() {
        target = dir.join(format!("{name} {n}"));
        n += 1;
    }
    std::fs::rename(path, target)
}

/// The Trash through `NSFileManager`: no Finder automation prompt.
#[cfg(target_os = "macos")]
fn system_trash(path: &Path) -> std::io::Result<()> {
    use trash::macos::{DeleteMethod, TrashContextExtMacos};
    let mut context = trash::TrashContext::default();
    context.set_delete_method(DeleteMethod::NsFileManager);
    context.delete(path).map_err(|e| std::io::Error::other(e.to_string()))
}

#[cfg(not(target_os = "macos"))]
fn system_trash(path: &Path) -> std::io::Result<()> {
    trash::delete(path).map_err(|e| std::io::Error::other(e.to_string()))
}
