//! The rclone filters file for one profile.
//!
//! bisync stores a hash of this file and refuses to run (demanding a full
//! `--resync`) when it changes. The output must therefore be byte-identical to
//! what Markha v1 writes for the same settings, and must not change when
//! nothing has. Any change to ordering or formatting here is a breaking change.

use std::path::Path;

use unicode_normalization::UnicodeNormalization;

use crate::config::Profile;
use crate::fsutil::write_atomic;

/// Render the filters for `profile`, holding every `quarantined` path out of
/// sync. `quarantined` keeps its stored order.
pub fn render(profile: &Profile, quarantined: &[String]) -> String {
    let mut lines: Vec<String> = Vec::new();
    for folder in profile.exclude_folders.iter().filter(|f| !f.is_empty()) {
        lines.push(format!("- /{}/**", escape_glob(folder)));
    }
    for name in profile.exclude_names.iter().filter(|n| !n.is_empty()) {
        let e = escape_glob(name);
        lines.push(format!("- {e}/**"));
        lines.push(format!("- {e}"));
    }
    for path in quarantined {
        // The stored spelling AND its NFC form: the pre-run repair rewrites
        // decomposed names on disk, so an entry recorded under the old spelling
        // would stop matching and let the poison file back in. Glob matching is
        // byte-based.
        let mut spellings = vec![path.clone()];
        let nfc: String = path.nfc().collect();
        if nfc != *path {
            spellings.push(nfc);
        }
        for spelling in spellings {
            let e = escape_glob(&spelling);
            // The entry itself, and its contents when it is a folder: rclone
            // descends into an excluded folder otherwise.
            lines.push(format!("- /{e}"));
            lines.push(format!("- /{e}/**"));
        }
    }
    lines.push("+ **".into());
    lines.join("\n") + "\n"
}

/// Write the filters file only when its bytes would change. Returns whether it
/// was written.
pub fn write_if_changed(path: &Path, content: &str) -> std::io::Result<bool> {
    if std::fs::read(path).is_ok_and(|old| old == content.as_bytes()) {
        return Ok(false);
    }
    write_atomic(path, content.as_bytes())?;
    Ok(true)
}

/// Escape rclone glob metacharacters so a literal name matches literally.
pub fn escape_glob(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if matches!(c, '*' | '?' | '[' | ']' | '{' | '}' | '\\') {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn profile(folders: &[&str]) -> Profile {
        Profile { exclude_folders: folders.iter().map(|s| s.to_string()).collect(), ..Profile::default() }
    }

    /// Byte-for-byte what v1 wrote for the live profile on 2026-12-05.
    #[test]
    fn matches_v1_output() {
        let got = render(&profile(&["Курсы", "footer cache"]), &[]);
        let want = "- /Курсы/**\n- /footer cache/**\n- node_modules/**\n- node_modules\n\
                    - .git/**\n- .git\n- .DS_Store/**\n- .DS_Store\n+ **\n";
        assert_eq!(got, want);
    }

    #[test]
    fn quarantine_emits_both_spellings_and_folder_forms() {
        let nfd = "Zhargat/Du\u{308}nien".to_string();
        let got =
            render(&Profile { exclude_names: vec![], ..Profile::default() }, std::slice::from_ref(&nfd));
        let want =
            format!("- /{nfd}\n- /{nfd}/**\n- /Zhargat/D\u{fc}nien\n- /Zhargat/D\u{fc}nien/**\n+ **\n");
        assert_eq!(got, want);
    }

    #[test]
    fn glob_metacharacters_are_escaped() {
        assert_eq!(escape_glob("a*b?[c]{d}\\"), "a\\*b\\?\\[c\\]\\{d\\}\\\\");
    }

    #[test]
    fn unchanged_content_is_not_rewritten() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("filters.txt");
        assert!(write_if_changed(&path, "+ **\n").expect("first"));
        assert!(!write_if_changed(&path, "+ **\n").expect("second"));
        assert!(write_if_changed(&path, "- x\n+ **\n").expect("third"));
    }
}
