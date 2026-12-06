//! `markha-cli sync-once`: one supervised sync of every cloud, no window.

use std::collections::{HashMap, HashSet};
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use markha_core::Env;
use markha_core::engine::{Engine, EngineListener};
use markha_core::rclone::Transfer;
use markha_core::runner::{Command, Timing};
use markha_core::status::{Notification, Snapshot};
use tokio::sync::mpsc;

pub fn sync_once(limit_minutes: u64) -> ExitCode {
    let Some(env) = Env::system(None) else {
        eprintln!("no home directory");
        return ExitCode::FAILURE;
    };
    let runtime = match tokio::runtime::Builder::new_multi_thread().enable_all().build() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("no runtime: {e}");
            return ExitCode::FAILURE;
        }
    };
    runtime.block_on(run(env, Duration::from_secs(limit_minutes * 60)))
}

async fn run(env: Env, limit: Duration) -> ExitCode {
    let (done, mut finished) = mpsc::unbounded_channel();
    let listener = Arc::new(Print { done, started: Instant::now(), last: Mutex::new(HashMap::new()) });
    // No sync on its own: exactly the one asked for below.
    let timing = Timing { startup_delay: Duration::from_secs(30 * 24 * 3600), ..Timing::default() };
    let engine = match Engine::start(env, timing, listener) {
        Ok(engine) => engine,
        Err(e) => {
            eprintln!("engine did not start: {e:?}");
            return ExitCode::FAILURE;
        }
    };
    let mut pending: HashSet<String> = engine.clouds().into_iter().map(|s| s.profile.id).collect();
    for id in &pending {
        let _ = engine.send(id, Command::SyncNow { resync: false });
    }
    let mut all_ok = true;
    let deadline = tokio::time::sleep(limit);
    tokio::pin!(deadline);
    while !pending.is_empty() {
        tokio::select! {
            Some((id, ok)) = finished.recv() => {
                pending.remove(&id);
                all_ok &= ok;
            }
            _ = &mut deadline => {
                println!("time limit reached; stopping");
                all_ok = false;
                break;
            }
        }
    }
    engine.shutdown().await;
    println!("{}", if all_ok { "all clouds synced" } else { "not every cloud synced" });
    if all_ok { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}

struct Print {
    done: mpsc::UnboundedSender<(String, bool)>,
    started: Instant,
    /// Per cloud: the status last printed and when.
    last: Mutex<HashMap<String, (String, Instant)>>,
}

impl Print {
    fn stamp(&self) -> String {
        format!("+{:>4}s", self.started.elapsed().as_secs())
    }
}

impl EngineListener for Print {
    fn cloud_changed(&self, s: Snapshot) {
        let status = format!("{:?}", s.status);
        let mut last = self.last.lock().unwrap_or_else(|p| p.into_inner());
        let previous = last.get(&s.profile.id);
        let due = previous.is_none_or(|(st, at)| *st != status || at.elapsed() > Duration::from_secs(30));
        if !due {
            return;
        }
        let progress = s
            .progress
            .map(|p| {
                let st = p.stats;
                format!(
                    "{} listed {}, files {}/{}, {} B",
                    if p.resync { " RE-CHECK" } else { "" },
                    st.listed,
                    st.transfers,
                    st.total_transfers,
                    st.bytes
                )
            })
            .unwrap_or_default();
        println!("{} {}: {status}{progress}", self.stamp(), s.profile.name);
        last.insert(s.profile.id, (status, Instant::now()));
    }

    fn cloud_removed(&self, _id: String) {}

    fn notify(&self, n: Notification) {
        println!("{} notification: {} | {}", self.stamp(), n.title, n.body);
    }

    fn run_finished(&self, cloud_id: String, ok: bool, transfers: Vec<Transfer>) {
        println!("{} {cloud_id}: run finished ok={ok}, {} change(s)", self.stamp(), transfers.len());
        for t in transfers.iter().take(40) {
            println!("    {} {}", t.action, t.path);
        }
        let _ = self.done.send((cloud_id, ok));
    }
}
