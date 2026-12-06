//! The bridge the native apps link: one `MarkhaEngine` object plus an observer
//! the app implements. UniFFI generates the Swift (and later C#) side.
//!
//! The engine runs on its own tokio runtime, so the app never needs one. Calls
//! that return quickly are plain functions; the two that wait for rclone to
//! stop (`remove_cloud`, `shutdown`) are `async` so the UI thread never blocks.

mod connect;
mod types;
mod update;

use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use markha_core::config::Profile;
use markha_core::engine::{Engine, EngineError, EngineListener, StartError};
use markha_core::rclone::Transfer;
use markha_core::runner::{Command, Timing};
use markha_core::status::{Notification, Snapshot};
use markha_core::{Env, env, logfile};
use tokio::runtime::Runtime;
use tokio::sync::oneshot;
use tokio_util::sync::CancellationToken;

pub use connect::*;
pub use types::*;
pub use update::*;

uniffi::setup_scaffolding!();

/// Start Markha's log file (`~/Library/Logs/Markha/markha.log`, or inside the
/// sandbox) and note which Markha is running. Call once, first thing. Returns
/// the file's path, or nothing when it can't be written; Markha still syncs
/// then, it only loses the record.
#[uniffi::export]
pub fn start_log(sandbox_root: Option<String>, app_version: Option<String>) -> Option<String> {
    let path = env_for(None, sandbox_root)?.log_file();
    logfile::init(&path).ok()?;
    tracing::info!(
        version = app_version.as_deref().unwrap_or("unknown"),
        os = std::env::consts::OS,
        arch = std::env::consts::ARCH,
        "Markha started"
    );
    Some(path.to_string_lossy().into_owned())
}

/// The real locations, or everything inside `sandbox_root`.
fn env_for(bundled_rclone: Option<String>, sandbox_root: Option<String>) -> Option<Env> {
    let bundled = bundled_rclone.map(PathBuf::from);
    match sandbox_root {
        Some(root) => {
            let rclone = bundled.or_else(env::find_rclone).unwrap_or_else(|| PathBuf::from("rclone"));
            Some(Env::sandbox(&PathBuf::from(root), rclone))
        }
        None => Env::system(bundled),
    }
}

/// Put a line from the app itself in Markha's log (notification permission,
/// login item), so one file tells the whole story.
#[uniffi::export]
pub fn log_note(text: String) {
    tracing::info!("app: {text}");
}

/// Implemented by the app. Called on background threads.
#[uniffi::export(with_foreign)]
pub trait EngineObserver: Send + Sync {
    fn cloud_changed(&self, cloud: Cloud);
    fn cloud_removed(&self, cloud_id: String);
    fn alert(&self, alert: CloudAlert);
    fn sync_finished(&self, cloud_id: String, ok: bool, changes: Vec<FileChange>);
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct EngineOptions {
    /// The rclone shipped inside the app bundle.
    pub bundled_rclone: Option<String>,
    /// Run entirely inside this folder (config, bisync state, lock). For
    /// tests and demos; never touches the real setup.
    pub sandbox_root: Option<String>,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum MarkhaError {
    #[error("Markha is already running (pid {holder_pid:?})")]
    AlreadyRunning { holder_pid: Option<u32> },
    #[error("config.json can't be read: {reason}")]
    ConfigUnreadable { reason: String },
    #[error("no cloud with id {id}")]
    UnknownCloud { id: String },
    #[error("{reason}")]
    InvalidCloud { reason: String },
    #[error("{reason}")]
    Io { reason: String },
    #[error("the engine has shut down")]
    Stopped,
    /// The provider turned the sign-in down.
    #[error("{reason}")]
    SignInRejected { reason: String },
    /// The provider could not be reached.
    #[error("{reason}")]
    Offline { reason: String },
    /// Another browser sign-in is still open.
    #[error("another browser sign-in is still open")]
    SignInBusy,
    #[error("cancelled")]
    Cancelled,
    #[error("took too long")]
    TimedOut,
}

impl From<EngineError> for MarkhaError {
    fn from(e: EngineError) -> Self {
        match e {
            EngineError::UnknownCloud(id) => MarkhaError::UnknownCloud { id },
            EngineError::InvalidProfile(reason) => MarkhaError::InvalidCloud { reason },
            EngineError::Io(reason) => MarkhaError::Io { reason },
        }
    }
}

#[derive(uniffi::Object)]
pub struct MarkhaEngine {
    runtime: Mutex<Option<Runtime>>,
    engine: Mutex<Option<Arc<Engine>>>,
    /// The browser sign-in in progress, if any.
    sign_in: Mutex<Option<CancellationToken>>,
}

#[uniffi::export]
impl MarkhaEngine {
    /// Take the single-instance lock, load the clouds and start syncing.
    #[uniffi::constructor]
    pub fn start(
        options: EngineOptions,
        observer: Arc<dyn EngineObserver>,
    ) -> Result<Arc<Self>, MarkhaError> {
        let env = env_for(options.bundled_rclone, options.sandbox_root)
            .ok_or(MarkhaError::Io { reason: "no home folder".into() })?;
        tracing::info!(rclone = %env.rclone.display(), "engine starting");
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("markha-engine")
            .build()
            .map_err(|e| MarkhaError::Io { reason: e.to_string() })?;
        let listener: Arc<dyn EngineListener> = Arc::new(Relay(observer));
        let started = {
            let _ctx = runtime.enter();
            Engine::start(env, Timing::default(), listener)
        };
        let engine = started
            .map_err(|e| match e {
                StartError::AlreadyRunning { holder_pid } => MarkhaError::AlreadyRunning { holder_pid },
                StartError::ConfigUnreadable(reason) => MarkhaError::ConfigUnreadable { reason },
                StartError::Io(reason) => MarkhaError::Io { reason },
            })
            .inspect_err(|e| tracing::error!(error = %e, "engine did not start"))?;
        Ok(Arc::new(MarkhaEngine {
            runtime: Mutex::new(Some(runtime)),
            engine: Mutex::new(Some(Arc::new(engine))),
            sign_in: Mutex::new(None),
        }))
    }

    pub fn clouds(&self) -> Vec<Cloud> {
        self.engine().map(|e| e.clouds().into_iter().map(Cloud::from).collect()).unwrap_or_default()
    }

    /// A person asked to sync now: skips any wait after a failure.
    pub fn sync_now(&self, cloud_id: String) -> Result<(), MarkhaError> {
        self.send(&cloud_id, Command::SyncNow { resync: false })
    }

    /// Compare both sides in full (slow on a large cloud).
    pub fn recheck(&self, cloud_id: String) -> Result<(), MarkhaError> {
        self.send(&cloud_id, Command::SyncNow { resync: true })
    }

    /// Pause until a time (Unix seconds), or until resumed.
    pub fn pause(&self, cloud_id: String, until_epoch: Option<f64>) -> Result<(), MarkhaError> {
        self.send(&cloud_id, Command::Pause { until_epoch })
    }

    pub fn resume(&self, cloud_id: String) -> Result<(), MarkhaError> {
        self.send(&cloud_id, Command::Resume)
    }

    /// Put skipped files back in play (all of them when `paths` is absent).
    pub fn retry_skipped(&self, cloud_id: String, paths: Option<Vec<String>>) -> Result<(), MarkhaError> {
        self.send(&cloud_id, Command::RetrySkipped { paths })
    }

    /// Forget skipped entries whose file no longer exists.
    pub fn forget_missing_skipped(&self, cloud_id: String) -> Result<(), MarkhaError> {
        self.send(&cloud_id, Command::ForgetMissingSkipped)
    }

    pub fn update_settings(&self, cloud_id: String, settings: CloudSettings) -> Result<(), MarkhaError> {
        let engine = self.engine().ok_or(MarkhaError::Stopped)?;
        let current = engine
            .clouds()
            .into_iter()
            .find(|s| s.profile.id == cloud_id)
            .ok_or(MarkhaError::UnknownCloud { id: cloud_id })?;
        let profile = Profile {
            name: settings.name,
            local_path: settings.local_path,
            sync_interval_seconds: settings.sync_interval_seconds,
            exclude_folders: settings.exclude_folders,
            exclude_names: settings.exclude_names,
            bwlimit_kbps: settings.bandwidth_kbps,
            ..current.profile
        };
        Ok(engine.update_cloud(profile)?)
    }

    /// Add a cloud whose rclone remote already exists. Returns its id.
    pub fn add_cloud(
        &self,
        name: String,
        provider: String,
        remote_name: String,
        remote_path: String,
        local_path: String,
    ) -> Result<String, MarkhaError> {
        let engine = self.engine().ok_or(MarkhaError::Stopped)?;
        let mut profile = Profile::new(&name, &remote_name, &local_path, &provider);
        if !remote_path.is_empty() {
            profile.remote_path = remote_path;
        }
        Ok(engine.add_cloud(profile)?)
    }

    /// Stop syncing a cloud and forget it. Files are left untouched.
    pub async fn remove_cloud(&self, cloud_id: String) -> Result<(), MarkhaError> {
        let engine = self.engine().ok_or(MarkhaError::Stopped)?;
        self.on_runtime(async move { engine.remove_cloud(&cloud_id).await.map_err(MarkhaError::from) })
            .await?
    }

    /// Stop every cloud and release the instance lock. Call before quitting.
    pub async fn shutdown(&self) {
        let Some(engine) = self.engine.lock().unwrap_or_else(|p| p.into_inner()).take() else { return };
        let _ = self.on_runtime(async move { engine.shutdown().await }).await;
    }
}

impl MarkhaEngine {
    fn engine(&self) -> Option<Arc<Engine>> {
        self.engine.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    fn send(&self, cloud_id: &str, command: Command) -> Result<(), MarkhaError> {
        Ok(self.engine().ok_or(MarkhaError::Stopped)?.send(cloud_id, command)?)
    }

    /// Run `fut` on the engine's runtime and await it from any executor.
    async fn on_runtime<T: Send + 'static>(
        &self,
        fut: impl std::future::Future<Output = T> + Send + 'static,
    ) -> Result<T, MarkhaError> {
        let (tx, rx) = oneshot::channel();
        {
            let runtime = self.runtime.lock().unwrap_or_else(|p| p.into_inner());
            let runtime = runtime.as_ref().ok_or(MarkhaError::Stopped)?;
            runtime.spawn(async move {
                let _ = tx.send(fut.await);
            });
        }
        rx.await.map_err(|_| MarkhaError::Stopped)
    }
}

impl Drop for MarkhaEngine {
    fn drop(&mut self) {
        // Dropping the engine releases the instance lock; the runtime is shut
        // down without blocking, which is safe from any thread.
        self.engine.lock().unwrap_or_else(|p| p.into_inner()).take();
        if let Some(rt) = self.runtime.lock().unwrap_or_else(|p| p.into_inner()).take() {
            rt.shutdown_background();
        }
    }
}

/// Adapts the app's observer to the core's listener.
struct Relay(Arc<dyn EngineObserver>);

impl EngineListener for Relay {
    fn cloud_changed(&self, snapshot: Snapshot) {
        self.0.cloud_changed(snapshot.into());
    }
    fn cloud_removed(&self, id: String) {
        self.0.cloud_removed(id);
    }
    fn notify(&self, notification: Notification) {
        self.0.alert(notification.into());
    }
    fn run_finished(&self, cloud_id: String, ok: bool, transfers: Vec<Transfer>) {
        self.0.sync_finished(cloud_id, ok, transfers.into_iter().map(FileChange::from).collect());
    }
}
