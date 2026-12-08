//! Runner behaviour end to end. One test drives the real rclone between two
//! scratch folders; the rest use a scripted stand-in that replays the failure
//! modes seen on the live Mail.ru remote, so every recovery path runs without
//! a network.

use std::path::{Path, PathBuf};

use std::time::Duration;

use tokio::sync::mpsc;

use super::{Command, RunnerHandle, spawn};
use crate::config::Profile;
use crate::env::{Env, find_rclone};
use crate::fsutil::now_epoch;
use crate::names;
use crate::status::{Event, NotificationKind, Snapshot, SyncStatus};
use crate::testutil::{FakeRclone, fast_timing};

const OFFLINE: &str = r#"{"level":"error","msg":"Bisync critical error: march failed: Post \"https://cloud.mail.ru/api/m1/folder?access_token=SECRET\": dial tcp: lookup cloud.mail.ru: no such host"}"#;
const MARCH_FAILED: &str = r#"{"level":"error","msg":"Bisync critical error: march failed with 3 error(s): first error: error reading destination directory: file error 400 ()"}"#;
const MUST_RESYNC: &str = r#"{"level":"error","msg":"Bisync critical error: march failed with 1 error(s): first error: error reading destination directory: file error 400 ()"}
{"level":"error","msg":"Bisync aborted. Must run --resync to recover."}"#;
const LOCKED: &str = r#"{"level":"error","msg":"Bisync critical error: prior lock file found: /w/x.lck"}"#;

struct Rig {
    _tmp: tempfile::TempDir,
    root: PathBuf,
    handle: RunnerHandle,
    events: mpsc::UnboundedReceiver<Event>,
    seen: Vec<Event>,
}

fn rig_with(rclone: PathBuf, setup: impl FnOnce(&Path, &mut Profile)) -> Rig {
    let tmp = tempfile::tempdir().expect("tempdir");
    let root = tmp.path().canonicalize().expect("canonical");
    let env = Env::sandbox(&root, rclone);
    let local = root.join("local");
    std::fs::create_dir_all(&local).expect("mkdir local");
    let mut profile = Profile::new("Test cloud", ":local", local.to_str().expect("utf8"), "local");
    profile.remote_path = root.join("remote").to_string_lossy().into_owned();
    setup(&root, &mut profile);
    let (tx, events) = mpsc::unbounded_channel();
    let handle = spawn(profile, env, tx, fast_timing());
    Rig { _tmp: tmp, root, handle, events, seen: Vec::new() }
}

async fn wait_for(handle: &RunnerHandle, what: &str, pred: impl Fn(&Snapshot) -> bool) -> Snapshot {
    let mut rx = handle.subscribe();
    let res = tokio::time::timeout(Duration::from_secs(20), rx.wait_for(|s| pred(s))).await;
    match res {
        Ok(Ok(s)) => s.clone(),
        _ => panic!("timed out waiting for {what}; last: {:?}", handle.snapshot().status),
    }
}

impl Rig {
    /// Wait for the next finished run and return the state it left.
    async fn finish_run(&mut self) -> Snapshot {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        loop {
            match tokio::time::timeout_at(deadline, self.events.recv()).await {
                Ok(Some(e @ Event::RunFinished { .. })) => {
                    self.seen.push(e);
                    return self.handle.snapshot();
                }
                Ok(Some(e)) => self.seen.push(e),
                _ => panic!("no run finished; last: {:?}", self.handle.snapshot().status),
            }
        }
    }
}

#[tokio::test]
async fn syncs_two_local_folders_with_real_rclone() {
    let Some(rclone) = find_rclone() else {
        eprintln!("rclone not installed; skipping");
        return;
    };
    let mut rig = rig_with(rclone, |root, _| {
        std::fs::create_dir_all(root.join("remote")).expect("mkdir remote");
        std::fs::write(root.join("local/one.txt"), "hello").expect("write");
    });
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = rig.finish_run().await;
    assert_eq!(snap.status, SyncStatus::Idle, "first sync re-checks by itself");
    assert_eq!(std::fs::read_to_string(rig.root.join("remote/one.txt")).expect("copied"), "hello");
    assert!(snap.profile.last_sync_epoch > 0.0);

    std::fs::write(rig.root.join("remote/two.txt"), "from the cloud").expect("write");
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = rig.finish_run().await;
    assert_eq!(snap.status, SyncStatus::Idle);
    assert!(rig.root.join("local/two.txt").exists(), "a normal run pulls cloud changes");

    let saw_profile_change =
        rig.seen.iter().any(|e| matches!(e, Event::ProfileChanged(p) if p.last_sync_epoch > 0.0));
    assert!(saw_profile_change, "the app is told to persist the last sync time");
    rig.handle.stop().await;
}

#[tokio::test]
async fn offline_cools_off_drops_automatic_requests_then_retries() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    fake.script("run1", 7, OFFLINE).script("default", 0, "");
    let mut rig = rig_with(fake.path(), |_, _| {});
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = rig.finish_run().await;
    let SyncStatus::Error(message) = &snap.status else { panic!("{:?}", snap.status) };
    assert!(message.contains("Can't reach the cloud"), "{message}");
    assert!(snap.next_retry_epoch.is_some_and(|t| t > now_epoch()));

    rig.handle.send(Command::LocalChange);
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert_eq!(fake.calls().len(), 1, "automatic triggers wait out the cool-off");

    let snap = wait_for(&rig.handle, "retry", |s| s.status == SyncStatus::Idle).await;
    assert_eq!(fake.calls().len(), 2, "the cool-off ends with a retry of its own");
    assert!(snap.next_retry_epoch.is_none());
    rig.handle.stop().await;
}

#[tokio::test]
async fn transient_errors_retry_without_recheck_then_back_off() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    fake.script("default", 7, MARCH_FAILED);
    let rig = rig_with(fake.path(), |_, p| p.last_sync_epoch = now_epoch() - 10.0);
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = wait_for(&rig.handle, "error", |s| matches!(s.status, SyncStatus::Error(_))).await;
    assert_eq!(snap.status, SyncStatus::Error("The cloud returned errors (error 400).".into()));
    let calls = fake.calls();
    assert_eq!(calls.len(), 4, "one run and three bounded retries: {calls:?}");
    // A re-check would bring back files deleted here; bisync said a plain
    // retry is safe.
    assert!(calls.iter().all(|c| !c.contains("--resync")), "{calls:?}");
    rig.handle.stop().await;
}

#[tokio::test]
async fn transient_errors_recheck_only_when_bisync_demands_it() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    fake.script("run1", 7, MUST_RESYNC).script("default", 0, "");
    let rig = rig_with(fake.path(), |_, p| p.last_sync_epoch = now_epoch() - 10.0);
    rig.handle.send(Command::SyncNow { resync: false });
    wait_for(&rig.handle, "recovery", |s| s.status == SyncStatus::Idle && fake.calls().len() == 2).await;
    let calls = fake.calls();
    assert!(!calls[0].contains("--resync"));
    assert!(calls[1].contains("--resync --resync-mode newer"), "{calls:?}");
    rig.handle.stop().await;
}

#[tokio::test]
async fn a_recheck_does_not_bring_back_files_deleted_here() {
    let Some(rclone) = find_rclone() else {
        eprintln!("rclone not installed; skipping");
        return;
    };
    let mut rig = rig_with(rclone, |root, _| {
        std::fs::create_dir_all(root.join("remote")).expect("mkdir remote");
        for name in ["one.txt", "two.txt", "three.txt", "gone.txt"] {
            std::fs::write(root.join("local").join(name), name).expect("write");
        }
    });
    rig.handle.send(Command::SyncNow { resync: false });
    assert_eq!(rig.finish_run().await.status, SyncStatus::Idle);
    assert!(rig.root.join("remote/gone.txt").exists());

    std::fs::remove_file(rig.root.join("local/gone.txt")).expect("delete here");
    rig.handle.send(Command::SyncNow { resync: true });
    let snap = rig.finish_run().await;
    assert_eq!(snap.status, SyncStatus::Syncing, "a normal sync follows right away");
    assert!(!rig.root.join("local/gone.txt").exists(), "the re-check's copy went to the Trash again");
    assert!(rig.root.join("Trash/gone.txt").exists());
    let told =
        rig.seen.iter().any(|e| matches!(e, Event::Notify(n) if n.kind == NotificationKind::DeletionsKept));
    assert!(told, "the person is told what Markha did");

    assert_eq!(rig.finish_run().await.status, SyncStatus::Idle);
    assert!(!rig.root.join("remote/gone.txt").exists(), "the next sync deletes it in the cloud too");
    assert!(rig.root.join("remote/one.txt").exists() && rig.root.join("local/one.txt").exists());
    rig.handle.stop().await;
}

#[tokio::test]
async fn decomposed_names_are_repaired_before_rclone_runs() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    fake.script("default", 0, "");
    let mut rig = rig_with(fake.path(), |root, p| {
        p.last_sync_epoch = now_epoch() - 10.0;
        std::fs::create_dir_all(root.join("local/Du\u{308}nien")).expect("mkdir");
    });
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = rig.finish_run().await;
    assert_eq!(snap.status, SyncStatus::Idle);
    let names: Vec<String> =
        names::raw_contents(&rig.root.join("local")).into_iter().map(|e| e.name).collect();
    assert_eq!(names, vec!["D\u{fc}nien".to_string()]);
    rig.handle.stop().await;
}

/// A decomposed name inside a read-only folder cannot be rewritten. It is held
/// out by name, both spellings go into the filters, and sync re-checks.
#[cfg(unix)]
#[tokio::test]
async fn unrewritable_decomposed_name_is_held_out() {
    use std::os::unix::fs::PermissionsExt;
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    let nfd = "ro/Du\u{308}n.pdf";
    let line = format!(
        r#"{{"level":"error","msg":"Failed to copy: invalid characters in object name","object":"{nfd}","objectType":"*mailru.Object"}}"#
    );
    fake.script("run1", 7, &line).script("default", 0, "");
    let mut rig = rig_with(fake.path(), |root, p| {
        p.last_sync_epoch = now_epoch() - 10.0;
        std::fs::create_dir_all(root.join("local/ro")).expect("mkdir");
        std::fs::write(root.join("local").join(nfd), "x").expect("write");
        std::fs::set_permissions(root.join("local/ro"), std::fs::Permissions::from_mode(0o555))
            .expect("chmod");
    });
    rig.handle.send(Command::SyncNow { resync: false });
    rig.finish_run().await;
    let snap = rig.finish_run().await;
    std::fs::set_permissions(rig.root.join("local/ro"), std::fs::Permissions::from_mode(0o755))
        .expect("chmod");

    assert_eq!(snap.status, SyncStatus::Blocked(1));
    assert_eq!(snap.skipped.len(), 1);
    assert_eq!(snap.skipped[0].path, nfd);
    assert!(snap.skipped[0].excluded);
    let calls = fake.calls();
    assert!(calls[1].contains("--resync --resync-mode newer"), "{calls:#?}");
    let filters =
        std::fs::read_to_string(rig.root.join("config/profiles/test-cloud/filters.txt")).expect("filters");
    assert!(filters.contains(&format!("- /{nfd}\n")), "{filters}");
    assert!(filters.contains("- /ro/D\u{fc}n.pdf\n"), "both spellings: {filters}");
    rig.handle.stop().await;
}

#[tokio::test]
async fn rejected_plain_name_is_held_out_by_name() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    let line = r#"{"level":"error","msg":"Failed to copy: invalid characters in object name","object":"docs/plain.txt","objectType":"*mailru.Object"}"#;
    fake.script("run1", 7, line).script("default", 0, "");
    let rig = rig_with(fake.path(), |_, p| p.last_sync_epoch = now_epoch() - 10.0);
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = wait_for(&rig.handle, "blocked", |s| s.status == SyncStatus::Blocked(1)).await;
    assert_eq!(snap.skipped.len(), 1);
    assert!(snap.skipped[0].excluded);
    let filters =
        std::fs::read_to_string(rig.root.join("config/profiles/test-cloud/filters.txt")).expect("filters");
    assert!(filters.contains("- /docs/plain.txt\n- /docs/plain.txt/**\n"), "{filters}");

    rig.handle.send(Command::RetrySkipped { paths: None });
    let snap = wait_for(&rig.handle, "retried", |s| s.status == SyncStatus::Idle).await;
    assert!(snap.skipped.is_empty());
    assert!(fake.calls().last().is_some_and(|c| c.contains("--resync")));
    rig.handle.stop().await;
}

#[tokio::test]
async fn pause_stops_a_running_sync_and_resume_restarts() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    fake.hang("run1");
    fake.script("default", 0, "");
    let rig = rig_with(fake.path(), |_, p| p.last_sync_epoch = now_epoch() - 10.0);
    rig.handle.send(Command::SyncNow { resync: false });
    let launched = tokio::time::Instant::now() + Duration::from_secs(10);
    while fake.calls().is_empty() && tokio::time::Instant::now() < launched {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    rig.handle.send(Command::Pause { until_epoch: None });
    let snap = wait_for(&rig.handle, "paused", |s| s.status == SyncStatus::Paused).await;
    assert!(snap.profile.paused);
    rig.handle.send(Command::SyncNow { resync: false });
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(fake.calls().len(), 1, "a paused cloud does not start rclone");
    rig.handle.send(Command::Resume);
    wait_for(&rig.handle, "resumed", |s| s.status == SyncStatus::Idle && !s.profile.paused).await;
    assert_eq!(fake.calls().len(), 2);
    rig.handle.stop().await;
}

#[tokio::test]
async fn missing_folder_after_a_sync_is_not_recreated() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    let rig = rig_with(fake.path(), |root, p| {
        p.last_sync_epoch = now_epoch() - 10.0;
        p.local_path = root.join("unplugged-drive").to_string_lossy().into_owned();
    });
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = wait_for(&rig.handle, "error", |s| matches!(s.status, SyncStatus::Error(_))).await;
    assert!(matches!(&snap.status, SyncStatus::Error(m) if m.contains("folder on this computer is missing")));
    assert!(!rig.root.join("unplugged-drive").exists());
    assert!(fake.calls().is_empty());
    rig.handle.stop().await;
}

#[tokio::test]
async fn live_lock_is_reported_never_removed() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let fake = FakeRclone::new(tmp.path());
    fake.script("default", 1, LOCKED);
    let rig = rig_with(fake.path(), |root, p| {
        p.last_sync_epoch = now_epoch() - 10.0;
        std::fs::create_dir_all(root.join("bisync")).expect("mkdir");
        let lock = format!(r#"{{"PID":"{}"}}"#, std::process::id());
        std::fs::write(root.join("bisync/session.lck"), lock).expect("lock");
    });
    rig.handle.send(Command::SyncNow { resync: false });
    let snap = wait_for(&rig.handle, "error", |s| matches!(s.status, SyncStatus::Error(_))).await;
    assert_eq!(snap.status, SyncStatus::Error("Another sync of this folder is already running.".into()));
    assert!(rig.root.join("bisync/session.lck").exists());
    rig.handle.stop().await;
}

#[tokio::test]
async fn files_held_out_before_a_restart_show_at_start() {
    use crate::skipped::{self, SkipReason, SkippedFile};
    let rig = rig_with(PathBuf::from("/nonexistent/rclone"), |root, p| {
        let env = Env::sandbox(root, PathBuf::from("rclone"));
        let path = p.skipped_path(&env);
        std::fs::create_dir_all(path.parent().expect("parent")).expect("mkdir");
        let held = SkippedFile {
            path: "Contracts/Договор.pdf".into(),
            reason: SkipReason::InvalidName,
            detail: String::new(),
            excluded: true,
            first_seen_epoch: 1.0,
            last_seen_epoch: 1.0,
        };
        skipped::save(&path, &[held]).expect("save");
    });
    // No run happens (fast timing waits an hour), so this is the state at start.
    wait_for(&rig.handle, "held out at start", |s| s.status == SyncStatus::Blocked(1)).await;
}
