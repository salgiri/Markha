//! One Markha per user account.
//!
//! Two copies driving the same folders deleted each other's bisync locks and
//! destroyed the baseline in August 2026. The lock is an exclusive `flock` on
//! the open file (the standard library uses `flock` on macOS and Linux), so the
//! kernel releases it when the process dies for any reason, and it is the very
//! file v1 locks: v1 and v2 exclude each other too.

use std::fs::{File, OpenOptions, TryLockError};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

/// Held for the life of the engine; dropping it releases the lock.
#[derive(Debug)]
pub struct InstanceLock {
    _file: File,
}

#[derive(Debug, PartialEq)]
pub enum LockError {
    /// Another Markha (v1 or v2) holds it. The pid is what the holder wrote,
    /// when readable.
    Held {
        holder_pid: Option<u32>,
    },
    Io(String),
}

impl InstanceLock {
    pub fn acquire(path: &Path) -> Result<InstanceLock, LockError> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|e| LockError::Io(e.to_string()))?;
        }
        let mut file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)
            .map_err(|e| LockError::Io(e.to_string()))?;
        match file.try_lock() {
            Ok(()) => {}
            Err(TryLockError::WouldBlock) => return Err(LockError::Held { holder_pid: read_pid(&mut file) }),
            Err(TryLockError::Error(e)) => return Err(LockError::Io(e.to_string())),
        }
        // Same content as v1 writes: the holder's pid, for a useful message.
        let _ = file.set_len(0);
        let _ = file.seek(SeekFrom::Start(0));
        let _ = writeln!(file, "{}", std::process::id());
        Ok(InstanceLock { _file: file })
    }

    /// Whether another Markha holds the lock right now. Takes and releases it
    /// when free, and never changes the file's content.
    pub fn is_held(path: &Path) -> Option<u32> {
        let mut file = OpenOptions::new().read(true).write(true).open(path).ok()?;
        match file.try_lock() {
            Err(TryLockError::WouldBlock) => Some(read_pid(&mut file).unwrap_or(0)),
            _ => None,
        }
    }
}

fn read_pid(file: &mut File) -> Option<u32> {
    let mut text = String::new();
    file.seek(SeekFrom::Start(0)).ok()?;
    file.read_to_string(&mut text).ok()?;
    text.trim().parse().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn second_holder_is_refused_and_lock_frees_on_drop() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("state/instance.lock");
        let first = InstanceLock::acquire(&path).expect("first");
        let me = std::process::id();
        assert_eq!(
            InstanceLock::acquire(&path).expect_err("second holder"),
            LockError::Held { holder_pid: Some(me) }
        );
        assert_eq!(InstanceLock::is_held(&path), Some(me));
        drop(first);
        assert_eq!(InstanceLock::is_held(&path), None);
        assert!(InstanceLock::acquire(&path).is_ok());
    }
}
