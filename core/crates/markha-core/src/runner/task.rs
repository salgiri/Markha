//! One sync run as a background task: prepare the folder, then rclone.

use std::path::Path;
use std::time::Duration;

use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

use crate::config::Profile;
use crate::env::Env;
use crate::rclone::{self, BisyncOptions, Ended, RunOutcome, Stats};
use crate::{deletions, filters, names};

pub(super) struct RunTask {
    pub env: Env,
    pub profile: Profile,
    pub quarantined: Vec<String>,
    pub resync: bool,
    pub inactivity: Duration,
}

impl RunTask {
    pub async fn run(self, cancel: CancellationToken, stats: mpsc::UnboundedSender<Stats>) -> RunOutcome {
        let RunTask { env, profile, quarantined, resync, inactivity } = self;
        let prep_env = env.clone();
        let prep_profile = profile.clone();
        let prepared =
            tokio::task::spawn_blocking(move || prepare(&prep_env, &prep_profile, &quarantined, resync))
                .await;
        match prepared {
            Ok(Ok(())) => {}
            Ok(Err(e)) => return failed(format!("could not prepare the folder: {e}")),
            Err(e) => return failed(format!("preparation crashed: {e}")),
        }
        let filters = profile.filters_path(&env);
        let args = rclone::bisync_args(&profile, &env, &filters, BisyncOptions { resync, dry_run: false });
        tracing::info!(profile = %profile.id, resync, "starting rclone bisync");
        rclone::run(&env.rclone, &args, cancel, inactivity, move |s| {
            let _ = stats.send(s.clone());
        })
        .await
    }
}

fn failed(message: String) -> RunOutcome {
    RunOutcome {
        ended: Ended::FailedToStart(message),
        file_errors: Vec::new(),
        error_lines: Vec::new(),
        transfers: Vec::new(),
        last_stats: None,
    }
}

/// Before every run: repair decomposed names up front (the most common cause
/// of a wedged bisync, fixed for the price of one walk), and write the filters
/// file if its content changed. Before a re-check, note what was deleted here
/// since the last sync, so the re-check can't bring it back for good.
fn prepare(env: &Env, profile: &Profile, quarantined: &[String], resync: bool) -> std::io::Result<()> {
    names::normalize_tree(Path::new(&profile.local_path));
    let content = filters::render(profile, quarantined);
    filters::write_if_changed(&profile.filters_path(env), &content)?;
    if resync {
        deletions::note_before_recheck(env, profile);
    }
    Ok(())
}
