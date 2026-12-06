//! Name repair: decomposed (NFD) names to composed (NFC).
//!
//! macOS stores many accented names decomposed; Mail.ru rejects any object name
//! that is not NFC, and one such name turns `rclone bisync` into a critical
//! error that wedges every later run. Rewriting the name as NFC keeps it
//! canonically identical for macOS and acceptable to the cloud.
//!
//! Rust passes path bytes through untouched, so the two traps v1 hit in Swift
//! (string equality folding NFD == NFC, and Foundation re-decomposing names on
//! write) do not exist here. The result of every rename is still verified
//! against a fresh directory listing rather than trusted.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use unicode_normalization::UnicodeNormalization;

/// Prefix of our own rename scratch names; never reported, never synced.
const SCRATCH_PREFIX: &str = ".mrs-nfc-";

/// One directory entry, with its name exactly as stored on disk.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub path: PathBuf,
    pub name: String,
    pub is_dir: bool,
}

/// True when rewriting `name` as NFC would change its bytes.
pub fn is_decomposed(name: &str) -> bool {
    !name.nfc().eq(name.chars())
}

/// True when any component of a `/`-separated relative path is decomposed: a
/// fine file name still fails to upload under an NFD folder.
pub fn path_has_decomposed_component(rel: &str) -> bool {
    rel.split('/').any(is_decomposed)
}

/// List one directory. Symlinks are reported but are not directories, so walks
/// never follow them. Names that are not valid UTF-8 are skipped.
pub fn raw_contents(dir: &Path) -> Vec<Entry> {
    let Ok(read) = std::fs::read_dir(dir) else { return Vec::new() };
    read.filter_map(Result::ok)
        .filter_map(|e| {
            let name = e.file_name().into_string().ok()?;
            if name.starts_with(SCRATCH_PREFIX) {
                return None;
            }
            let is_dir = e.file_type().map(|t| t.is_dir()).unwrap_or(false);
            Some(Entry { path: e.path(), name, is_dir })
        })
        .collect()
}

/// Walk `root` and collect the entries matching `pick`.
fn walk(root: &Path, pick: impl Fn(&Entry) -> bool) -> Vec<Entry> {
    let mut found = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in raw_contents(&dir) {
            if pick(&entry) {
                found.push(entry.clone());
            }
            if entry.is_dir {
                stack.push(entry.path);
            }
        }
    }
    found
}

/// Every decomposed entry under `root`, deepest first (renaming a parent
/// would invalidate its children's paths).
pub fn decomposed_entries(root: &Path) -> Vec<Entry> {
    let mut found = walk(root, |e| is_decomposed(&e.name));
    found.sort_by_key(|e| std::cmp::Reverse(e.path.components().count()));
    found
}

/// What a repair pass did.
#[derive(Debug, Default, PartialEq)]
pub struct Repair {
    pub renamed: usize,
    /// Entries still decomposed afterwards (permissions, read-only volume).
    pub stuck: Vec<PathBuf>,
}

/// Rename every decomposed name under `root` to NFC.
pub fn normalize_tree(root: &Path) -> Repair {
    let targets = decomposed_entries(root);
    let mut repair = Repair::default();
    for entry in targets {
        if rename_to_nfc(&entry) {
            repair.renamed += 1;
        } else {
            repair.stuck.push(entry.path);
        }
    }
    if repair.renamed > 0 {
        tracing::warn!(renamed = repair.renamed, "normalized decomposed names to NFC");
    }
    if !repair.stuck.is_empty() {
        tracing::error!(stuck = ?repair.stuck.iter().take(5).collect::<Vec<_>>(), "names could not be normalized");
    }
    repair
}

/// Repair only the paths rclone complained about, including their parent
/// folders. `rel_paths` are relative to `root`. Returns how many entries were
/// renamed.
pub fn normalize_rel_paths(rel_paths: &[String], root: &Path) -> usize {
    let mut sorted: Vec<&String> = rel_paths.iter().collect();
    sorted.sort_by_key(|p| std::cmp::Reverse(p.len()));
    let mut fixed = 0;
    for rel in sorted {
        let parts: Vec<&str> = rel.split('/').filter(|c| !c.is_empty()).collect();
        for depth in (1..=parts.len()).rev() {
            let Some(entry) = resolve_on_disk(&parts[..depth], root) else { continue };
            if is_decomposed(&entry.name) && rename_to_nfc(&entry) {
                fixed += 1;
            }
        }
    }
    fixed
}

/// Walk `parts` down from `root`, matching each by canonical equivalence and
/// returning the entry as actually stored. rclone may log a name in a
/// different normalization than the disk holds.
fn resolve_on_disk(parts: &[&str], root: &Path) -> Option<Entry> {
    let mut dir = root.to_path_buf();
    let mut last = None;
    for part in parts {
        let want: String = part.nfc().collect();
        let hit = raw_contents(&dir).into_iter().find(|e| e.name.nfc().eq(want.chars()))?;
        dir = hit.path.clone();
        last = Some(hit);
    }
    last
}

static SCRATCH_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Rename `entry` to the NFC form of its own name, and verify it landed.
///
/// Goes through an ASCII scratch name: APFS lookups are
/// normalization-insensitive, so a direct NFD→NFC rename resolves to the same
/// entry and does nothing.
fn rename_to_nfc(entry: &Entry) -> bool {
    let Some(dir) = entry.path.parent() else { return false };
    let nfc: String = entry.name.nfc().collect();
    if nfc.is_empty() {
        return false;
    }
    let n = SCRATCH_COUNTER.fetch_add(1, Ordering::Relaxed);
    let scratch = dir.join(format!("{SCRATCH_PREFIX}{}-{n}", std::process::id()));
    if let Err(e) = std::fs::rename(&entry.path, &scratch) {
        tracing::error!(path = %entry.path.display(), error = %e, "cannot stage rename");
        return false;
    }
    if let Err(e) = std::fs::rename(&scratch, dir.join(&nfc)) {
        tracing::error!(path = %entry.path.display(), error = %e, "cannot finish rename");
        let _ = std::fs::rename(&scratch, &entry.path);
        return false;
    }
    let landed = raw_contents(dir).iter().any(|e| e.name == nfc);
    if !landed {
        tracing::error!(path = %entry.path.display(), "rename did not take effect on disk");
    }
    landed
}

/// Names most storage backends refuse although the local disk allows them.
/// Used only to NAME suspects when the cloud rejects a name it did not
/// identify; never to exclude a file on a guess.
///
/// Deliberately narrow: Windows-style rules (trailing dot or space, `: * ? "`)
/// were measured against the live Mail.ru backend, which accepts them all.
pub fn is_suspicious_name(name: &str) -> bool {
    name.chars().any(|c| (c as u32) < 0x20 || c as u32 == 0x7F) || name.len() > 255
}

/// Why a name is suspect, for the sentence the user reads.
pub fn suspicion_reason(name: &str) -> &'static str {
    if name.chars().any(|c| (c as u32) < 0x20 || c as u32 == 0x7F) {
        "The name contains an invisible control character."
    } else {
        "The name is longer than 255 bytes, which most storage services refuse."
    }
}

pub fn suspicious_entries(root: &Path) -> Vec<Entry> {
    walk(root, |e| is_suspicious_name(&e.name))
}

/// `path` relative to `root`, with `/` separators, as rclone reports paths.
pub fn relative(path: &Path, root: &Path) -> String {
    let rel = path.strip_prefix(root).unwrap_or(path);
    rel.components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect::<Vec<_>>().join("/")
}

#[cfg(test)]
mod tests {
    use super::*;

    const NFD: &str = "Du\u{308}nien marghal";
    const NFC: &str = "D\u{fc}nien marghal";

    #[test]
    fn detection_compares_scalars_not_canonical_equality() {
        assert!(is_decomposed(NFD));
        assert!(!is_decomposed(NFC));
        // q + combining dot above has no precomposed form: already NFC.
        assert!(!is_decomposed("daq\u{307}a.pdf"));
        assert!(path_has_decomposed_component(&format!("ok/{NFD}/file.txt")));
    }

    #[test]
    fn repairs_nested_names_and_verifies_on_disk() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path();
        let folder = root.join(NFD);
        std::fs::create_dir(&folder).expect("mkdir");
        std::fs::write(folder.join("Noxc\u{327}iyn.pdf"), b"x").expect("write");

        let found = decomposed_entries(root);
        assert_eq!(found.len(), 2);
        assert_eq!(found[0].name, "Noxc\u{327}iyn.pdf", "deepest first");

        let repair = normalize_tree(root);
        assert_eq!(repair, Repair { renamed: 2, stuck: vec![] });
        let names: Vec<String> = raw_contents(root).into_iter().map(|e| e.name).collect();
        assert_eq!(names, vec![NFC.to_string()]);
        let inner: Vec<String> = raw_contents(&root.join(NFC)).into_iter().map(|e| e.name).collect();
        assert_eq!(inner, vec!["Nox\u{e7}iyn.pdf".to_string()]);
        assert!(decomposed_entries(root).is_empty(), "idempotent");
    }

    #[test]
    fn targeted_repair_resolves_rclone_spelling() {
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path();
        std::fs::create_dir(root.join(NFD)).expect("mkdir");
        std::fs::write(root.join(NFD).join("a.txt"), b"x").expect("write");
        // rclone may report the composed spelling of a decomposed folder.
        let fixed = normalize_rel_paths(&[format!("{NFC}/a.txt")], root);
        assert_eq!(fixed, 1);
        assert!(decomposed_entries(root).is_empty());
    }

    #[test]
    fn suspicious_names_are_narrow() {
        assert!(is_suspicious_name("bad\u{7}name"));
        assert!(is_suspicious_name(&"x".repeat(256)));
        for fine in ["trailing.", " lead", "a:b", "q*?\"<>|"] {
            assert!(!is_suspicious_name(fine), "{fine}");
        }
    }

    #[test]
    fn relative_paths_use_forward_slashes() {
        assert_eq!(relative(Path::new("/r/a/b.txt"), Path::new("/r")), "a/b.txt");
    }
}
