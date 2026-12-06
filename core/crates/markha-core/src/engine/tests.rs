//! Engine behaviour: instance lock, config ownership, clouds coming and going,
//! the folder watcher reaching the runner.

use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::{Engine, EngineError, EngineListener, StartError};
use crate::config::{AppConfig, LoadOutcome, Profile};
use crate::env::Env;
use crate::instance::InstanceLock;
use crate::rclone::Transfer;
use crate::runner::Command;
use crate::status::{Notification, Snapshot};
use crate::testutil::{FakeRclone, fast_timing};

#[derive(Default)]
struct Recorder {
    snapshots: Mutex<Vec<Snapshot>>,
    removed: Mutex<Vec<String>>,
}

impl EngineListener for Recorder {
    fn cloud_changed(&self, snapshot: Snapshot) {
        self.snapshots.lock().expect("lock").push(snapshot);
    }
    fn cloud_removed(&self, id: String) {
        self.removed.lock().expect("lock").push(id);
    }
    fn notify(&self, _: Notification) {}
    fn run_finished(&self, _: String, _: bool, _: Vec<Transfer>) {}
}

fn profile(root: &Path, name: &str) -> Profile {
    let local = root.join(name);
    std::fs::create_dir_all(&local).expect("mkdir");
    let mut p = Profile::new(name, ":local", local.to_str().expect("utf8"), "local");
    p.remote_path = root.join(format!("{name}-remote")).to_string_lossy().into_owned();
    p.last_sync_epoch = crate::fsutil::now_epoch() - 10.0;
    p.debounce_seconds = 0.5;
    p
}

async fn eventually(what: &str, check: impl Fn() -> bool) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    while !check() {
        assert!(tokio::time::Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn saved(env: &Env) -> AppConfig {
    match AppConfig::load(env) {
        LoadOutcome::Loaded(c) => c,
        other => panic!("config not loaded: {other:?}"),
    }
}

#[tokio::test]
async fn refuses_to_start_while_another_markha_holds_the_lock() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let env = Env::sandbox(tmp.path(), FakeRclone::new(tmp.path()).path());
    let _v1 = InstanceLock::acquire(&env.instance_lock).expect("lock");
    let err = Engine::start(env, fast_timing(), Arc::new(Recorder::default())).err();
    assert_eq!(err, Some(StartError::AlreadyRunning { holder_pid: Some(std::process::id()) }));
}

#[tokio::test]
async fn unreadable_config_is_reported_and_left_alone() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let env = Env::sandbox(tmp.path(), FakeRclone::new(tmp.path()).path());
    std::fs::create_dir_all(&env.config_dir).expect("mkdir");
    std::fs::write(env.config_file(), "{ half a file").expect("write");
    let err = Engine::start(env.clone(), fast_timing(), Arc::new(Recorder::default())).err();
    assert!(matches!(err, Some(StartError::ConfigUnreadable(_))));
    assert_eq!(std::fs::read_to_string(env.config_file()).expect("read"), "{ half a file");
}

#[tokio::test]
async fn clouds_are_added_persisted_paused_and_removed() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let root = tmp.path().canonicalize().expect("canonical");
    let env = Env::sandbox(&root, FakeRclone::new(&root).path());
    let recorder = Arc::new(Recorder::default());
    let engine = Engine::start(env.clone(), fast_timing(), recorder.clone()).expect("start");

    let id = engine.add_cloud(profile(&root, "Work")).expect("add");
    assert_eq!(id, "work");
    let overlap = Profile { id: String::new(), ..profile(&root, "Work") };
    assert!(matches!(engine.add_cloud(overlap), Err(EngineError::InvalidProfile(_))));
    assert_eq!(saved(&env).profiles.len(), 1);

    engine.send(&id, Command::Pause { until_epoch: None }).expect("send");
    eventually("pause persisted", || saved(&env).profiles[0].paused).await;
    eventually("snapshot reached the interface", || {
        recorder.snapshots.lock().expect("lock").iter().any(|s| s.profile.paused)
    })
    .await;

    engine.remove_cloud(&id).await.expect("remove");
    assert!(saved(&env).profiles.is_empty());
    assert!(!env.profile_dir(&id).exists());
    assert_eq!(*recorder.removed.lock().expect("lock"), vec![id.clone()]);
    assert_eq!(engine.send(&id, Command::Resume), Err(EngineError::UnknownCloud(id)));
    engine.shutdown().await;
    drop(engine);
    assert!(InstanceLock::acquire(&env.instance_lock).is_ok(), "dropping the engine releases the lock");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_local_change_starts_a_sync_but_an_excluded_one_does_not() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let root = tmp.path().canonicalize().expect("canonical");
    let fake = FakeRclone::new(&root);
    fake.script("default", 0, "");
    let env = Env::sandbox(&root, fake.path());
    let engine = Engine::start(env, fast_timing(), Arc::new(Recorder::default())).expect("start");
    let p = profile(&root, "Home");
    let local = std::path::PathBuf::from(&p.local_path);
    engine.add_cloud(p).expect("add");
    // FSEvents needs a moment before it reports changes for a new stream.
    tokio::time::sleep(Duration::from_millis(500)).await;

    std::fs::create_dir_all(local.join("node_modules")).expect("mkdir");
    std::fs::write(local.join("node_modules/x.js"), "1").expect("write");
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(fake.calls().is_empty(), "excluded folders do not trigger a sync: {:?}", fake.calls());

    std::fs::write(local.join("notes.txt"), "hello").expect("write");
    eventually("the watcher's sync", || fake.calls().len() == 1).await;
    engine.shutdown().await;
}
