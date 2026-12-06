//! `markha-cli check`: a read-only look at the live setup.

use std::path::Path;
use std::process::ExitCode;

use markha_core::config::{AppConfig, LoadOutcome};
use markha_core::instance::InstanceLock;
use markha_core::{Env, filters, locks, skipped};
use serde_json::Value;

pub fn check() -> ExitCode {
    let Some(env) = Env::system(None) else {
        eprintln!("no home directory");
        return ExitCode::FAILURE;
    };
    println!("rclone        {}", env.rclone.display());
    println!("config        {}", env.config_file().display());
    println!("bisync work   {}", env.bisync_workdir.display());
    match InstanceLock::is_held(&env.instance_lock) {
        Some(pid) => println!("instance      held by pid {pid}: v2 will refuse to start until it quits"),
        None => println!("instance      free"),
    }

    let cfg = match AppConfig::load(&env) {
        LoadOutcome::Loaded(c) => c,
        LoadOutcome::Absent => {
            println!("no config.json: nothing to take over");
            return ExitCode::SUCCESS;
        }
        LoadOutcome::Unreadable(why) => {
            println!("PROBLEM config.json unreadable: {why}");
            return ExitCode::FAILURE;
        }
    };

    let mut ok = true;
    match round_trip(&env.config_file(), &serde_json::to_value(&cfg).ok()) {
        None => println!("config save   identical to the file v1 wrote"),
        Some(problem) => {
            ok = false;
            println!("PROBLEM config.json would be rewritten differently: {problem}");
        }
    }
    for p in &cfg.profiles {
        println!("\n{} ({})  {} <-> {}", p.name, p.id, p.local_path, p.remote());
        let list = skipped::load(&p.skipped_path(&env));
        if let Some(problem) = round_trip(&p.skipped_path(&env), &serde_json::to_value(&list).ok()) {
            ok = false;
            println!("  PROBLEM     skipped.json would be rewritten differently: {problem}");
        }
        let held = skipped::quarantined(&list);
        let rendered = filters::render(p, &held);
        let filters_path = p.filters_path(&env);
        let verdict = match std::fs::read(&filters_path) {
            Ok(bytes) if bytes == rendered.as_bytes() => "identical".to_string(),
            Ok(_) => {
                ok = false;
                "DIFFERENT (v2 would force a full re-check)".to_string()
            }
            Err(e) => format!("missing ({e}); written on first run"),
        };
        println!("  filters     {verdict}");
        println!("  skipped     {} held out, {} one-off", held.len(), list.len() - held.len());
        let listings = locks::has_listings(&env.bisync_workdir, &p.local_path);
        println!("  listings    {}", if listings { "present" } else { "absent" });
        if !listings && p.last_sync_epoch > 0.0 {
            ok = false;
            println!("  PROBLEM     synced before but no listings found under the expected session name");
        }
        let exists = Path::new(&p.local_path).is_dir();
        println!("  local dir   {}", if exists { "present" } else { "MISSING" });
        ok &= exists;
    }
    println!(
        "\n{}",
        if ok { "v2 can take over without a re-check." } else { "Fix the problems above first." }
    );
    if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}

/// Where v2's re-serialization of a file would differ from the file itself;
/// `None` when identical or when the file does not exist.
fn round_trip(path: &Path, ours: &Option<Value>) -> Option<String> {
    let bytes = std::fs::read(path).ok()?;
    let Ok(theirs) = serde_json::from_slice::<Value>(&bytes) else {
        return Some("the file is not valid JSON".into());
    };
    let Some(ours) = ours else { return Some("could not serialize".into()) };
    let mut diffs = Vec::new();
    differences("", &theirs, ours, &mut diffs);
    if diffs.is_empty() { None } else { Some(diffs.join(", ")) }
}

fn differences(at: &str, a: &Value, b: &Value, out: &mut Vec<String>) {
    if out.len() >= 10 {
        return;
    }
    match (a, b) {
        (Value::Object(x), Value::Object(y)) => {
            for key in x.keys().chain(y.keys().filter(|k| !x.contains_key(*k))) {
                let path = format!("{at}/{key}");
                match (x.get(key), y.get(key)) {
                    (Some(l), Some(r)) => differences(&path, l, r, out),
                    (Some(_), None) => out.push(format!("{path} dropped")),
                    _ => out.push(format!("{path} added")),
                }
            }
        }
        (Value::Array(x), Value::Array(y)) if x.len() == y.len() => {
            for (i, (l, r)) in x.iter().zip(y).enumerate() {
                differences(&format!("{at}/{i}"), l, r, out);
            }
        }
        // 5 and 5.0 are the same number to every reader.
        (Value::Number(x), Value::Number(y)) if x.as_f64() == y.as_f64() => {}
        _ if a != b => out.push(format!("{at} changes")),
        _ => {}
    }
}
