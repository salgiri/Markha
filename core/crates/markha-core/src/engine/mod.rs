//! All clouds together: the config file, one runner and one folder watcher per
//! cloud, and the bridge to the interface.
//!
//! The engine is the only writer of `config.json`. Runners report profile
//! changes (pause, last sync time, new settings) as events; the engine applies
//! them to its copy and saves atomically.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard};

use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::config::{AppConfig, LoadOutcome, Profile, slug};
use crate::env::Env;
use crate::instance::{InstanceLock, LockError};
use crate::rclone::Transfer;
use crate::runner::{self, Command, RunnerHandle, Timing};
use crate::status::{Event, Notification, Snapshot};
use crate::watcher::FolderWatcher;

/// What the interface implements to hear from the engine. Called from
/// background threads; implementations hop to their UI thread themselves.
pub trait EngineListener: Send + Sync + 'static {
    fn cloud_changed(&self, snapshot: Snapshot);
    fn cloud_removed(&self, id: String);
    fn notify(&self, notification: Notification);
    fn run_finished(&self, cloud_id: String, ok: bool, transfers: Vec<Transfer>);
}

#[derive(Debug, PartialEq)]
pub enum StartError {
    /// Another Markha (v1 or v2) is running for this account.
    AlreadyRunning {
        holder_pid: Option<u32>,
    },
    /// `config.json` exists but cannot be read. Never overwritten: the user's
    /// clouds are in there.
    ConfigUnreadable(String),
    Io(String),
}

#[derive(Debug, PartialEq)]
pub enum EngineError {
    UnknownCloud(String),
    InvalidProfile(String),
    Io(String),
}

struct Cloud {
    handle: RunnerHandle,
    watcher: Option<FolderWatcher>,
    forward: JoinHandle<()>,
}

struct State {
    config: AppConfig,
    clouds: BTreeMap<String, Cloud>,
}

pub struct Engine {
    /// The runtime the engine started on. Every task is spawned through it, so
    /// the engine's methods work from any thread (the Swift main thread too).
    rt: tokio::runtime::Handle,
    env: Env,
    timing: Timing,
    state: Arc<Mutex<State>>,
    events: mpsc::UnboundedSender<Event>,
    listener: Arc<dyn EngineListener>,
    pump: JoinHandle<()>,
    _lock: InstanceLock,
}

impl Engine {
    /// Take the instance lock, load the config and start every cloud. Must be
    /// called inside a tokio runtime; afterwards any thread may call in.
    pub fn start(env: Env, timing: Timing, listener: Arc<dyn EngineListener>) -> Result<Engine, StartError> {
        let lock = InstanceLock::acquire(&env.instance_lock).map_err(|e| match e {
            LockError::Held { holder_pid } => StartError::AlreadyRunning { holder_pid },
            LockError::Io(m) => StartError::Io(m),
        })?;
        let config = match AppConfig::load(&env) {
            LoadOutcome::Loaded(c) => {
                if let Err(e) = c.backup(&env) {
                    tracing::warn!(error = %e, "could not back up config.json");
                }
                c
            }
            LoadOutcome::Absent => AppConfig::default(),
            LoadOutcome::Unreadable(why) => return Err(StartError::ConfigUnreadable(why)),
        };
        let state = Arc::new(Mutex::new(State { config: config.clone(), clouds: BTreeMap::new() }));
        let (events, rx) = mpsc::unbounded_channel();
        let rt = tokio::runtime::Handle::current();
        let pump = rt.spawn(pump_events(rx, state.clone(), env.clone(), listener.clone()));
        let engine = Engine { rt, env, timing, state, events, listener, pump, _lock: lock };
        for profile in config.profiles {
            engine.spawn_cloud(profile);
        }
        Ok(engine)
    }

    pub fn clouds(&self) -> Vec<Snapshot> {
        self.lock().clouds.values().map(|c| c.handle.snapshot()).collect()
    }

    pub fn env(&self) -> &Env {
        &self.env
    }

    /// Whether any cloud syncs through this rclone connection.
    pub fn uses_remote(&self, remote_name: &str) -> bool {
        self.lock().config.profiles.iter().any(|p| p.remote_name == remote_name)
    }

    pub fn send(&self, cloud_id: &str, command: Command) -> Result<(), EngineError> {
        let state = self.lock();
        let cloud = state.clouds.get(cloud_id).ok_or_else(|| EngineError::UnknownCloud(cloud_id.into()))?;
        cloud.handle.send(command);
        Ok(())
    }

    /// Add a cloud whose rclone remote already exists. Returns its id.
    pub fn add_cloud(&self, mut profile: Profile) -> Result<String, EngineError> {
        if profile.remote_name.is_empty() || profile.local_path.is_empty() {
            return Err(EngineError::InvalidProfile("a cloud needs a remote and a local folder".into()));
        }
        {
            let mut state = self.lock();
            if profile.id.is_empty() {
                profile.id = slug(&profile.name);
            }
            let base = profile.id.clone();
            let mut n = 2;
            while state.config.profiles.iter().any(|p| p.id == profile.id) {
                profile.id = format!("{base}-{n}");
                n += 1;
            }
            if state.config.profiles.iter().any(|p| folders_overlap(&p.local_path, &profile.local_path)) {
                return Err(EngineError::InvalidProfile(
                    "another cloud already syncs this folder, or a folder inside or around it".into(),
                ));
            }
            state.config.profiles.push(profile.clone());
            state.config.save(&self.env).map_err(|e| EngineError::Io(e.to_string()))?;
        }
        let id = profile.id.clone();
        self.spawn_cloud(profile);
        Ok(id)
    }

    /// Change a cloud's settings. A new folder or new exclusions restart the
    /// folder watcher.
    pub fn update_cloud(&self, profile: Profile) -> Result<(), EngineError> {
        let mut state = self.lock();
        let cloud =
            state.clouds.get_mut(&profile.id).ok_or_else(|| EngineError::UnknownCloud(profile.id.clone()))?;
        let old = cloud.handle.snapshot().profile;
        let rewatch = old.local_path != profile.local_path
            || old.exclude_folders != profile.exclude_folders
            || old.exclude_names != profile.exclude_names;
        if rewatch {
            cloud.watcher = start_watcher(&profile, &cloud.handle);
        }
        cloud.handle.send(Command::UpdateProfile(Box::new(profile)));
        Ok(())
    }

    /// Stop syncing a cloud and forget it. Files on this computer and in the
    /// cloud are left untouched; only Markha's own state for it is removed.
    pub async fn remove_cloud(&self, cloud_id: &str) -> Result<(), EngineError> {
        let cloud = {
            let mut state = self.lock();
            let cloud =
                state.clouds.remove(cloud_id).ok_or_else(|| EngineError::UnknownCloud(cloud_id.into()))?;
            state.config.profiles.retain(|p| p.id != cloud_id);
            state.config.save(&self.env).map_err(|e| EngineError::Io(e.to_string()))?;
            cloud
        };
        drop(cloud.watcher);
        cloud.handle.stop().await;
        cloud.forward.abort();
        let _ = std::fs::remove_dir_all(self.env.profile_dir(cloud_id));
        self.listener.cloud_removed(cloud_id.to_string());
        Ok(())
    }

    /// Stop every cloud (in parallel, each bounded by the runner's own
    /// deadline) and save the config. The instance lock is released when the
    /// engine is dropped.
    pub async fn shutdown(&self) {
        let clouds: Vec<Cloud> = std::mem::take(&mut self.lock().clouds).into_values().collect();
        let stops =
            clouds.iter().map(|c| c.handle.clone()).map(|h| self.rt.spawn(async move { h.stop().await }));
        let stops: Vec<_> = stops.collect();
        for s in stops {
            let _ = s.await;
        }
        for c in clouds {
            c.forward.abort();
        }
        self.pump.abort();
        let config = self.lock().config.clone();
        if let Err(e) = config.save(&self.env) {
            tracing::error!(error = %e, "could not save config.json on shutdown");
        }
    }

    fn spawn_cloud(&self, profile: Profile) {
        let _ctx = self.rt.enter();
        let handle =
            runner::spawn(profile.clone(), self.env.clone(), self.events.clone(), self.timing.clone());
        let watcher = start_watcher(&profile, &handle);
        let forward = tokio::spawn(forward_snapshots(handle.clone(), self.listener.clone()));
        self.lock().clouds.insert(profile.id.clone(), Cloud { handle, watcher, forward });
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

/// Same folder, or one inside the other: two clouds would then sync the same
/// files and each treat the other's downloads as local edits.
fn folders_overlap(a: &str, b: &str) -> bool {
    let a = std::path::Path::new(a);
    let b = std::path::Path::new(b);
    a.starts_with(b) || b.starts_with(a)
}

fn start_watcher(profile: &Profile, handle: &RunnerHandle) -> Option<FolderWatcher> {
    match FolderWatcher::start(profile, handle.clone()) {
        Ok(w) => Some(w),
        Err(e) => {
            // Sync still runs on its timer; only instant pickup is lost.
            tracing::warn!(cloud = %profile.id, error = %e, "folder watcher unavailable");
            None
        }
    }
}

/// Pass every snapshot change to the interface, starting with the current one.
async fn forward_snapshots(handle: RunnerHandle, listener: Arc<dyn EngineListener>) {
    let mut rx = handle.subscribe();
    listener.cloud_changed(rx.borrow_and_update().clone());
    while rx.changed().await.is_ok() {
        let snapshot = rx.borrow_and_update().clone();
        listener.cloud_changed(snapshot);
    }
}

/// Apply runner events: persist profile changes, pass the rest on.
async fn pump_events(
    mut rx: mpsc::UnboundedReceiver<Event>,
    state: Arc<Mutex<State>>,
    env: Env,
    listener: Arc<dyn EngineListener>,
) {
    while let Some(event) = rx.recv().await {
        match event {
            Event::ProfileChanged(profile) => {
                let config = {
                    let mut s = state.lock().unwrap_or_else(|p| p.into_inner());
                    let Some(slot) = s.config.profiles.iter_mut().find(|p| p.id == profile.id) else {
                        continue; // removed meanwhile
                    };
                    *slot = profile;
                    s.config.clone()
                };
                if let Err(e) = config.save(&env) {
                    tracing::error!(error = %e, "could not save config.json");
                }
            }
            Event::Notify(n) => listener.notify(n),
            Event::RunFinished { profile_id, ok, transfers } => {
                listener.run_finished(profile_id, ok, transfers)
            }
        }
    }
}

#[cfg(test)]
mod tests;
