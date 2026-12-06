//! Real rclone against `rclone serve webdav` with a login: a password-protected
//! provider that runs offline. Browser sign-in uses a scripted stand-in, since
//! a real one needs a person at a browser.

use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use super::*;
use crate::env::find_rclone;

fn sandbox(root: &Path) -> Option<Env> {
    let Some(rclone) = find_rclone() else {
        eprintln!("rclone not installed; skipping");
        return None;
    };
    Some(Env::sandbox(root, rclone))
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0").and_then(|l| l.local_addr()).expect("port").port()
}

/// A WebDAV server that wants user `ana` with `pass`.
struct Server {
    child: std::process::Child,
    url: String,
}

impl Server {
    fn start(rclone: &Path, dir: &Path, port: u16, pass: &str) -> Server {
        let child = std::process::Command::new(rclone)
            .args(["serve", "webdav"])
            .arg(dir)
            .args(["--addr", &format!("127.0.0.1:{port}"), "--user", "ana", "--pass", pass])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("serve webdav");
        let deadline = Instant::now() + Duration::from_secs(10);
        while TcpStream::connect(("127.0.0.1", port)).is_err() {
            assert!(Instant::now() < deadline, "webdav server did not start");
            std::thread::sleep(Duration::from_millis(50));
        }
        Server { child, url: format!("http://127.0.0.1:{port}/") }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn served(root: &Path) -> PathBuf {
    let dir = root.join("served");
    std::fs::create_dir_all(dir.join("Documents")).expect("mkdir");
    dir
}

#[tokio::test]
async fn password_is_checked_before_anything_is_saved() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let Some(env) = sandbox(tmp.path()) else { return };
    let server = Server::start(&env.rclone, &served(tmp.path()), free_port(), "right horse");
    let opts = [("url", server.url.as_str()), ("vendor", "other")];

    let wrong = connect_with_password(&env, "webdav", &opts, "work", "ana", "wrong").await;
    assert!(matches!(wrong, Err(ConnectError::Rejected(_))), "{wrong:?}");
    assert!(remote_names(&env).await.expect("list").is_empty(), "nothing saved after a refusal");

    connect_with_password(&env, "webdav", &opts, "work", "ana", "right horse").await.expect("connect");
    assert_eq!(remote_names(&env).await.expect("list"), ["work"]);
    check(&env, "work:", &[]).await.expect("the saved connection works");
    let conf = std::fs::read_to_string(env.rclone_config.as_ref().expect("conf")).expect("read conf");
    assert!(!conf.contains("right horse"), "rclone.conf holds only the obscured form");

    let again = connect_with_password(&env, "webdav", &opts, "work", "ana", "right horse").await;
    assert_eq!(again, Err(ConnectError::NameTaken("work".into())));
}

#[tokio::test]
async fn a_new_password_replaces_the_old_only_once_accepted() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let Some(env) = sandbox(tmp.path()) else { return };
    let dir = served(tmp.path());
    let port = free_port();
    let server = Server::start(&env.rclone, &dir, port, "old secret");
    let opts = [("url", server.url.as_str()), ("vendor", "other")];
    connect_with_password(&env, "webdav", &opts, "work", "ana", "old secret").await.expect("connect");

    let refused = change_password(&env, "work", "typo").await;
    assert!(matches!(refused, Err(ConnectError::Rejected(_))), "{refused:?}");
    check(&env, "work:", &[]).await.expect("the old password is kept after a refusal");

    // The account's password changes at the provider.
    drop(server);
    let _server = Server::start(&env.rclone, &dir, port, "new secret");
    assert!(check(&env, "work:", &[]).await.is_err(), "the stale password no longer works");
    change_password(&env, "work", "new secret").await.expect("change");
    check(&env, "work:", &[]).await.expect("works with the new password");

    let missing = change_password(&env, "nope", "x").await;
    assert_eq!(missing, Err(ConnectError::UnknownRemote("nope".into())));
}

#[tokio::test]
async fn an_unreachable_provider_is_not_called_a_wrong_password() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let Some(env) = sandbox(tmp.path()) else { return };
    let url = format!("http://127.0.0.1:{}/", free_port());
    let opts = [("url", url.as_str()), ("vendor", "other")];
    let res = connect_with_password(&env, "webdav", &opts, "work", "ana", "pw").await;
    assert!(matches!(res, Err(ConnectError::Unreachable(_))), "{res:?}");
}

/// A stand-in rclone whose `config create` behaves as `script` says.
fn scripted(root: &Path, create: &str) -> Env {
    let path = root.join("rclone");
    let body =
        format!("#!/bin/sh\ncase \"$1 $2\" in\n  \"config create\") {create} ;;\n  *) exit 0 ;;\nesac\n");
    std::fs::write(&path, body).expect("write");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
    }
    Env::sandbox(root, path)
}

#[tokio::test]
async fn browser_sign_in_reports_its_link_and_can_be_cancelled() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let link = "http://127.0.0.1:53682/auth?state=Xy-9";
    let env = scripted(
        tmp.path(),
        &format!(
            "echo \"2026/12/05 16:04:59 NOTICE: If your browser doesn't open automatically go to the \
             following link: {link}\" >&2; exec sleep 30"
        ),
    );
    let seen = Arc::new(Mutex::new(Vec::new()));
    let cancel = CancellationToken::new();
    let task = {
        let (env, seen, cancel) = (env.clone(), seen.clone(), cancel.clone());
        tokio::spawn(async move {
            let on_link = move |url: String| seen.lock().expect("lock").push(url);
            connect_in_browser(&env, "dropbox", &[], "box", on_link, cancel).await
        })
    };
    let deadline = Instant::now() + Duration::from_secs(5);
    while seen.lock().expect("lock").is_empty() {
        assert!(Instant::now() < deadline, "no link reported");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    cancel.cancel();
    let res =
        tokio::time::timeout(Duration::from_secs(3), task).await.expect("stops promptly").expect("join");
    assert_eq!(res, Err(ConnectError::Cancelled));
    assert_eq!(*seen.lock().expect("lock"), [link]);
}

#[tokio::test]
async fn a_second_browser_sign_in_is_reported_busy() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let env = scripted(
        tmp.path(),
        "echo 'Error: listen tcp 127.0.0.1:53682: bind: address already in use' >&2; exit 1",
    );
    let res = connect_in_browser(&env, "dropbox", &[], "box", |_| {}, CancellationToken::new()).await;
    assert_eq!(res, Err(ConnectError::Busy));
}

#[test]
fn names_and_messages() {
    let taken = vec!["mail".to_string(), "mail2".to_string()];
    assert_eq!(unique_name("mail", &taken), "mail3");
    assert_eq!(unique_name("drive", &taken), "drive");
    assert_eq!(unique_name("", &taken), "cloud");
    assert_eq!(base_name("My Cloud", "mailru"), "my-cloud");
    assert_eq!(base_name("Моё облако", "mailru"), "mailru");
    assert_eq!(option_var("mailru", "user"), "RCLONE_MAILRU_USER");
    let stderr = "2026/12/05 16:05:04 CRITICAL: Failed: GET https://x/?access_token=abc123 status 401\n";
    assert_eq!(last_message(stderr), "Failed: GET https://x/?access_token=REDACTED status 401");
    assert!(matches!(classify("dial tcp: lookup cloud.mail.ru: no such host"), ConnectError::Unreachable(_)));
}

#[test]
fn every_provider_has_a_unique_id_and_a_backend() {
    let mut ids: Vec<_> = PROVIDERS.iter().map(|p| p.id).collect();
    ids.sort_unstable();
    ids.dedup();
    assert_eq!(ids.len(), PROVIDERS.len());
    assert!(PROVIDERS.iter().all(|p| !p.backend.is_empty()));
    assert_eq!(provider("mailru").map(|p| p.backend), Some("mailru"));
}
