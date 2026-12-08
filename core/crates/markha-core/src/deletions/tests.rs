use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};

use super::listing::{go_unquote, last_good, parse};
use super::*;

const TAKEN: &str = "2026-12-08T08:56:35.684423000+0000";
const TAKEN_EPOCH: f64 = 1_796_720_195.684;
const MTIME: &str = "2026-12-03T12:50:37.179490928+0000";

#[test]
fn reads_files_folders_and_quoted_paths() {
    let text = format!(
        "# bisync listing v1 from {TAKEN}\n\
         -    10557 - - {MTIME} \"Photos/beach 07.jpg\"\n\
         d       -1 - - {MTIME} \"Photos\"\n\
         -        3 md5:abc - {MTIME} \"say \\\"hi\\\".txt\"\n\
         -        4 - - {MTIME} \"café\\tmenu\"\n\
         garbage line\n"
    );
    let listing = parse(&text).expect("listing");
    assert_eq!(listing.taken, TAKEN);
    assert!((listing.taken_epoch - TAKEN_EPOCH).abs() < 0.01, "{}", listing.taken_epoch);
    assert_eq!(listing.folders, vec!["Photos".to_string()]);
    let record = listing.files["Photos/beach 07.jpg"];
    assert_eq!(record.size, 10557);
    assert_eq!(record.modified_ns, 1_796_302_237_179_490_928);
    assert!(listing.files.contains_key("say \"hi\".txt"));
    assert!(listing.files.contains_key("café\tmenu"));
    assert_eq!(listing.files.len(), 3);
    assert!(parse("no header\n").is_none());
}

#[test]
fn unquotes_like_go() {
    assert_eq!(go_unquote(r#""plain""#).as_deref(), Some("plain"));
    assert_eq!(go_unquote(r#""a\\b""#).as_deref(), Some("a\\b"));
    assert_eq!(go_unquote(r#""é\U0001F600\x41\101""#).as_deref(), Some("é😀AA"));
    assert_eq!(go_unquote(r#""\xff""#), None, "not UTF-8 once unquoted");
    assert_eq!(go_unquote("unquoted"), None);
}

#[test]
fn finds_this_folders_listing() {
    let dir = tempfile::tempdir().expect("tempdir");
    let touch = |n: &str| std::fs::write(dir.path().join(n), "x").expect("write");
    touch("Users_me_My_Cloud..mail_.path1.lst-err");
    touch("Users_me_Other..mail_.path1.lst");
    let found = last_good(dir.path(), "/Users/me/My Cloud", "mail:/").expect("found");
    assert!(found.ends_with("Users_me_My_Cloud..mail_.path1.lst-err"), "{found:?}");

    touch("Users_me_My_Cloud..mail_.path1.lst");
    let found = last_good(dir.path(), "/Users/me/My Cloud", "mail:/").expect("found");
    assert!(found.ends_with("Users_me_My_Cloud..mail_.path1.lst"), "a current listing wins");

    touch("Users_me_My_Cloud..old_.path1.lst");
    let found = last_good(dir.path(), "/Users/me/My Cloud", "mail:/").expect("found");
    assert!(found.ends_with("Users_me_My_Cloud..mail_.path1.lst"), "this cloud's session, not an old one");
    assert!(last_good(dir.path(), "/Users/me/My Cloud", "new:/").is_none(), "ambiguous: none");
}

struct Folder {
    _tmp: tempfile::TempDir,
    env: Env,
    profile: Profile,
    root: PathBuf,
}

/// A synced folder whose last good sync listed `files` (name, content).
fn folder(files: &[(&str, &str)]) -> Folder {
    let tmp = tempfile::tempdir().expect("tempdir");
    let base = tmp.path().canonicalize().expect("canonical");
    let env = Env::sandbox(&base, PathBuf::from("rclone"));
    let root = base.join("My Cloud");
    let mut profile = Profile::new("Work", "mail", root.to_str().expect("utf8"), "mailru");
    profile.remote_path = "/".into();
    profile.last_sync_epoch = TAKEN_EPOCH + 3.0;
    let mut lines = format!("# bisync listing v1 from {TAKEN}\n");
    for (name, content) in files {
        let path = root.join(name);
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).expect("mkdir");
        }
        std::fs::write(&path, content).expect("write");
        set_mtime(&path, 1_000);
        lines.push_str(&format!("- {:8} - - 1970-01-01T00:16:40.000000000+0000 {name:?}\n", content.len()));
    }
    lines.push_str("d       -1 - - 1970-01-01T00:16:40.000000000+0000 \"Old\"\n");
    std::fs::create_dir_all(&env.bisync_workdir).expect("workdir");
    let session = format!("{}mail_.path1.lst-err", crate::locks::session_prefix(&profile.local_path));
    std::fs::write(env.bisync_workdir.join(session), lines).expect("listing");
    Folder { _tmp: tmp, env, profile, root }
}

fn set_mtime(path: &Path, secs: u64) {
    let file = std::fs::File::options().write(true).open(path).expect("open");
    file.set_modified(UNIX_EPOCH + Duration::from_secs(secs)).expect("mtime");
}

/// What a re-check does to a file deleted here: copies the cloud's back.
fn bring_back(f: &Folder, name: &str, content: &str, secs: u64) {
    let path = f.root.join(name);
    std::fs::create_dir_all(path.parent().expect("parent")).expect("mkdir");
    std::fs::write(&path, content).expect("write");
    set_mtime(&path, secs);
}

#[test]
fn files_deleted_here_go_back_to_the_trash_after_a_recheck() {
    let f = folder(&[
        ("keep.txt", "k"),
        ("a.txt", "aaa"),
        ("Old/b.txt", "bb"),
        ("c.txt", "c"),
        ("d.txt", "d"),
        ("e.txt", "e"),
        ("f.txt", "f"),
    ]);
    std::fs::remove_file(f.root.join("a.txt")).expect("rm");
    std::fs::remove_dir_all(f.root.join("Old")).expect("rm");
    std::fs::remove_file(f.root.join("c.txt")).expect("rm");
    assert_eq!(note_before_recheck(&f.env, &f.profile), 3);

    bring_back(&f, "a.txt", "aaa", 1_000);
    bring_back(&f, "Old/b.txt", "bb", 1_001);
    bring_back(&f, "c.txt", "changed in the cloud", 5_000);
    let returned = trash_returned(&f.env, &f.profile);
    assert_eq!(returned.trashed, vec!["Old/b.txt".to_string(), "a.txt".to_string()]);
    assert_eq!(returned.kept, vec!["c.txt".to_string()], "changed in the cloud: kept, as bisync would");
    assert!(!f.root.join("a.txt").exists());
    assert!(!f.root.join("Old").exists(), "an emptied folder goes too");
    assert!(f.root.join("keep.txt").exists() && f.root.join("c.txt").exists());
    let trash = f.env.trash_dir.clone().expect("sandbox trash");
    assert!(trash.join("a.txt").exists() && trash.join("b.txt").exists(), "in the Trash, not erased");
    assert!(!f.profile.deleted_here_path(&f.env).exists(), "forgotten once applied");

    let banner = notification(&f.profile, &returned).expect("banner");
    assert_eq!(banner.title, "Work: deleted files stayed deleted");
    assert!(banner.body.starts_with("A full check brought back 2 files"), "{}", banner.body);
    assert!(banner.body.ends_with("One had changed in the cloud since, so it stays."), "{}", banner.body);
}

#[test]
fn a_failed_recheck_that_brought_files_back_does_not_lose_them() {
    let f = folder(&[("a.txt", "aaa"), ("b.txt", "b"), ("c.txt", "c")]);
    std::fs::remove_file(f.root.join("a.txt")).expect("rm");
    assert_eq!(note_before_recheck(&f.env, &f.profile), 1);
    bring_back(&f, "a.txt", "aaa", 1_000);
    assert_eq!(note_before_recheck(&f.env, &f.profile), 1, "the second attempt still remembers a.txt");
    assert_eq!(trash_returned(&f.env, &f.profile).trashed, vec!["a.txt".to_string()]);
}

#[test]
fn a_mostly_empty_folder_or_an_old_listing_notes_nothing() {
    let f = folder(&[("a.txt", "a"), ("b.txt", "b"), ("c.txt", "c")]);
    std::fs::remove_file(f.root.join("a.txt")).expect("rm");
    std::fs::remove_file(f.root.join("b.txt")).expect("rm");
    assert_eq!(note_before_recheck(&f.env, &f.profile), 0, "two of three gone looks like a wiped folder");

    let mut old = folder(&[("a.txt", "a"), ("b.txt", "b"), ("c.txt", "c")]);
    old.profile.last_sync_epoch = TAKEN_EPOCH + 86_400.0;
    std::fs::remove_file(old.root.join("a.txt")).expect("rm");
    assert_eq!(note_before_recheck(&old.env, &old.profile), 0, "the listing is not the last sync's");
    assert_eq!(trash_returned(&old.env, &old.profile), Returned::default());
}
