//! Watching a cloud's local folder for changes.
//!
//! The watcher only signals; the runner debounces, ignores its own writes and
//! applies the cool-off. Changes the sync would ignore anyway (excluded names
//! and folders, Markha's own rename scratch) are dropped here: on a large cloud
//! every spurious trigger costs a full listing.

use std::path::{Path, PathBuf};

use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};

use crate::config::Profile;
use crate::runner::{Command, RunnerHandle};

pub struct FolderWatcher {
    _inner: RecommendedWatcher,
}

impl FolderWatcher {
    pub fn start(profile: &Profile, runner: RunnerHandle) -> notify::Result<FolderWatcher> {
        let root = PathBuf::from(&profile.local_path);
        let ignore = IgnoreRules::from(profile);
        let handler_root = root.clone();
        let mut inner = notify::recommended_watcher(move |res: notify::Result<Event>| {
            let Ok(event) = res else { return };
            if matters(&event, &handler_root, &ignore) {
                runner.send(Command::LocalChange);
            }
        })?;
        inner.watch(&root, RecursiveMode::Recursive)?;
        Ok(FolderWatcher { _inner: inner })
    }
}

/// What the sync leaves out, so the watcher can leave it out too.
#[derive(Clone, Debug, Default)]
pub struct IgnoreRules {
    names: Vec<String>,
    top_folders: Vec<String>,
}

impl From<&Profile> for IgnoreRules {
    fn from(p: &Profile) -> Self {
        IgnoreRules { names: p.exclude_names.clone(), top_folders: p.exclude_folders.clone() }
    }
}

impl IgnoreRules {
    /// `rel` is relative to the cloud's folder, `/`-separated.
    pub fn ignores(&self, rel: &str) -> bool {
        let mut parts = rel.split('/').filter(|p| !p.is_empty()).peekable();
        if parts.peek().is_some_and(|first| self.top_folders.iter().any(|f| f == first)) {
            return true;
        }
        parts.any(|p| p.starts_with(".mrs-nfc-") || self.names.iter().any(|n| n == p))
    }
}

fn matters(event: &Event, root: &Path, ignore: &IgnoreRules) -> bool {
    if matches!(event.kind, EventKind::Access(_)) {
        return false;
    }
    // An event without paths (a rescan request) is a change we cannot place.
    if event.paths.is_empty() {
        return true;
    }
    event.paths.iter().any(|p| !ignore.ignores(&crate::names::relative(p, root)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ignores_what_the_sync_ignores() {
        let profile = Profile { exclude_folders: vec!["Курсы".into()], ..Profile::default() };
        let rules = IgnoreRules::from(&profile);
        assert!(rules.ignores("Курсы/lesson.pdf"));
        assert!(!rules.ignores("docs/Курсы/lesson.pdf"), "excluded folders are top-level only");
        assert!(rules.ignores("site/node_modules/x/index.js"));
        assert!(rules.ignores("photos/.DS_Store"));
        assert!(rules.ignores("a/.mrs-nfc-12-0"));
        assert!(!rules.ignores("photos/beach.jpg"));
    }
}
