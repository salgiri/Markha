//! Driving rclone: the arguments for a run, the JSON log it streams, and the
//! supervised child process.

pub mod args;
pub mod log;
pub mod run;

pub use args::{BisyncOptions, bisync_args};
pub use log::{ChangeKind, FileError, LogEvent, Stats, Transfer, Transferring, change_kind};
pub use run::{Ended, RunOutcome, run};
