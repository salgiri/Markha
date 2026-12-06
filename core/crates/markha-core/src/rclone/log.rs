//! rclone's JSON log (`--use-json-log`), one object per line.
//!
//! Lines about one file carry `object`; stats lines carry `stats`, the same
//! object `rc core/stats` returns. That replaces v1's scraping of free text.

use serde::Deserialize;

use crate::redact::redact;

#[derive(Clone, Debug, PartialEq)]
pub enum LogEvent {
    /// rclone could not carry this file or folder across.
    FileError(FileError),
    /// A file was copied, replaced or deleted.
    Transfer(Transfer),
    Stats(Stats),
    /// Any other message. `level` is rclone's (`info`, `notice`, `error`…).
    Message {
        level: String,
        text: String,
    },
}

#[derive(Clone, Debug, PartialEq)]
pub struct FileError {
    /// Relative to the sync root, as rclone reports it.
    pub path: String,
    /// e.g. `Failed to copy: invalid characters in object name`. Redacted.
    pub message: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Transfer {
    pub path: String,
    /// rclone's verb phrase: `Copied (new)`, `Copied (replaced existing)`,
    /// `Deleted`…
    pub action: String,
    pub size: Option<u64>,
}

/// What a transfer did, in the person's terms.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChangeKind {
    Added,
    Updated,
    Deleted,
    Moved,
    /// A copy rclone did not call new or a replacement (`Copied (server-side copy)`).
    Copied,
    Other,
}

impl Transfer {
    pub fn kind(&self) -> ChangeKind {
        change_kind(&self.action)
    }
}

/// rclone words one kind of transfer several ways: `Copied (new)`, `Multi-thread Copied (new)` for
/// big files, `Copied (Rcat, new)` for streams, `Copied (replaced existing)`, `Updated modification
/// time in destination`, `Moved (server-side)`… Match on the words, not on a fixed prefix.
pub fn change_kind(action: &str) -> ChangeKind {
    let a = action.to_ascii_lowercase();
    let has = |w: &str| a.contains(w);
    if has("deleted") {
        ChangeKind::Deleted
    } else if has("moved") || has("renamed") {
        ChangeKind::Moved
    } else if has("copied") && has("new") {
        ChangeKind::Added
    } else if has("replaced") || a.starts_with("updated") {
        ChangeKind::Updated
    } else if has("copied") {
        ChangeKind::Copied
    } else {
        ChangeKind::Other
    }
}

/// Live progress, from `core/stats`.
#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Stats {
    pub bytes: u64,
    pub total_bytes: u64,
    pub transfers: u64,
    pub total_transfers: u64,
    pub checks: u64,
    pub total_checks: u64,
    pub listed: u64,
    pub deletes: u64,
    pub errors: u64,
    /// Bytes per second.
    pub speed: f64,
    /// Seconds left, when rclone can tell.
    pub eta: Option<f64>,
    pub elapsed_time: f64,
    pub transferring: Vec<Transferring>,
}

#[derive(Clone, Debug, Default, PartialEq, Deserialize)]
#[serde(default)]
pub struct Transferring {
    pub name: String,
    pub size: u64,
    pub bytes: u64,
    pub percentage: u32,
    pub speed: f64,
}

#[derive(Deserialize)]
struct RawLine {
    #[serde(default)]
    level: String,
    #[serde(default)]
    msg: String,
    object: Option<String>,
    #[serde(rename = "objectType")]
    object_type: Option<String>,
    size: Option<u64>,
    stats: Option<Stats>,
}

/// Messages rclone writes about one object that it failed to carry across.
const FILE_ERROR_PREFIXES: [&str; 3] =
    ["Failed to ", "error reading source directory", "error reading destination directory"];

/// Messages that record a completed change to one object.
const TRANSFER_PREFIXES: [&str; 4] = ["Copied (", "Deleted", "Moved (", "Updated "];

/// Parse one line of stderr. Lines that are not JSON (a Go panic, a message
/// printed before logging was set up) come back as `Message` with level `raw`.
pub fn parse_line(line: &str) -> Option<LogEvent> {
    let line = line.trim();
    if line.is_empty() {
        return None;
    }
    let Ok(raw) = serde_json::from_str::<RawLine>(line) else {
        return Some(LogEvent::Message { level: "raw".into(), text: redact(&strip_ansi(line)) });
    };
    if let Some(stats) = raw.stats {
        return Some(LogEvent::Stats(stats));
    }
    let text = redact(&strip_ansi(&raw.msg));
    let level = raw.level.to_lowercase();
    if let Some(object) = raw.object.filter(|o| is_object_path(o, raw.object_type.as_deref())) {
        if level == "error" && FILE_ERROR_PREFIXES.iter().any(|p| text.starts_with(p)) {
            return Some(LogEvent::FileError(FileError { path: object, message: text }));
        }
        if level == "info" && TRANSFER_PREFIXES.iter().any(|p| text.starts_with(p)) {
            return Some(LogEvent::Transfer(Transfer { path: object, action: text, size: raw.size }));
        }
    }
    Some(LogEvent::Message { level, text })
}

/// `object` names a file or folder (not a whole file system, not an internal
/// job such as `copy1to2`).
fn is_object_path(object: &str, object_type: Option<&str>) -> bool {
    match object_type {
        Some(t) if t.ends_with("Object") || t.ends_with("Directory") || t == "string" => {
            !object.is_empty() && !object.contains(" file system at ")
        }
        _ => false,
    }
}

/// Remove ANSI colour sequences, which rclone embeds in some messages even
/// with `--color NEVER`.
pub fn strip_ansi(s: &str) -> String {
    if !s.contains('\u{1b}') {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            for t in chars.by_ref() {
                if t.is_ascii_alphabetic() {
                    break;
                }
            }
        } else {
            out.push(c);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn per_file_error_keeps_path_and_redacts() {
        let line = r#"{"level":"error","msg":"Failed to copy: invalid characters in object name ?access_token=abc","object":"Zhargat/D.pdf","objectType":"*mailru.Object","source":"x"}"#;
        let Some(LogEvent::FileError(e)) = parse_line(line) else { panic!("not a file error") };
        assert_eq!(e.path, "Zhargat/D.pdf");
        assert!(e.message.contains("access_token=REDACTED"));
    }

    #[test]
    fn filesystem_and_job_objects_are_not_files() {
        let fs = r#"{"level":"error","msg":"not deleting files as there were IO errors","object":"Local file system at /x","objectType":"*local.Fs"}"#;
        assert!(matches!(parse_line(fs), Some(LogEvent::Message { .. })));
        let job = r#"{"level":"notice","msg":"Received error: x","object":"copy1to2","objectType":"string"}"#;
        assert!(matches!(parse_line(job), Some(LogEvent::Message { .. })));
    }

    #[test]
    fn transfers_and_stats() {
        let t = r#"{"level":"info","msg":"Copied (new)","size":6,"object":"a/b.txt","objectType":"*local.Object"}"#;
        assert_eq!(
            parse_line(t),
            Some(LogEvent::Transfer(Transfer {
                path: "a/b.txt".into(),
                action: "Copied (new)".into(),
                size: Some(6)
            }))
        );
        let s = r#"{"level":"info","msg":"...","stats":{"bytes":5,"totalBytes":10,"listed":6,"eta":null,"speed":2.5}}"#;
        let Some(LogEvent::Stats(st)) = parse_line(s) else { panic!("not stats") };
        assert_eq!((st.bytes, st.total_bytes, st.listed, st.eta), (5, 10, 6, None));
    }

    #[test]
    fn every_wording_of_a_transfer_gets_its_kind() {
        use super::{ChangeKind::*, change_kind};
        let cases = [
            ("Copied (new)", Added),
            ("Multi-thread Copied (new)", Added),
            ("Copied (Rcat, new)", Added),
            ("Copied (replaced existing)", Updated),
            ("Multi-thread Copied (replaced existing)", Updated),
            ("Updated modification time in destination", Updated),
            ("Deleted", Deleted),
            ("Moved (server-side)", Moved),
            ("Copied (server-side copy)", Copied),
            ("Set directory modification time", Other),
        ];
        for (action, kind) in cases {
            assert_eq!(change_kind(action), kind, "{action}");
        }
    }

    #[test]
    fn non_json_lines_survive() {
        let Some(LogEvent::Message { level, text }) = parse_line("panic: \u{1b}[31mboom\u{1b}[0m") else {
            panic!("dropped")
        };
        assert_eq!((level.as_str(), text.as_str()), ("raw", "panic: boom"));
    }
}
