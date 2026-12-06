//! Markha's log file: what the engine did and why, for a person to read or
//! attach to a bug report.
//!
//! Every line passes through [`redact`] on its way to disk, on top of the
//! redaction rclone's own messages already get. The file is readable by its
//! owner only (it lists file names), and it rotates: past [`MAX_BYTES`] the
//! current file becomes `<name>.1.log` and a fresh one starts, so the two
//! together never pass twice that size.

use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use crate::redact::redact;

/// Where one log file rotates.
pub const MAX_BYTES: u64 = 5 * 1024 * 1024;

/// Start writing the process's `tracing` events (info and above) to `path`.
/// Only the first call in a process takes effect; later ones return `Ok`.
pub fn init(path: &Path) -> io::Result<()> {
    let file = RotatingFile::open(path, MAX_BYTES)?;
    let _ = tracing_subscriber::fmt()
        .with_writer(Mutex::new(file))
        .with_max_level(tracing::Level::INFO)
        .with_target(false)
        .try_init();
    Ok(())
}

/// An append-only file that moves itself aside once it grows past a limit.
pub struct RotatingFile {
    path: PathBuf,
    max_bytes: u64,
    file: File,
    size: u64,
}

impl RotatingFile {
    pub fn open(path: &Path, max_bytes: u64) -> io::Result<RotatingFile> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let file = open_append(path)?;
        let size = file.metadata()?.len();
        Ok(RotatingFile { path: path.to_path_buf(), max_bytes, file, size })
    }

    /// `markha.log` → `markha.1.log`.
    pub fn previous(path: &Path) -> PathBuf {
        let stem = path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
        let ext = path.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
        path.with_file_name(format!("{stem}.1{ext}"))
    }

    fn rotate(&mut self) -> io::Result<()> {
        self.file.flush()?;
        std::fs::rename(&self.path, Self::previous(&self.path))?;
        self.file = open_append(&self.path)?;
        self.size = 0;
        Ok(())
    }
}

impl Write for RotatingFile {
    /// Takes one formatted event at a time, which is how `tracing_subscriber`
    /// writes.
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let line = redact(&String::from_utf8_lossy(buf));
        if self.size > 0 && self.size + line.len() as u64 > self.max_bytes {
            // A failed rotation keeps logging into the current file.
            let _ = self.rotate();
        }
        self.file.write_all(line.as_bytes())?;
        self.size += line.len() as u64;
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.file.flush()
    }
}

/// `O_APPEND`, so a line from another writer is never overwritten, and
/// owner-only on Unix.
fn open_append(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path)
}

#[cfg(test)]
mod tests {
    use super::RotatingFile;
    use std::io::Write;

    #[test]
    fn rotates_past_the_limit_and_keeps_one_previous_file() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("logs").join("markha.log");
        let mut log = RotatingFile::open(&path, 32).expect("open");
        log.write_all(b"first line, twenty-seven b\n").expect("write");
        log.write_all(b"second line\n").expect("write");
        log.write_all(b"third line\n").expect("write");
        let previous = std::fs::read_to_string(RotatingFile::previous(&path)).expect("previous");
        let current = std::fs::read_to_string(&path).expect("current");
        assert_eq!(previous, "first line, twenty-seven b\n");
        assert_eq!(current, "second line\nthird line\n");
    }

    #[test]
    fn appends_across_reopens_and_scrubs_secrets() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("markha.log");
        RotatingFile::open(&path, 1024).expect("open").write_all(b"one\n").expect("write");
        let mut log = RotatingFile::open(&path, 1024).expect("reopen");
        log.write_all(b"GET /api?access_token=s3cr3t&x=1\n").expect("write");
        let text = std::fs::read_to_string(&path).expect("read");
        assert_eq!(text, "one\nGET /api?access_token=REDACTED&x=1\n");
    }

    #[cfg(unix)]
    #[test]
    fn only_the_owner_can_read_it() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("markha.log");
        RotatingFile::open(&path, 1024).expect("open");
        let mode = std::fs::metadata(&path).expect("meta").permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn previous_file_name_keeps_the_extension() {
        let p = RotatingFile::previous(std::path::Path::new("/x/markha.log"));
        assert_eq!(p, std::path::Path::new("/x/markha.1.log"));
    }
}
