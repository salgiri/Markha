//! Headless tools for the Markha engine.
//!
//! - `check` reads the live setup without changing anything and reports whether
//!   v2 can take it over as-is: config and skipped lists saved back unchanged,
//!   filters file byte-identical to what v1 wrote (a difference forces a full
//!   re-check of the whole cloud), bisync listings present, rclone found.
//! - `sync-once [minutes]` starts the engine on the live setup, syncs every
//!   cloud once and quits. Refuses to start while another Markha runs.

mod check;
mod sync_once;

use std::process::ExitCode;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("check") => check::check(),
        Some("sync-once") => sync_once::sync_once(args.get(1).and_then(|m| m.parse().ok()).unwrap_or(120)),
        _ => {
            eprintln!("usage: markha-cli check | sync-once [minutes]");
            ExitCode::from(2)
        }
    }
}
