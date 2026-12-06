//! Connecting a cloud account through rclone, and changing its password.
//!
//! rclone keeps the credentials (obscured, in its own `rclone.conf`); Markha
//! keeps none. A login and password are checked with the provider before
//! anything is written, so a typo never leaves a half-made connection behind,
//! and a new password replaces the old one only after the provider accepts it.
//!
//! A password never appears in plain text on a command line. It reaches rclone
//! on stdin to be obscured, then travels in an environment variable for the
//! check. `config create` and `config update` take the obscured form as an
//! argument because rclone offers no other way; only the same user can read
//! another process's arguments, and that user can read `rclone.conf` anyway.
//! Browser sign-in runs inside rclone, so the token never leaves it.
//!
//! Every option goes to rclone as one `key=value` argument: an obscured
//! password can begin with `-`, which as a separate argument rclone would
//! take for a flag.

mod providers;
#[cfg(test)]
mod tests;

pub use providers::{PROVIDERS, Provider, SignIn, provider};

use std::process::Stdio;
use std::time::Duration;

use serde_json::{Map, Value};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio_util::sync::CancellationToken;

use crate::env::Env;
use crate::redact::redact;

/// rclone's fixed address for the browser sign-in callback.
const SIGN_IN_LINK: &str = "http://127.0.0.1:53682/auth";
/// Longest a browser sign-in waits for the person.
pub const SIGN_IN_LIMIT: Duration = Duration::from_secs(10 * 60);
const CHECK_LIMIT: Duration = Duration::from_secs(90);
const QUICK_LIMIT: Duration = Duration::from_secs(30);

#[derive(Clone, Debug, PartialEq, thiserror::Error)]
pub enum ConnectError {
    /// The provider turned the sign-in down. rclone's words, redacted.
    #[error("the provider did not accept the sign-in: {0}")]
    Rejected(String),
    #[error("the provider could not be reached: {0}")]
    Unreachable(String),
    /// Another browser sign-in still holds rclone's callback port.
    #[error("another browser sign-in is still open")]
    Busy,
    #[error("sign-in cancelled")]
    Cancelled,
    #[error("sign-in took too long")]
    TimedOut,
    #[error("no connection named {0}")]
    UnknownRemote(String),
    #[error("a connection named {0} already exists")]
    NameTaken(String),
    #[error("rclone failed: {0}")]
    Rclone(String),
}

/// The connections in `rclone.conf`.
pub async fn remote_names(env: &Env) -> Result<Vec<String>, ConnectError> {
    let out = run(command(env, &["listremotes"]), None, QUICK_LIMIT).await?;
    if !out.ok {
        return Err(ConnectError::Rclone(last_message(&out.stderr)));
    }
    Ok(out
        .stdout
        .lines()
        .map(|l| l.trim().trim_end_matches(':').to_string())
        .filter(|n| !n.is_empty())
        .collect())
}

/// An rclone-safe connection name from what the person called the cloud:
/// ASCII letters, digits and dashes, or `fallback` when nothing is left.
pub fn base_name(display: &str, fallback: &str) -> String {
    let mapped: String = display
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '-' })
        .collect();
    let joined = mapped.split('-').filter(|p| !p.is_empty()).collect::<Vec<_>>().join("-");
    if joined.is_empty() { fallback.to_string() } else { joined }
}

/// `base`, or `base2`, `base3`… whichever is free.
pub fn unique_name(base: &str, taken: &[String]) -> String {
    let base = if base.is_empty() { "cloud" } else { base };
    let free = |n: &String| !taken.iter().any(|t| t == n);
    std::iter::once(base.to_string())
        .chain((2..).map(|n| format!("{base}{n}")))
        .find(free)
        .unwrap_or_default()
}

/// Check a login and password with the provider, then save them as `remote`.
pub async fn connect_with_password(
    env: &Env,
    backend: &str,
    options: &[(&str, &str)],
    remote: &str,
    user: &str,
    password: &str,
) -> Result<(), ConnectError> {
    ensure_free(env, remote).await?;
    let obscured = obscure(env, password).await?;
    let mut vars: Vec<(String, String)> =
        options.iter().map(|(k, v)| (option_var(backend, k), (*v).to_string())).collect();
    vars.push((option_var(backend, "user"), user.to_string()));
    vars.push((option_var(backend, "pass"), obscured.clone()));
    check(env, &format!(":{backend}:"), &vars).await?;

    let mut args = vec!["config".to_string(), "create".into(), remote.into(), backend.into()];
    args.extend(options.iter().map(|(k, v)| format!("{k}={v}")));
    args.extend([format!("user={user}"), format!("pass={obscured}"), "--no-obscure".into()]);
    let out = run(command(env, &args), None, QUICK_LIMIT).await?;
    if !out.ok {
        return Err(ConnectError::Rclone(last_message(&out.stderr)));
    }
    Ok(())
}

/// Sign in on the provider's page and save the connection as `remote`.
/// rclone opens the browser itself; `on_link` gets the page's address for a
/// "didn't open?" button.
pub async fn connect_in_browser(
    env: &Env,
    backend: &str,
    options: &[(&str, &str)],
    remote: &str,
    on_link: impl Fn(String) + Send,
    cancel: CancellationToken,
) -> Result<(), ConnectError> {
    ensure_free(env, remote).await?;
    let mut args = vec!["config".to_string(), "create".into(), remote.into(), backend.into()];
    args.extend(options.iter().map(|(k, v)| format!("{k}={v}")));
    let mut cmd = command(env, &args);
    cmd.stdout(Stdio::null());
    let mut child = cmd.spawn().map_err(|e| ConnectError::Rclone(format!("could not start rclone: {e}")))?;
    let stderr = child.stderr.take().ok_or_else(|| ConnectError::Rclone("no stderr".into()))?;

    let waited = tokio::select! {
        _ = cancel.cancelled() => Err(ConnectError::Cancelled),
        _ = tokio::time::sleep(SIGN_IN_LIMIT) => Err(ConnectError::TimedOut),
        tail = read_sign_in(stderr, &on_link) => Ok(tail),
    };
    let tail = match waited {
        Ok(tail) => tail,
        Err(e) => {
            let _ = child.kill().await;
            discard_if_present(env, remote).await;
            return Err(e);
        }
    };
    let status = child.wait().await.map_err(|e| ConnectError::Rclone(e.to_string()))?;
    if !status.success() {
        discard_if_present(env, remote).await;
        return Err(if tail.contains("address already in use") {
            ConnectError::Busy
        } else {
            classify(&tail)
        });
    }
    if let Err(e) = check(env, &format!("{remote}:"), &[]).await {
        discard_if_present(env, remote).await;
        return Err(e);
    }
    Ok(())
}

/// Give a saved connection a new password, once the provider accepts it.
pub async fn change_password(env: &Env, remote: &str, password: &str) -> Result<(), ConnectError> {
    let section = remote_section(env, remote).await?;
    let backend = section.get("type").and_then(Value::as_str).unwrap_or_default().to_string();
    let obscured = obscure(env, password).await?;
    // Everything the connection has except the old secret and the token
    // issued for it, so the check signs in with the new password alone.
    let mut vars: Vec<(String, String)> = section
        .iter()
        .filter(|(k, _)| !matches!(k.as_str(), "type" | "pass" | "token"))
        .filter_map(|(k, v)| v.as_str().map(|v| (option_var(&backend, k), v.to_string())))
        .collect();
    vars.push((option_var(&backend, "pass"), obscured.clone()));
    check(env, &format!(":{backend}:"), &vars).await?;

    let args = ["config", "update", remote, &format!("pass={obscured}"), "--no-obscure"];
    let out = run(command(env, &args), None, QUICK_LIMIT).await?;
    if !out.ok {
        return Err(ConnectError::Rclone(last_message(&out.stderr)));
    }
    Ok(())
}

/// Delete a connection from `rclone.conf`. Files are not touched.
pub async fn delete_remote(env: &Env, remote: &str) -> Result<(), ConnectError> {
    let out = run(command(env, &["config", "delete", remote]), None, QUICK_LIMIT).await?;
    if !out.ok {
        return Err(ConnectError::Rclone(last_message(&out.stderr)));
    }
    Ok(())
}

async fn ensure_free(env: &Env, remote: &str) -> Result<(), ConnectError> {
    if remote_names(env).await?.iter().any(|n| n == remote) {
        return Err(ConnectError::NameTaken(remote.into()));
    }
    Ok(())
}

async fn discard_if_present(env: &Env, remote: &str) {
    if remote_names(env).await.is_ok_and(|names| names.iter().any(|n| n == remote)) {
        let _ = delete_remote(env, remote).await;
    }
}

async fn remote_section(env: &Env, remote: &str) -> Result<Map<String, Value>, ConnectError> {
    let out = run(command(env, &["config", "dump"]), None, QUICK_LIMIT).await?;
    if !out.ok {
        return Err(ConnectError::Rclone(last_message(&out.stderr)));
    }
    let mut all: Map<String, Value> =
        serde_json::from_str(&out.stdout).map_err(|e| ConnectError::Rclone(e.to_string()))?;
    match all.remove(remote) {
        Some(Value::Object(section)) => Ok(section),
        _ => Err(ConnectError::UnknownRemote(remote.into())),
    }
}

/// Plain text in on stdin, rclone's obscured form out.
async fn obscure(env: &Env, secret: &str) -> Result<String, ConnectError> {
    let out = run(command(env, &["obscure", "-"]), Some(&format!("{secret}\n")), QUICK_LIMIT).await?;
    let obscured = out.stdout.trim();
    if !out.ok || obscured.is_empty() {
        return Err(ConnectError::Rclone(last_message(&out.stderr)));
    }
    Ok(obscured.to_string())
}

/// List the top of a cloud: proof that the sign-in works.
async fn check(env: &Env, remote: &str, vars: &[(String, String)]) -> Result<(), ConnectError> {
    let args = [
        "lsd",
        remote,
        "--max-depth",
        "1",
        "--retries",
        "1",
        "--low-level-retries",
        "2",
        "--contimeout",
        "20s",
        "--timeout",
        "40s",
    ];
    let mut cmd = command(env, &args);
    cmd.envs(vars.iter().map(|(k, v)| (k.as_str(), v.as_str())));
    let out = run(cmd, None, CHECK_LIMIT).await?;
    if out.ok { Ok(()) } else { Err(classify(&out.stderr)) }
}

/// rclone reads a backend option from `RCLONE_<BACKEND>_<OPTION>`.
fn option_var(backend: &str, key: &str) -> String {
    format!("RCLONE_{}_{}", backend, key).to_ascii_uppercase().replace('-', "_")
}

fn classify(stderr: &str) -> ConnectError {
    const OFFLINE: [&str; 7] = [
        "no such host",
        "connection refused",
        "network is unreachable",
        "i/o timeout",
        "tls handshake timeout",
        "context deadline exceeded",
        "no route to host",
    ];
    let lower = stderr.to_ascii_lowercase();
    let reason = last_message(stderr);
    if OFFLINE.iter().any(|m| lower.contains(m)) {
        ConnectError::Unreachable(reason)
    } else {
        ConnectError::Rejected(reason)
    }
}

/// rclone's last message without its timestamp and level, redacted.
fn last_message(stderr: &str) -> String {
    let line = stderr.lines().rev().map(str::trim).find(|l| !l.is_empty()).unwrap_or_default();
    let text = if line.starts_with(|c: char| c.is_ascii_digit()) {
        line.split_once(": ").map_or(line, |(_, rest)| rest)
    } else {
        line
    };
    redact(text).chars().take(300).collect()
}

/// Report the sign-in page's address once; keep the output for errors.
async fn read_sign_in(stderr: impl AsyncRead + Unpin, on_link: &impl Fn(String)) -> String {
    let mut lines = BufReader::new(stderr).lines();
    let mut tail = String::new();
    let mut linked = false;
    while let Ok(Some(line)) = lines.next_line().await {
        if !linked && let Some(at) = line.find(SIGN_IN_LINK) {
            linked = true;
            on_link(line[at..].split_whitespace().next().unwrap_or_default().to_string());
        }
        if tail.len() < 16 * 1024 {
            tail.push_str(&line);
            tail.push('\n');
        }
    }
    tail
}

struct Output {
    ok: bool,
    stdout: String,
    stderr: String,
}

fn command(env: &Env, args: &[impl AsRef<std::ffi::OsStr>]) -> Command {
    let mut cmd = Command::new(&env.rclone);
    cmd.args(args);
    if let Some(conf) = &env.rclone_config {
        cmd.arg("--config").arg(conf);
    }
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
    cmd
}

/// Run to completion within `limit`; the child is killed if it overruns.
async fn run(mut cmd: Command, stdin: Option<&str>, limit: Duration) -> Result<Output, ConnectError> {
    if stdin.is_some() {
        cmd.stdin(Stdio::piped());
    }
    let mut child = cmd.spawn().map_err(|e| ConnectError::Rclone(format!("could not start rclone: {e}")))?;
    if let (Some(text), Some(mut pipe)) = (stdin, child.stdin.take()) {
        pipe.write_all(text.as_bytes()).await.map_err(|e| ConnectError::Rclone(e.to_string()))?;
    }
    match tokio::time::timeout(limit, child.wait_with_output()).await {
        Ok(Ok(out)) => Ok(Output {
            ok: out.status.success(),
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
        }),
        Ok(Err(e)) => Err(ConnectError::Rclone(e.to_string())),
        Err(_) => Err(ConnectError::TimedOut),
    }
}
