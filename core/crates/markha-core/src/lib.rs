//! Markha's sync engine: everything except the user interface.
//!
//! The macOS app (SwiftUI) and the Windows app (WinUI) both sit on this crate.
//! It owns the per-cloud state machine, the rclone supervision, the name repair
//! and the skipped-files bookkeeping, so the hard-won behaviour exists exactly
//! once.
//!
//! rclone does the actual transfer work. Markha never reimplements sync: it
//! prepares each run, launches `rclone bisync` with JSON logging, reads the
//! structured output, and decides what happens next.

pub mod config;
pub mod connect;
pub mod deletions;
pub mod engine;
pub mod env;
pub mod failure;
pub mod filters;
pub mod instance;
pub mod locks;
pub mod logfile;
pub mod names;
pub mod notify;
pub mod rclone;
pub mod redact;
pub mod runner;
pub mod skipped;
pub mod status;
pub mod update;
pub mod watcher;

mod fsutil;
mod sys;
#[cfg(test)]
mod testutil;

pub use config::{AppConfig, LoadOutcome, Profile};
pub use env::Env;
pub use runner::{Command, RunnerHandle};
pub use status::{Event, Progress, Snapshot, SyncStatus};
