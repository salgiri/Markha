//! Test helpers shared by the runner and engine tests.

use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::runner::Timing;

/// A stand-in rclone: run N prints `runN.out` to stderr and exits with
/// `runN.code` (falling back to `default.*`); `runN.sleep` makes it hang.
/// Every call's arguments are appended to `calls.log`.
pub struct FakeRclone {
    dir: PathBuf,
}

impl FakeRclone {
    pub fn new(root: &Path) -> FakeRclone {
        let dir = root.join("fake");
        std::fs::create_dir_all(&dir).expect("mkdir");
        let script = r#"#!/bin/sh
dir="$(dirname "$0")"
n=$(($(cat "$dir/count" 2>/dev/null || echo 0) + 1))
echo $n > "$dir/count"
echo "$*" >> "$dir/calls.log"
f="$dir/run$n"; [ -f "$f.code" ] || f="$dir/default"
[ -f "$f.sleep" ] && exec sleep "$(cat "$f.sleep")"
[ -f "$f.out" ] && cat "$f.out" >&2
exit "$(cat "$f.code" 2>/dev/null || echo 0)"
"#;
        let path = dir.join("rclone");
        std::fs::write(&path, script).expect("write script");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).expect("chmod");
        }
        FakeRclone { dir }
    }

    pub fn path(&self) -> PathBuf {
        self.dir.join("rclone")
    }

    pub fn script(&self, run: &str, code: i32, out: &str) -> &Self {
        std::fs::write(self.dir.join(format!("{run}.code")), code.to_string()).expect("code");
        std::fs::write(self.dir.join(format!("{run}.out")), format!("{out}\n")).expect("out");
        self
    }

    pub fn hang(&self, run: &str) {
        std::fs::write(self.dir.join(format!("{run}.code")), "0").expect("code");
        std::fs::write(self.dir.join(format!("{run}.sleep")), "30").expect("sleep");
    }

    pub fn calls(&self) -> Vec<String> {
        std::fs::read_to_string(self.dir.join("calls.log"))
            .map(|s| s.lines().map(String::from).collect())
            .unwrap_or_default()
    }
}

/// Waits shrunk to milliseconds; no first sync on its own (tests trigger it).
pub fn fast_timing() -> Timing {
    Timing {
        startup_delay: Duration::from_secs(3600),
        inactivity: Duration::from_secs(30),
        transient_step: Duration::from_millis(40),
        cool_off: |_| Duration::from_millis(400),
        stop_deadline: Duration::from_secs(10),
    }
}
