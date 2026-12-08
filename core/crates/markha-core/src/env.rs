//! Where Markha keeps its state and where rclone lives.
//!
//! Nothing in the engine hard-codes a home-directory path: every location comes
//! from an [`Env`]. Tests build one inside a temporary folder, so a test can
//! never touch the real `~/.config/markha` or the live bisync session.

use std::path::{Path, PathBuf};

#[derive(Clone, Debug)]
pub struct Env {
    /// `~/.config/markha`: `config.json` plus `profiles/<id>/`.
    pub config_dir: PathBuf,
    /// rclone's bisync working directory (listings and lock files). Passed to
    /// every run as `--workdir`, so lock sweeping and partial-listing cleanup
    /// look exactly where rclone writes.
    pub bisync_workdir: PathBuf,
    /// The rclone executable.
    pub rclone: PathBuf,
    /// An explicit `rclone.conf`; `None` uses rclone's own default location.
    pub rclone_config: Option<PathBuf>,
    /// The single-instance lock. On macOS it is the same file v1 locks, so
    /// v1 and v2 can never drive the same cloud at once.
    pub instance_lock: PathBuf,
    /// Where `markha.log` lives.
    pub log_dir: PathBuf,
    /// Where files Markha deletes for the person go: `None` is the system
    /// Trash. A sandbox keeps its own, so tests and demo copies never put
    /// anything in the real one.
    pub trash_dir: Option<PathBuf>,
}

impl Env {
    /// The real locations on this machine. `bundled_rclone` is the copy shipped
    /// inside the app, preferred over anything installed system-wide.
    pub fn system(bundled_rclone: Option<PathBuf>) -> Option<Env> {
        let home = home_dir()?;
        Some(Env {
            config_dir: home.join(".config").join("markha"),
            bisync_workdir: rclone_cache_dir(&home).join("bisync"),
            rclone: bundled_rclone
                .filter(|p| is_executable(p))
                .or_else(find_rclone)
                .unwrap_or_else(|| PathBuf::from("rclone")),
            rclone_config: None,
            instance_lock: app_state_dir(&home).join("instance.lock"),
            log_dir: log_dir(&home),
            trash_dir: None,
        })
    }

    /// Everything inside one folder; for tests and dry experiments.
    pub fn sandbox(root: &Path, rclone: PathBuf) -> Env {
        Env {
            config_dir: root.join("config"),
            bisync_workdir: root.join("bisync"),
            rclone,
            rclone_config: Some(root.join("rclone.conf")),
            instance_lock: root.join("instance.lock"),
            log_dir: root.join("logs"),
            trash_dir: Some(root.join("Trash")),
        }
    }

    pub fn config_file(&self) -> PathBuf {
        self.config_dir.join("config.json")
    }

    pub fn config_backup_file(&self) -> PathBuf {
        self.config_dir.join("config.backup.json")
    }

    pub fn log_file(&self) -> PathBuf {
        self.log_dir.join("markha.log")
    }

    pub fn profile_dir(&self, profile_id: &str) -> PathBuf {
        let id = if profile_id.is_empty() { "default" } else { profile_id };
        self.config_dir.join("profiles").join(id)
    }
}

fn home_dir() -> Option<PathBuf> {
    #[cfg(windows)]
    let var = "USERPROFILE";
    #[cfg(not(windows))]
    let var = "HOME";
    std::env::var_os(var).filter(|v| !v.is_empty()).map(PathBuf::from)
}

/// Where Markha keeps machine-local state (the instance lock).
fn app_state_dir(home: &Path) -> PathBuf {
    if cfg!(target_os = "macos") {
        home.join("Library").join("Application Support").join("Markha")
    } else if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("AppData").join("Local"))
            .join("Markha")
    } else {
        home.join(".local").join("state").join("markha")
    }
}

/// `~/Library/Logs/Markha` on macOS, where Console finds it; v1 logged there too.
fn log_dir(home: &Path) -> PathBuf {
    if cfg!(target_os = "macos") {
        home.join("Library").join("Logs").join("Markha")
    } else {
        app_state_dir(home).join("Logs")
    }
}

/// rclone's cache directory, matching Go's `os.UserCacheDir()` so Markha and a
/// plain `rclone bisync` agree on the same session files.
fn rclone_cache_dir(home: &Path) -> PathBuf {
    if cfg!(target_os = "macos") {
        home.join("Library").join("Caches").join("rclone")
    } else if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("AppData").join("Local"))
            .join("rclone")
    } else {
        std::env::var_os("XDG_CACHE_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".cache"))
            .join("rclone")
    }
}

/// An rclone installed outside the app: Homebrew first, then `PATH`.
pub fn find_rclone() -> Option<PathBuf> {
    let exe = if cfg!(windows) { "rclone.exe" } else { "rclone" };
    let fixed = ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/usr/bin/rclone"];
    fixed
        .iter()
        .map(PathBuf::from)
        .chain(
            std::env::var_os("PATH")
                .map(|p| std::env::split_paths(&p).map(|d| d.join(exe)).collect::<Vec<_>>())
                .unwrap_or_default(),
        )
        .find(|p| is_executable(p))
}

pub fn is_executable(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        path.metadata().map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0).unwrap_or(false)
    }
    #[cfg(not(unix))]
    {
        path.is_file()
    }
}
