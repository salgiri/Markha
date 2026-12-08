//! What happens after rclone exits with an error. The order of checks is v1's,
//! which was settled against real failures on the live Mail.ru remote.

use std::path::{Path, PathBuf};

use tokio::time::Instant;

use super::state::Runner;
use crate::failure::{
    ErrorText, INVALID_NAME_MARKER, MAX_INVALID_NAME_RETRIES, MAX_TRANSIENT_RETRIES, SyncFailure,
    api_error_summary,
};
use crate::rclone::{FileError, RunOutcome};
use crate::skipped::{self, SkipReason, SkippedFile};
use crate::status::SyncStatus;
use crate::{locks, names};

const UNREPAIRABLE_DETAIL: &str = "The cloud refuses this name and Markha could not rewrite it. \
     Rename it using plain letters, without combining marks, then retry.";

impl Runner {
    /// Note every file rclone named, so the user sees which file failed and
    /// why. These are one run's failures (not held out); a clean run clears them.
    pub(super) fn record_file_failures(&mut self, outcome: &RunOutcome) {
        if outcome.file_errors.is_empty() {
            return;
        }
        let entries = outcome.file_errors.iter().map(|f| skipped_from(f, false)).collect();
        skipped::merge(&mut self.skipped, entries);
        self.save_skipped();
    }

    pub(super) async fn handle_failure(&mut self, code: i32, outcome: &RunOutcome, was_resync: bool) {
        let text = ErrorText::new(&outcome.error_text());
        tracing::error!(profile = %self.profile.id, code, "rclone exited with an error");

        // Offline is not a sync problem; it must not use up any retry budget.
        if text.is_offline() {
            return self.fail(SyncFailure::Offline);
        }
        if text.is_lock_contention(code) {
            return self.handle_lock_contention();
        }
        if text.is_invalid_names() {
            return self.recover_invalid_names(outcome).await;
        }
        // Markha writes the filters file itself, so bisync's "filters changed,
        // must resync" is expected after an exclusion change: re-check once
        // on our own instead of waiting for a click.
        if text.is_filters_changed() {
            let first = !self.filters_resync_attempted;
            self.filters_resync_attempted = true;
            if first {
                self.needs_resync = true;
                if !was_resync {
                    tracing::warn!(profile = %self.profile.id, "filters changed; re-checking both sides");
                    return self.follow_up(true);
                }
            }
        }
        if text.is_transient() {
            return self.handle_transient(outcome, text.demands_resync());
        }
        if text.is_baseline_lost(code) {
            self.needs_resync = true;
            if !was_resync {
                return self.fail(SyncFailure::BaselineLost);
            }
        }
        self.fail(SyncFailure::Other(unrecognised_failure(code, &outcome.error_lines)))
    }

    /// Another rclone holds the lock. Only a dead owner's lock is removed, and
    /// only one immediate retry follows.
    fn handle_lock_contention(&mut self) {
        let removed = locks::sweep_dead_locks(&self.env.bisync_workdir);
        if removed > 0 && !self.lock_retry_used {
            self.lock_retry_used = true;
            tracing::warn!(profile = %self.profile.id, removed, "cleared dead locks; retrying once");
            return self.follow_up(false);
        }
        tracing::error!(profile = %self.profile.id, "bisync lock is held by a live process; not touching it");
        self.fail(SyncFailure::LockedByAnother);
    }

    /// Provider errors while listing: retry after 20 s, 40 s, 60 s, then the
    /// cool-off. bisync aborts before changing anything and, with
    /// `--resilient`, says whether a plain retry is safe; only when it demands
    /// a re-check does the retry become one. v1 re-checked after every such
    /// error, and each re-check brought back files deleted here.
    fn handle_transient(&mut self, outcome: &RunOutcome, demands_resync: bool) {
        let detail = api_error_summary(&outcome.error_lines).unwrap_or_else(|| "listing errors".into());
        let reason = SyncFailure::RemoteApi(detail);
        let signature = reason.signature();
        if self.last_failure_signature != signature {
            self.transient_retries = 0;
            self.last_failure_signature = signature;
        }
        self.transient_retries += 1;
        self.needs_resync |= demands_resync;
        let attempt = self.transient_retries;
        if attempt > MAX_TRANSIENT_RETRIES {
            tracing::error!(profile = %self.profile.id, "provider errors persisted; backing off");
            return self.fail(reason);
        }
        let delay = self.timing.transient_step * attempt;
        tracing::warn!(profile = %self.profile.id, attempt, delay_s = delay.as_secs(), "provider errors; retrying");
        self.followup = Some((Instant::now() + delay, self.needs_resync));
        self.set_status(SyncStatus::Syncing);
    }

    /// The cloud rejected a name. Repair what can be repaired, hold out by
    /// name what cannot, name suspects when nothing is identifiable, and
    /// re-run only while that makes progress.
    async fn recover_invalid_names(&mut self, outcome: &RunOutcome) {
        let failures: Vec<FileError> = outcome
            .file_errors
            .iter()
            .filter(|f| f.message.to_lowercase().contains(INVALID_NAME_MARKER))
            .cloned()
            .collect();
        let root = PathBuf::from(&self.profile.local_path);
        let repair = match tokio::task::spawn_blocking(move || repair_names(&root, &failures)).await {
            Ok(r) => r,
            Err(e) => {
                tracing::error!(error = %e, "name repair crashed");
                return self.fail(SyncFailure::InvalidNames);
            }
        };
        skipped::merge(&mut self.skipped, repair.suspects);
        let newly_held = skipped::merge(&mut self.skipped, repair.unrepairable);
        self.save_skipped();
        if !newly_held.is_empty() {
            let paths: Vec<&str> = newly_held.iter().map(|e| e.path.as_str()).collect();
            tracing::error!(profile = %self.profile.id, ?paths, "holding unsyncable names out of sync");
        }

        self.invalid_name_retries += 1;
        let made_progress = repair.renamed > 0 || !newly_held.is_empty();
        if made_progress {
            self.needs_resync = true;
        }
        if made_progress && self.invalid_name_retries <= MAX_INVALID_NAME_RETRIES {
            tracing::warn!(
                profile = %self.profile.id,
                renamed = repair.renamed,
                held = newly_held.len(),
                "names repaired; re-checking"
            );
            return self.follow_up(true);
        }
        self.fail(SyncFailure::InvalidNames)
    }

    /// Run again right away (still bounded by the caller's own counter).
    pub(super) fn follow_up(&mut self, resync: bool) {
        self.followup = Some((Instant::now(), resync));
        self.set_status(SyncStatus::Syncing);
        self.publish();
    }
}

struct NameRepair {
    renamed: usize,
    /// Still rejected after repair: held out of sync by name.
    unrepairable: Vec<SkippedFile>,
    /// Plausible culprits when nothing else is identifiable: shown, never
    /// held out on a guess.
    suspects: Vec<SkippedFile>,
}

/// The blocking part of name recovery (directory walks and renames).
fn repair_names(root: &Path, failures: &[FileError]) -> NameRepair {
    let offending: Vec<String> = failures.iter().map(|f| f.path.clone()).collect();
    let decomposed = names::decomposed_entries(root);
    tracing::warn!(named = offending.len(), on_disk = decomposed.len(), "cloud rejected names");

    let mut renamed = names::normalize_rel_paths(&offending, root);
    if renamed == 0 && !decomposed.is_empty() {
        renamed = names::normalize_tree(root).renamed;
    }
    let still = names::decomposed_entries(root);
    let mut unrepairable: Vec<SkippedFile> = still
        .iter()
        .map(|e| {
            SkippedFile::new(
                &names::relative(&e.path, root),
                SkipReason::InvalidName,
                UNREPAIRABLE_DETAIL,
                true,
            )
        })
        .collect();
    if renamed == 0 {
        unrepairable.extend(
            failures
                .iter()
                .filter(|f| !names::path_has_decomposed_component(&f.path))
                .map(|f| skipped_from(f, true)),
        );
    }
    // Rejected, but rclone named nothing and nothing on disk is decomposed:
    // rather than fail silently (as v1 did for three weeks), name suspects.
    let suspects = if offending.is_empty() && still.is_empty() {
        names::suspicious_entries(root)
            .iter()
            .map(|e| {
                let detail = format!(
                    "{} The cloud rejected a name in the last sync; rename this one and sync again.",
                    names::suspicion_reason(&e.name)
                );
                SkippedFile::new(&names::relative(&e.path, root), SkipReason::InvalidName, &detail, false)
            })
            .collect()
    } else {
        Vec::new()
    };
    NameRepair { renamed, unrepairable, suspects }
}

fn skipped_from(f: &FileError, excluded: bool) -> SkippedFile {
    let reason = if f.message.to_lowercase().contains(INVALID_NAME_MARKER) {
        SkipReason::InvalidName
    } else {
        SkipReason::TransferFailed
    };
    SkippedFile::new(&f.path, reason, &f.message, excluded)
}

/// Nothing recognised: rclone's own cause beats an exit code nobody can act
/// on. Its critical error names the cause; the closing summary lines do not.
fn unrecognised_failure(code: i32, lines: &[String]) -> String {
    const CRITICAL: &str = "Bisync critical error: ";
    let lines: Vec<&str> = lines.iter().map(|l| l.trim()).filter(|l| !l.is_empty()).collect();
    let cause = lines.iter().find_map(|l| l.strip_prefix(CRITICAL)).or_else(|| {
        lines.iter().copied().find(|l| !l.starts_with("Failed to bisync") && !l.starts_with("Bisync aborted"))
    });
    match cause {
        Some(c) => {
            format!("The sync stopped: {}.", c.trim_end_matches('.').chars().take(200).collect::<String>())
        }
        None => format!("The sync stopped with an error (rclone code {code})."),
    }
}

#[cfg(test)]
mod unrecognised_tests {
    #[test]
    fn names_the_cause_not_the_summary() {
        let lines: Vec<String> = [
            "error reading source root directory: directory not found",
            "Bisync critical error: directory not found",
            "Bisync aborted. Must run --resync to recover.",
            "Failed to bisync with 2 errors: last error was: bisync aborted",
        ]
        .map(String::from)
        .to_vec();
        assert_eq!(super::unrecognised_failure(7, &lines), "The sync stopped: directory not found.");
        assert_eq!(super::unrecognised_failure(7, &[]), "The sync stopped with an error (rclone code 7).");
    }
}
