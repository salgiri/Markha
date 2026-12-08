//! Cloud profiles and the shared `config.json`.
//!
//! The on-disk format is the one Markha v1 writes, so v2 opens an existing
//! install as-is. Decoding is resilient: every field has a fallback, so adding a
//! field never wipes a user's profile, and fields this version does not know are
//! kept and written back untouched.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::env::Env;
use crate::fsutil::write_atomic;

/// Names excluded at any depth unless the user changes them.
pub const DEFAULT_EXCLUDE_NAMES: [&str; 3] = ["node_modules", ".git", ".DS_Store"];

/// Six hours: a full listing of a large remote is expensive, and the folder
/// watcher covers local changes in between.
pub const DEFAULT_INTERVAL_SECONDS: i64 = 21_600;

/// One cloud account mirrored to one local folder.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Profile {
    /// Stable, filesystem-safe id; also the per-profile folder name.
    pub id: String,
    /// The name the user gave this cloud.
    pub name: String,
    /// The rclone remote (a section of `rclone.conf`).
    pub remote_name: String,
    pub remote_path: String,
    pub local_path: String,
    pub sync_interval_seconds: i64,
    pub debounce_seconds: f64,
    pub paused: bool,
    /// When a timed pause ends (Unix seconds); 0 means paused until resumed.
    pub pause_until_epoch: f64,
    /// Top-level folders left out of sync (`- /Name/**`).
    pub exclude_folders: Vec<String>,
    /// File or folder names left out at any depth.
    pub exclude_names: Vec<String>,
    /// Transfer cap in KB/s; 0 is unlimited.
    #[serde(rename = "bwlimitKBps")]
    pub bwlimit_kbps: i64,
    /// Provider id (`mailru`, `drive`, `yandex`…). Empty in the oldest
    /// profiles, which are all Mail.ru.
    pub provider: String,
    /// The last successful sync (Unix seconds), so a restart can skip an
    /// immediate full re-list.
    pub last_sync_epoch: f64,
    /// Fields written by a newer Markha, preserved on save.
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl Default for Profile {
    /// Per-field fallbacks for decoding. Not a seed profile: a fresh install
    /// starts with no clouds at all.
    fn default() -> Self {
        Profile {
            id: String::new(),
            name: String::new(),
            remote_name: String::new(),
            remote_path: "/".into(),
            local_path: String::new(),
            sync_interval_seconds: DEFAULT_INTERVAL_SECONDS,
            debounce_seconds: 5.0,
            paused: false,
            pause_until_epoch: 0.0,
            exclude_folders: Vec::new(),
            exclude_names: DEFAULT_EXCLUDE_NAMES.iter().map(|s| s.to_string()).collect(),
            bwlimit_kbps: 0,
            provider: String::new(),
            last_sync_epoch: 0.0,
            extra: Map::new(),
        }
    }
}

impl Profile {
    /// A new cloud from the add-cloud flow.
    pub fn new(name: &str, remote_name: &str, local_path: &str, provider: &str) -> Profile {
        let name = if name.is_empty() { remote_name } else { name };
        Profile {
            id: slug(name),
            name: name.to_string(),
            remote_name: remote_name.to_string(),
            local_path: local_path.to_string(),
            provider: provider.to_string(),
            ..Profile::default()
        }
    }

    /// `remote:path`, as rclone takes it.
    pub fn remote(&self) -> String {
        format!("{}:{}", self.remote_name, self.remote_path)
    }

    /// Oldest profiles have no provider; they are all Mail.ru.
    pub fn provider_id(&self) -> &str {
        if self.provider.is_empty() { "mailru" } else { &self.provider }
    }

    pub fn filters_path(&self, env: &Env) -> PathBuf {
        env.profile_dir(&self.id).join("filters.txt")
    }

    pub fn skipped_path(&self, env: &Env) -> PathBuf {
        env.profile_dir(&self.id).join("skipped.json")
    }

    /// Files deleted on this computer since the last good sync, noted before
    /// a full re-check (`deletions`).
    pub fn deleted_here_path(&self, env: &Env) -> PathBuf {
        env.profile_dir(&self.id).join("deleted-here.json")
    }

    /// v1's paths-only quarantine list, migrated into `skipped.json`.
    pub fn legacy_quarantine_path(&self, env: &Env) -> PathBuf {
        env.profile_dir(&self.id).join("quarantine.txt")
    }
}

/// Everything in `config.json`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct AppConfig {
    pub profiles: Vec<Profile>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

/// Why a load produced no profiles. "The file is not there" and "the file is
/// there but unreadable" must never be conflated: saving an empty list over an
/// unreadable file erases every cloud the user has.
#[derive(Debug, PartialEq)]
pub enum LoadOutcome {
    Loaded(AppConfig),
    Absent,
    Unreadable(String),
}

impl AppConfig {
    pub fn load(env: &Env) -> LoadOutcome {
        Self::load_from(&env.config_file())
    }

    pub fn load_from(path: &Path) -> LoadOutcome {
        let bytes = match std::fs::read(path) {
            Ok(b) => b,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return LoadOutcome::Absent,
            Err(e) => return LoadOutcome::Unreadable(format!("config.json could not be read: {e}")),
        };
        if bytes.is_empty() {
            return LoadOutcome::Unreadable("config.json is empty".into());
        }
        let value: Value = match serde_json::from_slice(&bytes) {
            Ok(v) => v,
            Err(e) => return LoadOutcome::Unreadable(format!("config.json is not valid JSON: {e}")),
        };
        // Current format: { "profiles": [...] }. The oldest format is one flat
        // profile object; wrap it.
        let parsed = if value.get("profiles").is_some() {
            serde_json::from_value::<AppConfig>(value)
        } else {
            serde_json::from_value::<Profile>(value)
                .map(|p| AppConfig { profiles: vec![p], extra: Map::new() })
        };
        match parsed {
            Ok(cfg) => LoadOutcome::Loaded(cfg.normalized()),
            Err(e) => LoadOutcome::Unreadable(format!("config.json has an unexpected shape: {e}")),
        }
    }

    /// Atomic, pretty, keys sorted (as v1 writes it).
    pub fn save(&self, env: &Env) -> std::io::Result<()> {
        write_atomic(&env.config_file(), &self.to_pretty_json()?)
    }

    /// Keep one known-good generation, so a damaged file can be repaired by
    /// hand instead of re-adding every cloud.
    pub fn backup(&self, env: &Env) -> std::io::Result<()> {
        if self.profiles.is_empty() {
            return Ok(());
        }
        write_atomic(&env.config_backup_file(), &self.to_pretty_json()?)
    }

    fn to_pretty_json(&self) -> std::io::Result<Vec<u8>> {
        // Round-trip through Value: its map is ordered, which sorts the keys.
        let value = serde_json::to_value(self).map_err(std::io::Error::other)?;
        let mut out = serde_json::to_vec_pretty(&value).map_err(std::io::Error::other)?;
        out.push(b'\n');
        Ok(out)
    }

    /// Every profile gets a name and a unique, non-empty id.
    pub fn normalized(mut self) -> AppConfig {
        let mut seen = std::collections::HashSet::new();
        for p in &mut self.profiles {
            if p.name.is_empty() {
                p.name = p.remote_name.clone();
            }
            if p.id.is_empty() {
                p.id = slug(&p.name);
            }
            let base = p.id.clone();
            let mut n = 2;
            while seen.contains(&p.id) {
                p.id = format!("{base}-{n}");
                n += 1;
            }
            seen.insert(p.id.clone());
        }
        self
    }
}

/// A filesystem-safe id: lowercase letters and digits joined by single dashes.
pub fn slug(s: &str) -> String {
    let mapped: String =
        s.to_lowercase().chars().map(|c| if c.is_alphanumeric() { c } else { '-' }).collect();
    let joined = mapped.split('-').filter(|p| !p.is_empty()).collect::<Vec<_>>().join("-");
    if joined.is_empty() { "profile".into() } else { joined }
}

#[cfg(test)]
mod tests {
    use super::*;

    const V1_CONFIG: &str = r#"{
      "profiles" : [ {
          "bwlimitKBps" : 0, "debounceSeconds" : 5,
          "excludeFolders" : [ "Курсы", "footer cache" ],
          "excludeNames" : [ "node_modules", ".git", ".DS_Store" ],
          "id" : "mailru2", "lastSyncEpoch" : 1796465793.908339,
          "localPath" : "\/Users\/me\/MailRuCloud", "name" : "My Cloud",
          "pauseUntilEpoch" : 0, "paused" : false, "provider" : "",
          "remoteName" : "mailru2", "remotePath" : "\/", "syncIntervalSeconds" : 21600
      } ]
    }"#;

    fn load_str(s: &str) -> LoadOutcome {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("config.json");
        std::fs::write(&path, s).expect("write");
        AppConfig::load_from(&path)
    }

    #[test]
    fn reads_the_v1_file() {
        let LoadOutcome::Loaded(cfg) = load_str(V1_CONFIG) else { panic!("not loaded") };
        let p = &cfg.profiles[0];
        assert_eq!(p.id, "mailru2");
        assert_eq!(p.exclude_folders, vec!["Курсы", "footer cache"]);
        assert_eq!(p.bwlimit_kbps, 0);
        assert_eq!(p.remote(), "mailru2:/");
        assert_eq!(p.provider_id(), "mailru");
        assert!((p.last_sync_epoch - 1796465793.908339).abs() < 1e-6);
    }

    #[test]
    fn missing_fields_fall_back_instead_of_failing() {
        let LoadOutcome::Loaded(cfg) = load_str(r#"{"profiles":[{"remoteName":"y"}]}"#) else {
            panic!("not loaded")
        };
        let p = &cfg.profiles[0];
        assert_eq!(p.name, "y");
        assert_eq!(p.id, "y");
        assert_eq!(p.sync_interval_seconds, DEFAULT_INTERVAL_SECONDS);
        assert_eq!(p.exclude_names, DEFAULT_EXCLUDE_NAMES);
    }

    #[test]
    fn unknown_fields_survive_a_save() {
        let dir = tempfile::tempdir().expect("tempdir");
        let env = Env::sandbox(dir.path(), PathBuf::from("rclone"));
        std::fs::create_dir_all(&env.config_dir).expect("mkdir");
        std::fs::write(env.config_file(), r#"{"profiles":[{"id":"a","future":42}],"top":1}"#).expect("write");
        let LoadOutcome::Loaded(cfg) = AppConfig::load(&env) else { panic!("not loaded") };
        cfg.save(&env).expect("save");
        let text = std::fs::read_to_string(env.config_file()).expect("read");
        assert!(text.contains("\"future\": 42"), "{text}");
        assert!(text.contains("\"top\": 1"), "{text}");
    }

    #[test]
    fn absent_and_unreadable_are_different() {
        let dir = tempfile::tempdir().expect("tempdir");
        assert_eq!(AppConfig::load_from(&dir.path().join("nope.json")), LoadOutcome::Absent);
        assert!(matches!(load_str(""), LoadOutcome::Unreadable(_)));
        assert!(matches!(load_str("{ half"), LoadOutcome::Unreadable(_)));
    }

    #[test]
    fn flat_legacy_config_is_wrapped() {
        let LoadOutcome::Loaded(cfg) = load_str(r#"{"remoteName":"mailru","localPath":"/x"}"#) else {
            panic!("not loaded")
        };
        assert_eq!(cfg.profiles.len(), 1);
        assert_eq!(cfg.profiles[0].id, "mailru");
    }

    #[test]
    fn duplicate_ids_are_made_unique() {
        let cfg = AppConfig {
            profiles: vec![Profile::new("Work", "a", "/a", ""), Profile::new("Work", "b", "/b", "")],
            extra: Map::new(),
        }
        .normalized();
        assert_eq!(cfg.profiles[0].id, "work");
        assert_eq!(cfg.profiles[1].id, "work-2");
    }

    #[test]
    fn slugs() {
        assert_eq!(slug("My Cloud"), "my-cloud");
        assert_eq!(slug("  --  "), "profile");
        assert_eq!(slug("Яндекс Диск 2"), "яндекс-диск-2");
    }
}
