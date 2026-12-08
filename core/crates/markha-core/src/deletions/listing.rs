//! bisync's listing of one side, as rclone writes it after every good run:
//!
//! ```text
//! # bisync listing v1 from 2026-12-08T08:56:35.684423000+0000
//! -    10557 - - 2026-12-03T12:50:37.179490928+0000 "Photos/beach 07.jpg"
//! d       -1 - - 2026-05-27T13:55:09.062048699+0000 "Crypto"
//! ```
//!
//! Flags (`-` file, `d` folder), size, hash, id, modification time, then the
//! path quoted the way Go's `%q` quotes it.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::locks;

/// What the last good sync knew about one file.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileRecord {
    pub size: u64,
    /// Modification time, nanoseconds since the Unix epoch.
    pub modified_ns: i64,
}

#[derive(Debug, Default, PartialEq)]
pub struct Listing {
    /// The header's time, as written: which sync this listing describes.
    pub taken: String,
    pub taken_epoch: f64,
    pub files: BTreeMap<String, FileRecord>,
    pub folders: Vec<String>,
}

const HEADER: &str = "# bisync listing v1 from ";
const TIME_FORMAT: &str = "%Y-%m-%dT%H:%M:%S%.f%z";

/// Read a listing; `None` when the header is missing (a torn or foreign file).
/// Lines that can't be read are skipped: they only mean less is protected.
pub fn parse(text: &str) -> Option<Listing> {
    let mut lines = text.lines();
    let taken = lines.next()?.strip_prefix(HEADER)?.trim().to_string();
    let taken_epoch =
        chrono::DateTime::parse_from_str(&taken, TIME_FORMAT).ok()?.timestamp_millis() as f64 / 1000.0;
    let mut listing = Listing { taken, taken_epoch, ..Listing::default() };
    for line in lines {
        match parse_line(line) {
            Some(Line { folder: true, path, .. }) => listing.folders.push(path),
            Some(Line { size, modified_ns, path, .. }) => {
                if let Ok(size) = u64::try_from(size) {
                    listing.files.insert(path, FileRecord { size, modified_ns });
                }
            }
            None => {}
        }
    }
    Some(listing)
}

struct Line {
    folder: bool,
    size: i64,
    modified_ns: i64,
    path: String,
}

fn parse_line(line: &str) -> Option<Line> {
    let mut rest = line;
    let mut fields = [""; 5];
    for field in &mut fields {
        rest = rest.trim_start();
        let end = rest.find(' ')?;
        *field = &rest[..end];
        rest = &rest[end..];
    }
    let [flags, size, _hash, _id, time] = fields;
    let modified_ns = chrono::DateTime::parse_from_str(time, TIME_FORMAT).ok()?.timestamp_nanos_opt()?;
    Some(Line { folder: flags == "d", size: size.parse().ok()?, modified_ns, path: go_unquote(rest.trim())? })
}

/// Undo Go's `strconv.Quote`. Printable characters stay as they are; the rest
/// are escaped. A path that isn't valid UTF-8 once unquoted is dropped.
pub fn go_unquote(quoted: &str) -> Option<String> {
    let inner = quoted.strip_prefix('"')?.strip_suffix('"')?;
    let mut out: Vec<u8> = Vec::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        if c != '\\' {
            let mut buf = [0u8; 4];
            out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
            continue;
        }
        let escaped = chars.next()?;
        let simple = match escaped {
            'a' => Some(0x07),
            'b' => Some(0x08),
            'f' => Some(0x0c),
            'n' => Some(b'\n'),
            'r' => Some(b'\r'),
            't' => Some(b'\t'),
            'v' => Some(0x0b),
            '\\' => Some(b'\\'),
            '"' => Some(b'"'),
            '\'' => Some(b'\''),
            _ => None,
        };
        if let Some(b) = simple {
            out.push(b);
            continue;
        }
        let (digits, radix) = match escaped {
            'x' => (2, 16),
            'u' => (4, 16),
            'U' => (8, 16),
            '0'..='7' => (2, 8),
            _ => return None,
        };
        let mut text: String = if radix == 8 { escaped.to_string() } else { String::new() };
        for _ in 0..digits {
            text.push(chars.next()?);
        }
        let value = u32::from_str_radix(&text, radix).ok()?;
        if escaped == 'u' || escaped == 'U' {
            let mut buf = [0u8; 4];
            out.extend_from_slice(char::from_u32(value)?.encode_utf8(&mut buf).as_bytes());
        } else {
            out.push(u8::try_from(value).ok()?);
        }
    }
    String::from_utf8(out).ok()
}

/// The local side's listing from the last good sync of this folder:
/// `….path1.lst`, or `….path1.lst-err` when the last run failed and bisync set
/// its listings aside. `None` when there is none, or more than one session
/// for this folder and none of them is clearly this cloud's.
pub fn last_good(workdir: &Path, local_path: &str, remote: &str) -> Option<PathBuf> {
    const CURRENT: &str = ".path1.lst";
    const SET_ASIDE: &str = ".path1.lst-err";
    let prefix = locks::session_prefix(local_path);
    if prefix.is_empty() {
        return None;
    }
    let names: Vec<String> = std::fs::read_dir(workdir)
        .ok()?
        .filter_map(Result::ok)
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with(&prefix))
        .collect();
    let mut sessions: Vec<&str> =
        names.iter().filter_map(|n| n.strip_suffix(CURRENT).or_else(|| n.strip_suffix(SET_ASIDE))).collect();
    sessions.sort_unstable();
    sessions.dedup();
    // rclone drops the slash after the colon for most remotes (`mail:/` →
    // `mail_`), but not for local paths; accept either spelling.
    let (name, path) = remote.split_once(':').unwrap_or((remote, ""));
    let spellings = [
        format!("{prefix}{}", locks::canonical(remote)),
        format!("{prefix}{}", locks::canonical(&format!("{name}:{}", path.trim_start_matches('/')))),
    ];
    let session = match sessions.as_slice() {
        [only] => *only,
        many => *many.iter().find(|s| spellings.iter().any(|sp| sp == *s))?,
    };
    [CURRENT, SET_ASIDE].iter().map(|suffix| workdir.join(format!("{session}{suffix}"))).find(|p| p.is_file())
}
