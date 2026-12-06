//! Arguments for one `rclone bisync` run.

use std::path::Path;

use crate::config::Profile;
use crate::env::Env;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct BisyncOptions {
    /// Rebuild both listings from scratch.
    pub resync: bool,
    pub dry_run: bool,
}

/// The full argument list. Arrays only, never a shell string, so names and
/// paths cannot be interpreted by a shell.
pub fn bisync_args(profile: &Profile, env: &Env, filters: &Path, opts: BisyncOptions) -> Vec<String> {
    let mut args: Vec<String> = vec![
        "bisync".into(),
        profile.local_path.clone(),
        profile.remote(),
        "--workdir".into(),
        env.bisync_workdir.to_string_lossy().into_owned(),
        "--filters-file".into(),
        filters.to_string_lossy().into_owned(),
        "--recover".into(),
        "--resilient".into(),
        "--max-lock".into(),
        "2m".into(),
        "--conflict-resolve".into(),
        "newer".into(),
        "--conflict-loser".into(),
        "num".into(),
        "--create-empty-src-dirs".into(),
        // Pace requests so the provider does not throttle us, and ride out
        // transient per-object errors instead of failing the whole run.
        "--tpslimit".into(),
        "12".into(),
        "--tpslimit-burst".into(),
        "12".into(),
        "--transfers".into(),
        "4".into(),
        "--checkers".into(),
        "8".into(),
        "--low-level-retries".into(),
        "10".into(),
        "--retries".into(),
        "3".into(),
        // Structured output: one JSON object per line, per-file errors carry
        // the path, stats lines carry the full core/stats object.
        "--use-json-log".into(),
        "--color".into(),
        "NEVER".into(),
        "--stats".into(),
        "2s".into(),
        "--log-level".into(),
        "INFO".into(),
    ];
    if let Some(conf) = &env.rclone_config {
        args.push("--config".into());
        args.push(conf.to_string_lossy().into_owned());
    }
    if profile.bwlimit_kbps > 0 {
        args.push("--bwlimit".into());
        args.push(format!("{}K", profile.bwlimit_kbps));
    }
    if opts.resync {
        // `--resync` alone means "local wins", which after a long outage
        // overwrites newer cloud files with stale local ones. Keep the newer
        // copy, as ordinary runs already do for conflicts.
        args.extend(["--resync".into(), "--resync-mode".into(), "newer".into()]);
    }
    if opts.dry_run {
        args.push("--dry-run".into());
    }
    args
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn resync_always_prefers_newer() {
        let env = Env::sandbox(Path::new("/s"), PathBuf::from("rclone"));
        let p = Profile { remote_name: "m".into(), local_path: "/l".into(), ..Profile::default() };
        let args = bisync_args(&p, &env, Path::new("/f"), BisyncOptions { resync: true, dry_run: false });
        let joined = args.join(" ");
        assert!(joined.starts_with("bisync /l m:/ --workdir /s/bisync --filters-file /f"), "{joined}");
        assert!(joined.contains("--resync --resync-mode newer"), "{joined}");
        assert!(joined.contains("--use-json-log"));
        assert!(!joined.contains("--bwlimit"));
    }
}
