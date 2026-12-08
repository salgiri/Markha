# Markha — rolling state

## Sitrep (2026-12-06, evening)

**Markha 2.0.0 is public.** PR #1 merged `feat/v2` into `main` (53286d3); release `v2.0.0` carries
`Markha-2.0.0.dmg` (universal, ad-hoc signed, rclone 1.74.2 inside) and its SHA-256. The README shows
the icon and screenshots (light and dark) from `scripts/screenshots-macos.sh`. CI green on
`macos-26`. Follow-up work goes on `feat/v2` (fast-forwarded to `main`), then a PR.

The owner's Mac runs the release build (`/Applications/Markha.app`, installed 14:07Z); scheduled
syncs since the cut-over have been clean. v1 is stopped; its LaunchAgent plist, a copy of
`~/.config/markha` and the bisync workdir are parked in
`~/Library/Application Support/Markha-v1-backup-2026-12-05/`. **Rollback:** quit v2, turn off its
login item, rebuild v1 (`app/scripts/build.sh`), move the plist back to `~/Library/LaunchAgents/`,
`launchctl bootstrap gui/$UID <plist>`.

Owner's Mac: notifications still refused for `app.markha.Markha` (owner must allow in System
Settings › Notifications). The raw Mail.ru tokens in v1's `launchd.err.log` and `mailrusync.log`
were scrubbed on 2026-12-06 (8 values, by `redact.rs`'s rules). Notebook:
`tasks/2026-12-06-v2-release-prep/`.

## Decisions

- **2026-12-08 — files deleted here survive a full re-check** (owner: "deleted files keep coming
  back; make them stay deleted, or at least ask"). Chose automatic over asking: before every
  `--resync` the core notes files of the last good listing (`.path1.lst`, else `.path1.lst-err`,
  only if its header matches `last_sync_epoch` ±15 min) that are gone locally, in
  `profiles/<id>/deleted-here.json`, merged across failed attempts; after a successful re-check those
  that came back unchanged (size, mtime ±2 s) go to the Trash (`trash` crate, NSFileManager, no
  Finder prompt) and a normal sync follows at once to delete them in the cloud. Changed in the cloud:
  kept. More than half the folder gone: nothing noted. One banner per occurrence.
- **2026-12-08 — a listing error retries without `--resync`** unless rclone says "Must run --resync".
  v1 (and v2 until now) re-checked after every Mail.ru `file error 400`, which is what restored
  deleted files: on 2026-12-08 two re-checks brought back 35 files the owner had just deleted.

- **2026-12-05 — connecting a cloud: check first, save second.** A password is checked against the
  provider on an on-the-fly remote (`:mailru:` + `RCLONE_MAILRU_*` env) before `config create`, so a
  refusal leaves nothing behind; a new password replaces the old only once accepted. Browser
  sign-in is one `rclone config create` process (rclone runs the browser flow, the token never hits
  argv; cancel writes nothing). Plain passwords reach rclone only on stdin; the obscured form on argv
  is accepted (same-user readable, as is rclone.conf). Options go as `key=value`.
- **2026-12-05 — rclone pinned at 1.74.2** for the Mac app, both architectures checked against
  SHA-256 pins that rclone.org and GitHub agree on, joined with `lipo`.
- **2026-12-05 — public GitHub release, no paid Apple Developer account for now.** Ad-hoc signed,
  not notarized; everything must work without a Developer ID. Native controls approved as an
  exception to the design rules (`docs/design.md`). Audience: other people too, not just the owner.

- **2026-12-05 — v2 = shared Rust core + native UI per platform** (SwiftUI on macOS, WinUI 3 on
  Windows), bridged with UniFFI. Owner wants both platforms and delegated the choice. Rust earns its
  place by sharing the tricky logic, not by speed (rclone does the transfers).
- **2026-12-05 — one rclone process per run with `--use-json-log`, not a long-running `rclone rcd`.**
  Per-file errors carry `object` and stats lines carry `core/stats`, which is all v1 scraped text for;
  a process per run keeps clouds isolated and needs no port, auth or socket (same on Windows).
- **2026-12-05 — v2 never recreates a missing local folder after the first sync.** An unplugged drive
  would otherwise read as "the user deleted everything".

- **2026-09-01 — single instance via `flock`, first-come-first-served.** Kernel-released on any
  death, so a SIGKILL cannot leave a lock that blocks every future launch. The loser posts a
  DistributedNotification so the incumbent shows its window, then `exit(0)` — which requires
  `KeepAlive:{SuccessfulExit:false}` in the LaunchAgent, or launchd respawns the loser forever.
- **2026-09-01 — automatic sync triggers are rate-limited, user actions are not.** A failure
  schedules its own retry at 5/15/45/120 min; timers and the file watcher are dropped inside that
  window. A full `--resync` costs the better part of an hour on this remote.
- **2026-09-01 — `--resync-mode newer` for every re-baseline.** rclone's default is "path1 wins",
  which after a long outage silently overwrites newer remote files with stale local ones.
- **2026-09-01 — never delete a bisync lock whose PID is alive.** The old `force: true` sweep is
  what let two instances corrupt one session.

- 2026-12-05: the owner's logo (`logo/`) is the brand mark: app icon (v1's blue) and menu bar,
  attention variant for problems. Spec in `docs/design.md` › Brand mark.

- 2026-12-06: Update notice (owner approved): daily check of GitHub `releases/latest`, on by
  default, off in Settings. The app fetches (URLSession, no HTTP crate in the core); the core reads
  the answer (`markha-core/src/update.rs`), opens only `github.com/salgiri/Markha/releases/` links.
  One notification per version, plus the menu and Settings. No self-update: needs a Developer ID.

- 2026-12-06: Markha 2.0.0 released publicly on GitHub (owner: "merge everything and publish"),
  `main` = v2. Release = `scripts/package-macos.sh` from `main`, tag `vX.Y.Z`, dmg + sha256.

- 2026-12-05: Yandex Disk is off the "add a cloud" list (owner: keep only clouds that sync like
  Mail.ru). rclone's bisync tests fail on `yandex` almost entirely; Google Drive, OneDrive and Box
  are fully supported, Dropbox only flags accented-name normalization. Re-add Yandex after a real
  two-way sync passes. None of the five is tested in Markha with a real account yet.

## Lessons

- **rclone's session name replaces whitespace too**, not just `/` (`bilib.CanonicalPath`:
  `[\s\\/:?*]` → `_`). `locks::session_prefix` only replaced `/`, so a folder path with a space
  never found its own listings (first-run detection, partial-listing cleanup). Fixed 2026-12-08,
  checked with a scratch bisync.
- **A file restored by rclone gets the cloud's mtime and, on APFS, a birth time no later than it**,
  so "created today" does not find restored files; their ctime (metadata change) does.

- **A file is recorded as a one-off failure first and held out a moment later.** v1's `addSkipped`
  counted only brand-new paths as fresh, so name recovery saw "no progress" and gave up instead of
  re-checking with the file excluded. v2's `skipped::merge` counts a promotion as a change.
- **An engine called from a foreign thread needs its own runtime handle.** `tokio::spawn` from a Swift
  thread panics "no reactor running"; `Engine` keeps the `Handle` it started on and spawns through it.
- **std `File::try_lock` is `flock` on macOS**, the same lock v1 takes with `flock(LOCK_EX|LOCK_NB)`,
  so v1 and v2 exclude each other without any v1 change. Verified against the live v1.
- **An obscured password can start with `-`.** v1 passed `pass <obscured>` as two arguments, so about
  one password in 64 would be taken for a flag. v2 passes `pass=<obscured>`.
- **v2 writes whole-number decimals as `5.0` where v1 wrote `5`** (`debounceSeconds`,
  `pauseUntilEpoch`). Harmless because v1 decodes both as `Double`; any field v1 reads as `Int` must
  stay an integer in v2's types.
- **An ad-hoc signed app does get the notification prompt** when launched through LaunchServices
  (`open`, Finder, login item); verified with a bare probe app, menu-bar-only too. v1's note blaming
  ad-hoc signing was really about v1 being exec'd by launchd. On the owner's Mac the id
  `app.markha.Markha` has a stored refusal (any binary under that id gets "Notifications are not
  allowed for this application" and banners show "as none"); fresh Macs are unaffected. Fix there:
  System Settings › Notifications › Markha, or reset the id's notification state.
- **macOS 26 toolbars overflow silently.** A wider principal item (the segmented picker with
  "Skipped files (1)") pushed Pause and Sync into the `>>` menu at the default 880 pt width. Check
  toolbars with the longest label a state can produce; keep labels short.
- **Swift 6.3.3 (Xcode 26.6, GitHub's macos-26 default) crashes in IRGen on a method reference
  passed as a `(Bool)` closure** (`Binding(set: setOpenAtLogin)`); Swift 6.4 compiles it. Use a
  plain closure. CI builds with the older compiler, so it catches what a local build can't.
- **A crashed or killed Markha leaves no running rclone** (tested 2026-12-06 with SIGKILL mid-sync):
  rclone dies of SIGPIPE at its next stderr write (stats every 2 s). It leaves a dead-pid lock
  (swept before the next run) and `.lst-new` files, which `--recover` handles: the next plain run
  succeeded. No process reaping needed. SIGTERM is Quit since then (`quitOnSIGTERM`).
- **Never call `NSApp.terminate` from inside a main-queue block** (a DispatchSource handler) when
  `applicationShouldTerminate` returns `.terminateLater` and finishes on the MainActor: the main
  queue is busy running that block, so the reply never comes and the app hangs. Go through
  `RunLoop.main.perform`.
- **`tracing` with no subscriber is silence.** v2 ran a day writing its engine events nowhere; the
  log now starts before the engine (`start_log`), so even a failed start is on record.
- **zsh's `log` builtin shadows `/usr/bin/log`**; call it by full path. LaunchServices does not index
  apps under `/private/tmp`, so notification tests need the app in `~/Applications` or similar.
- **Syncing status does not mean rclone has started.** The pre-run repair and filters write come
  first; a pause in that window cancels before launch (correct), so tests must wait for the process.

- **Swift `String` equality folds canonical equivalents** (`nfd == nfc` is `true`), so normalization
  cannot be detected with `==`. Compare `unicodeScalars`.
- **Foundation converts paths to the file-system representation in DECOMPOSED form.** So
  `FileManager.moveItem`/`URL` cannot *write* an NFC name at all — it silently writes NFD and
  returns success. Use `rename(2)` with explicit UTF-8 bytes, and verify with `readdir`.
- Mail.ru accepts a combining mark that has no precomposed form (`q̇`) as long as the name is NFC.
  The rejection is about decomposition, not about the mark. Measured by probe upload: it also
  accepts `:`, trailing dots, and leading/trailing spaces — so the usual Windows-style "bad name"
  rules do NOT apply here and must not be used to flag files.
- **`FileHandle(forWritingTo:)` is not `O_APPEND`.** Two processes writing one log overwrite each
  other's bytes, and a cached handle keeps writing into an already-rotated inode.
- Grep for HTTP status codes with digit boundaries — `507` matched `Listed 83507` and sent an entire
  line of analysis chasing a quota problem that did not exist.
- A saturated retry counter can be the only thing preventing a worse failure mode; check what a
  reset would unleash before shipping it.

## Open questions

- Should a profile that fails N times in a row stop retrying entirely and wait for the user, rather
  than settling at a 2-hour cool-off?

## Next up

1. Release 2.1.0 (owner's go): copies of 2.0.0 have no update notice, so they never hear of later
   versions. The sooner it ships, the fewer people stay stuck on 2.0.0.
2. Watch v2's live syncs a few more days; then delete the v1 backup folder.
3. Owner's design references → `docs/design.md` → design pass; then `scripts/screenshots-macos.sh`.
4. Owner rotates the Mail.ru app password through v2's change-password.
5. Test Google Drive, Dropbox, OneDrive, Box sign-in + sync with real accounts (needs the owner).
6. The Windows app on the same core.
